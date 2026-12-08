defmodule Mix.Brando.Igniter.InstallDeployBuildTest do
  # What brando.install adds to a Florist deploy's release build: the
  # Dockerfile and the .dockerignore.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.InstallDeploy, only: [project: 0, project: 1, install: 1, install: 2, notice?: 2]

  alias Brando.IgniterCase
  alias Mix.Brando.Install.Templates

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  test "in :multi, the .dockerignore also keeps each site project's dependencies and build out" do
    igniter = install(project(), ["--yes", "--tenancy-mode", "multi"])
    assert igniter.issues == []

    assert IgniterCase.source(igniter, ".dockerignore") ==
             String.replace(
               Templates.contents(:copy, "dockerignore"),
               "assets/frontend/node_modules\n",
               "assets/frontend/node_modules\nassets/sites/*/node_modules\nassets/sites/*/dist\n"
             )

    single = install(project(), ["--yes", "--tenancy-mode", "single", "--site-key", "studio"])
    assert IgniterCase.source(single, ".dockerignore") == Templates.contents(:copy, "dockerignore")

    rerun = igniter |> IgniterCase.apply_and_reload() |> install()
    Igniter.Test.assert_unchanged(rerun, ".dockerignore")

    # An existing .dockerignore gets them appended.
    existing =
      install(project(%{".dockerignore" => "_build\ndeps\n**/node_modules\nmedia\nrelease-archives\nsql\n.envrc*\n"}), [
        "--yes",
        "--tenancy-mode",
        "multi"
      ])

    assert IgniterCase.source(existing, ".dockerignore") =~
             "\n# Kept out of the Docker build context by Brando\nconfig/dev.secret.exs\nconfig/*.brando-secrets-*\nassets/sites/*/dist\n"
  end

  @phx_dockerfile """
  ARG BUILDER_IMAGE="hexpm/elixir:1.18.4-erlang-28.0.2-debian-bookworm-20250811-slim"
  FROM ${BUILDER_IMAGE} AS builder
  WORKDIR /app
  COPY mix.exs mix.lock ./
  COPY VERSION ./
  RUN mix deps.get --only $MIX_ENV
  RUN mix release
  """

  test "an existing Dockerfile is kept, with a notice of what Brando's build needs that it lacks" do
    igniter = install(project(%{"Dockerfile" => @phx_dockerfile}))

    Igniter.Test.assert_unchanged(igniter, "Dockerfile")
    assert notice?(igniter, "The existing Dockerfile was kept")
    assert notice?(igniter, "/opt/app/_build/prod/studio-<version>.tar.gz")
    assert notice?(igniter, "an assets_backend stage")
    assert notice?(igniter, "an assets_frontend stage")
    assert notice?(igniter, "`mix brando.digest`")
    assert notice?(igniter, "the release built in /opt/app")

    brando = install(project(%{"Dockerfile" => Templates.contents(:copy, "Dockerfile")}))
    Igniter.Test.assert_unchanged(brando, "Dockerfile")
    refute notice?(brando, "The existing Dockerfile was kept")
  end

  test "an existing .dockerignore gets the exclusions it misses, unless it has exceptions" do
    igniter = install(project(%{".dockerignore" => "_build\ndeps\n.git\n"}))

    assert IgniterCase.source(igniter, ".dockerignore") ==
             "_build\ndeps\n.git\n\n# Kept out of the Docker build context by Brando\n" <>
               "assets/backend/node_modules\nassets/frontend/node_modules\nmedia\nrelease-archives\nsql\n.envrc*\nconfig/dev.secret.exs\n" <>
               "config/*.brando-secrets-*\n"

    # Patterns matching a parent directory, at any depth, or with wildcards cover the exclusions.
    covered = "/_build/\n./deps\n**/node_modules\nmedia/\nrelease-*\nsql\n.envrc*\nconfig/*.secret.exs*\n"
    igniter = install(project(%{".dockerignore" => covered}))
    Igniter.Test.assert_unchanged(igniter, ".dockerignore")

    # .envrc.* misses the .envrc direnv reads in development.
    igniter = install(project(%{".dockerignore" => String.replace(covered, ".envrc*", ".envrc.*")}))
    assert IgniterCase.source(igniter, ".dockerignore") =~ "by Brando\n.envrc*\n"

    # Exact names leave out the rest of the family, such as a .envrc.prod.bak with credentials.
    exact = String.replace(covered, ".envrc*", ".envrc\n.envrc.prod\n.envrc.staging")
    igniter = install(project(%{".dockerignore" => exact}))

    assert IgniterCase.source(igniter, ".dockerignore") ==
             exact <> "\n# Kept out of the Docker build context by Brando\n.envrc*\n"
  end

  test "exclusions are appended past exceptions that cannot re-include them" do
    # mix phx.gen.release --docker re-includes .git/HEAD and .git/refs.
    phoenix = File.read!(Application.app_dir(:phoenix, "priv/templates/phx.gen.release/dockerignore.eex"))
    assert phoenix =~ "\n!.git/HEAD\n"
    igniter = install(project(%{".dockerignore" => phoenix}))

    assert IgniterCase.source(igniter, ".dockerignore") ==
             String.trim_trailing(phoenix) <>
               "\n\n# Kept out of the Docker build context by Brando\n" <>
               "assets/backend/node_modules\nassets/frontend/node_modules\nmedia\nrelease-archives\nsql\n.envrc*\nconfig/dev.secret.exs\n" <>
               "config/*.brando-secrets-*\n"

    refute notice?(igniter, ".dockerignore has exceptions")

    # An exception after an exclusion re-includes the path, and lines that cannot touch it are appended.
    excepted = "_build\ndeps\n**/node_modules\nmedia\n!media/fonts\n"
    igniter = install(project(%{".dockerignore" => excepted}))

    assert IgniterCase.source(igniter, ".dockerignore") ==
             excepted <>
               "\n# Kept out of the Docker build context by Brando\nrelease-archives\nsql\n.envrc*\nconfig/dev.secret.exs\n" <>
               "config/*.brando-secrets-*\n"

    refute notice?(igniter, ".dockerignore has exceptions")

    # An appended line would override an exception re-including part of what it covers.
    examples =
      "_build\ndeps\n**/node_modules\nmedia\nrelease-archives\nsql\nconfig/dev.secret.exs\nconfig/*.brando-secrets-*\n!.envrc.example\n"

    igniter = install(project(%{".dockerignore" => examples}))
    Igniter.Test.assert_unchanged(igniter, ".dockerignore")
    assert notice?(igniter, ".dockerignore has exceptions")
    assert notice?(igniter, "  .envrc*")

    # A file that excludes everything and re-includes what the build copies: !assets re-includes
    # the node_modules inside it, which an appended line would exclude again.
    allowlist = "*\n!mix.exs\n!mix.lock\n!VERSION\n!config\n!lib\n!priv\n!rel\n!assets\n"
    igniter = install(project(%{".dockerignore" => allowlist}))
    Igniter.Test.assert_unchanged(igniter, ".dockerignore")
    assert notice?(igniter, ".dockerignore has exceptions")
    assert notice?(igniter, "  assets/backend/node_modules")
    refute notice?(igniter, "  _build")
  end
end

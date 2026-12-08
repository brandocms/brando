defmodule Mix.Brando.Igniter.InstallDeployIgnoresTest do
  # The ignore rules brando.install adds for a Florist deploy.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.InstallDeploy, only: [project: 0, project: 1, install: 1, install: 2, planned: 0, notice?: 2]

  alias Brando.IgniterCase
  alias Mix.Brando.Install.Templates

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  test "the generated .gitignore covers what the Vite builds copy from public/ into priv/static" do
    gitignore = planned() |> IgniterCase.source(".gitignore")
    dir = Path.join(System.tmp_dir!(), "brando-gitignore-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, ".gitignore"), gitignore)
    {_, 0} = System.cmd("git", ["init", "--quiet", dir])

    # Each file the templates put in a public/ folder, and the logo phx.new's
    # moves to.
    copies =
      for {format, _source, target} <- Templates.manifest(),
          [_, rest] <- [Regex.run(~r{^assets/(?:backend|frontend)/public/(.+)$}, target)],
          do: if(format == :keep, do: Path.join(rest, ".keep"), else: rest)

    built = Enum.map(copies ++ ~w(images/logo.svg), &Path.join("priv/static", &1))
    assert "priv/static/favicon.ico" in built
    assert "priv/static/ico/favicon.ico" in built

    for path <- built, do: assert({_, 0} = check_ignore(dir, [path]), path)

    # An image a site adds to assets/frontend/public/images, where the
    # install keeps a .keep, is tracked there, and its Vite copy is ignored.
    assert {_, 0} = check_ignore(dir, ["priv/static/images/photo.jpg"])

    # mix brando.digest's digested copies and gzip files.
    for path <-
          ~w(priv/static/manifest-6043d8adc435f606826fef84b0cf6952.json priv/static/admin_manifest.json.gz
             priv/static/favicon-51ad2559584f338e97b3fa532d009549.ico priv/static/robots.txt) do
      assert {_, 0} = check_ignore(dir, [path]), path
    end

    for path <-
          ~w(assets/frontend/public/favicon.ico assets/frontend/public/images/logo.svg assets/frontend/public/images/photo.jpg
             assets/frontend/public/robots.txt priv/repo/seeds.exs) do
      assert {_, 1} = check_ignore(dir, [path]), path
    end
  end

  defp check_ignore(dir, args), do: System.cmd("git", ["-C", dir, "check-ignore", "--no-index" | args])

  test ".gitignore covers each tenancy mode's asset sets and site folders, and with several sites their frontends" do
    multi = project() |> install(["--yes", "--tenancy-mode", "multi"]) |> IgniterCase.source(".gitignore")

    for line <- ~w(/sites/ /assets/sites/*/node_modules/ /assets/sites/*/dist/) do
      assert multi =~ ~r/^#{Regex.escape(line)}$/m, line
    end

    refute multi =~ "/site_assets/"

    single =
      project()
      |> install(["--yes", "--tenancy-mode", "single", "--site-key", "acme"])
      |> IgniterCase.source(".gitignore")

    # A single site's sets live in site_assets/, as without tenancy
    assert single =~ ~r{^/sites/$}m
    assert single =~ ~r{^/site_assets/$}m
    refute single =~ "/assets/sites/"

    none = planned() |> IgniterCase.source(".gitignore")
    assert none =~ ~r{^/site_assets/$}m
    refute none =~ ~r{^/sites/$}m
    refute none =~ "/assets/sites/"
  end

  # phx.new 1.8's runtime.exs sets the endpoint's port in every environment

  test "an existing .gitignore gets only the Brando lines it does not cover" do
    phoenix = "/_build/\n/deps/\n*.ez\n"
    igniter = install(project(%{".gitignore" => phoenix}))
    gitignore = IgniterCase.source(igniter, ".gitignore")
    assert String.starts_with?(gitignore, phoenix)
    assert gitignore =~ "\n# Brando: asset dependencies and builds, uploads, logs, Florist's archives and dumps\n"

    # The rules Brando's old skeleton wrote: names at any depth and directory prefixes.
    skeleton = "node_modules\n/priv/static/\nmedia*\nsql\nassets/backend/.yalc\nassets/frontend/.yalc\n.envrc*\n"
    igniter = install(project(%{".gitignore" => skeleton}))
    added = String.replace_prefix(IgniterCase.source(igniter, ".gitignore"), skeleton, "")

    assert added ==
             "\n# Brando.Crypto's secret for development\n/config/dev.secret.exs\n" <>
               "\n# Left behind when brando.install.secrets is interrupted\n*.brando-secrets-*\n" <>
               "\n# Brando: asset dependencies and builds, uploads, logs, Florist's archives and dumps\n" <>
               "/assets/backend/yalc.lock\n/assets/frontend/yalc.lock\n/log/\n/release-archives/\n" <>
               "\n# Brando: uploaded and captured asset sets\n/site_assets/\n"

    # A name without a slash covers a directory too; a later negation re-includes.
    igniter = install(project(%{".gitignore" => skeleton <> "log\n!/media/\n"}))
    added = String.replace_prefix(IgniterCase.source(igniter, ".gitignore"), skeleton <> "log\n!/media/\n", "")
    assert added =~ "\n/media/\n"
    refute added =~ "/log/"
  end

  test "a directory line that would cancel an exception inside it is named in a notice instead" do
    # Git cannot re-include a file inside an ignored directory.
    kept = "/priv/static/*\n!/priv/static/.well-known/\n.gitkeep\n!.gitkeep\n"
    igniter = install(project(%{".gitignore" => kept}))
    added = String.replace_prefix(IgniterCase.source(igniter, ".gitignore"), kept, "")

    refute added =~ "/priv/static/"
    # An exception that matches a name at any depth leaves the other directories as they were.
    assert added =~ "\n/media/\n"
    assert notice?(igniter, ".gitignore has exceptions")
    assert notice?(igniter, "  /priv/static/")

    refute planned() |> notice?(".gitignore has exceptions")
  end
end

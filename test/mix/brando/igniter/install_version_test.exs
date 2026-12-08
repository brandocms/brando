defmodule Mix.Brando.Igniter.InstallVersionTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 1, install: 1, planned: 0]

  alias Brando.IgniterCase

  defp mix_exs(project, attributes \\ "") do
    """
    defmodule Studio.MixProject do
      use Mix.Project
      #{attributes}
      def project, do: [app: :studio, #{project}, deps: deps()]
      def application, do: [mod: {Studio.Application, []}]
      defp deps, do: [{:brando, path: "../framework"}]
    end
    """
  end

  @reads_version ~s[@version "VERSION" |> File.read!() |> String.trim()]

  test "phx.new's inline version moves to a VERSION file that mix.exs reads" do
    igniter = planned()
    assert igniter.issues == []
    assert IgniterCase.source(igniter, "VERSION") == "0.1.0\n"

    mix = IgniterCase.source(igniter, "mix.exs")
    assert mix =~ @reads_version
    assert mix =~ "version: @version"
    refute mix =~ ~s(version: "0.1.0")
  end

  test "a literal @version moves to VERSION and keeps its attribute" do
    igniter = install(project(%{"mix.exs" => mix_exs("version: @version", ~s(@version "2.3.4"))}))
    assert igniter.issues == []
    assert IgniterCase.source(igniter, "VERSION") == "2.3.4\n"
    assert IgniterCase.source(igniter, "mix.exs") =~ @reads_version
    refute IgniterCase.source(igniter, "mix.exs") =~ ~s(@version "2.3.4")
  end

  test "an existing VERSION is kept: mix.exs reads it when they agree, a notice reports a disagreement" do
    agreeing = install(project(%{"VERSION" => "0.1.0\n"}))
    assert agreeing.issues == []
    Igniter.Test.assert_unchanged(agreeing, "VERSION")
    assert IgniterCase.source(agreeing, "mix.exs") =~ @reads_version

    disagreeing = install(project(%{"VERSION" => "1.0.0\n"}))
    assert disagreeing.issues == []
    Igniter.Test.assert_unchanged(disagreeing, "VERSION")
    refute IgniterCase.source(disagreeing, "mix.exs") =~ @reads_version
    assert Enum.any?(disagreeing.notices, &(&1 =~ "VERSION says 1.0.0 and mix.exs says 0.1.0"))
  end

  test "a mix.exs that reads VERSION, or computes its version otherwise, keeps its version" do
    reads = mix_exs("version: @version", @reads_version)
    result = install(project(%{"mix.exs" => reads, "VERSION" => "0.4.0\n"}))
    assert result.issues == []
    Igniter.Test.assert_unchanged(result, "VERSION")
    refute Enum.any?(result.notices, &(&1 =~ "VERSION"))
    assert length(String.split(IgniterCase.source(result, "mix.exs"), "@version \"VERSION\"")) == 2

    computed = install(project(%{"mix.exs" => mix_exs(~s|version: System.get_env("APP_VERSION", "0.1.0")|)}))
    assert computed.issues == []
    refute Igniter.exists?(computed, "VERSION")
    assert IgniterCase.source(computed, "mix.exs") =~ ~s|System.get_env("APP_VERSION", "0.1.0")|
    assert Enum.any?(computed.notices, &(&1 =~ "computes its version"))
  end

  # The stages of phx.gen.release --docker's Dockerfile (Phoenix 1.8) that copy files.
  @phx_dockerfile """
  ARG BUILDER_IMAGE="hexpm/elixir:1.18.4-erlang-28.0.2-debian-bookworm-20250811-slim"
  ARG RUNNER_IMAGE="debian:bookworm-20250811-slim"

  FROM ${BUILDER_IMAGE} AS builder

  WORKDIR /app

  RUN mix local.hex --force && mix local.rebar --force

  ENV MIX_ENV="prod"

  # install mix dependencies
  COPY mix.exs mix.lock ./
  RUN mix deps.get --only $MIX_ENV
  RUN mkdir config

  COPY config/config.exs config/${MIX_ENV}.exs config/
  RUN mix deps.compile

  COPY priv priv
  COPY lib lib
  COPY assets assets
  RUN mix assets.deploy
  RUN mix compile
  COPY config/runtime.exs config/
  COPY rel rel
  RUN mix release

  FROM ${RUNNER_IMAGE} AS final
  WORKDIR "/app"
  COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/studio ./
  CMD ["/app/bin/server"]
  """

  test "the Dockerfile copies VERSION after mix.exs, in each stage that copies mix.exs, once" do
    dockerfile = @phx_dockerfile <> "\nFROM builder AS other\nCOPY --chown=nobody mix.exs /srv/\nRUN mix deps.get\n"
    igniter = install(project(%{"Dockerfile" => dockerfile}))
    assert igniter.issues == []

    updated = IgniterCase.source(igniter, "Dockerfile")
    assert updated =~ "COPY mix.exs mix.lock ./\nCOPY VERSION ./\nRUN mix deps.get --only $MIX_ENV\n"
    assert updated =~ "COPY --chown=nobody mix.exs /srv/\nCOPY --chown=nobody VERSION /srv/\nRUN mix deps.get\n"
    assert updated |> String.split("COPY VERSION") |> length() == 2
    assert String.replace(updated, ~r/^COPY (--chown=nobody )?VERSION .*\n/m, "") == dockerfile
    refute Enum.any?(igniter.notices, &(&1 =~ "COPY VERSION"))

    for kept <- [updated, String.replace(@phx_dockerfile, "COPY mix.exs mix.lock ./", "COPY . .")] do
      rerun = install(project(%{"Dockerfile" => kept}))
      assert rerun.issues == []
      Igniter.Test.assert_unchanged(rerun, "Dockerfile")
    end
  end

  test "a context or VERSION copy after the first RUN does not count, and a file destination gets its directory" do
    late = "FROM elixir\nCOPY mix.exs mix.lock ./\nRUN mix deps.get\nCOPY . .\nRUN mix release\n"
    updated = late |> then(&install(project(%{"Dockerfile" => &1}))) |> IgniterCase.source("Dockerfile")
    assert updated =~ "COPY mix.exs mix.lock ./\nCOPY VERSION ./\nRUN mix deps.get\n"

    file_dest = "FROM elixir\nCOPY mix.exs /app/mix.exs\nRUN mix deps.get\n"
    updated = file_dest |> then(&install(project(%{"Dockerfile" => &1}))) |> IgniterCase.source("Dockerfile")
    assert updated =~ "COPY mix.exs /app/mix.exs\nCOPY VERSION /app/\nRUN mix deps.get\n"

    renamed = install(project(%{"Dockerfile" => "FROM elixir\nCOPY project.exs /app/mix.exs\nRUN mix deps.get\n"}))
    Igniter.Test.assert_unchanged(renamed, "Dockerfile")
  end

  test "a .dockerignore decides by its last pattern matching VERSION" do
    for {ignore, notice?} <- [{"**/VERSION\n", true}, {"!VERSION\n*\n", true}, {"*\n!VERSION\n", false}] do
      igniter = install(project(%{"Dockerfile" => @phx_dockerfile, ".dockerignore" => ignore}))
      assert Enum.any?(igniter.notices, &(&1 =~ ".dockerignore may exclude VERSION")) == notice?, inspect(ignore)
    end
  end

  test "a Dockerfile that does not copy mix.exs recognizably, or a .dockerignore excluding VERSION, gets a notice" do
    for dockerfile <- [
          ~s(FROM elixir\nCOPY ["mix.exs", "mix.lock", "./"]\n),
          ~s(FROM elixir AS one\nCOPY . .\nFROM elixir AS two\nCOPY ["mix.exs", "./"]\n),
          "FROM my-custom-image\n"
        ] do
      igniter = install(project(%{"Dockerfile" => dockerfile}))
      assert igniter.issues == []
      Igniter.Test.assert_unchanged(igniter, "Dockerfile")
      assert Enum.any?(igniter.notices, &(&1 =~ "does not copy mix.exs" and &1 =~ "COPY VERSION ./"))
    end

    ignored = install(project(%{"Dockerfile" => @phx_dockerfile, ".dockerignore" => "*\n!mix.exs\n"}))
    assert Enum.any?(ignored.notices, &(&1 =~ ".dockerignore may exclude VERSION"))

    kept = install(project(%{"Dockerfile" => @phx_dockerfile, ".dockerignore" => "*\n!mix.exs\n!VERSION\n"}))
    refute Enum.any?(kept.notices, &(&1 =~ ".dockerignore may exclude VERSION"))
  end
end

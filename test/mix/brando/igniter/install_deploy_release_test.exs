defmodule Mix.Brando.Igniter.InstallDeployReleaseTest do
  # What brando.install adds for a Florist deploy: ReleaseTasks and a
  # release that writes the tarball, and media, log and port settings that
  # resolve at runtime.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1; sets environment variables
  use ExUnit.Case, async: false

  import Brando.IgniterCase.InstallDeploy, only: [project: 0, project: 1, install: 1, planned: 0, notice?: 2]

  alias Brando.IgniterCase
  alias Mix.Brando.Install.Templates

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  @deploy_files ~w(Dockerfile .dockerignore .gitignore mix.exs config/prod.exs lib/studio/release_tasks.ex)

  test "a new application gets Brando's Docker build, release, ignore rules and release paths, once" do
    igniter = planned()
    assert igniter.issues == []

    assert IgniterCase.source(igniter, "Dockerfile") == Templates.contents(:copy, "Dockerfile")
    dockerignore = IgniterCase.source(igniter, ".dockerignore")
    assert dockerignore == Templates.contents(:copy, "dockerignore")

    for line <- ~w(.envrc* _build deps assets/backend/node_modules assets/frontend/node_modules media sql) do
      assert dockerignore =~ ~r/^#{Regex.escape(line)}$/m, line
    end

    release_tasks = IgniterCase.source(igniter, "lib/studio/release_tasks.ex")
    assert release_tasks =~ "defmodule Studio.ReleaseTasks"
    assert release_tasks =~ "def migrate do"
    assert release_tasks =~ "burst_limit_enable: false"
    assert release_tasks =~ "def resave_entries(opts \\\\ []) do"
    assert release_tasks =~ "Brando.Content.Resave.run(opts)"
    # Over rpc it runs on the serving node, whose logger it leaves alone
    [resave_entries] = Regex.run(~r/def resave_entries.*?\n  end\n/s, release_tasks)
    refute resave_entries =~ "load_app()"

    mix = IgniterCase.source(igniter, "mix.exs")
    assert mix =~ "releases: [studio: [include_executables_for: [:unix], steps: [:assemble, :tar]]]"

    gitignore = IgniterCase.source(igniter, ".gitignore")

    for line <-
          ~w(/assets/backend/node_modules/ /assets/frontend/node_modules/ /assets/backend/.yalc/ /media/ /log/
             /release-archives/ /sql/ /priv/static/ /.envrc.prod /.envrc.staging) do
      assert gitignore =~ ~r/^#{Regex.escape(line)}$/m, line
    end

    assert IgniterCase.source(igniter, "config/prod.exs") =~ ~s(config :brando, media_path: "./media", log_dir: "./log")
    # The base configuration keeps its absolute paths for development.
    assert IgniterCase.source(igniter, "config/brando.exs") =~ ~s|media_path: Path.expand("./media")|

    rerun = igniter |> IgniterCase.apply_and_reload() |> install()
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun, @deploy_files)
    refute notice?(rerun, "existing Dockerfile")
    refute notice?(rerun, ".dockerignore has exceptions")
    refute notice?(rerun, "no resave_entries/1")
  end

  test "the generated resave_entries/1 returns an error for options it does not take, without raising" do
    release_tasks = planned() |> IgniterCase.source("lib/studio/release_tasks.ex")
    module = Module.concat([__MODULE__, "ReleaseTasks#{System.unique_integer([:positive])}"])
    [{^module, _}] = Code.compile_string(String.replace(release_tasks, "Studio.ReleaseTasks", inspect(module)))

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    ExUnit.CaptureIO.capture_io(fn ->
      assert {:error, "the options must be a keyword list" <> _} = module.resave_entries("staging")
      assert {:error, "the options must be a keyword list" <> _} = module.resave_entries(%{site: "acme"})
      assert {:error, "reload_caches: must be true or false, got: nil"} = module.resave_entries(reload_caches: nil)
    end)
  end

  test "the repo gets Brando's soft-delete functions, once, after its use Ecto.Repo" do
    igniter = planned()
    assert igniter.issues == []

    repo = IgniterCase.source(igniter, "lib/studio/repo.ex")
    assert repo =~ ~r/use Ecto.Repo, otp_app: :studio, adapter: Ecto.Adapters.Postgres\n\s*use Brando.SoftDelete.Repo\n/

    rerun = igniter |> IgniterCase.apply_and_reload() |> install()
    Igniter.Test.assert_unchanged(rerun, "lib/studio/repo.ex")
  end

  test "an existing ReleaseTasks without resave_entries/1 is kept, with a notice giving the function" do
    release_tasks = """
    defmodule Studio.ReleaseTasks do
      @app :studio
      def migrate, do: :ok
    end
    """

    igniter = install(project(%{"lib/studio/release_tasks.ex" => release_tasks}))
    assert igniter.issues == []
    Igniter.Test.assert_unchanged(igniter, "lib/studio/release_tasks.ex")

    assert [notice] = Enum.filter(igniter.notices, &(&1 =~ "no resave_entries/1"))
    assert notice =~ "Brando.Content.Resave.run(opts)"
    refute notice =~ "load_app"
  end

  @phoenix_runtime """
  import Config

  if System.get_env("PHX_SERVER") do
    config :studio, StudioWeb.Endpoint, server: true
  end

  config :studio, StudioWeb.Endpoint,
    http: [port: String.to_integer(System.get_env("PORT", "4000"))]

  if config_env() == :prod do
    config :studio, StudioWeb.Endpoint, url: [host: "example.com"]
  end
  """

  test "in development, a port in dev.exs holds unless PORT is set; elsewhere runtime.exs sets it as before" do
    igniter =
      project(%{
        "config/dev.exs" => "import Config\nconfig :studio, StudioWeb.Endpoint, http: [ip: {127, 0, 0, 1}, port: 4100]\n",
        "config/runtime.exs" => @phoenix_runtime
      })
      |> install()

    assert igniter.issues == []
    dir = Path.join(System.tmp_dir!(), "brando-runtime-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for path <- ~w(config/dev.exs config/runtime.exs) do
      File.write!(Path.join(dir, Path.basename(path)), IgniterCase.source(igniter, path))
    end

    # The prod block reads Brando.Crypto's secret, which the release's environment file sets
    System.put_env("BRANDO_ENCRYPTION_SECRET", String.duplicate("x", 64))
    on_exit(fn -> System.delete_env("BRANDO_ENCRYPTION_SECRET") end)

    port = fn env, port_env ->
      previous = System.get_env("PORT")
      if port_env, do: System.put_env("PORT", port_env), else: System.delete_env("PORT")

      try do
        base = if env == :dev, do: Config.Reader.read!(Path.join(dir, "dev.exs"), env: env), else: []
        runtime = Config.Reader.read!(Path.join(dir, "runtime.exs"), env: env)
        config = Config.Reader.merge(base, runtime)
        get_in(config, [:studio, StudioWeb.Endpoint, :http, :port])
      after
        if previous, do: System.put_env("PORT", previous), else: System.delete_env("PORT")
      end
    end

    assert port.(:dev, nil) == 4100
    assert port.(:dev, "4200") == 4200
    assert port.(:prod, nil) == 4000
    assert port.(:prod, "4300") == 4300

    rerun = igniter |> IgniterCase.apply_and_reload() |> install()
    assert IgniterCase.source(rerun, "config/runtime.exs") == IgniterCase.source(igniter, "config/runtime.exs")
  end

  test "the release paths keep an application's own literal or runtime setting" do
    igniter =
      install(
        project(%{
          "config/config.exs" =>
            "import Config\nconfig :brando, media_path: \"/srv/media\"\nimport_config \"\#{config_env()}.exs\"\n",
          "config/runtime.exs" => "import Config\nconfig :brando, log_dir: System.get_env(\"LOG_DIR\", \"./log\")\n"
        })
      )

    prod = IgniterCase.source(igniter, "config/prod.exs")
    refute prod =~ "media_path"
    refute prod =~ "log_dir"

    kept = install(project(%{"config/prod.exs" => "import Config\nconfig :brando, media_path: \"/data/media\"\n"}))
    prod = IgniterCase.source(kept, "config/prod.exs")
    assert prod =~ ~s(media_path: "/data/media")
    assert prod =~ ~s(log_dir: "./log")
  end

  test "an existing ReleaseTasks and release definition are kept, with notices for what Florist needs" do
    igniter =
      project(%{"lib/studio/release_tasks.ex" => "defmodule Studio.ReleaseTasks do\n  def seed, do: :ok\nend\n"})
      |> Igniter.Project.MixProject.update(:project, [:releases], fn _ ->
        {:ok, {:code, [studio: [include_executables_for: [:unix]]]}}
      end)
      |> IgniterCase.apply_and_reload()
      |> install()

    assert igniter.issues == []
    Igniter.Test.assert_unchanged(igniter, "lib/studio/release_tasks.ex")
    refute IgniterCase.source(igniter, "mix.exs") =~ ":tar"
    assert notice?(igniter, "Studio.ReleaseTasks has no migrate/0")
    assert notice?(igniter, ~s(bin/studio eval "Studio.ReleaseTasks.migrate"))
    assert notice?(igniter, "does not write a tarball")

    tarball =
      project()
      |> Igniter.Project.MixProject.update(:project, [:releases], fn _ ->
        {:ok, {:code, [studio: [steps: [:assemble, :tar]]]}}
      end)
      |> IgniterCase.apply_and_reload()
      |> install()

    refute notice?(tarball, "does not write a tarball")
  end

  test "releases without one named after the application get a notice instead of a second release" do
    igniter =
      project()
      |> Igniter.Project.MixProject.update(:project, [:releases], fn _ ->
        {:ok, {:code, [site: [include_executables_for: [:unix]]]}}
      end)
      |> IgniterCase.apply_and_reload()
      |> install()

    assert igniter.issues == []
    mix = IgniterCase.source(igniter, "mix.exs")
    assert mix =~ "releases: [site: [include_executables_for: [:unix]]]"
    refute mix =~ "studio: ["
    assert notice?(igniter, "mix.exs defines :site in releases: but no studio release")
    assert notice?(igniter, "steps: [:assemble, :tar]")
    assert notice?(igniter, "project_name")
    assert notice?(igniter, "default_release")
    refute notice?(igniter, "does not write a tarball")
  end
end

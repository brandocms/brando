defmodule Mix.Brando.Igniter.EncryptionSecretInstallTest do
  # Brando.Crypto's secret, one per site: what brando.install writes for a new
  # site.
  use ExUnit.Case, async: false

  import Brando.IgniterCase.EncryptionSecret,
    only: [
      project: 0,
      project: 1,
      install: 1,
      notice?: 2,
      secrets_task: 1,
      filled: 1,
      fill: 2,
      in_docker_context?: 2,
      write!: 2,
      read_config: 3
    ]

  alias Brando.IgniterCase

  @moduletag :tmp_dir

  @marker "__BRANDO_ENCRYPTION_SECRET__"
  @secret_files ~w(.envrc.prod .envrc.staging config/dev.secret.exs)
  @config_files ~w(config/config.exs config/dev.exs config/prod.exs config/runtime.exs)
  @fetch ~s|config :brando, Brando.Crypto, secret: System.fetch_env!("BRANDO_ENCRYPTION_SECRET")|

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  defp drop_lines(igniter, path, regex),
    do: Igniter.update_file(igniter, path, &Rewrite.Source.update(&1, :content, fn c -> String.replace(c, regex, "") end))

  describe "a new install" do
    test "plans one marker in the environment files and config/dev.secret.exs, and reads it in prod and dev" do
      igniter = install(project())
      assert igniter.issues == []

      # The value is made after the plan is accepted: the diff holds the marker only.
      for path <- @secret_files do
        assert [_] = Regex.scan(~r/#{@marker}/, IgniterCase.source(igniter, path)), path
      end

      assert IgniterCase.source(igniter, ".envrc.prod") =~ ~s(export BRANDO_ENCRYPTION_SECRET="#{@marker}")
      assert IgniterCase.source(igniter, ".envrc.staging") =~ ~s(export BRANDO_ENCRYPTION_SECRET="#{@marker}")

      assert IgniterCase.source(igniter, "config/dev.secret.exs") =~
               ~s(config :brando, Brando.Crypto, secret: "#{@marker}")

      assert secrets_task(igniter) == [@secret_files]

      runtime = IgniterCase.source(igniter, "config/runtime.exs")
      [prod_block] = Regex.run(~r/^if config_env\(\) == :prod do\n.*?^end$/ms, runtime)
      assert prod_block =~ @fetch

      assert IgniterCase.source(igniter, "config/dev.exs") =~
               ~s|if File.exists?(Path.join(__DIR__, "dev.secret.exs")), do: import_config("dev.secret.exs")|

      assert IgniterCase.source(igniter, ".gitignore") =~ ~r{^/config/dev\.secret\.exs$}m
      refute notice?(igniter, "production's current")
    end

    test "dev.exs reads the secret from config/dev.secret.exs, and runs without it", %{tmp_dir: dir} do
      igniter = install(project())

      write!(dir, %{"config/dev.exs" => IgniterCase.source(igniter, "config/dev.exs")})
      assert read_config(Path.join(dir, "config/dev.exs"), :dev, nil) == nil

      dev_secret = IgniterCase.source(igniter, "config/dev.secret.exs") |> String.replace(@marker, "the site's value")
      write!(dir, %{"config/dev.secret.exs" => dev_secret})
      assert read_config(Path.join(dir, "config/dev.exs"), :dev, nil) == "the site's value"

      write!(dir, %{"config/runtime.exs" => IgniterCase.source(igniter, "config/runtime.exs")})
      assert read_config(Path.join(dir, "config/runtime.exs"), :prod, "from the server") == "from the server"
      assert read_config(Path.join(dir, "config/runtime.exs"), :dev, "from the server") == nil
    end

    test "Git and the Docker build leave config/dev.secret.exs out", %{tmp_dir: dir} do
      igniter = install(project())

      write!(dir, %{".gitignore" => IgniterCase.source(igniter, ".gitignore")})
      {_, 0} = System.cmd("git", ["init", "--quiet", dir])

      assert {_, 0} = System.cmd("git", ["-C", dir, "check-ignore", "--no-index", "config/dev.secret.exs"])
      assert {_, 1} = System.cmd("git", ["-C", dir, "check-ignore", "--no-index", "config/dev.exs"])

      # The Dockerfile copies config/ into the build: the rest of it goes in.
      assert IgniterCase.source(igniter, "Dockerfile") =~ "COPY config/ ./config"
      refute in_docker_context?(igniter, "config/dev.secret.exs")

      for path <- ~w(config/config.exs config/dev.exs config/prod.exs config/runtime.exs config/brando.exs) do
        assert in_docker_context?(igniter, path), path
      end
    end

    test "a rerun replaces nothing" do
      rerun = project() |> install() |> filled() |> IgniterCase.apply_and_reload() |> install()

      assert rerun.issues == []
      Igniter.Test.assert_unchanged(rerun, @config_files ++ @secret_files ++ ~w(.gitignore .dockerignore))
      assert secrets_task(rerun) == []
      refute notice?(rerun, "BRANDO_ENCRYPTION_SECRET")
    end

    test "a rerun after an interrupted secrets task fills in the files still holding the marker" do
      installed = project() |> install() |> IgniterCase.apply_and_reload()

      # The task stopped after .envrc.prod
      rerun = installed |> fill(".envrc.prod") |> IgniterCase.apply_and_reload() |> install()

      assert rerun.issues == []
      assert secrets_task(rerun) == [~w(.envrc.staging config/dev.secret.exs)]
      Igniter.Test.assert_unchanged(rerun, @config_files ++ @secret_files)
    end

    test "over a project whose .envrc.prod predates the variable, keeps it and writes what an upgrade does" do
      envrc = "export PHX_HOST=\"realsite.no\"\nexport SECRET_KEY_BASE=\"production's\"\n"
      igniter = install(project(%{".envrc.prod" => envrc}))

      assert igniter.issues == []
      Igniter.Test.assert_unchanged(igniter, ".envrc.prod")
      # The right value is production's secret_key_base, which the installer cannot know.
      refute Igniter.exists?(igniter, "config/dev.secret.exs")
      refute IgniterCase.source(igniter, ".envrc.staging") =~ "BRANDO_ENCRYPTION_SECRET"
      assert secrets_task(igniter) == [~w(.envrc.staging)]

      runtime = IgniterCase.source(igniter, "config/runtime.exs")
      refute runtime =~ "fetch_env!(\"BRANDO_ENCRYPTION_SECRET\")"
      assert runtime =~ ~s|System.get_env("BRANDO_ENCRYPTION_SECRET", "")|
      assert IgniterCase.source(igniter, "config/dev.exs") =~ ~s|import_config("dev.secret.exs")|
      assert notice?(igniter, "production's current")
      refute in_docker_context?(igniter, "config/dev.secret.exs")
    end

    test "a project that configures Brando.Crypto itself keeps its configuration" do
      own = "import Config\nconfig :brando, Brando.Crypto, secret: System.fetch_env!(\"MY_SECRET\")\n"
      igniter = install(project(%{"config/prod.exs" => own}))

      assert igniter.issues == []
      refute IgniterCase.source(igniter, "config/runtime.exs") =~ "BRANDO_ENCRYPTION_SECRET"
      assert IgniterCase.source(igniter, "config/prod.exs") =~ ~s|secret: System.fetch_env!("MY_SECRET")|
      refute IgniterCase.source(igniter, ".envrc.prod") =~ "BRANDO_ENCRYPTION_SECRET"
      # Development reads no prod.exs: it gets the import, but no value that prod's is not
      refute Igniter.exists?(igniter, "config/dev.secret.exs")
      assert secrets_task(igniter) == [~w(.envrc.prod .envrc.staging)]
    end

    test "a secret only the tests configure decides nothing" do
      test_config = "import Config\nconfig :brando, Brando.Crypto, secret: String.duplicate(\"t\", 32)\n"
      igniter = install(project(%{"config/test.exs" => test_config}))

      assert IgniterCase.source(igniter, "config/runtime.exs") =~ @fetch
      assert IgniterCase.source(igniter, "config/dev.exs") =~ ~s|import_config("dev.secret.exs")|
      assert secrets_task(igniter) == [@secret_files]
    end

    test "a config/dev.secret.exs that holds the secret, not yet imported, is imported and keeps its one value" do
      secret = "import Config\nconfig :brando, Brando.Crypto, secret: \"#{String.duplicate("d", 32)}\"\n"
      igniter = install(project(%{"config/dev.secret.exs" => secret}))

      assert IgniterCase.source(igniter, "config/dev.exs") =~ ~s|import_config("dev.secret.exs")|
      assert IgniterCase.source(igniter, "config/dev.secret.exs") == secret
      assert IgniterCase.source(igniter, ".envrc.prod") =~ @marker
    end

    # A site installed before the secret existed, cloned: Git left out its
    # environment files, so they are planned again, but production holds its
    # secret_key_base, which no run can know.
    test "a rerun in a clone of a site installed without the secret generates no value" do
      installed = project() |> install() |> filled() |> IgniterCase.apply_and_reload()

      clone =
        installed
        |> Igniter.rm(".envrc.prod")
        |> Igniter.rm(".envrc.staging")
        |> Igniter.rm("config/dev.secret.exs")
        |> drop_lines("config/runtime.exs", ~r/^.*BRANDO_ENCRYPTION_SECRET.*\n/m)
        |> drop_lines("config/dev.exs", ~r/^.*dev\.secret\.exs.*\n/m)
        |> IgniterCase.apply_and_reload()

      rerun = install(clone)

      assert rerun.issues == []
      runtime = IgniterCase.source(rerun, "config/runtime.exs")
      refute runtime =~ ~s|fetch_env!("BRANDO_ENCRYPTION_SECRET")|
      assert runtime =~ ~s|System.get_env("BRANDO_ENCRYPTION_SECRET", "")|
      refute Igniter.exists?(rerun, "config/dev.secret.exs")
      refute IgniterCase.source(rerun, ".envrc.prod") =~ @marker
      assert secrets_task(rerun) == [~w(.envrc.prod .envrc.staging)]
    end

    test "a rerun in a clone of a site installed with the secret generates no value" do
      installed = project() |> install() |> filled() |> IgniterCase.apply_and_reload()

      clone =
        installed
        |> Igniter.rm(".envrc.prod")
        |> Igniter.rm(".envrc.staging")
        |> Igniter.rm("config/dev.secret.exs")
        |> IgniterCase.apply_and_reload()

      rerun = install(clone)

      assert rerun.issues == []
      Igniter.Test.assert_unchanged(rerun, @config_files)
      refute Igniter.exists?(rerun, "config/dev.secret.exs")
      refute IgniterCase.source(rerun, ".envrc.prod") =~ @marker
      refute IgniterCase.source(rerun, ".envrc.staging") =~ @marker
    end

    test "a project whose own configuration reads BRANDO_ENCRYPTION_SECRET gets it in new environment files" do
      own = "import Config\nconfig :brando, Brando.Crypto, secret: System.get_env(\"BRANDO_ENCRYPTION_SECRET\")\n"
      igniter = install(project(%{"config/prod.exs" => own}))

      refute IgniterCase.source(igniter, "config/runtime.exs") =~ "BRANDO_ENCRYPTION_SECRET"
      assert IgniterCase.source(igniter, ".envrc.prod") =~ ~s(export BRANDO_ENCRYPTION_SECRET="#{@marker}")
      # Development gets the same value
      assert IgniterCase.source(igniter, "config/dev.secret.exs") =~ @marker
      assert secrets_task(igniter) == [@secret_files]
    end
  end
end

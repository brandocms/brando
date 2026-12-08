defmodule Mix.Brando.Igniter.EncryptionSecretInstallTest do
  # Brando.Crypto's secret, one per site: what brando.install writes for a new
  # site.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.EncryptionSecret,
    only: [
      install: 1,
      planned: 0,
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

  describe "a new install" do
    test "plans one marker in the environment files and config/dev.secret.exs, and reads it in prod and dev" do
      igniter = planned()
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
      igniter = planned()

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
      igniter = planned()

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
      rerun = planned() |> filled() |> IgniterCase.apply_and_reload() |> install()

      assert rerun.issues == []
      Igniter.Test.assert_unchanged(rerun, @config_files ++ @secret_files ++ ~w(.gitignore .dockerignore))
      assert secrets_task(rerun) == []
      refute notice?(rerun, "BRANDO_ENCRYPTION_SECRET")
    end

    test "a rerun after an interrupted secrets task fills in the files still holding the marker" do
      installed = planned() |> IgniterCase.apply_and_reload()

      # The task stopped after .envrc.prod
      rerun = installed |> fill(".envrc.prod") |> IgniterCase.apply_and_reload() |> install()

      assert rerun.issues == []
      assert secrets_task(rerun) == [~w(.envrc.staging config/dev.secret.exs)]
      Igniter.Test.assert_unchanged(rerun, @config_files ++ @secret_files)
    end
  end
end

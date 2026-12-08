defmodule Mix.Brando.Igniter.EncryptionSecretInstallExistingTest do
  # Brando.Crypto's secret, one per site: what brando.install writes for a new
  # site over configuration or a clone that already has one.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.EncryptionSecret,
    only: [project: 1, install: 1, planned: 0, notice?: 2, secrets_task: 1, filled: 1, in_docker_context?: 2]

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
      installed = planned() |> filled() |> IgniterCase.apply_and_reload()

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
      installed = planned() |> filled() |> IgniterCase.apply_and_reload()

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

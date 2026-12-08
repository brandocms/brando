defmodule Mix.Brando.Igniter.EncryptionSecretUpgradeTest do
  # Brando.Crypto's secret, one per site: what brando.install.secrets fills
  # in, and what an upgrade writes for a site that predates it.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1; changes the working directory
  use ExUnit.Case, async: false

  import Brando.IgniterCase.EncryptionSecret,
    only: [
      project: 0,
      project: 1,
      planned: 0,
      upgrade: 1,
      notice?: 2,
      secrets_task: 1,
      in_docker_context?: 2,
      write!: 2,
      read_config: 3
    ]

  alias Brando.IgniterCase
  alias Mix.Tasks.Brando.Install.Secrets

  @moduletag :tmp_dir

  @marker "__BRANDO_ENCRYPTION_SECRET__"
  @secret_files ~w(.envrc.prod .envrc.staging config/dev.secret.exs)
  @config_files ~w(config/config.exs config/dev.exs config/prod.exs config/runtime.exs)

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  # Other planners change these files too; this one adds nothing to them.
  defp refute_set_up(igniter) do
    refute IgniterCase.source(igniter, "config/runtime.exs") =~ "BRANDO_ENCRYPTION_SECRET"
    refute IgniterCase.source(igniter, "config/dev.exs") =~ "dev.secret.exs"
    refute Igniter.exists?(igniter, "config/dev.secret.exs")
  end

  describe "brando.install.secrets" do
    defp marked_files(dir) do
      igniter = planned()
      write!(dir, Map.new(@secret_files, &{&1, IgniterCase.source(igniter, &1)}))
    end

    defp encryption_secret(path) do
      regex =
        if path == "config/dev.secret.exs",
          do: ~r/secret: "([^"]+)"/,
          else: ~r/BRANDO_ENCRYPTION_SECRET="([^"]+)"/

      [_, value] = Regex.run(regex, File.read!(path))
      value
    end

    defp crypto_secret("config/dev.secret.exs") do
      [_, value] = Regex.run(~r/Brando\.Crypto, secret: "([^"]+)"/, File.read!("config/dev.secret.exs"))
      value
    end

    defp crypto_secret(path), do: encryption_secret(path)

    test "gives the three files one value, and each its own secret_key_base", %{tmp_dir: dir} do
      marked_files(dir)

      File.cd!(dir, fn ->
        Secrets.run(@secret_files)

        for path <- @secret_files do
          refute File.read!(path) =~ "__BRANDO_", path
          assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600, path
        end

        assert [value] = @secret_files |> Enum.map(&encryption_secret/1) |> Enum.uniq()
        assert byte_size(value) == 64

        [prod_key, staging_key] =
          for path <- ~w(.envrc.prod .envrc.staging),
              do: Regex.run(~r/SECRET_KEY_BASE="([^"]+)"/, File.read!(path)) |> List.last()

        assert prod_key != staging_key
        refute value in [prod_key, staging_key]
      end)
    end

    test "interrupted after any file, a retry gives the rest the same value", %{tmp_dir: dir} do
      for done <- 1..2 do
        marked_files(dir)

        File.cd!(dir, fn ->
          # The task filled the first `done` files, then stopped; the rerun
          # finds the others still marked.
          Secrets.run(Enum.take(@secret_files, done))
          Secrets.run(Enum.drop(@secret_files, done))

          assert [_value] = @secret_files |> Enum.map(&encryption_secret/1) |> Enum.uniq(), "after #{done}"
        end)
      end
    end

    test "a new environment file gets the value the others hold", %{tmp_dir: dir} do
      marked_files(dir)

      File.cd!(dir, fn ->
        Secrets.run(~w(config/dev.secret.exs))
        Secrets.run(~w(.envrc.staging .envrc.prod))

        assert [_value] = @secret_files |> Enum.map(&encryption_secret/1) |> Enum.uniq()
      end)
    end

    test "two files holding different values stop it, naming them", %{tmp_dir: dir} do
      marked_files(dir)

      File.cd!(dir, fn ->
        File.write!(".envrc.prod", ~s(export BRANDO_ENCRYPTION_SECRET="#{String.duplicate("p", 32)}"\n))

        File.write!(
          "config/dev.secret.exs",
          ~s(import Config\nconfig :brando, Brando.Crypto, secret: "#{String.duplicate("d", 32)}"\n)
        )

        assert_raise Mix.Error, ~r/\.envrc\.prod, config\/dev\.secret\.exs hold different Brando\.Crypto secrets/, fn ->
          Secrets.run(~w(.envrc.staging))
        end

        assert File.read!(".envrc.staging") =~ @marker
      end)
    end

    test "another setting's secret in config/dev.secret.exs is not the value", %{tmp_dir: dir} do
      marked_files(dir)

      File.cd!(dir, fn ->
        File.write!("config/dev.secret.exs", """
        import Config
        config :studio, :stripe, secret: "sk_test_abc"

        config :brando, Brando.Crypto, secret: "#{@marker}"
        """)

        Secrets.run(@secret_files)

        assert [value] = @secret_files |> Enum.map(&crypto_secret/1) |> Enum.uniq()
        assert byte_size(value) == 64
        assert File.read!("config/dev.secret.exs") =~ ~s(secret: "sk_test_abc")
      end)
    end

    test "a value it cannot use stops it before any file is written, naming the file", %{tmp_dir: dir} do
      for {path, contents} <- [
            {".envrc.prod", ~s(export BRANDO_ENCRYPTION_SECRET="too short"\n)},
            {"config/dev.secret.exs", ~s(import Config\nconfig :brando, Brando.Crypto, secret: "too short"\n)},
            {"config/dev.secret.exs", ~s[import Config\nconfig :brando, Brando.Crypto, secret: System.get_env("X")\n]},
            # Read differently by the shell than by Elixir: `$` expands in an environment file
            {"config/dev.secret.exs",
             ~s(import Config\nconfig :brando, Brando.Crypto, secret: "#{String.duplicate("d", 32)}$HOME"\n)},
            {".envrc.prod", "export BRANDO_ENCRYPTION_SECRET=#{String.duplicate("d", 32)}\\n#\n"}
          ] do
        marked_files(dir)

        File.cd!(dir, fn ->
          File.write!(path, contents)
          others = @secret_files -- [path]

          assert_raise Mix.Error, ~r/#{Regex.escape(path)}/, fn -> Secrets.run(others) end
          for other <- others, do: assert(File.read!(other) =~ @marker, other)
        end)
      end
    end

    test "writes each file through a temporary file Git and the Docker build leave out, private from the start",
         %{tmp_dir: dir} do
      igniter = planned()
      write!(dir, %{".gitignore" => IgniterCase.source(igniter, ".gitignore")})
      {_, 0} = System.cmd("git", ["init", "--quiet", dir])

      for path <- @secret_files do
        temporary = Secrets.temporary_path(path)
        assert {_, 0} = System.cmd("git", ["-C", dir, "check-ignore", "--no-index", temporary]), temporary
        refute in_docker_context?(igniter, temporary), temporary
      end

      File.cd!(dir, fn ->
        File.mkdir_p!("config")
        temporary = Secrets.temporary_path("config/dev.secret.exs")
        Secrets.create_private!(temporary)
        # Mode 0600 before anything is written to it
        assert File.read!(temporary) == ""
        assert File.stat!(temporary).mode |> Bitwise.band(0o777) == 0o600
      end)
    end
  end

  describe "an upgrade" do
    test "reads BRANDO_ENCRYPTION_SECRET in prod only when it is set, and imports config/dev.secret.exs", %{tmp_dir: dir} do
      result = upgrade(project(%{".dockerignore" => "_build\ndeps\n"}))
      assert result.issues == []

      runtime = IgniterCase.source(result, "config/runtime.exs")

      assert runtime =~
               ~r/^if config_env\(\) == :prod do\n  encryption_secret = System.get_env\("BRANDO_ENCRYPTION_SECRET", ""\)$/m

      refute runtime =~ "fetch_env!(\"BRANDO_ENCRYPTION_SECRET\")"

      write!(dir, %{"config/runtime.exs" => runtime})
      path = Path.join(dir, "config/runtime.exs")
      # A release deployed before the variable exists boots as before.
      assert read_config(path, :prod, nil) == nil
      assert read_config(path, :prod, "") == nil
      assert read_config(path, :prod, "production's secret_key_base") == "production's secret_key_base"

      assert IgniterCase.source(result, "config/dev.exs") =~ ~s|import_config("dev.secret.exs")|
      # Only production's secret_key_base is right, which the task cannot know.
      refute Igniter.exists?(result, "config/dev.secret.exs")
      assert secrets_task(result) == []

      assert IgniterCase.source(result, ".gitignore") =~ ~r{^/config/dev\.secret\.exs$}m
      assert IgniterCase.source(result, ".dockerignore") =~ ~r{^config/dev\.secret\.exs$}m
      refute in_docker_context?(result, "config/dev.secret.exs")
      assert in_docker_context?(result, "config/dev.exs")

      assert [steps] = Enum.filter(result.notices, &(&1 =~ "BRANDO_ENCRYPTION_SECRET"))
      [one, two, three] = for n <- 1..3, do: steps |> :binary.match("#{n}. ") |> elem(0)
      assert one < two and two < three
    end

    test "without a .dockerignore, writes none" do
      result = upgrade(project())
      refute Igniter.exists?(result, ".dockerignore")
    end

    test "run twice, changes nothing the second time" do
      rerun = project() |> upgrade() |> IgniterCase.apply_and_reload() |> upgrade()

      Igniter.Test.assert_unchanged(rerun, @config_files ++ ~w(.gitignore))
      refute notice?(rerun, "BRANDO_ENCRYPTION_SECRET")
    end

    test "a project that configures the secret for every environment, in any form, is not touched" do
      for files <- [
            %{"config/config.exs" => "import Config\nalias Brando.Crypto\nconfig :brando, Crypto, secret: \"x\"\n"},
            %{"config/config.exs" => "import Config\nconfig :brando, [{Brando.Crypto, secret: \"x\"}]\n"},
            %{
              "config/runtime.exs" => "import Config\nconfig :brando, Brando.Crypto, secret: System.fetch_env!(\"X\")\n",
              "config/dev.exs" => "import Config\nimport_config \"secrets/dev.exs\"\n",
              "config/secrets/dev.exs" => "import Config\nconfig :brando, Brando.Crypto, [secret: \"literal-secret\"]\n"
            }
          ] do
        result = upgrade(project(files))

        refute_set_up(result)
        refute Igniter.exists?(result, ".gitignore") and IgniterCase.source(result, ".gitignore") =~ "dev.secret.exs"
        refute notice?(result, "BRANDO_ENCRYPTION_SECRET"), inspect(files)
      end
    end

    test "each environment's lines are decided by the configuration that environment reads" do
      prod = "import Config\nconfig :brando, Brando.Crypto, secret: System.fetch_env!(\"X\")\n"

      for path <- ~w(config/prod.exs config/runtime.exs) do
        result = upgrade(project(%{path => prod}))

        refute IgniterCase.source(result, "config/runtime.exs") =~ "BRANDO_ENCRYPTION_SECRET", path
        assert IgniterCase.source(result, "config/dev.exs") =~ ~s|import_config("dev.secret.exs")|, path
        refute notice?(result, "BRANDO_ENCRYPTION_SECRET"), path
      end

      dev = "import Config\nconfig :brando, Brando.Crypto, secret: \"literal-secret\"\n"
      result = upgrade(project(%{"config/dev.exs" => dev}))

      assert IgniterCase.source(result, "config/runtime.exs") =~ ~s|System.get_env("BRANDO_ENCRYPTION_SECRET", "")|
      refute IgniterCase.source(result, "config/dev.exs") =~ "dev.secret.exs"
      assert notice?(result, "BRANDO_ENCRYPTION_SECRET")

      # The tests' own secret reaches no server and no development machine
      result = upgrade(project(%{"config/test.exs" => dev}))

      assert IgniterCase.source(result, "config/runtime.exs") =~ ~s|System.get_env("BRANDO_ENCRYPTION_SECRET", "")|
      assert IgniterCase.source(result, "config/dev.exs") =~ ~s|import_config("dev.secret.exs")|
    end

    # Written by hand from the guide before the upgrade ran: nothing reads it
    # until config/dev.exs imports it
    test "a config/dev.secret.exs that config/dev.exs does not import still gets its import" do
      secret = "import Config\nconfig :brando, Brando.Crypto, secret: \"#{String.duplicate("d", 32)}\"\n"
      result = upgrade(project(%{"config/dev.secret.exs" => secret}))

      assert IgniterCase.source(result, "config/dev.exs") =~ ~s|import_config("dev.secret.exs")|
      assert IgniterCase.source(result, "config/dev.secret.exs") == secret
    end

    test "mix brando.migrate55 writes the same" do
      result = project() |> Igniter.compose_task("brando.migrate55", [])

      assert IgniterCase.source(result, "config/runtime.exs") =~ ~s|System.get_env("BRANDO_ENCRYPTION_SECRET", "")|
      assert [_steps] = Enum.filter(result.notices, &(&1 =~ "BRANDO_ENCRYPTION_SECRET"))
    end
  end
end

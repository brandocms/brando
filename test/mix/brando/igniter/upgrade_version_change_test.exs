defmodule Mix.Brando.Igniter.UpgradeVersionChangeTest do
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Upgrade, only: [installed_version: 0]

  alias Brando.IgniterCase

  describe "on a version change, what brando.install writes today" do
    @release_tasks """
    defmodule Studio.ReleaseTasks do
      @app :studio
      def migrate, do: :ok
    end
    """

    defp version_change(files) do
      IgniterCase.phoenix_project(files: files)
      |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, ["0.54.0", installed_version()])
    end

    test "a repo without Brando's soft-delete functions gets them, and one with them is left alone" do
      result = version_change(%{})
      repo = IgniterCase.source(result, "lib/studio/repo.ex")
      assert repo =~ ~r/use Ecto.Repo[^\n]*\n\s*use Brando.SoftDelete.Repo\n/

      rerun =
        result
        |> IgniterCase.apply_and_reload()
        |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, ["0.54.0", installed_version()])

      Igniter.Test.assert_unchanged(rerun, "lib/studio/repo.ex")
    end

    test "a ReleaseTasks without resave_entries/1 gets a notice giving the function" do
      result = version_change(%{"lib/studio/release_tasks.ex" => @release_tasks})

      Igniter.Test.assert_unchanged(result, "lib/studio/release_tasks.ex")
      assert Enum.any?(result.notices, &(&1 =~ "Studio.ReleaseTasks has no resave_entries/1"))
    end

    test "ico goes into the web module's static_paths/0, once" do
      web = """
      defmodule StudioWeb do
        def static_paths, do: ~w(assets fonts images favicon.ico)
      end
      """

      result = version_change(%{"lib/studio_web.ex" => web})
      assert IgniterCase.source(result, "lib/studio_web.ex") =~ "~w(assets fonts images favicon.ico ico)"

      rerun =
        result
        |> IgniterCase.apply_and_reload()
        |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, ["0.54.0", installed_version()])

      Igniter.Test.assert_unchanged(rerun, "lib/studio_web.ex")
    end

    test "mix brando.migrate55 adds the soft-delete functions too" do
      result = IgniterCase.phoenix_project() |> Igniter.compose_task("brando.migrate55", [])

      assert IgniterCase.source(result, "lib/studio/repo.ex") =~ "use Brando.SoftDelete.Repo"
    end

    @analytics_repo """
    defmodule Studio.AnalyticsRepo do
      use Ecto.Repo, otp_app: :studio, adapter: Ecto.Adapters.Postgres
    end
    """

    @brando_config """
    import Config
    config :brando, repo_module: Studio.Repo
    """

    defp migrate55(files), do: IgniterCase.phoenix_project(files: files) |> Igniter.compose_task("brando.migrate55", [])

    test "with a second repo, Brando's configured one gets the functions and the other is left alone" do
      files = %{"lib/studio/analytics_repo.ex" => @analytics_repo, "config/brando.exs" => @brando_config}

      for result <- [migrate55(files), version_change(files)] do
        assert IgniterCase.source(result, "lib/studio/repo.ex") =~ "use Brando.SoftDelete.Repo"
        Igniter.Test.assert_unchanged(result, "lib/studio/analytics_repo.ex")
      end
    end

    test "with several repos and none configured, --repo names Brando's" do
      result =
        IgniterCase.phoenix_project(files: %{"lib/studio/analytics_repo.ex" => @analytics_repo})
        |> Igniter.compose_task("brando.migrate55", ["--repo", "Studio.Repo"])

      assert IgniterCase.source(result, "lib/studio/repo.ex") =~ "use Brando.SoftDelete.Repo"
      Igniter.Test.assert_unchanged(result, "lib/studio/analytics_repo.ex")
      refute Enum.any?(result.notices, &(&1 =~ "Could not tell which repo is Brando's"))
    end

    test "a repo under test/ does not count as a second one" do
      result = migrate55(%{"test/support/analytics_repo.ex" => @analytics_repo})

      assert IgniterCase.source(result, "lib/studio/repo.ex") =~ "use Brando.SoftDelete.Repo"
      Igniter.Test.assert_unchanged(result, "test/support/analytics_repo.ex")
    end

    test "with several repos and none configured, a notice names the line to add and where" do
      files = %{"lib/studio/analytics_repo.ex" => @analytics_repo}

      for result <- [migrate55(files), version_change(files)] do
        Igniter.Test.assert_unchanged(result, ["lib/studio/repo.ex", "lib/studio/analytics_repo.ex"])
        assert notice = Enum.find(result.notices, &(&1 =~ "Could not tell which repo is Brando's"))
        assert notice =~ "Studio.AnalyticsRepo, Studio.Repo"
        assert notice =~ "config :brando, repo_module:"
        assert notice =~ "use Brando.SoftDelete.Repo"
      end
    end

    @mix_exs """
    defmodule Studio.MixProject do
      use Mix.Project
      def project, do: [app: :studio, version: "0.1.0", deps: deps()]
      def application, do: [mod: {Studio.Application, []}]

      defp deps do
        [
          {:lazy_html, ">= 0.1.0", only: :test},
          {:brando, path: "../framework"}
        ]
      end
    end
    """

    defp rerun(result, task, argv) do
      result
      |> IgniterCase.apply_and_reload()
      |> Igniter.compose_task(task, argv)
    end

    # A 0.55 development build updated with deps.get and migrate55 kept
    # phx.new's test-only lazy_html, and did not boot (brandocms/brando#4110)
    test "phx.new's test-only lazy_html becomes a runtime dependency, once" do
      files = %{"mix.exs" => @mix_exs}

      for {result, task, argv} <- [
            {migrate55(files), "brando.migrate55", []},
            {version_change(files), Mix.Tasks.Brando.Upgrade, ["0.54.0", installed_version()]}
          ] do
        mix_exs = IgniterCase.source(result, "mix.exs")
        assert mix_exs =~ ~s({:lazy_html, ">= 0.1.0"},)
        refute mix_exs =~ "only: :test"

        Igniter.Test.assert_unchanged(rerun(result, task, argv), "mix.exs")
      end
    end

    @prod_exs """
    import Config
    config :studio, hmr: false
    """

    # Ported sites set hmr in dev.exs and prod.exs only, so :test and :e2e
    # loaded the site's assets from the Vite dev server (brandocms/brando#4111)
    defp hmr_upgrade(:migrate55, files), do: {migrate55(files), "brando.migrate55", []}

    defp hmr_upgrade(:version_change, files),
      do: {version_change(files), Mix.Tasks.Brando.Upgrade, ["0.54.0", installed_version()]}

    # One test per task and dev.exs: each runs the task twice, and four of them
    # in one test passed the 60 s limit on CI
    for {dev, dev_exs} <- [{"keeps its", "import Config\nconfig :studio, hmr: true\n"}, {"gets", "import Config\n"}],
        upgrade <- [:migrate55, :version_change] do
      test "#{upgrade}: a config.exs without hmr gets the installer's hmr: false, and dev.exs #{dev} hmr: true, once" do
        files = %{
          "config/config.exs" => "import Config\nimport_config \"\#{config_env()}.exs\"\n",
          "config/dev.exs" => unquote(dev_exs),
          "config/prod.exs" => @prod_exs
        }

        {result, task, argv} = hmr_upgrade(unquote(upgrade), files)

        assert IgniterCase.source(result, "config/config.exs") =~ "config :studio, hmr: false"
        assert IgniterCase.source(result, "config/dev.exs") =~ "config :studio, hmr: true"
        refute IgniterCase.source(result, "config/dev.exs") =~ "hmr: false"
        Igniter.Test.assert_unchanged(result, "config/prod.exs")

        Igniter.Test.assert_unchanged(rerun(result, task, argv), [
          "config/config.exs",
          "config/dev.exs",
          "config/prod.exs"
        ])
      end
    end

    test "an hmr in config.exs is the application's, whatever its value, and dev.exs is left alone" do
      for value <- [true, false] do
        files = %{
          "config/config.exs" => "import Config\nconfig :studio, hmr: #{value}\n",
          "config/dev.exs" => "import Config\n"
        }

        for result <- [migrate55(files), version_change(files)] do
          assert [_one] = Regex.scan(~r/hmr:/, IgniterCase.source(result, "config/config.exs"))
          assert IgniterCase.source(result, "config/config.exs") =~ "config :studio, hmr: #{value}"
          refute IgniterCase.source(result, "config/dev.exs") =~ "hmr"
        end
      end
    end
  end
end

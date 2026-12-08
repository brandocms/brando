defmodule Mix.Brando.Igniter.UpgradeVersionChangeConfigTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Upgrade, only: [installed_version: 0, version_change: 1, migrate55: 1]

  alias Brando.IgniterCase

  describe "on a version change, what brando.install writes today" do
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

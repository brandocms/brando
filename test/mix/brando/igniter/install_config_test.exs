defmodule Mix.Brando.Igniter.InstallConfigTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 0, project: 1, install: 1, install: 2, planned: 0]

  alias Brando.IgniterCase

  test "the tests get an Oban of their own, once, and one the application has stays" do
    igniter = planned()
    test_config = IgniterCase.source(igniter, "config/test.exs")

    assert test_config =~
             ~r/config :brando, Oban,\s+repo: Studio.Repo,\s+queues: false,\s+plugins: false,\s+testing: :inline/

    igniter = Igniter.Test.apply_igniter!(igniter)
    reloaded = Enum.reduce(Map.keys(igniter.assigns.test_files), igniter, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded)
    Igniter.Test.assert_unchanged(rerun, "config/test.exs")

    own = "import Config\nconfig :brando, Oban, repo: Studio.Repo, testing: :manual\n"
    igniter = project(%{"config/test.exs" => own}) |> install()
    test_config = IgniterCase.source(igniter, "config/test.exs")
    assert test_config =~ "testing: :manual"
    refute test_config =~ "testing: :inline"
  end

  test "conflicting scaffold files block even automatic acceptance and keep the original" do
    original = "defmodule Studio.Presence do\n def custom, do: :preserved\nend\n"
    igniter = project(%{"lib/studio/presence.ex" => original}) |> install(["--yes"])
    assert Enum.any?(igniter.issues, &String.contains?(&1, "lib/studio/presence.ex already contains different content"))
    Igniter.Test.assert_unchanged(igniter, "lib/studio/presence.ex")
  end

  test "invalid options and unsupported application supervision are blocking issues" do
    assert project() |> install(["--tenancy-mode", "single"]) |> Map.fetch!(:issues) != []

    igniter =
      project(%{
        "lib/studio/application.ex" => """
        defmodule Studio.Application do
          use Application
          def start(_type, _args), do: CustomSupervisor.start_link()
        end
        """
      })
      |> install()

    assert Enum.any?(igniter.issues, &String.contains?(&1, "children = [...]"))
  end

  test "interactive choices are opt-in and supplied answers are not requested again" do
    Mix.shell(Mix.Shell.Process)
    send(self(), {:mix_shell_input, :prompt, "guided-studio"})
    igniter = project() |> install(["--interactive", "--tenancy-mode", "single", "--domain", "studio.example"])
    assert igniter.issues == []
    assert_received {:mix_shell, :prompt, ["+ Site key [studio]"]}
    refute_received {:mix_shell, :prompt, _}
    assert IgniterCase.source(igniter, "config/brando.exs") =~ ~s(site_key: "guided-studio")
  end

  test "explicit tenancy changes update existing base config and remove a stale site key" do
    for config <- [
          ~s(config :brando, tenancy_mode: :single, site_key: "old-site"),
          ~s(config :brando, :tenancy_mode, :single\nconfig :brando, :site_key, "old-site")
        ] do
      result = project(%{"config/config.exs" => "import Config\n" <> config}) |> install(["--tenancy-mode", "none"])
      assert result.issues == []
      assert {:ok, _, %{mode: :none, site_key: nil}} = Mix.Brando.Igniter.Install.Configuration.existing_tenancy(result)
      refute IgniterCase.source(result, "config/config.exs") =~ "old-site"
      rerun = install(result)
      assert rerun.issues == []
    end
  end

  test "conflicting or dynamic tenancy configuration is rejected without choosing a value" do
    for config <- [
          ~s|config :brando, tenancy_mode: System.get_env("TENANCY")|,
          ~s(config :brando, tenancy_mode: :single\nconfig :brando, tenancy_mode: :multi)
        ] do
      result = project(%{"config/config.exs" => "import Config\n" <> config}) |> install()
      assert Enum.any?(result.issues, &String.contains?(&1, "unambiguously"))
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "the formatter imports Brando's, which keeps Blueprint DSL calls without parentheses" do
    for {formatter, expected} <- [
          {~s([import_deps: [:ecto, :phoenix], inputs: ["*.{ex,exs}"]]), [:brando, :ecto, :phoenix]},
          {~s([inputs: ["*.{ex,exs}"]]), [:brando]}
        ] do
      igniter = install(project(%{".formatter.exs" => formatter}))
      assert igniter.issues == []
      {options, _} = Code.eval_string(IgniterCase.source(igniter, ".formatter.exs"))
      assert options[:import_deps] == expected
      assert options[:inputs] == ["*.{ex,exs}"]
    end
  end
end

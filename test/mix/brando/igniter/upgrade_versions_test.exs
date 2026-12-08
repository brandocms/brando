defmodule Mix.Brando.Igniter.UpgradeVersionsTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Upgrade, only: [installed_version: 0]

  alias Brando.IgniterCase
  alias Mix.Brando.Igniter.Upgrade

  # Runs the hook the way mix igniter.upgrade does, through Igniter's dispatcher.
  defp dispatch(from, to) do
    project = IgniterCase.phoenix_project()

    %{project | args: %Igniter.Mix.Task.Args{positional: %{packages: ["brando:#{from}:#{to}"]}, argv_flags: []}}
    |> Igniter.CopiedTasks.do_apply_upgrades()
  end

  # Runs the hook the way mix igniter.upgrade brando does: Igniter.Upgrades
  # parses the lock versions into %Version{} structs (nil FROM for a newly added
  # dependency) and composes the package's upgrade task with them.
  defp upgrade_with_versions(from, to) do
    project = IgniterCase.phoenix_project()
    task = Mix.Task.get("brando.upgrade")

    Igniter.compose_task(project, task, [from && Version.parse!(from), Version.parse!(to)] ++ project.args.argv_flags)
  end

  test "version hook composes through Igniter's actual apply-upgrades dispatcher" do
    result = dispatch(installed_version(), installed_version())

    assert result.issues == []
    assert Enum.any?(result.notices, &String.contains?(&1, "already at"))
    Igniter.Test.assert_unchanged(result)
  end

  describe "compare_versions/2" do
    test "a dev prerelease precedes the other prereleases and the release of the same version" do
      assert Upgrade.compare_versions("0.55.0-dev", "0.55.0-beta.0") == :lt
      assert Upgrade.compare_versions("0.55.0-dev", "0.55.0-rc.1") == :lt
      assert Upgrade.compare_versions("0.55.0-dev", "0.55.0") == :lt
      assert Upgrade.compare_versions("0.55.0-beta.0", "0.55.0-dev") == :gt
      assert Upgrade.compare_versions("0.55.0", "0.55.0-dev") == :gt
      assert Upgrade.compare_versions("0.55.0-dev", "0.55.0-dev") == :eq
    end

    test "other versions keep semantic versioning order" do
      assert Upgrade.compare_versions("0.55.0-beta.1", "0.55.0-beta.0") == :gt
      assert Upgrade.compare_versions("0.55.0-beta.0", "0.55.0-beta.0") == :eq
      assert Upgrade.compare_versions("0.56.0-dev", "0.55.0-beta.0") == :gt
      assert Upgrade.compare_versions("0.56.0-dev", "0.55.0") == :gt
      assert Upgrade.compare_versions("0.54.0-beta.0", "0.55.0-dev") == :lt
      assert Upgrade.compare_versions(Version.parse!("0.55.1-dev"), Version.parse!("0.55.0")) == :gt
    end
  end

  test "dev to prerelease and dev to release upgrades pass the dispatcher without a recipe" do
    for to <- ["0.54.0-beta.0", "0.54.0"] do
      result = dispatch("0.54.0-dev", to)

      assert result.issues == []
      assert Enum.any?(result.notices, &String.contains?(&1, "missing framework migrations"))
      refute Enum.any?(result.notices, &String.contains?(&1, "Brando 0.55 source migration prepared"))
    end
  end

  test "a 0.54 prerelease is at or above the oldest supported source and crosses into 0.55 once" do
    result = dispatch("0.54.0-beta.0", installed_version())

    assert result.issues == []
    assert Enum.count(result.notices, &String.contains?(&1, "Brando 0.55 source migration prepared")) == 1
  end

  test "a 0.55 dev source passes the downgrade guard towards a 0.55 prerelease or release" do
    installed = installed_version()

    for to <- ["0.55.0-beta.0", "0.55.0"] do
      result = dispatch("0.55.0-dev", to)

      refute Enum.any?(result.issues, &String.contains?(&1, "downgrades"))

      if Upgrade.compare_versions(to, installed) == :gt do
        # Until the dependency itself is at the target, the hook refuses.
        assert [issue] = result.issues
        assert issue =~ "The loaded Brando version is #{installed}; cannot apply source upgrades for #{to}."
        Igniter.Test.assert_unchanged(result)
      else
        assert result.issues == []
        refute Enum.any?(result.notices, &String.contains?(&1, "Brando 0.55 source migration prepared"))
      end
    end
  end

  test "downgrades between prereleases and versions are rejected" do
    for {from, to} <- [
          {"0.55.0-beta.0", "0.55.0-dev"},
          {"0.55.0", "0.55.0-dev"},
          {"0.55.0-beta.1", "0.55.0-beta.0"},
          {"0.56.0-dev", "0.55.0-beta.0"},
          {"0.56.0-dev", "0.55.0-dev"}
        ] do
      result = dispatch(from, to)

      assert Enum.any?(result.issues, &String.contains?(&1, "downgrades are not supported")), "#{from} -> #{to}"
      assert result.tasks == []
      Igniter.Test.assert_unchanged(result)
    end
  end

  describe "with the Version structs mix igniter.upgrade passes" do
    test "a dev to prerelease or release upgrade of the same version plans without a recipe" do
      for to <- ["0.54.0-beta.0", "0.54.0"] do
        result = upgrade_with_versions("0.54.0-dev", to)

        assert result.issues == []
        assert Enum.any?(result.notices, &String.contains?(&1, "missing framework migrations"))
        refute Enum.any?(result.notices, &String.contains?(&1, "Brando 0.55 source migration prepared"))
      end
    end

    test "a 0.54 source crosses into 0.55 once" do
      result = upgrade_with_versions("0.54.0-beta.0", installed_version())

      assert result.issues == []
      assert Enum.count(result.notices, &String.contains?(&1, "Brando 0.55 source migration prepared")) == 1
    end

    test "downgrades are rejected" do
      for {from, to} <- [{"0.55.0-beta.0", "0.55.0-dev"}, {"0.55.0", "0.55.0-dev"}] do
        result = upgrade_with_versions(from, to)

        assert Enum.any?(result.issues, &String.contains?(&1, "downgrades are not supported")), "#{from} -> #{to}"
        assert result.tasks == []
        Igniter.Test.assert_unchanged(result)
      end
    end

    test "a newly added dependency has no FROM and plans no changes" do
      result = upgrade_with_versions(nil, installed_version())

      assert [issue] = result.issues
      assert issue =~ "Versioned upgrades require FROM TO arguments"
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "invalid versions, unsupported older source and downgrades do not plan changes" do
    for args <- [[], ["invalid", "0.54.0"], ["0.54.0", "0.53.0"], ["0.53.0", "0.54.0-dev"], ["0.54.0-dev", "9.0.0"]] do
      result = IgniterCase.phoenix_project() |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, args)
      assert result.issues != []
      assert result.tasks == []
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "a 0.54 to 0.55 upgrade composes the brando.migrate55 recipe before planning migrations" do
    installed = Application.spec(:brando, :vsn) |> to_string() |> Version.parse!()
    result = IgniterCase.phoenix_project() |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, ["0.54.0", "0.55.0-dev"])

    if installed.minor >= 55 do
      assert result.issues == []
      assert Enum.any?(result.notices, &String.contains?(&1, "Brando 0.55 source migration prepared"))
      assert Enum.any?(result.notices, &String.contains?(&1, "missing framework migrations"))
    else
      # Until the dependency itself is 0.55, the hook must refuse rather than
      # apply a recipe for a version that is not loaded.
      assert Enum.any?(result.issues, &String.contains?(&1, "cannot apply source upgrades for 0.55.0-dev"))
      Igniter.Test.assert_unchanged(result)
    end
  end
end

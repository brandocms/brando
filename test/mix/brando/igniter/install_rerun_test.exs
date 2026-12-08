defmodule Mix.Brando.Igniter.InstallRerunTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 1, install: 1, install: 2, planned: 0, planned: 1]

  alias Brando.IgniterCase

  test "a rerun keeps the site's europa.json5, an earlier template's or edited, and adds the example beside it" do
    example = File.read!("priv/templates/brando.install/assets/frontend/europa.example.json5")
    edited = String.replace(example, "{", "{\n  // the site's own palette", global: false)
    applied = planned() |> Igniter.Test.apply_igniter!()

    for theme <- [example, edited] do
      earlier =
        applied
        |> Igniter.update_file("assets/frontend/europa.json5", &Rewrite.Source.update(&1, :content, theme))
        |> Igniter.rm("assets/frontend/europa.example.json5")
        |> Igniter.Test.apply_igniter!()

      reloaded = Enum.reduce(Map.keys(earlier.assigns.test_files), earlier, &Igniter.include_existing_file(&2, &1))
      rerun = install(reloaded, ["--ai"])
      assert rerun.issues == []
      Igniter.Test.assert_unchanged(rerun, "assets/frontend/europa.json5")
      assert IgniterCase.source(rerun, "assets/frontend/europa.example.json5") == example
    end
  end

  test "an applied install can be rerun with no changes or duplicate initialization" do
    igniter = planned(["--tenancy-mode", "single", "--site-key", "studio"]) |> Igniter.Test.apply_igniter!()
    reloaded = Enum.reduce(Map.keys(igniter.assigns.test_files), igniter, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded)
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
    assert IgniterCase.source(rerun, "config/brando.exs") =~ "tenancy_mode: :single"
  end

  test "historical migration timestamps and edits are preserved and new files follow them" do
    name = "brando_170_add_authorization_groups.exs"
    historical = "priv/repo/migrations/20300101000000_#{name}"

    original =
      "# Historical migration customization\ndefmodule Existing.HistoricalMigration do\n use Ecto.Migration\n def change, do: :ok\nend"

    result = project(%{historical => original}) |> install()
    assert result.issues == []
    Igniter.Test.assert_unchanged(result, historical)
    matching = result.rewrite.sources |> Map.keys() |> Enum.filter(&String.ends_with?(&1, name))
    assert matching == [historical]
    versions = result.rewrite.sources |> Map.keys() |> Enum.filter(&String.starts_with?(&1, "priv/repo/migrations/"))
    assert Enum.all?(versions, &(Path.basename(&1) >= "20300101000000"))
  end
end

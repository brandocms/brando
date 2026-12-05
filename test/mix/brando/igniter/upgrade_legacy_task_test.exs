defmodule Mix.Brando.Igniter.UpgradeLegacyTaskTest do
  use ExUnit.Case, async: false

  alias Brando.IgniterCase
  alias Brando.Migration.TemplateDrift

  @legacy_path "lib/mix/brando.upgrade.ex"
  @archive "priv/brando/legacy_tasks/brando.upgrade.ex.disabled"

  @legacy_templates "priv/templates/brando.migrate/legacy_upgrade_tasks"

  defp legacy(version \\ "0.55-dev") do
    File.read!(Application.app_dir(:brando, [@legacy_templates, "brando.upgrade.#{version}.ex"]))
  end

  test "recognized legacy source is archived with its comments before releasing the task name" do
    contents = "# My historical installer\n" <> legacy()

    result =
      IgniterCase.phoenix_project(files: %{@legacy_path => contents})
      |> Igniter.compose_task("brando.upgrade.prepare", [])

    assert result.issues == []
    assert IgniterCase.source(result, @archive) == contents
    Igniter.Test.assert_rms(result, @legacy_path)
    assert result.tasks == []
    applied = IgniterCase.apply_and_reload(result)
    rerun = Igniter.compose_task(applied, "brando.upgrade.prepare", [])
    assert rerun.issues == []
    assert rerun.rms == []
    Igniter.Test.assert_unchanged(rerun)
  end

  test "the task installed by Brando 0.54 is recognized and archived" do
    result =
      IgniterCase.phoenix_project(files: %{@legacy_path => legacy("0.54")})
      |> Igniter.compose_task("brando.upgrade.prepare", [])

    assert result.issues == []
    Igniter.Test.assert_rms(result, @legacy_path)
    assert IgniterCase.source(result, @archive) == legacy("0.54")
  end

  test "the legacy task is found by its content wherever it lives under lib/" do
    path = "lib/legacy_app/tasks/upgrade.ex"

    result =
      IgniterCase.phoenix_project(files: %{path => legacy("0.54")})
      |> Igniter.compose_task("brando.upgrade.prepare", [])

    assert result.issues == []
    Igniter.Test.assert_rms(result, path)
    assert IgniterCase.source(result, @archive) == legacy("0.54")
  end

  test "the installer no longer ships a consumer-owned upgrade task" do
    refute Enum.any?(Mix.Brando.Install.Templates.manifest(), fn {_format, _source, target} ->
             target == "lib/mix/brando.upgrade.ex"
           end)
  end

  test "customized legacy tasks and archive collisions block removal even with yes" do
    for files <- [
          %{@legacy_path => String.replace(legacy(), "def run(_argv) do", "def run(_argv) do\n IO.puts(\"custom\")")},
          %{@legacy_path => legacy(), @archive => "# previous archive"}
        ] do
      result = IgniterCase.phoenix_project(files: files) |> Igniter.compose_task("brando.upgrade.prepare", ["--yes"])
      assert result.issues != []
      assert result.rms == []
      Igniter.Test.assert_unchanged(result, @legacy_path)
    end
  end

  test "versioned composition detects a consumer-owned task before planning upgrades" do
    result =
      IgniterCase.phoenix_project(files: %{@legacy_path => legacy()})
      |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, ["0.54.0-dev", "0.54.0-dev"])

    assert Enum.any?(result.issues, &String.contains?(&1, "brando.upgrade.prepare"))
    Igniter.Test.assert_unchanged(result)
  end

  test "framework migration templates have one number each" do
    # A fresh install times each template by its number, so two sharing one
    # are copied with the same version, which Ecto refuses to run.
    numbers =
      [:code.priv_dir(:brando), "templates/brando.upgrade/migrations/brando_*.exs"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.map(fn path ->
        path |> Path.basename() |> then(&Regex.run(~r/^brando_(\d+)_/, &1, capture: :all_but_first))
      end)

    assert numbers -- Enum.uniq(numbers) == []
  end

  test "the templates' formatter is not taken for a template" do
    assert File.exists?(Path.join(TemplateDrift.templates_dir(), ".formatter.exs"))
    refute Enum.any?(Mix.Brando.Install.Templates.manifest(), fn {_, source, _} -> source =~ ".formatter.exs" end)
  end

  test "framework migration command preserves historical files and does not recreate baseline tables" do
    historical = "priv/repo/migrations/20100101000000_brando_01_set_image_as_jsonb.exs"
    content = "# Historical customized migration\n"

    result =
      IgniterCase.phoenix_project(files: %{historical => content})
      |> Igniter.compose_task("brando.gen.migrations", [])

    assert result.issues == []
    assert result.tasks == []
    Igniter.Test.assert_unchanged(result, historical)
    paths = Map.keys(result.rewrite.sources)
    assert Enum.count(paths, &String.ends_with?(&1, "_brando_01_set_image_as_jsonb.exs")) == 1
    assert Enum.any?(paths, &String.ends_with?(&1, "_brando_170_add_authorization_groups.exs"))
    refute Enum.any?(paths, &String.ends_with?(&1, "_create_users.exs"))
    applied = IgniterCase.apply_and_reload(result)
    rerun = Igniter.compose_task(applied, "brando.gen.migrations", [])
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
  end

  defp migration_template(name),
    do: File.read!(Path.join([:code.priv_dir(:brando), "templates/brando.upgrade/migrations", name]))

  @outdated "priv/repo/migrations/20100101000053_brando_53_convert_fragments_data_to_jsonb_rerun_module_renaming.exs"
  @current "priv/repo/migrations/20100101000102_brando_102_remove_legacy_entries_fields.exs"

  # A copy whose code differs from its template, and one that differs only in
  # formatting and comments
  defp copies do
    outdated =
      "brando_53_convert_fragments_data_to_jsonb_rerun_module_renaming.exs"
      |> migration_template()
      |> String.replace("Brando.Pages.Fragment\n", "Brando.Pages.Fragment,\n            MyApp.Projects.Project\n")

    current =
      "# Our copy\n" <>
        String.replace(migration_template("brando_102_remove_legacy_entries_fields.exs"), "\n\n", "\n")

    %{@outdated => outdated, @current => current}
  end

  test "framework migration command leaves existing copies alone without --refresh" do
    files = copies()

    result =
      IgniterCase.phoenix_project(files: files)
      |> Igniter.compose_task("brando.gen.migrations", [])

    assert result.issues == []
    Igniter.Test.assert_unchanged(result, [@outdated, @current])
    assert Enum.any?(result.notices, &String.contains?(&1, "mix brando.gen.migrations --refresh"))
  end

  test "framework migration command with --refresh rewrites only the copies whose code differs" do
    template = migration_template("brando_53_convert_fragments_data_to_jsonb_rerun_module_renaming.exs")

    result =
      IgniterCase.phoenix_project(files: copies())
      |> Igniter.compose_task("brando.gen.migrations", ["--refresh"])

    assert result.issues == []
    Igniter.Test.assert_unchanged(result, @current)
    assert Code.string_to_quoted!(IgniterCase.source(result, @outdated)) == Code.string_to_quoted!(template)
    paths = Map.keys(result.rewrite.sources)

    assert Enum.count(
             paths,
             &String.ends_with?(&1, "_brando_53_convert_fragments_data_to_jsonb_rerun_module_renaming.exs")
           ) == 1

    applied = IgniterCase.apply_and_reload(result)
    rerun = Igniter.compose_task(applied, "brando.gen.migrations", ["--refresh"])
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
  end

  test "the copies the doctor and mix brando.migrations.check name are the ones --refresh rewrites" do
    tmp = Path.join(System.tmp_dir!(), "brando_refresh_drift_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(tmp) end)

    unformatted = "priv/repo/migrations/20260101000404_brando_244_add_fragment_alternates.exs"
    [unformatted_text | _] = Brando.MigrationTemplates.unformatted_244()
    files = Map.put(copies(), unformatted, unformatted_text)

    write = fn sources ->
      for {path, contents} <- sources, do: File.write!(Path.join(tmp, Path.basename(path)), contents)
    end

    File.mkdir_p!(tmp)
    write.(files)
    versions = MapSet.new(files, fn {path, _} -> path |> Path.basename() |> Integer.parse() |> elem(0) end)

    listed = for {:outdated, path, _template} <- TemplateDrift.ran(tmp, versions), do: Path.basename(path)

    result =
      IgniterCase.phoenix_project(files: files)
      |> Igniter.compose_task("brando.gen.migrations", ["--refresh"])

    assert result.issues == []
    refreshed = Map.new(files, fn {path, _} -> {path, IgniterCase.source(result, path)} end)
    rewritten = for {path, contents} <- refreshed, contents != files[path], do: Path.basename(path)

    assert listed != []
    assert Enum.sort(listed) == Enum.sort(rewritten)

    write.(refreshed)
    assert TemplateDrift.ran(tmp, versions) == []
    assert TemplateDrift.check(tmp, versions) == []
  end

  test "an upgrade migration template is copied as it is, so the checks compare copies with the templates' files" do
    project = %{otp_app: :my_app, app_module: MyApp, web_module: MyAppWeb, admin_module: MyAppAdmin}

    for path <- Path.wildcard(Path.join(TemplateDrift.templates_dir(), "brando_*.exs")) do
      rendered = Mix.Brando.Igniter.Install.render(:eex, "../brando.upgrade/migrations/#{Path.basename(path)}", project)
      assert rendered == File.read!(path), "#{Path.basename(path)} is rendered differently from its file"
    end
  end

  test "framework migration command with --refresh leaves a copy made before the templates were formatted" do
    path = "priv/repo/migrations/20260101000404_brando_244_add_fragment_alternates.exs"

    for text <- Brando.MigrationTemplates.unformatted_244() do
      result =
        IgniterCase.phoenix_project(files: %{path => text})
        |> Igniter.compose_task("brando.gen.migrations", ["--refresh"])

      assert result.issues == []
      Igniter.Test.assert_unchanged(result, path)
    end
  end

  test "framework migration command copies tenant migrations only when tenancy is on" do
    tenant_migration? = fn result ->
      result.rewrite.sources |> Map.keys() |> Enum.any?(&String.starts_with?(&1, "priv/repo/tenant_migrations/"))
    end

    classic = IgniterCase.phoenix_project() |> Igniter.compose_task("brando.gen.migrations", [])
    assert classic.issues == []
    refute tenant_migration?.(classic)

    for mode <- [:none, :single] do
      config = "import Config\nconfig :brando, tenancy_mode: #{inspect(mode)}\n"

      result =
        IgniterCase.phoenix_project(files: %{"config/brando.exs" => config})
        |> Igniter.compose_task("brando.gen.migrations", [])

      assert result.issues == []
      assert tenant_migration?.(result) == (mode == :single)
    end
  end
end

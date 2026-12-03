defmodule Mix.Brando.Igniter.UpgradeTest do
  use ExUnit.Case, async: false

  alias Brando.IgniterCase
  alias Brando.Migration.TemplateDrift
  alias Mix.Brando.Igniter.Upgrade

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

  defp installed_version, do: Application.spec(:brando, :vsn) |> to_string()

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

  test "versioned composition detects a consumer-owned task before planning upgrades" do
    result =
      IgniterCase.phoenix_project(files: %{@legacy_path => legacy()})
      |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, ["0.54.0-dev", "0.54.0-dev"])

    assert Enum.any?(result.issues, &String.contains?(&1, "brando.upgrade.prepare"))
    Igniter.Test.assert_unchanged(result)
  end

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

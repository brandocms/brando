defmodule Mix.Brando.Igniter.AssetsTest do
  # Not async: changes the working directory and sets environment variables
  use ExUnit.Case, async: false

  alias Brando.IgniterCase
  alias Mix.Brando.Install.Templates
  alias Mix.Tasks.Brando.Assets.Copy

  test "binary copies are scheduled, preserve bytes on disk, and never replace a changed target" do
    igniter = IgniterCase.phoenix_project() |> Igniter.compose_task(Mix.Tasks.Brando.Gen.Frontend, [])
    assert igniter.issues == []

    {"brando.assets.copy", [target, digest]} =
      Enum.find(igniter.tasks, fn {_, [target, _]} -> target == "assets/frontend/public/favicon.ico" end)

    refute Rewrite.has_source?(igniter.rewrite, target)
    refute Map.has_key?(igniter.assigns.test_files, target)

    directory = Path.join(System.tmp_dir!(), "brando-binary-assets-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)

    try do
      File.cd!(directory, fn ->
        # Inspecting/cancelling the plan did not copy anything. Only acceptance
        # runs this task; the digest and target are checked again at that boundary.
        refute File.exists?(target)
        Copy.run([target, digest])
        assert File.read!(target) == Templates.contents(:copy, target)
        Copy.run([target, digest])
        assert File.read!(target) == Templates.contents(:copy, target)
        File.write!(target, "custom icon")
        assert_raise Mix.Error, ~r/refusing to overwrite/, fn -> Copy.run([target, digest]) end
        assert File.read!(target) == "custom icon"
        assert Path.wildcard(target <> ".brando-*") == []
      end)
    after
      File.rm_rf!(directory)
    end
  end

  test "the copier rejects an unknown path or stale source digest" do
    assert_raise Mix.Error, ~r/Unknown Brando binary asset/, fn -> Copy.run(["../outside.ico", "unused"]) end

    assert_raise Mix.Error, ~r/changed since planning/, fn ->
      Copy.run(["assets/frontend/public/favicon.ico", "stale"])
    end
  end

  test "asset generators preserve custom package scripts and Yalc dependency selections" do
    package =
      ~s({"scripts":{"dev":"vite --host"},"dependencies":{"@brandocms/brandojs":"link:../../../assets","custom-library":"^1.0"}})

    igniter = IgniterCase.phoenix_project(files: %{"assets/backend/package.json" => package})
    plan = Igniter.compose_task(igniter, Mix.Tasks.Brando.Gen.Backend, [])
    assert plan.issues == []
    package = plan |> IgniterCase.source("assets/backend/package.json") |> Jason.decode!()
    assert package["scripts"]["dev"] == "vite --host"
    assert package["scripts"]["build"] == "vite build"
    assert package["dependencies"]["@brandocms/brandojs"] == "link:../../../assets"
    assert package["dependencies"]["custom-library"] == "^1.0"
    assert package["devDependencies"]["vite"]
    assert Enum.all?(plan.tasks, fn {task, _args} -> task == "brando.assets.copy" end)
  end

  # pnpm edits it too, writing the exemptions `minimumReleaseAge` asks for
  test "generating keeps an existing pnpm-workspace.yaml, and names a package.json pnpm field pnpm ignores" do
    own = "allowBuilds:\n  esbuild: true\nminimumReleaseAgeExclude:\n  - '@brandocms/*'\n  - vite@8.4.0\n"

    package =
      ~s({"dependencies":{"@brandocms/brandojs":"link:../../../assets"},"pnpm":{"onlyBuiltDependencies":["esbuild"]}})

    plan =
      IgniterCase.phoenix_project(
        files: %{"assets/backend/pnpm-workspace.yaml" => own, "assets/backend/package.json" => package}
      )
      |> Igniter.compose_task(Mix.Tasks.Brando.Gen.Backend, [])

    assert plan.issues == []
    Igniter.Test.assert_unchanged(plan, "assets/backend/pnpm-workspace.yaml")
    assert Enum.any?(plan.notices, &(&1 =~ "onlyBuiltDependencies" and &1 =~ "assets/backend/pnpm-workspace.yaml"))
    # It has what the admin needs
    refute Enum.any?(plan.notices, &(&1 =~ "is your own"))

    # One that lacks it is kept too, and named
    plan =
      IgniterCase.phoenix_project(files: %{"assets/backend/pnpm-workspace.yaml" => "packages: []\n"})
      |> Igniter.compose_task(Mix.Tasks.Brando.Gen.Backend, [])

    assert plan.issues == []
    Igniter.Test.assert_unchanged(plan, "assets/backend/pnpm-workspace.yaml")
    assert Enum.any?(plan.notices, &(&1 =~ "is your own" and &1 =~ "'esbuild': true"))
  end

  defp generate_backend(igniter, version) do
    igniter |> Igniter.assign(:brando_version, version) |> Igniter.compose_task(Mix.Tasks.Brando.Gen.Backend, [])
  end

  test "a generated admin takes BrandoJS from Brando's spec: npm for a release, Yalc for a -dev version" do
    project = IgniterCase.phoenix_project(without: ["assets/backend/package.json"])
    template = Templates.contents(:copy, "assets/backend/package.json")
    # The template pins Brando's version; only the BrandoJS spec differs from it.
    assert Jason.decode!(template)["dependencies"]["@brandocms/brandojs"] == Brando.version()

    for {version, spec} <- [{"0.55.0", "0.55.0"}, {"0.56.0-dev", "file:.yalc/@brandocms/brandojs"}] do
      plan = generate_backend(project, version)
      assert plan.issues == []
      package = plan |> IgniterCase.source("assets/backend/package.json") |> Jason.decode!()

      assert package["dependencies"]["@brandocms/brandojs"] == spec
      assert package == template |> Jason.decode!() |> put_in(["dependencies", "@brandocms/brandojs"], spec)
    end

    # Without an assigned version the generator pairs with this Brando.
    plan = Igniter.compose_task(project, Mix.Tasks.Brando.Gen.Backend, [])
    package = plan |> IgniterCase.source("assets/backend/package.json") |> Jason.decode!()
    assert package["dependencies"]["@brandocms/brandojs"] == Mix.Brando.BrandoJS.spec()
  end

  test "generating into an existing admin keeps its BrandoJS source, in the section that declares it" do
    yalc = ~s({"dependencies":{"@brandocms/brandojs":"file:.yalc/@brandocms/brandojs"}})
    plan = IgniterCase.phoenix_project(files: %{"assets/backend/package.json" => yalc}) |> generate_backend("0.55.0")
    package = plan |> IgniterCase.source("assets/backend/package.json") |> Jason.decode!()
    assert package["dependencies"]["@brandocms/brandojs"] == "file:.yalc/@brandocms/brandojs"

    dev = ~s({"devDependencies":{"@brandocms/brandojs":"link:../../brando/assets"}})
    plan = IgniterCase.phoenix_project(files: %{"assets/backend/package.json" => dev}) |> generate_backend("0.55.0")
    package = plan |> IgniterCase.source("assets/backend/package.json") |> Jason.decode!()
    assert package["devDependencies"]["@brandocms/brandojs"] == "link:../../brando/assets"
    refute Map.has_key?(package["dependencies"], "@brandocms/brandojs")
  end

  describe "brando.gen.backend --upgrade" do
    # A 0.54 site's admin as a production site had it: yarn, Vite 5, Svelte 4.
    @old_package ~s({
      "name": "backend",
      "version": "0.0.0",
      "type": "module",
      "scripts": {"dev": "vite --host", "build": "vite build", "serve": "vite preview"},
      "dependencies": {
        "@brandocms/brandojs": "file:.yalc/@brandocms/brandojs",
        "@brandocms/jupiter": "^3.47.0",
        "site-widget": "^2.0.0"
      },
      "devDependencies": {
        "@brandocms/europacss": "^0.13.1",
        "@sveltejs/vite-plugin-svelte": "3.0.2",
        "autoprefixer": "^10.4.19",
        "svelte": "^4.2.12",
        "svelte-preprocess": "^5.1.3",
        "vite": "^5.2.7"
      }
    })

    @custom_css "/* the site's own admin styles */\n@import '@brandocms/brandojs/css/app.css';\n"

    defp old_backend(extra \\ %{}) do
      %{
        "assets/backend/package.json" => @old_package,
        "assets/backend/vite.config.js" => "export default { build: { rollupOptions: {} } }\n",
        "assets/backend/svelte.config.cjs" => "module.exports = {}\n",
        "assets/backend/yarn.lock" => "# yarn lockfile v1\n",
        "assets/backend/css/app.css" => @custom_css,
        "Dockerfile" => File.read!("test/fixtures/backend_054/Dockerfile")
      }
      |> Map.merge(extra)
    end

    defp upgrade(files, version \\ nil) do
      igniter = IgniterCase.phoenix_project(files: files)
      igniter = if version, do: Igniter.assign(igniter, :brando_version, version), else: igniter
      Igniter.compose_task(igniter, Mix.Tasks.Brando.Gen.Backend, ["--upgrade"])
    end

    defp upgraded_package(plan), do: plan |> IgniterCase.source("assets/backend/package.json") |> Jason.decode!()

    defp template(path), do: Templates.contents(:copy, path)

    test "moves package versions, Vite config and lockfile to the template and keeps the site's own" do
      plan = upgrade(old_backend())
      assert plan.issues == []

      source = IgniterCase.source(plan, "assets/backend/package.json")
      package = Jason.decode!(source)
      wanted = template("assets/backend/package.json") |> Jason.decode!()

      # The file's own key order is kept, and new keys follow the template's.
      keys = Jason.decode!(source, objects: :ordered_objects).values |> Enum.map(&elem(&1, 0))
      assert Enum.take(keys, 6) == ~w(name version type scripts dependencies devDependencies)
      assert Enum.drop(keys, 6) == ~w(engines packageManager)

      # Nested objects keep their order too.
      ordered = Jason.decode!(source, objects: :ordered_objects)
      assert Enum.map(ordered["scripts"].values, &elem(&1, 0)) == ~w(dev build serve)

      assert Enum.map(ordered["dependencies"].values, &elem(&1, 0)) ==
               ~w(@brandocms/brandojs @brandocms/jupiter site-widget)

      assert package["devDependencies"]["vite"] == wanted["devDependencies"]["vite"]
      assert package["devDependencies"]["svelte"] == wanted["devDependencies"]["svelte"]
      assert package["dependencies"]["@brandocms/jupiter"] == wanted["dependencies"]["@brandocms/jupiter"]
      refute Map.has_key?(package["devDependencies"], "svelte-preprocess")
      assert package["packageManager"] == wanted["packageManager"]
      assert package["engines"] == wanted["engines"]
      # pnpm's settings are in pnpm-workspace.yaml, the template's
      refute Map.has_key?(package, "pnpm")

      assert IgniterCase.source(plan, "assets/backend/pnpm-workspace.yaml") ==
               template("assets/backend/pnpm-workspace.yaml")

      refute Enum.any?(plan.notices, &(&1 =~ "minimumReleaseAgeExclude"))

      assert package["dependencies"]["@brandocms/brandojs"] == "file:.yalc/@brandocms/brandojs"
      assert package["dependencies"]["site-widget"] == "^2.0.0"
      assert package["scripts"]["dev"] == "vite --host"

      # The legacy EuropaCSS PostCSS build gives way to the native compiler's Vite plugin.
      refute Map.has_key?(package["devDependencies"], "@brandocms/europacss")
      refute Map.has_key?(package["devDependencies"], "autoprefixer")

      # Both EuropaCSS packages at the template's exact npm version, the CLI
      # for `pnpm exec europa`.
      for name <- ~w(@brandocms/europacss-cli @brandocms/vite-plugin-europacss) do
        assert package["devDependencies"][name] == wanted["devDependencies"][name]
        assert package["devDependencies"][name] =~ ~r/^\d+\.\d+\.\d+/
      end

      assert IgniterCase.source(plan, "assets/backend/vite.config.js") == template("assets/backend/vite.config.js")
      Igniter.Test.assert_rms(plan, ["assets/backend/svelte.config.cjs", "assets/backend/yarn.lock"])

      # Files the old backend lacked are created, the EuropaCSS config among them.
      assert IgniterCase.source(plan, "assets/backend/europa.json5") == template("assets/backend/europa.json5")
      # Its stylesheet keeps importing BrandoJS's: the Vite plugin resolves package imports.
      Igniter.Test.assert_unchanged(plan, "assets/backend/css/app.css")
    end

    # pnpm 11 stopped reading package.json's `pnpm` field
    test "moves the site's pnpm settings beside the template's, names one with no place, and moves nothing twice" do
      package =
        @old_package
        |> Jason.decode!()
        |> Map.put("pnpm", %{
          # Keeps CodeMirror to one copy of @codemirror/language
          "overrides" => %{"@codemirror/language" => "6.12.4"},
          "onlyBuiltDependencies" => ["esbuild", "sharp"],
          "ignoredBuiltDependencies" => ["core-js"],
          "patchedDependencies" => %{"vite" => "patches/vite.patch"},
          "onlyBuiltDependenciesFile" => "builds.json"
        })
        |> Jason.encode!(pretty: true)

      plan = upgrade(old_backend(%{"assets/backend/package.json" => package}))
      assert plan.issues == []

      # The template's settings stay, the site's join them
      workspace = IgniterCase.source(plan, "assets/backend/pnpm-workspace.yaml")

      assert workspace ==
               String.replace(
                 template("assets/backend/pnpm-workspace.yaml"),
                 "  esbuild: true\n",
                 "  esbuild: true\n  'core-js': false\n  'sharp': true\n"
               ) <>
                 "\n# Moved from package.json's `pnpm` field\noverrides:\n  '@codemirror/language': '6.12.4'\n" <>
                 "patchedDependencies:\n  'vite': 'patches/vite.patch'\n"

      assert Enum.any?(plan.notices, &(&1 =~ "onlyBuiltDependencies → allowBuilds (true)" and &1 =~ "overrides"))

      # pnpm-workspace.yaml has no place for onlyBuiltDependenciesFile: it
      # stays, named with its value
      assert upgraded_package(plan)["pnpm"] == %{"onlyBuiltDependenciesFile" => "builds.json"}
      assert Enum.any?(plan.notices, &(&1 =~ ~s(onlyBuiltDependenciesFile: "builds.json")))

      files = %{
        "assets/backend/package.json" => IgniterCase.source(plan, "assets/backend/package.json"),
        "assets/backend/pnpm-workspace.yaml" => workspace
      }

      again = upgrade(old_backend(files))
      Igniter.Test.assert_unchanged(again, Map.keys(files))
      refute Enum.any?(again.notices, &(&1 =~ "moved from"))
    end

    test "a site's build choice wins over the template's, and its other pnpm settings take their workspace names" do
      package =
        @old_package
        |> Jason.decode!()
        |> Map.put("pnpm", %{
          "neverBuiltDependencies" => ["esbuild"],
          "updateConfig" => %{"ignoreDependencies" => ["vite"]},
          "auditConfig" => %{"ignoreGhsas" => ["GHSA-aaaa-bbbb-cccc"]}
        })
        |> Jason.encode!()

      plan = upgrade(old_backend(%{"assets/backend/package.json" => package}))

      refute Map.has_key?(upgraded_package(plan), "pnpm")

      assert IgniterCase.source(plan, "assets/backend/pnpm-workspace.yaml") ==
               String.replace(template("assets/backend/pnpm-workspace.yaml"), "  esbuild: true\n", "  'esbuild': false\n") <>
                 "\n# Moved from package.json's `pnpm` field\naudit:\n  'ignore':\n    - 'GHSA-aaaa-bbbb-cccc'\n" <>
                 "update:\n  'ignoreDeps':\n    - 'vite'\n"
    end

    test "adds the site's pnpm settings to its own pnpm-workspace.yaml and keeps everything in it" do
      package =
        @old_package
        |> Jason.decode!()
        |> Map.put("pnpm", %{"onlyBuiltDependencies" => ["sharp", "esbuild"], "overrides" => %{"left-pad" => "1.3.0"}})
        |> Jason.encode!()

      own = "packages: []\nallowBuilds:\n  sharp: false # too slow\n\n# Ours\nfoo: bar\n"

      plan =
        upgrade(old_backend(%{"assets/backend/package.json" => package, "assets/backend/pnpm-workspace.yaml" => own}))

      refute Map.has_key?(upgraded_package(plan), "pnpm")

      assert IgniterCase.source(plan, "assets/backend/pnpm-workspace.yaml") ==
               "packages: []\nallowBuilds:\n  sharp: false # too slow\n  'esbuild': true\n\n# Ours\nfoo: bar\n" <>
                 "\n# Moved from package.json's `pnpm` field\noverrides:\n  'left-pad': '1.3.0'\n"

      # The file's own choice stays, and the one it overrode is named
      assert Enum.any?(plan.notices, &(&1 =~ "keeps its own values" and &1 =~ "allowBuilds:\n      'sharp': true"))
      # It lacks the exemption that lets the admin install a BrandoJS published today
      assert Enum.any?(plan.notices, &(&1 =~ "minimumReleaseAgeExclude"))
    end

    test "names what a site's own pnpm-workspace.yaml lacks, with no pnpm field left to move" do
      # One package exempted is not Brando's scope, and esbuild has no choice
      own = "allowBuilds:\n  sharp: true\nminimumReleaseAgeExclude:\n  - '@brandocms/brandojs' # - '@brandocms/*'\n"
      plan = upgrade(old_backend(%{"assets/backend/pnpm-workspace.yaml" => own}))

      Igniter.Test.assert_unchanged(plan, "assets/backend/pnpm-workspace.yaml")
      notice = Enum.find(plan.notices, &(&1 =~ "assets/backend/pnpm-workspace.yaml is your own"))
      assert notice =~ "allowBuilds:\n      'esbuild': true"
      assert notice =~ "minimumReleaseAgeExclude:\n      - '@brandocms/*'"

      # The scope under another setting is not the exemption
      own = "allowBuilds:\n  esbuild: true\nignoredOptionalDependencies:\n  - '@brandocms/*'\n"
      plan = upgrade(old_backend(%{"assets/backend/pnpm-workspace.yaml" => own}))
      notice = Enum.find(plan.notices, &(&1 =~ "is your own"))
      assert notice =~ "minimumReleaseAgeExclude"
      refute notice =~ "esbuild"

      # With both, in block or flow style, nothing to say
      for own <- [
            "allowBuilds:\n  'esbuild': true # the admin's\n\nminimumReleaseAgeExclude:\n  - \"@brandocms/*\"\n",
            "allowBuilds: {esbuild: true, sharp: false}\nminimumReleaseAgeExclude: ['@brandocms/*', vite]\n"
          ] do
        plan = upgrade(old_backend(%{"assets/backend/pnpm-workspace.yaml" => own}))
        refute Enum.any?(plan.notices, &(&1 =~ "is your own")), own
      end
    end

    # The 0.54 template's field holds only what the template sets itself, but
    # a file of the site's own may not allow it yet
    test "adds what the admin needs to a site's own pnpm-workspace.yaml that lacks it" do
      package =
        @old_package
        |> Jason.decode!()
        |> Map.put("pnpm", %{"onlyBuiltDependencies" => ["esbuild"], "overrides" => %{"@codemirror/language" => "6.12.4"}})
        |> Jason.encode!()

      plan =
        upgrade(
          old_backend(%{
            "assets/backend/package.json" => package,
            "assets/backend/pnpm-workspace.yaml" => "onlyBuiltDependencies:\n  - esbuild\n"
          })
        )

      refute Map.has_key?(upgraded_package(plan), "pnpm")

      assert IgniterCase.source(plan, "assets/backend/pnpm-workspace.yaml") ==
               "onlyBuiltDependencies:\n  - esbuild\n\n# Moved from package.json's `pnpm` field\n" <>
                 "allowBuilds:\n  'esbuild': true\noverrides:\n  '@codemirror/language': '6.12.4'\n"

      refute Enum.any?(plan.notices, &(&1 =~ "allowBuilds:\n      'esbuild': true"))
      # The list it still sets is named; allowBuilds now has its entry
      assert Enum.any?(plan.notices, &(&1 =~ "sets onlyBuiltDependencies" and &1 =~ "an entry for each package"))
    end

    defp upgrade_pnpm(pnpm, workspace) do
      package = @old_package |> Jason.decode!() |> Map.put("pnpm", pnpm) |> Jason.encode!()
      files = %{"assets/backend/package.json" => package}
      files = if workspace, do: Map.put(files, "assets/backend/pnpm-workspace.yaml", workspace), else: files
      plan = upgrade(old_backend(files))
      {plan, IgniterCase.source(plan, "assets/backend/pnpm-workspace.yaml")}
    end

    test "a quoted setting in the site's pnpm-workspace.yaml is the setting, not a second one" do
      for quote <- ["\"", "'"] do
        own = "#{quote}overrides#{quote}:\n  left-pad: 1.3.0\n"
        {_plan, workspace} = upgrade_pnpm(%{"overrides" => %{"vite" => "6.0.0"}}, own)

        assert workspace == "#{quote}overrides#{quote}:\n  left-pad: 1.3.0\n  'vite': '6.0.0'\n"
      end
    end

    test "a setting the site's file has as a list is kept, and the package.json value named" do
      own = "allowedDeprecatedVersions:\n  - foo\n"
      {plan, workspace} = upgrade_pnpm(%{"allowedDeprecatedVersions" => %{"request" => "*"}}, own)

      assert workspace == own
      assert Enum.any?(plan.notices, &(&1 =~ "keeps its own values" and &1 =~ "'request': '*'"))
    end

    test "an entry of the site's own file stays even when the template's has the same line" do
      {plan, workspace} = upgrade_pnpm(%{"neverBuiltDependencies" => ["esbuild"]}, "allowBuilds:\n  esbuild: true\n")

      assert workspace == "allowBuilds:\n  esbuild: true\n"
      assert Enum.any?(plan.notices, &(&1 =~ "keeps its own values" and &1 =~ "'esbuild': false"))
    end

    test "a package in contradicting build lists is not built, and the dropped choice is named" do
      {plan, workspace} =
        upgrade_pnpm(%{"onlyBuiltDependencies" => ["sharp", "esbuild"], "ignoredBuiltDependencies" => ["sharp"]}, nil)

      assert workspace =~ "allowBuilds:\n  esbuild: true\n  'sharp': false\n"
      notice = Enum.find(plan.notices, &(&1 =~ "contradicting build choices"))
      assert notice =~ "'sharp': false (ignoredBuiltDependencies; dropped true from onlyBuiltDependencies)"
      refute notice =~ "esbuild"
    end

    test "package.json's pnpm.allowBuilds moves, and its entries win over the legacy lists'" do
      {plan, workspace} =
        upgrade_pnpm(%{"allowBuilds" => %{"sharp" => true, "vips" => false}, "neverBuiltDependencies" => ["sharp"]}, nil)

      refute Map.has_key?(upgraded_package(plan), "pnpm")
      assert workspace =~ "allowBuilds:\n  esbuild: true\n  'sharp': true\n  'vips': false\n"
      assert Enum.any?(plan.notices, &(&1 =~ "allowBuilds → allowBuilds"))
      notice = Enum.find(plan.notices, &(&1 =~ "contradicting build choices"))
      assert notice =~ "'sharp': true (allowBuilds; dropped false from neverBuiltDependencies)"
    end

    test "names the legacy build lists a site's own pnpm-workspace.yaml sets, with their allowBuilds entries" do
      own = "onlyBuiltDependencies:\n  - esbuild\n  - 'sharp'\nneverBuiltDependencies: [core-js]\n"
      plan = upgrade(old_backend(%{"assets/backend/pnpm-workspace.yaml" => own}))

      Igniter.Test.assert_unchanged(plan, "assets/backend/pnpm-workspace.yaml")
      notice = Enum.find(plan.notices, &(&1 =~ "which pnpm no longer reads"))
      assert notice =~ "sets neverBuiltDependencies, onlyBuiltDependencies"
      assert notice =~ "allowBuilds:\n      'core-js': false\n      'esbuild': true\n      'sharp': true"

      plan = upgrade(old_backend())
      refute Enum.any?(plan.notices, &(&1 =~ "which pnpm no longer reads"))
    end

    test "an npm BrandoJS pin moves to Brando's spec, a local source stays" do
      npm = String.replace(@old_package, "file:.yalc/@brandocms/brandojs", "0.54.0")

      assert upgraded_package(upgrade(old_backend(%{"assets/backend/package.json" => npm}), "0.55.0"))["dependencies"][
               "@brandocms/brandojs"
             ] == "0.55.0"

      dev = upgrade(old_backend(%{"assets/backend/package.json" => npm}), "0.56.0-dev")
      assert upgraded_package(dev)["dependencies"]["@brandocms/brandojs"] == "file:.yalc/@brandocms/brandojs"

      for spec <- ["file:.yalc/@brandocms/brandojs", "link:../../../brando/assets"] do
        local = String.replace(@old_package, "file:.yalc/@brandocms/brandojs", spec)
        plan = upgrade(old_backend(%{"assets/backend/package.json" => local}), "0.55.0")
        assert upgraded_package(plan)["dependencies"]["@brandocms/brandojs"] == spec
        assert Enum.any?(plan.notices, &(&1 =~ "mix brando.assets.setup --npm" and &1 =~ spec))

        plan = upgrade(old_backend(%{"assets/backend/package.json" => local}), "0.56.0-dev")
        refute Enum.any?(plan.notices, &(&1 =~ "mix brando.assets.setup --npm"))
      end
    end

    test "BrandoJS in devDependencies stays there: a local source is kept, an npm pin moves to Brando's spec" do
      package = fn spec -> ~s({"devDependencies": {"@brandocms/brandojs": "#{spec}", "vite": "^5.0.0"}}) end

      plan = upgrade(old_backend(%{"assets/backend/package.json" => package.("link:../../brando/assets")}), "0.55.0")
      upgraded = upgraded_package(plan)
      assert upgraded["devDependencies"]["@brandocms/brandojs"] == "link:../../brando/assets"
      refute Map.has_key?(upgraded["dependencies"], "@brandocms/brandojs")
      assert upgraded["dependencies"]["@brandocms/jupiter"]

      upgraded = upgraded_package(upgrade(old_backend(%{"assets/backend/package.json" => package.("0.54.0")}), "0.55.0"))
      assert upgraded["devDependencies"]["@brandocms/brandojs"] == "0.55.0"
      refute Map.has_key?(upgraded["dependencies"], "@brandocms/brandojs")
    end

    test "an admin without BrandoJS gets it in dependencies" do
      upgraded =
        upgraded_package(upgrade(old_backend(%{"assets/backend/package.json" => ~s({"name": "backend"})}), "0.55.0"))

      assert upgraded["dependencies"]["@brandocms/brandojs"] == "0.55.0"
      refute Map.has_key?(upgraded["devDependencies"], "@brandocms/brandojs")
    end

    test "the admin build copies no public directory into priv/static, over the site's favicon" do
      plan = upgrade(old_backend())
      assert IgniterCase.source(plan, "assets/backend/vite.config.js") =~ "publicDir: false"
      refute Enum.any?(plan.tasks, fn {_task, [target | _]} -> String.starts_with?(target, "assets/backend/") end)
    end

    test "removes the public files an earlier template wrote, and names a site's own" do
      favicon = File.read!("test/fixtures/backend_054/favicon.ico")
      avatar = File.read!("test/fixtures/backend_054/avatar.svg")
      # 0.54's admin font, and an earlier template's empty placeholder
      mono = File.read!("test/fixtures/backend_054/Mono.woff2")

      plan =
        upgrade(
          old_backend(%{
            "assets/backend/public/favicon.ico" => favicon,
            "assets/backend/public/images/admin/avatar.svg" => avatar,
            "assets/backend/public/fonts/Mono.woff2" => mono,
            "assets/backend/public/fonts/fontsplaceholder" => ""
          })
        )

      Igniter.Test.assert_rms(plan, [
        "assets/backend/public/favicon.ico",
        "assets/backend/public/fonts/Mono.woff2",
        "assets/backend/public/fonts/fontsplaceholder",
        "assets/backend/public/images/admin/avatar.svg",
        "assets/backend/svelte.config.cjs",
        "assets/backend/yarn.lock"
      ])

      refute Enum.any?(plan.notices, &(&1 =~ "publicDir: false"))

      plan =
        upgrade(
          old_backend(%{
            "assets/backend/public/favicon.ico" => "the site's own icon",
            "assets/backend/public/robots.txt" => "User-agent: *\n",
            # A template's file name with other contents is the site's own
            "assets/backend/public/fonts/Mono.woff2" => "the site's own font",
            "assets/backend/public/images/admin/avatar.svg" => avatar
          })
        )

      Igniter.Test.assert_unchanged(plan, [
        "assets/backend/public/favicon.ico",
        "assets/backend/public/fonts/Mono.woff2",
        "assets/backend/public/robots.txt"
      ])

      assert "assets/backend/public/images/admin/avatar.svg" in plan.rms
      assert notice = Enum.find(plan.notices, &(&1 =~ "publicDir: false"))

      assert notice =~
               "  assets/backend/public/favicon.ico\n  assets/backend/public/fonts/Mono.woff2\n  assets/backend/public/robots.txt\n"

      refute notice =~ "avatar.svg"
    end

    test "removes an earlier template's legacy EuropaCSS configs and keeps a site's own with a notice" do
      earlier_postcss =
        "module.exports = {\n  plugins: [\n    require('@brandocms/europacss'),\n    require('autoprefixer')()\n  ]\n}\n"

      for postcss <- [earlier_postcss, File.read!("test/fixtures/legacy_europa/postcss.config.cjs")] do
        plan =
          upgrade(
            old_backend(%{
              "assets/backend/postcss.config.cjs" => postcss,
              "assets/backend/europa.config.cjs" => "module.exports = require('@brandocms/brandojs/europa.config.js')\n"
            })
          )

        Igniter.Test.assert_rms(plan, [
          "assets/backend/postcss.config.cjs",
          "assets/backend/europa.config.cjs",
          "assets/backend/svelte.config.cjs",
          "assets/backend/yarn.lock"
        ])
      end

      own_postcss = "module.exports = { plugins: [require('@brandocms/europacss'), require('postcss-nested')] }\n"

      own_europa =
        "const base = require('@brandocms/brandojs/europa.config.js')\nmodule.exports = { ...base, theme: { ...base.theme } }\n"

      plan =
        upgrade(
          old_backend(%{
            "assets/backend/postcss.config.cjs" => own_postcss,
            "assets/backend/europa.config.cjs" => own_europa
          })
        )

      Igniter.Test.assert_unchanged(plan, ["assets/backend/postcss.config.cjs", "assets/backend/europa.config.cjs"])
      assert Enum.any?(plan.notices, &(&1 =~ "assets/backend/postcss.config.cjs is not one Brando's templates wrote"))
      assert Enum.any?(plan.notices, &(&1 =~ "europa migrate-config europa.config.cjs"))
    end

    test "points out legacy at-rules in the site's admin CSS" do
      css = ".panels {\n  @row 2;\n}\n@import 'some-package/style.css';\n.row {\n  @row;\n}\n"
      plan = upgrade(old_backend(%{"assets/backend/css/app.css" => css}))

      assert Enum.any?(plan.notices, &(&1 =~ "assets/backend/css/app.css (lines 2, 6) uses `@row`"))
      refute Enum.any?(plan.notices, &(&1 =~ "lines 4"))
      Igniter.Test.assert_unchanged(plan, "assets/backend/css/app.css")
    end

    test "names CodeMirror packages the site's lockfile holds twice, with the command that dedupes them" do
      lockfile = """
      lockfileVersion: '9.0'

      packages:

        '@codemirror/language@6.12.1':
          resolution: {integrity: sha512-a}

        '@codemirror/language@6.12.2':
          resolution: {integrity: sha512-b}

        '@codemirror/state@6.7.6':
          resolution: {integrity: sha512-c}

      snapshots:

        '@codemirror/lang-html@6.4.12(@codemirror/language@6.12.2)':
          dependencies:
            '@codemirror/language': 6.12.2

        '@codemirror/state@6.7.6': {}
      """

      plan = upgrade(old_backend(%{"assets/backend/pnpm-lock.yaml" => lockfile}))
      notice = Enum.find(plan.notices, &(&1 =~ "assets/backend/pnpm-lock.yaml holds more than one version"))
      assert notice =~ "@codemirror/language (6.12.1, 6.12.2)"
      refute notice =~ "@codemirror/state"
      assert notice =~ "cd assets/backend && pnpm dedupe && pnpm build"
      Igniter.Test.assert_unchanged(plan, "assets/backend/pnpm-lock.yaml")

      # A lockfile from pnpm 8 keys its packages with a leading slash
      pnpm_8 =
        "lockfileVersion: '6.0'\n\npackages:\n\n  /@lezer/common@1.2.3:\n    dev: false\n\n  /@lezer/common@1.3.0:\n    dev: false\n"

      plan = upgrade(old_backend(%{"assets/backend/pnpm-lock.yaml" => pnpm_8}))
      assert Enum.any?(plan.notices, &(&1 =~ "@lezer/common (1.2.3, 1.3.0)"))

      deduped =
        String.replace(lockfile, "  '@codemirror/language@6.12.1':\n    resolution: {integrity: sha512-a}\n\n", "")

      plan = upgrade(old_backend(%{"assets/backend/pnpm-lock.yaml" => deduped}))
      refute Enum.any?(plan.notices, &(&1 =~ "more than one version"))
      plan = upgrade(old_backend())
      refute Enum.any?(plan.notices, &(&1 =~ "more than one version"))
    end

    test "the legacy at-rule scan skips comments" do
      css = "/* Was @row 2; and\n   @container; */\n.a {\n  color: red; /* @row */ @row 3;\n}\n/* @row to the end"
      plan = upgrade(old_backend(%{"assets/backend/css/app.css" => css}))

      assert Enum.any?(plan.notices, &(&1 =~ "assets/backend/css/app.css (lines 4) uses `@row`"))
      refute Enum.any?(plan.notices, &(&1 =~ "uses `@container;`"))

      plan = upgrade(old_backend(%{"assets/backend/css/app.css" => "/* @row */\n.a { color: red; }\n"}))
      refute Enum.any?(plan.notices, &(&1 =~ "uses `@row`"))

      # A comment delimiter in a string starts nothing
      css = ".m::before {\n  content: \"/*\";\n}\n.n { content: '\\'/*'; }\n.grid {\n  @row 3;\n}\n/* @row */"
      plan = upgrade(old_backend(%{"assets/backend/css/app.css" => css}))
      assert Enum.any?(plan.notices, &(&1 =~ "assets/backend/css/app.css (lines 6) uses `@row`"))
    end

    test "the E2E admin builds with the template's EuropaCSS config and stylesheet" do
      assert File.read!("e2e/assets/backend/europa.json5") == template("assets/backend/europa.json5")
      assert File.read!("e2e/assets/backend/css/app.css") == template("assets/backend/css/app.css")
    end

    test "replaces the Dockerfile's yarn assets_backend stage with the template's pnpm stage" do
      plan = upgrade(old_backend())
      dockerfile = IgniterCase.source(plan, "Dockerfile")

      {_, wanted, _} = Mix.Brando.Igniter.Assets.dockerfile_stage(template("Dockerfile"), "assets_backend")
      {_, stage, _} = Mix.Brando.Igniter.Assets.dockerfile_stage(dockerfile, "assets_backend")
      assert stage == wanted
      refute Enum.join(stage, "\n") =~ "yarn"

      # The other stages are the site's, untouched.
      assert dockerfile =~ "FROM --platform=linux/amd64 twined/fehn:3.9 as deps"
      assert dockerfile =~ "COPY assets/frontend/package.json assets/frontend/yarn.lock ./"
      assert dockerfile =~ "RUN yarn build"
    end

    test "moves an old Dockerfile frontend to docker/dockerfile:1, which skips the optional .yalc COPY's empty match" do
      assert template("Dockerfile") |> String.split("\n") |> hd() == "# syntax=docker/dockerfile:1"
      assert old_backend()["Dockerfile"] =~ ~r/\A# syntax = docker\/dockerfile:1.0-experimental\n/

      plan = upgrade(old_backend())
      dockerfile = IgniterCase.source(plan, "Dockerfile")
      assert dockerfile =~ ~r/\A# syntax=docker\/dockerfile:1\n\n# ---/
      assert Enum.any?(plan.notices, &(&1 =~ "declared docker/dockerfile:1.0-experimental"))

      for old <-
            ~w(docker/dockerfile:1.0 docker/dockerfile:1.1.7 docker/dockerfile:1.1-experimental docker/dockerfile:experimental) do
        current = String.replace(old_backend()["Dockerfile"], "docker/dockerfile:1.0-experimental", old)
        dockerfile = IgniterCase.source(upgrade(old_backend(%{"Dockerfile" => current})), "Dockerfile")
        assert dockerfile =~ ~r/\A# syntax=docker\/dockerfile:1\n/, old
      end
    end

    test "reads the syntax directive behind a byte order mark" do
      current = "\uFEFF" <> old_backend()["Dockerfile"]
      dockerfile = IgniterCase.source(upgrade(old_backend(%{"Dockerfile" => current})), "Dockerfile")
      assert dockerfile =~ ~r/\A# syntax=docker\/dockerfile:1\n/
      refute dockerfile =~ "1.0-experimental"
    end

    test "adds a syntax directive the Dockerfile lacks, after any other directive" do
      [_syntax | rest] = String.split(old_backend()["Dockerfile"], "\n")
      plan = upgrade(old_backend(%{"Dockerfile" => Enum.join(rest, "\n")}))
      assert IgniterCase.source(plan, "Dockerfile") =~ ~r/\A# syntax=docker\/dockerfile:1\n\n# ---/
      assert Enum.any?(plan.notices, &(&1 =~ "had no syntax directive"))

      # A blank line would end the directives, leaving the escape one a comment.
      plan = upgrade(old_backend(%{"Dockerfile" => Enum.join(["# escape=`" | rest], "\n")}))
      assert IgniterCase.source(plan, "Dockerfile") =~ ~r/\A# syntax=docker\/dockerfile:1\n# escape=`\n\n# ---/
    end

    test "keeps a current or custom Dockerfile frontend, with a notice for a custom one" do
      for kept <- ~w(docker/dockerfile:1 docker/dockerfile:1.10 docker/dockerfile:1.7-labs) do
        current = String.replace(old_backend()["Dockerfile"], "docker/dockerfile:1.0-experimental", kept)
        plan = upgrade(old_backend(%{"Dockerfile" => current}))
        assert IgniterCase.source(plan, "Dockerfile") =~ "# syntax = #{kept}\n"
        refute Enum.any?(plan.notices, &(&1 =~ "syntax")), kept
      end

      current =
        String.replace(old_backend()["Dockerfile"], "docker/dockerfile:1.0-experimental", "example.com/frontend:2")

      plan = upgrade(old_backend(%{"Dockerfile" => current}))
      assert IgniterCase.source(plan, "Dockerfile") =~ "# syntax = example.com/frontend:2\n"
      assert Enum.any?(plan.notices, &(&1 =~ "Dockerfile frontend example.com/frontend:2, which this task keeps"))
    end

    test "says the assets_frontend stage keeps its Node image when there is no frontend package to check" do
      [notice] = upgrade(old_backend()).notices |> Enum.filter(&(&1 =~ "assets_frontend"))
      assert notice =~ "still builds on node:18"
      assert notice =~ "which builds on node:24"
      assert notice =~ "There is no assets/frontend/package.json"

      {_, stage, _} = Mix.Brando.Igniter.Assets.dockerfile_stage(template("Dockerfile"), "assets_frontend")
      current = old_backend()["Dockerfile"]
      {before, _old, rest} = Mix.Brando.Igniter.Assets.dockerfile_stage(current, "assets_frontend")
      plan = upgrade(old_backend(%{"Dockerfile" => Enum.join(before ++ stage ++ rest, "\n")}))
      refute Enum.any?(plan.notices, &(&1 =~ "assets_frontend"))
    end

    test "runs Igniter's deps.get without Hex's package listing" do
      parent = self()
      System.delete_env("MIX_QUIET")

      Mix.Brando.Igniter.Assets.without_hex_listing(fn -> send(parent, {:quiet, System.get_env("MIX_QUIET")}) end)

      assert_received {:quiet, "1"}
      assert System.get_env("MIX_QUIET") == nil
    end

    test "is idempotent" do
      plan = upgrade(old_backend())
      rerun = plan |> IgniterCase.apply_and_reload() |> Igniter.compose_task(Mix.Tasks.Brando.Gen.Backend, ["--upgrade"])

      assert rerun.issues == []
      assert rerun.rms == []

      Igniter.Test.assert_unchanged(rerun, [
        "assets/backend/package.json",
        "assets/backend/vite.config.js",
        "assets/backend/europa.json5",
        "assets/backend/css/app.css",
        "Dockerfile"
      ])
    end
  end

  test "brando.assets.setup --backend-only does not require a frontend" do
    directory = Path.join(System.tmp_dir!(), "brando-backend-only-#{System.unique_integer([:positive])}")
    source = Path.join(directory, "brandojs")

    try do
      File.mkdir_p!(Path.join(directory, "assets/backend"))
      File.mkdir_p!(source)
      File.write!(Path.join(directory, "assets/backend/package.json"), "{}")
      File.write!(Path.join(source, "package.json"), ~s({"name": "@brandocms/brandojs"}))

      File.cd!(directory, fn ->
        assert_raise Mix.Error, ~r{assets/frontend/package.json}, fn ->
          Mix.Tasks.Brando.Assets.Setup.run(["--source", source, "--no-build"])
        end

        # Past the package checks it stops at the first tool missing from PATH.
        path = System.get_env("PATH")
        System.put_env("PATH", "")

        try do
          assert_raise Mix.Error, ~r/is required by mix brando.assets.setup/, fn ->
            Mix.Tasks.Brando.Assets.Setup.run(["--source", source, "--no-build", "--backend-only"])
          end
        after
          System.put_env("PATH", path)
        end
      end)
    after
      File.rm_rf!(directory)
    end
  end

  # A stylesheet the installer copies but whose `@import` it does not is only
  # found once a generated site runs `vite build`, which is the consumer smoke
  # in CI rather than anything here. `includes/common.css` and
  # `includes/footer.css` were missing for exactly that reason.
  test "every @import in a copied stylesheet is itself copied" do
    targets = MapSet.new(Templates.manifest(), fn {_format, _source, target} -> target end)

    for {format, source, target} <- Templates.manifest(),
        Path.extname(target) == ".css",
        imported <- imports(Templates.contents(format, source)) do
      resolved = target |> Path.dirname() |> Path.join(imported) |> Path.expand("/") |> Path.relative_to("/")

      assert MapSet.member?(targets, resolved),
             "#{target} imports #{imported}, which the install manifest does not copy"
    end
  end

  defp imports(contents) do
    ~r/@import\s+['"]([^'"]+)['"]/
    |> Regex.scan(contents)
    |> Enum.map(fn [_, path] -> path end)
  end
end

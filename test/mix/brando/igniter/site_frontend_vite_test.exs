defmodule Mix.Brando.Igniter.SiteFrontendViteTest do
  # mix brando.gen.site --site in :multi: a site's own Vite project.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.SiteFrontend,
    only: [installed: 1, generate: 2, generated: 2, config: 1, notice?: 2]

  alias Brando.IgniterCase

  @frontend "lib/studio_web/sites/acme_travel.ex"
  @layouts "lib/studio_web/sites/acme_travel/layouts.ex"
  @page_html "lib/studio_web/sites/acme_travel/page_html.ex"

  setup_all do
    %{multi: installed(["--tenancy-mode", "multi"])}
  end

  test "in :multi, --site creates the site's Vite project from the frontend's templates", %{multi: multi} do
    result = generated(multi, ["--site", "acme-travel"])
    assert result.issues == []

    installed = for {"assets/frontend/" <> path, contents} <- multi.assigns.test_files, into: %{}, do: {path, contents}

    created =
      for %{path: "assets/sites/acme-travel/" <> path} = source <- Rewrite.sources(result.rewrite),
          into: %{},
          do: {path, Rewrite.Source.get(source, :content)}

    # Every file the installer gave assets/frontend: the favicons as checked
    # binary copies, the rest from the same templates.
    favicons = for {"brando.assets.copy", ["assets/sites/acme-travel/" <> path, _digest]} <- result.tasks, do: path
    assert Enum.sort(favicons) == ["public/favicon.ico", "public/ico/favicon.ico"]
    assert Map.keys(created) |> Enum.sort() == installed |> Map.keys() |> Enum.reject(&(&1 in favicons)) |> Enum.sort()

    for {path, contents} <- created,
        path not in ["vite.config.js", "package.json"],
        do: assert(contents == installed[path], "#{path} differs from assets/frontend/#{path}")

    # It builds into the project, not into the release's priv/static.
    vite = created["vite.config.js"]
    assert vite =~ "emptyOutDir: true,"
    assert vite =~ "outDir: 'dist',"
    refute vite =~ "priv/static"
    assert vite =~ "process.env.BRANDO_VITE_FRONTEND_HOST"
    assert vite =~ "process.env.BRANDO_VITE_FRONTEND_PORT"

    # Nothing deletes a site's maps for it: it says to before uploading.
    assert vite =~ "sourcemap: 'hidden',"
    refute vite =~ "brando.digest"
    assert vite =~ "find dist -name '*.map' -delete"

    strip = &String.replace(&1, ~r/\n\s*emptyOutDir: \w+,\n\s*outDir: [^\n]*(\n\s*\/\/[^\n]*)*/, "")
    assert strip.(vite) == strip.(installed["vite.config.js"])

    package = Jason.decode!(created["package.json"])
    assert package["name"] == "acme-travel"
    assert package["description"] == "studio frontend for the site acme-travel"

    assert Map.drop(package, ~w(name description)) ==
             installed["package.json"] |> Jason.decode!() |> Map.drop(~w(name description))

    assert notice?(result, "assets/sites/acme-travel/ is the site's own Vite project")
    assert notice?(result, "cd assets/sites/acme-travel && pnpm install && pnpm build")

    rerun = result |> IgniterCase.apply_and_reload() |> generate(["--site", "acme-travel"])
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
    refute Enum.any?(rerun.tasks, fn {task, _args} -> task == "brando.assets.copy" end)
    assert notice?(rerun, "assets/sites/acme-travel/ already exists, so it was left as it is")
  end

  test "in :multi, an existing assets/sites/KEY/ is left alone, with a notice", %{multi: multi} do
    own =
      multi
      |> Igniter.create_new_file("assets/sites/acme-travel/vite.config.js", "export default {}\n")
      |> IgniterCase.apply_and_reload()

    result = generate(own, ["--site", "acme-travel"])
    assert result.issues == []
    Igniter.Test.assert_unchanged(result, "assets/sites/acme-travel/vite.config.js")
    refute Igniter.exists?(result, "assets/sites/acme-travel/package.json")
    refute Enum.any?(result.tasks, fn {task, _args} -> task == "brando.assets.copy" end)
    assert notice?(result, "assets/sites/acme-travel/ already exists, so it was left as it is")
    # How to complete one left half-written.
    assert notice?(result, "delete assets/sites/acme-travel/ and run mix brando.gen.site --site acme-travel again")
  end

  test "in :multi, a site whose modules were edited gets its Vite project and its missing modules", %{multi: multi} do
    generated = generated(multi, ["--site", "acme-travel"])
    config = config(generated)

    # Generated before the site's Vite project, its layouts edited since, its PageHTML deleted.
    edited =
      multi
      |> Igniter.create_new_file(@frontend, IgniterCase.source(generated, @frontend))
      |> Igniter.create_new_file(@layouts, IgniterCase.source(generated, @layouts) <> "# Our own layouts.\n")
      |> Igniter.update_file("config/brando.exs", &Rewrite.Source.update(&1, :content, fn _ -> config end))
      |> IgniterCase.apply_and_reload()

    result = generate(edited, ["--site", "acme-travel"])
    assert result.issues == []

    Igniter.Test.assert_unchanged(result, [@frontend, @layouts, "config/brando.exs"])
    assert IgniterCase.source(result, @page_html) == IgniterCase.source(generated, @page_html)
    assert IgniterCase.source(result, "assets/sites/acme-travel/vite.config.js") =~ "outDir: 'dist'"
    assert Enum.any?(result.tasks, fn {task, _args} -> task == "brando.assets.copy" end)

    assert notice?(result, "#{@layouts} already exists, so it was left as it is.")
    assert notice?(result, "#{@frontend} already exists, so it was left as it is.")
    refute notice?(result, "#{@page_html} already exists")
    refute notice?(result, "answers 404")
  end

  @site_ignores ["assets/sites/*/node_modules", "assets/sites/*/dist"]

  test "in :multi, an application installed before site projects gets their ignore lines", %{multi: multi} do
    for path <- [".gitignore", ".dockerignore"],
        line <- @site_ignores,
        do: assert(IgniterCase.source(multi, path) =~ line, "#{path}: #{line}")

    strip = fn content -> Regex.replace(~r/^.*assets\/sites\/.*\n/m, content, "") end

    earlier =
      Enum.reduce([".gitignore", ".dockerignore"], multi, fn path, igniter ->
        Igniter.update_file(igniter, path, &Rewrite.Source.update(&1, :content, strip))
      end)
      |> IgniterCase.apply_and_reload()

    refute IgniterCase.source(earlier, ".dockerignore") =~ "assets/sites"

    result = generate(earlier, ["--site", "acme-travel"])
    assert result.issues == []
    assert IgniterCase.source(result, ".gitignore") =~ ~r{^/assets/sites/\*/node_modules/\n/assets/sites/\*/dist/$}m
    assert IgniterCase.source(result, ".dockerignore") =~ ~r{^assets/sites/\*/node_modules\nassets/sites/\*/dist$}m

    # A project that already exists leaves both files alone.
    rerun = result |> IgniterCase.apply_and_reload() |> generate(["--site", "acme-travel"])
    Igniter.Test.assert_unchanged(rerun)
  end
end

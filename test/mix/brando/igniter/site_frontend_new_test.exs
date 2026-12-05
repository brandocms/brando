defmodule Mix.Brando.Igniter.SiteFrontendNewTest do
  # mix brando.gen.site --site: one site's frontend, on a new install. Not
  # async: Igniter's test projects share Mix's state.
  use ExUnit.Case, async: false

  import Brando.IgniterCase.SiteFrontend,
    only: [installed: 1, generate: 2, config: 1, config: 2, notice?: 2]

  alias Brando.IgniterCase

  @controller "lib/studio_web/cms/page_controller.ex"
  @frontend "lib/studio_web/sites/acme_travel.ex"
  @layouts "lib/studio_web/sites/acme_travel/layouts.ex"
  @page_html "lib/studio_web/sites/acme_travel/page_html.ex"

  setup_all do
    %{
      multi: installed(["--tenancy-mode", "multi"]),
      single: installed(["--tenancy-mode", "single", "--site-key", "studio"]),
      none: installed([])
    }
  end

  test "a fresh site's page controller renders the site's frontend", %{none: none} do
    controller = IgniterCase.source(none, @controller)
    [plugs, _] = String.split(controller, "alias Brando.I18n", parts: 2)

    assert plugs
           |> String.trim()
           |> String.ends_with?(["plug Brando.Plug.SiteFrontend", "plug(Brando.Plug.SiteFrontend)"])

    assert length(Regex.scan(~r/\|> Brando\.Site\.Frontend\.put_page_assigns\(page\)\n\s+\|> render/, controller)) == 2
  end

  test "a new install writes the site's theme and the worked example beside it", %{none: none} do
    for file <- ~w(europa.json5 europa.example.json5) do
      assert IgniterCase.source(none, "assets/frontend/#{file}") ==
               File.read!("priv/templates/brando.install/assets/frontend/#{file}")
    end

    assert IgniterCase.source(none, "assets/frontend/vite.config.js") =~ "config: './europa.json5'"
  end

  test "--site adds ico to static_paths/0 for the icons its layout links", %{multi: multi} do
    web = """
    defmodule StudioWeb do
      def static_paths, do: ~w(assets fonts images favicon.ico)
      def router, do: quote(do: use(Phoenix.Router, helpers: true))
      defmacro __using__(which), do: apply(__MODULE__, which, [])
    end
    """

    result =
      multi
      |> Igniter.update_file("lib/studio_web.ex", &Rewrite.Source.update(&1, :content, web))
      |> generate(["--site", "acme-travel"])

    assert result.issues == []
    assert IgniterCase.source(result, @layouts) =~ ~s(href="/ico/favicon.ico")
    assert IgniterCase.source(result, "lib/studio_web.ex") =~ "~w(assets fonts images favicon.ico ico)"
  end

  test "--site writes the frontend, its layouts and templates, and registers it", %{multi: multi} do
    result = generate(multi, ["--site", "acme-travel"])
    assert result.issues == []

    frontend = IgniterCase.source(result, @frontend)
    assert frontend =~ "defmodule StudioWeb.Sites.AcmeTravel do"
    assert frontend =~ "root_layout: {StudioWeb.Sites.AcmeTravel.Layouts, :root}"
    assert frontend =~ "page_html: StudioWeb.Sites.AcmeTravel.PageHTML"
    assert frontend =~ "#     def layout_assigns(language)"
    assert frontend =~ "#     def page_assigns(page, _assigns)"

    layouts = IgniterCase.source(result, @layouts)
    assert layouts =~ "defmodule StudioWeb.Sites.AcmeTravel.Layouts do"
    # The default site's layout, under the site's name.
    assert String.replace(layouts, "Sites.AcmeTravel.Layouts", "CMS.Layouts") ==
             IgniterCase.source(multi, "lib/studio_web/cms/layouts.ex")

    page_html = IgniterCase.source(result, @page_html)
    assert page_html =~ "defmodule StudioWeb.Sites.AcmeTravel.PageHTML do"
    assert page_html =~ "def index(assigns)"
    assert page_html =~ "def default(assigns)"

    assert config(result) =~ ~s(site_frontends: %{"acme-travel" => StudioWeb.Sites.AcmeTravel})
    refute config(result) =~ "default_site_frontend"
    refute config(result, "config/config.exs") =~ "site_frontends"
    Igniter.Test.assert_unchanged(result, @controller)

    assert notice?(result, "No site record or content was created")
    assert notice?(result, "takes effect\nwith the next release")
    assert notice?(result, "every other site now\nanswers 404")
    # Where the site's module preview rules go
    assert notice?(result, ~s(assets/backend/css/app.css, in a [data-site="acme-travel"] { … }))
    # Where the site's own Vite project goes, and how to develop it
    assert notice?(result, "assets/sites/acme-travel/, whose build is uploaded")

    assert notice?(result, ~s(dev_site: "acme-travel"))

    rerun = result |> IgniterCase.apply_and_reload() |> generate(["--site", "acme-travel"])
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
    refute notice?(rerun, "answers 404")

    second = result |> IgniterCase.apply_and_reload() |> generate(["--site", "globex"])
    assert second.issues == []

    assert config(second) =~
             ~r/site_frontends: %\{\s*"acme-travel" => StudioWeb.Sites.AcmeTravel,\s*"globex" => StudioWeb.Sites.Globex\s*\}/

    refute notice?(second, "answers 404")
  end

  test "--module names the site's module", %{multi: multi} do
    result = generate(multi, ["--site", "2025", "--module", "Anniversary"])
    assert result.issues == []
    assert IgniterCase.source(result, "lib/studio_web/sites/anniversary.ex") =~ "defmodule StudioWeb.Sites.Anniversary do"
    assert config(result) =~ ~s(%{"2025" => StudioWeb.Sites.Anniversary})
  end

  test "--site says how to add the SSG module a static build needs, until the application has one",
       %{multi: multi} do
    assert notice?(generate(multi, ["--site", "acme-travel"]), "mix brando.gen.ssg writes one")

    with_ssg =
      multi
      |> Igniter.compose_task("brando.gen.ssg", [])
      |> IgniterCase.apply_and_reload()
      |> generate(["--site", "acme-travel"])

    refute notice?(with_ssg, "mix brando.gen.ssg writes one")
  end

  test "in :single, the registry has the entry and no 404 notice", %{single: single} do
    result = generate(single, ["--site", "studio"])
    assert result.issues == []
    assert config(result) =~ ~s(site_frontends: %{"studio" => StudioWeb.Sites.Studio})
    refute notice?(result, "answers 404")
    refute Igniter.exists?(result, "assets/sites")
    refute Enum.any?(result.tasks, fn {_task, args} -> Enum.any?(args, &(&1 =~ "assets/sites")) end)
    refute notice?(result, "assets/sites/studio/")
  end

  test "in :multi, --site creates the site's Vite project from the frontend's templates", %{multi: multi} do
    result = generate(multi, ["--site", "acme-travel"])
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
    generated = generate(multi, ["--site", "acme-travel"])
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

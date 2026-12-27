defmodule Mix.Brando.Igniter.SitePagesTest do
  # What mix brando.gen.site does to an application's error pages, lockdown
  # page, live preview, robots.txt and icons.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Site,
    only: [project: 0, project: 1, project: 2, generate: 1, generate: 2, fresh: 0, fresh: 1, install: 1, install: 2]

  alias Brando.IgniterCase
  alias Brando.IgniterCase.Site

  @phx_home Site.phx_home()

  @error_html "lib/studio_web/controllers/error_html.ex"
  @error_test "test/studio_web/controllers/error_html_test.exs"

  # phx.new 1.8's ErrorHTML and its test, comments included.
  @phoenix_error_html """
  defmodule StudioWeb.ErrorHTML do
    @moduledoc \"\"\"
    This module is invoked by your endpoint in case of errors on HTML requests.

    See config/config.exs.
    \"\"\"
    use StudioWeb, :html

    # If you want to customize your error pages,
    # uncomment the embed_templates/1 call below
    # and add pages to the error directory:
    #
    #   * lib/studio_web/controllers/error_html/404.html.heex
    #   * lib/studio_web/controllers/error_html/500.html.heex
    #
    # embed_templates "error_html/*"

    # The default is to render a plain text page based on
    # the template name. For example, "404.html" becomes
    # "Not Found".
    def render(template, _assigns) do
      Phoenix.Controller.status_message_from_template(template)
    end
  end
  """

  @phoenix_error_test """
  defmodule StudioWeb.ErrorHTMLTest do
    use StudioWeb.ConnCase, async: true

    # Bring render_to_string/4 for testing custom views
    import Phoenix.Template, only: [render_to_string: 4]

    test "renders 404.html" do
      assert render_to_string(StudioWeb.ErrorHTML, "404", "html", []) == "Not Found"
    end

    test "renders 500.html" do
      assert render_to_string(StudioWeb.ErrorHTML, "500", "html", []) == "Internal Server Error"
    end
  end
  """

  # phx.new's `import_deps: [:phoenix]` brings these, at the default line length
  @phoenix_locals [embed_templates: 1, attr: 3, slot: 2]

  defp with_files(files) do
    formatter = "[locals_without_parens: #{inspect(@phoenix_locals)}, inputs: [\"{lib,test}/**/*.{ex,exs}\"]]\n"
    project(~s(get "/", PageController, :home), Map.put_new(files, ".formatter.exs", formatter))
  end

  test "the replaced ErrorHTML and its test are formatted as phx.new's formatter would" do
    result =
      %{@error_html => @phoenix_error_html, @error_test => @phoenix_error_test}
      |> with_files()
      |> generate(["--replace-phoenix-home", "--yes"])

    assert result.issues == []

    for path <- [@error_html, @error_test] do
      source = IgniterCase.source(result, path)

      assert IO.iodata_to_binary([Code.format_string!(source, locals_without_parens: @phoenix_locals), "\n"]) == source,
             path
    end
  end

  test "phx.new's ErrorHTML and its test give way to the site's error pages, once" do
    result =
      %{@error_html => @phoenix_error_html, @error_test => @phoenix_error_test}
      |> with_files()
      |> generate(["--replace-phoenix-home", "--yes"])

    assert result.issues == []
    error_html = IgniterCase.source(result, @error_html)
    assert error_html =~ ~s(embed_templates "error_html/*")
    assert error_html =~ "Brando.Site.Frontend.root_layout({StudioWeb.CMS.Layouts, :root})"
    assert IgniterCase.source(result, "lib/studio_web/controllers/error_html/404.html.heex") =~ "<.error_page"
    assert IgniterCase.source(result, "lib/studio_web/controllers/error_html/500.html.heex") =~ "<.error_page"
    assert IgniterCase.source(result, @error_test) =~ "StudioWeb.CMS.Layouts, :root"
    refute IgniterCase.source(result, @error_test) =~ ~s(== "Not Found")

    rerun = result |> IgniterCase.apply_and_reload() |> generate()
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
  end

  test "phx.new 1.7's ErrorHTML (no @moduledoc before 1.7.12) and test are recognized too" do
    phoenix_17_html = String.replace(@phoenix_error_html, ~r/  @moduledoc """.*?"""\n/s, "")

    phoenix_17_test =
      String.replace(
        @phoenix_error_test,
        "import Phoenix.Template, only: [render_to_string: 4]",
        "import Phoenix.Template"
      )

    refute phoenix_17_html =~ "@moduledoc"

    for html <- [@phoenix_error_html, phoenix_17_html] do
      result =
        %{@error_html => html, @error_test => phoenix_17_test}
        |> with_files()
        |> generate(["--replace-phoenix-home", "--yes"])

      assert result.issues == []
      assert IgniterCase.source(result, @error_html) =~ "Brando.Site.Frontend.root_layout({StudioWeb.CMS.Layouts, :root})"
      assert IgniterCase.source(result, @error_test) =~ "StudioWeb.CMS.Layouts, :root"
      refute Enum.any?(result.notices, &(&1 =~ "customized" or &1 =~ "was kept"))
    end
  end

  test "a customized ErrorHTML or error test is kept, with a notice" do
    customized = String.replace(@phoenix_error_html, "# embed_templates", "embed_templates")

    result = %{@error_html => customized} |> with_files() |> generate(["--replace-phoenix-home", "--yes"])

    assert result.issues == []
    Igniter.Test.assert_unchanged(result, @error_html)
    refute Igniter.exists?(result, "lib/studio_web/controllers/error_html/404.html.heex")
    assert Enum.any?(result.notices, &(&1 =~ "#{@error_html} is customized"))

    own_test = String.replace(@phoenix_error_test, ~s(== "Not Found"), ~s(=~ "Not Found"))

    kept_test =
      %{@error_html => @phoenix_error_html, @error_test => own_test}
      |> with_files()
      |> generate(["--replace-phoenix-home", "--yes"])

    assert kept_test.issues == []
    Igniter.Test.assert_unchanged(kept_test, @error_test)
    assert Enum.any?(kept_test.notices, &(&1 =~ "#{@error_test} was kept"))
  end

  test "the lockdown page is routed outside the site pipeline, which locks CMS pages" do
    result = project() |> generate(["--replace-phoenix-home", "--yes"])
    assert result.issues == []
    assert Igniter.exists?(result, "lib/studio_web/cms/lockdown_controller.ex")
    assert Igniter.exists?(result, "lib/studio_web/cms/lockdown_html.ex")

    router = IgniterCase.source(result, "lib/studio_web/router.ex")
    [pipeline, after_pipeline] = String.split(router, ~r/pipeline\(?\s*:brando_site/, parts: 2)
    refute pipeline =~ "Lockdown"
    [site_pipeline, _] = String.split(after_pipeline, "end", parts: 2)
    assert site_pipeline =~ ~r/plug\(?Brando\.Plug\.Lockdown\)?\s+plug\(?StudioWeb\.CMS\.SiteContext/
    [before_catchall, _] = String.split(router, ~s("/*path"), parts: 2)
    assert before_catchall =~ ~r/scope\(?\s*"\/coming-soon"/
    assert before_catchall =~ ~r/get\(?"\/", StudioWeb\.CMS\.LockdownController, :index, as: :lockdown/
    assert before_catchall =~ ~r/post\(?"\/", StudioWeb\.CMS\.LockdownController, :unlock, as: :lockdown/
  end

  test "a site generated without the lockdown page gets it on a rerun" do
    generated = project() |> generate(["--replace-phoenix-home", "--yes"]) |> IgniterCase.apply_and_reload()
    path = "lib/studio_web/router.ex"

    earlier =
      generated
      |> IgniterCase.source(path)
      |> String.replace(~r/\s*plug\(?Brando\.Plug\.Lockdown\)?/, "")
      |> String.replace(~r/scope\(?\s*"\/coming-soon".*?\n  end\n/s, "")

    refute earlier =~ "Lockdown"

    rerun =
      generated
      |> Igniter.update_file(path, &Rewrite.Source.update(&1, :content, fn _ -> earlier end))
      |> IgniterCase.apply_and_reload()
      |> generate()

    assert rerun.issues == []
    router = IgniterCase.source(rerun, path)
    assert router =~ ~r/plug\(?Brando\.Plug\.Lockdown\)?\s+plug\(?StudioWeb\.CMS\.SiteContext/
    [before_catchall, _] = String.split(router, ~s("/*path"), parts: 2)
    assert before_catchall =~ "StudioWeb.CMS.LockdownController, :unlock"

    again = rerun |> IgniterCase.apply_and_reload() |> generate()
    assert again.issues == []
    Igniter.Test.assert_unchanged(again)
  end

  test "an application's own /coming-soon routes keep the lockdown page" do
    result =
      project("""
      get "/", PageController, :home
      scope "/coming-soon" do
        get "/", LockdownController, :index
        post "/", LockdownController, :post_password
      end
      """)
      |> generate(["--replace-phoenix-home", "--yes"])

    assert result.issues == []
    refute Igniter.exists?(result, "lib/studio_web/cms/lockdown_controller.ex")
    refute IgniterCase.source(result, "lib/studio_web/router.ex") =~ "Brando.Plug.Lockdown"
    assert Enum.any?(result.notices, &(&1 =~ "StudioWeb.LockdownController already serve /coming-soon"))
    assert Enum.any?(result.notices, &(&1 =~ "plug Brando.Plug.Lockdown" and &1 =~ "authorize_session"))
    refute Enum.any?(result.notices, &(&1 =~ "and use Configuration → Utilities"))
  end

  @live_preview "lib/studio_web/live_preview.ex"

  test "installing with the public site previews CMS pages in the CMS layout and templates" do
    result = install(fresh(), [])
    assert result.issues == []

    preview = IgniterCase.source(result, @live_preview)
    assert preview =~ "preview_target Pages.Page do"
    assert preview =~ "layout fn _page -> Brando.Site.Frontend.root_layout({StudioWeb.CMS.Layouts, :root}) end"
    assert preview =~ "template fn page -> {Brando.Site.Frontend.page_html(), page.template} end"
    assert preview =~ "site_assigns true"
    assert preview =~ "template_prop :page"
    assert preview =~ ~s|Pages.get_fragments(%{filter: %{parent_key: "partials", language: language}})|
  end

  test "the LivePreview brando.install wrote gets the page target, once; a missing one is created" do
    bare = Mix.Brando.Igniter.Site.LivePreview.bare(StudioWeb.LivePreview)
    result = project("", %{@live_preview => bare}) |> generate(["--yes"])
    assert IgniterCase.source(result, @live_preview) =~ "preview_target Pages.Page do"

    rerun = result |> IgniterCase.apply_and_reload() |> generate()
    Igniter.Test.assert_unchanged(rerun, @live_preview)

    # Formatted on creation: without Brando's formatter, as here, the DSL gets parentheses.
    created = project("") |> generate(["--yes"])
    assert code(IgniterCase.source(created, @live_preview)) == code(IgniterCase.source(result, @live_preview))
  end

  defp code(source), do: source |> Sourceror.parse_string!() |> Sourceror.strip_meta()

  test "a LivePreview that already previews pages is kept; a customized one gets a notice" do
    own_page = """
    defmodule StudioWeb.LivePreview do
      use Brando.LivePreview

      preview_target Brando.Pages.Page do
        layout {StudioWeb.Layouts, "app"}
        template {StudioWeb.PageHTML, "show"}
      end
    end
    """

    result = project("", %{@live_preview => own_page}) |> generate(["--yes"])
    Igniter.Test.assert_unchanged(result, @live_preview)
    refute Enum.any?(result.notices, &(&1 =~ "no preview target for Brando.Pages.Page"))

    own_project = String.replace(own_page, "Brando.Pages.Page", "Studio.Projects.Project")
    result = project("", %{@live_preview => own_project}) |> generate(["--yes"])
    Igniter.Test.assert_unchanged(result, @live_preview)

    assert Enum.any?(
             result.notices,
             &(&1 =~ "#{@live_preview} is customized and has no preview target for Brando.Pages.Page" and
                 &1 =~ "Brando.Site.Frontend.root_layout({StudioWeb.CMS.Layouts, :root})")
           )
  end

  @robots "priv/static/robots.txt"
  @phx_robots File.read!(Path.expand("../../../fixtures/phx_new/robots.txt", __DIR__))
  # phx.new's web module, as far as Plug.Static and the installer read it.
  @web_module """
  defmodule StudioWeb do
    def static_paths, do: ~w(assets fonts images favicon.ico robots.txt)
    def router, do: quote(do: use(Phoenix.Router, helpers: false))
    defmacro __using__(which), do: apply(__MODULE__, which, [])
  end
  """

  test "phx.new's robots.txt gives way to the SEO controller's, once" do
    result = project("", %{@robots => @phx_robots, "lib/studio_web.ex" => @web_module}) |> generate(["--yes"])
    assert result.issues == []
    assert @robots in result.rms
    assert IgniterCase.source(result, "lib/studio_web/router.ex") =~ ~s("/robots.txt", BrandoWeb.SEOController, :robots)

    assert IgniterCase.source(result, "lib/studio_web.ex") =~
             "def static_paths, do: ~w(assets fonts images favicon.ico ico)"

    rerun = result |> IgniterCase.apply_and_reload() |> generate()
    assert rerun.issues == []
    assert rerun.rms == []
    Igniter.Test.assert_unchanged(rerun)

    # Through the installer too, with static paths written as a list.
    listed = String.replace(@web_module, "~w(assets fonts images favicon.ico robots.txt)", ~s(["assets", "robots.txt"]))

    installed =
      fresh(%{@robots => @phx_robots, "lib/studio_web.ex" => listed})
      |> install()

    assert installed.issues == []
    assert @robots in installed.rms
    assert IgniterCase.source(installed, "lib/studio_web.ex") =~ ~s(def static_paths, do: ["assets", "ico"])
  end

  test "a changed robots.txt is kept with a notice" do
    result =
      project("", %{@robots => "User-agent: *\nDisallow: /private/\n", "lib/studio_web.ex" => @web_module})
      |> generate(["--yes"])

    assert result.rms == []
    Igniter.Test.assert_unchanged(result, [@robots])
    assert IgniterCase.source(result, "lib/studio_web.ex") =~ "robots.txt"

    assert Enum.any?(
             result.notices,
             &(&1 =~ "#{@robots} is not the file mix phx.new writes" and
                 &1 =~ "remove robots.txt from static_paths/0 in StudioWeb")
           )
  end

  test "a robots.txt the frontend build copied from assets/frontend/public is left alone" do
    own = "User-agent: *\nDisallow: /private/\n"

    result =
      project("", %{
        @robots => own,
        "assets/frontend/public/robots.txt" => own,
        "lib/studio_web.ex" => @web_module
      })
      |> generate(["--yes"])

    assert result.rms == []
    Igniter.Test.assert_unchanged(result, [@robots, "assets/frontend/public/robots.txt"])
    assert IgniterCase.source(result, "lib/studio_web.ex") =~ "robots.txt"
    refute Enum.any?(result.notices, &(&1 =~ "is not the file mix phx.new writes"))
  end

  test "phx.new's robots.txt in assets/frontend/public, where an install without the site moved it, goes too" do
    for files <- [
          %{"assets/frontend/public/robots.txt" => @phx_robots},
          # With the frontend build's copy.
          %{"assets/frontend/public/robots.txt" => @phx_robots, @robots => @phx_robots}
        ] do
      result = project("", Map.put(files, "lib/studio_web.ex", @web_module)) |> generate(["--yes"])
      assert result.issues == []
      assert Enum.sort(result.rms) == Enum.sort(Map.keys(files))

      assert IgniterCase.source(result, "lib/studio_web.ex") =~
               "def static_paths, do: ~w(assets fonts images favicon.ico ico)"
    end
  end

  test "an install whose site skips itself moves phx.new's robots.txt to assets/frontend/public" do
    changed = %{"lib/studio_web/controllers/page_html/home.html.heex" => @phx_home <> "<p>Our studio</p>\n"}
    result = install(fresh(Map.merge(changed, %{@robots => @phx_robots, "lib/studio_web.ex" => @web_module})))
    assert result.issues == []
    refute Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")
    assert result.moves[@robots] == "assets/frontend/public/robots.txt"
    assert IgniterCase.source(result, "lib/studio_web.ex") =~ "robots.txt"
  end

  describe "the site's icons" do
    @icon "assets/frontend/public/ico/favicon.ico"

    test "the root layout links the icon the installer copies, and ico is in static_paths/0" do
      result = install(fresh(%{@robots => @phx_robots, "lib/studio_web.ex" => @web_module}))
      assert result.issues == []

      layout = IgniterCase.source(result, "lib/studio_web/cms/layouts.ex")
      copied = for {:copy, _source, target} <- Mix.Brando.Install.Templates.manifest(), do: target
      assert @icon in copied

      # Every icon the layout links outside comments is one the installer copies.
      linked = for [_, path] <- Regex.scan(~r/href="\/(ico\/[^"]+)"/, strip_heex_comments(layout)), do: path
      assert linked == ["ico/favicon.ico"]
      for path <- linked, do: assert(("assets/frontend/public/" <> path) in copied)

      # The other kinds, as commented examples.
      for example <- ~w(favicon.svg favicon-dark.svg favicon-32.png apple-touch-icon.png) do
        assert layout =~ ~s(href="/ico/#{example}")
      end

      assert layout =~ "Map.merge"

      assert IgniterCase.source(result, "lib/studio_web.ex") =~
               "def static_paths, do: ~w(assets fonts images favicon.ico ico)"

      rerun = result |> IgniterCase.apply_and_reload() |> install()
      Igniter.Test.assert_unchanged(rerun, "lib/studio_web.ex")
    end

    test "ico goes into static_paths/0 written as a list, and without the public site" do
      listed = String.replace(@web_module, "~w(assets fonts images favicon.ico robots.txt)", ~s(["assets", "ico"]))
      result = install(fresh(%{"lib/studio_web.ex" => listed}), ["--yes", "--no-public-site"])
      assert IgniterCase.source(result, "lib/studio_web.ex") =~ ~s(def static_paths, do: ["assets", "ico"]\n)

      listed = String.replace(@web_module, "~w(assets fonts images favicon.ico robots.txt)", ~s(["assets"]))
      result = install(fresh(%{"lib/studio_web.ex" => listed}), ["--yes", "--no-public-site"])
      assert IgniterCase.source(result, "lib/studio_web.ex") =~ ~s(def static_paths, do: ["assets", "ico"])
    end

    test "mix brando.gen.site adds ico to static_paths/0 with the layout that links it" do
      result = project("", %{@robots => @phx_robots, "lib/studio_web.ex" => @web_module}) |> generate(["--yes"])
      assert result.issues == []
      assert IgniterCase.source(result, "lib/studio_web/cms/layouts.ex") =~ ~s(href="/ico/favicon.ico")

      assert IgniterCase.source(result, "lib/studio_web.ex") =~
               "def static_paths, do: ~w(assets fonts images favicon.ico ico)"
    end

    test "a static_paths/0 the installer cannot read is left alone, with a warning" do
      computed = String.replace(@web_module, "~w(assets fonts images favicon.ico robots.txt)", "paths()")
      result = install(fresh(%{"lib/studio_web.ex" => computed}), ["--yes", "--no-public-site"])

      assert IgniterCase.source(result, "lib/studio_web.ex") =~ "def static_paths, do: paths()\n"
      assert Enum.any?(result.warnings, &(&1 =~ "static_paths/0 in StudioWeb is not a list" and &1 =~ "restart"))
    end
  end

  defp strip_heex_comments(source), do: Regex.replace(~r/<%!--.*?--%>/s, source, "")

  test "only static paths returned as a literal list lose robots.txt" do
    computed = """
    defmodule StudioWeb do
      @static_paths ~w(assets robots.txt)
      def static_paths, do: @static_paths -- ~w(robots.txt)
      def router, do: quote(do: use(Phoenix.Router, helpers: false))
      defmacro __using__(which), do: apply(__MODULE__, which, [])
    end
    """

    result = project("", %{@robots => @phx_robots, "lib/studio_web.ex" => computed}) |> generate(["--yes"])
    assert @robots in result.rms
    assert IgniterCase.source(result, "lib/studio_web.ex") =~ "@static_paths -- ~w(robots.txt)"
  end
end

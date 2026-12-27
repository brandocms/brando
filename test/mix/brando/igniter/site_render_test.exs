defmodule Mix.Brando.Igniter.SiteRenderTest do
  # Compiles the files brando.gen.site plans for a phx.new application and
  # renders them, as the application would. Not async: it defines modules.
  use Brando.ConnCase, async: false

  import Brando.Test.Support, only: [put_test_env: 2]
  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Phoenix.Template, only: [render_to_string: 4]

  alias Brando.IgniterCase
  alias Brando.Tenant

  @web "lib/render_site_web"

  setup_all do
    planned =
      [
        app: :render_site,
        module: "RenderSite",
        files: %{
          "#{@web}.ex" => """
          defmodule RenderSiteWeb.HealthController do
            use Phoenix.Controller, formats: [:html]
            def show(conn, _params), do: send_resp(conn, 200, "OK")
          end

          defmodule RenderSiteAdmin.DashboardLive do
            use Phoenix.LiveView
            def render(assigns), do: ~H"Dashboard"
          end

          defmodule RenderSiteWeb do
            def router do
              quote do
                use Phoenix.Router, helpers: false
                import Phoenix.LiveView.Router
              end
            end
            defmacro __using__(which), do: apply(__MODULE__, which, [])
          end
          """
        }
      ]
      |> IgniterCase.phoenix_project()
      |> Igniter.include_or_create_file("#{@web}/controllers/error_html.ex", """
      defmodule RenderSiteWeb.ErrorHTML do
        @moduledoc \"\"\"
        This module is invoked by your endpoint in case of errors on HTML requests.

        See config/config.exs.
        \"\"\"
        use RenderSiteWeb, :html

        def render(template, _assigns) do
          Phoenix.Controller.status_message_from_template(template)
        end
      end
      """)
      |> Igniter.compose_task(Mix.Tasks.Brando.Install, [])

    [] = planned.issues

    dir = Path.join(System.tmp_dir!(), "brando-site-render-#{System.unique_integer([:positive])}")

    files =
      for path <- [
            "#{@web}.ex",
            "#{@web}/router.ex",
            "#{@web}/cms/page_controller.ex",
            "#{@web}/cms/site_context.ex",
            "#{@web}/cms/layouts.ex",
            "#{@web}/cms/page_html.ex",
            "#{@web}/live_preview.ex",
            "#{@web}/controllers/error_html.ex",
            "#{@web}/controllers/error_html/404.html.heex",
            "#{@web}/controllers/error_html/500.html.heex",
            "#{@web}/cms/lockdown_controller.ex",
            "#{@web}/cms/lockdown_html.ex"
          ] do
        file = Path.join(dir, path)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, IgniterCase.source(planned, path))
        file
      end

    {:ok, modules, %{compile_warnings: compile_warnings, runtime_warnings: runtime_warnings}} =
      files
      |> Enum.filter(&String.ends_with?(&1, ".ex"))
      |> Kernel.ParallelCompiler.compile(return_diagnostics: true)

    # The application compiles with --warnings-as-errors.
    [] = compile_warnings ++ runtime_warnings

    on_exit(fn ->
      File.rm_rf!(dir)

      for module <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    sources =
      Map.new(
        ["#{@web}/controllers/error_html.ex", "#{@web}/cms/lockdown_html.ex"],
        &{&1, IgniterCase.source(planned, &1)}
      )

    {:ok, sources: sources}
  end

  # Compiled in setup_all, so not named literally: the compiler would warn.
  defp lockdown(conn, action, params) do
    conn = conn |> Plug.Test.init_test_session(%{}) |> Phoenix.Controller.put_format("html")
    Module.concat(RenderSiteWeb, CMS.LockdownController).call(%{conn | params: params}, action)
  end

  defp site_conn(conn), do: Phoenix.Controller.put_root_layout(conn, html: {RenderSiteWeb.CMS.Layouts, :root})

  # The steps Brando.LivePreview.render/4 takes with a target, which reads the
  # configured application's LivePreview rather than this one.
  test "the live preview renders a page with the CMS template, inside the CMS layout", %{conn: conn} do
    # As brando.gen.site configures it.
    put_test_env(:page_html_module, RenderSiteWeb.CMS.PageHTML)
    [target] = Spark.Dsl.Extension.get_entities(Module.concat(RenderSiteWeb, LivePreview), [:live_preview])
    assert target.schema == Brando.Pages.Page

    page = %Brando.Pages.Page{template: "index.html", uri: "index", language: :en, rendered_blocks: "<p>Edited</p>"}
    assigns = Map.new(target.assigns, &{&1.key, &1.value_fn.(page, :en)})
    assert %{identity: %{}, partials: %{}} = assigns

    {html_module, template} = target.template.(page)
    inner = render_to_string(html_module, String.replace(template, ".html", ""), "html", Map.put(assigns, :page, page))
    assert inner =~ ~s(<main id="content">)

    assert target.site_assigns
    {layout, name} = target.layout.(page)
    root_assigns = Map.merge(assigns, %{conn: conn, language: "en", inner_content: {:safe, inner}})
    html = render_to_string(layout, to_string(name), "html", root_assigns)
    assert html =~ ~s(<html class="no-js" lang="en">)
    assert html =~ "<p>Edited</p>"
    assert target.template_section.(page) == "index"

    # The preview caches the assigns for its session, and an update replaces only <main>: a
    # language change must recompute every assign (all read the language) and render the layout.
    assert Enum.sort(target.reassign_on_change) == Enum.sort(Enum.map(target.assigns, &{&1.key, [:language]}))
    assert [:language] in target.rerender_on_change
  end

  test "a missing CMS page renders only the error, inside the layout it already has", %{conn: conn} do
    html = render_to_string(RenderSiteWeb.ErrorHTML, "404", "html", conn: site_conn(conn))
    assert html =~ ~s(class="error-page")
    # The installed frontend's modules.css gives `.page-section > .inner` the page's gutters.
    assert html |> Floki.parse_fragment!() |> Floki.find("main > section.page-section > .inner > h1") |> Floki.text() ==
             "Page not found"

    refute html =~ "<html"
  end

  test "endpoint errors render the error inside the site's root layout", %{conn: conn} do
    for {status, text} <- [{"404", "Page not found"}, {"500", "Something went wrong"}] do
      html = render_to_string(RenderSiteWeb.ErrorHTML, status, "html", conn: conn)
      assert html =~ ~s(<html class="no-js" lang="en">)
      assert html =~ ~s(id="top")
      assert html =~ text
    end

    assert render_to_string(RenderSiteWeb.ErrorHTML, "401", "html", []) == "Unauthorized"
  end

  test "endpoint errors render the site's footer fragment, unless the conn has its own", %{conn: conn} do
    Cachex.clear(:query)
    on_exit(fn -> Cachex.clear(:query) end)

    Brando.Factory.insert(:fragment,
      parent_key: "partials",
      key: "footer",
      rendered_blocks: "<p>Site footer</p>"
    )

    assert render_to_string(RenderSiteWeb.ErrorHTML, "404", "html", conn: conn) =~ "<p>Site footer</p>"

    own = Plug.Conn.assign(conn, :partials, %{})
    refute render_to_string(RenderSiteWeb.ErrorHTML, "404", "html", conn: own) =~ "Site footer"
  end

  test "an error page whose partials cannot be read keeps the layout without them", %{conn: conn} do
    previous = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous) end)

    # Not a language the fragments' column takes, so the query raises.
    conn = Plug.Conn.assign(conn, :language, "xx")

    log =
      capture_log(fn ->
        html = render_to_string(RenderSiteWeb.ErrorHTML, "500", "html", conn: conn)
        assert html =~ ~s(<html class="no-js" lang="xx">)
        assert html =~ ~s(id="top")
        assert html =~ "Something went wrong"
      end)

    assert log =~ "The error page rendered without the partials"
    refute log =~ "without the site's layout"
  end

  test "without a conn, as phx.new's error test renders them, the pages render only the message" do
    html = render_to_string(RenderSiteWeb.ErrorHTML, "404", "html", [])
    assert html =~ "Page not found"
    refute html =~ "<html"
  end

  test "a layout that raises leaves a 500 page without it, and logs the layout's error", %{conn: conn} do
    # The layout's lang={@language} cannot render a map.
    conn = Plug.Conn.assign(conn, :language, %{broken: true})

    log =
      capture_log(fn ->
        html = render_to_string(RenderSiteWeb.ErrorHTML, "500", "html", conn: conn)
        assert html =~ "<html"
        assert html =~ "Something went wrong"
        refute html =~ ~s(id="top")
      end)

    assert log =~ "The error page rendered without the site's layout"
  end

  test "on a multi-site installation the error and lockdown pages default to the site's language", %{
    conn: conn,
    sources: sources
  } do
    put_test_env(:tenancy_mode, :multi)
    Tenant.Cache.clear()

    try do
      {:ok, site} =
        Tenant.Registry.create_site(%{
          name: "Acme",
          key: "acme",
          languages: ["en", "no"],
          default_language: "no",
          status: :active,
          delivery_mode: :dynamic
        })

      {:ok, _} = Tenant.Registry.create_environment(site, %{name: "Production", key: "production", live: true})
      Tenant.Cache.warm()
      Tenant.put_prefix("tenant_acme_production")

      # The layout cannot render a map as its lang: the page renders without it
      conn = Plug.Conn.assign(conn, :language, %{broken: true})

      capture_log(fn ->
        assert render_to_string(RenderSiteWeb.ErrorHTML, "500", "html", conn: conn) =~ ~s(<html lang="no">)
      end)

      for {path, source} <- sources do
        refute source =~ "Brando.config(:default_language)", path
        assert source =~ "Brando.Languages.default_language()", path
      end
    after
      Tenant.put_prefix(nil)
      Tenant.Cache.clear()
    end
  end

  defp unlock_site do
    :post
    |> Plug.Test.conn("http://www.acme.test/coming-soon", %{"password" => "fixture-visitor"})
    |> Plug.Test.init_test_session(%{})
    |> Brando.router().call([])
  end

  defp visit_site(unlocked) do
    :get
    |> Plug.Test.conn("http://www.acme.test/")
    |> Plug.Test.init_test_session(get_session(unlocked))
    |> Brando.Plug.Lockdown.call([])
  end

  test "the lockdown page resolves the site's tenant", %{conn: conn} do
    put_test_env(:tenancy_mode, :multi)
    Tenant.Cache.clear()
    Tenant.put_prefix("tenant_other_production")

    try do
      unknown = lockdown(%{conn | host: "unknown.test"}, :index, %{})
      assert unknown.status == 404
      assert Tenant.current_prefix() == nil

      {:ok, site} =
        Tenant.Registry.create_site(%{
          name: "Acme",
          key: "acme",
          languages: ["en"],
          default_language: "en",
          status: :active,
          delivery_mode: :dynamic
        })

      {:ok, _} =
        Tenant.Registry.create_environment(
          site,
          %{
            name: "Production",
            key: "production",
            live: true,
            domain: "www.acme.test"
          },
          actor: :system
        )

      put_test_env(:router_module, Module.concat(RenderSiteWeb, Router))
      put_test_env(:lockdown_password, "fixture-visitor")
      put_test_env(:lockdown, true)
      assert Brando.router().__brando_lockdown__?()

      configured = unlock_site()
      assert get_session(configured, :lockdown_authorized) == "site:#{site.id}"
      refute visit_site(configured).halted

      lock = Repo.insert!(%Brando.Sites.Lockdown{site_id: site.id})
      assert redirected_to(visit_site(configured)) == "/coming-soon"
      unlocked = unlock_site()
      assert get_session(unlocked, :lockdown_authorized) == lock.id
      put_test_env(:lockdown, false)
      refute visit_site(unlocked).halted

      # The site's schema is not migrated here: the page's palettes CSS
      # querying it shows the page renders in the site's context.
      error = assert_raise Plug.Conn.WrapperError, fn -> lockdown(%{conn | host: "www.acme.test"}, :index, %{}) end
      assert error.conn.assigns.current_site.id == site.id
      # Postgres names the relation unquoted; the query, which the message
      # only sometimes carries, quotes schema and table apart
      assert Exception.message(error) =~ ~r/tenant_acme_production"?\."?content_palettes/
    after
      Tenant.put_prefix(nil)
      Tenant.Cache.clear()
    end
  end

  test "the lockdown page offers the password form only when a password is configured", %{conn: conn} do
    locked = lockdown(conn, :index, %{})
    assert locked.status == 200
    assert locked.resp_body =~ ~s(<meta name="robots" content="noindex")
    refute locked.resp_body =~ ~s(name="password")

    put_test_env(:lockdown_password, "open-sesame")
    form = lockdown(conn, :index, %{})
    assert form.resp_body =~ ~s(action="/coming-soon")
    assert form.resp_body =~ ~s(name="password")
  end

  test "the right password unlocks the session and a wrong one shows the form again", %{conn: conn} do
    put_test_env(:lockdown_password, "open-sesame")

    wrong = lockdown(conn, :unlock, %{"password" => "nope"})
    assert wrong.status == 401
    assert wrong.resp_body =~ ~s(role="alert")
    refute Plug.Conn.get_session(wrong, :lockdown_authorized)

    right = lockdown(conn, :unlock, %{"password" => "open-sesame"})
    assert Phoenix.ConnTest.redirected_to(right) == "/"
    assert Plug.Conn.get_session(right, :lockdown_authorized)
  end

  test "an empty password is no password: no form, and an empty answer is refused", %{conn: conn} do
    put_test_env(:lockdown_password, "")

    refute lockdown(conn, :index, %{}).resp_body =~ ~s(name="password")

    empty = lockdown(conn, :unlock, %{"password" => ""})
    assert empty.status == 401
    refute Plug.Conn.get_session(empty, :lockdown_authorized)
  end
end

defmodule Mix.Brando.Igniter.SiteRoutesTest do
  # What mix brando.gen.site plans on a new install, and how it takes over
  # the homepage and routes an application already has.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Site,
    only: [
      project: 0,
      project: 1,
      generate: 1,
      generate: 2,
      fresh: 0,
      fresh: 1,
      install: 1,
      install: 2,
      planned: 0,
      planned: 1
    ]

  alias Brando.IgniterCase
  alias Brando.IgniterCase.Site

  @phx_home Site.phx_home()
  @phx_page_controller Site.phx_page_controller()

  # A new application's router with `routes` in its browser scope, and
  # `pipeline` as its browser pipeline.
  defp fresh_router(routes, pipeline \\ :browser) do
    %{
      "lib/studio_web/router.ex" => """
      defmodule StudioWeb.Router do
        use StudioWeb, :router
        pipeline #{inspect(pipeline)} do
          plug :accepts, ["html"]
        end
        scope "/", StudioWeb do
          pipe_through #{inspect(pipeline)}
          #{routes}
        end
      end
      """
    }
  end

  describe "a new install" do
    test "says what seeds the homepage in its tenancy mode" do
      none = planned()
      assert Enum.any?(none.notices, &(&1 =~ "mix brando.setup seeds a published\nindex page"))

      single = install(fresh(), ["--yes", "--tenancy-mode", "single", "--site-key", "acme"])

      assert Enum.any?(
               single.notices,
               &(&1 =~ "mix brando.setup creates the site and seeds a\npublished index page in it")
             )

      multi = planned(["--yes", "--tenancy-mode", "multi"])
      assert Enum.any?(multi.notices, &(&1 =~ "sites are created at /admin/sites, and each gets\na published index page"))
      refute Enum.any?(multi.notices, &(&1 =~ "mix brando.setup seeds"))
      assert Enum.any?(multi.notices, &(&1 =~ "seeds no content: sites, with theirs, are created at /admin/sites"))
      assert Enum.any?(single.notices, &(&1 =~ "prompts\nfor a superuser and creates the site, with its default content"))
    end

    test "adds the site, in place of phx.new's unchanged homepage" do
      result = planned()
      assert result.issues == []
      assert Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")

      router = IgniterCase.source(result, "lib/studio_web/router.ex")
      refute router =~ ~r/get\(?"\/", PageController, :home/
      assert router =~ ~r/get\(?"\/", StudioWeb.CMS.PageController, :index, as: :page/
      assert Enum.any?(result.notices, &(&1 =~ "CMS pages now answer /"))

      for path <- ["lib/studio_web/controllers/page_controller.ex", "lib/studio_web/controllers/page_html/home.html.heex"] do
        Igniter.Test.assert_unchanged(result, path)
      end
    end

    test "keeps a homepage the application has changed, without the site, with a notice" do
      for files <- [
            %{"lib/studio_web/controllers/page_html/home.html.heex" => @phx_home <> "<p>Our studio</p>\n"},
            %{
              "lib/studio_web/controllers/page_controller.ex" =>
                String.replace(@phx_page_controller, "render(conn, :home)", "render(conn, :home, news: [])")
            }
          ] do
        result = install(fresh(files))
        assert result.issues == []
        refute Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")
        assert IgniterCase.source(result, "lib/studio_web/router.ex") =~ ~r/get\(?"\/", PageController, :home/

        assert Enum.any?(
                 result.notices,
                 &(&1 =~ "is not the one mix phx.new generates, so it was kept" and
                     &1 =~ "mix brando.gen.site --replace-phoenix-home")
               )
      end
    end

    test "leaves the site out with --no-public-site, and a rerun does not add it" do
      result = install(fresh(), ["--yes", "--no-public-site"])
      assert result.issues == []
      refute Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")
      assert IgniterCase.source(result, "lib/studio_web/router.ex") =~ ~r/get\(?"\/", PageController, :home/

      rerun = result |> IgniterCase.apply_and_reload() |> install()
      assert rerun.issues == []
      refute Igniter.exists?(rerun, "lib/studio_web/cms/page_controller.ex")
      Igniter.Test.assert_unchanged(rerun, "lib/studio_web/router.ex")
    end

    test "leaves out a site it can't add, saying why and how to add it later, and installs the admin" do
      for {files, named, later} <- [
            {fresh_router(~s(live "/", HomeLive)), ~s(live "/", StudioWeb.HomeLive), "mix brando.gen.site\n"},
            {fresh_router(~s(get "/", PageController, :index)), ~s(get "/", StudioWeb.PageController, :index),
             "mix brando.gen.site\n"},
            {fresh_router(~s(get "/", PageController, :home\nget "/:slug", PostController, :show)),
             ~s(get "/:slug", StudioWeb.PostController, :show), "mix brando.gen.site --replace-phoenix-home\n"},
            {fresh_router(~s(get "/*path", SPAController, :show)), ~s(get "/*path", StudioWeb.SPAController, :show),
             "mix brando.gen.site\n"},
            {%{
               "lib/studio_web/router.ex" => """
               defmodule StudioWeb.Router do
                 use StudioWeb, :router
                 pipeline :browser do
                   plug :accepts, ["html"]
                 end
                 scope "/:locale", StudioWeb do
                   pipe_through :browser
                   get "/", PageController, :home
                 end
               end
               """
             }, ~s(get "/:locale", StudioWeb.PageController, :home), "mix brando.gen.site\n"}
          ] do
        result = install(fresh(files))
        assert result.issues == [], named
        router = IgniterCase.source(result, "lib/studio_web/router.ex")
        assert router =~ "admin_routes", named
        refute router =~ "brando_site", named
        refute Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex"), named

        assert Enum.any?(
                 result.notices,
                 &(&1 =~ "The CMS public site was not added: routes in the router already answer" and &1 =~ named and
                     String.ends_with?(&1, later))
               ),
               named
      end
    end

    test "leaves out the site when the router has no :browser pipeline for it" do
      api_only = %{
        "lib/studio_web/router.ex" => """
        defmodule StudioWeb.Router do
          use StudioWeb, :router
          pipeline :api do
            plug :accepts, ["json"]
          end
          scope "/api", StudioWeb do
            pipe_through :api
          end
        end
        """
      }

      for {files, later} <- [
            {api_only, "mix brando.gen.site\n"},
            {fresh_router(~s(get "/", PageController, :home), :public_browser),
             "mix brando.gen.site --replace-phoenix-home\n"}
          ] do
        result = install(fresh(files))
        assert result.issues == []
        router = IgniterCase.source(result, "lib/studio_web/router.ex")
        assert router =~ "admin_routes"
        refute router =~ "brando_site"
        refute router =~ ~r/pipe_through[ (]?:browser/
        refute Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")

        assert Enum.any?(
                 result.notices,
                 &(&1 =~ "The CMS public site was not added: the router has no :browser pipeline" and
                     String.ends_with?(&1, later))
               )
      end

      generated = fresh(api_only) |> install(["--yes", "--no-public-site"]) |> IgniterCase.apply_and_reload()
      assert [issue] = generate(generated, ["--yes"]).issues
      assert issue =~ "The router has no :browser pipeline"
    end

    test "has no --public-site: the site is the default, and mix brando.gen.site adds it later" do
      result = install(fresh(), ["--yes", "--public-site"])
      assert Enum.any?(result.issues, &(&1 =~ "add it to an installed application with mix brando.gen.site"))
    end
  end

  test "says how to add the SSG module a static build needs, until the application has one" do
    ssg_notice = "mix brando.gen.ssg writes one that lists each site's published pages"
    result = planned()
    assert Enum.any?(result.notices, &(&1 =~ ssg_notice))
    assert Enum.any?(result.notices, &(&1 =~ "requests the paths StudioWeb.SSG lists"))

    with_ssg = install(fresh(%{"lib/studio_web/ssg.ex" => "defmodule StudioWeb.SSG do\nend\n"}))
    refute Enum.any?(with_ssg.notices, &(&1 =~ ssg_notice))
  end

  test "homepage replacement is explicit and preserves Phoenix source files and nested routes" do
    result =
      project("""
      get "/", PageController, :home
      scope "/campaign" do
        get "/", PageController, :home
      end
      """)
      |> generate(["--replace-phoenix-home", "--yes"])

    assert result.issues == []

    for path <- [
          "lib/studio_web/controllers/page_controller.ex",
          "lib/studio_web/controllers/page_html/home.html.heex",
          "lib/studio_web/components/layouts/root.html.heex"
        ] do
      Igniter.Test.assert_unchanged(result, path)
    end

    source = IgniterCase.source(result, "lib/studio_web/router.ex")
    assert length(Regex.scan(~r/:home/, source)) == 1
    assert source =~ "CMS.SiteContext"
    assert source =~ "as: :page"
    assert IgniterCase.source(result, "config/brando.exs") =~ "page_html_module: StudioWeb.CMS.PageHTML"
    assert result.tasks == []
    rerun = result |> IgniterCase.apply_and_reload() |> generate()
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
  end

  test "a site generated before 0.55 still owns its routes through the controllers' old names" do
    generated = project() |> generate(["--replace-phoenix-home", "--yes"]) |> IgniterCase.apply_and_reload()
    path = "lib/studio_web/router.ex"
    router = IgniterCase.source(generated, path)
    assert router =~ "BrandoWeb.SEOController"
    legacy_router = String.replace(router, ~r/BrandoWeb\.(SEO|Sitemap|Preview)Controller/, "Brando.\\1Controller")

    legacy =
      generated
      |> Igniter.update_file(path, &Rewrite.Source.update(&1, :content, fn _ -> legacy_router end))
      |> IgniterCase.apply_and_reload()

    rerun = generate(legacy)
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
  end

  test "yes alone never claims an existing homepage and custom route ownership blocks" do
    for {route, options} <- [
          {~s(get "/", PageController, :home), ["--yes"]},
          {~s(get "/", LandingController, :index), ["--yes", "--replace-phoenix-home"]},
          {~s(get "/*path", SPAController, :show), ["--replace-phoenix-home"]},
          {~s(get "/robots.txt", RobotsController, :show), []},
          {~s(get "/:slug", ExistingController, :show), []},
          {~s(get "/:section/:slug", ExistingController, :show), []},
          {~s(resources "/:collection", ExistingController), []},
          {~s(forward "/", ExistingPlug), []}
        ] do
      result = project(route) |> generate(options)
      assert result.issues != []
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "parameterized routes outside CMS support paths keep their ownership" do
    result = project(~s(get "/blog/:slug", ExistingController, :show)) |> generate()
    assert result.issues == []
    assert IgniterCase.source(result, "lib/studio_web/router.ex") =~ ~s("/blog/:slug")
  end

  test "guidance records an explicit homepage answer and handles decline or closed input" do
    Mix.shell(Mix.Shell.Process)

    for {answer, accepted?} <- [{"yes", true}, {"no", false}, {:eof, false}] do
      send(self(), {:mix_shell_input, :prompt, answer})
      result = project() |> generate(["--interactive"])
      assert result.issues == [] == accepted?
      assert_received {:mix_shell, :prompt, _}
      unless accepted?, do: Igniter.Test.assert_unchanged(result)
    end
  end

  test "replacing the homepage retires the generated request test and preserves a customized one" do
    generated = """
    defmodule StudioWeb.PageControllerTest do
      use StudioWeb.ConnCase

      test "GET /", %{conn: conn} do
        conn = get(conn, ~p"/")
        assert html_response(conn, 200) =~ "Peace of mind from prototype to production"
      end
    end
    """

    path = "test/studio_web/controllers/page_controller_test.exs"

    result =
      IgniterCase.phoenix_project(
        files: %{
          "lib/studio_web/router.ex" => """
          defmodule StudioWeb.Router do
            use StudioWeb, :router
            import Brando.Router
            pipeline :browser do
              plug :accepts, ["html"]
            end
            admin_routes "/admin" do
              live "/", StudioAdmin.DashboardLive
            end
            scope "/", StudioWeb do
              pipe_through :browser
              get "/", PageController, :home
            end
          end
          """,
          path => generated
        }
      )
      |> generate(["--replace-phoenix-home", "--yes"])

    assert result.issues == []
    assert path in result.rms
    assert Enum.any?(result.notices, &String.contains?(&1, "Removed #{path}"))

    customized =
      IgniterCase.phoenix_project(
        files: %{
          "lib/studio_web/router.ex" => """
          defmodule StudioWeb.Router do
            use StudioWeb, :router
            import Brando.Router
            pipeline :browser do
              plug :accepts, ["html"]
            end
            admin_routes "/admin" do
              live "/", StudioAdmin.DashboardLive
            end
            scope "/", StudioWeb do
              pipe_through :browser
              get "/", PageController, :home
            end
          end
          """,
          path => """
          defmodule StudioWeb.PageControllerTest do
            use StudioWeb.ConnCase

            test "GET /", %{conn: conn} do
              conn = get(conn, ~p"/")
              assert html_response(conn, 200) =~ "Our studio"
            end

            test "GET /health", %{conn: conn} do
              assert get(conn, "/health").status == 200
            end
          end
          """
        }
      )
      |> generate(["--replace-phoenix-home", "--yes"])

    assert customized.issues == []
    assert customized.rms == []
    assert Enum.any?(customized.notices, &String.contains?(&1, "was preserved"))
  end

  test "site generation composes with installation and custom owned files block replacement" do
    result = install(fresh(), [])
    assert result.issues == []
    assert Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")

    customized =
      project("")
      |> Igniter.create_new_file(
        "lib/studio_web/cms/page_html.ex",
        "defmodule StudioWeb.CMS.PageHTML do\n def custom, do: :ok\nend"
      )
      |> generate(["--yes"])

    assert Enum.any?(customized.issues, &String.contains?(&1, "already contains different content"))
  end
end

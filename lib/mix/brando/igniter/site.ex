if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.Site do
    @moduledoc false
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    alias Igniter.Code.Common
    alias Igniter.Code.Function, as: CodeFunction
    alias Igniter.Project.Config
    alias Igniter.Project.Module, as: ProjectModule
    alias Mix.Brando.Igniter.Files
    alias Mix.Brando.Igniter.Install.Configuration
    alias Mix.Brando.Igniter.Install.PhoenixStatic
    alias Mix.Brando.Igniter.RouteInventory
    alias Mix.Brando.Igniter.Site.ErrorPages
    alias Mix.Brando.Igniter.Site.LivePreview
    alias Mix.Brando.Igniter.Site.PageController, as: CMSPageController
    alias Mix.Brando.Igniter.Site.PhoenixHome
    alias Mix.Brando.Igniter.Template
    alias Sourceror.Zipper

    @lockdown_path "/coming-soon"

    @doc """
    Plans the CMS public site. With `installing: true` (a new install, where
    the site is the default) phx.new's homepage route is replaced while its
    controller and template are unchanged, and a changed or declined homepage
    is kept, without the site, with a notice. `mix brando.gen.site` asks for
    `--replace-phoenix-home` or an interactive answer instead.
    """
    def plan(igniter, project, options) do
      controller = Module.concat(project.web_module, CMS.PageController)
      html = Module.concat(project.web_module, CMS.PageHTML)

      with {:ok, igniter, configured} <- Configuration.read(igniter, :page_html_module),
           :ok <- configured_html(configured, html),
           {:ok, {igniter, _, router}} <- ProjectModule.find_module(igniter, project.router),
           {:ok, state} <- ownership(router, project, controller, options),
           :ok <- browser_pipeline(router, state, options),
           {:ok, igniter} <- replace_home(igniter, project, state.home?, options) do
        igniter
        |> files(project, state.lockdown)
        |> Config.configure_new("brando.exs", :brando, [:page_html_module], html)
        |> routes(project, state, controller)
        |> PhoenixStatic.robots(project)
        |> PhoenixStatic.icons(project)
        |> home_test(project, state)
        |> lockdown_notice(state.lockdown)
        |> ErrorPages.plan(project)
        |> LivePreview.plan(project)
        |> pages_notice(project)
        |> ssg_notice(project)
      else
        {:skip, %Igniter{} = igniter} -> igniter
        {:skip, reason, home?} -> skipped_notice(igniter, reason, home?)
        {:error, %Igniter{} = igniter} -> igniter
        {:error, message} -> Igniter.add_issue(igniter, message)
      end
    end

    @doc """
    Says how to add the application's SSG module when it has none: a static
    build reads the paths to request from it, and fails without it.
    """
    def ssg_notice(igniter, project) do
      module = Module.concat(project.web_module, SSG)

      case ProjectModule.module_exists(igniter, module) do
        {true, igniter} ->
          igniter

        {false, igniter} ->
          Igniter.add_notice(igniter, """
          A static build of a site (delivery mode static, from /admin/config/publishing or
          mix brando.ssg) requests the paths #{inspect(module)} lists, and there is no such
          module yet. mix brando.gen.ssg writes one that lists each site's published pages.
          """)
      end
    end

    # Read after the installer configured tenancy, so a new install's mode counts
    defp pages_notice(igniter, project) do
      {igniter, seeded_by} =
        case Configuration.read(igniter, :tenancy_mode) do
          {:ok, igniter, :single} ->
            {igniter, "mix brando.setup creates the site and seeds a\npublished index page in it"}

          {:ok, igniter, :multi} ->
            {igniter, "sites are created at /admin/sites, and each gets\na published index page"}

          {:ok, igniter, _none} ->
            {igniter, "mix brando.setup seeds a published\nindex page"}

          {:error, _message} ->
            {igniter,
             "mix brando.setup, or creating a site at /admin/sites with\nmulti-site tenancy, seeds a published index page"}
        end

      Igniter.add_notice(igniter, """
      CMS pages are prepared under #{inspect(project.web_module)}.CMS.
      The root page and unmatched public paths use published Brando pages.
      Phoenix controllers, templates and layouts remain available in your application.
      No content was created by this plan: #{seeded_by}, or create one yourself in /admin/pages with URI index and
      template index.html. Until then / has no page to render.
      """)
    end

    defp configured_html(nil, _), do: :ok
    defp configured_html(html, html), do: :ok

    defp configured_html(configured, _),
      do:
        {:error,
         "Existing :page_html_module #{inspect(configured)} owns page rendering. Integrate CMS templates explicitly."}

    defp ownership(router, project, controller, options) do
      routes = router |> RouteInventory.read() |> Enum.map(&current_module/1)
      owned = Enum.filter(routes, &(&1.module == controller))
      expected = declarations(controller)
      others = if owned == [], do: routes, else: routes -- expected
      home = %{kind: :get, path: "/", module: Module.concat(project.web_module, PageController), action: :home}
      home? = home in others
      conflicts = Enum.filter(others -- [home], &conflicting_route?/1)

      cond do
        not Enum.any?(routes, &(&1.kind == :admin_routes)) ->
          {:error, "Run mix brando.install first; a new install adds the CMS site unless given --no-public-site."}

        conflicts != [] ->
          conflict(
            options,
            "Existing public routes own the homepage, a catch-all or a CMS support path (#{describe(conflicts)}). Review/remove those declarations explicitly before generating the CMS site. --replace-phoenix-home only replaces the Phoenix PageController.home route at /.",
            {"routes in the router already answer the homepage, every path, or a path the site serves (/robots.txt, /sitemaps/:file, /__p__/:preview_key, /__ssg_preview__/:token/*path): #{describe(conflicts)}",
             "move or remove those routes"},
            home?
          )

        owned != [] &&
            (Enum.sort(owned) != Enum.sort(Enum.take(expected, -2)) || not Enum.all?(expected, &(&1 in routes))) ->
          conflict(
            options,
            "CMS page routes are partially configured or customized. Integrate them explicitly before rerunning.",
            {"the router's CMS page routes are partially configured or customized", "integrate them explicitly"},
            home?
          )

        true ->
          {:ok, %{home?: home?, home: home, present?: owned != [], lockdown: lockdown(routes, project)}}
      end
    end

    # A new install leaves out a site it can't add, and installs the admin;
    # mix brando.gen.site, asked for the site, fails.
    defp conflict(options, issue, reason, home?),
      do: if(options[:installing], do: {:skip, reason, home?}, else: {:error, issue})

    defp skipped_notice(igniter, {reason, action}, home?) do
      Igniter.add_notice(igniter, """
      The CMS public site was not added: #{reason}. The admin is installed without it.
      To add the site, #{action}, then run: mix brando.gen.site#{if home?, do: " --replace-phoenix-home"}
      """)
    end

    defp describe(routes), do: Enum.map_join(routes, ", ", &describe_route/1)

    defp describe_route(%{kind: :unknown}), do: "a route with a dynamic path"

    defp describe_route(route) do
      [
        ~s(#{route.kind} "#{route.path}"),
        route.module && inspect(route.module),
        is_atom(route.action) && route.action && inspect(route.action)
      ]
      |> Enum.filter(& &1)
      |> Enum.join(", ")
    end

    # The site's routes and the lockdown page pipe through :browser.
    defp browser_pipeline(_router, %{present?: true, lockdown: lockdown}, _options) when lockdown != :missing, do: :ok

    defp browser_pipeline(router, state, options) do
      case CodeFunction.move_to_function_call(router, :pipeline, 2, &CodeFunction.argument_equals?(&1, 0, :browser)) do
        {:ok, _} ->
          :ok

        :error ->
          conflict(
            options,
            "The router has no :browser pipeline, which the CMS routes pipe through. Add one, or name the pipeline that sets up browser requests :browser, before generating the CMS site.",
            {"the router has no :browser pipeline, which the site's routes pipe through",
             "add one, or name the pipeline that sets up browser requests :browser"},
            state.home?
          )
      end
    end

    # Brando.Plug.Lockdown redirects to lockdown_path(conn, :index). Routes an
    # application already has at /coming-soon, like the ones the retired
    # install.sh skeleton wrote, keep serving it.
    defp lockdown(routes, project) do
      controller = lockdown_controller(project)

      foreign =
        Enum.filter(routes, fn route ->
          route.module != controller and route.kind not in [:unknown, :admin_routes] and
            not String.contains?(route.path, "*") and RouteInventory.covers?(route, @lockdown_path)
        end)

      cond do
        Enum.any?(routes, &(&1.module == controller)) -> :present
        foreign != [] -> {:foreign, foreign}
        true -> :missing
      end
    end

    defp lockdown_controller(project), do: Module.concat(project.web_module, CMS.LockdownController)

    defp lockdown_notice(igniter, {:foreign, routes}) do
      Igniter.add_notice(igniter, """
      #{Enum.map_join(routes, ", ", &inspect(&1.module))} already serve #{@lockdown_path}, so no
      lockdown page was generated. Before using password protection, add
      plug Brando.Plug.Lockdown first in :brando_site. Keep the visitor GET
      and POST outside it, with lockdown_path(conn, :index) for the GET.
      Resolve the tenant and call Brando.Plug.Lockdown.authorize_session/1
      after checking the password. See Lockdown in the installation guide.
      """)
    end

    defp lockdown_notice(igniter, _lockdown) do
      Igniter.add_notice(igniter, """
      For password protection, check that :brando_site runs Brando.Plug.Lockdown,
      configure :brando, :lockdown_password at runtime and use Configuration → Utilities.
      See Lockdown in the installation guide.
      """)
    end

    # A router this task wrote before 0.55 routes the support paths to the
    # controllers' deprecated names; they are the same declarations.
    defp current_module(route) do
      case Brando.Deprecated.RenamedModules.new_name(route.module) do
        nil -> route
        module -> %{route | module: module}
      end
    end

    defp conflicting_route?(route) do
      route.kind == :unknown || String.contains?(route.path, "*") ||
        Enum.any?(
          ["/", "/robots.txt", "/__p__/:preview_key", "/__ssg_preview__/:token/*path", "/sitemaps/:file"],
          fn path ->
            RouteInventory.covers?(route, path)
          end
        )
    end

    defp replace_home(igniter, _project, false, _options), do: {:ok, igniter}

    defp replace_home(igniter, project, true, options) do
      if options[:installing],
        do: install_home(igniter, project, options),
        else: generate_home(igniter, options)
    end

    defp generate_home(igniter, options) do
      cond do
        options[:replace_phoenix_home] == true ->
          {:ok, igniter}

        options[:replace_phoenix_home] == false ->
          {:error, "The Phoenix homepage was kept. CMS root routing requires --replace-phoenix-home."}

        options[:interactive] ->
          with :ok <- confirm_home("Supply --replace-phoenix-home for unattended use."), do: {:ok, igniter}

        true ->
          {:error,
           "Phoenix already owns /. Use --replace-phoenix-home to explicitly replace that route, or keep the current public site. Its controller and templates will be preserved."}
      end
    end

    # A new install takes / from phx.new's own homepage, and keeps one the
    # application has made its own, or one the user chose to keep.
    defp install_home(igniter, project, options) do
      if options[:interactive] do
        case confirm_home("Without --interactive, phx.new's own homepage is replaced and a changed one kept.") do
          :ok -> {:ok, igniter}
          {:error, "The Phoenix homepage was kept." <> _} -> {:skip, kept_home_notice(igniter, "was kept")}
          error -> error
        end
      else
        case PhoenixHome.unchanged?(igniter, project) do
          {igniter, true} ->
            {:ok,
             Igniter.add_notice(igniter, """
             CMS pages now answer /, in place of phx.new's homepage route. #{inspect(project.web_module)}.PageController
             and its templates remain. To keep phx.new's homepage instead, install with
             `mix brando.install --no-public-site` (or `mix igniter.install brando --no-public-site`).
             """)}

          {igniter, false} ->
            {:skip, kept_home_notice(igniter, "is not the one mix phx.new generates, so it was kept")}
        end
      end
    end

    defp kept_home_notice(igniter, why) do
      Igniter.add_notice(igniter, """
      The Phoenix homepage at / (PageController.home) #{why}, and the CMS public site was not
      generated. To serve CMS pages, with the route at / replaced (its controller and templates remain):
        mix brando.gen.site --replace-phoenix-home
      or answer the question with: mix brando.gen.site --interactive
      """)
    end

    defp confirm_home(unattended) do
      case Mix.Brando.prompt("+ Replace the Phoenix homepage route with CMS pages? [y/N]") |> String.downcase() do
        answer when answer in ["y", "yes"] ->
          :ok

        answer when answer in ["", "n", "no"] ->
          {:error, "The Phoenix homepage was kept. No CMS site changes were accepted."}

        _ ->
          {:error, "Expected yes or no for homepage ownership. #{unattended}"}
      end
    rescue
      error in [Mix.Error, ErlangError] -> {:error, Exception.message(error)}
    end

    defp home_test(igniter, _project, %{home?: false}), do: igniter

    defp home_test(igniter, project, _state) do
      path = "test/#{Macro.underscore(project.web_module)}/controllers/page_controller_test.exs"

      if Igniter.exists?(igniter, path) do
        igniter = Igniter.include_existing_file(igniter, path)
        contents = igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

        if generated_home_test?(contents, project) do
          igniter
          |> Igniter.rm(path)
          |> Igniter.add_notice("""
          Removed #{path}. It asserted the Phoenix homepage that CMS pages now own.
          Its controller, templates and layouts remain; write request tests against
          published pages when your content setup is in place.
          """)
        else
          Igniter.add_notice(igniter, """
          #{path} was preserved and still expects the replaced Phoenix homepage.
          Update its expectations for CMS pages before running the test suite.
          """)
        end
      else
        igniter
      end
    end

    # Recognizes the unmodified `mix phx.new` homepage request test, which cannot
    # pass once CMS pages own `/`. Customized tests are preserved with a notice.
    defp generated_home_test?(contents, project) do
      case Sourceror.parse_string(contents) do
        {:ok, ast} ->
          {_ast, %{module: module, tests: tests}} =
            Macro.prewalk(ast, %{module: nil, tests: []}, fn
              {:defmodule, _, [{:__aliases__, _, segments} | _]} = node, acc ->
                {node, %{acc | module: acc.module || Module.concat(segments)}}

              # Sourceror wraps literals in :__block__ nodes, so a test name
              # arrives as {:__block__, meta, ["GET /"]} rather than a binary.
              {:test, _, [{:__block__, _, [name]} | _]} = node, acc when is_binary(name) ->
                {node, %{acc | tests: [name | acc.tests]}}

              node, acc ->
                {node, acc}
            end)

          module == Module.concat(project.web_module, PageControllerTest) and
            length(tests) == 1 and String.contains?(contents, ~s(~p"/")) and
            String.contains?(contents, "html_response(conn, 200)")

        _ ->
          false
      end
    end

    defp files(igniter, project, lockdown) do
      lockdown_files =
        if match?({:foreign, _}, lockdown),
          do: [],
          else: [{"lockdown_controller.ex", CMS.LockdownController}, {"lockdown_html.ex", CMS.LockdownHTML}]

      igniter = CMSPageController.plan(igniter, project)

      Enum.reduce(
        [
          {"html.ex", CMS.PageHTML},
          {"layouts.ex", CMS.Layouts},
          {"context.ex", CMS.SiteContext}
        ] ++ lockdown_files,
        igniter,
        fn {template, suffix}, igniter ->
          module = Module.concat(project.web_module, suffix)
          path = "lib/#{Macro.underscore(module)}.ex"
          binding = [web_module: inspect(project.web_module), module: inspect(module)]

          case Template.render(igniter, "brando.gen.site", template, binding) do
            {:ok, igniter, source} -> Files.create(igniter, path, source)
            {:error, message} -> Igniter.add_issue(igniter, message)
          end
        end
      )
    end

    defp routes(igniter, project, state, controller) do
      ProjectModule.find_and_update_module!(igniter, project.router, fn router ->
        router
        |> remove_homepage(state)
        |> ensure_site_routes(project, controller, state)
      end)
    end

    defp remove_homepage(router, %{home?: false}), do: router

    defp remove_homepage(router, state) do
      Common.remove_all_matches(router, fn call ->
        CodeFunction.function_call?(call, :get, [3, 4]) && RouteInventory.at(call) == [state.home]
      end)
    end

    # A site generated before the lockdown page gets its routes on a rerun.
    defp ensure_site_routes(router, project, _controller, %{present?: true, lockdown: :missing}) do
      with {:ok, pipeline} <- site_pipeline(router),
           {:ok, body} <- Common.move_to_do_block(pipeline),
           {:ok, first} <- CodeFunction.move_to_function_call_in_current_scope(body, :plug, [1, 2]),
           router = first |> Common.add_code("plug Brando.Plug.Lockdown", placement: :before) |> Zipper.topmost(),
           {:ok, pipeline} <- site_pipeline(router) do
        {:ok, Common.add_code(pipeline, lockdown_scope(project), placement: :before)}
      else
        _ ->
          {:warning,
           "The :brando_site pipeline has no plug to add Brando.Plug.Lockdown before; the lockdown routes were not added. See the lockdown section of the generators guide."}
      end
    end

    defp ensure_site_routes(router, _project, _controller, %{present?: true}), do: {:ok, router}

    defp ensure_site_routes(router, project, controller, state) do
      lockdown? = state.lockdown == :missing

      case site_pipeline(router) do
        :error ->
          {:ok,
           Common.add_code(router, """
           pipeline :brando_site do
             #{if lockdown?, do: "plug Brando.Plug.Lockdown"}
             plug #{inspect(project.web_module)}.CMS.SiteContext
           end

           #{if lockdown?, do: lockdown_scope(project)}

           scope "/" do
             pipe_through [:browser, :brando_site]
             get "/robots.txt", BrandoWeb.SEOController, :robots
             get "/__p__/:preview_key", BrandoWeb.PreviewController, :show
             get "/__ssg_preview__/:token/*path", Brando.SSG.PreviewController, :show
             get "/sitemaps/:file", BrandoWeb.SitemapController, :show
             get "/", #{inspect(controller)}, :index, as: :page
             get "/*path", #{inspect(controller)}, :show, as: :page
           end
           """)}

        {:ok, _} ->
          {:error, "An existing :brando_site pipeline requires explicit integration."}
      end
    end

    defp site_pipeline(router),
      do: CodeFunction.move_to_function_call(router, :pipeline, 2, &CodeFunction.argument_equals?(&1, 0, :brando_site))

    # Outside :brando_site, whose lockdown plug would redirect the page to itself.
    defp lockdown_scope(project) do
      controller = inspect(lockdown_controller(project))

      """
      scope "#{@lockdown_path}" do
        pipe_through :browser
        get "/", #{controller}, :index, as: :lockdown
        post "/", #{controller}, :unlock, as: :lockdown
      end
      """
    end

    defp declarations(controller) do
      Enum.map(
        [
          {"/robots.txt", BrandoWeb.SEOController, :robots},
          {"/__p__/:preview_key", BrandoWeb.PreviewController, :show},
          {"/__ssg_preview__/:token/*path", Brando.SSG.PreviewController, :show},
          {"/sitemaps/:file", BrandoWeb.SitemapController, :show},
          {"/", controller, :index},
          {"/*path", controller, :show}
        ],
        fn {path, module, action} ->
          %{kind: :get, path: path, module: module, action: action}
        end
      )
    end
  end
else
  defmodule Mix.Brando.Igniter.Site do
    @moduledoc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end

defmodule Mix.Brando.Igniter.InstallTest do
  use ExUnit.Case, async: false

  alias Brando.IgniterCase
  alias Mix.Tasks.Brando.Install

  defp project(files \\ %{}) do
    IgniterCase.phoenix_project(
      files:
        Map.merge(
          %{
            "config/config.exs" => """
            import Config
            config :studio, StudioWeb.Endpoint, secret_key_base: "existing-secret", live_view: [signing_salt: "existing-lv-salt"]
            import_config "dev.exs"
            """,
            "config/dev.exs" => "import Config\n",
            "assets/css/app.css" => "/* Existing Phoenix assets */",
            "lib/studio_web/gettext.ex" => "defmodule StudioWeb.Gettext do\n use Gettext.Backend, otp_app: :studio\nend\n"
          },
          files
        )
    )
  end

  defp install(igniter, args \\ []), do: Igniter.compose_task(igniter, Install, args)

  test "plans core installation without replacing Phoenix files, secrets or dependencies" do
    igniter = project() |> install()
    assert igniter.issues == []
    assert igniter.warnings == []
    refute_received {:mix_shell, :prompt, _}

    for path <- ["assets/css/app.css", "test/existing_test.exs", "lib/studio_web/gettext.ex"] do
      Igniter.Test.assert_unchanged(igniter, path)
    end

    assert IgniterCase.source(igniter, "mix.exs") =~ ~s({:brando, path: "../framework"})
    assert IgniterCase.source(igniter, "config/config.exs") =~ "existing-secret"
    assert IgniterCase.source(igniter, "config/config.exs") =~ "existing-lv-salt"
    assert IgniterCase.source(igniter, "config/brando.exs") =~ "tenancy_mode: :none"
    assert IgniterCase.source(igniter, "lib/studio_web/endpoint.ex") =~ "preserve-this-salt"

    # The release's own module definitions, planned after boot
    assert IgniterCase.source(igniter, "config/brando.exs") =~
             ~r/config :brando, Brando.Content.Definitions,\s+release_path: "priv\/modules"\n/

    # Live previews are sandboxed and connect from origin null, to a socket of their own
    assert IgniterCase.source(igniter, "lib/studio_web/endpoint.ex") =~
             ~r{socket\(?\s*"/__livepreview/socket",\s*BrandoAdmin.LivePreviewSocket,\s*websocket: \[check_origin: false\],\s*longpoll: false}

    # Each site's requests are counted first, whatever answers them
    assert IgniterCase.source(igniter, "lib/studio_web/endpoint.ex") =~
             ~r/plug\(?Brando.Plug.Usage\)?\n\s*plug\(?Brando.Plug.SiteAssets\)?\n\s*plug\(?Plug.Static/

    assert IgniterCase.source(igniter, "lib/studio_web.ex") =~ "helpers: true"

    router = IgniterCase.source(igniter, "lib/studio_web/router.ex")
    assert router =~ ~s("/health", HealthController, :show)
    assert router =~ "api_pipeline: :brando_api"
    assert router =~ "StudioAdmin.DashboardLive"

    application = IgniterCase.source(igniter, "lib/studio/application.ex")
    assert application =~ "Studio.Presence"

    # The endpoint stops first, draining its sockets while presence still runs
    [before_endpoint, _] = String.split(application, "StudioWeb.Endpoint", parts: 2)
    assert before_endpoint =~ "Studio.Presence"
    assert before_endpoint =~ ~r/^\s*Brando,?$/m
    assert application =~ "Brando.System.initialize()"
    assert application =~ "case Supervisor.start_link"
    assert application =~ "error ->"

    Igniter.Test.assert_creates(igniter, "lib/studio_admin/gettext.ex")
    Igniter.Test.assert_creates(igniter, "priv/repo/migrations/20260101000250_brando_170_add_authorization_groups.exs")
    assert IgniterCase.source(igniter, "assets/backend/package.json") =~ "file:.yalc/@brandocms/brandojs"
    assert [{"deps.get", []} | _] = igniter.tasks

    assert Enum.all?(igniter.tasks, fn {task, _} ->
             task in ["brando.assets.copy", "brando.install.secrets", "deps.get"]
           end)
  end

  test "existing admin route ownership blocks before planning source changes" do
    for route <- [
          ~s(get "/admin", ExistingController, :index),
          ~s(scope "/admin" do\n get "/reports", ReportsController, :index\nend)
        ] do
      result =
        project(%{
          "lib/studio_web/router.ex" => """
          defmodule StudioWeb.Router do
            use StudioWeb, :router
            #{route}
          end
          """
        })
        |> install(["--yes"])

      assert Enum.any?(result.issues, &String.contains?(&1, "already owns /admin"))
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "existing Phoenix authentication tables require explicit integration" do
    for migration <- ["20200101000000_create_users.exs", "20200101000000_create_users_auth_tables.exs"],
        table <- [:users, :users_tokens],
        operation <- [:create, :create_if_not_exists] do
      result =
        project(%{
          "priv/repo/migrations/#{migration}" => """
          defmodule Studio.Repo.Migrations.ExistingUsers do
            use Ecto.Migration
            def change do
              #{operation} table(#{inspect(table)}) do
                add :email, :string
              end
            end
          end
          """
        })
        |> install(["--yes"])

      assert Enum.any?(result.issues, &String.contains?(&1, "authentication schema"))
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "admin routes precede an existing public catch-all" do
    catchall =
      project(%{
        "lib/studio_web/router.ex" => """
        defmodule StudioWeb.Router do
          use StudioWeb, :router
          get "/*path", StudioWeb.ExistingController, :show
        end
        """
      })

    # The CMS site's own catch-all would compete with it, so the site is left
    # out, as with --no-public-site.
    for args <- [["--yes"], ["--yes", "--no-public-site"]] do
      result = install(catchall, args)
      assert result.issues == []
      refute Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")
      router = IgniterCase.source(result, "lib/studio_web/router.ex")
      assert [before_catchall, _] = Regex.split(~r/get\(?\s*"\/\*path"/, router)
      assert before_catchall =~ "admin_routes"
    end
  end

  test "direct and composed installation produce equivalent source plans" do
    base = project()
    args = ["--tenancy-mode", "single", "--site-key", "studio", "--yes", "--dry-run"]
    direct = Igniter.Mix.Task.configure_and_run(base, Install, args)
    composed = install(base, args)
    assert direct.issues == []
    assert composed.issues == []

    assert Map.new(direct.rewrite.sources, fn {path, source} -> {path, Rewrite.Source.get(source, :content)} end) ==
             Map.new(composed.rewrite.sources, fn {path, source} -> {path, Rewrite.Source.get(source, :content)} end)
  end

  test "AI's req_llm dependency comes with --ai, also on a rerun; without it the notice says how to add it" do
    plain = project() |> install()
    refute IgniterCase.source(plain, "mix.exs") =~ "req_llm"
    assert Enum.any?(plain.notices, &(&1 =~ ~s|mix brando.install --ai, or add {:req_llm, "~> 1.29"} to deps in mix.exs|))

    ai = project() |> install(["--ai"])
    assert ai.issues == []
    assert IgniterCase.source(ai, "mix.exs") =~ ~s({:req_llm, "~> 1.29"})
    assert Enum.any?(ai.notices, &(&1 =~ "mix.exs has the req_llm dependency"))

    applied = Igniter.Test.apply_igniter!(plain)
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded, ["--ai"])
    assert rerun.issues == []
    assert IgniterCase.source(rerun, "mix.exs") =~ ~s({:req_llm, "~> 1.29"})

    # The notice follows mix.exs, not the flag: a later rerun without --ai keeps it.
    applied = Igniter.Test.apply_igniter!(rerun)
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    again = install(reloaded)
    assert Enum.any?(again.notices, &(&1 =~ "mix.exs has the req_llm dependency"))
    refute Enum.any?(again.notices, &(&1 =~ "which was not added"))
  end

  test "a rerun keeps the site's europa.json5, an earlier template's or edited, and adds the example beside it" do
    example = File.read!("priv/templates/brando.install/assets/frontend/europa.example.json5")
    edited = String.replace(example, "{", "{\n  // the site's own palette", global: false)
    applied = project() |> install() |> Igniter.Test.apply_igniter!()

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
    igniter = project() |> install(["--tenancy-mode", "single", "--site-key", "studio"]) |> Igniter.Test.apply_igniter!()
    reloaded = Enum.reduce(Map.keys(igniter.assigns.test_files), igniter, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded)
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
    assert IgniterCase.source(rerun, "config/brando.exs") =~ "tenancy_mode: :single"
  end

  test "with several sites the admin socket checks its origin; otherwise it is as before" do
    origin = "check_origin: {BrandoAdmin.AdminHost, :check_origin, []}"

    multi = project() |> install(["--tenancy-mode", "multi"])
    assert multi.issues == []
    # Each site's module definitions in a directory of its own
    assert IgniterCase.source(multi, "config/brando.exs") =~ ~s(release_path: "priv/modules/{site_key}")
    endpoint = IgniterCase.source(multi, "lib/studio_web/endpoint.ex")

    assert endpoint =~
             ~r{socket\(?\s*"/admin/socket",\s*BrandoAdmin.AdminSocket,\s*websocket: \[#{Regex.escape(origin)}\],\s*longpoll: \[#{Regex.escape(origin)}\]}

    refute Enum.any?(multi.notices, &(&1 =~ "admin socket takes connections"))

    for args <- [[], ["--tenancy-mode", "single", "--site-key", "studio"]] do
      endpoint = project() |> install(args) |> IgniterCase.source("lib/studio_web/endpoint.ex")
      assert endpoint =~ ~r{socket\(?\s*"/admin/socket",\s*BrandoAdmin.AdminSocket,\s*websocket: true,\s*longpoll: true}
      refute endpoint =~ "AdminHost"
    end

    # An existing socket line is kept, with a notice saying what it lacks
    applied = project() |> install() |> Igniter.Test.apply_igniter!()
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded, ["--tenancy-mode", "multi"])
    refute IgniterCase.source(rerun, "lib/studio_web/endpoint.ex") =~ "AdminHost"
    assert Enum.any?(rerun.notices, &(&1 =~ "admin socket takes connections from the endpoint's host only"))
  end

  test "an existing admin socket line gets the notice unless every transport it opens checks the origin" do
    check = "[check_origin: {BrandoAdmin.AdminHost, :check_origin, []}]"

    notice? = fn options ->
      endpoint = """
      defmodule StudioWeb.Endpoint do
        use Phoenix.Endpoint, otp_app: :studio
        @session_options [store: :cookie, key: "_studio_key", signing_salt: "preserve-this-salt"]
        socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]
        socket "/admin/socket", BrandoAdmin.AdminSocket#{options}
        plug Plug.Static, at: "/", from: :studio, only: ~w(assets)
        plug Plug.Session, @session_options
        plug StudioWeb.Router
      end
      """

      igniter = %{"lib/studio_web/endpoint.ex" => endpoint} |> project() |> install(["--tenancy-mode", "multi"])
      Enum.any?(igniter.notices, &(&1 =~ "admin socket takes connections from the endpoint's host only"))
    end

    assert notice?.(", websocket: #{check}, longpoll: true")
    assert notice?.(", websocket: true, longpoll: #{check}")
    assert notice?.(", longpoll: #{check}")
    assert notice?.("")
    refute notice?.(", websocket: #{check}, longpoll: #{check}")
    refute notice?.(", websocket: #{check}")
    refute notice?.(", websocket: #{check}, longpoll: false")
  end

  test "with several sites the /live socket gives its URI; otherwise it is as before" do
    path = "lib/studio_web/endpoint.ex"

    multi = project() |> install(["--tenancy-mode", "multi"])
    assert multi.issues == []
    # Each site's module definitions in a directory of its own
    assert IgniterCase.source(multi, "config/brando.exs") =~ ~s(release_path: "priv/modules/{site_key}")
    assert IgniterCase.source(multi, path) =~ ~r{websocket: \[connect_info: \[:uri, session: @session_options\]\]}
    refute Enum.any?(multi.notices, &(&1 =~ "socket \"/live\""))

    applied = Igniter.Test.apply_igniter!(multi)
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded)
    Igniter.Test.assert_unchanged(rerun, path)
    refute Enum.any?(rerun.notices, &(&1 =~ "socket \"/live\""))

    for args <- [[], ["--tenancy-mode", "single", "--site-key", "studio"]] do
      refute project() |> install(args) |> IgniterCase.source(path) =~ ":uri"
    end
  end

  test "the /live socket's transports get :uri when their options are literal, and a notice otherwise" do
    plan = fn options ->
      endpoint = """
      defmodule StudioWeb.Endpoint do
        use Phoenix.Endpoint, otp_app: :studio
        @session_options [store: :cookie, key: "_studio_key", signing_salt: "preserve-this-salt"]
        @live_options [connect_info: [session: @session_options]]
        socket "/live", Phoenix.LiveView.Socket#{options}
        plug Plug.Static, at: "/", from: :studio, only: ~w(assets)
        plug Plug.Session, @session_options
        plug StudioWeb.Router
      end
      """

      igniter = %{"lib/studio_web/endpoint.ex" => endpoint} |> project() |> install(["--tenancy-mode", "multi"])
      assert igniter.issues == []
      live = igniter |> IgniterCase.source("lib/studio_web/endpoint.ex") |> live_socket_line()
      {live, Enum.any?(igniter.notices, &(&1 =~ "socket \"/live\""))}
    end

    session = "connect_info: [session: @session_options]"
    uri_session = "connect_info: [:uri, session: @session_options]"

    assert plan.(", websocket: [#{session}], longpoll: [#{session}]") ==
             {~s(socket "/live", Phoenix.LiveView.Socket, websocket: [#{uri_session}], longpoll: [#{uri_session}]), false}

    assert plan.(", websocket: [connect_info: [:peer_data, :x_headers, session: @session_options]]") ==
             {~s(socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [:uri, :peer_data, :x_headers, session: @session_options]]),
              false}

    assert plan.(", websocket: [timeout: 45_000], longpoll: false") ==
             {~s(socket "/live", Phoenix.LiveView.Socket, websocket: [timeout: 45_000, connect_info: [:uri]], longpoll: false),
              false}

    already = ~s(socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [:peer_data, :uri]])
    assert plan.(", websocket: [connect_info: [:peer_data, :uri]]") == {already, false}

    for options <- [
          "",
          ", websocket: [#{session}], longpoll: true",
          ", websocket: true",
          ", websocket: @live_options",
          ", websocket: [connect_info: @live_options]",
          ", @live_options"
        ] do
      assert plan.(options) == {~s(socket "/live", Phoenix.LiveView.Socket#{options}), true}, options
    end
  end

  defp live_socket_line(endpoint) do
    endpoint
    |> String.split("\n")
    |> Enum.drop_while(&(not (&1 =~ ~r{socket[ (]"/live"})))
    |> Enum.take_while(&(not (&1 =~ ~r/^\s*(plug\b|socket\("\/[^l]|$)/)))
    |> Enum.map_join(" ", &String.trim/1)
    |> String.replace(~r/([\[(])\s+/, "\\1")
    |> String.replace(~r/,?\s+([\])])/, "\\1")
    |> String.replace(~r/^socket\("(.*)\)$/, ~s(socket "\\1))
  end

  test "the tests get an Oban of their own, once, and one the application has stays" do
    igniter = project() |> install()
    test_config = IgniterCase.source(igniter, "config/test.exs")

    assert test_config =~
             ~r/config :brando, Oban,\s+repo: Studio.Repo,\s+queues: false,\s+plugins: false,\s+testing: :inline/

    igniter = Igniter.Test.apply_igniter!(igniter)
    reloaded = Enum.reduce(Map.keys(igniter.assigns.test_files), igniter, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded)
    Igniter.Test.assert_unchanged(rerun, "config/test.exs")

    own = "import Config\nconfig :brando, Oban, repo: Studio.Repo, testing: :manual\n"
    igniter = project(%{"config/test.exs" => own}) |> install()
    test_config = IgniterCase.source(igniter, "config/test.exs")
    assert test_config =~ "testing: :manual"
    refute test_config =~ "testing: :inline"
  end

  test "tokens and keys are kept out of the request logs" do
    igniter = project() |> install()
    config = IgniterCase.source(igniter, "config/config.exs")
    assert config =~ ~s(config :phoenix, filter_parameters: ["password", "code", "proof", "secret", "token", "key"])

    endpoint = IgniterCase.source(igniter, "lib/studio_web/endpoint.ex")
    # The fixture endpoint has no Plug.Telemetry, so nothing logs requests there
    refute endpoint =~ "RequestLog"

    endpoint_source = """
    defmodule StudioWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :studio
      @session_options [store: :cookie, key: "_studio_key", signing_salt: "preserve-this-salt"]
      socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]
      plug Plug.Static, at: "/", from: :studio, only: ~w(assets)
      plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
      plug Plug.Session, @session_options
      plug StudioWeb.Router
    end
    """

    igniter =
      project(%{
        "lib/studio_web/endpoint.ex" => endpoint_source,
        "config/config.exs" => """
        import Config
        config :studio, StudioWeb.Endpoint, secret_key_base: "existing-secret", live_view: [signing_salt: "existing-lv-salt"]
        config :phoenix, :filter_parameters, ["password", "card_number"]
        import_config "dev.exs"
        """
      })
      |> install()

    assert igniter.issues == []

    assert IgniterCase.source(igniter, "lib/studio_web/endpoint.ex") =~
             ~r/plug\(?Plug.Telemetry,\s+event_prefix: \[:phoenix, :endpoint\],\s+log: \{Brando.Plug.RequestLog, :level, \[\]\}/

    # The application's own names stay, and Brando's are added
    names = IgniterCase.source(igniter, "config/config.exs") |> String.replace(~r/\s+/, "")
    assert names =~ ~s(:filter_parameters,["password","card_number","code","proof","secret","token","key"])

    # A log level of the application's own is kept
    igniter =
      project(%{
        "lib/studio_web/endpoint.ex" =>
          String.replace(endpoint_source, "[:phoenix, :endpoint]", "[:phoenix, :endpoint], log: :debug")
      })
      |> install()

    endpoint = IgniterCase.source(igniter, "lib/studio_web/endpoint.ex")
    assert endpoint =~ "log: :debug"
    refute endpoint =~ "RequestLog"
  end

  test "conflicting scaffold files block even automatic acceptance and keep the original" do
    original = "defmodule Studio.Presence do\n def custom, do: :preserved\nend\n"
    igniter = project(%{"lib/studio/presence.ex" => original}) |> install(["--yes"])
    assert Enum.any?(igniter.issues, &String.contains?(&1, "lib/studio/presence.ex already contains different content"))
    Igniter.Test.assert_unchanged(igniter, "lib/studio/presence.ex")
  end

  test "invalid options and unsupported application supervision are blocking issues" do
    assert project() |> install(["--tenancy-mode", "single"]) |> Map.fetch!(:issues) != []

    igniter =
      project(%{
        "lib/studio/application.ex" => """
        defmodule Studio.Application do
          use Application
          def start(_type, _args), do: CustomSupervisor.start_link()
        end
        """
      })
      |> install()

    assert Enum.any?(igniter.issues, &String.contains?(&1, "children = [...]"))
  end

  test "interactive choices are opt-in and supplied answers are not requested again" do
    Mix.shell(Mix.Shell.Process)
    send(self(), {:mix_shell_input, :prompt, "guided-studio"})
    igniter = project() |> install(["--interactive", "--tenancy-mode", "single", "--domain", "studio.example"])
    assert igniter.issues == []
    assert_received {:mix_shell, :prompt, ["+ Site key [studio]"]}
    refute_received {:mix_shell, :prompt, _}
    assert IgniterCase.source(igniter, "config/brando.exs") =~ ~s(site_key: "guided-studio")
  end

  test "explicit tenancy changes update existing base config and remove a stale site key" do
    for config <- [
          ~s(config :brando, tenancy_mode: :single, site_key: "old-site"),
          ~s(config :brando, :tenancy_mode, :single\nconfig :brando, :site_key, "old-site")
        ] do
      result = project(%{"config/config.exs" => "import Config\n" <> config}) |> install(["--tenancy-mode", "none"])
      assert result.issues == []
      assert {:ok, _, %{mode: :none, site_key: nil}} = Mix.Brando.Igniter.Install.Configuration.existing_tenancy(result)
      refute IgniterCase.source(result, "config/config.exs") =~ "old-site"
      rerun = install(result)
      assert rerun.issues == []
    end
  end

  test "conflicting or dynamic tenancy configuration is rejected without choosing a value" do
    for config <- [
          ~s|config :brando, tenancy_mode: System.get_env("TENANCY")|,
          ~s(config :brando, tenancy_mode: :single\nconfig :brando, tenancy_mode: :multi)
        ] do
      result = project(%{"config/config.exs" => "import Config\n" <> config}) |> install()
      assert Enum.any?(result.issues, &String.contains?(&1, "unambiguously"))
      Igniter.Test.assert_unchanged(result)
    end
  end

  @phx_new_dev """
  import Config

  config :studio, StudioWeb.Endpoint,
    http: [ip: {127, 0, 0, 1}, port: 4000],
    check_origin: false,
    code_reloader: true,
    secret_key_base: "dev-secret",
    watchers: []

  config :studio, StudioWeb.Endpoint, live_reload: [patterns: [~r"lib/studio_web/.*(ex|heex)$"]]
  """

  # The watchers as Phoenix reads them, with config/dev.exs under `root`
  defp dev_watchers(igniter, root) do
    root
    |> Path.join("config/dev.exs")
    |> Config.Reader.eval!(IgniterCase.source(igniter, "config/dev.exs"), env: :dev)
    |> get_in([:studio, StudioWeb.Endpoint, :watchers])
  end

  defp vite_watchers(root) do
    [
      vite_admin: {Brando.Vite, :watch, [Path.join(root, "assets/backend")]},
      vite_site: {Brando.Vite, :watch, [Path.join(root, "assets/frontend")]}
    ]
  end

  defp vite_notice?(igniter), do: Enum.any?(igniter.notices, &(&1 =~ "already has watchers"))

  test "phx.new's empty watchers start both Vite dev servers, once" do
    igniter = project(%{"config/dev.exs" => @phx_new_dev}) |> install()
    assert igniter.issues == []
    refute vite_notice?(igniter)

    assert dev_watchers(igniter, "/srv/studio") == vite_watchers("/srv/studio")

    dev = IgniterCase.source(igniter, "config/dev.exs")
    assert dev =~ ~s(secret_key_base: "dev-secret")
    assert dev =~ "hmr: true"
    assert dev =~ "# Vite dev servers for the admin"
    assert length(String.split(dev, "{Brando.Vite, :watch,")) == 3

    for {_, {module, function, args}} <- vite_watchers("/srv/studio") do
      assert Code.ensure_loaded?(module) and function_exported?(module, function, length(args))
    end

    applied = Igniter.Test.apply_igniter!(igniter)
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded)
    assert rerun.issues == []
    refute vite_notice?(rerun)
    Igniter.Test.assert_unchanged(rerun, "config/dev.exs")
  end

  test "an endpoint without watchers gets the Vite watchers" do
    igniter = install(project())
    assert igniter.issues == []

    assert dev_watchers(igniter, "/srv/studio") == vite_watchers("/srv/studio")
  end

  test "the application's own watchers are kept, with a notice naming the Vite watchers" do
    dev =
      String.replace(
        @phx_new_dev,
        "watchers: []",
        ~s|watchers: [esbuild: {Esbuild, :install_and_run, [:studio, ~w(--watch)]}]|
      )

    igniter = project(%{"config/dev.exs" => dev}) |> install()
    assert igniter.issues == []
    refute IgniterCase.source(igniter, "config/dev.exs") =~ "vite"
    assert [notice] = Enum.filter(igniter.notices, &(&1 =~ "already has watchers"))
    assert notice =~ ~s|[Path.expand("../assets/backend", __DIR__)]|
    assert notice =~ ~s|[Path.expand("../assets/frontend", __DIR__)]|
    assert notice =~ "vite_admin: {Brando.Vite, :watch,"
  end

  test "an aliased endpoint keeps its own watchers" do
    dev = """
    import Config
    alias StudioWeb.Endpoint

    config :studio, Endpoint,
      http: [ip: {127, 0, 0, 1}, port: 4000],
      watchers: [esbuild: {Esbuild, :install_and_run, [:studio, ~w(--watch)]}]
    """

    igniter = project(%{"config/dev.exs" => dev}) |> install()
    assert igniter.issues == []
    assert dev_watchers(igniter, "/srv/studio") == [esbuild: {Esbuild, :install_and_run, [:studio, ["--watch"]]}]
    assert vite_notice?(igniter)
  end

  test "an application with hmr off in dev.exs gets no Vite watchers" do
    for hmr_off <- ["config :studio, hmr: false", "config :studio, :hmr, false"] do
      igniter = project(%{"config/dev.exs" => @phx_new_dev <> hmr_off <> "\n"}) |> install()
      assert igniter.issues == []
      assert dev_watchers(igniter, "/srv/studio") == []
      refute vite_notice?(igniter)
      refute IgniterCase.source(igniter, "config/dev.exs") =~ "hmr: true"
    end
  end

  defp mix_exs(project, attributes \\ "") do
    """
    defmodule Studio.MixProject do
      use Mix.Project
      #{attributes}
      def project, do: [app: :studio, #{project}, deps: deps()]
      def application, do: [mod: {Studio.Application, []}]
      defp deps, do: [{:brando, path: "../framework"}]
    end
    """
  end

  @reads_version ~s[@version "VERSION" |> File.read!() |> String.trim()]

  test "phx.new's inline version moves to a VERSION file that mix.exs reads" do
    igniter = install(project())
    assert igniter.issues == []
    assert IgniterCase.source(igniter, "VERSION") == "0.1.0\n"

    mix = IgniterCase.source(igniter, "mix.exs")
    assert mix =~ @reads_version
    assert mix =~ "version: @version"
    refute mix =~ ~s(version: "0.1.0")
  end

  test "a literal @version moves to VERSION and keeps its attribute" do
    igniter = install(project(%{"mix.exs" => mix_exs("version: @version", ~s(@version "2.3.4"))}))
    assert igniter.issues == []
    assert IgniterCase.source(igniter, "VERSION") == "2.3.4\n"
    assert IgniterCase.source(igniter, "mix.exs") =~ @reads_version
    refute IgniterCase.source(igniter, "mix.exs") =~ ~s(@version "2.3.4")
  end

  test "an existing VERSION is kept: mix.exs reads it when they agree, a notice reports a disagreement" do
    agreeing = install(project(%{"VERSION" => "0.1.0\n"}))
    assert agreeing.issues == []
    Igniter.Test.assert_unchanged(agreeing, "VERSION")
    assert IgniterCase.source(agreeing, "mix.exs") =~ @reads_version

    disagreeing = install(project(%{"VERSION" => "1.0.0\n"}))
    assert disagreeing.issues == []
    Igniter.Test.assert_unchanged(disagreeing, "VERSION")
    refute IgniterCase.source(disagreeing, "mix.exs") =~ @reads_version
    assert Enum.any?(disagreeing.notices, &(&1 =~ "VERSION says 1.0.0 and mix.exs says 0.1.0"))
  end

  test "a mix.exs that reads VERSION, or computes its version otherwise, keeps its version" do
    reads = mix_exs("version: @version", @reads_version)
    result = install(project(%{"mix.exs" => reads, "VERSION" => "0.4.0\n"}))
    assert result.issues == []
    Igniter.Test.assert_unchanged(result, "VERSION")
    refute Enum.any?(result.notices, &(&1 =~ "VERSION"))
    assert length(String.split(IgniterCase.source(result, "mix.exs"), "@version \"VERSION\"")) == 2

    computed = install(project(%{"mix.exs" => mix_exs(~s|version: System.get_env("APP_VERSION", "0.1.0")|)}))
    assert computed.issues == []
    refute Igniter.exists?(computed, "VERSION")
    assert IgniterCase.source(computed, "mix.exs") =~ ~s|System.get_env("APP_VERSION", "0.1.0")|
    assert Enum.any?(computed.notices, &(&1 =~ "computes its version"))
  end

  # The stages of phx.gen.release --docker's Dockerfile (Phoenix 1.8) that copy files.
  @phx_dockerfile """
  ARG BUILDER_IMAGE="hexpm/elixir:1.18.4-erlang-28.0.2-debian-bookworm-20250811-slim"
  ARG RUNNER_IMAGE="debian:bookworm-20250811-slim"

  FROM ${BUILDER_IMAGE} AS builder

  WORKDIR /app

  RUN mix local.hex --force && mix local.rebar --force

  ENV MIX_ENV="prod"

  # install mix dependencies
  COPY mix.exs mix.lock ./
  RUN mix deps.get --only $MIX_ENV
  RUN mkdir config

  COPY config/config.exs config/${MIX_ENV}.exs config/
  RUN mix deps.compile

  COPY priv priv
  COPY lib lib
  COPY assets assets
  RUN mix assets.deploy
  RUN mix compile
  COPY config/runtime.exs config/
  COPY rel rel
  RUN mix release

  FROM ${RUNNER_IMAGE} AS final
  WORKDIR "/app"
  COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/studio ./
  CMD ["/app/bin/server"]
  """

  test "the Dockerfile copies VERSION after mix.exs, in each stage that copies mix.exs, once" do
    dockerfile = @phx_dockerfile <> "\nFROM builder AS other\nCOPY --chown=nobody mix.exs /srv/\nRUN mix deps.get\n"
    igniter = install(project(%{"Dockerfile" => dockerfile}))
    assert igniter.issues == []

    updated = IgniterCase.source(igniter, "Dockerfile")
    assert updated =~ "COPY mix.exs mix.lock ./\nCOPY VERSION ./\nRUN mix deps.get --only $MIX_ENV\n"
    assert updated =~ "COPY --chown=nobody mix.exs /srv/\nCOPY --chown=nobody VERSION /srv/\nRUN mix deps.get\n"
    assert updated |> String.split("COPY VERSION") |> length() == 2
    assert String.replace(updated, ~r/^COPY (--chown=nobody )?VERSION .*\n/m, "") == dockerfile
    refute Enum.any?(igniter.notices, &(&1 =~ "COPY VERSION"))

    for kept <- [updated, String.replace(@phx_dockerfile, "COPY mix.exs mix.lock ./", "COPY . .")] do
      rerun = install(project(%{"Dockerfile" => kept}))
      assert rerun.issues == []
      Igniter.Test.assert_unchanged(rerun, "Dockerfile")
    end
  end

  test "a context or VERSION copy after the first RUN does not count, and a file destination gets its directory" do
    late = "FROM elixir\nCOPY mix.exs mix.lock ./\nRUN mix deps.get\nCOPY . .\nRUN mix release\n"
    updated = late |> then(&install(project(%{"Dockerfile" => &1}))) |> IgniterCase.source("Dockerfile")
    assert updated =~ "COPY mix.exs mix.lock ./\nCOPY VERSION ./\nRUN mix deps.get\n"

    file_dest = "FROM elixir\nCOPY mix.exs /app/mix.exs\nRUN mix deps.get\n"
    updated = file_dest |> then(&install(project(%{"Dockerfile" => &1}))) |> IgniterCase.source("Dockerfile")
    assert updated =~ "COPY mix.exs /app/mix.exs\nCOPY VERSION /app/\nRUN mix deps.get\n"

    renamed = install(project(%{"Dockerfile" => "FROM elixir\nCOPY project.exs /app/mix.exs\nRUN mix deps.get\n"}))
    Igniter.Test.assert_unchanged(renamed, "Dockerfile")
  end

  test "a .dockerignore decides by its last pattern matching VERSION" do
    for {ignore, notice?} <- [{"**/VERSION\n", true}, {"!VERSION\n*\n", true}, {"*\n!VERSION\n", false}] do
      igniter = install(project(%{"Dockerfile" => @phx_dockerfile, ".dockerignore" => ignore}))
      assert Enum.any?(igniter.notices, &(&1 =~ ".dockerignore may exclude VERSION")) == notice?, inspect(ignore)
    end
  end

  test "a Dockerfile that does not copy mix.exs recognizably, or a .dockerignore excluding VERSION, gets a notice" do
    for dockerfile <- [
          ~s(FROM elixir\nCOPY ["mix.exs", "mix.lock", "./"]\n),
          ~s(FROM elixir AS one\nCOPY . .\nFROM elixir AS two\nCOPY ["mix.exs", "./"]\n),
          "FROM my-custom-image\n"
        ] do
      igniter = install(project(%{"Dockerfile" => dockerfile}))
      assert igniter.issues == []
      Igniter.Test.assert_unchanged(igniter, "Dockerfile")
      assert Enum.any?(igniter.notices, &(&1 =~ "does not copy mix.exs" and &1 =~ "COPY VERSION ./"))
    end

    ignored = install(project(%{"Dockerfile" => @phx_dockerfile, ".dockerignore" => "*\n!mix.exs\n"}))
    assert Enum.any?(ignored.notices, &(&1 =~ ".dockerignore may exclude VERSION"))

    kept = install(project(%{"Dockerfile" => @phx_dockerfile, ".dockerignore" => "*\n!mix.exs\n!VERSION\n"}))
    refute Enum.any?(kept.notices, &(&1 =~ ".dockerignore may exclude VERSION"))
  end

  test "the formatter imports Brando's, which keeps Blueprint DSL calls without parentheses" do
    for {formatter, expected} <- [
          {~s([import_deps: [:ecto, :phoenix], inputs: ["*.{ex,exs}"]]), [:brando, :ecto, :phoenix]},
          {~s([inputs: ["*.{ex,exs}"]]), [:brando]}
        ] do
      igniter = install(project(%{".formatter.exs" => formatter}))
      assert igniter.issues == []
      {options, _} = Code.eval_string(IgniterCase.source(igniter, ".formatter.exs"))
      assert options[:import_deps] == expected
      assert options[:inputs] == ["*.{ex,exs}"]
    end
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

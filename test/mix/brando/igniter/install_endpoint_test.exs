defmodule Mix.Brando.Igniter.InstallEndpointTest do
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 0, project: 1, install: 1, install: 2]

  alias Brando.IgniterCase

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
end

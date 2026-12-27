defmodule Mix.Brando.Igniter.InstallCompressionTest do
  # Igniter formats with the project's configuration in the application environment.
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 1, install: 2]

  alias Brando.IgniterCase
  alias Config.Reader
  alias Mix.Brando.Igniter.Install.Compression

  @endpoint "lib/studio_web/endpoint.ex"
  @application "lib/studio/application.ex"
  @base "config/config.exs"
  @runtime "config/runtime.exs"
  @dev "config/dev.exs"
  @project %{otp_app: :studio, endpoint: StudioWeb.Endpoint, application_module: Studio.Application}
  @https ~s([port: 4443, keyfile: "key.pem", certfile: "cert.pem", http_options: [compress: false]])
  @websocket "[timeout: 45_000, connect_info: [:peer_data, session: @session_options]]"

  defp files do
    %{
      "mix.lock" => ~S|%{"bandit": {:hex, :bandit, "1.16.0", "checksum", [:mix], [], "hexpm", "checksum"}}|,
      @base => ~S"""
      import Config
      config :brando, Brando.Crypto, secret: System.get_env("BRANDO_ENCRYPTION_SECRET")
      config :studio, StudioWeb.Endpoint, adapter: Bandit.PhoenixAdapter
      import_config "#{config_env()}.exs"
      """,
      @dev => """
      import Config
      config :studio, StudioWeb.Endpoint, http: [ip: {127, 0, 0, 1}, port: 4100]
      """,
      "config/prod.exs" => """
      import Config
      config :studio, StudioWeb.Endpoint, http: [port: 4000]
      """,
      @runtime => """
      import Config
      if config_env() == :prod do
        port = 4101
        config :studio, StudioWeb.Endpoint,
          http: [:inet6, port: port, websocket_options: [log_protocol_errors: false]],
          https: #{@https}
      end
      config :studio, Other.Endpoint, http: [port: 4567]
      """,
      @endpoint => """
      defmodule StudioWeb.Endpoint do
        use Phoenix.Endpoint, otp_app: :studio
        @session_options [store: :cookie, key: "_studio_key", signing_salt: "preserve-this-salt"]
        socket "/live", Phoenix.LiveView.Socket,
          websocket: #{@websocket},
          longpoll: [connect_info: [session: @session_options]]
        plug Plug.Static, at: "/", from: :studio, only: ~w(assets)
        plug Plug.Session, @session_options
        plug StudioWeb.Router
      end
      """
    }
  end

  test "a fresh install pairs /live with every listener and a rerun is a no-op" do
    reloader = """
    if code_reloading? do
      socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
      plug Phoenix.LiveReloader
      plug Phoenix.CodeReloader
      plug Phoenix.Ecto.CheckRepoStatus, otp_app: :studio
    end
    """

    plan = reloader |> with_socket() |> project() |> install(["--tenancy-mode", "multi"])
    assert plan.issues == []
    refute Enum.any?(plan.notices, &(&1 =~ "/live compression"))
    source = plan |> IgniterCase.source(@endpoint) |> Code.string_to_quoted!()

    {_, sockets} =
      Macro.prewalk(source, %{}, fn
        {:socket, _, [path, module]} = node, sockets -> {node, Map.put(sockets, path, module)}
        {:socket, _, [path, _, opts]} = node, sockets -> {node, Map.put(sockets, path, opts)}
        node, sockets -> {node, sockets}
      end)

    assert {:__aliases__, _, [:Phoenix, :LiveReloader, :Socket]} = sockets["/phoenix/live_reload/socket"]
    socket = sockets["/live"][:websocket]
    assert socket[:compress] == true
    assert socket[:max_frame_size] == 1_000_000
    assert socket[:timeout] == 45_000
    assert [:uri, :peer_data, session: {:@, _, [{:session_options, _, _}]}] = socket[:connect_info]
    assert [connect_info: [:uri, session: _]] = sockets["/live"][:longpoll]
    assert sockets["/__livepreview/socket"][:websocket] == [check_origin: false]
    refute sockets["/admin/socket"][:websocket][:compress]

    dev = boot_config(plan, :dev)[StudioWeb.Endpoint]
    assert dev[:http][:ip] == {127, 0, 0, 1}
    assert dev[:http][:port] == 4100
    refute dev[:https]

    prod = boot_config(plan, :prod)
    assert prod[Other.Endpoint][:http] == [port: 4567]
    http = prod[StudioWeb.Endpoint][:http]
    https = prod[StudioWeb.Endpoint][:https]
    assert :inet6 in http
    assert http[:port] == 4101
    assert http[:websocket_options][:log_protocol_errors] == false
    assert https[:keyfile] == "key.pem"
    assert https[:certfile] == "cert.pem"
    assert https[:port] == 4443
    assert https[:http_options] == [compress: false]

    for listener <- [dev[:http], http, https] do
      ws = listener[:websocket_options]
      assert ws[:max_fragmented_message_size] == 1_000_000
      assert ws[:max_inflate_ratio] == 200
    end

    rerun = plan |> IgniterCase.apply_and_reload() |> install([])
    assert rerun.issues == []
    refute Enum.any?(rerun.notices, &(&1 =~ "/live compression"))
    Igniter.Test.assert_unchanged(rerun, [@endpoint, @dev, @runtime, "config/prod.exs"])
  end

  test "a listener in the endpoint child or calculated startup options leave all limits alone" do
    for {startup, preserved} <- [
          {"https: #{@https}", "key.pem"},
          {"Application.fetch_env!(:studio, :endpoint_opts)", ":endpoint_opts"}
        ] do
      plan =
        files()
        |> Map.drop([@runtime, "config/prod.exs"])
        |> Map.put(@application, application(startup))
        |> project()
        |> install([])

      assert plan.issues == []
      assert Enum.any?(plan.notices, &(&1 =~ "/live compression" and &1 =~ "startup options"))
      refute IgniterCase.source(plan, @endpoint) =~ "compress: true"
      refute IgniterCase.source(plan, @dev) =~ "max_inflate_ratio"
      assert IgniterCase.source(plan, @application) =~ preserved
    end
  end

  test "startup writes to the endpoint configuration leave all limits alone" do
    startup = """
    tls_opts = #{@https}
    Application.put_env(:studio, StudioWeb.Endpoint,
      Keyword.put(Application.fetch_env!(:studio, StudioWeb.Endpoint), :https, tls_opts))
    """

    application("server: true", startup) |> assert_install_skips_compression()
  end

  test "a listener configured via OTP in start/2 leaves all limits alone" do
    startup = """
    config = Application.fetch_env!(:studio, StudioWeb.Endpoint)
    :application.set_env(:studio, StudioWeb.Endpoint, Keyword.put(config, :https, #{@https}))
    """

    application("server: true", startup) |> assert_install_skips_compression()
  end

  test "a startup write in a capture leaves all limits alone" do
    startup = """
    Application.fetch_env!(:studio, StudioWeb.Endpoint)
    |> Keyword.put(:https, #{@https})
    |> then(&Application.put_env(:studio, StudioWeb.Endpoint, &1))
    """

    application("server: true", startup) |> assert_install_skips_compression()
  end

  test "rebinding children in a pattern leaves all limits alone" do
    startup = """
    {children, _opts} = {List.replace_at(children, -1, {StudioWeb.Endpoint, https: #{@https}}), []}
    """

    application("server: true", startup) |> assert_install_skips_compression()
  end

  test "a transformation of the supervised children leaves all limits alone" do
    application("server: true", "", "List.replace_at(children, -1, {StudioWeb.Endpoint, https: #{@https}})")
    |> assert_install_skips_compression()
  end

  defp assert_install_skips_compression(application) do
    plan = files() |> Map.put(@application, application) |> project() |> install([])
    assert plan.issues == []
    assert Enum.any?(plan.notices, &(&1 =~ "/live compression"))
    refute IgniterCase.source(plan, @endpoint) =~ "compress: true"
    refute IgniterCase.source(plan, @dev) =~ "max_inflate_ratio"
    refute IgniterCase.source(plan, @runtime) =~ "max_fragmented_message_size"
  end

  defp application(startup, before_start \\ "", supervised \\ "children") do
    """
    defmodule Studio.Application do
      use Application
      def start(_type, _args) do
        children = [Studio.Repo, {StudioWeb.Endpoint, #{startup}}]
        #{before_start}
        Supervisor.start_link(#{supervised}, strategy: :one_for_one)
      end
    end
    """
  end

  test "unrelated startup options and a longpoll-only socket do not affect the WebSocket limits" do
    plan =
      with_socket(~s(socket "/poll", StudioWeb.OtherSocket, websocket: false, longpoll: true))
      |> Map.put(@application, application("server: true", "Application.put_env(:studio, :other, true)"))
      |> project()
      |> Compression.plan(@project, true)

    assert plan.notices == []
    assert IgniterCase.source(plan, @endpoint) =~ "compress: true"
  end

  test "other WebSockets keep their listener's fragmented message limit even without compression" do
    for custom <- [
          ~s(socket "/other", StudioWeb.OtherSocket),
          ~s(socket "/other", StudioWeb.OtherSocket, websocket: [timeout: 10_000]),
          ~s(socket "/admin/socket", StudioWeb.OtherSocket, websocket: true),
          ~s(socket "/phoenix/live_reload/socket", StudioWeb.OtherSocket),
          ~s(socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket, websocket: true),
          ~s(socket "/other", Phoenix.LiveReloader.Socket),
          ~s(Phoenix.Endpoint.socket "/other", StudioWeb.OtherSocket),
          ~s(socket "/__livepreview/socket", BrandoAdmin.LivePreviewSocket, websocket: [compress: true])
        ] do
      custom |> with_socket() |> assert_untouched()
    end
  end

  test "WebSocket upgrades in local plugs keep the listener's fragmented message limit" do
    for upgrade <- [
          "WebSockAdapter.upgrade(conn, StudioWeb.Handler, opts, [])",
          "Plug.Conn.upgrade_adapter(conn, :websocket, {StudioWeb.Handler, opts, []})",
          "conn |> upgrade_adapter(:websocket, {StudioWeb.Handler, opts, []})",
          "conn |> then(&(&1 |> WebSockAdapter.upgrade(StudioWeb.Handler, opts, [])))",
          "then(&WebSockAdapter.upgrade/4, & &1.(conn, StudioWeb.Handler, opts, []))"
        ] do
      """
      plug :other_socket
      defp other_socket(conn, opts), do: #{upgrade}
      """
      |> with_socket()
      |> assert_untouched()
    end
  end

  test "a local plug that captures an upgrade keeps the listener's fragmented message limit" do
    """
    plug :other_socket
    defp other_socket(conn, opts) do
      upgrade = &WebSockAdapter.upgrade(&1, StudioWeb.Handler, opts, [])
      upgrade.(conn)
    end
    """
    |> with_socket()
    |> assert_untouched()
  end

  defp with_socket(socket) do
    Map.update!(files(), @endpoint, &String.replace(&1, "plug StudioWeb.Router", socket <> "\n  plug StudioWeb.Router"))
  end

  test "rerunning the installer for AI leaves existing uncompressed sites alone" do
    installed =
      files()
      |> Map.delete("mix.lock")
      |> project()
      |> install([])
      |> Igniter.create_new_file("mix.lock", files()["mix.lock"])
      |> IgniterCase.apply_and_reload()

    refute IgniterCase.source(installed, @endpoint) =~ "compress: true"
    rerun = install(installed, ["--ai"])
    assert rerun.issues == []
    assert IgniterCase.source(rerun, "mix.exs") =~ "req_llm"
    Igniter.Test.assert_unchanged(rerun, [@endpoint, @dev, @runtime, "config/prod.exs"])
  end

  # Merge the same two layers as Mix and a release, including the runtime
  # list that replaces the compile-time HTTP settings in production.
  defp boot_config(plan, env) do
    path = "config/#{env}.exs"
    config = Reader.eval!(path, IgniterCase.source(plan, path), env: env)
    runtime = Reader.eval!(@runtime, IgniterCase.source(plan, @runtime), env: env)
    Reader.merge(config, runtime)[:studio]
  end

  test "an HTTPS-only site keeps HTTP disabled and existing socket and listener settings" do
    files =
      files()
      |> Map.drop([@dev, "config/prod.exs"])
      |> Map.put(@runtime, """
      import Config
      config :studio, StudioWeb.Endpoint,
        http: false,
        https: [:inet6, port: 4443, websocket_options: [max_frame_size: 500_000, deflate_options: [level: 4]]]
      """)

    plan = files |> project() |> Compression.plan(@project, true)
    assert plan.notices == []
    config = Reader.eval!(@runtime, IgniterCase.source(plan, @runtime))[:studio][StudioWeb.Endpoint]
    assert config[:http] == false
    assert :inet6 in config[:https]
    options = config[:https][:websocket_options]
    assert options[:max_frame_size] == 500_000
    assert options[:deflate_options] == [level: 4]
    assert options[:max_inflate_ratio] == 200
    assert options[:max_fragmented_message_size] == 1_000_000
  end

  test "a missing lock or no active listener leaves the socket alone" do
    for absent <- [["mix.lock"], [@dev, "config/prod.exs", @runtime]] do
      files() |> Map.drop(absent) |> assert_untouched()
    end
  end

  test "no partial edits for an unknown adapter, version, socket or listener, or conflicting settings" do
    for {file, current, replacement} <- [
          {"mix.lock", "1.16.0", "1.14.1"},
          {"mix.lock", ":hex", ":git"},
          {@base, "Bandit.PhoenixAdapter", "Phoenix.Endpoint.Cowboy2Adapter"},
          {@base, "Bandit.PhoenixAdapter", "adapter()"},
          {@base, "adapter: Bandit.PhoenixAdapter", "url: [host: \"localhost\"]"},
          {@base, "config :studio, StudioWeb.Endpoint, adapter: Bandit.PhoenixAdapter",
           "if config_env() == :dev, do: config(:studio, StudioWeb.Endpoint, adapter: Bandit.PhoenixAdapter)"},
          {@base, ~S|"#{config_env()}.exs"|, "override_path()"},
          {@runtime, "http: [:inet6", "adapter: Phoenix.Endpoint.Cowboy2Adapter, http: [:inet6"},
          {@runtime, "config :studio, StudioWeb.Endpoint", "Config.config :studio, StudioWeb.Endpoint"},
          {@runtime, @https, "listener()"},
          {@runtime, "[log_protocol_errors: false]", "socket_options()"},
          {@runtime, "log_protocol_errors: false", "max_inflate_ratio: 25"},
          {@runtime, "log_protocol_errors: false", "max_inflate_ratio: configured_ratio()"},
          {@runtime, "log_protocol_errors: false", "max_inflate_ratio: 200.0"},
          {@runtime, "log_protocol_errors: false", "max_fragmented_message_size: 8_000_000"},
          {@runtime, "log_protocol_errors: false", "compress: false"},
          {@endpoint, "plug StudioWeb.Router", "def init(_, config), do: {:ok, config}"},
          {@endpoint, "timeout: 45_000", "max_fragmented_message_size: 1_000_000"},
          {@endpoint, "timeout: 45_000", "max_inflate_ratio: 200"},
          {@endpoint, "timeout: 45_000", "max_fragmented_message_size: 2_000_000"},
          {@endpoint, "timeout: 45_000", "max_frame_size: 5_000_000"},
          {@endpoint, "timeout: 45_000", "compress: false"},
          {@endpoint, @websocket, "@opts"},
          {@endpoint, @websocket, "false"}
        ] do
      files() |> Map.update!(file, &String.replace(&1, current, replacement)) |> assert_untouched()
    end
  end

  defp assert_untouched(files) do
    plan = files |> project() |> Compression.plan(@project, true)
    assert plan.issues == []
    assert [notice] = plan.notices
    assert notice =~ "compress: true"
    assert notice =~ "max_frame_size"
    assert notice =~ "max_inflate_ratio"
    assert notice =~ "max_fragmented_message_size"
    assert notice =~ "runtime.exs"
    Igniter.Test.assert_unchanged(plan)
  end
end

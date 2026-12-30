defmodule E2eProjectWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :e2e_project

  # The session will be stored in the cookie and signed,
  # this means its contents can be read but not tampered with.
  # Set :encryption_salt if you would also like to encrypt it.
  @session_options [
    store: :cookie,
    key: "_e2e_project_key",
    signing_salt: "flX6/aG5"
  ]

  # Counts each request on a site's own hosts for the site's usage, whatever
  # answers it, so it comes before every plug that can answer
  plug Brando.Plug.Usage

  if Application.compile_env(:e2e_project, :sql_sandbox) do
    # Rows a test writes are rolled back with its sandbox, but pages and 404
    # lookups rendered from them stay in Brando's query caches for 15 minutes,
    # so the next test (or a retry of the same one) is served content that no
    # longer exists. Both caches only memoize database reads, so emptying them
    # when a test checks out its sandbox is always safe.
    #
    # The block clipboard is per user, and every test signs in as the same
    # seeded users, so a block copied in one test was offered for pasting in
    # the next (empty-block-field.spec.js saw a paste button it never asked
    # for). What it holds is built from the previous test's rolled-back rows,
    # so it is dropped at checkout too.
    #
    # Recorded 404s are buffered in `:four_oh_four` until a reader flushes them
    # into its own sandbox (e2e.exs turns the periodic flush off), so a test's
    # misses never reach the next test's "Missing redirects" or 404 log.
    # Flushed rows are the test's and roll back with it.
    plug :clear_query_caches_on_checkout

    # What an editor leaves unsaved is stored as their page closes, which is
    # when a test ends too. In the sandbox's `:auto` mode a write that starts
    # in the test's sandbox and goes on after it would get a connection of the
    # pool's, and commit: the next test found a recovery copy it never made
    # (draft-media.spec.js). A session whose write failed instead stayed up to
    # try again, and the next test with the same entry id came into it. So the
    # test's edit sessions are done before its sandbox goes.
    plug :end_edit_sessions_before_checkin

    # The Playwright fixture checks each test's sandbox back in at teardown
    # (test-support/setupAuth.js), so this timeout is only a backstop for a
    # leaked sandbox. It must outlast the longest `test.setTimeout` (240s):
    # once it fires, every query the test's LiveViews make fails, and a slow
    # test dies on its database instead of finishing within its own budget.
    plug Phoenix.Ecto.SQL.Sandbox,
      at: "/sandbox",
      repo: E2eProject.Repo,
      timeout: 300_000
  end

  socket "/admin/socket", BrandoAdmin.AdminSocket,
    websocket: [connect_info: [:user_agent]],
    longpoll: true

  socket "/__livepreview/socket", BrandoAdmin.LivePreviewSocket,
    websocket: [check_origin: false, connect_info: [:user_agent]],
    longpoll: false

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [
      connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options],
      compress: true,
      max_frame_size: 1_000_000
    ]

  # Serve at "/" the static files from "priv/static" directory.
  #
  # You should set gzip to true if you are running phoenix.digest
  # when deploying your static files in production.
  plug Brando.Plug.SiteAssets

  # E2E caches like production: each test's browser context starts with an
  # empty cache, and without a lifetime every navigation in a test fetched
  # the admin's 3 MB of JS, CSS and fonts again.
  @cache_static? Brando.env() in [:prod, :e2e]

  plug Plug.Static,
    at: "/",
    from: :e2e_project,
    gzip: Brando.env() == :prod,
    only: ~w(assets js fonts images ico favicon.ico),
    cache_control_for_etags: (@cache_static? && "public, max-age=31536000") || false,
    cache_control_for_vsn_requests: (@cache_static? && "public, max-age=31536000") || false

  plug Brando.Plug.Media, at: "/media"

  if Code.ensure_loaded?(Tidewave) do
    # Tidewave 0.8+ injects a toolbar script from tidewave.ai into every HTML
    # response by default, which would also load under Playwright.
    plug Tidewave, toolbar: false
  end

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :e2e_project
  end

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {Brando.Plug.RequestLog, :level, []}

  plug BrandoWeb.Plugs.GitHubMarkdownWebhook,
    allow_insecure: Application.compile_env(:e2e_project, :sql_sandbox, false)

  plug Plug.Parsers,
    parsers: [:urlencoded, {:multipart, length: 100_000_000}, :json],
    pass: ["*/*"],
    body_reader: {E2eProjectWeb.RawBodyReader, :read_body, []},
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug Brando.Plug.LivePreview
  # Entries as Markdown at their URL + .md, or for Accept: text/markdown.
  plug Brando.Plug.Markdown
  # The IndexNow key file, at /<key>.txt while IndexNow is on.
  plug Brando.Plug.IndexNow
  plug E2eProjectWeb.Router

  if Application.compile_env(:e2e_project, :sql_sandbox) do
    defp clear_query_caches_on_checkout(
           %Plug.Conn{method: "POST", path_info: ["sandbox"]} = conn,
           _opts
         ) do
      Cachex.clear(:query)
      Cachex.clear(:four_oh_four)
      clear_block_clipboards()
      conn
    end

    defp clear_query_caches_on_checkout(conn, _opts), do: conn

    # The test's pages are closed by now. A session stores what they left and
    # stops (`grace_period: 0`).
    defp end_edit_sessions_before_checkin(%Plug.Conn{method: "DELETE", path_info: ["sandbox"]} = conn, _opts) do
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Brando.EditSession.Supervisor), is_pid(pid) do
        monitor = Process.monitor(pid)

        receive do
          {:DOWN, ^monitor, _, _, _} -> :ok
        after
          5_000 -> Process.exit(pid, :kill)
        end
      end

      conn
    end

    defp end_edit_sessions_before_checkin(conn, _opts), do: conn

    # Keys as `BrandoAdmin.Components.Form.BlockField` stores them, plain or
    # under a tenant prefix (`Brando.Tenant.cache_key/2`).
    defp clear_block_clipboards do
      {:ok, keys} = Cachex.keys(:cache)

      for key <- keys, block_clipboard?(key), do: Cachex.del(:cache, key)
    end

    defp block_clipboard?({:block_clipboard, _user_id}), do: true
    defp block_clipboard?({:tenant, _prefix, {:block_clipboard, _user_id}}), do: true
    defp block_clipboard?(_key), do: false
  end
end

defmodule BrandoAdmin.GoogleLoginTest do
  # The Google client and throttle settings are application-wide. The site
  # selection test also fills the tenant cache with its own registry rows.
  use Brando.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Brando.Doctor.Checks.Configuration
  alias Brando.Factory
  alias Brando.SiteAssetsFixtures
  alias Brando.Tenant
  alias Brando.Tenant.Access
  alias Brando.Tenant.Cache
  alias Brando.Test.AdminHostRootRouter
  alias Brando.Test.AdminHostScopedRouter
  alias Brando.Test.GoogleProvider
  alias Brando.TwoFactorFixtures
  alias Brando.Users
  alias Brando.Users.Google
  alias Brando.Users.SecurityLog
  alias Brando.Users.SecurityPolicy
  alias Brando.Users.Throttle
  alias Brando.Users.User
  alias Brando.Users.UserConfig
  alias BrandoAdmin.Components.TwoFactor
  alias BrandoAdmin.Reauth

  @start "/admin/login/google"
  @callback_path @start <> "/callback"

  setup_all do
    %{keys: GoogleProvider.keys()}
  end

  setup do
    put_test_env(Google, GoogleProvider.config())
    Throttle.reset()
    on_exit(&Throttle.reset/0)

    user =
      Factory.insert(:random_user,
        email: "Editor#{System.unique_integer([:positive])}@workspace.test",
        role: :editor,
        config: %UserConfig{reset_password_on_first_login: false}
      )

    %{user: user}
  end

  defp start(conn, origin \\ "https://admin.example.test") do
    conn = post(conn, origin <> @start)
    url = URI.parse(redirected_to(conn))
    assert url.host == "accounts.google.com"
    request = URI.decode_query(url.query)
    assert request["response_type"] == "code"
    assert request["scope"] == "openid email"
    assert request["redirect_uri"] == origin <> @callback_path
    assert request["code_challenge_method"] == "S256"
    assert request["code_challenge"] && request["state"] && request["nonce"]
    refute request["client_secret"] || request["code_verifier"]
    {conn, request}
  end

  defp finish({conn, request}) do
    get(recycle(conn), request["redirect_uri"], %{"code" => "test-code", "state" => request["state"]})
  end

  defp google_login(%{conn: conn, keys: keys, user: user}, claims \\ %{}) do
    {_, request} = attempt = start(conn)
    GoogleProvider.stub(keys, request, String.downcase(user.email), claims)
    finish(attempt)
  end

  defp refused(conn, pending \\ nil) do
    assert redirected_to(conn) == "/admin/login"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
    refute get_session(conn, :user_token)
    assert get_session(conn, :google_login) == pending
  end

  defp password(conn, user), do: post(conn, "/admin/login", %{"user" => %{"email" => user.email, "password" => "admin"}})

  test "a Google session survives the redirect under mandatory 2FA and still needs proof for sensitive actions",
       %{user: user} = context do
    Repo.insert!(%SecurityPolicy{two_factor: :everyone})
    assert Users.TwoFactor.must_enroll?(user)
    # The integration router mounts its dashboard at /admin/dashboard.
    visitor = get(context.conn, "/admin/dashboard")
    conn = google_login(%{context | conn: recycle(visitor)})
    assert redirected_to(conn) == "/admin/dashboard"
    token = get_session(conn, :user_token)
    refute get_session(conn, :google_login)
    refute get_session(conn, :pending_login_token)
    refute Reauth.fresh?(token)
    assert [%{id: id, confirmed_at: nil}] = Users.list_sessions(user)
    assert Users.token_id(token) == id
    assert Users.session_valid?(id, user.id)

    first = get(recycle(conn), redirected_to(conn))
    assert first.status == 200
    assert first.assigns.current_user.id == user.id
    assert {:ok, %{session_id: ^id}} = first |> BrandoAdmin.UserAuth.socket_token() |> Users.verify_socket_token()
    assert [%{action: :login, details: %{"method" => "google"}} = event] = SecurityLog.list(user)
    assert TwoFactor.event_label(event) == "Signed in with Google"

    {:ok, view, _} = live(recycle(first), "/admin/users/security")
    assert view |> element("[data-testid=passkey-add]") |> render_click() =~ "reauth-modal"
    assert has_element?(view, ".reauth-intro", "Confirmation lasts 10 minutes")
    refute Reauth.fresh?(id)
    assert view |> form("#reauth-form", reauth: %{proof: "admin"}) |> render_submit() =~ "passkey-add-modal"
    assert Reauth.fresh?(id)
    assert Users.get_user_by_session_token(token).id == user.id
    assert redirected_to(password(build_conn(), user)) == "/admin/login/two-factor/setup"
    assert :ok = Users.revoke_session(user, id)
    refute Users.get_user_by_session_token(token)
    refute Users.session_valid?(id, user.id)
  end

  test "saving Everyone again keeps a Google session connected and ends pending password setup", context do
    admin = Factory.insert(:random_user, role: :superuser)
    TwoFactorFixtures.enable(admin)
    Repo.insert!(%SecurityPolicy{two_factor: :everyone})
    token = get_session(google_login(context), :user_token)
    Phoenix.PubSub.subscribe(Brando.pubsub(), Users.live_socket_id(token))
    pending = get_session(password(context.conn, context.user), :pending_login_token)
    assert {_, :pending} = Users.get_pending_login(pending)

    assert {:ok, _} = SecurityPolicy.update(%{"two_factor" => "everyone"}, admin)
    refute Users.get_pending_login(pending)
    refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    assert Users.get_user_by_session_token(token).id == context.user.id
  end

  test "removing a domain or disabling Google leaves issued sessions until revoked", context do
    token = get_session(google_login(context), :user_token)
    put_test_env(Google, Keyword.put(GoogleProvider.config(), :domains, ["another.example"]))
    refused(google_login(context))
    assert Users.get_user_by_session_token(token).id == context.user.id

    put_test_env(Google, nil)
    refused(post(context.conn, @start))
    assert Users.get_user_by_session_token(token).id == context.user.id
    admin = Factory.insert(:random_user, role: :superuser)
    assert :ok = Users.log_out_everywhere(context.user, admin)
    refute Users.get_user_by_session_token(token)
  end

  test "an enrolled user's password still needs a code, and Google honours the stored return path",
       %{user: user, conn: conn} = context do
    TwoFactorFixtures.enable(user)
    assert redirected_to(password(conn, user)) == "/admin/login/two-factor"
    visitor = get(build_conn(), "/admin/pages")
    signed_in = google_login(%{context | conn: recycle(visitor)})
    assert redirected_to(signed_in) == "/admin/pages"
    token = get_session(signed_in, :user_token)
    post(recycle(signed_in), "/admin/logout")
    refute Users.get_user_by_session_token(token)
  end

  test "a required initial password change takes precedence", %{user: user} = context do
    user |> Ecto.Changeset.change(config: %{reset_password_on_first_login: true}) |> Repo.update!()
    visitor = get(context.conn, "/admin/pages")
    signed_in = google_login(%{context | conn: recycle(visitor)})
    assert redirected_to(signed_in) == "/admin/users/password"
    {:ok, view, _html} = live(recycle(signed_in), redirected_to(signed_in))
    assert has_element?(view, "#password_form input[autocomplete=current-password][required]")
  end

  describe "admin mounted under /cms" do
    test "signs in to the mounted admin", context do
      conn = scoped_login(context)
      assert get_session(conn, :user_token)
      assert redirected_to(conn) == "/cms/admin"
      dashboard = mounted_request(AdminHostScopedRouter, :get, redirected_to(conn), get_session(conn))
      assert dashboard.status == 200
      assert dashboard.assigns.live_module == BrandoIntegrationAdmin.DashboardLive
    end

    test "keeps the return path", context do
      assert redirected_to(scoped_login(context, %{user_return_to: "/cms/admin/projects"})) == "/cms/admin/projects"
    end

    test "requires the initial password change before the return path", context do
      context.user |> Ecto.Changeset.change(config: %{reset_password_on_first_login: true}) |> Repo.update!()
      conn = scoped_login(context, %{user_return_to: "/cms/admin/projects"})
      assert get_session(conn, :user_token)
      assert redirected_to(conn) == "/cms/admin/users/password"
    end

    test "returns to the mounted login form when Google is disabled", _context do
      put_test_env(Google, nil)
      conn = mounted_request(AdminHostScopedRouter, :post, "/cms" <> @start, %{})
      assert redirected_to(conn) == "/cms/admin/login"
    end

    test "returns a refused sign-in to the mounted login form", context do
      conn = scoped_login(context, %{}, %{"hd" => "other.test"})
      refute get_session(conn, :user_token)
      assert redirected_to(conn) == "/cms/admin/login"
    end
  end

  describe "admin mounted at the root" do
    test "the login form submits to the mounted Google route" do
      login = mounted_request(AdminHostRootRouter, :get, "/login", %{})
      assert html_response(login, 200) =~ ~s(action="/login/google")
    end

    test "a refused sign-in returns to the login page" do
      put_test_env(Google, nil)
      conn = mounted_request(AdminHostRootRouter, :post, "/login/google", %{})
      assert redirected_to(conn) == "/login"
    end

    test "the callback sends a new user to the password form", context do
      context.user |> Ecto.Changeset.change(config: %{reset_password_on_first_login: true}) |> Repo.update!()
      conn = mounted_login(AdminHostRootRouter, "/login/google", context, %{}, %{})
      assert redirected_to(conn) == "/users/password"
    end
  end

  defp scoped_login(context, session \\ %{}, claims \\ %{}) do
    mounted_login(AdminHostScopedRouter, "/cms" <> @start, context, session, claims)
  end

  defp mounted_login(router, path, context, session, claims) do
    conn = mounted_request(router, :post, path, session)
    request = conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert request["redirect_uri"] == "https://admin.example.test" <> path <> "/callback"
    GoogleProvider.stub(context.keys, request, context.user.email, claims)
    query = URI.encode_query(%{"code" => "test-code", "state" => request["state"]})
    mounted_request(router, :get, path <> "/callback?" <> query, get_session(conn))
  end

  defp mounted_request(router, method, path, session) do
    method
    |> build_conn("https://admin.example.test" <> path)
    |> fetch_query_params()
    |> put_private(:phoenix_endpoint, @endpoint)
    |> init_test_session(session)
    |> router.call(router.init([]))
  end

  test "a late callback from the first tab leaves the second tab's sign-in available", context do
    {first, older} = start(context.conn)
    {second, newer} = start(recycle(first))
    GoogleProvider.stub(context.keys, newer, context.user.email)

    late = finish({second, older})
    refused(late, get_session(second, :google_login))

    signed_in = finish({late, newer})
    assert redirected_to(signed_in) == "/admin"
    assert Users.get_user_by_session_token(get_session(signed_in, :user_token)).id == context.user.id
    refute get_session(signed_in, :google_login)
  end

  test "old copies of the cookie and provider response cannot create a second session", context do
    {_, request} = attempt = start(context.conn)
    GoogleProvider.stub(context.keys, request, context.user.email)
    assert redirected_to(finish(attempt)) == "/admin"
    refused(finish(attempt))
    assert [_] = Users.list_sessions(context.user)
    Users.revoke_sessions(context.user)
    assert Users.list_sessions(context.user) == []
  end

  test "only a complete runtime configuration offers Google beside the password form", %{conn: conn} do
    {:ok, view, html} = live(conn, "/admin/login")
    assert has_element?(view, "#google_login_form[action='/admin/login/google'] button", "Sign in with Google")
    assert has_element?(view, "#login_form input[type=password]")
    refute html =~ GoogleProvider.config()[:client_secret]
    assert {:ok, _, nil} = Configuration.google_sign_in()

    for config <- [
          nil,
          [],
          [client_id: "only"],
          [client_secret: "only"],
          [domains: ["workspace.test"]],
          [client_secret: " ", client_id: "test", domains: ["workspace.test"]],
          Keyword.put(GoogleProvider.config(), :domains, []),
          Keyword.put(GoogleProvider.config(), :domains, ["*"])
        ] do
      put_test_env(Google, config)
      html = conn |> get("/admin/login") |> html_response(200)
      refute html =~ "google_login_form"
      assert html =~ "login_form"
      refused(post(conn, @start))

      if config in [nil, []] do
        assert {:ok, _, nil} = Configuration.google_sign_in()
      else
        assert {:warning, _, _, _} = Configuration.google_sign_in()
      end
    end
  end

  test "removing credentials disables an outstanding request too", %{conn: conn} do
    attempt = start(conn)
    put_test_env(Google, client_id: "only")
    assert {:incomplete, [:client_secret, :domains]} = Google.status()
    refused(finish(attempt))
  end

  test "an unsolicited callback cannot spend the browser's password attempts", %{conn: conn, user: user} do
    put_test_env(Google, nil)
    put_test_env(Throttle, login_per_ip: 1, window: :timer.hours(24 * 365 * 100))
    refused(get(conn, @callback_path, %{"error" => "access_denied"}))
    assert get_session(password(conn, user), :user_token)
  end

  test "the callback follows the admin host and port on single-site installations", %{conn: conn} do
    put_test_env(:tenancy_mode, :single)
    put_test_env(:site_key, "demo")
    start(conn, "https://second.example.test:4443")
  end

  test "missing, mismatched and expired state and cancelled sign-ins fail before exchange", %{conn: conn} do
    {pending, request} = start(conn)
    params = %{"code" => "test-code", "state" => request["state"]}
    url = request["redirect_uri"]
    refused(get(conn, url, params))
    refused(get(recycle(pending), url, Map.delete(params, "state")))

    refused(
      get(recycle(pending), url, %{"error" => "access_denied", "state" => "other"}),
      get_session(pending, :google_login)
    )

    refused(get(recycle(pending), url, %{params | "state" => "other"}), get_session(pending, :google_login))
    refused(get(recycle(pending), url, Map.put(params, "error", "access_denied")))
    refused(get(recycle(pending), "https://elsewhere.test" <> @callback_path, params))
    expired = change_session(pending, & &1, signed_at: System.system_time(:second) - 301)
    refused(get(expired, url, params))
  end

  defp change_session(conn, change, opts \\ []) do
    salt = "brando_google_login"
    {:ok, {uri, session}} = Phoenix.Token.decrypt(conn, salt, get_session(conn, :google_login))
    encrypted = Phoenix.Token.encrypt(conn, salt, {uri, change.(session)}, opts)
    conn |> recycle() |> init_test_session(%{google_login: encrypted})
  end

  test "each attempt has fresh state, nonce and PKCE, and requires the matching verifier", context do
    {pending, request} = start(context.conn)
    {_, other} = start(context.conn)
    for key <- ~w(state nonce code_challenge), do: refute(request[key] == other[key])
    GoogleProvider.stub(context.keys, request, context.user.email)
    params = %{"code" => "test-code", "state" => request["state"]}

    for key <- [:code_verifier, :state, :nonce] do
      refused(get(change_session(pending, &Map.delete(&1, key)), request["redirect_uri"], params))
    end

    wrong = change_session(pending, &Map.put(&1, :code_verifier, String.duplicate("v", 64)))
    refused(get(wrong, request["redirect_uri"], params))
  end

  test "the provider must sign the token with a current key", context do
    keys = %{context.keys | private: GoogleProvider.keys().private}
    refused(google_login(%{context | keys: keys}))
  end

  test "checks issuer, audience, expiry, nonce and verified email", context do
    for claim <- [
          %{"iss" => "other"},
          %{"aud" => "different-client"},
          %{"exp" => 1},
          %{"exp" => "invalid"},
          %{"nonce" => nil},
          %{"nonce" => :missing},
          %{"nonce" => "other"},
          %{"email_verified" => false},
          %{"email_verified" => :missing},
          %{"email" => :missing}
        ] do
      refused(google_login(context, claim))
    end

    assert Users.list_sessions(context.user) == []
  end

  test "timeout refuses the callback and consumes the pending sign-in", %{conn: conn} do
    Req.Test.stub(GoogleProvider, &Req.Test.transport_error(&1, :timeout))
    {_, request} = attempt = start(conn)
    failed = finish(attempt)
    refused(failed)
    refused(finish({failed, request}))
  end

  test "unknown accounts and unlisted or missing hosted domains get the password refusal and consume both limits",
       context do
    put_test_env(Throttle, login_per_account: 1, login_per_ip: 1, window: :timer.hours(24 * 365 * 100))
    count = Repo.aggregate(User, :count)

    for claims <- [%{"email" => "no-account@workspace.test"}, %{"hd" => :missing}, %{"hd" => "sub.workspace.test"}] do
      Throttle.reset()
      refused(google_login(context, claims))
      assert {:error, :rate_limited, _} = Throttle.check_login_ip("127.0.0.1")
      assert {:error, :rate_limited, _} = Throttle.check_login_account(claims["email"] || context.user.email)
    end

    assert Repo.aggregate(User, :count) == count
    assert Users.list_sessions(context.user) == []
  end

  test "neither a valid token nor a refused domain clears a lockout", %{user: user} = context do
    for _ <- 1..Throttle.config()[:lockout_after], do: Throttle.failed(user, :password)
    assert until = Throttle.locked_until(user)
    refused(google_login(context, %{"hd" => "other.test"}))
    refused(google_login(context))
    assert Throttle.locked_until(user) == until
    assert Users.list_sessions(user) == []
  end

  test "rate limits are shared with password sign-in in both directions", context do
    put_test_env(Throttle, login_per_account: 1, window: :timer.hours(24 * 365 * 100))
    refused(google_login(context, %{"hd" => "somewhere.test"}))
    throttled = password(context.conn, context.user)
    refute get_session(throttled, :user_token)
    assert Phoenix.Flash.get(throttled.assigns.flash, :error) =~ "Too many attempts"

    Throttle.reset()
    assert :ok = Throttle.check_login("127.0.0.1", context.user.email)
    refused(google_login(context))
  end

  test "deactivated and deleted accounts cannot sign in", %{user: user} = context do
    user = user |> Ecto.Changeset.change(active: false) |> Repo.update!()
    refused(google_login(context))

    user
    |> Ecto.Changeset.change(active: true, deleted_at: DateTime.truncate(DateTime.utc_now(), :second))
    |> Repo.update!()

    refused(google_login(context))
  end

  test "ambiguous case-insensitive email matches fail closed", %{user: user} = context do
    Factory.insert(:random_user, email: String.downcase(user.email))
    refused(google_login(context))
  end

  test "multi-site callbacks use only the admin host and the editor enters only their assigned site", context do
    put_test_env(:tenancy_mode, :multi)
    Cache.clear()

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Cache.clear()
    end)

    {:ok, alpha} = SiteAssetsFixtures.create_site("Alpha", "google-alpha", "google-alpha.test")
    {:ok, beta} = SiteAssetsFixtures.create_site("Beta", "google-beta", "google-beta.test")
    for site <- [alpha, beta], do: tenant_tables!(Tenant.prefix(site, hd(site.environments)))
    {:ok, _} = Access.grant(context.user, beta, :editor)

    router = BrandoIntegrationWeb.Router

    refute match?(
             %{plug: BrandoAdmin.UserSessionController},
             Phoenix.Router.route_info(router, "GET", @callback_path, "google-beta.test")
           )

    {_, request} = attempt = start(context.conn, "http://localhost:4000")
    GoogleProvider.stub(context.keys, request, context.user.email)
    signed_in = finish(attempt)
    assert redirected_to(signed_in) == "/admin"
    first = get(recycle(signed_in), "http://localhost:4000/admin/access-denied")
    assert first.assigns.current_site.id == beta.id
    assert first.assigns.current_environment.live
    assert [%{id: id}] = Access.list_sites(first.assigns.current_user)
    assert id == beta.id
  end
end

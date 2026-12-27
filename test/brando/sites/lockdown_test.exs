defmodule Brando.Sites.LockdownTest do
  # The tenant cache and the runtime visitor password belong to the node.
  use Brando.ConnCase, async: false

  alias Brando.Authorization.{Membership, Scope}
  alias Brando.Factory
  alias Brando.Sites.Lockdown
  alias Brando.SSG.Context
  alias Brando.Tenant.{Access, Cache, Registry}

  defmodule NoVisitorForm do
    import Phoenix.ConnTest, only: []
    use Phoenix.Router

    @before_compile Brando.Router
    pipeline :site do
      plug Brando.Plug.Lockdown
    end

    scope "/" do
      pipe_through :site
      get "/", BrandoIntegrationWeb.PageController, :index
    end
  end

  defmodule ConditionalPlug do
    import Phoenix.ConnTest, only: []
    use Phoenix.Router

    @before_compile Brando.Router
    get "/visitor", Brando.Test.VisitorController, :index, as: :lockdown
    post "/visitor", Brando.Test.VisitorController, :unlock

    def maybe_lock(conn, opts) do
      if Brando.config(:lockdown), do: Brando.Plug.Lockdown.call(conn, opts), else: conn
    end

    scope "/" do
      pipe_through :maybe_lock
      get "/", BrandoIntegrationWeb.PageController, :index
    end
  end

  defmodule RestrictedForm do
    import Phoenix.ConnTest, only: []
    use Phoenix.Router

    @before_compile Brando.Router
    scope "/", host: "first.test" do
      get "/visitor", Brando.Test.VisitorController, :index, as: :lockdown
      post "/visitor", Brando.Test.VisitorController, :unlock
    end

    scope "/" do
      pipe_through Brando.Plug.Lockdown
      get "/*path", BrandoIntegrationWeb.PageController, :show
    end
  end

  defmodule RestrictedPost do
    import Phoenix.ConnTest, only: []
    use Phoenix.Router

    @before_compile Brando.Router
    get "/visitor", Brando.Test.VisitorController, :index, as: :lockdown

    scope "/", host: "first.test" do
      post "/visitor", Brando.Test.VisitorController, :unlock
    end

    scope "/", host: ["first.test", "second.test"] do
      pipe_through Brando.Plug.Lockdown
      get "/", BrandoIntegrationWeb.PageController, :index
    end
  end

  defmodule SharedForm do
    import Phoenix.ConnTest, only: []
    use Phoenix.Router

    @before_compile Brando.Router
    scope "/", host: "www." do
      get "/visitor", Brando.Test.VisitorController, :index, as: :lockdown
      post "/visitor", Brando.Test.VisitorController, :unlock
    end

    scope "/", host: ["www.first.test", "www.second.test"] do
      pipe_through Brando.Plug.Lockdown
      get "/", BrandoIntegrationWeb.PageController, :index
    end
  end

  setup do
    put_test_env(:router_module, Brando.Test.LockdownRouter)
    put_test_env(:tenancy_mode, :none)
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:lockdown, false)
    put_test_env(:lockdown_password, "visitor")
    %{admin: Factory.insert(:random_user, role: :admin)}
  end

  # The generated router's order, including the Tenant plug in SiteContext.
  defp request(host, opts \\ []) do
    conn =
      :get
      |> Plug.Test.conn("http://" <> host <> Keyword.get(opts, :path, "/"))
      |> Plug.Test.init_test_session(Keyword.get(opts, :session, %{}))
      |> fetch_query_params()

    conn = if opts[:token], do: put_req_header(conn, Context.header(), opts[:token]), else: conn
    conn = Brando.Plug.Lockdown.call(conn, [])
    if conn.halted, do: conn, else: Brando.Plug.Tenant.call(conn, [])
  end

  defp locked?(conn), do: conn.halted and conn.status == 302 and get_resp_header(conn, "location") == ["/visitor"]

  test "standalone checks the password on enable, never on disable, with independent configuration expiry", %{
    admin: admin
  } do
    scope = Scope.standalone(admin)
    # Some installations pass the environment variable directly.
    put_test_env(:lockdown, "true")
    assert locked?(request("localhost"))
    put_test_env(:lockdown, true)
    assert locked?(request("localhost"))
    put_test_env(:lockdown_until, ~U[2020-01-01 00:00:00Z])
    refute request("localhost").halted

    for password <- [nil, "", "  "] do
      put_test_env(:lockdown_password, password)
      assert {:error, :no_password} = Lockdown.set_enabled(scope, true)
    end

    put_test_env(:lockdown_password, "visitor")
    assert :ok = Lockdown.set_enabled(scope, true)
    assert locked?(request("localhost"))
    refute request("localhost", path: "/__p__/shared").halted
    preview = Plug.Conn.put_private(Plug.Test.conn(:get, "/"), :brando_live_preview, true)
    refute Brando.Plug.Lockdown.call(preview, []).halted
    assert locked?(request("localhost", token: "unsigned"))

    conn = request("localhost", path: "/?key=visitor")
    refute conn.halted
    assert is_integer(get_session(conn, :lockdown_authorized))
    refute request("localhost", session: get_session(conn)).halted

    put_test_env(:lockdown_password, nil)
    assert locked?(request("localhost"))
    assert :ok = Lockdown.set_enabled(scope, false)
    refute request("localhost").halted

    put_test_env(:lockdown_until, nil)
    assert :ok = Lockdown.set_enabled(scope, false)
    assert locked?(request("localhost"))
  end

  test "an existing visitor route alone cannot enable a lock on an unprotected public pipeline", %{admin: admin} do
    scope = Scope.standalone(admin)
    put_test_env(:router_module, BrandoIntegrationWeb.Router)
    assert Brando.helpers().lockdown_path(Brando.endpoint(), :index) == "/coming-soon"
    assert {:error, :not_wired} = Lockdown.set_enabled(scope, true)
    refute Lockdown.id(nil)
    conn = :get |> Plug.Test.conn("/") |> Plug.Test.init_test_session(%{}) |> BrandoIntegrationWeb.Router.call([])
    assert conn.status == 200
    refute Lockdown.settings(scope).wired?
  end

  test "a public pipeline without a visitor form cannot enable a lock", %{admin: admin} do
    put_test_env(:router_module, NoVisitorForm)
    assert {:error, :not_wired} = Lockdown.set_enabled(Scope.standalone(admin), true)
    refute Lockdown.id(nil)
  end

  test "a conditional router function cannot stand in for the lockdown pipeline", %{admin: admin} do
    put_test_env(:router_module, ConditionalPlug)
    assert {:error, :not_wired} = Lockdown.set_enabled(Scope.standalone(admin), true)
  end

  for router <- [RestrictedForm, RestrictedPost] do
    test "the visitor form must cover every public host in #{inspect(router)}", %{admin: admin} do
      put_test_env(:router_module, unquote(router))
      assert {:error, :not_wired} = Lockdown.set_enabled(Scope.standalone(admin), true)
    end
  end

  test "the visitor form can use a host prefix covering both public sites", %{admin: admin} do
    put_test_env(:router_module, SharedForm)
    assert :ok = Lockdown.set_enabled(Scope.standalone(admin), true)
  end

  test "a visitor's cookie works when lockdown precedes fetch_session", %{admin: admin} do
    assert :ok = Lockdown.set_enabled(Scope.standalone(admin), true)
    store = Plug.Session.init(store: :cookie, key: "_visitor", signing_salt: "test")

    admitted =
      :post
      |> Plug.Test.conn("/visitor", %{"password" => "visitor"})
      |> Map.put(:secret_key_base, Brando.endpoint().config(:secret_key_base))
      |> Plug.Session.call(store)
      |> Brando.Test.LockdownRouter.call([])

    assert redirected_to(admitted) == "/"

    page =
      :get
      |> Plug.Test.conn("/")
      |> Plug.Test.recycle_cookies(admitted)
      |> Map.put(:secret_key_base, admitted.secret_key_base)
      |> Plug.Session.call(store)
      |> Brando.Plug.Lockdown.call([])

    refute page.halted
    assert get_session(page, :lockdown_authorized) == Lockdown.id(nil)
  end

  test "the standalone configuration grant ends when the admin takes over", %{admin: admin} do
    put_test_env(:lockdown, true)
    session = %{lockdown_authorized: true}
    refute request("localhost", session: session).halted
    assert :ok = Lockdown.set_enabled(Scope.standalone(admin), true)
    assert locked?(request("localhost", session: session))
    router = Brando.router()
    form = :get |> Plug.Test.conn("/visitor") |> Plug.Test.init_test_session(session) |> router.call([])
    assert form.resp_body == "Visitor form"

    granted =
      :post
      |> Plug.Test.conn("/visitor", %{"password" => "visitor"})
      |> Plug.Test.init_test_session(session)
      |> router.call([])

    assert redirected_to(granted) == "/"
    page = :get |> Plug.Test.conn("/") |> Plug.Test.init_test_session(get_session(granted)) |> router.call([])
    assert page.resp_body == "index"
  end

  test "a legacy administrator's stored role and active status decide each save", %{admin: admin} do
    scope = Scope.standalone(admin)
    assert %{} = Lockdown.settings(scope)
    Repo.update!(Ecto.Changeset.change(admin, active: false))
    assert {:error, :forbidden} = Lockdown.set_enabled(scope, true)
    admin |> Repo.reload!() |> Ecto.Changeset.change(active: true, role: :editor) |> Repo.update!()
    assert {:error, :forbidden} = Lockdown.set_enabled(scope, true)
    assert is_nil(Lockdown.id(nil))
  end

  test "groups recheck administrative rights even when the account still has the legacy role", %{admin: admin} do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    scope = Scope.standalone(admin)
    assert :ok = Lockdown.set_enabled(scope, true)
    Repo.delete_all(from m in Membership, where: m.user_id == ^admin.id)
    assert {:error, :forbidden} = Lockdown.set_enabled(scope, false)
    assert locked?(request("localhost"))
  end

  describe "named sites" do
    setup do
      put_test_env(:tenancy_mode, :multi)
      Cache.clear()
      on_exit(&Cache.clear/0)
      {site, live} = site("first")

      {:ok, staging} =
        Registry.create_environment(site, %{name: "Staging", key: "staging", domain: "staging.test"}, actor: :system)

      %{site: site, live: live, staging: staging}
    end

    test "named sites require a site-specific configuration grant even after a successful password check" do
      put_test_env(:lockdown, true)
      conn = :post |> Plug.Test.conn("http://first.test/coming-soon") |> Plug.Test.init_test_session(%{})
      assert Brando.Plug.Lockdown.password?(conn, "visitor")
      legacy = put_session(conn, :lockdown_authorized, true)
      assert locked?(request("first.test", session: get_session(legacy)))

      site("second")
      session = get_session(request("first.test", path: "/?key=visitor"))
      refute request("first.test", session: session).halted
      assert locked?(request("second.test", session: session))
    end

    test "the single site's lock follows the live environment and hosts without a domain", c do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:environment_schema_cloner, Brando.TenantCloners)
      put_test_env(:site_key, c.site.key)
      scope = Scope.site(c.admin, c.site, c.live)
      assert :ok = Lockdown.set_enabled(scope, true)
      assert locked?(request("first.test"))
      assert locked?(request("unbound.test"))
      assert {:ok, _} = Brando.Environments.set_live(c.staging, creator: :system)
      conn = request("first.test")
      assert locked?(conn)
      assert conn.assigns.current_environment.id == c.staging.id
      assert locked?(request("unbound.test"))
      assert :ok = Lockdown.set_enabled(Scope.site(c.admin, c.site, c.staging), false)
      refute request("first.test").halted
    end

    test "site assignments, locks, visitor sessions and admin bypass are site-specific", c do
      {other, _} = site("second")
      first = Scope.site(c.admin, c.site)
      second = Scope.site(c.admin, other)
      assert {:error, :forbidden} = Lockdown.set_enabled(first, true)
      {:ok, _} = Access.grant(c.admin, c.site, :admin)
      assert :ok = Lockdown.set_enabled(first, true)
      assert locked?(request("first.test"))
      assert locked?(request("staging.test"))
      refute request("second.test").halted
      assert request("unknown.test").status == 404
      assert {:error, :forbidden} = Lockdown.set_enabled(second, true)

      session = get_session(request("first.test", path: "/?key=visitor"))
      token = Brando.Users.generate_user_session_token(c.admin)
      refute request("first.test", session: %{user_token: token}).halted
      {:ok, _} = Access.grant(c.admin, other, :admin)
      assert :ok = Lockdown.set_enabled(second, true)
      assert locked?(request("second.test", session: session))
      :ok = Access.revoke(c.admin, c.site)
      assert locked?(request("first.test", session: %{user_token: token}))
      assert {:error, :forbidden} = Lockdown.set_enabled(first, false)
      assert :ok = Lockdown.set_enabled(second, false)
      assert locked?(request("first.test"))
      refute request("second.test").halted
    end

    test "the current site's group grants decide, even when the account manages another site", c do
      {other, _} = site("second")
      {:ok, _} = Access.grant(c.admin, c.site, :admin)
      {:ok, _} = Access.grant(c.admin, other, :editor)
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
      first = Scope.site(c.admin, c.site, c.live)
      second = Scope.site(c.admin, other)
      assert :ok = Lockdown.set_enabled(first, true)
      assert {:error, :forbidden} = Lockdown.set_enabled(second, true)
      assert {:error, :forbidden} = Lockdown.set_enabled(Scope.standalone(c.admin), true)
      assert {:error, :forbidden} = Lockdown.set_enabled(Scope.installation(c.admin), true)
      Repo.delete_all(from m in Membership, where: m.user_id == ^c.admin.id)
      assert {:error, :forbidden} = Lockdown.set_enabled(first, false)
      assert locked?(request("first.test"))
      refute request("second.test").halted
    end

    test "a signed build selects its environment before lockdown and a forged header earns no exception", c do
      {:ok, _} = Access.grant(c.admin, c.site, :admin)
      assert :ok = Lockdown.set_enabled(Scope.site(c.admin, c.site), true)
      assert locked?(request("first.test", token: "not-signed"))
      conn = request("first.test", token: Context.sign(c.site, c.staging, nil))
      refute conn.halted
      assert conn.private.brando_ssg_build
      assert conn.assigns.current_environment.id == c.staging.id
    end

    test "a change to static delivery is checked again on save", c do
      {:ok, _} = Access.grant(c.admin, c.site, :admin)
      scope = Scope.site(c.admin, c.site)
      refute Lockdown.settings(scope).static?
      {:ok, _} = Registry.update_site(c.site, %{delivery_mode: :static})
      assert Lockdown.settings(scope).static?
      assert {:error, :static} = Lockdown.set_enabled(scope, true)
      refute Lockdown.id(c.site.id)
    end
  end

  defp site(key) do
    {:ok, site} = Registry.create_site(%{name: key, key: key, languages: ["en"], default_language: "en"})

    {:ok, live} =
      Registry.create_environment(site, %{name: "Live", key: "live", domain: key <> ".test", live: true}, actor: :system)

    {site, live}
  end
end

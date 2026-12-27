defmodule BrandoAdmin.UtilsLockdownLiveTest do
  # The runtime visitor password is application configuration.
  use Brando.LiveCase, async: false

  alias Brando.Authorization.{Groups, Migration, Scope}
  alias Brando.Sites.Lockdown
  alias Brando.Tenant.{Access, Cache, Registry}

  @link "[data-menu-key=configuration] a[href='/admin/config/utils']"
  @on "#utils-lockdown [aria-checked=true]"
  @off "#utils-lockdown [aria-checked=false]"

  setup do
    put_test_env(:router_module, Brando.Test.LockdownRouter)
    put_test_env(Brando.Doctor, skip: Brando.Doctor.default_checks())
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
    put_test_env(:lockdown_password, "fixture-visitor")
  end

  defp account(role), do: Factory.insert(:random_user, role: role, config: %Brando.Users.UserConfig{})

  defp utilities(user) do
    {:ok, view, _} = live(log_in_user(admin_conn(), user), "/admin/config/utils")
    view
  end

  test "a legacy administrator can find the switch without developer tools" do
    view = utilities(account(:admin))
    nav = find_live_child(view, "brando-nav")
    assert has_element?(nav, @link)
    refute has_element?(nav, "a[href='/admin/config/assets']")
    refute has_element?(nav, "a[href='/admin/config/content/modules']")
    refute has_element?(view, "#utils-caches")
    assert has_element?(view, @off)
  end

  test "two standalone administrators see a lock lifted without refreshing" do
    first = utilities(account(:admin))
    first |> element(@off) |> render_click()
    second = utilities(account(:admin))
    assert has_element?(second, @on)
    first |> element(@on) |> render_click()
    refute Lockdown.id(nil)
    assert has_element?(second, @off)
  end

  describe "named sites" do
    setup do
      put_test_env(:tenancy_mode, :multi)
      Cache.clear()

      on_exit(fn ->
        Brando.Tenant.put_prefix(nil)
        Cache.clear()
      end)

      {:ok, site} = Registry.create_site(%{name: "Alpha", key: "alpha", languages: ["en"], default_language: "en"})
      tenant_environment!(site, "production")
      %{site: site}
    end

    defp site_conn(user, site, environment \\ "production") do
      admin_conn()
      |> log_in_user(user)
      |> put_session("brando_site_key", site.key)
      |> put_session("brando_environment_key", environment)
    end

    test "a site assignment decides the legacy menu and controls", %{site: site} do
      manager = account(:editor)
      editor = account(:admin)
      {:ok, _} = Access.grant(manager, site, :admin)
      {:ok, _} = Access.grant(editor, site, :editor)
      {:ok, view, _} = live(site_conn(manager, site), "/admin/config/utils")
      assert has_element?(find_live_child(view, "brando-nav"), @link)
      assert has_element?(view, @off)
      {:ok, denied, _} = live(site_conn(editor, site), "/admin/config/utils")
      refute has_element?(find_live_child(denied, "brando-nav"), @link)
      refute has_element?(denied, "#utils-lockdown")
    end

    test "changes reach other environments of just this site", %{site: site, current_user: owner} do
      tenant_environment!(site, "staging")
      {:ok, other} = Registry.create_site(%{name: "Beta", key: "beta", languages: ["en"], default_language: "en"})
      tenant_environment!(other, "production")
      manager = account(:editor)
      {:ok, _} = Access.grant(manager, site, :admin)
      {:ok, live_view, _} = live(site_conn(manager, site), "/admin/config/utils")
      {:ok, staging, _} = live(site_conn(owner, site, "staging"), "/admin/config/utils")
      {:ok, beta, _} = live(site_conn(owner, other), "/admin/config/utils")
      live_view |> element(@off) |> render_click()
      assert has_element?(staging, @on)
      assert has_element?(beta, @off)
      staging |> element(@on) |> render_click()
      assert has_element?(live_view, @off)
    end

    test "static delivery offers only removal of a previous dynamic lock", %{site: site, current_user: owner} do
      :ok = Lockdown.set_enabled(Scope.site(owner, site), true)
      {:ok, _} = Registry.update_site(site, %{delivery_mode: :static})
      {:ok, view, _} = live(site_conn(owner, site), "/admin/config/utils")
      refute has_element?(view, "#utils-lockdown [role=switch]")
      view |> element("#utils-lockdown button") |> render_click()
      refute has_element?(view, "#utils-lockdown button")
      refute Lockdown.id(site.id)
    end

    test "groups need Utilities read to open the page and both updates to keep the switch", %{
      site: site,
      current_user: owner
    } do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Migration.run()
      manager = account(:editor)
      {:ok, _} = Access.grant(manager, site, :editor)
      scope = Scope.site(owner, site)
      grants = ~w(brando.admin.access brando.pages.read brando.utilities.update brando.environments.update)
      {:ok, group} = Groups.create(scope, %{name: "Site operators"}, grants)
      {:ok, :ok} = Groups.add_member(scope, group.id, manager.id)
      conn = site_conn(manager, site)
      {:ok, pages, _} = live(conn, "/admin/pages")
      refute has_element?(find_live_child(pages, "brando-nav"), @link)
      assert {:error, {:redirect, %{to: "/admin/access-denied"}}} = live(conn, "/admin/config/utils")
      grants = ["brando.utilities.read" | grants]
      {:ok, group} = Groups.update(scope, group.id, %{}, grants, group.lock_version)
      {:ok, view, _} = live(conn, "/admin/config/utils")
      assert has_element?(find_live_child(view, "brando-nav"), @link)
      view |> element(@off) |> render_click()
      assert has_element?(view, @on)
      {:ok, group} = Groups.update(scope, group.id, %{}, grants -- ["brando.utilities.update"], group.lock_version)
      refute has_element?(view, "#utils-lockdown")
      {:ok, group} = Groups.update(scope, group.id, %{}, grants, group.lock_version)
      assert has_element?(view, @on)
      {:ok, _} = Groups.update(scope, group.id, %{}, grants -- ["brando.environments.update"], group.lock_version)
      refute has_element?(view, "#utils-lockdown")
      render_click(view, "set_lockdown", %{"enabled" => "false"})
      assert_redirect(view, "/admin/access-denied")
      assert Lockdown.id(site.id)
    end
  end

  test "a missing public plug prevents enabling but preserves removal of a saved lock", %{conn: conn} do
    {:ok, view, _} = live(conn, "/admin/config/utils")
    assert has_element?(view, @off)
    put_test_env(:router_module, BrandoIntegrationWeb.Router)
    view |> element(@off) |> render_click()
    refute Lockdown.id(nil)
    refute has_element?(view, "#utils-lockdown [role=switch]")
    Repo.insert!(%Lockdown{})
    put_test_env(:lockdown, true)
    {:ok, view, _} = live(conn, "/admin/config/utils")
    refute has_element?(view, "#utils-lockdown [role=switch]")
    view |> element("#utils-lockdown button") |> render_click()
    refute Lockdown.id(nil)
    assert Lockdown.configured?()
  end

  test "the password stays off the page and removing it does not prevent disabling", %{conn: conn} do
    {:ok, view, html} = live(conn, "/admin/config/utils")
    refute html =~ "fixture-visitor"
    assert has_element?(view, "#utils-lockdown [aria-checked=false]:not([disabled])")
    put_test_env(:lockdown_password, nil)
    view |> element("#utils-lockdown button") |> render_click()
    assert has_element?(view, "#utils-lockdown button[disabled]")
    refute Lockdown.id(nil)

    put_test_env(:lockdown_password, "fixture-visitor")
    {:ok, view, _} = live(conn, "/admin/config/utils")
    view |> element("#utils-lockdown button") |> render_click()
    assert Lockdown.id(nil)
    put_test_env(:lockdown_password, nil)
    {:ok, view, _} = live(conn, "/admin/config/utils")
    assert has_element?(view, "#utils-lockdown [aria-checked=true]:not([disabled])")
    view |> element("#utils-lockdown button") |> render_click()
    refute Lockdown.id(nil)
  end

  test "an editor has no switch and cannot send the event directly" do
    user = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    {:ok, view, _} = live(log_in_user(admin_conn(), user), "/admin/config/utils")
    refute has_element?(find_live_child(view, "brando-nav"), @link)
    refute has_element?(view, "#utils-lockdown")
    render_click(view, "set_lockdown", %{"enabled" => "true"})
    assert_redirect(view, "/admin/access-denied")
    refute Lockdown.id(nil)
  end
end

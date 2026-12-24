defmodule BrandoAdmin.UtilsLockdownLiveTest do
  # The runtime visitor password is application configuration.
  use Brando.LiveCase, async: false

  alias Brando.Sites.Lockdown

  setup do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
    put_test_env(:lockdown_password, "fixture-visitor")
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
    refute has_element?(view, "#utils-lockdown")
    render_click(view, "set_lockdown", %{"enabled" => "true"})
    assert_redirect(view, "/admin/access-denied")
    refute Lockdown.id(nil)
  end
end

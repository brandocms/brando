defmodule Brando.Test.UsersTest do
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.ConnCase, async: true, group: :shared_locks
  use Brando.Test

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest, only: [live: 2]

  alias Brando.Pages.Page

  describe "log_in_user/2" do
    test "moves a conn on the default test host to the endpoint's host with several sites only" do
      user = insert_user()

      for mode <- [:none, :single] do
        put_test_env(:tenancy_mode, mode)
        assert log_in_user(build_conn(), user).host == "www.example.com", "#{mode}"
      end

      put_test_env(:tenancy_mode, :multi)
      assert log_in_user(build_conn(), user).host == BrandoAdmin.AdminHost.endpoint_host()
      assert log_in_user(%{build_conn() | host: "acme.example.com"}, user).host == "acme.example.com"
    end
  end

  describe "legacy roles" do
    test "a user has the role given, a superuser by default" do
      assert %{role: :superuser} = insert_user()
      assert %{role: :editor, name: "Ed"} = insert_user(role: :editor, name: "Ed")
    end

    test "permissions need groups mode" do
      assert_raise ArgumentError, ~r/groups mode/, fn -> insert_user(permissions: ["brando.pages.read"]) end
    end

    test "a role gives no group membership" do
      for role <- [:superuser, :admin, :editor, :user], do: assert(memberships(insert_user(role: role)) == [])
    end
  end

  describe "groups mode" do
    setup do
      put_test_env(:authorization_mode, :groups)
      put_test_env(:tenancy_mode, :none)
      :ok
    end

    test "a user can do exactly what they are granted" do
      user = insert_user(permissions: ["brando.admin.access", "brando.pages.read"])

      assert Brando.Authorization.can?(user, :read, Page)
      refute Brando.Authorization.can?(user, :update, Page)
      assert {:error, :forbidden} = Brando.Pages.create_page(params_for(Page), user)
    end

    test "unknown permission keys are named" do
      assert_raise ArgumentError, ~r/brando.pages.fly/, fn -> insert_user(permissions: ["brando.pages.fly"]) end
    end

    test "a role user joins the group the legacy backfill gives that role" do
      superuser = insert_user()
      admin = insert_user(role: :admin)
      editor = insert_user(role: :editor)
      user = insert_user(role: :user)

      assert memberships(superuser) == [{:installation, :superuser}]
      assert memberships(admin) == [{:standalone, :admin}]
      assert memberships(editor) == [{:standalone, :editor}]
      assert memberships(user) == [{:standalone, :user}]

      assert Brando.Authorization.Engine.superuser?(superuser)
      refute Brando.Authorization.Engine.superuser?(editor)
      assert Brando.Authorization.can?(editor, :update, Page)
      refute Brando.Authorization.can?(editor, :update, Brando.Sites.GlobalSet)
      assert Brando.Authorization.can?(admin, :update, Brando.Sites.GlobalSet)
      refute Brando.Authorization.Engine.backend_access?(user)
    end

    test "a later backfill run gives a role user nothing more" do
      editor = insert_user(role: :editor)
      assert {:ok, _} = Brando.Authorization.Migration.run([])
      assert memberships(editor) == [{:standalone, :editor}]
    end

    test "the import goes by the stored role, not a struct loaded before a demotion" do
      user = insert_user(role: :user, permissions: [])
      stale = %{user | role: :superuser}

      assert {:ok, :ok} = Brando.Authorization.Migration.import_user(stale)
      refute Brando.Authorization.Engine.superuser?(user)
    end

    test "with permissions:, a role gives no group" do
      user = insert_user(role: :superuser, permissions: ["brando.admin.access"])
      refute Brando.Authorization.Engine.superuser?(user)
      refute Brando.Authorization.can?(user, :read, Page)

      user = insert_user(role: :editor, permissions: [])
      assert memberships(user) == [{:standalone, nil}]
      refute Brando.Authorization.Engine.backend_access?(user)
    end

    test "a preset group a test changed keeps its grants" do
      editor = insert_user(role: :editor)
      group = Brando.Repo.get_by!(Brando.Authorization.Group, preset: :editor, scope_kind: :standalone)

      Brando.Repo.delete_all(
        from g in Brando.Authorization.Grant, where: g.group_id == ^group.id and g.permission_key == "brando.pages.update"
      )

      other = insert_user(role: :editor)

      for user <- [editor, other] do
        assert Brando.Authorization.can?(user, :read, Page)
        refute Brando.Authorization.can?(user, :update, Page)
      end
    end

    test "insert_entry/3 creates as a new superuser without user:" do
      assert %Page{id: id} = insert_entry(Page)
      assert %Page{creator_id: creator_id} = Brando.Repo.get!(Page, id)
      assert memberships(%Brando.Users.User{id: creator_id}) == [{:installation, :superuser}]
    end

    test "logging in with a role reaches the admin", %{conn: conn} do
      {conn, user} = log_in_as(conn, role: :editor)

      assert memberships(user) == [{:standalone, :editor}]
      assert {:ok, _view, _html} = live(conn, "/admin/pages")
    end

    test "logging in adds admin access", %{conn: conn} do
      {conn, user} = log_in_as(conn, permissions: ["brando.pages.read"])

      assert Plug.Conn.get_session(conn, :user_token)
      assert Brando.Authorization.Engine.backend_access?(user)
    end
  end

  # The scope and preset of each group `user` is a member of
  defp memberships(user) do
    Brando.Repo.all(
      from g in Brando.Authorization.Group,
        join: m in Brando.Authorization.Membership,
        on: m.group_id == g.id,
        where: m.user_id == ^user.id,
        select: {g.scope_kind, g.preset}
    )
  end

  test "a logged-in conn reaches the admin", %{conn: conn} do
    {conn, _user} = log_in_as(conn, role: :admin)
    assert {:ok, _view, html} = live(conn, "/admin/pages")
    assert html =~ "Pages"
  end
end

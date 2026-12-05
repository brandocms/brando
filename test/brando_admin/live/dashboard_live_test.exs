defmodule BrandoAdmin.DashboardLiveTest do
  # An open dashboard follows a change to its user's permissions without a
  # reload. Grouped, one at a time: it takes the authorization lock
  # (Brando.Authorization.Groups.lock!/0), which a test's sandbox transaction
  # holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.Authorization.{Groups, Migration, Scope}
  alias Brando.Content.Identifier

  setup %{conn: conn} do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    owner = Factory.insert(:random_user, role: :superuser)
    user = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    {:ok, _} = Migration.run()
    page = Factory.insert(:page, title: "Studio notes", status: :draft)

    Repo.insert!(%Identifier{
      schema: Brando.Pages.Page,
      entry_id: page.id,
      title: page.title,
      status: :draft,
      language: :en,
      updated_at: DateTime.utc_now(:second)
    })

    %{scope: Scope.standalone(owner), user: user, conn: log_in_user(conn, user)}
  end

  test "drafts and recent content follow a permission change without a reload", c do
    {:ok, group} =
      Groups.create(c.scope, %{name: "Dashboard access"}, ~w(brando.admin.access brando.pages.read brando.pages.update))

    {:ok, :ok} = Groups.add_member(c.scope, group.id, c.user.id)

    {:ok, view, _html} = live(c.conn, "/admin/dashboard")
    assert has_element?(view, ".dashboard-entry", "Studio notes")
    assert has_element?(view, ".dashboard-card.is-linked", "Studio notes")

    # Read only: listed, without an edit link or a draft to edit
    grant(c, group.id, ~w(brando.admin.access brando.pages.read))
    refute has_element?(view, ".dashboard-entry")
    assert has_element?(view, ".dashboard-card", "Studio notes")
    refute has_element?(view, ".dashboard-card.is-linked")

    # The admin alone: nothing to list
    grant(c, group.id, ~w(brando.admin.access))
    refute has_element?(view, ".dashboard-card")
    assert has_element?(view, ".dashboard-recent .workspace-empty")
  end

  defp grant(c, group_id, keys) do
    {:ok, groups} = Groups.list(c.scope)
    group = Enum.find(groups, &(&1.id == group_id))
    {:ok, _} = Groups.update(c.scope, group.id, %{name: group.name}, keys, group.lock_version)
  end
end

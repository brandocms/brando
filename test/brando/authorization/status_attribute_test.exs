defmodule Brando.Authorization.StatusAttributeTest do
  # An entry type whose Blueprint declares `attribute :status, :status`
  # without `trait :status` has a publish permission of its own (#4113).
  # Grouped, one at a time: a test user with a role takes the authorization
  # lock (Brando.Authorization.Groups.lock!/0), which a test's sandbox
  # transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks
  use Brando.Test

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization
  alias Brando.Authorization.Catalog
  alias Brando.StatusAttributeTest, as: Notices
  alias Brando.StatusAttributeTest.Notice
  alias BrandoAdmin.Components.Content.List.Row

  @update ~w(brando.admin.access brando.status_attribute_notices.read brando.status_attribute_notices.create
             brando.status_attribute_notices.update)
  @publish "brando.status_attribute_notices.publish"

  describe "the permission catalogue" do
    test "a status attribute of the :status type has a publication status, with or without the trait" do
      assert Catalog.publication_status?(Notice)
      assert Catalog.publication_status?(Brando.Pages.Page)
      refute Brando.Images.Image.has_trait(Brando.Trait.Status)

      for schema <- [Brando.Images.Image, Brando.Videos.Video, Brando.Content.Module] do
        refute Catalog.publication_status?(schema), inspect(schema)
      end
    end

    test "gives the type a publish permission, and a processing state none" do
      assert %{key: @publish, section: "Content"} = Catalog.get(:publish, Notice)
      assert Catalog.get(:update, Brando.Images.Image)
      refute Catalog.get(:publish, Brando.Images.Image)
      refute Catalog.get(:publish, Brando.Videos.Video)
    end

    test "an Editor or Admin preset created from now on holds it" do
      for preset <- [:editor, :admin],
          kind <- [:standalone, :site],
          do: assert(@publish in Catalog.preset_permissions(preset, kind))
    end
  end

  describe "groups mode" do
    setup do
      put_test_env(:authorization_mode, :groups)
      put_test_env(:tenancy_mode, :none)
      :ok
    end

    test "a superuser creates as published and publishes a draft" do
      superuser = insert_user()

      assert {:ok, %{status: :published}} = Notices.create_notice(%{title: "Live", status: :published}, superuser)
      assert {:ok, draft} = Notices.create_notice(%{title: "Draft", status: :draft}, superuser)
      assert {:ok, %{status: :published}} = Notices.update_notice(draft.id, %{status: :published}, superuser)
    end

    test "without publish, a user with update can neither publish, set pending nor change or unpublish what is published" do
      user = insert_user(permissions: @update)
      draft = insert_entry(Notice, %{title: "Draft", status: :draft})
      published = insert_entry(Notice, %{title: "Live", status: :published})

      assert {:ok, %{title: "Still a draft"}} = Notices.update_notice(draft.id, %{title: "Still a draft"}, user)
      assert {:ok, %{status: :disabled}} = Notices.update_notice(draft.id, %{status: :disabled}, user)
      assert {:ok, _} = Notices.update_notice(draft.id, %{status: :draft}, user)

      assert {:error, :forbidden} = Notices.create_notice(%{title: "New", status: :published}, user)
      refute Repo.get_by(Notice, title: "New")

      assert {:error, :forbidden} = Notices.update_notice(draft.id, %{status: :published}, user)
      assert {:error, :forbidden} = Notices.update_notice(draft.id, %{status: :pending}, user)
      assert %{status: :draft, title: "Still a draft"} = Repo.get!(Notice, draft.id)

      assert {:error, :forbidden} = Notices.update_notice(published.id, %{title: "Changed"}, user)
      assert {:error, :forbidden} = Notices.update_notice(published.id, %{status: :draft}, user)
      assert %{status: :published, title: "Live"} = Repo.get!(Notice, published.id)
    end

    test "with publish, the user publishes, sets pending and changes or unpublishes what is published" do
      user = insert_user(permissions: [@publish | @update])
      draft = insert_entry(Notice, %{title: "Draft", status: :draft})
      other = insert_entry(Notice, %{title: "Other", status: :draft})
      published = insert_entry(Notice, %{title: "Live", status: :published})

      assert {:ok, %{status: :published}} = Notices.create_notice(%{title: "New", status: :published}, user)
      assert {:ok, %{status: :published}} = Notices.update_notice(draft.id, %{status: :published}, user)
      assert {:ok, %{status: :pending}} = Notices.update_notice(other.id, %{status: :pending}, user)
      assert {:ok, %{title: "Changed"}} = Notices.update_notice(published.id, %{title: "Changed"}, user)
      assert {:ok, %{status: :draft}} = Notices.update_notice(published.id, %{status: :draft}, user)
    end

    test "an Editor preset an earlier backfill created keeps the grants it has" do
      editor = insert_user(role: :editor)
      group = Repo.get_by!(Authorization.Group, preset: :editor, scope_kind: :standalone)
      assert Repo.get_by(Authorization.Grant, group_id: group.id, permission_key: @publish)
      assert Authorization.can?(editor, :publish, Notice)

      # As a preset created before the type had the permission
      Repo.delete_all(from g in Authorization.Grant, where: g.group_id == ^group.id and g.permission_key == @publish)
      assert {:ok, _} = Authorization.Migration.run([])

      refute Repo.get_by(Authorization.Grant, group_id: group.id, permission_key: @publish)
      refute Authorization.can?(editor, :publish, Notice)
      assert Authorization.can?(editor, :update, Notice)
    end

    test "the form offers Published only to a user who may publish", %{conn: conn} do
      notice = insert_entry(Notice, %{title: "Draft", status: :draft})

      for {permissions, disabled?} <- [{@update, true}, {[@publish | @update], false}] do
        {conn, _user} = log_in_as(conn, permissions: permissions)
        {view, _html} = open_form(conn, notice, path: "/admin/status-attribute/notices/update/#{notice.id}")

        assert has_element?(view, ~s([data-testid=status-options] input[value=published])), inspect(permissions)
        assert has_element?(view, ~s([data-testid=status-options] input[value=published][disabled])) == disabled?
      end
    end

    test "the list row offers the status menu only to a user who may publish" do
      notice = insert_entry(Notice, %{title: "Live", status: :published})

      for {permissions, menu?} <- [{@update, false}, {[@publish | @update], true}] do
        user = insert_user(permissions: permissions)

        html =
          Authorization.Boundary.with_scope(Authorization.Scope.current(user), fn ->
            rendered_to_string(Row.status(%{entry: notice, soft_delete?: false, __changed__: nil}))
          end)

        assert html =~ ~s(class="status-dropdown) == menu?, inspect(permissions)
      end
    end
  end

  describe "legacy mode" do
    test "a superuser and an editor publish as before" do
      for role <- [:superuser, :editor] do
        user = insert_user(role: role)
        assert {:ok, draft} = Notices.create_notice(%{title: "Draft #{role}", status: :draft}, user)
        assert {:ok, %{status: :published}} = Notices.update_notice(draft.id, %{status: :published}, user)
        assert {:ok, %{status: :published}} = Notices.create_notice(%{title: "Live #{role}", status: :published}, user)
      end
    end
  end
end

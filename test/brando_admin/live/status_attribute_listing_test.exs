defmodule BrandoAdmin.StatusAttributeListingTest do
  # The listing of an entry type whose Blueprint declares `attribute :status,
  # :status` without `trait :status` (#4121): the status filter, a saved view
  # that keeps it, and the row's status control, which changes the status in
  # legacy and groups mode for those who may publish.
  # Grouped, one at a time: a test user with a role takes the authorization
  # lock (Brando.Authorization.Groups.lock!/0)
  use Brando.LiveCase, async: true, group: :shared_locks
  use Brando.Test

  alias Brando.ListingViews.Params
  alias Brando.StatusAttributeTest.Notice
  alias BrandoAdmin.Components.Content.List.Row

  @path "/admin/status-attribute/notices"
  @update ~w(brando.status_attribute_notices.read brando.status_attribute_notices.create
             brando.status_attribute_notices.update)
  @publish "brando.status_attribute_notices.publish"

  setup do
    %{
      draft: insert_entry(Notice, %{title: "Draft notice", status: :draft}),
      published: insert_entry(Notice, %{title: "Live notice", status: :published})
    }
  end

  defp dropdown(entry), do: "#status-dropdown-#{BrandoAdmin.Utils.make_id(entry)}"

  defp status(entry), do: Repo.get!(Notice, entry.id).status

  defp set_status(view, entry, status),
    do: render_hook(view, "set_status", %{"id" => entry.id, "status" => status, "schema" => to_string(Notice)})

  test "the listing filters by status, and each row has its status control", %{conn: conn} = c do
    {conn, _user} = log_in_as(conn)
    {:ok, view, _html} = live(conn, @path)

    assert has_element?(view, ".statuses button[phx-value-status=draft]")
    assert has_element?(view, dropdown(c.draft))
    assert has_element?(view, dropdown(c.published))

    {:ok, view, _html} = live(conn, @path <> "?status=draft")
    assert has_element?(view, ".statuses button[phx-value-status=draft][aria-pressed=true]")
    assert has_element?(view, dropdown(c.draft))
    refute has_element?(view, dropdown(c.published))
  end

  test "a saved view keeps the status filter" do
    listing = Enum.find(Notice.__listings__(), &(&1.name == :default))

    assert Params.from_query(%{"status" => "draft", "page" => "2"}, listing, Notice) == %{"status" => "draft"}
    assert Params.sanitize(%{"status" => "draft"}, listing, Notice) == %{"status" => "draft"}
    assert Params.sanitize(%{"status" => "vanished"}, listing, Notice) == %{}
  end

  describe "the row's status control in legacy mode" do
    test "an editor publishes a draft and unpublishes a published notice", %{conn: conn} = c do
      {conn, _user} = log_in_as(conn, role: :editor)
      {:ok, view, _html} = live(conn, @path)

      set_status(view, c.draft, "published")
      assert status(c.draft) == :published

      set_status(view, c.published, "draft")
      assert status(c.published) == :draft
    end

    test "a status of another type, an image's processing state, is not changed", %{conn: conn} do
      {conn, _user} = log_in_as(conn, role: :editor)
      {:ok, view, _html} = live(conn, @path)
      image = Brando.Factory.insert(:image, status: :unprocessed)

      render_hook(view, "set_status", %{
        "id" => image.id,
        "status" => "processed",
        "schema" => to_string(Brando.Images.Image)
      })

      assert Repo.get!(Brando.Images.Image, image.id).status == :unprocessed
    end
  end

  describe "the row's status control in groups mode" do
    setup do
      put_test_env(:authorization_mode, :groups)
      put_test_env(:tenancy_mode, :none)
      :ok
    end

    test "a user with publish publishes a draft and unpublishes a published notice", %{conn: conn} = c do
      {conn, _user} = log_in_as(conn, permissions: [@publish | @update])
      {:ok, view, _html} = live(conn, @path)

      set_status(view, c.draft, "published")
      assert status(c.draft) == :published

      set_status(view, c.published, "draft")
      assert status(c.published) == :draft
    end

    test "a user without publish changes neither", %{conn: conn} = c do
      {conn, _user} = log_in_as(conn, permissions: @update)
      {:ok, view, _html} = live(conn, @path)

      set_status(view, c.draft, "published")
      set_status(view, c.published, "draft")

      assert status(c.draft) == :draft
      assert status(c.published) == :published
    end

    # A parent without a status whose child rows are notices: the row that
    # renders it, and the event from a listing of a type without a status
    test "a child row decides by the child's type", %{conn: conn} = c do
      assert has_child_control?(c.published, [@publish | @update])
      refute has_child_control?(c.published, @update)

      {publisher, _user} = log_in_as(conn, permissions: [@publish, "brando.images.read" | @update])
      {:ok, view, _html} = live(publisher, "/admin/assets/images")
      set_status(view, c.draft, "published")
      assert status(c.draft) == :published

      {editor, _user} = log_in_as(conn, permissions: ["brando.images.read" | @update])
      {:ok, view, _html} = live(editor, "/admin/assets/images")
      set_status(view, c.published, "draft")
      assert status(c.published) == :published
    end
  end

  defp has_child_control?(notice, permissions) do
    user = insert_user(permissions: ["brando.admin.access" | permissions])

    html =
      Brando.Authorization.Boundary.with_scope(Brando.Authorization.Scope.current(user), fn ->
        rendered_to_string(
          Row.child_row(%{
            schema: Brando.LanguageProposalTest.Plain,
            entry: notice,
            child_listing: [%{schema: Notice, name: :default}],
            editor?: false,
            target: nil,
            content_language: "en",
            permanent_delete?: false,
            current_user: user,
            __changed__: nil
          })
        )
      end)

    assert html =~ ~s(class="badge badge--success")
    html =~ ~s(class="status-dropdown)
  end
end

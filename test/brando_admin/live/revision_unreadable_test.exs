defmodule BrandoAdmin.RevisionUnreadableTest do
  # A revision a newer release stored, one whose bytes are damaged, and one that
  # holds what the schema no longer takes: the drawer says why it cannot load,
  # activate or schedule them, and the entry stays as it is
  use Brando.LiveCase, async: true

  alias Brando.EntryDocument
  alias Brando.Pages.Page
  alias Brando.StoredVersions

  setup %{current_user: user} do
    page = Factory.insert(:page, title: "Now", creator: user)
    <<"brando:entry", 1, rest::binary>> = EntryDocument.encode(%{page | title: "Then"})
    StoredVersions.insert_revision!(Page, page.id, 0, <<"brando:entry", 2, rest::binary>>)
    StoredVersions.insert_revision!(Page, page.id, 1, binary_part(rest, 0, 100))
    %{page: page}
  end

  for {name, number, message} <- [{"a newer release stored", 0, "A newer release"}, {"is damaged", 1, "is damaged"}] do
    test "one that #{name} says so whatever it is asked for", c do
      {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}", "page_form")
      drawer = view |> cid_of("#page_form-revisions-drawer-tab-activity") |> then(&with_target(view, &1))
      tomorrow = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()
      number = to_string(unquote(number))

      for {event, params} <- [
            {"select_revision", %{"revision" => number}},
            {"activate_revision", %{"value" => number}},
            {"schedule", %{"revision" => number, "publish_at" => tomorrow}}
          ] do
        render_hook(drawer, event, params)
        assert_push_event(view, "b:alert", %{type: "error", message: message})
        assert {event, message =~ unquote(message)} == {event, true}
      end

      assert has_element?(view, "input[name='page[title]'][value='Now']")
      assert Repo.get!(Page, c.page.id).title == "Now"
      assert {:ok, revisions} = Brando.Revisions.list_revision_metadata(Page, c.page.id)
      refute Enum.any?(revisions, &(&1.active or &1.scheduled))
    end
  end

  # An option the schema had when the revision was stored
  test "one with an option that is gone loads with it marked, and is not activated", c do
    page = Repo.preload(Repo.get!(Page, c.page.id), Brando.Blueprint.preloads_for(Page))
    StoredVersions.revision!(%{page | title: "Then"}, 2, &Map.put(&1, :language, :volapuk))
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}", "page_form")
    drawer = view |> cid_of("#page_form-revisions-drawer-tab-activity") |> then(&with_target(view, &1))

    render_hook(drawer, "activate_revision", %{"value" => "2"})
    assert_push_event(view, "b:alert", %{type: "error", message: message})
    assert message =~ "Language: is invalid"
    assert Repo.get!(Page, c.page.id).title == "Now"

    render_hook(drawer, "select_revision", %{"revision" => "2"})
    assert has_element?(view, "input[name='page[title]'][value='Then']")
    assert has_element?(view, ".field-error", "is invalid")
  end

  test "reading one through the entry's context gives the reason", c do
    assert Brando.Pages.get_page(%{matches: %{id: c.page.id}, revision: 0}) == {:error, {:revision, {:newer_format, 2}}}
    assert Brando.Pages.get_page(%{matches: %{id: c.page.id}, revision: 1}) == {:error, {:revision, :invalid_snapshot}}
    assert Brando.Pages.get_page(%{matches: %{id: c.page.id}, revision: 9}) == {:error, {:page, :not_found}}
  end
end

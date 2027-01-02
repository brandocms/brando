defmodule BrandoAdmin.FrontendEditWithoutBlocksTest do
  # The editor of the published page (`BrandoAdmin.FrontendEdit.EditorLive`) on a field of an
  # entry without blocks, whose save is another than the one with blocks
  # (`frontend_edit_live_test.exs`)
  use Brando.LiveCase, async: true

  alias Brando.FrontendEdit
  alias Brando.RichTextDefaultFormTest.Note

  @stale "[data-testid=frontend-edit-stale]"

  setup %{conn: conn} do
    put_test_env(FrontendEdit, enabled: true)
    note = Repo.insert!(%Note{title: "Note", subtitle: "<p>Before</p>"})
    key = FrontendEdit.Fields.key(Note, note.id, :title)
    {view, _html} = live_form(conn, "/admin/frontend-edit?field=#{key}", "note_form")
    %{view: view, note: note}
  end

  defp save(view, title) do
    params = %{"note" => %{"title" => title}}
    view |> element("#note_form_form") |> render_change(Map.put(params, "_target", ~w(note title)))
    view |> form("#note_form_form", params) |> render_submit()
  end

  test "the page hears that a field is saved, and its own save isn't somebody else's", %{view: view, note: note} do
    save(view, "First")
    assert_push_event(view, "b:frontend-edit", %{type: "saved"})
    assert Repo.reload!(note).title == "First"
    refute has_element?(view, @stale)
  end

  @tag :capture_log
  test "the page hears that a save was refused, and why", %{view: view, note: note} do
    save(view, "")
    assert_push_event(view, "b:frontend-edit", %{type: "save_failed"})
    assert Repo.reload!(note).title == "Note"
    save(view, "Valid")
    assert_push_event(view, "b:frontend-edit", %{type: "saved"})
  end

  test "the editor stays on the page after each save", %{view: view, note: note} do
    for title <- ~w(First Second Third) do
      save(view, title)
      assert_push_event(view, "b:frontend-edit", %{type: "saved"})
      assert Repo.reload!(note).title == title
    end
  end
end

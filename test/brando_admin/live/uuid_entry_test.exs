defmodule BrandoAdmin.UuidEntryTest do
  # Recovery copies name an entry by a number. One with a UUID has its editors'
  # work in the edit session and nowhere else.
  use Brando.LiveCase, async: true

  alias Brando.UuidTest.Note

  setup %{conn: conn} do
    Repo.query!("CREATE TABLE uuid_notes (id uuid PRIMARY KEY, title text, text text)")
    note = Repo.insert!(%Note{title: "Saved", text: "Text"})
    %{note: note, open: fn -> conn |> live_form("/admin/uuid-notes/update/#{note.id}", "note_form") |> elem(0) end}
  end

  defp field(view, name), do: view |> render() |> form_params("#note_form_form") |> get_in(["note", name])
  defp offers?(view), do: has_element?(view, "[data-testid=draft-notice]")

  test "the page holds what is typed until the session has it, and nothing says it is stored", %{open: open} do
    view = open.()
    assert has_element?(view, "#note_form-el[data-draft-enabled]")
    params = %{"note" => %{"title" => "Typed"}, "_target" => ~w(note title), "__entry_push" => "4"}
    view |> element("#note_form_form") |> render_change(params)
    settle(view)
    assert_push_event(view, "b:recovery", %{stored: 4})
    refute render(view) =~ "Recovery copy saved"
  end

  test "what is typed while the connection is down goes back into the form, and can be saved", c do
    view = c.open.()
    html = render(view)
    kill_live(view)

    view = c.open.()
    page_returns(view, html, "note_form", [typed_input("note[title]", "Typed offline")])
    assert {field(view, "title"), field(view, "text")} == {"Typed offline", "Text"}
    refute offers?(view)
    assert_push_event(view, "b:recovery", %{stored: _})

    push_save(view, "note_form", %{"stay" => true})
    settle(view)
    assert Repo.reload!(c.note).title == "Typed offline"
  end
end

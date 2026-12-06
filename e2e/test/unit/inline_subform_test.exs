defmodule E2eProjectWeb.InlineSubformTest do
  # The client form's inline subform (E2eProject.Projects.InlineRow): an entry
  # inserted between rows goes where it was inserted, a required field's
  # error shows in its row, a removed row goes, and the rows are saved in the
  # order shown. This was a browser test in
  # e2e/playwright/tests/projects/inline-subform.spec.js; the Insert and
  # Remove buttons in the browser are driven by dragged-row-choices.spec.js.
  # Not async: the form's LiveView shares the test's sandbox.
  use E2eProjectWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias E2eProject.Projects.{Client, InlineRow}
  alias E2eProject.Repo

  @form "#client_form_form"

  defp query(view, selector),
    do: view |> render() |> LazyHTML.from_document() |> LazyHTML.query(selector)

  defp row_keys(view),
    do:
      view
      |> query(".subform--table .subform-entry[data-row-key]")
      |> LazyHTML.attribute("data-row-key")

  # The rows' titles in the order shown
  defp titles(view),
    do:
      view
      |> query(~s(.subform--table .subform-entry input[name$="[title]"]))
      |> LazyHTML.attribute("value")

  # Typing in the row at `index`
  defp type_title(view, index, title) do
    view
    |> form(@form, %{"client" => %{"inline_rows" => %{to_string(index) => %{"title" => title}}}})
    |> render_change(%{"_target" => ["client", "inline_rows", to_string(index), "title"]})
  end

  defp add_row(view),
    do: view |> element(".subform--table [phx-click*=add_subentry]") |> render_click()

  # A row's remove button sends the form with the row's index to drop
  defp remove_row(view, index) do
    view
    |> form(@form)
    |> render_change(%{
      "client" => %{"drop_inline_rows_ids" => [to_string(index)]},
      "_target" => ["client", "drop_inline_rows_ids"]
    })
  end

  defp row(key), do: ~s(.subform--table [data-row-key="#{key}"])

  @tag :capture_log
  test "entries are inserted between rows, removed, and saved in the order shown", %{conn: conn} do
    {conn, _user} = log_in_as(conn, role: :superuser)

    {view, _html} =
      open_form(conn, Client, path: "/admin/projects/clients/create", form_id: "client_form")

    view |> form(@form, %{"client" => %{"name" => "Inline client"}}) |> render_change()

    add_row(view)
    add_row(view)
    type_title(view, 0, "First")
    type_title(view, 1, "Third")

    # Insert sits on the row above which the entry goes
    [_first, third] = row_keys(view)
    view |> element("#{row(third)} button.subform-insert") |> render_click()
    assert titles(view) == ["First", "New row", "Third"]
    type_title(view, 1, "Second")

    # A required field's error shows in its row
    add_row(view)
    [_, _, _, blank] = row_keys(view)
    type_title(view, 3, "")
    assert {:error, _errors} = save_form(view, Client, %{}, form_id: "client_form")
    assert has_element?(view, "#{row(blank)} .field-error")

    remove_row(view, 3)
    assert titles(view) == ["First", "Second", "Third"]

    assert {:ok, _path} = save_form(view, Client, %{}, form_id: "client_form")
    client = Repo.get_by!(Client, name: "Inline client")

    assert Repo.all(
             from r in InlineRow,
               where: r.client_id == ^client.id,
               order_by: [r.sequence, r.id],
               select: r.title
           ) ==
             ["First", "Second", "Third"]
  end
end

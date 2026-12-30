defmodule BrandoAdmin.RowsWithoutIdTest do
  # A list whose rows have no `:id` is none of the edit session's
  # (`Form.Rows.Grants.lists/2`): its rows go with the form that has them, by the
  # places they are drawn in, and reach the other editors with a save.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.RowsTest.Ledger
  alias Brando.RowsTest.LedgerLine
  alias Brando.RowsTest.LedgerMark
  alias Brando.Test.FormRows
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form.Input.SubformHelpers

  @form "#ledger_form_form"

  setup do
    users = for _ <- 1..2, do: Users.insert_user(role: :superuser)
    modules = for name <- ~w(One Two Three), do: Factory.insert(:module, name: name, namespace: "ledger")

    # A cast numbers them from 0
    lines =
      for {{module, label}, n} <- Enum.with_index(Enum.zip(modules, ~w(One Two)), 1),
          do: %LedgerLine{module_id: module.id, label: label, sequence: n}

    entry = Repo.insert!(%Ledger{title: "Ledger", lines: lines})
    [a, b] = Enum.map(users, &log_in_user(Phoenix.ConnTest.build_conn(), &1))
    %{entry: entry, a: a, b: b, module: List.last(modules)}
  end

  defp open(conn, entry) do
    {view, _} = live_form(conn, "/admin/ledgers/update/#{entry.id}", "ledger_form")
    view
  end

  defp target(view), do: with_target(view, cid_of(view, "#ledger_form-el"))
  defp params(view), do: view |> render() |> form_params(@form)
  defp labels(view, field \\ "lines"), do: view |> params() |> get_in(["ledger"]) |> FormRows.rows(field) |> labels_of()
  defp labels_of(rows), do: Enum.map(rows, & &1["label"])
  defp add(view, field \\ "lines"), do: view |> element("#ledger_#{field}-table .add-entry-button") |> render_click()

  defp send_event(view, params), do: view |> target() |> render_hook("validate", with_operation(params, view))

  defp change(view, path, value) do
    path = view |> params() |> FormRows.input_path(["ledger" | path])
    send_event(view, view |> params() |> put_in(path, value) |> Map.put("_target", path))
  end

  defp remove(view, place) do
    [_, _, index] = view |> params() |> FormRows.input_path(["ledger", "lines", to_string(place)])
    target = ["ledger", "drop_line_ids"]
    send_event(view, view |> params() |> put_in(target, [index, ""]) |> Map.put("_target", target))
  end

  defp reorder(view, order) do
    target = ["ledger", "sort_line_ids"]
    params = params(view)
    sort = get_in(params, target)
    send_event(view, params |> put_in(target, Enum.map(order, &Enum.at(sort, &1))) |> Map.put("_target", target))
  end

  defp add_line(view, module) do
    add(view)
    change(view, ["lines", "2", "label"], "Three")
    change(view, ["lines", "2", "module_id"], to_string(module.id))
  end

  defp save(view, params \\ nil) do
    view |> target() |> render_hook("save_redirect_target", %{})
    view |> element(@form) |> render_submit((params || params(view)) |> with_operation(view))
    settle(view)
  end

  # The page as its editor left it is back in a new process
  defp come_back(view, conn, entry, html, typed \\ []) do
    kill_live(view)
    view = open(conn, entry)
    page_returns(view, html, "ledger_form", typed)
    view
  end

  # `html` with "One" typed over by "First", and what the page holds of that
  defp typed_offline(html),
    do: {String.replace(html, ~s(value="One"), ~s(value="First")), [typed_label(html)]}

  defp typed_label(html), do: typed_in_form(html, "ledger[lines][0][label]", "First")

  defp stored(entry),
    do: Repo.all(from line in LedgerLine, where: line.ledger_id == ^entry.id, order_by: line.sequence, select: line.label)

  test "a row is added, typed in, moved and stored among the others", c do
    view = open(c.a, c.entry)
    add(view)
    assert labels(view) == ["One", "Two", ""]
    change(view, ["lines", "2", "label"], "Three")
    change(view, ["lines", "2", "module_id"], to_string(c.module.id))
    change(view, ["lines", "0", "label"], "First")
    change(view, ["title"], "Renamed")
    assert labels(view) == ["First", "Two", "Three"]

    reorder(view, [2, 0, 1])
    assert labels(view) == ["Three", "First", "Two"]
    remove(view, 2)
    assert labels(view) == ["Three", "First"]

    save(view)
    assert stored(c.entry) == ["Three", "First"]
    assert labels(view) == ["Three", "First"]
    assert labels(open(c.b, c.entry)) == ["Three", "First"]

    # The saved rows are the stored ones from here on
    change(view, ["lines", "0", "label"], "Third")
    save(view)
    assert stored(c.entry) == ["Third", "First"]
  end

  test "two rows added at once are both there", c do
    view = open(c.a, c.entry)
    queue_clicks(view, element(view, "#ledger_lines-table .add-entry-button"))
    await(fn -> labels(view) == ["One", "Two", "", ""] end)
  end

  # The number is what an input sends the form as its row's place, for a picked
  # or uploaded image too
  test "the rows are numbered by their places after rows were removed and moved", c do
    view = open(c.a, c.entry)
    add_line(view, c.module)
    remove(view, 0)
    reorder(view, [1, 0])
    assert labels(view) == ["Three", "Two"]
    lines = params(view)["ledger"]["lines"]
    assert %{"0" => %{"label" => "Three"}, "1" => %{"label" => "Two"}} = lines
    assert map_size(lines) == 2
  end

  test "a row is put in above another", c do
    view = open(c.a, c.entry)
    view |> element("#ledger_lines_1-entry .subform-insert") |> render_click()
    assert labels(view) == ["One", "", "Two"]
  end

  test "a colleague sees the rows once they are saved", c do
    a = open(c.a, c.entry)
    b = open(c.b, c.entry)
    add_line(a, c.module)
    change(b, ["title"], "By B")
    await(fn -> params(a)["ledger"]["title"] == "By B" end)
    assert labels(a) == ["One", "Two", "Three"]
    assert labels(b) == ["One", "Two"]

    save(a)
    await(fn -> labels(b) == ["One", "Two", "Three"] end)
    change(b, ["lines", "0", "label"], "First")
    save(b)
    assert stored(c.entry) == ["First", "Two", "Three"]
  end

  # Its rows are as unsaved as the rest of what the editor changed
  test "an unsaved row stays when a colleague saves something else", c do
    a = open(c.a, c.entry)
    b = open(c.b, c.entry)
    add_line(b, c.module)

    change(a, ["title"], "By A")
    save(a)
    await(fn -> params(b)["ledger"]["title"] == "By A" end)
    refute_push_event(b, "b:alert", %{}, 50)
    assert labels(b) == ["One", "Two", "Three"]
    save(b)
    assert stored(c.entry) == ["One", "Two", "Three"]
  end

  # Every event has all the rows the page shows, whichever input it is for
  describe "a colleague's saved row stays when this editor" do
    setup c do
      %{view_a: open(c.a, c.entry), view_b: open(c.b, c.entry)}
    end

    defp colleague_saves(c) do
      add_line(c.view_a, c.module)
      save(c.view_a)
      await(fn -> labels(c.view_b) == ["One", "Two", "Three"] end)
    end

    defp typed_title(view) do
      target = ["ledger", "title"]
      view |> params() |> put_in(target, "By B") |> Map.put("_target", target)
    end

    test "had typed in another field", c do
      send_event(c.view_b, typed_title(c.view_b))
      colleague_saves(c)
      save(c.view_b)
      assert stored(c.entry) == ["One", "Two", "Three"]
    end

    test "types in another field on a page that hasn't drawn it", c do
      typed = typed_title(c.view_b)
      colleague_saves(c)
      send_event(c.view_b, typed)
      assert labels(c.view_b) == ["One", "Two", "Three"]
      save(c.view_b)
      assert stored(c.entry) == ["One", "Two", "Three"]
      assert Repo.reload!(c.entry).title == "By B"
    end

    test "types in the list, or saves, on a page that hasn't drawn it", c do
      drawn = params(c.view_b)
      target = ["ledger", "lines", "0", "label"]
      colleague_saves(c)
      send_event(c.view_b, drawn |> put_in(target, "First") |> Map.put("_target", target))
      assert labels(c.view_b) == ["One", "Two", "Three"]
      save(c.view_b, drawn)
      assert stored(c.entry) == ["One", "Two", "Three"]
    end

    test "comes back with a page that hasn't drawn it", c do
      html = render(c.view_b)
      colleague_saves(c)
      b = come_back(c.view_b, c.b, c.entry, html)
      assert labels(b) == ["One", "Two", "Three"]
      save(b)
      assert stored(c.entry) == ["One", "Two", "Three"]
    end
  end

  test "a change from before the page has drawn a new row leaves the row there", c do
    view = open(c.a, c.entry)
    target = ["ledger", "title"]
    typed = view |> params() |> put_in(target, "Typed") |> Map.put("_target", target)
    add(view)
    send_event(view, typed)
    assert labels(view) == ["One", "Two", ""]
    assert params(view)["ledger"]["title"] == "Typed"
  end

  # It would leave the rows an input isn't in out of its event if it could name
  # them (`assets/src/hooks/Form/oneInput.js`), and the cast takes out what is not there
  test "the page is given nothing to tell the rows by", c do
    view = open(c.a, c.entry)
    add(view)
    add(view, "marks")
    assert has_element?(view, "#ledger_marks-table .subform-entry")
    refute has_element?(view, "[data-row-key]")
    refute has_element?(view, "[data-row-name]")

    # Nor in a component of the site's own
    field = Phoenix.Component.to_form(Ecto.Changeset.change(c.entry))[:lines]
    rows = SubformHelpers.row_forms(field, false)
    assert Enum.map(rows, &SubformHelpers.row_attrs(&1, field)) == [%{}, %{}]
  end

  describe "after a reconnect" do
    test "the unsaved rows are there again", c do
      view = open(c.a, c.entry)
      add_line(view, c.module)
      view = come_back(view, c.a, c.entry, render(view))
      assert labels(view) == ["One", "Two", "Three"]
      save(view)
      assert stored(c.entry) == ["One", "Two", "Three"]
    end

    test "what was typed in a row without a connection is there, and the rows around it", c do
      view = open(c.a, c.entry)
      {html, typed} = typed_offline(render(view))
      view = come_back(view, c.a, c.entry, html, typed)
      assert labels(view) == ["First", "Two"]
      save(view)
      assert stored(c.entry) == ["First", "Two"]
    end

    test "so it is beside unsaved rows", c do
      view = open(c.a, c.entry)
      add_line(view, c.module)
      {html, typed} = typed_offline(render(view))
      view = come_back(view, c.a, c.entry, html, typed)
      assert labels(view) == ["First", "Two", "Three"]
    end

    for {how, control, value, left} <- [
          {"moved", "sort_line_ids", ["1", "0"], ["Two", "One"]},
          {"taken out", "drop_line_ids", ["0", ""], ["Two"]}
        ] do
      test "a row that was #{how} without a connection is so", c do
        view = open(c.a, c.entry)
        params = view |> render() |> recovery_params(@form) |> put_in(["ledger", unquote(control)], unquote(value))
        kill_live(view)
        view = open(c.a, c.entry)
        view |> target() |> render_hook("recover_form", params)
        assert labels(view) == unquote(left)
      end
    end

    test "typing in rows that a colleague has saved since is there, and the editor is told", c do
      b = open(c.b, c.entry)
      {html, typed} = typed_offline(render(b))
      a = open(c.a, c.entry)
      add_line(a, c.module)
      save(a)
      b = come_back(b, c.b, c.entry, html, typed)
      assert_push_event(b, "b:alert", %{message: "Someone else has saved" <> _})
      assert labels(b) == ["First", "Two"]
    end
  end

  # A draft has no place for it, and the form can't tell the row
  test "typing that comes without the page's rows changes none, and stays with the page", c do
    view = open(c.a, c.entry)
    typed = typed_label(render(view))
    hand_typing(view, "ledger_form", [typed])
    assert_push_event(view, "b:recovery", %{forget: [], hold: [^typed]})
    assert_push_event(view, "b:alert", %{id: "unstored"})
    assert labels(view) == ["One", "Two"]
  end

  # There is no telling whose row is which: the later save has the whole list
  test "two editors who both changed the list are told that the later save wins", c do
    a = open(c.a, c.entry)
    b = open(c.b, c.entry)
    change(b, ["lines", "0", "label"], "By B")
    add_line(a, c.module)
    save(a)
    assert_push_event(b, "b:alert", %{message: "Someone else has saved" <> _}, 5_000)
    assert labels(b) == ["By B", "Two"]
    save(b)
    assert stored(c.entry) == ["By B", "Two"]
  end

  test "an editor who comes back with changes to a list that was saved meanwhile is told", c do
    a = open(c.a, c.entry)
    b = open(c.b, c.entry)
    change(b, ["lines", "0", "label"], "By B")
    html = render(b)
    add_line(a, c.module)
    save(a)
    b = come_back(b, c.b, c.entry, html)
    assert_push_event(b, "b:alert", %{message: "Someone else has saved" <> _})
    assert labels(b) == ["By B", "Two"]
  end

  test "rows without any key are added and stored", c do
    view = open(c.a, c.entry)
    for label <- ~w(Red Blue), do: add_mark(view, label)
    assert labels(view, "marks") == ~w(Red Blue)
    change(view, ["title"], "Renamed")
    save(view)
    assert Enum.sort(Repo.all(from mark in LedgerMark, select: mark.label)) == ~w(Blue Red)
    assert view |> labels("marks") |> Enum.sort() == ~w(Blue Red)
    assert c.b |> open(c.entry) |> labels("marks") |> Enum.sort() == ~w(Blue Red)
  end

  defp add_mark(view, label) do
    place = view |> labels("marks") |> length()
    add(view, "marks")
    change(view, ["marks", to_string(place), "label"], label)
  end
end

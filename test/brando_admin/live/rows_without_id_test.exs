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

  @form "#ledger_form_form"

  setup do
    users = for _ <- 1..2, do: Users.insert_user(role: :superuser)
    modules = for name <- ~w(One Two Three), do: Factory.insert(:module, name: name, namespace: "ledger")

    lines =
      for {{module, label}, n} <- Enum.with_index(Enum.zip(modules, ~w(One Two))),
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

  # A page leaves the rows an input isn't in out of its event only when it can
  # name them (`assets/src/hooks/Form/oneInput.js`)
  defp send_event(view, params) do
    refute has_element?(view, "[data-row-key]")
    view |> target() |> render_hook("validate", with_operation(params, view))
  end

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

  defp save(view) do
    view |> target() |> render_hook("save_redirect_target", %{})
    view |> element(@form) |> render_submit(view |> params() |> with_operation(view))
    settle(view)
  end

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
    add(a)
    change(a, ["lines", "2", "label"], "Three")
    change(a, ["lines", "2", "module_id"], to_string(c.module.id))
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
    add(b)
    change(b, ["lines", "2", "label"], "Three")
    change(b, ["lines", "2", "module_id"], to_string(c.module.id))

    change(a, ["title"], "By A")
    save(a)
    await(fn -> params(b)["ledger"]["title"] == "By A" end)
    assert labels(b) == ["One", "Two", "Three"]
    save(b)
    assert stored(c.entry) == ["One", "Two", "Three"]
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

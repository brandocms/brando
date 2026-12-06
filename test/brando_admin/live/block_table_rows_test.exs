defmodule BrandoAdmin.BlockTableRowsTest do
  # A table block's rows are added, inserted and removed in its form, and
  # saved in the order shown. Dragging a row, and the Remove button's own
  # change event, are the browser's (block-table-rows.spec.js).
  use Brando.LiveCase, async: true

  alias Brando.EditSessionEditors

  setup %{current_user: user} do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: Brando.Utils.generate_uid(), name: "Person List"})

    for {key, n} <- Enum.with_index(~w(name role)) do
      Repo.insert!(%Brando.Content.Var{
        type: :string,
        key: key,
        label: %{"en" => String.capitalize(key)},
        table_template_id: template.id,
        sequence: n
      })
    end

    module =
      Brando.ProposalFixtures.module!(user, "Person List", "{% for row in table_rows %}{{ row.name }}{% endfor %}",
        table_template_id: template.id
      )

    page = Factory.insert(:page, creator: user, title: "Table page")
    block = Brando.Test.Blocks.insert_block(page, module, user: user)
    {:ok, page: page, uid: block.uid}
  end

  test "a row added after a removal follows the rows left", c do
    view = open(c)
    add_row(view, c.uid)
    set_name(view, c.uid, 0, "First")
    add_row(view, c.uid)
    set_name(view, c.uid, 1, "Second")
    save(view)
    assert saved_names(c.page) == ["First", "Second"]

    view = open(c)
    remove_row(view, c.uid, 0)
    assert names(view, c.uid) == ["Second"]

    add_row(view, c.uid)
    set_name(view, c.uid, 1, "Third")
    assert names(view, c.uid) == ["Second", "Third"]

    save(view)
    assert saved_names(c.page) == ["Second", "Third"]
  end

  test "a row inserted between two others keeps its place after saving", c do
    view = open(c)
    add_row(view, c.uid)
    set_name(view, c.uid, 0, "Alice")
    add_row(view, c.uid)
    set_name(view, c.uid, 1, "Charlie")

    # Insert sits on the line above its row
    view |> element("#block-#{c.uid} .table-row[data-id=\"1\"] .subform-insert") |> render_click()
    assert names(view, c.uid) == ["Alice", "", "Charlie"]
    set_name(view, c.uid, 1, "Bob")

    save(view)
    assert saved_names(c.page) == ["Alice", "Bob", "Charlie"]
  end

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp add_row(view, uid) do
    view |> element("#block-#{uid} [data-testid=add-table-row]") |> render_click()
    settle(view)
  end

  defp set_name(view, uid, row, name),
    do: EditSessionEditors.set(view, uid, ["entry_block", "block", "table_rows", "#{row}", "vars", "0", "value"], name)

  # Remove posts the form with its own name and value added, as its
  # `JS.dispatch("change")` does
  defp remove_row(view, uid, row) do
    selector = "#entry_block_form-#{uid}"
    html = render(view)

    [{_, attrs, _}] =
      html |> Floki.parse_document!() |> Floki.find(~s(#{selector} .table-row[data-id="#{row}"] .subform-delete))

    attrs = Map.new(attrs)
    path = attrs["name"] |> String.trim_trailing("[]") |> Plug.Conn.Query.decode() |> key_path()

    params =
      html
      |> form_params(selector)
      |> update_in(path, &(List.wrap(&1) ++ [attrs["value"]]))
      |> Map.put("_target", path)

    view |> element(selector) |> render_change(params)
    settle(view)
  end

  defp key_path(map) when map == %{}, do: []
  defp key_path(map) when is_map(map), do: map |> Enum.at(0) |> then(fn {k, v} -> [k | key_path(v)] end)
  defp key_path(_), do: []

  defp names(view, uid) do
    rows = view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(["entry_block", "block", "table_rows"])
    for n <- 0..(map_size(rows) - 1), do: get_in(rows, ["#{n}", "vars", "0", "value"])
  end

  defp saved_names(page) do
    [%{block: block}] = EditSessionEditors.rows(page)

    block.table_rows
    |> Enum.sort_by(& &1.sequence)
    |> Enum.map(&(&1.vars |> Enum.find(fn v -> v.key == "name" end)).value)
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view, 3_000)
  end
end

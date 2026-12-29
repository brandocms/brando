defmodule BrandoAdmin.BlockTableRowsTest do
  # A table block's rows are added, inserted and removed in its form, and
  # saved in the order shown. Dragging a row, and the Remove button's own
  # change event, are the browser's (block-table-rows.spec.js).
  use Brando.LiveCase, async: true

  alias Brando.Content.Block
  alias Brando.EditSessionEditors
  alias Brando.Pages.Page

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
    {:ok, page: page, uid: block.uid, template: template}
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

  # The browser posts the table with every field of the block's form, and the
  # rows it posts are no change to it
  describe "typing in a variable of a block" do
    for level <- [:root, :child], rows <- [[], ~w(Alice Bob)] do
      test "leaves its table as it is, also when the form comes back (#{level} block, rows #{inspect(rows)})", c do
        {page, form} = saved_block!(c, unquote(level), unquote(rows))
        c = %{c | page: page}
        view = open(c)

        for title <- ["Our", "Our people"] do
          set_title(view, form, title)
          assert title(view, form) == title
          assert table(view, form) == shown_table(unquote(rows))
        end

        # typed while the connection was gone
        params = view |> render() |> recovery_params(form)
        params = params |> put_in(title_path(params), "All our people") |> Plug.Conn.Query.encode()
        kill_live(view)
        view = open(c)
        cid = cid_of(view, form)
        queue_events(view, & &1.(cid, "form", "validate_block", params))
        assert title(view, form) == "All our people"
        assert table(view, form) == shown_table(unquote(rows))

        save(view)
        assert %{table_rows: saved, vars: [%{value: "All our people"}]} = saved_block(page)
        assert names(saved) == unquote(rows)
      end
    end

    test "leaves its table empty before the block is saved", c do
      module = people!(c, nil)
      c = %{c | page: Factory.insert(:page, creator: c.current_user, title: "New block")}
      {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
      view |> element("[data-testid=all-modules]") |> render_click()
      insert = ~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])
      view |> element(insert) |> render_click()
      form = "form[id^=entry_block_form-]"
      await_selector(view, form)

      for title <- ["Our", "Our people"] do
        set_title(view, form, title)
        assert title(view, form) == title
        assert table(view, form) == shown_table([])
      end

      view |> element("#{form} [data-testid=add-table-row]") |> render_click()
      assert table(view, form) == shown_table([""])
    end
  end

  test "a table whose rows are all removed is shown as empty, and saved so", c do
    {page, form} = saved_block!(c, :root, ["Alice"])
    c = %{c | page: page}
    view = open(c)
    "#entry_block_form-" <> uid = form
    remove_row(view, uid, 0)
    set_title(view, form, "Nobody")
    assert table(view, form) == shown_table([])
    save(view)
    assert %{table_rows: [], vars: [%{value: "Nobody"}]} = saved_block(page)
  end

  # A module with a variable and the table
  defp people!(c, section) do
    Brando.ProposalFixtures.module!(c.current_user, "People", "<h2>{{ title }}</h2>",
      parent_id: section && section.module_id,
      vars: [%{type: "string", key: "title", label: "Title", value: "People"}],
      table_template_id: c.template.id
    )
  end

  # A page with such a block, or one with it as a child, saved with a row for
  # each of `names`: `{page, selector of the block's form}`
  defp saved_block!(c, level, names) do
    page = Factory.insert(:page, creator: c.current_user, title: "People")

    section =
      if level == :child do
        code = "<section>{{ content }}</section>"
        insert_block!(c, Brando.ProposalFixtures.module!(c.current_user, "Section", code, multi: true), nil, %{})
      end

    rows = for name <- names, do: %{"vars" => [var("name", "Name", name), var("role", "Role", "")]}
    content = %{"vars" => [var("title", "Title", "People")], "table_rows" => rows}
    block = insert_block!(c, people!(c, section), section, content)
    Repo.insert!(struct(Page.Blocks, %{entry_id: page.id, block_id: (section || block).id, sequence: 0}))
    {page, if(section, do: "#child_block_form-#{block.uid}", else: "#entry_block_form-#{block.uid}")}
  end

  defp var(key, label, value), do: %{"type" => "string", "key" => key, "label" => label, "value" => value}

  defp insert_block!(c, module, parent, content) do
    params = %{
      "uid" => Brando.Utils.generate_uid(),
      "type" => if(parent, do: "module_entry", else: "module"),
      "module_id" => module.id,
      "multi" => module.multi,
      "parent_id" => parent && parent.id,
      "creator_id" => c.current_user.id,
      "source" => to_string(Page.Blocks)
    }

    %Block{} |> Block.recursive_block_changeset(Map.merge(params, content), c.current_user) |> Repo.insert!()
  end

  defp saved_block(page) do
    case EditSessionEditors.rows(page) do
      [%{block: %{children: [child]}}] -> child
      [%{block: block}] -> block
    end
  end

  defp title_path(params) do
    [name] = Map.keys(Map.take(params, ~w(entry_block child_block)))
    if name == "entry_block", do: ~w(entry_block block vars 0 value), else: ~w(child_block vars 0 value)
  end

  defp title(view, form) do
    params = view |> render() |> form_params(form)
    get_in(params, title_path(params))
  end

  defp set_title(view, form, title) do
    params = view |> render() |> form_params(form)
    path = title_path(params)
    view |> element(form) |> render_change(params |> put_in(path, title) |> Map.put("_target", path))
  end

  # What the table shows: its headings, the names in its rows, their count and
  # whether it says it is empty
  defp table(view, form) do
    html = view |> render() |> Floki.parse_document!() |> Floki.find("#{form} .table-block")
    text = fn selector -> html |> Floki.find(selector) |> Enum.map(&(&1 |> Floki.text() |> String.trim())) end

    %{
      headings: text.(".subform-table-heading"),
      names: html |> Floki.find(".table-row") |> Enum.map(&row_name/1),
      count: text.(".subform-table-count"),
      empty: Floki.text(html) =~ "the table is empty"
    }
  end

  defp row_name(row),
    do: row |> Floki.find("input[type=text]") |> hd() |> Floki.attribute("value") |> List.first("")

  defp shown_table([]), do: %{headings: [], names: [], count: [], empty: true}

  defp shown_table(names) do
    count = if length(names) == 1, do: "1 row", else: "#{length(names)} rows"
    %{headings: ["Name", "Role"], names: names, count: [count], empty: false}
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
    names(block.table_rows)
  end

  defp names(table_rows) do
    table_rows
    |> Enum.sort_by(& &1.sequence)
    |> Enum.map(&(&1.vars |> Enum.find(fn v -> v.key == "name" end)).value)
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end
end

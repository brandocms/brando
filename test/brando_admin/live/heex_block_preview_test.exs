defmodule BrandoAdmin.HeexBlockPreviewTest do
  # The form draws a HEEx module with its own template, so what the template
  # reads of the block has to be there as it is on the site
  use Brando.LiveCase, async: true

  alias Brando.Content.Block
  alias Brando.EditSessionEditors
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures

  setup %{current_user: user} do
    {:ok, page: Factory.insert(:page, creator: user)}
  end

  defp module!(c, code, opts \\ []) do
    c.current_user
    |> ProposalFixtures.module!("HEEx", "-", opts)
    |> Ecto.Changeset.change(type: :heex, code: code)
    |> Repo.update!()
  end

  defp insert_block!(c, module, params) do
    defaults = %{
      "uid" => Brando.Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "multi" => module.multi,
      "creator_id" => c.current_user.id,
      "source" => to_string(Page.Blocks)
    }

    %Block{} |> Block.recursive_block_changeset(Map.merge(defaults, params), c.current_user) |> Repo.insert!()
  end

  defp put_on_page!(c, block),
    do: Repo.insert!(struct(Page.Blocks, %{entry_id: c.page.id, block_id: block.id, sequence: 0}))

  defp texts(html, selector),
    do: html |> Floki.parse_document!() |> Floki.find(selector) |> Enum.map(&(&1 |> Floki.text() |> String.trim()))

  defp shown(view), do: view |> render() |> texts(".block-heex-preview .read")

  defp on_site(c, module) do
    Brando.Content.Blocks.render_entries_with_module_id(module.id)
    Page |> Repo.get!(c.page.id) |> Map.fetch!(:rendered_blocks) |> texts(".read")
  end

  test "has the rows of the block's table, as they are typed, added and taken out", c do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: Brando.Utils.generate_uid(), name: "People"})

    Repo.insert!(%Brando.Content.Var{
      type: :string,
      key: "name",
      label: %{"en" => "Name"},
      table_template_id: template.id
    })

    code = ~s|<i :for={row <- @block.table_rows} class="read">{row.name}, {hd(row.vars).value}</i>|
    module = module!(c, code, table_template_id: template.id)
    cell = &%{"type" => "string", "key" => "name", "label" => "Name", "value" => &1}
    rows = for name <- ~w(Alice Bob), do: %{"vars" => [cell.(name)]}
    block = insert_block!(c, module, %{"table_rows" => rows})
    put_on_page!(c, block)

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, ".block-heex-preview .read")
    assert shown(view) == ["Alice, Alice", "Bob, Bob"]
    assert shown(view) == on_site(c, module)

    name = &["entry_block", "block", "table_rows", "#{&1}", "vars", "0", "value"]
    EditSessionEditors.set(view, block.uid, name.(1), "Bobby")
    view |> element("#block-#{block.uid} [data-testid=add-table-row]") |> render_click()
    settle(view)
    EditSessionEditors.set(view, block.uid, name.(2), "Carol")
    assert shown(view) == ["Alice, Alice", "Bobby, Bobby", "Carol, Carol"]

    EditSessionEditors.remove_row(view, block.uid, 0)
    assert shown(view) == ["Bobby, Bobby", "Carol, Carol"]
  end

  test "has the block's own fields", c do
    code = ~s|<i class="read">{@block.type} {@block.active} {@block.collapsed} {@block.sequence} {@block.anchor}</i>|
    module = module!(c, code)
    put_on_page!(c, insert_block!(c, module, %{"anchor" => "here", "sequence" => 0}))

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, ".block-heex-preview .read")
    assert shown(view) == ["module true false 0 here"]
    assert shown(view) == on_site(c, module)
  end

  test "has the place of a block among the others in its parent, in the page's preview too", c do
    parent = ProposalFixtures.module!(c.current_user, "Parent", "<div>{{ content }}</div>", multi: true)
    code = ~s|<i class="read">{rem(@forloop["index"], 2)} {@forloop["index0"]} {@forloop["count"]} {@text}</i>|
    vars = [%{"type" => "string", "key" => "text", "label" => "Text", "value" => "-", "important" => true}]
    child = module!(c, code, parent_id: parent.id, vars: vars)
    defaults = %{"creator_id" => c.current_user.id, "source" => to_string(Page.Blocks)}

    children =
      for n <- 0..2 do
        own = %{"uid" => "child#{n}", "type" => "module_entry", "module_id" => child.id, "sequence" => n, "vars" => vars}
        Map.merge(defaults, own)
      end

    put_on_page!(c, insert_block!(c, parent, %{"children" => children}))

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, ".block-heex-preview .read")
    assert shown(view) == ["1 0 3 -", "0 1 3 -", "1 2 3 -"]
    assert shown(view) == on_site(c, child)

    key = open_preview(view)
    {form, path} = {"#child_block_form-child1", ["child_block", "vars", "0", "value"]}
    typed = view |> render() |> form_params(form) |> put_in(path, "typed") |> Map.put("_target", path)
    view |> element(form) |> render_change(typed)
    settle(view)
    assert shown(view) == ["1 0 3 -", "0 1 3 typed", "1 2 3 -"]
    assert_receive %{topic: "live_preview:" <> ^key, event: "update_block", payload: %{rendered_html: html}}
    assert html =~ "0 1 3 typed"

    view |> element("#block-child0-dropdown button[phx-click=delete_block]") |> render_click()
    settle(view)
    assert shown(view) == ["1 0 2 typed", "0 1 2 -"]
  end
end

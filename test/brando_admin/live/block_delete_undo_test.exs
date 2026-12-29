defmodule BrandoAdmin.BlockDeleteUndoTest do
  # A deleted block goes to the bin with its structure, values and row ids;
  # the bin's Undo puts it back. A restored saved block must still match its
  # rows at the save, an UPDATE and not a delete and a new insert, for a root
  # and for a child.
  use Brando.LiveCase, async: true

  alias Brando.EditSessionEditors
  alias Brando.ProposalFixtures, as: Fixtures

  setup %{current_user: user} do
    {:ok, page: Factory.insert(:page, creator: user, title: "Undo page")}
  end

  test "a deleted root comes back from the bin with its content, and is saved as the same rows", c do
    header =
      Fixtures.module!(c.current_user, "Styled Header", "{% ref refs.h1 %}{{ note }}",
        refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header Text", level: 1}})],
        vars: [%{type: "string", key: "note", label: "Note", value: "A note"}]
      )

    block =
      Brando.Test.Blocks.insert_block(c.page, header, user: c.current_user, refs: %{"h1" => %{text: "Keep me around"}})

    [%{block: before}] = EditSessionEditors.rows(c.page)
    view = open(c)

    delete_block(view, block.uid)
    refute has_element?(view, "#entry_block_form-#{block.uid}")
    assert has_element?(view, "[data-testid=block-bin]")

    undo(view)
    assert EditSessionEditors.shown_text(view, block.uid) == "Keep me around"
    refute has_element?(view, "[data-testid=block-bin]")

    save(view)
    assert [%{block: saved}] = EditSessionEditors.rows(c.page)
    assert saved.id == before.id
    assert [%{id: ref_id, data: %{data: %{text: "Keep me around"}}}] = saved.refs
    assert ref_id == hd(before.refs).id
    assert Enum.map(saved.vars, &{&1.id, &1.value}) == Enum.map(before.vars, &{&1.id, "A note"})
  end

  test "a deleted child comes back from the bin with its vars, and is saved as the same rows", c do
    section = Fixtures.module!(c.current_user, "Team Section", "<section>{{ content }}</section>", multi: true)

    member =
      Fixtures.module!(c.current_user, "Team Member", "<div>{{ name }} {{ role }}</div>",
        parent_id: section.id,
        vars: [
          %{type: "string", key: "name", label: "Name", value: "Member"},
          %{type: "string", key: "role", label: "Role", value: "Role"}
        ]
      )

    row = insert_row!(c, section, :module, nil, [])
    child = insert_row!(c, member, :module_entry, row, [string_var("name", "Bob Undo"), string_var("role", "Restorer")])
    var_ids = Enum.map(Repo.preload(child, :vars).vars, & &1.id)
    view = open(c)

    delete_block(view, child.uid)
    refute has_element?(view, "#child-#{child.uid}")
    assert has_element?(view, "[data-testid=block-bin]")

    undo(view)
    assert child_values(view, child.uid) == ["Bob Undo", "Restorer"]
    child_uid = child.uid
    assert_push_event(view, "b:visit_block", %{uid: ^child_uid})

    save(view)
    assert [%{block: %{children: [saved]}}] = EditSessionEditors.rows(c.page)
    assert saved.id == child.id

    assert saved.vars |> Enum.sort_by(& &1.sequence) |> Enum.map(&{&1.id, &1.key, &1.value}) ==
             Enum.zip_with(var_ids, [{"name", "Bob Undo"}, {"role", "Restorer"}], fn id, {k, v} -> {id, k, v} end)
  end

  defp string_var(key, value), do: %{"type" => "string", "key" => key, "label" => key, "value" => value}

  defp insert_row!(c, module, type, parent, vars) do
    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => to_string(type),
          "module_id" => module.id,
          "multi" => module.multi || false,
          "parent_id" => parent && parent.id,
          "creator_id" => c.current_user.id,
          "source" => to_string(Brando.Pages.Page.Blocks),
          "vars" => Enum.with_index(vars, &Map.put(&1, "sequence", &2))
        },
        c.current_user
      )
      |> Repo.insert!()

    unless parent, do: Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: c.page.id, block_id: block.id, sequence: 0})
    block
  end

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp delete_block(view, uid) do
    view |> element("#block-#{uid}-dropdown button[phx-click=delete_block]") |> render_click()
    settle(view)
  end

  # The bin's Undo. A child's restore re-seeds its root, through updates the
  # click sends.
  defp undo(view) do
    view |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
    settle(view)
  end

  # A saved var posts its value, not its key
  defp child_values(view, uid) do
    vars = view |> render() |> form_params("#child_block_form-#{uid}") |> get_in(["child_block", "vars"])
    for n <- 0..(map_size(vars) - 1), do: vars["#{n}"]["value"]
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end
end

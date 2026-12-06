defmodule BrandoAdmin.BlockOutlineMoveTest do
  # A saved block dragged in the Outline from one container into another is
  # saved as a new row under its new container. It used to arrive there with
  # only its unsaved changes, without its module, vars and refs; dropped at
  # the index it left it did not move (`293eed241`); and moved into an
  # earlier container, its insert came before its old row's delete, under
  # the same uid (`9774887f3`). Where the drop lands is the browser's
  # (block-outline-move.spec.js).
  use Brando.LiveCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.ProposalFixtures, as: Fixtures

  setup %{current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Outline page")

    asset =
      Fixtures.module!(user, "Single Asset", "<p>{{ label }}</p>",
        vars: [%{type: "string", key: "label", label: "String label", value: "Default label"}]
      )

    heading =
      Fixtures.module!(user, "Heading", "{% ref refs.h %}",
        refs: [Fixtures.ref("h", %{type: "header", data: %{text: "Heading", level: 2}})]
      )

    containers = for n <- 0..1, do: insert_row!(user, page, %{type: :container, sequence: n})

    {:ok, page: page, asset: asset, heading: heading, containers: containers}
  end

  # The Single Asset starts in container `from`, the Heading in the other;
  # the Single Asset moves there, to `index`
  defp move(c, from, index) do
    to = 1 - from
    source = Enum.at(c.containers, from)
    target = Enum.at(c.containers, to)

    moved =
      insert_row!(c.current_user, c.page, %{
        module: c.asset,
        parent: source,
        vars: [%{"type" => "string", "key" => "label", "label" => "String label", "value" => "Kept across the move"}]
      })

    heading = insert_row!(c.current_user, c.page, %{module: c.heading, parent: target})

    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")

    view
    |> with_target(cid_of(view, "#block-field-blocks"))
    |> render_hook("outline_reposition", %{
      "uid" => moved.uid,
      "old" => 0,
      "new" => index,
      "from" => %{"parentUid" => source.uid},
      "to" => %{"parentUid" => target.uid}
    })

    expected = List.insert_at([heading.uid], index, moved.uid)
    assert shown(view, target.uid) == expected
    assert shown(view, source.uid) == []

    save(view)

    assert saved_children(target.uid) == expected
    assert saved_children(source.uid) == []
    assert [%{module_id: module_id, vars: [%{value: "Kept across the move"}]}] = saved(moved.uid)
    assert module_id == c.asset.id
  end

  test "a saved block moved below another container's block keeps its vars after saving", c do
    move(c, 0, 1)
  end

  test "a saved block moved to the same place in another container moves", c do
    move(c, 0, 0)
  end

  test "a saved block moved into an earlier container saves", c do
    move(c, 1, 1)
  end

  # The children a container shows, in order
  defp shown(view, parent_uid) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute(~s([id^=child-][data-parent_uid="#{parent_uid}"]), "data-uid")
  end

  defp saved_children(parent_uid) do
    Repo.all(
      from(b in Block,
        join: p in Block,
        on: p.id == b.parent_id,
        where: p.uid == ^parent_uid,
        order_by: [asc: b.sequence, asc: b.id],
        select: b.uid
      )
    )
  end

  defp saved(uid), do: Repo.all(from(b in Block, where: b.uid == ^uid, preload: :vars))

  defp insert_row!(user, page, attrs) do
    module = attrs[:module]
    parent = attrs[:parent]

    block =
      %Block{}
      |> Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => if(module, do: "module", else: to_string(attrs.type)),
          "module_id" => module && module.id,
          "parent_id" => parent && parent.id,
          "sequence" => 0,
          "creator_id" => user.id,
          "source" => to_string(Brando.Pages.Page.Blocks),
          "vars" => attrs |> Map.get(:vars, []) |> Enum.with_index(&Map.put(&1, "sequence", &2))
        },
        user
      )
      |> Repo.insert!()

    unless parent do
      Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: page.id, block_id: block.id, sequence: attrs.sequence})
    end

    block
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view, 3_000)
  end
end

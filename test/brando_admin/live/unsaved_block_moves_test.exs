defmodule BrandoAdmin.UnsavedBlockMovesTest do
  # Moves and new blocks a save did not store: what is left of them in the
  # session, by a revision's working copy or by a context that drops, sorts or
  # keeps them. The rows `left` (x, y) and `right` (z) take each other's blocks,
  # and a block dragged between them is a new row there, with all it holds.
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0]
  import Brando.TwoArticleEditors

  alias Brando.Content.Block
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  setup [:two_editors, :two_rows]

  @x {"x", "<p>x</p>"}
  @y {"y", "<p>y</p>"}
  @z {"z", "<p>z</p>"}

  defp await_rows(views, left, right) do
    for view <- views, do: await(fn -> {shown_row(view, "left"), shown_row(view, "right")} == {left, right} end)
  end

  defp who(article, uid, part), do: for(%{author_id: id} <- Ops.marks(state(article), uid)[part] || [], do: id)

  # A block of its own that `uid`'s row gets from its "add" button
  defp add_item(view, row, c) do
    known = Enum.map(shown_row(view, row), &elem(&1, 0))

    picked = [module_id: c.item.id, type: :module_entry, sequence: length(known)]
    blocks(view, [event: "insert_block", parent_uid: row] ++ picked)

    await(fn -> length(shown_row(view, row)) > length(known) end)
    [uid] = Enum.map(shown_row(view, row), &elem(&1, 0)) -- known
    uid
  end

  defp add_row(view, c) do
    order = state(c.article).order
    blocks(view, event: "insert_block", sequence: length(order), module_id: c.row.id)
    await(fn -> length(state(c.article).order) > length(order) end)
    List.last(state(c.article).order)
  end

  describe "beside a revision that is saved from its working copy" do
    setup c do
      number = revision!(c.article, c.ann)
      type(c.a, "one", "<p>Moved on</p>")
      save(c.a)
      %{number: number}
    end

    # Ann opens the revision, saves it, and has stored what it holds
    defp save_revision(c, meanwhile) do
      c = %{c | a: open_revision(c.a, c.number)}
      meanwhile.()
      save(c.a)
      assert hd(stored(c.article)) == {"one", nil, "<p>one</p>"}
      c
    end

    test "a block dragged to another row since goes there with all it holds", c do
      c = save_revision(c, fn -> drag(c.b, "x", {"left", 0}, {"right", 0}) end)
      assert stored_rows(c.article) == [{"left", [@x, @y]}, {"right", [@z]}]
      assert who(c.article, "x", :place) == [c.bob.id]
      await_rows([c.a, c.b], [@y], [@x, @z])

      save(c.b)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@x, @z]}]
      assert %{module_id: module_id, type: :module_entry} = Repo.get_by!(Block, uid: "x")
      assert module_id == c.item.id
      assert state(c.article).authors == %{}
    end

    # Each row takes its form in an update of its own, and the one that gets the block is
    # the first of them here. LiveViewTest raises when it is drawn in both.
    test "also one dragged to a row before its own", c do
      c = save_revision(c, fn -> drag(c.b, "z", {"right", 0}, {"left", 0}) end)
      await_rows([c.a, c.b], [@z, @x, @y], [])
      save(c.b)
      assert stored_rows(c.article) == [{"left", [@z, @x, @y]}, {"right", []}]
    end

    test "what was typed in it before and after the drag goes along", c do
      type_item(c.b, "x", "<p>Before</p>")

      c =
        save_revision(c, fn ->
          drag(c.b, "x", {"left", 0}, {"right", 1})
          type_item(c.b, "x", "<p>After</p>")
          type_item(c.b, "y", "<p>y by Bob</p>")
        end)

      await_rows([c.a, c.b], [{"y", "<p>y by Bob</p>"}], [@z, {"x", "<p>After</p>"}])
      save(c.a)
      assert stored_rows(c.article) == [{"left", [{"y", "<p>y by Bob</p>"}]}, {"right", [@z, {"x", "<p>After</p>"}]}]
    end

    test "a block dragged out of a row before that row was removed is still there", c do
      c =
        save_revision(c, fn ->
          drag(c.b, "x", {"left", 0}, {"right", 0})
          blocks(c.b, event: "delete_block", uid: "left")
          await(fn -> "left" in state(c.article).deleted end)
        end)

      assert %{deleted: deleted, child_order: %{"right" => ["x", "z"]}} = state(c.article)
      assert Enum.sort(deleted) == ["left", "y"]
      save(c.b)
      assert stored_rows(c.article) == [{"right", [@x, @z]}]
    end

    # The revision replaces the first move, by its operation. The second is Bob's
    # own, though it was he who moved it before too
    test "a second move made since is not taken for the first", c do
      drag(c.b, "x", {"left", 0}, {"right", 0})
      c = save_revision(c, fn -> drag(c.b, "x", {"right", 0}, {"left", 1}) end)
      await_rows([c.a, c.b], [@y, @x], [@z])
      save(c.b)
      assert stored_rows(c.article) == [{"left", [@y, @x]}, {"right", [@z]}]
    end

    test "a copy that is restored has a block where it is stored, though a colleague has moved it", c do
      c = %{c | a: open_revision(c.a, c.number)}
      type(c.a, "two", "<p>In the copy</p>")
      copy = Enum.find(drafts(c.ann), & &1.payload["working_copy"])
      kill_live(c.a)
      drag(c.b, "x", {"left", 0}, {"right", 0})

      a = open(c.conn, c.article)
      await_rows([a], [@y], [@x, @z])
      a |> with_target(cid_of(a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => copy.id})
      a = led_on(a)
      assert shown_text(a, "two") == "<p>In the copy</p>"
      await_rows([a], [@x, @y], [@z])
      await_rows([c.b], [@y], [@x, @z])
    end

    test "a second move is its own editor's", c do
      drag(c.a, "x", {"left", 0}, {"right", 0})
      await_rows([c.b], [@y], [@x, @z])
      drag(c.b, "x", {"right", 0}, {"left", 1})
      await(fn -> who(c.article, "x", :place) == [c.bob.id] end)
    end

    test "a block added since to a row the revision replaced is put back with the row", c do
      row = add_row(c.b, c)

      c =
        save_revision(c, fn ->
          uid = add_item(c.b, row, c)
          type_item(c.b, uid, "<p>New by Bob</p>")
        end)

      refute Ops.known?(state(c.article), row)
      back = put_back(c)
      for view <- [c.a, c.b], do: await(fn -> match?([{_, "<p>New by Bob</p>"}], shown_row(view, back)) end)
      save(c.b)
      assert {^back, [{_, "<p>New by Bob</p>"}]} = List.last(stored_rows(c.article))
    end

    # Who wrote in it puts it back, with what they wrote
    defp put_back(c) do
      before = state(c.article).order
      button = "[data-testid=taken-out] button[phx-click=put_back]"
      await(fn -> has_element?(c.b, button) end)
      c.b |> element(button) |> render_click()
      await(fn -> length(state(c.article).order) == length(before) + 1 end)
      hd(state(c.article).order -- before)
    end

    test "a block the revision does not have is put back with the work in it", c do
      blocks(c.a, event: "insert_block", sequence: 0, module_id: c.text_module.id)
      await(fn -> length(state(c.article).order) == 6 end)
      save(c.a)
      [uid | _] = state(c.article).order

      c = %{c | a: open_revision(c.a, c.number)}
      describe(c.b, uid, "By Bob, after")
      save(c.a)
      refute uid in Enum.map(stored(c.article), &elem(&1, 0))

      back = put_back(c)
      for view <- [c.a, c.b], do: await(fn -> description(view, back) == "By Bob, after" end)
      assert unsaved(c.article, back) == [c.bob.id]
    end

    test "a block removed and put back since is as it was", c do
      describe(c.b, "two", "By Bob, before")

      c =
        save_revision(c, fn ->
          describe(c.b, "three", "By Bob, after")
          blocks(c.b, event: "delete_block", uid: "three")
          await(fn -> "three" in state(c.article).deleted end)
          c.b |> with_target(cid_of(c.b, "#article_form-blocks-blocks-wrapper")) |> render_hook("restore_block", %{})
          await(fn -> state(c.article).deleted == [] end)
        end)

      assert state(c.article).order == ~w(one two three left right)
      assert {unsaved(c.article, "two"), unsaved(c.article, "three")} == {[], [c.bob.id]}
      await(fn -> description(c.b, "three") == "By Bob, after" end)
    end
  end

  # As a revision that is activated does, or a definition that has the ref anew. The form that
  # shows the block in its new place has no IDs for its rows.
  test "a ref that is written anew elsewhere while its block is dragged leaves what was typed in it on offer", c do
    drag(c.b, "x", {"left", 0}, {"right", 0})
    type_item(c.b, "x", "<p>By Bob</p>")
    await_rows([c.a, c.b], [@y], [{"x", "<p>By Bob</p>"}, @z])

    %{refs: [ref]} = Block |> Repo.get_by!(uid: "x") |> Repo.preload(:refs)
    Repo.delete!(ref)
    Repo.insert!(struct!(Brando.Content.Ref, ref |> Map.take(~w(name data block_id sequence)a) |> Map.put(:uid, "anew")))
    Brando.EditSession.sync_saved(c.article)

    await_rows([c.a, c.b], [@y], [@x, @z])
    save(c.a)
    assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@x, @z]}]
    flush_all()
    edits = for draft <- drafts(c.bob), edit <- draft.edits, do: edit.value
    assert inspect(edits, limit: :infinity, printable_limit: :infinity) =~ "By Bob"
  end

  describe "in a save whose context" do
    # What the context does to the blocks under a row
    defp with_children(entry_blocks, row, fun),
      do: in_block(entry_blocks, row, &update_in(&1.changes[:children], fun))

    defp ignore_rows(entry_blocks),
      do: Enum.reduce(~w(left right), entry_blocks, &in_block(&2, &1, fn b -> Changeset.delete_change(b, :children) end))

    test "keeps a drag, nothing is left", c do
      drag(c.b, "x", {"left", 0}, {"right", 1})
      await_rows([c.a], [@y], [@z, @x])
      save(c.a)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@z, @x]}]
      assert state(c.article).authors == %{}
    end

    test "drops a drag, the block is still to be saved where it was put, whole", c do
      type_item(c.a, "x", "<p>x by Ann</p>")
      await(fn -> shown_row(c.b, "left") == [{"x", "<p>x by Ann</p>"}, @y] end)
      drag(c.b, "x", {"left", 0}, {"right", 1})
      await_rows([c.a], [@y], [@z, {"x", "<p>x by Ann</p>"}])
      in_context(c.a, &ignore_rows/1)
      save(c.a)

      assert stored_rows(c.article) == [{"left", [@x, @y]}, {"right", [@z]}]
      assert unsaved(c.article, "x") == Enum.sort([c.ann.id, c.bob.id])
      assert who(c.article, "x", :place) == [c.bob.id]
      await_rows([c.a, c.b], [@y], [@z, {"x", "<p>x by Ann</p>"}])

      save(c.b)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@z, {"x", "<p>x by Ann</p>"}]}]
      assert state(c.article).authors == %{}
    end

    test "drops a drag and the row it left was removed, the block is not removed with it", c do
      drag(c.a, "x", {"left", 0}, {"right", 0})
      blocks(c.a, event: "delete_block", uid: "left")
      await(fn -> "left" in state(c.article).deleted end)
      in_update(c.a, &%{&1 | changes: Map.delete(&1.changes, :entry_blocks)})
      save(c.a)
      assert stored_rows(c.article) == [{"left", [@x, @y]}, {"right", [@z]}]

      save(c.a)
      assert stored_rows(c.article) == [{"right", [@x, @z]}]
    end

    test "sorts the blocks itself, their places are settled", c do
      drag(c.b, "x", {"left", 0}, {"right", 1})
      await_rows([c.a], [@y], [@z, @x])

      in_context(c.a, fn blocks ->
        with_children(blocks, "right", fn children ->
          for {child, n} <- children |> Enum.sort_by(&Changeset.get_field(&1, :uid)) |> Enum.with_index(),
              do: Changeset.force_change(child, :sequence, n)
        end)
      end)

      save(c.a)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@x, @z]}]
      assert state(c.article).authors == %{}
      await_rows([c.a, c.b], [@y], [@x, @z])
    end

    test "leaves out a new block in a new row, the block is still to be saved there", c do
      row = add_row(c.a, c)
      uid = add_item(c.a, row, c)
      type_item(c.a, uid, "<p>New by Ann</p>")
      await(fn -> shown_row(c.b, row) == [{uid, "<p>New by Ann</p>"}] end)
      in_context(c.a, &with_children(&1, row, fn _children -> [] end))
      save(c.a)
      assert List.last(stored_rows(c.article)) == {row, []}
      assert unsaved(c.article, uid) == [c.ann.id]
      for view <- [c.a, c.b], do: assert(shown_row(view, row) == [{uid, "<p>New by Ann</p>"}])

      save(c.b)
      assert List.last(stored_rows(c.article)) == {row, [{uid, "<p>New by Ann</p>"}]}
    end

    test "leaves out a new row that a saved block was dragged into, both are still to be saved", c do
      row = add_row(c.b, c)
      await(fn -> has_element?(c.b, ~s(.block-children[data-parent-uid="#{row}"])) end)
      drag(c.b, "x", {"left", 0}, {row, 0})
      await(fn -> shown_row(c.a, row) == [@x] end)

      in_context(c.a, fn blocks ->
        blocks |> Enum.reject(&(Changeset.get_field(&1, :block).uid == row)) |> ignore_rows()
      end)

      save(c.a)
      assert stored_rows(c.article) == [{"left", [@x, @y]}, {"right", [@z]}]
      for view <- [c.a, c.b], do: await(fn -> {shown_row(view, "left"), shown_row(view, row)} == {[@y], [@x]} end)

      save(c.b)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@z]}, {row, [@x]}]
      assert state(c.article).authors == %{}
    end

    # The write took it out of the row it was in, and left out the one it went to
    test "leaves out a new row alone, the saved block that was dragged into it is kept with it", c do
      row = add_row(c.b, c)
      await(fn -> has_element?(c.b, ~s(.block-children[data-parent-uid="#{row}"])) end)
      drag(c.b, "x", {"left", 0}, {row, 0})
      await(fn -> shown_row(c.a, row) == [@x] end)

      in_context(c.a, fn blocks -> Enum.reject(blocks, &(Changeset.get_field(&1, :block).uid == row)) end)
      save(c.a)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@z]}]
      for view <- [c.a, c.b], do: await(fn -> {shown_row(view, "left"), shown_row(view, row)} == {[@y], [@x]} end)

      save(c.a)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@z]}, {row, [@x]}]
      assert Repo.get_by!(Block, uid: "x").module_id == c.item.id
      assert state(c.article).authors == %{}
    end

    # Ann's order was stored. What came after it is no answer to it
    test "keeps an order, one that a callback sets afterwards does not settle it", c do
      target = with_target(c.a, cid_of(c.a, "#article_form-blocks-blocks-wrapper"))
      render_hook(target, "reposition", %{"uid" => "three", "old" => 2, "new" => 0})
      await(fn -> hd(state(c.article).order) == "three" end)

      after_save(c.a, fn article, _user ->
        for {uid, n} <- Enum.with_index(~w(two one three left right)) do
          block = Repo.get_by!(Block, uid: uid)

          Repo.get_by!(Article.Blocks, entry_id: article.id, block_id: block.id)
          |> Changeset.change(sequence: n)
          |> Repo.update!()
        end
      end)

      save(c.a)
      assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(two one three left right)
      assert who(c.article, "three", :place) == [c.ann.id]
      assert state(c.article).order == ~w(three two one left right)
    end

    test "keeps a drag, one that a callback makes afterwards does not settle it", c do
      row = add_row(c.a, c)
      drag(c.a, "x", {"left", 0}, {"right", 1})

      after_save(c.a, fn _article, _user ->
        elsewhere = Repo.get_by!(Block, uid: row)
        Block |> Repo.get_by!(uid: "x") |> Changeset.change(parent_id: elsewhere.id) |> Repo.update!()
      end)

      save(c.a)
      assert List.last(stored_rows(c.article)) == {row, [@x]}
      assert who(c.article, "x", :place) == [c.ann.id]
      await_rows([c.a, c.b], [@y], [@z, @x])
      save(c.b)
      assert stored_rows(c.article) == [{"left", [@y]}, {"right", [@z, @x]}, {row, []}]
    end
  end
end

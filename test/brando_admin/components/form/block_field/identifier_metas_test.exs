defmodule BrandoAdmin.Components.Form.BlockField.IdentifierMetasTest do
  # A selection datasource's meta values (`identifier_metas`: entry, then
  # field, then value) are one JSON field of the block. Two editors who change
  # them at nearly the same moment each keep the values they changed: the
  # diff holds what changed by leaf, and an entry or field that left the
  # selection as a removal of its own.
  # Grouped, one at a time: ProposalFixtures.context/0 inserts the pages "identity" and
  # "naming", whose URIs concurrent transactions would wait on
  use ExUnit.Case, async: true, group: :shared_locks
  use Brando.ConnCase

  alias Brando.Drafts.Params
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  doctest Brando.Content.IdentifierMetas

  @one "Brando.Pages.Page_1"
  @two "Brando.Pages.Page_2"

  @metas %{
    @one => %{"day" => "2026-12-01", "starts_at" => "09:00"},
    @two => %{"day" => "2026-12-02", "starts_at" => "10:00"}
  }

  setup do
    c = Brando.ProposalFixtures.context()
    Brando.ProposalFixtures.multi_context(c)
  end

  defp rows(page) do
    import Ecto.Query

    Brando.Pages.Page.Blocks
    |> where([eb], eb.entry_id == ^page.id)
    |> order_by([eb], asc: eb.sequence, asc: eb.id)
    |> Brando.Repo.all()
    |> Brando.Repo.preload(
      block: [:vars, :refs, :table_rows, :block_identifiers, children: &Brando.Content.Blocks.preload_child_trees/1]
    )
  end

  defp apply!(state, op) do
    {:ok, state} = Ops.apply_op(state, op)
    state
  end

  defp put_metas(page, metas) do
    [intro | _] = rows(page)
    intro.block |> Changeset.change(identifier_metas: metas) |> Brando.Repo.update!()
    rows(page)
  end

  # The root's changeset with its block's metas as the browser posts them
  defp posted(entry_block, metas, user) do
    params = entry_block |> Changeset.change() |> Params.snapshot() |> put_in(["block", "identifier_metas"], metas)
    Brando.Pages.Page.Blocks.changeset(entry_block, params, user.id)
  end

  # What one event in the root's form sends: the form before it, the block's
  # metas as the browser posts them after it
  defp keystroke(entry_block, metas, user) do
    {:ok, op} = Ops.field_op(Changeset.change(entry_block), posted(entry_block, metas, user), entry_block.block.uid)
    op
  end

  defp save(page, entry_blocks, ops, user) do
    by_uid = Map.new(entry_blocks, &{&1.block.uid, &1})

    updated =
      Enum.map(ops.order, fn uid ->
        {:ok, params} = Ops.materialize_root(ops, uid)
        Brando.Pages.Page.Blocks.changeset(by_uid[uid], params, user.id, true)
      end)
      |> Brando.Content.Blocks.reject_deleted(true)
      |> Brando.Content.Blocks.strip_render_artifacts()
      |> Enum.map(&Brando.Utils.set_action/1)

    page
    |> Brando.Repo.preload(:entry_blocks)
    |> Changeset.change()
    |> Changeset.put_assoc(:entry_blocks, updated)
    |> Brando.Repo.update!()
  end

  defp saved_metas(page) do
    [intro | _] = rows(page)
    intro.block.identifier_metas
  end

  # 1. Nothing stored yet: each editor's form posts every field of the
  # entry, blank but for the one they filled. Both values are kept.
  test "first edits of two fields of a block without metas both survive", c do
    [intro | _] = rows = rows(c.work)
    assert intro.block.identifier_metas == nil

    day = keystroke(intro, %{@one => %{"day" => "2026-12-05", "starts_at" => ""}}, c.user)
    starts = keystroke(intro, %{@one => %{"day" => "", "starts_at" => "12:00"}}, c.user)

    base = Ops.from_entry_blocks(rows)

    for ops <- [[day, starts], [starts, day]] do
      save(c.work, rows, Enum.reduce(ops, base, &apply!(&2, &1)), c.user)
      assert saved_metas(c.work) == %{@one => %{"day" => "2026-12-05", "starts_at" => "12:00"}}
      put_metas(c.work, nil)
    end
  end

  # 2. B changed entry 2 and saved. A's next event was sent from the form
  # A had before B's change replaced it, so it still holds entry 2's old
  # value: that is no change of A's.
  test "an echo of another editor's saved value within the stale window keeps theirs", c do
    [shown_row | _] = put_metas(c.work, @metas)
    [saved_row | _] = rows = put_metas(c.work, put_in(@metas, [@two, "day"], "by B"))

    shown = Changeset.change(shown_row)
    replacing = Changeset.change(saved_row)
    mine = posted(saved_row, put_in(@metas, [@one, "day"], "by A"), c.user)

    {:ok, op} = Ops.field_op(replacing, mine, saved_row.block.uid, {shown, replacing})

    save(c.work, rows, apply!(Ops.from_entry_blocks(rows), op), c.user)

    assert saved_metas(c.work) == %{
             @one => %{"day" => "by A", "starts_at" => "09:00"},
             @two => %{"day" => "by B", "starts_at" => "10:00"}
           }
  end

  # 3. B changed `day`, the session restarted, A rejoined first and changed
  # `starts_at`; B rejoins with what it held. Each keeps its own field.
  test "a rejoin keeps the field another editor changed meanwhile", c do
    [intro | _] = rows = put_metas(c.work, @metas)
    base = Ops.from_entry_blocks(rows)

    by_b = keystroke(intro, put_in(@metas, [@one, "day"], "by B"), c.user)
    by_a = keystroke(intro, put_in(@metas, [@one, "starts_at"], "by A"), c.user)

    held = apply!(base, by_b)
    session = apply!(base, by_a)
    {state, []} = Ops.carry(held, base, session, lists: :merge, rows: base)

    save(c.work, rows, state, c.user)
    assert saved_metas(c.work)[@one] == %{"day" => "by B", "starts_at" => "by A"}
  end

  # 4. A takes entry 1 out of the selection, from a form that does not yet
  # show B's change to entry 2.
  test "an entry leaving the selection keeps another editor's change to an entry that remains", c do
    [intro | _] = rows = put_metas(c.work, @metas)

    by_b = keystroke(intro, put_in(@metas, [@two, "day"], "by B"), c.user)
    left = keystroke(intro, Map.delete(@metas, @one), c.user)

    base = Ops.from_entry_blocks(rows)

    for ops <- [[by_b, left], [left, by_b]] do
      save(c.work, rows, Enum.reduce(ops, base, &apply!(&2, &1)), c.user)
      assert saved_metas(c.work) == %{@two => %{"day" => "by B", "starts_at" => "10:00"}}
      put_metas(c.work, @metas)
    end
  end

  # A removal and another editor's value for the entry it removed: the
  # later one wins, and neither order fails to save or to show.
  test "a value set for an entry another editor removed: the order of the two decides", c do
    [intro | _] = rows = put_metas(c.work, @metas)

    left = keystroke(intro, Map.delete(@metas, @one), c.user)
    by_b = keystroke(intro, put_in(@metas, [@one, "day"], "by B"), c.user)

    base = Ops.from_entry_blocks(rows)

    removed_last = base |> apply!(by_b) |> apply!(left)
    {:ok, params} = Ops.materialize_root(removed_last, intro.block.uid)
    assert Changeset.apply_changes(Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id, true)).block

    save(c.work, rows, removed_last, c.user)
    assert saved_metas(c.work) == Map.take(@metas, [@two])

    [intro | _] = rows = put_metas(c.work, @metas)
    set_last = rows |> Ops.from_entry_blocks() |> apply!(left) |> apply!(by_b)
    {:ok, params} = Ops.materialize_root(set_last, intro.block.uid)
    assert Changeset.apply_changes(Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id, true)).block

    save(c.work, rows, set_last, c.user)
    assert saved_metas(c.work)[@one]["day"] == "by B"
    assert saved_metas(c.work)[@two] == @metas[@two]
  end

  test "a field that leaves an entry is removed, and the entry's others stay", c do
    [intro | _] = rows = put_metas(c.work, @metas)

    dropped = keystroke(intro, Map.put(@metas, @one, %{"day" => "2026-12-01"}), c.user)
    by_b = keystroke(intro, put_in(@metas, [@one, "day"], "by B"), c.user)

    state = rows |> Ops.from_entry_blocks() |> apply!(by_b) |> apply!(dropped)
    save(c.work, rows, state, c.user)

    assert saved_metas(c.work) == %{@one => %{"day" => "by B"}, @two => @metas[@two]}
  end

  # The block's own render artifacts are not fields; a meta field of the
  # same name is one like any other.
  test "a meta field named rendered_at is a field", c do
    metas = %{@one => %{"rendered_at" => "old", "rendered_html" => "old"}}
    [intro | _] = rows = put_metas(c.work, metas)

    op = keystroke(intro, %{@one => %{"rendered_at" => "new", "rendered_html" => "new"}}, c.user)
    assert {:set_fields, _, [_, _], nil} = op

    save(c.work, rows, apply!(Ops.from_entry_blocks(rows), op), c.user)
    assert saved_metas(c.work) == %{@one => %{"rendered_at" => "new", "rendered_html" => "new"}}
  end

  # B filled a value for an entry B added to the selection; A's next event
  # comes from the form A had before, which has no inputs for that entry.
  test "an entry another editor added within the stale window is no removal", c do
    [shown_row | _] = put_metas(c.work, Map.take(@metas, [@one]))
    [saved_row | _] = rows = put_metas(c.work, @metas)

    shown = Changeset.change(shown_row)
    replacing = Changeset.change(saved_row)
    mine = posted(saved_row, %{@one => %{"day" => "by A", "starts_at" => "09:00"}}, c.user)

    {:ok, op} = Ops.field_op(replacing, mine, saved_row.block.uid, {shown, replacing})
    assert {:set_field, _, _, "by A", nil} = op

    save(c.work, rows, apply!(Ops.from_entry_blocks(rows), op), c.user)
    assert saved_metas(c.work) == put_in(@metas, [@one, "day"], "by A")
  end

  # A recovery copy, a revision's working copy, or a form that cannot be
  # compared sends the block whole: its metas replace the stored ones, and
  # a value changed after it is set in them.
  test "a whole update replaces the stored metas, and a later edit is set in them", c do
    [intro | _] = rows = put_metas(c.work, @metas)

    copy = Map.take(@metas, [@two])
    params = intro |> posted(copy, c.user) |> Params.snapshot()
    by_b = keystroke(intro, put_in(@metas, [@two, "day"], "by B"), c.user)

    state = rows |> Ops.from_entry_blocks() |> apply!({:update, intro.block.uid, params}) |> apply!(by_b)
    save(c.work, rows, state, c.user)

    assert saved_metas(c.work) == %{@two => %{"day" => "by B", "starts_at" => "10:00"}}
  end
end

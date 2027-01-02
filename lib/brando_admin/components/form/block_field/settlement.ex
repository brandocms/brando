defmodule BrandoAdmin.Components.Form.BlockField.Settlement do
  @moduledoc """
  What a save leaves unsaved in a block field.

  A save collects the field's state (`Ops`), writes it, and reads the rows
  again once its callbacks have run. A change it collected is settled when the
  write asked for it, the context returned it and the rows still have it:

    * not asked for: a guard put it back for the account that saved, such as
      markup only a superuser may change (`Brando.Content.RefGuard`);
    * not returned: the context gave back what was there before. Another value,
      or a block it took out, is the context's own and settles it;
    * gone again: a callback, or another write, has replaced it since.

  Everything else is still somebody's unsaved work. `after_save/3` gives the
  ops that make it again on what there is now, each with the operations it is of
  (`Authors`). `Brando.EditSession.rebase/5` applies the ones that are still
  pending by then, under what was typed while the save ran.

  `unsaved/5` is the same for any other write, which settles nothing by itself. A
  revision's working copy replaced the operations there were when it was opened, and
  its save settles those.

  What there is now is the `Ground`: the rows that are stored, with what a
  translation's pending version changes in them. That is made from the version each
  time, so an operation by nobody isn't left as long as the entry has versions. What
  somebody has done in a block that the version brought stays, as long as the version
  has the block.

  The callers read the ground. A saved block that has to be made whole again is
  cast, which reads its module.
  """

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentity
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ground
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias Ecto.Changeset

  require Logger

  # In the process: whether a copy that is being made has all of the work
  @complete {__MODULE__, :complete}

  @type left :: [{Ops.op() | {:rows_out, Ops.uid(), [[Authors.step()]]}, Ops.authors()}]
  @type save :: %{
          required(:before) => [struct()] | term(),
          required(:changesets) => [Changeset.t()],
          required(:returned) => [struct()] | term(),
          optional(:unguarded) => [Changeset.t()] | nil
        }

  @doc """
  What `save` left of the changes in `collected`, the state it wrote, given
  what there is now (`ground`).

    * `:before` — the entry blocks the save was made on;
    * `:changesets` — the ones that went to the context;
    * `:returned` — the ones it returned. A context can return the entry
      without them, which says nothing of what it did. What the write asked for
      stands in for them then: another value that is stored leaves the change
      pending;
    * `:unguarded` — the changesets as they are for an account no guard holds
      back, when the one that saved is not one.
  """
  @spec after_save(Ops.t(), save(), Ground.t()) :: left()
  def after_save(%Ops{authors: authors}, _save, _ground) when authors == %{}, do: []

  def after_save(%Ops{} = collected, save, %Ground{rows: rows, base: now} = ground) do
    saved = if loaded?(save.before), do: save.before, else: []
    written = Enum.reject(save.changesets, &(&1.action in [:replace, :delete]))
    returned = if whole?(save.returned), do: in_sequence(save.returned)
    uids = MapSet.new(Map.keys(collected.authors))
    asked = blocks(written, uids)

    trees = %{
      before: blocks(saved, uids),
      asked: asked,
      meant: save[:unguarded] && blocks(save.unguarded, uids),
      returned: if(returned, do: blocks(returned, uids), else: asked),
      stored: blocks(rows, uids)
    }

    before = Ops.from_entry_blocks(saved)
    places = {before, collected, if(returned, do: Ops.from_entry_blocks(returned), else: collected), now}

    settled? = fn
      uid, :inserted -> Ops.known?(now, uid)
      uid, :removed -> not Ops.known?(now, uid)
      uid, :place -> place_stored?(places, uid)
      uid, address -> stored?(trees, uid, address)
    end

    left(collected, {before, saved}, ground, trees, &(nobodys?(&3) or settled?.(&1, &2)))
  end

  @doc """
  What is left of `state`, built on `base`, when the entry has been written by somebody
  else, or gets another pending version: everything that has an author, but for the
  operations that are `settled`, by id. Of an entry that has no versions, what has no
  author is left too: a translation that was made independent has that from its source.
  A field that is back at what was `saved` (`Recovery.saved_parts/2`) is nobody's change.
  """
  @spec unsaved(Ops.t(), Enumerable.t(), Ops.t(), Ground.t(), Recovery.saved()) :: left()
  def unsaved(state, settled, base, ground, saved \\ %{})
  def unsaved(%Ops{authors: authors}, _settled, _base, _ground, _saved) when authors == %{}, do: []

  def unsaved(%Ops{} = state, settled, %Ops{} = base, %Ground{} = ground, saved) do
    settled = MapSet.new(settled)
    versions? = ground.version != :unset

    left(state, {base, []}, ground, %{}, fn uid, part, [operation | _] = operations ->
      operation.id in settled or (versions? and nobodys?(operations)) or Recovery.as_saved?(state, uid, part, saved[uid])
    end)
  end

  # No editor's: a pending version's
  defp nobodys?(operations), do: Enum.all?(operations, &is_nil(&1.author_id))

  defp loaded?(entry_blocks), do: is_list(entry_blocks) and Enum.all?(entry_blocks, &Ecto.assoc_loaded?(&1.block))

  # With everything a block holds
  defp whole?(entry_blocks), do: loaded?(entry_blocks) and Enum.all?(entry_blocks, &whole_block?(&1.block))

  defp whole_block?(%{children: children} = block) do
    Enum.all?([block.refs, block.vars, block.table_rows, children], &is_list/1) and Enum.all?(children, &whole_block?/1)
  end

  # A context gives the blocks back in the order they were written in, whatever
  # places it gave them
  defp in_sequence(entry_blocks) do
    for entry_block <- by_sequence(entry_blocks), do: %{entry_block | block: children_in_sequence(entry_block.block)}
  end

  defp children_in_sequence(block),
    do: %{block | children: block.children |> by_sequence() |> Enum.map(&children_in_sequence/1)}

  defp by_sequence(rows), do: Enum.sort_by(rows, &Map.get(&1, :sequence))

  # Each op is made on what the ones before it leave: new blocks and moved ones
  # come first, so that one moved out of a removed block does not go with it.
  # `saved` are the rows `before` was made of, where they are at hand.
  defp left(state, {before, saved}, %Ground{ops: stored, rows: rows} = ground, trees, settled?) do
    trees = Map.put(trees, :there, blocks(Ground.blocks(ground), MapSet.new(Map.keys(state.authors))))

    pending? = fn uid, part ->
      operations = Ops.marks(state, uid)[part]
      operations != nil and not settled?.(uid, part, operations)
    end

    tree = Enum.flat_map(state.order, &[&1 | Ops.descendants(state, &1)])
    gone = for uid <- state.deleted, Ops.known?(stored, uid), pending?.(uid, :removed), do: uid
    new = for uid <- tree, not Ops.known?(stored, uid), pending?.(uid, :inserted), do: uid
    {inserted, along} = insertions(state, stored, new, saved)
    here = Enum.reject(tree, &(&1 in along))
    fields = for uid <- here, is_map_key(state.authors, uid), do: {uid, pending_fields(state, uid, trees, settled?)}

    # A block the rows have in a removed one, where it was not when that was
    # removed, stays: that is the removal's doing
    placed =
      Enum.flat_map(here, fn uid ->
        cond do
          pending?.(uid, :place) -> [{uid, marked(state, uid, :place)}]
          stored.parents[uid] in gone -> [{uid, marked(state, stored.parents[uid], :removed)}]
          true -> []
        end
      end)

    moved = moves(state, before, stored, placed, rows)
    structure = inserted ++ moved ++ removals(state, stored, gone)
    added = for uid <- new, uid in along, do: {uid, marked(state, uid, :inserted)}

    structure ++
      Enum.flat_map(fields, fn {uid, left} -> field_ops(state, before, uid, trees, left) end) ++
      orders(state, stored, structure, added, placed)
  end

  defp marked(state, uid, part), do: %{uid => Map.take(Ops.marks(state, uid), [part])}

  @doc """
  Makes `work` that was done in `was` again in `state`, all of it by one operation when
  `by` says which.

  What has no place there is no less its authors'. A row that is gone is kept with what
  they had in it, as one that a colleague has taken out (`Ops.rows_out/1`). Blocks that
  are gone are given back, for whoever calls to tell of them as of blocks that a colleague
  has deleted.
  """
  @spec make_again(Ops.t(), left(), Ops.t(), Authors.by()) :: {Ops.t(), [Ops.uid()]}
  def make_again(state, work, was, by \\ nil), do: Enum.reduce(work, {state, []}, &make(&1, &2, was, by))

  defp make({{:rows_out, uid, rows}, authors}, {state, gone}, was, _by),
    do: {Ops.put_rows_out(state, was, uid, rows, authors[uid]), gone}

  defp make({op, authors}, {state, gone}, was, by) do
    case apply_op(state, op, by) do
      {:ok, state} when by == nil -> {Ops.put_authors(state, authors), gone}
      {:ok, state} -> {Ops.keep_gone_rows(state, was, authors), lost(op, authors, state) ++ gone}
      {:error, reason} -> {state, if(as_meant?(op, reason), do: [], else: Map.keys(authors)) ++ gone}
    end
  end

  # A recovery copy goes in without what it has no block for
  defp lost({:carry, _copy, _base}, authors, state), do: authors |> Map.keys() |> Enum.reject(&Ops.known?(state, &1))
  defp lost(_op, _authors, _state), do: []

  # A block they deleted is gone, and one they added is there. Without the place it was
  # given, a block stays where it is.
  defp as_meant?({:delete, _uid}, {:unknown_uid, _gone}), do: true
  defp as_meant?(_op, {reason, _what}) when reason in [:duplicate_uid, :bad_position, :cyclic_move], do: true
  defp as_meant?(_op, reason), do: reason == :conflict

  @doc """
  `state`, built on `base`, made again on `ground`: what editors have unsaved in it. With
  the blocks that are gone (`make_again/4`).
  """
  @spec again(Ops.t(), Ops.t(), Ground.t()) :: {Ops.t(), [Ops.uid()]}
  def again(%Ops{} = state, %Ops{} = base, %Ground{} = ground) do
    {again, gone} = ground.ops |> written(state, base) |> make_again(unsaved(state, [], base, ground), state)
    {Ops.keep_bins(again, state), gone}
  end

  @doc "`ops`, of rows that were just written, with what `state`, built on `base`, knows and they do not say."
  @spec written(Ops.t(), Ops.t(), Ops.t()) :: Ops.t()
  def written(%Ops{} = ops, %Ops{} = state, %Ops{} = base),
    do: ops |> Ops.adopt_keys(state) |> Ops.keep_removed_rows(state, base) |> Ops.rows_written(state)

  # `state` with `op`, or as it is when `op` has no place in it
  defp put(op, state) do
    case apply_op(state, op, nil) do
      {:ok, state} -> state
      {:error, _} -> state
    end
  end

  defp apply_op(state, op, by),
    do: attempt("an op, #{elem(op, 0)},", {:error, :invalid_op}, fn -> Ops.apply_op(state, op, by) end)

  @doc """
  What `fun` gives, or `otherwise` when it raises. Work that can't be copied must
  not cost the rest of what a copy holds. The log says what failed (`what`), and
  never a value: it is somebody's unsaved text.
  """
  @spec attempt(String.t(), value, (-> value)) :: value when value: term()
  def attempt(what, otherwise, fun) do
    fun.()
  rescue
    error ->
      Logger.error("[Settlement] #{what} could not be copied: #{inspect(error.__struct__)}")
      if Process.get(@complete), do: Process.put(@complete, false)
      otherwise
  end

  @doc """
  What `fun` gives, and whether nothing in it failed (`attempt/3`). A copy that
  lacks some of the work must not be taken for one that has it.
  """
  @spec complete((-> value)) :: {value, boolean()} when value: term()
  def complete(fun) do
    around = Process.put(@complete, true)
    value = fun.()
    complete? = Process.delete(@complete)
    if around != nil, do: Process.put(@complete, around and complete?)
    {value, complete?}
  end

  @doc """
  The blocks of `state` as a recovery copy holds them (`Brando.Drafts`), on
  `rows`, as `user_id` may write them. A block that can't be written with the
  work in it is there without that work, and as it is saved when it can't be
  written at all. Of a new one nothing is saved, and it is left out. `complete/1`
  tells whether that happened.
  """
  @spec snapshot(Ops.t(), [struct()], module(), term()) :: [map()]
  def snapshot(%Ops{} = state, rows, block_module, user_id) do
    saved = Map.new(rows, &{&1.block.uid, &1})
    identities = BlockIdentity.index(rows)

    root = fn state, uid ->
      {:ok, params} = Ops.materialize_root(state, uid)

      (saved[uid] || new_entry_block(block_module))
      |> block_module.changeset(BlockField.fill_moved(params, rows, user_id), user_id, true)
      |> BlockIdentity.keep_entry_block(identities, %{})
      |> Brando.Drafts.Params.snapshot()
    end

    for uid <- state.order,
        copy =
          attempt("a block", nil, fn -> root.(state, uid) end) || without_failing(state, uid, root) ||
            as_saved(saved[uid]),
        do: copy
  end

  # The root `uid` without the work in it that can't be written: in one block of
  # it, or else in all of them
  defp without_failing(state, uid, root) do
    changed = for block <- [uid | Ops.descendants(state, uid)], state.diffs[block] not in [nil, %{}], do: block

    (Enum.map(changed, &[&1]) ++ [changed])
    |> Stream.map(fn blocks -> Enum.reduce(blocks, state, &without_work(&2, &1)) end)
    |> Stream.filter(&Ops.known?(&1, uid))
    |> Enum.find_value(fn state -> attempt("a block", nil, fn -> root.(state, uid) end) end)
  end

  defp as_saved(nil), do: nil
  defp as_saved(entry_block), do: Brando.Drafts.Params.snapshot(entry_block)

  defp without_work(state, uid) do
    if state.statuses[uid] == :inserted,
      do: put({:delete, uid}, state),
      else: %{state | diffs: Map.delete(state.diffs, uid)}
  end

  defp new_entry_block(block_module),
    do: struct(block_module, block: %Block{vars: [], refs: [], table_rows: [], children: [], block_identifiers: []})

  ## Structure

  # A removed block takes the ones under it along
  defp removals(state, stored, gone) do
    for uid <- gone, stored.parents[uid] not in gone do
      {{:delete, uid}, whose([uid | Ops.descendants(stored, uid)], &marked(state, &1, :removed))}
    end
  end

  # A new block comes with the new ones under it. A saved one somebody put in it
  # moves there by itself, or comes along as a new one too, with everything it
  # held, when it went with the new block that was left out. When the block it
  # was put in is gone, adding it is refused, and it is brought back as any work
  # is that another write removed the block of (`Brando.EditSession`).
  defp insertions(state, stored, new, saved) do
    was = saved |> BlockIdentity.index() |> Map.drop(Map.keys(stored.statuses))
    along? = &(not Ops.known?(stored, &1) and (state.statuses[&1] == :inserted or is_map_key(was, &1)))
    children = Map.new(state.child_order, fn {uid, uids} -> {uid, Enum.filter(uids, along?)} end)
    state = %{state | child_order: children}

    {ops, along} =
      Enum.reduce(new, {[], MapSet.new()}, fn uid, {ops, along} ->
        if uid in along,
          do: {ops, along},
          else: {[insertion(state, uid, was) | ops], MapSet.union(along, MapSet.new([uid | Ops.descendants(state, uid)]))}
      end)

    {Enum.reverse(ops), along}
  end

  defp insertion(state, uid, was) do
    at = if key = state.keys[uid], do: {:key, key}, else: :end

    case state.parents[uid] do
      nil ->
        {:ok, params} = Ops.materialize_root(state, uid)
        %{"block" => block} = params = params |> Map.delete("sequence") |> whole(was)
        {{:insert, uid, at, params}, authors_in(state, block, was)}

      parent ->
        {:ok, params} = Ops.materialize_child(state, uid)
        %{"block" => block} = whole(%{"block" => params}, was)
        {{:insert_child, parent, uid, at, block}, authors_in(state, block, was)}
    end
  end

  # The saved blocks in a new one, whole: they are new ones there. No guard
  # holds what the editors changed in them back here (`:system`).
  defp whole(params, was), do: BlockField.fill_moved(params, Enum.map(Map.values(was), &%{block: &1}), :system)

  defp authors_in(state, %{"uid" => uid} = block, was) do
    own = if was[uid], do: Ops.moved_authors(state, uid, block), else: state.authors
    Enum.reduce(block["children"], Map.take(own, [uid]), &Map.merge(&2, authors_in(state, &1, was)))
  end

  # What somebody has changed in a block that moves follows as fields, on the
  # names its rows have where it is stored. A block that is gone is brought back,
  # as above. One the rows have around the parent it was given cannot go there,
  # and stays.
  defp moves(state, before, stored, placed, rows) do
    blocks = BlockIdentity.index(rows)

    for {uid, whose} <- placed,
        parent = state.parents[uid],
        parent != Map.get(stored.parents, uid, before.parents[uid]) do
      if blocks[uid],
        do: {{:move_to_parent, uid, parent, :end}, whose},
        else: {{:set_fields, uid, [], nil}, whose}
    end
  end

  defp whose(uids, whose), do: Enum.reduce(uids, %{}, &Map.merge(&2, whose.(&1)))

  # Each block somebody placed goes back after the one it was put after, among
  # those that are there now
  defp orders(state, stored, structure, added, placed) do
    now = Enum.reduce(structure, stored, fn {op, _authors}, now -> put(op, now) end)
    [added, placed] = for blocks <- [added, placed], do: Enum.group_by(blocks, fn {uid, _whose} -> state.parents[uid] end)

    for parent <- Enum.uniq(Map.keys(added) ++ Map.keys(placed)),
        {before, asked} = {siblings(now, parent), siblings(state, parent)},
        {order, whose} = order(before, asked, Map.new(added[parent] || []), Map.new(placed[parent] || [])),
        order != before do
      {if(parent, do: {:reorder_children, parent, order}, else: {:reorder, order}), whose(Map.keys(whose), &whose[&1])}
    end
  end

  # A new block has a key (`Ops.keyed/2`). Rows that were read again have keys of
  # their own, by which it can be on the wrong side of one that was moved.
  defp order(now, asked, added, placed) do
    order = beside(now, asked, Map.keys(placed))
    all = Map.merge(added, placed)

    if Enum.filter(order, &(&1 in asked)) == Enum.filter(asked, &(&1 in order)),
      do: {order, placed},
      else: {beside(now, asked, Map.keys(all)), all}
  end

  # The order `now`, with the blocks `uids` after the ones they come after in `asked`
  defp beside(now, asked, uids) do
    here = Enum.filter(asked, &(&1 in uids and &1 in now))

    Enum.reduce(here, now -- here, fn uid, order ->
      above = asked |> Enum.take_while(&(&1 != uid)) |> Enum.reverse() |> Enum.find(&(&1 in order))
      at = if above, do: Enum.find_index(order, &(&1 == above)) + 1, else: 0
      List.insert_at(order, at, uid)
    end)
  end

  # The place of a block is proven as a value is (`stored?/3`)
  defp place_stored?({before, asked, returned, stored}, uid) do
    (same_place?(asked, before, uid) or not same_place?(returned, before, uid)) and same_place?(stored, returned, uid)
  end

  @doc "Whether both have the block under one parent, in one order with the blocks both have there."
  @spec same_place?(Ops.t(), Ops.t(), Ops.uid()) :: boolean()
  def same_place?(one, other, uid) do
    case {Ops.known?(one, uid), Ops.known?(other, uid)} do
      {true, true} -> one.parents[uid] == other.parents[uid] and same_order?(one, other, one.parents[uid])
      {one?, other?} -> one? == other?
    end
  end

  defp same_order?(one, other, parent) do
    [one, other] = for state <- [one, other], do: siblings(state, parent)
    Enum.filter(one, &(&1 in other)) == Enum.filter(other, &(&1 in one))
  end

  defp siblings(state, nil), do: state.order
  defp siblings(state, parent), do: Map.get(state.child_order, parent, [])

  ## Fields

  # A field that is set again comes with everything in it, whoever changed that
  defp pending_fields(state, uid, trees, settled?) do
    marks = state |> Ops.marks(uid) |> Authors.from_block()
    pending = for {part, operations} <- marks, is_list(part), not settled?.(uid, part, operations), do: part
    pending? = fn part -> part in pending or Enum.any?(pending, &Authors.under?(part, &1)) end
    added = state |> dropped(uid, marks, trees) |> Map.reject(fn {part, by} -> settled?.(uid, part, by) end)
    marks |> Map.filter(fn {part, _by} -> pending?.(part) and not stored_row?(trees, uid, part) end) |> Map.merge(added)
  end

  # A row that somebody added and another write has stored
  defp stored_row?(%{asked: _}, _uid, _part), do: false

  defp stored_row?(%{there: there}, uid, part),
    do: is_tuple(List.last(part)) and Ops.fetch_part(there[uid], part) != :error

  # A block or a row that is gone has no field to put anything in. They are named, and the
  # work in them is brought back as any is that another write removed the block or the
  # row of (`make_again/4`).
  defp field_ops(_state, _before, _uid, _trees, left) when left == %{}, do: []

  defp field_ops(state, before, uid, trees, left) do
    root? = uid in state.order
    diff = Map.get(state.diffs, uid, %{})

    if stored = trees.there[uid] do
      diff = if root?, do: diff["block"] || %{}, else: diff
      marks = state |> Ops.marks(uid) |> Authors.from_block()
      diff = without_settled_rows(diff, marks, left, stored)
      changes = left |> changes(diff, known_rows(before, trees, uid), stored) |> set_fields(uid, root?)
      gone = for {part, _by} <- left, row = gone_row(part, stored), not is_map_key(left, row), uniq: true, do: row
      if gone == [], do: changes, else: changes ++ [named({:rows_out, uid, gone}, uid, left, root?)]
    else
      [named({:set_fields, uid, [], nil}, uid, left, root?)]
    end
  end

  defp named(op, uid, left, root?), do: {op, %{uid => if(root?, do: Authors.from_entry_block(left), else: left)}}

  # The first row on the way to a part that `stored` hasn't
  defp gone_row(part, stored) do
    Enum.find_value(1..length(part), fn n ->
      row = Enum.take(part, n)
      if is_tuple(List.last(row)) and Ops.fetch_part(stored, row) == :error, do: row
    end)
  end

  defp set_fields(changes, uid, root?) do
    for {path, value, authors} <- changes do
      if root?,
        do: {{:set_field, uid, ["block" | path], value, nil}, %{uid => Authors.from_entry_block(authors)}},
        else: {{:set_field, uid, path, value, nil}, %{uid => authors}}
    end
  end

  # The rows a list had when somebody changed it: what it lacks of them, they
  # took out. The session knows a block's own lists as they were, and the pictures
  # in its galleries (`Ops.row_order`). Any other is theirs as it is.
  defp known_rows(before, trees, uid) do
    fn list ->
      case {trees[:before], Ops.fetch_part(before.row_order[uid] || %{}, list)} do
        {%{^uid => block}, _} -> rows_at(block, list)
        {_, {:ok, rows}} when is_list(rows) -> rows
        _ -> rows_at(trees.there[uid], list)
      end
    end
  end

  # What a stored new block, or a row added to one, lacks of what came with it
  defp dropped(state, uid, marks, %{asked: asked, stored: stored} = trees) when is_map_key(stored, uid) do
    new? = state.statuses[uid] == :inserted

    for address <- if(new?, do: leaves(asked[uid] || %{}), else: added_leaves(marks, asked[uid] || %{})),
        operations = Authors.operations(marks, address),
        not nobodys?(operations),
        not covered?(marks, address),
        not stored?(trees, uid, address),
        into: %{},
        do: {address, operations}
  end

  # Another write has stored what they added. It isn't theirs to add again, and what it came
  # with is a change of theirs to what is stored.
  defp dropped(state, uid, marks, %{there: there} = trees)
       when not is_map_key(trees, :asked) and is_map_key(there, uid) do
    diff = if uid in state.order, do: state.diffs[uid]["block"] || %{}, else: state.diffs[uid] || %{}

    for leaf <- if(state.statuses[uid] == :inserted, do: leaves(diff), else: added_leaves(marks, diff)),
        part(diff, leaf) != part(there[uid], leaf),
        address = gone_row(leaf, there[uid]) || leaf,
        operations = Authors.operations(marks, address),
        not nobodys?(operations) and not covered?(marks, address),
        into: %{},
        do: {address, operations}
  end

  defp dropped(_state, _uid, _marks, _trees), do: %{}

  defp added_leaves(marks, asked) do
    for {[_ | _] = address, _} <- marks,
        is_tuple(List.last(address)),
        {:ok, %{} = row} <- [Ops.fetch_part(asked, address)],
        leaf <- leaves(row),
        do: address ++ leaf
  end

  # Changed since by its own operation, which is looked at by itself
  defp covered?(marks, address),
    do:
      Enum.any?(1..length(address), fn n ->
        not is_tuple(Enum.at(address, n - 1)) and is_map_key(marks, Enum.take(address, n))
      end)

  defp leaves(params) do
    params
    |> Map.drop(Ops.not_input())
    |> Enum.flat_map(fn {key, value} -> leaves(key, value) end)
  end

  defp leaves(key, [_ | _] = rows) do
    names = Enum.map(rows, &Ops.row_key(&1, key))

    if alike?(names),
      do: [[key]],
      else: for({row, name} <- Enum.zip(rows, names), leaf <- leaves(row), do: [{key, name} | leaf])
  end

  defp leaves(key, %{} = map) when not is_struct(map) and map != %{},
    do: Enum.flat_map(map, fn {below, value} -> below |> leaves(value) |> Enum.map(&[key | &1]) end)

  defp leaves(key, value), do: if(blank?(value), do: [], else: [[key]])

  @doc """
  The parts `left` of a block's `diff` as changes to the block `stored`, its
  params: `{path, value, authors}` for `:set_field`. A list is put together
  first, with the rows somebody added. `known_rows` gives the rows a list had
  when it was changed.
  """
  @spec changes(Authors.marks(), Ops.params(), ([Authors.step()] -> [map()]), Ops.params()) ::
          [{Ops.field_path(), term(), Authors.marks()}]
  def changes(left, diff, known_rows, stored) do
    lists = left |> Map.keys() |> Enum.map(&list_of(&1, diff)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    in_list? = &(&1 == &2 or added_to?(&1, &2, left, stored))

    from_lists =
      for list <- Enum.sort_by(lists, &length/1),
          {:ok, path} <- [path(list, stored)],
          do:
            {of_kind(path, list, diff), list_change(list, diff, known_rows.(list), stored, left),
             Map.filter(left, fn {part, _operations} -> in_list?.(part, list) end)}

    from_fields =
      for {address, operations} <- left,
          not Enum.any?(lists, &in_list?.(address, &1)),
          {:ok, path} <- [path(address, stored)],
          {:ok, value} <- [Ops.fetch_part(diff, address)],
          do: {of_kind(path, address, diff), value, %{address => operations}}

    from_lists ++ from_fields
  end

  # What is in a ref's data is of the kind the data has now, which can be
  # somebody else's choice: as any other kind the cast would leave it out
  defp of_kind(path, address, diff) do
    with index when index != nil <- Enum.find_index(path, &match?({:map, "data", %{}}, &1)),
         {:ok, kind} <- Ops.fetch_part(diff, Enum.take(address, index + 1) ++ ["type"]) do
      List.update_at(path, index, fn {:map, key, stored} -> {:map, key, Map.put(stored, "type", kind)} end)
    else
      _ -> path
    end
  end

  # A row somebody added that is settled and isn't stored is not in its list:
  # a working copy's save has replaced it, or the context took it out. One with
  # somebody's work still left in it stays.
  defp without_settled_rows(diff, marks, left, stored) do
    for {address, _operations} <- marks,
        is_list(address) and is_tuple(List.last(address)),
        not Enum.any?(left, fn {part, _by} -> List.starts_with?(part, address) end),
        Ops.fetch_part(stored, address) == :error,
        reduce: diff,
        do: (diff -> without_row(diff, address))
  end

  defp without_row({tag, map}, address) when tag in [:merge, :replace], do: {tag, without_row(map, address)}

  defp without_row(%{} = map, [{key, name} | below]) do
    with [_ | _] = rows <- map[key], [row] <- Ops.named(rows, name) do
      kept = if below == [], do: [], else: [without_row(row, below)]
      Map.put(map, key, Enum.flat_map(rows, &if(&1 === row, do: kept, else: [&1])))
    else
      _ -> map
    end
  end

  defp without_row(%{} = map, [key | [_ | _] = below]) when is_map_key(map, key),
    do: Map.update!(map, key, &without_row(&1, below))

  defp without_row(value, _address), do: value

  # The list whose rows or order a part is about, when its rows have names
  defp list_of(address, diff) do
    list =
      case List.pop_at(address, -1) do
        {{key, _name}, above} -> above ++ [key]
        _ -> address
      end

    with key when is_binary(key) <- List.last(list),
         {:ok, rows} when is_list(rows) <- Ops.fetch_part(diff, list),
         false <- :none in Enum.map(rows, &Ops.row_key(&1, key)),
         do: list,
         else: (_ -> nil)
  end

  # In a row the list has beside the stored ones. One of them can have the
  # same name: a variable taken out of a block and fetched again.
  defp added_to?(address, list, left, stored) do
    row = Enum.take(address, length(list))
    {last, above} = List.pop_at(row, -1)

    is_tuple(last) and above ++ [elem(last, 0)] == list and
      (is_map_key(left, row) or Ops.fetch_part(stored, row) == :error)
  end

  # When only a row was added, the others there are not theirs to say anything of
  defp list_change(list, diff, was, stored, left) do
    {key, above} = List.pop_at(list, -1)
    {:ok, rows} = Ops.fetch_part(diff, list)
    now = rows_at(stored, list)

    # Rows that can't be told apart, as two variables with one key, were set whole and are again
    if alike?(Enum.map(rows, &Ops.row_key(&1, key))) or Enum.any?(now ++ was, &(Ops.identity(&1, key) == :none)),
      do:
        if(is_map_key(left, list),
          do: rows,
          else: now ++ Enum.filter(rows, &is_map_key(left, above ++ [{key, Ops.row_key(&1, key)}]))
        ),
      else: changed_rows(rows, was, now, key)
  end

  defp changed_rows(rows, was, now, key) do
    # Each as it is named where it is stored now
    named = fn row -> Enum.find(now, row, &Ops.same_row?(&1, row, key)) end
    was = Enum.map(was, named)
    names = &Enum.map(&1, fn row -> Ops.identity_only(row, key) end)

    mine =
      Enum.map(rows, fn row ->
        saved = Enum.find(now ++ was, &Ops.same_row?(&1, row, key))
        if saved, do: Ops.identity_only(saved, key), else: row
      end)

    {:list, names.(now), Ops.merge_list(names.(was), mine, names.(now), key)}
  end

  defp rows_at(block, list) do
    case Ops.fetch_part(block, list) do
      {:ok, rows} when is_list(rows) -> rows
      _ -> []
    end
  end

  @doc """
  The path of an op to a part of the block as it is stored: its rows by the
  names they have there, and an embed whole for a diff without it.
  """
  @spec path([Authors.step()], Ops.params()) :: {:ok, Ops.field_path()} | :error
  def path(address, stored), do: path(address, stored, [], :block)

  defp path([], _stored, path, _level), do: {:ok, Enum.reverse(path)}

  # A selection's metas are set by leaf, or whole
  defp path(["identifier_metas" = key], _stored, path, :block), do: {:ok, Enum.reverse([key | path])}

  defp path(["identifier_metas" = key | rest], _stored, path, :block),
    do: {:ok, Enum.reverse(path) ++ [{:merge, key} | rest]}

  defp path([{key, name} | rest], stored, path, _level) do
    rows = List.wrap(stored[key])

    case Ops.find_item(rows, name) do
      nil ->
        :error

      row ->
        path(rest, row, [{:at, key, Ops.identity(row, key), Enum.map(rows, &Ops.identity_only(&1, key))} | path], :row)
    end
  end

  defp path([key | [_ | _] = rest], %{} = stored, path, :row) when is_map(:erlang.map_get(key, stored)),
    do: path(rest, stored[key], [{:map, key, stored[key]} | path], :inner)

  defp path([key | rest], %{} = stored, path, level), do: path(rest, stored[key], [key | path], level)
  defp path([_ | _] = rest, _stored, path, _level), do: {:ok, Enum.reverse(path) ++ rest}

  ## Proof

  defp stored?(trees, uid, address) do
    [was, asked, returned, stored] =
      for tree <- [trees.before, trees.asked, trees.returned, trees.stored], do: part(tree[uid], address)

    meant = if trees.meant, do: part(trees.meant[uid], address), else: asked

    taken_out?(trees, uid) or
      (asked == meant and (asked == was or returned != was) and stored == returned and not renamed?(trees, uid, address))
  end

  # A block that moved is written with new rows. What was asked for is not found
  # in one that has no name but its id: a variable that shares its key. Nothing is
  # proven then, and the change is made again if the row is stored as it was.
  defp renamed?(trees, uid, address) do
    Enum.any?(1..length(address), fn n ->
      row = Enum.take(address, n)

      is_tuple(List.last(row)) and Ops.fetch_part(trees.before[uid], row) != :error and
        Ops.fetch_part(trees.asked[uid], row) == :error
    end)
  end

  # A block the context had and did not give back is its own removal
  defp taken_out?(trees, uid),
    do: is_map_key(trees.before, uid) and not is_map_key(trees.returned, uid) and not is_map_key(trees.stored, uid)

  # A list is its rows, in order, by the names they keep through a save. A
  # row's own fields are parts of their own, when it has a name to itself.
  defp part(nil, _address), do: nil

  defp part(block, address) do
    address = address |> picked_gallery() |> remapped_region()
    last = List.last(address)

    case Ops.fetch_part(block, address) do
      :error -> nil
      {:ok, _row} when is_tuple(last) -> :there
      {:ok, [_ | _] = rows} -> rows |> Enum.map(&lasting_name(&1, last)) |> in_order(last) |> names_or(rows)
      {:ok, value} -> comparable(value)
    end
  end

  # Two variables with one key have other ids in a block that was written anew
  defp lasting_name(%{"twin_id" => _} = var, key), do: Ops.row_key(Map.take(var, ["key"]), key)
  defp lasting_name(row, key), do: Ops.row_key(row, key)

  # A block's refs are read in the order of its module, whatever order they were
  # written in
  defp in_order(names, "refs"), do: Enum.sort(names)
  defp in_order(names, _key), do: names

  # What lets a region take another name is never stored. The name is.
  defp remapped_region(["slot_remap"]), do: ["slot_name"]
  defp remapped_region(address), do: address

  # A variable's gallery is one from the library, and only which one is saved.
  # What the form shows of it is not.
  defp picked_gallery(address) do
    case Enum.split_while(address, &(&1 != "gallery")) do
      {above, ["gallery" | _]} when above != [] ->
        if match?({"vars", _}, List.last(above)), do: above ++ ["gallery_id"], else: address

      _ ->
        address
    end
  end

  defp names_or(names, rows), do: if(alike?(names), do: comparable(rows), else: names)

  # Rows that can't be told apart are one value, as two new variables with one
  # key are
  defp alike?(names), do: :none in names or names != Enum.uniq(names)

  # What an editor sees no difference between: how a value was typed or loaded
  defp comparable(value) do
    value = value |> without_row_ids() |> Brando.Drafts.Params.snapshot()
    if blank?(value), do: nil, else: value
  end

  defp without_row_ids(rows) when is_list(rows), do: Enum.map(rows, &without_row_ids/1)

  defp without_row_ids(%{"id" => _} = row) when not is_struct(row),
    do:
      row
      |> Map.drop(["id", "gallery_id" | Ops.not_input()])
      |> Map.new(fn {key, value} -> {key, without_row_ids(value)} end)

  defp without_row_ids(value), do: value

  defp blank?(value), do: value in [nil, "", [], %{}]

  # The params of the blocks `uids`, each without the ones under it, wherever
  # they are in `entry_blocks`, saved ones or changesets
  defp blocks(entry_blocks, uids) do
    for entry_block <- entry_blocks,
        %{block: %{} = root} = applied(entry_block),
        block <- [root | below(root)],
        block.uid in uids,
        into: %{},
        do: {block.uid, block |> Ops.block_params() |> with_gallery_id()}
  end

  # A row with its gallery loaded has the gallery's id there alone
  defp with_gallery_id(%{} = params) when not is_struct(params) do
    params = Map.new(params, fn {key, value} -> {key, with_gallery_id(value)} end)
    with %{"gallery" => %{"id" => id}} when not is_nil(id) <- params, do: Map.put(params, "gallery_id", id)
  end

  defp with_gallery_id(rows) when is_list(rows), do: Enum.map(rows, &with_gallery_id/1)
  defp with_gallery_id(value), do: value

  defp applied(%Changeset{} = changeset), do: Changeset.apply_changes(changeset)
  defp applied(entry_block), do: entry_block

  defp below(%{children: children}) when is_list(children), do: Enum.flat_map(children, &[&1 | below(&1)])
  defp below(_block), do: []
end

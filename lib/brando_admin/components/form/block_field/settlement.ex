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
  ops that make it again on the rows there are now, each with the operations
  it is of (`Authors`). `Brando.EditSession.rebase/5` applies the ones that are
  still pending by then, under what was typed while the save ran.

  `after_copy/4` is the same for what a revision's working copy left behind in
  the entry's session: the copy replaced the operations there were when it was
  opened, and its save settles those alone.

  Pure: the callers read the rows.
  """

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentity
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  @type left :: [{Ops.op(), Ops.authors()}]
  @type save :: %{
          required(:before) => [struct()] | term(),
          required(:changesets) => [Changeset.t()],
          required(:returned) => [struct()] | term(),
          optional(:unguarded) => [Changeset.t()] | nil
        }

  @doc """
  What `save` left of the changes in `collected`, the state it wrote, given
  the entry blocks as they are stored now (`rows`).

    * `:before` — the entry blocks the save was made on;
    * `:changesets` — the ones that went to the context;
    * `:returned` — the ones it returned. A context can return the entry
      without them: then the rows say what it wrote;
    * `:unguarded` — the changesets as they are for an account no guard holds
      back, when the one that saved is not one.
  """
  @spec after_save(Ops.t(), save(), [struct()]) :: left()
  def after_save(%Ops{authors: authors}, _save, _rows) when authors == %{}, do: []

  def after_save(%Ops{} = collected, save, rows) do
    saved = if loaded?(save.before), do: save.before, else: []
    written = Enum.reject(save.changesets, &(&1.action in [:replace, :delete]))
    uids = MapSet.new(Map.keys(collected.authors))
    stored = blocks(rows, uids)

    trees = %{
      before: blocks(saved, uids),
      asked: blocks(written, uids),
      meant: save[:unguarded] && blocks(save.unguarded, uids),
      returned: if(loaded?(save.returned), do: blocks(save.returned, uids), else: stored),
      stored: stored
    }

    before = Ops.from_entry_blocks(saved)
    now = Ops.from_entry_blocks(rows)

    left(collected, before, now, trees, fn
      uid, :inserted, _operations -> Ops.known?(now, uid)
      uid, :removed, _operations -> not Ops.known?(now, uid)
      uid, :place, _operations -> place_stored?(collected, before, now, uid)
      uid, address, _operations -> stored?(trees, uid, address)
    end)
  end

  @doc """
  What the save of a working copy leaves of `state`, the entry's session built
  on `base`: everything but the `replaced` operations, by id. `rows` are the
  entry blocks the copy wrote.
  """
  @spec after_copy(Ops.t(), Enumerable.t(), Ops.t(), [struct()]) :: left()
  def after_copy(%Ops{authors: authors}, _replaced, _base, _rows) when authors == %{}, do: []

  def after_copy(%Ops{} = state, replaced, %Ops{} = base, rows) do
    replaced = MapSet.new(replaced)
    trees = %{stored: blocks(rows, MapSet.new(Map.keys(state.authors)))}

    left(state, base, Ops.from_entry_blocks(rows), trees, fn _uid, _part, [operation | _] ->
      operation.id in replaced
    end)
  end

  defp loaded?(entry_blocks), do: is_list(entry_blocks) and Enum.all?(entry_blocks, &Ecto.assoc_loaded?(&1.block))

  defp left(state, before, stored, trees, settled?) do
    pending? = fn uid, part ->
      operations = Ops.marks(state, uid)[part]
      operations != nil and not settled?.(uid, part, operations)
    end

    removed = for uid <- state.deleted, Ops.known?(stored, uid), pending?.(uid, :removed), do: removal(state, stored, uid)
    inserted = for uid <- Ops.inserted_tops(state), not Ops.known?(stored, uid), pending?.(uid, :inserted), do: uid
    along = MapSet.new(Enum.flat_map(inserted, &[&1 | Ops.descendants(state, &1)]))
    placed = for {uid, _} <- state.authors, Ops.known?(state, uid), uid not in along, pending?.(uid, :place), do: uid

    moved =
      for uid <- Enum.sort(placed),
          Ops.known?(stored, uid) and state.parents[uid] not in [nil, stored.parents[uid]],
          do: {{:move_to_parent, uid, state.parents[uid], :end}, place(state, [uid])}

    fields =
      for uid <- state.authors |> Map.keys() |> Enum.sort(),
          Ops.known?(state, uid) and uid not in along,
          change <- fields(state, before, uid, trees, settled?),
          do: change

    structure = Enum.reject(removed, &is_nil/1) ++ Enum.map(inserted, &insertion(state, &1)) ++ moved
    structure ++ fields ++ orders(state, stored, structure, placed)
  end

  @doc "`left` without the work of others than `user_id`."
  @spec own(left(), term()) :: left()
  def own(left, user_id) do
    Enum.filter(left, fn {_op, authors} ->
      Enum.any?(authors, fn {_uid, marks} -> user_id in Authors.accounts(marks) end)
    end)
  end

  @doc "`rows`, saved entry blocks, with what is left unsaved made again on them."
  @spec state([struct()], left()) :: Ops.t()
  def state(rows, left) do
    Enum.reduce(left, Ops.from_entry_blocks(rows), fn {op, authors}, state ->
      case Ops.apply_op(state, op) do
        {:ok, state} -> Ops.put_authors(state, authors)
        {:error, _} -> state
      end
    end)
  end

  @doc "The blocks of `state` as a recovery copy holds them (`Brando.Drafts`), on `rows`, as `user_id` may write them."
  @spec snapshot(Ops.t(), [struct()], module(), term()) :: [map()]
  def snapshot(%Ops{} = state, rows, block_module, user_id) do
    saved = Map.new(rows, &{&1.block.uid, &1})
    identities = BlockIdentity.index(rows)

    for uid <- state.order do
      {:ok, params} = Ops.materialize_root(state, uid)

      (saved[uid] || new_entry_block(block_module))
      |> block_module.changeset(params, user_id, true)
      |> BlockIdentity.keep_entry_block(identities, %{})
      |> Brando.Drafts.Params.snapshot()
    end
  end

  defp new_entry_block(block_module),
    do: struct(block_module, block: %Block{vars: [], refs: [], table_rows: [], children: [], block_identifiers: []})

  ## Structure

  # A removed block takes the ones under it along
  defp removal(state, stored, uid) do
    unless stored.parents[uid] in state.deleted,
      do:
        {{:delete, uid}, Map.new([uid | Ops.descendants(stored, uid)], &{&1, Map.take(Ops.marks(state, &1), [:removed])})}
  end

  defp insertion(state, uid) do
    authors = Map.take(state.authors, [uid | Ops.descendants(state, uid)])
    at = if key = state.keys[uid], do: {:key, key}, else: :end

    case state.parents[uid] do
      nil ->
        {:ok, params} = Ops.materialize_root(state, uid)
        {{:insert, uid, at, Map.delete(params, "sequence")}, authors}

      parent ->
        {:ok, params} = Ops.materialize_child(state, uid)
        {{:insert_child, parent, uid, at, params}, authors}
    end
  end

  defp place(state, uids), do: Map.new(uids, &{&1, Map.take(Ops.marks(state, &1), [:place])})

  # Each block somebody placed goes back after the one it was put after, among
  # those that are there now
  defp orders(state, stored, structure, placed) do
    now =
      Enum.reduce(structure, stored, fn {op, _authors}, now ->
        case Ops.apply_op(now, op) do
          {:ok, next} -> next
          {:error, _} -> now
        end
      end)

    for {parent, uids} <- Enum.group_by(placed, &state.parents[&1]),
        order = beside(siblings(now, parent), siblings(state, parent), uids),
        order != siblings(now, parent),
        do: {if(parent, do: {:reorder_children, parent, order}, else: {:reorder, order}), place(state, uids)}
  end

  defp beside(now, asked, uids) do
    here = Enum.filter(asked, &(&1 in uids and &1 in now))

    Enum.reduce(here, now -- here, fn uid, order ->
      above = asked |> Enum.take_while(&(&1 != uid)) |> Enum.reverse() |> Enum.find(&(&1 in order))
      at = if above, do: Enum.find_index(order, &(&1 == above)) + 1, else: 0
      List.insert_at(order, at, uid)
    end)
  end

  # Where a block is, is where it was put, or where the context put it: its
  # order wins when it is neither the one written nor the one from before. The
  # blocks under one parent are compared together, those that all have.
  defp place_stored?(asked, before, stored, uid) do
    parent = asked.parents[uid]

    cond do
      not Ops.known?(stored, uid) -> true
      stored.parents[uid] != parent -> stored.parents[uid] != before.parents[uid]
      true -> order_stored?(siblings(asked, parent), siblings(before, parent), siblings(stored, parent))
    end
  end

  defp order_stored?(asked, before, stored) do
    common = asked |> MapSet.new() |> MapSet.intersection(MapSet.new(stored))
    [asked, was, stored] = for uids <- [asked, before, stored], do: Enum.filter(uids, &(&1 in common))
    stored == asked or stored != was
  end

  defp siblings(state, nil), do: state.order
  defp siblings(state, parent), do: Map.get(state.child_order, parent, [])

  ## Fields

  # A block that is gone has no field to put anything in. Naming it without a
  # change is refused, and its work is brought back as any is that another
  # write removed the block of.
  defp fields(state, before, uid, trees, settled?) do
    root? = uid in state.order
    diff = Map.get(state.diffs, uid, %{})
    diff = if root?, do: diff["block"] || %{}, else: diff
    marks = state |> Ops.marks(uid) |> Authors.from_block()
    pending = Map.filter(marks, fn {part, operations} -> is_list(part) and not settled?.(uid, part, operations) end)
    left = Map.merge(pending, dropped(state, uid, marks, trees))

    cond do
      left == %{} ->
        []

      stored = trees.stored[uid] ->
        left |> changes(diff, known_rows(before, trees, uid), stored) |> set_fields(uid, root?)

      true ->
        [{{:set_fields, uid, [], nil}, %{uid => left}}]
    end
  end

  defp set_fields(changes, uid, root?) do
    for {path, value, authors} <- changes do
      if root?,
        do: {{:set_field, uid, ["block" | path], value, nil}, %{uid => Authors.from_entry_block(authors)}},
        else: {{:set_field, uid, path, value, nil}, %{uid => authors}}
    end
  end

  # The rows a list had when somebody changed it: what it lacks of them, they
  # took out
  defp known_rows(before, trees, uid) do
    fn list ->
      case {trees[:before], list} do
        {%{^uid => block}, _} -> rows_at(block, list)
        {_, [key]} -> before.row_order |> Map.get(uid, %{}) |> Map.get(key, []) |> Enum.map(&%{"id" => &1})
        _ -> []
      end
    end
  end

  # What a stored new block, or a row added to one, lacks of what came with it
  defp dropped(state, uid, marks, %{asked: asked, stored: stored} = trees) when is_map_key(stored, uid) do
    new? = state.statuses[uid] == :inserted

    for address <- if(new?, do: leaves(asked[uid] || %{}), else: added_leaves(marks, asked[uid] || %{})),
        not covered?(marks, address),
        not stored?(trees, uid, address),
        into: %{},
        do: {address, Authors.operations(marks, address)}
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

    if :none in names,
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
    in_list = &Enum.filter(left, fn {address, _} -> address == &1 or added_to?(address, &1, stored) end)

    from_lists =
      for list <- Enum.sort_by(lists, &length/1),
          {:ok, path} <- [path(list, stored)],
          do:
            {path, list_change(list, diff, known_rows.(list), stored), Map.new(in_list.(list), &stored_name(&1, stored))}

    from_fields =
      for {address, operations} <- left,
          not Enum.any?(lists, &(address == &1 or added_to?(address, &1, stored))),
          {:ok, path} <- [path(address, stored)],
          {:ok, value} <- [Ops.fetch_part(diff, address)],
          do: {path, value, Map.new([stored_name({address, operations}, stored)])}

    from_lists ++ from_fields
  end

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

  # In a row the list has beside the stored ones
  defp added_to?(address, list, stored) do
    row = Enum.take(address, length(list))
    {last, above} = List.pop_at(row, -1)
    is_tuple(last) and above ++ [elem(last, 0)] == list and Ops.fetch_part(stored, row) == :error
  end

  defp list_change(list, diff, was, stored) do
    key = List.last(list)
    {:ok, rows} = Ops.fetch_part(diff, list)
    now = rows_at(stored, list)
    names = &Enum.map(&1, fn row -> Ops.identity_only(row, key) end)

    mine =
      Enum.map(rows, fn row ->
        saved = Enum.find(now ++ was, &Ops.same_row?(&1, row))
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

  defp path(["identifier_metas" = key | rest], _stored, path, :block),
    do: {:ok, Enum.reverse(path) ++ [{:merge, key} | rest]}

  defp path([{key, name} | rest], stored, path, _level) do
    rows = List.wrap(stored[key])

    case Enum.find(rows, &Ops.same_item?(&1, name)) do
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

  defp stored_name({address, operations}, stored) do
    {names, _} =
      Enum.map_reduce(address, stored, fn
        {key, name} = step, %{} = stored ->
          case Enum.find(List.wrap(stored[key]), &Ops.same_item?(&1, name)) do
            nil -> {step, nil}
            row -> {{key, Ops.row_key(row, key)}, row}
          end

        key, %{} = stored when is_binary(key) ->
          {key, stored[key]}

        step, _stored ->
          {step, nil}
      end)

    {names, operations}
  end

  ## Proof

  defp stored?(trees, uid, address) do
    [was, asked, returned, stored] =
      for tree <- [trees.before, trees.asked, trees.returned, trees.stored], do: part(tree[uid], address)

    meant = if trees.meant, do: part(trees.meant[uid], address), else: asked
    taken_out?(trees, uid) or (asked == meant and (asked == was or returned != was) and stored == returned)
  end

  # A block the context had and did not give back is its own removal
  defp taken_out?(trees, uid),
    do: is_map_key(trees.before, uid) and not is_map_key(trees.returned, uid) and not is_map_key(trees.stored, uid)

  # A list is its rows, in order, by the names they keep through a save. A
  # row's own fields are parts of their own.
  defp part(nil, _address), do: nil

  defp part(block, address) do
    address = picked_gallery(address)
    last = List.last(address)

    case Ops.fetch_part(block, address) do
      :error -> nil
      {:ok, _row} when is_tuple(last) -> :there
      {:ok, [_ | _] = rows} -> rows |> Enum.map(&Ops.lasting_name(&1, last)) |> names_or(rows)
      {:ok, value} -> comparable(value)
    end
  end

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

  defp names_or(names, rows), do: if(:none in names, do: comparable(rows), else: names)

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

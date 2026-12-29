defmodule BrandoAdmin.Components.Form.BlockField.OwnWork do
  @moduledoc """
  One account's part of what is unsaved in a block field: of what a save left
  (`of/3`), and of a block or a value in one as the edit session stores it
  (`of_block/3` and `of_value/4`), for a copy only that account gets to see.

  Whose a part is, is told leaf by leaf (`BlockField.Authors`), not by the op it
  is in: a block one editor added has the text another typed in it.

    * A block or a row the account added is theirs whole, without the leaves
      others have changed last and without what others added in it.
    * In one that somebody else added, the leaves the account changed last are
      theirs. The block or the row comes with what says which one it is, and
      nothing it holds.
    * A list is theirs when they were the last to change which rows it has. Else
      only the rows they added are.
    * Text several typed in together is the work of each.

  Pure, as `BlockField.Settlement` is.
  """

  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Settlement

  # What says which block it is
  @block ~w(uid type module_id module_origin container_id container_origin fragment_id multi source slot_kind slot_name
            slot_module_set)

  @doc "What of `left` is the work of the account `user_id`, as ops on `rows`, the entry blocks as they are stored."
  @spec of(Settlement.left(), [struct()], term()) :: Settlement.left()
  def of(left, rows, user_id) do
    account = %{marks: marks(left), mine?: fn operations -> Enum.any?(operations, &(&1.author_id == user_id)) end}

    {own, _now} =
      Enum.flat_map_reduce(left, Ops.from_entry_blocks(rows), fn {op, authors}, now ->
        mine = own_marks(authors, account)
        op = without_places(op, Map.keys(authors) -- Map.keys(mine))
        ops = if mine == %{}, do: [], else: ops(op, mine, now, account)
        {Enum.map(ops, &{&1, mine}), Enum.reduce(ops, now, fn op, now -> Settlement.put(op, now) end)}
      end)

    own
  end

  @doc """
  What of the new block `params` is an account's, nil when nothing is. `mine?`
  says whether operations are the account's, and `marks` whose the parts of the
  block are. The blocks in it are left out: each has marks of its own.
  """
  @spec of_block(Ops.params(), Authors.marks(), ([Authors.operation()] -> boolean())) :: Ops.params() | nil
  def of_block(%{"uid" => uid} = params, marks, mine?) do
    account = %{marks: %{uid => Authors.from_block(marks)}, mine?: mine?}
    with %{} = own <- params |> Map.delete("children") |> block(account), do: Map.delete(own, "children")
  end

  @doc """
  The same of the `value` at `address` in a block: `{:ok, own}`, or `:none`.
  A list whose rows have names comes as `{:list, was, rows}`, with the rows it
  had before the account changed it.
  """
  @spec of_value(term(), [Authors.step()], Authors.marks(), ([Authors.operation()] -> boolean())) :: {:ok, term()} | :none
  def of_value(value, address, marks, mine?) do
    account = %{marks: %{}, mine?: mine?}
    {last, above} = List.pop_at(address, -1)
    marks = marks |> Authors.from_block() |> under(above)

    case last do
      {key, _name} ->
        case rows([value], key, marks, false, account) do
          [row] -> {:ok, row}
          [] -> :none
        end

      key ->
        with own when own != :none <- field(value, key, marks, account), do: {:ok, own}
    end
  end

  # Everybody's, by block. A root's fields are named from the block here.
  defp marks(left) do
    for {_op, authors} <- left, {uid, marks} <- authors, reduce: %{} do
      all -> Map.update(all, uid, Authors.from_block(marks), &Map.merge(&1, Authors.from_block(marks)))
    end
  end

  defp own_marks(authors, account) do
    for {uid, marks} <- authors,
        mine = Map.filter(marks, fn {_part, operations} -> account.mine?.(operations) end),
        mine != %{},
        into: %{},
        do: {uid, mine}
  end

  # An order is what everybody made of it. A block the account moved goes after
  # the one it came after among those nobody else moved.
  defp without_places({:reorder, order}, uids), do: {:reorder, order -- uids}
  defp without_places({:reorder_children, parent, order}, uids), do: {:reorder_children, parent, order -- uids}
  defp without_places(op, _uids), do: op

  ## Ops. `authors` has the account's own marks alone.

  defp ops({:insert, uid, at, params}, _authors, _now, account),
    do: for(block <- List.wrap(block(params["block"], account)), do: {:insert, uid, at, %{"block" => block}})

  # A saved block that was moved holds what is stored
  defp ops({:insert_child, parent, uid, at, params} = op, _authors, now, account) do
    if Ops.known?(now, uid),
      do: [op],
      else: for(block <- List.wrap(block(params, account)), do: {:insert_child, parent, uid, at, block})
  end

  # What somebody else removed is still there, without what the account had
  # removed in it
  defp ops({:delete, uid}, authors, _now, _account),
    do: if(is_map_key(authors, uid), do: [{:delete, uid}], else: for({uid, _marks} <- authors, do: {:delete, uid}))

  defp ops({:reorder, order}, authors, now, _account),
    do: for(order <- order(now.order, order, authors), do: {:reorder, order})

  defp ops({:reorder_children, parent, order}, authors, now, _account),
    do: for(order <- order(Map.get(now.child_order, parent, []), order, authors), do: {:reorder_children, parent, order})

  defp ops({:set_field, uid, path, value, rev}, _authors, _now, account) do
    {key, above} = path |> Authors.address() |> without_entry_block() |> List.pop_at(-1)
    value = field(value, key, under(account.marks[uid], above), account)
    if value == :none, do: [], else: [{:set_field, uid, path, value, rev}]
  end

  # Work whose block is gone
  defp ops({:set_fields, _uid, [], _rev} = op, _authors, _now, _account), do: [op]

  defp order(now, asked, authors) do
    order = Settlement.beside(now, asked, Map.keys(authors))
    if order == now, do: [], else: [order]
  end

  defp without_entry_block(["block" | [_ | _] = address]), do: address
  defp without_entry_block(address), do: address

  # The rows a list had say which ones it has or, when that is somebody else's,
  # where an added one goes
  defp field({:list, was, rows}, key, marks, account) do
    rows =
      Enum.flat_map(rows, fn row ->
        if Enum.any?(was, &Ops.same_row?(&1, row)), do: [row], else: rows([row], key, marks, false, account)
      end)

    cond do
      mine?(marks[[key]], false, account) -> {:list, was, rows}
      rows -- was == [] -> :none
      true -> {:list, was, Ops.merge_list([], was, rows, key)}
    end
  end

  defp field(value, key, marks, account) do
    cond do
      not mine?(marks[[key]], false, account) -> :none
      is_list(value) -> rows(value, key, marks, true, account)
      true -> params(value, under(marks, [key]), true, account)
    end
  end

  ## Params. `held?` says whose the leaves are that nobody has changed by
  ## themselves: they came with the block or the row they are in.

  defp mine?(nil, held?, _account), do: held?
  defp mine?(operations, _held?, account), do: account.mine?.(operations)

  # A new block, or a saved one that was moved into it
  defp block(%{"uid" => uid} = params, account) do
    marks = Map.get(account.marks, uid, %{})
    held? = mine?(marks[:inserted] || marks[:place], false, account)
    {children, params} = Map.pop(params, "children")
    children = for child <- children || [], own = block(child, account), do: own
    own = params(params, marks, held?, account)

    if held? or own != %{} or children != [],
      do: params |> Map.take(@block) |> Map.merge(own) |> Map.put("children", children)
  end

  defp params({tag, params}, marks, held?, account), do: {tag, params(params, marks, held?, account)}

  defp params(%{} = params, marks, held?, account) when not is_struct(params) do
    for {key, value} <- params, {:ok, own} <- [value(value, key, marks, held?, account)], into: %{}, do: {key, own}
  end

  defp params(value, _marks, _held?, _account), do: value

  # Whose a list is says which rows it has. A row nobody has marked came with
  # what the list is in or, in a list that can only be set whole, with the list.
  defp value([row | _] = rows, key, marks, held?, account) when is_map(row) and not is_struct(row) do
    mine? = mine?(marks[[key]], held?, account)
    names = Enum.map(rows, &Ops.row_key(&1, key))
    named? = :none not in names and names == Enum.uniq(names)
    rows = rows(rows, key, marks, if(named?, do: held?, else: mine?), account)
    if mine? or rows != [], do: {:ok, rows}, else: :error
  end

  defp value(value, key, marks, held?, account) do
    below = under(marks, [key])

    cond do
      mine?(marks[[key]], held?, account) -> {:ok, params(value, below, true, account)}
      below == %{} -> :error
      true -> changed(value, key, params(value, below, false, account))
    end
  end

  # The account's leaves in something that is somebody else's
  defp changed(_value, _key, none) when none in [%{}, {:merge, %{}}, {:replace, %{}}], do: :error
  defp changed(%{} = value, key, %{} = own) when not is_struct(value), do: {:ok, Map.merge(which(value, key), own)}
  defp changed({tag, _params}, _key, {tag, _own} = own), do: {:ok, own}
  defp changed(_value, _key, _own), do: :error

  defp rows(rows, key, marks, held?, account) do
    Enum.flat_map(rows, fn row ->
      names = for {[{^key, name} | _], _operations} <- marks, Ops.same_item?(row, name), uniq: true, do: name
      marks = Enum.reduce(names, %{}, &Map.merge(&2, under(marks, [{key, &1}])))
      held? = mine?(marks[[]], held?, account)
      own = params(row, marks, held?, account)
      if held? or own != %{}, do: [Map.merge(which(row, key), own)], else: []
    end)
  end

  # What says which row it is, and what kind
  defp which(row, "refs"), do: row |> name("refs") |> Map.merge(Map.take(row, ["name"]))
  defp which(row, "vars"), do: row |> name("vars") |> Map.merge(Map.take(row, ~w(type label)))
  defp which(%{"type" => type, "data" => _}, "data"), do: %{"type" => type}
  defp which(row, key) when key in ~w(table_rows options gallery_objects block_identifiers), do: name(row, key)
  defp which(_params, _key), do: %{}

  defp name(row, key), do: if(Ops.identity(row, key) == :none, do: %{}, else: Ops.identity_only(row, key))

  # The marks below an address, named from there
  defp under(marks, address) do
    for {part, operations} <- marks || %{},
        is_list(part),
        List.starts_with?(part, address),
        into: %{},
        do: {Enum.drop(part, length(address)), operations}
  end
end

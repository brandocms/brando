defmodule BrandoAdmin.Components.Form.BlockField.OwnWork do
  @moduledoc """
  One account's part of the unsaved work in a block field, for a copy only that
  account gets to see: of what a save left (`of/3`), and of one block or value
  as it is (`of_block/3` and `of_value/4`).

  Whose a part is, is told leaf by leaf (`BlockField.Authors`), not by the op it
  is in: a block one editor added has the text another typed in it.

    * A block or a row the account added is theirs whole, without the leaves
      others have changed last and without what others added in it.
    * In one that somebody else added, the leaves the account changed last are
      theirs. The block or the row comes with what says which one it is and what
      kind, and nothing it holds.
    * A list is theirs when they were the last to change which rows it has. Else
      only the rows they added are.
    * Text several typed in together is the work of each.
    * What is in a ref's data is of the kind it has now, whoever chose that: as
      any other kind it would be lost.
    * A block they removed takes along the ones that were in it, but for those
      that are elsewhere now. A block they moved is where they put it. The new
      block somebody else made for either comes as that and nothing more.

  Pure: `BlockField.Settlement` gives what is left, and applies it.
  """

  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Settlement

  # What says which block it is
  @block ~w(uid type module_id module_origin container_id container_origin fragment_id multi source slot_kind slot_name
            slot_module_set)

  # What says which row of a list it is, and of what kind, beside its name
  # (`Ops.identity/2`)
  @row %{
    "refs" => ~w(name),
    "vars" => ~w(type label),
    "options" => ~w(label),
    "params" => ~w(label type),
    "styles" => ~w(element class),
    "gallery_object_overrides" => ~w(object_id object_type placement)
  }

  @typep mine :: ([Authors.operation()] -> boolean())

  @doc "What of `left` is the work of the account `user_id`, as ops on `rows`, the entry blocks as they are stored."
  @spec of(Settlement.left(), [struct()], term()) :: Settlement.left()
  def of(left, rows, user_id) do
    mine? = fn operations -> Enum.any?(operations, &(&1.author_id == user_id)) end
    stored = Ops.from_entry_blocks(rows)
    moves = moves(left, stored, mine?)
    account = %{marks: marks(left), mine?: mine?, moved: Map.keys(moves), parents: Map.values(moves)}

    {own, _now} =
      Enum.flat_map_reduce(left, stored, fn {op, authors}, now ->
        mine = own_marks(authors, mine?)
        op = without_places(op, Map.keys(authors) -- Map.keys(mine))
        ops = Settlement.attempt("one's own part of an op, #{elem(op, 0)},", [], fn -> ops(op, mine, now, account) end)
        {Enum.map(ops, &{&1, mine}), Enum.reduce(ops, now, fn op, now -> Settlement.put(op, now) end)}
      end)

    own
  end

  @doc """
  What of the new block `params` is an account's, nil when nothing is. `mine?`
  says whether operations are the account's, and `marks` whose the parts of the
  block are. The blocks in it are left out: each has marks of its own.
  """
  @spec of_block(Ops.params(), Authors.marks(), mine()) :: Ops.params() | nil
  def of_block(params, marks, mine?) do
    marks = Authors.from_block(marks)
    # A saved block that comes along with a new one is there by who moved it
    held? = own?(marks[:inserted] || marks[:place], false, mine?)
    own = params |> Map.delete("children") |> params(marks, held?, mine?)
    if held? or own != %{}, do: params |> Map.take(@block) |> Map.merge(own)
  end

  @doc """
  The same of the `value` at `address` in a block: `{:ok, own}`, or `:none`.
  A list whose rows have names goes in and comes out as `{:list, was, rows}`,
  with the rows it had before anybody changed it.
  """
  @spec of_value(term(), [Authors.step()], Authors.marks(), mine()) :: {:ok, term()} | :none
  def of_value(value, address, marks, mine?) do
    marks = Authors.from_block(marks)
    {last, above} = List.pop_at(address, -1)
    came_with = Authors.operations(marks, above)
    marks = under(marks, above)

    case {last, value} do
      {{key, _name}, row} -> with [] <- rows([row], key, marks, false, mine?), do: :none, else: ([row] -> {:ok, row})
      {key, {:list, was, rows}} -> list(was, rows, key, marks, came_with, mine?)
      {key, value} -> with :error <- value(value, key, marks, false, mine?), do: :none
    end
  end

  # Everybody's, by block. A root's fields are named from the block here.
  defp marks(left) do
    for {_op, authors} <- left, {uid, marks} <- authors, reduce: %{} do
      all -> Map.update(all, uid, Authors.from_block(marks), &Map.merge(&1, Authors.from_block(marks)))
    end
  end

  defp own_marks(authors, mine?) do
    for {uid, marks} <- authors,
        mine = Map.filter(marks, fn {_part, operations} -> mine?.(operations) end),
        mine != %{},
        into: %{},
        do: {uid, mine}
  end

  # The saved blocks that go to another parent, and which one: those the account
  # moved, and those that are elsewhere now than in a block it removed
  defp moves(left, stored, mine?) do
    removed =
      for {{:delete, _uid}, authors} <- left,
          uid <- Map.keys(own_marks(authors, mine?)),
          below <- Ops.descendants(stored, uid),
          into: MapSet.new(),
          do: below

    for {{:move_to_parent, uid, parent, _at, _names}, authors} <- left,
        uid in removed or own_marks(authors, mine?) != %{},
        into: %{},
        do: {uid, parent}
  end

  # An order is what everybody made of it. A block the account moved goes after
  # the one it came after among those nobody else moved.
  defp without_places({:reorder, order}, uids), do: {:reorder, order -- uids}
  defp without_places({:reorder_children, parent, order}, uids), do: {:reorder_children, parent, order -- uids}
  defp without_places(op, _uids), do: op

  ## Ops. `authors` has the account's own marks alone.

  defp ops({:insert, uid, at, params}, _authors, _now, account),
    do: for(block <- List.wrap(block(params["block"], account)), do: {:insert, uid, at, %{"block" => block}})

  defp ops({:insert_child, parent, uid, at, params}, _authors, _now, account),
    do: for(block <- List.wrap(block(params, account)), do: {:insert_child, parent, uid, at, block})

  defp ops({:move_to_parent, uid, _parent, _at, _names} = op, _authors, _now, account),
    do: if(uid in account.moved, do: [op], else: [])

  defp ops(_op, authors, _now, _account) when authors == %{}, do: []

  # What somebody else removed is still there, without what the account had
  # removed in it
  defp ops({:delete, uid}, authors, _now, _account),
    do: if(is_map_key(authors, uid), do: [{:delete, uid}], else: for({uid, _marks} <- authors, do: {:delete, uid}))

  defp ops({:reorder, order}, authors, now, _account),
    do: for(order <- order(now.order, order, authors), do: {:reorder, order})

  defp ops({:reorder_children, parent, order}, authors, now, _account),
    do: for(order <- order(Map.get(now.child_order, parent, []), order, authors), do: {:reorder_children, parent, order})

  defp ops({:set_field, uid, path, value, rev}, _authors, _now, account) do
    address = path |> Authors.address() |> without_entry_block()

    case of_value(value, address, account.marks[uid], account.mine?) do
      {:ok, own} -> [{:set_field, uid, path, own, rev}]
      :none -> []
    end
  end

  # Work whose block is gone
  defp ops({:set_fields, _uid, [], _rev} = op, _authors, _now, _account), do: [op]

  defp order(now, asked, authors) do
    order = Settlement.beside(now, asked, Map.keys(authors))
    if order == now, do: [], else: [order]
  end

  defp without_entry_block(["block" | [_ | _] = address]), do: address
  defp without_entry_block(address), do: address

  # A new block, or a saved one that was moved into it, with the ones in it
  defp block(%{"uid" => uid} = params, account) do
    children = for child <- params["children"] || [], own = block(child, account), do: own
    own = of_block(params, Map.get(account.marks, uid, %{}), account.mine?)

    if own || children != [] || uid in account.parents,
      do: params |> Map.take(@block) |> Map.merge(own || %{}) |> Map.put("children", children)
  end

  ## Values. `held?` says whether a part is the account's that nobody has
  ## changed by itself: it came with the block, the row or the value it is in.

  defp own?(nil, held?, _mine?), do: held?
  defp own?(operations, _held?, mine?), do: mine?.(operations)

  # The rows a list had say which ones it has or, when that is somebody else's,
  # where an added one goes. An added row nobody has marked came with what the
  # list is in, or else with the list.
  defp list(was, rows, key, marks, came_with, mine?) do
    list? = own?(marks[[key]], false, mine?)
    held? = if came_with == [], do: list?, else: mine?.(came_with)

    rows =
      Enum.flat_map(rows, fn row ->
        if Enum.any?(was, &Ops.same_row?(&1, row)), do: [row], else: rows([row], key, marks, held?, mine?)
      end)

    cond do
      list? -> {:ok, {:list, was, rows}}
      rows -- was == [] -> :none
      true -> {:ok, {:list, was, Ops.merge_list([], was, rows, key)}}
    end
  end

  defp params({tag, params}, marks, held?, mine?), do: {tag, params(params, marks, held?, mine?)}

  defp params(%{} = params, marks, held?, mine?) when not is_struct(params) do
    for {key, value} <- params, {:ok, own} <- [value(value, key, marks, held?, mine?)], into: %{}, do: {key, own}
  end

  defp params(value, _marks, _held?, _mine?), do: value

  # Whose a list is says which rows it has. A row nobody has marked came with
  # what the list is in or, in a list that can only be set whole, with the list.
  defp value([row | _] = rows, key, marks, held?, mine?) when is_map(row) and not is_struct(row) do
    list? = own?(marks[[key]], held?, mine?)
    names = Enum.map(rows, &Ops.row_key(&1, key))
    named? = :none not in names and names == Enum.uniq(names)
    rows = rows(rows, key, marks, if(named?, do: held?, else: list?), mine?)
    if list? or rows != [], do: {:ok, rows}, else: :error
  end

  defp value(value, key, marks, held?, mine?) do
    below = under(marks, [key])

    cond do
      own?(marks[[key]], held?, mine?) -> {:ok, value |> params(below, true, mine?) |> with_kind(value, key)}
      below == %{} -> :error
      true -> changed(value, key, params(value, below, false, mine?))
    end
  end

  # The account's leaves in something that is somebody else's
  defp changed(_value, _key, none) when none in [%{}, {:merge, %{}}, {:replace, %{}}], do: :error
  defp changed(%{} = value, key, %{} = own) when not is_struct(value), do: {:ok, with_kind(own, value, key)}
  defp changed({tag, _params}, _key, {tag, _own} = own), do: {:ok, own}
  defp changed(_value, _key, _own), do: :error

  defp with_kind(own, %{"type" => type, "data" => _}, "data"), do: Map.merge(%{"type" => type, "data" => %{}}, own)
  defp with_kind(own, _value, _key), do: own

  defp rows(rows, key, marks, held?, mine?) do
    Enum.flat_map(rows, fn row ->
      names = for {[{^key, name} | _], _operations} <- marks, Ops.same_item?(row, name), uniq: true, do: name
      marks = Enum.reduce(names, %{}, &Map.merge(&2, under(marks, [{key, &1}])))
      held? = own?(marks[[]], held?, mine?)
      own = params(row, marks, held?, mine?)
      if held? or own != %{}, do: [row |> which(key) |> Map.merge(own)], else: []
    end)
  end

  defp which(row, key) do
    name = if Ops.identity(row, key) == :none, do: %{}, else: Ops.identity_only(row, key)
    kind = if key == "refs", do: %{"data" => with_kind(%{}, row["data"], "data")}, else: %{}
    row |> Map.take(Map.get(@row, key, [])) |> Map.merge(name) |> Map.merge(kind)
  end

  # The marks below an address, named from there
  defp under(marks, address) do
    for {part, operations} <- marks,
        is_list(part),
        List.starts_with?(part, address),
        into: %{},
        do: {Enum.drop(part, length(address)), operations}
  end
end

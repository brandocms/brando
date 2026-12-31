defmodule BrandoAdmin.Components.Form.BlockField.OwnWork do
  @moduledoc """
  One account's part of a block somebody added or of a value several have changed,
  for a copy only that account gets to see (`BlockField.Recovery`).

  Whose a part is, is told leaf by leaf (`BlockField.Authors`): a block one editor
  added has the text another typed in it.

    * What the account added is theirs whole, without the leaves others have changed
      last and without what others added in it.
    * In a row that somebody else added, the leaves the account changed last are
      theirs. The row comes with what says which one it is and what kind, and nothing
      it holds.
    * A list is theirs when they were the last to change which rows it has. Else
      only the rows they added are.
    * Text several typed in together is the work of each.
    * What is in a ref's data is of the kind it has now, whoever chose that: as
      any other kind it would be lost.
  """

  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops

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

  @doc """
  What of the new block `params` is the work of the account `user_id`, who added it. The
  `marks` name its parts from the block (`Authors.from_block/1`).
  """
  @spec block(map(), Authors.marks(), term()) :: map()
  def block(params, marks, user_id) do
    params |> Map.take(@block) |> Map.merge(params(params, marks, true, mine?(user_id)))
  end

  @doc """
  What of a `value` at `address` in its block is theirs. A list comes with the rows it
  had (`{:list, was, rows}`).
  """
  @spec value(term(), [Authors.step()], Authors.marks(), term()) :: {:ok, term()} | :error
  def value(value, address, marks, user_id) do
    {key, above} = List.pop_at(address, -1)
    mine? = mine?(user_id)
    came_with = Authors.operations(marks, above)
    marks = under(marks, above)

    case value do
      {:list, was, rows} -> list(was, rows, key, marks, came_with, mine?)
      value -> value(value, key, marks, false, mine?)
    end
  end

  defp mine?(user_id), do: fn operations -> Enum.any?(operations, &(&1.author_id == user_id)) end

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

    # A new picture has no name but what it shows
    names = for row <- was, name = Ops.row_key(row, key), name != :none, do: name

    rows =
      Enum.flat_map(rows, fn row ->
        had? = Ops.row_key(row, key) in names or Enum.any?(was, &Ops.same_row?(&1, row))
        if had?, do: [row], else: rows([row], key, marks, held?, mine?)
      end)

    if list? or rows -- was != [], do: {:ok, {:list, was, rows}}, else: :error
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
    Enum.flat_map(Enum.with_index(rows), fn {row, index} ->
      names = for {[{^key, name} | _], _operations} <- marks, Ops.item_index(rows, name) == index, uniq: true, do: name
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

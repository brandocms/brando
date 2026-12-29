defmodule BrandoAdmin.Components.Form.BlockField.Authors do
  @moduledoc """
  Who last changed each part of a block, and with which operation: what
  `BlockField.Ops` keeps in `authors`, one map per block.

  A key is the part, a value the operations it holds, newest first:

    * `:inserted` — the block is new. Every field of it without a key of its
      own came with this operation.
    * `:removed` — a saved block somebody took out.
    * `:place` — somebody moved the block, among its siblings or to another
      parent.
    * an address — a field, as a list of the steps to it in the block's diff
      (`address/1`). A row is named by what identifies it, never by its index.
      An address that ends in a row is a row somebody added, with every field
      that has no key of its own. One that ends in a list is the list's order
      and which rows it has.

  A new value replaces the operations of the one before it. Text merged by the
  edit session (`{:merged, operation}`) is the work of everyone who has typed
  in it since the last save, so there the operation joins them.

  An operation without an author is one no editor made: a pending translation
  that was loaded.
  """

  @type operation :: %{author_id: term(), form: atom() | nil, id: term()}
  @type by :: operation() | {:merged, operation()} | nil
  @type step :: String.t() | {String.t(), {String.t(), String.t()}}
  @type part :: :inserted | :removed | :place | [step()]
  @type marks :: %{optional(part()) => [operation()]}

  @doc "The operation `id` of an editor, or of nobody."
  @spec operation(term(), atom() | nil, term()) :: operation()
  def operation(author_id, form, id), do: %{author_id: author_id, form: form, id: id}

  @doc """
  The steps to a field of an op's path (`Ops.field_path/0`), without the
  identities and defaults the path carries for a diff that lacks the field.
  """
  @spec address([term()]) :: [step()]
  def address(path) do
    Enum.map(path, fn
      {:at, key, {name, value}, _names} -> {key, {name, to_string(value)}}
      {:map, key, _default} -> key
      {:merge, key} -> key
      key -> key
    end)
  end

  @doc "`marks` after `by` set `part`, and with it everything under it."
  @spec put(marks(), part(), by()) :: marks()
  def put(marks, _part, nil), do: marks
  def put(marks, part, {:merged, operation}), do: Map.update(marks, part, [operation], &join(&1, operation))
  def put(marks, part, operation) when is_atom(part), do: Map.put(marks, part, [operation])
  def put(marks, part, operation), do: marks |> drop_under(part) |> Map.put(part, [operation])

  @doc "`marks` after `by` changed the order or the rows of the list at `address`: its rows keep their own."
  @spec put_list(marks(), [step()], by()) :: marks()
  def put_list(marks, _address, nil), do: marks
  def put_list(marks, address, {:merged, operation}), do: put_list(marks, address, operation)
  def put_list(marks, address, operation), do: Map.put(marks, address, [operation])

  @doc "`marks` without `address` and what is under it."
  @spec drop(marks(), [step()]) :: marks()
  def drop(marks, address), do: marks |> drop_under(address) |> Map.delete(address)

  defp drop_under(marks, address), do: Map.reject(marks, fn {part, _} -> under?(part, address) end)

  @doc "Whether `part` is a field below `address`."
  @spec under?(part(), [step()]) :: boolean()
  def under?(part, address), do: is_list(part) and part != address and List.starts_with?(part, address)

  # One author's latest operation says all of theirs
  defp join(operations, operation), do: [operation | Enum.reject(operations, &(&1.author_id == operation.author_id))]

  @doc "The operations of a part, newest first: its own, or those of the added row or new block it came with."
  @spec operations(marks(), part()) :: [operation()]
  def operations(marks, part) when is_atom(part), do: Map.get(marks, part, [])

  def operations(marks, address) do
    address
    |> length()
    |> Range.new(1, -1)
    |> Enum.find_value(fn
      n when n == length(address) -> marks[address]
      n -> if added_row?(marks, Enum.take(address, n)), do: marks[Enum.take(address, n)]
    end) || Map.get(marks, :inserted, [])
  end

  defp added_row?(marks, address), do: is_tuple(List.last(address)) and is_map_key(marks, address)

  @doc "`marks` with fields named from the block: a root's diff has it in its entry block's."
  @spec from_block(marks()) :: marks()
  def from_block(marks) do
    for {part, operations} <- marks, part = without_entry_block(part), into: %{}, do: {part, operations}
  end

  defp without_entry_block(["block" | [_ | _] = address]), do: address
  defp without_entry_block(part), do: part

  @doc "`marks` of a block as a root's: its fields are in the entry block's `block`."
  @spec from_entry_block(marks()) :: marks()
  def from_entry_block(marks),
    do: Map.new(marks, fn {part, operations} -> {if(is_list(part), do: ["block" | part], else: part), operations} end)

  @doc "The accounts behind `marks`, without the operations no editor made."
  @spec accounts(marks()) :: MapSet.t()
  def accounts(marks) do
    for {_part, operations} <- marks, %{author_id: id} when not is_nil(id) <- operations, into: MapSet.new(), do: id
  end

  @doc "`marks` with every row named by `name`, a function of the list's key and the row's identity."
  @spec rename(marks(), ([step()], String.t(), {String.t(), String.t()} -> {String.t(), String.t()})) :: marks()
  def rename(marks, name) do
    Map.new(marks, fn
      {part, operations} when is_atom(part) -> {part, operations}
      {address, operations} -> {rename_address(address, name), operations}
    end)
  end

  defp rename_address(address, name) do
    address
    |> Enum.reduce([], fn
      {key, identity}, above -> [{key, name.(Enum.reverse(above), key, identity)} | above]
      key, above -> [key | above]
    end)
    |> Enum.reverse()
  end
end

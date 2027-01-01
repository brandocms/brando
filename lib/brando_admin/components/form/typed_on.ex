defmodule BrandoAdmin.Components.Form.TypedOn do
  @moduledoc """
  Which pending version of a synchronized translation its unsaved texts were typed on, for the
  save (`Brando.Translations.target_saved/3`): whoever typed one has seen what the source had in
  that version, and not what it has got since. The edit session keeps it with each operation,
  so it makes no difference who saves, or when they opened the page.
  """
  import Brando.EditSession.RowKey

  alias Brando.EditSession.Entry
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.TextFill
  alias BrandoAdmin.Components.Form.EntryRows
  alias Ecto.Changeset

  @doc """
  The version by path, of the work `items` with a text that somebody has typed in. `nil` is an
  earlier one. `operations` are those of the entry's fields and rows that the save has
  collected: what the form has heard of can be older.
  """
  @spec versions(Phoenix.LiveView.Socket.t(), [map()], map()) :: %{optional(String.t()) => integer() | nil}
  def versions(socket, items, operations) do
    texts = for %{kind: kind} = item when kind in [:translate, :review] <- items, do: item
    blocks = if Enum.any?(texts, &match?({:block, _, _, _}, &1.target)), do: blocks(socket.assigns), else: []

    for %{path: path, target: target} <- texts,
        %{author_id: author} = operation when author != nil <- [
          operation(target, path, {socket, operations, blocks})
        ],
        into: %{},
        do: {path, operation[:version]}
  end

  # The blocks of each field as the save has them, and who has done what in them
  defp blocks(%{collected_blocks: collected, block_changesets: changesets}) do
    for {name, %{ops: ops}} <- collected,
        do: {"entry_#{name}/", ops, Enum.map(changesets[name] || [], &Changeset.apply_changes(&1).block)}
  end

  defp operation({:field, field}, _path, {_socket, operations, _blocks}) do
    Enum.find_value(operations, fn {key, held} ->
      not is_row_key(key) and to_string(Entry.parent(key)) == field and unsaved(held)
    end)
  end

  defp operation({:row, list, name, column}, _path, {socket, operations, _blocks}),
    do: unsaved(operations[EntryRows.leaf(socket, list, name, column)])

  defp operation({:block, uid, _module, text}, path, {_socket, _operations, blocks}) do
    with {_field, ops, roots} <- Enum.find(blocks, &String.starts_with?(path, elem(&1, 0))),
         %{} = block <- Enum.find_value(roots, &TextFill.find_block(&1, uid)),
         {:ok, address} <- TextFill.address(block, text) do
      ops |> Ops.marks(uid) |> Authors.from_block() |> Authors.operations(address) |> List.first()
    else
      _ -> nil
    end
  end

  defp unsaved(%{pending?: true, operation: operation}), do: operation
  defp unsaved(_held), do: nil
end

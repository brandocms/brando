defmodule BrandoAdmin.Components.Form.TypedOn do
  @moduledoc """
  Which pending version of a synchronized translation its unsaved texts were typed on, for the
  save (`Brando.Translations.target_saved/3`): whoever typed one has seen what the source had in
  that version, and not what it has got since. The edit session keeps it with each operation,
  so it makes no difference who saves, or when they opened the page.
  """
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.TextFill
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.SharedText
  alias Ecto.Changeset

  @doc "The version by path, of the work `items` with a text that somebody has typed in. `nil` is an earlier one."
  @spec versions(Phoenix.LiveView.Socket.t(), [map()]) :: %{optional(String.t()) => integer() | nil}
  def versions(socket, items) do
    for %{kind: kind, path: path, target: target} <- items,
        kind in [:translate, :review],
        %{author_id: author} = operation when author != nil <- [operation(socket, path, target)],
        into: %{},
        do: {path, operation[:version]}
  end

  defp operation(socket, _path, {:field, field}), do: SharedText.operation(socket, field)
  defp operation(socket, _path, {:row, subform, name, field}), do: EntryRows.operation(socket, subform, name, field)

  defp operation(%{assigns: assigns}, "entry_" <> path, {:block, uid, _module, text}) do
    name = Enum.find(Map.keys(assigns.collected_blocks), &String.starts_with?(path, "#{&1}/"))

    with %{ops: ops} <- assigns.collected_blocks[name],
         roots = Enum.map(assigns.block_changesets[name], &Changeset.apply_changes/1),
         %{} = block <- Enum.find_value(roots, &TextFill.find_block(&1.block, uid)),
         {:ok, address} <- TextFill.address(block, text) do
      ops |> Ops.marks(uid) |> Authors.from_block() |> Authors.operations(address) |> List.first()
    else
      _ -> nil
    end
  end
end

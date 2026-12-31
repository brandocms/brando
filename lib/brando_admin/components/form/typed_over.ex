defmodule BrandoAdmin.Components.Form.TypedOver do
  @moduledoc """
  What this editor typed where a colleague's change stays (`Drafts.keep_apart/2`,
  `Drafts.keep_late/2`), as the notice above the form tells of it: for each edit of
  the draft what it is called, whose the last change there is, and where to go for it.
  There is nothing to tell of an edit once both have come to the same, or this editor
  has changed it again. The form knows its fields and rows, and a block field its
  blocks (`in_blocks/4`).
  """
  use Gettext, backend: Brando.Gettext

  alias Brando.Translations.Labels
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.UnsavedRows

  @typedoc """
  `:by` is an account, and nil when it isn't known, or is of several. `:place` is where
  a block is, as the review of a draft says it.
  """
  @type item :: %{
          address: [String.t()],
          label: String.t(),
          place: String.t() | nil,
          by: term(),
          to: %{uid: String.t()} | %{name: String.t(), row: String.t() | nil}
        }

  @doc "What a page calls the edit at `address`."
  def key(address), do: Enum.join(address, "/")

  @doc "The edits in the entry's fields and rows."
  @spec in_fields(Phoenix.LiveView.Socket.t(), [map()]) :: [item()]
  def in_fields(%{assigns: %{schema: schema, form_blueprint: blueprint, current_user: user}} = socket, edits) do
    labels = Labels.field_labels(schema, blueprint)

    for %{address: [first | _] = address, value: value} <- edits,
        first not in ["blocks", "working_copy"],
        module = if(first == "rows", do: EntryRows, else: SharedText),
        first != "rows" or (match?(["rows", "leaf" | _], address) and EntryRows.register(socket, address) != nil),
        {by} <- [{module.author(socket, address)}],
        by != user.id and not module.holds?(socket, address, typed(address, value)),
        do: %{address: address, label: label(socket, address, labels), place: nil, by: by, to: input(socket, address)}
  end

  # A language's value is one further in
  defp typed(address, value) do
    [value] = Map.values(value)
    {_rows, column} = column(address)
    if match?([_column, _language], column), do: value |> Map.values() |> hd(), else: value
  end

  # The lists and rows an address is in, and its input there
  defp column(["rows", "leaf" | path]), do: Enum.split(path, if(rem(length(path), 2) == 1, do: -1, else: -2))
  defp column(address), do: {[], address}

  defp label(socket, ["rows" | _] = address, _labels), do: UnsavedRows.title(socket, address)
  defp label(_socket, [field], labels), do: field_label(labels, field)
  defp label(_socket, [field, language], labels), do: "#{field_label(labels, field)} · #{String.upcase(language)}"

  defp field_label(labels, field), do: labels[field] || Phoenix.Naming.humanize(field)

  # Its name, but for where its rows are among the others, and the row
  defp input(%{assigns: %{singular: singular}}, address) do
    {rows, column} = column(address)
    lists = rows |> Enum.take_every(2) |> Enum.map_join(&"[#{&1}][]")
    %{name: "#{singular}#{lists}#{Enum.map_join(column, &"[#{&1}]")}", row: List.last(rows)}
  end

  @doc "The edits in the blocks of one field, `values` by uid, on its `rows` as `now` has them."
  @spec in_blocks(%{optional(Ops.uid()) => map()}, [struct()], Ops.t(), term()) :: [item()]
  def in_blocks(values, rows, %Ops{} = now, user_id) do
    left = Recovery.left_of(values, rows, now, nil)
    shown = Recovery.shown(now, rows, Map.keys(left))

    for {uid, value} <- left,
        at = for(field <- value["fields"] || [], do: Recovery.load_address(field["at"])),
        authors = now |> Ops.marks(uid) |> Authors.from_block() |> authors(at),
        authors == [] or Enum.any?(authors, &(user_id not in &1)) do
      others = authors |> List.flatten() |> Enum.uniq() |> List.delete(user_id)
      by = if match?([_], others), do: hd(others)
      label = block_label(values[uid], at, shown[uid])
      %{address: uid, label: label, place: place(now, uid), by: by, to: %{uid: uid}}
    end
  end

  defp place(now, uid) do
    index = Enum.find_index(now.order, &(&1 == Ops.root_of(now, uid)))
    index && gettext("Block %{number}", number: index + 1)
  end

  # Who has changed each part, or anything in the block when it is all of that
  defp authors(marks, []), do: for({_part, operations} <- marks, do: Enum.map(operations, & &1.author_id))

  defp authors(marks, at) do
    for part <- at do
      for {address, operations} <- marks,
          is_list(address) and (List.starts_with?(address, part) or List.starts_with?(part, address)),
          %{author_id: id} <- operations,
          uniq: true,
          do: id
    end
  end

  defp block_label(value, at, shown) do
    module = DraftPreview.module_name(value["module"] || %{}) || gettext("Block")
    part = if match?([_], at), do: part_label(hd(at), shown)
    Enum.join([module | List.wrap(part)], " › ")
  end

  defp part_label([{key, _name} = row | _below], shown) do
    case Ops.fetch_part(shown || %{}, [row]) do
      {:ok, row} -> DraftPreview.row_name(key, row)
      :error -> nil
    end
  end

  defp part_label([key | _below], _shown), do: Phoenix.Naming.humanize(key)
end

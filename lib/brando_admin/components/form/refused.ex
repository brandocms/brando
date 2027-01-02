defmodule BrandoAdmin.Components.Form.Refused do
  @moduledoc """
  What of a form can't be saved, or shown in the live preview, in words for the alert that
  says so (`Form.push_errors/5`): what it is, in which block, what is wrong with it, and
  which colleague changed it. That the edit session knows, of what isn't saved.
  """
  use Gettext, backend: Brando.Gettext

  import BrandoAdmin.Alert, only: [escape: 1]

  alias Brando.Blueprint.ErrorTranslator
  alias Brando.Villain.Blocks.HtmlBlock
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.Drafts
  alias BrandoAdmin.Components.Form.Input.Blocks.HtmlParams
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.TypedOver
  alias Ecto.Changeset

  @type item :: %{html: String.t(), theirs: String.t() | nil}

  @doc """
  Each thing that is wrong in the fields `keys` of `form` and in its blocks. `:theirs` is for
  what a colleague who is here did and hasn't saved: the ID of the field or block in the page.
  """
  @spec items(Phoenix.LiveView.Socket.t(), Changeset.t(), struct(), [atom()]) :: [item()]
  def items(socket, %Changeset{} = changeset, form, keys),
    do: in_fields(socket, changeset, form, keys) ++ in_blocks(socket, changeset, form)

  defp in_fields(socket, changeset, form, keys) do
    for key <- keys,
        own = %{changeset | errors: Keyword.take(changeset.errors, [key]), changes: fields(changeset, form, key)},
        {label, wrong} <- ErrorTranslator.describe(own, form, &wrong/1) do
      address = [to_string(key)]
      by = if SharedText.changed_by_another?(socket, address), do: SharedText.author(socket, address)
      item(socket, bold(label), wrong, by, "#{socket.assigns.singular}_#{key}-field-wrapper")
    end
  end

  # The blocks are told of by themselves
  defp fields(%{changes: changes}, form, key),
    do: if(Enum.any?(form.blocks, &(:"entry_#{&1.name}" == key)), do: %{}, else: Map.take(changes, [key]))

  defp in_blocks(socket, changeset, form) do
    for {name, blocks} <- blocks(changeset, form),
        state <- [SharedText.block_state(socket, name)],
        {uid, block} <- blocks,
        {label, wrong} <- in_part(block, nil) do
      what = in_block(label, block, state && TypedOver.place(state, uid))
      item(socket, what, wrong, author(state, uid), "base-block-#{uid}")
    end
  end

  @doc "The blocks that are refused, with their changesets, by block field."
  @spec blocks(Changeset.t(), struct()) :: [{atom(), [{Ops.uid(), Changeset.t()}]}]
  def blocks(changeset, form) do
    for %{name: name} <- form.blocks,
        blocks = changeset |> Changeset.get_change(:"entry_#{name}", []) |> Enum.flat_map(&refused/1),
        blocks != [],
        do: {name, blocks}
  end

  defp refused(%Changeset{valid?: true}), do: []
  defp refused(%Changeset{changes: %{block: %Changeset{} = block}}), do: refused(block)

  defp refused(%Changeset{changes: changes} = block),
    do: [{Changeset.get_field(block, :uid), block} | changes |> Map.get(:children, []) |> Enum.flat_map(&refused/1)]

  # What is wrong in a block, or in a part of it called `name`, but for the blocks in it
  defp in_part(%Changeset{data: %HtmlBlock.Data{}} = data, name) do
    values = data |> Changeset.apply_changes() |> HtmlParams.wrong()
    values ++ in_changes(%{data | errors: Keyword.delete(data.errors, :values)}, name)
  end

  defp in_part(part, name), do: in_changes(part, name)

  defp in_changes(%Changeset{changes: changes, errors: errors}, name) do
    own =
      Enum.flat_map(errors, fn
        {:data, {_message, [{:keys, _}, {:validation, :html_params}]}} -> HtmlParams.wrong(changes.data.data)
        {field, error} -> [{name || DraftPreview.row_name(to_string(field), %{}), wrong(error)}]
      end)

    own ++
      for {key, parts} <- Map.delete(changes, :children),
          %Changeset{valid?: false} = part <- List.wrap(parts),
          found <- in_part(part, part_name(key, part) || name),
          do: found
  end

  defp part_name(key, part) when key in [:vars, :refs] do
    row = Map.new([:key, :name, :label], &{to_string(&1), Changeset.get_field(part, &1)})
    DraftPreview.row_name(to_string(key), row)
  end

  defp part_name(:params, part), do: Changeset.get_field(part, :label) || Changeset.get_field(part, :key)
  defp part_name(_key, _part), do: nil

  defp in_block(label, block, place) do
    origin = to_string(Changeset.get_field(block, :module_origin))
    module = %{"module_id" => Changeset.get_field(block, :module_id), "module_origin" => origin}
    name = escape(DraftPreview.module_name(module) || gettext("Block"))

    if place,
      do: gettext("%{what} in “%{block}” (%{place})", what: bold(label), block: name, place: String.downcase(place)),
      else: gettext("%{what} in “%{block}”", what: bold(label), block: name)
  end

  # The one account that has unsaved work in the block
  defp author(nil, _uid), do: nil

  defp author(state, uid) do
    case state |> Ops.marks(uid) |> Authors.accounts() |> Enum.to_list() do
      [id] -> id
      _ -> nil
    end
  end

  defp item(%{assigns: %{current_user: %{id: me}}} = socket, what, wrong, by, place) do
    name = if by != me, do: Drafts.name(socket, by)
    %{html: sentence(what, wrong, name), theirs: name && place}
  end

  defp sentence(what, wrong, name) do
    case {wrong == empty(), name} do
      {true, nil} ->
        gettext("%{what} is empty.", what: what)

      {true, name} ->
        gettext("%{what} is empty: %{name} emptied it.", what: what, name: escape(name))

      {false, nil} ->
        "#{what}: #{escape(wrong)}"

      {false, name} ->
        gettext("%{what}: %{wrong} (last changed by %{name})", what: what, wrong: escape(wrong), name: escape(name))
    end
  end

  defp wrong({_message, opts} = error),
    do: if(opts[:validation] == :required, do: empty(), else: Primitives.translate_error(error))

  defp empty, do: gettext("is empty")

  defp bold(text), do: "<b>#{escape(text)}</b>"
end

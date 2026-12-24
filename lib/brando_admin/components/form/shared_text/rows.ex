defmodule BrandoAdmin.Components.Form.SharedText.Rows do
  @moduledoc """
  Text in a subform travels by the same row key as uploads and recovery.
  The submitted index is useful only for finding the row on this form.
  Both receiving a change and overlaying a stale submit match by key.
  """

  alias Brando.Authorization.Boundary
  alias Brando.Blueprint.Forms.Input
  alias Brando.Blueprint.Forms.Subform
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.LockedFields
  alias Ecto.Changeset

  def resolve(source, member, [parent | path]) do
    with %Subform{name: field} = subform <- subforms(member)[parent],
         entries = SubformHelpers.current_entries(source, field),
         {%Changeset{} = row, name} <- locate(entries, path),
         key when is_binary(key) <- SubformHelpers.row_key(row),
         1 <- Enum.count(List.wrap(entries), &(SubformHelpers.row_key(&1) == key)),
         {leaf, kind} <- input(subform, row, name, member.user) do
      {:ok, {:entry, {field, key, leaf}}, kind, Changeset.get_field(row, leaf), nil}
    else
      _ -> :error
    end
  end

  def resolve(_, _, _), do: :error

  defp locate(%Changeset{} = row, [name]), do: {row, name}

  defp locate(entries, [index, name]) when is_list(entries) do
    case Integer.parse(index) do
      {i, ""} when i >= 0 -> {Enum.at(entries, i), name}
      _ -> :error
    end
  end

  defp locate(_, _), do: :error

  defp subforms(%{entry: %schema{}, form: form, user: user}) do
    locked = LockedFields.keys(schema, form, Boundary.superuser?(user))

    for tab <- form.tabs,
        group <- tab.fields,
        %Subform{name: field} = subform <- group.fields,
        field not in locked,
        schema.__schema__(:embed, field) || match?(%Ecto.Association.Has{}, schema.__schema__(:association, field)),
        into: %{},
        do: {to_string(field), subform}
  end

  defp input(%Subform{component: :vars}, %{data: %Brando.Content.Var{} = var}, "value", _) do
    case {var.placement, var.type} do
      {:hidden, _} -> nil
      {_, :rich_text} -> {:value, :rich}
      {_, type} when type in [:text, :string] -> {:value, :plain}
      _ -> nil
    end
  end

  defp input(subform, %{data: %schema{}}, name, user) do
    Enum.find_value(subform.sub_fields, fn
      %Input{name: leaf, type: type} = input when type in [:text, :textarea, :email, :url, :phone, :slug, :rich_text] ->
        if to_string(leaf) == name and schema.__schema__(:type, leaf) == :string and
             !input.opts[:hidden] and not LockedFields.locked_input?(input, Boundary.superuser?(user)),
           do: {leaf, if(type == :rich_text, do: :rich, else: :plain)}

      _ ->
        nil
    end)
  end

  def permitted(source, member, {field, key, leaf}) do
    with %Subform{} = subform <- subforms(member)[to_string(field)],
         entries = SubformHelpers.current_entries(source, field),
         [row] <- Enum.filter(List.wrap(entries), &(SubformHelpers.row_key(&1) == key)),
         {^leaf, _} <- input(subform, row, to_string(leaf), member.user) do
      true
    else
      _ -> false
    end
  end

  def changes(source, edits) do
    for {field, changes} <- Enum.group_by(edits, fn {{field, _, _}, _} -> field end) do
      rows = SubformHelpers.current_entries(source, field)
      updated = Enum.map(List.wrap(rows), &update_row(&1, changes))
      %{field: field, value: if(is_list(rows), do: updated, else: hd(updated)), rows?: true}
    end
  end

  defp update_row(row, changes) do
    key = SubformHelpers.row_key(row)

    for {{_, ^key, leaf}, value} <- changes, reduce: row do
      row ->
        row = Changeset.put_change(row, leaf, value)
        if row.params, do: %{row | params: Map.put(row.params, to_string(leaf), value)}, else: row
    end
  end

  def overlay({{field, key, leaf}, value}, params) do
    parent = to_string(field)

    update = fn row ->
      if param_key(row) == key, do: Map.put(row, to_string(leaf), value), else: row
    end

    case params[parent] do
      %{} = row when is_map_key(row, "id") or is_map_key(row, "_key") -> Map.put(params, parent, update.(row))
      %{} = rows -> Map.put(params, parent, Map.new(rows, fn {i, row} -> {i, update.(row)} end))
      rows when is_list(rows) -> Map.put(params, parent, Enum.map(rows, update))
      _ -> params
    end
  end

  defp param_key(%{"id" => id}) when is_integer(id) or (is_binary(id) and id != ""), do: "id-#{id}"
  defp param_key(%{"_key" => "new-" <> _ = key}), do: key
  defp param_key(_), do: nil
end

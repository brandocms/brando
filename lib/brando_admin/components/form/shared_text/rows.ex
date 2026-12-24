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

  def resolve(socket, member, [parent | path]) do
    source = socket.assigns.form.source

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

  # A bound leaf follows the session's promotion even before the form's
  # save notice. A first bind while the save is held uses the notice.
  def session_key(socket, member, {field, key, leaf} = local) do
    case binding(member, local) do
      {_, saved} when saved != local -> saved
      _ -> {field, Map.get(held_keys(socket, field), key, key), leaf}
    end
  end

  def local_key(socket, member, {field, id, leaf} = saved) do
    key =
      Enum.find_value(member[:temporary] || %{}, fn
        {{^field, key, ^leaf}, {_, ^saved}} -> key
        _ -> nil
      end) || Enum.find_value(held_keys(socket, field), id, fn {key, value} -> if value == id, do: key end)

    {field, key, leaf}
  end

  def binding(member, local), do: Map.get(member[:temporary] || %{}, local)

  def promote(bindings, moved) do
    Map.new(bindings, fn {local, {name, _} = binding} ->
      case moved[local] do
        {^name, _} = promoted -> {local, promoted}
        _ -> {local, binding}
      end
    end)
  end

  defp held_keys(socket, field), do: get_in(socket.assigns, [:held_remote, field, :keys]) || %{}

  def current_bindings(source, bindings) do
    rows =
      Enum.reduce(bindings, %{}, fn {{field, _, _}, _}, acc ->
        Map.put_new_lazy(acc, field, fn -> keyed_rows(source, field) end)
      end)

    Map.filter(bindings, fn {{field, key, _}, _} -> match?([_], rows[field][key]) end)
  end

  # A submitted row reusing a removed key isn't the row a peer's save
  # promoted. Give it a fresh key before the cast, including while the
  # original save is held until blur.
  def fresh_keys(params, edits) do
    for {field, %{removed: removed}} <- edits,
        Enum.any?(removed, &SubformHelpers.new_key?/1),
        name = Atom.to_string(field),
        is_map(params[name]),
        reduce: params do
      params ->
        rows = Map.new(params[name], fn {index, row} -> {index, fresh_key(row, removed)} end)
        Map.put(params, name, rows)
    end
  end

  defp fresh_key(%{"_key" => "new-" <> _ = key} = row, removed) do
    if MapSet.member?(removed, key), do: Map.put(row, "_key", SubformHelpers.generate_row_key()), else: row
  end

  defp fresh_key(row, _), do: row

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

  # A restore or translation can change a has_many row even though
  # ordinary field sync never ships that relation. Compare the leaves on
  # matching rows only. A move must not reset another editor's binding.
  # Keep nil values in the comprehension when a restore clears a field.
  def replacements(socket, source, member, mode) do
    previous = socket.assigns.form.source

    for {_, %{name: field} = subform} <- subforms(member),
        previous.changes[field] != source.changes[field] or Map.get(previous.data, field) != Map.get(source.data, field),
        before = keyed_rows(previous, field),
        {key, [row]} <- keyed_rows(source, field),
        leaf <- leaves(subform),
        value <- [Changeset.get_field(row, leaf)],
        replaced?(before[key], key, leaf, value, mode),
        {^leaf, _} <- [input(subform, row, to_string(leaf), member.user)],
        into: %{},
        do: {session_key(socket, member, {field, key, leaf}), value}
  end

  # A local removal hides a persisted row from current_entries, but its
  # shared roots survive until save. Only a restore brings those roots back.
  defp replaced?([old], _, leaf, value, _), do: value != Changeset.get_field(old, leaf)
  defp replaced?(nil, "id-" <> _, _, _, :restore), do: true
  defp replaced?(_, _, _, _, _), do: false

  defp keyed_rows(source, field) do
    source
    |> SubformHelpers.current_entries(field)
    |> List.wrap()
    |> Enum.group_by(&SubformHelpers.row_key/1)
    |> Map.delete(nil)
  end

  defp leaves(%Subform{component: :vars}), do: [:value]
  defp leaves(subform), do: for(%Input{name: name} <- subform.sub_fields, do: name)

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

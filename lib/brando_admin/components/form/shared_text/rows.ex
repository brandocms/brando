defmodule BrandoAdmin.Components.Form.SharedText.Rows do
  @moduledoc """
  Text in a subform travels by the same row key as uploads and recovery.
  The submitted index is useful only for finding the row on this form.
  Both receiving a change and overlaying a stale submit match by key.
  """

  alias Brando.Blueprint.Forms.Input
  alias Brando.Blueprint.Forms.Subform
  alias Brando.Blueprint.Sensitive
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
         {leaf, kind} <- input(subform, row, name, member.access.superuser?) do
      {:ok, {:entry, {field, key, leaf}}, kind, Changeset.get_field(row, leaf), nil}
    else
      _ -> :error
    end
  end

  def resolve(_, _, _), do: :error

  # Compare the raw rows, without wrapping stored embeds in changesets
  # on every patch. Ambiguous keys cannot identify shared text.
  def keys(%Changeset{data: %schema{} = data, changes: changes}) do
    for field <- lists(schema),
        rows = Map.get(changes, field, Map.get(data, field)) || [],
        {key, 1} <- rows |> Enum.reject(&removed?/1) |> Enum.frequencies_by(&SubformHelpers.row_key/1),
        is_binary(key),
        into: MapSet.new(),
        do: {field, key}
  end

  defp removed?(%Changeset{action: action}), do: action in [:replace, :delete]
  defp removed?(_), do: false

  defp lists(schema) do
    for field <- schema.__schema__(:embeds),
        %{cardinality: :many} <- [schema.__schema__(:embed, field)],
        do: field
  end

  # Use the same IDs Ecto would generate inside the write, but make
  # them known before a committed row can be read by another editor.
  def assign_ids(%Changeset{data: %schema{}, changes: changes} = source) do
    for field <- lists(schema),
        rows when is_list(rows) <- [changes[field]],
        reduce: {source, %{}} do
      {source, keys} ->
        {rows, ids} = Enum.map_reduce(rows, %{}, &assign_id/2)
        if ids == %{}, do: {source, keys}, else: {put_in(source.changes[field], rows), Map.put(keys, field, ids)}
    end
  end

  defp assign_id(%Changeset{action: :insert, data: %schema{id: nil}} = row, ids) do
    with "new-" <> _ = key <- SubformHelpers.row_key(row),
         {:id, _, :binary_id} <- schema.__schema__(:autogenerate_id) do
      id = Changeset.get_field(row, :id) || Brando.Repo.repo().__adapter__().autogenerate(:embed_id)
      {Changeset.put_change(row, :id, id), Map.put(ids, key, "id-#{id}")}
    else
      _ -> {row, ids}
    end
  end

  defp assign_id(row, ids), do: {row, ids}

  # A late write error returns the prepared changeset to the form. Only
  # undo IDs we supplied. An existing ID, even on an insert, belongs to
  # the caller. Keep the returned rows and their validation errors.
  def rejected(changeset, %{written_rows: keys, changeset: original}) do
    for {field, ids} <- keys, rows when is_list(rows) <- [changeset.changes[field]], reduce: changeset do
      changeset ->
        generated =
          for %Changeset{action: :insert} = row <- List.wrap(original.changes[field]),
              is_nil(Changeset.get_field(row, :id)),
              id = ids[SubformHelpers.row_key(row)],
              into: MapSet.new(),
              do: id

        put_in(changeset.changes[field], Enum.map(rows, &clear_id(&1, generated)))
    end
  end

  def rejected(changeset, _), do: changeset

  defp clear_id(%Changeset{data: %{id: nil}, changes: %{id: id}} = row, generated) do
    if "id-#{id}" in generated, do: Changeset.delete_change(row, :id), else: row
  end

  defp clear_id(row, _), do: row

  # The joining form has the committed row. Carry the peer's pending
  # changes on that row, leaving the rest of its list alone.
  def joined(changes, entry, ids) do
    Enum.map(changes, fn
      %{field: field, value: rows} = change when is_list(rows) and is_map_key(ids, field) ->
        saved = Map.new(Map.get(entry, field) || [], &{SubformHelpers.row_key(&1), &1})
        by_previous = Map.new(ids[field], fn {previous, id} -> {previous, saved[id]} end)
        %{change | value: Enum.map(rows, &on_joined_row(&1, by_previous[SubformHelpers.row_key(&1)]))}

      change ->
        change
    end)
  end

  defp on_joined_row(row, nil), do: row

  defp on_joined_row(%Changeset{} = row, saved),
    do: %{row | data: saved, changes: Map.delete(row.changes, :id), action: :update}

  defp on_joined_row(_, saved), do: saved

  # Only this form's existing rows may keep their temporary keys. A key
  # supplied for an extra row might still name a peer's promoted row, or
  # turn up in a delayed save notice after everyone took the saved list.
  def fresh_keys(params, %Changeset{data: %schema{}} = source, visible) do
    for field <- lists(schema),
        name = Atom.to_string(field),
        rows = params[name],
        is_map(rows) or is_list(rows),
        reduce: params do
      params -> Map.put(params, name, fresh_rows(rows, field, source, visible))
    end
  end

  defp fresh_rows(rows, field, source, visible) do
    owners = duplicate_owners(rows, source, field)

    update = fn
      %{"_key" => key} = row, index when is_binary(key) and key != "" ->
        if SubformHelpers.new_key?(key) and MapSet.member?(visible, {field, key}) and
             (not is_map_key(owners, key) or owners[key] == index),
           do: row,
           else: Map.put(row, "_key", SubformHelpers.generate_row_key())

      row, _ ->
        row
    end

    if is_list(rows),
      do: Enum.with_index(rows, fn row, index -> update.(row, to_string(index)) end),
      else: Map.new(rows, fn {index, row} -> {index, update.(row, index)} end)
  end

  # Sort controls reorder the rows during the cast. Only a repeated
  # key needs its original input index to identify its owner. If the
  # form has no such row, none of the submitted copies can claim it.
  defp duplicate_owners(rows, source, field) do
    values = if is_map(rows), do: Map.values(rows), else: rows
    keys = for %{"_key" => "new-" <> _ = key} <- values, do: key
    duplicates = for {key, n} <- Enum.frequencies(keys), n > 1, do: key

    if duplicates == [] do
      %{}
    else
      positions =
        source |> SubformHelpers.row_keys(field) |> Enum.with_index() |> Map.new(fn {k, i} -> {k, to_string(i)} end)

      Map.new(duplicates, &{&1, positions[&1]})
    end
  end

  defp locate(%Changeset{} = row, [name]), do: {row, name}

  defp locate(entries, [index, name]) when is_list(entries) do
    case Integer.parse(index) do
      {i, ""} when i >= 0 -> {Enum.at(entries, i), name}
      _ -> :error
    end
  end

  defp locate(_, _), do: :error

  defp subforms(%{frontend: %{}}), do: %{}

  defp subforms(%{entry: %schema{}, form: form, locked: locked}) do
    for tab <- form.tabs,
        group <- tab.fields,
        %Subform{name: field} = subform <- group.fields,
        field not in locked,
        not Sensitive.field?(schema, field),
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

  defp input(subform, %{data: %schema{}}, name, superuser?) do
    Enum.find_value(subform.sub_fields, fn
      %Input{name: leaf, type: type} = input when type in [:text, :textarea, :email, :url, :phone, :slug, :rich_text] ->
        if to_string(leaf) == name and schema.__schema__(:type, leaf) == :string and
             not Sensitive.field?(schema, leaf) and !input.opts[:hidden] and
             not LockedFields.locked_input?(input, superuser?),
           do: {leaf, if(type == :rich_text, do: :rich, else: :plain)}

      _ ->
        nil
    end)
  end

  def permitted(source, member, {field, key, leaf}) do
    with %Subform{} = subform <- subforms(member)[to_string(field)],
         entries = SubformHelpers.current_entries(source, field),
         [row] <- Enum.filter(List.wrap(entries), &(SubformHelpers.row_key(&1) == key)),
         {^leaf, _} <- input(subform, row, to_string(leaf), member.access.superuser?) do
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
        not Brando.RichText.refused?(row, leaf),
        value <- [Changeset.get_field(row, leaf)],
        replaced?(before[key], key, leaf, value, mode),
        {^leaf, _} <- [input(subform, row, to_string(leaf), member.access.superuser?)],
        into: %{},
        do: {{field, key, leaf}, value}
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

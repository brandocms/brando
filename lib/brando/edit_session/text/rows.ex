defmodule Brando.EditSession.Text.Rows do
  @moduledoc """
  The embedded list keys each form is still displaying. A save can reach
  the session before the form, or the form can hold it until blur. During
  that interval the session resolves every leaf of the local row against
  the row the save wrote, including fields nobody has opened yet.

  A key is local, removed, or points directly to the current saved row.
  Taking the saved list drops the old keys. Leaving drops the whole map.
  """

  def track(clients, pid, keys) do
    previous = clients[pid][:text_rows] || %{}
    rows = Map.new(keys, fn key -> {key, Map.get_lazy(previous, key, fn -> known(clients, key) end)} end)
    put_in(clients[pid][:text_rows], rows)
  end

  defp known(clients, key) do
    Enum.find_value(clients, :local, fn {_, client} -> get_in(client, [:text_rows, key]) end)
  end

  # Remember which editors received the removal on the temporary roots
  # themselves. A focused peer may still be using the same key. Dropping
  # the root frees the record, even if the receiving form never rejoins.
  def discard(nil, _, _), do: nil
  def discard(text, _, removed) when removed == %{}, do: text

  def discard(text, user_id, removed) do
    fields =
      for {{:entry, {field, "new-" <> _ = key, _}} = id, root} <- text.fields,
          key in (removed[field] || []),
          reduce: text.fields do
        fields ->
          users = MapSet.put(root[:removed_by] || MapSet.new(), user_id)
          Map.put(fields, id, Map.put(root, :removed_by, users))
      end

    %{text | fields: fields}
  end

  def removals(text, user_id, removed) do
    for {{:entry, {field, "new-" <> _ = key, _}}, %{removed_by: users}} <- (text && text.fields) || %{},
        user_id in users,
        reduce: removed do
      acc -> Map.update(acc, field, MapSet.new([key]), &MapSet.put(&1, key))
    end
  end

  # A rejoining form may be the last one that had a temporary row.
  # Its document can still be alive through the session's grace period.
  def recoverable(clients, text, user_id) do
    visible =
      for {_, client} <- clients,
          {{_, "new-" <> _} = key, :local} <- client[:text_rows] || %{},
          into: MapSet.new(),
          do: key

    pending =
      for {:entry, {field, "new-" <> _ = key, _}} <- Map.keys((text && text.fields) || %{}),
          into: visible,
          do: {field, key}

    removed = removals(text, user_id, %{})
    MapSet.reject(pending, fn {field, key} -> key in (removed[field] || []) end)
  end

  # A second writer can still submit the original temporary key. If its
  # write replaced X with Y, both the temporary key and X now mean Y.
  def saved(clients, entry, mode, removed) do
    written =
      case mode do
        {:save, _, keys} -> keys
        _ -> %{}
      end

    rows = for {_, client} <- clients, {key, row} <- client[:text_rows] || %{}, into: %{}, do: {key, row}
    stored = index(entry, rows)
    moves = moves(written, rows, stored)

    current =
      Map.new(rows, fn {local, row} ->
        {local, advance(local, row, moves, stored, mode, removed)}
      end)

    clients =
      Map.new(clients, fn
        {pid, %{text_rows: held} = client} -> {pid, %{client | text_rows: Map.take(current, Map.keys(held))}}
        other -> other
      end)

    {clients, moves}
  end

  defp index(entry, rows) do
    fields = MapSet.new(rows, fn {{field, _}, _} -> field end)

    for field <- fields,
        %{id: id} = row <- Map.get(entry, field) || [],
        not is_nil(id),
        into: %{},
        do: {{field, "id-#{id}"}, row}
  end

  defp moves(written, rows, stored) do
    for {field, keys} <- written,
        {"new-" <> _ = key, "id-" <> _ = id} <- keys,
        local = {field, key},
        Map.has_key?(stored, {field, id}),
        previous = current(key, rows[local]),
        previous != :removed,
        previous == key or not Map.has_key?(stored, {field, previous}),
        reduce: %{} do
      moves -> moves |> Map.put(local, id) |> Map.put({field, previous}, id)
    end
  end

  defp advance({field, key}, row, moves, stored, mode, removed) do
    previous = current(key, row)
    id = Map.get(moves, {field, previous}, previous)

    cond do
      id == :removed -> :removed
      id != key -> Map.get(stored, {field, id}, :removed)
      is_map_key(stored, {field, key}) -> :local
      mode != :working_copy and match?("new-" <> _, key) and key not in (removed[field] || []) -> :local
      true -> :removed
    end
  end

  defp current(_, %{id: id}), do: "id-#{id}"
  defp current(_, :removed), do: :removed
  defp current(key, _), do: key

  # A nil destination supersedes a held ID when that row was deleted
  # before the form could take the list.
  def promotions(client) do
    for {{field, key}, row} <- client[:text_rows] || %{}, row != :local, reduce: %{} do
      keys ->
        id = if row != :removed, do: "id-#{row.id}"
        Map.update(keys, field, %{key => id}, &Map.put(&1, key, id))
    end
  end

  def resolve(client, {:entry, {field, key, leaf}} = local, value) do
    case get_in(client, [:text_rows, {field, key}]) do
      :removed -> {nil, nil}
      %{id: id} = row -> {{:entry, {field, "id-#{id}", leaf}}, Map.get(row, leaf)}
      _ -> {local, value}
    end
  end

  def resolve(_, key, value), do: {key, value}

  def move({field, key, leaf}, moves), do: {field, Map.get(moves, {field, key}, key), leaf}
  def move(key, _), do: key

  def local(client, {field, id, leaf} = key) do
    Enum.find_value(client[:text_rows] || %{}, key, fn
      {{^field, local}, %{id: saved}} -> if "id-#{saved}" == id, do: {field, local, leaf}
      _ -> nil
    end)
  end

  def local(_, key), do: key

  def values(%{text_rows: rows} = client, values) when map_size(rows) > 0,
    do: Map.new(values, fn {key, value} -> {local(client, key), value} end)

  def values(_, values), do: values

  def message(client, {event, {:entry, key}, payload, origin}),
    do: {event, {:entry, local(client, key)}, payload, origin}

  def message(_, message), do: message
end

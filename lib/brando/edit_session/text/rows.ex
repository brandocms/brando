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

  # A tab may take a removal before anyone binds the first leaf, then
  # disconnect before its browser sees the patch. Remember the receipt
  # while a peer still holds the key or its document survives in grace.
  def discard(session, pid, removed) do
    editor = session.clients[pid].text_editor

    receipts =
      for {field, keys} <- removed, key <- keys, reduce: session.text_removals do
        acc -> Map.update(acc, {field, key}, MapSet.new([editor]), &MapSet.put(&1, editor))
      end

    prune(%{session | text_removals: receipts})
  end

  def prune(%{text_removals: receipts} = session) when map_size(receipts) == 0, do: session

  def prune(session) do
    %{session | text_removals: Map.take(session.text_removals, MapSet.to_list(pending(session)))}
  end

  def removals(session, pid, removed) do
    editor = session.clients[pid][:text_editor]

    for {{field, key}, editors} <- session.text_removals, editor in editors, reduce: removed do
      acc -> Map.update(acc, field, MapSet.new([key]), &MapSet.put(&1, key))
    end
  end

  def recoverable(session, pid) do
    editor = session.clients[pid].text_editor
    MapSet.reject(pending(session), fn key -> editor in (session.text_removals[key] || []) end)
  end

  defp pending(session) do
    visible =
      for {_, client} <- session.clients,
          {{_, "new-" <> _} = key, :local} <- client[:text_rows] || %{},
          into: MapSet.new(),
          do: key

    for {:entry, {field, "new-" <> _ = key, _}} <- Map.keys((session.text && session.text.fields) || %{}),
        into: visible,
        do: {field, key}
  end

  # The writer may not have taken a previous save yet. Even a current
  # collection can then omit a saved row that the write left untouched.
  # A scoped read is authoritative until the next save, including when
  # that save changes which moves or removals the result would imply.
  def saved(session, entry, mode, removed, seen) do
    rows = tracked(session, entry)
    stored = index(entry, rows)

    if verify?(mode, seen, session.text_save, rows, stored) do
      {:verify, session.text_save}
    else
      advance_clients(session.clients, rows, stored, mode, removed)
    end
  end

  defp verify?({:save, _, _}, {:verified, %{seen: seen}}, latest, _, _), do: seen != latest

  defp verify?({:save, _, _}, seen, latest, rows, stored) do
    seen != latest or
      Enum.any?(rows, fn {{field, key}, row} ->
        id = current(key, row)
        match?("id-" <> _, id) and not Map.has_key?(stored, {field, id})
      end)
  end

  defp verify?(_, _, _, _, _), do: false

  defp tracked(session, entry) do
    held = for {_, client} <- session.clients, {key, row} <- client[:text_rows] || %{}, into: %{}, do: {key, row}

    # A document may still be pending when its last editor has left.
    for {:entry, {field, "id-" <> _ = key, _}} <- Map.keys((session.text && session.text.fields) || %{}),
        is_list(Map.get(entry, field)),
        reduce: held do
      rows -> Map.put_new(rows, {field, key}, :local)
    end
  end

  # A second writer can still submit the original temporary key. If its
  # write replaced X with Y, both the temporary key and X now mean Y.
  defp advance_clients(clients, rows, stored, mode, removed) do
    written =
      case mode do
        {:save, _, keys} -> [keys | for({_, %{text_written: pending}} <- clients, do: pending)]
        _ -> []
      end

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

    {:ok, clients, moves}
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
    # A scoped read can include a different writer's committed ID before
    # its notice. Match each candidate by its exact saved ID in this list.
    for write <- written,
        {field, keys} <- write,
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

defmodule Brando.EditSession.Text.Rows do
  @moduledoc """
  The embedded list keys each form is still displaying. A save can reach
  the session before the form, or the form can hold it until blur. During
  that interval the session resolves every leaf of the local row against
  the row the save wrote, including fields nobody has opened yet.

  A key is local, removed, or points directly to the current saved row.
  A joiner can already see an ID the writer hasn't announced. Until the
  next save confirms it, that ID points back to the existing document.
  Taking the saved list drops the old keys. Leaving drops the whole map.
  """

  def track(%{clients: clients} = session, pid, keys) do
    previous = clients[pid][:text_rows] || %{}
    pending = candidates(session)

    rows =
      Map.new(keys, fn key ->
        {key, previous[key] || pending[key] || known(clients, key)}
      end)

    session = put_in(session.clients[pid][:text_rows], rows)

    # A verification already in flight could have read the list just
    # before the commit that made this ID visible to the joiner.
    if Enum.any?(pending, fn {key, _} -> is_map_key(rows, key) and not is_map_key(previous, key) end),
      do: %{session | text_save: make_ref()},
      else: session
  end

  # A form that read the committed ID can arrive before the writer even
  # returns from the context. Its form already has the saved seed. Only
  # the document address needs translating, in both directions.
  defp candidates(session, written \\ %{}) do
    interrupted = Enum.reduce(session.interrupted_rows, %{}, fn {_, write}, acc -> Map.merge(acc, write.rows) end)
    writes = [%{keys: written, versions: %{}} | for({_, %{text_written: write}} <- session.clients, do: write)]
    Enum.reduce(writes, interrupted, &pending_ids(session.clients, &1, &2))
  end

  defp pending_ids(clients, %{keys: written, versions: versions}, acc) do
    for {field, keys} <- written,
        {"new-" <> _ = key, "id-" <> _ = id} <- keys,
        previous = current(key, known(clients, {field, key})),
        previous not in [id, :removed],
        into: acc,
        do: {{field, id}, {:pending, previous, Map.get(versions, {field, id}, %{})}}
  end

  # If the writer dies mid-call we cannot tell whether it committed.
  # Retain possible IDs and collected revisions until observed or expired.
  def interrupted(session, pid) do
    case session.clients[pid][:text_written] do
      nil ->
        session

      write ->
        token = write.token
        Process.send_after(self(), {:expire_rows, token}, session.grace_ms)
        rows = pending_ids(session.clients, write, %{})
        put_in(session.interrupted_rows[token], %{rows: rows, collected: write.collected})
    end
  end

  def collected(session, moves) do
    active = for {_, %{text_written: write}} <- session.clients, do: {write.token, move_keys(write.collected, moves)}
    active ++ for {token, write} <- session.interrupted_rows, do: {token, move_keys(write.collected, moves)}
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
  def saved(session, entry, {:working_copy, _}, removed, seen),
    do: saved(session, entry, :working_copy, removed, seen)

  def saved(session, entry, mode, removed, seen) do
    rows = tracked(session, entry)
    stored = index(entry, rows)

    if verify?(mode, seen, session, rows, stored) do
      {:verify, session.text_save}
    else
      advance_clients(session, rows, stored, mode, removed)
    end
  end

  def bound_associations(nil, _), do: []
  def bound_associations(_, []), do: []

  def bound_associations(text, loaded) do
    for {:entry, {field, _, _}} <- Map.keys(text.fields), field in loaded, uniq: true, do: field
  end

  # Either writer's result can include stale columns that Ecto didn't
  # write. Check the bindings at announcement, including untouched and
  # locked fields, even when the writer collected no text.
  defp verify?(:outside, {:verified, request}, session, _, _) do
    request.seen != session.text_save or bound_associations(session.text, request.loaded -- request.associations) != []
  end

  defp verify?(_, {:verified, %{seen: seen}}, session, _, _), do: seen != session.text_save
  defp verify?(:working_copy, _, _, _, _), do: true
  defp verify?(:outside, _, session, rows, _), do: map_size(rows) > 0 or entry_bound?(session.text)

  defp verify?({:save, _, _}, seen, session, rows, stored) do
    seen != session.text_save or entry_bound?(session.text) or
      Enum.any?(rows, fn {{field, key}, row} ->
        id = if match?({:pending, _, _}, row), do: key, else: current(key, row)
        match?("id-" <> _, id) and not Map.has_key?(stored, {field, id})
      end)
  end

  defp verify?(_, _, _, _, _), do: false

  defp entry_bound?(nil), do: false
  defp entry_bound?(text), do: Enum.any?(text.fields, fn {key, _} -> match?({:entry, _}, key) end)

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
  defp advance_clients(session, rows, stored, mode, removed) do
    moves =
      case mode do
        {:save, _, keys} -> moves(candidates(session, keys), rows, stored)
        :outside -> moves(candidates(session), rows, stored)
        :working_copy -> %{}
      end

    current =
      Map.new(rows, fn {local, row} ->
        {local, advance(local, row, moves, stored, mode, removed)}
      end)

    clients =
      Map.new(session.clients, fn
        {pid, %{text_rows: held} = client} ->
          {pid, %{client | text_rows: Map.take(current, Map.keys(held))}}

        other ->
          other
      end)

    {:ok, clients, moves}
  end

  # A read settles only the leaves it loaded. A later restore may reuse
  # an observed value while its writer is still in a callback. Writers
  # whose results are unknown keep their collection across row moves.
  def observe(session, moves, unloaded) do
    clients =
      Map.new(session.clients, fn
        {pid, %{text_written: write} = client} ->
          keys = move_keys(write.collected, moves)
          remaining = if write[:committed?], do: Map.take(keys, unloaded), else: keys
          {pid, put_in(client.text_written.collected, remaining)}

        other ->
          other
      end)

    interrupted =
      for {token, write} <- session.interrupted_rows,
          remaining = Map.take(move_keys(write.collected, moves), unloaded),
          remaining != %{},
          into: %{},
          do: {token, %{rows: %{}, collected: remaining}}

    %{session | clients: clients, interrupted_rows: interrupted}
  end

  def move_keys(keys, moves) when moves == %{}, do: keys
  def move_keys(keys, moves), do: Map.new(keys, fn {key, value} -> {move(key, moves), value} end)

  defp index(entry, rows) do
    fields = MapSet.new(rows, fn {{field, _}, _} -> field end)

    for field <- fields,
        %{id: id} = row <- Map.get(entry, field) || [],
        not is_nil(id),
        into: %{},
        do: {{field, "id-#{id}"}, row}
  end

  # The same exact-ID match that let a joiner bind now moves the
  # document. The joiner may outlive an interrupted writer's grace.
  defp moves(candidates, rows, stored) do
    for {{field, id} = destination, {:pending, previous, versions}} <- Map.merge(rows, candidates),
        Map.has_key?(stored, destination),
        not Map.has_key?(stored, {field, previous}),
        into: %{},
        do: {{field, previous}, %{id: id, versions: versions}}
  end

  defp advance({field, key}, row, moves, stored, mode, removed) do
    previous = current(key, row)
    id = destination(moves, field, previous)

    cond do
      id == :removed -> :removed
      id != key -> Map.get(stored, {field, id}, :removed)
      is_map_key(stored, {field, key}) -> :local
      mode != :working_copy and match?("new-" <> _, key) and key not in (removed[field] || []) -> :local
      true -> :removed
    end
  end

  defp current(_, {:pending, key, _}), do: key
  defp current(_, %{id: id}), do: "id-#{id}"
  defp current(_, :removed), do: :removed
  defp current(key, _), do: key

  # Until a save confirms the committed ID, another editor can send
  # its predecessor in a join reply or any later list change.
  def joined_ids(client) do
    for {{field, id}, {:pending, previous, _}} <- client[:text_rows] || %{}, reduce: %{} do
      ids -> Map.update(ids, field, %{previous => id}, &Map.put(&1, previous, id))
    end
  end

  # A nil destination supersedes a held ID when that row was deleted
  # before the form could take the list.
  def promotions(client) do
    for {{field, key}, row} <- client[:text_rows] || %{}, not match?({:pending, _, _}, row), row != :local, reduce: %{} do
      keys ->
        id = if row != :removed, do: "id-#{row.id}"
        Map.update(keys, field, %{key => id}, &Map.put(&1, key, id))
    end
  end

  def resolve(client, {:entry, {field, key, leaf}} = local, value) do
    case get_in(client, [:text_rows, {field, key}]) do
      :removed -> {nil, nil}
      {:pending, previous, _} -> {{:entry, {field, previous, leaf}}, value}
      %{id: id} = row -> {{:entry, {field, "id-#{id}", leaf}}, Map.get(row, leaf)}
      _ -> {local, value}
    end
  end

  def resolve(_, key, value), do: {key, value}

  defp destination(moves, field, key), do: moves[{field, key}][:id] || key

  def move({field, key, leaf}, moves), do: {field, destination(moves, field, key), leaf}
  def move(key, _), do: key

  def local(client, {field, id, leaf} = key) do
    Enum.find_value(client[:text_rows] || %{}, key, fn
      {{^field, local}, row} -> if current(local, row) == id, do: {field, local, leaf}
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

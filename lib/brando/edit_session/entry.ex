defmodule Brando.EditSession.Entry do
  @moduledoc """
  Ordinary inputs and bound text share the field, its version and the
  collection in EditSession.Text. The editor's operation is independent
  of that version. Its identity travels with retries, across a rebind and
  through a replica rejoining a new session.

  The live order is assigned only here, on the node hosting the entry.
  A returning replica offers its last observation, including saved versions,
  with the original order. Replaying observations in either order therefore
  gives the same result, even if an editor with no edits joined first.
  """

  alias Brando.EditSession.Text

  def path({field, locale}), do: [to_string(field), locale]
  def path(field), do: [to_string(field)]

  def parent({field, _}), do: field
  def parent(field), do: field

  def project(text, keys \\ :all)
  def project(nil, _), do: %{}

  def project(text, keys) do
    for {{:entry, key}, %{operation: _} = field} <- text.fields,
        keys == :all or key in keys,
        into: %{},
        do: {key, replica(field)}
  end

  # A removed field has no value to project or collect. Its order still
  # travels between replicas so an earlier observation cannot restore it.
  def replicas(text, keys \\ :all)
  def replicas(nil, _), do: %{}

  def replicas(text, keys) do
    retired = if keys == :all, do: text.retired, else: Map.take(text.retired, keys)
    Map.merge(retired, project(text, keys))
  end

  defp replica(field) do
    field
    |> Map.take([:operation, :order, :sequences, :contributors, :value, :initial])
    |> Map.put(:pending?, Text.pending?(field))
    |> Map.put(:version, {field.name, field.rev})
  end

  # The last operation identifies a write. Every contributor to a
  # shared text since the last save can recover its merged value.
  def authored?(%{pending?: true, operation: op} = held, user_id),
    do: op.author_id == user_id or is_map_key(held[:contributors] || %{}, user_id)

  def authored?(_, _), do: false

  # No order or authorship is assigned for a redelivered Yjs update.
  def bound(text, {:entry, key} = id, client, epoch, identity) when not is_tuple(key) or tuple_size(key) == 2 do
    op = operation(client, key, identity, :text)
    field = text.fields[id]

    # Text.update already advanced the revision. Keep the last pending
    # revision per earlier author so a save in flight settles only those
    # who hadn't edited the field again after its collection.
    contributors =
      if field[:operation] && field[:saved_rev] != field.rev - 1 do
        (field[:contributors] || %{})
        |> Map.put(field.operation.author_id, field.rev - 1)
        |> Map.delete(op.author_id)
      else
        %{}
      end

    field = field |> accept(op, epoch, text.retired[key]) |> Map.put(:contributors, contributors)
    {replica(field), put_field(text, id, field)}
  end

  def bound(text, _, _, _, _), do: {nil, text}

  def edit(text, edits, client, epoch) do
    Enum.reduce(edits, {%{}, [], text}, fn edit, {changes, resets, text} = acc ->
      id = {:entry, edit.key}
      previous = text && text.fields[id]
      retired = text && text.retired[edit.key]
      op = operation(client, edit.key, edit.identity, edit.source)

      with true <- current?(previous, edit, client),
           true <- fresh?(retired || previous, op),
           {:ok, names, next} <- Text.input(text, id, edit.value, edit.initial, edit.source not in [:input, :derived]) do
        field = next.fields[id] |> accept(op, epoch, retired) |> mark_discarded(edit.source)
        {Map.put(changes, edit.key, replica(field)), names ++ resets, put_field(next, id, field)}
      else
        _ -> acc
      end
    end)
  end

  defp mark_discarded(field, :discard), do: Map.put(%{field | initial: field.value}, :saved_rev, field.rev)
  defp mark_discarded(field, _), do: field

  # Loading a synchronized translation discards just the editor's own
  # pending typing, and only if it has not been superseded in the meantime.
  defp current?(field, %{source: :discard, order: expected}, client),
    do: not is_nil(field) and field[:order] == expected and field.operation.author_id == client.user_id

  # Restore a hidden action only into an empty session field. A live
  # operation the recovering form cannot see must survive the restore.
  defp current?(field, %{source: :action, order: nil}, _), do: is_nil(field[:order])

  # A generated slug belongs to the source edit. A manual value that
  # arrived while the source was being cast takes precedence.
  defp current?(field, %{source: :derived, order: expected}, _), do: field[:order] == expected

  defp current?(_, _, _), do: true

  defp operation(client, key, identity, source) do
    %{
      id: identity || Ecto.UUID.generate(),
      path: path(key),
      author_id: client.user_id,
      form: client[:form],
      creation_id: client[:creation_id],
      source: source
    }
  end

  # The browser numbers inputs within a unique stream. Keep one high
  # water mark per writer and field, not a history of typed values.
  def fresh?(nil, _), do: true

  def fresh?(field, %{id: %{stream: stream, sequence: n}, author_id: author}),
    do: n > Map.get(field[:sequences] || %{}, {author, stream}, 0)

  def fresh?(field, op), do: field[:operation] != op

  defp put_field(text, {:entry, key} = id, field),
    do: %{text | fields: Map.put(text.fields, id, field), retired: Map.delete(text.retired, key)}

  defp accept(field, op, epoch, retired) do
    sequences = field[:sequences] || retired[:sequences] || %{}

    sequences =
      case op.id do
        %{stream: stream, sequence: n} -> Map.put(sequences, {op.author_id, stream}, n)
        _ -> sequences
      end

    field |> Map.delete(:contributors) |> Map.merge(%{operation: op, order: order(epoch), sequences: sequences})
  end

  defp order(epoch), do: {epoch, System.unique_integer([:positive, :monotonic])}

  def restore(text, held) do
    Enum.reduce(held, {%{}, [], text}, fn {key, replica}, {changes, resets, text} = acc ->
      id = {:entry, key}
      previous = text && (text.retired[key] || text.fields[id])

      with true <- newer?(replica, previous),
           {:ok, names, restored, next} <- restore_field(text, id, replica) do
        {Map.put(changes, key, restored), names ++ resets, next}
      else
        _ -> acc
      end
    end)
  end

  # An interrupted save can certify the version it saw but cannot
  # assign a new order. Break a tie only against that same observation.
  def newer?(%{order: order, retired?: true}, %{order: order, operation: _}), do: true

  def newer?(%{order: order, operation: op, pending?: false}, %{order: order, operation: op} = previous),
    do: Map.get_lazy(previous, :pending?, fn -> Text.pending?(previous) end)

  def newer?(replica, previous), do: is_nil(previous[:order]) or replica.order > previous.order

  defp restore_field(text, {:entry, key} = id, %{retired?: true} = marker) do
    {names, text} = Text.drop(text || %Text{}, fn current, _ -> current == id end)
    marker = Map.take(marker, [:retired?, :order, :sequences, :echo])
    {:ok, names, marker, put_in(text.retired[key], marker)}
  end

  defp restore_field(text, id, replica) do
    with {:ok, names, next} <- Text.input(text, id, replica.value, replica.initial, true) do
      field = Map.merge(Map.delete(next.fields[id], :contributors), Map.drop(replica, [:pending?, :version]))
      field = restore_pending(field, replica.pending?)
      field = restore_contributors(field)
      {:ok, names, replica(field), put_field(next, id, field)}
    end
  end

  defp restore_pending(field, true), do: Map.delete(field, :saved_rev)
  defp restore_pending(field, false), do: Map.put(field, :saved_rev, field.rev)

  # All contributions in the replica belong to this new revision.
  defp restore_contributors(%{contributors: authors} = field),
    do: %{field | contributors: Map.new(authors, fn {author, _} -> {author, field.rev} end)}

  defp restore_contributors(field), do: field

  # An older replica with the same edit may still think it is pending.
  # Both an acknowledgement and a new baseline outrank that observation.
  def saved(previous, text, epoch, mode \\ nil)
  def saved(_, nil, _, _), do: nil

  def saved(previous, text, epoch, mode) do
    fields =
      for {{:entry, key} = id, %{operation: _} = field} <- text.fields,
          field = settle_contributors(field, key, mode),
          previous.fields[id] != field,
          reduce: text.fields do
        acc -> Map.put(acc, id, %{field | order: order(epoch)})
      end

    retired =
      for {{:entry, key} = id, %{operation: _} = field} <- previous.fields,
          is_atom(key) and not is_map_key(fields, id),
          into: text.retired,
          do: {key, retire(field, order(epoch))}

    %{text | fields: fields, retired: retired}
  end

  # A submit has no target. Recognize the public value it may still
  # echo without retaining either the input or its private replacement.
  defp retire(field, order),
    do: %{retired?: true, order: order, sequences: field.sequences, echo: Brando.Drafts.checksum(field.value)}

  def echo?(%{value: value}, value), do: true
  def echo?(%{echo: echo}, value), do: Brando.Drafts.checksum(value) == echo
  def echo?(_, _), do: false

  defp settle_contributors(%{name: name, contributors: authors} = field, key, {:verified, versions, _}) do
    case versions[key] do
      {^name, written} -> %{field | contributors: Map.reject(authors, fn {_, rev} -> rev <= written end)}
      _ -> field
    end
  end

  defp settle_contributors(field, _, _), do: field

  def collect(nil, _), do: %{}

  def collect(text, versions) do
    for {key, version} <- versions,
        %{operation: op} = field <- [text.fields[{:entry, key}]],
        Text.pending?(field),
        into: %{},
        do: {key, {version, op}}
  end

  def interrupted(held, entry, {:verified, versions, _} = confirmed, rich) do
    pending =
      for {key, %{pending?: true, operation: op, version: version}} <- held, into: %{}, do: {key, {version, op}}

    fields =
      for {key, %{operation: op, version: version} = field} <- held,
          versions[key] in [version, {:private, op}],
          value <- [Text.stored(entry, key)],
          into: %{} do
        if Text.safe?(key, value, rich) do
          {key, Map.delete(%{field | pending?: false, initial: value, value: value}, :contributors)}
        else
          {key, retire(field, field.order)}
        end
      end

    {receipts(%{operations: pending}, confirmed), fields}
  end

  def receipts(%{operations: ops}, {:verified, versions, _}) do
    for {key, {version, op}} <- ops, versions[key] == version, into: %{}, do: {key, op}
  end

  def receipts(_, _), do: %{}
end

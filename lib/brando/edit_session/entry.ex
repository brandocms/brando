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

  defp replica(field) do
    field
    |> Map.take([:operation, :order, :sequences, :value, :initial])
    |> Map.put(:pending?, Text.pending?(field))
    |> Map.put(:version, {field.name, field.rev})
  end

  # No order or authorship is assigned for a redelivered Yjs update.
  def bound(text, {:entry, key} = id, client, epoch, identity) when not is_tuple(key) or tuple_size(key) == 2 do
    op = operation(client, key, identity, :text)
    field = accept(text.fields[id], op, epoch)
    {replica(field), put_in(text.fields[id], field)}
  end

  def bound(text, _, _, _, _), do: {nil, text}

  def edit(text, edits, client, epoch) do
    Enum.reduce(edits, {%{}, [], text}, fn edit, {changes, resets, text} = acc ->
      id = {:entry, edit.key}
      previous = text && text.fields[id]
      op = operation(client, edit.key, edit.identity, edit.source)

      with true <- current?(previous, edit, client),
           true <- fresh?(previous, op),
           {:ok, names, next} <- Text.input(text, id, edit.value, edit.initial, edit.source not in [:input, :derived]) do
        field = next.fields[id] |> accept(op, epoch) |> mark_discarded(edit.source)
        {Map.put(changes, edit.key, replica(field)), names ++ resets, put_in(next.fields[id], field)}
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

  defp accept(field, op, epoch) do
    sequences = field[:sequences] || %{}

    sequences =
      case op.id do
        %{stream: stream, sequence: n} -> Map.put(sequences, {op.author_id, stream}, n)
        _ -> sequences
      end

    Map.merge(field, %{operation: op, order: order(epoch), sequences: sequences})
  end

  defp order(epoch), do: {epoch, System.unique_integer([:positive, :monotonic])}

  def restore(text, held) do
    Enum.reduce(held, {%{}, [], text}, fn {key, replica}, {changes, resets, text} = acc ->
      id = {:entry, key}
      previous = text && text.fields[id]

      with true <- is_nil(previous) or is_nil(previous[:order]) or replica.order > previous.order,
           {:ok, names, next} <- Text.input(text, id, replica.value, replica.initial, true) do
        field = Map.merge(next.fields[id], Map.drop(replica, [:pending?, :version]))
        field = restore_pending(field, replica.pending?)
        {Map.put(changes, key, replica(field)), names ++ resets, put_in(next.fields[id], field)}
      else
        _ -> acc
      end
    end)
  end

  defp restore_pending(field, true), do: Map.delete(field, :saved_rev)
  defp restore_pending(field, false), do: Map.put(field, :saved_rev, field.rev)

  # An older replica with the same edit may still think it is pending.
  # Both an acknowledgement and a new baseline outrank that observation.
  def saved(_, nil, _), do: nil

  def saved(previous, text, epoch) do
    fields =
      for {id, %{operation: _} = field} <- text.fields, previous.fields[id] != field, reduce: text.fields do
        acc -> Map.put(acc, id, %{field | order: order(epoch)})
      end

    %{text | fields: fields}
  end

  def collect(nil, _), do: %{}

  def collect(text, versions) do
    for {key, version} <- versions,
        %{operation: op} = field <- [text.fields[{:entry, key}]],
        Text.pending?(field),
        into: %{},
        do: {key, {version, op}}
  end

  def receipts(%{operations: ops}, {:verified, versions, _}) do
    for {key, {version, op}} <- ops, versions[key] == version, into: %{}, do: {key, op}
  end

  def receipts(_, _), do: %{}
end

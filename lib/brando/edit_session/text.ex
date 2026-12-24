defmodule Brando.EditSession.Text do
  @moduledoc """
  The text roots of one edit session. Only the session process touches the
  document. A browser gets a projection of one field, never the entry's
  state vector, delete set or the contents of neighbouring fields.

  Yjs updates can name several roots, delete items by client and clock alone,
  and leave operations pending for items yet to arrive. Decode against the
  field's snapshot in a disposable transaction document first. Only commit a
  complete, single-root update with disjoint client clocks, after validating
  the merged value. No browser-supplied path or HTML goes into the store.
  """

  alias Brando.EditSession.RichText
  alias Yex.Doc

  defstruct [:doc, fields: %{}, clients: %{}]

  def new, do: %__MODULE__{doc: document()}

  defp document, do: Doc.with_options(%Doc.Options{offset_kind: :utf16})

  def bind(text, key, kind, value) do
    case text.fields do
      %{^key => %{kind: ^kind} = field} -> {:ok, field, text}
      %{^key => _} -> :error
      _ -> seed(text, key, kind, value || "")
    end
  end

  defp seed(text, key, kind, value) when is_binary(value) do
    name = Ecto.UUID.generate()
    stage = document()
    field = %{name: name, kind: kind, value: value, initial: value, rev: 0}

    with :ok <- initialize(stage, field) do
      commit(text, key, field, stage, nil)
    end
  end

  defp seed(_, _, _, _), do: :error

  defp initialize(doc, %{kind: :rich, name: name, value: value}),
    do: RichText.seed(Doc.get_xml_fragment(doc, name), value)

  defp initialize(doc, %{kind: :plain, name: name, value: value}) do
    Yex.Text.insert(Doc.get_text(doc, name), 0, value)
  end

  def update(text, key, name, encoded) when is_binary(encoded) and byte_size(encoded) <= 1_400_000 do
    with %{name: ^name} = field <- text.fields[key],
         {:ok, update} <- Base.decode64(encoded),
         stage = document(),
         :ok <- Yex.apply_update(stage, field.snapshot),
         vector = Yex.encode_state_vector!(stage),
         :ok <- Yex.apply_update(stage, update),
         {:ok, nil} <- Doc.get_pending_update(stage),
         {:ok, nil} <- Doc.get_pending_ds(stage),
         [] <- Doc.subdocs(stage),
         {:ok, value} <- read(stage, field),
         [{^name, _}] <- Doc.root_refs(stage) do
      commit(text, key, %{field | value: value, rev: field.rev + 1}, stage, vector)
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def update(_, _, _, _), do: :error

  defp read(doc, %{kind: :rich, name: name}), do: RichText.read(Doc.get_xml_fragment(doc, name))

  defp read(doc, %{kind: :plain, name: name}) do
    case Yex.Text.to_delta(Doc.get_text(doc, name)) do
      [] ->
        {:ok, ""}

      [%{insert: value} = op] when is_binary(value) and map_size(op) == 1 ->
        if String.contains?(value, <<0>>), do: :error, else: {:ok, value}

      _ ->
        :error
    end
  end

  defp commit(text, key, field, stage, vector) do
    {:ok, clocks} = Yex.decode_state_vector(Yex.encode_state_vector!(stage))
    clients = Map.keys(clocks)
    name = field.name

    with true <- Enum.all?(clients, &(Map.get(text.clients, &1, name) == name)),
         {:ok, snapshot} <- Yex.encode_state_as_update(stage),
         {:ok, delta} <- Yex.encode_state_as_update(stage, vector),
         :ok <- Yex.apply_update(text.doc, delta) do
      owners = Enum.reduce(clients, text.clients, &Map.put(&2, &1, name))
      field = Map.put(field, :snapshot, snapshot)
      fields = Map.put(text.fields, key, field)
      {:ok, Map.put(field, :delta, delta), %{text | clients: owners, fields: fields}}
    else
      _ -> :error
    end
  end

  def dirty(nil), do: %{}

  def dirty(text) do
    for {{:entry, key}, %{initial: initial, value: value}} <- text.fields, initial != value, into: %{}, do: {key, value}
  end

  def block_values(nil, _, _), do: []

  def block_values(text, field, uid) do
    for {{:block, ^field, ^uid, path}, %{rev: rev, value: value}} <- text.fields, rev > 0, do: {path, value}
  end

  # An outside write replaces pristine text. Preserve concurrent edits, even
  # those already accepted after the save took its snapshot. A working copy
  # explicitly replaces the previous contents of the entry.
  def saved(nil, _, _), do: {[], nil}

  def saved(text, entry, mode) do
    {names, text} =
      drop(text, fn
        {:entry, {_, _, _}}, _ ->
          true

        {:entry, key}, field ->
          mode == :working_copy or (field.value == field.initial and stored(entry, key) != field.initial)

        _, _ ->
          false
      end)

    fields =
      Map.new(text.fields, fn
        {{:entry, key} = id, field} -> {id, %{field | initial: stored(entry, key)}}
        pair -> pair
      end)

    {names, %{text | fields: fields}}
  end

  defp stored(entry, {key, language}) do
    case Brando.Type.I18nString.cast(Map.get(entry, key)) do
      {:ok, values} -> values[language] || ""
      :error -> ""
    end
  end

  defp stored(entry, key), do: Map.get(entry, key) || ""

  def values(nil), do: %{}

  def values(text) do
    for {{:entry, key}, %{rev: rev, value: value}} <- text.fields, rev > 0, into: %{}, do: {key, value}
  end

  def drop(nil, _predicate), do: {[], nil}

  def drop(text, predicate) do
    {drop, keep} = Enum.split_with(text.fields, fn {key, field} -> predicate.(key, field) end)

    if drop == [] do
      {[], text}
    else
      # Rebuild from the surviving snapshots so replaced roots and their
      # tombstones can be freed while other editors keep their undo history.
      next = new()
      names = MapSet.new(keep, fn {_, field} -> field.name end)
      for {_, field} <- keep, do: :ok = Yex.apply_update(next.doc, field.snapshot)
      clients = Map.filter(text.clients, fn {_, name} -> MapSet.member?(names, name) end)
      {Enum.map(drop, fn {_, field} -> field.name end), %{next | fields: Map.new(keep), clients: clients}}
    end
  end
end

defmodule Brando.EditSession.Text do
  @moduledoc """
  The field values of one edit session. A plain input needs only the raw
  value and its version. Binding one to Yjs adds a snapshot to that very
  field. Only the session process touches the document, allocated on the
  first binding. A browser gets a projection of one field, never the entry's
  state vector, delete set or the contents of neighbouring fields.

  Yjs updates can name several roots, delete items by client and clock alone,
  and leave operations pending for items yet to arrive. Decode against the
  field's snapshot in a disposable transaction document first. Only commit a
  complete, single-root update with disjoint client clocks, after validating
  the merged value. No browser-supplied path or HTML goes into the store.
  """

  import Brando.EditSession.RowKey

  alias Brando.Blueprint.Sensitive
  alias Brando.EditSession.RichText
  alias Brando.EditSession.Rows
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Yex.Doc

  @type t :: %__MODULE__{}
  defstruct [:doc, fields: %{}, clients: %{}, retired: %{}]

  def new, do: %__MODULE__{doc: document()}

  defp document, do: Doc.with_options(%Doc.Options{offset_kind: :utf16})

  # A document represents a cleared column as empty text. Its baseline
  # and value must use the same representation, including on a rebind.
  def field_value(kind, nil) when kind in [:plain, :rich, :text], do: ""
  def field_value(_, value), do: value

  def for_binding(%{value: value, initial: initial} = field, kind) when kind in [:plain, :rich],
    do: %{field | value: field_value(kind, value), initial: field_value(kind, initial)}

  def for_binding(field, _), do: field

  def bind(text, key, kind, value) do
    case text.fields do
      %{^key => %{kind: ^kind, snapshot: _} = field} ->
        {:ok, field, text}

      %{^key => %{kind: :input} = field} ->
        seed_field(text, key, for_binding(%{field | kind: kind}, kind))

      %{^key => _} ->
        :error

      _ ->
        seed(text, key, kind, field_value(kind, value))
    end
  end

  defp new_field(kind, value) do
    %{name: Ecto.UUID.generate(), kind: kind, value: value, initial: value, rev: 0, target: []}
  end

  # A normal validate is an echo for a bound input. A server action,
  # recovery or a replacement from a returning replica must reset its
  # binding as well. The first bind after an ordinary edit takes the
  # accepted version above, even if this browser has yet to see it.
  def input(text, id, value, initial, replace?) do
    text = text || %__MODULE__{}
    field = text.fields[id] || new_field(:input, initial)

    cond do
      field.kind == :input ->
        next = %{field | value: value, rev: field.rev + 1}
        {:ok, [], put_in(text.fields[id], next)}

      replace? ->
        {names, next} = replace(text, %{id => value})
        if is_map_key(next.fields, id), do: {:ok, names, next}, else: :error

      true ->
        :error
    end
  end

  # Like a restore that cannot seed a document, a refused first seed has
  # a reset identity but no editable snapshot. It has no edits to collect.
  def retain(text, key, value) do
    field = new_field(:rich, value)
    {field, put_in(text.fields[key], field)}
  end

  defp seed(text, key, kind, value), do: seed_field(text, key, new_field(kind, value))

  defp seed_field(text, key, %{value: value} = field) when is_binary(value) do
    stage = document()
    text = if text.doc, do: text, else: %{text | doc: document()}

    with :ok <- initialize(stage, field) do
      commit(text, key, field, stage, nil)
    end
  end

  defp seed_field(_, _, _), do: :error

  defp initialize(doc, %{kind: :rich, name: name, value: value}),
    do: RichText.seed(Doc.get_xml_fragment(doc, name), value)

  defp initialize(doc, %{kind: :plain, name: name, value: value}) do
    Yex.Text.insert(Doc.get_text(doc, name), 0, value)
  end

  def update(text, key, name, encoded, check_html? \\ false)

  def update(text, key, name, encoded, check_html?) when is_binary(encoded) and byte_size(encoded) <= 1_400_000 do
    with %{name: ^name, snapshot: snapshot} = field <- text.fields[key],
         {:ok, update} <- Base.decode64(encoded),
         stage = document(),
         :ok <- Yex.apply_update(stage, snapshot),
         vector = Yex.encode_state_vector!(stage),
         {:ok, before} <- Yex.snapshot(stage),
         :ok <- Yex.apply_update(stage, update),
         {:ok, nil} <- Doc.get_pending_update(stage),
         {:ok, nil} <- Doc.get_pending_ds(stage),
         [] <- Doc.subdocs(stage),
         {:ok, value} <- read(stage, field),
         true <- not check_html? or field.kind == :rich or Brando.RichText.sanitize_html(value) != :error,
         [{^name, _}] <- Doc.root_refs(stage),
         {:ok, current} <- Yex.snapshot(stage) do
      # A deletion alone leaves the state vector unchanged. Replacing
      # identical text leaves the value unchanged. Compare both the
      # vector and delete set before advancing the field revision.
      field = if Yex.Snapshot.equal?(before, current), do: field, else: %{field | value: value, rev: field.rev + 1}
      commit(text, key, field, stage, vector)
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def update(_, _, _, _, _), do: :error

  # Without null characters, for which neither a draft nor an entry has a place.
  # Sanitizing takes them out of rich text.
  defp read(doc, %{kind: :rich, name: name}), do: RichText.read(Doc.get_xml_fragment(doc, name))

  defp read(doc, %{kind: :plain, name: name}) do
    case Yex.Text.to_delta(Doc.get_text(doc, name)) do
      [] ->
        {:ok, ""}

      [%{insert: value} = op] when is_binary(value) and map_size(op) == 1 ->
        {:ok, Brando.Utils.without_null_characters(value)}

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
         {:ok, field} <- apply_delta(text.doc, field, delta, text.fields[key]) do
      owners = Enum.reduce(clients, text.clients, &Map.put(&2, &1, name))
      field = Map.put(field, :snapshot, snapshot)
      fields = Map.put(text.fields, key, field)
      {:ok, Map.put(field, :delta, delta), %{text | clients: owners, fields: fields}}
    else
      _ -> :error
    end
  end

  # A focused client may still be waiting for its first snapshot. Two
  # different deletions in "aaaa" both leave "aaa". Keep only the last
  # single deletion's UTF-16 range, as applied by Yrs, for the bind reply.
  # Redelivering a deletion raises no event. Replacing a character with
  # the same character does, even though the string hasn't changed.
  defp apply_delta(doc, %{kind: :plain} = field, delta, %{value: old})
       when byte_size(field.value) < byte_size(old) or (field.value == old and is_map_key(field, :deletion)) do
    ref = Yex.SharedType.observe(Doc.get_text(doc, field.name))

    try do
      with :ok <- Yex.apply_update(doc, delta) do
        deletion =
          receive do
            {:observe_event, ^ref, %{delta: [%{delete: n}]}, _, _} -> [0, n]
            {:observe_event, ^ref, %{delta: [%{retain: at}, %{delete: n}]}, _, _} -> [at, n]
            {:observe_event, ^ref, _, _, _} -> nil
          after
            0 -> field[:deletion]
          end

        {:ok, Map.put(field, :deletion, deletion)}
      end
    after
      Yex.SharedType.unobserve(ref)
    end
  end

  defp apply_delta(doc, field, delta, _) do
    with :ok <- Yex.apply_update(doc, delta), do: {:ok, Map.delete(field, :deletion)}
  end

  def dirty(nil), do: %{}

  def dirty(text) do
    for {{:entry, key}, %{initial: initial, value: value}} <- text.fields,
        not is_row_key(key),
        initial != value,
        into: %{},
        do: {key, value}
  end

  def pending?(field), do: field.rev > 0 and field[:saved_rev] != field.rev

  # In a working copy what somebody has put there is a change also where the entry has the
  # same: the revision has something else
  def chosen?(%{operation: %{copy?: true, author_id: author}}), do: not is_nil(author)
  def chosen?(_field), do: false

  def block_values(nil, _, _), do: []

  def block_values(text, field, uid) do
    for {{:block, ^field, ^uid, path}, %{rev: rev, value: value}} <- text.fields, rev > 0, do: {path, value}
  end

  @doc "Whether the input of the block `uid` at `target` (`Ops.text_target/1`) is bound to a document."
  def bound_block?(nil, _field, _uid, _target), do: false

  def bound_block?(text, field, uid, target) do
    Enum.any?(text.fields, &match?({{:block, ^field, ^uid, _}, %{target: ^target, snapshot: _}}, &1))
  end

  def track_target(text, {:block, _, _, _} = key, target) when is_list(target),
    do: put_in(text.fields[key].target, Ops.text_target(target))

  def track_target(text, _, _), do: text

  def validate(text, field, {:set_fields, uid, changes, :validate}, revision) do
    targets =
      for {{:block, ^field, ^uid, _}, %{rev: rev, target: target, value: value}} <- (text && text.fields) || %{},
          rev > 0,
          into: %{},
          do: {target, value}

    changes = Enum.map(changes, &Ops.protect_text(&1, targets))
    {:set_fields, uid, changes, revision}
  end

  def reconcile(nil, _, _, _), do: {[], nil}

  def reconcile(text, field, state, base) do
    changes =
      for {{:block, ^field, uid, path} = key, binding} <- text.fields,
          value = Ops.text_value(state, uid, path, base),
          value not in [:error, {:ok, binding.value}],
          into: %{},
          do: {key, if(value == :removed, do: :removed, else: elem(value, 1))}

    replace(text, changes)
  end

  # A rich binding cannot also be opened as plain text. Without a
  # snapshot even the rich editor can only display the retained HTML.
  def rich_fields(nil), do: %{}

  def rich_fields(text) do
    for {{:entry, key}, %{kind: :rich} = field} <- text.fields, is_atom(key), into: %{} do
      {key, if(retained?(field), do: :retained, else: :rich)}
    end
  end

  def retained?(%{kind: :rich} = field), do: not Map.has_key?(field, :snapshot)
  def retained?(_), do: false

  def versions(nil), do: %{}

  def versions(text) do
    for {{:entry, key}, field} <- text.fields, field.rev > 0, into: %{} do
      # An earlier write can land after a working copy. Its replacement
      # is then pending like any other edit, even without a Yjs snapshot.
      stored? = is_atom(key) and retained?(field) and field.initial == field.value
      {key, if(stored?, do: :stored, else: {field.name, field.rev})}
    end
  end

  # An outside writer's struct says nothing sure of the rows of an
  # association. A read has to load those an editor has touched.
  def verification(_, latest, entry, :outside, text),
    do: %{seen: latest, schema: entry.__struct__, associations: associations(text, entry)}

  # Keep the writer's own leaves if another save invalidates the read.
  def verification({:verified, request}, latest, _, _, _), do: %{request | seen: latest}

  def verification(_, latest, entry, {:working_copy, _}, text),
    do: %{seen: latest, associations: associations(text, entry)}

  def verification(_, latest, entry, {:save, versions, _}, text),
    do: %{seen: latest, written: written(reading(text, entry), versions)}

  defp associations(nil, _), do: []

  defp associations(text, %schema{}) do
    for({:entry, key} <- Map.keys(text.fields), is_row_key(key), uniq: true, do: Rows.field(key))
    |> Enum.filter(&(&1 in schema.__schema__(:associations)))
  end

  # A read is authoritative only until the next write. Every field an editor
  # touched needs one, as the writer's own struct can hold stale columns.
  def verify?({:working_copy, _}, {:verified, %{seen: seen}}, current, _), do: seen != current
  def verify?({:working_copy, _}, _, _, _), do: true

  def verify?(:outside, {:verified, request}, current, text), do: request.seen != current or untold?(text, request)
  def verify?(:outside, _, _, text), do: entry_fields?(text)
  def verify?(_, {:verified, %{seen: seen}}, current, _), do: seen != current
  def verify?({:save, _, _}, seen, current, text), do: seen != current or entry_fields?(text)

  defp entry_fields?(nil), do: false
  defp entry_fields?(text), do: Enum.any?(text.fields, &match?({{:entry, _}, _}, &1))

  # An editor touched another list while the read was made
  defp untold?(nil, _), do: false

  defp untold?(text, %{schema: schema, associations: read}),
    do: associations(text, struct(schema)) -- read != []

  def written(entry, versions, _names \\ nil) do
    for {key, version} <- versions,
        value <- [stored(entry, key)],
        value not in [:removed, :unloaded],
        into: %{},
        do: {key, {version, value}}
  end

  @doc "`entry` as the session's registers name its rows."
  def reading(nil, entry), do: entry

  def reading(text, entry) do
    registers = Rows.registers(text.fields)
    if registers == %{}, do: entry, else: Rows.read(entry, registers)
  end

  # A scoped read supplies the baseline for every leaf. Only a value on
  # the same row that still matches this write can be its normalization.
  def confirmed({:verified, %{written: written}}, entry, {:save, _, _}, writes) do
    versions =
      for {key, {version, value}} <- written, still?(key, value, stored(entry, key)), into: %{}, do: {key, version}

    {:verified, versions, writes}
  end

  def confirmed(_, _, :outside, writes), do: {:outside, writes}
  def confirmed(_, _, {:working_copy, replaced}, writes), do: {:working_copy, replaced, writes}
  def confirmed(_, _, mode, _), do: mode

  # Another write can have added a row since. The rows both hold tell
  # whether this one's order is still there.
  defp still?({:order, _, _, _}, written, stored) when is_list(stored),
    do: Rows.common(written, stored) == Rows.common(stored, written)

  defp still?(_, written, stored), do: written == stored

  def safe?(key, value, rich) do
    Sensitive.safe?(value) and (is_nil(value) or not rich?(key, rich) or Brando.RichText.sanitize_html(value) != :error)
  end

  # A row's input is rich text wherever the row is.
  def rich?({:leaf, list, _, name}, rich), do: {:leaf, Rows.shape(list), name} in rich
  def rich?(key, rich), do: key in rich

  # A plain alternate form or an outside writer can store literal text
  # that a rich editor would refuse. Invalidate a pristine binding without
  # retaining that markup, and leave an existing correction pending.
  def safe_baseline(nil, entry, _, _), do: entry

  def safe_baseline(text, entry, rich, mode) do
    read = reading(text, entry)

    for {{:entry, key}, field} <- text.fields,
        is_atom(key) or match?({:leaf, _, _, _}, key),
        value = stored(read, key),
        value != :unloaded,
        not safe?(key, value, rich),
        reduce: read do
      acc ->
        keep? = pending?(field) and not superseded?(mode, key, field)
        withhold(acc, key, if(keep?, do: :unloaded, else: :removed))
    end
  end

  defp withhold(%Rows.Read{} = read, key, state) when is_row_key(key), do: put_in(read.overrides[key], state)
  defp withhold(%Rows.Read{} = read, key, state), do: %{read | entry: Map.put(read.entry, key, state)}
  defp withhold(entry, key, state), do: Map.put(entry, key, state)

  defp superseded?({:verified, versions, _}, key, %{operation: op}), do: versions[key] == {:private, op}
  defp superseded?(_, _, _), do: false

  # A save covers only the roots and revisions it collected. An edit that
  # arrived later is still pending, even if it restored the original text.
  def saved(nil, _, _), do: {[], nil, []}

  def saved(text, entry, mode) do
    read = reading(text, entry)

    {fields, reset, unloaded} =
      Enum.reduce(text.fields, {text.fields, %{}, []}, fn
        {{:entry, key} = id, field}, acc ->
          stored = stored(read, key)
          field = moves(key, field, stored)
          value = baseline(key, field, stored)
          decision = decision(mode, key, field, value)
          record_saved(acc, id, field, replaced(mode, decision, value), decision)

        _, acc ->
          acc
      end)

    {names, text} = replace(%{text | fields: fields}, reset, :saved)
    {names, text, unloaded}
  end

  # What a saved working copy replaced in a row that isn't stored goes. The copy
  # can have started a row by the same name: a gallery, or that of a has_one.
  defp replaced({:working_copy, _, _}, :take, :unloaded), do: :removed
  defp replaced(_, _, value), do: value

  # A row added while the save ran leaves the order pending, but not the
  # moves the save has stored.
  defp moves({:order, _, _, _}, field, stored) when is_list(stored), do: Rows.settle_moves(field, stored)
  defp moves(_, field, _), do: field

  # A row no write has stored yet keeps its place in the order.
  defp baseline({:order, _, _, _}, field, stored) when is_list(stored), do: Rows.conform(field.value, stored)
  defp baseline(_, field, stored), do: field_value(field.kind, stored)

  defp record_saved({fields, reset, unloaded}, {:entry, key}, _, :unloaded, _), do: {fields, reset, [key | unloaded]}
  defp record_saved({fields, reset, unloaded}, id, _, :removed, _), do: {fields, Map.put(reset, id, :removed), unloaded}

  defp record_saved({fields, reset, unloaded}, id, field, value, decision) do
    reset = if decision == :take and value != field.value, do: Map.put(reset, id, value), else: reset

    field = Map.delete(field, :deferred)

    field =
      case decision do
        :take -> Map.put(field, :saved_rev, field.rev)
        :keep when value != field.value -> Map.delete(field, :saved_rev)
        {:defer, writers} when value != field.value -> Map.put(field, :deferred, writers)
        _ -> field
      end

    {Map.put(fields, id, %{field | initial: value}), reset, unloaded}
  end

  # Only what is unsaved can stay. What somebody has saved while the copy was open is
  # in the entry the copy wrote, or it wrote over it. A save can have written, and its
  # form not have said so yet.
  defp decision({:working_copy, replaced, writes}, key, %{operation: op} = field, value) do
    written? = Enum.any?(writes, fn {_, write} -> write[key] == {{field.name, field.rev}, field.value} end)
    # Typing that ends at what was stored is nobody's change, as in `outside_value/3`
    back? = earlier(key, field, writes) == %{} and field.initial == field.value and not chosen?(field)
    unsaved? = value == :unloaded or (pending?(field) and not written? and not back?)
    if replaced[key] != op and unsaved?, do: :keep, else: :take
  end

  defp decision({:working_copy, _, _}, _, _, _), do: :take

  # A form can be the first to read an outside replacement. Apply the
  # same pristine check before moving the baseline in either case.
  defp decision({:verified, versions, writes}, key, field, value) do
    cond do
      versions[key] == {field.name, field.rev} -> :take
      value == field.value -> :keep
      true -> outside(key, field, value, writes)
    end
  end

  defp decision({:outside, writes}, key, field, value), do: outside(key, field, value, writes)

  defp decision({:save, _, _}, _, %{rev: 0}, _), do: :take

  defp decision({:save, versions, _}, key, field, _),
    do: if(versions[key] == {field.name, field.rev}, do: :take, else: :keep)

  # An undo can equal the old baseline. A saved revision is pending
  # again if an older write landed on top of it. Until the context
  # returns we may already see its normalization. Move the baseline
  # but retain the saved revision so a distinct outside value can be
  # accepted once we know what the earlier writer actually stored.
  defp outside(key, field, value, writes), do: outside_value(field, value, earlier(key, field, writes))

  # The saves under way that have the field as it was before
  defp earlier(key, %{name: name, rev: rev}, writes),
    do:
      for({token, write} <- writes, {other, result} <- [write[key]], other != {name, rev}, into: %{}, do: {token, result})

  defp outside_value(field, value, earlier) when earlier == %{} do
    same? = field.initial == field.value and not chosen?(field)
    if same? and not (field.value == value and pending?(field)), do: :take, else: :keep
  end

  defp outside_value(field, value, earlier) do
    cond do
      field[:saved_rev] != field.rev or value in Map.values(earlier) -> :keep
      # A missing result (e.g. after grace) cannot be ruled out by a
      # different writer returning. Keep this revision pending.
      Enum.any?(Map.get(field, :deferred, []), &(not is_map_key(earlier, &1))) -> :keep
      true -> defer(for {token, :pending} <- earlier, do: token)
    end
  end

  defp defer([]), do: :take
  defp defer(tokens), do: {:defer, tokens}

  # Reconsider only the observation that this collection delayed, on
  # the very same saved revision. Its scoped value is already in initial.
  def refused(text, token, collected) do
    {fields, reset, []} =
      for {key, {_, :pending}} <- collected,
          id = {:entry, key},
          %{deferred: tokens} = field <- [text.fields[id]],
          token in tokens,
          reduce: {text.fields, %{}, []} do
        acc ->
          decision = if field.saved_rev == field.rev, do: defer(List.delete(tokens, token)), else: :keep
          record_saved(acc, id, field, field.initial, decision)
      end

    replace(%{text | fields: fields}, reset, :saved)
  end

  # Reset a binding and its Yjs clocks together. Never let a delayed bind
  # choose a new seed from a form that has not seen the replacement yet.
  def replace(text, changes), do: replace(text, changes, :edit)

  defp replace(nil, _, _), do: {[], nil}
  defp replace(text, changes, _) when changes == %{}, do: {[], text}

  defp replace(text, changes, source) do
    {names, next} = drop(text, fn key, _ -> Map.has_key?(changes, key) end)

    next =
      Enum.reduce(Map.take(changes, Map.keys(text.fields)), next, fn
        {_, :removed}, acc ->
          acc

        {key, value}, acc ->
          old = text.fields[key]

          case reset_field(acc, key, old.kind, value) do
            {:ok, _, acc} ->
              update_in(acc.fields[key], &replacement(&1, old, source))

            :error when source == :saved and old.kind == :rich and is_binary(value) ->
              # Keep the exact saved HTML for form overlays even if it cannot
              # seed Yjs. Without a snapshot no stale form can bind or edit it.
              put_in(acc.fields[key], replacement(new_field(:rich, value), old, source))

            :error ->
              acc
          end
      end)

    {names, next}
  end

  defp reset_field(text, key, :input, value) do
    field = new_field(:input, value)
    {:ok, field, put_in(text.fields[key], field)}
  end

  defp reset_field(text, key, kind, value), do: bind(text, key, kind, value)

  # A normalization starts a new binding on a saved revision. An
  # explicit edit such as a draft restore still needs to be saved.
  defp replacement(fresh, old, source) do
    metadata = Map.take(old, [:operation, :order, :sequences, :settled, :observed, :row_id, :named])
    fresh = Map.merge(%{fresh | initial: old.initial, target: old.target, rev: 1}, metadata)
    if source == :saved, do: fresh |> Map.put(:saved_rev, 1) |> taken_out(), else: fresh
  end

  # A row that a write took out was added by its author, who removed nothing: what
  # they have typed in it since is theirs still
  defp taken_out(%{value: :absent, operation: %{} = operation} = field),
    do: %{field | operation: %{operation | author_id: nil}}

  defp taken_out(field), do: field

  def stored(%Rows.Read{} = read, key) when is_row_key(key), do: Rows.stored(read, key)
  def stored(%Rows.Read{entry: entry}, key), do: stored(entry, key)

  def stored(entry, {key, language}), do: Rows.languages(Map.get(entry, key))[language] || ""
  def stored(entry, key), do: Map.get(entry, key)

  def values(nil), do: %{}

  def values(text) do
    for {{:entry, key}, %{rev: rev, value: value}} <- text.fields,
        rev > 0,
        not is_row_key(key),
        into: %{},
        do: {key, value}
  end

  def drop(nil, _predicate), do: {[], nil}

  def drop(text, predicate) do
    {drop, keep} = Enum.split_with(text.fields, fn {key, field} -> predicate.(key, field) end)

    if drop == [] do
      {[], text}
    else
      # Rebuild from the surviving snapshots so replaced roots and their
      # tombstones can be freed while other editors keep their undo history.
      next = if text.doc, do: new(), else: %__MODULE__{}
      names = MapSet.new(keep, fn {_, field} -> field.name end)
      for {_, %{snapshot: snapshot}} <- keep, do: :ok = Yex.apply_update(next.doc, snapshot)
      clients = Map.filter(text.clients, fn {_, name} -> MapSet.member?(names, name) end)
      names = for {_, field} <- drop, field.kind != :input, do: field.name
      {names, %{next | fields: Map.new(keep), clients: clients, retired: text.retired}}
    end
  end
end

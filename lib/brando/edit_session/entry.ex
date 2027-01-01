defmodule Brando.EditSession.Entry do
  @moduledoc """
  Ordinary inputs and bound text share the field, its version and the
  collection in EditSession.Text. The editor's operation is independent
  of that version. Its identity travels with retries, across a rebind and
  through a replica rejoining a new session.

  A list's rows are registers too: which rows it has, their order, and each
  row's inputs (`Brando.EditSession.Rows`). Every rule here holds for them.
  Only an order's new value is worked out here rather than sent: an editor
  says which row goes after which, and the session puts it into the order it
  has by then.

  The live order is assigned only here, on the node hosting the entry.
  A returning replica offers its last observation, including saved versions,
  with the original order. Replaying observations in either order therefore
  gives the same result, even if an editor with no edits joined first.
  """

  import Brando.EditSession.RowKey

  alias Brando.EditSession.Rows
  alias Brando.EditSession.Text

  def path({kind, list, row, name}), do: Enum.map([kind | list] ++ List.wrap(row) ++ path_leaf(name), &to_string/1)
  def path({field, locale}), do: [to_string(field), locale]
  def path(field), do: [to_string(field)]

  defp path_leaf(nil), do: []
  defp path_leaf(name) when is_tuple(name), do: Tuple.to_list(name)
  defp path_leaf(name), do: [name]

  def parent(key) when is_row_key(key), do: Rows.field(key)
  def parent({field, _}), do: field
  def parent(field), do: field

  # What a row register knows beside its value: the id reserved for an added
  # row, the keys of a list without ids, who moved which row, and where in the
  # list an input was, for its author when the row is gone.
  @rows [:row_id, :named, :moved, :where]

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
    |> Map.take([
      :operation,
      :order,
      :sequences,
      :contributors,
      :settled,
      :observed,
      :value,
      :initial,
      :displaced | @rows
    ])
    |> Map.put(:pending?, Text.pending?(field))
    |> Map.put(:version, {field.name, field.rev})
  end

  # The last operation identifies a write. Every contributor to a
  # shared text since the last save can recover its merged value, and
  # everyone who has moved a row of a list their move.
  def authored?(%{pending?: true, operation: _} = held, user_id),
    do: takes_back?(held, user_id) or is_map_key(held[:contributors] || %{}, user_id)

  def authored?(_, _), do: false

  # Whether going back to what is stored takes something of this editor's out
  # of the register: the last edit, or in an order a move, whoever moved last.
  def takes_back?(%{operation: op} = held, user_id),
    do: op.author_id == user_id or Enum.any?(held[:moved] || %{}, fn {_, id} -> id == user_id end)

  # Whose change to a register an editor's page hasn't shown, with what there is now,
  # `{:by, author_id, value}`, or nil when their own is the last, or it still has what
  # the page showed (`shows?`, `TypedInput.shown/2`). To have typed in a text before
  # somebody else did is not to have seen it. A page that doesn't say what it showed is
  # told of what isn't saved.
  def changed_since(held, user_id, shown, shows?) do
    op = held[:operation]
    known = Enum.reject(shown, &is_nil/1)
    changed? = if known == [], do: held[:pending?] == true, else: not Enum.any?(known, shows?)
    if changed? and op[:author_id] != user_id, do: {:by, op[:author_id], held[:value]}
  end

  # No order or authorship is assigned for a redelivered Yjs update.
  def bound(text, {:entry, key} = id, client, epoch, identity) do
    op = operation(client, key, identity, :text)
    field = text.fields[id]

    # Text.update already advanced the revision. Keep each contributor's
    # original edit order, which survives a new binding on rejoin.
    contributors =
      if field[:operation] && field[:saved_rev] != field.rev - 1 do
        (field[:contributors] || %{})
        |> Map.put(field.operation.author_id, field.order)
        |> Map.delete(op.author_id)
      else
        %{}
      end

    field = field |> accept(op, epoch, text.retired[key]) |> Map.put(:contributors, contributors)
    {replica(field), put_field(text, id, field)}
  end

  def bound(text, _, _, _, _), do: {nil, text}

  # The edits of one event have one identity between them, also when several
  # are to one register (the moves of a drag). Whether it was delivered before
  # is told from what the registers held when it came.
  #
  # Edits that were compared with what registers had (`compared/3`) aren't made when one
  # of those is another by now. What there is comes back in their place.
  def edit(before, edits, client, epoch) do
    names = if before && Enum.any?(edits, &is_row_key(&1.key)), do: before.fields |> Rows.registers() |> Rows.names()

    Enum.reduce(edits, {%{}, [], before}, fn edit, {changes, resets, text} = acc ->
      edit = named(edit, names)
      id = {:entry, edit.key}
      previous = text && text.fields[id]
      retired = text && text.retired[edit.key]
      op = operation(client, edit.key, edit.identity, edit.source)
      edit = placed(edit, previous, client)

      with :ok <- as_compared(before, edit),
           true <- current?(previous, edit, client),
           true <- fresh?(before && (before.retired[edit.key] || before.fields[id]), op),
           {:ok, names, next} <- Text.input(text, id, edit.value, edit.initial, edit.source not in [:input, :derived]) do
        field = next.fields[id] |> moved(edit, previous, op) |> located(edit) |> accept(op, epoch, retired)
        field = mark_discarded(field, edit, client)
        {Map.put(changes, edit.key, replica(field)), names ++ resets, put_field(next, id, field)}
      else
        :another -> {Map.merge(changes, there(before, edit)), resets, text}
        _ -> acc
      end
    end)
  end

  @doc """
  `identity`, for the edits of an event that was compared with `held`, what the editor's
  replica has of the register `key`. With several, it is about them all.
  """
  @spec compared(map() | nil, term(), map() | nil) :: map()
  def compared(identity, key, held) do
    identity = identity || %{}
    Map.put(identity, :compared, Map.put(identity[:compared] || %{}, key, held[:order]))
  end

  @doc "The same for all there is in a row, as the editor's replica has it in its `registers`."
  @spec compared_row(map() | nil, Rows.list_address(), String.t(), map()) :: map()
  def compared_row(identity, list, row, registers),
    do: compared(identity, {:row, list, row, nil}, %{order: last_order(registers, list, row)})

  # Of anything in it, nil when nobody has touched it
  defp last_order(registers, list, row),
    do: registers |> Rows.within(list, row) |> Enum.map(fn {_key, held} -> held.order end) |> Enum.max(fn -> nil end)

  @doc "Whether what is `held` came from the event with `identity`."
  def from?(held, identity), do: match?(%{operation: %{id: _}}, held) and held.operation.id == event_id(identity)

  # A register that is gone has nothing to say
  defp as_compared(%Text{} = text, %{identity: %{compared: compared}}) do
    if Enum.any?(compared, fn {key, order} -> order(text, key) not in [nil, order] end), do: :another, else: :ok
  end

  defp as_compared(_text, _edit), do: :ok

  defp order(text, {:row, list, row, _}), do: text.fields |> Rows.registers() |> last_order(list, row)
  defp order(text, key), do: (text.fields[{:entry, key}] || text.retired[key])[:order]

  # What there is of all that it was compared with, for the editor's replica
  defp there(text, %{identity: %{compared: compared}}) do
    for {compared, _order} <- compared, key <- keys(text, compared), into: %{} do
      case text.fields[{:entry, key}] do
        nil -> {key, text.retired[key]}
        field -> {key, replica(field)}
      end
    end
  end

  defp keys(text, {:row, list, row, _}), do: text.fields |> Rows.registers() |> Rows.within(list, row) |> Map.keys()
  defp keys(text, key), do: if(order(text, key), do: [key], else: [])

  defp event_id(%{compared: _} = identity), do: with(id when id == %{} <- Map.delete(identity, :compared), do: nil)
  defp event_id(identity), do: identity

  defp located(field, %{where: where}), do: Map.put(field, :where, where)
  defp located(field, _edit), do: field

  # An editor can still know a row by another name than the session does.
  defp named(%{key: key} = edit, %{aliases: aliases} = names) when is_row_key(key) and aliases != %{} do
    {_, list, _, _} = key = Rows.canonical(key, names)
    edit = %{edit | key: key, identity: compared_by_name(edit.identity, names)}

    case edit do
      %{place: {row, anchor}} ->
        name = &Rows.canonical_row(list, &1, names)

        %{
          edit
          | place: {name.(row), name.(anchor)},
            base: Enum.map(edit.base, name),
            initial: Enum.map(edit.initial, name)
        }

      _ ->
        edit
    end
  end

  defp named(edit, _), do: edit

  defp compared_by_name(%{compared: compared} = identity, names),
    do: %{identity | compared: Map.new(compared, fn {key, order} -> {Rows.canonical(key, names), order} end)}

  defp compared_by_name(identity, _names), do: identity

  defp placed(%{place: place, base: base} = edit, previous, _),
    do: Map.put(edit, :value, Rows.place(previous[:value], base, place))

  # Only the rows this editor moved go back. The order also has the places of
  # rows not stored yet, and what others have moved.
  defp placed(%{key: {:order, _, _, _}, source: :discard, value: stored} = edit, %{value: value} = previous, client) do
    mine = for {row, id} <- previous[:moved] || %{}, id == client.user_id, do: row
    %{edit | value: Rows.put_back(value, stored, mine)}
  end

  defp placed(edit, _, _), do: edit

  defp moved(field, %{place: {row, _}, move?: true}, previous, op) do
    earlier = if previous && Text.pending?(previous), do: previous[:moved]
    Map.put(field, :moved, Map.put(earlier || %{}, row, op.author_id))
  end

  defp moved(field, %{place: _}, previous, _),
    do: if(previous && Text.pending?(previous), do: field, else: Map.delete(field, :moved))

  defp moved(field, _, _, _), do: field

  # The ids the added rows of a write are to be stored under. Each is
  # reserved once: a row that has one keeps it, whoever writes it next.
  def reserve(text, ids, client, epoch) do
    names = if text, do: text.fields |> Rows.registers() |> Rows.names(), else: Rows.names(%{})

    Enum.reduce(ids, {%{}, text}, fn {{list, row}, row_id}, {changes, text} ->
      list = Rows.canonical_list(list, names)
      key = Rows.member(list, Rows.canonical_row(list, row, names))
      id = {:entry, key}

      case text && text.fields[id] do
        %{row_id: row_id} = field when not is_nil(row_id) ->
          {Map.put(changes, key, replica(field)), text}

        nil ->
          # A row every form with this entry shows (a new entry's default
          # row, a pending translation's) that nobody has touched.
          {:ok, [], next} = Text.input(text, id, :present, :absent, true)
          op = operation(client, key, nil, :default)
          field = next.fields[id] |> accept(op, epoch, nil) |> Map.put(:row_id, row_id)
          {Map.put(changes, key, replica(field)), put_field(next, id, field)}

        field ->
          field = Map.put(field, :row_id, row_id)
          {Map.put(changes, key, replica(field)), put_field(text, id, field)}
      end
    end)
  end

  defp mark_discarded(field, %{source: :discard}, client) do
    case Map.reject(field[:moved] || %{}, fn {_, id} -> id == client.user_id end) do
      theirs when theirs == %{} ->
        field |> Map.delete(:moved) |> Map.merge(%{initial: field.value, saved_rev: field.rev})

      # What is left of the order is the work of those who moved the others
      theirs ->
        Map.merge(field, %{moved: theirs, operation: %{field.operation | author_id: theirs |> Map.values() |> hd()}})
    end
  end

  defp mark_discarded(field, _, _), do: field

  # Loading a synchronized translation discards just the editor's own
  # pending edits, and only if they have not been superseded in the meantime.
  defp current?(field, %{source: :discard, order: expected}, client),
    do: not is_nil(field) and field[:order] == expected and takes_back?(field, client.user_id)

  # A row is added once and stays removed until someone undoes that. Asking
  # for what a register holds already changes nothing.
  defp current?(field, %{key: {:member, _, _, _}, value: value} = edit, _) do
    case field do
      nil -> value != edit.initial
      %{value: ^value} -> false
      %{value: :absent} -> edit[:undo?] == true
      _ -> true
    end
  end

  defp current?(field, %{key: {:order, _, _, _}, value: value, initial: initial}, _),
    do: value != if(field, do: field.value, else: initial)

  # Restore a hidden action only into an empty session field. A live
  # operation the recovering form cannot see must survive the restore.
  defp current?(field, %{source: :action, order: nil}, _), do: is_nil(field[:order])

  # A generated slug belongs to the source edit. A manual value that
  # arrived while the source was being cast takes precedence.
  defp current?(field, %{source: :derived, order: expected}, _), do: field[:order] == expected

  defp current?(_, _, _), do: true

  defp operation(client, key, identity, source) do
    operation = %{
      id: event_id(identity) || Ecto.UUID.generate(),
      path: path(key),
      author_id: client.user_id,
      form: client[:form],
      creation_id: client[:creation_id],
      source: source
    }

    if client[:copy?], do: Map.put(operation, :copy?, true), else: operation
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
    sequences = maxima(field[:sequences], retired[:sequences])

    sequences =
      case op.id do
        %{stream: stream, sequence: n} -> Map.put(sequences, {op.author_id, stream}, n)
        _ -> sequences
      end

    field
    |> Map.drop([:contributors, :displaced])
    |> Map.merge(%{operation: op, order: order(epoch), sequences: sequences})
  end

  defp order(epoch), do: {epoch, System.unique_integer([:positive, :monotonic])}

  # One rule for the session and each returning editor. The edit keeps its
  # original order. A verified baseline can settle that edit, or advance
  # the base under a later edit. Every observation contributes its stream
  # counters and the identities of any Yjs contributions already saved.
  def reconcile(nil, incoming), do: incoming

  def reconcile(current, incoming) do
    {edit, other} = if newer?(incoming, current), do: {incoming, current}, else: {current, incoming}
    baseline = if observed(incoming) > observed(current), do: incoming, else: current

    edit
    |> remember_write(other)
    |> advance_baseline(baseline)
    |> Map.put(:sequences, maxima(current.sequences, incoming.sequences))
    |> settle(maxima(current[:settled], incoming[:settled]))
    |> keep_rows(other)
  end

  # An id or a name learned on either side holds, whichever edit is newer.
  # So does the place of a row only the older order knows.
  defp keep_rows(edit, %{row_id: id}) when not is_nil(id), do: Map.update(edit, :row_id, id, &min(&1 || id, id))
  defp keep_rows(%{operation: %{path: ["order" | _]}} = edit, other), do: keep_order(edit, other)
  defp keep_rows(edit, _), do: edit

  defp keep_order(edit, other) do
    named = Rows.keep_named(edit[:named], other[:named])
    edit = if named == [], do: edit, else: Map.put(edit, :named, named)
    known? = is_list(edit[:value]) and is_list(other[:value])
    if known?, do: %{edit | value: Rows.merge(edit.value, other.value)}, else: edit
  end

  defp newer?(%{order: order, operation: op} = a, %{order: order, operation: op} = b),
    do: status(a) > status(b)

  defp newer?(a, b), do: a.order > b.order

  # A baseline learned from another write cannot outrank proof of this
  # edit. A later write can still make a previously saved edit pending.
  defp status(field), do: {confirmed?(field), observed(field)}

  defp confirmed?(field),
    do: field[:pending?] != true or field[:settled][field.operation.author_id] == field.order

  defp observed(field), do: {field[:observed] || 0, field[:retired?] == true}

  # The scoped read replaces a saved value. If a second notice proves an
  # earlier edit was written over it, only a replica that saw this exact
  # operation can restore the input (which may have been normalized).
  defp remember_write(%{displaced: :unseen, operation: op} = edit, %{operation: op, value: value} = other),
    do: %{edit | displaced: Map.get(other, :displaced, {:seen, value})}

  defp remember_write(edit, _), do: edit

  defp edited_value(%{displaced: {:seen, value}}), do: value
  defp edited_value(field), do: field.value

  def allowed?(%{displaced: {:seen, input}, value: value}, allowed?), do: allowed?.(value) and allowed?.(input)
  def allowed?(field, allowed?), do: allowed?.(field.value)

  # Commit order is independent of edit order. A late write of an older
  # edit can displace a confirmed value. Matching the row only settles an
  # edit if that edit itself was verified, even when the proofs arrive apart.
  defp advance_baseline(%{pending?: _} = edit, %{observed: at} = baseline) do
    if observed(baseline) > observed(edit) do
      initial = Text.field_value(edit.operation.source, baseline[:initial])
      value = Text.field_value(edit.operation.source, edited_value(edit))
      pending? = not confirmed?(edit) or value != initial
      edit |> Map.delete(:displaced) |> Map.merge(%{initial: initial, value: value, observed: at, pending?: pending?})
    else
      edit
    end
  end

  defp advance_baseline(edit, _), do: edit

  defp maxima(nil, b), do: b || %{}
  defp maxima(a, nil), do: a
  defp maxima(a, b), do: Map.merge(a, b, fn _, left, right -> max(left, right) end)

  defp settle(field, settled) when settled == %{}, do: field

  defp settle(field, settled) do
    field = Map.put(field, :settled, settled)

    case field do
      %{contributors: authors} ->
        %{field | contributors: Map.reject(authors, fn {id, order} -> settled[id] == order end)}

      _ ->
        field
    end
  end

  def restore(text, held) do
    {names, text, held} = unify(text, held)

    Enum.reduce(held, {%{}, names, text}, fn {key, replica}, {changes, resets, text} = acc ->
      id = {:entry, key}
      field = text && text.fields[id]
      previous = text && (text.retired[key] || current(field))
      resolved = reconcile(previous, Text.for_binding(replica, field[:kind]))

      with true <- resolved != previous,
           {:ok, names, restored, next} <- restore_field(text, id, resolved) do
        {Map.put(changes, key, restored), names ++ resets, next}
      else
        _ -> acc
      end
    end)
  end

  defp current(%{operation: _} = field), do: replica(field)
  defp current(_), do: nil

  # A returning editor can be the one who knows that two names are one row.
  # What the session holds under the other name joins what was brought back.
  defp unify(text, held) do
    registers = project(text) |> Rows.registers()
    names = held |> Rows.registers() |> Map.merge(registers, fn _, a, b -> reconcile(a, b) end) |> Rows.names()

    if names.aliases == %{} do
      {[], text, held}
    else
      renamed = Map.filter(registers, fn {key, _} -> renamed?(key, registers[key], names) end)
      drop = MapSet.new(renamed, fn {key, _} -> {:entry, key} end)
      {resets, text} = Text.drop(text, fn id, _ -> id in drop end)

      held =
        Enum.reduce(
          [renamed, held],
          %{},
          &Map.merge(&2, Rows.rename(&1, names, fn a, b -> reconcile(a, b) end), fn _, a, b -> reconcile(a, b) end)
        )

      {resets, text, held}
    end
  end

  defp renamed?(key, register, names),
    do: Rows.rename(%{key => register}, names, fn a, _ -> a end) != %{key => register}

  defp restore_field(text, {:entry, key} = id, %{retired?: true} = marker) do
    {names, text} = Text.drop(text || %Text{}, fn current, _ -> current == id end)
    marker = retire(marker)
    {:ok, names, marker, put_in(text.retired[key], marker)}
  end

  defp restore_field(text, id, replica) do
    with {:ok, names, next} <- restore_value(text, id, replica) do
      field = Map.merge(Map.drop(next.fields[id], [:contributors, :displaced]), Map.drop(replica, [:pending?, :version]))
      field = restore_pending(field, replica.pending?)
      {:ok, names, replica(field), put_field(next, id, field)}
    end
  end

  # Learning a counter, a contribution or a new baseline does not restart
  # a binding or create a new revision of the same input.
  defp restore_value(text, id, %{order: order, value: value} = replica) do
    case text && text.fields[id] do
      %{order: ^order, value: ^value} -> {:ok, [], text}
      _ -> Text.input(text, id, value, replica.initial, true)
    end
  end

  defp restore_pending(field, true), do: Map.delete(field, :saved_rev)
  defp restore_pending(field, false), do: Map.put(field, :saved_rev, field.rev)

  # Only the baseline advances on a save. Assigning a new edit order here
  # would let an earlier input win over an edit made during verification.
  def saved(previous, text, notice \\ %{})
  def saved(_, nil, _), do: nil

  def saved(previous, text, notice) do
    at = System.unique_integer([:positive, :monotonic])

    fields =
      for {{:entry, key} = id, %{operation: _} = field} <- text.fields,
          previous.fields[id] != field or is_map_key(notice, key),
          reduce: text.fields do
        acc -> Map.put(acc, id, observe(field, notice[key], at))
      end

    retired =
      for {{:entry, key} = id, %{operation: _} = field} <- previous.fields,
          is_atom(key) and not is_map_key(fields, id),
          into: text.retired,
          do: {key, retire(observe(field, notice[key], at))}

    %{text | fields: fields, retired: retired}
  end

  defp observe(field, proof, at) do
    field
    |> Map.delete(:displaced)
    |> settle(maxima(field[:settled], proof[:settled]))
    |> Map.put(:observed, max(field[:observed] || 0, proof[:observed] || at))
  end

  defp retire(field) do
    field
    |> Map.take([:order, :operation, :sequences, :observed, :settled])
    |> Map.put(:retired?, true)
  end

  def collect(nil, _), do: %{}

  def collect(text, versions) do
    for {key, _} <- versions,
        %{operation: _} = field <- [text.fields[{:entry, key}]],
        into: %{},
        do: {key, identity(replica(field))}
  end

  def identity(field), do: Map.drop(field, [:value, :initial, :displaced])

  # The keys a save gave to the positions of a list whose rows have no ids.
  def name_rows(text, named, client, epoch) do
    Enum.reduce(named, {[], text}, fn {list, {_, rows} = positions}, {keys, text} ->
      key = Rows.order(list)
      id = {:entry, key}

      text =
        case text && text.fields[id] do
          nil ->
            {:ok, [], next} = Text.input(text, id, rows, rows, true)
            field = next.fields[id]
            field = field |> accept(operation(client, key, nil, :default), epoch, nil) |> Map.put(:saved_rev, field.rev)
            put_field(next, id, field)

          _ ->
            text
        end

      {[key | keys], update_in(text.fields[id], &Map.put(&1, :named, Rows.keep_named([positions], &1[:named])))}
    end)
  end

  # The context can normalize an edit. Fingerprint the verified column,
  # never the submitted input. Verification proves the value, but a
  # callback returning late does not move the write ahead of another.
  def confirmation(held, confirmed, entry, written_at \\ nil)

  def confirmation(held, {:verified, versions, _}, entry, written_at) do
    at = written_at || System.unique_integer([:positive, :monotonic])

    for {key, %{operation: op, version: version} = field} <- held,
        versions[key] in [version, {:private, op}],
        into: %{} do
      authors = Map.put(field[:contributors] || %{}, op.author_id, field.order)
      marker = Map.take(field, [:operation, :order, :sequences, :version | @rows])
      marker = Map.merge(marker, %{pending?: false, observed: at, settled: maxima(field[:settled], authors)})

      if versions[key] == version,
        do: {key, Map.put(marker, :fingerprint, Brando.Drafts.checksum(Text.stored(entry, key)))},
        else: {key, retire(marker)}
    end
  end

  def confirmation(_, _, _, _), do: %{}

  # A row gets its id, and a list its keys, after the write was collected.
  # An editor who knows the row by its key alone learns the id from the notice.
  def name_notice(notice, registers) do
    Map.new(notice, fn {key, marker} ->
      names = if is_row_key(key), do: Map.take(registers[key] || %{}, [:row_id, :named]), else: %{}
      {key, Map.merge(marker, names)}
    end)
  end

  # Two notices can reach a reader after both writes. Only the write
  # whose result is still readable can supply a value for its operation.
  # A private replacement instead retires the public input without a value.
  def confirmed_fields(notice, entry, rich) do
    Map.new(notice, fn {key, marker} ->
      stored = Text.stored(entry, key)

      if marker[:retired?] || not Text.safe?(key, stored, rich),
        do: {key, retire(marker)},
        else: {key, confirmed_field(marker, stored)}
    end)
  end

  # The row was saved, and is gone again
  defp confirmed_field(marker, :unloaded),
    do: marker |> Map.delete(:fingerprint) |> Map.merge(%{initial: nil, value: nil})

  defp confirmed_field(marker, stored) do
    value = Text.field_value(marker.operation.source, stored)
    {fingerprint, marker} = Map.pop(marker, :fingerprint)
    field = Map.merge(marker, %{initial: value, value: value})
    if fingerprint == Brando.Drafts.checksum(stored), do: field, else: Map.put(field, :displaced, :unseen)
  end
end

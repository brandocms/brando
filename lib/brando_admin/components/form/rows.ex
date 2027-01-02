defmodule BrandoAdmin.Components.Form.Rows do
  @moduledoc """
  The rows of an entry's lists as this form shows them: the stored rows with
  the registers of the edit session over them
  (`Brando.EditSession.Rows`). The form, the preview, a save, a recovery copy
  and the other editors all read this one projection (`project/3`), which
  goes through the Blueprint's changeset like a posted form would, with raw
  values and their errors kept.

  A posted list never reaches that cast. `Rows.Changes` turns what an
  event, a component or a restored copy changed into registers first.

  Three layers make the registers of a form (`context/2`):

    * `:layer`: rows the form opened with that nobody has touched, a new
      entry's default rows or a translation's pending version. Every form
      that loads them names them alike;
    * the session's, or `:local` in a form that has left it (a revision's
      working copy);
    * `:private`: what may not be shared, a redacted input or rich text the
      check refused. It stays in this form until it is corrected or saved.

  `shown/2` keeps what the form last drew and, by revision (`:rev`, which the
  form renders), what each later change replaced: an event is compared with
  what its browser had on screen, however far the form has moved on. A
  changeset carries what it showed itself (`base/1`).
  """

  use Phoenix.Component

  import Ecto.Query, only: [from: 2]

  alias Brando.Blueprint.Relations
  alias Brando.Blueprint.Sensitive
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Rows
  alias Brando.Galleries
  alias Brando.Videos.Video
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias Ecto.Changeset
  alias Phoenix.HTML.Form

  defstruct layer: %{},
            local: %{},
            private: %{},
            used: MapSet.new(),
            numbers: %{},
            records: %{},
            shown: %{},
            rev: 0,
            read_at: 0,
            fields_read_at: 0,
            history: [],
            gone: %{},
            dismissed: MapSet.new()

  # Events the browser can still have been sending when it drew a change
  @history 200
  @rev "_rows_rev"
  @shown "_rows_shown"
  @key "_key"
  @number "_persistent_id"
  @name "_row_name"

  defmodule Context do
    @moduledoc "One reading of a form's rows: the entry, the registers over it and what its editor may do."
    defstruct [:entry, :registers, :names, :grants, :state, :read] ++
                [stored: %{}, added: %{}, leaves: %{}, touched: MapSet.new()]
  end

  @doc """
  A reading of the rows of `entry` with `registers`, those of the edit
  session, between the form's own layers.

  A register that a save settled says nothing the stored rows don't, once the
  entry has been read again: a row that read lacks is removed, and a value it
  has instead was written since. Until then (`:read_at`) the register is
  newer than the entry.
  """
  def context(entry, registers, grants, %__MODULE__{} = state) do
    # An edit there is compared with what the session has, whatever that says (`Entry.compared/3`)
    over = fn _key, made, held -> if newer?(state, held), do: held, else: %{made | order: held.order} end
    registers = state.layer |> Map.merge(registers, over) |> Map.merge(state.private) |> Rows.unify(&Entry.reconcile/2)

    ctx = %Context{
      entry: entry,
      names: Rows.names(registers),
      grants: grants,
      state: state,
      read: Rows.read(entry, registers)
    }

    ctx |> put_stored() |> with_registers(registers)
  end

  @doc "`ctx` with `name`, which a row of `list` it knows goes by, for another name of that row."
  def put_alias(%Context{} = ctx, list, name, row), do: put_stored(put_in(ctx.names.aliases[{list, name}], row))

  # The rows of the entry's own lists by name, which finding any row in a list
  # of theirs begins with
  defp put_stored(%Context{entry: entry, names: names, grants: %{lists: lists}} = ctx),
    do: %{ctx | stored: Map.new(lists, fn {field, _} -> {field, Rows.stored_rows(entry, [field], names)} end)}

  @doc "`ctx` with `registers` in place of the ones it had, and the names it knows."
  def with_registers(%Context{} = ctx, registers) do
    leaves =
      for {{:leaf, list, row, name}, held} <- registers, not is_map_key(held, :withheld?), reduce: %{} do
        acc -> Map.update(acc, {list, row}, %{name => held}, &Map.put(&1, name, held))
      end

    added =
      for {{:member, list, _, _}, %{value: :present}} = row <- registers, reduce: %{} do
        added -> Map.update(added, list, [row], &[row | &1])
      end

    touched =
      for {{_, list, _, _}, held} <- registers,
          not is_map_key(held, :withheld?),
          around <- addresses(list),
          into: MapSet.new(),
          do: around

    %{ctx | registers: registers, added: added, leaves: leaves, touched: touched}
  end

  # A list, and those its row is in
  defp addresses([field]), do: [[field]]
  defp addresses(list), do: [list | list |> Enum.drop(-2) |> addresses()]

  @doc "The time by which a register was settled before or after a read of the entry."
  def now, do: System.unique_integer([:positive, :monotonic])

  @doc """
  Whether a register of the session says something that the entry doesn't, as the form has
  read it, and what a pending version has over that. One that a save had settled by then
  doesn't. That of an ordinary field is asked too (`EntryRows.newer?/2`). A value that no
  write has been seen with is unsaved, though one is under way with it.
  """
  def newer?(%__MODULE__{read_at: read_at}, held),
    do: held[:pending?] != false or held[:value] != held[:initial] or (held[:observed] || 0) > read_at

  def newer?(%Context{state: state}, held), do: newer?(state, held)

  def spec(%Context{grants: grants}, list), do: Grants.spec(grants.lists, list)

  ## Reading

  @doc "The rows of `list` as the form shows them, `{key, stored row or nil}` in order."
  def rows(%Context{} = ctx, list) do
    spec = spec(ctx, list)

    stored = Enum.filter(stored_rows(ctx, list), fn {row, _} -> fixed?(spec) or not removed?(ctx, list, row) end)
    keys = Enum.map(stored, &elem(&1, 0))

    added =
      ctx.added
      |> Map.get(list, [])
      |> Enum.filter(fn {_, held} -> newer?(ctx, held) end)
      |> Enum.sort_by(fn {_, held} -> held.order end)
      |> Enum.map(fn {{_, _, row, _}, _} -> row end)
      |> Enum.reject(&(&1 in keys))
      |> once_each(ctx, spec, list, stored)

    order =
      cond do
        spec.cardinality == :many -> Rows.arrange(ctx.registers[Rows.order(list)], keys, added)
        keys != [] -> keys
        true -> Enum.take(added, -1)
      end

    by_key = Map.new(stored)
    Enum.map(order, &{&1, by_key[&1]})
  end

  # A list in an added row has no stored rows
  defp stored_rows(ctx, list), do: with(rows when is_atom(rows) <- read_rows(ctx, list), do: [])

  # `Rows.stored_rows/3`
  defp read_rows(%Context{stored: stored}, [field]), do: Map.fetch!(stored, field)

  defp read_rows(ctx, list) do
    {outer, [row, field]} = Enum.split(list, -2)

    with rows when is_list(rows) <- read_rows(ctx, outer) do
      case List.keyfind(rows, row, 0) do
        {_, owner} -> Rows.named_rows(owner, field, list, ctx.names)
        nil -> :gone
      end
    end
  end

  # Ecto cannot take a row out of a relation that raises on a replace, unless
  # the row itself says that it goes (`marked/4`). Out of a has_one that updates
  # its row in place it takes it by clearing the row's foreign key, and leaves
  # a row nobody owns in its table.
  defp fixed?(%{on_replace: :raise} = spec), do: not marks?(spec)
  defp fixed?(spec), do: spec.kind == :assoc and spec.cardinality == :one and spec.on_replace == :update

  defp marks?(spec), do: spec.marks? and spec.kind == :assoc and spec.cardinality == :many

  # Two picks never point to the same, whoever stored the first of them
  defp once_each(added, _, %{pick: nil}, _, _), do: added

  defp once_each(added, ctx, spec, list, stored) do
    target = fn row ->
      case ctx.leaves[{list, row}][spec.pick] do
        %{value: value} when value not in [nil, ""] -> to_string(value)
        _ -> row
      end
    end

    held = MapSet.new(stored, fn {_, row} -> to_string(Rows.input(row, spec.pick)) end)
    added |> Enum.reject(&MapSet.member?(held, target.(&1))) |> Enum.uniq_by(target)
  end

  defp removed?(ctx, list, row) do
    held = ctx.registers[Rows.member(list, row)]
    match?(%{value: :absent}, held) and newer?(ctx, held)
  end

  @doc "The registers of the inputs of `{key, stored row or nil}`, by name: of a stored row, those the entry is behind."
  def leaves(%Context{} = ctx, list, {row, stored}) do
    held = Map.get(ctx.leaves, {list, row}, %{})
    if stored, do: Map.filter(held, fn {_, leaf} -> newer?(ctx, leaf) end), else: held
  end

  @doc "What the row has in `column`, as the document holds it: typed, stored, or neither yet."
  def value(%Context{} = ctx, list, {row, _} = held, column) do
    case leaves(ctx, list, held) do
      %{^column => %{value: value}} -> value
      _ -> with :unloaded <- Rows.stored(ctx.read, Rows.leaf(list, row, column)), do: nil
    end
  end

  @doc "What the row has, in all of its inputs and in the rows of its lists, or nil when it isn't there."
  def whole(%Context{} = ctx, list, row) do
    with {_, _} = held <- List.keyfind(rows(ctx, list), row, 0),
         do: row_params(ctx, spec(ctx, list), list, held, :collect, true)
  end

  @doc """
  Whether the entry was read without the rows of `list`, which this form then
  can't edit. A row, or an entry, that isn't stored has none yet.
  """
  def unloaded?(%Context{} = ctx, list) do
    read_rows(ctx, list) == :unloaded and
      match?(%{id: id} when not is_nil(id), if(length(list) == 1, do: ctx.entry, else: stored_owner(ctx, list)))
  end

  defp stored_owner(ctx, list) do
    {outer, [row, _]} = Enum.split(list, -2)

    with rows when is_list(rows) <- read_rows(ctx, outer),
         do: rows |> List.keyfind(row, 0) |> elem(1)
  end

  @doc "The keys of the rows of `list` the entry has stored, in its order."
  def stored_keys(%Context{} = ctx, list) do
    case read_rows(ctx, list) do
      rows when is_list(rows) -> Enum.map(rows, &elem(&1, 0))
      _ -> []
    end
  end

  @doc """
  The key of the row a one-to-one field shows before anyone has typed in it.
  Two editors who start it start the same row. After a removal the next one
  is another row.
  """
  def implicit_key(%Context{} = ctx, list) do
    Enum.find(
      Stream.concat([Rows.only_key()], Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{Rows.only_key()}-#{&1}")),
      fn key ->
        not match?(%{value: :absent}, ctx.registers[Rows.member(list, key)])
      end
    )
  end

  @doc """
  The address of the list that holds `row`, by any name of it, among those
  with the fields `shape`. A one-to-one list without a row holds the one it
  would start.
  """
  def locate(%Context{} = ctx, [field | nested], row) do
    Enum.reduce(nested, [[field]], fn field, lists ->
      for list <- lists, {key, _} <- rows(ctx, list), do: list ++ [key, field]
    end)
    |> Enum.find(fn list ->
      case rows(ctx, list) do
        [] -> spec(ctx, list).cardinality == :one and implicit_key(ctx, list) == row
        rows -> List.keymember?(rows, Rows.canonical_row(list, row, ctx.names), 0)
      end
    end)
  end

  @doc "One row by itself, as a form its inputs' conditions can read (`Visibility.hidden?/2`)."
  def row_form(%Context{} = ctx, list, row), do: ctx |> row_changeset(list, row) |> Phoenix.Component.to_form(as: "row")

  @doc """
  One row by itself, as the browser had drawn it: `shown` (`shown/2`), or when
  that isn't known, as the form has it now.
  """
  def row_struct(ctx, list, row, %{} = shown) do
    values = for {{:leaf, ^list, ^row, name}, value} <- shown, do: {name, value}
    ctx |> spec(list) |> cast_values(nil, values) |> Changeset.apply_changes()
  end

  def row_struct(ctx, list, row, _), do: ctx |> row_changeset(list, row) |> Changeset.apply_changes()

  defp row_changeset(ctx, list, row) do
    {_, stored} = List.keyfind(rows(ctx, list), row, 0, {row, nil})
    values = for {name, held} <- leaves(ctx, list, {row, stored}), do: {name, held.value}
    ctx |> spec(list) |> cast_values(stored, values)
  end

  defp cast_values(%{schema: schema, columns: columns}, stored, values) do
    params = Enum.reduce(values, %{}, fn {name, value}, params -> put_leaf(params, stored, name, value) end)
    Changeset.cast(stored || struct(schema), params, columns)
  end

  ## Projection

  @doc """
  The params of the form's lists, by field: the rows it shows, each with its
  id or key, and what is pending in it. `:show` gives those that need a cast
  to look right, `:cast` every list the form has, so that their rows are
  validated as before, `:collect` those a save writes.

  A list with nothing pending is left out where it can be: the stored rows
  are in the entry.
  """
  def project(%Context{} = ctx, purpose, fields \\ :all) do
    for {field, spec} <- ctx.grants.lists,
        fields == :all or field in fields,
        list = [field],
        project?(ctx, spec, list, purpose),
        into: %{},
        do: {field, list_params(ctx, spec, list, purpose)}
  end

  defp project?(ctx, spec, list, purpose), do: not unloaded?(ctx, list) and needed?(ctx, spec, list, purpose)

  # The entries a many_to_many points to are read again to cast them
  defp needed?(ctx, %{kind: :links}, list, _), do: touched?(ctx, list)

  defp needed?(ctx, spec, list, :collect),
    do: touched?(ctx, list) or (field_offered?(ctx, spec) and by_id?(ctx, spec, list))

  defp needed?(ctx, spec, list, purpose) do
    touched?(ctx, list) or (purpose == :cast and field_offered?(ctx, spec) and by_id?(ctx, spec, list)) or
      (not named?(ctx, spec, list) and replaceable?(spec)) or renumbered?(ctx, list, rows(ctx, list))
  end

  # Whether a cast may start a row without an id over at all
  defp replaceable?(spec), do: spec.on_replace not in [:raise, :mark_as_invalid]

  defp field_offered?(ctx, spec), do: spec.field in ctx.grants.offered

  @doc "Whether an editor changed anything in `list`, or in the lists of its rows."
  def touched?(%Context{touched: touched}, list), do: MapSet.member?(touched, list)

  # Rows a cast finds by their id. It inserts any other again, which is a change.
  defp by_id?(ctx, spec, list) do
    rows = rows(ctx, list)
    named?(ctx, spec, list) and (spec.cardinality == :many or rows != [])
  end

  defp named?(ctx, %{cardinality: :many}, list) do
    case read_rows(ctx, list) do
      rows when is_list(rows) -> Enum.all?(rows, fn {_, row} -> stored_id(row) != nil end)
      _ -> true
    end
  end

  defp named?(ctx, _, list), do: Enum.all?(rows(ctx, list), fn {_, row} -> row == nil or stored_id(row) != nil end)

  # LiveView numbers the rows of a list by position until a cast says
  # otherwise, and a row's inputs are its number's. A row that was added goes
  # by that name when it is stored.
  defp renumbered?(ctx, list, rows) do
    numbers = ctx.state.numbers[list] || %{}

    rows
    |> Enum.with_index()
    |> Enum.any?(fn {{row, stored}, index} -> Map.get(numbers, row, index) != index or renamed?(row, stored) end)
  end

  defp renamed?(_, nil), do: false
  defp renamed?(row, stored), do: (id = stored_id(stored)) != nil and row != "id-#{id}"

  defp list_params(ctx, spec, list, purpose, new? \\ false)

  defp list_params(ctx, %{kind: :links}, list, _, _), do: for({"id-" <> id, _} <- rows(ctx, list), do: id)

  defp list_params(ctx, spec, list, purpose, new?) do
    rows = rows(ctx, list)
    params = Enum.map(rows, &row_params(ctx, spec, list, &1, purpose, new?)) ++ marked(ctx, spec, list, rows)

    case {params, spec} do
      {[], %{kind: :assoc, cardinality: :one}} -> nil
      {[], _} -> ""
      {[row | _], %{cardinality: :one}} -> row
      _ -> params |> Enum.with_index() |> Map.new(fn {row, index} -> {Integer.to_string(index), row} end)
    end
  end

  # The removed rows of a list that Ecto takes none out of by itself. Each is
  # cast once more, to say that it goes.
  defp marked(ctx, spec, list, rows) do
    if marks?(spec) and not replaceable?(spec) do
      for {row, stored} <- stored_rows(ctx, list),
          not List.keymember?(rows, row, 0),
          do: %{"id" => to_string(stored.id), "marked_as_deleted" => "true"}
    else
      []
    end
  end

  # `new?`: the row is in one that the cast starts over
  defp row_params(ctx, spec, list, {row, stored}, purpose, new?) do
    new? = new? or starts_over?(spec, stored)
    params = named_params(spec, row, stored, new?)
    params = if purpose == :collect, do: params, else: number(params, ctx, list, row)
    params = if purpose != :collect and renamed?(row, stored), do: Map.put(params, @name, row), else: params

    ctx
    |> leaves(list, {row, stored})
    |> Enum.reduce(params, fn {name, held}, params -> put_leaf(params, stored, name, held.value) end)
    |> put_nested(ctx, spec, list, row, purpose, new?)
    |> put_used(ctx, spec, list, {row, stored}, purpose)
  end

  # The cast makes a new row of a stored one it can't find by an id, unless
  # the relation updates its one row in place. What that row held has to be in
  # the params, whole.
  defp starts_over?(_, nil), do: false
  defp starts_over?(%{cardinality: :one, on_replace: :update}, _), do: false
  defp starts_over?(_, stored), do: is_nil(stored_id(stored))

  defp named_params(_, row, nil, _), do: %{@key => row}

  defp named_params(spec, row, stored, new?) do
    id = stored_id(stored)
    params = if id, do: %{"id" => to_string(id)}, else: %{@key => row}
    if new?, do: stored |> columns(spec) |> Map.put(@key, row) |> Map.merge(params), else: params
  end

  defp columns(stored, spec), do: Map.new(spec.stored, &{to_string(&1), Rows.input(stored, &1)})

  defp number(params, ctx, list, row) do
    case ctx.state.numbers do
      %{^list => %{^row => number}} -> Map.put(params, @number, Integer.to_string(number))
      _ -> params
    end
  end

  # A key without a value isn't in the map
  defp put_leaf(params, stored, {column, key}, value) do
    name = to_string(column)
    held = params[name] || (stored && Rows.input(stored, column)) || %{}
    held = if is_map(held), do: held, else: %{}
    Map.put(params, name, if(is_nil(value), do: Map.delete(held, key), else: Map.put(held, key, value)))
  end

  defp put_leaf(params, _, column, value), do: Map.put(params, to_string(column), value)

  defp put_nested(params, ctx, spec, list, row, purpose, new?) do
    for field <- Grants.nested(spec),
        nested = list ++ [row, field],
        touched?(ctx, nested) or (new? and rows(ctx, nested) != []),
        not unloaded?(ctx, nested),
        reduce: params do
      params -> Map.put(params, to_string(field), list_params(ctx, spec(ctx, nested), nested, purpose, new?))
    end
  end

  # An input someone has been in shows its error, and one nobody has does
  # not. LiveView reads both from the params (`used_input?/1`).
  defp put_used(params, _, _, _, _, :collect), do: params

  defp put_used(params, ctx, spec, list, {row, stored}, _) do
    Enum.reduce(spec.columns, params, fn column, params ->
      name = to_string(column)
      used? = MapSet.member?(ctx.state.used, {list, row, column})

      cond do
        used? and not is_map_key(params, name) and column in spec.stored ->
          Map.put(params, name, stored && Rows.input(stored, column))

        not used? and is_map_key(params, name) and stored == nil ->
          Map.put(params, "_unused_" <> name, "")

        true ->
          params
      end
    end)
  end

  @doc """
  `entry` as the base of a cast of the projection. A one-to-one embed that
  Ecto updates in place (`on_replace: :update`) would keep the values of the
  stored one it replaces. It is left out, so that the cast makes another row.
  An association's row has to stay in the base: Ecto takes it out of its table.
  """
  def base_entry(%Context{} = ctx, entry) do
    replaced =
      for {{:member, list, _, _}, %{value: :present}} <- ctx.registers,
          %{kind: :embed, cardinality: :one, on_replace: :update} <- [spec(ctx, list)],
          match?([{_, nil}], rows(ctx, list)),
          uniq: true,
          do: list

    Enum.reduce(replaced, entry, &clear(&2, [], &1, ctx.names))
  end

  # `owner`, the entry or a row at the address `parent`, without the row in
  # the one-to-one field `path` leads to
  defp clear(owner, _, [field], _), do: Map.put(owner, field, nil)

  defp clear(owner, parent, [field, row | path], names) do
    list = parent ++ [field]
    clear_in = fn {key, held} -> if key == row, do: clear(held, list ++ [row], path, names), else: held end
    rows = owner |> Rows.named_rows(field, list, names) |> Enum.map(clear_in)
    Map.update!(owner, field, &if(is_list(&1), do: rows, else: List.first(rows)))
  end

  @doc """
  The rows' numbers, which name their inputs in the page (`inputs_for`). A row
  keeps its number wherever it goes, so an editor in it stays there.
  """
  def number_rows(%Context{state: state} = ctx) do
    numbers =
      for field <- Map.keys(ctx.grants.lists),
          touched?(ctx, [field]) or is_map_key(state.numbers, [field]),
          reduce: state.numbers do
        numbers -> number_list(ctx, [field], numbers)
      end

    %{state | numbers: numbers}
  end

  defp number_list(ctx, list, numbers) do
    shown = ctx |> rows(list) |> Enum.map(&elem(&1, 0))
    held = numbers[list] || ctx |> stored_keys(list) |> Enum.with_index() |> Map.new()
    next = held |> Map.values() |> Enum.max(fn -> -1 end) |> Kernel.+(1)

    held =
      shown
      |> Enum.reject(&is_map_key(held, &1))
      |> Enum.with_index(next)
      |> Enum.reduce(held, fn {row, number}, held -> Map.put(held, row, number) end)

    spec = spec(ctx, list)

    for row <- shown,
        field <- Grants.nested(spec),
        nested = list ++ [row, field],
        spec(ctx, nested).cardinality == :many,
        rows(ctx, nested) != [],
        reduce: Map.put(numbers, list, held) do
      numbers -> number_list(ctx, nested, numbers)
    end
  end

  ## The changeset

  @doc """
  `changeset`, cast from a projection, with the lists that the Blueprint's own
  changeset leaves alone: a relation a form draws without `cast: true`. One
  that a trait or the site's own code has cast or put there is theirs.
  """
  def cast_rest(%Changeset{data: %schema{}} = changeset, %Context{} = ctx, projected, user) do
    for {field, _} <- projected,
        not ctx.grants.lists[field].casts? and not cast?(changeset, field),
        reduce: changeset do
      changeset ->
        relation = Relations.__relation__(schema, field)
        relation = %{relation | opts: relation.opts |> Map.new() |> Map.put(:cast, true)}
        Relations.run_cast_relation(relation, %{changeset | params: params_of(changeset, projected)}, user)
    end
  end

  # A cast that finds nothing to change leaves its callback alone behind
  defp cast?(%Changeset{changes: changes, types: types}, field),
    do: is_map_key(changes, field) or not match?({:assoc, %{on_cast: nil}}, types[field])

  defp params_of(changeset, projected),
    do: Map.merge(changeset.params || %{}, Map.new(projected, fn {field, rows} -> {to_string(field), rows} end))

  @doc """
  `changeset`, cast from a projection, as the form draws it: a list whose cast
  found nothing to change still carries its rows' names and numbers, the lists
  in its rows too, and a row shows the image, video or file its input names. A
  row that says it goes (`marked/4`) is for a save (`:collect`) alone.
  """
  def dress(%Changeset{} = changeset, %Context{} = ctx, projected, purpose \\ :show) do
    ctx = read_records(ctx, changeset, Map.keys(projected))

    Enum.reduce(projected, changeset, fn
      {field, params}, changeset when is_map(params) or params == "" ->
        spec = spec(ctx, [field])

        if purpose == :collect,
          do: changeset |> dress_list(ctx, spec) |> keep_creators(spec) |> keep_shared(spec),
          else: changeset |> name_rows(ctx, [field], params) |> dress_list(ctx, spec) |> leave_out(spec)

      _, changeset ->
        changeset
    end)
  end

  defp name_rows(owner, ctx, list, params) when is_map(params) do
    %{field: field} = spec = spec(ctx, list)

    if is_map_key(owner.changes, field) do
      update_rows(owner, field, fn row ->
        name_lists(row, ctx, list, Rows.canonical_row(list, SubformHelpers.row_key(row), ctx.names))
      end)
    else
      rows = named_rows(ctx, spec, list, params)
      if rows, do: put_in(owner.changes[field], rows), else: owner
    end
  end

  defp name_rows(owner, _, _, _), do: owner

  # The stored rows of a list, as changesets without a change of their own. Nil
  # when nothing in them has a name or a number to carry.
  defp named_rows(ctx, %{cardinality: :one}, list, params) do
    with [{key, %{} = stored}] <- rows(ctx, list),
         %{changes: changes} = row when changes != %{} <- named_row(stored, params, ctx, list, key),
         do: row,
         else: (_ -> nil)
  end

  defp named_rows(ctx, _, list, params) do
    rows = rows(ctx, list)

    named =
      for {{key, %{} = stored}, index} <- Enum.with_index(rows),
          do: named_row(stored, params[Integer.to_string(index)], ctx, list, key)

    if renumbered?(ctx, list, rows) or Enum.any?(named, &(&1.changes != %{})), do: named
  end

  defp named_row(stored, params, ctx, list, key),
    do: name_lists(%{Changeset.change(stored) | params: params, action: :update}, ctx, list, key)

  defp name_lists(%Changeset{params: %{} = params} = row, ctx, list, key) do
    for field <- Grants.nested(spec(ctx, list)), reduce: row do
      row -> name_rows(row, ctx, list ++ [key, field], params[Atom.to_string(field)])
    end
  end

  defp name_lists(row, _, _, _), do: row

  defp dress_list(changeset, ctx, spec), do: update_rows(changeset, spec.field, &dress_row(&1, ctx, spec))

  defp leave_out(changeset, spec) do
    update_rows(changeset, spec.field, fn
      %Changeset{action: :delete} = row -> %{row | action: :replace}
      row -> Enum.reduce(Grants.nested(spec), row, &leave_out(&2, Grants.spec_in(spec, &1)))
    end)
  end

  @doc "`changeset` with `fun` on the changeset of each row it has under `field`, a list's or the one."
  def update_rows(%Changeset{changes: changes} = changeset, field, fun) do
    case changes do
      %{^field => rows} when is_list(rows) -> %{changeset | changes: %{changes | field => Enum.map(rows, fun)}}
      %{^field => %Changeset{} = row} -> %{changeset | changes: %{changes | field => fun.(row)}}
      _ -> changeset
    end
  end

  # The cast makes whoever saves a new row its creator. Whoever put a picture
  # in a gallery is in the row.
  defp keep_creators(changeset, spec) do
    update_rows(changeset, spec.field, fn row ->
      row = if :creator_id in spec.columns, do: keep_creator(row), else: row
      Enum.reduce(Grants.nested(spec), row, &keep_creators(&2, Grants.spec_in(spec, &1)))
    end)
  end

  defp keep_creator(%Changeset{action: :insert, params: %{"creator_id" => id}} = row) when id not in [nil, ""],
    do: Changeset.cast(row, %{"creator_id" => id}, [:creator_id])

  defp keep_creator(row), do: row

  # Something else can show the gallery a field no longer points to: a
  # translation saved outside the form, a copy made before copies got a gallery
  # of their own, another field.
  defp keep_shared(owner, %{kind: :gallery, field: field}), do: Galleries.keep_shared(owner, field)

  defp keep_shared(owner, spec) do
    update_rows(owner, spec.field, fn row ->
      Enum.reduce(Grants.nested(spec), row, &keep_shared(&2, Grants.spec_in(spec, &1)))
    end)
  end

  defp dress_row(%Changeset{} = row, ctx, spec) do
    row = put_records(row, ctx, shown_columns(spec))
    Enum.reduce(Grants.nested(spec), row, &dress_list(&2, ctx, Grants.spec_in(spec, &1)))
  end

  defp dress_row(row, _, _), do: row

  defp put_records(row, ctx, columns) do
    data =
      for {name, related, held, id} <- held_records(row, columns), reduce: row.data do
        data -> Map.put(data, name, record(held, related, id, ctx.state.records))
      end

    %{row | data: data}
  end

  # What a row points to: `{relation, schema, the record it holds, id}`
  defp held_records(%Changeset{data: %schema{} = data} = row, columns) do
    for name <- schema.__schema__(:associations),
        not is_map_key(row.changes, name),
        %Ecto.Association.BelongsTo{owner_key: key, related: related} <- [schema.__schema__(:association, name)] do
      held = if added?(data) and key in columns, do: nil, else: Map.get(data, name)
      {name, related, held, Changeset.get_field(row, key)}
    end
  end

  # No query has read this row, so what it points to was never loaded. The
  # live preview shows it.
  defp added?(%{__meta__: %{state: :built}}), do: true
  defp added?(_), do: false

  # A row that names nothing has nothing to load
  defp record(_, _, nil, _), do: nil
  defp record(%Ecto.Association.NotLoaded{} = none, related, id, records), do: records[{related, id}] || none
  defp record(%{id: id} = held, _, id, _), do: held
  defp record(_, related, id, records), do: records[{related, id}]

  # The records the rows in `fields` point to and nobody has read yet: a query
  # a schema, however many pictures a colleague has put in.
  defp read_records(ctx, changeset, fields) do
    missing =
      for field <- fields,
          {related, held, id} <- pointed_to(changeset, spec(ctx, [field])),
          id != nil and not match?(%{id: ^id}, held) and not match?(%Ecto.Association.NotLoaded{}, held),
          not is_map_key(ctx.state.records, {related, id}),
          uniq: true,
          do: {related, id}

    read =
      for {related, ids} <- Enum.group_by(missing, &elem(&1, 0), &elem(&1, 1)),
          [key] = related.__schema__(:primary_key),
          record <- Brando.Repo.all(from record in related, where: field(record, ^key) in ^ids),
          into: ctx.state.records,
          do: {{related, Map.fetch!(record, key)}, with_preview(record)}

    put_in(ctx.state.records, read)
  end

  defp pointed_to(changeset, spec) do
    for %Changeset{} = row <- changeset.changes |> Map.get(spec.field) |> List.wrap(),
        found <-
          for({_, related, held, id} <- held_records(row, shown_columns(spec)), do: {related, held, id}) ++
            Enum.flat_map(Grants.nested(spec), &pointed_to(row, Grants.spec_in(spec, &1))),
        do: found
  end

  # Nobody sees who put a picture in
  defp shown_columns(spec), do: spec.columns -- [:creator_id]

  # A video is shown by its thumbnail
  defp with_preview(%Video{} = video), do: Brando.Repo.preload(video, :thumbnail)
  defp with_preview(record), do: record

  @doc """
  `changeset`, a save's, with the ids of the stored rows it holds inside one
  without an id. Ecto makes new rows of them all (`starts_over?/2`).
  """
  def keep_ids(%Changeset{} = changeset, fields),
    do: Enum.reduce(fields, changeset, fn field, changeset -> update_rows(changeset, field, &keep_id/1) end)

  defp keep_id(%Changeset{action: action, data: %schema{} = data, params: params} = row) do
    held = if action == :insert and is_nil(stored_id(data)), do: params["id"]
    row = if held, do: Changeset.cast(row, %{"id" => held}, schema.__schema__(:primary_key)), else: row
    keep_ids(row, schema.__schema__(:embeds))
  end

  @doc """
  `changeset`, a save's, without the lists in `fields` it would store as they
  are. A cast makes new rows of those without an id, and Ecto writes a list
  with a new row whatever the row holds. A row that another replaces with the
  same text is a change.
  """
  def drop_unchanged(%Changeset{data: data} = changeset, %Context{} = ctx, fields) do
    unchanged =
      Enum.filter(fields, fn field ->
        spec(ctx, [field]).kind == :embed and stored_rows?(ctx, [field]) and
          unchanged?(changeset.changes[field], Map.get(data, field))
      end)

    %{changeset | changes: Map.drop(changeset.changes, unchanged)}
  end

  # Also those of the lists inside them
  defp stored_rows?(ctx, list) do
    keys = Enum.map(rows(ctx, list), &elem(&1, 0))
    nested = for row <- keys, field <- spec(ctx, list).schema.__schema__(:embeds), do: list ++ [row, field]
    keys == stored_keys(ctx, list) and Enum.all?(nested, &stored_rows?(ctx, &1))
  end

  defp unchanged?(%Changeset{} = row, %_{} = stored), do: unchanged?([row], [stored])

  defp unchanged?([_ | _] = rows, [_ | _] = stored) do
    rows = Enum.reject(rows, &(&1.action in [:replace, :delete]))

    length(rows) == length(stored) and Enum.all?(rows, &(&1.valid? and not unstored?(&1))) and
      Rows.digest(Enum.map(rows, &Changeset.apply_changes/1)) == Rows.digest(stored)
  end

  defp unchanged?(_, _), do: false

  # A virtual field is there for the context to act on
  defp unstored?(%Changeset{changes: changes, data: %schema{}}) do
    Enum.any?(schema.__schema__(:virtual_fields), &is_map_key(changes, &1)) or
      Enum.any?(schema.__schema__(:embeds), fn field ->
        changes |> Map.get(field) |> List.wrap() |> Enum.any?(&(match?(%Changeset{}, &1) and unstored?(&1)))
      end)
  end

  @doc """
  The records the rows of `changeset` point to, which a cast from the entry
  has not. The next one doesn't read them again.
  """
  def keep_records(%__MODULE__{} = state, %Changeset{} = changeset, lists),
    do: keep_records(state, Enum.flat_map(Map.keys(lists), &List.wrap(changeset.changes[&1])))

  @doc "The same for `rows`, changesets or structs."
  def keep_records(%__MODULE__{} = state, rows) when is_list(rows) do
    records = for row <- rows, record <- row |> Changeset.change() |> row_records(), into: state.records, do: record
    %{state | records: records}
  end

  defp row_records(%Changeset{data: %schema{} = data, changes: changes}) do
    own =
      for name <- schema.__schema__(:associations),
          %{related: related} <- [schema.__schema__(:association, name)],
          %{id: id} = record when not is_nil(id) <- [Map.get(data, name)],
          # One still processing is read again, until it is done
          Map.get(record, :status) not in [:unprocessed, :uploading, :processing],
          do: {{related, id}, record}

    nested = for {_, rows} <- changes, %Changeset{} = row <- List.wrap(rows), record <- row_records(row), do: record
    own ++ nested
  end

  defp row_records(_), do: []

  ## What the form shows

  @doc """
  Every row and input value `changeset` shows, by register key. An order is
  the keys of the rows shown. `implicit` gives the key of the row that a
  one-to-one list without one shows.
  """
  def snapshot(%Changeset{} = changeset, lists, names, implicit \\ nil) do
    walk = {lists, names, implicit}
    Enum.reduce(lists, %{}, fn {field, _}, shown -> snapshot_list(shown, changeset, field, [field], walk) end)
  end

  @doc "The same for one row of `list`, whose key is `key`."
  def snapshot_row(row, list, key, lists, names), do: snapshot_rows(%{}, [{key, row}], list, {lists, names, nil})

  defp snapshot_list(shown, owner, field, list, {_, names, _} = walk) do
    case held_rows(owner, field, list, names) do
      # Not a list this form has anything of
      :unloaded -> shown
      rows -> snapshot_rows(shown, Enum.reject(rows, &match?({nil, _}, &1)), list, walk)
    end
  end

  defp snapshot_rows(shown, rows, list, {lists, _, implicit} = walk) do
    spec = Grants.spec(lists, list)
    shown = Map.put(shown, Rows.order(list), Enum.map(rows, &elem(&1, 0)))
    unstarted? = implicit && rows == [] && spec.cardinality == :one
    shown = if unstarted?, do: Map.put(shown, Rows.implicit(list), implicit.(list)), else: shown

    Enum.reduce(rows, shown, fn {key, row}, shown ->
      shown =
        Enum.reduce(values(row, spec.columns), shown, fn {name, value}, shown ->
          Map.put(shown, Rows.leaf(list, key, name), value)
        end)

      Enum.reduce(Grants.nested(spec), shown, fn nested, shown ->
        snapshot_list(shown, row, nested, list ++ [key, nested], walk)
      end)
    end)
  end

  # `{key, row}` for the rows `owner`, an entry, a row or a changeset of
  # one, has now
  defp held_rows(%Changeset{changes: changes, data: data}, field, list, names) do
    case Map.fetch(changes, field) do
      {:ok, rows} ->
        for %Changeset{action: action, changes: changes} = row <- List.wrap(rows),
            action not in [:replace, :delete] and Map.get(changes, :marked_as_deleted) != true,
            do: {Rows.canonical_row(list, SubformHelpers.row_key(row), names), row}

      :error ->
        held_rows(data, field, list, names)
    end
  end

  defp held_rows(data, field, list, names) do
    case Rows.named_rows(data, field, list, names) do
      rows when is_list(rows) -> rows
      :unloaded -> if(Map.get(data, :id), do: :unloaded, else: [])
    end
  end

  @doc "What `row` has in `columns`, by leaf name: a column with inputs by key (`Rows.keyed?/2`) has one value for each."
  def values(row, columns) do
    for column <- columns, leaf <- leaves(column, column_value(row, column)), do: leaf
  end

  defp leaves(_, %Ecto.Association.NotLoaded{}), do: []
  defp leaves(column, {:parts, values}), do: Enum.map(values, fn {key, value} -> {{column, key}, value} end)
  defp leaves(column, value), do: [{column, value}]

  defp column_value(%Changeset{data: %schema{}} = row, column) do
    raw = if Keyword.has_key?(row.errors, column), do: Map.fetch(row.params || %{}, to_string(column)), else: :error

    case raw do
      {:ok, value} -> value
      :error -> typed_value(schema, column, Changeset.get_field(row, column))
    end
  end

  defp column_value(%schema{} = row, column), do: typed_value(schema, column, Map.get(row, column))

  defp typed_value(_, _, %Ecto.Association.NotLoaded{} = none), do: none

  defp typed_value(schema, column, value) do
    if Rows.keyed?(schema, column),
      do: {:parts, Rows.parts(schema, column, value)},
      else: Rows.to_input(Rows.type(schema, column), value)
  end

  @doc """
  The form draws `changeset` now. A new revision remembers what the last one
  showed where this one differs, for the events still on their way.
  """
  def drawn(%__MODULE__{} = state, %Changeset{} = changeset, %Context{names: names, grants: %{lists: lists}} = ctx) do
    shown = snapshot(changeset, lists, names, &implicit_key(ctx, &1))

    if shown == state.shown do
      state
    else
      keys = Enum.uniq(Map.keys(shown) ++ Map.keys(state.shown))
      replaced = for key <- keys, state.shown[key] != shown[key], into: %{}, do: {key, state.shown[key]}
      history = Enum.take([{state.rev, replaced} | state.history], @history)
      %{state | shown: shown, rev: state.rev + 1, history: history, gone: gone(state, replaced, shown, lists)}
    end
  end

  # Where a row was when the form last drew it, to say which it was to
  # someone who had typed in it (`Rows.Recovery.loose/2`)
  defp gone(state, replaced, shown, lists) do
    for {{:order, list, _, _} = key, before} <- replaced,
        {row, index} <- before |> List.wrap() |> Enum.with_index(1),
        row not in (shown[key] || []),
        into: state.gone,
        do: {{list, row}, %{at: index, label: label(Grants.spec(lists, list), &state.shown[Rows.leaf(list, row, &1)])}}
  end

  @doc """
  What tells a row from the others in its list: the first text its editor sees in it, or
  has, where the form declares no inputs. `value` gives a column's.
  """
  def label(spec, value) do
    columns = if spec.inputs == %{}, do: spec.columns, else: Enum.filter(spec.columns, &is_map_key(spec.inputs, &1))

    Enum.find_value(columns, fn column ->
      with :string <- spec.schema.__schema__(:type, column),
           false <- match?(%{type: :rich_text}, spec.inputs[column]),
           false <- Sensitive.field?(spec.schema, column),
           text when is_binary(text) <- value.(column),
           text when text != "" <- String.trim(text) do
        String.slice(text, 0, 80)
      else
        _ -> nil
      end
    end)
  end

  @doc """
  What the form showed at revision `rev`, or `:unknown` when it doesn't
  remember that far back.
  """
  def shown(%Context{state: state, names: names}, rev),
    do: with(%{} = shown <- shown_at(state, rev), do: canonical(shown, names))

  defp shown_at(%{rev: rev, shown: shown}, rev), do: shown

  defp shown_at(%{rev: latest} = state, rev) when is_integer(rev) and rev >= 0 and rev < latest do
    later = Enum.take_while(state.history, fn {at, _} -> at >= rev end)

    if match?({^rev, _}, List.last(later)),
      do: Enum.reduce(later, state.shown, fn {_, replaced}, shown -> Map.merge(shown, replaced) end),
      else: :unknown
  end

  defp shown_at(_, _), do: :unknown

  @doc """
  What the form has shown in place of something it showed at revision `rev`: a
  map for each time it has drawn since. A page draws the rows a change is in
  before it draws the revision (`Rows.Page`), so an event that names `rev` can
  have any of it.
  """
  def shown_since(%Context{state: state, names: names}, rev) do
    later = Enum.take_while(state.history, fn {at, _} -> at >= rev end)
    replaced = for {_, replaced} <- later, {key, _} <- replaced, do: key
    drawn = for {at, replaced} <- later, at > rev, do: replaced
    Enum.map([Map.take(state.shown, replaced) | drawn], &canonical(&1, names))
  end

  @doc "Forget what no browser event can refer to any more: this one had drawn `rev`."
  def acknowledged(%__MODULE__{} = state, rev) when is_integer(rev),
    do: %{state | history: Enum.take_while(state.history, fn {at, _} -> at >= rev end)}

  def acknowledged(state, _), do: state

  @doc "The name of a stored row that was added under another: what its editors know it by, while its key becomes its id."
  def name(%Changeset{params: %{@name => name}}), do: name
  def name(_), do: nil

  @doc "The revision an event's params were drawn at."
  def event_rev(%{@rev => rev}) do
    case Integer.parse(to_string(rev)) do
      {rev, ""} -> rev
      _ -> nil
    end
  end

  def event_rev(_), do: nil

  @doc """
  `changeset` with the revision it is drawn at, and what it shows. A component
  hands that back with it, however long it has kept its copy.
  """
  def stamp(%Changeset{} = changeset, %__MODULE__{rev: rev, shown: shown}),
    do: %{changeset | params: Map.merge(changeset.params || %{}, %{@rev => rev, @shown => shown})}

  @doc "What the form showed when it drew `form`, a form or changeset. Nil when that isn't known."
  def base(%Form{source: source}), do: base(source)
  def base(%Changeset{params: %{@shown => shown}}), do: shown
  def base(_), do: nil

  @doc """
  `shown` by the names the rows go by now. One of them can have got another
  since. Under the name it hadn't then it showed nothing.
  """
  def canonical(shown, %{aliases: aliases}) when aliases == %{}, do: shown

  def canonical(shown, names) do
    Enum.reduce(shown, %{}, fn {{kind, list, _, _} = key, value}, shown ->
      list = Rows.canonical_list(list, names)
      value = if kind == :order, do: value && Enum.map(value, &Rows.canonical_row(list, &1, names)), else: value
      Map.update(shown, Rows.canonical(key, names), value, &if(is_nil(&1), do: value, else: &1))
    end)
  end

  def rev_param, do: @rev
  def key_param, do: @key

  defp stored_id(row), do: Map.get(row, :id)
end

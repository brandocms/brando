defmodule BrandoAdmin.Components.Form.Rows.Changes do
  @moduledoc """
  What changed in a form's rows, as edits for the session
  (`Brando.EditSession.Entry.edit/4`).

  A browser sends whole lists, by position, as it last drew them, which can
  be behind the form. So nothing here reads a list as the rows there are
  now. An event names one input (`event/4`), and a component's changeset is
  compared with the form it was built on (`changeset/4`), or with its own
  entry when it doesn't say (`unbased/3`). Rows are told by the keys sent
  with them.
  """

  alias Brando.EditSession.Rows, as: Registers
  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.PendingRows
  alias BrandoAdmin.Components.Form.Rows

  # A row can also say itself that it goes (`@allow_mark_as_deleted`)
  @deleted "marked_as_deleted"

  @doc """
  The changes of a browser event with the entry's `params`. `target` is what
  `_target` names below the entry, nil for an event that names nothing (a
  custom control, a save). Such an event is compared with what its browser
  had drawn, and only what differs is a change.

    * an input: that input alone, and a slug the browser wrote for it. Every
      other posted value is an echo;
    * a list's drop or sort param: the rows it takes out or moves, told by the
      keys posted at those positions. A row it doesn't list was added since;
    * a drop param sent along with something else: a row on its way out.
  """
  def event(ctx, params, target, opts) when is_map(params) do
    posted = for {field, spec} <- ctx.grants.lists, do: {[field], spec, params}

    dropped = Enum.flat_map(posted, fn {list, spec, params} -> dropped(ctx, list, spec, params, opts) end)
    dropped ++ targeted(ctx, posted, target, opts)
  end

  def event(_, _, _, _), do: []

  defp targeted(ctx, posted, nil, opts),
    do: Enum.flat_map(posted, fn {list, spec, params} -> compared(ctx, list, spec, params, opts) end)

  defp targeted(ctx, posted, [name | path], opts) do
    Enum.flat_map(posted, fn {list, spec, params} ->
      cond do
        name == Atom.to_string(spec.field) -> input(ctx, list, spec, params, path, opts)
        name == spec.sort -> sorted(ctx, list, spec, params, opts)
        true -> []
      end
    end)
  end

  defp targeted(_, _, _, _), do: []

  # One input, in the row its position names in this very event
  defp input(ctx, list, spec, params, path, opts) do
    with {{above, row, params}, path} <- posted_row(ctx, list, spec, params, path, opts),
         {row, added} <- named_row(ctx, list, row, above, opts) do
      added ++ row_input(ctx, list, spec, {row, params}, path, opts)
    else
      _ -> []
    end
  end

  defp row_input(ctx, list, _, {row, params}, [@deleted | _], _),
    do: if(deleted?(params), do: [remove(ctx, list, row, [])], else: [])

  defp row_input(ctx, list, spec, {row, params}, [name | rest] = path, opts) do
    if column = column(spec, name),
      do:
        leaf(ctx, list, row, language(spec, column, rest), params[name], opts) ++
          slugs(ctx, list, spec, {row, params}, column, opts),
      else: inside(ctx, list ++ [row], spec, params, path, opts)
  end

  defp row_input(_, _, _, _, _, _), do: []

  # A slug has no event of its own while it follows its source. As with the
  # entry's own (`SharedText.Inputs`), one that is stored, that someone wrote
  # or that is a colleague's stays.
  defp slugs(ctx, list, spec, {row, params}, source, opts) do
    for {slug, %{type: :slug} = input} <- spec.inputs,
        source in List.wrap(input.opts[:source]),
        {:ok, value} <- [Map.fetch(params, Atom.to_string(slug))],
        key = Registers.leaf(list, row, slug),
        {current, order} <- [followed(ctx, key, opts[:user_id])],
        not same?(spec, slug, value, current),
        do: ctx |> leaf_edit(list, row, slug, value, Keyword.put(opts, :source, :derived)) |> Map.put(:order, order)
  end

  defp followed(ctx, key, user_id) do
    case ctx.registers[key] do
      nil ->
        if Registers.stored(ctx.read, key) in [nil, "", :unloaded], do: {nil, nil}

      %{pending?: true, value: value, order: order, operation: %{author_id: ^user_id, source: source}}
      when value in [nil, ""] or source == :derived ->
        {value, order}

      _ ->
        nil
    end
  end

  defp inside(ctx, row, spec, params, path, opts) do
    nested = for field <- spec.schema.__schema__(:embeds), list = row ++ [field], do: {list, Rows.spec(ctx, list), params}
    dropped = for {list, spec, params} <- nested, edit <- dropped(ctx, list, spec, params, opts), do: edit
    targeted(ctx, nested, path, opts) ++ dropped
  end

  # A row with no name of any kind is one a component of the site's own made
  # up in the browser. It goes where the browser has it.
  defp named_row(_, _, :gone, _, _), do: nil

  defp named_row(ctx, list, nil, above, opts) do
    row = SubformHelpers.generate_row_key()
    {row, insert(ctx, list, row, above, opts)}
  end

  defp named_row(_, _, row, _, _), do: {row, []}

  # `{{key of the row above, key, params}, path in the row}`
  defp posted_row(ctx, list, %{cardinality: :one} = spec, params, path, opts) do
    with [{_, row, params}] <- keyed(ctx, list, spec, params, opts), do: {{nil, row, params}, path}
  end

  defp posted_row(ctx, list, spec, params, [index | path], opts) do
    {above, rows} = ctx |> keyed(list, spec, params, opts) |> Enum.split_while(&(elem(&1, 0) != index))

    with [{_, row, params} | _] <- rows do
      {{above |> Enum.reverse() |> Enum.find_value(&(is_binary(elem(&1, 1)) && elem(&1, 1))), row, params}, path}
    end
  end

  defp posted_row(_, _, _, _, _, _), do: nil

  defp column(spec, name), do: Enum.find(spec.columns, &(Atom.to_string(&1) == name))

  defp language(spec, column, [language | _]) when is_binary(language) do
    if Registers.type(spec.schema, column) == I18nString, do: {column, language}, else: column
  end

  defp language(_, column, _), do: column

  defp leaf(ctx, list, row, {column, language} = name, values, opts) when is_map(values),
    do: if(is_map_key(values, language), do: typed(ctx, list, row, name, column, values[language], opts), else: [])

  defp leaf(_, _, _, {_, _}, _, _), do: []
  defp leaf(ctx, list, row, column, value, opts), do: typed(ctx, list, row, column, column, value, opts)

  defp typed(ctx, list, row, name, column, value, opts) do
    value = accepted(ctx, list, column, value)
    start(ctx, list, row, opts) ++ [leaf_edit(ctx, list, row, name, value, opts)]
  end

  # What a rich text editor sent is stored as browsers parse it, the same
  # for everyone. What it may not hold is left for the form to refuse.
  defp accepted(ctx, list, column, value) do
    with %{inputs: %{^column => %{type: :rich_text}}} <- Rows.spec(ctx, list),
         {:ok, clean} <- Brando.RichText.sanitize_html(value) do
      clean
    else
      _ -> value
    end
  end

  # The row a one-to-one field shows before there is one starts with the
  # first thing typed in it.
  defp start(ctx, list, row, opts) do
    if row && known?(ctx, list, row), do: [], else: started(ctx, list, row, opts)
  end

  defp started(_, _, nil, _), do: []

  defp started(ctx, list, row, opts) do
    if Rows.spec(ctx, list).cardinality == :one, do: [member(list, row, :present, :absent, opts)], else: []
  end

  defp known?(ctx, list, row),
    do: is_map_key(ctx.registers, Registers.member(list, row)) or List.keymember?(Rows.rows(ctx, list), row, 0)

  defp dropped(ctx, list, spec, params, opts) do
    for index <- List.wrap(params[spec.drop]),
        index not in [nil, ""],
        {^index, row, _} when is_binary(row) <- keyed(ctx, list, spec, params, opts),
        do: remove(ctx, list, row, [])
  end

  # The positions are those the browser drew, and the sort param the order
  # it has now.
  defp sorted(ctx, list, spec, params, opts) do
    keys = for {index, row, _} when is_binary(row) <- keyed(ctx, list, spec, params, opts), do: {index, row}
    from = Enum.map(keys, &elem(&1, 1))
    to = for index <- List.wrap(params[spec.sort]), {^index, row} <- keys, do: row
    for {row, anchor} <- Registers.moves(from, to), do: move(ctx, list, row, anchor, opts)
  end

  ## An event that names nothing

  defp compared(ctx, list, spec, params, opts) do
    name = Atom.to_string(spec.field)

    case opts[:shown] do
      %{} = shown when is_map_key(params, name) -> compare_list(ctx, list, spec, params, shown, opts)
      _ -> []
    end
  end

  defp compare_list(ctx, list, spec, params, shown, opts) do
    drawn = shown[Registers.order(list)] || []

    rows =
      for {_, key, row} when key != :gone <- keyed(ctx, list, spec, params, opts),
          key = key || SubformHelpers.generate_row_key(),
          # A one-to-one field with no row yet shows whatever its inputs start
          # with. That is nobody's edit: the row starts with an event that
          # names an input.
          spec.cardinality == :many or key in drawn,
          do: {key, row}

    {compared, _} =
      Enum.flat_map_reduce(rows, nil, fn {row, params}, above ->
        {compare_row(ctx, list, spec, {row, above}, params, shown, opts), row}
      end)

    keys = Enum.map(rows, &elem(&1, 0))

    # A new row is put after one that has to be in its place by then
    if spec.cardinality == :many,
      do: taken_out(ctx, list, drawn -- keys, opts) ++ resorted(ctx, list, spec, params, drawn, opts) ++ compared,
      else: compared
  end

  defp taken_out(ctx, list, rows, opts), do: for(row <- rows, do: remove(ctx, list, row, opts))

  defp resorted(ctx, list, spec, params, drawn, opts) do
    keys = for {index, row, _} when is_binary(row) <- keyed(ctx, list, spec, params, opts), do: {index, row}
    order = if is_list(params[spec.sort]), do: params[spec.sort], else: Enum.map(keys, &elem(&1, 0))
    to = for index <- order, {^index, row} <- keys, do: row
    for {row, anchor} <- Registers.moves(drawn, to), do: move(ctx, list, row, anchor, opts)
  end

  # A row the browser hadn't drawn from here can only be one a component of
  # the site's own made up. It is a new row, where the browser has it.
  defp compare_row(ctx, list, spec, {row, above}, params, shown, opts) do
    edits =
      compare_leaves(ctx, list, spec, row, params, shown, opts) ++ compare_nested(ctx, list, spec, row, params, opts)

    drawn? = row in (shown[Registers.order(list)] || []) or known?(ctx, list, row)

    cond do
      deleted?(params) -> if drawn?, do: [remove(ctx, list, row, opts)], else: []
      drawn? or spec.cardinality == :one -> edits
      edits == [] -> []
      true -> insert(ctx, list, row, above, opts) ++ edits
    end
  end

  defp compare_leaves(ctx, list, spec, row, params, shown, opts) do
    for {name, value} <- posted_leaves(spec, params),
        not same?(spec, name, value, shown[Registers.leaf(list, row, name)]),
        edit <- leaf(ctx, list, row, name, nested_value(name, value), opts),
        do: edit
  end

  defp compare_nested(ctx, list, spec, row, params, opts) do
    for field <- spec.schema.__schema__(:embeds),
        address = list ++ [row, field],
        edit <- compared(ctx, address, Rows.spec(ctx, address), params, opts),
        do: edit
  end

  defp deleted?(params), do: Ecto.Type.cast(:boolean, params[@deleted]) == {:ok, true}

  defp nested_value({_, language}, value), do: %{language => value}
  defp nested_value(_, value), do: value

  defp posted_leaves(spec, params) do
    for {name, value} <- params,
        column = column(spec, name),
        leaf <- column_leaves(Registers.type(spec.schema, column), column, value),
        do: leaf
  end

  defp column_leaves(I18nString, column, values) when is_map(values),
    do: Enum.map(values, fn {language, value} -> {{column, language}, value} end)

  defp column_leaves(I18nString, _, _), do: []
  defp column_leaves(_, column, value), do: [{column, value}]

  @doc "Every input value of the posted lists, by register key."
  def posted(ctx, params) when is_map(params) do
    for {field, spec} <- ctx.grants.lists, leaf <- posted(ctx, [field], spec, params), do: leaf
  end

  def posted(_, _), do: []

  defp posted(ctx, list, spec, params) do
    for {_, key, row} when is_binary(key) <- keyed(ctx, list, spec, params, []),
        leaf <- posted_values(ctx, list, spec, key, row),
        do: leaf
  end

  defp posted_values(ctx, list, spec, key, row) do
    own = for {name, value} <- posted_leaves(spec, row), do: {Registers.leaf(list, key, name), value}

    Enum.reduce(spec.schema.__schema__(:embeds), own, fn field, own ->
      address = list ++ [key, field]
      own ++ posted(ctx, address, Rows.spec(ctx, address), row)
    end)
  end

  @doc "Whether an input that shows `shown` sends `posted` back."
  def same?(spec, name, posted, shown) do
    text(posted) == text(shown) or cast_same?(Registers.type(spec.schema, Registers.column(name)), posted, shown)
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.replace(value, ["\r\n", "\r"], "\n")
  defp text(value) when is_number(value) or is_boolean(value) or is_atom(value), do: to_string(value)
  defp text(values) when is_list(values), do: values |> Enum.map(&text/1) |> Enum.reject(&(&1 == ""))
  defp text(values) when is_map(values), do: Map.new(values, fn {key, value} -> {to_string(key), text(value)} end)

  defp cast_same?(I18nString, _, _), do: false

  defp cast_same?(type, posted, shown) do
    case {cast(type, posted), cast(type, shown)} do
      {{:ok, value}, {:ok, value}} -> true
      _ -> false
    end
  end

  defp cast(_, value) when value in [nil, "", [""]], do: {:ok, nil}
  defp cast(type, value), do: Ecto.Type.cast(type, value)

  ## A changeset the server made

  @doc """
  The changes that take the form from `shown` (`Rows.snapshot/4`) to
  `changeset`, a component's, a delivered asset's or a restored copy's. A
  row in both under one key is one row.
  """
  def changeset(ctx, %Ecto.Changeset{} = changeset, shown, opts) do
    now =
      changeset
      |> name_rows(ctx, Map.keys(ctx.grants.lists), [], shown, opts)
      |> Rows.snapshot(ctx.grants.lists, ctx.names)

    for({{:order, list, _, _}, rows} <- now, do: {list, rows})
    |> Enum.sort_by(fn {list, _} -> {length(list), list} end)
    |> Enum.flat_map(fn {list, rows} -> list_changes(ctx, list, rows, shown, now, opts) end)
  end

  @doc """
  The same for a changeset that doesn't say what the form showed. What it
  changes is told from the entry it is built on, which can be older than the
  form's: the rows it adds and the values it changes. A row it lacks, or has
  in another place, can be a colleague's doing.
  """
  def unbased(ctx, %Ecto.Changeset{data: data} = changeset, opts) do
    shown = Rows.canonical(ctx.state.shown, ctx.names)
    own = data |> Ecto.Changeset.change() |> Rows.snapshot(ctx.grants.lists, ctx.names)

    known =
      Map.merge(shown, own, fn
        {:order, _, _, _}, shown, own -> Enum.uniq(own ++ List.wrap(shown))
        _, _, own -> own
      end)

    edits = changeset(ctx, changeset, known, Keyword.put(opts, :own, own))

    # Another row in a one-to-one field takes out the one there is
    replacing =
      for %{key: {:member, list, row, _}, value: :present} <- edits,
          Rows.spec(ctx, list).cardinality == :one and List.wrap(shown[Registers.order(list)]) != [],
          do: list ++ [row]

    # Without an id it would be written over one started since, under its name
    started =
      for {{:order, list, _, _} = key, [row]} <- shown,
          Rows.spec(ctx, list).cardinality == :one and own[key] in [nil, []],
          do: list ++ [row]

    left = replacing ++ started
    Enum.filter(edits, &(told?(&1, shown) and not Enum.any?(left, fn row -> in_row?(&1.key, row) end)))
  end

  defp told?(%{key: {:member, _, _, _}, value: value}, _), do: value == :present
  defp told?(%{key: {:leaf, _, _, _} = key, value: value}, shown), do: value != shown[key]
  defp told?(edit, _), do: edit[:move?] != true

  defp in_row?({_, list, row, _}, address), do: List.starts_with?(list ++ [row], address)

  defp list_changes(ctx, list, rows, shown, now, opts) do
    before = shown[Registers.order(list)] || []
    removed = for row <- before -- rows, do: remove(ctx, list, row, opts)

    {inserted, _} =
      Enum.flat_map_reduce(rows, nil, fn row, anchor ->
        {if(row in before, do: [], else: insert(ctx, list, row, anchor, opts)), row}
      end)

    moved = for {row, anchor} <- Registers.moves(before, rows), do: move(ctx, list, row, anchor, opts)

    leaves =
      for {{:leaf, ^list, row, name} = key, value} <- now,
          value != starting_value(ctx, list, row, name, key, before, shown),
          do: leaf_edit(ctx, list, row, name, value, if(row in before, do: opts, else: starting(opts)))

    # A new row is put after one that has to be in its place by then
    removed ++ moved ++ inserted ++ leaves
  end

  # What an added row holds from the start is the server's, nobody typed it
  defp starting(opts), do: if(opts[:source] == :action, do: Keyword.put(opts, :source, :default), else: opts)

  defp starting_value(ctx, list, row, name, key, before, shown) do
    if row in before,
      do: shown[key],
      else: ctx |> Rows.spec(list) |> Map.get(:schema) |> struct() |> Registers.input(name)
  end

  # A component can hand back rows as plain structs, without the key they
  # were drawn with. One that holds just what a missing row did is that row.
  # The rest are new.
  defp name_rows(owner, ctx, fields, parent, shown, opts) do
    Enum.reduce(fields, owner, fn field, owner ->
      list = parent ++ [field]

      case owner.changes do
        %{^field => rows} when is_list(rows) -> put_in(owner.changes[field], name_list(rows, ctx, list, shown, opts))
        %{^field => %Ecto.Changeset{} = row} -> put_in(owner.changes[field], hd(name_list([row], ctx, list, shown, opts)))
        _ -> owner
      end
    end)
  end

  defp name_list(rows, ctx, list, shown, opts) do
    spec = Rows.spec(ctx, list)
    key = &Registers.canonical_row(list, SubformHelpers.row_key(&1), ctx.names)
    rows = Enum.with_index(rows)
    present = Enum.reject(rows, fn {row, _} -> gone?(row) end)
    taken = for {row, _} <- present, key = key.(row), into: MapSet.new(), do: key

    {names, taken} =
      Enum.map_reduce(present, taken, fn {row, index}, taken ->
        name = key.(row) || same_row(row, spec, list, shown, taken)
        {{index, name}, if(name, do: MapSet.put(taken, name), else: taken)}
      end)

    known = names |> changed_rows(spec, list, taken, opts[:own]) |> Map.new()
    names = Map.new(present, fn {_, index} -> {index, known[index] || new_key(ctx, spec, list, index, opts)} end)
    embeds = spec.schema.__schema__(:embeds)

    Enum.map(rows, fn
      {row, index} when is_map_key(names, index) ->
        row = %{row | params: Map.put(row.params || %{}, "_key", names[index])}
        name_rows(row, ctx, embeds, list ++ [names[index]], shown, opts)

      {row, _} ->
        row
    end)
  end

  # Nothing tells which row without an id a component changed on an entry of
  # its own (`unbased/3`), and the one it was isn't taken out. With as many
  # rows as there were, those that hold what none of them did are the ones
  # that are missing, in their order.
  defp changed_rows(names, %{schema: schema}, list, taken, %{} = own) do
    before = own[Registers.order(list)] || []
    unnamed = for {index, nil} <- names, do: index

    if schema.__schema__(:primary_key) == [] and length(names) >= length(before),
      do: names ++ Enum.zip(unnamed, Enum.reject(before, &MapSet.member?(taken, &1))),
      else: names
  end

  defp changed_rows(names, _, _, _, _), do: names

  defp gone?(row), do: row.action in [:replace, :delete] or Map.get(row.changes, :marked_as_deleted) == true

  defp same_row(row, spec, list, shown, taken) do
    values = Rows.values(row, spec.columns)

    Enum.find(shown[Registers.order(list)] || [], fn key ->
      not MapSet.member?(taken, key) and
        Enum.all?(values, fn {name, value} -> shown[Registers.leaf(list, key, name)] == value end)
    end)
  end

  defp new_key(ctx, %{cardinality: :one}, list, _, _), do: Rows.implicit_key(ctx, list)

  defp new_key(_, _, _, index, opts) do
    case opts[:names] do
      nil -> SubformHelpers.generate_row_key()
      # Every form that opens with these rows calls them the same
      prefix -> "new-#{prefix}-#{index}"
    end
  end

  ## Edits

  @doc "`row` goes in after the row `anchor`, first when nil."
  def insert(ctx, list, row, anchor, opts) do
    member = member(list, row, :present, :absent, opts)

    if Rows.spec(ctx, list).cardinality == :many,
      do: [member, order(ctx, list, row, anchor, opts)],
      else: [member]
  end

  def remove(ctx, list, row, opts) do
    # A row the form opened with is there for every form that loaded it
    initial =
      if is_map_key(ctx.state.layer, Registers.member(list, row)) or stored?(ctx, list, row), do: :present, else: :absent

    member(list, row, :absent, initial, opts)
  end

  @doc "A removed row comes back, to the place the order kept for it."
  def undo_removal(ctx, list, row, opts) do
    initial = if stored?(ctx, list, row), do: :present, else: :absent
    list |> member(row, :present, initial, opts) |> Map.put(:undo?, true)
  end

  def move(ctx, list, row, anchor, opts), do: ctx |> order(list, row, anchor, opts) |> Map.put(:move?, true)

  def leaf_edit(ctx, list, row, name, value, opts) do
    key = Registers.leaf(list, row, name)
    initial = with :unloaded <- Registers.stored(ctx.read, key), do: nil
    edit(key, opts) |> Map.merge(%{value: value, initial: initial})
  end

  defp stored?(ctx, list, row), do: row in Rows.stored_keys(ctx, list)

  defp member(list, row, value, initial, opts),
    do: list |> Registers.member(row) |> edit(opts) |> Map.merge(%{value: value, initial: initial})

  defp order(ctx, list, row, anchor, opts) do
    base = ctx |> Rows.rows(list) |> Enum.map(&elem(&1, 0))

    list
    |> Registers.order()
    |> edit(opts)
    |> Map.merge(%{place: {row, anchor}, base: base, initial: Rows.stored_keys(ctx, list)})
  end

  defp edit(key, opts), do: %{key: key, source: opts[:source] || :action, identity: opts[:identity]}

  ## Posted rows

  # The rows of a posted list, `{index, params}`, in the order their positions were drawn
  defp indexed(rows) when is_map(rows) and not is_struct(rows) do
    rows
    |> Enum.filter(fn {index, _} -> match?({_, ""}, Integer.parse(to_string(index))) end)
    |> Enum.sort_by(&String.to_integer(elem(&1, 0)))
  end

  defp indexed(rows) when is_list(rows),
    do: rows |> Enum.with_index() |> Enum.map(fn {row, index} -> {to_string(index), row} end)

  defp indexed(_), do: []

  # The rows a list, one-to-one or not, was posted with
  defp listed(spec, params) do
    rows = params[Atom.to_string(spec.field)]
    rows = if spec.cardinality == :one, do: [{"0", rows}], else: indexed(rows)
    Enum.filter(rows, fn {_, row} -> is_map(row) end)
  end

  # The rows of a posted list as `{index, key, params}`. A row is named by its
  # id, by the key it was drawn with, or by LiveView's number for it, which is
  # all that `inputs_for` in a component of the site's own gives an unsaved
  # one: `:gone` when no row has that number any more. A list the form has yet
  # to number has them by the places its browser drew. A row with none of
  # these among others that have is one the browser has made up, and its key
  # is nil. Where no row has any, each is the one drawn in its place.
  defp keyed(ctx, list, spec, params, opts) do
    rows =
      for {index, row} <- listed(spec, params),
          do: {index, Registers.canonical_row(list, PendingRows.param_key(row), ctx.names), row}

    if Enum.all?(rows, &elem(&1, 1)), do: rows, else: number_keys(ctx, list, spec, rows, opts[:shown])
  end

  defp number_keys(ctx, list, spec, rows, shown) do
    places = ctx |> drawn_rows(list, spec, shown) |> Enum.with_index() |> Map.new()
    places = Map.drop(places, Enum.map(rows, &elem(&1, 1)))
    named? = spec.cardinality == :many and Enum.any?(rows, fn {_, key, row} -> key || row["_persistent_id"] end)

    held = if named?, do: ctx.state.numbers[list]

    for {index, key, row} <- rows do
      number = if named?, do: row["_persistent_id"], else: index
      {index, key || number_key(held, places, number), row}
    end
  end

  defp number_key(_, _, nil), do: nil
  defp number_key(nil, places, number), do: numbered(places, number)
  defp number_key(held, _, number), do: numbered(held, number) || :gone

  defp numbered(numbers, number),
    do: Enum.find_value(numbers, fn {row, held} -> if to_string(held) == number, do: row end)

  defp drawn_rows(ctx, list, spec, shown) do
    drawn = if is_map(shown), do: shown[Registers.order(list)] || [], else: Enum.map(Rows.rows(ctx, list), &elem(&1, 0))

    cond do
      drawn != [] or spec.cardinality == :many -> drawn
      is_map(shown) and is_map_key(shown, Registers.implicit(list)) -> [shown[Registers.implicit(list)]]
      true -> [Rows.implicit_key(ctx, list)]
    end
  end

  @doc "The inputs an event says someone has been in, `{list, row, column}`. `opts` as for `event/4`."
  def used(ctx, params, opts \\ [])

  def used(ctx, params, opts) when is_map(params) do
    for {field, spec} <- ctx.grants.lists,
        used <- used_rows(ctx, [field], spec, params, opts),
        into: MapSet.new(),
        do: used
  end

  def used(_, _, _), do: MapSet.new()

  defp used_rows(ctx, list, spec, params, opts) do
    for {_, row, params} when is_binary(row) <- keyed(ctx, list, spec, params, opts),
        used <- used_row(ctx, list, spec, {row, params}, opts),
        do: used
  end

  defp used_row(ctx, list, spec, {row, params}, opts) do
    own =
      for {name, _} <- params,
          column = column(spec, name),
          not is_map_key(params, "_unused_" <> name),
          do: {list, row, column}

    nested =
      for field <- spec.schema.__schema__(:embeds),
          address = list ++ [row, field],
          used <- used_rows(ctx, address, Rows.spec(ctx, address), params, opts),
          do: used

    own ++ nested
  end
end

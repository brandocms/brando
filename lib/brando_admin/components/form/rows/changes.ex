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

  alias Brando.Assets.ConfigTarget
  alias Brando.Content.Var
  alias Brando.EditSession.Rows, as: Registers
  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Grants

  # A row can also say itself that it goes (`@allow_mark_as_deleted`)
  @deleted "marked_as_deleted"

  @doc """
  The changes of a browser event with the entry's `params`. `target` is what
  `_target` names below the entry, nil for an event that names nothing (a
  custom control, a save). Such an event is compared with what its browser
  had drawn (`:shown`), and only what differs is a change. What the form has
  shown since (`:since`) can be on the page already, ahead of its revision.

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

  # The entries a many_to_many points to are one input, their ids
  defp input(ctx, list, %{kind: :links} = spec, params, _, opts), do: compared(ctx, list, spec, params, opts)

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
    cond do
      column = column(spec, name) ->
        leaf(ctx, list, row, part(spec, column, rest), params[name], opts) ++
          slugs(ctx, list, spec, {row, params}, column, opts)

      is_map_key(unknown(spec, params), name) ->
        changed_leaves(
          ctx,
          list,
          spec,
          row,
          derived_leaves(ctx, list, row, params, opts[:shown]),
          opts[:shown] || %{},
          opts
        )

      true ->
        inside(ctx, list ++ [row], spec, params, path, opts)
    end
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
    nested = for field <- Grants.nested(spec), list = row ++ [field], do: {list, Rows.spec(ctx, list), params}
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

  defp part(spec, column, [key | _]) when is_binary(key),
    do: if(Registers.keyed?(spec.schema, column), do: {column, key}, else: column)

  defp part(_, column, _), do: column

  defp leaf(ctx, list, row, {column, key} = name, values, opts) when is_map(values),
    do: if(is_map_key(values, key), do: typed(ctx, list, row, name, column, values[key], opts), else: [])

  defp leaf(_, _, _, {_, _}, _, _), do: []
  defp leaf(ctx, list, row, column, value, opts), do: typed(ctx, list, row, column, column, value, opts)

  defp typed(ctx, list, row, name, column, value, opts) do
    value = accepted(ctx, list, column, value)
    start(ctx, list, row, opts) ++ [leaf_edit(ctx, list, row, name, value, opts)]
  end

  # What a rich text editor sent is stored as browsers parse it, the same
  # for everyone. What it may not hold is left for the form to refuse.
  defp accepted(ctx, list, column, value) do
    spec = Rows.spec(ctx, list)

    with %{inputs: %{^column => %{type: :rich_text}}} <- spec,
         {:ok, clean} <- Brando.RichText.sanitize_html(value) do
      clean
    else
      _ -> value
    end
  end

  @doc """
  The row a one-to-one field shows before there is one starts with the first
  thing typed in it.
  """
  def start(ctx, list, row, opts) do
    if row && known?(ctx, list, row), do: [], else: started(ctx, list, row, opts)
  end

  defp started(_, _, nil, _), do: []

  defp started(ctx, list, row, opts) do
    case Rows.spec(ctx, list) do
      %{kind: :gallery} -> [member(list, row, :present, :absent, opts), config_target(ctx, list, row, opts)]
      %{cardinality: :one} -> [member(list, row, :present, :absent, opts)]
      _ -> []
    end
  end

  # A gallery's media are cropped and stored as its field says
  defp config_target(ctx, list, row, opts) do
    field = List.last(list)
    owner = Registers.schema(ctx.entry.__struct__, Enum.drop(Registers.shape(list), -1))
    leaf_edit(ctx, list, row, :config_target, ConfigTarget.serialize({"gallery", owner, field}), starting(opts))
  end

  defp known?(ctx, list, row),
    do: is_map_key(ctx.registers, Registers.member(list, row)) or List.keymember?(Rows.rows(ctx, list), row, 0)

  defp dropped(ctx, list, spec, params, opts) do
    for index <- List.wrap(params[spec.drop]),
        index not in [nil, ""],
        {^index, row, _} when is_binary(row) <- keyed(ctx, list, spec, params, opts),
        do: remove(ctx, list, row, [])
  end

  # Each row that the page says was dragged goes after the one above it now. A list that says
  # nothing of that is compared with how it was drawn.
  defp sorted(ctx, list, spec, params, opts) do
    keys = for {index, row, _} when is_binary(row) <- keyed(ctx, list, spec, params, opts), do: {index, row}
    to = for index <- List.wrap(params[spec.sort]), {^index, row} <- keys, do: row

    moves =
      if dragged = dragged(ctx, list, spec, params),
        do: for([anchor, row] <- Enum.chunk_every([nil | to], 2, 1, :discard), row in dragged, do: {row, anchor}),
        else: list |> drawn_order(spec, keys, opts[:shown]) |> Registers.moves(to)

    for {row, anchor} <- moves, do: move(ctx, list, row, anchor, opts)
  end

  # The rows that were dragged since the page drew the list, by their keys
  # (`assets/src/hooks/shared/sorted.js`). Another can have moved some meanwhile, and the
  # change can come after a reconnect, when nobody else knows.
  defp dragged(ctx, list, spec, params) do
    with said when is_binary(said) <- params[order_param(spec)],
         {:ok, %{"moved" => keys}} when is_list(keys) <- Jason.decode(said) do
      for key <- keys, is_binary(key), do: Registers.canonical_row(list, key, ctx.names)
    else
      _ -> nil
    end
  end

  @doc "The name of what a page says of a list that has been dragged in since it drew it."
  def order_param(%{sort: sort}), do: "_drawn_#{sort}"

  # The rows of a component of the site's own are posted by the places they were
  # drawn in, and those of a subform by their numbers.
  defp drawn_order(list, %{numbered?: true}, _, %{} = shown), do: shown[Registers.order(list)] || []

  defp drawn_order(_, _, keys, _),
    do: keys |> Enum.sort_by(fn {index, _} -> String.to_integer(index) end) |> Enum.map(&elem(&1, 1))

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
    if spec.cardinality == :many and keys not in orders_since(list, opts),
      do: taken_out(ctx, list, drawn -- keys, opts) ++ resorted(ctx, list, spec, params, drawn, opts) ++ compared,
      else: compared
  end

  defp orders_since(list, opts), do: Enum.map(opts[:since] || [], & &1[Registers.order(list)])

  defp taken_out(ctx, list, rows, opts), do: for(row <- rows, do: remove(ctx, list, row, opts))

  defp resorted(ctx, list, spec, params, drawn, opts) do
    keys = for {index, row, _} when is_binary(row) <- keyed(ctx, list, spec, params, opts), do: {index, row}
    order = if is_list(params[spec.sort]), do: params[spec.sort], else: Enum.map(keys, &elem(&1, 0))
    to = for index <- order, {^index, row} <- keys, do: row
    for {row, anchor} <- Registers.moves(drawn, to), do: move(ctx, list, row, anchor, opts)
  end

  # A record is linked or it isn't
  defp compare_row(ctx, list, %{kind: :links}, {row, above}, _, shown, opts) do
    drawn = [shown[Registers.order(list)] | orders_since(list, opts)]
    if Enum.any?(drawn, &(row in (&1 || []))), do: [], else: insert(ctx, list, row, above, opts)
  end

  # A row the browser hadn't drawn from here can only be one a component of
  # the site's own made up. It is a new row, where the browser has it.
  defp compare_row(ctx, list, spec, {row, above}, params, shown, opts) do
    edits =
      changed_leaves(ctx, list, spec, row, posted_leaves(ctx, list, row, params, shown), shown, opts) ++
        compare_nested(ctx, list, spec, row, params, opts)

    drawn? = row in (shown[Registers.order(list)] || []) or known?(ctx, list, row)

    cond do
      deleted?(params) -> if drawn?, do: [remove(ctx, list, row, opts)], else: []
      drawn? or spec.cardinality == :one -> edits
      edits == [] -> []
      true -> insert(ctx, list, row, above, opts) ++ edits
    end
  end

  defp changed_leaves(ctx, list, spec, row, posted, shown, opts) do
    for {name, value} <- posted,
        key = Registers.leaf(list, row, name),
        not same?(spec, name, value, shown[key]),
        not Enum.any?(opts[:since] || [], &(is_map_key(&1, key) and same?(spec, name, value, &1[key]))),
        edit <- leaf(ctx, list, row, name, nested_value(name, value), opts),
        do: edit
  end

  defp compare_nested(ctx, list, spec, row, params, opts) do
    for field <- Grants.nested(spec),
        address = list ++ [row, field],
        edit <- compared(ctx, address, Rows.spec(ctx, address), params, opts),
        do: edit
  end

  defp deleted?(params), do: Ecto.Type.cast(:boolean, params[@deleted]) == {:ok, true}

  defp nested_value({_, key}, value), do: %{key => value}
  defp nested_value(_, value), do: value

  defp posted_leaves(ctx, list, row, params, shown \\ nil) do
    spec = Rows.spec(ctx, list)

    own =
      for {name, value} <- params,
          column = column(spec, name),
          leaf <- column_leaves(spec.schema, column, value),
          do: leaf

    own ++ derived_leaves(ctx, list, row, params, shown)
  end

  # A component of the site's own can have inputs that only the row's
  # changeset knows. They stand for the columns it makes of them, told by what
  # the row showed: an emptied one can be what a new row starts with.
  defp derived_leaves(ctx, list, row, params, shown) do
    spec = Rows.spec(ctx, list)

    case Map.keys(unknown(spec, params)) do
      [] ->
        []

      unknown ->
        before = Rows.row_struct(ctx, list, row, shown)
        cast = fn params -> before |> spec.schema.changeset(params) |> Rows.values(spec.columns) end
        cast.(params) -- cast.(Map.drop(params, unknown))
    end
  end

  defp unknown(%{any?: true, schema: schema} = spec, params) when is_map(params) do
    nested =
      for field <- Grants.nested(spec), %{sort: sort, drop: drop} <- [Grants.spec_in(spec, field)], do: [sort, drop]

    known = Enum.flat_map([:fields, :virtual_fields, :associations, :embeds], &schema.__schema__/1)
    names = [@deleted | Enum.map(known, &Atom.to_string/1)] ++ List.flatten(nested)

    if function_exported?(schema, :changeset, 2),
      do: Map.reject(params, fn {name, _} -> name in names or String.starts_with?(name, "_") end),
      else: %{}
  end

  defp unknown(_, _), do: %{}

  defp column_leaves(schema, column, value) do
    if Registers.keyed?(schema, column),
      do: Enum.map(Registers.parts(schema, column, value), fn {key, value} -> {{column, key}, value} end),
      else: [{column, value}]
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
      for {{:leaf, ^list, row, name} = key, value} <- Map.merge(unset(ctx, list, rows, shown), now),
          value != starting_value(ctx, list, row, name, key, before, shown),
          do: leaf_edit(ctx, list, row, name, value, if(row in before, do: opts, else: starting(opts)))

    # A new row is put after one that has to be in its place by then
    removed ++ moved ++ inserted ++ leaves
  end

  # A picture's setting is gone once its row no longer has it
  defp unset(ctx, list, rows, shown) do
    schema = Rows.spec(ctx, list).schema

    for {{:leaf, ^list, row, {column, _}} = key, _} <- shown,
        row in rows,
        Registers.settings?(schema, column),
        into: %{},
        do: {key, nil}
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
        name = key.(row) || same_gallery(spec, list, shown) || same_row(row, spec, list, shown, taken)
        {{index, name}, if(name, do: MapSet.put(taken, name), else: taken)}
      end)

    known = names |> changed_rows(spec, list, taken, opts[:own]) |> Map.new()
    names = Map.new(present, fn {_, index} = row -> {index, known[index] || new_key(ctx, spec, list, row, opts)} end)

    Enum.map(rows, fn
      {row, index} when is_map_key(names, index) ->
        row = %{row | params: Map.put(row.params || %{}, "_key", names[index])}
        nested = Grants.nested(spec)
        row |> own_rows(names[index], nested) |> name_rows(ctx, nested, list ++ [names[index]], shown, opts)

      {row, _} ->
        row
    end)
  end

  # The rows that a new row's default holds are as new as the row
  defp own_rows(%Ecto.Changeset{data: data} = row, "new-" <> _, fields) do
    held =
      for field <- fields,
          rows when rows != nil <- [Map.get(data, field)],
          Ecto.assoc_loaded?(rows),
          into: %{},
          do: {field, if(is_list(rows), do: Enum.map(rows, &Ecto.Changeset.change/1), else: Ecto.Changeset.change(rows))}

    %{row | changes: Map.merge(held, row.changes)}
  end

  defp own_rows(row, _, _), do: row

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

  # A gallery field has one gallery, whatever pictures it is given. A revision's
  # or a translation's go in the gallery the entry has.
  defp same_gallery(%{kind: :gallery}, list, shown), do: List.first(shown[Registers.order(list)] || [])
  defp same_gallery(_, _, _), do: nil

  defp same_row(row, spec, list, shown, taken) do
    values = Rows.values(row, spec.columns)

    Enum.find(shown[Registers.order(list)] || [], fn key ->
      not MapSet.member?(taken, key) and
        Enum.all?(values, fn {name, value} -> shown[Registers.leaf(list, key, name)] == value end)
    end)
  end

  defp new_key(ctx, %{cardinality: :one}, list, _, _), do: Rows.implicit_key(ctx, list)

  defp new_key(ctx, spec, list, {row, index}, opts) do
    cond do
      pick = picked(ctx, spec, list, spec.pick && Rows.values(row, [spec.pick])) -> pick
      # Every form that opens with these rows calls them the same
      names = opts[:names] -> "new-#{opened_name(names, row, index)}"
      true -> SubformHelpers.generate_row_key()
    end
  end

  # A row that a translation gets from its source is the same one in the next version
  # (`Translations.Sync`), with what is typed in it
  defp opened_name({:version, id}, row, index), do: source_name(row) || "v#{id}-#{index}"
  defp opened_name(name, _row, index), do: "#{name}-#{index}"

  defp source_name(%{data: %Var{}} = row), do: Ecto.Changeset.get_field(row, :key)
  defp source_name(row), do: Ecto.Changeset.get_field(row, :uid)

  @doc """
  The key of a pick: the stored row that points to the same, or a name made of
  what it points to. So two editors who pick one entry at once have picked
  the same row.
  """
  def picked(_, _, _, nil), do: nil

  def picked(ctx, spec, list, [{_, value}]) do
    if value not in [nil, ""] do
      value = to_string(value)
      stored = with rows when is_atom(rows) <- Registers.stored_rows(ctx.entry, list, ctx.names), do: []
      points? = fn {_, row} -> to_string(Registers.input(row, spec.pick)) == value end
      with nil <- Enum.find_value(stored, &(points?.(&1) && elem(&1, 0))), do: pick_key(value)
    end
  end

  @doc "The key of the row a pick of `value` adds."
  def pick_key(value), do: "new-pick-#{value}"

  ## A component's own edits

  @doc "One op of a component on `list` (`EntryRows.edit/3`), as edits."
  def op(ctx, list, op, opts)
  def op(ctx, list, {:insert, row, :last}, opts), do: added(ctx, list, row, List.last(keys(ctx, list)), opts)
  def op(ctx, list, {:insert, row, anchor}, opts), do: added(ctx, list, row, name(ctx, list, anchor), opts)
  def op(ctx, list, {:pick, row}, opts), do: op(ctx, list, {:insert, row, :last}, opts)

  def op(ctx, list, {:unpick, rows}, opts) do
    rows = rows ++ for("new-pick-" <> value <- rows, do: brought_back(ctx, list, value))
    rows |> Enum.uniq() |> Enum.flat_map(&op(ctx, list, {:remove, &1}, opts))
  end

  def op(ctx, list, {:remove, row}, opts), do: for(row <- present(ctx, list, row), do: remove(ctx, list, row, opts))

  # What the upload `ref` puts in, once, whichever form it lands in
  def op(ctx, list, {:upload, ref, %_{} = entry}, opts) do
    row = SubformHelpers.new_row(entry)
    row = if ref, do: %{row | params: Map.put(row.params, "_key", upload_key(ref))}, else: row
    op(ctx, list, {:insert, row, :last}, opts)
  end

  # Letting go of an image or a video takes out every use of it
  def op(ctx, list, {:click, row, params}, opts) do
    [{column, id}] = for {column, id} <- Rows.values(row, [:image_id, :video_id]), id, do: {column, to_string(id)}
    uses = for {key, _} = held <- Rows.rows(ctx, list), to_string(Rows.value(ctx, list, held, column)) == id, do: key

    case {SubformHelpers.pick?(params, uses != []), uses} do
      {true, []} -> op(ctx, list, {:insert, row, :last}, opts)
      {true, _} -> []
      {false, uses} -> op(ctx, list, {:unpick, uses}, opts)
    end
  end

  def op(ctx, list, {:reorder, rows}, opts),
    do: reordered(ctx, list, keys(ctx, list), rows |> Enum.map(&name(ctx, list, &1)) |> Enum.uniq(), opts)

  def op(ctx, list, {:put, row, values}, opts),
    do: Enum.flat_map(present(ctx, list, row), &put(ctx, list, &1, values, opts))

  def op(ctx, list, {:typed, row, values}, opts), do: put(ctx, list, name(ctx, list, row), values, opts)

  def op(ctx, list, {:deliver, row, ref, values}, opts),
    do: if(dropped?(ctx, list, ref), do: [], else: op(ctx, list, {:put, row, values}, opts))

  def op(_, list, {:drop_upload, ref}, opts), do: [member(list, upload_key(ref), :absent, :present, opts)]

  # The key of a pick made just now of what a stored row points to: that row's
  defp brought_back(ctx, list, value) do
    spec = Rows.spec(ctx, list)
    picked(ctx, spec, list, spec.pick && [{spec.pick, value}])
  end

  defp keys(ctx, list), do: for({key, _} <- Rows.rows(ctx, list), do: key)
  defp name(ctx, list, row), do: Registers.canonical_row(list, row, ctx.names)
  defp present(ctx, list, row), do: Enum.filter(keys(ctx, list), &(&1 == name(ctx, list, row)))

  @doc "The key of the row an upload adds, whichever form it lands in, and however often."
  def upload_key(ref), do: "new-upload-#{ref}"

  defp dropped?(ctx, list, ref), do: match?(%{value: :absent}, ctx.registers[Registers.member(list, upload_key(ref))])

  # The named rows take the places they have between them
  defp reordered(ctx, list, keys, rows, opts) do
    named = Enum.filter(rows, &(&1 in keys))

    {order, _} =
      Enum.map_reduce(keys, named, fn
        key, [next | rest] = left -> if key in named, do: {next, rest}, else: {key, left}
        key, [] -> {key, []}
      end)

    for {row, anchor} <- Registers.moves(keys, order), do: move(ctx, list, row, anchor, opts)
  end

  defp put(ctx, list, row, values, opts) do
    opts = Keyword.put(opts, :source, :input)

    for {name, value} <- values,
        {column, value} <- posted_leaves(ctx, list, row, %{to_string(name) => value}),
        edit <- leaf(ctx, list, row, column, nested_value(column, value), opts),
        do: edit
  end

  # A row that is there already, picked again or delivered twice, keeps what
  # it has.
  defp added(ctx, list, %Ecto.Changeset{} = changeset, anchor, opts) do
    spec = Rows.spec(ctx, list)
    [row] = name_list([changeset], ctx, list, %{}, opts)
    key = SubformHelpers.row_key(row)
    now = Rows.snapshot_row(row, list, key, ctx.grants.lists, ctx.names)
    added? = is_map_key(ctx.registers, Registers.member(list, key)) or stored?(ctx, list, key)

    cond do
      List.keymember?(Rows.rows(ctx, list), key, 0) ->
        []

      added? and (spec.pick || spec.kind == :links) ->
        insert(ctx, list, key, anchor, opts)

      added? ->
        []

      true ->
        insert(ctx, list, key, anchor, opts) ++
          starting_leaves(ctx, list, key, now, opts) ++ nested(ctx, list, key, now, opts)
    end
  end

  defp starting_leaves(ctx, list, row, now, opts) do
    for {{:leaf, ^list, ^row, name} = leaf, value} <- now,
        value != starting_value(ctx, list, row, name, leaf, [], %{}),
        do: leaf_edit(ctx, list, row, name, value, starting(opts))
  end

  defp nested(ctx, list, row, now, opts) do
    for({{:order, inner, _, _}, rows} <- now, inner != list, List.starts_with?(inner, list ++ [row]), do: {inner, rows})
    |> Enum.sort_by(fn {inner, _} -> {length(inner), inner} end)
    |> Enum.flat_map(fn {inner, rows} -> list_changes(ctx, inner, rows, %{}, now, opts) end)
  end

  ## Edits

  @doc "`row` goes in after the row `anchor`, first when nil."
  def insert(ctx, list, row, anchor, opts) do
    spec = Rows.spec(ctx, list)
    member = member(list, row, :present, :absent, opts)

    # Picking what was taken out is a choice made again. An added row, by
    # contrast, stays removed.
    member =
      if spec.pick || spec.kind == :links,
        do: Map.merge(member, %{undo?: true, initial: if(stored?(ctx, list, row), do: :present, else: :absent)}),
        else: member

    if spec.cardinality == :many,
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
  defp listed(%{kind: :links} = spec, params) do
    ids = List.wrap(params[Atom.to_string(spec.field)])
    for {id, index} <- Enum.with_index(ids), id not in [nil, ""], do: {to_string(index), %{"id" => to_string(id)}}
  end

  defp listed(spec, params) do
    rows = params[Atom.to_string(spec.field)]
    rows = if spec.cardinality == :one, do: [{"0", rows}], else: rows |> indexed() |> in_order(params[spec.sort])
    Enum.filter(rows, fn {_, row} -> is_map(row) end)
  end

  # A subform's rows are posted under their numbers, and their order in the
  # sort param. One it doesn't list comes last.
  defp in_order(rows, order) when is_list(order) do
    places = order |> Enum.with_index() |> Map.new()
    Enum.sort_by(rows, fn {index, _} -> Map.get(places, index, map_size(places)) end)
  end

  defp in_order(rows, _), do: rows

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
          do: {index, Registers.canonical_row(list, SubformHelpers.param_key(row), ctx.names), row}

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
      for field <- Grants.nested(spec),
          address = list ++ [row, field],
          used <- used_rows(ctx, address, Rows.spec(ctx, address), params, opts),
          do: used

    own ++ nested
  end
end

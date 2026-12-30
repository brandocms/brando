defmodule BrandoAdmin.Components.Form.Rows.Recovery do
  @moduledoc """
  An editor's own unsaved work in the entry's rows, told from what others
  did to the same rows: the rows they added, removed or moved, and the inputs
  they typed in (`own/2`). It is kept in two places.

    * A recovery copy holds the work with its values. Restoring one applies
      the work to the rows there are by then (`edits/3`).
    * The page names it without the values it shows (`marker/2`). When the
      session is gone and no other form is left, a returning form gives back
      that much and what was typed offline (`page_edits/5`). The rest of what
      the browser shows can be a colleague's.

  Text whose row is gone, because someone removed it or a colleague's unsaved
  row did not survive, is offered to its author for review (`loose/2`). It is
  never put in another row, and never brings the row back.

  Work is JSON: `"own"`, the operations in the order they apply, and
  `"names"`, the other names its rows can have by then
  (`Brando.EditSession.Rows`). The page also has `"numbers"`, LiveView's for
  the rows without an id.
  """

  alias Brando.EditSession.Entry
  alias Brando.EditSession.Rows, as: Registers
  alias Brando.Galleries.GalleryObject
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias Ecto.Changeset

  @doc "What `user_id` has done that isn't stored."
  def own(ctx, user_id) do
    mine = Map.filter(ctx.registers, fn {key, held} -> mine?(ctx, key, held, user_id) end)
    lists = for {{_, list, _, _}, _} <- mine, uniq: true, do: list

    operations =
      lists
      |> Enum.sort_by(&{length(&1), &1})
      |> Enum.flat_map(&(structure(ctx, &1, mine, user_id) ++ typed(ctx, &1, mine, user_id)))

    %{"own" => operations, "names" => names(ctx)}
  end

  defp mine?(_, _, %{withheld?: true}, _), do: false
  defp mine?(_, {:order, _, _, _}, held, user_id), do: held.pending? and moved(held, user_id) != []

  defp mine?(ctx, {:leaf, list, _, name} = key, held, user_id) do
    stored = with :unloaded <- Registers.stored(ctx.read, key), do: held.initial
    Entry.authored?(held, user_id) and not Changes.same?(Rows.spec(ctx, list), name, held.value, stored)
  end

  # A row the form opened with is there though nothing of it is stored
  defp mine?(ctx, key, held, user_id) do
    Entry.authored?(held, user_id) and
      (held.value != Registers.stored(ctx.read, key) or (held.value == :absent and is_map_key(ctx.state.layer, key)))
  end

  defp moved(held, user_id), do: for({row, ^user_id} <- held[:moved] || %{}, do: row)

  # A place is told by a row that is stored or this editor's own: one of a
  # colleague's can be gone when the work is applied again.
  defp structure(ctx, list, mine, user_id) do
    rows = for {row, _} <- Rows.rows(ctx, list), do: row
    stored = Rows.stored_keys(ctx, list)
    moved = moved(mine[Registers.order(list)] || %{}, user_id)

    {placed, _} =
      Enum.flat_map_reduce(rows, nil, fn row, anchor ->
        added? = is_map_key(mine, Registers.member(list, row))
        kind = if added?, do: "add", else: row in moved && "move"
        operations = if kind, do: [Map.put(operation(kind, list, row), "after", anchor)], else: []
        {operations, if(added? or row in stored, do: row, else: anchor)}
      end)

    removed = for {{:member, ^list, row, _}, %{value: :absent}} <- mine, do: operation("remove", list, row)
    placed ++ removed
  end

  defp typed(ctx, list, mine, user_id) do
    for {{:leaf, ^list, row, name}, held} <- mine, not discarded?(ctx, list, row, user_id) do
      place =
        Map.reject(%{"at" => position(ctx, list, row), "label" => label(ctx, list, row, user_id)}, &is_nil(elem(&1, 1)))

      operation("type", list, row) |> Map.merge(%{"name" => leaf_name(name), "value" => held.value}) |> Map.merge(place)
    end
  end

  # Text in a row its author has removed went with it
  defp discarded?(ctx, list, row, user_id), do: not shown?(ctx, list, row) and removed_by?(ctx, list, row, user_id)

  defp operation(kind, list, row), do: %{"op" => kind, "list" => plain(list), "row" => row}

  defp plain(list), do: Enum.map(list, &to_string/1)
  defp leaf_name({column, language}), do: [Atom.to_string(column), language]
  defp leaf_name(column), do: Atom.to_string(column)

  defp position(ctx, list, row) do
    case Enum.find_index(Rows.rows(ctx, list), &(elem(&1, 0) == row)) do
      nil -> ctx.state.gone[{list, row}][:at]
      index -> index + 1
    end
  end

  # Stored text or the editor's own. A copy holds nothing of a colleague's.
  defp label(ctx, list, row, user_id) do
    Rows.label(Rows.spec(ctx, list), fn column ->
      key = Registers.leaf(list, row, column)

      case ctx.registers[key] do
        %{value: value} = held -> Entry.authored?(held, user_id) && value
        _ -> Registers.stored(ctx.read, key)
      end
    end)
  end

  # An added row can be stored by the time the work is applied, under the id
  # reserved for it. Rows without ids are named by what is stored.
  defp names(ctx) do
    current = for {{:order, list, _, _}, _} <- ctx.registers, row <- positions(ctx, list), into: MapSet.new(), do: row

    aliases =
      for {{list, name}, row} <- ctx.names.aliases,
          String.starts_with?(name, "id-") or MapSet.member?(current, {list, name}),
          do: [plain(list), row, name]

    # A form that knows of no other calls the stored one by its first name
    aliases ++
      for {list, row} <- ctx.names.only,
          Rows.spec(ctx, list).cardinality == :one,
          do: [plain(list), row, Registers.only_key()]
  end

  defp positions(ctx, list) do
    case Registers.stored_rows(ctx.entry, list, ctx.names) do
      [{_, row} | _] = rows when not is_map_key(row, :id) ->
        digest = Registers.digest(Enum.map(rows, &elem(&1, 1)))
        for index <- 0..(length(rows) - 1), do: {list, Registers.position_key(digest, index)}

      _ ->
        []
    end
  end

  ## Applying work again

  @doc """
  `work` as edits on the rows of `ctx`. A row that is gone stays gone. What
  was typed in it has no row then, and `loose/2` finds it.

  `:author` is an editor who goes back to work they had: the rows they have
  removed since are there again.
  """
  def edits(ctx, work, opts) do
    ctx = naming(ctx, work)
    {author, opts} = Keyword.pop(opts, :author)

    {edits, _} =
      work["own"]
      |> List.wrap()
      |> Enum.flat_map_reduce(MapSet.new(), fn operation, added ->
        case read(ctx, operation) do
          {kind, list, row} -> apply_again(ctx, kind, list, row, operation, added, opts)
          nil -> {[], added}
        end
      end)

    undone(ctx, work, author, opts) ++ edits
  end

  defp undone(_, _, nil, _), do: []

  defp undone(ctx, work, author, opts) do
    {removed, added} =
      for(%{"op" => kind} = operation when kind in ["add", "remove"] <- List.wrap(work["own"]), do: read(ctx, operation))
      |> Enum.split_with(&match?({"remove", _, _}, &1))

    for {{:member, list, row, _}, %{value: :absent, operation: %{author_id: ^author}}} <- ctx.registers,
        {"remove", list, row} not in removed,
        row in Rows.stored_keys(ctx, list) or {"add", list, row} in added,
        do: Changes.undo_removal(ctx, list, row, opts)
  end

  defp apply_again(ctx, kind, list, row, operation, added, opts) do
    there? = there?(ctx, list, row) or MapSet.member?(added, {list, row})
    anchor = Registers.canonical_row(list, operation["after"], ctx.names)

    case kind do
      # Its membership says that someone has removed it since
      "add" when there? or is_map_key(ctx.registers, {:member, list, row, nil}) -> {[], added}
      "add" -> {Changes.insert(ctx, list, row, anchor, opts), MapSet.put(added, {list, row})}
      "remove" when there? -> {[Changes.remove(ctx, list, row, opts)], added}
      "move" when there? -> {[Changes.move(ctx, list, row, anchor, opts)], added}
      "type" -> {typed_again(ctx, list, row, operation, opts), added}
      _ -> {[], added}
    end
  end

  defp typed_again(ctx, list, row, operation, opts) do
    case register(ctx, "type", list, row, operation) do
      nil -> []
      {_, _, _, name} -> [Changes.leaf_edit(ctx, list, row, name, operation["value"], opts)]
    end
  end

  @doc "The register an operation is about, nil for one this form doesn't have."
  def key(ctx, operation) do
    with {kind, list, row} <- read(ctx, operation), do: register(ctx, kind, list, row, operation)
  end

  defp there?(ctx, list, row), do: List.keymember?(Rows.rows(ctx, list), row, 0)

  defp read(ctx, %{"op" => kind, "list" => list, "row" => row}) when is_binary(row) do
    with {:ok, list} <- address(ctx, list), do: {kind, list, Registers.canonical_row(list, row, ctx.names)}
  end

  defp read(_, _), do: nil

  defp address(ctx, [field | nested]) do
    with field when field != nil <- known(Map.keys(ctx.grants.lists), field), do: address(ctx, [field], nested)
  end

  defp address(_, _), do: nil

  defp address(_, list, []), do: {:ok, list}

  defp address(ctx, list, [row, field | nested]) when is_binary(row) do
    with field when field != nil <- known(Grants.nested(Rows.spec(ctx, list)), field),
         do: address(ctx, list ++ [Registers.canonical_row(list, row, ctx.names), field], nested)
  end

  defp address(_, _, _), do: nil

  defp column(ctx, list, [column, language]) when is_binary(language) do
    with name when name != nil <- column(ctx, list, column), do: {name, language}
  end

  defp column(ctx, list, column), do: known(Rows.spec(ctx, list).columns, column)

  defp known(names, name), do: Enum.find(names, &(Atom.to_string(&1) == name))

  @doc "`ctx` with the names `work` has for rows the form knows by another."
  def naming(ctx, work) do
    for(
      [list, row, name] when is_list(list) and is_binary(row) and is_binary(name) <- List.wrap(work["names"]),
      do: {list, row, name}
    )
    |> Enum.sort_by(fn {list, _, _} -> length(list) end)
    |> Enum.reduce(ctx, fn {list, row, name}, ctx ->
      with {:ok, list} <- address(ctx, list),
           known = Registers.canonical_row(list, name, ctx.names),
           true <- known != Registers.canonical_row(list, row, ctx.names) and there?(ctx, list, known) do
        put_in(ctx.names.aliases[{list, row}], known)
      else
        _ -> ctx
      end
    end)
  end

  ## The page

  @doc "What the page says of its rows, nil when there is nothing to say."
  def marker(ctx, user_id) do
    work = own(ctx, user_id)
    own = Enum.map(work["own"], &Map.take(&1, ["op", "list", "row", "name", "after"]))
    numbers = numbers(ctx)

    if own != [] or work["names"] != [] or numbers != [],
      do: Jason.encode!(%{work | "own" => own} |> Map.put("numbers", numbers))
  end

  # A row without an id can be on the page by its number alone. The next form
  # numbers its rows anew.
  defp numbers(ctx) do
    for {list, numbers} <- ctx.state.numbers,
        {row, stored} <- Rows.rows(ctx, list),
        is_nil(stored) or is_nil(Map.get(stored, :id)),
        number = numbers[row],
        do: [plain(list), row, number]
  end

  @doc "`ctx` as the page with `marker` had its rows: by its names and numbers for them."
  def page(ctx, marker) do
    work = decode(marker)
    ctx = naming(ctx, work)

    numbers =
      for [list, row, number] when is_binary(row) and is_integer(number) <- List.wrap(work["numbers"]),
          {:ok, list} <- [address(ctx, list)],
          reduce: %{} do
        numbers ->
          row = Registers.canonical_row(list, row, ctx.names)
          Map.update(numbers, list, %{row => number}, &Map.put(&1, row, number))
      end

    %{ctx | state: %{ctx.state | numbers: numbers}}
  end

  @doc """
  What a form LiveView recovered gives back. `params` are the entry's as the
  browser had them, `marker` what the page said of them and `offline` the
  inputs changed while it was away. What the session holds is newer than the
  page, unless it was changed offline.
  """
  # A page the version before 0.55 drew has no marker at all, and can't say
  # what it knew. A stored row it lacks can be one a colleague has saved since,
  # a saved one that is gone theirs to delete, and another order theirs too.
  # So it gives back the rows that are new, the values in the rows both have,
  # and what was typed offline. TODO: remove in 0.56
  def page_edits(ctx, params, nil, offline, opts) do
    known = page(ctx, nil)
    params = ctx |> part_nameless(params) |> name_pictures(ctx, Map.to_list(ctx.grants.lists), [])
    typed = for path <- offline, %{key: {:leaf, _, _, _}} = edit <- Changes.event(known, params, path, opts), do: edit
    compared = Changes.event(known, params, nil, Keyword.put(opts, :shown, opened(ctx)))

    added =
      for %{key: {:member, list, "new-" <> _ = row, _} = key, value: :present} <- compared,
          not in_session?(ctx, key),
          into: MapSet.new(),
          do: {list, row}

    typed_keys = Enum.map(typed, & &1.key)
    Enum.filter(compared, &(&1.key not in typed_keys and told?(ctx, &1, added))) ++ typed
  end

  def page_edits(ctx, params, marker, offline, opts) do
    work = decode(marker)
    known = page(ctx, marker)
    posted = known |> Changes.posted(params) |> Map.new()
    own = work["own"] |> List.wrap() |> Enum.flat_map(&from_page(known, &1, posted))
    changed = for path <- offline, edit <- Changes.event(known, params, path, opts), do: edit

    edits(ctx, %{work | "own" => own}, Keyword.delete(opts, :identity)) ++ changed
  end

  # A stored row without an id is told by its place in such a page. When there
  # is another number of them by now they are other rows, and storage lacks
  # these, as it does one with an id that is gone.
  defp part_nameless(ctx, params) do
    for {field, %{cardinality: :many, schema: schema}} <- ctx.grants.lists,
        schema.__schema__(:primary_key) == [],
        name = Atom.to_string(field),
        %{} = rows <- [params[name]],
        nameless = for({index, %{} = row} <- rows, not is_map_key(row, "_key"), do: {index, row}),
        length(nameless) != length(Rows.stored_keys(ctx, [field])),
        {index, row} <- nameless,
        reduce: params do
      params -> put_in(params[name][index], Map.put(row, "id", "gone-#{index}"))
    end
  end

  # Such a page names a picture that isn't stored by its image or video alone.
  # Every page that has it gives it the same key, so it is put in once. When the
  # gallery holds another use of it by now, nothing tells which of them the
  # page has, and the gallery stays as it is.
  defp name_pictures(params, ctx, lists, above) when is_map(params) do
    for {field, spec} <- lists, name = Atom.to_string(field), %{} = rows <- [params[name]], reduce: params do
      params -> Map.put(params, name, name_rows(rows, ctx, spec, above ++ [field]))
    end
  end

  defp name_pictures(params, _, _, _), do: params

  defp name_rows(rows, ctx, %{schema: GalleryObject}, list) do
    held =
      for {key, _} = held <- Rows.rows(ctx, list),
          media = media(&Rows.value(ctx, list, held, :"#{&1}_id")),
          do: {key, media}

    posted = for {_, row} <- rows, key = param_key(ctx, list, row), do: key
    others = Enum.reject(held, fn {key, _} -> key in posted end)

    {rows, _} =
      rows
      |> Enum.sort_by(fn {index, _} -> Integer.parse(index) end)
      |> Enum.map_reduce(%{}, fn {index, row}, uses ->
        media = is_map(row) && is_nil(param_key(ctx, list, row)) && media(&row["#{&1}_id"])
        if media, do: {{index, name_picture(row, media, uses, others)}, count(uses, media)}, else: {{index, row}, uses}
      end)

    Map.new(rows)
  end

  defp name_rows(row, ctx, %{cardinality: :one} = spec, list),
    do: name_pictures_in(row, ctx, spec, list, only_row(ctx, list, row))

  defp name_rows(rows, ctx, spec, list),
    do: Map.new(rows, fn {n, row} -> {n, name_pictures_in(row, ctx, spec, list, param_key(ctx, list, row))} end)

  defp name_pictures_in(row, ctx, spec, list, key),
    do: name_pictures(row, ctx, Enum.map(Grants.nested(spec), &{&1, Grants.spec_in(spec, &1)}), list ++ [key || ""])

  # An `id` that storage lacks is a row that is gone (`part_nameless/2`)
  defp name_picture(row, media, uses, others) do
    key = "new-page-#{media}-#{uses[media] || 0}"
    other? = Enum.any?(others, fn {at, used} -> used == media and at != key end)
    Map.put(row, if(other?, do: "id", else: "_key"), key)
  end

  defp count(uses, media), do: Map.update(uses, media, 1, &(&1 + 1))

  defp media(value) do
    Enum.find_value(~w(image video), fn type ->
      id = value.(type)
      if id not in [nil, ""], do: "#{type}-#{id}"
    end)
  end

  defp param_key(ctx, list, row), do: Registers.canonical_row(list, SubformHelpers.param_key(row), ctx.names)

  defp only_row(ctx, list, row) do
    param_key(ctx, list, row) || Enum.find_value(Rows.rows(ctx, list), &elem(&1, 0)) || Rows.implicit_key(ctx, list)
  end

  defp told?(ctx, %{key: {:member, list, row, _}} = edit, added),
    do: edit.value == :present and {list, row} in added and in_list?(ctx, list, row, added)

  defp told?(ctx, %{key: {:order, list, _, _}, place: {row, _}} = edit, added),
    do: edit[:move?] != true and {list, row} in added and in_list?(ctx, list, row, added)

  defp told?(ctx, %{key: {:leaf, list, row, _} = key}, added),
    do: not in_session?(ctx, key) and in_list?(ctx, list, row, added)

  # What the form opened with is nobody's edit
  defp in_session?(ctx, key), do: ctx.registers[key] != ctx.state.layer[key]

  # The row, and every row around it, is there or among those added
  defp in_list?(ctx, list, row, added) do
    ({list, row} in added or there?(ctx, list, row)) and
      case Enum.split(list, -2) do
        {[], _} -> true
        {outer, [owner, _]} -> in_list?(ctx, outer, owner, added)
      end
  end

  # What a form shows before anyone has changed it. An unstarted one-to-one
  # row is in it with the values its inputs begin with.
  defp opened(%{entry: entry, names: names, grants: %{lists: lists}} = ctx) do
    ctx = Rows.with_registers(ctx, ctx.state.layer)
    shown = Rows.snapshot(Changeset.change(entry), lists, names, &Rows.implicit_key(ctx, &1))

    unstarted =
      for {{:implicit, list, _, _}, row} <- shown,
          %{schema: schema, columns: columns} = Rows.spec(ctx, list),
          pair <- [
            {Registers.order(list), [row]}
            | for({name, value} <- Rows.values(struct(schema), columns), do: {Registers.leaf(list, row, name), value})
          ],
          do: pair

    layer =
      for {{kind, list, _, _} = key, held} <- ctx.registers,
          do:
            if(kind == :leaf,
              do: {key, held.value},
              else: {Registers.order(list), Enum.map(Rows.rows(ctx, list), &elem(&1, 0))}
            )

    shown |> Map.merge(Map.new(unstarted)) |> Map.merge(Map.new(layer))
  end

  defp from_page(ctx, operation, posted) do
    key = key(ctx, operation)
    if key == nil or in_session?(ctx, key), do: [], else: from_page(ctx, operation, key, posted)
  end

  defp from_page(ctx, %{"op" => "type"} = operation, key, posted) do
    case posted do
      %{^key => value} -> typed_over(ctx, key, Map.put(operation, "value", value))
      _ -> if unset?(ctx, key, posted), do: [Map.put(operation, "value", nil)], else: []
    end
  end

  defp from_page(ctx, %{"op" => "add"} = operation, key, posted),
    do: if(shows?(ctx, key, posted), do: [operation], else: [])

  defp from_page(_, operation, _, _), do: [operation]

  # A picture on the page has an image or a video. One in a transformer's card
  # isn't among the inputs, and nothing says which it was.
  defp shows?(ctx, {:member, list, row, _}, posted) do
    not picture?(ctx, list) or
      Enum.any?([:image_id, :video_id], &(posted[Registers.leaf(list, row, &1)] not in [nil, ""]))
  end

  # A setting its editor has taken off a picture isn't on the page any more
  defp unset?(ctx, {:leaf, list, row, {_, _}}, posted),
    do: picture?(ctx, list) and is_map_key(posted, Registers.leaf(list, row, :image_id))

  defp unset?(_, _, _), do: false

  defp picture?(ctx, list), do: Rows.spec(ctx, list).schema == GalleryObject

  # What the row started with, sent back as it was, is not typed
  defp typed_over(ctx, {_, list, _, name} = key, %{"value" => value} = operation) do
    held = ctx.state.layer[key]
    if held && Changes.same?(Rows.spec(ctx, list), name, value, held.value), do: [], else: [operation]
  end

  defp register(ctx, "type", list, row, operation) do
    with name when name != nil <- column(ctx, list, operation["name"]), do: Registers.leaf(list, row, name)
  end

  defp register(_, "move", list, _, _), do: Registers.order(list)
  defp register(_, _, list, row, _), do: Registers.member(list, row)

  defp decode(marker) do
    with true <- is_binary(marker), {:ok, %{} = work} <- Jason.decode(marker) do
      Map.merge(%{"own" => [], "names" => []}, work)
    else
      _ -> %{"own" => [], "names" => []}
    end
  end

  ## Without a row

  @doc """
  The leaf registers of `user_id`'s unsaved text whose row is gone, unless they
  removed it themselves. What the row started with is not theirs. A value that
  may not leave its input (a password, a redacted field) goes with the row.
  """
  def loose(ctx, user_id) do
    for {{:leaf, list, row, _} = key, held} <- ctx.registers,
        mine?(ctx, key, held, user_id),
        held.operation.source != :default,
        Grants.access(ctx.grants, key) != :private,
        not shown?(ctx, list, row),
        not removed_by?(ctx, list, row, user_id),
        do: {key, held}
  end

  @doc "Whether the form has `row`, and every row around it."
  def shown?(ctx, list, row) do
    there?(ctx, list, row) and
      case Enum.split(list, -2) do
        {[], _} -> true
        {outer, [owner, _]} -> shown?(ctx, outer, owner)
      end
  end

  defp removed_by?(ctx, list, row, user_id) do
    case {ctx.registers[Registers.member(list, row)], Enum.split(list, -2)} do
      {%{value: :absent, operation: %{author_id: ^user_id}}, _} -> true
      {_, {[], _}} -> false
      {_, {outer, [owner, _]}} -> removed_by?(ctx, outer, owner, user_id)
    end
  end
end

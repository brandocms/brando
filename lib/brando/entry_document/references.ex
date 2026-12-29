defmodule Brando.EntryDocument.References do
  @moduledoc false
  # Loads the records a document only has the ids of: `EntryDocument.with_references/1`

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization
  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Catalog
  alias Brando.Blueprint
  alias Brando.Content.Identifier
  alias Brando.Content.SharedLibrary
  alias Brando.EntryDocument
  alias Brando.Repo
  alias Brando.Tenant
  alias Ecto.Association.BelongsTo
  alias Ecto.Association.ManyToMany
  alias Ecto.Association.NotLoaded

  # A block says beside each of these whether the id is the shared library's or the
  # site's own: both can have one with the same
  @library %{
    module_id: {:module, :module_origin},
    container_id: {:container, :container_origin},
    palette_id: {:palette, :palette_origin}
  }

  def load(%schema{} = record) do
    preloads = if Blueprint.blueprint?(schema), do: Blueprint.preloads_for(schema), else: []
    [record] = Authorization.with_snapshots(fn -> refer([record], preloads) end)
    record
  end

  @doc "`record` without the loaded records its keys no longer name"
  def unload_moved(%schema{} = record), do: Ecto.reset_fields(record, moved([record], schema))

  # `records` are of one schema, wherever in the document they are, so what they
  # refer to is read once for all of them
  defp refer([%schema{} | _] = records, preloads) do
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__schema__, 1) do
      preloads = by_name(preloads)
      own = records |> Enum.flat_map(&EntryDocument.own_relations/1) |> Enum.uniq()
      rows = own ++ schema.__schema__(:embeds)
      others = Enum.uniq(Map.keys(preloads) ++ moved(records, schema)) -- rows

      records = Enum.map(records, &with_unloaded/1)
      records = Enum.reduce(rows, records, &refer_rows(&2, schema.__schema__(:association, &1), &1, preloads[&1]))
      Enum.reduce(others, records, &put_records(&2, schema.__schema__(:association, &1), preloads[&1]))
    else
      records
    end
  end

  defp refer(none, _preloads), do: none

  # The query that gives each relation, or nil, and what to load under it
  defp by_name(preloads) do
    preloads = preloads |> List.wrap() |> List.flatten()

    preloads
    |> Enum.map(fn
      {name, %Ecto.Query{} = query} -> {name, {query, query.preloads}}
      {name, {query, under}} -> {name, {query, List.wrap(under)}}
      # The blocks in a block, each loaded as it is
      {name, fun} when is_function(fun) -> {name, {nil, List.delete(preloads, :parent)}}
      {name, under} -> {name, {nil, List.wrap(under)}}
      name -> {name, {nil, []}}
    end)
    |> Enum.reduce(%{}, fn {name, {query, under}}, by_name ->
      Map.update(by_name, name, {query, under}, fn {q, u} -> {q || query, u ++ under} end)
    end)
  end

  # The other associations as a load without their preload has them. One the
  # record has no key for is one its schema has got since.
  defp with_unloaded(%schema{} = record) do
    others =
      for name <- schema.__schema__(:associations) -- EntryDocument.own_relations(record),
          assoc = schema.__schema__(:association, name),
          not is_struct(assoc, BelongsTo) or is_map_key(record, assoc.owner_key),
          do: name

    schema |> struct() |> Map.take(others) |> Map.merge(record)
  end

  # Loaded, but no longer the record its key names
  defp moved(records, schema) do
    for name <- schema.__schema__(:associations),
        %BelongsTo{} = assoc <- [schema.__schema__(:association, name)],
        Enum.any?(records, &(EntryDocument.held?(&1, name) and not named?(&1, assoc))),
        do: name
  end

  defp named?(record, %BelongsTo{field: name, owner_key: key, related_key: related_key}) do
    case Map.get(record, name) do
      %NotLoaded{} -> false
      nil -> is_nil(Map.get(record, key))
      loaded -> Map.get(loaded, related_key) == Map.get(record, key) and shared?(record, key) == shared?(loaded)
    end
  end

  # Without a site there is no shared library: its id is the site's own then
  defp shared?(record, key) do
    case @library do
      %{^key => {_kind, origin}} -> Map.get(record, origin) == :shared and is_binary(Tenant.current_prefix())
      _ -> false
    end
  end

  defp shared?(loaded), do: Map.get(loaded, :library_origin) == :shared

  # One that is gone keeps its id
  defp refer_rows(records, %ManyToMany{field: name, related: related} = assoc, name, preload) do
    ids = for record <- records, %{id: id} <- List.wrap(rows(record, name)), do: id
    found = fetch(ids, assoc, :id, preload)
    collect = fn ids -> Enum.map(ids, &(found[&1.id] || struct(related, id: &1.id))) end
    Enum.map(records, &if(is_list(rows(&1, name)), do: Map.update!(&1, name, collect), else: &1))
  end

  defp refer_rows(records, _assoc, name, preload) do
    {_query, under} = preload || {nil, []}
    rows = records |> Enum.flat_map(&List.wrap(rows(&1, name))) |> refer(under)
    {records, []} = Enum.map_reduce(records, rows, &take_rows(&1, name, rows(&1, name), &2))
    records
  end

  defp rows(record, name), do: if(EntryDocument.held?(record, name), do: Map.get(record, name))

  defp take_rows(record, name, %_{}, [row | rows]), do: {Map.put(record, name, row), rows}

  defp take_rows(record, name, [_ | _] = held, rows) do
    {held, rows} = Enum.split(rows, length(held))
    {Map.put(record, name, held), rows}
  end

  defp take_rows(record, _name, _none, rows), do: {record, rows}

  defp put_records(records, %BelongsTo{field: name, owner_key: key, related_key: related_key} = assoc, preload) do
    missing? = &(is_map_key(&1, key) and not named?(&1, assoc))
    ids = records |> Enum.filter(missing?) |> Enum.group_by(&shared?(&1, key), &Map.get(&1, key))
    found = fetch(ids[false] || [], assoc, related_key, preload)
    shared = if ids[true], do: fetch_shared(ids[true], assoc), else: %{}

    Enum.map(records, fn record ->
      from = if shared?(record, key), do: shared, else: found
      if missing?.(record), do: Map.put(record, name, from[Map.get(record, key)]), else: record
    end)
  end

  # A list of other entries, such as a page's fragments: they name the entry, so
  # it is what they say now
  defp put_records([%schema{} | _] = records, %{field: name, cardinality: cardinality}, {query, under}) do
    fields = schema.__schema__(:fields)
    # In the site and environment of today, wherever the version was stored
    owners = Enum.map(records, &struct(schema, Map.take(&1, fields)))
    preload = if query, do: {query, under}, else: under
    lists = for owner <- Repo.preload(owners, [{name, preload}]), do: owner |> Map.get(name) |> List.wrap()
    unreadable = lists |> Enum.concat() |> unreadable()

    Enum.zip_with(records, lists, fn record, list ->
      list = without(list, unreadable)
      Map.put(record, name, if(cardinality == :many, do: list, else: List.first(list)))
    end)
  end

  defp fetch(ids, assoc, key, preload) do
    {query, under} = preload || {nil, []}

    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        records =
          from(r in (query || assoc.queryable), where: field(r, ^key) in ^ids) |> Repo.all() |> Repo.preload(under)

        records |> without(unreadable(records)) |> Map.new(&{Map.get(&1, key), &1})
    end
  end

  # The shared library's rows are in no site to read them in: whoever may read the
  # site's own of the kind reads them
  defp fetch_shared(ids, %{owner_key: key, related: schema}) do
    {kind, _origin} = @library[key]
    scope = Authorization.enabled?() && Boundary.current_scope()
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if ids == [] or (scope && Boundary.authorize(scope, :read, schema) != :ok),
      do: %{},
      else: SharedLibrary.shared_for_current_tenant(kind, ids)
  end

  # The records the viewer may not read among `records`, which were just loaded,
  # and all that is loaded in them: a video's thumbnail and its file are records
  # of their own too, and so are the images in the blocks of another entry
  defp unreadable(records) do
    if Authorization.enabled?() and Boundary.current_scope() do
      for {schema, ids} <- records |> referred() |> Enum.group_by(& &1.__struct__, &Map.get(&1, :id)),
          ids = Enum.uniq(ids),
          id <- ids -- readable(schema, ids),
          into: MapSet.new(),
          do: {schema, id}
    else
      MapSet.new()
    end
  end

  defp readable(Identifier, ids),
    do: from(i in Identifier, where: i.id in ^ids, select: i.id) |> Boundary.query(Identifier) |> Repo.all()

  # One without a permission of its own (the link between two language versions)
  # comes with the entry it is in, which the viewer may read
  defp readable(schema, ids) do
    if Catalog.schema(schema),
      do: for({_schema, id} <- Boundary.readable_entries(for id <- ids, do: {schema, id}), do: id),
      else: ids
  end

  defp referred(records), do: Enum.flat_map(records, &[&1 | referred_in(&1)])

  defp referred_in(record) do
    Enum.flat_map(loaded(record), fn {_name, own?, value} ->
      if own?, do: value |> List.wrap() |> Enum.flat_map(&referred_in/1), else: value |> List.wrap() |> referred()
    end)
  end

  # One goes from a list, and is nil where a key names it
  defp without(records, unreadable) do
    if Enum.empty?(unreadable),
      do: records,
      else:
        for(
          %schema{} = record <- records,
          {schema, Map.get(record, :id)} not in unreadable,
          do: without_in(record, unreadable)
        )
  end

  defp without_in(record, unreadable) do
    Enum.reduce(loaded(record), record, fn {name, own?, value}, record ->
      rows = List.wrap(value)
      rows = if own?, do: Enum.map(rows, &without_in(&1, unreadable)), else: without(rows, unreadable)
      Map.put(record, name, if(is_list(value), do: rows, else: List.first(rows)))
    end)
  end

  # What is loaded in `record`, and whether those are rows of its own. The records
  # of a many-to-many are not, though a document names them.
  defp loaded(%schema{} = record) do
    own = EntryDocument.own_relations(record) ++ schema.__schema__(:embeds)

    for name <- Enum.uniq(schema.__schema__(:associations) ++ own), EntryDocument.held?(record, name) do
      {name, name in own and not is_struct(schema.__schema__(:association, name), ManyToMany), Map.get(record, name)}
    end
  end
end

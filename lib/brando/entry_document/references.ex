defmodule Brando.EntryDocument.References do
  @moduledoc false
  # Loads the records a document only has the ids of: `EntryDocument.with_references/1`

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Catalog
  alias Brando.Blueprint
  alias Brando.Content.Identifier
  alias Brando.EntryDocument
  alias Brando.Repo
  alias Ecto.Association.BelongsTo
  alias Ecto.Association.HasThrough
  alias Ecto.Association.ManyToMany
  alias Ecto.Association.NotLoaded

  def load(%schema{} = record) do
    preloads = if Blueprint.blueprint?(schema), do: Blueprint.preloads_for(schema), else: []
    [record] = refer([record], preloads)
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
      loaded -> Map.get(loaded || %{}, related_key) == Map.get(record, key)
    end
  end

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
    found = for(record <- records, missing?.(record), do: Map.get(record, key)) |> fetch(assoc, related_key, preload)
    Enum.map(records, &if(missing?.(&1), do: Map.put(&1, name, found[Map.get(&1, key)]), else: &1))
  end

  # A list of other entries, such as a page's fragments: they name the entry, so
  # it is what they say now
  defp put_records([%schema{} | _] = records, %{field: name} = assoc, {query, under}) do
    fields = schema.__schema__(:fields)
    # In the site and environment of today, wherever the version was stored
    owners = Enum.map(records, &struct(schema, Map.take(&1, fields)))
    # One through another relation takes no query of its own
    preload = if is_struct(assoc, HasThrough), do: under, else: {readable(query, assoc), under}
    lists = for owner <- Repo.preload(owners, [{name, preload}]), do: Map.get(owner, name)
    lists = if is_struct(assoc, HasThrough), do: Enum.map(lists, &only_readable/1), else: lists
    Enum.zip_with(records, lists, &Map.put(&1, name, &2))
  end

  defp fetch(ids, assoc, key, preload) do
    {query, under} = preload || {nil, []}

    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        from(r in readable(query, assoc), where: field(r, ^key) in ^ids)
        |> Repo.all()
        |> Repo.preload(under)
        |> Map.new(&{Map.get(&1, key), &1})
    end
  end

  # What `query` gives, or every record of `assoc`, as the viewer may read them.
  # A row without a permission of its own (a block, the link between two language
  # versions) comes with the entry, which the viewer may read.
  defp readable(query, %{related: related, queryable: queryable}) do
    query = Ecto.Queryable.to_query(query || queryable)
    if related == Identifier or Catalog.schema(related), do: Boundary.query(query, related), else: query
  end

  defp only_readable(records) do
    readable = Boundary.readable_entries(for %schema{id: id} <- records, do: {schema, id})
    Enum.filter(records, fn %schema{id: id} -> {schema, id} in readable end)
  end
end

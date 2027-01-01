defmodule Brando.Content.Proposals.EntryFields do
  @moduledoc """
  Entry fields a proposal sets beyond plain values: media fields, and lists.

  A list is either a join relation an editor fills with a multi select — a
  case's categories, rows of `ProjectCategory` pointing at a `Category` — set
  as the related records' ids, or an `:entries` relation, set as entries
  (`{:entry, schema, id}`) and saved through their identifiers. Either list
  is given as a whole, in its order.

  `display/3` and `current/2` read a list for someone: under an admin scope,
  a record that scope may not read keeps its place without its title.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Content
  alias Brando.Content.Transfer.{Catalog, Error}
  alias Brando.Repo

  @type list_field :: {:join, atom(), module(), module()} | {:entries, module()}

  @doc "The list fields of `schema`, by name."
  @spec lists(module()) :: %{String.t() => list_field()}
  def lists(schema) do
    for relation <- Brando.Blueprint.Relations.__relations__(schema), list = list_field(schema, relation), into: %{} do
      {to_string(relation.name), list}
    end
  rescue
    _ -> %{}
  end

  defp list_field(_schema, %{type: :entries, opts: %{module: join}}), do: {:entries, join}

  defp list_field(schema, %{type: :has_many, name: name, opts: opts}) do
    with true <- Map.get(opts, :cast, false),
         %{related: join, related_key: owner_key} <- schema.__schema__(:association, name),
         true <- is_atom(join) and function_exported?(join, :__schema__, 1),
         [%{owner_key: key, related: related}] <- picks(join, owner_key) do
      {:join, key, related, join}
    else
      _ -> nil
    end
  end

  defp list_field(_schema, _relation), do: nil

  # The one record a join row points at, besides its owner and bookkeeping.
  defp picks(join, owner_key) do
    for name <- join.__schema__(:associations),
        %Ecto.Association.BelongsTo{} = assoc <- [join.__schema__(:association, name)],
        assoc.owner_key != owner_key,
        assoc.related != Brando.Users.User,
        do: assoc
  end

  @doc """
  Load the lists of `entry` — `names`, or all — so they can be read and
  replaced. An entries list loads its identifiers too.
  """
  @spec preload(struct(), [String.t()] | :all) :: struct()
  def preload(entry, names \\ :all) do
    preloads =
      for {name, list} <- lists(entry.__struct__), names == :all or name in names do
        case list do
          {:entries, _join} -> {String.to_existing_atom(name), :identifier}
          _join -> String.to_existing_atom(name)
        end
      end

    if preloads == [], do: entry, else: Repo.preload(entry, preloads)
  end

  @doc "List fields as `describe_content_type` shows them."
  @spec describe(module()) :: [map()]
  def describe(schema) do
    for {name, list} <- lists(schema) do
      case list do
        {:join, _key, related, _join} ->
          %{name: name, type: "list of #{inspect(related)} ids", required: false}

        {:entries, _join} ->
          %{name: name, type: ~s(list of entries [{"content_type":T,"id":N}]), required: false}
      end
    end
  end

  @doc "Problems with the list and media values in `fields` of `schema`."
  @spec problems(module(), map(), term()) :: [{atom(), String.t()}]
  def problems(schema, fields, actor) do
    lists = lists(schema)

    Enum.flat_map(fields, fn {name, value} ->
      case {Map.get(lists, name), value} do
        {nil, _} -> []
        {_, value} when not is_list(value) -> [{:unsupported_value, "#{name} takes a list."}]
        {{:join, _key, related, _join}, ids} -> ids_problems(name, related, ids)
        {{:entries, _join}, entries} -> entries_problems(name, entries, actor)
      end
    end)
  end

  defp ids_problems(name, related, ids) do
    if Enum.all?(ids, &is_integer/1) do
      unique = Enum.uniq(ids)
      found = Repo.one(from(r in related, where: r.id in ^unique, select: count(r.id)))
      if found == length(unique), do: [], else: [{:unknown_target, "#{name} lists an id that does not exist."}]
    else
      [{:unsupported_value, "#{name} takes ids."}]
    end
  end

  defp entries_problems(name, entries, actor) do
    Enum.flat_map(entries, fn
      {:entry, schema, id} ->
        cond do
          match?({:error, _}, Error.protect(fn -> Catalog.load!(schema, id, actor, :read) end)) ->
            [{:unknown_target, "#{name}: the entry was not found."}]

          match?({:error, _}, Content.get_identifier(schema, %{id: id})) ->
            [{:unsupported_value, "#{name}: the entry has no identifier yet."}]

          true ->
            []
        end

      {:new, _} ->
        []

      _ ->
        [{:unsupported_value, ~s(#{name} takes entries as {"content_type", "id"}.)}]
    end)
  end

  @doc """
  Changeset params for `fields`: media as their ids, lists as the rows of
  their join schema. A row that points at what a row of `entry` points at is that
  row, each used once, in order, and keeps what else it has, as in the form.
  """
  @spec params(module(), map(), struct() | nil) :: map()
  def params(schema, fields, entry \\ nil) do
    lists = lists(schema)

    Map.new(fields, fn {name, value} ->
      case {Map.get(lists, name), value} do
        {nil, {kind, id}} when kind in [:image, :video, :file] ->
          {name, id}

        {nil, value} ->
          {name, value}

        {{:join, key, _related, join}, ids} ->
          {name, rows(join, key, ids, stored(entry, name))}

        {{:entries, join}, ids} ->
          {name, rows(join, :identifier_id, Enum.map(ids, &identifier_id/1), stored(entry, name))}
      end
    end)
  end

  defp stored(nil, _name), do: []

  defp stored(entry, name),
    do: with(rows when not is_list(rows) <- Map.get(entry, String.to_existing_atom(name)), do: [])

  defp rows(join, key, ids, stored) do
    sequenced? = :sequence in join.__schema__(:fields)

    {rows, _left} =
      ids
      |> Enum.with_index()
      |> Enum.map_reduce(stored, fn {id, index}, left ->
        row = if sequenced?, do: %{to_string(key) => id, "sequence" => index}, else: %{to_string(key) => id}

        case Enum.find(left, &(Map.get(&1, key) == id)) do
          nil -> {row, left}
          stored -> {Map.merge(row, primary_key(join, stored)), List.delete(left, stored)}
        end
      end)

    rows
  end

  defp primary_key(join, row),
    do: for(key <- join.__schema__(:primary_key), into: %{}, do: {to_string(key), Map.get(row, key)})

  defp identifier_id({:entry, schema, id}) do
    {:ok, identifier} = Content.get_identifier(schema, %{id: id})
    identifier.id
  end

  @doc "A list value as the reviewer reads it: titles, in order."
  @spec display(module(), String.t(), term()) :: String.t() | nil
  def display(schema, name, value) when is_list(value) do
    case Map.get(lists(schema), name) do
      {:join, _key, related, _join} ->
        readable = value |> Enum.map(&{related, &1}) |> Boundary.readable_entries() |> Enum.map(&elem(&1, 1))
        titles = Map.new(Repo.all(from(r in related, where: r.id in ^readable)), &{&1.id, title(&1)})
        Enum.map_join(value, ", ", &Map.get(titles, &1, "##{&1}"))

      {:entries, _join} ->
        titles = readable_titles(for {:entry, schema, id} <- value, do: {schema, id})

        Enum.map_join(value, ", ", fn
          {:entry, schema, id} -> Map.get(titles, {schema, id}, "##{id}")
          other -> inspect(other)
        end)

      nil ->
        nil
    end
  rescue
    _ -> nil
  end

  def display(_schema, _name, _value), do: nil

  # The identifier titles of the `{schema, id}` entries the viewer may read.
  defp readable_titles(entries) do
    readable = Boundary.readable_entries(entries)
    schemas = readable |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    ids = Enum.map(readable, &elem(&1, 1))

    from(i in Content.Identifier,
      where: i.schema in ^schemas and i.entry_id in ^ids,
      select: {{i.schema, i.entry_id}, i.title}
    )
    |> Repo.all()
    |> Map.new()
    |> Map.take(MapSet.to_list(readable))
  end

  @doc "A saved list, as the reviewer reads it."
  @spec current(struct(), String.t()) :: String.t() | nil
  def current(entry, name) do
    case {Map.get(lists(entry.__struct__), name), Map.get(entry, String.to_existing_atom(name))} do
      {{:join, key, _related, _}, rows} when is_list(rows) ->
        display(entry.__struct__, name, Enum.map(rows, &Map.get(&1, key)))

      {{:entries, _}, rows} when is_list(rows) ->
        rows |> Enum.map(&Map.get(&1, :identifier)) |> saved_titles()

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # In order, with "?" holding the place of what the viewer may not read.
  defp saved_titles(identifiers) do
    readable =
      identifiers
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&{&1.schema, &1.entry_id})
      |> Boundary.readable_entries()

    Enum.map_join(identifiers, ", ", fn
      %{schema: schema, entry_id: id, title: title} when not is_nil(title) ->
        if MapSet.member?(readable, {schema, id}), do: title, else: "?"

      _ ->
        "?"
    end)
  end

  defp title(record), do: Map.get(record, :title) || Map.get(record, :name) || "##{record.id}"
end

defmodule Brando.Content.BlockReferences do
  @moduledoc """
  Resolves block references back to the Blueprint entries that own them.

  The queries intentionally operate on the stable content tables and dynamic
  entry schemas. This keeps datasource invalidation independent of the much
  broader block rendering and mutation context. They run through
  `Brando.Repo`, in the current site and environment's schema.
  """

  import Ecto.Query

  @doc """
  Lists block ids using the exact datasource tuple or datasource schema.
  """
  @spec list_block_ids_using_datamodule(module() | {module(), atom(), atom()}) :: [integer()]
  def list_block_ids_using_datamodule(datasource)

  def list_block_ids_using_datamodule({datasource_module, datasource_type, datasource_query}) do
    list_module_ids(
      datasource_module: to_string(datasource_module),
      datasource_type: to_string(datasource_type),
      datasource_query: to_string(datasource_query)
    )
    |> list_block_ids_using_modules()
  end

  def list_block_ids_using_datamodule(datasource_module) do
    list_module_ids(datasource_module: to_string(datasource_module))
    |> list_block_ids_using_modules()
  end

  @doc """
  Lists block ids backed by any module id in `module_ids`.
  """
  @spec list_block_ids_using_modules([integer()]) :: [integer()]
  def list_block_ids_using_modules(module_ids) when is_list(module_ids) do
    query = from block in "content_blocks", where: block.module_id in ^module_ids, select: block.id
    repo().all(query)
  end

  @doc "Lists blocks holding one of `form_ids` in a block var or table-row var."
  @spec list_block_ids_using_forms([integer()]) :: [integer()]
  def list_block_ids_using_forms(form_ids) do
    query =
      from var in "content_vars",
        left_join: row in "content_table_rows",
        on: row.id == var.table_row_id,
        where: var.form_id in ^form_ids,
        where: not is_nil(var.block_id) or not is_nil(row.block_id),
        select: coalesce(var.block_id, row.block_id)

    query |> repo().all() |> Enum.uniq()
  end

  @doc """
  Lists blocks referencing a file through refs, block vars, or table-row vars.
  """
  @spec list_block_ids_using_file(integer()) :: [integer()]
  def list_block_ids_using_file(file_id) do
    refs =
      from ref in "content_refs",
        where: ref.file_id == ^file_id and not is_nil(ref.block_id),
        select: ref.block_id

    vars =
      from var in "content_vars",
        left_join: row in "content_table_rows",
        on: row.id == var.table_row_id,
        where: var.file_id == ^file_id,
        where: not is_nil(var.block_id) or not is_nil(row.block_id),
        select: coalesce(var.block_id, row.block_id)

    refs |> union(^vars) |> repo().all()
  end

  @doc """
  Resolves root block ids, grouped by join schema, to owning entry ids,
  grouped by entry schema: one with several block fields gets the entries of
  all of them.
  """
  @spec list_entry_ids_for_root_blocks_by_source(%{optional(module()) => [integer()]}) :: %{
          optional(module()) => [integer()]
        }
  def list_entry_ids_for_root_blocks_by_source(source_map) do
    Enum.reduce(source_map, %{}, fn
      {nil, _ids}, entries_by_schema ->
        entries_by_schema

      {join_source, ids}, entries_by_schema ->
        case join_schema(join_source) do
          {join_source, schema} ->
            entry_ids = list_entry_ids(join_source, schema, ids)
            Map.update(entries_by_schema, schema, entry_ids, &Enum.uniq(&1 ++ entry_ids))

          nil ->
            entries_by_schema
        end
    end)
  end

  @doc """
  Walks parent links and groups the root ids for `block_ids` by join schema.
  """
  @spec list_root_block_ids_by_source([integer()]) :: %{optional(module()) => [integer()]}
  def list_root_block_ids_by_source(block_ids) when is_list(block_ids) do
    base_case =
      from block in "content_blocks",
        select: %{id: block.id, parent_id: block.parent_id, source: block.source},
        where: block.id in ^block_ids

    recursive_case =
      from block in "content_blocks",
        select: %{id: block.id, parent_id: block.parent_id, source: block.source},
        join: parent in "parent_blocks",
        on: parent.parent_id == block.id

    query = union_all(base_case, ^recursive_case)

    "parent_blocks"
    |> recursive_ctes(true)
    |> with_cte("parent_blocks", as: ^query)
    |> where([block], is_nil(block.parent_id))
    |> select([block], %{id: block.id, source: block.source})
    |> distinct(true)
    |> repo().all()
    |> Enum.reduce(%{}, fn %{id: id, source: source}, roots_by_schema ->
      case join_schema(source) do
        {join_source, _entry_schema} -> Map.update(roots_by_schema, join_source, [id], &(&1 ++ [id]))
        nil -> roots_by_schema
      end
    end)
  end

  @doc """
  The join schema a root block's `source` names and the entry schema behind
  it, as `{join_source, entry_schema}`, or `nil` when no entry can own the
  block: no source (a loose block), or one naming a module that is gone,
  renamed, or not an entry's block join (a Blueprint removed from the app
  while a site still has its blocks).
  """
  @spec join_schema(String.t() | module() | nil) :: {module(), module()} | nil
  def join_schema(nil), do: nil

  def join_schema(source) do
    join_source = Module.concat([source])

    with true <- Code.ensure_loaded?(join_source) and function_exported?(join_source, :__changeset__, 0),
         {:assoc, %{queryable: entry_schema}} <- Map.get(join_source.__changeset__(), :entry) do
      {join_source, entry_schema}
    else
      _ -> nil
    end
  end

  @doc """
  Resolves each block to the entries that own it, keeping which block led
  where. Returns `%{block_id => [{schema, entry_id}]}`; blocks no entry owns
  are left out. Entries in the trash are left out too, unless
  `include_deleted: true`.
  """
  @spec list_entries_for_block_ids([integer()], keyword()) :: %{optional(integer()) => [{module(), integer()}]}
  def list_entries_for_block_ids(block_ids, opts \\ [])
  def list_entries_for_block_ids([], _opts), do: %{}

  def list_entries_for_block_ids(block_ids, opts) when is_list(block_ids) do
    block_ids |> list_roots_for_block_ids() |> list_entries_for_roots(opts)
  end

  @doc "Resolves the roots from `list_roots_for_block_ids/2`, or one source's subset of them, to owning entries."
  def list_entries_for_roots(roots, opts) do
    entries_by_root =
      roots
      |> Enum.group_by(fn {_block_id, _root_id, source} -> source end, fn {_block_id, root_id, _} -> root_id end)
      |> Enum.flat_map(fn {source, root_ids} ->
        case join_schema(source) do
          {join_source, entry_schema} -> list_entries_by_root(join_source, entry_schema, Enum.uniq(root_ids), opts)
          nil -> []
        end
      end)
      |> Enum.group_by(fn {root_id, _entry} -> root_id end, fn {_root_id, entry} -> entry end)

    roots
    |> Enum.flat_map(fn {block_id, root_id, _} -> Enum.map(Map.get(entries_by_root, root_id, []), &{block_id, &1}) end)
    |> Enum.group_by(fn {block_id, _} -> block_id end, fn {_, entry} -> entry end)
    |> Map.new(fn {block_id, entries} -> {block_id, Enum.uniq(entries)} end)
  end

  @doc "Walks each block to its root, returning `{block_id, root_id, source}` for each."
  def list_roots_for_block_ids(block_ids, repo_opts \\ [])
  def list_roots_for_block_ids([], _repo_opts), do: []

  def list_roots_for_block_ids(block_ids, repo_opts) do
    base_case =
      from block in "content_blocks",
        select: %{origin: block.id, id: block.id, parent_id: block.parent_id, source: block.source},
        where: block.id in ^block_ids

    recursive_case =
      from block in "content_blocks",
        join: chain in "block_chain",
        on: chain.parent_id == block.id,
        select: %{origin: chain.origin, id: block.id, parent_id: block.parent_id, source: block.source}

    "block_chain"
    |> recursive_ctes(true)
    |> with_cte("block_chain", as: ^union_all(base_case, ^recursive_case))
    |> where([chain], is_nil(chain.parent_id))
    |> select([chain], {chain.origin, chain.id, chain.source})
    |> distinct(true)
    |> repo().all(repo_opts)
  end

  defp list_entries_by_root(join_source, schema, root_ids, opts) do
    query =
      from join_entry in join_source,
        join: entry in ^schema,
        on: entry.id == join_entry.entry_id,
        where: join_entry.block_id in ^root_ids,
        select: {join_entry.block_id, join_entry.entry_id},
        distinct: true

    query = if opts[:include_deleted], do: query, else: maybe_reject_deleted(query, schema)

    query
    |> repo().all(Keyword.get(opts, :repo_opts, []))
    |> Enum.map(fn {root_id, entry_id} -> {root_id, {schema, entry_id}} end)
  end

  @doc """
  Resolves `block_ids` to owning entries and removes `entry` from the result.
  """
  @spec reject_blocks_belonging_to_entry([integer()], struct() | nil) :: %{
          optional(module()) => [integer()]
        }
  def reject_blocks_belonging_to_entry([], _entry), do: %{}

  def reject_blocks_belonging_to_entry(block_ids, entry) do
    entries_by_schema =
      block_ids
      |> list_root_block_ids_by_source()
      |> list_entry_ids_for_root_blocks_by_source()

    reject_entry(entries_by_schema, entry)
  end

  defp list_module_ids(filters) do
    Enum.reduce(filters, from(module in "content_modules"), fn {field_name, value}, query ->
      from module in query, where: field(module, ^field_name) == ^value
    end)
    |> where([module], module.datasource == true and is_nil(module.deleted_at))
    |> select([module], module.id)
    |> repo().all()
  end

  # Plan with the actual block IDs on each call. With a generic plan,
  # Postgres can scan the links and test the whole ID list again for every
  # page when a release follows several smaller lookups.
  defp list_entry_ids(join_source, schema, block_ids) do
    query =
      from join_entry in join_source,
        join: entry in ^schema,
        on: entry.id == join_entry.entry_id,
        where: join_entry.block_id in ^block_ids,
        select: join_entry.entry_id,
        distinct: true

    query = maybe_reject_deleted(query, schema)
    repo().all(query, prepare: :unnamed)
  end

  defp maybe_reject_deleted(query, schema) do
    if :deleted_at in schema.__schema__(:fields) do
      from [_join_entry, entry] in query, where: is_nil(entry.deleted_at)
    else
      query
    end
  end

  defp reject_entry(entries_by_schema, nil), do: entries_by_schema

  defp reject_entry(entries_by_schema, entry) do
    entry_schema = entry.__struct__

    case Enum.reject(Map.get(entries_by_schema, entry_schema, []), &(&1 == entry.id)) do
      [] -> Map.delete(entries_by_schema, entry_schema)
      filtered_ids -> Map.put(entries_by_schema, entry_schema, filtered_ids)
    end
  end

  # Brando.Repo, so every lookup runs in the current site's schema
  # (`Brando.Tenant`), where its blocks are, not in `public`.
  defp repo, do: Brando.Repo
end

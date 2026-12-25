defmodule Brando.Videos.Rerender do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Brando.Cache.Query
  alias Brando.Content.BlockReferences
  alias Brando.Content.Blocks
  alias Brando.Content.Identifier
  alias Brando.Content.RenderQueue
  alias Brando.Content.Usage
  alias Brando.Sites.GlobalSet
  alias Brando.Videos.Video

  @spec queue(integer()) :: [{:ok, Oban.Job.t()}]
  def queue(video_id) do
    {entries, owners} = dependencies([video_id])
    RenderQueue.enqueue_map(by_schema(entries), refresh: evict(owners))
  end

  # Image delivery also needs these entries, both to hold their renders and
  # to check their stored HTML later. Discovery itself changes no cache.
  def dependencies([]), do: {[], nil}

  def dependencies(ids) do
    owners = Usage.video_owners(ids)
    videos = Enum.map(ids, &{Video, &1})
    cached = by_schema(videos ++ owners.galleries ++ owners.entries)
    globals = if Map.has_key?(cached, GlobalSet), do: global_blocks(), else: []
    fields = by_schema(owners.fields)
    entries = owners.entries ++ showing(fields, globals)
    {Enum.filter(entries, fn {schema, _} -> renders?(schema) end), %{cached: cached, fields: Map.keys(fields)}}
  end

  # The page can render first, and an owner without blocks never renders.
  # Clear singles and lists locally. The job can outrun CacheSync on another
  # node, so it also carries the inputs to refresh before rendering there.
  def evict(nil), do: []

  def evict(%{cached: cached, fields: fields}) do
    Enum.each(cached, fn {schema, ids} ->
      Query.evict_schema(schema)
      Enum.each(ids, &Query.evict_entry(schema, &1))
    end)

    # Only field owners can enter the render via a cached datasource.
    sources = for schema <- fields, do: {:query_source, schema.__schema__(:source)}

    if Map.has_key?(cached, GlobalSet) do
      Brando.Cache.rebuild_after_commit(:globals)
      [{:site_cache, :globals} | sources]
    else
      sources
    end
  end

  defp by_schema(entries), do: entries |> Enum.uniq() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  defp renders?(schema) do
    Code.ensure_loaded?(schema) and function_exported?(schema, :__blocks_fields__, 0) and
      schema.__blocks_fields__() != []
  end

  # As for Sites.refresh_globals/0, but keep the renders in the caller's
  # batch (including an image run's hold and cleanup confirmation).
  defp global_blocks do
    terms = Brando.Villain.RenderInvalidation.patterns([:globals])
    # Either HEEx getter can be called without parentheses. Match the end of the name.
    module_terms = [{:global, ~S|Brando\.Sites\.(get_)?global\M|} | terms]
    modules = module_terms |> Blocks.list_modules_matching_regex() |> Blocks.list_block_ids_for_module_origins()
    Blocks.list_block_ids_matching_regex(terms) ++ modules
  end

  defp showing(owners, globals) do
    identifiers =
      Enum.flat_map(owners, fn {schema, ids} ->
        Brando.Repo.all(from i in Identifier, where: i.schema == ^schema and i.entry_id in ^ids, select: i.id)
      end)

    # A list datasource can show an entry without naming its identifier.
    lists =
      owners
      |> Map.keys()
      |> Enum.filter(&Brando.Datasource.Registry.datasource?/1)
      |> Blocks.list_block_ids_using_datasources()

    entries =
      (lists ++ globals)
      |> Enum.uniq()
      |> BlockReferences.list_entries_for_block_ids()
      |> Map.values()
      |> Enum.concat()

    entries ++ Usage.selecting_identifiers(identifiers)
  end
end

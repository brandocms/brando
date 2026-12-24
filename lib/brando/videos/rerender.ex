defmodule Brando.Videos.Rerender do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Brando.Cache.Query
  alias Brando.Content.BlockReferences
  alias Brando.Content.Identifier
  alias Brando.Content.RenderQueue
  alias Brando.Content.Usage
  alias Brando.Videos.Video
  alias Brando.Worker.EntryCascade

  @spec queue(integer()) :: [{:ok, Oban.Job.t()}]
  def queue(video_id) do
    owners = Usage.video_owners(video_id)
    evict([{Video, video_id} | owners.galleries] ++ owners.entries)

    (owners.entries ++ showing(owners.fields))
    |> by_schema()
    |> Map.filter(fn {schema, _} -> renders?(schema) end)
    |> RenderQueue.enqueue_map()
  end

  # The page can render first, and an owner without blocks never renders.
  # Clear singles and lists that preloaded the video before enqueueing jobs.
  defp evict(entries) do
    Enum.each(by_schema(entries), fn {schema, ids} ->
      Query.evict_schema(schema)
      Enum.each(ids, &Query.evict_entry(schema, &1))
    end)
  end

  defp by_schema(entries), do: entries |> Enum.uniq() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  defp renders?(schema) do
    Code.ensure_loaded?(schema) and function_exported?(schema, :__blocks_fields__, 0) and
      schema.__blocks_fields__() != []
  end

  defp showing(fields) do
    owners = by_schema(fields)

    identifiers =
      Enum.flat_map(owners, fn {schema, ids} ->
        Brando.Repo.all(from i in Identifier, where: i.schema == ^schema and i.entry_id in ^ids, select: i.id)
      end)

    # A list datasource can show an entry without naming its identifier.
    lists =
      owners
      |> Enum.flat_map(fn {schema, _} -> EntryCascade.showing_block_ids(schema, nil) end)
      |> Enum.uniq()
      |> BlockReferences.list_entries_for_block_ids()
      |> Map.values()
      |> Enum.concat()

    lists ++ Usage.selecting_identifiers(identifiers)
  end
end

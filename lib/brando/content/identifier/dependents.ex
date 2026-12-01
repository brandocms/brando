defmodule Brando.Content.Identifier.Dependents do
  @moduledoc """
  The stored identifiers that read another entry through an association,
  and their rebuild when that entry changes (`Brando.Worker.DependentIdentifiers`).

  An identifier's title and URL may read associations any number of levels
  down (`__identifier_preloads__/0` and `__absolute_url_preloads__/0`). With
  `album: [:artist]` on a track, a saved album and a saved artist both reach
  the tracks. The lookup is worked out when it is asked, from the Blueprints
  that persist an identifier (`Brando.Content.Identifier.Registry`), so no
  Blueprint depends on another while it compiles.
  """

  import Ecto.Query, only: [from: 1, from: 2, join: 4, where: 3, select: 3, dynamic: 1, dynamic: 2]

  alias Brando.Content
  alias Brando.Content.Identifier.Registry
  alias Brando.Repo

  require Logger

  @batch_size 200

  @doc """
  The Blueprints whose persisted identifier reads an entry of `schema`, each
  with the association paths from it that end at `schema`.
  """
  @spec readers(module()) :: [{module(), [[atom()]]}]
  def readers(schema) do
    for module <- Registry.list_persistent_identifier_modules(:include_brando),
        paths = for({path, ^schema} <- association_paths(module), do: path),
        paths != [],
        do: {module, paths}
  end

  @doc "Whether a persisted identifier reads an entry of `schema`. Sends no query."
  @spec read_through?(module()) :: boolean()
  def read_through?(schema), do: readers(schema) != []

  # Each association path the module's identifier and URL preload, with the
  # schema it ends at: `[album: [:artist]]` gives `{[:album], Album}` and
  # `{[:album, :artist], Artist}`. A `has_many :through` names no schema to
  # end at, and the preloads go no further through it either.
  defp association_paths(module) do
    preloads = Enum.uniq(module.__identifier_preloads__() ++ module.__absolute_url_preloads__())
    association_paths(module, preloads, [])
  end

  defp association_paths(schema, preloads, prefix) do
    Enum.flat_map(preloads, fn
      {field, nested} -> association_path(schema, field, nested, prefix)
      field -> association_path(schema, field, [], prefix)
    end)
  end

  defp association_path(schema, field, nested, prefix) do
    case schema.__schema__(:association, field) do
      %{related: related} ->
        path = prefix ++ [field]
        [{path, related} | association_paths(related, nested, path)]

      _ ->
        []
    end
  end

  @doc """
  Rebuilds the identifiers that read `schema` entry `entry_id`, in the
  current site and environment, with `Brando.Content.rebuild_identifier/2`.

  The dependents of each reading Blueprint are handled in batches ordered by
  id. A batch is selected, loaded and written in one transaction, under a
  lock on the saved entry, so two rebuilds for it do not interleave and the
  one that writes last has read the last committed state. With each changed
  identifier it queues what the dependent's own save queues for those who
  show it: the entry cascade, which renders the blocks that show it, its own
  among them, and its search document. Those jobs commit with the identifier.

  A dependent in the trash, or without an identifier, is left as it is. One
  whose identifier raises is logged and skipped. Returns how many
  identifiers changed.
  """
  @spec rebuild(module(), integer()) :: non_neg_integer()
  def rebuild(schema, entry_id) do
    schema
    |> readers()
    |> Enum.map(fn {module, paths} -> rebuild_batches(module, paths, schema, entry_id, 0, 0) end)
    |> Enum.sum()
  end

  defp rebuild_batches(module, paths, schema, entry_id, after_id, changed) do
    {:ok, {ids, batch_changed}} =
      Repo.transaction(fn ->
        lock(schema, entry_id)
        ids = Repo.all(dependent_ids(module, paths, entry_id, after_id))
        {ids, rebuild_entries(module, ids)}
      end)

    changed = changed + batch_changed

    if length(ids) == @batch_size,
      do: rebuild_batches(module, paths, schema, entry_id, Enum.max(ids), changed),
      else: changed
  end

  defp lock(schema, entry_id) do
    key = "brando:dependent-identifiers:#{Brando.Tenant.current_prefix()}:#{schema}:#{entry_id}"
    Ecto.Adapters.SQL.query!(Repo.repo(), "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])
  end

  # The ids of the entries of `module`, out of the trash, that reach entry
  # `entry_id` along any of `paths`: the next batch after `after_id`
  defp dependent_ids(module, paths, entry_id, after_id) do
    reaches =
      Enum.reduce(paths, dynamic(false), fn path, reaches ->
        dynamic([d], ^reaches or d.id in subquery(reaching(module, path, entry_id)))
      end)

    from(d in module,
      where: d.id > ^after_id,
      where: ^reaches,
      order_by: d.id,
      limit: @batch_size,
      select: d.id
    )
    |> out_of_trash(module)
  end

  defp reaching(module, path, entry_id) do
    path
    |> Enum.reduce(from(d in module), fn field, query ->
      join(query, :inner, [..., previous], next in assoc(previous, ^field))
    end)
    |> where([..., target], target.id == ^entry_id)
    |> select([d], d.id)
  end

  defp out_of_trash(query, module) do
    if :deleted_at in module.__schema__(:fields),
      do: where(query, [d], is_nil(d.deleted_at)),
      else: query
  end

  # Loaded fresh, with what their identifiers read
  defp rebuild_entries(_module, []), do: 0

  defp rebuild_entries(module, ids) do
    entries =
      from(d in module, where: d.id in ^ids, order_by: d.id)
      |> out_of_trash(module)
      |> Repo.all()

    module
    |> Content.preload_identifier(entries)
    |> Enum.count(&rebuild_entry(module, &1))
  end

  defp rebuild_entry(module, entry) do
    case attempt(module, entry) do
      {:ok, %Content.Identifier{} = identifier} ->
        # No save of its own rendered its blocks, which may show it too
        Content.Blocks.enqueue_entry_cascade(module, entry, identifier.id, dependents: false, render_entry: true)
        Brando.Search.entry_changed(module, entry.id)
        true

      _unchanged_or_failed ->
        false
    end
  end

  # In a savepoint: a write the database refuses would otherwise abort the
  # batch's transaction, and every dependent after it with it
  defp attempt(module, entry) do
    Repo.repo().query!("SAVEPOINT brando_dependent_identifier", [])

    try do
      Content.rebuild_identifier(module, entry)
    rescue
      exception ->
        Repo.repo().query!("ROLLBACK TO SAVEPOINT brando_dependent_identifier", [])
        Repo.repo().query!("RELEASE SAVEPOINT brando_dependent_identifier", [])
        Logger.error("[DependentIdentifiers] Skipping #{inspect(module)} ##{entry.id}: #{Exception.message(exception)}")

        {:error, exception}
    else
      result ->
        Repo.repo().query!("RELEASE SAVEPOINT brando_dependent_identifier", [])
        result
    end
  end
end

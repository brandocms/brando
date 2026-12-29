defmodule Brando.Trait.Status do
  @moduledoc """
  Adds a required status field and coordinates status changes with identifiers,
  content cascades, and query cache eviction.
  """
  use Brando.Trait

  alias Brando.Authorization.Boundary
  alias Brando.Trait.Status.Compiler

  import Ecto.Query

  @impl true
  def generate_code(module, config), do: Compiler.generate_code(module, config)

  @doc "Updates an entry's status and synchronizes its identifier, content cascade, and query cache."
  def update_status(schema, id, status, actor \\ nil) do
    actor = actor || Boundary.current_scope()

    if Brando.Authorization.enabled?() do
      schema = Brando.Authorization.Catalog.schema(schema)

      if schema do
        context = schema.__modules__().context
        apply(context, :"update_#{schema.__naming__().singular}", [id, %{status: status}, actor])
      else
        {:error, :forbidden}
      end
    else
      legacy_update_status(schema, id, status, actor)
    end
  end

  # In one transaction, holding the entry from before it is read, as the
  # context's update does: a save at the same moment waits, or is waited for,
  # and the identifier takes the entry as that one left it.
  defp legacy_update_status(schema, id, status, actor) do
    Boundary.run(actor, :update, schema, fn user ->
      Brando.Repo.transaction(fn -> schema |> set_status(id, status, actor, user) |> commit_or_rollback() end)
    end)
  end

  defp commit_or_rollback({:ok, updated}), do: updated
  defp commit_or_rollback({:error, reason}), do: Brando.Repo.rollback(reason)

  defp set_status(schema, id, status, actor, user) do
    with %{} = entry <- Brando.Repo.one(from q in schema, where: q.id == ^id, lock: "FOR NO KEY UPDATE"),
         changeset = Ecto.Changeset.cast(entry, %{status: status}, [:status]),
         :ok <- Boundary.change(user, :update, changeset),
         {:ok, updated_entry} <- Brando.Repo.update(changeset) do
      Brando.Activity.saved(changeset, updated_entry, actor)
      update_status_side_effects(schema, id, updated_entry, Map.has_key?(changeset.changes, :status))
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp update_status_side_effects(schema, id, updated_entry, changed?) do
    {:ok, identifier_result} = Brando.Content.update_identifier(schema, updated_entry)

    identifier_id =
      case identifier_result do
        %Brando.Content.Identifier{id: id} -> id
        _ -> nil
      end

    # Nothing rendered the entry's own blocks, which may load the entry itself
    Brando.Content.Blocks.enqueue_entry_cascade(schema, updated_entry, identifier_id, render_entry: changed?)
    # The context's update callbacks, which refresh a site cache, do not run here
    Brando.Cache.entry_changed(updated_entry)
    Brando.Cache.Query.evict({:ok, %{__struct__: schema, id: id}})
  end
end

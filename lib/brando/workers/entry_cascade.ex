defmodule Brando.Worker.EntryCascade do
  @moduledoc """
  Background worker that performs merged datasource + identifier cascade
  discovery and enqueues EntryRenderer jobs, and queues the rebuild of the
  identifiers that read the entry (`Brando.Worker.DependentIdentifiers`).

  Moves the expensive cascade queries (~13 DB queries + recursive CTE + Oban inserts)
  out of the synchronous save path.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    # Not running: one that has started may have listed the entries before
    # the write that queues another (`Brando.Content.Blocks.enqueue_entry_cascade/3`)
    unique: [keys: [:tenant_prefix, :schema, :entry_id], period: 5, states: [:available, :scheduled]]

  require Logger

  alias Brando.Content.BlockReferences
  alias Brando.Content.Blocks
  alias Brando.Content.RenderQueue
  alias Brando.Content.RenderRun
  alias Brando.Datasource.Registry
  alias Brando.Tenant.Job, as: TenantJob
  alias Brando.Worker.DependentIdentifiers

  @impl Oban.Worker
  # The renders it queues belong to the runs this one does (`Brando.Content.RenderRun`)
  def perform(%Oban.Job{} = job), do: TenantJob.run(job, fn -> RenderRun.within(job, fn -> perform_tenant(job) end) end)

  defp perform_tenant(%Oban.Job{args: args}) do
    schema = Module.concat([args["schema"]])
    entry_id = args["entry_id"]
    identifier_id = args["identifier_id"]

    entry = if entry_id, do: Brando.Repo.get(schema, entry_id)

    Logger.info("==> [OBAN] Running cascade for #{inspect(schema)} ##{entry_id}")

    # The entry's own save rendered it, unless it says it did not
    # (`Brando.Content.Blocks.enqueue_entry_cascade/4`)
    rendered = if args["render_entry"], do: nil, else: entry

    # Merge, deduplicate, then run through shared pipeline once.
    # reject_blocks_belonging_to_entry internally calls
    # list_root_block_ids_by_source and list_entry_ids_for_root_blocks_by_source,
    # returning a %{schema => [entry_ids]} map ready for enqueue_entry_map_for_render.
    schema
    |> showing_block_ids(identifier_id)
    |> BlockReferences.reject_blocks_belonging_to_entry(rendered)
    |> RenderQueue.enqueue_map()

    # The identifiers that read the entry, unless this cascade is for one
    # such rebuild (`Brando.Content.Blocks.enqueue_entry_cascade/4`)
    if entry && args["dependents"] != false, do: DependentIdentifiers.enqueue(schema, entry_id)

    :ok
  end

  @doc """
  The blocks that show an entry of `schema` from elsewhere: those listing
  its schema through a datasource, and those that reach the entry through
  its identifier (`identifier_id`, or nil for none) in a variable, a ref's
  rich text or a rich-text variable.
  """
  @spec showing_block_ids(module(), integer() | nil) :: [integer()]
  def showing_block_ids(schema, identifier_id) do
    datasource_block_ids =
      if Registry.datasource?(schema) do
        BlockReferences.list_block_ids_using_datamodule(schema)
      else
        []
      end

    identifier_block_ids =
      if identifier_id do
        var_ids = Blocks.list_block_ids_using_identifier(identifier_id)
        ref_ids = Blocks.list_block_ids_with_identifier_in_refs(identifier_id)
        html_var_ids = Blocks.list_block_ids_with_identifier_in_html_vars(identifier_id)
        var_ids ++ ref_ids ++ html_var_ids
      else
        []
      end

    Enum.uniq(datasource_block_ids ++ identifier_block_ids)
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(30)
end

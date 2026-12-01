defmodule Brando.Worker.DependentIdentifiers do
  @moduledoc """
  Rebuilds the identifiers that read a saved entry through an association
  (`Brando.Content.Identifier.Dependents.rebuild/2`), so their titles and
  URLs follow it.

  Queued by the entry cascade (`Brando.Worker.EntryCascade`), which runs
  once the save has committed, when a persisted identifier reads the entry's
  schema. One job per entry waits at a time, however many saves queue it.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    # Not running: one that has started may have read the entries before the
    # write that queues another. One waiting to retry scans from the start.
    unique: [
      keys: [:tenant_prefix, :schema, :entry_id],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  alias Brando.Content.Identifier.Dependents
  alias Brando.Tenant.Job, as: TenantJob

  @doc """
  Queues the rebuild for `schema` entry `entry_id` in the current site and
  environment, unless no persisted identifier reads `schema`.
  """
  @spec enqueue(module(), integer()) :: {:ok, Oban.Job.t()} | {:error, term()} | :none
  def enqueue(schema, entry_id) do
    if Dependents.read_through?(schema) do
      %{schema: to_string(schema), entry_id: entry_id}
      |> TenantJob.attach()
      |> new()
      |> Oban.insert()
    else
      :none
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"schema" => schema, "entry_id" => entry_id}} = job) do
    TenantJob.run(job, fn ->
      Dependents.rebuild(Module.concat([schema]), entry_id)
      :ok
    end)
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)
end

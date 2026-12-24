defmodule Brando.Worker.EntryRenderer do
  @moduledoc false
  # Renders of an entry queued while one waits (not started, however long
  # ago it was queued) coalesce into it (`Brando.Content.RenderQueue`). One
  # running, or waiting to retry, gets another after it: it may have read
  # the entry before the write. Bulk renders run at a lower priority than a
  # save's own, and may be held (`RenderQueue.enqueue_map/2`).
  #
  # A render whose block template fails stores nothing
  # (`Brando.Content.Blocks.render_entry/2` logs which blocks) and cancels the
  # job with the failures as its error, for `await_refresh/2`: rendering the
  # same template again fails the same way. The failed-job routes are told,
  # as of a job Oban gave up.
  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [keys: [:tenant_prefix, :schema, :entry_id], period: :infinity, states: [:available, :scheduled]]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Brando.Content.RenderRun
  alias Brando.Tenant.Job, as: TenantJob
  alias Brando.Villain.RenderFailure

  @timeout :timer.seconds(30)

  @impl Oban.Worker
  # The renders it queues belong to the runs this one does (`Brando.Content.RenderRun`)
  def perform(%Oban.Job{} = job), do: TenantJob.run(job, fn -> RenderRun.within(job, fn -> perform_tenant(job) end) end)

  defp perform_tenant(%Oban.Job{args: %{"entry_id" => entry_id, "schema" => schema} = args} = job) do
    case rendering_before(job) do
      nil ->
        # Queued after writes this node may not have heard of yet
        Brando.Cache.ensure_fresh(args)
        schema = Module.concat([schema])
        Logger.info("==> [CRON] Rendering entry #{entry_id} for schema #{schema}")

        case Brando.Content.Blocks.render_entry(schema, entry_id, cascade_from: args) do
          {:error, {:render_failed, failures}} -> cancel(job, failures)
          result -> result
        end

      earlier ->
        # This one stores last: with what the other one's queuing nodes had
        # heard of too
        take_tokens(job, earlier)
        {:snooze, 1}
    end
  end

  # A render of the entry that started before this one, on any node, may
  # have read the entry before the write that queued this one, and store
  # after this one. This one renders once it has stored. Each render stamps
  # its start in its job's meta with the database's clock, before it looks:
  # not the job's id, since a job queued in a transaction has the lower id
  # but may start later, and not Oban's `attempted_at`, read from the
  # fetching node's clock before the fetch has a connection. A render that
  # stamps after this one has looked reads after it, so after the write.
  # A stamp counts for the attempt that made it only. Waits no longer than
  # the other one's timeout, which a node that went down leaves executing
  # until `Oban.Lifeline` rescues it.
  defp rendering_before(%Oban.Job{id: id} = job) when is_integer(id) do
    if started = stamp_start(id), do: Brando.Repo.one(started_before(job, started))
  end

  defp rendering_before(_job), do: nil

  defp started_before(%Oban.Job{id: id, worker: worker, args: args}, started) do
    since = started - (@timeout + :timer.seconds(5)) * 1000
    entry = Map.take(args, ["tenant_prefix", "schema", "entry_id"])

    from j in Oban.Job,
      where: j.worker == ^worker and j.state == "executing" and j.id != ^id,
      where: fragment("? @> ?", j.args, type(^entry, :map)),
      where: fragment("?->>'render_attempted_at' IS NOT DISTINCT FROM ?::text", j.meta, j.attempted_at),
      where: fragment("(?->>'render_started')::bigint", j.meta) > ^since,
      where:
        fragment("(?->>'render_started')::bigint", j.meta) < ^started or
          (fragment("(?->>'render_started')::bigint", j.meta) == ^started and j.id < ^id),
      select: j.args,
      limit: 1
  end

  # Microseconds, by the database's clock. Nil when the job has no row: run
  # by `Oban.Testing.perform_job/3`, say.
  defp stamp_start(id) do
    query =
      from j in Oban.Job,
        where: j.id == ^id,
        update: [
          set: [
            meta:
              fragment(
                """
                ? || jsonb_build_object(
                  'render_started', (extract(epoch from clock_timestamp()) * 1000000)::bigint,
                  'render_attempted_at', ?::text
                )
                """,
                j.meta,
                j.attempted_at
              )
          ]
        ],
        select: fragment("(?->>'render_started')::bigint", j.meta)

    case Brando.Repo.update_all(query, []) do
      {1, [started]} -> started
      {0, _} -> nil
    end
  end

  defp cancel(job, failures) do
    reason = "block templates failed: " <> RenderFailure.describe_all(failures)
    Brando.Notifications.JobFailures.notify(job, reason)
    {:cancel, reason}
  end

  defp take_tokens(%Oban.Job{id: id, args: args}, earlier) do
    merged = Brando.Cache.Freshness.merge(args, earlier)
    if merged != args, do: Brando.Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [args: merged])
  end

  @impl Oban.Worker
  def timeout(_job), do: @timeout
end

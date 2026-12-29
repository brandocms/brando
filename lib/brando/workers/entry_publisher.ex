defmodule Brando.Worker.EntryPublisher do
  @moduledoc """
  Runs the jobs `Brando.Publisher` schedules: publishing an entry at its
  `publish_at`, deactivating it at its `unpublish_at`, and restoring and
  publishing a scheduled revision. Status changes go through the entry's
  context, like a change made by hand, so they record Activity and send their
  content events (webhooks, IndexNow, the search index) with the actor
  `"scheduler"`.

  A publication or expiry runs as the user who scheduled it. With group
  authorization, when that user may no longer make the change (a grant or a
  record policy), or their account is deactivated or deleted, a
  publication's job is cancelled rather than retried, and its date cleared
  (the pending entry goes back to draft) so that `Brando.Publisher.sweep/1`
  does not carry it out instead. An expiry still deactivates the entry on
  time, as the system. Activity records why. While the site is suspended
  the job waits, spending no attempts, until its date is older than the
  sweep's window; then, or for an archived site, it ends and leaves the
  entry as it is. A refusal for any other reason is retried, and taken back
  on the last attempt. Without group authorization nothing is refused: a
  schedule runs as its user, deactivated or not, and as the system when the
  user no longer exists.

  A scheduled revision that no longer validates (a fragment key that no
  longer fits its format), that would bring back a block of a module in the
  trash, or whose entry is in the trash is not retried: the
  job is cancelled and the schedule dropped, and Activity says why. A unique
  value that the database refuses is retried on the next two attempts, as
  another save may have taken it at the same moment; on the third it is
  dropped the same way, as the value is taken for good.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 10

  require Logger
  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Engine
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Tenant.Job, as: TenantJob

  # Why a user's authorization refuses them for want of a grant
  @grant_denials [:missing_grant, :backend_access_required]

  # A site that is not active: while it is suspended, the job waits without
  # spending its attempts, as long as the sweep would still take its date
  @suspended_snooze_seconds 600

  # schedule publishing/depublishing an entry
  @impl Oban.Worker
  def perform(%Oban.Job{} = job),
    do: TenantJob.run(job, fn -> Brando.Activity.with_source(:scheduler, fn -> perform_tenant(job) end) end)

  defp perform_tenant(
         %Oban.Job{
           args: %{
             "schema" => schema,
             "id" => id,
             "revision" => revision,
             "user_id" => user_id
           }
         } = job
       ) do
    if current_revision_job?(job),
      do: publish_revision(job, schema, id, revision, user_id),
      else: :ok
  end

  # Publish an entry at its publish_at, or deactivate it at its unpublish_at,
  # through the context's update like a status change made by hand. A job
  # whose date has since moved (the entry was rescheduled after it was
  # queued) or that no longer applies does nothing. Asked here, and again
  # under the entry's lock as it is saved (`save_if_due/6`).
  defp perform_tenant(
         %Oban.Job{
           args: %{
             "schema" => schema,
             "id" => id,
             "status" => status,
             "user_id" => user_id
           }
         } = job
       ) do
    schema_module = Module.concat(List.wrap(schema))
    now = DateTime.utc_now()

    case Repo.get(schema_module, id) do
      nil ->
        :ok

      %{deleted_at: %DateTime{}} ->
        :ok

      entry ->
        if due?(entry, status, now),
          do: update_status(job, schema_module, entry, status, user_id, now),
          else: :ok
    end
  end

  # A scheduled revision's time is its job's: moving it (in the revisions
  # drawer or the calendar) cancels the job and queues another. A job that
  # is no longer the revision's one waiting job, or whose time has not come,
  # is stale and does nothing, so it cannot publish early. Asked before the
  # restore and again under the entry's lock, which moving or cancelling a
  # schedule takes too. A job built
  # without a row (a test, a manual run) has nothing to compare with.
  defp current_revision_job?(%Oban.Job{id: nil}), do: true

  defp current_revision_job?(%Oban.Job{id: job_id, args: args, scheduled_at: scheduled_at}) do
    import Ecto.Query, only: [from: 2]

    # Whoever scheduled it: a move by another user replaces it too
    match = Map.drop(args, ["user_id"])

    waiting =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == ^inspect(__MODULE__) and j.state in ["available", "scheduled", "executing", "retryable"] and
              fragment("? @> ?", j.args, ^match),
          select: j.id
      )

    waiting == [job_id] and not after?(scheduled_at, DateTime.utc_now())
  end

  defp publish_revision(job, schema, id, revision, user_id) do
    user = publisher_user(user_id)
    now = DateTime.utc_now()

    single =
      schema
      |> String.split(".")
      |> List.last()
      |> String.downcase()

    schema = Module.concat(List.wrap(schema))

    current? = fn -> current_revision_job?(job) end

    case Revisions.set_entry_to_revision(schema, id, revision, user, publish?: true, still_current?: current?) do
      {:ok, new_entry} ->
        Logger.info("""

        ==> [B/Pub] Published revision ##{revision} of #{single} ##{id}
        ==> [B/Pub] @ #{now.day}/#{now.month}/#{now.year} #{now.hour}:#{now.minute}:#{now.second} UTC
        """)

        BrandoAdmin.LiveView.Listing.update_list_entries(schema)
        {:ok, new_entry}

      # Moved or cancelled since the job looked: the schedule there is now,
      # if any, has a job of its own.
      {:error, :replaced} ->
        :ok

      # An entry in the trash is not published. The schedule is dropped,
      # with a note in Activity, so a restore brings back the entry as it
      # was; an editor can schedule the revision again.
      {:error, :in_trash} ->
        Revisions.drop_schedule_in_trash(schema, id, revision, user, current?)
        {:cancel, :in_trash}

      # The revision would bring back a block of a module in the trash:
      # trying again gives the same answer. The schedule is dropped, with a
      # note in Activity naming the module and the block.
      {:error, {:module_in_trash, refusal}} ->
        Revisions.drop_schedule_with_trashed_module(schema, id, revision, user, refusal, current?)
        {:cancel, :module_in_trash}

      # The revision no longer validates, such as a fragment key that no
      # longer fits its format: trying again gives the same answer. The
      # schedule is dropped, with a note in Activity naming the fields, at
      # any depth. A unique index refusing it may be another save taking
      # the value at the same moment, so that is tried again, a few times.
      {:error, %Ecto.Changeset{} = changeset} ->
        if retry_refused_revision?(job, changeset),
          do: {:error, changeset},
          else: drop_invalid_schedule(job, schema, id, revision, user, changeset)

      {:error, reason} ->
        release_failed_revision_schedule(job, schema, id, revision)
        {:error, reason}
    end
  end

  defp drop_invalid_schedule(job, schema, id, revision, user, changeset) do
    fields = changeset |> Brando.Blueprint.ErrorTranslator.error_fields() |> Enum.map(&to_string/1)
    Revisions.drop_invalid_schedule(schema, id, revision, user, fields, fn -> current_revision_job?(job) end)
    {:cancel, :invalid}
  end

  # The attempts on which a unique conflict is tried again. A value whose
  # field avoids collisions (`prevent_collision`) is renamed on the next
  # attempt, which sees the other save's committed value, so one retry
  # settles a race and a second covers another save racing that one. A plain
  # `unique: true` value another entry now holds fails the same way on every
  # attempt: from the third on it is dropped like any other refusal, rather
  # than retried for hours and unscheduled without a note.
  @unique_conflict_attempts 2

  @doc """
  Whether the scheduled restore `job` made, refused with `changeset`, is tried
  again: only a unique conflict (`unique_conflict?/1`), on the job's attempts
  1 and 2 (whatever failed them) and not on its last. A job built without attempts (a test, a manual
  run) is on its first. Any other refusal drops the schedule at once.
  """
  def retry_refused_revision?(%Oban.Job{attempt: attempt, max_attempts: max}, %Ecto.Changeset{} = changeset) do
    attempt = if is_integer(attempt) and attempt > 0, do: attempt, else: 1
    last? = is_integer(max) and attempt >= max

    unique_conflict?(changeset) and attempt <= @unique_conflict_attempts and not last?
  end

  @doc """
  Whether only a unique index refused the restore (`constraint: :unique`), in
  the entry or a nested record: two restores taking the same value at the
  same moment both pass the check before the write, and the later one may go
  through when it is tried again. With any other error besides, a retry
  can't help.
  """
  def unique_conflict?(%Ecto.Changeset{} = changeset) do
    flags =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {_message, opts} -> Keyword.get(opts, :constraint) == :unique end)
      |> flags()

    flags != [] and Enum.all?(flags)
  end

  defp flags(flag) when is_boolean(flag), do: [flag]
  defp flags(list) when is_list(list), do: Enum.flat_map(list, &flags/1)
  defp flags(%{} = map), do: map |> Map.values() |> flags()
  defp flags(_other), do: []

  # A publish waits for its publish_at, publishes only a pending entry (one
  # set back to draft stays a draft) and is dropped once the entry has
  # expired; an expiry waits for its unpublish_at and only ends an entry that
  # is published or about to be.
  defp due?(entry, "published", now),
    do:
      Map.get(entry, :status) == :pending and not after?(Map.get(entry, :publish_at), now) and
        not passed?(Map.get(entry, :unpublish_at), now)

  defp due?(entry, _status, now),
    do: passed?(Map.get(entry, :unpublish_at), now) and Map.get(entry, :status) in [:published, :pending]

  # Oban may run a job a moment before its time
  @slack_seconds 60

  defp after?(%DateTime{} = at, now), do: DateTime.diff(at, now) > @slack_seconds
  defp after?(_at, _now), do: false

  defp passed?(%DateTime{} = at, now), do: not after?(at, now)
  defp passed?(_at, _now), do: false

  defp update_status(job, schema_module, entry, status, user_id, now) do
    case scheduler(user_id) do
      {:ok, user} -> save_status(job, schema_module, entry, status, user, user_id, now)
      {:error, reason} -> refuse(schema_module, entry, status, user_id, reason)
    end
  end

  defp save_status(job, schema_module, entry, status, user, user_id, now) do
    singular = schema_module.__naming__().singular

    case save_if_due(schema_module, entry.id, status, now, status_params(status, user, user_id, now), user) do
      {:ok, :not_due} ->
        :ok

      {:ok, _} ->
        Logger.info("""

        ==> [B/Pub] #{(status == "published" && "Published") || "Depublished"} #{singular} ##{entry.id}
        ==> [B/Pub] @ #{now.day}/#{now.month}/#{now.year} #{now.hour}:#{now.minute}:#{now.second} UTC
        """)

        BrandoAdmin.LiveView.Listing.update_list_entries(schema_module)
        :ok

      {:error, reason} = error when reason == :forbidden or (is_tuple(reason) and elem(reason, 1) == :not_found) ->
        refused(job, error, schema_module, entry, status, user, user_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The entry may have been moved to another date, or set back to a draft,
  # since the job read it. A save of it still being written is waited for.
  defp save_if_due(schema_module, id, status, now, params, user) do
    import Ecto.Query, only: [from: 2]

    update = :"update_#{schema_module.__naming__().singular}"

    Repo.transaction(fn ->
      entry = Repo.one(from e in schema_module, where: e.id == ^id, lock: "FOR UPDATE")

      if entry && is_nil(Map.get(entry, :deleted_at)) && due?(entry, status, now),
        do: schema_module.__modules__().context |> apply(update, [id, params, user]) |> commit_or_rollback(),
        else: :not_due
    end)
  end

  defp commit_or_rollback({:ok, entry}), do: entry
  defp commit_or_rollback({:error, reason}), do: Repo.rollback(reason)

  defp status_params("published", user, user_id, now) do
    # A user who is gone can't be the creator; the entry keeps its own
    if user == :system and not is_nil(user_id),
      do: %{status: "published", publish_at: now},
      else: %{creator_id: user_id, status: "published", publish_at: now}
  end

  defp status_params(status, _user, _user_id, _now), do: %{status: status}

  # A save its user is refused (a record policy may hide the entry from them
  # instead, so it is not found), with group authorization. Refused for want
  # of a grant or by a record policy, it is taken back at once. For a
  # suspended site it waits, spending no attempts. For any other reason it is
  # tried again, and taken back on its last attempt: a job that ran out of
  # attempts must not leave the date for the sweep to carry out as the system.
  defp refused(job, error, schema_module, entry, status, user, user_id) do
    case refusal(user, schema_module, entry, status) do
      :retry ->
        error

      {:inactive_site, scope} ->
        wait_for_site(scope, schema_module, entry, status)

      {:refused, reason} ->
        refuse(schema_module, entry, status, user_id, reason)

      {:unexplained, reason} ->
        if last_attempt?(job), do: refuse(schema_module, entry, status, user_id, reason), else: error
    end
  end

  defp refusal(:system, _schema_module, _entry, _status), do: :retry

  defp refusal(user, schema_module, entry, status) do
    if Engine.enabled?(), do: classify(user, schema_module, entry, status), else: :retry
  end

  # The save reads the entry first; a publication sets publish_at, which
  # takes the right to schedule as well. An account deactivated or deleted
  # since the job looked it up is gone like one it found so.
  defp classify(user, schema_module, entry, status) do
    snapshot = user |> Boundary.actor_scope() |> Engine.snapshot()
    actions = if status == "published", do: [:read, :update, :publish, :schedule], else: [:read, :update, :publish]

    cond do
      snapshot.reason == :inactive_site -> {:inactive_site, snapshot.scope}
      snapshot.reason == :inactive_account -> {:refused, :scheduler_inactive}
      not is_nil(snapshot.reason) -> {:unexplained, snapshot.reason}
      denial = Enum.find_value(actions, &denial(snapshot, &1, schema_module, entry)) -> {:refused, denial}
      true -> {:unexplained, :forbidden}
    end
  end

  defp denial(snapshot, action, schema_module, entry) do
    reason = Engine.explain(snapshot, action, schema_module).reason || Engine.explain(snapshot, action, entry).reason

    cond do
      reason in @grant_denials -> :forbidden
      reason == :policy_denied -> :policy_denied
      true -> nil
    end
  end

  # A suspended site may come back: the job waits. An archived one will not,
  # and a date older than the sweep's window (`Brando.Publisher.sweep/1`) is
  # past carrying out: the job ends and leaves the entry as it is, since no
  # one refused it.
  defp wait_for_site(scope, schema_module, entry, status) do
    date = if status == "published", do: entry.publish_at, else: entry.unpublish_at

    reason =
      cond do
        site_status(scope) != :suspended -> :site_inactive
        DateTime.diff(DateTime.utc_now(), date, :day) >= Brando.Publisher.sweep_days() -> :schedule_outdated
        true -> nil
      end

    if reason do
      Logger.warning(
        "[B/Pub] Gave up the #{status} job for #{schema_module.__naming__().singular} ##{entry.id}, " <>
          "its site is not active (#{reason}); the entry is left as it is"
      )

      {:cancel, reason}
    else
      {:snooze, @suspended_snooze_seconds}
    end
  end

  defp site_status(%{site_id: site_id}) when is_integer(site_id) do
    case Repo.get(Brando.Sites.Site, site_id) do
      %{status: status} -> status
      nil -> nil
    end
  end

  defp site_status(_scope), do: nil

  defp last_attempt?(%Oban.Job{attempt: attempt, max_attempts: max}) when is_integer(attempt) and is_integer(max),
    do: attempt >= max

  defp last_attempt?(_job), do: false

  # Who a job runs as: the user who scheduled it, or the system for a
  # schedule made without a user. With group authorization the user's
  # account must be active, and a user who is gone is never replaced by the
  # system. Without it, nothing is refused: the job runs as the user it
  # finds, deactivated or not, and as the system when the user is gone.
  defp scheduler(nil), do: {:ok, :system}

  defp scheduler(user_id) do
    case {Engine.enabled?(), Brando.Users.get_user(user_id)} do
      {false, {:ok, user}} -> {:ok, user}
      {false, _} -> {:ok, :system}
      {true, {:ok, %{active: true, deleted_at: nil} = user}} -> {:ok, user}
      {true, {:ok, _user}} -> {:error, :scheduler_inactive}
      {true, _} -> {:error, :scheduler_missing}
    end
  end

  # The user who scheduled an expiry may no longer make it, or is gone: it
  # is carried out all the same, as the system, so that a refusal never
  # leaves an entry live for longer than planned. Activity says why.
  defp refuse(schema_module, entry, "disabled" = status, user_id, reason) do
    details = %{"schedule_refused" => %{"action" => "unpublish", "reason" => to_string(reason)}}
    context = schema_module.__modules__().context
    singular = schema_module.__naming__().singular

    Logger.warning(
      "[B/Pub] User ##{user_id} may no longer deactivate #{singular} ##{entry.id} (#{reason}): " <>
        "deactivating it as the system"
    )

    expire = fn -> apply(context, :"update_#{singular}", [entry.id, %{status: status}, :system]) end

    result =
      Repo.transaction(fn ->
        if still_due?(schema_module, entry, status), do: with_details(details, expire), else: :changed
      end)

    case result do
      {:ok, {:error, reason}} ->
        {:error, reason}

      {:ok, _} ->
        # The save evicted the entry's cached queries before the commit
        Brando.Cache.Query.evict(entry)
        BrandoAdmin.LiveView.Listing.update_list_entries(schema_module)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The user who scheduled a publication may no longer make it, or is gone,
  # so no one will: trying again would not help, and the sweep would carry
  # out the date as the system. The job is cancelled and the date cleared,
  # the entry going back to draft, as deleting the job does, and Activity
  # says why. Saved as the system, which only takes back the plan.
  defp refuse(schema_module, entry, status, user_id, reason) do
    params = %{status: :draft, publish_at: nil}
    details = %{"schedule_refused" => %{"action" => "publish", "reason" => to_string(reason)}}
    singular = schema_module.__naming__().singular

    Logger.warning(
      "[B/Pub] Did not publish #{singular} ##{entry.id} as scheduled by user ##{user_id} (#{reason}): " <>
        "cancelling the job and clearing the date"
    )

    result =
      Repo.transaction(fn ->
        if still_due?(schema_module, entry, status), do: clear_date(schema_module, entry, params, details)
      end)

    case result do
      {:ok, _} ->
        # The save evicted the entry's cached queries before the commit
        Brando.Cache.Query.evict(entry)
        BrandoAdmin.LiveView.Listing.update_list_entries(schema_module)
        {:cancel, reason}

      {:error, error} ->
        {:error, error}
    end
  end

  # The entry is still due, with the date the job read, out of the trash: an
  # editor may have moved the date, or published or unpublished it by hand,
  # since. Locked until it is saved.
  defp still_due?(schema_module, entry, status) do
    import Ecto.Query, only: [from: 2]

    {field, statuses} =
      if status == "published", do: {:publish_at, [:pending]}, else: {:unpublish_at, [:published, :pending]}

    query = from e in schema_module, where: e.id == ^entry.id, lock: "FOR UPDATE"

    case Repo.one(query) do
      nil ->
        false

      current ->
        current.status in statuses and Map.get(current, field) == Map.get(entry, field) and
          is_nil(Map.get(current, :deleted_at))
    end
  end

  defp with_details(details, fun), do: Brando.Activity.with_source(:scheduler, details, fun)

  defp clear_date(schema_module, entry, params, details) do
    context = schema_module.__modules__().context
    update = :"update_#{schema_module.__naming__().singular}"

    case with_details(details, fn -> apply(context, update, [entry.id, params, :system]) end) do
      {:ok, _} -> :ok
      {:error, error} -> clear_refused(schema_module, entry, params, details, error)
    end
  end

  # An entry its context will not save (it no longer validates) still loses
  # the date, so the sweep does not carry it out.
  defp clear_refused(schema_module, entry, params, details, error) do
    import Ecto.Query, only: [from: 2]

    Logger.warning("[B/Pub] Could not save #{inspect(schema_module)} ##{entry.id}, clearing its date: #{inspect(error)}")

    Repo.update_all(from(e in schema_module, where: e.id == ^entry.id), set: Map.to_list(params))

    # What a save does that readers see: the entry's identifier, its cached
    # queries, and Activity with its content event, as the entry is now
    case Repo.get(schema_module, entry.id) do
      nil -> :ok
      updated -> after_clearing(schema_module, updated, params, details)
    end
  end

  defp after_clearing(schema_module, updated, params, details) do
    Brando.Content.update_identifier(schema_module, updated)
    Repo.after_commit(fn -> Brando.Cache.Query.evict(updated) end)

    if Brando.Activity.logged?(schema_module) do
      fields = params |> Map.keys() |> Enum.map(&to_string/1)
      Brando.Activity.record(:updated, updated, :system, fields: fields, details: details)
    end

    :ok
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(60)

  defp publisher_user(nil), do: :system

  defp publisher_user(user_id) do
    case Brando.Users.get_user(user_id) do
      {:ok, user} -> user
      _ -> nil
    end
  end

  defp release_failed_revision_schedule(
         %Oban.Job{attempt: attempt, max_attempts: max_attempts} = job,
         schema,
         id,
         revision
       )
       when is_integer(attempt) and is_integer(max_attempts) and attempt >= max_attempts do
    Revisions.release_schedule(schema, id, revision, fn -> current_revision_job?(job) end)
  end

  defp release_failed_revision_schedule(_job, _schema, _id, _revision), do: :ok
end

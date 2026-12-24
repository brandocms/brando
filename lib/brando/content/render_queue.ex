defmodule Brando.Content.RenderQueue do
  @moduledoc """
  Enqueues entry-rendering jobs at the content pipeline's asynchronous boundary.

  The worker is resolved at runtime so producers do not depend on the worker's
  block-rendering implementation.

  ## Two lanes

  A save's render of its own entry (`enqueue/2`) runs at Oban priority 0.
  The renders bulk work queues for the entries a change reaches
  (`enqueue_map/2`, `enqueue_many/3`) run at a lower one, so an editor's
  render, uploads and the other jobs in the `default` queue go ahead of
  them. The queue and its limit stay as the site configured them.

  Whatever lane it came by, an entry has at most one render waiting: a
  render queued for it while one waits merges into that one, whatever its
  age, and an interactive render that merges into a bulk one moves it to the
  front.

  ## Held renders

  Work that runs outside the `default` queue, or outside Oban, finishes
  alongside the renders it queues, so the lanes alone would render an entry
  it reaches once per step. It holds them instead:
  `enqueue_map(entries, hold: key)` queues the renders to run after a
  maximum hold (15 minutes), and the renders other holding work queues for
  those entries meanwhile merge into them. `release/1` makes them run now:
  at the end of the work, or once per batch of a long one. A run that dies
  without releasing still has its entries rendered when the hold runs out.
  Only a request that holds leaves a render held: one without `hold:` that
  merges into a held render makes it run now (a bulk one in the bulk lane),
  and a holding request that merges into a render waiting to run now leaves
  it so.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Cache.Freshness
  alias Brando.Content.RenderRun
  alias BrandoAdmin.Work

  @entry_renderer Module.concat(["Brando", "Worker", "EntryRenderer"])
  @worker_name "Brando.Worker.EntryRenderer"
  # The unique states of the render and cascade workers: a job that has not
  # started reads the write that queues another for its entry
  @waiting ~w(available scheduled)
  # What identifies a render's entry, as the renderer's `unique` keys do
  @entry_keys ~w(tenant_prefix schema entry_id)
  @entry_keys_joined ~w(schema entry_id tenant_prefix)
  @bulk_priority 5
  @hold "brando_hold"
  @max_hold :timer.minutes(15)
  @insert_chunk 1_000
  @image_hold "brando_image_burst"
  @quiet_seconds 5
  @max_burst_seconds 30

  @doc """
  Collect image changes per entry for five quiet seconds, up to thirty
  seconds from the first request. A save still promotes the job immediately.
  """
  def enqueue_images(entries, refresh \\ []) do
    {:ok, jobs} =
      Brando.Repo.transaction(fn ->
        # Simultaneous completions may both see no job to merge into. Lock
        # only the queue operation, per environment, never the upload.
        Ecto.Adapters.SQL.query!(Brando.Repo.repo(), "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
          "brando:image-renders:#{Brando.Tenant.current_prefix()}"
        ])

        enqueue_map(entries, hold: @image_hold, refresh: refresh)
      end)

    jobs
  end

  @type entries :: %{optional(module() | String.t()) => [integer()]}

  @doc "Whether any of these entries still has a render in progress or awaiting retry."
  def unfinished?(entries) do
    Enum.any?(entries, fn {schema, ids} ->
      ids = Enum.map(ids, &to_string/1)

      Brando.Repo.one(
        from j in Oban.Job,
          where:
            j.worker == @worker_name and j.state in ~w(available scheduled executing retryable) and
              fragment("? @> ?", j.args, ^Brando.Tenant.Job.attach(%{schema: to_string(schema)})) and
              fragment("?->>'entry_id'", j.args) in ^ids,
          limit: 1,
          select: true
      ) == true
    end)
  end

  @doc "The Oban priority of the renders bulk work queues."
  @spec bulk_priority() :: pos_integer()
  def bulk_priority, do: @bulk_priority

  @doc "How long a held render waits for `release/1`, in milliseconds."
  @spec max_hold() :: pos_integer()
  def max_hold, do: @max_hold

  @doc """
  Enqueues a render of every entry in a schema-to-entry-ids map, in the bulk
  lane, in one insert.

  An entry listed twice is queued once, and one with a render waiting
  (`available` or `scheduled`) merges into it: the waiting job takes this
  one's freshness tokens and runs, so it renders for both. The others are
  inserted together.

  Returns `{:ok, job}` for each entry, the job it merged into or the one it
  inserted.

  Options:

    * `:hold` — a key: the renders inserted wait for `release/1` with it, or
      the maximum hold, and a held render this one merges into waits for
      either key (see "Held renders"). Without it, a held render this one
      merges into runs now.
    * `:refresh` — additional cache inputs to refresh once per rendering node.
    * `:cascade_from` — the fragment render's arguments. Embedding entries
      need its freshness tokens too, including those local to its batch.
    * `:work` — `{user, key}` or `{user, key, opts}`: each render counts as
      a step of `BrandoAdmin.Work` work under `key`, which starts with
      `total:` the number of entries, or adds them to its count if it
      runs. `opts` are `start/4`'s, with its message as `:message`. A
      waiting render that already counts for work, other work or this
      work for an earlier request, counts at once.
  """
  @spec enqueue_map(entries(), keyword()) :: [{:ok, Oban.Job.t()}]
  def enqueue_map(entries_by_schema, opts \\ []) do
    entries_by_schema
    |> Enum.flat_map(fn {schema, entry_ids} -> Enum.map(entry_ids, &%{schema: schema, entry_id: &1}) end)
    |> enqueue_bulk(opts)
  end

  @doc """
  Enqueues all `entry_ids` for `schema`, as `enqueue_map/2` does.
  """
  @spec enqueue_many(module() | String.t(), [integer()], keyword()) :: [{:ok, Oban.Job.t()}]
  def enqueue_many(schema, entry_ids, opts \\ []), do: enqueue_map(%{schema => entry_ids}, opts)

  @doc """
  Makes the renders held with `key` (`enqueue_map/2`) in the current site
  run now. Returns how many it released.
  """
  @spec release(String.t()) :: non_neg_integer()
  def release(key) when is_binary(key) do
    # The jobs of every site share one table: this site's, as they were
    # queued. Compared as a value: a site without a prefix (no tenancy) has
    # none in its jobs, and `@>` with no prefix would match every site's
    site = Brando.Tenant.Job.attach(%{})["tenant_prefix"]

    query =
      from(j in Oban.Job,
        where: j.worker == @worker_name and j.state == "scheduled",
        where: fragment("? @> ?", j.meta, type(^%{@hold => [key]}, :map)),
        where: fragment("?->>'tenant_prefix' IS NOT DISTINCT FROM ?", j.args, ^site)
      )

    {count, _} = Brando.Repo.update_all(query, set: [state: "available", scheduled_at: DateTime.utc_now()])
    count
  end

  defp enqueue_bulk(entries, opts) do
    hold = Keyword.get(opts, :hold)
    work = work_option(Keyword.get(opts, :work))
    # This node's tokens, the same for every entry
    tokens =
      %{}
      |> Freshness.attach(Keyword.get(opts, :refresh, []))
      |> Freshness.merge(Keyword.get(opts, :cascade_from, %{}))

    # These entries contain only identity fields. Use the same JSON values as
    # the persisted job, including the spelling of a schema passed as a module.
    keys = entries |> Enum.map(&(&1 |> JSON.encode!() |> JSON.decode!() |> Brando.Tenant.Job.attach())) |> Enum.uniq()

    if keys == [] do
      []
    else
      start_work(work, length(keys))
      {merged, rest} = merge_waiting(keys, tokens, hold, work)
      merged ++ insert(Enum.map(rest, &Map.merge(&1, tokens)), hold, work)
    end
  end

  # One query for the renders of these entries that wait, and one to merge
  # into them. Like `coalesce/4`, each update holds only while the job still
  # waits with the arguments and meta it was read with: one that has started,
  # or that another insert merged into since, gets a render of its own.
  # Only a request that holds leaves a held render waiting: one that does
  # not makes it run now.
  defp merge_waiting(keys, tokens, hold, work) do
    now = DateTime.utc_now()
    waiting = waiting(keys)

    updates =
      for {_key, job} <- waiting do
        {job, Freshness.merge(job.args, tokens), merged_meta(job, hold, work), is_nil(hold) and held?(job)}
      end

    updated = update_waiting(updates, now)

    merged =
      for {job, args, meta, release?} <- updates, MapSet.member?(updated, job.id) do
        merged = %{job | args: args, meta: meta, scheduled_at: schedule(job, meta, now)}
        {job, if(release?, do: %{merged | state: "available", scheduled_at: now}, else: merged)}
      end

    # This request's step, when the job reports another: other work's, or
    # this work's for an earlier request
    for {job, _} <- merged, work && counts_already?(job) do
      {user, key, opts} = work
      Work.advance(user, key, :ok, Keyword.take(opts, [:global]))
    end

    merged = Enum.map(merged, &elem(&1, 1))

    merged_keys = for {key, job} <- waiting, MapSet.member?(updated, job.id), into: MapSet.new(), do: key
    {Enum.map(merged, &{:ok, &1}), Enum.reject(keys, &MapSet.member?(merged_keys, &1))}
  end

  # The first waiting render of each entry. A join on the key's fields as
  # text, as `@> ANY(keys)` compares every waiting job with every key; the
  # exact keys are compared after. Unnamed, so Postgres plans each call with
  # its keys: a named statement switches to a generic plan after a few calls,
  # which cannot tell how many keys `unnest` returns, and joins thousands of
  # them in a nested loop.
  defp waiting(keys) do
    [schemas, entry_ids, prefixes] =
      for field <- @entry_keys_joined do
        Enum.map(keys, &key_text(Map.get(&1, field)))
      end

    query =
      from(j in Oban.Job,
        join:
          k in fragment(
            "SELECT * FROM unnest(?::text[], ?::text[], ?::text[]) AS k(schema, entry_id, tenant_prefix)",
            ^schemas,
            ^entry_ids,
            ^prefixes
          ),
        on:
          fragment("?->>'schema'", j.args) == k.schema and fragment("?->>'entry_id'", j.args) == k.entry_id and
            fragment("?->>'tenant_prefix' IS NOT DISTINCT FROM ?", j.args, k.tenant_prefix),
        where: j.worker == @worker_name and j.state in @waiting,
        order_by: j.id
      )

    keys = MapSet.new(keys)

    matches =
      for job <- Brando.Repo.all(query, prepare: :unnamed),
          key = Map.take(job.args, @entry_keys),
          MapSet.member?(keys, key),
          do: {key, job}

    Enum.uniq_by(matches, &elem(&1, 0))
  end

  defp schedule(%{state: "scheduled", inserted_at: first} = job, %{@hold => holds}, now) do
    cond do
      holds == [@image_hold] ->
        Enum.min([DateTime.add(now, @quiet_seconds), DateTime.add(first, @max_burst_seconds)], DateTime)

      job.meta[@hold] == [@image_hold] ->
        DateTime.add(now, @max_hold, :millisecond)

      true ->
        job.scheduled_at
    end
  end

  defp schedule(job, _, _), do: job.scheduled_at

  defp update_waiting([], _now), do: MapSet.new()

  defp update_waiting(updates, now) do
    ids = Enum.map(updates, fn {job, _, _, _} -> job.id end)
    read_args = Enum.map(updates, fn {job, _, _, _} -> job.args end)
    read_meta = Enum.map(updates, fn {job, _, _, _} -> job.meta end)
    args = Enum.map(updates, fn {_, args, _, _} -> args end)
    meta = Enum.map(updates, fn {_, _, meta, _} -> meta end)
    schedules = Enum.map(updates, fn {job, _, meta, _} -> schedule(job, meta, now) end)
    release = Enum.map(updates, fn {_, _, _, release?} -> release? end)

    query =
      from(j in Oban.Job,
        join:
          v in fragment(
            "SELECT * FROM unnest(?::bigint[], ?::jsonb[], ?::jsonb[], ?::jsonb[], ?::jsonb[], ?::boolean[], ?::timestamp[]) AS v(id, read_args, read_meta, args, meta, release, scheduled_at)",
            ^ids,
            ^read_args,
            ^read_meta,
            ^args,
            ^meta,
            ^release,
            type(^schedules, {:array, :utc_datetime_usec})
          ),
        on: j.id == v.id,
        where: j.state in @waiting and j.args == v.read_args and j.meta == v.read_meta,
        update: [
          set: [
            args: v.args,
            meta: v.meta,
            state: fragment("CASE WHEN ? THEN 'available' ELSE ? END", v.release, j.state),
            scheduled_at:
              fragment("CASE WHEN ? THEN ? ELSE ? END", v.release, type(^now, :utc_datetime_usec), v.scheduled_at)
          ]
        ],
        select: j.id
      )

    {_count, updated} = Brando.Repo.update_all(query, [])
    MapSet.new(updated)
  end

  # The runs this work belongs to, the hold of this one if the job is held
  # too, and the work's step if it counts for none
  defp merged_meta(job, hold, work) do
    meta = RenderRun.tag_meta(job.meta)

    meta =
      if hold && held?(job),
        do: Map.update!(meta, @hold, &Enum.uniq(&1 ++ [hold])),
        else: meta

    case work do
      {user, key, opts} when not is_map_key(meta, "brando_work") -> track_meta(meta, user, key, opts)
      _ -> meta
    end
  end

  defp held?(%{state: "scheduled", meta: %{@hold => holds}}) when is_list(holds), do: true
  defp held?(_job), do: false

  defp counts_already?(job), do: is_map_key(job.meta, "brando_work")

  defp insert([], _hold, _work), do: []

  defp insert(requests, hold, work) do
    worker = @entry_renderer

    requests
    |> Enum.map(fn args ->
      args
      |> worker.new(bulk_options(hold))
      |> Ecto.Changeset.delete_change(:unique)
      |> RenderRun.tag()
      |> track(work)
    end)
    # `Oban.insert_all/1` is one statement, and Postgres takes at most 65,535
    # parameters in one: about 6,000 jobs
    |> Enum.chunk_every(@insert_chunk)
    |> Enum.flat_map(&Oban.insert_all/1)
    |> Enum.map(&{:ok, &1})
  end

  defp bulk_options(nil), do: [tags: [:render_entry], priority: @bulk_priority]

  defp bulk_options(hold) do
    delay = if hold == @image_hold, do: :timer.seconds(@quiet_seconds), else: @max_hold
    until = DateTime.add(DateTime.utc_now(), delay, :millisecond)
    bulk_options(nil) ++ [scheduled_at: until, meta: %{@hold => [hold]}]
  end

  defp work_option(nil), do: nil
  defp work_option({user, key}), do: work_option({user, key, []})

  defp work_option({user, key, opts}) do
    if Work.user_id(user), do: {user, key, opts}
  end

  defp start_work(nil, _total), do: :ok

  defp start_work({user, key, opts}, total) do
    {message, opts} = Keyword.pop(opts, :message)
    Work.start(user, key, message, Keyword.put(opts, :total, total))
  end

  defp track(changeset, nil), do: changeset

  defp track(changeset, {user, key, opts}),
    do: Work.track(changeset, user, key, [step: true] ++ Keyword.take(opts, [:global, :timeout, :toast]))

  defp track_meta(meta, user, key, opts) do
    %Oban.Job{meta: meta}
    |> Ecto.Changeset.change()
    |> track({user, key, opts})
    |> Ecto.Changeset.get_field(:meta)
  end

  # As `->>` reads a jsonb value
  defp key_text(nil), do: nil
  defp key_text(value) when is_binary(value), do: value
  defp key_text(value), do: JSON.encode!(value)

  @doc """
  Enqueues one entry-rendering job. It carries what this node's render
  inputs have caught up with, so a node that has not caught up yet does
  before it renders (`Brando.Cache.ensure_fresh/1`).

  With `refresh: :all` it carries instead that every input is to be
  refreshed, whatever the node that runs it has heard: for a render queued
  because this node rendered from inputs it had not caught up with
  (`Brando.Content.Blocks.store_fenced/3`).

  A render of the entry queued and not started yet takes this one's tokens
  instead (`coalesce/4`), however long it has waited, and runs in this
  one's lane: a bulk render runs next, and a held one now. One that has
  started may have read the entry and its inputs before the write that
  queues this one, so this one runs after it.
  """
  @spec enqueue(map(), keyword()) :: term()
  def enqueue(args, opts \\ []) do
    worker = @entry_renderer
    attach = if Keyword.get(opts, :refresh) == :all, do: &Freshness.attach_any/1, else: &Freshness.attach/1

    changeset =
      args
      |> attach.()
      |> Brando.Tenant.Job.attach()
      |> worker.new(tags: [:render_entry])
      |> RenderRun.tag()

    changeset
    |> Oban.insert()
    |> coalesce(changeset, &Freshness.merge/2, &promote/1)
  end

  # An interactive render never waits for a bulk or held one
  defp promote(query) do
    now = DateTime.utc_now()

    from(j in query,
      update: [
        set: [
          priority: 0,
          state: fragment("CASE WHEN ?->? IS NOT NULL THEN 'available' ELSE ? END", j.meta, @hold, j.state),
          scheduled_at:
            fragment(
              "CASE WHEN ?->? IS NOT NULL AND ? = 'scheduled' THEN ? ELSE ? END",
              j.meta,
              @hold,
              j.state,
              type(^now, :utc_datetime_usec),
              j.scheduled_at
            )
        ]
      ]
    )
  end

  @doc false
  # What `Oban.insert/1` returned for `changeset`, with a conflict resolved:
  # the job it found waiting takes the arguments `merge` makes from its own
  # and the changeset's, or, when there is none to take them, the changeset
  # is inserted as it is.
  #
  # The update is conditional: the job may have started since Oban found it,
  # or another insert may have changed its arguments. Inside a transaction
  # it also holds the job until the transaction commits, so the job cannot
  # start before the write that queued this. A conflict without a job is a
  # unique insert of another transaction holding the lock: that transaction's
  # job may run before this write commits.
  #
  # `update` adds to the update of the job found what else it should change.
  @spec coalesce(
          {:ok, Oban.Job.t()} | term(),
          Ecto.Changeset.t(),
          (map(), map() -> map()),
          (Ecto.Query.t() -> Ecto.Query.t())
        ) :: term()
  def coalesce(result, changeset, merge, update \\ & &1)

  def coalesce({:ok, %Oban.Job{conflict?: true, id: nil}}, changeset, _merge, _update), do: insert_anyway(changeset)

  def coalesce({:ok, %Oban.Job{conflict?: true} = job}, changeset, merge, update) do
    args = merge.(job.args, Ecto.Changeset.get_field(changeset, :args))

    # It renders for the runs this one would have too (`RenderRun`)
    query =
      from(j in Oban.Job, where: j.id == ^job.id and j.state in @waiting and j.args == type(^job.args, :map))
      |> RenderRun.tag_update(args: args)
      |> update.()

    case Brando.Repo.update_all(query, []) do
      {1, _} -> {:ok, %{job | args: args}}
      {0, _} -> insert_anyway(changeset)
    end
  end

  def coalesce(result, _changeset, _merge, _update), do: result

  # A second render runs at worst, and one more read
  defp insert_anyway(changeset), do: changeset |> Ecto.Changeset.delete_change(:unique) |> Oban.insert()
end

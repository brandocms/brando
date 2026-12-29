defmodule Brando.Environments do
  @moduledoc """
  Lifecycle API for named, schema-backed content environments.

  Registry rows always live in `public`; each environment's content lives in
  `tenant_{site_key}_{environment_key}`. Creation compensates for migration
  failures by removing both the new schema and registry row. Destructive copy,
  archives, rollback, and scheduling are layered on this foundation.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Brando.Environments.ArchiveUpgrade
  alias Brando.Environments.Environment
  alias Brando.Environments.OperationLog
  alias Brando.Environments.Schema
  alias Brando.Environments.SchemaCloner.Postgres, as: PostgresSchemaCloner
  alias Brando.Repo
  alias Brando.Sites.Site
  alias Brando.Tenant
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry
  alias Brando.Tenant.ScopedRows
  alias Brando.Users.User
  alias Brando.Worker.EnvironmentCopy
  alias Brando.Worker.EnvironmentSetLive
  alias Ecto.Changeset

  @public_prefix "public"
  @public_opts [prefix: @public_prefix]
  @default_archive_keep 3

  @doc """
  Creates the public environment record and its PostgreSQL schema, clones the
  content structure from `public`, then applies all tenant migrations, at
  debug level. A failed schema creation, structure clone, or migration is
  compensated.

  The environment's `domain` and `redirect_hosts` are bound last, once its
  schema is migrated, so a request on them is the unknown host's 404 until
  the environment is ready. A host another environment binds is refused
  before any schema work starts; one bound by another write while the
  migrations ran is refused at the end, and the create is compensated.
  """
  @spec create_environment(Site.t(), map(), keyword()) ::
          {:ok, Environment.t()} | {:error, Ecto.Changeset.t() | term()}
  def create_environment(site, attrs, opts \\ [])

  def create_environment(%Site{} = site, attrs, opts) do
    Brando.Authorization.Operations.run(:create, :environments, site.id, opts, fn ->
      do_create_environment(site, attrs, opts)
    end)
  end

  defp do_create_environment(%Site{} = site, attrs, opts) do
    actor = opts[:creator] || opts[:actor]
    {host_attrs, row_attrs} = split_hosts(attrs)

    with :ok <- Registry.check_new_environment(site, attrs, actor: actor),
         {:ok, environment} <- Registry.create_environment(site, row_attrs, actor: actor),
         prefix = Tenant.prefix(site, environment),
         :ok <- create_schema_or_compensate(environment, prefix),
         :ok <- clone_structure_or_compensate(environment, prefix, opts),
         {:ok, _versions} <- migrate_or_compensate(site, environment, prefix),
         {:ok, environment} <- bind_or_compensate(environment, host_attrs, prefix, actor) do
      log_operation!(site.id, :create,
        target_environment_id: environment.id,
        creator_id: creator_id(opts),
        note: opts[:note]
      )

      Cache.invalidate()
      announce(site.id)
      Brando.Content.Definitions.changed(prefix)
      {:ok, environment}
    end
  end

  @host_fields [:domain, :redirect_hosts, "domain", "redirect_hosts"]

  @doc """
  An environment's attributes as `{hosts, the rest}`: `domain` and
  `redirect_hosts`, and everything else. A create writes the row without its
  hosts and binds them last (`Brando.Tenant.Registry.bind_hosts/3`).
  """
  @spec split_hosts(map()) :: {map(), map()}
  def split_hosts(attrs), do: {Map.take(attrs, @host_fields), Map.drop(attrs, @host_fields)}

  @doc """
  Releases the environments' domains and redirect hosts in one write, and
  returns once every node has had time to refresh its registry cache for it
  (`Brando.CacheSync.settle/0`): from then on a request on one of them is the
  unknown host's 404, so their schemas can be dropped. Call it outside a
  transaction. `{:error, {:hosts_not_released, reason}}` releases none.

  In `:multi` it waits also when none is bound now: another node may still
  route a host released just before. A host this node's cache still resolves
  to one of the environments is refreshed once more, and one it still
  resolves then returns `{:error, {:hosts_still_resolve, hosts}}`.
  """
  @spec release_hosts([Environment.t()]) :: :ok | {:error, term()}
  def release_hosts(environments) do
    bound = Enum.filter(environments, &hosts_bound?/1)

    with :ok <- unbind(bound),
         :ok <- ensure_unresolved(environments) do
      if bound != [] or Tenant.mode() == :multi, do: Brando.CacheSync.settle(), else: :ok
    end
  end

  defp unbind([]), do: :ok

  defp unbind(bound) do
    fn -> Enum.each(bound, &unbind_or_rollback/1) end
    |> Repo.transaction()
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, {:hosts_not_released, reason}}
    end
  end

  # The cache refresh after the release runs after its commit, where a raise is
  # logged and leaves this node's cache, and no other's, refreshed
  defp ensure_unresolved(environments) do
    with [_ | _] <- resolved_hosts(environments),
         :ok <- refresh_registry_cache(),
         [_ | _] = hosts <- resolved_hosts(environments) do
      {:error, {:hosts_still_resolve, hosts}}
    else
      _released -> :ok
    end
  end

  defp resolved_hosts(environments) do
    ids = MapSet.new(environments, & &1.id)
    cached = for %Site{environments: cached} <- Cache.list_sites(), environment <- cached, do: environment

    (environments ++ Enum.filter(cached, &MapSet.member?(ids, &1.id)))
    |> Enum.flat_map(&[&1.domain | &1.redirect_hosts || []])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.filter(&resolves_to?(&1, ids))
  end

  defp resolves_to?(host, ids) do
    Enum.any?([Cache.get_env_by_domain(host), Cache.get_redirect(host)], fn
      {_site, %Environment{id: id}} -> MapSet.member?(ids, id)
      nil -> false
    end)
  end

  defp refresh_registry_cache do
    Cache.invalidate()
  rescue
    error ->
      Logger.error("[Brando.Environments] Could not refresh the registry cache: " <> Exception.message(error))
      :ok
  end

  defp hosts_bound?(%Environment{domain: domain, redirect_hosts: hosts}), do: domain != nil or hosts not in [nil, []]

  defp unbind_or_rollback(environment) do
    case Registry.unbind_hosts(environment) do
      {:ok, _environment} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc """
  PubSub topic carrying environment lifecycle changes for one site.

  Scheduled copies and live switches run in Oban workers, so a browser sitting
  on the environments screen has no other way to learn that state moved.
  """
  @spec topic(pos_integer()) :: String.t()
  def topic(site_id), do: "brando:environments:#{site_id}"

  @doc """
  Tells the site's environment screens, on `topic/1`, that its environments
  changed. Called after the change is committed: a screen re-reads them.
  """
  @spec announce(pos_integer()) :: :ok | {:error, term()}
  def announce(site_id) do
    Phoenix.PubSub.broadcast(Brando.pubsub(), topic(site_id), {:environments_updated, site_id})
  end

  @doc "Runs tenant migrations on one environment schema."
  @spec migrate(Environment.t()) :: {:ok, [integer()]} | {:error, term()}
  def migrate(%Environment{} = environment) do
    case Registry.get_site(environment.site_id) do
      nil -> {:error, :site_not_found}
      %Site{} = site -> migrator().migrate(site, environment)
    end
  end

  @doc "Runs tenant migrations on every registered environment schema."
  @spec migrate_all() :: {:ok, [{Environment.t(), [integer()]}]} | {:error, term()}
  def migrate_all do
    Registry.list_sites()
    |> Enum.flat_map(& &1.environments)
    |> Enum.sort_by(& &1.id)
    |> migrate_environments()
  end

  @doc "Runs tenant migrations on every environment belonging to one site."
  @spec migrate_site(Site.t()) :: {:ok, [{Environment.t(), [integer()]}]} | {:error, term()}
  def migrate_site(%Site{} = site) do
    site
    |> Registry.list_environments()
    |> Enum.sort_by(& &1.id)
    |> migrate_environments()
  end

  @doc """
  Deletes a non-live environment and its content schema.

  Its domain and redirect hosts are released first, and every node given
  time to refresh its registry cache (`Brando.CacheSync.settle/0`), before the
  schema is dropped: a request on them from then on is the unknown host's
  404. In `:multi` it waits also when the environment binds no host now
  (`release_hosts/1`). When the drop fails, the hosts are bound again; when
  they cannot be (another environment took one meanwhile), the error is
  `{:schema_not_dropped, reason, {:hosts_released, domain, redirect_hosts}}`.
  """
  @spec delete_environment(Environment.t(), keyword()) ::
          {:ok, Environment.t()} | {:error, term()}
  def delete_environment(environment, opts \\ [])

  def delete_environment(%Environment{} = environment, opts) do
    Brando.Authorization.Operations.run(:delete, :environments, environment.site_id, opts, fn ->
      do_delete_environment(environment, opts)
    end)
  end

  defp do_delete_environment(%Environment{} = environment, opts) do
    # Authorized for the struct's site: the row has to be that site's
    with %Environment{} = current_environment <- Registry.get_environment(environment.id),
         true <- current_environment.site_id == environment.site_id || nil,
         %Site{} = site <- Registry.get_site(current_environment.site_id) do
      with_site_lock(site, fn -> delete_under_lock(site, current_environment.id, opts) end)
    else
      nil ->
        {:error, :site_or_environment_not_found}
    end
  end

  @doc """
  Atomically marks one environment as the sole live environment for its site.

  On a site with `delivery_mode: :dynamic`, the site's host goes with it: in
  the same transaction, this environment and the outgoing live one swap
  domains, each with its redirect hosts, a missing one included, so switching
  back restores both. Each
  environment keeps its own frontend asset set, so the host then serves the
  set the incoming environment used. A `:static` site the installation serves
  itself (the deploy strategy `:local`) swaps them the same way, and its host
  keeps answering from the published build until the next deploy. On any
  other `:static` site the domains stay where they are: the deployed build
  decides what a host serves.
  """
  @spec set_live(Environment.t(), keyword()) :: {:ok, Environment.t()} | {:error, term()}
  def set_live(environment, opts \\ [])

  def set_live(%Environment{} = environment, opts) do
    Brando.Authorization.Operations.run(:promote, :environments, environment.site_id, opts, fn ->
      do_set_live(environment, opts)
    end)
  end

  defp do_set_live(%Environment{site_id: site_id} = environment, opts) do
    # Authorized for the struct's site: the row has to be that site's
    case Registry.get_environment(environment.id) do
      %Environment{site_id: other_site_id} when other_site_id != site_id ->
        {:error, :environment_not_found}

      %Environment{live: true} = current_environment ->
        if opts[:review], do: {:error, :stale_review}, else: {:ok, current_environment}

      %Environment{} = current_environment ->
        current_environment.site_id
        |> Registry.get_site()
        |> set_live_for_site(current_environment, opts)

      nil ->
        {:error, :environment_not_found}
    end
  end

  defp set_live_for_site(%Site{} = site, environment, opts) do
    case with_site_lock(site, fn -> set_current_environment_live(site, environment, opts) end) do
      {:ok, live_environment} = result ->
        Cache.invalidate()
        if public_domain_moved?(site, live_environment), do: Registry.rerender_public_urls_after_commit(site.id)
        announce(site.id)
        result

      {:error, _reason} = error ->
        error
    end
  end

  defp set_live_for_site(nil, _environment, _opts), do: {:error, :site_not_found}

  # The site's public base URL is its live environment's domain
  # (`Brando.Utils.public_hostname/0`). Where the domains swap (`carry_host/3`)
  # it stays; on other static delivery it is the incoming environment's.
  defp public_domain_moved?(%Site{environments: environments}, live_environment) do
    previous = Enum.find(environments, & &1.live)
    Environment.normalize_host(previous && previous.domain) != Environment.normalize_host(live_environment.domain)
  end

  @doc """
  Archives the target schema, replaces it with a complete copy of the source,
  and restores the archive if copying fails. The target keeps its own
  frontend asset set, as it keeps its frontend module.
  """
  @spec copy_environment(Environment.t(), Environment.t(), keyword()) ::
          {:ok, %{archive_schema: String.t(), target: Environment.t()}} | {:error, term()}
  def copy_environment(source, target, opts \\ [])

  def copy_environment(%Environment{id: id}, %Environment{id: id}, _opts),
    do: {:error, :same_environment}

  def copy_environment(%Environment{} = source, %Environment{} = target, opts) do
    Brando.Authorization.Operations.run(:promote, :environments, target.site_id, opts, fn ->
      do_copy_environment(source, target, opts)
    end)
  end

  defp do_copy_environment(%Environment{} = source, %Environment{} = target, opts) do
    # Authorized for the target struct's site: the target row has to be that site's
    with %Environment{} = current_source <- Registry.get_environment(source.id),
         %Environment{} = current_target <- Registry.get_environment(target.id),
         true <- current_target.site_id == target.site_id || nil,
         true <- current_source.site_id == current_target.site_id,
         %Site{} = site <- Registry.get_site(current_source.site_id) do
      with_site_lock(site, fn ->
        copy_under_lock(site, current_source, current_target, opts)
      end)
    else
      false -> {:error, :different_sites}
      nil -> {:error, :site_or_environment_not_found}
    end
  end

  @doc """
  Lists a site's most recent lifecycle operations, newest first.

  The log is the only place a `note` is ever recorded, so this is what makes
  those notes readable outside the database.
  """
  @spec list_operation_logs(Site.t(), pos_integer()) :: [OperationLog.t()]
  def list_operation_logs(%Site{} = site, limit \\ 10) do
    from(log in OperationLog,
      where: log.site_id == ^site.id,
      order_by: [desc: log.inserted_at, desc: log.id],
      limit: ^limit
    )
    |> Repo.all(@public_opts)
    |> Repo.preload([:source_environment, :target_environment, :creator], @public_opts)
    |> preload_creator_avatars()
  end

  # `User` is pinned to `public`, and Ecto preloads an association using the
  # parent struct's prefix — so `creator: :avatar` looks for the image in
  # `public.images`, where tenant-scoped images do not exist. The avatar
  # therefore has to be preloaded against the active tenant prefix explicitly.
  # Listings are unaffected because their parent entries are tenant-scoped.
  defp preload_creator_avatars(records) do
    case Tenant.current_prefix() do
      nil -> Repo.preload(records, creator: :avatar)
      prefix -> Repo.preload(records, [creator: :avatar], prefix: prefix)
    end
  rescue
    # An environment schema without an `images` table — mid-provision, or one
    # that never got structure — must not take an audit view down over a
    # decorative avatar. Drop to no avatar rather than leaving it unloaded,
    # which would fail in the template instead.
    _exception -> Enum.map(records, &drop_avatar/1)
  end

  defp drop_avatar(%{creator: %Brando.Users.User{} = creator} = record),
    do: %{record | creator: %{creator | avatar: nil}}

  defp drop_avatar(record), do: record

  @doc "Lists existing archive schemas for a site, newest first."
  @spec list_archives(Site.t()) :: [map()]
  def list_archives(%Site{} = site) do
    logs_by_schema =
      from(log in OperationLog,
        where:
          log.site_id == ^site.id and log.operation in [:copy, :set_live] and
            not is_nil(log.archive_schema),
        order_by: [desc: log.inserted_at, desc: log.id]
      )
      |> Repo.all(@public_opts)
      |> Repo.preload([:creator], @public_opts)
      |> preload_creator_avatars()
      |> Enum.reduce(%{}, fn log, logs -> Map.put_new(logs, log.archive_schema, log) end)

    pattern = "tenant_#{site.key}\\_%\\_archive\\_%"

    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo.repo(),
        """
        SELECT nspname
        FROM pg_namespace
        WHERE nspname LIKE $1 ESCAPE '\\'
        ORDER BY nspname DESC
        """,
        [pattern]
      )

    rows
    |> Enum.map(fn [schema] ->
      log = logs_by_schema[schema]

      %{
        schema: schema,
        operation: log && log.operation,
        operation_log_id: log && log.id,
        created_at: log && log.inserted_at,
        note: log && log.note,
        creator: log && log.creator
      }
    end)
    |> Enum.sort_by(&archive_sort_key/1, :desc)
  end

  @doc "Drops old archive schemas, retaining the newest `keep` archives."
  @spec prune_archives(Site.t(), non_neg_integer()) :: {:ok, [String.t()]} | {:error, term()}
  def prune_archives(site, keep \\ @default_archive_keep)

  def prune_archives(%Site{} = site, keep) when is_integer(keep) and keep >= 0 do
    Brando.Authorization.Operations.run(:delete, :environments, site.id, [], fn ->
      with_site_lock(site, fn -> prune_archives_under_lock(site, keep) end)
    end)
  end

  def prune_archives(%Site{}, keep), do: {:error, {:invalid_keep, keep}}

  defp prune_archives_under_lock(site, keep) do
    site
    |> list_archives()
    |> Enum.drop(keep)
    |> Enum.reduce_while({:ok, []}, fn archive, {:ok, dropped} ->
      case Schema.drop(archive.schema) do
        :ok -> {:cont, {:ok, [archive.schema | dropped]}}
        {:error, reason} -> {:halt, {:error, {archive.schema, reason}}}
      end
    end)
    |> case do
      {:ok, dropped} -> {:ok, Enum.reverse(dropped)}
      error -> error
    end
  end

  @doc """
  Restores an archive as a new, non-live environment.

  Defaults to the newest archive. Pass `:archive_schema` to restore a specific
  one; it is resolved against this site's own archives, so a schema belonging to
  another site is rejected rather than restored.

  An archive taken before a Brando upgrade migration that changes every
  environment is brought up to date as it is restored, or refused with
  `{:error, {:archive_behind, details}}` and nothing restored; see
  `Brando.Environments.ArchiveUpgrade`.
  """
  @spec rollback(Site.t(), keyword()) :: {:ok, Environment.t()} | {:error, term()}
  def rollback(site, opts \\ [])

  def rollback(%Site{} = site, opts) do
    Brando.Authorization.Operations.run(:promote, :environments, site.id, opts, fn -> do_rollback(site, opts) end)
  end

  defp do_rollback(%Site{} = site, opts) do
    with_site_lock(site, fn ->
      case archive_to_restore(site, opts[:archive_schema]) do
        {:ok, archive} -> restore_archive(site, archive, opts)
        {:error, _reason} = error -> error
      end
    end)
  end

  defp archive_to_restore(site, nil) do
    case List.first(list_archives(site)) do
      nil -> {:error, :no_archives}
      archive -> {:ok, archive}
    end
  end

  defp archive_to_restore(site, archive_schema) when is_binary(archive_schema) do
    case Enum.find(list_archives(site), &(&1.schema == archive_schema)) do
      nil -> {:error, :archive_not_found}
      archive -> {:ok, archive}
    end
  end

  @doc "Schedules a copy operation through Oban."
  @spec schedule_copy(Environment.t(), Environment.t(), DateTime.t(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t() | term()}
  def schedule_copy(source, target, scheduled_at, opts \\ [])

  def schedule_copy(%Environment{} = source, %Environment{} = target, %DateTime{} = scheduled_at, opts) do
    Brando.Authorization.Operations.run(:promote, :environments, target.site_id, opts, fn ->
      do_schedule_copy(source, target, scheduled_at, opts)
    end)
  end

  def schedule_copy(%Environment{}, %Environment{}, scheduled_at, _opts),
    do: {:error, {:invalid_scheduled_at, scheduled_at}}

  defp do_schedule_copy(%Environment{} = source, %Environment{} = target, %DateTime{} = scheduled_at, opts) do
    if source.site_id == target.site_id and source.id != target.id do
      %{
        site_id: source.site_id,
        source_environment_id: source.id,
        target_environment_id: target.id,
        creator_id: creator_id(opts),
        note: opts[:note]
      }
      |> compact_job_args()
      |> EnvironmentCopy.new(scheduled_at: scheduled_at, tags: ["environment-operation"])
      |> Oban.insert()
    else
      {:error, :invalid_environment_pair}
    end
  end

  @doc "Schedules an environment to become live through Oban."
  @spec schedule_set_live(Environment.t(), DateTime.t(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t() | term()}
  def schedule_set_live(environment, scheduled_at, opts \\ [])

  def schedule_set_live(%Environment{} = environment, %DateTime{} = scheduled_at, opts) do
    Brando.Authorization.Operations.run(:promote, :environments, environment.site_id, opts, fn ->
      do_schedule_set_live(environment, scheduled_at, opts)
    end)
  end

  def schedule_set_live(%Environment{}, scheduled_at, _opts),
    do: {:error, {:invalid_scheduled_at, scheduled_at}}

  defp do_schedule_set_live(%Environment{} = environment, %DateTime{} = scheduled_at, opts) do
    # A worker from before reviews accepts any job with environment_id
    # and would switch without checking the fingerprint.
    target = if is_nil(opts[:review]), do: :environment_id, else: :reviewed_environment_id

    %{
      site_id: environment.site_id,
      creator_id: creator_id(opts),
      note: opts[:note],
      review: opts[:review]
    }
    |> Map.put(target, environment.id)
    |> compact_job_args()
    |> EnvironmentSetLive.new(scheduled_at: scheduled_at, tags: ["environment-operation"])
    |> Oban.insert()
  end

  @doc """
  Whether whoever scheduled an operation on `site_id`'s environments may
  still carry it out when it runs: an active account allowed to promote the
  site's environments (in legacy mode, an admin or superuser of the site).
  An operation scheduled by no one (`creator_id` nil) runs as the system.
  """
  @spec scheduler_authorized?(integer() | nil, integer()) :: boolean()
  def scheduler_authorized?(nil, _site_id), do: true

  def scheduler_authorized?(creator_id, site_id) do
    with %User{active: true, deleted_at: nil} = user <- Repo.get(User, creator_id, prefix: "public"),
         %Site{} = site <- Registry.get_site(site_id) do
      may_promote?(user, site)
    else
      _ -> false
    end
  end

  defp may_promote?(user, site) do
    cond do
      Brando.Authorization.enabled?() ->
        Brando.Authorization.Operations.authorize(user, :promote, :environments, site.id) == :ok

      Tenant.mode() == :multi ->
        Brando.Tenant.Access.can_manage?(user, site)

      true ->
        Brando.Authorization.Boundary.fresh_role(user).role in [:admin, :superuser]
    end
  end

  # Set on a job cancelled when it ran (`cancel_unauthorized/3`), with the
  # attempt it was cancelled in
  @cancel_reason_key "cancelled_because"
  @cancel_attempt_key "cancelled_attempt"
  @committed_job_key "committed_review_job_id"
  @active_job_states ~w(available scheduled retryable executing)

  @doc """
  Runs a reviewed switch under the site lock. If another attempt at the
  same job already committed the switch, finishes its post-commit work.
  """
  def run_reviewed_switch(%Oban.Job{args: %{"site_id" => id}} = job, run) when is_integer(id) do
    # Lifeline may start another attempt while the first is still archiving.
    # Hold the lock from the marker read through any cancellation. set_live/2
    # takes the same session lock reentrantly.
    with_site_lock(%{id: id}, fn ->
      case review_job_status(job.id) do
        {:committed, meta} -> recover_review(id, EnvironmentSetLive.target_id(job), meta)
        :active -> run.()
        :cancelled -> {:cancel, :job_cancelled}
      end
    end)
  end

  def run_reviewed_switch(_job, _run), do: {:cancel, :stale_review}

  # Cancellation can land while waiting for the site lock. Skip the copy
  # in that case and check again under the row lock before the switch.
  defp review_job_status(nil), do: :active

  defp review_job_status(id) do
    query =
      from(j in Oban.Job,
        where: j.id == ^id,
        select: {j.meta, j.state in @active_job_states and is_nil(j.cancelled_at)}
      )

    case Repo.one(query, @public_opts) do
      {%{@committed_job_key => ^id} = meta, _} -> {:committed, meta}
      {_, true} -> :active
      _ -> :cancelled
    end
  end

  # The switch committed but the worker may have died before refreshing
  # the hosts or resuming copied deliveries. Even a still-live target can
  # now hold another copy whose deliveries must stay paused.
  defp recover_review(site_id, target_id, meta) do
    Cache.invalidate()

    with operation_id when is_integer(operation_id) <- meta["review_operation_id"],
         oid when is_integer(oid) <- meta["review_schema_oid"],
         %Site{} = site <- Registry.get_site(site_id),
         %Environment{} = live <- Enum.find(site.environments, &(&1.live and &1.id == target_id)),
         ^operation_id <- last_delivery_operation(site_id, target_id),
         ^oid <- schema_oid(site, live) do
      after_going_live(site, live, [])
    end

    announce(site_id)
    :ok
  end

  # A copy drops and recreates the schema before it writes its log entry.
  defp schema_oid(site, environment) do
    prefix = Tenant.prefix(site, environment)
    Repo.one(from(n in "pg_namespace", where: n.nspname == ^prefix, select: n.oid), prefix: "pg_catalog")
  end

  defp last_delivery_operation(site_id, target_id) do
    from(log in OperationLog,
      where: log.site_id == ^site_id and is_nil(log.cancelled_reason),
      where: log.operation == :set_live or (log.operation == :copy and log.target_environment_id == ^target_id),
      order_by: [desc: log.id],
      select: log.id,
      limit: 1
    )
    |> Repo.one(@public_opts)
  end

  defp merge_job_meta(id, meta) do
    from(j in Oban.Job, where: j.id == ^id, update: [set: [meta: fragment("? || ?::jsonb", j.meta, ^meta)]])
    |> Repo.update_all([], @public_opts)
  end

  @doc "Lists pending copy/live-switch jobs for a site."
  @spec list_scheduled_operations(Site.t()) :: [Oban.Job.t()]
  def list_scheduled_operations(%Site{} = site) do
    from(job in pending_operations(site), order_by: [asc: job.scheduled_at, asc: job.id])
    |> Repo.all(@public_opts)
  end

  defp pending_operations(site) do
    workers = [Oban.Worker.to_string(EnvironmentCopy), Oban.Worker.to_string(EnvironmentSetLive)]
    site_id = to_string(site.id)

    # One cancelled as it ran is no longer pending, though Oban may not have
    # marked it yet (`cancel_unauthorized/3`). Run again (rescued, retried by
    # hand), in a later attempt, it is.
    from(job in Oban.Job,
      where:
        job.worker in ^workers and job.state in @active_job_states and
          fragment("?->>'site_id' = ?", job.args, ^site_id) and
          fragment("?->>? IS DISTINCT FROM ?::text", job.meta, @committed_job_key, job.id) and
          not (job.state == "executing" and
                 fragment("coalesce((?->>?)::int = ?, false)", job.meta, @cancel_attempt_key, job.attempt))
    )
  end

  @doc """
  Ends a scheduled copy or live switch whose scheduler may no longer carry it
  out (`scheduler_authorized?/2`). Records it in the site's operation log as
  cancelled, with the scheduler (while their account exists) and the note,
  marks the job so the screen no longer lists it as pending, tells the
  Environments screen, and returns the worker's
  `{:cancel, :scheduler_not_authorized}`.

  `operation` is `:copy`, with `{source, target}`, or `:set_live`, with the
  environment.
  """
  @spec cancel_unauthorized(Oban.Job.t(), :copy | :set_live, {Environment.t(), Environment.t()} | Environment.t()) ::
          {:cancel, :scheduler_not_authorized}
  def cancel_unauthorized(%Oban.Job{} = job, operation, environments),
    do: cancel_operation(job, operation, environments, :scheduler_not_authorized)

  # The reviewed environment may have been deleted. Record the refusal on
  # the original site, without pointing at a missing or foreign target.
  def cancel_review(%Oban.Job{args: args} = job, reason) when reason in [:stale_review, :review_busy] do
    with id when is_integer(id) <- args["site_id"],
         %Site{} = site <- Registry.get_site(id) do
      target = Enum.find(site.environments, &(&1.id == EnvironmentSetLive.target_id(job)))
      cancel_operation(job, :set_live, target || %Environment{site_id: id}, reason)
    else
      _ -> {:cancel, reason}
    end
  end

  defp cancel_operation(job, operation, environments, reason) do
    {source, target} =
      case environments do
        {%Environment{} = source, %Environment{} = target} -> {source, target}
        %Environment{} = target -> {nil, target}
      end

    log_cancellation(job, target.site_id, operation, %{
      source_environment_id: source && source.id,
      target_environment_id: target.id,
      creator_id: job.args["creator_id"],
      note: job.args["note"],
      cancelled_reason: reason
    })

    if reason == :scheduler_not_authorized do
      Logger.warning(
        "[Brando.Environments] A scheduled operation on site ##{target.site_id} was cancelled: user ##{job.args["creator_id"]}, who scheduled it, may no longer promote its environments"
      )
    end

    # Oban marks the job cancelled after this returns, and may prune it soon
    # after; until then it would still show as pending. A job run outside a
    # queue (`perform_job/2`) has no row.
    if job.id do
      merge_job_meta(job.id, %{@cancel_reason_key => to_string(reason), @cancel_attempt_key => job.attempt})
    end

    announce(target.site_id)
    {:cancel, reason}
  end

  defp log_cancellation(job, site_id, operation, attrs) do
    if operation == :set_live and EnvironmentSetLive.reviewed?(job) do
      {:ok, _} = Repo.transaction(fn -> log_review_cancellation(job.id, site_id, attrs) end)
    else
      log_operation!(site_id, operation, %{attrs | creator_id: existing_user_id(attrs.creator_id)})
    end
  end

  # A writer can block a foreign key check even after the switch rolls
  # back. Reserve the required site and each available optional reference.
  defp log_review_cancellation(job_id, site_id, attrs) do
    if available_reference(Site, site_id) do
      log_operation!(site_id, :set_live, %{
        attrs
        | target_environment_id: available_reference(Environment, attrs.target_environment_id),
          creator_id: available_reference(User, attrs.creator_id)
      })
    else
      Logger.warning(
        "[Brando.Environments] Reviewed switch job ##{job_id} on site ##{site_id} cancelled (#{attrs.cancelled_reason}). " <>
          "The site row is locked or missing, so the operation log cannot record this cancellation."
      )
    end
  end

  defp available_reference(_schema, nil), do: nil

  defp available_reference(schema, id) do
    Repo.one(from(row in schema, where: row.id == ^id, select: row.id, lock: "FOR KEY SHARE SKIP LOCKED"), @public_opts)
  end

  # A deleted account's id would break the log's reference to it
  defp existing_user_id(nil), do: nil

  defp existing_user_id(user_id), do: Repo.one(from(u in User, where: u.id == ^user_id, select: u.id), @public_opts)

  @doc "Cancels a pending environment operation after checking site ownership."
  @spec cancel_scheduled_operation(Site.t(), pos_integer()) :: :ok | {:error, term()}
  def cancel_scheduled_operation(%Site{} = site, job_id) do
    Brando.Authorization.Operations.run(:promote, :environments, site.id, [], fn ->
      do_cancel_scheduled_operation(site, job_id)
    end)
  end

  # Hold the row while choosing how to cancel it. Once the switch holds
  # it through commit, a stale screen cannot cancel its recovery.
  defp do_cancel_scheduled_operation(site, job_id) do
    query = from(job in pending_operations(site), where: job.id == ^job_id, lock: "FOR UPDATE SKIP LOCKED")

    {:ok, count} =
      Repo.transaction(fn ->
        case Repo.one(query, @public_opts) do
          nil -> 0
          job -> cancel_pending_job(job, query)
        end
      end)

    if count == 1, do: :ok, else: {:error, :job_not_found}
  end

  # Oban.cancel_all_jobs/1 also sends :pkill to executing jobs. A reviewed
  # switch must finish the clone and drop its unused archive under the site lock.
  defp cancel_pending_job(job, query) do
    if job.worker == Oban.Worker.to_string(EnvironmentSetLive) and EnvironmentSetLive.reviewed?(job) do
      {:ok, jobs} = Oban.Engine.cancel_all_jobs(Oban.config(), query)
      length(jobs)
    else
      {:ok, count} = Oban.cancel_all_jobs(query)
      count
    end
  end

  defp set_current_environment_live(site, environment, opts) do
    with :ok <- Brando.Impact.Environments.check(environment, creator_id(opts), opts[:review]),
         {:ok, archive_prefix} <- archive_live_environment(site, environment.id),
         {:ok, live_environment} <-
           switch_with_archive(site, environment, archive_prefix, opts) do
      after_going_live(site, live_environment, opts)
      {:ok, live_environment}
    end
  end

  # Only deliveries paused by a copy resume, so recovery can repeat this.
  defp after_going_live(site, live_environment, opts) do
    prefix = Tenant.prefix(site, live_environment)
    Brando.Webhooks.after_going_live(prefix, opts[:creator] || :system)
    Brando.Notifications.Routing.after_going_live(prefix, opts[:creator] || :system)
    prune_archives_under_lock(site, opts[:keep_archives] || @default_archive_keep)
  end

  # Still inside with_site_lock. Only an explicit rollback tells us the
  # completed copy is unused. A lost connection during COMMIT or a failure
  # after commit must leave the archive available for recovery.
  defp switch_with_archive(site, environment, archive, opts) do
    switch = fn -> persist_live_switch(site, environment, archive, opts) end

    if opts[:review], do: reviewed_transaction(switch, archive), else: Repo.transaction(switch)
  end

  defp reviewed_transaction(switch, archive) do
    case Repo.transaction(fn -> reviewed_switch(switch) end) do
      {:error, reason} = error ->
        if archive, do: remove_unused_archive(archive)

        case reason do
          {:switch_exception, exception, stack} -> reraise exception, stack
          _ -> error
        end

      success ->
        success
    end
  end

  # Convert errors raised inside the callback to explicit rollbacks. Never
  # rescue around the transaction itself, where commit can be ambiguous.
  defp reviewed_switch(switch) do
    switch.()
  rescue
    error -> Repo.rollback({:switch_exception, error, __STACKTRACE__})
  end

  defp remove_unused_archive(archive) do
    case Schema.drop(archive) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("[Brando.Environments] Could not remove unused review archive #{archive}: #{inspect(reason)}")
    end
  end

  defp persist_live_switch(site, environment, archive_prefix, opts) do
    locked_ids = carry_host(site, environment, opts)

    environment.site_id
    |> site_environments(locked_ids)
    |> Repo.update_all([set: [live: false]], @public_opts)

    Registry.get_environment(environment.id)
    |> Environment.changeset(%{live: true})
    |> Repo.update(@public_opts)
    |> case do
      {:ok, live_environment} ->
        log =
          log_operation!(live_environment.site_id, :set_live,
            target_environment_id: live_environment.id,
            creator_id: creator_id(opts),
            archive_schema: archive_prefix,
            note: opts[:note]
          )

        if opts[:review] && opts[:review_job_id] do
          id = opts[:review_job_id]

          merge_job_meta(id, %{
            @committed_job_key => id,
            "review_operation_id" => log.id,
            "review_schema_oid" => schema_oid(site, live_environment)
          })
        end

        live_environment

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  # Delivery can change independently of the environment-operation lock.
  # Hold the site's current mode from the host decision through the commit.
  defp lock_reviewed_site!(site_id) do
    case Repo.one(from(s in Site, where: s.id == ^site_id, lock: "FOR SHARE NOWAIT"), @public_opts) do
      %Site{delivery_mode: :dynamic, status: :active} = site -> site
      _ -> Repo.rollback(:stale_review)
    end
  end

  # On dynamic delivery, and on static delivery the installation serves
  # itself (`Brando.SSG.LocalDelivery`, which answers the live environment's
  # domain from the published build), the site's host follows the live
  # pointer: the environment going live and the outgoing live one swap
  # domains, each with its redirect hosts, a missing one included, so a
  # switch back restores both. The hosts are already this site's, bound by a
  # superuser, so this binds nothing new and needs no authority to bind a
  # host (`Brando.Tenant.Registry`). The rows are locked so a domain changed
  # meanwhile is not undone. On static delivery to another host the deployed
  # build decides what a host serves, and its forms post to the environment it
  # was built from (`Brando.Forms.SubmissionController`), so nothing moves.
  #
  # Returns the ids of the rows it locked, which are the only rows the switch
  # may write after it: a row committed later can be held by a hosts save
  # waiting for the host lock this transaction holds. Nil when it locks none.
  defp carry_host(site, environment, opts) do
    if opts[:review] || site.delivery_mode == :dynamic || Site.local_delivery?(site) do
      rows = if opts[:review], do: reviewed_rows!(site, environment, opts), else: lock_environments(site.id, false)
      swap_hosts(rows, environment.id, opts[:review])
      Enum.map(rows, & &1.id)
    end
  end

  # Lifeline can discard the last attempt during the copy. A concurrent
  # stager can also make a cancelled job available again by id, but only
  # an explicit retry clears cancelled_at.
  defp lock_reviewed_job!(nil), do: :ok

  defp lock_reviewed_job!(id) do
    query =
      from(j in Oban.Job,
        where: j.id == ^id and j.state in @active_job_states and is_nil(j.cancelled_at),
        select: j.id,
        lock: "FOR UPDATE NOWAIT"
      )

    if is_nil(Repo.one(query, @public_opts)), do: Repo.rollback(:job_cancelled)
  end

  # A writer may be holding a conflicting lock. Translate that error only
  # while acquiring the guard, before the first write and inside the transaction.
  defp reviewed_rows!(site, environment, opts) do
    lock_reviewed_job!(opts[:review_job_id])
    site = lock_reviewed_site!(site.id)
    rows = lock_environments(site.id, true)
    Brando.Impact.Environments.guard_switch!(site, environment, creator_id(opts), opts[:review])
    rows
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: :lock_not_available} ->
          Repo.rollback(:review_busy)

        %{code: code} when code in [:undefined_table, :undefined_column, :invalid_schema_name] ->
          Repo.rollback(:stale_review)

        _ ->
          reraise error, __STACKTRACE__
      end
  end

  defp lock_environments(site_id, reviewed?) do
    # Every row of the site, in id order, before the host lock: the switch
    # then writes them all, and a hosts save holds its row before the lock.
    query = from candidate in Environment, where: candidate.site_id == ^site_id, order_by: candidate.id
    locked = if reviewed?, do: from(e in query, lock: "FOR UPDATE NOWAIT"), else: from(e in query, lock: "FOR UPDATE")
    Repo.all(locked, @public_opts)
  end

  defp swap_hosts(rows, id, review) do
    with %Environment{} = outgoing <- Enum.find(rows, &(&1.live and &1.id != id)),
         %Environment{} = incoming <- Enum.find(rows, &(&1.id == id)),
         false <- is_nil(outgoing.domain) and is_nil(incoming.domain) do
      # Taken here, as the trigger takes nothing for the release below: a
      # write binding the released domain would otherwise take the host lock
      # first and wait for this transaction at the unique index on `domain`
      if review, do: Registry.try_lock_hosts() || Repo.rollback(:review_busy), else: Registry.lock_hosts()

      # The unique index on `domain` and the trigger binding each host once
      # are not deferred: release the outgoing hosts first
      put_hosts(outgoing, nil, [])
      put_hosts(incoming, outgoing.domain, outgoing.redirect_hosts)
      put_hosts(outgoing, incoming.domain, incoming.redirect_hosts)
    end
  end

  defp site_environments(site_id, nil), do: from(candidate in Environment, where: candidate.site_id == ^site_id)
  defp site_environments(_site_id, ids), do: from(candidate in Environment, where: candidate.id in ^ids)

  defp put_hosts(%Environment{id: id}, domain, redirect_hosts) do
    from(environment in Environment, where: environment.id == ^id)
    |> Repo.update_all(
      [set: [domain: domain, redirect_hosts: redirect_hosts, updated_at: DateTime.utc_now()]],
      @public_opts
    )
  end

  defp archive_live_environment(site, next_live_environment_id) do
    previous_live =
      site
      |> Registry.list_environments()
      |> Enum.find(&(&1.live and &1.id != next_live_environment_id))

    case previous_live do
      nil ->
        {:ok, nil}

      environment ->
        prefix = Tenant.prefix(site, environment)
        archive_prefix = next_archive_prefix(prefix)

        case schema_cloner().clone_schema(prefix, archive_prefix) do
          :ok -> {:ok, archive_prefix}
          {:error, reason} -> {:error, {:archive_failed, reason}}
        end
    end
  end

  defp copy_under_lock(site, source, target, opts) do
    source_prefix = Tenant.prefix(site, source)
    target_prefix = Tenant.prefix(site, target)
    archive_prefix = next_archive_prefix(target_prefix)

    with true <- Schema.exists?(source_prefix),
         true <- Schema.exists?(target_prefix),
         :ok <- schema_cloner().clone_schema(target_prefix, archive_prefix),
         :ok <- replace_content(source_prefix, target_prefix, archive_prefix, opts) do
      log =
        log_operation!(site.id, :copy,
          source_environment_id: source.id,
          target_environment_id: target.id,
          creator_id: creator_id(opts),
          archive_schema: archive_prefix,
          note: opts[:note]
        )

      Cache.invalidate()
      announce(site.id)
      Brando.SSG.ContentChanges.touch_environment(target)
      # Its definitions and what was applied there are the source's now
      Brando.Content.Definitions.changed(target_prefix)
      prune_archives_under_lock(site, opts[:keep_archives] || @default_archive_keep)

      {:ok, %{archive_schema: archive_prefix, operation_log: log, target: target}}
    else
      false -> {:error, :source_or_target_schema_not_found}
      {:error, _reason} = error -> error
    end
  end

  # An editor's unsaved work on the old content must not be stored against the
  # new, whose IDs may be other entries'. The content gets its new name before
  # the old is dropped, so a write of that work finds one or the other, and
  # the old name again when it is still, or once more, the old content.
  defp replace_content(source_prefix, target_prefix, archive_prefix, opts) do
    {:ok, content_id} = Registry.content_id(target_prefix)
    :ok = Registry.put_content_id(target_prefix, Ecto.UUID.generate())

    result =
      with :ok <- Schema.drop(target_prefix),
           do: clone_with_recovery(source_prefix, target_prefix, archive_prefix, opts)

    case result do
      :ok -> :ok
      {:error, {:copy_failed, _reason, {:error, _not_recovered}}} -> result
      {:error, _reason} -> put_content_back(target_prefix, content_id, result)
    end
  end

  defp put_content_back(target_prefix, content_id, result) do
    :ok = Registry.put_content_id(target_prefix, content_id)
    result
  end

  # The copy's webhooks and notification routes are the source's: they are
  # paused, so a staging copy never calls production endpoints or channels
  # (they resume when it goes live). A copy whose webhooks or routes could
  # not be paused is undone like a failed copy.
  defp clone_with_recovery(source_prefix, target_prefix, archive_prefix, opts) do
    with :ok <- schema_cloner().clone_schema(source_prefix, target_prefix),
         :ok <- Brando.Webhooks.after_environment_copy(target_prefix, opts[:creator] || :system),
         :ok <- Brando.Notifications.Routing.after_environment_copy(target_prefix, opts[:creator] || :system) do
      :ok
    else
      {:error, copy_reason} ->
        Schema.drop(target_prefix)

        recovery = schema_cloner().clone_schema(archive_prefix, target_prefix)
        {:error, {:copy_failed, copy_reason, recovery}}
    end
  end

  # The hosts go first, on every node: a request that resolved one to the
  # environment once its schema is gone would fail on a missing table
  defp delete_under_lock(site, environment_id, opts) do
    with %Environment{live: false} = environment <- Registry.get_environment(environment_id),
         prefix = Tenant.prefix(site, environment),
         :ok <- release_hosts([environment]),
         :ok <- drop_or_rebind(environment, prefix),
         {:ok, deleted_environment} <- delete_registry_and_rows(environment, prefix) do
      # Its own asset set stays registered; the caches holding it as the
      # environment's go
      if environment.asset_set_id, do: Brando.Assets.SiteAssets.forget_environment(environment)

      log_operation!(site.id, :delete,
        creator_id: creator_id(opts),
        note: opts[:note] || "Deleted environment #{environment.key}"
      )

      {:ok, deleted_environment}
    else
      %Environment{live: true} -> {:error, :live_environment}
      nil -> {:error, :site_or_environment_not_found}
      {:error, _reason} = error -> error
    end
  end

  # The schema is still there, whole: the environment answers on its hosts
  # again. When they cannot be bound again, the error says so with the drop's.
  defp drop_or_rebind(environment, prefix) do
    case Schema.drop(prefix) do
      :ok ->
        :ok

      {:error, drop_reason} = error ->
        case rebind_hosts(environment) do
          :ok ->
            error

          {:error, reason} ->
            Logger.error("[Brando.Environments] Could not bind the hosts of #{environment.key} again: #{inspect(reason)}")

            {:error,
             {:schema_not_dropped, drop_reason, {:hosts_released, environment.domain, environment.redirect_hosts || []}}}
        end
    end
  end

  # As they were stored: without today's validation of a host, and with the
  # constraints that refuse one another environment took meanwhile
  defp rebind_hosts(%Environment{domain: nil, redirect_hosts: hosts}) when hosts in [nil, []], do: :ok

  defp rebind_hosts(environment) do
    %{environment | domain: nil, redirect_hosts: []}
    |> Changeset.change(domain: environment.domain, redirect_hosts: environment.redirect_hosts || [])
    |> Changeset.unique_constraint(:domain)
    |> Changeset.unique_constraint(:domain, name: :environments_domain_bound_once)
    |> Changeset.unique_constraint(:redirect_hosts, name: :environments_redirect_hosts_bound_once)
    |> Changeset.check_constraint(:redirect_hosts, name: :environments_redirect_hosts_need_domain)
    |> update_rescued()
    |> case do
      {:ok, _environment} ->
        refresh_registry_cache()

      {:error, %Changeset{errors: errors}} ->
        {:error, errors}

      {:error, _exception} = error ->
        error
    end
  end

  defp update_rescued(changeset) do
    Repo.update(changeset, @public_opts)
  rescue
    exception -> {:error, exception}
  end

  # Only this deletion takes the rows: the rollback and failure paths that remove
  # a registry row go on using `Registry.delete_environment/1` directly.
  defp delete_registry_and_rows(environment, prefix) do
    Repo.transaction(fn ->
      ScopedRows.delete([prefix])

      case Registry.delete_environment(environment) do
        {:ok, deleted_environment} -> deleted_environment
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # An archive taken before an upgrade migration that changes every
  # environment lacks what it added: those migrations are replayed in the
  # restored schema, and the result is compared with the live environment.
  # One that cannot be brought up to date is refused before anything is
  # created, or removed again (see `Brando.Environments.ArchiveUpgrade`).
  defp restore_archive(site, archive, opts) do
    case guarded(fn -> ArchiveUpgrade.plan(archive.schema) end) do
      {:ok, replays} -> restore_archive(site, archive, replays, opts)
      {:error, _reason} = error -> error
    end
  end

  defp restore_archive(site, archive, replays, opts) do
    attrs = %{
      name: "Rollback #{Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d %H:%M:%S")}",
      key: next_rollback_key(site),
      live: false
    }

    with {:ok, environment} <- Registry.create_environment(site, attrs) do
      prefix = Tenant.prefix(site, environment)

      guarded(fn -> restore_into(site, environment, prefix, archive, replays, opts) end)
      |> restored(site, environment, prefix)
    end
  end

  defp restored({:ok, environment}, site, _environment, prefix) do
    Cache.invalidate()
    announce(site.id)
    Brando.Content.Definitions.changed(prefix)
    {:ok, environment}
  end

  defp restored({:error, _reason} = error, _site, environment, prefix) do
    remove_restored(environment, prefix)
    error
  end

  # Every step once the environment exists. An error from any of them, or an
  # exception (see `guarded/1`), removes the environment again.
  defp restore_into(site, environment, prefix, archive, replays, opts) do
    with :ok <- step(schema_cloner().clone_schema(archive.schema, prefix), :archive_restore_failed),
         :ok <- step(ArchiveUpgrade.replay(replays, prefix), :archive_upgrade_failed),
         :ok <- step(migrator().migrate(site, environment), :migration_failed),
         :ok <- up_to_date(site, environment, prefix),
         # Restored as a new, non-live environment: its webhooks and
         # notification routes must not call the endpoints the live
         # environment calls, as after a copy
         :ok <- step(Brando.Webhooks.after_environment_copy(prefix, opts[:creator] || :system), :archive_restore_failed),
         :ok <-
           step(
             Brando.Notifications.Routing.after_environment_copy(prefix, opts[:creator] || :system),
             :archive_restore_failed
           ) do
      log_operation!(site.id, :rollback,
        target_environment_id: environment.id,
        creator_id: creator_id(opts),
        archive_schema: archive.schema,
        note: opts[:note]
      )

      {:ok, environment}
    end
  end

  defp step(:ok, _failure), do: :ok
  defp step({:ok, _result}, _failure), do: :ok
  defp step({:error, reason}, failure), do: {:error, {failure, reason}}

  # Compared with the live environment, the restored one must have
  # everything it has (see `ArchiveUpgrade.missing/2`). Without a live
  # environment there is nothing to compare with.
  defp up_to_date(site, environment, prefix) do
    reference = Enum.find(Registry.list_environments(site), &(&1.live and &1.id != environment.id))

    case reference && ArchiveUpgrade.missing(prefix, Tenant.prefix(site, reference)) do
      missing when missing in [nil, []] -> :ok
      missing -> {:error, {:archive_behind, {:structure, missing}}}
    end
  end

  # Turns an exception, throw or exit into an error, so the caller can undo
  # what was done and the admin can say what went wrong
  defp guarded(fun) do
    fun.()
  rescue
    exception ->
      Logger.error(
        "[Brando.Environments] Restoring an archive failed: " <> Exception.format(:error, exception, __STACKTRACE__)
      )

      {:error, {:archive_restore_failed, {:exception, Exception.message(exception)}}}
  catch
    kind, reason ->
      Logger.error(
        "[Brando.Environments] Restoring an archive failed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      {:error, {:archive_restore_failed, {kind, reason}}}
  end

  # Best effort: what cannot be removed is logged
  defp remove_restored(environment, prefix) do
    with {:error, reason} <- guarded(fn -> Schema.drop(prefix) end),
         do: Logger.error("[Brando.Environments] Could not drop #{prefix}: #{inspect(reason)}")

    with {:error, reason} <- guarded(fn -> Registry.delete_environment(environment) end),
         do: Logger.error("[Brando.Environments] Could not remove environment #{environment.key}: #{inspect(reason)}")
  end

  @doc false
  def with_site_lock(site, fun), do: Brando.Tenant.Lock.with(Brando.Tenant.Lock.environment_operation_key(site.id), fun)

  defp next_archive_prefix(base_prefix, offset \\ 0) do
    timestamp = DateTime.utc_now() |> DateTime.add(offset, :second) |> Calendar.strftime("%Y%m%d%H%M%S")
    candidate = archive_prefix(base_prefix, timestamp)

    if Schema.exists?(candidate),
      do: next_archive_prefix(base_prefix, offset + 1),
      else: candidate
  end

  @doc """
  The name of an archive of the schema `base_prefix` taken at `timestamp`
  (`YYYYMMDDhhmmss`): `<base_prefix>_archive_<timestamp>`, or, when that is
  longer than PostgreSQL's 63 bytes, the first 31 bytes of `base_prefix`,
  the timestamp and 8 hex characters of a hash of `base_prefix`.
  """
  @spec archive_prefix(String.t(), String.t()) :: String.t()
  def archive_prefix(base_prefix, timestamp) do
    full = "#{base_prefix}_archive_#{timestamp}"

    if byte_size(full) <= 63 do
      full
    else
      hash = :crypto.hash(:sha256, base_prefix) |> Base.encode16(case: :lower) |> binary_part(0, 8)
      truncated_base = binary_part(base_prefix, 0, 31)
      "#{truncated_base}_archive_#{timestamp}_#{hash}"
    end
  end

  defp archive_timestamp(schema) do
    case Regex.run(~r/_archive_(\d{14})(?:_[a-f0-9]{8})?$/, schema) do
      [_match, timestamp] -> timestamp
      _no_match -> ""
    end
  end

  defp archive_sort_key(archive) do
    {archive_timestamp(archive.schema), archive_created_at(archive.created_at), archive.schema}
  end

  defp archive_created_at(%DateTime{} = created_at),
    do: DateTime.to_unix(created_at, :microsecond)

  defp archive_created_at(_created_at), do: 0

  defp next_rollback_key(site, offset \\ 0) do
    seconds =
      Time.utc_now()
      |> Time.to_seconds_after_midnight()
      |> elem(0)
      |> Kernel.+(offset)
      |> rem(1_000_000)
      |> Integer.to_string()
      |> String.pad_leading(6, "0")

    key = "rollback-#{seconds}"

    if Registry.get_environment_by_key(site, key),
      do: next_rollback_key(site, offset + 1),
      else: key
  end

  defp creator_id(opts) do
    case opts[:creator] do
      %{id: id} -> id
      _ -> opts[:creator_id]
    end
  end

  defp compact_job_args(args) do
    Map.reject(args, fn {_key, value} -> is_nil(value) end)
  end

  defp create_schema_or_compensate(environment, prefix) do
    case Schema.create(prefix) do
      :ok ->
        :ok

      {:error, reason} ->
        Registry.delete_environment(environment)
        {:error, {:schema_creation_failed, reason}}
    end
  end

  # Callers that immediately copy another environment over this one would only
  # throw the cloned structure away, because copying drops the target schema.
  defp clone_structure_or_compensate(environment, prefix, opts) do
    if Keyword.get(opts, :clone_structure, true),
      do: do_clone_structure(environment, prefix),
      else: :ok
  end

  defp do_clone_structure(environment, prefix) do
    case structure_cloner().clone_structure(@public_prefix, prefix) do
      :ok ->
        # The structure brings public's table comments, not its rows: the
        # empty search index here was never rebuilt.
        Brando.Search.forget_rebuilt(prefix)

      {:error, reason} ->
        Schema.drop(prefix)
        Registry.delete_environment(environment)
        {:error, {:structure_clone_failed, reason}}
    end
  end

  # Last, once the schema is ready. A host bound meanwhile by another write
  # (the trigger on `environments` holds it once) undoes the create, and so
  # does a row deleted meanwhile.
  defp bind_or_compensate(environment, host_attrs, prefix, actor) do
    case bind_unless_deleted(environment, host_attrs, actor) do
      {:ok, environment} ->
        {:ok, environment}

      :deleted ->
        Schema.drop(prefix)
        {:error, :environment_not_found}

      {:error, changeset} ->
        Schema.drop(prefix)
        Registry.delete_environment(environment)
        {:error, changeset}
    end
  end

  defp bind_unless_deleted(environment, host_attrs, actor) do
    Registry.bind_hosts(environment, host_attrs, actor: actor)
  rescue
    Ecto.StaleEntryError -> :deleted
  end

  defp migrate_or_compensate(site, environment, prefix) do
    case migrate_quietly(site, environment) do
      {:ok, versions} ->
        {:ok, versions}

      {:error, reason} ->
        Schema.drop(prefix)
        Registry.delete_environment(environment)
        {:error, {:migration_failed, reason}}
    end
  end

  defp migrate_environments(environments) do
    Enum.reduce_while(environments, {:ok, []}, fn environment, {:ok, migrated} ->
      case migrate(environment) do
        {:ok, versions} -> {:cont, {:ok, [{environment, versions} | migrated]}}
        {:error, reason} -> {:halt, {:error, {environment, reason}}}
      end
    end)
    |> case do
      {:ok, migrated} -> {:ok, Enum.reverse(migrated)}
      error -> error
    end
  end

  # A create from the admin would otherwise log every statement of every
  # tenant migration at info. `mix brando.migrate --tenants` keeps its output.
  defp migrate_quietly(site, environment) do
    migrator = migrator()

    if Code.ensure_loaded?(migrator) and function_exported?(migrator, :migrate, 3),
      do: migrator.migrate(site, environment, log: :debug),
      else: migrator.migrate(site, environment)
  end

  defp migrator do
    Brando.config(:tenant_migrator) || Brando.Environments.Migrator
  end

  defp structure_cloner do
    Brando.config(:tenant_structure_cloner) || Brando.Environments.StructureCloner.Postgres
  end

  defp schema_cloner do
    Brando.config(:environment_schema_cloner) || PostgresSchemaCloner
  end

  defp log_operation!(site_id, operation, attrs) do
    attrs = attrs |> Map.new() |> Map.merge(%{site_id: site_id, operation: operation})

    %OperationLog{}
    |> OperationLog.changeset(attrs)
    |> Repo.insert!(@public_opts)
  end
end

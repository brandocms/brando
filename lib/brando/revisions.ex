defmodule Brando.Revisions do
  @moduledoc """
  Stores immutable snapshots for schemas using `Brando.Trait.Revisioned` and
  restores them through the same derived-state boundaries as ordinary updates.

  Revision capture is deliberately synchronous. A background job that only
  carries an entry id cannot know which saved state it was created for once a
  later save has committed.

  ## Old snapshots

  A revision is a `Brando.EntryDocument`: the entry's structs as they were when
  it was taken. A field added to the schema since (a block's `module_version` or
  `sync_uid`, say) is not a key at all, not `nil`. Dot access on it raises
  `KeyError`, and a struct pattern naming it does not match. Read fields of
  revisions with `Map.get/2`, as `Brando.Content.BlockIdentity` does. Restoring
  one leaves such a field as the entry has it.
  """

  use Brando.Query
  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator

  import Ecto.Query

  alias Brando.Activity
  alias Brando.Authorization.Catalog
  alias Brando.Cache
  alias Brando.Content
  alias Brando.Content.BlockIdentity
  alias Brando.Content.BlockReferences
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.EditSession.Replaced
  alias Brando.EntryDocument
  alias Brando.Query
  alias Brando.Repo
  alias Brando.Revisions.Revision
  alias Brando.Tracing
  alias Brando.Utils
  alias BrandoAdmin.Components.Form.LockedFields

  require Logger

  @type changeset :: Ecto.Changeset.t()
  @type revision :: Brando.Revisions.Revision.t()
  @type revision_active :: boolean
  @type user :: Brando.Users.User.t() | :system

  @metadata_fields [
    :active,
    :creator_id,
    :description,
    :entry_id,
    :entry_type,
    :inserted_at,
    :metadata,
    :protected,
    :revision,
    :scheduled,
    :schema_version,
    :updated_at
  ]

  query :list, Revision do
    fn query -> from(q in query) end
  end

  filters Revision do
    fn
      {:entry_id, entry_id}, query ->
        from q in query, where: q.entry_id == ^entry_id

      {:entry_type, entry_type}, query when is_binary(entry_type) ->
        entry_type = entry_type |> List.wrap() |> Module.concat() |> to_string()
        from q in query, where: q.entry_type == ^entry_type

      {:entry_type, entry_type}, query when is_atom(entry_type) ->
        entry_type = to_string(entry_type)
        from q in query, where: q.entry_type == ^entry_type

      {:revision, revision}, query ->
        from q in query, where: q.revision == ^revision

      {:active, active}, query ->
        from q in query, where: q.active == ^active
    end
  end

  @doc "Revision numbers and scheduling flags for the comparison selectors, without snapshots or creator data."
  def comparison_options(schema, entry_id) do
    type = to_string(schema)
    id = normalize_entry_id(entry_id)

    Revision
    |> where([r], r.entry_type == ^type and r.entry_id == ^id)
    |> order_by([r], desc: r.revision)
    |> select([r], map(r, [:revision, :scheduled]))
    |> Brando.Authorization.Boundary.subject_query(schema, id)
    |> Repo.all()
  end

  @doc """
  List revision metadata without loading snapshot blobs.

  Results are newest first. `:limit` defaults to 50 and is capped at 200;
  `:offset` defaults to zero.
  """
  @spec list_revision_metadata(module(), integer() | binary(), keyword()) :: {:ok, [revision()]}
  def list_revision_metadata(entry_type, entry_id, opts \\ []) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)
    limit = opts |> Keyword.get(:limit, 50) |> min(200) |> max(1)
    offset = opts |> Keyword.get(:offset, 0) |> max(0)

    revisions =
      Revision
      |> where([r], r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id)
      |> order_by([r], desc: r.revision)
      |> limit(^limit)
      |> offset(^offset)
      |> select([r], struct(r, ^@metadata_fields))
      |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id)
      |> preload(creator: :avatar)
      |> Repo.all()

    {:ok, revisions}
  end

  @doc """
  Create an immutable snapshot from the supplied entry state.

  Loaded associations are preserved exactly as supplied. Missing associations
  are preloaded without reloading scalar fields, which allows callers to store
  a validated, unsaved form state intentionally. The optional check runs
  under the entry lock before writing anything.
  """
  @spec create_revision(map(), user(), revision_active(), (-> boolean())) :: {:ok, revision()} | {:error, term()}
  def create_revision(entry, user, set_active \\ true, current? \\ fn -> true end)

  @decorate span("brando.revisions.create", schema: :entry_type, entry_id: :entry_id, revision_active: :set_active)
  def create_revision(%{__struct__: entry_type, id: entry_id} = entry, user, set_active, current?)
      when not is_nil(entry_id) do
    insert_revision(entry, user, set_active, current?, fn ->
      Repo.preload(entry, Brando.Blueprint.preloads_for(entry_type))
    end)
  end

  def create_revision(%{id: nil}, _user, _set_active, _current?), do: {:error, {:entry, :not_persisted}}

  # `snapshot` gives, under the entry's lock, what to store
  defp insert_revision(%{__struct__: entry_type, id: entry_id}, user, set_active, current?, snapshot) do
    entry_type_binary = to_string(entry_type)

    Repo.transaction(fn ->
      lock_entry!(entry_type, entry_id)
      unless current?.(), do: Repo.rollback(:stale_review)

      if set_active do
        deactivate_all_revisions(entry_type_binary, entry_id)
      end

      attrs = %{
        active: set_active,
        creator_id: user_id(user),
        encoded_entry: EntryDocument.store(snapshot.()),
        entry_id: entry_id,
        entry_type: entry_type_binary,
        metadata: %{},
        protected: false,
        revision: next_revision(entry_type_binary, entry_id),
        scheduled: false,
        schema_version: Brando.Blueprint.Snapshot.get_current_version(entry_type)
      }

      case Repo.insert(Revision.changeset(%Revision{}, attrs)) do
        {:ok, revision} -> revision
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  `create_revision/3` for many stored entries at once, with `description`
  on each: the same revisions, written in a few queries. Returns
  `{:ok, %{{entry_type, entry_id} => revision_number}}`.
  """
  @spec create_revisions([map()], user(), revision_active(), String.t() | nil) ::
          {:ok, %{{module(), integer()} => integer()}} | {:error, term()}
  def create_revisions(entries, user, set_active, description \\ nil) do
    Repo.transaction(fn ->
      entries
      |> Enum.group_by(& &1.__struct__)
      |> Enum.flat_map(fn {entry_type, entries} ->
        insert_revisions(entry_type, entries, user, set_active, description)
      end)
      |> Map.new()
    end)
  end

  defp insert_revisions(entry_type, entries, user, set_active, description) do
    entry_type_binary = to_string(entry_type)
    ids = entries |> Enum.map(& &1.id) |> Enum.uniq()
    locked = from(e in entry_type, where: e.id in ^ids, order_by: e.id, select: e.id, lock: "FOR UPDATE")
    if length(Repo.all(locked)) != length(ids), do: Repo.rollback({:entry, :not_found})

    if set_active do
      from(r in Revision, where: r.active == true and r.entry_type == ^entry_type_binary and r.entry_id in ^ids)
      |> Repo.update_all(set: [active: false])
    end

    last =
      from(r in Revision,
        where: r.entry_type == ^entry_type_binary and r.entry_id in ^ids,
        group_by: r.entry_id,
        select: {r.entry_id, max(r.revision)}
      )
      |> Repo.all()
      |> Map.new()

    now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
    version = Brando.Blueprint.Snapshot.get_current_version(entry_type)

    entries = Repo.preload(entries, Brando.Blueprint.preloads_for(entry_type))

    rows =
      for {entry, encoded} <- Enum.zip(entries, EntryDocument.store(entries)) do
        %{
          active: set_active,
          creator_id: user_id(user),
          description: description,
          encoded_entry: encoded,
          entry_id: entry.id,
          entry_type: entry_type_binary,
          metadata: %{},
          protected: false,
          revision: if(revision = last[entry.id], do: revision + 1, else: 0),
          scheduled: false,
          schema_version: version,
          inserted_at: now,
          updated_at: now
        }
      end

    Repo.insert_all(Revision, rows)
    Enum.map(rows, &{{entry_type, &1.entry_id}, &1.revision})
  end

  @doc "Set the human-readable description for a revision."
  def describe_revision(entry_type, entry_id, revision_number, description) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)
    revision_number = normalize_revision_number(revision_number)

    from(r in Revision,
      where:
        r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id and
          r.revision == ^revision_number,
      update: [set: [description: ^description]]
    )
    |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id, :update)
    |> Repo.update_all([])
  end

  @doc "Mark or unmark a revision as protected."
  def protect_revision(entry_type, entry_id, revision_number, protect, actor) when is_boolean(protect) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)
    revision_number = normalize_revision_number(revision_number)

    if_authorized(actor, :update, entry_type, entry_id, fn ->
      from(r in Revision,
        where:
          r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id and
            r.revision == ^revision_number,
        update: [set: [protected: ^protect]]
      )
      |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id, :update)
      |> Repo.update_all([])
    end)
  end

  # A refusal changes nothing, as a revision that doesn't qualify does.
  defp if_authorized(actor, action, entry_type, entry_id, fun) do
    alias Brando.Authorization.Boundary

    case Boundary.authorize_record(actor, action, entry_type, entry_id) do
      :ok -> fun.()
      {:error, _} -> {0, nil}
    end
  end

  @doc "Mark a revision as having a pending publishing job."
  def mark_revision_scheduled(entry_type, entry_id, revision_number, true) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)
    revision_number = normalize_revision_number(revision_number)

    from(r in Revision,
      where:
        r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id and
          r.revision == ^revision_number and r.active == false,
      update: [set: [scheduled: true]]
    )
    |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id, schedule_action(entry_type))
    |> Repo.update_all([])
  end

  def mark_revision_scheduled(entry_type, entry_id, revision_number, scheduled) when is_boolean(scheduled) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)
    revision_number = normalize_revision_number(revision_number)

    from(r in Revision,
      where:
        r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id and
          r.revision == ^revision_number,
      update: [set: [scheduled: ^scheduled]]
    )
    |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id, schedule_action(entry_type))
    |> Repo.update_all([])
  end

  defp schedule_action(entry_type), do: Catalog.action_for(:schedule, Catalog.schema(entry_type))

  @doc """
  Create an inactive revision by applying params to a historical snapshot. What
  that says nothing of, the new one doesn't either, unless the params change it.
  """
  def create_from_base_revision(entry_schema, base_revision_version, entry_id, entry_params, user) do
    with {:ok, {_revision, document}} <- get_document(entry_schema, entry_id, base_revision_version),
         base = EntryDocument.with_references(document),
         held = Map.filter(base, fn {key, _value} -> EntryDocument.held?(base, key) end),
         changeset =
           entry_schema
           |> EntryCodec.blank()
           |> Map.merge(held)
           |> entry_schema.changeset(entry_params, user, nil, cast_blocks: true),
         :ok <- Brando.Authorization.Boundary.change(user, :update, changeset),
         {:ok, updated_entry} <- Ecto.Changeset.apply_action(changeset, :update) do
      revised = Map.take(updated_entry, Map.keys(held) ++ Map.keys(changeset.changes))
      insert_revision(revised, user, false, fn -> true end, fn -> EntryDocument.with_references(revised) end)
    end
  end

  @doc "Purge inactive, unprotected, unscheduled revisions older than 30 days."
  def purge_revisions do
    from(r in Revision,
      where:
        fragment("? < current_timestamp - interval '30 day'", r.inserted_at) and
          r.protected == false and r.scheduled == false and r.active == false
    )
    |> Repo.delete_all()
  end

  @doc "Purge inactive, unprotected, unscheduled revisions for an entry."
  def purge_revisions(entry_type, entry_id, actor) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)

    if_authorized(actor, :delete, entry_type, entry_id, fn ->
      from(r in Revision,
        where:
          r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id and
            r.protected == false and r.scheduled == false and r.active == false
      )
      |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id, :delete)
      |> Repo.delete_all()
    end)
  end

  @doc "Delete one inactive, unprotected, unscheduled revision."
  def delete_revision(entry_type, entry_id, revision_number, actor) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)
    revision_number = normalize_revision_number(revision_number)

    if_authorized(actor, :delete, entry_type, entry_id, fn ->
      from(r in Revision,
        where:
          r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id and
            r.revision == ^revision_number and r.active == false and
            r.protected == false and r.scheduled == false
      )
      |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id, :delete)
      |> Repo.delete_all()
    end)
  end

  @doc """
  Drops the schedule of `revision`, which scheduled publishing refused to
  publish because the entry was in the trash (`{:error, :in_trash}` from
  `set_entry_to_revision/5`), and notes it in Activity. Done under the
  entry's lock and only while `still_current?.()` (the refused job is still
  the revision's schedule): a new schedule made in between is left alone. A
  restore in between changes nothing: the revision was refused, and without
  this its schedule would have no job.
  """
  def drop_schedule_in_trash(entry_schema, entry_id, revision_number, user, still_current?) do
    drop_refused_schedule(entry_schema, entry_id, revision_number, still_current?, fn entry ->
      Activity.scheduled_revision_in_trash(entry, user, revision_number)
    end)
  end

  @doc """
  Drops the schedule of `revision`, which scheduled publishing refused to
  publish because it no longer validates (`{:error, changeset}` from
  `set_entry_to_revision/5`), and notes it in Activity with the `fields`
  that refused it. Locked and checked like `drop_schedule_in_trash/5`.
  """
  def drop_invalid_schedule(entry_schema, entry_id, revision_number, user, fields, still_current?) do
    drop_refused_schedule(entry_schema, entry_id, revision_number, still_current?, fn entry ->
      Activity.scheduled_revision_invalid(entry, user, revision_number, fields)
    end)
  end

  @doc """
  Drops the schedule of `revision`, which scheduled publishing refused to
  publish because it would bring back a block of a module in the trash
  (`{:error, {:module_in_trash, refusal}}` from `set_entry_to_revision/5`),
  and notes in Activity the module and the block `refusal` names. Locked
  and checked like `drop_schedule_in_trash/5`.
  """
  def drop_schedule_with_trashed_module(entry_schema, entry_id, revision_number, user, refusal, still_current?) do
    drop_refused_schedule(entry_schema, entry_id, revision_number, still_current?, fn entry ->
      Activity.scheduled_revision_module_in_trash(entry, user, revision_number, refusal)
    end)
  end

  @doc """
  Drops the schedule of `revision`, whose publishing failed for the last
  time, so the revision can be purged again. Locked and checked like
  `drop_schedule_in_trash/5`; Activity notes nothing.
  """
  def release_schedule(entry_schema, entry_id, revision_number, still_current?),
    do: drop_refused_schedule(entry_schema, entry_id, revision_number, still_current?, fn _entry -> :ok end)

  defp drop_refused_schedule(entry_schema, entry_id, revision_number, still_current?, note) do
    Repo.transaction(fn ->
      lock_entry!(entry_schema, entry_id)

      if still_current?.() do
        entry = Repo.get!(entry_schema, entry_id)
        mark_revision_scheduled(entry_schema, entry_id, revision_number, false)
        note.(entry)
      end
    end)

    :ok
  end

  @doc "Delete all revision history for a permanently deleted entry."
  def delete_entry_revisions(entry_type, entry_id) do
    entry_id = normalize_entry_id(entry_id)
    Brando.Publisher.cancel_revision_jobs(entry_type, entry_id)
    entry_type_binary = to_string(entry_type)

    from(r in Revision, where: r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id)
    |> Repo.delete_all()
  end

  @doc "Get and decode the newest revision for an entry."
  def get_last_revision(entry_type, entry_id) do
    entry_type
    |> revision_query(entry_id)
    |> order_by([r], desc: r.revision)
    |> limit(1)
    |> fetch_and_decode()
    |> referred()
  end

  @doc "Get and decode the active revision for an entry."
  def get_active_revision(entry_type, entry_id), do: entry_type |> get_document(entry_id, :active) |> referred()

  @doc """
  Restore an entry to a revision.

  The restore is transactional, includes block associations, refreshes the
  content identifier, and atomically moves the active marker. Pass
  `publish?: true` when a scheduled job executes to force published status and
  the current publication timestamp; it returns `{:error, :in_trash}`, changing
  nothing, for an entry in the trash. A restore never moves the entry into or
  out of the trash. For anyone but a superuser, the fields a form locks keep
  their value (`restore_params/4`); pass `form:` for the form restoring it.
  Activity names those the revision has another value for (`not_restored/3`).

  `still_current?:`, a function asked once the entry is locked, says whether
  the restore still stands: a scheduled activation passes whether its job is
  still the revision's schedule. When it answers false the restore changes
  nothing and returns `{:error, :replaced}`.

  `copy:` is the working copy that is open where the revision is activated, as a
  draft names it (`BrandoAdmin.Components.Form.SharedText.shown_copy/1`). The restore
  ends it (`Brando.Drafts.end_copy/1`), and drops what the revision replaces in the
  entry's edit session (`Brando.EditSession.Replaced`). For one that is over already it
  changes nothing and returns `{:error, :copy_over}`.
  """
  @decorate span("brando.revisions.restore", schema: :entry_schema, entry_id: :entry_id, revision: :revision_number)
  def set_entry_to_revision(entry_schema, entry_id, revision_number, user, opts \\ []) do
    Tracing.set_attributes(%{"brando.publish": Keyword.get(opts, :publish?, false)})

    Brando.Authorization.Boundary.run(user, Catalog.action_for(:restore, entry_schema), entry_schema, fn user ->
      do_set_entry_to_revision(entry_schema, entry_id, revision_number, user, opts)
    end)
  end

  defp do_set_entry_to_revision(entry_schema, entry_id, revision_number, user, opts) do
    entry_id = normalize_entry_id(entry_id)
    revision_number = normalize_revision_number(revision_number)

    restore_entry(entry_schema, entry_id, user, opts, fn ->
      revision = lock_revision!(entry_schema, entry_id, revision_number)
      {decode_revision!(revision, entry_schema), revision}
    end)
  end

  @doc """
  Restore an entry to `snapshot`, a copy of it kept outside the revisions
  (`Brando.Content.Proposals.Baseline`): `Brando.EntryDocument.decode/3` gives it.

  It is put back exactly or not at all. When the entry would come out holding
  something else, `{:error, {:not_put_back, fields}}` names what: an address
  another entry has taken since, a reference to a record that is gone. One
  exception: a date that has passed leaves the entry as its job would have. One
  that comes back past its expiry is disabled, and a pending one past its
  publishing date is published.

  As `set_entry_to_revision/5`, except that:

    * a field or an association the snapshot does not hold keeps what the entry
      has now, and so does a row or a field that is no different, however old its
      value: a colour that is not valid stays as it is stored;
    * the dates of `Brando.Trait.ScheduledPublishing` come back too, and none is
      set for publishing. Only a publishing date to come takes the permission to
      schedule;
    * a block whose row is gone comes back as a new row, under its uid;
    * its blocks keep the module version they had, instead of being synced to
      their modules;
    * the fields a form locks are restored for anyone: the caller checks that
      `user` may change them. A superuser's own fields refuse anyone else;
    * the history gets a new, active revision of the restored entry, when its
      schema uses `Brando.Trait.Revisioned`.

  Inside a `Brando.Repo.transaction/2`, editors and listings learn of it once
  that commits.
  """
  @spec set_entry_to_snapshot(module(), integer(), struct(), user()) :: {:ok, struct()} | {:error, term()}
  def set_entry_to_snapshot(entry_schema, entry_id, snapshot, user) do
    Brando.Authorization.Boundary.run(user, Catalog.action_for(:restore, entry_schema), entry_schema, fn user ->
      restore_entry(entry_schema, entry_id, user, [], fn -> {snapshot, nil} end)
    end)
  end

  # `fetch` gives, under the entry's lock, the entry to restore and the
  # revision that holds it, or nil for one the revisions do not hold.
  defp restore_entry(entry_schema, entry_id, user, opts, fetch) do
    publish? = Keyword.get(opts, :publish?, false)

    result =
      Repo.transaction(fn ->
        lock_for_restore!(entry_schema, entry_id, opts)
        end_copy!(opts[:copy])

        {target_entry, revision} = fetch.()

        current_entry = load_for_restore(entry_schema, entry_id)
        # The entry is compared with this once it is put back, so it is loaded as
        # it is then: the preloads name lists of its rows that no save writes.
        before = if is_nil(revision), do: EntryDocument.complete(Repo.get!(entry_schema, entry_id))
        target_entry = prepare_target(target_entry, current_entry, revision)

        # An entry in the trash is not published (the scheduled revision's
        # job is cancelled). Read under the lock, so trashing can't slip in.
        if publish? and Map.get(current_entry, :deleted_at), do: Repo.rollback(:in_trash)

        guard_trashed_modules!(target_entry, current_entry)
        if revision, do: cancel_pending_activation!(entry_schema, entry_id, revision, publish?, user)

        current_entry =
          if restore_missing_block_links!(entry_schema, target_entry),
            do: load_for_restore(entry_schema, entry_id),
            else: current_entry

        {restore_params, not_restored} =
          if revision,
            do:
              {prepare_restore_params(target_entry, current_entry, publish?, user, opts[:form]),
               locked_differences(target_entry, current_entry, user, opts[:form])},
            else: {prepare_snapshot_params(target_entry, current_entry), []}

        cast_opts = [cast_blocks: true, restore_revision: true, keep_dates: is_nil(revision)]

        changeset =
          current_entry
          |> entry_schema.changeset(restore_params, user, nil, cast_opts)
          |> keep_block_identity(entry_schema, current_entry, target_entry)
          |> Brando.Trait.run_trait_before_save_callbacks(entry_schema, user)
          |> Content.Blocks.clear_restored_fields()

        Content.Blocks.lock_written_blocks(changeset)

        with :ok <- Brando.Authorization.Boundary.change(user, :update, without_past_date(changeset, revision)),
             {:ok, updated_entry} <- Query.update(changeset),
             {:ok, updated_entry} <- settle_blocks(entry_schema, updated_entry, target_entry, revision),
             {:ok, updated_entry} <- recompute_derived(updated_entry),
             :ok <- check_put_back(target_entry, before, revision),
             {:ok, identifier_result} <- Content.update_identifier(entry_schema, updated_entry),
             {:ok, _} <- Brando.Publisher.schedule_publishing(updated_entry, changeset, user) do
          Content.RenderState.saved(updated_entry, changeset)
          activate_restored!(updated_entry, revision, changeset, user, publish?: publish?, not_restored: not_restored)

          %{
            changeset: changeset,
            entry: updated_entry,
            identifier_id: identifier_id(identifier_result),
            copy: replaces(opts[:copy], updated_entry, target_entry, restore_params, user)
          }
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, %{changeset: changeset, entry: entry, identifier_id: identifier_id, copy: copy}} ->
        # Restoring writes past the context mutations, which queue this for
        # ordinary saves.
        Brando.Translations.source_saved(entry)
        Content.Blocks.enqueue_entry_cascade(entry_schema, entry, identifier_id)
        Content.Blocks.enqueue_entry_for_render(%{schema: to_string(entry_schema), entry_id: entry.id})
        Cache.Query.evict({:ok, entry})
        Brando.MarkdownSources.Publication.entry_saved(entry, user)
        announce_restored(entry_schema, entry, changeset, user, copy)
        {:ok, entry}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp end_copy!(nil), do: :ok
  defp end_copy!(copy), do: with({:error, over} <- Drafts.end_copy(copy), do: Repo.rollback(over))

  # For the entry's session, which knows what the copy's editor had seen there
  defp replaces(nil, _entry, _revision, _params, _user), do: nil

  defp replaces(%{owner_id: owner, copy_id: id}, entry, revision, params, user),
    do: {EditSession.copy_ref(entry, owner, id), &Replaced.by(&1.seen, revision, params, user)}

  # The page tree before the page, as a save and a delete take them: a restore
  # can put the page back under another. Then the entry, and a scheduled restore
  # asks whether it still stands.
  defp lock_for_restore!(entry_schema, entry_id, opts) do
    if entry_schema == Brando.Pages.Page, do: Brando.Pages.lock_page_tree()
    lock_entry!(entry_schema, entry_id)
    unless Keyword.get(opts, :still_current?, fn -> true end).(), do: Repo.rollback(:replaced)
  end

  # A caller's transaction can still roll the restore back (undoing a proposal
  # restores several entries in one): nobody hears of it before it commits.
  defp announce_restored(entry_schema, entry, changeset, user, copy) do
    Repo.after_commit(
      Brando.Tenant.capture_context(fn ->
        # What a working copy replaced goes before a callback can fail: the copy is over
        if copy, do: EditSession.sync_saved(entry, copy)
        Brando.Blueprint.AfterSave.run(entry_schema, entry, changeset, user)
        broadcast_restored(entry_schema, entry)
        # Whoever has the entry open moves onto the restored rows, keeping
        # their unsaved work: the revisions drawer, a scheduled activation.
        EditSession.sync_saved(entry, copy)
      end)
    )
  end

  # Makes the restored revision the active one, or a new one of a snapshot
  defp activate_restored!(%entry_schema{} = entry, revision, changeset, user, opts) do
    replaced = active_revision_number(to_string(entry_schema), entry.id)

    cond do
      revision ->
        deactivate_all_revisions(to_string(entry_schema), entry.id)
        activate_revision!(revision)
        Activity.revision_restored(entry, user, revision.revision, replaced, opts)

      entry_schema.has_trait(Brando.Trait.Revisioned) ->
        {:ok, created} = create_revision(entry, user)
        Activity.revision_restored(entry, user, created.revision, replaced)

      true ->
        Activity.saved(changeset, entry, user)
    end
  end

  # As deep as a document: with the rows of its rows, which are cast too
  defp load_for_restore(entry_schema, entry_id), do: entry_schema |> Repo.get!(entry_id) |> preload_for_restore()

  defp preload_for_restore(%entry_schema{} = entry),
    do: entry |> Repo.preload(Brando.Blueprint.preloads_for(entry_schema)) |> EntryCodec.preload()

  # What a snapshot's restore is authorized for. A save that publishes stamps an
  # entry without a date once it is authorized, so taking the stamp away again is
  # no scheduling either: only a date to come is.
  defp without_past_date(%{changes: %{publish_at: date}} = changeset, nil) do
    if date && DateTime.after?(date, DateTime.utc_now()),
      do: changeset,
      else: Ecto.Changeset.delete_change(changeset, :publish_at)
  end

  defp without_past_date(changeset, _revision), do: changeset

  # What a snapshot holds is there now, and the rest is as it was, or nothing is
  # restored. On the way it can become something else: an address that is taken
  # gets a number, and a reference that is gone keeps the one the entry has.
  defp check_put_back(%entry_schema{id: id} = snapshot, before, nil) do
    case EntryDocument.unexpected(Repo.get!(entry_schema, id), snapshot, before) do
      [] -> :ok
      fields -> {:error, {:not_put_back, fields}}
    end
  end

  defp check_put_back(_target_entry, _before, _revision), do: :ok

  defp prepare_target(snapshot, current_entry, nil),
    do: snapshot |> unlink_gone_blocks() |> expire(current_entry) |> publish_due(current_entry)

  defp prepare_target(%entry_schema{} = target_entry, current_entry, _revision),
    do: clear_invalid_colors(target_entry, entry_schema, current_entry.id)

  # The job that ends an entry at its expiry leaves a draft alone. Published
  # again after it, the entry would stay online.
  defp expire(snapshot, current_entry) do
    with true <- is_map_key(snapshot, :status) or is_map_key(snapshot, :unpublish_at),
         %{status: status, unpublish_at: %DateTime{} = expiry} when status in [:published, :pending] <-
           Map.merge(current_entry, snapshot),
         false <- DateTime.after?(expiry, DateTime.utc_now()) do
      Map.put(snapshot, :status, Brando.Publisher.unpublish_status())
    else
      _ -> snapshot
    end
  end

  # Nor does the job that publishes a pending entry at its date touch one that is
  # not pending then. Pending again after it, the entry would stay offline.
  defp publish_due(snapshot, current_entry) do
    with true <- is_map_key(snapshot, :status) or is_map_key(snapshot, :publish_at),
         %{status: :pending, publish_at: %DateTime{} = date} <- Map.merge(current_entry, snapshot),
         false <- DateTime.after?(date, DateTime.utc_now()) do
      Map.put(snapshot, :status, :published)
    else
      _ -> snapshot
    end
  end

  # A block of a module in the trash that the entry does not hold now does
  # not come back (`Content.Blocks.guard_written_modules/2`). Checked
  # against the entry before the restore reattaches the detached blocks it
  # puts back, after which they would count as held.
  defp guard_trashed_modules!(target_entry, current_entry) do
    case Content.Blocks.guard_written_modules(target_entry, Content.Blocks.held_module_blocks(current_entry)) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # The blocks a revision restores are at their modules as they are now, or
  # behind them; none shows a revision's old settings while it counts as
  # current. A snapshot's are put back at the version they had, also one
  # behind its module. The entry comes back as stored, for whoever has it open.
  defp settle_blocks(entry_schema, entry, target_entry, nil) do
    restore_module_versions(index_blocks(entry_schema, entry), index_blocks(entry_schema, target_entry))
    {:ok, load_for_restore(entry_schema, entry.id)}
  end

  defp settle_blocks(entry_schema, entry, target_entry, _revision) do
    settled = Content.Blocks.sync_restored_blocks(entry, target_entry)
    {:ok, if(settled == [], do: entry, else: load_for_restore(entry_schema, entry.id))}
  end

  defp index_blocks(entry_schema, entry) do
    if function_exported?(entry_schema, :__blocks_fields__, 0),
      do:
        entry_schema.__blocks_fields__()
        |> Enum.flat_map(&List.wrap(Map.get(entry, :"entry_#{&1.name}")))
        |> BlockIdentity.index(),
      else: %{}
  end

  defp restore_module_versions(blocks, restored) do
    changed =
      for {uid, %{id: id, module_version: current}} <- blocks,
          %{module_version: version} when version != current <- [restored[uid]],
          do: {version, id}

    for {version, ids} <- Enum.group_by(changed, &elem(&1, 0), &elem(&1, 1)),
        do: Repo.update_all(from(b in Content.Block, where: b.id in ^ids), set: [module_version: version])
  end

  # A page's trail is computed from its parents, not content of the revision:
  # the one the revision holds may name a parent's old title. Matched by name:
  # a struct pattern would make this module depend on the page blueprint at
  # compile time.
  defp recompute_derived(%{__struct__: Brando.Pages.Page} = page), do: Brando.Pages.restored(page)
  defp recompute_derived(entry), do: {:ok, entry}

  # A colour stored before values were checked would refuse the restore: it
  # comes back empty instead (`Brando.Color.clear_invalid/1`), and the
  # revisions drawer says so.
  defp clear_invalid_colors(entry, entry_schema, entry_id) do
    case Brando.Color.clear_invalid(entry) do
      {entry, []} ->
        entry

      {entry, cleared} ->
        Logger.warning(
          "Restoring a revision of #{inspect(entry_schema)} #{entry_id} left colours that are not colours empty: " <>
            Enum.join(cleared, ", ")
        )

        entry
    end
  end

  @doc """
  Get and decode a numbered revision: `{:ok, {revision, {number, entry}}}`, `:error`
  when there is none, or `{:error, {:revision, reason}}` when it cannot be read
  (`Brando.EntryDocument.decode/3`).

  The entry is as it was, without the keys its schema has got since. The records
  it refers to are as they are now (`Brando.EntryDocument.with_references/1`).
  """
  def get_revision(entry_type, entry_id, revision_number),
    do: entry_type |> get_document(entry_id, revision_number) |> referred()

  @doc """
  The document a numbered revision holds, or the `:active` one, without the
  records it refers to: `{:ok, {revision, document}}`, or as `get_revision/3`.
  """
  @spec get_document(module(), term(), :active | integer() | binary()) ::
          {:ok, {revision(), struct()}} | :error | {:error, {:revision, term()}}
  def get_document(entry_type, entry_id, :active) do
    entry_type |> revision_query(entry_id) |> where([r], r.active == true) |> limit(1) |> fetch_and_decode()
  end

  def get_document(entry_type, entry_id, revision_number) do
    revision_number = normalize_revision_number(revision_number)

    entry_type
    |> revision_query(entry_id)
    |> where([r], r.revision == ^revision_number)
    |> limit(1)
    |> fetch_and_decode()
  end

  @doc """
  Why a stored revision cannot be read, for its editor: the `reason` of
  `{:error, {:revision, reason}}`.
  """
  @spec unreadable_message(EntryDocument.problem()) :: String.t()
  def unreadable_message({:newer_format, _version}),
    do: gettext("A newer release of Brando stored this revision, and this one cannot read it. It has not been changed.")

  def unreadable_message(:foreign),
    do:
      gettext(
        "This revision was imported from another installation and names something this one lacks. It cannot be read."
      )

  def unreadable_message(_reason), do: gettext("The stored content of this revision is damaged and cannot be read.")

  defp referred({:ok, {revision, document}}),
    do: {:ok, {revision, {revision.revision, EntryDocument.with_references(document)}}}

  defp referred(error), do: error

  # Dropping a schedule takes the right to schedule. A revision without one takes
  # what a save does.
  defp cancel_pending_activation!(_entry_schema, _entry_id, _revision, true, _user), do: :ok

  defp cancel_pending_activation!(entry_schema, entry_id, %{revision: number, scheduled: scheduled?}, false, user) do
    if scheduled? or Brando.Publisher.revision_job?(entry_schema, entry_id, number) do
      case Brando.Publisher.cancel_scheduled_revision(entry_schema, entry_id, number, user) do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  @doc """
  The params that restore `revision_entry`, a decoded revision, onto
  `current_entry`, the entry as it is now: its fields and associations,
  without render output, and without moving the entry into or out of the
  trash (see `set_entry_to_revision/5`, which uses the same rule). For a
  `user` who is not a superuser, the fields only a superuser sets
  (`Brando.Authorization.Catalog.superuser_only_fields/1`, a fragment's
  `wrapper`) and those a form locks (`form`, or any of the schema's that none
  offers unlocked: `LockedFields.held_keys/2`) stay as the entry has them now,
  and a row's are as a save by `user` gives them (`LockedFields.hold_rows/5`).

  What stays as the entry has it is no key in them: a working copy asks them what
  it replaces of others' unsaved work (`Brando.EntryDocument.says?/2`).
  """
  @spec restore_params(struct(), struct(), term(), struct() | nil) :: map()
  def restore_params(revision_entry, current_entry, user, form \\ nil),
    do: prepare_restore_params(revision_entry, current_entry, false, user, form)

  @doc """
  What restoring `revision_entry`, a decoded revision, leaves as the entry has it
  though the revision has another value, because it is locked for `user`: fields,
  and inputs in its rows as `"items.link"`. A superuser gets all of them back.
  """
  @spec not_restored(struct(), term(), struct() | nil) :: [String.t()]
  def not_restored(%entry_schema{id: id} = revision_entry, user, form \\ nil) do
    case not superuser?(user) && Repo.get(entry_schema, id) do
      %{} = entry -> locked_differences(revision_entry, preload_for_restore(entry), user, form)
      _ -> []
    end
  end

  defp locked_differences(revision_entry, %schema{} = entry, user, form) do
    if superuser?(user) do
      []
    else
      fields = Enum.uniq(Catalog.superuser_only_fields(schema) ++ LockedFields.held_keys(schema, form))
      # Its blocks hold nothing that is locked
      names = [:__struct__, :deleted_at | fields ++ EntryDocument.content(schema)]

      differing =
        revision_entry
        |> Map.take(names)
        |> revised_params(entry)
        |> differing_params(entry |> Map.take(names) |> Utils.map_from_struct())

      for(field <- fields, is_map_key(differing, field), do: to_string(field)) ++
        LockedFields.written_rows(differing, schema, form, entry)
    end
  end

  # As a revision's, except that the caller answers for who may restore a field,
  # and that the entry's expiry comes back, and an attribute named as rendered
  # HTML is (what a block field is rendered to is no attribute, and not cast).
  # Only what differs is written: a save settles every value it is given (an empty
  # text becomes none, a gallery override stored before it had a type is refused),
  # and one the entry still has as it was is not to change.
  defp prepare_snapshot_params(snapshot, current_entry) do
    kept = Map.filter(Map.from_struct(snapshot), fn {key, _value} -> key == :unpublish_at or rendered?(key) end)

    snapshot
    |> prepare_restore_params(current_entry, false, :system, nil)
    |> Map.merge(kept)
    |> differing_params(Utils.map_from_struct(current_entry))
  end

  defp rendered?(key), do: key |> to_string() |> String.starts_with?("rendered_")

  defp differing_params(params, current) do
    for {key, value} <- Map.drop(params, [:__meta__, :inserted_at, :updated_at]),
        {:ok, value} <- [differing_param(value, Map.get(current, key))],
        into: %{},
        do: {key, value}
  end

  defp differing_param(value, value), do: :same

  # A block whose row is gone has no id to name it by (`unlink_gone/1`)
  defp differing_param([%{} | _] = rows, [%{id: _} | _] = current) do
    by_id = Map.new(current, &{&1.id, &1})
    differing = Enum.map(rows, &differing_row(&1, by_id[Map.get(&1, :id)]))
    if differing == Enum.map(current, &%{id: &1.id}), do: :same, else: {:ok, differing}
  end

  defp differing_param(%{id: id} = row, %{id: id} = current) when not is_nil(id) do
    differing = differing_row(row, current)
    if differing == %{id: id}, do: :same, else: {:ok, differing}
  end

  # A ref's data of the type it has: its settings, each on its own
  defp differing_param(%{type: type, data: %{} = data} = ref, %{type: type, data: %{} = current})
       when not is_map_key(ref, :id),
       do: {:ok, %{ref | data: differing_params(data, current)}}

  defp differing_param(value, _current), do: {:ok, value}

  # A row the entry still has is named by its id, with what differs
  defp differing_row(%{id: id} = row, %{id: id} = current) when not is_nil(id),
    do: row |> differing_params(current) |> Map.put(:id, id)

  defp differing_row(row, _current), do: row

  # The entry's expiry is a plan for the entry, not content of the revision:
  # restoring one keeps the expiry the entry has now. So is the trash:
  # restoring never moves the entry into or out of it (`deleted_at`). The
  # fields the trash obfuscates (a page's `uri`) are kept as the entry has
  # them when either is in the trash: a revision taken there holds their
  # trash form, and an entry there must not take back the names it freed.
  #
  # A superuser's fields (a fragment's `wrapper`) and those a form locks
  # (`LockedFields.held_keys/2`, of `form` when one is restoring), its rows'
  # too, restore only for a superuser: anyone else restores the rest, which
  # they may write.
  defp prepare_restore_params(target_entry, current_entry, publish?, user, form) do
    params =
      target_entry
      |> revised_params(current_entry)
      |> drop_superuser_fields(current_entry, user)
      |> hold_locked_fields(current_entry, user, form)
      |> name_collections_by_id(current_entry)
      |> keep_missing_belongs_to(current_entry)

    if publish? do
      params
      |> maybe_put_existing(:status, :published)
      |> maybe_put_existing(:publish_at, DateTime.utc_now() |> DateTime.truncate(:second))
    else
      params
    end
  end

  defp revised_params(target_entry, current_entry) do
    target_entry
    |> EntryDocument.to_params(current_entry)
    |> Map.reject(fn {key, _value} -> rendered?(key) end)
    |> Map.drop([:unpublish_at, :deleted_at])
    |> drop_obfuscated_if_trashed(target_entry)
    |> drop_obfuscated_if_trashed(current_entry)
  end

  # A many_to_many is cast from the ids of its records, not from the records
  defp name_collections_by_id(params, %schema{}) do
    for name <- schema.__schema__(:associations),
        %Ecto.Association.ManyToMany{} <- [schema.__schema__(:association, name)],
        records when is_list(records) <- [params[name]],
        into: params,
        do: {name, Enum.map(records, & &1.id)}
  end

  # A row the revision refers to that is gone since (a parent page the trash
  # purge deleted) would refuse the restore: the entry keeps the reference it
  # has now instead
  defp keep_missing_belongs_to(params, %schema{} = current_entry) do
    opts =
      case Ecto.get_meta(current_entry, :prefix) do
        prefix when is_binary(prefix) -> [prefix: prefix]
        _ -> []
      end

    :associations
    |> schema.__schema__()
    |> Enum.map(&schema.__schema__(:association, &1))
    |> Enum.filter(&match?(%Ecto.Association.BelongsTo{}, &1))
    |> Enum.reduce(params, fn %{owner_key: key, related: related, related_key: related_key}, params ->
      value = Map.get(params, key)
      current = Map.get(current_entry, key)

      if is_nil(value) or value == current or
           Repo.one(from(r in related, where: field(r, ^related_key) == ^value, select: true), opts),
         do: params,
         else: Map.delete(params, key)
    end)
  end

  defp drop_superuser_fields(params, entry, user) do
    case Catalog.superuser_only_fields(entry) do
      [] -> params
      fields -> if superuser?(user), do: params, else: Map.drop(params, fields)
    end
  end

  defp hold_locked_fields(params, %schema{} = entry, user, form) do
    if superuser?(user),
      do: params,
      else: params |> Map.drop(LockedFields.held_keys(schema, form)) |> LockedFields.hold_rows(schema, form, entry)
  end

  defp superuser?(nil), do: false
  defp superuser?(user), do: Brando.Authorization.Boundary.superuser?(user)

  defp drop_obfuscated_if_trashed(params, %{deleted_at: %{}} = entry), do: Map.drop(params, obfuscated_fields(entry))
  defp drop_obfuscated_if_trashed(params, _entry), do: params

  defp obfuscated_fields(%schema{}) do
    if schema.has_trait(Brando.Trait.SoftDelete),
      do: Keyword.get(schema.__trait__(Brando.Trait.SoftDelete), :obfuscated_fields, []),
      else: []
  end

  # A block the restore puts back under another parent than it has now is
  # a new row there, under the uid its row still holds; a block deleted
  # since is a new row too. Both keep their sync uids, and blocks written
  # with the revision's content take its module version
  # (`Brando.Content.BlockIdentity`).
  defp keep_block_identity(changeset, entry_schema, current_entry, target_entry) do
    if function_exported?(entry_schema, :__blocks_fields__, 0) do
      Enum.reduce(entry_schema.__blocks_fields__(), changeset, fn block_field, changeset ->
        assoc = :"entry_#{block_field.name}"
        loaded = BlockIdentity.index(Map.get(current_entry, assoc))
        restored = BlockIdentity.index(Map.get(target_entry, assoc))
        keep_entry_blocks_identity(changeset, assoc, loaded, restored)
      end)
    else
      changeset
    end
  end

  defp keep_entry_blocks_identity(%{changes: changes} = changeset, assoc, loaded, restored) do
    case changes do
      %{^assoc => entry_blocks} when is_list(entry_blocks) ->
        entry_blocks = Enum.map(entry_blocks, &BlockIdentity.keep_entry_block(&1, loaded, restored))
        %{changeset | changes: Map.put(changes, assoc, entry_blocks)}

      _ ->
        changeset
    end
  end

  # A snapshot's root block whose row is gone is inserted again: its join row
  # names neither.
  defp unlink_gone_blocks(%entry_schema{} = snapshot) do
    Enum.reduce(entry_schema.__blocks_fields__(), snapshot, fn field, snapshot ->
      Map.replace_lazy(snapshot, :"entry_#{field.name}", &unlink_gone(&1, snapshot))
    end)
  end

  defp unlink_gone(links, entry) do
    present = present_blocks(links, entry)
    Enum.map(links, &if(&1.block_id in present, do: &1, else: Map.drop(&1, [:id, :block_id])))
  end

  # The ids of the blocks `links` place in `entry` whose rows still are those
  # blocks. A row with the id and another uid is another block, in an environment
  # put back from an archive, and so is one another entry has by now.
  defp present_blocks(links, %entry_schema{id: entry_id}) do
    ids = Enum.map(links, &Map.get(&1, :block_id))
    uids = Map.new(Repo.all(from(b in Content.Block, where: b.id in ^Enum.reject(ids, &is_nil/1), select: {b.id, b.uid})))
    held = uids |> Map.keys() |> BlockReferences.list_entries_for_block_ids(include_deleted: true)

    for %{block_id: id, block: %{uid: uid}} <- links,
        uids[id] == uid and Enum.all?(Map.get(held, id, []), &(&1 == {entry_schema, entry_id})),
        into: MapSet.new(),
        do: id
  end

  # Removing a root block deletes its entry-specific join row while the shared
  # content block remains. Recreate that link before casting the historical
  # tree so Ecto can match and update the existing nested block instead of
  # trying to insert a new belongs_to alongside the old `block_id`. Whether
  # it relinked any.
  defp restore_missing_block_links!(entry_schema, target_entry) do
    function_exported?(entry_schema, :__blocks_fields__, 0) and
      Enum.sum_by(entry_schema.__blocks_fields__(), fn field ->
        assoc = :"entry_#{field.name}"
        schema = entry_schema.__schema__(:association, assoc).related

        # A field the revision does not say anything of keeps the entry's blocks
        links = if EntryDocument.held?(target_entry, assoc), do: Map.get(target_entry, assoc), else: []

        links
        |> Enum.reject(&is_nil(Map.get(&1, :id)))
        |> link_batches()
        |> Enum.sum_by(&restore_block_links!(schema, target_entry, &1))
      end) > 0
  end

  # Bound the four parameters per inserted link. Start a new batch at a
  # repeated id so its lookup sees whether the earlier insert succeeded
  # or was skipped on conflict.
  defp link_batches([]), do: []

  defp link_batches(links) do
    Enum.chunk_while(
      links,
      {[], MapSet.new()},
      fn link, {batch, ids} ->
        if MapSet.size(ids) == 1_000 or MapSet.member?(ids, link.id) do
          {:cont, Enum.reverse(batch), {[link], MapSet.new([link.id])}}
        else
          {:cont, {[link | batch], MapSet.put(ids, link.id)}}
        end
      end,
      fn {batch, _} = acc -> {:cont, Enum.reverse(batch), acc} end
    )
  end

  defp restore_block_links!(schema, entry, links) do
    ids = Enum.map(links, & &1.id)
    linked = from(link in schema, where: link.id in ^ids, select: link.id) |> Repo.all() |> MapSet.new()
    links |> Enum.reject(&MapSet.member?(linked, &1.id)) |> insert_block_links!(schema, entry)
  end

  defp insert_block_links!([], _schema, _entry), do: 0

  defp insert_block_links!(links, schema, entry) do
    present = present_blocks(links, entry)

    rows =
      for link <- links do
        block_id = Map.get(link, :block_id)
        unless block_id in present, do: Repo.rollback({:revision, {:missing_block, block_id}})
        %{id: link.id, entry_id: entry.id, block_id: block_id, sequence: Map.get(link, :sequence)}
      end

    {count, _} = Repo.insert_all(schema, rows, on_conflict: :nothing)
    count
  end

  defp maybe_put_existing(params, key, value) do
    if Map.has_key?(params, key), do: Map.put(params, key, value), else: params
  end

  defp revision_query(entry_type, entry_id) do
    entry_type_binary = to_string(entry_type)
    entry_id = normalize_entry_id(entry_id)

    from(r in Revision, where: r.entry_type == ^entry_type_binary and r.entry_id == ^entry_id)
    |> Brando.Authorization.Boundary.subject_query(entry_type, entry_id)
  end

  defp fetch_and_decode(query) do
    case Repo.one(query) do
      nil ->
        :error

      %{entry_type: entry_type, entry_id: entry_id} = revision ->
        case EntryDocument.decode(revision.encoded_entry, entry_type, entry_id) do
          {:ok, document} -> {:ok, {revision, document}}
          {:error, reason} -> {:error, {:revision, reason}}
        end
    end
  end

  @doc """
  The blocks stored revisions hold: every block id found anywhere in a
  revision's entry, with the revisions it was found in.

  Restoring a revision re-links the blocks it holds, and fails if one is
  gone (see `set_entry_to_revision/5`), so a block in this map is still
  needed however unlinked it looks.

  A revision is read for its block ids even when a restore would refuse it
  (a snapshot naming something the code no longer has): this is a question
  of what might be needed, so it errs toward holding. The stored snapshots
  are the site's own data.

  Returns `{%{block_id => [%{entry_type:, entry_id:, revision:}]}, undecodable}`;
  `undecodable` counts revisions that could not be read at all, whose blocks
  are therefore unknown. One an import sealed (`EntryDocument.seal/1`) can never
  be restored, so it needs none.
  """
  @spec held_block_ids() :: {%{optional(integer()) => [map()]}, non_neg_integer()}
  def held_block_ids do
    from(r in Revision, select: map(r, [:entry_type, :entry_id, :revision, :encoded_entry]))
    |> Repo.all()
    |> Enum.reduce({%{}, 0}, fn revision, {held, undecodable} ->
      # As it was written: a block in a record it embeds counts as held too
      case EntryDocument.read(revision.encoded_entry) do
        {:ok, _format, entry} ->
          {hold_block_ids(held, entry, revision), undecodable}

        {:error, :foreign} ->
          {held, undecodable}

        {:error, _} ->
          {held, undecodable + 1}
      end
    end)
  end

  defp hold_block_ids(held, entry, revision) do
    holder = Map.take(revision, [:entry_type, :entry_id, :revision])

    entry
    |> collect_block_ids(MapSet.new())
    |> Enum.reduce(held, fn id, acc -> Map.update(acc, id, [holder], &[holder | &1]) end)
  end

  # Every block id in a decoded entry, however deep: a block struct's own id,
  # and any `block_id` a join row or an owned record carries.
  defp collect_block_ids(%Ecto.Association.NotLoaded{}, acc), do: acc

  defp collect_block_ids(%{__struct__: Brando.Content.Block, id: id} = block, acc) do
    acc = if is_integer(id), do: MapSet.put(acc, id), else: acc
    block |> Map.from_struct() |> Map.values() |> collect_block_ids(acc)
  end

  defp collect_block_ids(%{__struct__: _} = struct, acc) do
    acc =
      case struct do
        %{block_id: id} when is_integer(id) -> MapSet.put(acc, id)
        _ -> acc
      end

    struct |> Map.from_struct() |> Map.values() |> collect_block_ids(acc)
  end

  defp collect_block_ids(map, acc) when is_map(map), do: map |> Map.values() |> collect_block_ids(acc)
  defp collect_block_ids(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_block_ids/2)
  defp collect_block_ids(tuple, acc) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> collect_block_ids(acc)
  defp collect_block_ids(_other, acc), do: acc

  defp decode_revision!(revision, entry_schema) do
    case EntryDocument.decode(revision.encoded_entry, entry_schema, revision.entry_id) do
      {:ok, document} -> document
      {:error, reason} -> Repo.rollback({:revision, reason})
    end
  end

  # Locked until the restore ends: a purge, which takes inactive revisions
  # without the entry's lock, waits for it, and then finds it active.
  defp lock_revision!(entry_type, entry_id, revision_number) do
    query =
      entry_type
      |> revision_query(entry_id)
      |> where([r], r.revision == ^revision_number)
      |> lock("FOR UPDATE")

    Repo.one(query) || Repo.rollback({:revision, :not_found})
  end

  defp lock_entry!(entry_type, entry_id) do
    query = from(entry in entry_type, where: entry.id == ^entry_id, select: entry.id, lock: "FOR UPDATE")

    case Repo.one(query) do
      nil -> Repo.rollback({:entry, :not_found})
      _id -> :ok
    end
  end

  defp next_revision(entry_type, entry_id) do
    from(r in Revision,
      select: max(r.revision),
      where: r.entry_type == ^entry_type and r.entry_id == ^entry_id
    )
    |> Repo.one()
    |> case do
      nil -> 0
      revision -> revision + 1
    end
  end

  # The entry holds the revision's content by now: with no row to mark, it
  # would be left without an active revision.
  defp activate_revision!(revision) do
    {1, _} =
      from(r in Revision,
        where:
          r.entry_type == ^revision.entry_type and r.entry_id == ^revision.entry_id and
            r.revision == ^revision.revision,
        update: [set: [active: true, scheduled: false]]
      )
      |> Repo.update_all([])
  end

  defp active_revision_number(entry_type, entry_id) do
    from(r in Revision,
      where: r.active == true and r.entry_type == ^entry_type and r.entry_id == ^entry_id,
      select: r.revision,
      limit: 1
    )
    |> Repo.one()
  end

  defp deactivate_all_revisions(entry_type, entry_id) do
    from(r in Revision,
      where: r.active == true and r.entry_type == ^entry_type and r.entry_id == ^entry_id,
      update: [set: [active: false]]
    )
    |> Repo.update_all([])
  end

  defp identifier_id(%Brando.Content.Identifier{id: id}), do: id
  defp identifier_id(_), do: nil

  defp user_id(:system), do: nil
  defp user_id(%{id: id}), do: id

  defp normalize_entry_id(entry_id) when is_integer(entry_id), do: entry_id
  defp normalize_entry_id(entry_id) when is_binary(entry_id), do: String.to_integer(entry_id)

  defp normalize_revision_number(revision_number) when is_integer(revision_number), do: revision_number
  defp normalize_revision_number(revision_number) when is_binary(revision_number), do: String.to_integer(revision_number)

  defp broadcast_restored(schema, entry) do
    Phoenix.PubSub.broadcast(
      Brando.pubsub(),
      Brando.Tenant.Topic.scoped("brando:mutations:#{inspect(schema)}"),
      {:mutation, schema, entry, :updated}
    )
  end
end

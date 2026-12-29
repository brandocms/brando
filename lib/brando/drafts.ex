defmodule Brando.Drafts do
  @moduledoc """
  Durable recovery storage, independent of Blueprint schemas and the editor.

  `Brando.Drafts.Store` keeps the edits an edit session has accepted. The
  functions here that take an `identity` and an ID keep whole copies of a
  form (`Brando.Drafts.EntryDraft`), which the open form writes.

  Nothing unsaved expires. It goes when it is saved or discarded, or with its
  entry (`entries_deleted/2`, `purge/0`), account, environment or site.
  """
  import Ecto.Query, only: [from: 2]
  alias Brando.Drafts.Access
  alias Brando.Drafts.Content
  alias Brando.Drafts.EntryDraft
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Drafts.RecoveryEdit
  alias Brando.Drafts.Store
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Ecto.Changeset

  # Out of reach of the previous release, which deletes a copy once this has passed
  @never ~U[9999-12-31 00:00:00.000000Z]

  # A closed copy or draft is kept to refuse writes that arrive late
  @closed_copy_days 7
  @closed_draft_days 90
  @replaced_content_days 30

  defdelegate store(flushes), to: Store
  defdelegate settle(draft, edits), to: Store
  defdelegate take(offered, writer), to: Store
  defdelegate take_over(from, to), to: Store
  defdelegate discard(offered), to: Store
  defdelegate dismiss(offered), to: Store
  defdelegate collect(changeset, flushes), to: Store
  defdelegate first_save(changeset, flush), to: Store
  defdelegate content_replaced?(changeset), to: Store
  defdelegate saved_entry(changeset), to: Store
  defdelegate clear_reserved_id(changeset), to: Store

  @doc """
  What the account can come back to for this form and entry: `drafts`, the
  open drafts but the session's own, whose ID is `:held`
  (`Brando.Drafts.Store.offers/2`), and `copies` (`candidates/2`).
  """
  def offers(identity, opts \\ []),
    do: %{drafts: Store.offers(identity, opts), copies: candidates(identity, opts)}

  def scope, do: Tenant.current_prefix() || "public"

  def identity(schema, entry_id, owner_id, form_name \\ :default) do
    %{
      scope: scope(),
      owner_id: owner_id,
      entry_type: to_string(schema),
      entry_id: entry_id,
      form_name: to_string(form_name)
    }
  end

  @doc """
  The environment a form is opened in, for `write/7`: a site deleted and made
  again with the same keys has the same scope.
  """
  def environment(identity), do: Registry.environment_id(identity.scope)

  def list(identity) do
    Repo.all(
      from d in Access.owned(EntryDraft, identity),
        where: is_nil(d.resolved_at) and is_nil(d.discarded_at),
        order_by: [desc: d.updated_at]
    )
  end

  @doc "Distinct recovery choices, excluding supported copies equal to the editor's saved baseline."
  def candidates(identity, opts \\ []) do
    baseline = opts[:baseline]
    schema_version = opts[:schema_version]

    identity
    |> list()
    |> Enum.reject(fn copy ->
      matches_baseline?(copy, baseline, schema_version)
    end)
    |> Enum.uniq_by(&equivalence_key/1)
  end

  @doc "Resolve copies represented by a saved baseline; compact their payloads only after a successful save."
  def resolve_unchanged(identity, baseline, schema_version, opts \\ []) when is_binary(baseline) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      unless Access.authorized?(identity), do: Repo.rollback(:forbidden)
      lock("draft-group:" <> checksum(identity))
      attrs = resolved_attrs(now, opts)

      identity
      |> list()
      |> Enum.filter(&matches_baseline?(&1, baseline, schema_version))
      |> Enum.reduce(0, fn copy, count ->
        # A concurrent capture can change a matching copy after it was read.
        # The snapshot predicate must still match before marking it resolved.
        {resolved, _} = mark_snapshot(identity, copy, attrs)
        count + resolved
      end)
    end)
  end

  def get(identity, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        Repo.one(
          from d in Access.owned(EntryDraft, identity),
            where:
              d.id == ^uuid and
                ((is_nil(d.resolved_at) and is_nil(d.discarded_at)) or d.expires_at > ^DateTime.utc_now())
        )

      _ ->
        nil
    end
  end

  # Serialize writes with resolve/discard so late captures cannot resurrect a
  # saved or dismissed recovery copy. Generation also rejects out-of-order replies.
  # The locks on the entry and its environment (`environment/1`) come first, as
  # their deletion takes them before the copies': a capture that waited for one
  # must not leave a copy nobody can open, or in a site made since.
  def write(identity, id, generation, payload, base_fingerprint, schema_version, opts \\ []) do
    checksum = checksum(payload)

    Store.transaction("Storing a recovery copy", fn ->
      unless Access.authorized?(identity), do: Repo.rollback(:forbidden)
      entry? = entry?(identity)
      environment? = environment?(identity, opts[:environment])
      lock(id)
      existing = Repo.one(from d in EntryDraft, where: d.id == ^id, lock: "FOR UPDATE")
      ensure_writable!(existing, identity)
      unless entry?, do: Repo.rollback(:entry_deleted)
      unless environment?, do: Repo.rollback(:environment_deleted)

      if existing && existing.generation >= generation do
        existing
      else
        attrs =
          Map.merge(identity, %{
            id: id,
            generation: generation,
            payload: payload,
            checksum: checksum,
            base_fingerprint: base_fingerprint,
            schema_version: schema_version,
            expires_at: @never
          })

        store_draft(existing, checksum, attrs)
      end
    end)
  end

  defp entry?(%{entry_id: nil}), do: true

  defp entry?(%{entry_id: id} = identity),
    do: Store.hold_entry(String.to_existing_atom(identity.entry_type), id, :share, identity.scope)

  defp environment?(identity, opened_in) do
    now = Registry.environment_id(identity.scope, lock: true)
    now != :error and opened_in in [nil, now]
  end

  defp ensure_writable!(existing, identity) do
    cond do
      existing && not owned?(existing, identity) ->
        Repo.rollback(:not_found)

      existing && (existing.resolved_at || existing.discarded_at || existing.attempted_at) ->
        Repo.rollback(:closed)

      true ->
        :ok
    end
  end

  defp store_draft(existing, checksum, attrs) do
    if existing && existing.checksum == checksum do
      update_metadata(existing, Map.take(attrs, [:generation, :expires_at, :base_fingerprint]))
    else
      (existing || %EntryDraft{})
      |> Changeset.change(attrs)
      |> Repo.repo().insert_or_update!(prefix: "public", log: false)
    end
  end

  def dismiss(identity, id), do: mark_equivalent(identity, id, dismissed_at: DateTime.utc_now())

  def begin_restore(identity, id) do
    now = DateTime.utc_now()
    mark(identity, id, attempted_at: now, dismissed_at: now)
  end

  def discard(identity, id) do
    now = DateTime.utc_now()

    mark_equivalent(identity, id,
      discarded_at: now,
      dismissed_at: now,
      expires_at: closed_until(now)
    )
  end

  @doc "Resolve a restored copy and its unchanged equivalents after an explicit save."
  def resolve_equivalent(identity, original, opts \\ []) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      lock("draft-group:" <> checksum(identity))

      # The selected snapshot's generation belongs to the save that completed.
      # Never replace it with a newer generation fetched from storage.
      matches = equivalent_copies(identity, original) |> Enum.reject(&(&1.id == original.id))
      attrs = resolved_attrs(now, opts)
      Enum.each([original | matches], &mark_snapshot(identity, &1, attrs))
    end)
  end

  def resolve(identity, id, generation, opts \\ []) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      unless Access.authorized?(identity), do: Repo.rollback(:forbidden)
      lock(id)

      case Repo.one(from d in EntryDraft, where: d.id == ^id, lock: "FOR UPDATE") do
        nil ->
          attrs =
            Map.merge(identity, %{
              id: id,
              generation: generation,
              base_fingerprint: "",
              payload: %{},
              checksum: checksum(%{}),
              schema_version: 0,
              resolved_at: now,
              expires_at: closed_until(now)
            })

          %EntryDraft{} |> Changeset.change(attrs) |> Repo.insert!()

        %{generation: current} = draft when current <= generation ->
          ensure_owned!(draft, identity)
          update_metadata(draft, resolved_attrs(now, opts))

        draft ->
          ensure_owned!(draft, identity)
          draft
      end
    end)
  end

  defp ensure_owned!(draft, identity) do
    unless owned?(draft, identity), do: Repo.rollback(:not_found)
  end

  @doc """
  Deletes what was closed long enough ago that no late write can arrive for
  it, and what is left of entries that are gone, which nobody can open or
  discard. Never other unsaved work. A copy the previous release wrote while
  both ran has a date on which that release would delete it: it is cleared.
  """
  def purge do
    now = DateTime.utc_now()
    gone = purge_gone()

    Repo.update_all(
      from(d in EntryDraft, where: is_nil(d.resolved_at) and is_nil(d.discarded_at) and d.expires_at != ^@never),
      set: [expires_at: @never]
    )

    {copies, _} =
      Repo.delete_all(
        from d in EntryDraft,
          where: (not is_nil(d.resolved_at) or not is_nil(d.discarded_at)) and d.expires_at < ^now
      )

    closed_before = DateTime.add(now, -@closed_draft_days, :day)
    {drafts, _} = Repo.delete_all(from d in RecoveryDraft, where: d.status != :open and d.closed_at < ^closed_before)
    {gone + copies + drafts, nil}
  end

  # An entry's work goes with it, but a release before that left it, and a
  # path of the site's own can
  defp purge_gone do
    copies = from(d in EntryDraft, where: is_nil(d.resolved_at) and is_nil(d.discarded_at) and not is_nil(d.entry_id))
    drafts = from(d in RecoveryDraft, where: d.status == :open and not is_nil(d.entry_id))

    [copies, drafts]
    |> Enum.flat_map(&Repo.all(from(d in &1, distinct: true, select: {d.scope, d.entry_type})))
    |> Enum.uniq()
    |> Enum.map(fn {scope, entry_type} ->
      schema = loaded_schema(entry_type)
      prefix = schema && entries_prefix(schema, scope)
      if prefix, do: purge_gone(schema, prefix, scope, copies, drafts), else: 0
    end)
    |> Enum.sum()
  end

  # An entry not found is gone only if its table could be read. What cannot
  # be decided stays.
  defp purge_gone(schema, prefix, scope, copies, drafts) do
    stored = from(e in schema, prefix: ^prefix, where: e.id == parent_as(:draft).entry_id, select: 1)
    type = to_string(schema)

    gone =
      &from(d in &1, as: :draft, where: d.scope == ^scope and d.entry_type == ^type and not exists(stored))

    result =
      Store.transaction("Purging unsaved work on deleted entries", fn ->
        if Store.hold_entries(schema, prefix),
          do: elem(Repo.delete_all(gone.(copies)), 0) + Store.delete(drafts |> gone.() |> not_of_replaced_content(scope)),
          else: 0
      end)

    case result do
      {:ok, count} -> count
      {:error, _reason} -> 0
    end
  end

  # An environment copy replaces the entries, and copying them back brings
  # them back: work on the ones before it is kept for a while
  defp not_of_replaced_content(drafts, scope) do
    content_id =
      case Registry.content_id(scope) do
        {:ok, id} -> id
        :error -> nil
      end

    kept_since = DateTime.add(DateTime.utc_now(), -@replaced_content_days, :day)

    recent =
      from(e in RecoveryEdit, where: e.draft_id == parent_as(:draft).id and e.updated_at > ^kept_since, select: 1)

    from(d in drafts,
      where:
        fragment("? IS NOT DISTINCT FROM ?", d.content_id, type(^content_id, Ecto.UUID)) or
          not exists(recent)
    )
  end

  defp loaded_schema(entry_type) do
    schema = String.to_existing_atom(entry_type)
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__schema__, 1), do: schema
  rescue
    # No Blueprint of the application's now
    ArgumentError -> nil
  end

  # With tenancy the content of `public` has moved to a site. The database
  # says so too: a node can still run without tenancy when a move stopped
  # before the drafts were moved, and finds the tables of `public` empty.
  defp entries_prefix(schema, scope) do
    case schema.__schema__(:prefix) do
      nil -> if scope != "public" or not (Tenant.enabled?() or Registry.environments?()), do: scope
      prefix -> prefix
    end
  end

  @doc """
  Deletes every account's drafts and copies of the entries `ids` of `schema`,
  in the transaction that deletes the entries for good, once their rows are
  locked. A write waiting for one then finds it gone, and a deletion that
  rolls back leaves the drafts. What refuses a write that names no entry yet
  stays for as long as other closed drafts (`Brando.Drafts.Store.delete/1`).
  """
  @spec entries_deleted(module(), [term()]) :: :ok
  def entries_deleted(schema, ids) do
    # An ID of another type has no drafts
    ids = Enum.filter(ids, &is_integer/1)

    if ids != [] do
      Store.delete(of_entries(RecoveryDraft, schema, ids))
      Repo.delete_all(of_entries(EntryDraft, schema, ids))
    end

    :ok
  end

  defp of_entries(source, schema, ids) do
    query = from(d in source, where: d.entry_type == ^to_string(schema) and d.entry_id in ^ids)

    # Every site's accounts edit the same record of a shared schema
    if schema.__schema__(:prefix) == "public",
      do: query,
      else: from(d in query, where: d.scope == ^scope())
  end

  @doc "`entry` as a changeset whose delete takes its drafts and copies with it, in one transaction."
  @spec delete_with_drafts(struct() | Changeset.t()) :: Changeset.t()
  def delete_with_drafts(entry) do
    entry
    |> Changeset.change()
    |> Changeset.prepare_changes(fn %{data: %schema{} = data} = changeset ->
      case Map.get(data, :id) do
        id when is_integer(id) ->
          Store.hold_entry(schema, id, :update, scope())
          entries_deleted(schema, [id])

        _other ->
          :ok
      end

      changeset
    end)
  end

  @doc """
  Gives the installation's drafts and copies to the environment `prefix`,
  which `public`'s content was moved or copied into.
  """
  @spec change_scope(String.t()) :: :ok
  def change_scope(prefix) do
    {:ok, content_id} = Registry.content_id(prefix)
    copies = from(d in EntryDraft, where: d.scope == "public")
    drafts = from(d in RecoveryDraft, where: d.scope == "public")

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.update_all(copies, set: [scope: prefix])
        Repo.update_all(drafts, set: [scope: prefix, content_id: content_id])
      end)

    :ok
  end

  def rebind_entry(identity, id, entry_id) do
    query = from d in Access.owned(EntryDraft, identity), where: d.id == ^id
    Repo.update_all(query, set: [entry_id: entry_id])
  end

  def checksum(value),
    do:
      value |> canonical() |> :erlang.term_to_binary() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

  def fingerprint(entry) do
    checksum(%{
      identity: Map.take(entry, [:id, :updated_at, :version, :lock_version]),
      content: Brando.Drafts.Params.snapshot(entry)
    })
  end

  defp canonical(%_{} = value), do: value |> Map.from_struct() |> canonical()

  defp canonical(value) when is_map(value),
    do: value |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end) |> Enum.sort()

  defp canonical(value) when is_list(value), do: Enum.map(value, &canonical/1)
  defp canonical(value), do: value

  defp closed_until(now), do: DateTime.add(now, @closed_copy_days, :day)

  defp resolved_attrs(now, opts) do
    attrs = [resolved_at: now, expires_at: closed_until(now)]

    if opts[:compact], do: attrs ++ [payload: %{}, checksum: checksum(%{})], else: attrs
  end

  defp owned?(draft, identity), do: Enum.all?(identity, fn {key, value} -> Map.get(draft, key) == value end)

  defp matches_baseline?(copy, baseline, schema_version),
    do:
      is_binary(baseline) && copy.format_version == 1 && copy.schema_version == schema_version &&
        Content.checksum(copy.payload) == baseline

  # Restore contracts and saved-entry conflicts remain distinct even when their
  # visible content is the same. Working payloads retain their raw checksums.
  defp equivalence_key(copy),
    do: {copy.base_fingerprint, copy.format_version, copy.schema_version, Content.restore_checksum(copy.payload)}

  defp equivalent_copies(identity, original) do
    key = equivalence_key(original)
    identity |> list() |> Enum.filter(&(equivalence_key(&1) == key))
  end

  defp mark_equivalent(identity, id, attrs) do
    Repo.transaction(fn ->
      # Serialize group actions before taking any individual copy locks.
      lock("draft-group:" <> checksum(identity))

      case mark(identity, id, attrs) do
        {:ok, original} ->
          identity
          |> equivalent_copies(original)
          |> Enum.reject(&(&1.id == original.id))
          |> Enum.each(&mark_snapshot(identity, &1, attrs))

          original

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp mark_snapshot(identity, copy, attrs) do
    from(d in Access.owned(EntryDraft, identity),
      where:
        d.id == ^copy.id and d.generation == ^copy.generation and d.checksum == ^copy.checksum and
          d.base_fingerprint == ^copy.base_fingerprint and d.format_version == ^copy.format_version and
          d.schema_version == ^copy.schema_version and is_nil(d.resolved_at) and is_nil(d.discarded_at)
    )
    |> Repo.update_all(set: attrs)
  end

  defp mark(identity, id, attrs) do
    Repo.transaction(fn ->
      lock(id)

      case get(identity, id) do
        nil -> Repo.rollback(:not_found)
        %{resolved_at: nil, discarded_at: nil} = draft -> update_metadata(draft, attrs)
        _ -> Repo.rollback(:closed)
      end
    end)
  end

  # This timestamp is displayed as the content capture time. Dismissal, restore
  # attempts and generation/retention bookkeeping must not make old content new.
  defp update_metadata(draft, attrs) do
    draft
    |> Changeset.change(attrs)
    |> Changeset.force_change(:updated_at, draft.updated_at)
    |> Repo.update!()
  end

  defp lock(id),
    do: Ecto.Adapters.SQL.query!(Repo.repo(), "SELECT pg_advisory_xact_lock(hashtextextended($1, 2694))", [id])
end

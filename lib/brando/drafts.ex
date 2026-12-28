defmodule Brando.Drafts do
  @moduledoc "Durable recovery storage, independent of Blueprint schemas and the editor."
  import Ecto.Query, only: [from: 2]
  alias Brando.Drafts.Content
  alias Brando.Drafts.EntryDraft
  alias Brando.Repo
  alias Ecto.Changeset

  def scope, do: Brando.Tenant.current_prefix() || "public"

  def identity(schema, entry_id, owner_id, form_name \\ :default) do
    %{
      scope: scope(),
      owner_id: owner_id,
      entry_type: to_string(schema),
      entry_id: entry_id,
      form_name: to_string(form_name)
    }
  end

  def list(identity) do
    identity
    |> owned_query()
    |> then(fn query ->
      from d in query,
        where: is_nil(d.resolved_at) and is_nil(d.discarded_at) and d.expires_at > ^DateTime.utc_now(),
        order_by: [desc: d.updated_at]
    end)
    |> Repo.all()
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
      unless authorized_identity?(identity), do: Repo.rollback(:forbidden)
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
        Repo.one(from d in owned_query(identity), where: d.id == ^uuid and d.expires_at > ^DateTime.utc_now())

      _ ->
        nil
    end
  end

  # Serialize writes with resolve/discard so late captures cannot resurrect a
  # saved or dismissed recovery copy. Generation also rejects out-of-order replies.
  def write(identity, id, generation, payload, base_fingerprint, schema_version) do
    checksum = checksum(payload)
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      unless authorized_identity?(identity), do: Repo.rollback(:forbidden)
      lock(id)
      existing = Repo.one(from d in EntryDraft, where: d.id == ^id, lock: "FOR UPDATE")
      ensure_writable!(existing, identity)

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
            expires_at: DateTime.add(now, retention_days() * 86_400, :second)
          })

        store_draft(existing, checksum, attrs)
      end
    end)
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
      (existing || %EntryDraft{}) |> Changeset.change(attrs) |> Repo.repo().insert_or_update!(prefix: "public")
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
      expires_at: DateTime.add(now, resolved_days() * 86_400, :second)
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
      unless authorized_identity?(identity), do: Repo.rollback(:forbidden)
      lock(id)
      expires = DateTime.add(now, resolved_days() * 86_400, :second)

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
              expires_at: expires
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

  def purge do
    Repo.delete_all(from d in EntryDraft, where: d.expires_at < ^DateTime.utc_now())
  end

  def rebind_entry(identity, id, entry_id) do
    query = from d in owned_query(identity), where: d.id == ^id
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

  defp retention_days, do: Application.get_env(:brando, :draft_retention_days, 30)
  defp resolved_days, do: Application.get_env(:brando, :resolved_draft_retention_days, 7)

  defp resolved_attrs(now, opts) do
    attrs = [resolved_at: now, expires_at: DateTime.add(now, resolved_days() * 86_400, :second)]

    if opts[:compact], do: attrs ++ [payload: %{}, checksum: checksum(%{})], else: attrs
  end

  defp owned_query(identity) do
    allowed? = authorized_identity?(identity)

    Enum.reduce(identity, from(d in EntryDraft, select: d, where: ^allowed?), fn
      {key, nil}, query -> from d in query, where: is_nil(field(d, ^key))
      {key, value}, query -> from d in query, where: field(d, ^key) == ^value
    end)
  end

  defp authorized_identity?(identity) do
    if Brando.Authorization.enabled?() do
      authorized_owner?(identity, Brando.Authorization.Boundary.current_scope())
    else
      true
    end
  end

  defp authorized_owner?(identity, scope) do
    schema = Brando.Authorization.Catalog.schema(identity.entry_type)
    action = if identity.entry_id, do: :update, else: :create

    with %{user_id: user_id} <- scope,
         true <- user_id == identity.owner_id and (scope.prefix || "public") == identity.scope,
         true <- not is_nil(schema),
         subject when not is_nil(subject) <- draft_subject(schema, identity.entry_id),
         :ok <- Brando.Authorization.authorize(scope, action, subject) do
      true
    else
      _ -> false
    end
  end

  defp draft_subject(schema, entry_id) do
    if entry_id, do: Repo.get(schema, entry_id), else: schema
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
    from(d in owned_query(identity),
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

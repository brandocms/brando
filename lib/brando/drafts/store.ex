defmodule Brando.Drafts.Store do
  @moduledoc """
  Durable private recovery of the edits an edit session has accepted.

  A draft (`Brando.Drafts.RecoveryDraft`) belongs to one account, one named
  form of one entry and one session, with a row per address holding its
  latest value (`Brando.Drafts.RecoveryEdit`). `store/1` writes them, `take/2`
  hands a draft to the session that restores it, `settle/2` and `discard/1`
  close it, and `offers/2` lists what an account can come back to. `collect/2`,
  `first_save/2` and `end_copy/2` are the parts a save does in its own transaction.

  ## Late writes

  A write can commit long after it was sent, and its reply can be lost. So a
  draft takes writes only from the session whose `writer` token it holds, and
  only while it is open. A closed draft is never opened again. Within a draft
  an edit replaces one with a lower `operation`, and a row emptied for an
  operation refuses that operation and every earlier one. The payload is
  ordered the same way, by the last edit it was read with.

  ## Lock order

  Every transaction here, a save, a deletion and an environment copy take
  what they need in one order: the entry's row (a new entry's table), the
  environment's content (`Brando.Tenant.Registry.lock_content/1`), the owner's
  row, the new entry's advisory lock, then drafts by ID. A write therefore
  commits before what removes or replaces its entry, or finds it gone.

  ## Values

  Nothing here logs or raises a stored value. A database error may quote the
  values it was given, so it is logged by its code and returned as `:failed`.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts.Access
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Drafts.RecoveryEdit
  alias Brando.Repo
  alias Brando.Tenant.Registry
  alias Brando.Users.User
  alias Ecto.Changeset

  require Logger

  @typedoc """
  What one session has to store for one draft.

    * `draft`: the header, with the writer's token and, to change it, a
      `payload`, which needs its `payload_operation` when there are no `edits`;
    * `edits`: `RecoveryEdit`s. One without a value settles its address: a
      save was verified to hold that operation;
    * `moved`: the addresses these edits were restored from, by the ID of the
      draft they came from, which this session has taken (`take/2`). With what
      is left there, when only some of the edit was restored;
    * `continues`: the settled draft of the same work before this one;
    * `review_only`: it is of content that has been replaced, to be looked at;
    * `new?`: whether its editor made the `edits` just now, which has a draft they
      had put away be offered again.
  """
  @type flush :: %{
          required(:draft) => RecoveryDraft.t(),
          optional(:edits) => [RecoveryEdit.t()],
          optional(:moved) => %{Ecto.UUID.t() => [Brando.EditSession.Recovery.moved()]},
          optional(:continues) => Ecto.UUID.t() | nil,
          optional(:review_only) => boolean(),
          optional(:new?) => boolean()
        }

  @typedoc """
  Why nothing was stored: another session has the draft, or has saved the new
  entry it was offered for (`:taken`), it is closed, its entry, owner or
  content is gone, its working copy was activated (`:copy_over`), or the
  database failed. `:not_moved` names a draft in
  `moved` that this session no longer has, and why: its own edits can be
  stored without that move. `:unstorable` names the addresses with a value the
  database can't hold, such as a null character: the others can be stored.
  """
  @type refusal ::
          :taken
          | :closed
          | :entry_deleted
          | :owner_deleted
          | :content_replaced
          | :copy_over
          | :failed
          | {:not_moved, Ecto.UUID.t(), :taken | :closed}
          | {:unstorable, [[String.t()]]}

  # A value the database can't hold: a data exception, or one of its limits
  @unstorable ["22", "54"]
  # and one that is none before it gets there
  @not_encoded [DBConnection.EncodeError, Ecto.ChangeError, Jason.EncodeError, Protocol.UndefinedError]

  @header RecoveryDraft.__schema__(:fields) -- [:payload]
  @belongs [:owner_id, :scope, :entry_type, :form_name, :content_id]
  @no_log [log: false]

  @doc """
  Stores each flush in a transaction of its own, so an account's that fails
  leaves the others stored. Returns each draft's status, or why nothing of
  its flush was stored, by draft ID.
  """
  @spec store([flush()]) :: %{Ecto.UUID.t() => {:ok, :open | :settled} | {:error, refusal()}}
  def store(flushes), do: Map.new(flushes, &{&1.draft.id, store_draft(&1)})

  @doc "Settles addresses a save was verified to hold, by the operations in `edits`."
  @spec settle(RecoveryDraft.t(), [RecoveryEdit.t()]) :: {:ok, :open | :settled} | {:error, refusal()}
  def settle(draft, edits), do: store_draft(%{draft: draft, edits: Enum.map(edits, &%{&1 | value: nil})})

  @doc """
  Leaves `edits` in `draft`, each with what its editor still has there, or without a
  value when that is nothing. Nothing in it is new: a draft they put away stays so.
  """
  @spec leave(RecoveryDraft.t(), [RecoveryEdit.t()]) :: {:ok, :open | :settled} | {:error, refusal()}
  def leave(draft, edits), do: store_draft(%{draft: draft, edits: edits, new?: false})

  defp store_draft(%{draft: %RecoveryDraft{}} = flush) do
    flush = Map.merge(%{edits: [], moved: %{}, continues: nil, review_only: false, new?: true}, flush)

    with {:unstorable, kind} <- try_store(flush, & &1) do
      {:error, reason} = failed("Storing recovery edits", kind)
      addresses = for %{value: value} = edit <- flush.edits, value != nil, refused?(flush, edit), do: edit.address
      {:error, if(addresses == [], do: reason, else: {:unstorable, addresses})}
    end
  end

  defp try_store(%{draft: draft} = flush, fun) do
    in_transaction(fn ->
      draft = draft |> order_payload(flush.edits) |> hold!(flush.review_only)
      headers = lock_headers([draft.id, flush.continues | Map.keys(flush.moved)])
      headers[draft.id] |> write(draft, flush, headers) |> fun.()
    end)
  rescue
    error -> if unstorable?(error), do: {:unstorable, kind(error)}, else: failed("Storing recovery edits", kind(error))
  end

  # The error doesn't say which value it is about. By itself, and not kept
  defp refused?(flush, edit),
    do:
      match?(
        {:unstorable, _kind},
        try_store(%{flush | edits: [edit], moved: %{}}, fn _status -> Repo.rollback(:fits) end)
      )

  defp unstorable?(%Postgrex.Error{postgres: %{pg_code: code}}) when is_binary(code),
    do: String.starts_with?(code, @unstorable)

  defp unstorable?(%kind{}), do: kind in @not_encoded

  defp order_payload(%{payload: nil} = draft, _edits), do: %{draft | payload_operation: nil}

  defp order_payload(%{payload_operation: nil} = draft, edits),
    do: %{draft | payload_operation: edits |> Enum.map(& &1.operation) |> Enum.max()}

  defp order_payload(draft, _edits), do: draft

  defp write(nil, _draft, %{edits: [], moved: moved}, _headers) when moved == %{}, do: :settled

  defp write(nil, draft, flush, headers) do
    insert!(draft)
    continue(flush.continues, draft)
    take_marks(draft)
    write_flush(draft, flush, headers)
  end

  defp write(header, draft, flush, headers) do
    writable!(header, draft)
    # Its new entry was saved, and is gone
    unless header.entry_id in [nil, draft.entry_id], do: Repo.rollback(:entry_deleted)
    update_header!(header, draft, flush)
    write_flush(draft, flush, headers)
  end

  defp write_flush(draft, flush, headers) do
    for {id, addresses} <- flush.moved, do: move!(headers[id], id, addresses, draft)
    write_edits(draft.id, flush.edits)
    close_if_empty(draft.id, :settled)
  end

  # What must still be there, and stay until the write has committed
  defp hold!(%{entry_id: nil} = draft, review_only?) do
    schema = schema(draft)
    hold_table(schema, draft.scope)
    unless review_only?, do: hold_content!(draft)
    hold_owner!(draft)
    hold_creation(draft)

    # Its first save can have committed since the flush was collected, and the
    # entry have been deleted since
    case created_entry(schema, draft) do
      nil -> draft
      :deleted -> Repo.rollback(:entry_deleted)
      id -> %{draft | entry_id: id}
    end
  end

  defp hold!(draft, review_only?) do
    unless hold_entry(schema(draft), draft.entry_id, :share, draft.scope), do: Repo.rollback(:entry_deleted)
    unless review_only?, do: hold_content!(draft)
    hold_owner!(draft)

    # Its working copy can have ended since the flush was collected
    case ended(draft) do
      nil -> draft
      :settled -> %{draft | copy_id: nil}
      :discarded -> Repo.rollback(:copy_over)
    end
  end

  defp schema(%{entry_type: type}), do: String.to_existing_atom(type)

  @doc """
  Locks the entry's row until the caller's transaction ends, and says whether
  it is there. `:share` keeps it from being deleted, `:update` from any other
  write too.
  """
  @spec hold_entry(module(), term(), :share | :update, String.t()) :: boolean()
  def hold_entry(schema, id, lock, scope) do
    query = from(e in schema, where: e.id == ^id, select: true)

    query =
      case lock do
        :share -> from(e in query, lock: "FOR KEY SHARE")
        :share_if_free -> from(e in query, lock: "FOR KEY SHARE SKIP LOCKED")
        :update -> from(e in query, lock: "FOR UPDATE")
      end

    Repo.one(query, [prefix: scope] ++ @no_log) == true
  end

  # A new entry has no row yet. A table that is read cannot be dropped.
  defp hold_table(schema, scope), do: Repo.one(from(e in schema, select: 1, limit: 1), [prefix: scope] ++ @no_log)

  @doc """
  Whether every entry of `schema` in `prefix` can be read, and none removed
  with its table until the caller's transaction ends. A schema is copied
  tables first, then rows, then keys, so a table without its primary key may
  lack entries: a copy is under way, or failed.
  """
  @spec hold_entries(module(), String.t()) :: boolean()
  def hold_entries(schema, prefix) do
    whole? = fn ->
      sql = """
      SELECT EXISTS (SELECT FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = $1 AND c.relname = $2 AND i.indisprimary)
      """

      Ecto.Adapters.SQL.query!(Repo.repo(), sql, [prefix, schema.__schema__(:source)], @no_log).rows == [[true]]
    end

    # Again once it is held: it can have been replaced before
    if whole?.() do
      hold_table(schema, prefix)
      whole?.()
    else
      false
    end
  end

  defp hold_content!(draft) do
    unless hold_content(draft), do: Repo.rollback(:content_replaced)
  end

  # Whether the content is still what the form was opened on. In a schema that no
  # environment has it is without a name.
  defp hold_content(draft) do
    case Registry.content_id(draft.scope, lock: true) do
      {:ok, id} -> id == draft.content_id
      :error -> is_nil(draft.content_id)
    end
  end

  # Before any draft: purging the account deletes its drafts after its row
  defp hold_owner!(draft) do
    unless hold_entry(User, draft.owner_id, :share, "public"), do: Repo.rollback(:owner_deleted)
  end

  # A new entry has no row to lock
  defp hold_creation(%{creation_id: id}) do
    Ecto.Adapters.SQL.query!(
      Repo.repo(),
      "SELECT pg_advisory_xact_lock(hashtextextended($1, 2694))",
      ["creation:" <> id],
      @no_log
    )
  end

  # The entry the first save of a creation wrote, by the receipt it left for
  # this content, or `:deleted` when the entry is no longer there
  defp created_entry(schema, %{creation_id: creation_id, scope: scope, content_id: content_id}) do
    receipt =
      Repo.one(
        from(d in RecoveryDraft,
          where: d.creation_id == ^creation_id and not is_nil(d.entry_id),
          select: {d.entry_id, d.content_id}
        ),
        @no_log
      )

    case receipt do
      {entry_id, ^content_id} -> if hold_entry(schema, entry_id, :share, scope), do: entry_id, else: :deleted
      _none -> nil
    end
  end

  defp lock_headers(ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    from(d in RecoveryDraft, where: d.id in ^ids, order_by: d.id, select: struct(d, ^@header), lock: "FOR UPDATE")
    |> Repo.all(@no_log)
    |> Map.new(&{&1.id, &1})
  end

  defp writable!(header, draft) do
    with {:error, reason} <- writable(header, draft), do: Repo.rollback(reason)
  end

  defp writable(%{status: :open} = header, draft) do
    if header.writer == draft.writer and Map.take(header, @belongs) == Map.take(draft, @belongs),
      do: :ok,
      else: {:error, :taken}
  end

  defp writable(_closed_or_gone, _draft), do: {:error, :closed}

  defp insert!(draft) do
    # With an entry it would be a second receipt of the first save
    creation_id = if is_nil(draft.entry_id), do: draft.creation_id

    Repo.insert!(
      struct!(
        RecoveryDraft,
        draft
        |> Map.take(@belongs ++ [:id, :entry_id, :copy_id, :writer, :payload, :payload_operation])
        |> Map.put(:creation_id, creation_id)
      ),
      @no_log
    )
  end

  defp update_header!(header, draft, %{edits: edits, new?: new?}) do
    entry =
      if is_nil(header.entry_id) and draft.entry_id, do: [entry_id: draft.entry_id, creation_id: nil], else: []

    payload =
      if draft.payload && draft.payload_operation >= (header.payload_operation || 0),
        do: [payload: draft.payload, payload_operation: draft.payload_operation],
        else: []

    # Its editor put away what was in it then, and has written on
    asked = if (new? and header.dismissed_at) && Enum.any?(edits, &(not empty?(&1))), do: [dismissed_at: nil], else: []
    update_header(header.id, entry ++ payload ++ asked)
  end

  defp update_header(_id, []), do: :ok

  defp update_header(id, attrs) do
    Repo.update_all(from(d in RecoveryDraft, where: d.id == ^id), [set: attrs], @no_log)
    :ok
  end

  # Only a pointer for a page that still names the earlier draft: that one
  # being purged already changes nothing
  defp continue(nil, _draft), do: :ok

  defp continue(id, draft) do
    query = from(d in RecoveryDraft, where: d.id == ^id and d.writer == ^draft.writer and is_nil(d.next_id))
    Repo.update_all(query, [set: [next_id: draft.id]], @no_log)
  end

  # What came from this draft is where it belongs
  defp move!(_source, id, _addresses, %{id: id}), do: :ok
  # Sent again after its reply was lost, the move has been made already
  defp move!(%{status: :moved, next_id: id}, _source_id, _addresses, %{id: id}), do: :ok

  defp move!(source, source_id, addresses, draft) do
    with {:error, reason} <- writable(source, draft), do: Repo.rollback({:not_moved, source_id, reason})
    {some, whole} = Enum.split_with(addresses, &is_tuple/1)
    for {address, left} <- some, do: leave(source.id, address, left)
    empty(from(e in RecoveryEdit, where: e.draft_id == ^source.id and e.address in ^whole))
    update_header(source.id, next_id: draft.id)
    close_if_empty(source.id, :moved)
  end

  # One that is emptied stays so
  defp leave(draft_id, address, left) do
    query = from(e in RecoveryEdit, where: e.draft_id == ^draft_id and e.address == ^address and not is_nil(e.value))
    Repo.update_all(query, [set: [value: left]], @no_log)
  end

  defp write_edits(_draft_id, []), do: :ok

  defp write_edits(draft_id, edits) do
    stored = stored_edits(draft_id, Enum.map(edits, & &1.address))
    now = DateTime.utc_now()

    rows =
      edits
      |> Enum.reduce(%{}, fn edit, rows ->
        case replace(edit, rows[edit.address] || stored[edit.address]) do
          nil -> rows
          row -> Map.put(rows, edit.address, row)
        end
      end)
      |> Enum.map(fn {address, row} ->
        row
        |> Map.take([:value, :base, :label, :operation, :streams, :collected])
        |> Map.merge(%{draft_id: draft_id, address: address, updated_at: now})
      end)

    Repo.insert_all(
      RecoveryEdit,
      rows,
      [
        on_conflict: {:replace, [:value, :base, :label, :operation, :streams, :collected, :updated_at]},
        conflict_target: [:draft_id, :address]
      ] ++ @no_log
    )
  end

  # Without the values, which are not needed to decide what replaces them
  defp stored_edits(draft_id, addresses) do
    from(e in RecoveryEdit,
      where: e.draft_id == ^draft_id and e.address in ^addresses,
      select: %{
        address: e.address,
        operation: e.operation,
        streams: e.streams,
        collected: e.collected,
        empty?: is_nil(e.value)
      }
    )
    |> Repo.all(@no_log)
    |> Map.new(&{&1.address, &1})
  end

  defp replace(edit, nil), do: replacement(edit, %{streams: %{}, collected: nil})

  defp replace(edit, stored) do
    if edit.operation > stored.operation or (edit.operation == stored.operation and not empty?(stored)),
      do: replacement(edit, stored)
  end

  defp empty?(%RecoveryEdit{value: value}), do: is_nil(value)
  defp empty?(%{empty?: empty?}), do: empty?

  defp replacement(edit, stored) do
    edit = %{edit | streams: Map.merge(stored.streams, edit.streams, fn _stream, a, b -> max(a, b) end)}

    # A save can have taken a later edit of the address, which is on its way
    later = if stored.collected && stored.collected > edit.operation, do: stored.collected

    if empty?(edit),
      do: %{edit | base: nil, label: nil, collected: later},
      else: %{edit | collected: edit.collected || stored.collected}
  end

  defp close_if_empty(id, status) do
    held = from(e in RecoveryEdit, where: e.draft_id == ^id and not is_nil(e.value), select: true, limit: 1)
    if Repo.one(held, @no_log), do: :open, else: close(id, status)
  end

  # What says who held it, and what of it was taken, stays: a late write
  # must find it closed
  defp close(id, status) do
    empty(from(e in RecoveryEdit, where: e.draft_id == ^id and not is_nil(e.value)))
    # With one it would say that its working copy has ended
    update_header(id, status: status, closed_at: DateTime.utc_now(), payload: %{}, copy_id: nil)
    status
  end

  defp empty(query),
    do: Repo.update_all(query, [set: [value: nil, base: nil, label: nil, collected: nil]], @no_log)

  @doc """
  Deletes the drafts in `query`, whose entry is deleted, and returns how many.
  The receipt of a first save stays, closed and with nothing of the draft's:
  a write from before that save names no entry, and must find it deleted.
  """
  @spec delete(Ecto.Query.t()) :: non_neg_integer()
  def delete(query) do
    closed = [status: :discarded, closed_at: DateTime.utc_now(), payload: %{}]
    receipts = from(d in query, where: not is_nil(d.creation_id), select: d.id)
    {kept, ids} = Repo.update_all(receipts, [set: closed], @no_log)
    Repo.delete_all(from(e in RecoveryEdit, where: e.draft_id in ^ids), @no_log)
    {deleted, _} = Repo.delete_all(from(d in query, where: is_nil(d.creation_id)), @no_log)
    kept + deleted
  end

  @doc """
  The account's open drafts for this form and entry, newest first, with their
  `edits`. The session's own draft, whose ID is `:held`, is left out. One it
  is restoring from (`take/2`) is not: what it refuses of that stays on offer.

  With `:stored`, a function giving the checksum of an address's stored value
  (`nil` for one that is not there), an edit made over another value is
  marked `saved_since`.
  """
  @spec offers(map(), keyword()) :: [RecoveryDraft.t()]
  def offers(identity, opts \\ []) do
    held = opts[:held]
    drafts = from(d in Access.owned(RecoveryDraft, identity), where: d.status == :open)
    drafts = if held, do: from(d in drafts, where: d.id != ^held), else: drafts
    content = Registry.content_id(identity.scope)

    drafts
    |> Repo.all(@no_log)
    |> with_edits()
    |> Enum.reject(&(&1.edits == []))
    |> Enum.map(fn draft ->
      %{draft | review_only: content != {:ok, draft.content_id}, edits: Enum.map(draft.edits, &mark(&1, opts[:stored]))}
    end)
    |> Enum.sort_by(&latest/1, {:desc, DateTime})
  end

  defp latest(draft), do: draft.edits |> Enum.map(& &1.updated_at) |> Enum.max(DateTime)

  defp mark(edit, nil), do: edit
  defp mark(edit, stored), do: %{edit | saved_since: stored.(edit.address) != edit.base}

  defp with_edits(drafts) do
    ids = Enum.map(drafts, & &1.id)

    edits =
      from(e in RecoveryEdit,
        where: e.draft_id in ^ids and not is_nil(e.value),
        order_by: [e.operation, e.address]
      )
      |> Repo.all(@no_log)
      |> Enum.group_by(& &1.draft_id, &%{&1 | possibly_saved: possibly_saved?(&1)})

    Enum.map(drafts, &%{&1 | edits: Map.get(edits, &1.id, [])})
  end

  # Also when the save took a later edit of the address, which never arrived
  defp possibly_saved?(%{collected: collected, operation: operation}),
    do: is_integer(collected) and collected >= operation

  @doc """
  The account's draft `id` for this form and entry, or the one that goes on
  from it: a page still names the draft it had when its edits were saved, or
  another session stored them. With its `edits`. `nil` for one that isn't the
  account's, and nothing goes on from a discarded one.

  A new entry's identity finds the draft of one that has been saved since, with
  its `entry_id`.
  """
  @spec follow(map(), Ecto.UUID.t()) :: RecoveryDraft.t() | nil
  def follow(identity, id), do: follow(identity, id, 20)

  defp follow(_identity, _id, 0), do: nil

  defp follow(identity, id, left) do
    owned = Map.drop(identity, if(identity.entry_id, do: [], else: [:entry_id]))
    draft = if Access.authorized?(identity), do: Repo.get_by(RecoveryDraft, Map.put(owned, :id, id), @no_log)

    case draft do
      %{status: status, next_id: next} when status in [:settled, :moved] and next != nil ->
        follow(identity, next, left - 1) || with_edits_of(draft)

      %{} ->
        with_edits_of(draft)

      nil ->
        nil
    end
  end

  defp with_edits_of(draft), do: [draft] |> with_edits() |> hd()

  @doc """
  The highest input number taken from each page at each address, in the
  account's draft `id` and those that went on from it, closed ones too: what a
  page sends again up to there has been taken. `%{address => %{page => number}}`
  """
  @spec streams(map(), Ecto.UUID.t()) :: %{optional([String.t()]) => map()}
  def streams(identity, id) do
    if Access.authorized?(identity) do
      from(e in RecoveryEdit,
        join: d in assoc(e, :draft),
        where: d.id in ^chain(id, [], 20) and d.owner_id == ^identity.owner_id,
        select: {e.address, e.streams}
      )
      |> Repo.all(@no_log)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {address, streams} -> {address, Enum.reduce(streams, &latest/2)} end)
    else
      %{}
    end
  end

  defp latest(streams, taken), do: Map.merge(taken, streams, fn _page, a, b -> max(a, b) end)

  defp chain(_id, ids, 0), do: ids

  defp chain(id, ids, left) do
    case Repo.one(from(d in RecoveryDraft, where: d.id == ^id, select: d.next_id), @no_log) do
      nil -> [id | ids]
      next -> chain(next, [id | ids], left - 1)
    end
  end

  @doc """
  Takes an offered draft for the session with the token `writer`, which then
  moves its edits as it stores them. Of several that take, restore or discard
  the same offer, the first wins; the others are `:taken` or `:closed`.

  Returns the draft as it is now.
  """
  @spec take(RecoveryDraft.t(), Ecto.UUID.t()) :: {:ok, RecoveryDraft.t()} | {:error, refusal() | :forbidden}
  def take(%RecoveryDraft{} = offered, writer) do
    transaction("Taking a recovery draft", fn ->
      authorized!(offered)
      # Its edits name rows of content that is gone
      hold_content!(offered)
      hold_offered!(offered)
      update_header(offered.id, writer: writer)
      [draft] = with_edits([Repo.get!(RecoveryDraft, offered.id, @no_log)])
      draft
    end)
  end

  @doc """
  Lets go of the drafts `ids` that the session with the token `writer` has taken, once what
  was restored from them is in another (`take/2`). What they have left is on offer. It is in
  no page, so the session after that one doesn't go on from it (`take_over/2`).
  """
  @spec let_go([Ecto.UUID.t()], Ecto.UUID.t()) :: :ok
  def let_go(ids, writer) do
    drafts = from(d in RecoveryDraft, where: d.id in ^ids and d.writer == ^writer and d.status == :open)
    Repo.update_all(drafts, [set: [writer: Ecto.UUID.generate()]], @no_log)
    :ok
  end

  @doc """
  Gives the open drafts of the session with the token `from` to the one with
  the token `to`, which goes on from it: the first died, or was a new entry's
  until its first save. Its writes are refused from then on, and the second
  moves the edits it has as it stores them.

  Only the server knows a token, so no account is asked. Returns each draft's
  `:id`, `:owner_id` and `:form_name`, the `:addresses` it has edits at, and
  which of them a save has `:taken`: all of it was in a save that went through.
  """
  @spec take_over(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, [map()]} | {:error, :failed}
  def take_over(from, to) do
    transaction("Taking over a session's recovery drafts", fn ->
      ids = Repo.all(from(d in RecoveryDraft, where: d.writer == ^from and d.status == :open, select: d.id), @no_log)
      headers = for {_id, %{status: :open, writer: ^from} = header} <- lock_headers(ids), do: header
      ids = Enum.map(headers, & &1.id)
      Repo.update_all(from(d in RecoveryDraft, where: d.id in ^ids), [set: [writer: to]], @no_log)
      held = from(e in RecoveryEdit, where: e.draft_id in ^ids and not is_nil(e.value))
      edits = held |> Repo.all(@no_log) |> Enum.group_by(& &1.draft_id)

      for %{id: id} = header <- headers, do: taken_over(header, Map.get(edits, id, []))
    end)
  end

  defp taken_over(header, edits) do
    taken = Enum.filter(edits, &(&1.collected != nil and &1.collected >= &1.operation))
    addresses = %{addresses: Enum.map(edits, & &1.address), taken: Enum.map(taken, & &1.address)}
    header |> Map.take([:id, :owner_id, :form_name]) |> Map.merge(addresses)
  end

  @doc """
  Discards an offered draft for good. One with edits the offer did not show
  is kept: `{:error, :changed}`.
  """
  @spec discard(RecoveryDraft.t()) :: :ok | {:error, refusal() | :forbidden | :changed}
  def discard(%RecoveryDraft{} = offered) do
    change_offer("Discarding a recovery draft", offered, fn ->
      [now] = with_edits([offered])
      if operations(now) != operations(offered), do: Repo.rollback(:changed)
      close(offered.id, :discarded)
    end)
  end

  defp operations(draft), do: Map.new(draft.edits, &{&1.address, &1.operation})

  @doc "Keeps an offered draft, without asking about it again until something more is written in it."
  @spec dismiss(RecoveryDraft.t()) :: :ok | {:error, refusal() | :forbidden}
  def dismiss(%RecoveryDraft{} = offered) do
    change_offer("Dismissing a recovery draft", offered, fn ->
      update_header(offered.id, dismissed_at: DateTime.utc_now())
    end)
  end

  defp change_offer(what, offered, fun) do
    result =
      transaction(what, fn ->
        authorized!(offered)
        hold_offered!(offered)
        fun.()
      end)

    with {:ok, _result} <- result, do: :ok
  end

  # Still what was offered, and authorized. The first save of a new entry
  # leaves its draft the writer, and it belongs to that entry then.
  defp hold_offered!(offered) do
    header = lock_headers([offered.id])[offered.id]
    writable!(header, offered)
    unless header.entry_id == offered.entry_id, do: Repo.rollback(:taken)
  end

  # Before the locks on the draft: it reads the entry
  defp authorized!(offered) do
    unless Access.authorized?(Access.identity(offered)), do: Repo.rollback(:forbidden)
  end

  @doc """
  Marks, in the transaction that writes `changeset`, the edits the save
  collected. If the session is gone before it has verified the save, they
  are offered as possibly saved. `flushes` name each draft and the
  operations that were collected, whether or not they are stored yet: the
  write that brings one keeps its mark. A draft that is closed or has changed
  hands, and an address holding a later operation, are left as they are. An
  update without changes writes nothing, and marks nothing.

  On other content than the form was opened on (each draft's `content_id`)
  the save is refused, with a changeset that `content_replaced?/1`. Name the
  saving account's draft also when nothing of it was collected.

  The save of the working copy `copy` ends it (`end_copy/2`), also one that changes
  nothing in the entry. `copy` is what its form says it shows, in a draft's header, and
  not what `flushes` say: a session that is gone names none. The save of one that is
  over is refused (`copy_over?/1`), and so is that of a copy of another entry.
  """
  @spec collect(Changeset.t(), [flush()], RecoveryDraft.t() | nil) :: Changeset.t()
  def collect(changeset, flushes, copy \\ nil)
  def collect(changeset, [], nil), do: changeset

  def collect(changeset, flushes, copy) do
    # Without changes an update has no transaction of its own to end it in
    changeset = if copy, do: %{changeset | repo_opts: [force: true] ++ changeset.repo_opts}, else: changeset

    Changeset.prepare_changes(changeset, fn %{data: %schema{id: id}} = changeset ->
      # Before the drafts, as a flush does. The update that follows can need
      # this lock (a changed slug), and would wait for a flush waiting for us.
      hold_entry(schema, id, :update, Brando.Drafts.scope())

      with true <- Enum.all?(flushes, &hold_content(&1.draft)) || {:error, :content_replaced},
           :ok <- end_collected_copy(copy, id, flushes) do
        mark_collected(id, flushes)
        changeset
      else
        {:error, :content_replaced} -> refuse_replaced(changeset)
        {:error, reason} -> Changeset.add_error(changeset, :id, "can't be saved from this copy", validation: reason)
      end
    end)
  end

  defp end_collected_copy(nil, _id, _flushes), do: :ok

  defp end_collected_copy(copy, id, flushes) do
    if Enum.all?([copy | Enum.map(flushes, & &1.draft)], &(&1.entry_id == id)),
      do: end_copy(copy, :settled),
      else: {:error, :another_entry}
  end

  @doc """
  Ends the working copy `draft` is of, `draft.copy_id`, for its owner, in the
  transaction that writes it over the entry and holds the entry's row. Whoever comes
  after finds the receipt: `{:error, :copy_over}`.

  What a save didn't take is unsaved work on the entry from then on (`:settled`).
  Activating a revision from the copy puts away all that is in it (`:discarded`). On
  other content than the copy was opened on neither is touched.
  """
  @spec end_copy(RecoveryDraft.t(), :settled | :discarded) :: :ok | {:error, :copy_over | :content_replaced}
  def end_copy(%RecoveryDraft{copy_id: id} = draft, status \\ :discarded) when id != nil do
    cond do
      not hold_content(draft) -> {:error, :content_replaced}
      ended(draft) -> {:error, :copy_over}
      true -> write_end(draft, status)
    end
  end

  defp write_end(draft, status) do
    hold_entry(User, draft.owner_id, :share, "public")
    open = Repo.all(from(d in RecoveryDraft, where: ^copy_of(draft), where: d.status == :open, select: d.id), @no_log)
    lock_headers([draft.id | open])
    Repo.update_all(from(d in RecoveryDraft, where: d.id in ^open), [set: [copy_id: nil]], @no_log)
    Enum.each(open, if(status == :settled, do: &close_if_empty(&1, status), else: &close(&1, status)))
    insert_closed!(draft, status)
    :ok
  end

  @doc "Whether the working copy `id` of the entry and account in `identity` has ended (`end_copy/2`)."
  @spec copy_ended?(map(), Ecto.UUID.t()) :: boolean()
  def copy_ended?(identity, id), do: ended(Map.put(identity, :copy_id, id)) != nil

  @doc """
  The open drafts that have what was done in the working copy `id` of an entry, with
  their `edits`, the last one last. A session that is interrupted as it goes on from
  one leaves a part of it there.
  """
  @spec of_copy(map(), Ecto.UUID.t()) :: [RecoveryDraft.t()]
  def of_copy(identity, id) do
    from(d in RecoveryDraft, where: ^copy_of(Map.put(identity, :copy_id, id)), where: d.status == :open)
    |> Repo.all(@no_log)
    |> with_edits()
    |> Enum.reject(&(&1.edits == []))
    |> Enum.sort_by(&latest/1, DateTime)
  end

  # How the working copy that `draft` is of has ended, by its receipt
  defp ended(%{copy_id: nil}), do: nil

  defp ended(draft),
    do:
      Repo.one(
        from(d in RecoveryDraft, where: ^copy_of(draft), where: d.status != :open, select: d.status),
        @no_log
      )

  defp copy_of(draft), do: draft |> Map.take([:owner_id, :scope, :entry_type, :entry_id, :copy_id]) |> Map.to_list()

  defp refuse_replaced(changeset),
    do: Changeset.add_error(changeset, :id, "belongs to content that was replaced", validation: :content_replaced)

  @doc "Whether a save was refused because an environment copy replaced the content its form was opened on."
  @spec content_replaced?(Changeset.t()) :: boolean()
  def content_replaced?(%Changeset{errors: errors}) do
    match?({_message, [validation: :content_replaced]}, errors[:id])
  end

  @doc "Whether a save was refused because it is of a working copy that has been saved or activated from (`end_copy/2`)."
  @spec copy_over?(Changeset.t()) :: boolean()
  def copy_over?(%Changeset{errors: errors}), do: match?({_message, [validation: :copy_over]}, errors[:id])

  @doc "Whether a save was refused because what it holds is of a copy of another entry (`collect/3`)."
  @spec another_entry?(Changeset.t()) :: boolean()
  def another_entry?(%Changeset{errors: errors}), do: match?({_message, [validation: :another_entry]}, errors[:id])

  defp mark_collected(entry_id, flushes) do
    flushes = Enum.reject(flushes, &((&1[:edits] || []) == []))
    # A new header needs its owner's row, which comes before any draft. Not
    # waited for: the entry being saved can be an account itself, and two
    # accounts saving each other's edits would deadlock. One is held only by a
    # save of that account, or its purge, and costs a mark.
    owners = flushes |> Enum.map(& &1.draft.owner_id) |> Enum.uniq()
    owners = Enum.filter(owners, &hold_entry(User, &1, :share_if_free, "public"))
    headers = flushes |> Enum.map(& &1.draft.id) |> lock_headers()

    for %{draft: draft, edits: edits} <- flushes,
        id = marked_header(headers[draft.id], %{draft | entry_id: entry_id, creation_id: nil}, owners),
        do: put_marks(id, edits)
  end

  # One the last save settled a moment ago, before the session heard of it: the
  # draft that goes on from it takes the mark along (`take_marks/1`)
  defp marked_header(%{status: status, writer: writer}, %{writer: writer, id: id}, _owners)
       when status in [:open, :settled],
       do: id

  defp marked_header(nil, draft, owners),
    do: if(draft.owner_id in owners, do: insert_closed!(%{draft | copy_id: nil}))

  defp marked_header(_closed_or_taken, _draft, _owners), do: nil

  # An edit that has not arrived has a row of its own, below every operation
  @not_arrived 0

  defp put_marks(draft_id, edits) do
    now = DateTime.utc_now()

    rows =
      for {address, operation} <- Map.new(edits, &{&1.address, &1.operation}),
          do: %{draft_id: draft_id, address: address, operation: @not_arrived, collected: operation, updated_at: now}

    taken =
      from(e in RecoveryEdit,
        where: e.operation <= fragment("EXCLUDED.collected"),
        update: [set: [collected: fragment("greatest(?, EXCLUDED.collected)", e.collected)]]
      )

    Repo.insert_all(RecoveryEdit, rows, [on_conflict: taken, conflict_target: [:draft_id, :address]] ++ @no_log)
    :ok
  end

  # What a save took of a draft before its first write, and of the draft this
  # one continues before that one closed
  defp take_marks(draft) do
    marks =
      from(e in RecoveryEdit,
        join: d in assoc(e, :draft),
        where: d.owner_id == ^draft.owner_id and d.entry_type == ^draft.entry_type and d.status == :settled,
        where: d.next_id == ^draft.id and d.writer == ^draft.writer and not is_nil(e.collected),
        group_by: e.address,
        select: %{address: e.address, operation: max(e.collected)}
      )

    put_marks(draft.id, Repo.all(marks, @no_log))
  end

  @doc """
  Makes the insert of `changeset` the only first save of the new entry
  `flush.draft.creation_id` names.

  It takes the entry's ID inside the insert's transaction and leaves it on
  the creation's draft as a receipt, or on a closed draft of its own when
  that one is not stored yet. A second first save, at the same time or after
  a callback failed, finds the receipt and is refused with a changeset whose
  `saved_entry/1` is the entry. Every open draft of the new entry is one of
  the entry's from then on. The collected edits are marked, and other
  content than the form was opened on refused, as `collect/2` does.

  A refused insert returns the changeset with the ID it had taken: pass it
  through `clear_reserved_id/1`. An entry whose ID no sequence gives is
  inserted without a receipt.
  """
  @spec first_save(Changeset.t(), flush()) :: Changeset.t()
  def first_save(changeset, %{draft: %RecoveryDraft{} = draft} = flush) do
    Changeset.prepare_changes(changeset, fn %{data: %schema{}} = changeset ->
      hold_table(schema, draft.scope)

      if hold_content(draft) do
        hold_entry(User, draft.owner_id, :share, "public")
        hold_creation(draft)
        create_once(changeset, schema, flush)
      else
        refuse_replaced(changeset)
      end
    end)
  end

  defp create_once(changeset, schema, flush) do
    case created_entry(schema, flush.draft) do
      id when is_integer(id) ->
        Changeset.add_error(changeset, :id, "has already been saved", validation: :first_save, entry_id: id)

      _none ->
        reserve(changeset, schema, flush)
    end
  end

  defp reserve(changeset, schema, flush) do
    case changeset.changes[:id] || Repo.next_id(schema) do
      nil ->
        changeset

      id ->
        %{flush.draft | entry_id: id} |> write_receipt() |> put_marks(flush[:edits] || [])
        Changeset.put_change(changeset, :id, id)
    end
  end

  defp write_receipt(draft) do
    %{writer: writer, content_id: content_id} = draft
    creation = from(d in RecoveryDraft, where: d.creation_id == ^draft.creation_id)
    open = from(d in creation, where: is_nil(d.entry_id) and d.status == :open)
    headers = lock_headers([draft.id | Repo.all(from(d in open, select: d.id), @no_log)])

    # An earlier receipt that did not count makes room for this one
    Repo.update_all(from(d in creation, where: not is_nil(d.entry_id)), [set: [creation_id: nil]], @no_log)

    receipt_id =
      if match?(%{status: :open, writer: ^writer, content_id: ^content_id}, headers[draft.id]) do
        update_header(draft.id, entry_id: draft.entry_id, creation_id: draft.creation_id)
        draft.id
      else
        insert_closed!(draft)
      end

    # What other sessions had for the new entry goes on with it
    Repo.update_all(open, [set: [entry_id: draft.entry_id, creation_id: nil]], @no_log)
    receipt_id
  end

  # What a save says of a draft that is not stored, for its first write to find
  defp insert_closed!(draft, status \\ :settled) do
    header = Map.take(draft, @belongs ++ [:entry_id, :creation_id, :copy_id, :writer])
    closed = %{id: Ecto.UUID.generate(), next_id: draft.id, status: status, closed_at: DateTime.utc_now()}
    Repo.insert!(struct!(RecoveryDraft, Map.merge(header, closed)), @no_log).id
  end

  @doc "The entry a first save was refused for, since it is saved already (`first_save/2`)."
  @spec saved_entry(Changeset.t()) :: integer() | nil
  def saved_entry(%Changeset{errors: errors}) do
    with {_message, opts} <- errors[:id], :first_save <- opts[:validation], do: opts[:entry_id], else: (_ -> nil)
  end

  @doc "A refused insert's changeset without the ID `first_save/2` took for it: no entry has it."
  @spec clear_reserved_id(Changeset.t()) :: Changeset.t()
  def clear_reserved_id(%Changeset{} = changeset), do: Changeset.delete_change(changeset, :id)

  @doc """
  Runs `fun` in a transaction. An error is logged as `what` failed, without
  its message, and returned as `:failed`.
  """
  @spec transaction(String.t(), (-> result)) :: {:ok, result} | {:error, term()} when result: var
  def transaction(what, fun) do
    in_transaction(fun, what)
  rescue
    error -> failed(what, kind(error))
  end

  defp in_transaction(fun, what \\ "Storing recovery edits") do
    Repo.transaction(fun)
  catch
    :exit, _reason -> failed(what, "the database could not be reached")
  end

  defp kind(%Postgrex.Error{postgres: %{code: code}}), do: to_string(code)
  defp kind(error), do: inspect(error.__struct__)

  defp failed(what, kind) do
    Logger.error("[Brando.Drafts] #{what} failed: #{kind}")
    {:error, :failed}
  end
end

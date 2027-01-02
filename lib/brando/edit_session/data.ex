defmodule Brando.EditSession.Data do
  @moduledoc """
  The state of an edit session, as pure functions.

  `Brando.EditSession` is a thin process around this: it orders the messages
  it receives, calls these functions and broadcasts what they return. Keeping
  the rules here means they can be tested without processes, and that the
  replicas in each editor run exactly the same reducer
  (`BrandoAdmin.Components.Form.BlockField.Ops`).

  ## Per block field

  * `base` — the rows the state was built on, as `Ops.from_entry_blocks/1`
    gives them. Joiners compare their own rows with it (`Ops.signature/1`),
    and a rejoiner's lists merge against its rows: it keeps every row's id,
    name and order, which the state keeps only for blocks with unsaved
    work.
  * `state` — `base` plus every unsaved op, in session order.
  * `log` — ops applied while a save is in flight, newest first and each with
    whose it is, so that the save's rebase can replay what arrived after the
    saver read the state.
    Work a rejoining editor carried in (`merge_held/4`) is logged as
    `{:merge_held, held, held_base}`, replayed the same way. Empty while
    nobody is saving.
  * `marks` — `%{client => {rev, monotonic_ms}}`, one per save in flight.
  * `rev` — counts the ops applied to the field (and its rebases), so a
    replica can tell a gap from a duplicate.
  * `touched` — by block, and by a block's place, the last revision that changed it
    (`Ops.changed/2`), who made that, and the last one that anybody else did
    (`changed_since/5`).
  * `written` — the last revision that put it on other rows.
  * `begun?` — whether somebody has brought work into the field, or changed
    anything in it. A page that only follows seeds it with the bare rows.
  * `began` — the revisions of earlier sessions the first editor back had seen,
    and the operations in what they held (`began/2`).
  * `seqs` — `%{client => seq}`, the last of each editor's own ops the
    session has handled (applied or rejected). A replica that takes the
    session's state wholesale (a rebase, a resync, a join) drops the pending
    ops up to it: they are in that state already.

  `epoch` changes when the session process is replaced, which resets
  revision numbering.

  ## The pending version

  `version` is the synchronized translation's pending version the unsaved
  state is built on (`Brando.Translations`): the version's id, or `nil` for
  none. It is `:unset` in any other entry, and until somebody brings it. Every
  form in the entry loads this one into its entry fields, so they and the block
  fields hold the same version.

  A field's `state` has the version's changes in it, by nobody. Who seeds the
  field or puts it on other rows gives them along (`t:over/0`): they are made from
  the version each time (`BlockField.Ground`), and never carried. `version` of a
  field says which ones it has.
  """

  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.GoneWork
  alias BrandoAdmin.Components.Form.BlockField.Ground
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Replica
  alias BrandoAdmin.Components.Form.BlockField.Settlement

  require Logger

  # A save's mark lasts until the save is done: its rebase, its failure
  # (`release/2`) or its editor leaving clear it. Only a mark nothing
  # cleared — a save that neither finished nor failed, in an editor still
  # open — expires, after this long, so it stops pinning the log. A slow
  # save keeps its mark however long it takes: without it the rebase would
  # carry the saved changes over as unsaved ones.
  @mark_ttl_ms 15 * 60_000

  defstruct epoch: nil, fields: %{}, version: :unset

  @type field :: atom() | String.t()
  @type version :: Ground.version()
  @typedoc "A pending version's id, and the rows with its changes."
  @type over :: {nil | integer(), Ops.t()} | nil
  @type t :: %__MODULE__{epoch: integer(), fields: %{optional(field()) => map()}, version: version()}

  @doc "A session with no fields yet."
  @spec new(integer()) :: t()
  def new(epoch), do: %__MODULE__{epoch: epoch}

  @doc """
  Add an editor's view of `field`.

  `base` is the rows the editor loaded. `held` is what it shows, built on
  `held_base` (the same rows, unless the editor had to read them again):
  the same as `base` on a fresh open, more than that when a replica comes
  back to a replaced session with unsaved work.

  * An unknown field is seeded with what the editor holds.
  * A known field is joined when the editor loaded the same rows the session
    is built on: the same blocks with the same rows (`row_order`). Work the
    editor holds is carried onto the session's state (`{:merged,
    conflicts}`): a replica that comes back after a crash, after a fresh
    joiner seeded the new session from the database, must not lose what it
    had.
  * Otherwise `:mismatch`: the editor's rows are older or newer than the
    session's, or the editor brings another pending version, and the caller decides
    (see `Brando.EditSession.join/4`). So for an unknown field: a session has one version.

  `opts` are that function's `:seen`, `:confirmed`, `:wrote` and `:over`.
  """
  @spec join(t(), field(), Ops.t(), Ops.t(), Ops.t() | nil, keyword()) ::
          {:seeded | :joined | {:merged, [String.t()]} | :mismatch, t()}
  def join(%__MODULE__{} = data, field, %Ops{} = base, %Ops{} = held, held_base \\ nil, opts \\ []) do
    held_base = held_base || base
    entry = data.fields[field]

    cond do
      not fits?(data, entry, base, opts[:over]) -> {:mismatch, data}
      is_nil(entry) -> seed(data, field, base, {held, held_base}, opts)
      opts[:over] && not entry.begun? -> bring_whole(data, field, held, held_base, opts)
      true -> merge_held(data, field, held, held_base, opts)
    end
  end

  # Who brings no version, as a page on the website, takes what there is
  defp fits?(data, entry, base, over),
    do: (is_nil(entry) or on_same?(entry, base)) and (is_nil(over) or one_version?(data, entry, over))

  # the blocks and their rows: an editor that did not read a save's
  # new row would merge, and later seed, against rows without it
  defp on_same?(%{base: known}, base),
    do: Ops.signature(known) == Ops.signature(base) and known.row_order == base.row_order

  # A session has one version: a field is on that, and so is what is brought
  defp one_version?(data, nil, {version, _ops}), do: data.version in [:unset, version]
  defp one_version?(data, %{version: own}, {version, _ops}), do: own == version and data.version == version

  # Over a version nothing is carried. Nobody has done anything here yet, so what
  # is held is all there is. A save that runs has read none of it, and has to ask what is
  # unsaved (`:unmarked`).
  defp bring_whole(data, field, held, held_base, opts) do
    if nothing?(held, held_base) do
      merge_held(data, field, held, held_base, opts)
    else
      entry = Map.fetch!(data.fields, field)
      rev = entry.rev + 1
      state = Ops.keep_rows(held, opts[:wrote] || [])
      touched = touch(entry, state, rev, nil)
      entry = %{entry | state: state, rev: rev, log: [], marks: %{}, begun?: true, touched: touched}
      {{:merged, []}, data |> put_field(field, begin_with(entry, opts)) |> put_version(field, elem(opts[:over], 0))}
    end
  end

  defp seed(data, field, base, {held, held_base}, opts) do
    {version, clean} = opts[:over] || {:unset, base}

    {state, conflicts} =
      cond do
        nothing?(held, held_base) -> {%{clean | synced?: held.synced?}, []}
        held_base in [base, clean] -> {held, []}
        true -> Ops.carry(held, held_base, base)
      end

    entry = %{new_field(base, Ops.keep_rows(state, opts[:wrote] || [])) | begun?: not nothing?(held, held_base)}
    data = put_field(data, field, begin_with(entry, opts))
    data = if opts[:over], do: put_version(data, field, version), else: data
    {if(conflicts == [], do: :seeded, else: {:merged, conflicts}), data}
  end

  defp put_version(data, field, version),
    do: update_field(%{data | version: version}, field, &%{&1 | version: version})

  # What a session goes on from tells later who has the later of two changes
  # (`BlockField.LateWork`): what the joiner had `:seen`, and the operations in it.
  # An unconfirmed one gets its place here.
  defp begin_with(entry, opts) do
    if seen = opts[:seen] do
      seen = if Replica.covers?(entry.began.seen, seen), do: entry.began.seen, else: seen
      %{entry | began: %{seen: seen, known: List.wrap(opts[:confirmed])}}
    else
      entry
    end
  end

  @doc "What `field` began with: the revisions its first editor had `:seen`, and the ids of the operations `:known` then."
  @spec began(t(), field()) :: %{seen: [Replica.view()], known: [term()]}
  def began(%__MODULE__{} = data, field) do
    case data.fields do
      %{^field => %{began: began}} -> began
      _ -> %{seen: [], known: []}
    end
  end

  @doc """
  Carry the work an editor holds (`held`, built on `held_base`) onto the
  session's state of a known field. Nothing to carry is `:joined`. The table
  rows it knows to be removed count as work: another editor who came back
  first can still have typed in one. So do the blocks whose rows it can name
  as they were before a save: the ones its first save wrote (`:wrote`), and
  the ones that had other rows when it loaded them. The state has to know
  the names of their rows, or its next change would leave out the others.
  """
  @spec merge_held(t(), field(), Ops.t(), Ops.t(), keyword()) :: {:joined | {:merged, [String.t()]}, t()}
  def merge_held(%__MODULE__{} = data, field, %Ops{} = held, %Ops{} = held_base, opts \\ []) do
    entry = Map.fetch!(data.fields, field)
    behind = (opts[:wrote] || []) ++ Ops.rewritten(held_base, entry.base)

    if nothing?(held, held_base) and held.removed_rows == %{} and behind == [] do
      {:joined, data}
    else
      held = if nothing?(held, held_base), do: %{held | row_bins: %{}}, else: held

      # The session's rows, not the joiner's: a joiner whose blocks are the
      # session's may have loaded them before a save added rows to them.
      # The base keeps what names every block's rows for this (`keep_rows/2`).
      {state, conflicts} = Ops.carry(held, held_base, entry.state, lists: :merge, rows: entry.base)

      state = Ops.take_rows(state, entry.base, behind)
      rev = entry.rev + 1
      # A save in flight read the state before this merge: its rebase
      # replays the merge, or the work would be lost. Its lists hold the
      # rows the merge kept, which that save may write (`Ops.rejoin_log/3`).
      log = log(entry, rev, fn -> {:merge_held, Ops.rejoin_log(held, entry.state, state), held_base} end)
      begun? = entry.begun? or not nothing?(held, held_base)
      entry = if entry.begun?, do: entry, else: begin_with(entry, opts)
      touched = touch(entry, state, rev, nil)
      entry = %{entry | state: state, rev: rev, log: log, begun?: begun?, touched: touched}
      {{:merged, conflicts}, put_field(data, field, settle_gone(entry, nil))}
    end
  end

  # A pending version's changes are in both. What was in a block or a row that somebody
  # took out is its author's still, though the field shows nothing of it. Once the entry is
  # saved without a row, that is in their draft, or they have discarded it.
  defp nothing?(held, clean) do
    rows_out = for {_uid, rows} <- held.row_bins, {_row, bin} <- rows, not bin.written?, do: bin
    held == clean or (Ops.pristine?(held, clean) and held.bins == %{} and rows_out == [])
  end

  # What a mark's rebase replays: kept only while a save is in flight.
  defp log(%{marks: marks}, _rev, _op) when marks == %{}, do: []
  defp log(%{log: log}, rev, op) when is_function(op, 0), do: [{rev, op.(), nil} | log]
  defp log(%{log: log}, rev, {op, by}), do: [{rev, op, by} | log]

  defp new_field(base, state),
    do: %{
      base: base,
      state: state,
      rev: 0,
      log: [],
      marks: %{},
      seqs: %{},
      touched: %{},
      written: 0,
      version: :unset,
      begun?: false,
      began: %{seen: [], known: []},
      gone: []
    }

  @doc "The last of `client`'s ops the session has handled for `field` (0 for none)."
  @spec seq(t(), field(), term()) :: non_neg_integer()
  def seq(%__MODULE__{} = data, field, client) do
    case data.fields do
      %{^field => %{seqs: seqs}} -> Map.get(seqs, client, 0)
      _ -> 0
    end
  end

  @doc "`client` is a new replica of `field`, whose ops are counted from the start."
  @spec reset_seq(t(), field(), term()) :: t()
  def reset_seq(%__MODULE__{} = data, field, client),
    do: update_field(data, field, fn entry -> %{entry | seqs: Map.delete(entry.seqs, client)} end)

  @doc "Note that `client`'s op `seq` for `field` was handled, applied or not."
  @spec note_seq(t(), field(), term(), non_neg_integer()) :: t()
  def note_seq(%__MODULE__{} = data, field, client, seq) do
    update_field(data, field, fn entry -> %{entry | seqs: Map.put(entry.seqs, client, seq)} end)
  end

  @doc "The current state of `field`, or `nil`."
  @spec state(t(), field()) :: Ops.t() | nil
  def state(%__MODULE__{} = data, field) do
    case data.fields do
      %{^field => %{state: state}} -> state
      _ -> nil
    end
  end

  @doc "Forgets what `account` had in rows that were taken out and are saved without (`Ops.forget_rows_out/2`)."
  @spec forget_rows_out(t(), {term(), String.t()}) :: t()
  def forget_rows_out(%__MODULE__{} = data, account) do
    Enum.reduce(Map.keys(data.fields), data, fn field, data ->
      update_field(data, field, fn entry -> %{entry | state: Ops.forget_rows_out(entry.state, account)} end)
    end)
  end

  ## What is in blocks that are gone (`BlockField.GoneWork`)

  @doc "What there is of it in `field`, the latest first."
  @spec gone(t(), field()) :: [GoneWork.t()]
  def gone(%__MODULE__{fields: fields}, field), do: if(entry = fields[field], do: entry.gone, else: [])

  @doc """
  Adds `gone`, which is later than what there is, without what `field` has or knows of
  already: what somebody took out is in `Ops`.
  """
  @spec put_gone(t(), field(), [GoneWork.t()]) :: t()
  def put_gone(%__MODULE__{} = data, field, gone) do
    update_field(data, field, fn entry ->
      gone = unknown(entry, gone)
      %{entry | gone: gone ++ GoneWork.without(entry.gone, gone)}
    end)
  end

  defp unknown(entry, gone) do
    out = for {was, authors, _by} <- Ops.taken_out(entry.state), one <- GoneWork.new(was, authors, %{}, :all), do: one
    known = Enum.flat_map(out ++ entry.gone, &GoneWork.operations/1)
    Enum.flat_map(gone, &GoneWork.lacking(&1, entry.state, nil, known))
  end

  @doc "Forgets what `account` had in the blocks `uids` of it."
  @spec forget_gone(t(), field(), {term(), String.t()}, [String.t()]) :: t()
  def forget_gone(%__MODULE__{} = data, field, account, uids) do
    update_field(data, field, fn entry ->
      %{entry | gone: Enum.flat_map(entry.gone, &GoneWork.forget(&1, account, uids))}
    end)
  end

  @doc """
  Keeps what was unsaved in the blocks that `field` has lost since `before`, and in those
  somebody had taken out, now that the entry is written without them. In the blocks `lost`
  nobody's was part of that, and in the others not what anybody but `by`, who wrote it, had:
  a revision replaces what there was. `saved` is as in `BlockField.Recovery.work/5`.
  """
  @spec lose(t(), t(), field(), [String.t()], term(), map()) :: t()
  def lose(%__MODULE__{} = data, %__MODULE__{} = before, field, lost, by, saved) do
    case {state(before, field), state(data, field)} do
      {%Ops{} = was, %Ops{} = now} ->
        taken_out = for {was, authors, by} <- Ops.taken_out(was), do: {was, authors, {:except, by}}
        gone = gone_with(was, now, lost, by) ++ taken_out
        gone = Enum.flat_map(gone, fn {was, authors, whose} -> GoneWork.new(was, authors, saved, whose) end)

        # What came late for one that somebody had taken out is later than that
        data
        |> settle_gone(field, nil)
        |> update_field(field, &%{&1 | gone: &1.gone ++ GoneWork.without(unknown(&1, gone), &1.gone)})

      _ ->
        data
    end
  end

  defp gone_with(was, now, lost, by) do
    for uids <- Ops.gone_blocks(was, now) do
      whose = if Enum.any?(uids, &(&1 in lost)), do: :all, else: {:except, by}
      {was, Map.new(uids, &{&1, Ops.marks(was, &1)}), whose}
    end
  end

  # What is back, now that `by` has made an operation
  defp settle_gone(data, field, by), do: update_field(data, field, &settle_gone(&1, by))
  defp settle_gone(%{gone: []} = entry, _by), do: entry
  defp settle_gone(entry, by), do: %{entry | gone: Enum.flat_map(entry.gone, &GoneWork.lacking(&1, entry.state, by))}

  @doc "The rows the state of `field` is built on, or `nil`."
  @spec base(t(), field()) :: Ops.t() | nil
  def base(%__MODULE__{} = data, field) do
    case data.fields do
      %{^field => %{base: base}} -> base
      _ -> nil
    end
  end

  @doc "Whether somebody has brought work into `field`, or changed anything in it."
  @spec begun?(t(), field()) :: boolean()
  def begun?(%__MODULE__{} = data, field), do: match?(%{^field => %{begun?: true}}, data.fields)

  @doc "The revision of `field` (0 for an unknown field)."
  @spec rev(t(), field()) :: non_neg_integer()
  def rev(%__MODULE__{} = data, field) do
    case data.fields do
      %{^field => %{rev: rev}} -> rev
      _ -> 0
    end
  end

  @doc """
  What has come between since `client` compared `ops` with `field` as it was at `rev` in
  `epoch`: `:saved` when rows were written that it is built on, `:joined` when somebody
  else has changed a block that they change, or its place, or taken out what they need.
  Nil when they still stand. What others do elsewhere says nothing of them.
  """
  @spec changed_since(t(), field(), {integer(), non_neg_integer()}, [Ops.op()], term()) :: :saved | :joined | nil
  def changed_since(%__MODULE__{} = data, field, {epoch, rev}, ops, client) do
    entry = Map.fetch!(data.fields, field)

    cond do
      data.epoch != epoch or entry.written > rev -> :saved
      entry.rev > rev and touched?(entry, rev, ops, client) -> :joined
      true -> nil
    end
  end

  defp touched?(entry, rev, ops, client) do
    made =
      Enum.reduce_while(ops, entry.state, fn op, state ->
        case safe_apply(state, op, nil) do
          {:ok, state} -> {:cont, state}
          {:error, _reason} -> {:halt, nil}
        end
      end)

    is_nil(made) or Enum.any?(Ops.changed(entry.state, made), &(by_others(entry.touched[&1], client) > rev))
  end

  defp by_others(nil, _client), do: 0
  defp by_others({_rev, client, others}, client), do: others
  defp by_others({rev, _another, _others}, _client), do: rev

  # What `state` changes, by `client`, nil when it is nobody's alone
  defp touch(entry, state, rev, client) do
    for changed <- Ops.changed(entry.state, state), reduce: entry.touched do
      touched -> Map.put(touched, changed, {rev, client, by_others(touched[changed], client)})
    end
  end

  @doc """
  Apply one op to `field`. On success the revision moves on by one and the
  op is what replicas apply. A rejected op changes nothing.

  An op that raises is rejected as well: one malformed op must not take the
  session, and with it every editor's unsaved work, down. `by` is who made it
  (`Ops.apply_op/3`).
  """
  @spec apply_op(t(), field(), Ops.op(), {term(), non_neg_integer()} | nil, Authors.by()) :: {:ok, t()} | {:error, term()}
  def apply_op(%__MODULE__{} = data, field, op, origin \\ nil, by \\ nil) do
    with %{} = entry <- Map.get(data.fields, field, {:error, {:unknown_field, field}}),
         {:ok, state} <- safe_apply(entry.state, op, by) do
      rev = entry.rev + 1
      touched = touch(entry, state, rev, origin && elem(origin, 0))
      entry = %{entry | state: state, rev: rev, log: log(entry, rev, {op, by}), begun?: true, touched: touched}
      data = put_field(data, field, settle_gone(entry, by))

      case origin do
        {client, seq} -> {:ok, note_seq(data, field, client, seq)}
        nil -> {:ok, data}
      end
    end
  end

  defp safe_apply(state, op, by) do
    Ops.apply_op(state, op, by)
  rescue
    error ->
      Logger.error("[EditSession] op #{inspect(elem(op, 0))} raised: " <> Exception.message(error))
      {:error, :invalid_op}
  end

  @doc """
  Note that `client` is about to save `field` from the current state, so the
  ops after this revision are kept for its rebase.
  """
  @spec mark_save(t(), field(), term(), integer()) :: t()
  def mark_save(%__MODULE__{} = data, field, client, now) do
    update_field(data, field, fn entry ->
      %{entry | marks: Map.put(expire_marks(entry.marks, now), client, {entry.rev, now})}
    end)
  end

  @doc "Whether somebody has read `field` for a save that isn't over (`mark_save/4`)."
  @spec saving?(t(), field()) :: boolean()
  def saving?(%__MODULE__{fields: fields}, field),
    do: Enum.any?(fields[field].marks, fn {client, _mark} -> is_pid(client) end)

  @doc "The blocks that something was done in since `client` read `field` for its save (`mark_save/4`)."
  @spec since_mark(t(), field(), term()) :: [String.t()]
  def since_mark(%__MODULE__{fields: fields}, field, client) do
    case fields[field] do
      %{marks: %{^client => {read, _at}}, log: log} ->
        for {rev, op, _by} <- log, rev > read, uid <- Ops.op_uids(op), do: uid

      _unread ->
        []
    end
  end

  @doc "Forget the save `client` had in flight on any field: it failed."
  @spec release(t(), term()) :: t()
  def release(%__MODULE__{} = data, client) do
    Enum.reduce(Map.keys(data.fields), data, fn field, data ->
      update_field(data, field, fn entry -> prune(%{entry | marks: Map.delete(entry.marks, client)}) end)
    end)
  end

  @doc "Forget the saves `client` had in flight (it left, or its save failed)."
  @spec drop_client(t(), term()) :: t()
  def drop_client(%__MODULE__{} = data, client) do
    Enum.reduce(Map.keys(data.fields), data, fn field, data ->
      update_field(data, field, fn entry ->
        prune(%{entry | marks: Map.delete(entry.marks, client), seqs: Map.delete(entry.seqs, client)})
      end)
    end)
  end

  @doc """
  Forget saves that never rebased (failed, or abandoned), so their marks stop
  pinning the log. The session calls this on a timer.
  """
  @spec expire(t(), integer()) :: t()
  def expire(%__MODULE__{} = data, now) do
    Enum.reduce(Map.keys(data.fields), data, fn field, data ->
      update_field(data, field, fn entry -> prune(%{entry | marks: expire_marks(entry.marks, now)}) end)
    end)
  end

  @doc """
  Move `field` onto `new_base`, rows that were just written.

  * `{:client, client}` — `client` saved the state it read at the revision it
    marked then (`mark_save/4`). The ops after that are replayed onto the saved
    rows. What was there before is in them now, but for `left`: what the save did
    not store (`BlockField.Settlement`). Of that, what is still pending is made
    again on the rows first.
  * `:carry` — a page that joined has read other rows than the session has. All
    unsaved work is carried over with `Ops.carry/3`.

  A translation's field goes on with the pending version there is now (`over`).
  Nothing of an earlier one may stay, so it is never carried: `{:error, :unmarked}`
  says that there is no record of what the save read, and what is unsaved has to be
  told anew (`Settlement.unsaved/5`). Without `over` the entry has none any more, and
  what the last one had is carried as any unsaved change.

  The rebase counts as one revision. Returns the data and the blocks whose
  unsaved work could not be carried (`Ops.carry/3`).
  """
  @spec rebase(
          t(),
          field(),
          Ops.t(),
          {:client, term()} | :carry,
          integer(),
          Settlement.left(),
          over()
        ) :: {:ok, t(), [String.t()]} | {:error, :unmarked}
  def rebase(%__MODULE__{} = data, field, %Ops{} = new_base, mode, now \\ 0, left \\ [], over \\ nil) do
    {version, clean} = over || {:unset, new_base}
    entry = data.fields[field]

    cond do
      entry == nil ->
        entry = %{new_field(new_base, clean) | rev: 1}
        {:ok, data |> put_field(field, entry) |> put_version(field, version), []}

      over != nil and not marked?(entry, mode) ->
        {:error, :unmarked}

      true ->
        {state, conflicts, marks} = rebased_state(entry, clean, mode, now, left)
        # What names the rows stays for blocks that had unsaved work when the save
        # read them, for blocks whose rows it changed, as ops made before name the
        # rows there were, and for the ones that had it for an editor who is behind
        # (`merge_held/5`)
        kept = Ops.edited(entry.state) ++ Ops.rewritten(entry.base, new_base) ++ Map.keys(entry.state.row_order)
        state = Ops.keep_rows(state, kept)
        rev = entry.rev + 1
        entry = prune(%{entry | base: new_base, state: state, marks: marks, rev: rev, written: rev, touched: %{}})
        {:ok, data |> put_field(field, entry) |> put_version(field, version), conflicts}
    end
  end

  defp marked?(entry, {:client, client}), do: is_map_key(entry.marks, client)
  defp marked?(_entry, :carry), do: false

  defp rebased_state(entry, rows, {:client, client}, now, left) do
    case Map.get(entry.marks, client) do
      {rev, _at} ->
        # Work in a block the save removed has nowhere to go: it is a conflict, as
        # when another writer removed it
        left = Enum.filter(left, fn {_op, authors} -> Ops.pending?(entry.state, authors) end)
        written = Settlement.written(rows, entry.state, entry.base)

        {state, conflicts} =
          entry.log
          |> Enum.filter(fn {op_rev, _op, _by} -> op_rev > rev end)
          |> Enum.reverse()
          |> Enum.reduce(Settlement.make_again(written, left, entry.state), &replay(&1, entry.state, &2))

        {state, Enum.uniq(conflicts), entry.marks |> Map.delete(client) |> expire_marks(now)}

      nil ->
        # No record of what the save read (it took longer than the mark
        # lives): treat the rows as written by someone else.
        {state, conflicts, marks} = rebased_state(entry, rows, :carry, now, left)
        {state, conflicts, Map.delete(marks, client)}
    end
  end

  defp rebased_state(entry, rows, :carry, now, _left) do
    {state, conflicts} = Ops.carry(entry.state, entry.base, rows)
    {state, conflicts, expire_marks(entry.marks, now)}
  end

  defp replay({_rev, {:merge_held, held, held_base}, _by}, _was, {state, conflicts}) do
    {state, gone} = Ops.carry(held, held_base, state, lists: :merge)
    {state, gone ++ conflicts}
  rescue
    error ->
      Logger.error("[EditSession] replaying a rejoin raised: " <> Exception.message(error))
      {state, conflicts}
  end

  # What its author has done over since is the later operation's to keep. A copy of a block
  # that was brought back has the operations that were in it.
  defp replay({_rev, op, by}, was, {state, conflicts}) do
    authors = Ops.authors_by(was, by)
    authors = if elem(op, 0) == :carry, do: authors, else: Map.take(authors, Ops.op_uids(op))
    {state, gone} = Settlement.make_again(state, [{op, authors}], was, by)
    {state, gone ++ conflicts}
  end

  @mark_check_ms 30_000

  @doc "How often the session expires marks of saves that never rebased."
  def mark_check_ms, do: @mark_check_ms

  # Keep only the log the remaining saves need.
  defp prune(%{marks: marks} = entry) when marks == %{}, do: %{entry | log: []}

  defp prune(%{marks: marks, log: log} = entry) do
    oldest = marks |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.min()
    %{entry | log: Enum.filter(log, fn {rev, _, _} -> rev > oldest end)}
  end

  defp expire_marks(marks, now) do
    marks |> Enum.reject(fn {_client, {_rev, at}} -> now - at > @mark_ttl_ms end) |> Map.new()
  end

  defp put_field(data, field, entry), do: %{data | fields: Map.put(data.fields, field, entry)}

  defp update_field(data, field, fun) do
    case data.fields do
      %{^field => entry} -> put_field(data, field, fun.(entry))
      _ -> data
    end
  end
end

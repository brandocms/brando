defmodule Brando.EditSession.Flush do
  @moduledoc """
  Writes an edit session's unsaved work to `Brando.Drafts`, for each account
  and named form by itself (`Brando.EditSession.Recovery` says what).

  The session calls `changed/1` when it has taken something. Unless a flush
  runs already, one starts a second after the last one, or at once when an
  editor leaves, a save has settled or a tab hands over (`now/1`). A task
  makes the write, so typing never waits for the database. Once it has
  committed, the forms of that account hear which of their pages' pushes are
  stored: nothing says so before.

  A write that fails is made again, later each time, and the forms are told.
  One account's waits by itself. The session doesn't stop while work of its
  editors is unwritten that can be written. When its node stops, it waits for
  the write that is under way and makes the last one itself (`finish/1`).

  A session that replaces one that died, or that a new entry's first save
  leads to, goes on from the drafts of the one before it: its first flush
  takes them (`Brando.Drafts.Store.take_over/2`). What that one still has is in
  the forms that went on, so it writes nothing after that.

  This is a part of the session's state (`session.recovery`), and a session no
  form has joined with a place to store in (`open/2`) writes nothing.
  """

  alias Brando.Drafts
  alias Brando.Drafts.Modules
  alias Brando.EditSession.Data
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Recovery
  alias Brando.Tenant
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.TypedInput

  require Logger

  @tasks Brando.EditSession.Tasks
  @registry Brando.EditSession.Registry

  defstruct header: nil,
            state: nil,
            # what the block fields' rows have where somebody changed them, by field
            saved: %{},
            # the last input of each page that was taken, by block and field
            streams: %{},
            # the named form each account was last in
            forms: %{},
            # the working copy it is, and whether anybody has changed something in it
            # since it was opened
            copy: nil,
            worked_on?: false,
            # the tokens of sessions this one goes on from, and the accounts
            # whose forms were in one, and brought what they had there
            before: [],
            came: MapSet.new(),
            # the last push of each page that was taken, and that was stored
            received: %{},
            covered: %{},
            # accounts whose work can never be stored
            refused: MapSet.new(),
            # edits whose value can't be made or held (`Recovery.unread/1`)
            unread: %{},
            # accounts whose forms were told that all their draft has is on offer
            kept: [],
            # whose unsaved work each page was last told of
            told: %{},
            job: nil,
            # when the next write starts, `{timer, at}`
            timer: nil,
            started_at: nil,
            # accounts whose write failed, how often and when it is made again,
            # and `:take_over`
            delays: %{},
            waiting: []

  @type t :: %__MODULE__{}

  @typedoc """
  What a form hears, in `{:edit_text, session, {:recovery, event}}`:

    * `%{status: :stored, draft: id, number: n, unsaved?: _, kept?: _, moving: ids}`:
      everything its account had is stored, in the draft `id` and up to push `n` of the
      page, and whether it is unsaved work at all. `kept?` when all of it is work somebody
      took out, which is on offer by now. `moving` names the drafts whose
      restored edits are still to be emptied there;
    * `%{status: :restored, source: id, moving: ids}`: the answer to
      `Brando.EditSession.restored/3`;
    * `%{status: :another, draft: id}`: somebody else closed or took its draft,
      and what is unwritten goes to this one;
    * `%{status: :unsaved, by: ids}`: the accounts that have unsaved work here now, which
      every form hears;
    * `%{status: :failed}`, to be tried again, and `%{status: :refused, reason: _}`,
      which can never be stored.
  """
  @type event :: map()

  @doc "The supervisor of the writes. It starts before the sessions, and stops after them."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts), do: Supervisor.child_spec({Task.Supervisor, name: @tasks}, id: @tasks)

  @spec new() :: t()
  def new, do: %__MODULE__{state: Recovery.new()}

  @doc """
  A form joined that says where its work is stored: the `:header` its drafts
  share, the token of the session it was in before this one (`:before`), and
  the working copy it shows (`:copy`).
  """
  def open(session, %{recovery: %{header: %{} = header} = opts} = client) do
    recovery = session.recovery
    # Who may not change the entry brings nothing of what was in that session, but for a
    # tab that shows a working copy: the drafts are for whoever does
    brings? = not client.read_only or opts[:copy] != nil
    before = if brings?, do: List.wrap(opts[:before]) -- [recovery.state.writer], else: []
    # For the one before, if it is still there (`result/3`)
    for writer <- before, do: Registry.register(@registry, {:goes_on_from, writer}, nil)

    put(session, %{
      recovery
      | header: recovery.header || header,
        forms: Map.put(recovery.forms, client.user_id, client.form),
        copy: opts[:copy] || recovery.copy,
        worked_on?: recovery.worked_on? or opts[:worked_on?] == true,
        before: Enum.uniq(recovery.before ++ before),
        came: if(before == [], do: recovery.came, else: MapSet.put(recovery.came, account(client)))
    })
    |> changed()
  end

  def open(session, _client), do: session

  @doc """
  Somebody has changed something. A working copy is stored from then on, with what it
  got from its revision: one that is only looked at is nothing to come back to.
  """
  def worked_on(session), do: put(session, %{session.recovery | worked_on?: true})

  @doc "Whether the draft `id` is an account's here, or its edits are on their way from it."
  def writes?(session, %{id: id, writer: writer}) do
    recovery = session.recovery
    going = for {account, %{moves: %{^id => _}}} <- recovery.state.drafts, do: account
    Recovery.writes?(recovery.state, id) or writer in recovery.before or Enum.any?(going, &(id in moving(session, &1)))
  end

  @doc """
  The draft the work of an account goes to, the token that may write to it, and whether
  the session has unsaved work of theirs now, written or not.
  """
  def draft(session, user_id, form) do
    account = {user_id, to_string(form || :default)}
    {_flushes, now} = plan(session, work(session), delayed(session))
    {id, state} = Recovery.draft_id(session.recovery.state, account)

    {%{id: id, writer: state.writer, unsaved?: Recovery.held?(now, account)},
     put(session, %{session.recovery | state: state})}
  end

  defp put(session, recovery), do: %{session | recovery: recovery}
  defp enabled?(session), do: session.recovery.header != nil

  ## When

  @doc "The session has taken something: it is written within a second."
  def changed(%{recovery: %{job: job, started_at: at}, settings: %{flush_interval: interval}} = session) do
    wait = if at, do: at + interval - monotonic(), else: 0
    if enabled?(session) and job == nil, do: schedule(session, wait), else: session
  end

  @doc "The same at once, and with it what waits because it failed."
  def now(session) do
    now = monotonic()
    delays = Map.new(session.recovery.delays, fn {whose, delay} -> {whose, %{delay | until: now}} end)
    session = put(session, %{session.recovery | delays: delays})
    if enabled?(session) and session.recovery.job == nil, do: schedule(session, 0), else: session
  end

  # The earliest one asked for stands
  defp schedule(%{recovery: %{timer: timer} = recovery} = session, wait) do
    at = monotonic() + max(wait, 0)

    case timer do
      {_timer, before} when before <= at ->
        session

      _ ->
        with {timer, _at} <- timer, do: Process.cancel_timer(timer)
        put(session, %{recovery | timer: {Process.send_after(self(), :flush, max(wait, 0)), at}})
    end
  end

  defp monotonic, do: System.monotonic_time(:millisecond)

  # A database that is away is asked again after 1 s, 2 s and so on up to half
  # a minute
  defp delay(session, whose) do
    delays = session.recovery.delays
    failures = if delay = delays[whose], do: delay.failures + 1, else: 1
    until = monotonic() + min(1_000 * Integer.pow(2, failures - 1), 30_000)
    put(session, %{session.recovery | delays: Map.put(delays, whose, %{failures: failures, until: until})})
  end

  defp delayed(%{recovery: %{delays: delays}}) do
    now = monotonic()
    for {whose, %{until: until}} <- delays, until > now, do: whose
  end

  # The next of them to be tried again
  defp wake(%{recovery: %{delays: delays}} = session) do
    if delays == %{},
      do: session,
      else: schedule(session, (delays |> Map.values() |> Enum.map(& &1.until) |> Enum.min()) - monotonic())
  end

  @doc "`from` hears `:ok` once everything the session holds now is stored, or `:error` when it couldn't be."
  def await(session, from) do
    if enabled?(session),
      do: session |> put(%{session.recovery | waiting: [from | session.recovery.waiting]}) |> now(),
      else: tap(session, fn _ -> GenServer.reply(from, :ok) end)
  end

  @doc "Whether something of an editor's is not written yet."
  def unwritten?(session) do
    recovery = session.recovery

    enabled?(session) and
      (recovery.job != nil or recovery.before != [] or
         match?({[_ | _], _}, plan(session, work(session))))
  end

  ## What a client says

  @doc """
  Push `number` of the page of `pid` has been taken. What it changed came before
  this. A push to a component of the form is told of by a message of its own, and
  the next push can overtake that: the highest number stands.
  """
  def received(session, pid, number) do
    if enabled?(session) and is_map_key(session.clients, pid) do
      {count, last} = Map.get(session.recovery.received, pid, {0, nil})
      last = [number, last] |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
      changed(put_in(session.recovery.received[pid], {count + 1, last}))
    else
      session
    end
  end

  @doc "What the saved rows of `field` have where the caller changed them (`BlockField.Recovery.saved_parts/2`)."
  def saved_parts(session, _field, parts) when parts == %{}, do: session

  def saved_parts(session, field, parts) do
    known = Map.get(session.recovery.saved, field, %{})
    # The first to change a part saw what was saved
    merged = Map.merge(parts, known, fn _uid, new, known -> %{known | parts: Map.merge(new.parts, known.parts)} end)
    put_in(session.recovery.saved[field], merged)
  end

  @doc """
  `field` has other rows than it had in the session `before`, and nothing of
  what was unsaved in the blocks `lost`. What was in them, and in the ones and
  the rows somebody took out before, is no part of a save: it is kept for its
  authors.
  """
  def rows_written(session, before, field, lost) do
    if enabled?(session),
      do: session |> keep_lost(before, field, lost) |> forget_saved(field) |> now(),
      else: session
  end

  defp keep_lost(session, before, field, lost) do
    old = Data.state(before.data, field)

    if old == nil or (lost == [] and Ops.taken_out(old) == [] and Ops.rows_out(old) == []) do
      session
    else
      {was, is} = {work(before), work(session)}
      state = Recovery.number(session.recovery.state, was)
      lost = MapSet.new(lost ++ Enum.flat_map(lost, &Ops.descendants(old, &1)))

      state =
        for {account, edits} <- was,
            gone = Map.filter(edits, &lost?(&1, is[account] || %{}, to_string(field), lost)),
            gone != %{},
            reduce: state,
            do: (state -> Recovery.keep(state, account, gone))

      put(session, %{session.recovery | state: state})
    end
  end

  defp lost?({["blocks", field, uid] = address, edit}, now, field, lost),
    do: not is_map_key(now, address) and (Map.get(edit, :gone?, false) or uid in lost)

  defp lost?(_edit, _now, _field, _lost), do: false

  # What is said of the rows before these holds no more, but for the blocks
  # that were taken out
  defp forget_saved(session, field) do
    gone = for {_state, authors, _by} <- Ops.taken_out(Data.state(session.data, field)), uid <- Map.keys(authors), do: uid
    saved = Map.update(session.recovery.saved, field, %{}, &Map.take(&1, gone))
    put(session, %{session.recovery | saved: saved})
  end

  @doc """
  `op` came from the input of a page that `stamp` names. The highest number of
  each page is kept for each field of a block, so that a page which sends its
  typing again changes nothing that was taken already.
  """
  def stamp(session, _field, _op, _client, nil), do: session
  def stamp(session, _field, _op, nil, _stamp), do: session

  def stamp(session, field, op, %{author_id: author}, %{stream: stream, sequence: sequence}) do
    streams =
      for {uid, address} <- BlockField.Recovery.changed(op), reduce: session.recovery.streams do
        streams ->
          key = BlockField.Recovery.stream(stream, address)
          at = {field, uid}
          blocks = Map.get(streams, at, %{})
          Map.put(streams, at, Map.update(blocks, {author, key}, sequence, &max(&1, sequence)))
      end

    put(session, %{session.recovery | streams: streams})
  end

  @doc "Whether `op` is typing a page sends again (`again: true` in its stamp), and all of it was taken already."
  def taken?(session, field, op, %{author_id: author}, %{again: true, stream: stream, sequence: sequence}) do
    changed = BlockField.Recovery.changed(op)

    changed != [] and
      Enum.all?(changed, fn {uid, address} ->
        taken = Map.get(session.recovery.streams, {field, uid}, %{})
        Map.get(taken, {author, BlockField.Recovery.stream(stream, address)}, 0) >= sequence
      end)
  end

  def taken?(_session, _field, _op, _client, _stamp), do: false

  @doc """
  What a colleague has where `op` is typing (`:typed` in its stamp, `TypedInput.unstored/1`) of
  an editor who hasn't seen that, `{:ok, value}`. Nil when they have, when nobody is known to
  have changed it, and where no draft can be stored: nothing would keep what is refused.
  An edit that can't be compared goes in: the session, and every page in it, must not go with it.
  """
  def unseen(session, field, op, %{author_id: id}, %{typed: %{"inputs" => [typed]}}) do
    with true <- enabled?(session),
         [input] <- TypedInput.read(typed, nil, nil),
         {uid, address, value} <- BlockField.PageInput.in_op(op, input),
         {operation, there} when there != value <- Data.last(session.data, field, uid, address),
         held = %{value: there, operation: operation, pending?: true},
         {:by, author, _value} when author != nil <-
           Entry.changed_since(held, id, TypedInput.shown(input, nil), &TypedInput.shows?(there, &1)) do
      {:ok, there}
    else
      _ -> nil
    end
  rescue
    error ->
      Logger.error("[EditSession] comparing an edit raised: " <> Exception.message(error))
      nil
  end

  def unseen(_session, _field, _op, _client, _stamp), do: nil

  @doc "The edits at `addresses` of a client's account were restored from the draft `source`."
  def restored(session, pid, client, source, addresses) do
    account = account(client)

    session =
      put(session, %{session.recovery | state: Recovery.moved(session.recovery.state, account, source, addresses)})

    session = worked_on(session)
    tell(session, pid, %{status: :restored, source: source, moving: moving(session, account)})
    changed(session)
  end

  defp moving(session, account), do: Recovery.moving(session.recovery.state, account, fn -> work(session) end)

  @doc "The operations a save collected, for `Brando.Drafts.collect/2`: `written?` tells its addresses."
  def collected(session, user_id, form, written?) do
    if enabled?(session) do
      account = {user_id, to_string(form || :default)}
      recovery = session.recovery
      {flushes, state} = Recovery.collected(recovery.state, work(session), recovery.header, account, written?)
      {flushes, put(session, %{recovery | state: state})}
    else
      {[], session}
    end
  end

  @doc "An editor left. Their page hears nothing more, and what is theirs is written now."
  def left(session, pid) do
    recovery = session.recovery

    session
    |> put(%{recovery | received: Map.delete(recovery.received, pid), covered: Map.delete(recovery.covered, pid)})
    |> now()
  end

  ## The write

  @doc "The timer says it is time."
  def start(session) do
    session = put(session, %{session.recovery | timer: nil})
    recovery = session.recovery

    cond do
      not enabled?(session) or recovery.job != nil -> session
      recovery.before != [] and :take_over in delayed(session) -> wake(session)
      recovery.before != [] -> run(session, {:take_over, recovery.before}, %{})
      true -> write(session)
    end
  end

  defp write(session) do
    later = delayed(session)
    work = work(session)
    {flushes, state} = plan(session, work, later)
    # One whose time has come and has nothing left to write waits for nothing
    delays = Map.take(session.recovery.delays, later ++ Enum.map(flushes, & &1.account))
    session = session |> put(%{session.recovery | state: state, delays: delays}) |> tell_unread()
    covers = session.recovery.received

    if flushes == [],
      do: session |> cover(covers, &(&1 not in later)) |> settled(work),
      else: run(session, {:store, flushes}, covers)
  end

  # A block whose copy can't be made doesn't stop the rest. Its editor hears that
  # not everything is stored, and their page keeps what it has.
  defp tell_unread(session) do
    unread = Recovery.unread(session.recovery.state)

    for {account, edits} <- unread,
        new = Map.drop(edits, Map.keys(session.recovery.unread[account] || %{})),
        new != %{} do
      kinds = new |> Map.values() |> Enum.uniq() |> Enum.map_join(", ", &inspect/1)
      Logger.error("Unsaved work could not be stored: #{map_size(new)} edits (#{kinds})")
      tell(session, account, %{status: :failed})
    end

    put(session, %{session.recovery | unread: unread})
  end

  defp plan(session, work, later \\ []) do
    recovery = session.recovery
    Recovery.plan(recovery.state, work, recovery.header, payloads(session), &saved?(session, &1, &2), later)
  end

  # What an account has no work at now, and had before this session. A form that
  # was there brought what is left of it, so what a save went through with is
  # saved, and what they have set back is not what they had before.
  defp saved?(session, account, address) do
    %{state: state, came: came} = session.recovery

    Recovery.saved?(session.text, account, address) or
      (MapSet.member?(came, account) and
         (Recovery.taken?(state, account, address) or set_back?(session, account, address)))
  end

  defp set_back?(session, account, ["blocks", name, uid]) do
    Enum.any?(session.data.fields, fn {field, %{state: state}} ->
      to_string(field) == name and BlockField.Recovery.changed_by?(state, uid, account)
    end)
  end

  defp set_back?(session, account, address), do: Recovery.changed_by?(session.text, account, address)

  # The task gets a copy of what its function names, so not the session
  defp run(session, work, covers) do
    {pid, writer} = {self(), session.recovery.state.writer}
    context = Tenant.capture_context(fn -> perform(work, writer, pid) end)
    task = Task.Supervisor.async_nolink(@tasks, context)
    job = %{task: task, work: work, covers: covers}
    put(session, %{session.recovery | job: job, started_at: monotonic()})
  end

  # What is left of a browser test that is over has no database any more
  defp perform(work, writer, session) do
    case {allow_sandbox(session, self()), work} do
      {:not_found, {:store, flushes}} -> Map.new(flushes, &{&1.draft.id, {:error, :content_replaced}})
      {:not_found, {:take_over, writers}} -> Enum.map(writers, fn _writer -> {:ok, []} end)
      _ -> perform(work, writer)
    end
  end

  @doc """
  Gives `pid` the database `parent` has on the server of the browser tests,
  where each test is in an SQL sandbox of its own, which a process of the server's
  does not inherit. `:not_found` when the test is over.
  """
  def allow_sandbox(parent, pid) do
    if Application.get_env(Brando.otp_app(), :sql_sandbox, false),
      do: Ecto.Adapters.SQL.Sandbox.allow(Brando.Repo.repo(), parent, pid)
  end

  defp perform({:take_over, writers}, writer), do: Enum.map(writers, &Drafts.take_over(&1, writer))
  defp perform({:store, flushes}, _writer), do: flushes |> Enum.map(&define_modules/1) |> Drafts.store()

  # The definitions are those there are when a module is first worked with. A
  # draft that has them keeps them.
  defp define_modules(%{draft: %{payload: %{"modules" => [_ | _] = keys} = payload}} = flush),
    do: put_in(flush.draft.payload, %{payload | "modules" => Modules.definitions(keys)})

  defp define_modules(flush), do: flush

  @doc "A message of the write's. `:ignore` when it is none."
  def message({ref, result}, %{recovery: %{job: %{task: %{ref: ref}}}} = session) do
    Process.demonitor(ref, [:flush])
    done(session, result)
  end

  def message({:DOWN, ref, :process, _pid, _reason}, %{recovery: %{job: %{task: %{ref: ref}}}} = session),
    do: done(session, :failed)

  def message(_message, _session), do: :ignore

  defp done(session, result) do
    %{job: %{work: work, covers: covers}} = session.recovery
    session |> put(%{session.recovery | job: nil}) |> written(work, result, covers)
  end

  defp written(session, {:take_over, writers}, results, _covers) do
    if is_list(results) and Enum.all?(results, &match?({:ok, _}, &1)) do
      state =
        for {:ok, drafts} <- results, draft <- drafts, reduce: session.recovery.state do
          state -> Recovery.moved(state, {draft.owner_id, draft.form_name}, draft.id, draft.addresses, draft.taken)
        end

      recovery = session.recovery
      delays = Map.delete(recovery.delays, :take_over)
      session |> put(%{recovery | state: state, before: recovery.before -- writers, delays: delays}) |> start()
    else
      for account <- accounts(session), do: tell(session, account, %{status: :failed})
      session |> delay(:take_over) |> answer(:error) |> wake()
    end
  end

  defp written(session, {:store, flushes}, results, covers) do
    {outcomes, state} =
      Enum.map_reduce(flushes, session.recovery.state, fn flush, state ->
        result = result(session, flush, results)
        {outcome, state} = Recovery.done(state, flush, result)
        {{flush.account, outcome, result}, state}
      end)

    failed = for {account, _, {:error, :failed}} <- outcomes, do: account
    delays = Map.drop(session.recovery.delays, Enum.map(flushes, & &1.account) -- failed)
    refused = for {account, :refused, _} <- outcomes, into: session.recovery.refused, do: account
    session = put(session, %{session.recovery | state: state, refused: refused, delays: delays})

    # What was kept in a draft that somebody has closed goes with it
    data =
      for {account, _, {:error, reason}} <- outcomes, reason in [:closed, :taken], reduce: session.data do
        data -> Data.forget_rows_out(data, account)
      end

    session = %{session | data: data}

    # What waits for a try of its own had no flush here
    unwritten = delayed(session) ++ for {account, outcome, _} <- outcomes, outcome != :stored, do: account
    # Nor is all of an account's stored when more has come since
    work = work(session)
    now = Recovery.number(state, work)
    written = for {account, :stored, _} <- outcomes, not Recovery.unwritten?(now, account), do: account
    session = cover(session, covers, &(&1 not in unwritten), written)

    for outcome <- outcomes, do: tell_outcome(session, outcome)
    session = Enum.reduce(failed, session, &delay(&2, &1))

    # Some of it is to be written otherwise: into another draft, or without a part
    if Enum.any?(outcomes, &match?({_, :retry, {:error, reason}} when reason != :failed, &1)),
      do: start(session),
      else: settled(session, work)
  end

  defp result(session, flush, results) when is_map(results) do
    case Map.fetch!(results, flush.draft.id) do
      {:error, reason} when reason in [:closed, :taken] ->
        {:error, if(gone_on_from?(session.recovery.state.writer), do: :gone_on_from, else: reason)}

      result ->
        result
    end
  end

  defp result(_session, _flush, _failed), do: {:error, :failed}

  defp gone_on_from?(writer), do: Registry.lookup(@registry, {:goes_on_from, writer}) != []

  defp tell_outcome(session, {account, outcome, result}) do
    case {outcome, result} do
      {:refused, {:error, reason}} ->
        tell(session, account, %{status: :refused, reason: reason})

      {_, {:error, :failed}} ->
        tell(session, account, %{status: :failed})

      {_, {:error, reason}} when reason in [:closed, :taken] ->
        tell(session, account, %{status: :another, draft: session.recovery.state.drafts[account].id})

      _ ->
        :ok
    end
  end

  # What came while it was written is written next. Nothing is on its way now.
  defp settled(session, work) do
    session = put(session, %{session.recovery | state: Recovery.let_go(session.recovery.state)})
    later = delayed(session)
    {flushes, _state} = plan(session, work, later)
    session = if flushes == [], do: tell_kept(session, later), else: session
    session = tell_unsaved(session)

    cond do
      flushes != [] or uncovered?(session, later) ->
        if session.recovery.waiting == [], do: changed(session), else: schedule(session, 0)

      session.recovery.delays != %{} ->
        session |> answer(:error) |> wake()

      # With nothing left to write, though some of it can never be
      true ->
        %{unread: unread, refused: refused} = session.recovery
        send(self(), :flushed)
        answer(session, if(unread == %{} and MapSet.size(refused) == 0, do: :ok, else: :error))
    end
  end

  defp answer(session, reply) do
    for from <- session.recovery.waiting, do: GenServer.reply(from, reply)
    put(session, %{session.recovery | waiting: []})
  end

  @doc """
  The last write, by the session itself as it stops: it waits for the one that
  is under way, and what is left is stored before the process is gone.
  """
  def finish(session) do
    if enabled?(session), do: session |> finish_job() |> finish_rest()
    :ok
  end

  defp finish_job(%{recovery: %{job: nil}} = session), do: session

  defp finish_job(%{recovery: %{job: %{task: task, work: work}}} = session) do
    result =
      case Task.yield(task, 10_000) || Task.shutdown(task) do
        {:ok, result} -> result
        _ -> :failed
      end

    finished(session, work, result)
  end

  defp finished(session, {:store, flushes}, results) do
    state = Enum.reduce(flushes, session.recovery.state, &elem(Recovery.done(&2, &1, result(session, &1, results)), 1))
    put(session, %{session.recovery | state: state, job: nil})
  end

  defp finished(session, _work, _result), do: put(session, %{session.recovery | job: nil})

  # Once more for what goes to another draft than was thought, or without a part
  defp finish_rest(session, tries \\ 3) do
    {flushes, state} = plan(session, work(session))

    if flushes != [] and tries > 0 do
      work = {:store, flushes}
      results = perform(work, state.writer, self())
      session |> put(%{session.recovery | state: state}) |> finished(work, results) |> finish_rest(tries - 1)
    end
  end

  ## What the forms hear

  defp accounts(session), do: for({_pid, client} <- session.clients, uniq: true, do: account(client))

  # A page's push is stored when everything its account had by then is. The
  # forms of `written` hear of it also when their pages sent nothing: another
  # editor's save can have stored their work.
  defp cover(session, covers, stored?, written \\ []) do
    asked = Map.new(uncovered(session, covers))

    told =
      for {pid, client} <- session.clients,
          account = account(client),
          (is_map_key(asked, pid) and stored?.(account)) or
            (account in written and not is_map_key(session.recovery.unread, account)),
          do: {pid, account}

    for {pid, account} <- told do
      {_count, number} = Map.get(covers, pid, {0, nil})
      tell_stored(session, pid, account, number)
    end

    covered = Map.take(covers, Enum.map(told, &elem(&1, 0)))
    put(session, %{session.recovery | covered: Map.merge(session.recovery.covered, covered)})
  end

  defp tell_stored(session, pid, account, number) do
    state = session.recovery.state
    # After a save the work goes to another draft than before it
    whether = %{
      unsaved?: Recovery.held?(state, account),
      kept?: Recovery.kept?(state, account),
      draft: state.drafts[account][:id]
    }

    tell(session, pid, Map.merge(%{status: :stored, number: number, moving: moving(session, account)}, whether))
  end

  # Somebody else's save can leave an account nothing but what is kept for it, and
  # nothing to write
  defp tell_kept(session, later) do
    %{state: state, kept: told} = session.recovery
    kept? = &if(&1 in later, do: &1 in told, else: Recovery.kept?(state, &1))
    kept = session |> accounts() |> Enum.filter(kept?)

    for {pid, client} <- session.clients,
        account = account(client),
        account in kept != account in told,
        do: tell_stored(session, pid, account, nil)

    put(session, %{session.recovery | kept: kept})
  end

  # Whose unsaved work the page of each form shows, its editor's own among them
  defp tell_unsaved(%{recovery: %{state: state, told: told}} = session) do
    by = for {{id, _form} = account, _draft} <- state.drafts, Recovery.held?(state, account), uniq: true, do: id
    by = Enum.sort(by)

    for pid <- Map.keys(session.clients),
        Map.get(told, pid, []) != by,
        do: tell(session, pid, %{status: :unsaved, by: by})

    put(session, %{session.recovery | told: Map.new(session.clients, fn {pid, _client} -> {pid, by} end)})
  end

  defp uncovered?(session, later) do
    session
    |> uncovered(session.recovery.received)
    |> Enum.any?(fn {pid, _taken} -> account(session.clients[pid]) not in later end)
  end

  defp uncovered(%{recovery: recovery, clients: clients}, numbers) do
    for {pid, taken} <- numbers,
        recovery.covered[pid] != taken,
        is_map_key(clients, pid),
        account = account(clients[pid]),
        not MapSet.member?(recovery.refused, account),
        not is_map_key(recovery.unread, account),
        do: {pid, taken}
  end

  defp account(%{user_id: user_id} = client), do: {user_id, to_string(client[:form] || :default)}

  defp tell(_session, pid, event) when is_pid(pid), do: send(pid, {:edit_text, self(), {:recovery, event}})

  defp tell(session, account, event) do
    for {pid, client} <- session.clients, account(client) == account, do: tell(session, pid, event)
    :ok
  end

  ## The work

  defp work(%{recovery: %{copy: %{}, worked_on?: false}}), do: %{}

  defp work(session) do
    entry = Recovery.entry_work(session.text, session.recovery.forms)

    for {field, %{state: state, base: base}} <- session.data.fields, reduce: entry do
      work ->
        streams = fn uid -> Map.get(session.recovery.streams, {field, uid}, %{}) end

        saved = Map.get(session.recovery.saved, field, %{})
        # What the entry has is something else than what the revision of a working copy had
        opts = [streams: streams, set_back: session.recovery.copy != nil]
        blocks = BlockField.Recovery.work(field, state, base, saved, opts)
        Map.merge(work, blocks, fn _account, a, b -> Map.merge(a, b) end)
    end
  end

  # What a draft says beside its edits: the other names of its rows, the
  # fields its editor set through a control beside them, the modules its
  # blocks follow, the blocks somebody else has taken out and the revision its
  # working copy is of
  defp payloads(session) do
    names = Recovery.names(session.text)
    actions = Recovery.actions(session.text)

    fn {_owner, _form} = account, edits ->
      %{
        "names" => if(Enum.any?(edits, &match?({["rows" | _], _}, &1)), do: names, else: []),
        "actions" => Map.get(actions, account, []),
        "modules" => modules(edits),
        "gone" => Enum.sort(for {["blocks", field, uid], %{gone?: true}} <- edits, do: [field, uid]),
        "working_copy" => with(%{revision: revision} <- session.recovery.copy, do: %{"revision" => revision})
      }
      |> Map.reject(fn {_key, value} -> value in [nil, []] end)
    end
  end

  defp modules(edits) do
    for({_address, %{module: %{} = module}} <- edits, key = Modules.key(module), uniq: true, do: key) |> Enum.sort()
  end
end

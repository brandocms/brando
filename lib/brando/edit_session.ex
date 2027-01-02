defmodule Brando.EditSession do
  @moduledoc """
  One process per entry being edited, ordering input and block changes.

  Every editor with the entry open holds a replica of the entry's block
  state (`BrandoAdmin.Components.Form.BlockField.Ops`). Editors do not send
  each other anything. They cast their ops here; the session applies each
  with the same pure reducer, gives it the next revision and broadcasts it.
  Replicas apply the broadcast ops in revision order, so every editor ends up
  with the same state. This is Livebook's model (`Livebook.Session` and
  `Session.Data`), applied to Brando's block store.

  Every op has an author: the account, its named form, and an id of its own
  (`operation/2`). The state keeps who last changed each part of a block with
  the change itself (`BlockField.Authors`), so it follows a block through a
  move, an undo, a save or a crash.

  ## Lifecycle

  * Started on demand by the first editor that opens the entry
    (`join_text/2` or `join/4`), under `Brando.EditSession.Supervisor`. A
    stored row's registry key and topic are stable across language edits.
  * A new entry, and a revision opened as a working copy, have a session of
    their own, with one editor
    (`BrandoAdmin.Components.Form.SharedText.session_ref/1`). Their first save
    takes what is left unsaved to the entry's. What a working copy is, the first
    form in it puts there (`seed/3`).
  * Seeded from what that editor loaded. The session never reads the
    database; joiners bring their rows and the session checks they are the
    ones it was built on.
  * Monitors its editors. When the last one leaves it waits a grace period
    (`config :brando, Brando.EditSession, grace_period: 30_000`) so a
    reconnecting editor finds its unsaved work, then stops: that of a working
    copy that is over at once (`copy_over/1`). By then each editor's own is stored.
  * Started with `restart: :temporary`. If it crashes, nothing restarts it
    empty: each replica notices (`:DOWN`), joins a new session seeded from
    its own state and casts again the ops the old one never confirmed.

  Entry forms join even without blocks. Each field holds the accepted raw
  value, its author and a version. With `config :brando, :collaborative_text,
  true`, the first binding seeds the same field in an ephemeral Yjs
  document. A block text edit goes through the same reducer and revision
  order as a structural change. Entry inputs read current values at cast
  time, including when the saving browser still shows a previous value.

  ## Recovery

  The session is the only writer of unsaved work. About a second after it has
  taken an edit it stores it as its author's own (`Brando.EditSession.Flush`),
  whatever the editors' pages show by then, and tells their pages. It takes no
  part in giving work back: a form asks its editor and sends the edits as any
  others (`BrandoAdmin.Components.Form.Drafts`), naming the draft they came
  from (`restored/3`).

  ## Saves

  The session holds unsaved state, never a second copy of the saved entry.
  Writes of the entry's lists take turns (`take_turn/2`): a writer holds the
  turn from its final collection until its context returns, and reads the
  stored rows once it has it.
  A save reads the state (`fetch/3` with `purpose: :save`), goes through the
  entry's normal changeset and form pipeline, and then hands the session the
  rows it wrote, with what they lack of what it read
  (`BlockField.Settlement`). The session (`rebase/5`) keeps that pending, with
  the ops that arrived after the save read the state, and every replica
  refreshes its rows. Nothing is saved because its value is equal to a stored
  one: a save settles what it asked for, was given back and finds stored.
  Writes from outside the editor (an applied Assistant proposal, an
  activated revision) arrive through `sync_saved/2`, which makes each change that
  somebody has unsaved again on the new rows, as an ordinary op
  (`BlockField.Settlement`).

  ## Tenancy

  The tenant prefix of the process that starts the session is part of its
  key and is set in the session process, as `Brando.Tenant.Job` does for
  jobs, so topics and anything else it does stay in that site. So is the
  content that was there: an environment copy replaces the entries under the
  same prefix and with the same ids, and an editor who opens one after it
  must not meet the work on the one before.

  ## Clustering

  The session is local to the node that started it, and so are its
  replicas' PubSub broadcasts. Editors on different nodes of a cluster would
  each get their own session today. Clustering needs a cluster-wide name
  (`:pg` or Horde instead of the local Registry), cluster-wide PubSub (which
  Phoenix.PubSub already is) and replicas that re-seed after a netsplit, which
  the crash path already does. Nothing here assumes a single node beyond the
  Registry lookup in `whereis/1`.
  """
  use GenServer, restart: :temporary, shutdown: 15_000
  use Brando.Tracing.Decorator

  import Brando.EditSession.RowKey

  alias Brando.Authorization.Boundary
  alias Brando.Blueprint.Sensitive
  alias Brando.EditSession.Data
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Flush
  alias Brando.EditSession.Recovery
  alias Brando.EditSession.Replaced
  alias Brando.EditSession.Rows
  alias Brando.EditSession.Text
  alias Brando.RuntimeConfig
  alias Brando.Tenant
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ground
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Replica
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias Phoenix.PubSub

  require Logger

  @registry Brando.EditSession.Registry
  @supervisor Brando.EditSession.Supervisor
  @copies 50

  # Milliseconds. A caller goes by its own `config :brando, Brando.EditSession`, and a
  # session, from its start, by that of the editor who started it: a test then sets
  # them for its own editors (`Brando.RuntimeConfig.get_or/2`).
  @settings [
    grace_period: 30_000,
    flush_interval: 1_000,
    rescue_timeout: 5_000,
    turn_timeout: 10_000,
    call_timeout: 5_000
  ]

  @type key :: {String.t() | nil, module(), term(), String.t() | nil}
  @type ref :: %{key: key(), topic: String.t()}

  @doc "The Registry and DynamicSupervisor the sessions run under."
  @spec children() :: [Supervisor.child_spec()]
  def children do
    [
      {Registry, keys: :unique, name: @registry},
      Flush,
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
    ]
  end

  @doc """
  The session reference for an entry, in the current tenant: its Registry key
  and the topic its ops are broadcast on.
  """
  @spec ref(module(), term(), term()) :: ref()
  def ref(schema, id, language \\ nil) do
    language = language && to_string(language)
    topic = Brando.Tenant.Topic.entry("edit_session", schema, if(language, do: "#{id}:#{language}", else: id))
    prefix = Tenant.current_prefix()
    id = if content = content_id(prefix), do: {id, content}, else: id
    %{key: {prefix, schema, id, language}, topic: topic}
  end

  # A form stays with the content it was opened on
  defp content_id(nil), do: nil

  defp content_id(prefix) do
    case Process.get({__MODULE__, :content, prefix}) || Tenant.Registry.content_id(prefix) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  @doc """
  The caller has opened a form on `content`, what
  `Brando.Tenant.Registry.content_id/2` gave for this site: its sessions are of
  that content from here on.
  """
  @spec put_content({:ok, Ecto.UUID.t() | nil} | :error) :: :ok
  def put_content(content) do
    Process.put({__MODULE__, :content, Tenant.current_prefix()}, content)
    :ok
  end

  @doc """
  The session for a stored entry. Localizations have separate primary
  keys. The language column of one of those rows is itself editable, so
  neither its process identity nor its PubSub topic may depend on it.
  Explicit language-scoped refs (`ref/3`) remain available independently.
  """
  @spec ref_for(struct()) :: ref()
  def ref_for(%schema{id: id}), do: ref(schema, id)

  @doc """
  What the session of `user_id`'s working copy `id` of an entry goes by in `ref/3`. The
  address of a copy gives whoever follows it one of their own: the ID alone names nobody's.
  """
  @spec copy_name(term(), term(), Ecto.UUID.t()) :: String.t()
  def copy_name(entry_id, user_id, id), do: "copy-#{entry_id}-#{user_id}-#{id}"

  @doc "Whether what a session goes by, in `ref/3` or with the content it is of, is a working copy's."
  @spec copy?(term()) :: boolean()
  def copy?({name, _content}), do: copy?(name)
  def copy?(name), do: match?("copy-" <> _, name)

  @doc "The session of `user_id`'s working copy `id` of an entry."
  @spec copy_ref(struct(), term(), Ecto.UUID.t()) :: ref()
  def copy_ref(%schema{id: entry_id}, user_id, id), do: ref(schema, copy_name(entry_id, user_id, id))

  # The sessions of the working copies of an entry, but for that of the copy `written`
  defp copies(%schema{id: entry_id}, written) do
    %{key: {prefix, _schema, name, language}} = ref(schema, "copy-#{entry_id}-")

    {match, start} =
      case name do
        {start, content} -> {{:"$1", content}, start}
        start -> {:"$1", start}
      end

    for {name, pid} <-
          Registry.select(@registry, [{{{prefix, schema, match, language}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}]),
        is_binary(name) and String.starts_with?(name, start),
        Process.alive?(pid) and pid != (written && whereis(written)),
        do: pid
  end

  @doc "The running session for `ref` or key, if any."
  @spec whereis(ref() | key()) :: pid() | nil
  def whereis(%{key: key}), do: whereis(key)

  # A session that died stays registered until the Registry has handled its
  # exit, which can be after its editors have handled theirs and come back
  # to join: a dead pid is no session. (Registering a new one replaces the
  # stale entry, as `Registry` does for a dead process.)
  def whereis(key) do
    case Registry.lookup(@registry, key) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  @doc """
  Subscribe the calling process to the session's topic, once however often
  it is called: block fields and the form of one LiveView share it.
  """
  @spec subscribe(ref()) :: :ok
  def subscribe(%{topic: topic}) do
    unless Process.get({:brando_edit_session_topic, topic}) do
      PubSub.subscribe(Brando.pubsub(), topic)
      Process.put({:brando_edit_session_topic, topic}, true)
    end

    :ok
  end

  @doc """
  Join the session for `ref` as a replica of `field`, starting it if needed.

  `base` is the rows the caller loaded (`Ops.from_entry_blocks/1`) and
  `state` what the caller holds now: the same on a fresh open, more when a
  replica re-seeds after the session died.

  Returns `{:ok, info}` with `:session`, its `:id`, `:epoch`, `:rev`, `:state`,
  `:seq` (the last of the caller's ops the session handled) and `:by` (what
  `operation/2` names the caller's ops with).
  Work the caller holds beyond its rows is carried onto the session's state
  (a replica coming back after a crash). When the caller's rows are not the
  ones the session is built on, `{:error, :base_mismatch}`, unless
  `rebase: true` is given: then the caller's freshly loaded rows are taken
  as written outside the session and the unsaved work is carried onto them
  for everyone (see `rebase/5`).

  Options:

    * `:user_id`, `:form` — the account, and the name of its form: whose
      work the caller's ops are (`operation/2`);
    * `:rebase` — see above;
    * `:held_base` — the rows `state` was built on, when the caller read its
      rows again before joining;
    * `:read_only` — the editor may look but not change the entry: the
      session rejects its ops.
    * `:seen`, `:confirmed` — the revisions the caller has had
      (`Replica.seen/1`), and the ids of the operations that a session has
      confirmed of those in `state`.
    * `:late` — `%{base: rows, saved?: boolean}`, for a caller that comes back
      with other editors' work too, built on `base`. A session in which somebody
      has begun on the field can have newer from all of them, and takes nothing of
      `state`. Nor does any when the entry has been saved since (`:saved?`), or when the
      pending version hasn't the blocks some of the work was in (`:gone`, whose it was). The
      reply has `late: %{seen: _, began: _}` then, by which the caller brings what
      is their own (`BlockField.LateWork`).
    * `:over` — the pending version of a synchronized translation, with the rows
      it has changed (`BlockField.Ground.over/1`). A field begins with them, also
      for a caller who may only look. A session with another version, or none, answers
      `{:error, :base_mismatch}` too: the caller puts it on that first
      (`rebase/5`, `on_version/2`).
    * `:wrote` — the blocks the caller's first save wrote: what it does next
      can still name their rows as when they were new (`Ops.keep_rows/2`).
  """
  @spec join(ref(), term(), {Ops.t(), Ops.t()}, keyword()) :: {:ok, map()} | {:error, term()}
  def join(ref, field, {%Ops{} = base, %Ops{} = state}, opts \\ []) do
    join_session(ref, {:join, self(), field, base, state, opts})
  end

  @doc """
  Join the entry's text session, including forms that have no block fields.

  `:recovery` says where the session stores its editors' work
  (`Brando.EditSession.Flush.open/2`). Without it, it stores nothing.
  """
  def join_text(ref, opts) do
    # The writes are made for the forms: a test's database is found by who called
    opts = Keyword.put(opts, :callers, [self() | Process.get(:"$callers", [])])
    joined = join_session(ref, {:join_text, self(), opts})
    with {:ok, pid, _epoch, _values} <- joined, do: Flush.allow_sandbox(self(), pid)
    joined
  end

  defp join_session(ref, message, retry? \\ true) do
    with {:ok, pid} <- ensure_started(ref), do: GenServer.call(pid, message)
  catch
    # A grace timer can stop the process between lookup and call.
    :exit, _ -> if retry?, do: join_session(ref, message, false), else: {:error, :no_session}
  end

  @doc "One field operation, in the same mailbox as the block ops and save reads."
  def text(pid, request) do
    GenServer.call(pid, {:text, self(), request}, setting(:call_timeout))
  catch
    :exit, _ when elem(request, 0) == :collect_for_save ->
      # A timed-out call is still queued. Release it in mailbox order,
      # before this editor can register another save or leave.
      GenServer.cast(pid, {:release_rows, self()})
      :unavailable

    :exit, _ ->
      :error
  end

  @doc """
  Take the entry's turn to write its lists. The caller has it on `:ok`, until
  it reports the write (`{:committed, …}`), releases it (`:release_rows`,
  `release_turn/1`) or exits. One that collects again meanwhile drops the
  collection alone (`:release_collection`). `:busy` when another write kept it too long.
  An entry nobody else edits has no session, and needs no turn.

  Without it a writer whose form was built on older rows would delete the
  rows another one just added, or write an old list over a new one.
  """
  @spec take_turn(ref(), timeout()) :: :ok | :busy
  def take_turn(ref, timeout \\ setting(:turn_timeout)) do
    case whereis(ref) do
      nil -> :ok
      pid -> call_turn(pid, make_ref(), timeout)
    end
  end

  defp call_turn(pid, request, timeout) do
    GenServer.call(pid, {:take_turn, request}, timeout)
  catch
    :exit, {:timeout, _} ->
      GenServer.cast(pid, {:cancel_turn, self(), request})
      :busy

    :exit, _ ->
      :ok
  end

  @doc "Give up the turn, if the caller has it."
  @spec release_turn(ref()) :: :ok
  def release_turn(ref) do
    if pid = whereis(ref), do: GenServer.cast(pid, {:release_turn, self()})
    :ok
  end

  defp setting(name), do: __MODULE__ |> RuntimeConfig.get_or([]) |> Keyword.get(name, @settings[name])

  defp ensure_started(%{key: key, topic: topic}) do
    case whereis(key) do
      nil ->
        settings = for name <- [:grace_period, :flush_interval, :rescue_timeout], into: %{}, do: {name, setting(name)}
        spec = {__MODULE__, %{key: key, topic: topic, settings: settings}}

        case DynamicSupervisor.start_child(@supervisor, spec) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end

      pid ->
        {:ok, pid}
    end
  end

  @doc """
  Cast an op for `field`. `seq` is the caller's own counter: the broadcast
  carries `{caller, seq}` as its origin so the caller can tell its own ops
  from everyone else's, and a rejected op comes back to the caller alone.
  `stamp` names the page's input it came from (`%{stream: _, sequence: _}`).
  """
  @spec submit(pid(), term(), Ops.op(), non_neg_integer(), map() | nil) :: :ok
  def submit(session, field, op, seq, stamp \\ nil),
    do: GenServer.cast(session, {:op, self(), field, op, seq, stamp})

  @doc """
  Submits `ops`, each with its `seq`, as one, if the blocks they are about are still as
  the caller has compared them with: at `rev` in `epoch`, but for its own ops since
  (`Data.changed_since/5`). Otherwise nothing of them is taken, and the answer is what
  there is, as a rebase says it (`:reason` is `:saved` when rows were written since).
  """
  @spec submit_late(pid(), term(), {integer(), non_neg_integer()}, [{Ops.op(), non_neg_integer()}], map() | nil) ::
          :ok | {:stale, map()} | {:error, term()}
  def submit_late(session, field, {_epoch, _rev} = at, ops, stamp \\ nil) do
    GenServer.call(session, {:late, self(), field, at, ops, stamp})
  catch
    :exit, _ -> {:error, :no_session}
  end

  @doc """
  What the saved rows of `field` have where the caller has changed them
  (`BlockField.Recovery.saved_parts/2`), sent before the op that does.
  """
  @spec saved_parts(pid(), term(), map()) :: :ok
  def saved_parts(_session, _field, parts) when parts == %{}, do: :ok
  def saved_parts(session, field, parts), do: GenServer.cast(session, {:saved_parts, field, parts})

  @doc """
  The caller has taken push `number` of its page, and sent here what it changed.
  Once that is stored, it hears of it: `{:edit_text, session, {:recovery, event}}`.
  Without a number it hears of what it has sent without one.
  """
  @spec received(pid(), pos_integer() | nil) :: :ok
  def received(session, number), do: GenServer.cast(session, {:received, self(), number})

  @doc """
  The caller's draft in this session, the token that may write to it, and whether they
  have unsaved work here: `%{id: _, writer: _, unsaved?: _}`, nil when nothing is stored.
  """
  @spec draft(pid()) :: map() | nil
  def draft(session) do
    GenServer.call(session, {:draft, self()})
  catch
    :exit, _ -> nil
  end

  @doc "Whether anybody has changed something in `session` since it began, or since the draft it goes on from did."
  @spec worked_on?(pid()) :: boolean()
  def worked_on?(session) do
    GenServer.call(session, :worked_on?)
  catch
    :exit, _ -> false
  end

  @doc """
  Has `fun` put a working copy's `part` in the session `ref`, which it joins, when it
  isn't there yet: the entry's own fields (`:form`) or a block field. The first form to
  ask does, and whoever asks meanwhile waits for it, to do it when `fun` gives an
  `:error`. Returns what `fun` does, or `:seeded`.
  """
  @spec seed(ref(), term(), (-> {:ok | :error, result})) :: result | :seeded | {:error, term()} when result: term()
  def seed(ref, part, fun) do
    with {:ok, session} <- ensure_started(ref),
         :seed <- ask_to_seed(session, part) do
      {done, result} = fun.()
      if done == :ok, do: seeded(session, part), else: GenServer.cast(session, {:not_seeded, self(), part})
      result
    end
  end

  defp ask_to_seed(session, part) do
    GenServer.call(session, {:seed, part}, 30_000)
  catch
    :exit, _ ->
      GenServer.cast(session, {:not_seeded, self(), part})
      {:error, :no_session}
  end

  @doc "`part` is there: the caller has brought it, as it was in a session that died."
  @spec seeded(pid(), term()) :: :ok
  def seeded(session, part), do: GenServer.cast(session, {:seeded, part})

  @doc """
  Keeps in the entry's own `session` what a working copy of that entry (`copy_ref/3`)
  `replaces` there (`Brando.EditSession.Replaced`), until the copy is written over the
  entry (`sync_saved/2`). Of copies that nobody has open it keeps the latest #{@copies}.
  """
  @spec note_copy(pid() | nil, ref(), Replaced.t()) :: :ok
  def note_copy(session, %{key: copy}, %Replaced{} = replaces),
    do: if(session, do: GenServer.cast(session, {:copy, copy, replaces}), else: :ok)

  @doc "What a working copy replaces in the entry's `session`: nothing when that isn't the one that noted it."
  @spec replaces(pid() | nil, ref()) :: Replaced.t()
  def replaces(session, copy), do: (session && noted(session, copy)) || %Replaced{}

  # Nil is no answer, and not that there is no note
  defp noted(session, %{key: copy}) do
    GenServer.call(session, {:copy, copy}) || %Replaced{}
  catch
    :exit, _ -> nil
  end

  @doc """
  Whether a running session with somebody in it has the `draft`: it is work in
  progress then, and none to come back to. `session` is asked too, for what it
  goes on from.
  """
  @spec writes?(pid() | nil, map()) :: boolean()
  def writes?(session, %{writer: writer} = draft) do
    writers = for {pid, _} <- Registry.lookup(@registry, {:writer, writer}), do: pid
    [session | writers] |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.any?(&ask_writes(&1, draft))
  end

  defp ask_writes(session, draft) do
    GenServer.call(session, {:writes?, draft})
  catch
    :exit, _ -> false
  end

  @doc """
  The caller's save has collected the entry's `keys` and the block `fields`.
  Returns what to pass to `Brando.Drafts.collect/2` with its changeset.
  """
  @spec collected(pid(), [term()], [atom()]) :: [map()]
  def collected(session, keys, fields) do
    GenServer.call(session, {:collected, self(), keys, fields})
  catch
    :exit, _ -> []
  end

  @doc """
  The caller made the edits at `addresses` again from the draft `source`, which
  it took for this session (`Brando.Drafts.take/2`). They are emptied there as
  they are stored here, one that only some was made of to what is left of it.
  Sent after the edits, and answered (`:restored` in
  `t:Brando.EditSession.Flush.event/0`), also for none.
  """
  @spec restored(pid(), Ecto.UUID.t(), [Brando.EditSession.Recovery.moved()]) :: :ok
  def restored(session, source, addresses), do: GenServer.cast(session, {:restored, self(), source, addresses})

  @doc "Stores what the session holds now. `:ok` when it is stored, `:error` when it can't be, or takes longer."
  @spec flush(pid(), timeout()) :: :ok | :error
  def flush(session, timeout \\ 5_000) do
    GenServer.call(session, :flush, timeout)
  catch
    :exit, _ -> :error
  end

  @doc """
  Op `seq` of the replica that joined as `by` (`join/4`): its author, their
  form, and an id that no other op has. The session and the replica both name
  it so, and the block's state keeps it with what the op changed
  (`BlockField.Authors`).
  """
  @spec operation(map(), non_neg_integer()) :: Authors.operation()
  def operation(%{author_id: author_id, form: form, stream: stream} = by, seq),
    do: author_id |> Authors.operation(form, "#{stream}:#{seq}") |> Map.put(:version, by[:version])

  @doc """
  The caller's form stands on the pending `version` of a translation from now on. What is
  typed in it is a translation of what the source had then, and the operation says so, for
  the save (`Form.TypedOn`). Typing that comes back is from before, nobody knows when.
  """
  @spec stands_on(pid(), integer() | nil) :: :ok
  def stands_on(session, version), do: GenServer.cast(session, {:stands_on, self(), version})

  @doc """
  The current state of `field`: `{:ok, %{epoch, rev, state, version}}`.

  `purpose: :save` keeps the ops that arrive from now on until this caller
  rebases (or leaves), so the rebase can replay them onto the saved rows.
  `purpose: :settle` does the same and gives the rows the state is built on,
  as `:base`, and what they have where somebody has changed them, as `:saved`.
  """
  @spec fetch(pid(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch(session, field, opts \\ []) do
    GenServer.call(session, {:fetch, self(), field, Keyword.get(opts, :purpose)}, setting(:call_timeout))
  catch
    :exit, _ -> {:error, :no_session}
  end

  @doc """
  Move `field` onto rows that were just written (`Ops.from_entry_blocks/1`
  of the reloaded entry) and broadcast the result to every replica.

  `mode` is `:own_save` when the caller saved the state it fetched with
  `purpose: :save` (only the ops after that are replayed), `:carry` when the rows
  were written outside the session, and `:version` when nothing was written: a
  translation has another pending version. The caller can be in the middle of a save
  then, which goes on.

  `left` is what an own save read and did not store
  (`BlockField.Settlement.after_save/3`): it stays pending.

  `replica: true` when the caller is the field's replica, which moves on
  with the reply and never sees the broadcast: it is not asked to bring
  back removed work then (any other caller, `sync_saved/2` from the
  editor's own process, is).
  """
  @spec rebase(
          pid(),
          term(),
          Ground.t() | Ops.t(),
          :own_save | :carry | :version,
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def rebase(session, field, rows, mode, opts \\ [])

  def rebase(session, field, %Ground{version: version} = ground, :version, opts) when version != :unset,
    do: settle(session, field, ground, [], opts)

  def rebase(session, field, %Ground{} = ground, :version, opts), do: rebase(session, field, ground, :carry, opts)

  def rebase(session, field, %Ground{} = ground, :carry, opts),
    do: settle(session, field, ground, [], [outside: true] ++ opts)

  def rebase(session, field, %Ground{} = ground, mode, opts) do
    case rebase(session, field, ground.base, mode, on_ground(ground, opts)) do
      {:error, :unmarked} -> settle(session, field, ground, [], opts)
      result -> result
    end
  end

  def rebase(session, field, %Ops{} = base, mode, opts) do
    {rows, opts} = Keyword.pop(opts, :rows, [])

    with {:ok, info} <- GenServer.call(session, {:rebase, self(), field, base, mode, opts}) do
      saved_parts(session, field, BlockField.Recovery.saved_parts(rows, info.state.authors))
      {:ok, info}
    end
  catch
    :exit, _ -> {:error, :no_session}
  end

  # What editors have unsaved is made again on what there is now, but for the operations
  # that are `settled`, by id (`Settlement.unsaved/5`). `:outside` says that the rows were
  # written outside the session.
  defp settle(session, field, ground, settled, opts) do
    with {:ok, %{state: state, base: base, saved: saved}} <- fetch(session, field, purpose: :settle) do
      left = Settlement.unsaved(state, settled, base, ground, saved)
      rebase(session, field, ground.base, :settle, on_ground(ground, [left: left] ++ opts))
    end
  end

  defp on_ground(ground, opts), do: [rows: ground.rows, over: Ground.over(ground)] ++ opts

  @doc """
  Puts the block `fields` of a translation's session on the pending version there is now,
  with what editors have unsaved over it: a session has one version. A translation that
  follows its source no more keeps what it had from that. A field that nobody has opened has
  nothing to go on with.
  """
  @spec on_version(pid(), struct(), [atom()] | :all) :: :ok | {:error, term()}
  def on_version(session, %schema{id: id} = entry, fields \\ :all) do
    # A session without a version gets none, and one that doesn't answer can't be told from it
    case version(session) do
      :busy ->
        {:error, :busy}

      version ->
        # Nothing was replaced. What somebody has typed back gives way all the same.
        sync_outside_text(session, entry, {:working_copy, %{}})

        session
        |> rebase_fields(schema, id, :version, %{}, fields, version)
        |> Enum.find(:ok, &(match?({:error, _reason}, &1) and &1 != {:error, :unknown_field}))
    end
  end

  @doc """
  The translation `entry` has another pending `version`, or `:unset`: it follows its source no
  more. Its session goes on over that, and every form in the entry hears so, on every node. A
  session on another node than the caller's is put on it by a form there, or else by what
  moves it next: a save, any other write or a page that opens. The forms hear of it also
  when the session can't be put on it, which is `{:error, reason}`.
  """
  @spec version_computed(struct(), :unset | nil | integer()) :: :ok | {:error, term()}
  def version_computed(entry, version) do
    ref = ref_for(entry)

    try do
      if pid = whereis(ref), do: on_version(pid, entry), else: :ok
    rescue
      error ->
        Logger.error("[EditSession] a pending version could not be put in: " <> Exception.message(error))
        {:error, error}
    after
      PubSub.broadcast(Brando.pubsub(), ref.topic, {:edit_session_version, version})
    end
  end

  @doc """
  The caller may change the entry from now on, or no more (`read_only`):
  another of the editor's tabs took over editing, or this one took it back
  (`BrandoAdmin.LiveView.Form.Tabs`). A read-only client's ops are rejected.
  """
  @spec set_read_only(pid(), boolean()) :: :ok
  def set_read_only(session, read_only), do: GenServer.cast(session, {:read_only, self(), read_only})

  @doc "Stop being a replica of `field` (the block field went away)."
  @spec leave(pid(), term()) :: :ok
  def leave(session, field), do: GenServer.cast(session, {:leave, self(), field})

  @doc """
  The entry was written outside the editor. If a session is running for
  it, its block fields are rebased onto the rows as they are now, with
  every editor's unsaved work made again on those (`Settlement.unsaved/5`). The
  open editors receive the change like any other and do not reload.

  Call it in the process that wrote the entry, after the write, with the
  tenant prefix the entry belongs to. Inside a `Brando.Repo.transaction/2`
  it waits until the transaction commits (`Brando.Repo.after_commit/1`), and
  a rollback drops it: the session must never read rows that may not exist.

  A working copy, or a revision that is activated from one, can be what was written.
  What it replaces is dropped then instead of carried: what the function gives for the
  copy's note in the session (`replaces/2`), which goes with it.
  """
  @spec sync_saved(struct(), nil | {ref(), (Replaced.t() -> Replaced.t())}) :: :ok
  def sync_saved(%_{} = entry, copy \\ nil),
    do: Brando.Repo.after_commit(Tenant.capture_context(fn -> rebase_all(entry, {:carry, copy}) end))

  # The note goes when all of it has gone through. Where the session was gone, or too busy
  # to answer, whoever settles the copy next has it still.
  defp settle_replaced(pid, %schema{id: id} = entry, copy, replaces) do
    note = noted(pid, copy)
    %Replaced{fields: fields, blocks: blocks} = replaces.(note || %Replaced{})
    dropped = sync_outside_text(pid, entry, {:working_copy, fields})
    # The other forms hear of it as of any outside write
    sync_outside_text(pid, entry, :outside)
    settled = [dropped | drop_replaced(pid, schema, id, blocks)]
    if note && :error not in settled, do: GenServer.cast(pid, {:forget_copy, copy.key})
  end

  # The operations in the blocks go, by id (`Ops.operation_ids/1`), and what editors have
  # done since stays, on what there is now.
  defp drop_replaced(pid, schema, id, operations) do
    for {field, ground} <- grounds(schema, id, :all, version(pid)) do
      case settle(pid, field, ground, operations, outside: true) do
        {:ok, _info} -> :ok
        # Nobody has begun on it
        {:error, :unknown_field} -> :ok
        {:error, _reason} -> :error
      end
    end
  end

  # What is stored in the block fields, with the pending version when the session of a
  # translation has one. Any other entry has none to read.
  defp grounds(schema, id, fields, version) do
    if schema.has_trait(Brando.Trait.Blocks), do: Ground.read(schema, id, fields, version != :unset), else: %{}
  end

  @doc """
  This process saved the entry from the state it fetched with `purpose:
  :save`. The session moves onto the saved rows and keeps only the ops that
  arrived after the save read the state, and what the save did not store
  (`left`, by block field: see `rebase/5`). For a save that leaves the editor
  (save and close, save and create new): the block fields that would
  otherwise do it are going away.

  `ref` is the form's session: the first save of a new entry was made in the
  creation's.
  """
  @spec saved(struct(), %{optional(atom()) => Settlement.left()}, ref() | nil) :: :ok
  def saved(%_{} = entry, left \\ %{}, ref \\ nil) do
    ref = ref || ref_for(entry)
    rebase_all(entry, :own_save, left, ref)
  end

  @doc """
  The pending version of a synchronized translation that the block fields hold in the
  session with `ref`: its id, `nil` for none, and `:unset` when there is no session or
  nobody has brought one. `:busy` when it doesn't answer in time. A change is broadcast on the
  session's topic as `{:edit_session_version, version}`, for the forms to load it into the
  entry's fields.
  """
  @spec version(ref() | pid()) :: Ground.version() | :busy
  def version(pid) when is_pid(pid) do
    GenServer.call(pid, :version, setting(:call_timeout))
  catch
    :exit, {:timeout, _call} -> :busy
    :exit, _ -> :unset
  end

  def version(ref), do: if(pid = whereis(ref), do: version(pid), else: :unset)

  @doc """
  This process is done bringing back the blocks of `group`, as the session
  asked: after the insert it cast, or without one. The session checks its
  state for the copy and tells every editor, or asks the next one.
  """
  @spec rescued(pid(), term(), String.t()) :: :ok
  def rescued(session, field, group), do: GenServer.cast(session, {:rescued, self(), field, group})

  @doc """
  `entry` is written. The working copies that are open of it go on over the rows there
  are now, or their saves would write to rows that are gone. Whoever writes it tells
  them, as `sync_saved/2` does: a copy whose page is away for a moment has nobody else.
  The copy `written` is what was.
  """
  @spec tell_copies(struct(), ref() | nil) :: :ok
  def tell_copies(%schema{id: id} = entry, written \\ nil) do
    for pid <- copies(entry, written) do
      sync_outside_text(pid, entry, :outside)
      rebase_fields(pid, schema, id, :carry, %{})
    end

    :ok
  end

  @doc """
  Tells the forms an entry is open in that it is deleted, `%{name: by whom, for_good?: _}`,
  or with nil that it is back. Once that has committed.
  """
  @spec tell_deleted(struct(), %{name: String.t() | nil, for_good?: boolean()} | nil) :: :ok
  def tell_deleted(%schema{id: id}, deleted) do
    topic = Tenant.Topic.entry("field_sync", schema, id)
    Brando.Repo.after_commit(fn -> PubSub.broadcast(Brando.pubsub(), topic, {:entry_deleted, deleted}) end)
    :ok
  end

  @doc """
  The caller has saved the working copy that is edited in the session with `ref`, or
  activated a revision from it. The other forms that show it hear so,
  `:edit_session_copy_over`, and the session ends as they leave: nobody comes back to it,
  and what it had left is on offer in the entry once it is gone.
  """
  @spec copy_over(ref()) :: :ok | {:error, term()}
  def copy_over(ref) do
    if session = whereis(ref), do: GenServer.cast(session, :copy_over)
    PubSub.broadcast_from(Brando.pubsub(), self(), ref.topic, :edit_session_copy_over)
  end

  @doc """
  This process's save, from the state it fetched with `purpose: :save`,
  failed: the session stops keeping the ops that arrived since for its rebase.
  """
  @spec save_failed(ref()) :: :ok
  def save_failed(ref) do
    case whereis(ref) do
      pid when is_pid(pid) -> GenServer.cast(pid, {:save_failed, self()})
      _ -> :ok
    end
  end

  defp rebase_all(%schema{id: id} = entry, mode, left \\ %{}, ref \\ nil) do
    pid = whereis(ref || ref_for(entry))

    if pid do
      case mode do
        {:carry, {copy, replaces}} ->
          settle_replaced(pid, entry, copy, replaces)

        {:carry, nil} ->
          sync_outside_text(pid, entry, :outside)
          rebase_fields(pid, schema, id, :carry, left)

        :own_save ->
          rebase_fields(pid, schema, id, :own_save, left)
      end
    end

    with {:carry, copy} <- mode, do: tell_copies(entry, if(copy, do: elem(copy, 0)))
    :ok
  rescue
    error ->
      Logger.error("[EditSession] rebase after a save failed: " <> Exception.message(error))
      :ok
  end

  # The writer's struct can have stale embeds or, after a concurrent
  # commit, stale scalars. Refresh what the scoped query actually loads, and
  # the associations whose rows an editor has touched. Keep virtual fields.
  defp sync_outside_text(pid, entry, mode) do
    case text(pid, {:saved, entry, mode}) do
      {:verify, request} -> verify_outside_text(pid, entry, mode, request)
      result -> result
    end
  end

  defp verify_outside_text(pid, %schema{id: id} = entry, mode, request) do
    with %^schema{} = stored <- schema |> Boundary.query(schema) |> Brando.Repo.get(id),
         true <- ref_for(stored) == ref_for(entry),
         stored = Brando.Repo.preload(stored, preloads(schema, Map.get(request, :associations, []))),
         fields = schema.__schema__(:query_fields) ++ schema.__schema__(:associations),
         current = Map.merge(entry, Map.take(stored, fields)),
         {:verify, retry} <- text(pid, {:saved, current, mode, %{}, {:verified, request}}) do
      verify_outside_text(pid, entry, mode, retry)
    end
  end

  # As a form reads them: in their order, with the rows in them
  defp preloads(schema, associations) do
    declared =
      Map.new(Brando.Blueprint.preloads_for(schema), fn
        {name, _} = preload -> {name, preload}
        name -> {name, name}
      end)

    Enum.map(associations, &Map.get(declared, &1, &1))
  end

  defp rebase_fields(pid, schema, id, mode, left), do: rebase_fields(pid, schema, id, mode, left, :all, version(pid))

  @decorate span("brando.edit_session.rebase", schema: :schema, entry_id: :id, mode: :mode)
  defp rebase_fields(pid, schema, id, mode, left, fields, version) do
    for {field, ground} <- grounds(schema, id, fields, version), do: rebase(pid, field, ground, mode, left: left[field])
  end

  @doc "The entry blocks of each block field, or of `fields`, as they are in the database."
  @spec saved_rows(module(), term(), [atom()] | :all) :: %{optional(atom()) => [struct()]}
  def saved_rows(schema, id, fields \\ :all) do
    import Ecto.Query, only: [from: 2]

    for {assoc, query} <- Brando.Content.BlockPreloads.for_schema(schema),
        field = assoc |> to_string() |> String.replace_prefix("entry_", "") |> String.to_existing_atom(),
        fields == :all or field in fields,
        into: %{},
        do: {field, Brando.Repo.all(from(j in query, where: j.entry_id == ^id))}
  end

  ## Server

  def start_link(%{key: key} = args) do
    GenServer.start_link(__MODULE__, args, name: {:via, Registry, {@registry, key}}, hibernate_after: 15_000)
  end

  @impl true
  def init(%{key: {prefix, _schema, _id, _language} = key, topic: topic, settings: settings}) do
    # So that it can store what is unsaved before its node stops
    Process.flag(:trap_exit, true)
    if prefix, do: Tenant.put_prefix(prefix)

    Process.send_after(self(), :expire_marks, Data.mark_check_ms())
    recovery = Flush.new()
    # For `writes?/2`
    {:ok, _} = Registry.register(@registry, {:writer, recovery.state.writer}, nil)

    {:ok,
     %{
       key: key,
       topic: topic,
       settings: settings,
       data: Data.new(System.unique_integer([:positive, :monotonic])),
       clients: %{},
       text: nil,
       rich: [],
       language: nil,
       # A save or a new row ID invalidates a read independently of
       # each text root's revision. A collection records both.
       text_save: make_ref(),
       # what a writer that left during its write had collected
       interrupted_writes: %{},
       # who writes the entry's lists now, and who waits to (`take_turn/2`)
       turn: nil,
       turns: [],
       cursors: %{},
       # blocks with unsaved work a write removed, waiting for the editor
       # asked to bring them back (`assign_rescues/6`)
       rescues: %{},
       grace_ms: settings.grace_period,
       stop_timer: nil,
       # nobody is here any more, and the last work is being stored
       idle?: false,
       # the parts of a working copy that are there, or that a form is putting in:
       # `:done`, or who does and who waits for it (`seed/3`)
       seeds: %{},
       # what the working copies of the entry replace here, `{their session's key, replaces}`,
       # the latest first
       copies: [],
       recovery: recovery
     }}
  end

  @impl true
  def handle_call({:join_text, pid, opts}, _from, session) do
    session = if session.language, do: session, else: register_language(session, opts[:language])
    session = if opts[:read_only], do: clear_cursor(session, pid), else: session
    session = track(session, pid, :shared_text, opts)
    editor = %{form: opts[:form], creation_id: opts[:creation_id], rich: opts[:rich] || []}
    session = %{session | rich: Enum.uniq(session.rich ++ editor.rich)}
    session = update_in(session.clients[pid], &Map.merge(&1, editor))
    Process.put(:"$callers", opts[:callers] || [])
    session = Flush.open(session, Map.put(session.clients[pid], :recovery, opts[:recovery]))
    session = restore_entries(session, opts[:held] || %{}, pid)
    values = Text.dirty(session.text)
    values = if opts[:projection], do: {values, Entry.replicas(session.text)}, else: values
    {:reply, {:ok, self(), session.data.epoch, values}, session}
  end

  def handle_call({:take_turn, request}, {pid, _} = from, session) do
    case session.turn do
      nil -> {:reply, :ok, %{session | turn: turn(pid, request)}}
      %{pid: ^pid} = turn -> {:reply, :ok, %{session | turn: %{turn | request: request}}}
      _ -> {:noreply, %{session | turns: session.turns ++ [{from, turn(pid, request)}]}}
    end
  end

  def handle_call({:text, pid, request}, _from, session) do
    text_request(session, pid, request)
  end

  def handle_call({:join, pid, field, base, held, opts}, _from, session) do
    session = track(session, pid, field, opts)
    session = %{session | data: Data.reset_seq(session.data, field, pid)}
    {reply, session} = do_join(session, pid, field, base, held, opts)
    {:reply, reply, session}
  end

  def handle_call({:fetch, pid, field, purpose}, _from, session) do
    case Data.state(session.data, field) do
      nil ->
        {:reply, {:error, :unknown_field}, session}

      _state ->
        data = marked(session.data, field, pid, purpose)
        session = %{session | data: data}
        info = info(session, field, pid)
        # In a working copy what the entry has is a change too (`Text.chosen?/1`). So it is when
        # a save is under way: what the entry has is about to be another.
        known? = not copy?(elem(session.key, 2)) and not Data.saving?(session.data, field)
        saved = if known?, do: Map.get(session.recovery.saved, field, %{}), else: %{}
        info = if purpose == :settle, do: Map.merge(info, %{base: Data.base(data, field), saved: saved}), else: info
        {:reply, {:ok, info}, session}
    end
  end

  def handle_call({:late, pid, field, at, ops, stamp}, _from, %{data: data} = session) do
    cond do
      Data.state(data, field) == nil ->
        {:reply, {:error, :unknown_field}, session}

      reason = Data.changed_since(data, field, at, Enum.map(ops, &elem(&1, 0)), pid) ->
        {:reply, {:stale, state_message(session, field, nil, reason)}, session}

      true ->
        version = session.clients[pid][:version]

        session =
          Enum.reduce(ops, stand_on(session, pid, nil), fn {op, seq}, session ->
            {:noreply, session} = handle_cast({:op, pid, field, op, seq, stamp}, session)
            session
          end)

        {:reply, :ok, stand_on(session, pid, version)}
    end
  end

  def handle_call({:rebase, pid, field, base, mode, opts}, _from, session) do
    mode = Map.get(%{own_save: {:client, pid}, settle: {:client, {:settle, pid}}}, mode, mode)
    exclude = if opts[:replica], do: pid

    case do_rebase(session, field, base, mode, {pid, written(mode, opts), exclude}, opts[:left] || [], opts[:over]) do
      {:error, _reason} = error -> {:reply, error, session}
      session -> {:reply, {:ok, info(session, field, pid)}, session}
    end
  end

  def handle_call(:version, _from, session), do: {:reply, session.data.version, session}
  def handle_call(:worked_on?, _from, session), do: {:reply, session.recovery.worked_on?, session}

  def handle_call({:draft, pid}, _from, session) do
    case session.clients do
      %{^pid => %{user_id: user_id} = client} when session.recovery.header != nil ->
        {draft, session} = Flush.draft(session, user_id, client[:form])
        {:reply, draft, session}

      _ ->
        {:reply, nil, session}
    end
  end

  def handle_call({:seed, part}, {pid, _tag} = from, session) do
    case session.seeds[part] do
      :done -> {:reply, :seeded, session}
      {^pid, _waiting} -> {:reply, :seed, session}
      {seeding, waiting} -> {:noreply, put_in(session.seeds[part], {seeding, waiting ++ [from]})}
      nil -> {:reply, :seed, seeds(session, pid, part)}
    end
  end

  def handle_call({:copy, copy}, _from, session),
    do: {:reply, with({_copy, replaces} <- List.keyfind(session.copies, copy, 0), do: replaces), session}

  def handle_call({:writes?, draft}, _from, session),
    do: {:reply, session.clients != %{} and Flush.writes?(session, Map.take(draft, [:id, :writer])), session}

  def handle_call({:collected, pid, keys, fields}, _from, session) do
    addresses = MapSet.new(keys, &Recovery.address/1)
    # The save hasn't got what came in a block once it had read that
    blocks = Map.new(fields, &{to_string(&1), Data.since_mark(session.data, &1, pid)})

    written? = fn
      ["blocks", field, uid | _] -> is_map_key(blocks, field) and uid not in blocks[field]
      address -> MapSet.member?(addresses, address)
    end

    client = session.clients[pid] || %{user_id: nil}
    {flushes, session} = Flush.collected(session, client.user_id, client[:form], written?)
    {:reply, flushes, session}
  end

  def handle_call(:flush, from, session), do: {:noreply, Flush.await(session, from)}

  @impl true
  def handle_cast({:saved_parts, field, parts}, session), do: {:noreply, Flush.saved_parts(session, field, parts)}

  def handle_cast({:seeded, part}, session) do
    with {_pid, waiting} <- session.seeds[part], do: Enum.each(waiting, &GenServer.reply(&1, :seeded))
    {:noreply, put_in(session.seeds[part], :done)}
  end

  def handle_cast({:not_seeded, pid, part}, session), do: {:noreply, reassign_seed(session, part, pid)}

  def handle_cast({:stands_on, pid, version}, session), do: {:noreply, stand_on(session, pid, version)}
  def handle_cast({:received, pid, number}, session), do: {:noreply, Flush.received(session, pid, number)}

  def handle_cast({:restored, pid, source, addresses}, session) do
    case session.clients do
      %{^pid => client} -> {:noreply, Flush.restored(session, pid, client, source, addresses)}
      _ -> {:noreply, session}
    end
  end

  def handle_cast({:op, pid, field, {:set_fields, _, _, :validate} = op, seq, stamp}, session) do
    op = Text.validate(session.text, field, op, Data.rev(session.data, field))
    handle_cast({:op, pid, field, op, seq, stamp}, session)
  end

  def handle_cast({:op, pid, field, op, seq, stamp}, session) do
    client = by(session, field, pid)
    by = if client, do: operation(client, seq)

    result =
      cond do
        read_only?(session, pid) -> {:error, :read_only}
        Flush.taken?(session, field, op, client, stamp) -> {:error, :taken}
        true -> Data.apply_op(session.data, field, op, {pid, seq}, by)
      end

    case result do
      {:ok, data} ->
        session = Flush.stamp(%{session | data: data}, field, op, client, stamp)
        session = worked_on(session, pid)

        broadcast(session, field, %{
          kind: :op,
          epoch: data.epoch,
          rev: Data.rev(data, field),
          op: op,
          by: by,
          origin: {pid, seq}
        })

        session = reconcile_text(session, field)

        # an insert that brings back removed work settles its rescue
        {:noreply, if(session.rescues == %{}, do: session, else: settle_rescues(session, field))}

      {:error, reason} ->
        if reason != :taken,
          do: Logger.warning("[EditSession] rejected #{inspect(elem(op, 0))} for #{inspect(field)}: #{category(reason)}")

        send(pid, {:edit_session, field, %{kind: :rejected, epoch: session.data.epoch, seq: seq, reason: reason}})
        {:noreply, %{session | data: Data.note_seq(session.data, field, pid, seq)}}
    end
  end

  def handle_cast({:read_only, pid, read_only}, session) do
    session = if read_only, do: clear_cursor(session, pid), else: session

    case session.clients do
      %{^pid => _} -> {:noreply, put_in(session.clients[pid].read_only, read_only)}
      _ -> {:noreply, session}
    end
  end

  def handle_cast({:release_rows, pid}, session), do: {:noreply, release_rows(session, pid)}

  def handle_cast({:release_turn, pid}, session), do: {:noreply, end_turn(session, pid)}

  # The caller stopped waiting. Its turn can have come in between.
  def handle_cast({:cancel_turn, pid, request}, session) do
    {given_up, turns} = Enum.split_with(session.turns, fn {_, turn} -> turn.request == request end)
    for {_, turn} <- given_up, do: Process.demonitor(turn.monitor, [:flush])
    session = %{session | turns: turns}
    {:noreply, if(match?(%{request: ^request}, session.turn), do: end_turn(session, pid), else: session)}
  end

  def handle_cast({:copy, copy, replaces}, session) do
    copies = [{copy, replaces} | List.keydelete(session.copies, copy, 0)]
    {open, left} = Enum.split_with(copies, fn {copy, _replaces} -> whereis(copy) != nil end)
    {:noreply, %{session | copies: open ++ Enum.take(left, @copies)}}
  end

  def handle_cast({:forget_copy, copy}, session),
    do: {:noreply, %{session | copies: List.keydelete(session.copies, copy, 0)}}

  def handle_cast(:copy_over, session),
    do: {:noreply, %{cancel_stop(session) | grace_ms: 0} |> maybe_schedule_stop()}

  def handle_cast({:save_failed, pid}, session), do: {:noreply, %{session | data: Data.release(session.data, pid)}}

  # The editor asked says it is done. The insert it cast came first, so the
  # state says whether it worked: if not, the next editor is asked.
  def handle_cast({:rescued, pid, field, group}, session) do
    session = settle_rescues(session, field)

    case session.rescues do
      %{{^field, ^group} => %{rescuer: ^pid}} -> {:noreply, reassign_rescue(session, field, group)}
      _ -> {:noreply, session}
    end
  end

  def handle_cast({:leave, pid, field}, session) do
    session = if field == :shared_text, do: clear_cursor(session, pid), else: session

    session =
      case session.clients do
        %{^pid => client} ->
          fields = MapSet.delete(client.fields, field)
          client = if field == :shared_text, do: Map.delete(client, :text_written), else: client

          if MapSet.size(fields) == 0,
            do: remove_client(session, pid),
            else: put_in(session.clients[pid], %{client | fields: fields})

        _ ->
          session
      end

    {:noreply, maybe_schedule_stop(session)}
  end

  @impl true
  def handle_info(:flush, session), do: {:noreply, Flush.start(session)}

  # What was left to store is stored. The session may stop now, if it waited
  # for that.
  def handle_info(:flushed, %{idle?: true, clients: clients} = session) when map_size(clients) == 0,
    do: {:stop, :normal, session}

  def handle_info(:flushed, session), do: {:noreply, session}
  def handle_info({:EXIT, _pid, _reason}, session), do: {:noreply, session}

  def handle_info({ref, _result} = message, session) when is_reference(ref) do
    case Flush.message(message, session) do
      :ignore -> {:noreply, session}
      session -> {:noreply, session}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason} = message, %{recovery: %{job: %{task: %{ref: ref}}}} = session),
    do: {:noreply, Flush.message(message, session)}

  def handle_info({:DOWN, ref, :process, pid, _reason}, session) do
    session = %{session | turns: Enum.reject(session.turns, fn {_, turn} -> turn.monitor == ref end)}
    session = if match?(%{monitor: ^ref}, session.turn), do: next_turn(session), else: session

    # A writer can lose its view in after_save. The context has returned,
    # but there is no successful announcement or receipt. Let peers read
    # the committed baseline before they cast their next save against it.
    with %{committed?: true, operations: ops} <- session.clients[pid][:text_written],
         true <- Enum.any?(ops, fn {_, field} -> field.pending? end) do
      tell_text(session, :saved, pid)
    end

    {:noreply, session |> interrupted(pid) |> remove_client(pid) |> maybe_schedule_stop()}
  end

  def handle_info({:expire_write, token}, session) do
    {:noreply, update_in(session.interrupted_writes, &Map.delete(&1, token))}
  end

  def handle_info({:rescue_timeout, field, group, token}, session) do
    case session.rescues do
      %{{^field, ^group} => %{token: ^token}} -> {:noreply, reassign_rescue(session, field, group)}
      _ -> {:noreply, session}
    end
  end

  def handle_info({:stop_if_idle, token}, %{stop_timer: {token, _}, clients: clients} = session)
      when map_size(clients) == 0,
      do:
        if(Flush.unwritten?(session),
          do: {:noreply, Flush.now(%{session | idle?: true})},
          else: {:stop, :normal, session}
        )

  def handle_info({:stop_if_idle, _token}, session), do: {:noreply, session}

  # A save that never rebased (it failed, or the editor went away mid-save)
  # must not keep the op log growing.
  def handle_info(:expire_marks, session) do
    Process.send_after(self(), :expire_marks, Data.mark_check_ms())
    {:noreply, %{session | data: Data.expire(session.data, now())}}
  end

  @impl true
  def terminate(_reason, session), do: Flush.finish(session)

  # Whatever a message has changed is stored
  defoverridable handle_call: 3, handle_cast: 2, handle_info: 2

  @impl true
  def handle_call(message, from, session), do: message |> super(from, session) |> store_changes(session)

  @impl true
  def handle_cast(message, session), do: message |> super(session) |> store_changes(session)

  @impl true
  def handle_info(message, session), do: message |> super(session) |> store_changes(session)

  # Why, without what was sent: a refusal can hold the op's values
  defp category({kind, _detail}) when is_atom(kind), do: kind
  defp category(kind) when is_atom(kind), do: kind
  defp category(_reason), do: :invalid

  defp store_changes(result, before) do
    case result do
      {:reply, reply, session} -> {:reply, reply, store_changes(session, before.text, before.data)}
      {:noreply, session} -> {:noreply, store_changes(session, before.text, before.data)}
      stop -> stop
    end
  end

  defp store_changes(%{text: text, data: data} = session, text, data), do: session
  defp store_changes(session, _text, _data), do: Flush.changed(session)

  # A replica rejoining onto a session that moved on to other rows: what it
  # holds is carried onto the session's state.
  defp merge_held(session, field, held, held_base, pid, opts) do
    case Data.merge_held(session.data, field, held, held_base, opts) do
      {:joined, _data} ->
        {session, []}

      {{:merged, conflicts}, data} ->
        # Work only the joiner held: only it can bring it back, from the
        # join's reply (`joiner_info/5`).
        session = %{session | data: data}
        broadcast_state(session, field, pid, :joined)
        session = reconcile_text(session, field)
        {session, conflicts}
    end
  end

  # The join's reply, with the joiner's own work the session could not take
  # (`rescues`, for it alone): its blocks another write removed meanwhile.
  defp joiner_info(session, field, pid, held, conflicts) do
    new = Data.state(session.data, field)

    rescues =
      conflicts
      |> Enum.group_by(&removed_top(held, new, &1))
      |> Enum.map(fn {group, uids} ->
        %{
          group: group,
          kept: kept_uid(session, field, held, new, group),
          uids: uids,
          rescuer: pid,
          owners: [pid],
          orphan?: false
        }
      end)

    Map.put(info(session, field, pid), :rescues, rescues)
  end

  defp written(:carry, _opts), do: :external
  defp written(_mode, opts), do: if(opts[:outside], do: :external, else: :saved)

  # `exclude`: an editor whose replica moves on with the reply of the call
  # that caused this rebase (a join, the replica's own rebase), and never
  # sees the broadcast.
  defp do_rebase(session, field, base, mode, by, left \\ [], over \\ nil) do
    with {:ok, data, conflicts} <- Data.rebase(session.data, field, base, mode, now(), left, over) do
      %{session | data: data} |> rebased(session, field, by, conflicts) |> tell_version(session)
    end
  end

  defp rebased(session, %{data: before} = was, field, {origin, reason, exclude}, conflicts) do
    [old, data] = [Data.state(before, field), session.data]
    session = Flush.rows_written(session, was, field, conflicts)

    if conflicts != [] do
      Logger.warning("[EditSession] unsaved work on #{inspect(conflicts)} could not be carried onto the new rows")
    end

    {session, rescues} = assign_rescues(session, field, old, Data.state(data, field), conflicts, exclude)
    worked = if rescues != [], do: Ops.worked(old)
    broadcast_state(session, field, origin, reason, rescues, worked)

    # A pending version can have put another text beneath what somebody is in
    session = if data.version == :unset, do: session, else: reconcile_text(session, field)

    # A normal save replays all later ops onto the same rows. Keep those
    # bindings (including undo history) across the new database ids.
    reset_text(session, fn
      {:block, ^field, uid, _}, _ -> reason != :saved or not Ops.known?(Data.state(data, field), uid)
      _, _ -> false
    end)
  end

  # The field's whole state, for every replica: after a rebase, or when a
  # joiner carried work onto it. `seqs` tells each replica which of its
  # pending ops the state already holds. `worked` are the blocks somebody had
  # unsaved work in, for the ones asked to bring theirs back.
  defp broadcast_state(session, field, origin, reason, rescues \\ [], worked \\ MapSet.new()) do
    message = state_message(session, field, origin, reason)
    broadcast(session, field, %{message | rescues: rescues, worked: worked || MapSet.new()})
  end

  defp state_message(%{data: data}, field, origin, reason) do
    entry = Map.fetch!(data.fields, field)

    %{
      kind: :rebase,
      epoch: data.epoch,
      rev: entry.rev,
      # the names and order of every saved row stay in the session
      # (`Data.merge_held/4`); replicas compare rows by structure alone
      base: Ops.keep_rows(entry.base),
      state: entry.state,
      began: entry.began.seen,
      seqs: entry.seqs,
      origin: origin,
      reason: reason,
      rescues: [],
      worked: MapSet.new()
    }
  end

  ## Rescues
  #
  # Unsaved work in blocks a write removed is brought back by one editor
  # still here: the blocks under one removed block (`group`, the top-most
  # one the write removed) all at once, as one copy (`kept_uid/5`), so two
  # editors' work in two children of one container comes back in one copy
  # of the container. One who changed them is asked first, else any editor
  # still here (the ones who did have left: `orphan?`). Never one whose
  # replica moved on with the reply of the call that caused the rebase (a
  # join, or the replica's own rebase: `exclude`), nor one that is going
  # away.
  #
  # Every editor computes what it would bring back; the one asked inserts
  # it and says so (`rescued/3`). The group is brought back when the
  # session has the copy's uid, whoever's insert put it there. If the one
  # asked has not brought it back within `rescue_timeout`, or leaves, the
  # next is asked (`:rescue`); with nobody left, the session waits once
  # more for a late insert before it reports the work lost. Every editor
  # that was here when the work was removed hears how it went.

  defp assign_rescues(session, _field, _old, _new, [], _exclude), do: {session, []}

  defp assign_rescues(session, field, old, new, conflicts, exclude) do
    here = session.clients |> Map.keys() |> Enum.filter(&Process.alive?/1) |> Enum.sort()
    # A translation has the blocks its source has, so nobody brings one back there
    able? = session.data.version == :unset
    able = if able?, do: Enum.reject(here, &(&1 == exclude or session.clients[&1].read_only)), else: []
    authors = Map.new(conflicts, &{&1, old |> Ops.marks(&1) |> Authors.accounts()})
    theirs? = fn pid, uid -> session.clients[pid].user_id in authors[uid] end

    conflicts
    |> Enum.group_by(&removed_top(old, new, &1))
    |> Enum.reduce({session, []}, fn {group, uids}, {session, rescues} ->
      owners = Enum.filter(here, fn pid -> Enum.any?(uids, &theirs?.(pid, &1)) end)
      orphan? = Enum.any?(uids, fn uid -> not Enum.any?(owners, &theirs?.(&1, uid)) end)
      own_able = Enum.filter(owners, &(&1 in able))

      pending = %{
        group: group,
        kept: kept_uid(session, field, old, new, group),
        uids: uids,
        owners: owners,
        orphan?: orphan?,
        present: here
      }

      case own_able ++ (able -- own_able) do
        [] ->
          # nobody can bring it back: those it concerns are told at once
          rescued_broadcast(session, field, pending, false)
          {session, rescues}

        [rescuer | waiting] ->
          pending = Map.put(pending, :rescuer, rescuer)
          {put_rescue(session, field, pending, waiting), [pending | rescues]}
      end
    end)
    |> then(fn {session, rescues} -> {session, Enum.reverse(rescues)} end)
  end

  # The uid the group's copy takes, chosen here so every editor asked
  # inserts the same one, and only it settles the rescue: `<group>-kept`,
  # or `<group>-kept-2` and on when that is taken (an earlier copy of the
  # group, still there after the group came back, or one a rescue still
  # waits for). The blocks under the group take the same suffix, so none of
  # theirs is taken either. In a working copy the suffix is made of its name, with the
  # editor in it as well as the ID: two copies can each bring the same block back, also
  # at one address, and one is saved before the other.
  defp kept_uid(session, field, old, new, group) do
    claimed = for {{^field, _group}, %{kept: kept}} <- session.rescues, into: MapSet.new(), do: kept
    uids = [group | if(match?(%Ops{}, old), do: Ops.descendants(old, group), else: [])]
    taken? = fn uid -> uid in claimed or (match?(%Ops{}, new) and Ops.known?(new, uid)) end

    kept = "-kept" <> copy_suffix(session.key)

    1
    |> Stream.iterate(&(&1 + 1))
    |> Stream.map(fn
      1 -> kept
      n -> "#{kept}-#{n}"
    end)
    |> Enum.find(fn suffix -> not Enum.any?(uids, &taken?.(&1 <> suffix)) end)
    |> then(&(group <> &1))
  end

  defp copy_suffix({_prefix, _schema, id, _language}) do
    name = with {name, _content} <- id, do: name

    if copy?(name),
      do: "-" <> (:sha256 |> :crypto.hash(name) |> Base.encode16(case: :lower) |> binary_part(0, 8)),
      else: ""
  end

  # The top-most block above `uid` (or `uid`) that the write removed.
  defp removed_top(%Ops{} = old, %Ops{} = new, uid) do
    case Map.get(old.parents, uid) do
      nil -> uid
      parent -> if Ops.known?(new, parent), do: uid, else: removed_top(old, new, parent)
    end
  end

  defp removed_top(_old, _new, uid), do: uid

  defp put_rescue(session, field, pending, waiting) do
    token = make_ref()
    Process.send_after(self(), {:rescue_timeout, field, pending.group, token}, session.settings.rescue_timeout)
    pending = Map.merge(pending, %{waiting: waiting, token: token, lost?: false})
    %{session | rescues: Map.put(session.rescues, {field, pending.group}, pending)}
  end

  # The copy is in the state: the group is back, whoever put it there.
  defp settle_rescues(session, field) do
    state = Data.state(session.data, field)

    session.rescues
    |> Enum.filter(fn {{f, _group}, pending} -> (f == field and state) && Ops.known?(state, pending.kept) end)
    |> Enum.reduce(session, fn {key, pending}, session ->
      rescued_broadcast(session, field, pending, true)
      %{session | rescues: Map.delete(session.rescues, key)}
    end)
  end

  # The one asked did not bring the group back: ask the next one still
  # here. With nobody left, wait once more for an insert still on its way,
  # then report the work lost.
  defp reassign_rescue(session, field, group) do
    case Map.fetch(session.rescues, {field, group}) do
      :error ->
        session

      {:ok, %{lost?: true} = pending} ->
        rescued_broadcast(session, field, pending, false)
        %{session | rescues: Map.delete(session.rescues, {field, group})}

      {:ok, pending} ->
        waiting = Enum.filter(pending.waiting, &(Map.has_key?(session.clients, &1) and Process.alive?(&1)))

        case waiting do
          [rescuer | rest] ->
            broadcast(session, field, %{kind: :rescue, epoch: session.data.epoch, group: group, rescuer: rescuer})
            put_rescue(session, field, %{Map.drop(pending, [:waiting, :token]) | rescuer: rescuer}, rest)

          [] ->
            session
            |> put_rescue(field, Map.drop(pending, [:waiting, :token]), [])
            |> update_in([Access.key(:rescues), {field, group}], &%{&1 | lost?: true})
        end
    end
  end

  defp rescued_broadcast(session, field, pending, ok?) do
    broadcast(session, field, %{
      kind: :rescued,
      epoch: session.data.epoch,
      group: pending.group,
      uids: pending.uids,
      owners: pending.owners,
      present: pending.present,
      orphan?: pending.orphan?,
      ok?: ok?
    })
  end

  defp reassign_rescues_of(session, pid) do
    session.rescues
    |> Enum.filter(fn {_key, pending} -> pending.rescuer == pid end)
    |> Enum.reduce(session, fn {{field, group}, _}, session -> reassign_rescue(session, field, group) end)
  end

  # A save, or a settling, that reads the state: what comes after that is kept for it
  defp marked(data, field, pid, :save), do: Data.mark_save(data, field, pid, now())
  defp marked(data, field, pid, :settle), do: Data.mark_save(data, field, {:settle, pid}, now())
  defp marked(data, _field, _pid, _purpose), do: data

  defp info(session, field, pid) do
    %{
      session: self(),
      epoch: session.data.epoch,
      rev: Data.rev(session.data, field),
      state: Data.state(session.data, field),
      seq: Data.seq(session.data, field, pid),
      by: by(session, field, pid),
      began: Data.began(session.data, field).seen,
      version: session.data.version
    }
  end

  defp text_snapshot(session) do
    retired = (session.text && session.text.retired) || %{}
    markers = Map.new(retired, fn {key, _} -> {key, :retired} end)
    {Map.merge(Text.values(session.text), retired), Map.merge(Text.versions(session.text), markers), session.text_save}
  end

  # The form shows a list's rows from its own replica. It asks here for the
  # ordinary inputs alone.
  defp text_request(session, pid, {:validate, targets, identity}) do
    {values, versions, seen} = text_snapshot(session)
    versions = Map.reject(versions, fn {key, _} -> is_row_key(key) end)

    # A targeted ordinary input replaces the previous raw value. Once
    # bound, the client sends the edit as a Yjs update instead.
    op = %{author_id: session.clients[pid].user_id, id: identity}

    ordinary =
      for key <- targets,
          previous = session.text && (session.text.retired[key] || session.text.fields[{:entry, key}]),
          previous[:retired?] || previous[:kind] == :input,
          Entry.fresh?(previous, op),
          do: key

    versions = Map.drop(versions, ordinary)
    {:reply, {Map.drop(values, ordinary), versions, seen, Entry.project(session.text, Map.keys(versions))}, session}
  end

  # A writer can verify the save after this replacement session has
  # already started. Its original operation order still applies.
  defp text_request(session, _pid, {:confirmed, fields}), do: {:reply, :ok, restore_entries(session, fields, nil)}

  defp text_request(session, _pid, :operations), do: {:reply, Entry.project(session.text), session}

  defp text_request(session, _pid, {:operations, keys}), do: {:reply, Entry.replicas(session.text, keys), session}

  defp text_request(session, _pid, :projection),
    do: {:reply, {Text.values(session.text), Entry.replicas(session.text)}, session}

  defp text_request(session, _, :rich_fields), do: {:reply, Text.rich_fields(session.text), session}

  defp text_request(session, _pid, :values), do: {:reply, Text.values(session.text), session}

  defp text_request(session, _pid, {:block_values, field, uid}) do
    {:reply, Text.block_values(session.text, field, uid), session}
  end

  defp text_request(session, _pid, {:bound_block?, field, uid, target}),
    do: {:reply, Text.bound_block?(session.text, field, uid, target), session}

  defp text_request(session, pid, {:saved, entry, mode}),
    do: text_request(session, pid, {:saved, entry, mode, %{}, session.text_save})

  defp text_request(session, pid, {:saved, entry, mode, named, seen}),
    do: text_request(session, pid, {:saved, entry, mode, named, seen, :ok})

  # `named`: what the writer called the rows of a list without row ids
  # (`Entry.name_rows/4`), for a session that began after the write.
  defp text_request(session, pid, {:saved, entry, mode, named, seen, reply}) do
    if Text.verify?(mode, seen, session.text_save, session.text) do
      {:reply, {:verify, Text.verification(seen, session.text_save, entry, mode, session.text)}, session}
    else
      session = name_rows(session, pid, named)
      read = Text.reading(session.text, entry)
      confirmed = Text.confirmed(seen, read, mode, collected(session))
      collected = session.clients[pid][:text_written][:operations] || %{}

      {held, written_at} =
        case reply do
          {:notice, displaced, at} -> {Map.merge(displaced, collected), at}
          _ -> {collected, nil}
        end

      notice = Entry.confirmation(held, confirmed, read, written_at)
      notice = Entry.name_notice(notice, Entry.project(session.text, Map.keys(notice)))
      clients = if mode == :outside, do: session.clients, else: drop_write(session.clients, pid)
      saved = save_text(%{session | clients: clients}, entry, confirmed, notice)
      reply = if reply == :ok, do: :ok, else: {:ok, Entry.replicas(saved.text), notice}
      {:reply, reply, saved}
    end
  end

  defp text_request(session, pid, :release_rows), do: {:reply, :ok, release_rows(session, pid)}
  defp text_request(session, pid, :release_collection), do: {:reply, :ok, release_collection(session, pid)}

  defp text_request(session, pid, request) do
    with %{fields: fields} <- session.clients[pid],
         true <- MapSet.member?(fields, :shared_text) and not read_only?(session, pid) do
      write_text(session, pid, request)
    else
      _ -> {:reply, :error, session}
    end
  end

  # A normal return without a commit, or the ordered cancellation of
  # a timed-out collection, rules out this write. A DOWN never does.
  defp release_rows(session, pid), do: session |> release_collection(pid) |> end_turn(pid)

  defp release_collection(session, pid) do
    write = session.clients[pid][:text_written]
    session = %{session | clients: drop_write(session.clients, pid)}

    if write && !write[:committed?] && write.collected != %{} do
      {names, text} = Text.refused(session.text, write.token, write.collected)
      text = Entry.saved(session.text, text)
      if text != session.text, do: tell_text(session, :saved)
      replace_text(session, names, text)
    else
      session
    end
  end

  defp drop_write(clients, pid) when is_map_key(clients, pid),
    do: update_in(clients[pid], &Map.delete(&1, :text_written))

  defp drop_write(clients, _), do: clients

  # Writers whose results other fields' reads have to be judged by, those
  # that left during the write included.
  defp collected(session) do
    active = for {_, %{text_written: write}} <- session.clients, do: {write.token, write.collected}
    active ++ Map.to_list(session.interrupted_writes)
  end

  # If the writer dies mid-call we cannot tell whether it committed. Keep
  # what it collected until a read shows it, or grace expires.
  defp interrupted(session, pid) do
    case session.clients[pid][:text_written] do
      nil ->
        session

      %{token: token, collected: collected} ->
        Process.send_after(self(), {:expire_write, token}, session.grace_ms)
        put_in(session.interrupted_writes[token], collected)
    end
  end

  # A read settles only the leaves it loaded. A later restore may reuse
  # an observed value while its writer is still in a callback.
  defp observe(session, unloaded) do
    clients =
      Map.new(session.clients, fn
        {pid, %{text_written: %{committed?: true} = write} = client} ->
          {pid, put_in(client.text_written.collected, Map.take(write.collected, unloaded))}

        other ->
          other
      end)

    interrupted =
      for {token, collected} <- session.interrupted_writes,
          remaining = Map.take(collected, unloaded),
          remaining != %{},
          into: %{},
          do: {token, remaining}

    %{session | clients: clients, interrupted_writes: interrupted}
  end

  defp turn(pid, request), do: %{pid: pid, request: request, monitor: Process.monitor(pid)}

  defp end_turn(%{turn: %{pid: pid, monitor: monitor}} = session, pid) do
    Process.demonitor(monitor, [:flush])
    next_turn(session)
  end

  defp end_turn(session, _), do: session

  defp next_turn(%{turns: []} = session), do: %{session | turn: nil}

  defp next_turn(%{turns: [{from, turn} | turns]} = session) do
    GenServer.reply(from, :ok)
    %{session | turn: turn, turns: turns}
  end

  # The registry alias is for callers looking up a stored row by its
  # current language. All its editors subscribe to the stable row topic.
  defp register_language(%{key: {prefix, schema, id, nil}} = session, language) do
    language = language && to_string(language)

    if language != session.language do
      if session.language, do: Registry.unregister(@registry, {prefix, schema, id, session.language})
      if language, do: Registry.register(@registry, {prefix, schema, id, language}, nil)
    end

    %{session | language: language}
  end

  defp register_language(session, _), do: session

  defp save_text(session, entry, mode, notice) do
    baseline = Text.safe_baseline(session.text, entry, session.rich, mode)
    {names, text, unloaded} = Text.saved(session.text, baseline, mode)
    text = Entry.saved(session.text, text, notice)

    # Send the order before this process can go DOWN. The save notice
    # can reach an observer too late to ask this session for its projection.
    if text && text.retired != session.text.retired,
      do: tell_text(session, {:retired, text.retired})

    session = register_language(session, Map.get(entry, :language))
    session = %{observe(session, unloaded) | text_save: make_ref()}
    if match?({:outside, _}, mode), do: tell_text(session, :saved)
    session = replace_text(session, names, text)
    Flush.now(session)
  end

  defp write_text(session, pid, {:fields, edits}) do
    edits = Enum.filter(edits, &safe_edit?(session, &1.key, &1))
    {changes, names, text} = Entry.edit(session.text, edits, session.clients[pid], session.data.epoch)
    session = replace_text(session, names, text)
    if changes != %{}, do: tell_text(session, {:fields, Map.keys(changes)}, pid)
    {:reply, {:ok, changes}, if(changes == %{}, do: session, else: worked_on(session, pid))}
  end

  # Keep the exact observations with the writer too. A callback may
  # outlive this session, even when an edit's notification is still queued.
  defp write_text(session, pid, {:collect_for_save, checked, {:projection, allowed}}) do
    case write_text(session, pid, {:collect_for_save, checked, allowed}) do
      {:reply, {values, versions, seen}, next} ->
        {:reply, {values, versions, seen, Entry.project(session.text, allowed)}, next}

      other ->
        other
    end
  end

  # Check access in the form, then take the current values and guard
  # them together. A hidden sibling may only be approved for the exact
  # action this form submitted, never a later edit to the same key.
  defp write_text(session, pid, {:collect_for_save, checked, allowed}) do
    {values, versions, seen} = text_snapshot(session)

    if Enum.all?(versions, fn {key, version} -> checked[key] == version end) do
      values = Map.take(values, allowed)
      versions = Map.take(versions, allowed)

      # A normalization can replace the binding without changing the
      # field. Keep the exact version the form took.
      collected =
        for {key, version} <- versions, version not in [:stored, :retired], into: %{}, do: {key, {version, :pending}}

      session =
        if collected == %{} do
          session
        else
          session = put_write(session, pid, %{}, collected)
          put_in(session.clients[pid][:text_written][:operations], Entry.collect(session.text, versions))
        end

      {:reply, {values, versions, seen}, session}
    else
      {:reply, {:check, versions}, session}
    end
  end

  # Ids for the added rows a write holds, `%{{list, row} => id}`. Every
  # editor learns them before the write can be read.
  defp write_text(session, pid, {:reserve, ids}) do
    {changes, text} = Entry.reserve(session.text, ids, session.clients[pid], session.data.epoch)
    session = %{session | text: text, text_save: make_ref()}
    if changes != %{}, do: tell_text(session, {:fields, Map.keys(changes)}, pid)
    {:reply, {:ok, changes}, session}
  end

  # Record the returned values before callbacks, without publishing a
  # save. A scoped read already in flight must start again. The next writer
  # of the entry's lists can read what this one stored.
  defp write_text(session, pid, {:committed, named, versions, returned}) do
    values = Map.new(returned, fn {_, {version, value}} -> {version, value} end)
    collected = get_in(session.clients, [pid, :text_written, :collected]) || %{}
    written = Map.new(collected, fn {key, {version, _}} -> {key, {version, values[version]}} end)
    session = session |> name_rows(pid, named) |> put_write(pid, versions, written)
    session = put_in(session.clients[pid][:text_written][:committed?], true)
    {:reply, :ok, end_turn(%{session | text_save: make_ref()}, pid)}
  end

  defp write_text(session, pid, {:bind, key, kind, value}) do
    write_text(session, pid, {:bind, key, kind, value, nil})
  end

  defp write_text(session, pid, {:bind, key, kind, value, target}) do
    key = canonical(session, key)

    cond do
      # Nothing is wrong with the text
      not text_target?(session, pid, key) -> {:reply, :gone, session}
      safe_seed?(session, key, kind, value) -> bind_text(session, pid, key, kind, value, target)
      true -> {:reply, :error, session}
    end
  end

  defp write_text(session, pid, {:cursor, key, name, user, cursor}) do
    key = canonical(session, key)

    with %{fields: %{^key => %{name: ^name, kind: :rich, snapshot: _}}} <- session.text,
         true <- text_target?(session, pid, key) do
      payload = %{name: name, user: user, cursor: cursor}
      tell_text(session, {:cursor, key, payload, pid})
      cursors = if cursor, do: Map.put(session.cursors, pid, {key, payload}), else: Map.delete(session.cursors, pid)
      {:reply, :ok, %{session | cursors: cursors}}
    else
      _ -> {:reply, :error, session}
    end
  end

  defp write_text(session, pid, {:update, key, name, encoded, path}) do
    key = canonical(session, key)
    check_html? = match?({:entry, _}, key) and Text.rich?(elem(key, 1), session.rich)

    with true <- text_target?(session, pid, key),
         {:ok, field, text} <- Text.update(session.text, key, name, encoded, check_html?),
         # A redelivered update changes nothing, and makes nobody a contributor
         changed? = session.text.fields[key].rev != field.rev,
         identity = Base.url_encode64(:crypto.hash(:sha256, [name, encoded]), padding: false),
         {:ok, session} <- put_text(session, key, path, field.value, if(changed?, do: {pid, identity})) do
      text =
        if changed? do
          {operation, text} = Entry.bound(text, key, session.clients[pid], session.data.epoch, identity)
          change = %{name: name, update: Base.encode64(field.delta), value: field.value, operation: operation}
          tell_text(session, {:change, key, change, pid})
          text
        else
          text
        end

      {:reply, :ok, %{session | text: Text.track_target(text, key, path)}}
    else
      _ -> {:reply, :error, session}
    end
  end

  # A form can know a row by its other name.
  defp canonical(%{text: %Text{} = text}, {:entry, key}) when is_row_key(key),
    do: {:entry, Rows.canonical(key, text.fields |> Rows.registers() |> Rows.names())}

  defp canonical(_, key), do: key

  defp name_rows(session, _, named) when named == %{}, do: session

  defp name_rows(session, pid, named) do
    client = session.clients[pid] || %{user_id: nil}
    {keys, text} = Entry.name_rows(session.text, named, client, session.data.epoch)
    session = %{session | text: text}
    tell_text(session, {:fields, keys}, pid)
    session
  end

  defp restore_entries(session, fields, origin) do
    held = Map.filter(fields, fn {key, field} -> safe_replica?(session, key, field) end)
    {changes, names, text} = Entry.restore(session.text, held)
    session = replace_text(session, names, text)
    if changes != %{}, do: tell_text(session, {:fields, Map.keys(changes)}, origin)
    session
  end

  # A server caller can supply a field or rejoin with a replica without
  # going through the browser's input resolver. Check the baseline too.
  defp safe_replica?(session, key, %{retired?: true}) when is_atom(key),
    do: safe_seed?(session, {:entry, key}, nil, nil)

  defp safe_replica?(session, key, field), do: safe_edit?(session, key, field)

  defp safe_edit?(_, {kind, _, _, _}, _) when kind != :leaf, do: true

  defp safe_edit?(session, key, field) do
    Entry.allowed?(field, &safe_seed?(session, {:entry, key}, nil, &1)) and Text.safe?(key, field.initial, session.rich)
  end

  # Which rows a list has, and their order, are not input.
  defp safe_seed?(_, {:entry, {kind, _, _, _}}, _, _) when kind != :leaf, do: true

  defp safe_seed?(session, {:entry, {:leaf, list, _, name} = key}, kind, value) do
    {_, schema, _, _} = session.key
    rich = if kind == :rich, do: [{:leaf, Rows.shape(list), name}], else: session.rich
    not Sensitive.field?(Rows.schema(schema, list), Rows.column(name)) and Text.safe?(key, value, rich)
  end

  defp safe_seed?(session, {:entry, key}, kind, value) when is_atom(key) or tuple_size(key) == 2 do
    {_, schema, _, _} = session.key
    rich = if kind == :rich, do: [key], else: session.rich
    not Sensitive.field?(schema, Entry.parent(key)) and Text.safe?(key, value, rich)
  end

  defp safe_seed?(_, _, _, _), do: true

  # The collection, reserved IDs, returned values and any grace timer
  # belong to one save. The same editor's next save gets a fresh token.
  defp put_write(session, pid, versions, collected) do
    token = get_in(session.clients, [pid, :text_written, :token]) || make_ref()
    operations = get_in(session.clients, [pid, :text_written, :operations]) || %{}

    put_in(session.clients[pid][:text_written], %{
      versions: versions,
      collected: collected,
      token: token,
      operations: operations
    })
  end

  defp bind_text(session, pid, key, kind, value, target) do
    text = session.text || Text.new()
    previous = text.fields[key]

    case Text.bind(text, key, kind, value) do
      {:ok, field, text} ->
        if is_nil(previous) or previous.kind == :input, do: announce_binding(session, pid, key, kind)
        cursors = for {other, {^key, cursor}} <- session.cursors, other != pid, do: cursor
        reply = %{name: field.name, snapshot: Base.encode64(field.snapshot), value: field.value, cursors: cursors}
        reply = if field[:deletion], do: Map.put(reply, :deletion, field.deletion), else: reply
        {:reply, {:ok, reply}, %{session | text: Text.track_target(text, key, target)}}

      :error ->
        failed_bind(session, text, key, kind, value)
    end
  end

  # An alternate plain form can already be open when the rich editor
  # first claims the field. It must lock before focus.
  defp announce_binding(session, pid, {:entry, key}, :rich) when is_atom(key), do: tell_text(session, :rich_bound, pid)
  defp announce_binding(_, _, _, _), do: :ok

  defp failed_bind(session, text, {:entry, key} = id, :rich, value) when is_atom(key) and is_binary(value) do
    case text.fields[id] do
      nil ->
        retain(session, Text.retain(text, id, value))

      %{kind: :input} = input ->
        field = %{input | kind: :rich}
        retain(session, {field, put_in(text.fields[id], field)})

      existing ->
        {:reply, binding_error(existing, id, :rich), session}
    end
  end

  defp failed_bind(session, text, key, kind, _) do
    {:reply, binding_error(text.fields[key], key, kind), session}
  end

  defp retain(session, {field, text}) do
    tell_text(session, :rich_bound)
    {:reply, {:read_only, Map.take(field, [:name, :value])}, %{session | text: text}}
  end

  defp binding_error(%{kind: :rich, snapshot: _} = field, {:entry, key}, :plain) when is_atom(key),
    do: {:incompatible, Map.take(field, [:name, :value])}

  defp binding_error(field, _, _) do
    if Text.retained?(field), do: {:read_only, Map.take(field, [:name, :value])}, else: :error
  end

  defp text_target?(_session, _pid, nil), do: false
  defp text_target?(_session, _pid, {:entry, _}), do: true

  # A form that is behind can have a row that is gone, as when a colleague has just reset a
  # reference: its text would be in a document that nobody else has
  defp text_target?(session, pid, {:block, field, uid, path}) do
    state = Data.state(session.data, field)

    MapSet.member?(session.clients[pid].fields, field) and is_struct(state, Ops) and
      Ops.text_value(state, uid, path, Data.base(session.data, field)) != :removed
  end

  defp put_text(session, {:entry, _}, _, _, _), do: {:ok, session}

  defp put_text(session, {:block, field, uid, stable}, path, value, author) do
    op = {:set_field, uid, path, value, Data.rev(session.data, field)}

    by =
      with {pid, identity} <- author,
           %{user_id: user_id} = client <- session.clients[pid],
           do: {:merged, user_id |> Authors.operation(client[:form], identity) |> Map.put(:version, client[:version])}

    with {:ok, data} <- Data.apply_op(session.data, field, op, nil, by),
         # A change that finds no row to go in is none, and its page has to hear that
         {:ok, ^value} <- Ops.text_value(Data.state(data, field), uid, stable) do
      # Every replica (including the sender) consumes the merged value.
      broadcast(session, field, %{kind: :op, epoch: data.epoch, rev: Data.rev(data, field), op: op, by: by, origin: :text})

      {:ok, %{session | data: data}}
    end
  end

  defp reconcile_text(%{text: nil} = session, _), do: session

  defp reconcile_text(session, field) do
    {names, text} = Text.reconcile(session.text, field, Data.state(session.data, field), Data.base(session.data, field))
    replace_text(session, names, text)
  end

  defp reset_text(%{text: nil} = session, _predicate), do: session

  defp reset_text(session, predicate) do
    {names, text} = Text.drop(session.text, predicate)
    replace_text(session, names, text)
  end

  defp replace_text(session, names, text) do
    if names != [], do: tell_text(session, {:reset, names})
    cursors = Map.reject(session.cursors, fn {_, {_, cursor}} -> cursor.name in names end)
    %{session | text: text, cursors: cursors}
  end

  defp clear_cursor(session, pid) do
    case Map.pop(session.cursors, pid) do
      {nil, _} ->
        session

      {{key, payload}, cursors} ->
        tell_text(session, {:cursor, key, %{payload | cursor: nil}, pid})
        %{session | cursors: cursors}
    end
  end

  defp tell_text(session, message, except \\ nil) do
    for {pid, client} <- session.clients, pid != except, MapSet.member?(client.fields, :shared_text) do
      send(pid, {:edit_text, self(), message})
    end
  end

  # Whoever puts a working copy in its session may do that, whatever they may do with
  # the entry (`seed/3`)
  defp read_only?(session, pid), do: match?(%{^pid => %{read_only: true}}, session.clients) and not seeding?(session, pid)

  defp worked_on(session, pid), do: if(seeding?(session, pid), do: session, else: Flush.worked_on(session))
  defp seeding?(session, pid), do: Enum.any?(session.seeds, &match?({_part, {^pid, _waiting}}, &1))

  defp track(session, pid, field, opts) do
    session = cancel_stop(session)
    read_only = Keyword.get(opts, :read_only, false)

    case session.clients do
      %{^pid => client} ->
        client = %{client | fields: MapSet.put(client.fields, field), read_only: read_only}
        put_in(session.clients[pid], stream(client, field, opts))

      _ ->
        client = %{
          ref: Process.monitor(pid),
          user_id: opts[:user_id],
          form: opts[:form],
          read_only: read_only,
          fields: MapSet.new([field]),
          streams: %{},
          copy?: copy?(elem(session.key, 2))
        }

        put_in(session.clients[pid], stream(client, field, opts))
    end
  end

  # What names the ops this replica casts. Each replica counts its own from
  # the start (`operation/2`).
  defp stream(client, field, opts) do
    client = if opts[:form], do: %{client | form: opts[:form]}, else: client
    put_in(client.streams[field], Ecto.UUID.generate())
  end

  defp by(session, field, pid) do
    with %{user_id: user_id, form: form, streams: %{^field => stream}} <- session.clients[pid],
         do: %{author_id: user_id, form: form, stream: stream, version: session.clients[pid][:version]}
  end

  defp stand_on(%{clients: clients} = session, pid, version) when is_map_key(clients, pid),
    do: put_in(session.clients[pid][:version], version)

  defp stand_on(session, _pid, _version), do: session

  defp do_join(session, pid, field, base, held, opts) do
    late? = late?(session.data, field, opts)
    looks? = looks?(session.data, field, opts)
    {brought, held_base} = brought({base, held}, {looks?, late?}, opts)
    # Only what is brought whole says what the field begins with
    data_opts = if late? or looks?, do: Keyword.delete(opts, :seen), else: opts

    case Data.join(session.data, field, base, brought, held_base, data_opts) do
      {:mismatch, data} ->
        # A pending version's changes aren't carried: the joiner puts the field on them
        if opts[:rebase] == true and is_nil(opts[:over]) and data.version == :unset do
          # the joiner read the rows again and they are not the ones the
          # session was built on: every editor reads them (`:rows_read`)
          session = do_rebase(%{session | data: data}, field, base, :carry, {pid, :rows_read, pid})
          {session, conflicts} = merge_held(session, field, brought, held_base, pid, data_opts)
          {{:ok, joined(session, field, pid, held, conflicts, late?, opts)}, session}
        else
          {{:error, :base_mismatch}, %{session | data: data}}
        end

      {{:merged, conflicts}, data} ->
        session = tell_version(%{session | data: data}, session)
        broadcast_state(session, field, pid, :joined)
        {{:ok, joined(session, field, pid, held, conflicts, late?, opts)}, session}

      {_seeded_or_joined, data} ->
        session = tell_version(%{session | data: data}, session)
        {{:ok, joined(session, field, pid, held, [], late?, opts)}, session}
    end
  end

  defp joined(session, field, pid, held, conflicts, false, _opts), do: joiner_info(session, field, pid, held, conflicts)

  defp joined(session, field, pid, held, conflicts, true, opts) do
    seen = seen(session.data, field)

    gone =
      gone(
        session,
        field,
        session.clients[pid].user_id,
        Map.merge(opts[:late][:gone] || %{}, saved_authors(held)),
        if(Replica.covers?(seen, opts[:seen]), do: opts[:confirmed], else: [])
      )

    info = joiner_info(session, field, pid, held, conflicts ++ gone)
    Map.put(info, :late, %{seen: seen, began: Data.began(session.data, field)})
  end

  defp saved_authors(state), do: Map.filter(state.authors, fn {uid, _marks} -> state.statuses[uid] == :persisted end)

  defp seen(data, field), do: [{data.epoch, Data.rev(data, field)} | Data.began(data, field).seen]

  # The blocks another write has removed with work of the joiner's in them, beside the
  # operations this session `had`: it has dealt with those.
  defp gone(session, field, user_id, authors, had) do
    [now, base] = [Data.state(session.data, field), Data.base(session.data, field)]

    for {uid, marks} <- authors,
        not Ops.known?(now, uid) and not Ops.known?(base, uid),
        Enum.any?(marks, fn {_part, by} -> Enum.any?(by, &(&1.author_id == user_id and &1.id not in had)) end),
        do: uid
  end

  # Everybody's work is for a field nobody has begun on, on the rows it was made
  # on: a session that went on without the joiner can have newer from the others. A
  # working copy goes on over what they have saved.
  defp late?(data, field, opts) do
    opts[:late] != nil and opts[:read_only] != true and
      (Data.begun?(data, field) or Map.get(opts[:late], :gone, %{}) != %{} or
         (opts[:late].saved? and opts[:private] != true))
  end

  # Someone who may not change the entry brings nothing into the session,
  # not even through a rejoin with work it holds.
  defp brought({base, held}, {looks?, late?}, opts) do
    {_version, clean} = opts[:over] || {:unset, base}

    cond do
      looks? -> {clean, clean}
      # The rows it had name what it sends next
      late? -> {opts[:late].base, opts[:late].base}
      true -> {held, opts[:held_base] || base}
    end
  end

  # A working copy is its editor's alone, and a tab that only shows it can be the
  # one that has it
  defp looks?(data, field, opts),
    do: opts[:read_only] == true and (opts[:private] != true or Data.begun?(data, field))

  defp remove_client(session, pid) do
    session = clear_cursor(session, pid)

    case Map.pop(session.clients, pid) do
      {nil, _} ->
        reassign_seeds_of(session, pid)

      {client, clients} ->
        Process.demonitor(client.ref, [:flush])
        session = %{session | clients: clients, data: Data.drop_client(session.data, pid)}
        session |> reassign_rescues_of(pid) |> reassign_seeds_of(pid) |> Flush.left(pid)
    end
  end

  # It joins next, and can be gone before that
  defp seeds(session, pid, part) do
    if not is_map_key(session.clients, pid), do: Process.monitor(pid)
    put_in(session.seeds[part], {pid, []})
  end

  # It left before it was done
  defp reassign_seeds_of(session, pid),
    do: Enum.reduce(session.seeds, session, fn {part, _seed}, session -> reassign_seed(session, part, pid) end)

  # Whoever waits may have gone, or no longer ask
  defp reassign_seed(session, part, pid) do
    case session.seeds[part] do
      {seeding, waiting} ->
        waiting = Enum.filter(waiting, fn {waiting, _tag} -> waiting != pid and Process.alive?(waiting) end)
        if seeding == pid, do: seed_next(session, part, waiting), else: put_in(session.seeds[part], {seeding, waiting})

      _done_or_nobody ->
        session
    end
  end

  defp seed_next(session, part, []), do: put_in(session.seeds[part], nil)

  defp seed_next(session, part, [{next, _tag} = from | waiting]) do
    GenServer.reply(from, :seed)
    put_in(seeds(session, next, part).seeds[part], {next, waiting})
  end

  defp maybe_schedule_stop(%{clients: clients, stop_timer: nil} = session) when map_size(clients) == 0 do
    token = make_ref()
    %{session | stop_timer: {token, Process.send_after(self(), {:stop_if_idle, token}, session.grace_ms)}}
  end

  defp maybe_schedule_stop(session), do: session

  defp cancel_stop(%{stop_timer: nil} = session), do: %{session | idle?: false}

  defp cancel_stop(%{stop_timer: {_token, timer}} = session) do
    Process.cancel_timer(timer)
    %{session | stop_timer: nil, idle?: false}
  end

  # The pending version moved: every form in the entry hears it (routed to
  # the Form by `BrandoAdmin.LiveView.Form.Hooks`).
  defp tell_version(%{data: %{version: version}} = session, %{data: before}) do
    if version != before.version,
      do: PubSub.broadcast(Brando.pubsub(), session.topic, {:edit_session_version, version})

    session
  end

  defp broadcast(session, field, message) do
    PubSub.broadcast(Brando.pubsub(), session.topic, {:edit_session, field, message})
  end

  defp now, do: System.monotonic_time(:millisecond)
end

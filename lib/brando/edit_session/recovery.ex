defmodule Brando.EditSession.Recovery do
  @moduledoc """
  What an edit session has stored of its editors' unsaved work, and what is
  still to be stored. Pure: the session gives it the work there is now, writes
  the flushes it answers with (`Brando.Drafts.store/1`) and reports how that
  went.

  ## Work

  `entry_work/2` reads it from the entry's registers, as a map from account
  and named form to that account's own edits by address:

  | Edit | Address | Value |
  | --- | --- | --- |
  | A field | `["title"]`, `["title", "en"]` | `%{"title" => raw}`, `%{"title" => %{"en" => raw}}` |
  | A row added or removed | `["rows", "member", …list, row]` | `%{"op" => "add", "after" => row, "at" => n}` or `%{"op" => "remove"}` |
  | Rows moved | `["rows", "order", …list]` | `%{"moves" => [[row, after]]}` |
  | A row's input | `["rows", "leaf", …list, row, column]`, with a language after it | `%{"cover_id" => raw}` |
  | A block | `["blocks", field, uid]` | `BrandoAdmin.Components.Form.BlockField.Recovery` |

  Text merged from several editors is the work of each of them. Everything
  else is that of whoever changed it last. A place is told by a row that is
  stored or the author's own: a colleague's unsaved one can be gone when the
  work is applied again.

  ## Drafts

  Each account has one draft per named form. An edit whose `mark` has changed
  since it was last seen gets the next operation number. One that is no longer
  there has been saved or taken back, and its address is emptied, but for one
  that went with what somebody else did (`keep/3`). A draft without edits is
  closed, and the next edit starts another that goes on from it.

  Numbers are given here and not when an edit is written, so that a save can
  name what it collected before that is stored (`collected/3`).
  """

  alias Brando.Drafts
  alias Brando.Drafts.Params
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Drafts.RecoveryEdit
  alias Brando.EditSession.Rows
  alias Brando.EditSession.Text

  defstruct writer: nil, next: 1, drafts: %{}

  @type account :: {owner_id :: term(), form_name :: String.t()}
  @type address :: [String.t()]
  @typedoc "Where an edit was restored from, with the value that is left there when some of it was."
  @type moved :: address() | {address(), map()}
  @typedoc """
  One edit as it is now. `mark` changes with it. `read` gives its value, the
  stored value it was made over and its label, and is asked only for an edit
  that is to be written. `gone?` when it is in something somebody else took out:
  no save has it. `left?` when the entry has been written without that since.
  `module` is the one a block follows.
  """
  @type edit :: %{
          required(:mark) => term(),
          required(:streams) => map(),
          required(:read) => (-> {map(), String.t() | nil, String.t() | nil}),
          optional(:gone?) => boolean(),
          optional(:left?) => boolean(),
          optional(:module) => map()
        }
  @type work :: %{optional(account()) => %{optional(address()) => edit()}}
  @typedoc """
  What a draft says beside its edits, given where those are, the module of each
  block and whether it is `gone?`: somebody else has taken it out.
  """
  @type payload :: (account(), %{optional(address()) => %{module: map() | nil, gone?: boolean()}} -> map())
  @type t :: %__MODULE__{writer: Ecto.UUID.t(), next: pos_integer(), drafts: %{optional(account()) => map()}}

  @doc "Nothing is stored yet by the session with the token `writer`."
  @spec new(Ecto.UUID.t()) :: t()
  def new(writer \\ Ecto.UUID.generate()), do: %__MODULE__{writer: writer}

  @doc "The draft of `account`, which has one from now on."
  @spec draft_id(t(), account()) :: {Ecto.UUID.t(), t()}
  def draft_id(%__MODULE__{} = recovery, account) do
    draft = draft(recovery, account)
    {draft.id, put_in(recovery.drafts[account], draft)}
  end

  defp draft(recovery, account), do: Map.get_lazy(recovery.drafts, account, fn -> new_draft(nil) end)

  defp new_draft(continues),
    do: %{id: Ecto.UUID.generate(), continues: continues, held: %{}, payload: %{}, moves: %{}, taken: []}

  @doc """
  Gives every edit of `work` that has changed the next operation number, and
  lets go of what is gone and was never written.
  """
  @spec number(t(), work()) :: t()
  def number(%__MODULE__{} = recovery, work) do
    accounts = Enum.uniq(Map.keys(work) ++ Map.keys(recovery.drafts))

    Enum.reduce(accounts, recovery, fn account, recovery ->
      edits = Map.get(work, account, %{})
      draft = draft(recovery, account)
      held = Map.new(draft.held, fn {address, held} -> {address, still_kept(held, address, edits)} end)
      kept = Map.filter(held, fn {address, held} -> is_map_key(edits, address) or written?(held) or held.kept != nil end)

      {held, next} = edits |> Enum.sort_by(&elem(&1, 0)) |> Enum.reduce({kept, recovery.next}, &number_edit/2)

      if held == %{} and not is_map_key(recovery.drafts, account),
        do: recovery,
        else: %{recovery | next: next, drafts: Map.put(recovery.drafts, account, %{draft | held: held})}
    end)
  end

  defp number_edit({address, %{mark: mark} = edit}, {held, next}) do
    case held do
      %{^address => %{mark: ^mark}} ->
        {held, next}

      _ ->
        written = get_in(held, [address, :written])

        now = %{
          operation: next,
          mark: mark,
          module: edit[:module],
          left?: edit[:left?] == true,
          written: written,
          refused?: false,
          unread: nil,
          kept: nil
        }

        {Map.put(held, address, now), next + 1}
    end
  end

  # Until it is there again, or in a copy of its block
  defp still_kept(%{kept: %{copies: copies}} = held, address, edits) do
    if is_map_key(edits, address) or copies(edits, address) -- copies != [], do: %{held | kept: nil}, else: held
  end

  defp still_kept(held, _address, _edits), do: held

  # A block that is brought back is `<uid>-kept`, or `<uid>-kept-2` and on
  defp copies(edits, ["blocks", field, uid]),
    do: for({["blocks", ^field, copy], _edit} <- edits, String.starts_with?(copy, uid <> "-kept"), do: copy)

  defp copies(_edits, _address), do: []

  @doc """
  The `edits` of `account`, numbered already, are gone from its work, though they
  weren't saved: somebody else has removed what they were in, or the entry was
  written without it. They stay stored, for their author to look at.
  """
  @spec keep(t(), account(), %{optional(address()) => edit()}) :: t()
  def keep(%__MODULE__{} = recovery, account, edits) do
    now = Map.new(edits)

    update_in(recovery.drafts[account].held, fn held ->
      Map.new(held, fn {address, held_now} ->
        edit = now[address]
        {address, if(edit, do: %{held_now | kept: %{edit: edit, copies: copies(held, address)}}, else: held_now)}
      end)
    end)
  end

  @doc """
  With nothing on its way any more: what is kept and stored needs no value now,
  which holds on to the block it was in.
  """
  @spec let_go(t()) :: t()
  def let_go(%__MODULE__{drafts: drafts} = recovery) do
    drafts =
      Map.new(drafts, fn {account, draft} ->
        {account, %{draft | held: Map.new(draft.held, fn {address, held} -> {address, without_value(held)} end)}}
      end)

    %{recovery | drafts: drafts}
  end

  defp without_value(%{operation: operation, written: operation, kept: %{} = kept} = held),
    do: %{held | kept: %{kept | edit: nil}}

  defp without_value(held), do: held

  # Stored, or on its way: what it holds has to be emptied when the edit goes
  defp written?(%{written: written}), do: written != nil

  @doc """
  What is to be written for `work`: a flush per draft with changes, for
  `Brando.Drafts.store/1`. `header` holds what the drafts of the session have
  in common, `payload` gives what an account's draft says beside its edits:
  under `"gone"`, which of its blocks somebody else has taken out.

  An edit whose value can't be made is left out, and the rest is written
  (`unread/1`). `saved?` tells whether an account's work at an address it has
  none at now was saved (`saved?/3`). The accounts in `later` get no flush now.
  """
  @spec plan(t(), work(), map(), payload(), (account(), address() -> boolean()), [account()]) :: {[map()], t()}
  def plan(
        %__MODULE__{} = recovery,
        work,
        header,
        payload \\ fn _account, _edits -> %{} end,
        saved? \\ fn _account, _address -> false end,
        later \\ []
      ) do
    recovery = number(recovery, work)

    recovery.drafts
    |> Map.drop(later)
    |> Enum.flat_map_reduce(recovery, fn {account, draft}, recovery ->
      now = Map.get(work, account, %{})
      {edits, draft} = edits(draft, now)
      moves = moves(draft, &saved?.(account, &1))
      payload = payload.(account, there(draft, now))
      recovery = put_in(recovery.drafts[account], draft)

      if edits != [] or moves != %{} or other_gone?(draft, payload),
        do: flush(recovery, account, header, {edits, moves, payload}),
        else: {[], recovery}
    end)
  end

  defp flush(recovery, account, header, {edits, moves, payload}) do
    draft = recovery.drafts[account]
    # A payload by itself is later than the one before it all the same
    recovery = if edits == [], do: %{recovery | next: recovery.next + 1}, else: recovery
    held = Enum.reduce(edits, draft.held, fn edit, held -> put_in(held[edit.address].written, edit.operation) end)
    flush = %{draft: header(header, recovery, account, draft, payload), edits: edits, moved: moves}
    flush = Map.merge(flush, %{account: account, continues: draft.continues, payload: payload})
    {[flush], put_in(recovery.drafts[account].held, held)}
  end

  # Where a draft has edits, those that are kept too
  defp there(draft, now) do
    for {address, held} <- draft.held, edit = now[address] || held.kept, into: %{} do
      {address, %{module: held.module, gone?: held.kept != nil or Map.get(edit, :gone?, false)}}
    end
  end

  # That a block was taken out is no edit of its author's, and is stored at once.
  # The rest of a payload goes with the next edit.
  defp other_gone?(draft, payload),
    do: payload["gone"] != draft.payload["gone"] and Enum.any?(draft.held, fn {_address, held} -> written?(held) end)

  defp header(header, recovery, {owner_id, form_name}, draft, payload) do
    changed? = payload != draft.payload

    struct!(
      RecoveryDraft,
      Map.merge(header, %{
        id: draft.id,
        owner_id: owner_id,
        form_name: form_name,
        writer: recovery.writer,
        payload: if(changed?, do: payload),
        payload_operation: if(changed?, do: recovery.next)
      })
    )
  end

  defp edits(draft, work) do
    Enum.flat_map_reduce(draft.held, draft, fn {address, held}, draft ->
      case read(address, held, work[address] || held.kept[:edit]) do
        {:unread, kind} -> {[], put_in(draft.held[address].unread, kind)}
        edits -> {edits, draft}
      end
    end)
  end

  defp read(address, held, work) do
    edit(address, held, work)
  rescue
    # Its message can quote the text
    error -> {:unread, error.__struct__}
  end

  @doc """
  The edits that have no value to store, or one the database can't hold
  (`:unstorable`), by account: why, by the kind of error. They are tried again
  when they change.
  """
  @spec unread(t()) :: %{optional(account()) => %{optional(address()) => module() | :unstorable}}
  def unread(%__MODULE__{drafts: drafts}) do
    for {account, %{held: held}} <- drafts,
        unread = for({address, %{unread: kind}} when kind != nil <- held, into: %{}, do: {address, kind}),
        unread != %{},
        into: %{},
        do: {account, unread}
  end

  defp edit(_address, %{refused?: true}, _work), do: []
  # Kept, and stored (`let_go/1`)
  defp edit(_address, %{kept: %{edit: nil}}, nil), do: []
  defp edit(address, %{operation: operation}, nil), do: [%RecoveryEdit{address: address, operation: operation}]
  defp edit(_address, %{unread: kind}, _work) when kind != nil, do: []
  defp edit(_address, %{operation: operation, written: operation}, _work), do: []

  defp edit(address, %{operation: operation}, %{read: read, streams: streams}) do
    {value, base, label} = read.()
    [%RecoveryEdit{address: address, operation: operation, value: value, base: base, label: label, streams: streams}]
  end

  # Of the drafts this one goes on from, only what the session holds, or knows
  # to be saved
  defp moves(draft, saved?) do
    for {source, addresses} <- draft.moves,
        done = Enum.filter(addresses, &done?(draft.held[moved_from(&1)], moved_from(&1), saved?)),
        done != [],
        into: %{},
        do: {source, done}
  end

  defp moved_from({address, _left}), do: address
  defp moved_from(address), do: address

  defp done?(nil, address, saved?), do: saved?.(address)
  defp done?(held, _address, _saved?), do: not held.refused? and held.unread == nil

  @doc """
  Whether the registers say that a save has what the account typed at `address`:
  in a text of several authors it can be saved while another's isn't.
  """
  @spec saved?(Text.t() | nil, account(), address()) :: boolean()
  def saved?(nil, _account, _address), do: false

  def saved?(%Text{fields: fields}, {author, _form}, address) do
    Enum.any?(fields, fn
      {{:entry, key}, %{settled: %{^author => _}}} -> address(key) == address
      _ -> false
    end)
  end

  @doc "Whether `account` was the last to change what is at `address`, to what it is saved as too."
  @spec changed_by?(Text.t() | nil, account(), address()) :: boolean()
  def changed_by?(nil, _account, _address), do: false

  def changed_by?(%Text{fields: fields}, {author, _form}, address) do
    Enum.any?(fields, fn
      {{:entry, key}, %{operation: %{author_id: ^author}}} -> address(key) == address
      _ -> false
    end)
  end

  @doc """
  How writing `flush` went. A draft the store closed is empty. One that
  somebody else closed or took takes nothing more. What was stored in it went
  with it, and what never was goes to another draft.

  Returns whether the account's work is stored, is to be written again, or can
  never be (`:refused`), when its entry, account or content is gone, or another
  session went on with it.
  """
  @spec done(t(), map(), {:ok, :open | :settled} | {:error, term()}) :: {:stored | :retry | :refused, t()}
  def done(%__MODULE__{} = recovery, %{account: account, draft: %{id: id}} = flush, result) do
    case {recovery.drafts[account], result} do
      {%{id: ^id} = draft, result} -> done(recovery, account, draft, flush, result)
      _ -> {:stored, recovery}
    end
  end

  defp done(recovery, account, draft, flush, {:ok, :settled}) do
    held = settled(draft, flush)
    # What was typed meanwhile is written to the next one
    held = Map.new(held, fn {address, held} -> {address, %{held | written: nil}} end)
    next = %{new_draft(id_of(flush)) | held: held, moves: moves_left(draft, flush), taken: draft.taken}
    {:stored, put_in(recovery.drafts[account], next)}
  end

  defp done(recovery, account, draft, flush, {:ok, :open}) do
    now = %{held: settled(draft, flush), continues: nil, payload: flush.payload, moves: moves_left(draft, flush)}
    {:stored, put_in(recovery.drafts[account], Map.merge(draft, now))}
  end

  # Another session has the draft those edits were restored from, or it is
  # closed: they are this session's all the same
  defp done(recovery, account, draft, flush, {:error, {:not_moved, source, _reason}}) do
    draft = %{not_written(draft, flush) | moves: Map.delete(draft.moves, source)}
    {:retry, put_in(recovery.drafts[account], draft)}
  end

  defp done(recovery, account, draft, flush, {:error, reason}) when reason in [:closed, :taken] do
    held = for {address, held} <- draft.held, not emptied?(flush, address, held), into: %{}, do: {address, held}
    held = Map.new(held, fn {address, held} -> {address, elsewhere(held, sent?(flush, address, held))} end)
    {:retry, put_in(recovery.drafts[account], %{new_draft(nil) | held: held, moves: draft.moves, taken: draft.taken})}
  end

  # The rest is written without the values the database can't hold
  defp done(recovery, account, draft, flush, {:error, {:unstorable, addresses}}) do
    draft = not_written(draft, flush)

    held =
      Map.new(draft.held, fn {address, held} ->
        unstorable? = address in addresses and sent?(flush, address, held)
        {address, if(unstorable?, do: %{held | unread: :unstorable}, else: held)}
      end)

    {:retry, put_in(recovery.drafts[account], %{draft | held: held})}
  end

  defp done(recovery, account, draft, flush, {:error, :failed}),
    do: {:retry, put_in(recovery.drafts[account], not_written(draft, flush))}

  defp done(recovery, account, draft, flush, {:error, _gone}),
    do: {:refused, put_in(recovery.drafts[account], %{new_draft(nil) | held: refused(draft, flush)})}

  defp moves_left(draft, flush) do
    for {source, addresses} <- draft.moves,
        left = addresses -- Map.get(flush.moved, source, []),
        left != [],
        into: %{},
        do: {source, left}
  end

  defp id_of(%{draft: %{id: id}}), do: id

  # An emptied address is let go, unless there is an edit of it again
  defp settled(draft, flush) do
    Enum.reduce(flush.edits, draft.held, fn %{address: address, operation: operation, value: value}, held ->
      case held do
        %{^address => %{operation: ^operation}} when is_nil(value) -> Map.delete(held, address)
        _ -> held
      end
    end)
  end

  defp refused(draft, flush) do
    for {address, held} <- draft.held, into: %{} do
      stored? = sent?(flush, address, held) or held.written == held.operation
      {address, %{held | written: nil, refused?: held.refused? or stored?}}
    end
  end

  # An edit that is as it was stored is as closed as the draft it is in
  defp elsewhere(held, sent?) do
    refused? = held.refused? or (held.written == held.operation and not sent?)
    %{held | written: nil, refused?: refused?, kept: if(refused?, do: nil, else: held.kept)}
  end

  defp sent?(flush, address, %{operation: operation}),
    do: Enum.any?(flush.edits, &(&1.address == address and &1.operation == operation))

  defp emptied?(flush, address, %{operation: operation}),
    do: Enum.any?(flush.edits, &(&1.address == address and &1.operation == operation and is_nil(&1.value)))

  # Written again, whether or not it arrived: the store keeps the latest
  # operation of an address, and no edit has number 0
  defp not_written(draft, flush),
    do: Enum.reduce(flush.edits, draft, fn %{address: address}, draft -> put_in(draft.held[address].written, 0) end)

  @doc """
  The operations a save collected, for `Brando.Drafts.collect/2`: the edits of
  `work` at the addresses `written?` names, stored or not. `account`, the one
  that saves, is named also when nothing of it was collected.
  """
  @spec collected(t(), work(), map(), account(), (address() -> boolean())) :: {[map()], t()}
  def collected(%__MODULE__{} = recovery, work, header, account, written?) do
    {_id, recovery} = recovery |> number(work) |> draft_id(account)

    flushes =
      for {owner, draft} <- recovery.drafts,
          edits = collected_edits(draft, Map.get(work, owner, %{}), written?),
          edits != [] or owner == account,
          do: %{draft: header(header, recovery, owner, draft, draft.payload), edits: edits}

    {flushes, recovery}
  end

  defp collected_edits(draft, work, written?) do
    for {address, %{operation: operation, refused?: false}} <- draft.held,
        %{} = edit <- [work[address]],
        not Map.get(edit, :gone?, false) and written?.(address),
        do: %RecoveryEdit{address: address, operation: operation}
  end

  @doc """
  The edits at `addresses` came from the draft `source`, which this session
  has taken (`Brando.Drafts.take/2`): the flush that stores them empties them
  there, or leaves what wasn't restored. A save has `taken` what they were by then (`taken?/3`). What came from
  the session's own draft is where it belongs.
  """
  @spec moved(t(), account(), Ecto.UUID.t(), [moved()], [address()]) :: t()
  def moved(%__MODULE__{} = recovery, account, source, addresses, taken \\ []) do
    draft = draft(recovery, account)

    if draft.id == source do
      recovery
    else
      moves = Map.update(draft.moves, source, addresses, &Enum.uniq(&1 ++ addresses))
      put_in(recovery.drafts[account], %{draft | moves: moves, taken: Enum.uniq(draft.taken ++ taken)})
    end
  end

  @doc """
  Whether an account's work goes to the draft `id` now. One with nothing in it but
  what is kept (`held?/2`) is for its author to look at.
  """
  @spec writes?(t(), Ecto.UUID.t()) :: boolean()
  def writes?(%__MODULE__{drafts: drafts} = recovery, id),
    do: Enum.any?(drafts, fn {account, draft} -> draft.id == id and (draft.held == %{} or held?(recovery, account)) end)

  @doc "The drafts `account` has edits from that aren't emptied there yet. `work` gives what the session has now."
  @spec moving(t(), account(), (-> work())) :: [Ecto.UUID.t()]
  def moving(%__MODULE__{drafts: drafts}, account, work) do
    case drafts do
      %{^account => %{moves: moves}} when moves != %{} ->
        now = work.()[account] || %{}
        for {source, addresses} <- moves, Enum.any?(addresses, &is_map_key(now, moved_from(&1))), do: source

      _ ->
        []
    end
  end

  @doc "Whether a save went through with all that `account` had at `address` before this session."
  @spec taken?(t(), account(), address()) :: boolean()
  def taken?(%__MODULE__{drafts: drafts}, account, address) do
    case drafts do
      %{^account => %{taken: taken}} -> address in taken
      _ -> false
    end
  end

  @doc "Whether `account` has unsaved work, stored or not, beside what is kept for it (`keep/3`, `left?`)."
  @spec held?(t(), account()) :: boolean()
  def held?(%__MODULE__{drafts: drafts}, account) do
    case drafts do
      %{^account => %{held: held}} -> Enum.any?(held, fn {_, held} -> held.kept == nil and not held.left? end)
      _ -> false
    end
  end

  @doc "Whether what is kept for `account` is all its draft has: it is on offer then (`writes?/2`)."
  @spec kept?(t(), account()) :: boolean()
  def kept?(%__MODULE__{drafts: drafts} = recovery, account),
    do: match?(%{^account => %{held: held}} when held != %{}, drafts) and not held?(recovery, account)

  @doc "Whether something of `account` is still to be written."
  @spec unwritten?(t(), account()) :: boolean()
  def unwritten?(%__MODULE__{drafts: drafts}, account) do
    case drafts do
      %{^account => %{held: held}} ->
        Enum.any?(held, fn {_, held} -> not held.refused? and held.unread == nil and held.written != held.operation end)

      _ ->
        false
    end
  end

  ## The entry's fields and rows

  @doc """
  The unsaved work in the entry's registers. `forms` says which named form an
  account last edited in, for a contributor to text another account typed in
  last.
  """
  @spec entry_work(Text.t() | nil, map()) :: work()
  def entry_work(text, forms \\ %{})
  def entry_work(nil, _forms), do: %{}

  def entry_work(%Text{fields: fields}, forms) do
    rows = Rows.registers(fields)

    for {{:entry, key}, %{operation: operation} = field} <- fields,
        Text.pending?(field) and changed?(field),
        author <- authors(rows, key, field, operation),
        not went_along?(rows, key, author),
        reduce: %{} do
      work ->
        account = {author, form_name(author, operation, forms)}
        edit = edit(rows, key, field, author)
        Map.update(work, account, %{address(key) => edit}, &Map.put(&1, address(key), edit))
    end
  end

  # An input that is still empty says so with an empty text
  defp changed?(%{value: value, initial: initial}), do: value != initial and {value, initial} != {"", nil}

  # An order is stored by who moved which row
  defp authors(rows, {:order, list, _, _}, field, _operation),
    do: rows |> moved(list, field) |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> known()

  defp authors(_rows, _key, field, operation),
    do: known([operation.author_id | Map.keys(field[:contributors] || %{})])

  # Where a row goes that its author has added is said by the row
  defp moved(rows, list, field) do
    for {row, author} <- field[:moved] || %{}, not added_by?(rows[Rows.member(list, row)], author), do: {row, author}
  end

  defp added_by?(%{operation: %{author_id: author}} = row, author), do: Text.pending?(row)
  defp added_by?(_row, _author), do: false

  defp known(authors), do: Enum.reject(authors, &is_nil/1)

  @doc "Where a working copy's draft says which fields are as its revision has them. They come back with the revision."
  def revised_address, do: ["working_copy", "revision", "fields"]

  @doc "The name a draft has for the form `author` made `operation` in."
  def form_name(author, operation, forms) do
    form = if operation[:author_id] == author, do: operation[:form]
    to_string(form || forms[author] || operation[:form] || :default)
  end

  # Text in a row its author has removed went with it
  defp went_along?(rows, {:leaf, list, row, _}, author), do: removed_by?(rows, list, row, author)
  defp went_along?(_rows, _key, _author), do: false

  defp removed_by?(rows, list, row, author) do
    case {rows[Rows.member(list, row)], Enum.split(list, -2)} do
      {%{value: :absent, operation: %{author_id: ^author}}, _} -> true
      {_, {[], _}} -> false
      {_, {outer, [owner, _]}} -> removed_by?(rows, outer, owner, author)
    end
  end

  defp edit(rows, key, field, author) do
    streams = for {{^author, stream}, sequence} <- field[:sequences] || %{}, into: %{}, do: {stream, sequence}

    %{
      mark: {field.order, field[:observed], field[:moved], field[:row_id], place(rows, key, author)},
      streams: streams,
      read: fn -> {value(rows, key, field, author), base(key, field), field[:where][:label]} end
    }
  end

  # Which rows there are, and where, is told by the rows
  defp base({kind, _, _, _}, _field) when kind in [:member, :order], do: nil
  defp base(_key, field), do: checksum(field.initial)

  @doc "The address of a register."
  @spec address(atom() | tuple()) :: address()
  def address({kind, list, row, name}) when kind in [:member, :order, :leaf],
    do: ["rows", to_string(kind)] ++ plain(list) ++ List.wrap(row) ++ leaf(name)

  def address({field, language}), do: [to_string(field), language]
  def address(field), do: [to_string(field)]

  defp plain(list), do: Enum.map(list, &to_string/1)
  defp leaf(nil), do: []
  defp leaf({column, language}), do: [to_string(column), language]
  defp leaf(column), do: [to_string(column)]

  defp value(rows, {:member, _, _, _} = key, field, author) do
    case field.value do
      :absent ->
        %{"op" => "remove"}

      _ ->
        {anchor, at} = place(rows, key, author)
        added = %{"op" => "add", "after" => anchor, "at" => at}
        if field[:row_id], do: Map.put(added, "id", field.row_id), else: added
    end
  end

  defp value(rows, {:order, list, _, _}, field, author) do
    moves = for {row, ^author} <- moved(rows, list, field), do: row

    placed =
      for row <- List.wrap(field.value), row in moves do
        {anchor, _at} = place(rows, Rows.member(list, row), author)
        [row, anchor]
      end

    %{"moves" => placed}
  end

  defp value(_rows, {:leaf, _, _, name}, field, _author), do: named(name, field.value)
  defp value(_rows, key, field, _author), do: named(key, field.value)

  # Under the column's name, where a search for the media in use finds it
  defp named({column, language}, value), do: %{to_string(column) => %{language => Params.snapshot(value)}}
  defp named(column, value), do: %{to_string(column) => Params.snapshot(value)}

  # The nearest row before it that will be there: one that is stored, or the
  # author's own
  defp place(rows, {:member, list, row, _}, author) do
    order = List.wrap(rows[Rows.order(list)][:value])
    before = Enum.take_while(order, &(&1 != row))
    anchor = before |> Enum.reverse() |> Enum.find(&lasting?(rows[Rows.member(list, &1)], author))
    {anchor, length(before)}
  end

  defp place(_rows, _key, _author), do: nil

  defp lasting?(nil, _author), do: true
  defp lasting?(%{value: :absent}, _author), do: false
  defp lasting?(%{operation: %{author_id: author}}, author), do: true
  defp lasting?(field, _author), do: not Text.pending?(field)

  @doc "What tells one stored value from another, however it was typed or loaded."
  @spec checksum(term()) :: String.t()
  def checksum(value) do
    case Params.snapshot(value) do
      nil -> Drafts.checksum("")
      value -> Drafts.checksum(value)
    end
  end

  @doc """
  The other names the rows of `text` can have by the time a draft is applied:
  an added row has the id reserved for it once it is saved, and rows without
  ids are named by what is stored.
  """
  @spec names(Text.t() | nil) :: [[term()]]
  def names(nil), do: []

  def names(%Text{fields: fields}) do
    names = fields |> Rows.registers() |> Rows.names()
    aliases = for {{list, name}, row} <- names.aliases, do: [plain(list), row, name]
    only = for {list, row} <- names.only, do: [plain(list), row, Rows.only_key()]
    Enum.sort(aliases ++ only)
  end

  @doc "The fields each account set through a control beside them, whether or not their form has an input for them."
  @spec actions(Text.t() | nil) :: %{optional(account()) => [String.t()]}
  def actions(nil), do: %{}

  def actions(%Text{fields: fields}) do
    for {{:entry, key}, %{operation: %{source: :action} = operation} = field} when is_atom(key) <- fields,
        Text.pending?(field) and changed?(field),
        reduce: %{} do
      actions ->
        account = {operation.author_id, form_name(operation.author_id, operation, %{})}
        Map.update(actions, account, [to_string(key)], &Enum.sort([to_string(key) | &1]))
    end
  end

  ## What a draft gives back

  @doc """
  The edits of a draft as they are applied again:

    * `:fields` — `{address, field, language, value}`;
    * `:rows` — the work `BrandoAdmin.Components.Form.Rows.Recovery` applies,
      each operation with the `"address"` it came from, the rows outside in and
      in the order they had;
    * `:blocks` — by block field, the edit of each block by its uid.
  """
  @spec given([RecoveryEdit.t()], map() | nil) :: %{fields: [tuple()], rows: map(), blocks: map()}
  def given(edits, payload) do
    groups = Enum.group_by(edits, &kind(&1.address))

    %{
      fields: Enum.map(groups[:field] || [], &field/1),
      rows: %{"own" => rows(groups[:rows] || []), "names" => List.wrap((payload || %{})["names"])},
      blocks:
        for %{address: ["blocks", field, uid]} = edit <- groups[:block] || [], reduce: %{} do
          blocks -> Map.update(blocks, field, %{uid => edit}, &Map.put(&1, uid, edit))
        end
    }
  end

  defp kind(["rows", _, _ | _]), do: :rows
  defp kind(["blocks", _, _]), do: :block
  defp kind([_]), do: :field
  defp kind([_, _]), do: :field
  defp kind(_address), do: :unknown

  defp field(%{address: [field], value: value} = edit), do: {edit.address, field, nil, value[field]}

  defp field(%{address: [field, language], value: value} = edit),
    do: {edit.address, field, language, (value[field] || %{})[language]}

  defp rows(edits) do
    edits
    |> Enum.flat_map(&operations/1)
    |> Enum.sort_by(fn operation -> {length(operation["list"]), operation["list"], rank(operation), operation["at"]} end)
  end

  defp rank(%{"op" => "add"}), do: 0
  defp rank(%{"op" => "move"}), do: 1
  defp rank(%{"op" => "type"}), do: 2
  defp rank(%{"op" => "remove"}), do: 3

  defp operations(%{address: ["rows", "member" | path], value: value} = edit) do
    {list, [row]} = Enum.split(path, -1)
    [value |> Map.take(["op", "after", "at"]) |> Map.merge(%{"list" => list, "row" => row, "address" => edit.address})]
  end

  defp operations(%{address: ["rows", "order" | list], value: %{"moves" => moves}} = edit) do
    for {[row, anchor], at} <- Enum.with_index(moves),
        do: %{"op" => "move", "list" => list, "row" => row, "after" => anchor, "at" => at, "address" => edit.address}
  end

  # A list's address has an odd number of steps
  defp operations(%{address: ["rows", "leaf" | path], value: value} = edit) do
    {list, [row, column | language]} = Enum.split(path, if(rem(length(path), 2) == 1, do: -2, else: -3))

    {name, value} =
      case language do
        [] -> {column, value[column]}
        [language] -> {[column, language], (value[column] || %{})[language]}
      end

    operation = %{
      "op" => "type",
      "list" => list,
      "row" => row,
      "name" => name,
      "value" => value,
      "address" => edit.address
    }

    [if(edit.label, do: Map.put(operation, "label", edit.label), else: operation)]
  end

  defp operations(_edit), do: []
end

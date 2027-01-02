defmodule BrandoAdmin.Components.Form.SharedText do
  @moduledoc """
  The LiveView end of an edit session's field bindings. A form and its block
  components share a process. Keep the membership there, scoped by form id,
  so nested blocks need no new assigns or tracked render dependencies.
  """

  use Gettext, backend: Brando.Gettext
  import Brando.EditSession.RowKey
  import Phoenix.Component, only: [assign: 2, assign: 3, update: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_event: 3]

  alias Brando.Authorization.Boundary
  alias Brando.Blueprint.Forms.Input
  alias Brando.Blueprint.Sensitive
  alias Brando.Drafts.RecoveryDraft
  alias Brando.EditSession
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Recovery
  alias Brando.EditSession.Replaced
  alias Brando.EditSession.Rows, as: Registers
  alias Brando.EditSession.Text
  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.SharedText.Inputs
  alias BrandoAdmin.Components.Form.TypedInput
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Ecto.Changeset

  @seeding {__MODULE__, :seeding}

  @doc """
  The edit session of what the form shows. The entry's, unless the form has one
  for itself (`:private_session`): a new entry has no primary key yet, and a
  revision's working copy is not what the others edit.
  """
  def session_ref(%{entry: %schema{}, private_session: id}) when is_binary(id), do: EditSession.ref(schema, id)
  def session_ref(%{entry: entry}), do: EditSession.ref_for(entry)

  # Only this editor of the same form in the same site can reconnect to a
  # creation's private session.
  def new_creation(socket) do
    id = Ecto.UUID.generate()
    token = Phoenix.Token.sign(Brando.endpoint(), "entry creation", {creation_scope(socket), id})
    put_creation(socket, id, token)
  end

  defp put_creation(socket, id, token) do
    socket
    |> assign(:creation_id, id)
    |> assign(:creation_token, token)
    |> assign(:private_session, "new-" <> id)
  end

  def recover_creation(%{assigns: %{entry: %{id: nil}}} = socket, %{"__entry_creation" => token}) when is_binary(token) do
    scope = creation_scope(socket)

    case Phoenix.Token.verify(Brando.endpoint(), "entry creation", token, max_age: :infinity) do
      {:ok, {^scope, id}} when id != socket.assigns.creation_id -> {:ok, put_creation(socket, id, token)}
      _ -> :unchanged
    end
  end

  def recover_creation(_, _), do: :unchanged

  @doc """
  The entry's session notes what the working copy `id` of the `revision` that `params`
  restore replaces there (`Brando.EditSession.Replaced`): the operations this editor
  had seen in the entry's fields, and those the blocks held. A copy opened from another
  one replaces what there was when that was opened.
  """
  def note_copy(form_id, id, revision, params) do
    with %{entry: %_{} = entry, user: user} = member <- Process.get({__MODULE__, form_id}) do
      session = EditSession.whereis(EditSession.ref_for(entry))
      copy = &EditSession.copy_ref(entry, user.id, &1)
      seen = if member.copy, do: EditSession.replaces(session, copy.(member.copy.id)).seen, else: seen(member)
      EditSession.note_copy(session, copy.(id), Replaced.by(seen, revision, params, user))
    end

    :ok
  end

  defp seen(%{pid: session, form: form, operations: operations}) do
    blocks =
      for %{name: field} <- form.blocks, {:ok, %{state: state}} <- [EditSession.fetch(session, field)], do: {field, state}

    Replaced.seen(operations, Map.new(blocks))
  end

  @doc """
  The working copy a form shows, or the drawer of it (`:copy`), as a draft of its
  editor's says it: for the write that ends it (`Brando.Drafts.Store.end_copy/2`). It is told
  from what the form knows, never from an answer of the copy's session, which can be
  gone or too busy to give one. Nil when the form shows none.
  """
  def shown_copy(%{assigns: %{copy: nil}}), do: nil

  def shown_copy(%{assigns: %{copy: %{id: id}, form: %{source: %{data: %schema{} = entry}}} = assigns}) do
    identity = Brando.Drafts.identity(schema, entry.id, assigns.current_user.id, assigns.form_blueprint.name)
    names = %{id: Ecto.UUID.generate(), writer: Ecto.UUID.generate(), copy_id: id}

    # In a schema that no environment has the content is without a name
    content =
      case content() do
        {:ok, content_id} -> %{content_id: content_id}
        :error -> %{}
      end

    struct!(RecoveryDraft, identity |> Map.merge(names) |> Map.merge(content))
  end

  @doc "What the form shows is the entry's from here on: a new entry or a working copy is saved."
  def show_entry(socket) do
    put_block_seeds(socket.assigns.id, %{})
    assign(socket, private_session: nil, copy: nil, copy_notice: nil, copy_changed?: false)
  end

  defp creation_scope(%{assigns: assigns}),
    do: {Brando.Tenant.current_prefix(), assigns.schema, assigns.form_blueprint.name, assigns.current_user.id}

  # An event made here can say what it was compared with (`compared/3`)
  def identity(%{compared: compared} = params),
    do: Map.merge(params |> Map.delete(:compared) |> identity() || %{}, compared)

  def identity(%{"__entry_operation" => <<stream::binary-size(36), ":", digits::binary>>}) when byte_size(digits) <= 16 do
    with {:ok, id} <- Ecto.UUID.cast(stream), {n, ""} when n > 0 <- Integer.parse(digits) do
      %{stream: id, sequence: n}
    else
      _ -> nil
    end
  end

  def identity(_), do: nil

  def join(%{assigns: %{entry: %{id: id} = entry}} = socket) do
    creation = socket.assigns[:creation_id]
    old = membership(socket)

    with true <- connected?(socket) and (not is_nil(id) or not is_nil(socket.assigns[:private_session])),
         {:ok, member} <- authorized(socket, new_member(socket, entry)),
         writable = can_edit?(member),
         opts = join_options(member, creation, writable, held(member, old)),
         opts = opts ++ recovery(socket, member, old),
         {:ok, pid, epoch, projection} <- EditSession.join_text(member.ref, opts) do
      if old && old.pid != pid, do: detach(socket)
      came_along(member, old, pid)
      member = member |> after_member(old, socket) |> Map.put(:draft, if(opts[:recovery], do: EditSession.draft(pid)))
      socket = follow_copy(socket, member, old, pid)
      joined(socket, member, pid, if(writable, do: epoch, else: false), projection)
    else
      _ -> if old, do: {detach(socket), []}, else: {socket, []}
    end
  end

  def join(socket), do: {socket, []}

  # Every form of a copy hears that it is over, with block fields or without. It can have
  # been so by now: the address was read before.
  defp follow_copy(socket, %{ref: ref, entry: %schema{id: id}, user: user, copy: %{} = copy}, old, pid) do
    if is_nil(old) do
      EditSession.subscribe(ref)
      identity = Brando.Drafts.identity(schema, id, user.id)
      if Brando.Drafts.copy_ended?(identity, copy.id), do: send(self(), :edit_session_copy_over)
    end

    update(socket, :copy_changed?, &(&1 or EditSession.worked_on?(pid)))
  end

  defp follow_copy(socket, _member, _old, _pid), do: socket

  # What there was of a working copy when its session died
  defp came_along(%{copy: %{}, ref: ref}, %{ref: ref}, pid), do: EditSession.seeded(pid, :form)
  defp came_along(_member, _old, _pid), do: :ok

  defp after_member(member, old, socket) do
    sequences = if old && old.ref == member.ref, do: old.local_sequences, else: %{}
    Map.merge(member, %{superseded: superseded(member, old, socket.assigns.form.source), local_sequences: sequences})
  end

  # Where the session stores its editors' unsaved work. An entry whose key
  # isn't a number, or a site without an environment, has nowhere.
  defp recovery(socket, member, old) do
    case header(socket) do
      nil ->
        []

      header ->
        # The one after a session that died, or after the new entry's own, goes
        # on from its drafts
        same? = old && (old.ref == member.ref or (is_nil(old.entry.id) and old[:saved_ref] == member.ref))
        before = if same?, do: old[:draft][:writer]

        [
          recovery: %{
            header: header,
            copy: socket.assigns[:copy],
            before: before,
            worked_on?: socket.assigns[:copy_changed?]
          }
        ]
    end
  end

  @doc "What this form's drafts have in common with the others' (`Brando.Drafts.RecoveryDraft`), nil when nothing can be stored."
  def header(%{assigns: %{entry: %schema{id: id}} = assigns}) when is_nil(id) or is_integer(id) do
    case content() do
      {:ok, content_id} ->
        %{
          scope: Brando.Drafts.scope(),
          entry_type: to_string(schema),
          entry_id: id,
          creation_id: if(is_nil(id), do: assigns[:creation_id]),
          copy_id: assigns[:copy][:id],
          content_id: content_id
        }

      _ ->
        nil
    end
  end

  def header(_socket), do: nil

  @doc """
  The content this page was opened on, as `Brando.Tenant.Registry.content_id/1` gave it
  then: an environment copy can put another in its place under the same names.
  """
  def content do
    scope = Brando.Drafts.scope()

    with nil <- Process.get({__MODULE__, :content, scope}) do
      content = Brando.Tenant.Registry.content_id(scope)
      EditSession.put_content(content)
      Process.put({__MODULE__, :content, scope}, content)
      content
    end
  end

  @doc """
  This editor's draft in the form's session: `%{id: _, writer: _}`, nil when the session
  stores nothing. `:unsaved?` is of when the form joined (`Brando.EditSession.draft/1`).
  """
  def draft(socket) do
    case membership(socket) do
      %{draft: draft} -> draft
      _ -> nil
    end
  end

  @doc "This editor's work goes to the draft `id` from here on."
  def goes_to(socket, id) do
    with %{draft: %{} = draft} = member <- membership(socket), do: remember(%{member | draft: %{draft | id: id}})
    :ok
  end

  @doc "Whether a session is working on `draft` (`Brando.EditSession.writes?/2`)."
  def writes?(socket, draft), do: EditSession.writes?(membership(socket)[:pid], draft)

  @doc "Whether the form's session stores its editors' work."
  def stores?(socket), do: draft(socket) != nil

  @doc """
  The form has taken push `number` of its page, and the session what it changed.
  Without a number, for a change that didn't come from the page.
  """
  def received(socket, number) do
    if member = membership(socket), do: EditSession.received(member.pid, number)
    :ok
  end

  @doc "What this form's save has collected: the entry's `keys`, and the blocks (`Brando.EditSession.collected/3`)."
  def collected(socket, keys) do
    case membership(socket) do
      %{draft: %{}} = member -> EditSession.collected(member.pid, keys, Enum.map(member.form.blocks, & &1.name))
      _ -> []
    end
  end

  @doc "The edits at `addresses` were made again from the draft `source`."
  def restored(socket, source, addresses) do
    if member = membership(socket), do: EditSession.restored(member.pid, source, addresses)
    :ok
  end

  @doc """
  What `user`'s working copy `id` replaced goes from the entry's session, when the copy is
  written over the entry, and the session moves onto the rows there are. By operation, so
  more than once does no harm: nothing goes then, and what others have done since stays.
  """
  def settle_copy(entry, user, id),
    do: EditSession.sync_saved(entry, {EditSession.copy_ref(entry, user.id, id), &Function.identity/1})

  @doc """
  The working copy the form `form_id` shows is over: it is saved, or a revision was
  activated from it. The other forms that show it hear so.
  """
  def copy_over(form_id) do
    with %{copy: %{}, ref: ref} <- Process.get({__MODULE__, form_id}), do: EditSession.copy_over(ref)
    :ok
  end

  @doc "Stores what the form's session has now (`Brando.EditSession.flush/2`)."
  def flush(socket) do
    case membership(socket) do
      %{pid: session} -> EditSession.flush(session)
      _ -> :error
    end
  end

  @doc "The number of the push `params` came in."
  def push_number(%{"__entry_push" => number}) when is_binary(number) do
    case Integer.parse(number) do
      {number, ""} when number > 0 -> number
      _ -> nil
    end
  end

  def push_number(%{"push" => number}) when is_integer(number) and number > 0, do: number
  def push_number(_params), do: nil

  # Both a permission refresh and a restart rejoin with the local edit.
  # A save or reset rejoins with a fresh changeset.
  defp superseded(%{ref: ref} = member, %{ref: ref, superseded: held}, source),
    do: Map.filter(held, fn {key, _} -> local_literal?(member, source, key) end)

  defp superseded(_, _, _), do: %{}

  defp held(%{ref: ref} = member, %{ref: ref} = old), do: visible(member, old.operations)

  # The first save of a new entry or a working copy changes the session key.
  # What the form has open goes by the names of its rows, so which stored row
  # each added one is goes along. So do a creation's outstanding edits, with
  # their original identities. What a copy's save left is in its draft, a row it
  # didn't store too, and what it did store is no copy's work any more
  # (`EditSession.Text.chosen?/1`).
  defp held(%{ref: ref} = member, %{saved_ref: ref} = old) do
    added = Map.filter(old.operations, fn {_, held} -> held[:row_id] != nil end)

    if old.copy,
      do: visible(member, for({key, held} <- added, not held.pending?, into: %{}, do: {key, of_entry(held)})),
      else: visible(member, Map.merge(added, private_edits(old)))
  end

  defp held(_, _), do: %{}

  defp of_entry(%{operation: %{} = operation} = held), do: %{held | operation: Map.delete(operation, :copy?)}
  defp of_entry(held), do: held

  defp new_member(socket, entry) do
    bound? = is_nil(socket.assigns[:private_session]) and Brando.config(:collaborative_text) == true

    %{
      id: socket.assigns.id,
      user: socket.assigns.current_user,
      entry: entry,
      ref: session_ref(%{entry: entry, private_session: socket.assigns[:private_session]}),
      form: socket.assigns.form_blueprint,
      frontend: socket.assigns[:frontend_edit],
      fields: Inputs.describe(socket),
      copy: socket.assigns[:copy],
      bound?: bound?,
      operations: %{}
    }
  end

  defp joined(socket, member, pid, epoch, {values, operations}) do
    monitor = monitor(member.id, pid)
    member = Map.merge(member, %{pid: pid, monitor: monitor, operations: visible(member, operations)})
    remember(member)
    values = Map.merge(values, replica_values(member, member.operations))
    socket = socket |> assign(:text_session, if(member.bound?, do: epoch)) |> EntryRows.joined()
    socket = if member.bound?, do: read_only_inputs(socket, member), else: socket
    {socket, Enum.reject(changes(socket, member, values), &unchanged?(socket.assigns.form.source, &1))}
  end

  defp join_options(member, creation, writable, held) do
    [
      user_id: member.user.id,
      read_only: not writable,
      form: member.form.name,
      creation_id: creation,
      language: Map.get(member.entry, :language),
      rich: member.fields.rich ++ member.fields.rich_rows,
      projection: true,
      held: sendable(held)
    ]
  end

  defp remember(member) do
    Process.put({__MODULE__, member.id}, member)
    member
  end

  # A row's input this editor may not have is kept without its value: a save
  # has to know that the row holds more than it can write.
  defp visible(member, operations) do
    for {key, held} <- operations, field = visible_field(member, key, held), into: %{}, do: {key, field}
  end

  defp visible_field(_, _, %{withheld?: true} = held), do: held

  defp visible_field(member, key, held) do
    cond do
      Inputs.allowed?(member, key, held) -> held
      match?({:leaf, _, _, _}, key) -> held |> Map.drop([:value, :initial, :displaced]) |> Map.put(:withheld?, true)
      true -> nil
    end
  end

  defp replica_values(member, operations) do
    for {key, held} <- operations, not is_row_key(key), into: %{} do
      if held[:retired?], do: {key, Text.stored(member.entry, key)}, else: {key, held.value}
    end
  end

  defp monitor(id, pid) do
    case Process.get({__MODULE__, id}) do
      %{pid: ^pid, monitor: ref} ->
        ref

      _ ->
        ref = Process.monitor(pid)
        Process.put({__MODULE__, :monitor, ref}, id)
        ref
    end
  end

  defp detach(socket) do
    if member = Process.delete({__MODULE__, socket.assigns.id}) do
      Process.demonitor(member.monitor, [:flush])
      Process.delete({__MODULE__, :monitor, member.monitor})
      # What a save left of a working copy is on offer once its session is done
      if member.copy, do: Process.put({__MODULE__, :copy_left, Process.monitor(member.pid)}, member.id)
      EditSession.leave(member.pid, :shared_text)
    end

    socket |> assign(:text_session, nil) |> assign(:read_only_text, %{})
  end

  def joined?(socket, pid), do: match?(%{pid: ^pid}, membership(socket))

  # The form's place in the session, for its rows (`EntryRows`).
  def member(socket), do: membership(socket)
  def may_edit?(member), do: can_edit?(member)

  # The same with the account's rights as they are now, over the inputs `form`
  # shows. :forbidden when it may not open the entry any more.
  def current_member(socket, form \\ nil) do
    with %{} = member <- membership(socket) do
      socket = if form, do: assign(socket, :form, form), else: socket

      case authorized(socket, member) do
        {:ok, member} -> member
        _ -> :forbidden
      end
    end
  end

  @doc "`current_member/2`, also for a form whose session is gone and can't be joined again."
  def rights(socket, form) do
    with nil <- current_member(socket, form) do
      socket = assign(socket, :form, form)

      case authorized(socket, new_member(socket, socket.assigns.entry)) do
        {:ok, member} -> member
        _ -> :forbidden
      end
    end
  end

  defp membership(%{assigns: %{block_field: _, form_id: id}}), do: Process.get({__MODULE__, id})
  defp membership(%{assigns: %{id: id}}), do: Process.get({__MODULE__, id})
  defp membership(_socket), do: nil

  defp operations(socket) do
    case membership(socket) do
      nil -> %{}
      member -> member.operations
    end
  end

  # A private change is never collected. Include only the identity of the
  # public edit it displaced, even if a later edit has since arrived.
  def displaced(socket) do
    for {key, %{version: _} = field} <- membership(socket)[:superseded] || %{},
        into: %{},
        do: {key, Entry.identity(field)}
  end

  # The session died after collection. Verify the same observations and
  # tell the replacement, even if the writer is about to leave.
  def interrupted(socket, %{pid: _} = snapshot, {:save, versions, _} = mode, entry, stored) when not is_nil(stored) do
    member = membership(socket)
    entry = EntryRows.read(socket, entry)
    stored = EntryRows.read(socket, stored)
    written = Text.written(entry, versions)
    confirmed = Text.confirmed({:verified, %{written: written}}, stored, mode, [])
    observed = Map.merge(displaced(socket), snapshot[:operations] || %{})
    notice = Entry.confirmation(observed, confirmed, stored, snapshot[:written_at])
    notice = Entry.name_notice(notice, member.operations)
    fields = Entry.confirmed_fields(notice, stored, rich(member))
    pid = EditSession.whereis(member.ref)
    if pid && fields != %{}, do: EditSession.text(pid, {:confirmed, fields})
    held = merge_operations(member.operations, snapshot[:operations] || %{})
    {merge_operations(held, fields), notice}
  end

  def interrupted(_, _, _, _, _), do: {nil, %{}}

  # Re-read values in the recipient's scope. A later private baseline
  # retires the confirmed input without retaining its replacement. What was saved in the
  # entry is nothing of a working copy's session.
  def confirmed(%{assigns: %{copy: %{}}}, _entry, _notice), do: :ok

  def confirmed(socket, entry, notice) when map_size(notice) > 0 do
    with %{} = member <- membership(socket),
         {:ok, current} <- authorized(socket, member, entry) do
      fields = Entry.confirmed_fields(notice, EntryRows.read(socket, entry, notice), rich(current))

      # A control can have a pending action on a hidden sibling. Resolve
      # it before filtering, since only pending actions are visible.
      receive_operations(current, fields)

      granted =
        Map.filter(fields, fn {key, field} ->
          Inputs.allowed?(current, key, field) or
            (not is_row_key(key) and field.operation == current.operations[key][:operation] and
               Inputs.permitted?(current, key, field[:value], nil))
        end)

      EditSession.text(current.pid, {:confirmed, granted})
    end
  end

  def confirmed(_, _, _), do: :ok

  defp rich(member), do: member.fields.rich ++ member.fields.rich_rows

  # Refresh the replica before the draft is settled. The write can
  # have dropped a field or a later edit can already have replaced it.
  def committed(socket, entry, operations) do
    if member = membership(socket) do
      current = %{member | operations: visible(member, operations || member.operations)}
      remember(Map.put(current, :saved_ref, EditSession.ref_for(entry)))
    end

    :ok
  end

  defp private_edits(member) do
    Map.filter(member.operations, fn {_, held} -> Entry.authored?(held, member.user.id) end)
  end

  # A plain form can edit literal text an alternate rich form refuses.
  # Like a redacted field it belongs only to this changeset until saved.
  def private_input?(socket, changeset, key) do
    Sensitive.field?(changeset.data.__struct__, key) or local_literal?(membership(socket), changeset, key)
  end

  defp local_literal?(nil, _, _), do: false

  defp local_literal?(member, source, key) do
    key in member.fields.rich and Map.has_key?(source.changes, key) and not Brando.RichText.refused?(source, key) and
      not Text.safe?(key, Changeset.get_field(source, key), member.fields.rich)
  end

  @doc """
  The inputs whose value no draft gets: secrets, and markup a rich text
  refuses. The page holds them until they are saved or corrected, and gives
  them back after a lost connection. As it names them: the name without the
  indexes, and the keys of the rows.
  """
  def kept_inputs(%{assigns: %{singular: singular, form: %{source: source}}} = socket) do
    rich = with(%{fields: %{rich: rich}} <- membership(socket), do: rich) || []

    fields =
      for {key, value} <- source.changes,
          Sensitive.field?(source.data.__struct__, key) or (key in rich and not Text.safe?(key, value, rich)),
          do: %{name: "#{singular}[#{key}]", rows: []}

    fields ++ EntryRows.kept_inputs(socket, singular)
  end

  # Record what this input displaced when it first went private. Later
  # operations can reach this replica while the literal is still on screen.
  defp track_literals(member, changeset, fields, identity \\ nil) do
    superseded =
      for key <- member.fields.rich, key in fields, reduce: member.superseded do
        acc ->
          if local_literal?(member, changeset, key),
            do: Map.put_new(acc, key, member.operations[key]),
            else: Map.delete(acc, key)
      end

    # A private input has no public operation to advance its stream.
    # Retain the counter across saves and rejoins on this form alone.
    sequences =
      for key <- Map.keys(superseded), key in fields, identity, reduce: member.local_sequences do
        acc -> Map.update(acc, {key, identity.stream}, identity.sequence, &max(&1, identity.sequence))
      end

    if superseded == member.superseded and sequences == member.local_sequences,
      do: member,
      else: remember(%{member | superseded: superseded, local_sequences: sequences})
  end

  # A private write is never collected or receipted as a public edit.
  # Verify the returned literal against storage before retiring its predecessor.
  def written_versions(socket, save, entry) do
    member = membership(socket)

    for {key, %{operation: op}} <- member[:superseded] || %{},
        Map.has_key?(member.visible, key),
        local_literal?(member, save.changeset, key),
        Map.fetch!(entry, key) == Changeset.get_change(save.changeset, key),
        into: save.text_snapshot[:versions] || %{},
        do: {key, {:private, op}}
  end

  def authored(socket) do
    for {key, held} <- operations(socket),
        Entry.authored?(held, socket.assigns.current_user.id),
        uniq: true,
        do: Entry.parent(key)
  end

  # Loading a partial copy or translation leaves an omitted input alone.
  # This includes a second language of the same localized input.
  defp missing(member, changeset, source) do
    for {key, %{pending?: true} = held} <- visible(member, member.operations),
        not is_row_key(key),
        {:ok, value} <- [kept_value(source, changeset, key, held.value)],
        into: %{},
        do: {key, value}
  end

  defp kept_value(:action, changeset, key, value), do: Inputs.picker_value(changeset, key, value)
  defp kept_value(:translation, _, _, value), do: {:ok, value}
  defp kept_value(_, changeset, key, value), do: if(omitted?(changeset.params || %{}, key), do: {:ok, value})

  defp omitted?(params, {field, locale}), do: not Map.has_key?(params[to_string(field)] || %{}, locale)
  defp omitted?(params, key), do: not Map.has_key?(params, to_string(key))

  def keep_missing(socket, changeset, source) do
    case membership(socket) do
      nil -> []
      member -> scalar_changes(changeset, missing(member, changeset, source))
    end
  end

  def discard(socket, entry) do
    with %{} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member),
         true <- can_edit?(member) do
      read = EntryRows.read(socket, entry)

      edits =
        for {key, %{pending?: true, order: order} = held} <- visible(member, member.operations),
            Entry.takes_back?(held, member.user.id),
            value <- [discarded(Text.stored(read, key), key, held)],
            value != :unloaded,
            is_row_key(key) or Inputs.shareable?(member, key, value),
            do: %{key: key, value: value, initial: value, source: :discard, identity: nil, order: order}

      submit(member, edits)
    end

    socket
  end

  # Nothing is stored of an input in a row that isn't
  defp discarded(:unloaded, key, held) when is_row_key(key), do: held.initial
  defp discarded(stored, _, _), do: stored

  defp authorized(socket, member), do: authorized(socket, member, socket.assigns[:entry] || member.entry)

  defp authorized(socket, member, entry) do
    {prefix, schema, _, _} = member.ref.key

    with true <- prefix == Brando.Tenant.current_prefix(),
         true <- entry.__struct__ == schema and entry.id == member.entry.id,
         {:ok, access} <- Boundary.editor_access(member.user, entry) do
      frontend = Map.get(socket.assigns, :frontend_edit, member.frontend)
      {:ok, Inputs.authorize(%{member | entry: entry, frontend: frontend}, socket.assigns.form, access)}
    else
      _ -> :error
    end
  end

  defp can_edit?(member), do: (Tabs.editing?() and member.access.write?) or seeding?()

  @doc """
  What `fun` puts in the session of a working copy is what the copy is
  (`EditSession.seed/3`), and nobody's change. It may, also in a tab that only shows the
  copy and for an editor who may only read.
  """
  def seeding(fun) do
    Process.put(@seeding, true)
    fun.()
  after
    Process.delete(@seeding)
  end

  @doc "Whether that is what the form does now."
  def seeding?, do: Process.get(@seeding) == true

  @doc """
  What a working copy has in each block field, for those to put in its session as they
  join it (`BlockField`): the `:revision`'s blocks, and the edits of the `:drafts`, nil
  when the copy has no drafts.
  """
  def put_block_seeds(form_id, seeds), do: Process.put({__MODULE__, :block_seeds, form_id}, seeds)

  @doc "What there is for `field` (`put_block_seeds/2`), nil in a form that shows the entry."
  def block_seed(form_id, field), do: Process.get({__MODULE__, :block_seeds, form_id}, %{})[field]

  # Both sides of a plain/rich field can echo an earlier public value.
  # Compute its fingerprint when the keyed input itself renders, including
  # a single field in the frontend editor.
  def observed_input(form_id, %{field: key, value: value}) do
    member = Process.get({__MODULE__, form_id})

    if member && is_map_key(member.visible, key) && Keyword.has_key?(member.fields.mixed, key) &&
         Inputs.shareable?(member, key, value) do
      Brando.Drafts.checksum(displayed(member.visible[key].type, to_string(value)))
    end
  end

  # A submit reads the browser a second time. Remember which public inputs
  # it sent on the first request in case their patches arrive in between.
  def collect_inputs(socket, params) do
    member = membership(socket)
    submitted = params[socket.assigns.singular] || %{}
    seen = observed(params)

    for {key, _} <- member[:fields][:mixed] || [],
        is_map_key(member.visible, key),
        name = to_string(key),
        is_map(submitted) and is_binary(seen[name]),
        Inputs.shareable?(member, key, submitted[name]),
        seen[name] == Brando.Drafts.checksum(submitted[name]),
        into: %{},
        do: {name, seen[name]}
  end

  defp observed(%{"__entry_observed" => seen}) when is_map(seen), do: seen
  defp observed(_), do: %{}

  # Row locks, input grants and collection all use one current reading of
  # the account. Never carry it over to another validation or submit.
  def save_access(socket, params) do
    with %{} = member <- membership(socket),
         {:ok, fresh} <- authorized(socket, member),
         true <- can_edit?(fresh) do
      remember(fresh)
      seen = [observed(params), socket.assigns[:save_inputs] || %{}]
      fresh = Map.merge(fresh, %{submission: identity(params), observed_inputs: seen})
      %{superuser?: fresh.access.superuser?, member: fresh}
    else
      nil -> %{superuser?: Boundary.superuser?(socket.assigns.current_user), member: nil}
      _ -> %{superuser?: false, member: :forbidden}
    end
  end

  # A controlling input can change with the submit itself or while the
  # other editor's validation is in flight. Cast again without any inputs
  # it hides. Each retry strictly reduces the original set of grants.
  def restrict_collection(%{fields: %{conditional?: true}} = member, changeset) do
    current = Inputs.authorize(member, Phoenix.Component.to_form(changeset), member.access)
    hidden = member.offered -- current.offered

    if hidden == [] do
      :ok
    else
      EditSession.text(member.pid, :release_collection)
      visible = Map.take(member.visible, Map.keys(current.visible))
      {:retry, %{member | offered: member.offered -- hidden, visible: visible}}
    end
  end

  def restrict_collection(_, _), do: :ok

  # Block rendering can run between the final collection and the write.
  # Check both the record and the collected inputs again before handing
  # the changeset to the context.
  def may_save?(socket, snapshot \\ %{superuser?: false}) do
    with %{} = member <- membership(socket),
         {:ok, fresh} <- authorized(socket, member),
         true <- can_edit?(fresh),
         true <- not snapshot.superuser? or fresh.access.superuser? do
      versions = Map.reject(snapshot[:versions] || %{}, fn {key, _} -> is_row_key(key) end)
      rows = map_size(snapshot[:versions] || %{}) - map_size(versions)

      length(writable_keys(socket, fresh, versions)) == map_size(versions) and
        (rows == 0 or EntryRows.writable?(socket, fresh.rows, snapshot.versions))
    else
      nil -> true
      _ -> false
    end
  end

  # Writes of a list take turns, from the collection they write until the
  # context has returned (`record_written/3`). What was collected without the
  # turn is let go: the writer before this one can store more than it holds.
  # An entry not stored yet has no turns, and its save writes what it collected.
  # Returns the session the turn is in with it (`holds_turn?/1`).
  def begin_write(socket) do
    case EntryRows.session(socket) do
      nil ->
        :none

      ref ->
        if member = membership(socket), do: EditSession.text(member.pid, :release_collection)
        pid = EditSession.whereis(ref)
        with :ok <- EditSession.take_turn(ref), do: {:ok, pid}
    end
  end

  # A turn goes with its session. The next writer gets one from the session
  # after it, and stores rows this save hasn't collected.
  def holds_turn?(%{turn: pid}) when is_pid(pid), do: Process.alive?(pid)
  def holds_turn?(_), do: true

  # Reserve the ids of the rows this write adds, and store the entry. A
  # normal return releases the collection and the turn even on validation
  # failure. If a callback raises, let the session's monitor handle the
  # uncertain commit.
  def with_row_ids(socket, changeset, save, store) do
    if get_in(save, [:text_snapshot, :unavailable?]) do
      end_write(socket)
      store.(socket, changeset, save)
    else
      {socket, prepared} = if changeset.valid?, do: EntryRows.reserve(socket, changeset), else: {socket, changeset}
      result = store.(socket, prepared, Map.put(save, :prepared, prepared))
      if member = membership(socket), do: EditSession.text(member.pid, :release_rows)
      end_write(socket)
      result
    end
  end

  def end_write(socket) do
    if ref = EntryRows.session(socket), do: EditSession.release_turn(ref)
    :ok
  end

  # An outside write can observe any collected field before the writer
  # announces the save. Tell the session what this one returned, before the
  # callbacks. The next writer of a list may go on from here.
  def record_written(socket, save, entry) do
    collected = get_in(save, [:text_snapshot, :versions]) || %{}
    pid = get_in(save, [:text_snapshot, :pid])

    # An unchanged column in the returned struct can still be the
    # form's old base. Only a written field can explain a later value.
    changed = Map.filter(collected, fn {key, _} -> Map.has_key?(save.changeset.changes, Entry.parent(key)) end)

    if pid,
      do: EditSession.text(pid, {:committed, save.named, collected, Text.written(EntryRows.read(socket, entry), changed)})

    end_write(socket)
  end

  def submit_rows(socket, member, edits) do
    case EditSession.text(member.pid, {:fields, edits}) do
      {:ok, changes} ->
        remember(%{member | operations: merge_operations(member.operations, visible(member, changes))})

      # The session is gone. This replica orders the edits until it joins the
      # next one, which takes them from here.
      _ ->
        changes =
          EntryRows.apply_edits(
            Registers.registers(member.operations),
            edits,
            client(member),
            System.unique_integer([:positive, :monotonic])
          )

        remember(%{member | operations: Map.merge(member.operations, changes)})
    end

    socket
  end

  defp client(member), do: %{user_id: member.user.id, form: member.form.name}

  def reserve_rows(socket, ids) do
    with %{pid: pid} = member <- membership(socket),
         {:ok, held} <- EditSession.text(pid, {:reserve, ids}) do
      remember(%{member | operations: merge_operations(member.operations, held)})
      {socket, held}
    else
      nil ->
        EntryRows.reserve_locally(socket, ids)

      _ ->
        member = membership(socket)
        {_, _, text} = Entry.restore(nil, sendable(member.operations))
        {held, _} = Entry.reserve(text, ids, client(member), System.unique_integer([:positive, :monotonic]))
        remember(%{member | operations: Map.merge(member.operations, held)})
        {socket, held}
    end
  end

  defp sendable(operations), do: Map.reject(operations, fn {_, held} -> is_map_key(held, :withheld?) end)

  # A site's context can drop a change in prepare_changes. A returned
  # column still equal to the old row is evidence for an undo or a no-op,
  # not for a different value the form asked it to write. Replacements
  # (e.g. a disambiguated URL) still need the subsequent database check.
  def accepted_versions(socket, %{text_snapshot: %{versions: versions}} = save, entry) do
    # A callback can finish after another save and a transfer back to
    # this very value. Keep the order of the returns across a session exit.
    written_at = System.unique_integer([:positive, :monotonic])
    {rows, fields} = Enum.split_with(versions, fn {key, _} -> is_row_key(key) end)
    accepted = Map.filter(Map.new(fields), fn {key, _} -> accepted?(save, entry, key) end)
    accepted = Map.merge(accepted, EntryRows.accepted(socket, Map.new(rows), save, entry))
    update_in(save.text_snapshot, &Map.merge(&1, %{versions: accepted, written_at: written_at}))
  end

  def accepted_versions(_, save, _), do: save

  defp accepted?(save, entry, key) do
    previous = Text.stored(save.changeset.data, key)
    written = Text.stored(entry, key)
    # A different asset is a different pick, never a normalization.
    if key in (save.text_snapshot[:asset_keys] || []),
      do: written == requested(save.changeset, key),
      else: written != previous or requested(save.changeset, key) == previous
  end

  defp requested(changeset, {field, lang}), do: translations(changeset, field)[lang] || ""
  defp requested(changeset, field), do: Changeset.get_field(changeset, field)

  def active?(socket), do: match?(%{bound?: true}, membership(socket))

  def joined?(socket), do: not is_nil(membership(socket))

  def event(socket, %{"path" => path} = params) when is_list(path) do
    with %{pid: pid, user: user, bound?: true} = member <- membership(socket),
         true <- length(path) <= 12 and Enum.all?(path, &is_binary/1),
         {:ok, member} <- authorized(socket, member),
         true <- can_edit?(member),
         {:ok, key, kind, value, target} <- resolve(socket, member, path, params["rows"]) do
      request(pid, key, kind, value, target, Map.put(params, :user, Map.take(user, [:id, :name])))
    else
      _ -> %{error: true}
    end
  end

  def event(_, _), do: %{error: true}

  defp unsupported, do: gettext("This text contains formatting that shared editing cannot preserve. It is read-only.")

  defp incompatible, do: gettext("This field is shared as rich text. It is read-only in this form.")

  # Only plain inputs which another form can open as rich text need to
  # wait for the first binding. Ordinary text can merge typing on connect.
  def mixed_inputs(form_id) do
    member = Process.get({__MODULE__, form_id})
    fields = for {key, type} <- member[:fields][:mixed] || [], type != :rich_text, do: key
    if fields != [], do: Enum.join(fields, " ")
  end

  # Tiptap handles its own read-only notice and needs to stay bound for
  # the next reset. Both kinds of input must also hide field actions.
  defp lock(:retained, _type), do: unsupported()
  defp lock(:rich, type) when type != :rich_text, do: incompatible()
  defp lock(_, _), do: nil

  defp read_only_inputs(socket, member) do
    case EditSession.text(member.pid, :rich_fields) do
      fields when map_size(fields) > 0 ->
        messages =
          for {_, {key, type}} <- inputs(member), message = lock(fields[key], type), into: %{}, do: {key, message}

        assign(socket, :read_only_text, messages)

      %{} ->
        assign(socket, :read_only_text, %{})

      _ ->
        socket
    end
  end

  # A click or an acceptance can precede the notification that locks
  # this form. Check the current binding as well as the rendered state.
  def locked?(%{assigns: %{read_only_text: fields}}, field, _) when is_map_key(fields, field), do: true

  def locked?(socket, field, type) do
    with %{pid: pid, bound?: true} <- membership(socket),
         %{} = fields <- EditSession.text(pid, :rich_fields) do
      not is_nil(lock(fields[field], type))
    else
      :error -> true
      _ -> false
    end
  end

  defp request(pid, key, kind, value, target, %{"bind" => true, user: user}) do
    case EditSession.text(pid, {:bind, key, kind, value, target}) do
      {:ok, reply} ->
        Map.merge(reply, %{kind: kind, user: user})

      {:read_only, reply} ->
        Map.put(reply, :unsupported, unsupported())

      {:incompatible, reply} ->
        Map.put(reply, :unsupported, incompatible())

      :error when kind == :rich ->
        %{unsupported: unsupported()}

      _ ->
        %{error: true}
    end
  end

  defp request(pid, key, _, _, target, %{"name" => name, "update" => update}) do
    case EditSession.text(pid, {:update, key, name, update, target}) do
      :ok -> %{ok: true}
      _ -> %{error: true}
    end
  end

  defp request(pid, key, :rich, _, _, %{"name" => name, "cursor" => cursor, user: user}) do
    if valid_cursor?(cursor) do
      EditSession.text(pid, {:cursor, key, name, user, cursor})
    end

    %{}
  end

  defp request(_, _, _, _, _, _), do: %{error: true}

  defp valid_cursor?(nil), do: true

  defp valid_cursor?(%{"anchor" => a, "head" => b} = cursor) when map_size(cursor) == 2,
    do: position?(a) and position?(b)

  defp valid_cursor?(_), do: false

  defp position?(%{} = pos) do
    Enum.all?(pos, fn
      {"assoc", n} ->
        is_integer(n)

      {"tname", value} ->
        is_nil(value) or (is_binary(value) and byte_size(value) <= 64)

      {key, nil} when key in ["type", "item"] ->
        true

      {key, %{"client" => id, "clock" => clock} = ref} when key in ["type", "item"] ->
        map_size(ref) == 2 and is_integer(id) and is_integer(clock)

      _ ->
        false
    end)
  end

  defp position?(_), do: false

  defp resolve(%{assigns: %{block_field: field, uid: uid, form: form}}, member, [root | path], _)
       when root == form.name do
    with true <- Enum.any?(member.form.blocks, &(&1.name == field)),
         {:ok, stable, kind, value, target} <- Ops.text_field(form.source, path) do
      {:ok, {:block, field, uid, stable}, kind, value, target}
    end
  end

  defp resolve(%{assigns: %{singular: root, form: form}} = socket, member, [root | path], rows) do
    case inputs(member)[path] do
      {field, language} when is_binary(language) ->
        {:ok, {:entry, {field, language}}, :plain, translations(form.source, field)[language], nil}

      {field, type} ->
        {:ok, {:entry, field}, kind(type), Changeset.get_field(form.source, field), nil}

      nil ->
        EntryRows.resolve(socket, member, path, rows)
    end
  end

  defp resolve(_, _, _, _), do: :error

  defp kind(:rich_text), do: :rich
  defp kind(_), do: :plain

  defp inputs(%{entry: %schema{}, visible: visible}) do
    for {field, %Input{name: key} = input} <- visible,
        key == Entry.parent(field),
        {path, _} = pair <- leaves(input, schema.__schema__(:type, key)),
        path == Entry.path(field),
        into: %{},
        do: pair
  end

  @single_line [:text, :slug, :email, :url, :phone]
  defp displayed(type, value) when type in @single_line, do: String.replace(value, ["\r", "\n"], "")
  defp displayed(_, value), do: String.replace(value, ["\r\n", "\r"], "\n")

  defp leaves(%{name: key, type: type}, :string) when type in @single_line or type in [:textarea, :rich_text],
    do: [{[to_string(key)], {key, type}}]

  defp leaves(%{name: key, type: type, opts: opts}, I18nString) when type in [:i18n_text, :i18n_textarea] do
    for {language, _} <- BrandoAdmin.Components.Form.Input.i18n_languages(opts[:languages] || :admin),
        do: {[to_string(key), language], {key, language}}
  end

  defp leaves(_, _), do: []

  # The copy of an interrupted working revision contains only the
  # languages still pending. Other translations belong to the next read.
  defp translations(:partial, _field), do: %{}

  defp translations(source, field) do
    case I18nString.cast(Changeset.get_field(source, field)) do
      {:ok, map} -> map
      :error -> %{}
    end
  end

  defp path({field, language}), do: [to_string(field), language]
  defp path(field), do: [to_string(field)]

  # `rows`: the fields whose rows have changed
  defp changes(socket, member, values, rows \\ :all),
    do: field_changes(socket, member, values) ++ EntryRows.changes(socket, rows)

  defp field_changes(_socket, _member, values) when values == %{}, do: []

  defp field_changes(socket, member, values) do
    scalar_changes(socket.assigns.form.source, permitted(socket, member, values))
  end

  defp scalar_changes(source, fields) do
    values =
      Enum.reduce(fields, %{}, fn
        {{field, language}, value}, acc ->
          map = Map.get_lazy(acc, field, fn -> translations(source, field) end)
          Map.put(acc, field, Map.put(map, language, value))

        {field, value}, acc ->
          Map.put(acc, field, value)
      end)

    for {field, value} <- values, do: %{field: field, value: value}
  end

  defp permitted(socket, member, values, versions \\ nil) do
    Enum.filter(values, fn {key, value} ->
      Inputs.permitted?(member, key, value, versions) and
        (versions[key] == :retired or not local_literal?(member, socket.assigns.form.source, key))
    end)
  end

  # The browser may have submitted the form before the merged value reached
  # its DOM (or while the other editor's validate is still debounced).
  def overlay(params, socket, purpose \\ :collect, target \\ nil)

  def overlay(params, _, {:collect_for_save, :forbidden}, _), do: {params, [], %{refusal: :forbidden}}

  def overlay(params, socket, purpose, target) when is_map(params) do
    with {:ok, member, purpose} <- for_overlay(socket, purpose),
         {omitted, params} = Inputs.filter(params, member),
         {request, targets} = request(member, params, target, purpose),
         {values, versions, seen, observations} <- collect(socket, member, request) do
      # A read-only single-line input loses line breaks. Ignore its copy,
      # but keep edits accepted before the first rich binding locked the
      # field. That binding has no shared revision to collect yet.
      source = socket.assigns.form.source
      params = keep_line_breaks(params, source, member.fields.mixed, target)
      params = Enum.reduce(socket.assigns.read_only_text, params, &keep_change(&1, &2, source))

      # An outside restore can reach the session before the form sees
      # :saved. Only pristine retained HTML belongs on the cast's base.
      # Pending replacements go through normal validation with other edits.
      {stored, edits} = Enum.split_with(values, fn {key, _} -> versions[key] == :stored end)

      collected = Map.reject(versions, fn {_, version} -> version in [:stored, :retired] end)
      local = protected_literals(member, source, purpose, targets, params) -- Map.keys(collected)
      params = Enum.reduce(edits, params, &overlay_input(&1, &2, source, purpose, member))
      params = Enum.reduce(stored, params, &drop_input/2)
      params = Enum.reduce(local, params, &keep_change({&1, nil}, &2, source))
      stored = Map.new(stored)
      snapshot = %{versions: collected, seen: seen, stored: stored, pid: member.pid}

      snapshot =
        if purpose == :collect_for_save,
          do: Map.merge(snapshot, %{omitted: Map.keys(omitted), operations: observations}),
          else: Map.merge(snapshot, %{member: member, targets: targets, overlaid: local ++ Map.keys(versions)})

      {params, local ++ Enum.map(Map.keys(versions), &Entry.parent/1), snapshot}
    else
      :unavailable -> {params, [], %{unavailable?: true}}
      _ -> {params, [], %{}}
    end
  end

  def overlay(params, _, _, _), do: {params, [], %{}}

  defp for_overlay(_, {:collect_for_save, nil}), do: :error
  defp for_overlay(_, {:collect_for_save, member}), do: {:ok, member, :collect_for_save}

  defp for_overlay(socket, purpose) do
    with %{} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member),
         do: {:ok, member, purpose}
  end

  defp request(member, params, target, {:validate, event, identity}) do
    member = Map.put(member, :observed_inputs, [observed(event)])
    targets = Inputs.targets(member, params, target, event["_target"])
    {{:validate, Map.keys(targets), identity}, targets}
  end

  defp request(_, _, _, purpose), do: {purpose, []}

  def accept(%{member: member} = snapshot, changeset, edit) do
    if can_edit?(member) and is_map(edit.entry_params) do
      edits = Inputs.edits(member, edit.previous, changeset, Map.merge(edit, snapshot))

      member =
        member
        |> track_literals(changeset, Map.keys(snapshot.targets) -- snapshot.overlaid, edit.identity)
        |> submit(edits)

      reveal(member, changeset) ++ kept(member, changeset, edits)
    else
      []
    end
  end

  def accept(_, _, _), do: []

  # What a colleague has in the place of an edit that was compared with something else
  defp kept(member, changeset, edits) do
    values =
      for %{key: key, identity: %{compared: _} = identity} <- edits,
          %{value: value} = held <- [member.operations[key]],
          not Entry.from?(held, identity),
          into: %{},
          do: {key, value}

    scalar_changes(changeset, values)
  end

  # A change to a controlling input can arrive from either editor. Once
  # its sibling is visible, show that field's current session value too.
  def revealed(socket, changeset), do: reveal(membership(socket), changeset)

  defp reveal(%{fields: %{conditional?: true}} = member, changeset) do
    current = Inputs.authorize(member, Phoenix.Component.to_form(changeset), member.access)
    revealed = Map.keys(current.visible) -- Map.keys(member.visible)
    current = %{current | operations: visible(current, member.operations)}
    remember(current)
    scalar_changes(changeset, receive_fields(current, revealed))
  end

  defp reveal(_, _), do: []

  defp submit(member, []), do: member

  defp submit(member, edits) do
    case EditSession.text(member.pid, {:fields, edits}) do
      {:ok, changes} ->
        remember(%{member | operations: Map.merge(member.operations, changes)})

      _ ->
        member
    end
  end

  @doc """
  Makes edits of this editor's again in the entry's fields, as theirs:
  `{address, field, language, value}` (`Brando.EditSession.Recovery.given/2`).
  `actions` names the ones set through a control beside them.

  Returns `{addresses, changes}`: the ones that were made, and what they change
  in the form.
  """
  def make_again(socket, fields, actions) do
    with %{} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member),
         true <- can_edit?(member) do
      # What somebody has in a field this form doesn't show isn't replaced unseen
      hidden = if actions == [], do: %{}, else: session_operations(member.pid)

      edits =
        for {address, field, language, value} <- fields,
            key = entry_key(member, field, language),
            source = source(member, key, field in actions and not another?(hidden[key], member)),
            identity = Entry.compared(nil, key, member.operations[key]),
            do: {address, %{key: key, value: value, initial: initial(member, key), source: source, identity: identity}}

      member = submit(member, Enum.map(edits, &elem(&1, 1)))

      made =
        for {address, %{key: key, value: value}} <- edits,
            held = member.operations[key],
            held.value == value,
            do: {address, key}

      values = for {_address, key} <- made, into: %{}, do: {key, member.operations[key].value}
      {Enum.map(made, &elem(&1, 0)), changes(socket, member, values, [])}
    else
      _ -> {[], []}
    end
  end

  defp session_operations(session) do
    case EditSession.text(session, :operations) do
      %{} = operations -> operations
      _ -> %{}
    end
  end

  defp source(member, key, action?) do
    cond do
      Map.has_key?(member.visible, key) -> :restore
      action? -> :action
      true -> nil
    end
  end

  @doc "Whether the entry's field at `address` holds `value` now, unsaved or saved: this editor's page need not keep it."
  def holds?(socket, [field | language], value) do
    with %{} = member <- membership(socket),
         key when not is_nil(key) <- entry_key(member, field, List.first(language)) do
      held = with nil <- member.operations[key], do: %{value: Text.stored(member.entry, key)}

      Recovery.checksum(held[:value]) == Recovery.checksum(value) or TypedInput.shows?(held[:value], value) or
        (not is_map(value) and Inputs.matches?(socket.assigns.form.source, key, value))
    else
      _ -> false
    end
  end

  @doc """
  Whether somebody else has changed the entry's field at `address` since a page
  had `shown` it (`TypedInput.shown/2`): `{:by, author_id, value}`, without the author
  when a save leaves no word of whose it was, or nil when nobody has. When the page
  doesn't say what it showed it is so when their change isn't saved. A new entry's field
  that nobody has been in has nobody's: its input can show what the entry starts with,
  which the session hasn't.
  """
  def changed_since(socket, [field | language], shown) do
    with %{entry: %{id: id}} = member <- membership(socket),
         key when not is_nil(key) <- entry_key(member, field, List.first(language)),
         operation = member.operations[key],
         true <- id != nil or operation != nil do
      held = operation || %{value: Text.stored(member.entry, key)}
      Entry.changed_since(held, member.user.id, shown, &holds?(socket, [field | language], &1))
    else
      _ -> nil
    end
  end

  @doc """
  What the entry's field at `address` has here, for an event that is made from what it
  was compared with (`identity/1`): the session makes nothing of it when that has changed.
  """
  def compared(socket, [field | language]) do
    with %{} = member <- membership(socket),
         key when not is_nil(key) <- entry_key(member, field, List.first(language)),
         do: Entry.compared(nil, key, member.operations[key]),
         else: (_ -> %{})
  end

  @doc "What the session has of the block field `field`, or nil."
  def block_state(socket, field) do
    with %{pid: pid} <- membership(socket),
         {:ok, %{state: state}} <- EditSession.fetch(pid, field),
         do: state,
         else: (_ -> nil)
  end

  @doc """
  `{:ok, value}` of the entry's field at `address`, for its page, or `:error` when this editor
  doesn't see it there: a page can send any name.
  """
  def there(socket, [field | language] = address) do
    with %{} = member <- membership(socket),
         key when key != nil <- entry_key(member, field, List.first(language)),
         true <- is_map_key(member.visible, key),
         do: {:ok, value(socket, address)},
         else: (_ -> :error)
  end

  @doc "What the entry's field at `address` has here, unsaved or saved."
  def value(socket, [field | language]) do
    with %{} = member <- membership(socket),
         key when not is_nil(key) <- entry_key(member, field, List.first(language)) do
      held = with nil <- member.operations[key], do: %{value: Text.stored(member.entry, key)}
      held[:value]
    end
  end

  @doc "Who changed the entry's field at `address` last, as far as the session knows."
  def author(socket, [field | language]) do
    with %{} = member <- membership(socket),
         key when not is_nil(key) <- entry_key(member, field, List.first(language)),
         %{operation: %{author_id: id}} <- member.operations[key],
         do: id,
         else: (_ -> nil)
  end

  @doc "Whether somebody else has unsaved work in the field at `address`."
  def changed_by_another?(socket, [field]), do: changed_by_another?(socket, [field, nil])

  def changed_by_another?(socket, [field, language]) do
    with %{} = member <- membership(socket),
         key when not is_nil(key) <- entry_key(member, field, language) do
      another?(member.operations[key], member)
    else
      _ -> false
    end
  end

  def changed_by_another?(_socket, _address), do: false

  defp another?(%{pending?: true} = held, member), do: not Entry.authored?(held, member.user.id)
  defp another?(_held, _member), do: false

  defp entry_key(%{entry: %schema{}}, field, language) do
    fields = schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields)
    key = Enum.find(fields, &(to_string(&1) == field))
    if key && language, do: {key, language}, else: key
  end

  defp initial(member, key) do
    stored = Text.stored(member.entry, key)
    if Text.safe?(key, stored, member.fields.rich), do: stored
  end

  @doc "What the session has put in the form's lists since it was drawn, the ones in `fields`."
  def row_changes(socket, fields), do: EntryRows.changes(socket, fields)

  # Even before the first binding, a single-line input echoes the HTML
  # without CR or LF. A failed submit would retain that copy as an edit.
  defp keep_line_breaks(params, source, mixed, target) do
    for {key, type} = input <- mixed,
        type in @single_line and key != target,
        value = Changeset.get_field(source, key),
        copy = params[to_string(key)],
        is_binary(value) and copy != value and copy == displayed(type, value),
        reduce: params do
      params -> keep_change(input, params, source)
    end
  end

  defp keep_change({key, _} = input, params, source) do
    case Changeset.fetch_change(source, key) do
      {:ok, value} -> Map.put(params, to_string(key), value)
      :error -> drop_input(input, params)
    end
  end

  defp drop_input({key, _}, params), do: Map.delete(params, to_string(key))

  # A save asks for permission before collecting text. Validation
  # only reads the values and can filter the reply locally.
  defp collect(socket, member, request) do
    case EditSession.text(member.pid, request) do
      {:check, versions} ->
        observe_rows(member, versions)
        {rows, fields} = Enum.split_with(versions, fn {key, _} -> is_row_key(key) end)
        keys = writable_keys(socket, member, Map.new(fields)) ++ EntryRows.collectable(socket, rows)
        collect(socket, member, {:collect_for_save, versions, {:projection, keys}})

      {values, versions, seen} when request == :collect or elem(request, 0) == :validate ->
        allowed = permitted(socket, member, values, versions)
        {allowed, Map.take(versions, Enum.map(allowed, &elem(&1, 0))), seen, %{}}

      {values, versions, seen} ->
        {values, versions, seen, %{}}

      result ->
        result
    end
  end

  # Which rows this editor may write depends on what each row holds. Ask
  # for what this replica has not been told yet.
  defp observe_rows(member, versions) do
    held = membership_operations(member)

    case for {key, version} <- versions, is_row_key(key), held[key][:version] != version, do: key do
      [] -> :ok
      keys -> receive_fields(%{member | operations: held}, keys)
    end
  end

  defp membership_operations(member), do: Process.get({__MODULE__, member.id}).operations

  defp writable_keys(socket, member, versions) do
    check = for key <- Map.keys(versions), do: {key, :check}
    for {key, _} <- permitted(socket, member, check, versions), do: key
  end

  # The saved entry is the form's new base. What the session holds over it
  # can have been settled by the same save.
  def refresh(socket) do
    with %{pid: pid} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member),
         {_, operations} <- EditSession.text(pid, :projection) do
      remember(%{member | operations: visible(member, operations)})
    end

    socket
  end

  # An ordinary save carries local edits onto the stored record. For a
  # shared field, the session knows whether a different value is a later
  # edit or an earlier value that the write normalized.
  def after_save(socket, fields \\ :all) do
    with %{pid: pid} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member),
         {values, operations} <- EditSession.text(pid, :projection) do
      member = %{member | operations: visible(member, operations)}
      remember(member)
      source = socket.assigns.form.source
      values = if fields == :all, do: values, else: Map.filter(values, &(Entry.parent(elem(&1, 0)) in fields))
      Enum.reject(changes(socket, member, values, fields), &unchanged?(source, &1))
    else
      _ -> []
    end
  end

  defp unchanged?(source, %{list?: true} = change), do: EntryRows.shown?(source, change)

  defp unchanged?(source, %{field: field, value: value}), do: Changeset.get_field(source, field) == value

  defp protected_literals(member, source, purpose, targets, params) do
    identity =
      case purpose do
        {:validate, _, identity} -> identity
        _ -> member[:submission]
      end

    for key <- member.fields.rich,
        Map.has_key?(member.visible, key),
        (identity && identity.sequence <= Map.get(member.local_sequences, {key, identity.stream}, 0)) ||
          (local_literal?(member, source, key) and literal_echo?(member, key, targets, params)),
        do: key
  end

  defp literal_echo?(_, key, targets, _) when is_map(targets), do: not Map.has_key?(targets, key)
  defp literal_echo?(member, key, _, params), do: Inputs.echo?(member, key, params[to_string(key)])

  defp overlay_input({key, %{retired?: true}} = edit, params, source, purpose, member) do
    cond do
      match?({:validate, _, _}, purpose) -> keep_change(edit, params, source)
      Inputs.echo?(member, key, params[to_string(key)]) -> drop_input(edit, params)
      true -> params
    end
  end

  defp overlay_input(edit, params, source, _, _), do: overlay_field(edit, params, source)

  defp overlay_field({{field, language}, value}, params, source) do
    key = to_string(field)
    map = if is_map(params[key]), do: params[key], else: translations(source, field)
    Map.put(params, key, Map.put(map, language, value))
  end

  defp overlay_field({field, value}, params, _), do: Map.put(params, to_string(field), value)

  @doc "Whether the text input of a block at `path`, an op's, is a document its editors share."
  def shared_block_text?(socket, uid, path) do
    with %{pid: pid, bound?: true} <- membership(socket),
         true <- EditSession.text(pid, {:bound_block?, socket.assigns.block_field, uid, Ops.text_target(path)}) do
      true
    else
      _ -> false
    end
  end

  def overlay_block(params, socket) do
    with %{pid: pid, bound?: true} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member),
         true <- Enum.any?(member.form.blocks, &(&1.name == socket.assigns.block_field)),
         [_ | _] = edits <- EditSession.text(pid, {:block_values, socket.assigns.block_field, socket.assigns.uid}) do
      Ops.overlay_text(params, edits, socket.assigns.form.source)
    else
      _ -> params
    end
  end

  def receive_message(socket, pid, message) do
    with %{pid: ^pid} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member) do
      deliver(socket, member, message)
    else
      _ -> {socket, []}
    end
  end

  defp deliver(socket, member, {:cursor, key, payload, origin}) do
    visible =
      case key do
        {:entry, key} when is_row_key(key) ->
          Inputs.allowed?(member, key, %{operation: %{source: :input}})

        {:entry, field} ->
          Map.has_key?(inputs(member), path(field))

        {:block, field, _, _} ->
          Enum.any?(member.form.blocks, &(&1.name == field))
      end

    if origin != self() and visible, do: {push_event(socket, "b:text:cursor", payload), []}, else: {socket, []}
  end

  defp deliver(socket, member, :rich_bound), do: {read_only_inputs(socket, member), []}

  defp deliver(socket, member, {:reset, names}) do
    socket = read_only_inputs(socket, member)
    {push_event(socket, "b:text:reset", %{names: names}), []}
  end

  defp deliver(socket, member, {:retired, markers}) do
    # Only remember the order. The scoped read of the saved entry
    # supplies this editor's value.
    receive_operations(member, markers)
    {socket, []}
  end

  defp deliver(socket, member, {:fields, keys}) when is_list(keys) do
    values = receive_fields(member, keys)
    rows = for key when is_row_key(key) <- keys, uniq: true, do: Registers.field(key)

    {socket,
     Enum.reject(
       changes(socket, member, values, rows),
       &(&1[:list?] == true and unchanged?(socket.assigns.form.source, &1))
     )}
  end

  # The update holds the text. It goes to a browser that may have the input,
  # as the value does (`visible/2`).
  defp deliver(socket, member, {:change, {:entry, key}, payload, origin}) when is_row_key(key) do
    receive_operations(member, %{key => payload.operation})
    local? = origin == self() or Entry.authored?(payload.operation, member.user.id)
    changes = EntryRows.changes(socket, [Registers.field(key)])
    socket = if Inputs.allowed?(member, key, payload.operation), do: send_update(socket, payload, origin), else: socket
    {socket, Enum.map(changes, &Map.put(&1, :local?, local?))}
  end

  defp deliver(socket, member, {:change, {:entry, field}, payload, origin}) do
    case changes(socket, member, %{field => payload.value}) do
      [] ->
        {socket, []}

      changes ->
        local? = origin == self() or Entry.authored?(payload[:operation], member.user.id)

        changes =
          if is_nil(payload[:operation]) or receive_operations(member, %{field => payload.operation}) != %{},
            do: Enum.map(changes, &Map.put(&1, :local?, local?)),
            else: []

        {send_update(socket, payload, origin), changes}
    end
  end

  defp deliver(socket, member, {:change, {:block, field, _, _}, payload, origin}) do
    if Enum.any?(member.form.blocks, &(&1.name == field)),
      do: {send_update(socket, payload, origin), []},
      else: {socket, []}
  end

  defp receive_fields(_, []), do: %{}

  defp receive_fields(member, keys) do
    case EditSession.text(member.pid, {:operations, keys}) do
      %{} = operations -> receive_operations(member, operations)
      _ -> %{}
    end
  end

  defp receive_operations(member, operations) do
    held = visible(member, merge_operations(member.operations, operations))
    remember(%{member | operations: held})

    changed =
      for key <- Map.keys(operations),
          %{^key => field} <- [held],
          field != member.operations[key],
          into: %{},
          do: {key, field}

    replica_values(member, changed)
  end

  defp merge_operations(previous, incoming) do
    merged =
      Map.merge(previous, incoming, fn
        _, %{withheld?: true}, received -> received
        _, _, %{withheld?: true} = received -> received
        _, held, received -> Entry.reconcile(held, received)
      end)

    # One of them can be what tells that two names are one row
    if Enum.any?(incoming, fn {key, _} -> is_row_key(key) end),
      do: Registers.unify(merged, &Entry.reconcile/2),
      else: merged
  end

  defp send_update(socket, _payload, origin) when origin == self(), do: socket
  defp send_update(socket, payload, _), do: push_event(socket, "b:text", Map.drop(payload, [:value, :operation]))

  def reset_fields(socket, fields, source, mode) do
    with %{} = member <- membership(socket),
         {:ok, member} <- authorized(socket, member),
         true <- can_edit?(member) do
      if mode != :translation do
        member = track_literals(member, source, fields)
        edits = Inputs.replacements(member, socket.assigns.form.source, source, fields, mode)
        submit(member, edits ++ restored_actions(socket, member, source, mode))
      end
    end

    socket
  end

  defp restored_actions(%{assigns: %{draft: %{selected: %{payload: %{"actions" => names}}}}}, member, source, :restore),
    do: Inputs.restored_actions(member, source, names)

  defp restored_actions(_, _, _, _), do: []
end

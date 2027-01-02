defmodule BrandoAdmin.Components.Form.Drafts do
  @moduledoc """
  What a form shows of its editor's unsaved work, and what it offers them back.

  The edit session stores the work (`Brando.EditSession.Flush`); the form writes
  nothing. It hears when something is stored (`stored/2`) and passes that on to
  its page, which holds what is typed until then
  (`assets/src/Presence/unstored.js`).

  An editor who opens the entry is offered the drafts of theirs that no running
  session works on, and the whole copies a release before this one wrote
  (`Brando.Drafts.EntryDraft`). A page that is back after a lost connection
  names the draft it had (`token/1`), and gets that one back without being asked
  (`returned/2`). Either way the edits are made again as the editor's own, in
  the live session (`BrandoAdmin.Components.Form`, "Restoring"). What has no
  place any more, or may not be theirs any more, stays on offer.

  Everything shown, restored, downloaded or discarded goes through
  `Form.RecoveryAccess` first.
  """
  use Brando.Tracing.Decorator
  use Gettext, backend: Brando.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_event: 3, send_update: 2]

  alias Brando.Content.BlockIdentity
  alias Brando.Drafts
  alias Brando.Drafts.Content
  alias Brando.Drafts.Modules
  alias Brando.Drafts.Params
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Drafts.Restore
  alias Brando.EditSession.Recovery
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.DraftOffer
  alias BrandoAdmin.Components.Form.DraftRecoveryComponent
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.FrontendEditor
  alias BrandoAdmin.Components.Form.RecoveryAccess
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.TypedInput
  alias BrandoAdmin.Components.Form.TypedOver
  alias BrandoAdmin.Components.Form.UnsavedRows

  require Logger

  @state %{
    # what the editor can come back to (`DraftOffer`), newest first, and the
    # session's own draft when that was found out
    offers: [],
    held: nil,
    # whether that one is on offer, as all it has is what somebody took out
    # (`Recovery.kept?/2`), and what of it the editor has put away in this form
    kept?: false,
    put_away: [],
    # the blocks that went under this editor's hands, newest first and each once, until it is
    # back or they have answered: who did it, and whether unsaved text went with it. One can
    # be put back (`:here`), but for a translation's, or one whose container is gone. That
    # (`:saved`) says whose doing it was that the text in it is on offer.
    deleted: [],
    # who has unsaved work in the entry now, as `{id, name}`
    unsaved_by: [],
    open?: false,
    selected: nil,
    preview: [],
    error: nil,
    compatible?: false,
    issues: [],
    unavailable: [],
    # an old copy that was restored, until a save has stored it
    restored: nil,
    # drafts whose edits are on their way to this session's own, by the answers
    # still to come from it (`taken/3`), and what of them the editor didn't take
    taken: %{},
    # the last push of the page that has been taken
    received: nil,
    left: %{},
    # what is still to be stored of `keep_late/4`, each with its `over?`
    late: [],
    # by offer, what a colleague has in the place of it (`TypedOver`): the entry's
    # `:fields`, and each block field's. The edits it is asked of are `watched`, but for
    # those that were typed again since (`settle/2`): in `let_go` with what is left. In
    # the review the editor doesn't take the ones in `passed` (`TypedOver.key/1`).
    over: %{},
    watched: %{},
    let_go: %{},
    passed: [],
    # `:ready`, `:saving`, `:saved`, `:error` or `:refused`
    status: :ready,
    unsaved?: false,
    saved_at: nil
  }

  def init(%{assigns: %{draft: %{}}} = socket), do: socket

  @decorate span("brando.form.drafts_init",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry, :id]
            )
  def init(socket) do
    if connected?(socket) and SharedText.stores?(socket),
      do: socket |> put_draft(@state) |> refresh(),
      else: put_draft(socket, nil)
  end

  @doc """
  Sets the form's recovery state, and hands it to the status component.

  The form's own template doesn't read `@draft`: the state changes as the
  editor types, and a change in the form's diff makes LiveView patch the whole
  form (tens of thousands of elements on a case with blocks). The status
  renders in `DraftRecoveryComponent`, which only gets the state on its first
  render (`:draft_seed`) and from here after that.
  """
  def put_draft(socket, draft) do
    socket = assign(socket, :draft, draft)
    shown = shown(socket, draft)

    socket =
      if is_nil(socket.assigns[:draft_seed]) and not is_nil(draft),
        do: assign(socket, :draft_seed, shown),
        else: socket

    for id <- [
          DraftRecoveryComponent.id(socket.assigns.id),
          DraftRecoveryComponent.status_id(socket.assigns.id),
          DraftRecoveryComponent.details_id(socket.assigns.id),
          DraftRecoveryComponent.over_id(socket.assigns.id)
        ] do
      send_update(DraftRecoveryComponent, id: id, state: shown)
    end

    socket
  end

  # A tab that does not edit (another of the editor's tabs does, see
  # `LiveView.Form.Tabs`) offers nothing back: the editing tab does. What it
  # shows is that tab's work, and it says so.
  defp shown(socket, %{} = draft) do
    if socket.assigns[:tab_editing?] != false,
      do:
        Map.merge(draft, %{
          offers: offered(draft),
          notice: notice(socket, draft),
          in_review: in_review(draft),
          new_type: new_type(socket.assigns),
          taken_out: taken_out(draft),
          theirs: theirs(List.keydelete(draft.unsaved_by, socket.assigns.current_user.id, 0))
        }),
      else:
        Map.put(%{draft | offers: [], open?: false, status: :ready, unsaved?: false}, :theirs, shown_work(socket, draft))
  end

  defp shown(_socket, nil), do: nil

  # Whose unsaved work is on the screen beside this editor's own
  defp theirs([]), do: nil
  defp theirs([{_id, name}]), do: name || :somebody
  defp theirs(_several), do: :several

  defp shown_work(%{assigns: %{current_user: %{id: id}}}, %{unsaved_by: by}),
    do: if(List.keymember?(by, id, 0), do: :other_tab, else: theirs(by))

  # What is begun on, in a form for a new one
  defp new_type(%{entry: %{id: nil}, schema: schema}), do: schema |> Brando.Blueprint.get_singular() |> String.downcase()
  defp new_type(_assigns), do: nil

  # What the notice says: whose they are, if they are all of one who is here
  defp notice(socket, draft) do
    items = asked_about(draft)
    names = for item <- items, uniq: true, do: name(socket, item.by)

    if items != [],
      do: %{items: items, shown: TypedOver.print(items), name: if(match?([_], names), do: hd(names))}
  end

  # The one list of what this editor typed where a colleague's change stays: each in
  # the last offer that has it
  defp asked_about(%{offers: offers, over: over}) do
    items =
      for %{over?: true, dismissed_at: nil, id: id} <- offers,
          {_field, items} <- Enum.sort_by(over[id] || %{}, &(elem(&1, 0) != :fields)),
          item <- items,
          do: Map.put(item, :offer, id)

    Enum.uniq_by(items, & &1.address)
  end

  # What the review of the offer `id` is about: also when that was put away
  defp asked_about(%{offers: offers, over: over} = draft, id) do
    if Enum.any?(offers, &match?(%{id: ^id, dismissed_at: nil}, &1)),
      do: for(item <- asked_about(draft), item.offer == id, do: item),
      else: for({_field, items} <- over[id] || %{}, item <- items, do: Map.put(item, :offer, id))
  end

  defp in_review(%{selected: %{over?: true, id: id}} = draft), do: asked_about(draft, id)
  defp in_review(_draft), do: nil

  @doc """
  By offer, what the notice names with what stood beside each (`TypedOver.in_place/2`),
  when that is what the page was `shown` (`TypedOver.print/1`).
  """
  def asked(%{assigns: %{draft: draft}}, shown) do
    items = asked_about(draft)
    if TypedOver.print(items) == shown, do: Map.new(Enum.group_by(items, & &1.offer), &beside/1), else: %{}
  end

  defp beside({offer, items}), do: {offer, Map.new(items, &{&1.address, &1.there})}

  @doc """
  What of the offer `id` its editor takes in the review, as options for `restore/3`:
  what they picked of what they were `shown`, with what stood beside it. `:none` when
  they picked nothing, or were shown something else than there is now, which they are
  shown first. An ordinary copy is taken whole.
  """
  def chosen(%{assigns: %{draft: %{offers: offers, selected: selected, passed: passed} = draft}} = socket, id, shown) do
    items = in_review(draft)

    cond do
      not Enum.any?(offers, &(&1.id == id and &1.over?)) ->
        {:ok, []}

      is_nil(selected) or selected.id != id ->
        {:none, socket}

      TypedOver.print(items) != shown ->
        {:none, review(socket, id)}

      true ->
        {left, picked} = Enum.split_with(items, &(TypedOver.key(&1.address) in passed))
        {_offer, beside} = beside({id, picked})
        if picked == [], do: {:none, socket}, else: {:ok, beside: beside, left: Enum.map(left, & &1.address)}
    end
  end

  @doc "What the account `id` is called, when it is here."
  def name(_socket, nil), do: nil

  def name(%{assigns: assigns}, id),
    do: Enum.find_value(assigns[:presences] || %{}, fn {_key, user} -> user.id == id && user.name end)

  ## Storing

  @doc "The form has changed something, which the session is about to store. It says when it has."
  def dirty(%{assigns: %{tab_editing?: false}} = socket), do: socket

  # Not what a working copy gets from its revision
  def dirty(socket), do: socket |> copy_changed(not SharedText.seeding?()) |> saving()

  defp saving(%{assigns: %{draft: %{}}} = socket) do
    %{assigns: %{draft: %{status: status} = draft}} = socket = socket |> look_again() |> typed_over_again()
    SharedText.received(socket, nil)
    if status in [:saving, :error, :refused], do: socket, else: put_draft(socket, %{draft | status: :saving})
  end

  defp saving(socket), do: socket

  defp copy_changed(%{assigns: %{copy: %{}}} = socket, true), do: assign(socket, :copy_changed?, true)
  defp copy_changed(socket, _changed?), do: socket

  @doc """
  The form has joined a session, which can have unsaved work of its editor's already: a
  page that opens the entry again, or another tab, shows it. The rest the session says
  once the block fields are in it too (`in_session/1`): they hear of the end of the one
  before after the form.
  """
  def joined(%{assigns: %{draft: %{} = draft, id: id}} = socket) do
    unsaved? = draft.unsaved? or SharedText.draft(socket)[:unsaved?] == true

    if unsaved? or draft.status != :ready or draft.offers != [] or held(socket) != draft.held,
      do: send_update(BrandoAdmin.Components.Form, id: id, event: "draft_in_session")

    if unsaved? == draft.unsaved?, do: socket, else: put_draft(socket, %{draft | unsaved?: unsaved?})
  end

  def joined(socket), do: socket

  @doc """
  What this session works on is no offer any more, and it says what is unsaved. The
  offers are compared with what is in its blocks, too.
  """
  def in_session(%{assigns: %{draft: %{} = draft}} = socket) do
    SharedText.received(socket, nil)
    if held(socket) == draft.held and draft.offers == [], do: socket, else: refresh(socket)
  end

  def in_session(socket), do: socket

  defp held(socket), do: with(%{id: id} <- SharedText.draft(socket), do: id)

  defp put_offers(%{assigns: %{draft: draft}} = socket, saved?) do
    {offers, held} = {offers(socket, saved?), held(socket)}
    kept? = draft.kept? or (away(draft) == [] and Enum.any?(offers, &(&1.id == held)))
    watched = for(%{over?: true} = offer <- offers, into: %{}, do: {offer.id, not_let_go(offer, draft.let_go)})
    watched = watch_blocks(socket, watched)
    over = Map.take(draft.over, Map.keys(watched))
    socket |> put_draft(%{draft | offers: offers, held: held, kept?: kept?, watched: watched, over: over}) |> look_again()
  end

  # Without what this editor has typed again since
  defp not_let_go(%{id: id, edits: edits}, let_go) do
    for edit <- edits,
        value = Map.get(let_go, {id, edit.address}, edit.value),
        value != nil,
        do: %{edit | value: value}
  end

  # Each block field says what a colleague has there now, and whenever that is another
  defp watch_blocks(%{assigns: %{draft: %{watched: edits}}}, edits), do: edits

  defp watch_blocks(%{assigns: %{id: id, form_blueprint: blueprint}}, edits) do
    for %{name: field} <- blueprint.blocks do
      name = to_string(field)

      values =
        for {offer, edits} <- edits, into: %{} do
          {offer, for(%{address: ["blocks", ^name, uid], value: value} <- edits, into: %{}, do: {uid, value})}
        end

      send_update(BlockField, id: "#{id}-blocks-#{field}", event: "typed_over", offers: values)
    end

    edits
  end

  @doc """
  Something has changed in the form: what a colleague has in the place of this editor's
  can be another. It is only looked at.
  """
  def look_again(%{assigns: %{draft: %{watched: watched} = draft}} = socket) when watched != %{} do
    over =
      for {offer, edits} <- watched,
          into: %{},
          do: {offer, draft.over |> Map.get(offer, %{}) |> Map.put(:fields, TypedOver.in_fields(socket, edits))}

    put_over(socket, over)
  end

  def look_again(socket), do: socket

  # This editor has made the edit that says what they mean now
  defp typed_over_again(%{assigns: %{draft: %{watched: watched}}} = socket) do
    settle(socket, for({id, edits} <- watched, edit <- TypedOver.settled(socket, edits), do: {id, edit.address, nil}))
  end

  @doc "The colleagues who are here can be others."
  def named_again(%{assigns: %{draft: %{watched: watched} = draft}} = socket) when watched != %{},
    do: put_draft(socket, draft)

  def named_again(socket), do: socket

  @doc "What a block field says of them."
  def typed_over(%{assigns: %{draft: %{over: over}}} = socket, field, items) do
    over =
      for {offer, items} <- items, reduce: over do
        over -> Map.update(over, offer, %{field => items}, &Map.put(&1, field, items))
      end

    put_over(socket, over)
  end

  def typed_over(socket, _field, _items), do: socket

  # The review shows what is there now
  defp put_over(%{assigns: %{draft: %{over: over}}} = socket, over), do: socket

  defp put_over(%{assigns: %{draft: %{selected: selected} = draft}} = socket, over) do
    socket = put_draft(socket, %{draft | over: over})

    case in_review(%{draft | over: over}) do
      nil -> socket
      [] -> close(socket)
      items -> if items == in_review(draft), do: socket, else: review(socket, selected.id)
    end
  end

  @doc """
  What this editor has changed again since is theirs no more to be asked about,
  `{offer, address, what is left there}`: their draft goes on without it. The form
  lets go of it once, also when that can't be written: the offer is as it was then.
  """
  def settle(socket, []), do: socket

  def settle(%{assigns: %{draft: %{offers: offers} = draft}} = socket, settled) do
    let_go = for {id, address, left} <- settled, into: draft.let_go, do: {{id, address}, left}
    socket = put_draft(socket, %{draft | let_go: let_go})

    for {id, settled} <- Enum.group_by(settled, &elem(&1, 0)), %{original: draft} <- offers, draft.id == id do
      left = Map.new(settled, fn {_id, address, left} -> {address, left} end)
      edits = for edit <- draft.edits, is_map_key(left, edit.address), do: %{edit | value: left[edit.address]}
      Drafts.leave(draft, edits)
    end

    refresh(socket)
  end

  @doc """
  The session has what push `number` of the page changed. It says itself when that
  is stored (`stored/2`). Where nothing can be, for an entry whose key isn't a
  number or a site without an environment, the page holds it no longer.
  """
  def received(socket, number) do
    SharedText.received(socket, number)

    cond do
      SharedText.joined?(socket) and not SharedText.stores?(socket) -> let_go(socket, number)
      draft = socket.assigns.draft -> assign(socket, :draft, %{draft | received: max(draft.received || 0, number)})
      true -> socket
    end
  end

  defp let_go(socket, number),
    do: push_event(socket, "b:recovery", %{id: socket.assigns.id, stored: number, keep: SharedText.kept_inputs(socket)})

  @doc "What the session says of its writes (`Brando.EditSession.Flush`), for the form and its page."
  def stored(socket, %{number: number} = event) when is_integer(number) do
    socket |> let_go(number) |> stored(%{event | number: nil})
  end

  def stored(%{assigns: %{draft: %{} = draft}} = socket, %{status: :unsaved, by: ids}) do
    before = Map.new(draft.unsaved_by)
    put_draft(socket, %{draft | unsaved_by: for(id <- ids, do: {id, name(socket, id) || before[id]})})
  end

  def stored(%{assigns: %{draft: %{} = draft}} = socket, event) do
    case event do
      %{status: :stored, unsaved?: unsaved?, moving: moving} ->
        status = if unsaved?, do: :saved, else: :ready
        saved_at = if unsaved?, do: DateTime.utc_now()
        socket = goes_to(socket, event[:draft])
        socket = put_draft(socket, %{draft | status: status, unsaved?: unsaved?, saved_at: saved_at})
        socket = if draft.late == [], do: socket, else: keep_late(socket, [])
        socket |> copy_changed(unsaved?) |> offer_kept(event[:kept?] == true) |> moved(moving)

      %{status: :restored, source: source, moving: moving} ->
        restored(socket, source, moving)

      %{status: :another, draft: id} ->
        goes_to(socket, id)

      %{status: :failed} ->
        put_draft(socket, %{draft | status: :error})

      # Its entry or account is gone, or the content was replaced
      %{status: :refused} ->
        put_draft(socket, %{draft | status: :refused})
    end
  end

  def stored(socket, _event), do: socket

  defp goes_to(socket, id) do
    if id in [nil, held(socket)] do
      socket
    else
      SharedText.goes_to(socket, id)
      assign(socket, :draft_token, token(socket))
    end
  end

  @doc """
  What a block field says of the blocks that went under this editor's hands: that there is
  one, that it is back, or that it can't be put back.
  """
  def deleted(%{assigns: %{draft: nil}} = socket, deleted), do: FrontendEditor.deleted(socket, deleted)

  # What was in it isn't taken out any more: the session says so once it has stored that
  def deleted(%{assigns: %{draft: draft}} = socket, {:over, field, uids}) do
    addresses = addresses(field, uids)

    offers =
      for %{id: id, edits: edits} = offer <- draft.offers,
          left = if(id == draft.held, do: Enum.reject(edits, &(&1.address in addresses)), else: edits),
          left != [],
          do: %{offer | edits: left}

    put_away = Enum.reject(draft.put_away, &(&1 in addresses))
    put_draft(socket, %{draft | deleted: without(draft.deleted, uids), offers: offers, put_away: put_away})
  end

  def deleted(%{assigns: %{draft: draft}} = socket, {:saved, uid}) do
    deleted = for block <- draft.deleted, do: if(hd(block.uids) == uid, do: %{block | state: :saved}, else: block)
    socket |> put_draft(%{draft | deleted: deleted}) |> offer_away()
  end

  def deleted(%{assigns: %{draft: draft}} = socket, %{by: by, uids: uids} = block) do
    block = Map.merge(%{name: name(socket, by), state: :here}, block)
    # What they have answered was of another time
    put_away = Enum.reject(draft.put_away, &(&1 in addresses(block.field, uids)))
    socket |> put_draft(%{draft | deleted: [block | without(draft.deleted, uids)], put_away: put_away}) |> offer_away()
  end

  defp without(deleted, [uid | _]), do: Enum.reject(deleted, &(hd(&1.uids) == uid))

  defp addresses(field, uids), do: for(uid <- uids, do: ["blocks", to_string(field), uid])

  # What the notice of something taken out is about: the block that was deleted last, or,
  # with the `:offer` of it, what this editor's own draft still has of it
  defp taken_out(%{deleted: deleted} = draft) do
    offer = Enum.find(draft.offers, &(&1.id == draft.held and is_nil(&1.dismissed_at)))

    cond do
      block = Enum.find(deleted, &(&1.state == :here)) -> block
      offer -> Map.put(Enum.find(deleted, &in_offer?(&1, offer)) || %{text?: true}, :offer, offer.id)
      true -> nil
    end
  end

  defp in_offer?(%{field: field, uids: uids}, %{edits: edits}) do
    addresses = addresses(field, uids)
    Enum.any?(edits, &(&1.address in addresses))
  end

  @doc """
  This editor lets go of the block `uid` a colleague has deleted, or of what their own draft
  has of what somebody took out. It is not asked about again, also when it is on offer first
  after a save, and nothing else that they can come back to is put away.
  """
  def leave_out(%{assigns: %{draft: draft}} = socket, uid) do
    {answered, deleted} =
      Enum.split_with(draft.deleted, &if(uid, do: hd(&1.uids) == uid, else: &1.state == :saved))

    for %{field: field, uids: [uid | _]} <- answered,
        do: send_update(BlockField, id: "#{socket.assigns.id}-blocks-#{field}", event: "let_go", uid: uid)

    own = for %{id: id, edits: edits} <- draft.offers, is_nil(uid), id == draft.held, edit <- edits, do: put_away(edit)
    put_away = Enum.flat_map(answered, &addresses(&1.field, &1.uids)) ++ own ++ draft.put_away
    socket |> put_draft(%{draft | deleted: deleted, put_away: put_away}) |> refresh()
  end

  # What a colleague took out is on offer once it is saved away, and not while its
  # author's draft has other work too, but for blocks that can't be put back
  defp offer_kept(%{assigns: %{draft: %{kept?: kept?}}} = socket, kept?), do: offer_away(socket)

  defp offer_kept(%{assigns: %{draft: draft}} = socket, kept?),
    do: socket |> put_draft(%{draft | kept?: kept?}) |> refresh()

  # Until the session has stored it, there is nothing to offer
  defp offer_away(%{assigns: %{draft: %{held: held, offers: offers} = draft}} = socket),
    do: if(away(draft) == [] or Enum.any?(offers, &(&1.id == held)), do: socket, else: refresh(socket))

  defp away(%{deleted: deleted}) do
    for %{state: :saved, text?: true} = block <- deleted, address <- addresses(block.field, block.uids), do: address
  end

  @doc "A part of what was made again from the draft `source` is this session's (`taken/3`)."
  def restored(%{assigns: %{draft: %{taken: taken} = draft}} = socket, source, moving) do
    case taken do
      %{^source => left} -> socket |> put_draft(%{draft | taken: %{taken | source => left - 1}}) |> moved(moving)
      _ -> socket
    end
  end

  def restored(socket, _source, _moving), do: socket

  # What a draft still has once the restored edits have left it is offered again
  defp moved(%{assigns: %{draft: draft}} = socket, moving) do
    case Map.filter(draft.taken, fn {source, left} -> left > 0 or source in moving end) do
      taken when taken == draft.taken ->
        socket

      taken ->
        done = Map.keys(draft.taken) -- Map.keys(taken)
        with %{writer: writer} <- SharedText.draft(socket), do: Drafts.let_go(done, writer)
        socket |> put_draft(%{draft | taken: taken}) |> refresh() |> put_away_left()
    end
  end

  # What the editor left in the review is put away when nothing else is asked about
  defp put_away_left(%{assigns: %{draft: %{offers: offers, left: left, taken: taken} = draft}} = socket) do
    offers =
      for %{id: id} = offer <- offers do
        if match?([_ | _], left[id]) and Enum.all?(asked_about(draft, id), &(&1.address in left[id])),
          do: dismiss_one(socket, offer),
          else: offer
      end

    put_draft(socket, %{draft | offers: offers, left: Map.take(left, Map.keys(taken))})
  end

  ## A page that is back

  @doc "Names this form's draft and the working copy it shows to the page, which says it when it is back: `returned/2`."
  def token(%{assigns: assigns} = socket) do
    draft = SharedText.draft(socket)
    copy = assigns[:copy]

    if draft || copy,
      do: Phoenix.Token.sign(Brando.endpoint(), "entry draft", {account(assigns), draft[:id], content(socket), copy})
  end

  defp content(socket), do: SharedText.header(socket)[:content_id]

  defp named(%{assigns: assigns}, token) when is_binary(token) do
    account = account(assigns)

    case Phoenix.Token.verify(Brando.endpoint(), "entry draft", token, max_age: :infinity) do
      {:ok, {^account, id, content, copy}} -> {id, content, copy}
      _ -> nil
    end
  end

  defp named(_socket, _token), do: nil

  @doc """
  The content a page was opened on, by the name of its draft, when an environment
  copy has put another in its place: `{:replaced, content_id}`. Its entry, rows
  and blocks can be others by the same ids.
  """
  def content_of(socket, token) do
    now = content(socket)

    case named(socket, token) do
      {_id, content, _copy} when content != now -> {:replaced, content}
      _ -> nil
    end
  end

  @doc "Whether the form shows what a page did by the name of its draft: the entry, or the same working copy."
  def shows?(%{assigns: assigns} = socket, token) do
    case named(socket, token) do
      {_id, _content, copy} -> copy[:id] == assigns[:copy][:id]
      nil -> is_nil(assigns[:copy])
    end
  end

  # The revision a page had open as a working copy
  defp revision(socket, token) do
    case named(socket, token) do
      {_id, _content, copy} -> copy[:revision]
      _ -> nil
    end
  end

  @doc """
  The entry a page's input was typed in, as the page has it, when the form shows
  another: a settings screen goes on to the entry of another content language.
  """
  def another_entry(%{assigns: %{schema: schema, entry: entry}}, id) do
    case is_binary(id) && Ecto.Type.cast(schema.__schema__(:type, :id), id) do
      {:ok, id} when id != entry.id -> {:entry, id}
      _ -> nil
    end
  end

  @doc """
  What an input is of (`TypedInput`), when it was typed in `another` entry, or when
  the content its page was opened on is `replaced` (`content_of/2`): of that entry in
  that content then, `{:replaced, content_id, entry_id}`.
  """
  def typed_in(_socket, nil, another), do: another
  def typed_in(_socket, {:replaced, content}, {:entry, id}), do: {:replaced, content, id}
  def typed_in(_socket, _replaced, {:replaced, _content, _id} = of), do: of
  def typed_in(%{assigns: %{entry: %{id: id}}}, {:replaced, content}, nil), do: {:replaced, content, id}

  @doc "What of a page's typing the drafts it names have (`Brando.Drafts.Store.streams/2`)."
  def streams(socket, tokens) do
    latest = fn _address, one, other -> Map.merge(one, other, fn _stream, a, b -> max(a, b) end) end
    ids = for token <- tokens, {id, _content, _copy} when id != nil <- [named(socket, token)], do: id
    Enum.reduce(ids, %{}, &Map.merge(&2, Drafts.streams(identity(socket), &1), latest))
  end

  defp account(%{schema: schema, form_blueprint: blueprint, current_user: user}),
    do: {Drafts.scope(), schema, blueprint.name, user.id}

  @doc """
  What there is of the draft the page had, by the name it was given
  (`token/1`): nil when it names none of this editor's.

    * `:draft` — the draft, when no session works on it any more: its editor
      gets it back (`unasked/2`). What this form's own session goes on holding
      for its editor stays on offer;
    * `:created` — the entry's ID, when the new entry it was for is saved;
    * `:streams` — what of the page's typing was stored
      (`Brando.Drafts.Store.streams/2`).
  """
  def returned(%{assigns: assigns} = socket, token) do
    with true <- SharedText.stores?(socket),
         {id, content, _copy} when id != nil <- named(socket, token),
         true <- content == content(socket) do
      draft = Drafts.follow(identity(socket), id)
      created = if draft && is_nil(assigns.entry.id), do: draft.entry_id
      open? = draft && draft.status == :open && is_nil(created) && draft.id != held(socket)
      left? = open? && not SharedText.writes?(socket, draft)
      streams = Drafts.streams(identity(socket), id)
      %{draft: if(left?, do: draft), created: created, streams: streams}
    else
      _ -> nil
    end
  end

  @doc """
  `draft` without what its editor has to be asked about: what somebody has
  saved or changed since, or a save may have taken already, and a new block that
  somebody took out. A new row that somebody took out of a block is left by
  `BlockField.Recovery.restore/4`.
  """
  def unasked(%{assigns: %{entry: entry}} = socket, %RecoveryDraft{edits: edits} = draft) do
    overtaken = UnsavedRows.overtaken(socket, edits, draft.payload)
    gone = for [field, uid] <- List.wrap((draft.payload || %{})["gone"]), do: ["blocks", field, uid]

    %{
      draft
      | edits:
          Enum.reject(edits, fn edit ->
            edit.possibly_saved or edit.address in overtaken or DraftOffer.saved_since?(entry, edit) or
              (edit.address in gone and is_map_key(edit.value, "inserted")) or
              SharedText.changed_by_another?(socket, edit.address)
          end)
    }
  end

  @doc """
  `draft` with the edits in the entry's fields and rows that have in their place what
  stood there when their editor was asked (`TypedOver.in_place/2`). A block field tells
  that of its blocks.
  """
  def in_place(socket, %RecoveryDraft{edits: edits} = draft, asked) do
    in_place = socket |> TypedOver.in_fields(edits) |> TypedOver.in_place(asked)
    %{draft | edits: Enum.filter(edits, &(hd(&1.address) == "blocks" or &1.address in in_place))}
  end

  def identity(%{assigns: %{schema: schema, entry: entry, current_user: user, form_blueprint: blueprint}}),
    do: Drafts.identity(schema, entry.id, user.id, blueprint.name)

  ## What there is to come back to

  @doc """
  The offers as they are now, also when the editor's rights have changed. An open review
  is drawn again. `saved: true` when a save has just stored something.
  """
  def refresh(socket, opts \\ [])

  def refresh(%{assigns: %{draft: %{} = draft}} = socket, opts) do
    socket = put_offers(socket, opts[:saved] == true)

    cond do
      is_nil(draft.selected) ->
        socket

      offered?(socket, draft.selected.id) ->
        show(socket, draft.selected.id)

      draft.issues != [] or draft.unavailable != [] ->
        put_draft(socket, %{socket.assigns.draft | selected: nil, preview: []})

      true ->
        close(socket)
    end
  end

  def refresh(socket, _opts), do: socket

  @doc "The offers there is something to say of: not those that have only what is there."
  def offered(%{offers: offers} = draft),
    do: Enum.reject(offers, &(there?(&1) and asked_about(draft, &1.id) == []))

  defp offered?(%{assigns: %{draft: draft}}, id), do: Enum.any?(offered(draft), &(&1.id == id))

  # A colleague's can be on its way back over it since it was looked at (`:over`)
  defp there?(%{same: [_ | _] = same, edits: edits}), do: Enum.all?(edits, &(&1.address in same))
  defp there?(_offer), do: false

  defp close(%{assigns: %{draft: draft}} = socket),
    do: put_draft(socket, %{draft | open?: false, selected: nil, preview: [], error: nil, compatible?: false, passed: []})

  defp offers(%{assigns: %{draft: draft}} = socket, saved?) do
    mine = SharedText.draft(socket)
    away = away(draft)
    held = if (away == [] and mine) && SharedText.writes?(socket, mine), do: mine.id
    %{drafts: drafts, copies: copies} = Drafts.offers(identity(socket), held: held)
    drafts = for one <- drafts, belongs?(socket, one), one <- not_in_use(socket, one, mine[:id], away), do: one
    copies = if socket.assigns[:copy], do: [], else: copies
    copies = if copies == [], do: [], else: Drafts.choices(identity(socket), copies, baseline(socket), version(socket))

    {letters, drafts} = drafts |> Enum.map(&settle_saved(socket, &1, saved?)) |> last_letters(mine[:id])

    (drafts ++ Enum.map(copies, &{&1, []}))
    |> Enum.reject(fn {original, _same} -> is_map_key(draft.taken, original.id) end)
    |> Enum.flat_map(fn {%{id: id} = original, same} ->
      DraftOffer.new(socket, original, same, if(id == mine[:id], do: letters, else: []))
    end)
    |> Enum.map(&asked(socket, &1, mine, draft.put_away))
    |> Enum.sort_by(& &1.updated_at, {:desc, DateTime})
  rescue
    error ->
      Logger.error("Recovery copies unavailable: #{inspect(error.__struct__)}")
      []
  end

  # What a session goes on with is no offer, but for what this one has of blocks that are gone
  # for good: `away`
  defp not_in_use(socket, %{id: id, edits: edits} = draft, mine, away) do
    edits =
      if SharedText.writes?(socket, draft), do: Enum.filter(edits, &(id == mine and &1.address in away)), else: edits

    if edits == [], do: [], else: [%{draft | edits: edits}]
  end

  # What was typed beside this session's own draft `id` (`store_draft/4`), in the places
  # that it has work in, just as those went
  defp last_letters(drafts, id) do
    places = for {%{id: ^id, edits: edits}, _same} <- drafts, edit <- edits, do: edit.address

    {letters, drafts} =
      Enum.split_with(drafts, fn {%{payload: payload, edits: edits}, _same} ->
        places != [] and payload["from"] == id and payload["over"] != true and Enum.all?(edits, &(&1.address in places))
      end)

    {Enum.map(letters, &elem(&1, 0)), drafts}
  end

  # On the page of a working copy, what is left of that. Another copy's has a page of
  # its own, which the entry's leads to (`restore/3`).
  defp belongs?(%{assigns: %{copy: %{id: id}}}, draft), do: draft.copy_id == id
  defp belongs?(_socket, _draft), do: true

  # The session's own draft is written on in this form. What it goes on having is
  # asked about once here, and again with the letters that came after the answer.
  defp asked(socket, %{id: id, edits: edits, letters: letters, dismissed_at: nil} = offer, %{id: id}, put_away) do
    since = for draft <- letters, edit <- draft.edits, do: edit.address
    put_away = Enum.reject(put_away, &(&1 in since))

    if Enum.all?(edits, &(put_away(&1) in put_away or &1.address in put_away)),
      do: dismiss_one(socket, offer),
      else: offer
  end

  defp asked(_socket, offer, _mine, _put_away), do: offer

  defp put_away(edit), do: {edit.address, :erlang.phash2(edit.value)}

  # The draft with what is still to be asked about, and what of it is there. Closing can't
  # be undone, and a colleague's work can be missing from a session that has just begun:
  # what was kept apart from the entry is done with when a save stores it, now (`saved?`)
  # or since it was kept, and not when it is looked at.
  defp settle_saved(%{assigns: %{entry: entry}} = socket, draft, saved?) do
    {same, _edits} = DraftOffer.split_saved(socket, draft)
    {there, stored} = Enum.split_with(same, &(DraftOffer.apart?(draft) and not (saved? or saved_after?(entry, &1))))
    if stored != [], do: Drafts.settle(draft, stored)
    {%{draft | edits: draft.edits -- stored}, Enum.map(there, & &1.address)}
  rescue
    # What can't be compared stays on offer
    error ->
      Logger.error("A recovery copy can't be compared with its entry: #{inspect(error.__struct__)}")
      {draft, []}
  end

  # As far as the entry tells: by the second, and not at all without timestamps
  defp saved_after?(%{updated_at: %{} = at}, edit),
    do: at |> Brando.Utils.ensure_utc() |> DateTime.after?(edit.updated_at)

  defp saved_after?(_entry, _edit), do: false

  # What a copy of the saved entry would hold. A copy like it is no choice.
  defp baseline(%{assigns: %{schema: schema, form_blueprint: blueprint, entry: entry, current_user: user}} = socket) do
    saved = if entry.id, do: schema.changeset(entry, %{}, user), else: socket.assigns.form.source
    payload = saved_payload(blueprint, entry, saved)
    payload |> Map.put("modules", Modules.manifest(payload["blocks"])) |> Content.checksum()
  end

  defp version(socket), do: Brando.Blueprint.Snapshot.get_current_version(socket.assigns.schema)

  @doc "Opens the offer `id` beside the saved entry. One that can't be read any more is not shown."
  def review(%{assigns: %{draft: %{offers: offers}}} = socket, id) do
    # What was there already when it was looked at can have a colleague's in its place by now
    apart? = Enum.any?(offers, &match?(%{id: ^id, apart?: true, over?: false}, &1))
    socket = if apart?, do: put_offers(socket, false), else: socket
    if apart? and not offered?(socket, id), do: close(socket), else: show(socket, id)
  end

  defp show(%{assigns: %{draft: draft}} = socket, id) do
    with %{} = offer <- Enum.find(draft.offers, &(&1.id == id)),
         {:ok, entry} <- fresh_entry(socket),
         {:ok, shown} <- DraftOffer.review(socket, in_question(offer, draft), entry) do
      put_draft(socket, %{
        draft
        | selected: shown.offer,
          passed: if(draft.selected && draft.selected.id == id, do: draft.passed, else: []),
          open?: true,
          error: nil,
          issues: [],
          unavailable: [],
          compatible?: false,
          preview: shown.preview
      })
    else
      _ -> unreadable(socket)
    end
  end

  defp in_question(%{over?: true} = offer, draft) do
    addresses = for item <- asked_about(draft, offer.id), do: item.address
    %{offer | edits: Enum.filter(offer.edits, &(&1.address in addresses))}
  end

  defp in_question(%{same: [_ | _] = same} = offer, _draft),
    do: %{offer | edits: Enum.reject(offer.edits, &(&1.address in same))}

  defp in_question(offer, _draft), do: offer

  defp unreadable(%{assigns: %{draft: draft}} = socket) do
    put_draft(socket, %{
      draft
      | selected: nil,
        preview: [],
        open?: true,
        error: gettext("This recovery copy can't be shown now. It is kept.")
    })
  end

  @doc "The colleague's version stays in the place of what is `named`. This editor's is among the recovery copies."
  def keep_theirs(%{assigns: %{draft: draft}} = socket, named) do
    offers =
      for offer <- draft.offers,
          do: if(is_map_key(named, offer.id) and permitted?(socket, offer), do: dismiss_one(socket, offer), else: offer)

    socket |> put_draft(%{draft | offers: offers}) |> refresh()
  end

  @doc "In the review of several, whether the editor takes the one named `key` (`TypedOver.key/1`)."
  def pick(%{assigns: %{draft: %{passed: passed} = draft}} = socket, key) when is_binary(key) do
    passed = if key in passed, do: List.delete(passed, key), else: [key | passed]
    put_draft(socket, %{draft | passed: passed})
  end

  # What the notice names goes on being asked about
  def dismiss(%{assigns: %{draft: %{selected: %{over?: true}}}} = socket), do: close(socket)

  def dismiss(%{assigns: %{draft: draft}} = socket),
    do: socket |> put_draft(%{draft | issues: [], unavailable: []}) |> dismiss_all() |> close() |> refresh()

  # The notice above the form answers for what it stands for. What a colleague has done to
  # this editor's work is asked about by itself, unless they have all of it open.
  defp dismiss_all(%{assigns: %{draft: %{open?: open?} = draft}} = socket, but \\ nil) do
    offered =
      for offer <- offered(draft), offer.id != but, open? or not (offer.over? or offer.id == draft.held), do: offer

    offers =
      for offer <- draft.offers do
        if offer in offered and is_nil(offer.dismissed_at) and permitted?(socket, offer),
          do: dismiss_one(socket, offer),
          else: offer
      end

    own =
      for %{id: id, edits: edits} <- draft.offers, open?, id != but, id == draft.held, edit <- edits, do: put_away(edit)

    put_draft(socket, %{draft | offers: offers, put_away: own ++ draft.put_away})
  end

  defp dismiss_one(socket, offer) do
    Enum.each(offer.letters, &Drafts.dismiss/1)

    # One the session goes on with has more than what is put away
    case offer.original do
      %RecoveryDraft{} = draft -> if not worked_on?(socket, offer), do: Drafts.dismiss(draft)
      copy -> Drafts.dismiss(identity(socket), copy.id)
    end

    %{offer | dismissed_at: DateTime.utc_now()}
  end

  def discard(%{assigns: %{draft: draft}} = socket, id) do
    offer = Enum.find(draft.offers, &(&1.id == id))

    socket =
      cond do
        is_nil(offer) or not permitted?(socket, offer) -> socket
        not worked_on?(socket, offer) -> tap(socket, &discard_one(&1, offer))
        # What was in blocks that are gone for good, of what the session goes on with
        id == draft.held -> leave_out(socket, nil)
        true -> socket
      end

    # What was restored of it stays in the form, which the copy no longer holds up
    %{assigns: %{draft: draft}} = socket
    restored = if draft.restored && draft.restored.id != id, do: draft.restored
    socket |> put_draft(%{draft | restored: restored, issues: [], unavailable: []}) |> close() |> refresh()
  end

  defp discard_one(socket, offer) do
    Enum.each(offer.letters, &Drafts.discard/1)

    case offer.original do
      %RecoveryDraft{} = draft -> Drafts.discard(draft)
      copy -> Drafts.discard(identity(socket), copy.id)
    end
  end

  defp permitted?(socket, _offer), do: match?({:ok, _}, RecoveryAccess.new(socket))

  # A session can go on with it after it was offered
  defp worked_on?(socket, %{original: %RecoveryDraft{} = draft}), do: SharedText.writes?(socket, draft)
  defp worked_on?(_socket, _copy), do: false

  ## Restoring

  @doc """
  The editor asked for the offer `id`. Taking it settles the choice: the
  others stay, without being asked about again.

  Returns `{:draft, socket, draft}`, for the form to make its edits again,
  `{:page, socket, copy}` when that is a working copy's, `{:copy, socket, changeset,
  unavailable}` for a whole copy, or `{:error, socket}`.
  """
  def restore(%{assigns: %{draft: draft}} = socket, id, opts) do
    socket = put_draft(socket, %{draft | unavailable: []})
    offer = Enum.find(draft.offers, &(&1.id == id))

    cond do
      # What was typed where a colleague's change stays goes in the place of that alone
      match?(%{over?: true}, offer) and opts[:beside] in [nil, %{}] ->
        {:error, socket}

      is_nil(offer) or offer.review_only? or not permitted?(socket, offer) ->
        {:error, no_longer_available(socket)}

      worked_on?(socket, offer) ->
        {:error, no_longer_available(refresh(socket))}

      true ->
        restore_offer(socket, offer, opts)
    end
  end

  # A working copy's has a page of its own
  defp restore_offer(%{assigns: %{copy: nil}} = socket, %{original: %RecoveryDraft{copy_id: id} = draft}, _opts)
       when id != nil,
       do: {:page, socket, %{id: id, revision: draft.payload["working_copy"]["revision"]}}

  defp restore_offer(socket, %{id: id, original: %RecoveryDraft{} = draft} = offer, opts) do
    %{assigns: %{draft: %{watched: watched, selected: selected} = state}} = socket = settle_others(socket, offer)
    shown = if match?(%{id: ^id}, selected), do: selected, else: in_question(offer, state)

    case take(draft) do
      {:ok, taken} ->
        %{assigns: %{draft: draft}} = socket = close(socket)
        socket = put_draft(socket, %{draft | left: Map.put(draft.left, id, opts[:left] || [])})
        {:draft, socket, only(taken, shown, watched[id], opts[:beside])}

      :error ->
        {:error, no_longer_available(refresh(socket))}
    end
  end

  defp restore_offer(socket, offer, opts), do: restore_copy(socket, offer, opts)

  # What was typed where a colleague's change stays says nothing of the others
  defp settle_others(socket, %{over?: true}), do: socket
  # Of the one itself what has no place any more stays on offer (`moved/2`)
  defp settle_others(socket, %{id: id}), do: dismiss_all(socket, id)

  # Of what was kept apart an editor takes what the review shows, and of what they typed
  # over a colleague's what they were asked about, as that was `watched`
  defp only(taken, %{apart?: true, edits: shown}, _watched, nil) do
    addresses = Enum.map(shown, & &1.address)
    %{taken | edits: Enum.filter(taken.edits, &(&1.address in addresses))}
  end

  defp only(taken, _shown, _watched, nil), do: taken

  defp only(taken, _shown, watched, beside) do
    watched = Map.new(watched, &{&1.address, &1.value})

    edits =
      for %{address: address} = edit <- taken.edits,
          is_map_key(beside, address) and is_map_key(watched, address),
          do: %{edit | value: watched[address]}

    %{taken | edits: edits}
  end

  @doc "Takes `draft` for this form. The first of several wins."
  def take(%RecoveryDraft{} = draft) do
    with {:error, _reason} <- Drafts.take(draft, Ecto.UUID.generate()), do: :error
  end

  @doc """
  Gives a draft that was taken to the session the form is in, which moves its edits as
  it stores them.
  """
  def hand_to_session(socket, %RecoveryDraft{} = taken) do
    with %{writer: writer} <- SharedText.draft(socket), do: Drafts.take(taken, writer)
    :ok
  end

  @doc "The edits of `draft` its editor may have, as they are made again (`Recovery.given/2`)."
  def given(socket, %RecoveryDraft{edits: edits, payload: payload}) do
    case DraftOffer.permitted_edits(socket, edits, payload) do
      {:ok, allowed} -> {:ok, Recovery.given(allowed, payload)}
      :error -> :error
    end
  end

  @doc """
  The edits of `source` go to this session in `parts`, the entry's and each block
  field's, which it answers (`restored/3`). The draft isn't offered until they
  have left it.
  """
  def taken(%{assigns: %{draft: %{} = draft}} = socket, source, parts) do
    offers = Enum.reject(draft.offers, &(&1.id == source))
    put_draft(socket, %{draft | taken: Map.put(draft.taken, source, parts), offers: offers})
  end

  def taken(socket, _source, _parts), do: socket

  defp no_longer_available(%{assigns: %{draft: draft}} = socket) do
    put_draft(socket, %{
      draft
      | error: gettext("This recovery copy is no longer available."),
        open?: true,
        unavailable: []
    })
  end

  defp restore_copy(%{assigns: %{schema: schema, current_user: user}} = socket, offer, opts) do
    socket = EntryRows.read_at(socket)

    with {:ok, _original} <- Drafts.begin_restore(identity(socket), offer.id),
         {:ok, entry} <- fresh_entry(socket) do
      socket = dismiss_all(socket)
      draft = socket.assigns.draft
      state = %{draft | open?: true, selected: draft.selected || offer, compatible?: false, unavailable: []}

      case Restore.prepare_copy(%{offer.original | payload: offer.payload}, entry, schema, user, opts) do
        {:ok, changeset, issues, unavailable} ->
          state = %{state | restored: offer, error: nil, issues: issues, open?: issues != []}
          {:copy, socket |> assign(:entry, entry) |> put_draft(state), changeset, unavailable}

        {:review, reason, issues} ->
          {:error, put_draft(socket, %{state | error: review_message(reason), issues: issues, compatible?: true})}

        {:error, message} ->
          {:error, put_draft(socket, %{state | error: message})}
      end
    else
      _ -> {:error, no_longer_available(socket)}
    end
  rescue
    _ ->
      {:error,
       put_draft(socket, %{
         socket.assigns.draft
         | error: gettext("This recovery copy could not be applied. You can continue with the saved entry."),
           open?: true,
           unavailable: []
       })}
  end

  defp review_message(:entry_changed),
    do: gettext("The saved entry changed after this recovery copy was made. Review it before restoring.")

  defp review_message(_modules_changed),
    do:
      gettext("Some blocks use modules that have changed. You can recover compatible content and keep the original copy.")

  @doc """
  Keep the recovery panel open and name each skipped selection, including
  those inside rows, galleries and blocks (`Brando.Drafts.Media`).
  """
  def unavailable_assets(socket, []), do: socket

  def unavailable_assets(%{assigns: %{draft: %{} = draft} = assigns} = socket, fields) do
    labels = Brando.Translations.Labels.field_labels(assigns.schema, assigns.form_blueprint)
    unavailable = draft.unavailable ++ Enum.map(fields, &DraftOffer.asset_location(labels, &1))
    put_draft(socket, %{draft | unavailable: Enum.uniq(unavailable), open?: true})
  end

  def unavailable_assets(socket, _fields), do: socket

  @doc """
  Inputs of a page whose edits this form can't make in the live entry, kept as
  drafts their author is offered: typed offline into a shared text that has moved
  on, or in a tab that edits no more. `typed` has each input (`Form.TypedInput`)
  with its edits, `[{address, value, streams}]`. Its `:of` says what it is of when
  that isn't what the form shows: `{:entry, id}`, one that was saved since the page
  was opened for a new one or that the form showed before (`another_entry/2`), or
  `{:replaced, content_id, entry_id}` (`typed_in/3`), which can be looked at and no more.

  Returns the inputs that are stored, those that their editor may not have stored, by
  the rules any edit is accepted by, and those whose write failed, or whose editor's
  rights can't be told. The page goes on holding the last two. What was typed in the
  place of a colleague's is shown as `keep_late/3` shows it where nothing can be stored,
  and is among the first.
  """
  @spec keep_apart(socket, [{map(), [tuple()]}]) :: {socket, [map()], [map()], [map()]}
        when socket: Phoenix.LiveView.Socket.t()
  def keep_apart(socket, []), do: {socket, [], [], []}

  def keep_apart(socket, typed) do
    typed = on_earlier(typed)

    case permitted_edits(socket, typed) do
      {:ok, permitted?, actions} -> store_apart(socket, Enum.split_with(typed, permitted?), actions)
      :error -> {socket, [], [], Enum.map(typed, &elem(&1, 0))}
    end
  end

  @doc """
  `edits` of this form's that its session had later work of others' in place of,
  `[{address, value, streams}]`, as a draft its editor is offered at once. When they
  can't be stored, it is tried again once the session says it has stored something.
  Where nothing can be, for an entry whose key isn't a number or a site without an
  environment, the form shows their text, for its editor to copy (`Form.LooseRows`),
  by what the notice would call each (`titles`, by uid). Without `over?` the place they
  were in is gone, so there is nothing of others' to ask about.
  """
  def keep_late(%{assigns: %{draft: draft}} = socket, edits, titles \\ %{}, over? \\ true) do
    cond do
      is_nil(SharedText.header(socket)) ->
        show_text(socket, for({[_blocks, _field, uid], _value, _streams} = edit <- edits, do: {titles[uid], [edit]}))

      is_nil(draft) ->
        socket

      true ->
        late = draft.late ++ for(edit <- edits, do: {over?, edit})

        left =
          for {over?, edits} <- Enum.group_by(late, &elem(&1, 0), &elem(&1, 1)),
              store_draft(socket, edits, nil, %{"apart" => true, "over" => over?}) != :ok,
              edit <- edits,
              do: {over?, edit}

        if left == [],
          do: socket |> put_draft(%{draft | late: []}) |> refresh(),
          else: put_draft(socket, %{draft | late: left, status: :error})
    end
  end

  defp show_text(socket, typed) do
    texts =
      for {item, edits} <- typed,
          lines =
            for(
              {address, value, _} <- edits,
              line <- TypedOver.lines(socket, %{address: address, value: value}),
              do: line
            ),
          item != nil or lines != [],
          do: [%{type: :heading, text: late_title(item)} | lines]

    assign(socket, :late_text, Enum.concat([socket.assigns.late_text | texts]))
  end

  # What the notice would name, which a block field has given with those in its blocks
  defp item(socket, {input, edits}) do
    edits = for {address, value, _streams} <- edits, do: %{address: address, value: value}
    input[:item] || List.first(TypedOver.in_fields(socket, edits))
  end

  defp late_title(nil), do: gettext("Block")
  defp late_title(%{place: nil, label: label}), do: label
  defp late_title(%{place: place, label: label}), do: "#{place} › #{label}"

  defp store_apart(socket, {allowed, refused}, actions) do
    {shown, allowed} =
      if SharedText.header(socket),
        do: {[], allowed},
        else: Enum.split_with(allowed, fn {input, _edits} -> is_map_key(input, :over) end)

    {kept, failed} =
      allowed
      |> Enum.group_by(fn {input, _edits} -> {input.of, revision(socket, input.page), is_map_key(input, :over)} end)
      |> Enum.split_with(fn {{of, revision, over?}, typed} ->
        # Not as a `"working_copy"`: that one can't be gone on in
        payload = %{"actions" => actions, "apart" => true}
        payload = if revision, do: Map.put(payload, "typed_in", revision), else: payload
        payload = if over?, do: Map.put(payload, "over", true), else: payload
        store_draft(socket, Enum.flat_map(typed, &elem(&1, 1)), of, payload) == :ok
      end)

    inputs = fn groups -> for {_of, typed} <- groups, {input, _edits} <- typed, do: input end
    socket = show_text(socket, for({_input, edits} = typed <- shown, do: {item(socket, typed), edits}))
    {socket, inputs.([{nil, shown} | kept]), Enum.map(refused, &elem(&1, 0)), inputs.(failed)}
  end

  # A draft has one value for each address, and each day's hours can be an input
  # of its own: every value has what the inputs before it changed too
  defp on_earlier(typed) do
    typed
    |> Enum.map_reduce(%{}, fn
      {%{changed: _} = input, [{_address, _value, streams} | _]}, values ->
        %{changed: changed} = input = TypedInput.on(input, Map.get(values, input.of, %{}))
        edits = for {address, value} <- TypedInput.edits(input), do: {address, value, streams}
        {{input, edits}, Map.update(values, input.of, Map.new(changed), &Map.merge(&1, Map.new(changed)))}

      typed, values ->
        {typed, values}
    end)
    |> elem(0)
  end

  # Whether an input may be stored: every edit it has, and it has one unless
  # nothing is in it. With the fields the form draws in a component of its own, as
  # the crawlers' access: it knows no input of them, so a draft names them
  # (`RecoveryAccess.allowed?/4`).
  defp permitted_edits(socket, typed) do
    edits = for {_input, edits} <- typed, {address, value, _streams} <- edits, do: %{address: address, value: value}
    names = for %{address: [name]} <- edits, uniq: true, do: name
    typed? = &RecoveryAccess.typed?/4
    permitted = &DraftOffer.permitted_edits(socket, edits, %{"actions" => &1}, typed?)

    with {:ok, allowed} <- permitted.(names), {:ok, inputs} <- permitted.([]) do
      allowed? = fn {address, value, _streams} -> %{address: address, value: value} in allowed end
      permitted? = fn {input, edits} -> (edits != [] or TypedInput.blank?(input)) and Enum.all?(edits, allowed?) end
      {:ok, permitted?, for(%{address: [name]} <- allowed -- inputs, uniq: true, do: name)}
    end
  end

  # What was asked about before of the same says nothing any more, nor does what was typed
  # in the same place that is gone
  defp typed_again(%{assigns: %{draft: %{offers: offers}}}, edits, over?) do
    again = Map.new(edits, &{&1.address, &1.value})

    for %{apart?: true, over?: ^over?, original: draft} <- offers do
      left = for edit <- draft.edits, now = again[edit.address], do: %{edit | value: TypedOver.beside(edit.value, now)}
      if left != [], do: Drafts.leave(draft, left)
    end
  end

  defp store_draft(_socket, [], _of, _payload), do: :ok

  defp store_draft(socket, edits, of, payload) do
    if header = SharedText.header(socket) do
      # Not of the working copy the form shows: nothing goes on in it from there
      header = %{header_of(header, of) | copy_id: nil}
      id = Ecto.UUID.generate()
      # The session's own, which it is the last letters of when that has the same places
      payload = Map.put(payload, "from", held(socket))
      owner = socket.assigns.current_user.id
      form = to_string(socket.assigns.form_blueprint.name)

      edits =
        for {{address, value, streams}, operation} <- edits |> by_address() |> Enum.with_index(1),
            do: %Brando.Drafts.RecoveryEdit{address: address, value: value, operation: operation, streams: streams}

      header =
        Map.merge(header, %{id: id, owner_id: owner, form_name: form, writer: Ecto.UUID.generate(), payload: payload})

      flush = %{draft: struct!(RecoveryDraft, header), edits: edits, review_only: match?({:replaced, _, _}, of)}

      stored = Drafts.store([flush])
      if match?(%{^id => {:ok, _}}, stored), do: noted_again(socket, edits, payload), else: :error
    else
      :error
    end
  end

  defp header_of(header, {:entry, id}), do: %{header | entry_id: id, creation_id: nil}
  defp header_of(header, {:replaced, content, id}), do: %{header | content_id: content, entry_id: id}
  defp header_of(header, nil), do: header

  defp noted_again(socket, edits, %{"over" => over?}) do
    typed_again(socket, edits, over?)
    :ok
  end

  defp noted_again(_socket, _edits, _payload), do: :ok

  # A block is one edit, whatever was typed in it
  defp by_address(edits) do
    for {address, same} <- Enum.group_by(edits, &elem(&1, 0)) do
      Enum.reduce(same, fn {_address, value, streams}, {_same, held, known} ->
        {address, BlockField.PageInput.join(held, value), Map.merge(known, streams)}
      end)
    end
  end

  ## Saving

  @doc """
  `changeset` with what its save collected, the entry's `keys` and the blocks,
  marked in the editors' drafts in the same transaction: if the save ends before
  it has told, they are offered as possibly saved. The first save of a new entry
  leaves a receipt there, so that one that is repeated finds the entry.
  """
  def collect(%{assigns: %{current_user: user}} = socket, changeset, mutation_type, keys) do
    case SharedText.collected(socket, keys) do
      [_ | _] = flushes when mutation_type == :create ->
        Drafts.first_save(changeset, Enum.find(flushes, &(&1.draft.owner_id == user.id)))

      # Without an answer from the session there are none to mark. A working copy is
      # ended all the same.
      flushes ->
        Drafts.collect(changeset, flushes, SharedText.shown_copy(socket))
    end
  end

  @doc "Why the save of `refused` didn't go through: what its drafts say, or the changeset."
  def refusal(refused, mutation_type) do
    saved_id = Drafts.saved_entry(refused)

    cond do
      Drafts.content_replaced?(refused) -> :content_replaced
      saved_id -> {:already_saved, saved_id}
      Drafts.copy_over?(refused) -> :copy_over
      Drafts.another_entry?(refused) or BlockIdentity.name_taken?(refused) -> :try_again
      mutation_type == :create -> Drafts.clear_reserved_id(refused)
      true -> refused
    end
  end

  @doc "Whether the modules of an old copy that was restored are still what they were."
  def check_save(%{assigns: %{draft: %{restored: %{payload: payload}} = draft, all_blocks_received?: true}} = socket) do
    blocks =
      Map.new(socket.assigns.block_changesets, fn {field, rows} -> {to_string(field), Params.snapshot(rows || [])} end)

    {_, issues} = Modules.check(blocks, Map.merge(Modules.manifest(blocks), payload["modules"] || %{}))

    if issues == [],
      do: :ok,
      else:
        {:error,
         put_draft(socket, %{
           draft
           | open?: true,
             selected: draft.restored,
             issues: issues,
             error:
               gettext(
                 "A module changed while you were editing. Review the recovery copy or open the saved version before saving."
               )
         })}
  end

  def check_save(_socket), do: :ok

  @doc """
  The form was saved, and `entry` read back, nil when it couldn't be. The
  session settles what was stored, and the page lets go of what it kept beside
  that. What was kept apart is done with when that is what was stored. An old copy closes
  only when all of it was restored.
  """
  def saved(socket, nil), do: socket

  def saved(%{assigns: assigns} = socket, entry) do
    # The form can be on its way elsewhere, and is given the entry only if it isn't
    offers = (assigns.draft || %{offers: []}).offers
    for %{apart?: true, original: draft} <- offers, do: settle_saved(assign(socket, :entry, entry), draft, true)
    # The form leaves the session of a new entry, and of a working copy, now. It is told
    # nothing more there.
    stored = if assigns[:private_session], do: assigns.draft[:received]
    socket |> push_event("b:recovery", %{id: assigns.id, saved: true, stored: stored}) |> close_restored(entry)
  end

  @doc "The page goes, as its save went through: it has nothing left to hold of what it had when it asked for that."
  def leaves(socket), do: push_event(socket, "b:recovery", %{id: socket.assigns.id, leaves: true})

  @doc "What was restored of an old copy didn't get into the form: the copy stays, whatever is saved."
  def not_restored(%{assigns: %{draft: %{restored: %{}} = draft}} = socket),
    do: put_draft(socket, %{draft | restored: nil, issues: [], unavailable: [], selected: nil})

  def not_restored(socket), do: socket

  defp close_restored(%{assigns: %{draft: %{restored: %{} = restored} = draft}} = socket, entry) do
    if draft.issues == [],
      do: Drafts.resolve_equivalent(identity(socket), restored.original, compact: true),
      else: Drafts.rebind_entry(identity(socket), restored.id, entry.id)

    put_draft(socket, %{draft | restored: nil, issues: [], unavailable: [], selected: nil, open?: false})
  end

  defp close_restored(socket, _entry), do: socket

  @doc "Another editor has saved the entry: what is on offer can differ from it otherwise now."
  def saved_elsewhere(%{assigns: %{draft: %{offers: [_ | _]}}} = socket), do: refresh(socket, saved: true)
  def saved_elsewhere(socket), do: socket

  ## The entry as params

  @doc ~S(`entry[quotes][0][text]` as `["entry", "quotes", "0", "text"]`.)
  def name_path(name), do: ~r/[^\[\]]+/ |> Regex.scan(name) |> List.flatten()

  def main_params(schema, blueprint, changeset) do
    allowed = Enum.map(schema.__schema__(:fields), &to_string/1) ++ input_names(blueprint)
    parts = Enum.map(blueprint.blocks, &:"entry_#{&1.name}")

    changeset
    |> without_part_rows(parts)
    |> Params.snapshot()
    |> Map.take(allowed)
    |> Map.drop(Enum.map([:id, :creator_id, :deleted_at | parts], &to_string/1))
  end

  # Blocks supply their own snapshots. Skip both the loaded rows and their
  # edits, then still drop any raw input restored for errors.
  defp without_part_rows(%Ecto.Changeset{data: %_{} = data} = cs, parts) do
    fields = Enum.filter(parts, &match?({_, %{cardinality: :many}}, cs.types[&1]))
    # Keep the iteration order of changes: a picked asset and its FK can write the same key.
    changes = Enum.reduce(fields, cs.changes, &Map.replace(&2, &1, []))
    %{cs | data: Ecto.reset_fields(data, fields), changes: changes}
  end

  defp without_part_rows(changeset, _parts), do: changeset

  @doc """
  A saved entry in the shape of a whole recovery copy (`"main"`, `"blocks"`,
  `"transformers"`), so `DraftPreview.comparisons/3` can compare it with
  unsaved work or with another saved state of the entry, such as a revision.
  """
  def saved_payload(schema, blueprint, entry, user),
    do: saved_payload(blueprint, entry, schema.changeset(entry, %{}, user))

  defp saved_payload(blueprint, %schema{} = entry, saved) do
    blocks =
      Map.new(blueprint.blocks, fn field ->
        {to_string(field.name), Params.snapshot(Map.get(entry, :"entry_#{field.name}") || [])}
      end)

    payload(blueprint, main_params(schema, blueprint, saved), blocks)
  end

  @doc """
  The payload of a copy with the fields `main` (`main_params/2`) and `blocks`.
  A list that `blueprint` draws with a transformer has a heading of its own in
  the comparison, so it is kept beside the others.
  """
  def payload(blueprint, main, blocks) do
    transformers = Enum.map(blueprint.transformers, fn {name, _, _} -> to_string(name) end)

    %{
      "main" => Map.drop(main, transformers),
      "blocks" => blocks,
      "transformers" => Map.take(main, transformers)
    }
  end

  defp fresh_entry(%{assigns: %{entry: %{id: nil} = entry}}), do: {:ok, entry}
  defp fresh_entry(%{assigns: %{entry: entry}} = socket), do: read_entry(socket, entry.id)

  @doc "The entry `id` of the form's schema, as it is saved now."
  def read_entry(%{assigns: %{schema: schema, form_blueprint: blueprint}}, id) do
    query = Brando.Blueprint.Forms.resolve_query(blueprint.query, id)

    query =
      if is_nil(blueprint.query), do: Map.put(query, :preload, Brando.Blueprint.Preloads.for_schema(schema)), else: query

    apply(schema.__modules__().context, :"get_#{schema.__naming__().singular}", [Map.put(query, :with_deleted, true)])
  end

  @doc "The names of the inputs `blueprint` declares, in its tabs."
  def input_names(blueprint), do: Enum.flat_map(blueprint.tabs, &field_names/1)

  defp field_names(%{fields: fields}), do: Enum.flat_map(fields, &field_names/1)
  defp field_names(%{name: name}) when not is_nil(name), do: [to_string(name)]
  defp field_names(_), do: []
end

defmodule BrandoAdmin.Components.Form.BlockField do
  @moduledoc """
  The owner of a block field's tree state: root order, nesting structure and
  the uid-keyed param-diff store (`BlockField.Ops`).

  ## State ownership (single owner)

  * **This component owns**: the op store (`@block_ops` — order, parents,
    child order, diffs, statuses, db ids, deleted list), clipboard meta, the
    restorable bin and the outline drawer. `@root_order` is the store's
    render projection (assigned only through `assign_ops/2`, so it cannot
    drift); the keyed `:for` renders shells straight from it.
  * **Each `Block` live_component owns its editing state exclusively** —
    forms never travel between components after mount. `@seed_forms` is a
    uid-keyed map of *mount-time seeds only*: a Block reads its form from it
    once at first mount; entries are put on insert and dropped on delete,
    never reordered, never reconciled. Of a long entry only the first blocks
    have one: the others wait, and get their form when the page asks for them
    ("Drawn in turn").
  * **Mutations arrive as named ops** (`update/2` clause for `"block_op"`),
    emitted by blocks at every commit point via `Block.emit_block_op/2`, or
    applied directly here. `apply_block_op/2` runs the pure reducer; a
    rejected op logs an error — that's a drift signal, investigate it.
  * **What an editor does with a block at any level is done here, by uid**:
    insert, duplicate, copy, paste, delete, reorder and move in the outline,
    collapse. The content and the place come from the store
    (`stored_block/2`), never from the block's component or its children's,
    which need not be mounted. The store takes the change first; a mounted
    parent or block is then told what to show (`"insert_child"`,
    `"release_children"`, `"reorder_children"`, `"show_collapsed"`). A note a
    block has yet to hear of is found here for it (`"open_slot"`).

  ## Save / preview / share

  `fetch_root_blocks` materializes every root changeset from the op store in
  one pass (`Ops.materialize_root/2`) and answers the Form — there is no
  gather protocol. After a completed save, `reload_all_blocks/3` re-seeds
  mounted roots through the `replace_form` cascade (fresh db ids), the only
  sanctioned parent→child form handoff after mount. Roots that provably hold
  the saved rows already are skipped.

  ## Multi-user editing: a replica of the edit session

  The store is a replica of a `Brando.EditSession` (see `BlockField.Replica`):
  the entry's, or for a new entry and a revision's working copy one that only
  this form is in (`SharedText.session_ref/1`). Every op this editor
  applies is also cast to the session, which orders it, gives it a revision
  and broadcasts it; other editors' ops arrive the same way and are applied
  with the same reducer, so all editors converge on one order. Editors no
  longer exchange snapshots, and a joiner gets the session's current state,
  unsaved work included, instead of asking the others for it.

  Another editor's field edit refreshes the affected block. Structural
  changes refresh the root through the `replace_form` cascade. Both are
  coalesced per root. A keystroke is one field
  (`{:set_field, ...}`), so two editors can work in one block: a root this
  editor is in is refreshed too, without re-booting the focused widget, and
  once more when they leave the field (`@local_focus`). New and moved blocks
  name their place with fractional keys (`Ops.keyed/2`).

  Save, live preview and recovery copies read the session's state, and a
  save hands the saved rows back with what it did not store
  (`EditSession.rebase/5`, `BlockField.Settlement`) so every replica continues
  from them. If the session dies, the replica joins a new one
  seeded with its own state and casts its unconfirmed ops again.

  ## Restorable bin (delete undo)

  Every local delete stashes an `Ops.bin_snapshot/2` in `@block_bin` before
  the delete op runs; an undo toast offers LIFO restore. Restoring replays
  the snapshot into the store (a `{:restore, snapshot}` op), then re-mounts a
  root from its re-materialized seed form or hands a child's root the
  `replace_form` cascade. The op reaches the other editors like any other.
  A block that cannot go back, because another editor removed the block it
  was in, here or in the session first, stays in the bin below the others,
  with a toast, so it does not stand in the way of older changes.
  The bin clears on save — the save deletes the underlying rows, so stashed
  db ids go stale.

  A block that somebody else takes out, or that the entry is written without, goes
  for everybody. An editor who was in it, or has unsaved work in it, is told, and can
  put it back (`@deleted_here`, `"put_back"`): in the same way while its saved row is
  there, and after that as a new block, made of what this page had. They are asked until
  the field has what they had in it (`BlockField.GoneWork`). When the block is there again
  without that, it is put in it. So is what their page sent after the block had gone.

  ## Undoing structure with ⌘Z, redoing it with ⌘⇧Z

  `@undo_stack` lists this editor's structural changes, newest first, each
  with what undoes it: `:delete` (its snapshot is the bin's newest), a root
  block's move (`{:move, uid, to, from}`: back between the blocks `to` while
  it sits between `from`) and a reorder of a parent's children
  (`{:reorder_children, parent_uid, target, expected}`: to `target` while
  they are `expected`). Each is the op it sends, which the edit session
  applies or refuses as one step.
  ⌘Z outside a text field (`shortcuts/index.js`) undoes the newest, in the
  block field the editor last worked in, if it shows; a delete goes through
  the same restore as the bin toast's Undo. A move's own notice ("Block
  moved", `@move_notice`) offers the same undo while that move is the newest
  change. An undone move goes on `@redo_stack` as the change that puts it
  back, for ⌘⇧Z; a new change of this editor's empties it, and so does
  restoring a deleted block, which redo does not delete again.

  Any other change to the structure by this editor (an insert, a paste, a move
  to another parent) empties both stacks, so ⌘Z never steps over a change it
  cannot undo. Another editor's change leaves them, and a move is undone or
  redone only while the blocks it depends on are as it left them: a root
  block and the blocks either side of where it is and where it goes back to,
  or all of a parent's children. When they are not, another editor has
  changed the blocks there since, so it is refused with a notice and both
  stacks empty rather than move their blocks by a guess. Until the session
  has confirmed an undo or redo, another ⌘Z, ⌘⇧Z or Undo (the notice's or
  the bin's) is ignored, and is pressed again: were the first refused
  there, the next would undo an older change behind it. They clear with the
  bin.
  """
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator

  alias Brando.Content.BlockIdentity
  alias Brando.Content.Blocks, as: ContentBlocks
  alias Brando.Content.BlockSlots
  alias Brando.Content.BlockSlots.Lifecycle, as: CollectionLifecycle
  alias Brando.Content.Ref
  alias Brando.EditSession
  alias Brando.EditSession.Entry
  alias Brando.Galleries
  alias Brando.Tracing
  alias BrandoAdmin.Components.AIAction
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.BlockField.AssistantHint
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.GoneWork
  alias BrandoAdmin.Components.Form.BlockField.Ground
  alias BrandoAdmin.Components.Form.BlockField.LateWork
  alias BrandoAdmin.Components.Form.BlockField.ModulePicker
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Outline
  alias BrandoAdmin.Components.Form.BlockField.PageInput
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Replica
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias BrandoAdmin.Components.Form.BlockField.TextFill
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.TypedInput
  alias BrandoAdmin.Components.Form.TypedOver
  alias Ecto.Changeset
  alias Phoenix.PubSub

  require Logger

  def mount(socket) do
    {:ok,
     assign(socket,
       outline_items: [],
       undo_stack: [],
       redo_stack: [],
       move_notice: nil,
       reverts: %{},
       open_slot_uid: nil,
       slot_title: nil,
       note_observers: %{},
       # Children made for dropped files whose upload has not settled, by uid
       # (`Block.insert_media_drop_children/2`, "media_drop_settled")
       media_drop_pending: %{},
       live_preview_active?: false,
       live_preview_cache_key: nil,
       # Without a session, and what was to be restored meanwhile (`open_again/1`)
       # Not said yet: the form can have it from the field that was here before
       closed?: nil,
       restore_later: nil,
       # `data-site` on the wrapper, which the application's admin stylesheet
       # scopes a site's module preview rules to. Set once: it never changes
       # for a mounted field, so a render never sends it again.
       site_key: Brando.Tenant.current_site_key()
     )}
  end

  @structural_ops [:insert, :insert_child, :move, :reorder, :reorder_children, :move_to_parent, :remap_slot, :delete]

  # A synchronized translation's structure follows its source: this editor's
  # structural events are refused before they touch the store, the bin or the
  # other editors. Content edits (`{:update, …}` ops) pass.
  @locked_events ~w(create_footnote duplicate_block paste_block paste_child_block delete_block
                    delete_unused_collection move_child insert_block insert_container insert_fragment
                    remap_region)

  def update(%{event: event}, %{assigns: %{source_locked: true}} = socket) when event in @locked_events,
    do: {:ok, refuse_structure(socket, event)}

  def update(%{event: "block_op", op: op}, %{assigns: %{source_locked: true}} = socket)
      when elem(op, 0) in @structural_ops,
      do: {:ok, refuse_structure(socket, elem(op, 0))}

  def update(
        %{event: "field_note_action", action: "delete_unused_collection"},
        %{assigns: %{source_locked: true}} = socket
      ),
      do: {:ok, refuse_structure(socket, "delete_unused_collection")}

  def update(%{event: "close_slot"}, socket), do: {:ok, assign(socket, :open_slot_uid, nil)}

  # The blocks a save refused. A block's own form has the errors of what this editor typed
  # in it, and a colleague can have made the change: they are shown from the store with
  # their errors, now and whenever they are again. Then the page goes to the first.
  def update(%{event: "show_refused", uids: uids, theirs: theirs}, socket) do
    fields = MapSet.new(uids, &{:field, &1})

    socket =
      socket
      |> assign(:refused_blocks, uids)
      |> draw_next(:all)
      |> update(:remote_refresh, &MapSet.union(&1, fields))
      |> flush_remote_refresh()

    send_update(__MODULE__, id: socket.assigns.id, event: "refused_shown", theirs: theirs)
    {:ok, socket}
  end

  def update(%{event: "refused_shown", theirs: theirs}, socket),
    do: {:ok, push_event(socket, "b:scroll_to_first_error", %{theirs: theirs})}

  # A root block's "Move up" / "Move down" (`Block.Events`, "move_block"):
  # the `reposition` a drag sends, so a locked source refuses it the same way.
  def update(%{event: "move_block", uid: uid, by: by}, socket) do
    case Block.move_positions(socket.assigns.block_ops.order, uid, by) do
      {old, new} ->
        {:noreply, socket} = handle_event("reposition", %{"uid" => uid, "old" => old, "new" => new}, socket)
        {:ok, socket}

      nil ->
        {:ok, socket}
    end
  end

  def update(%{event: "inspect_field_notes", field: field, html: html, reply_to: reply_to}, socket) do
    if Map.has_key?(socket.assigns.footnote_fields, field) do
      {:ok,
       socket
       |> update(:note_observers, &Map.put(&1, field, %{html: html, reply_to: reply_to}))
       |> notify_note_observers()}
    else
      {:ok, socket}
    end
  end

  def update(
        %{event: "field_note_action", field: field, html: html, uid: uid, action: action, input_id: input_id},
        socket
      ) do
    unused = CollectionLifecycle.unused_notes(field_note_slots(socket), field, html)

    if Map.has_key?(socket.assigns.footnote_fields, field) && Enum.any?(unused, &(&1.uid == uid)) do
      case action do
        "open_unused_collection" ->
          {:ok, assign(socket, open_slot_uid: uid, slot_title: gettext("Footnote"))}

        "restore_note_reference" ->
          {:ok, push_event(socket, "b:tiptap:insert_footnote:#{input_id}", %{uid: uid, restore: true})}

        "delete_unused_collection" ->
          update(%{event: "delete_block", uid: uid}, assign(socket, :open_slot_uid, nil))

        _ ->
          {:ok, socket}
      end
    else
      {:ok, socket}
    end
  end

  def update(%{event: "region_remap_targets", owner_uid: owner_uid, uid: uid, reply_to: reply_to}, socket) do
    targets =
      case collection_owner(socket, owner_uid) do
        {:ok, owner} ->
          owner
          |> CollectionLifecycle.remap_targets(CollectionLifecycle.definitions(owner), uid)
          |> Enum.map(&{&1.description || &1.name, &1.name})

        _ ->
          []
      end

    send_update(reply_to, event: "region_remap_targets", uid: uid, targets: targets)
    {:ok, socket}
  end

  def update(%{event: "remap_region", owner_uid: owner_uid, uid: uid, name: name, reply_to: reply_to}, socket) do
    with {:ok, owner} <- collection_owner(socket, owner_uid),
         {:ok, destination_uid, params} <-
           CollectionLifecycle.remap(owner, CollectionLifecycle.definitions(owner), uid, name),
         {:ok, _} <- Ops.apply_op(socket.assigns.block_ops, {:remap_slot, uid, destination_uid, params}) do
      root_uid = Ops.root_of(socket.assigns.block_ops, owner_uid)

      socket =
        socket
        |> apply_block_op({:remap_slot, uid, destination_uid, params})
        |> replace_root_from_store(root_uid)
        |> refresh_live_preview()

      send_update(reply_to, event: "region_remapped")
      {:ok, socket}
    else
      _ ->
        send_update(reply_to, event: "region_remap_failed")
        {:ok, socket}
    end
  end

  def update(%{event: "create_footnote", field: field, params: params}, socket) do
    with %{enabled: true, module_set: set} <- socket.assigns.footnote_fields[field],
         [module | _] <- BlockSlots.modules(set) do
      uid = Brando.Utils.generate_uid()
      user_id = socket.assigns.current_user.id
      source = socket.assigns.block_module
      child = build_block({module.library_origin, module.id}, user_id, nil, source, :module)
      slot = BlockSlots.build(:footnote, to_string(field), set, source, user_id, uid)
      slot = Changeset.put_assoc(slot, :children, [child])
      sequence = length(socket.assigns.root_order)

      entry_block_cs =
        source
        |> struct(%{})
        |> Changeset.change(%{entry_id: socket.assigns.entry.id, sequence: sequence})
        |> Changeset.put_assoc(:block, slot)
        |> Map.put(:action, :insert)

      form = to_form(entry_block_cs, as: "entry_block", id: "entry_block_form-#{uid}")

      socket
      |> put_seed_form(uid, form)
      |> apply_block_op({:insert, uid, sequence, Ops.block_diff_params(entry_block_cs)})
      |> assign(open_slot_uid: uid, slot_title: gettext("Footnote"))
      |> push_event("b:tiptap:insert_footnote:#{params["tiptap_id"]}", %{uid: uid})
      |> then(&{:ok, &1})
    else
      _ ->
        send(
          self(),
          {:toast, gettext("This field’s footnote module set has no suitable modules. Add a Text module to it first.")}
        )

        {:ok, socket}
    end
  end

  def update(%{event: "open_footnote", field: field, params: %{"uid" => uid}}, socket) do
    if note?(socket, uid, nil, to_string(field)) do
      {:ok, assign(socket, open_slot_uid: uid, slot_title: gettext("Footnote"))}
    else
      send(self(), {:toast, gettext("This footnote could not be found in this field.")})
      {:ok, socket}
    end
  end

  # A marker in a block's text, whose note is one of the blocks in that block
  def update(%{event: "open_footnote", owner_uid: owner_uid, uid: uid, ref_name: name, title: title}, socket) do
    if note?(socket, uid, owner_uid, name) do
      owner = component_id(socket.assigns.block_ops, owner_uid)
      send_update(Block, id: owner, event: "open_slot", uid: uid, title: title)
    else
      send(
        self(),
        {:toast, gettext("This footnote could not be found. Its marker may have been pasted without its content.")}
      )
    end

    {:ok, socket}
  end

  # Nothing goes in a field without a session: it is restored when there is one
  def update(%{event: "restore_draft"} = message, %{assigns: %{edit_session: :failed}} = socket) do
    socket = open_again(assign(socket, :restore_later, nil))
    if session(socket), do: update(message, socket), else: {:ok, assign(socket, :restore_later, message)}
  end

  def update(%{event: "restore_draft", changesets: changesets, entry_blocks: originals}, socket),
    do: {:ok, restore_draft(socket, changesets, originals)}

  # === A block's own menu and buttons ===
  #
  # The block names itself, and the store has the rest: what it and the
  # blocks in it hold, and where it is. The store takes the change first; a
  # parent that is mounted is then told what to show ("insert_child",
  # "release_children", "reorder_children").

  def update(%{event: "duplicate_block", uid: uid}, socket) do
    parent_uid = socket.assigns.block_ops.parents[uid]

    case stored_block(socket, uid) do
      nil ->
        {:ok, socket}

      block ->
        at = index(socket, uid) + 1
        {:ok, if_allowed(socket, parent_uid, &insert_copy(&1, copy(&1, Changeset.change(block), at), parent_uid, at))}
    end
  end

  def update(%{event: "copy_block", uid: uid}, socket) do
    case stored_block(socket, uid) do
      nil -> {:ok, socket}
      block -> store_clipboard(socket, block)
    end
  end

  # Above the block `uid`
  def update(%{event: "paste_block", uid: uid}, socket) do
    if Ops.known?(socket.assigns.block_ops, uid),
      do: {:ok, paste_block(socket, socket.assigns.block_ops.parents[uid], index(socket, uid))},
      else: {:ok, socket}
  end

  # After the last of the blocks in the block `uid`
  def update(%{event: "paste_child_block", uid: uid}, socket),
    do: {:ok, paste_block(socket, uid, length(siblings(socket, uid)))}

  def update(%{event: "delete_block", uid: uid}, socket), do: {:ok, delete_block(socket, uid)}

  # A note or region in the block `owner_uid` that nothing points to, unless
  # something does again
  def update(%{event: "delete_unused_collection", owner_uid: owner_uid, uid: uid}, socket) do
    with {:ok, owner} <- collection_owner(socket, owner_uid),
         unused = CollectionLifecycle.unused(owner, CollectionLifecycle.definitions(owner)),
         true <- Enum.any?(unused, &(&1.uid == uid)) do
      {:ok, delete_block(socket, uid)}
    else
      _ -> {:ok, socket}
    end
  end

  # Children a multi block made for dropped files (after their inserts): the
  # token each upload reports back with, and the child as the drop built it
  def update(%{event: "media_drop_pending", children: children}, socket) do
    shown = socket.assigns.block_ops
    pending = Map.new(children, &{&1.uid, %{token: &1.token, built: media_drop_state(shown, &1.uid)}})
    {:ok, update(socket, :media_drop_pending, &Map.merge(&1, pending))}
  end

  # blocks (any level) emit their content/structural ops directly — see
  # Block.emit_block_op/2. Forms never travel up; seed forms are only read
  # at first mount.
  #
  # A parent shows its reorder before it sends it. A block put in meanwhile is
  # not in it and keeps a place in the store, so the parent hears where.
  def update(%{event: "block_op", op: {:reorder_children, parent_uid, uids}}, socket) do
    socket = recorded_reorder(socket, parent_uid, uids)
    if siblings(socket, parent_uid) != uids, do: show_order(socket, parent_uid)
    {:ok, socket}
  end

  # `stamp` names the input of the page it came from. There is no op when all the page
  # had was what it was behind in.
  #
  # A block that is taken out has its component until the page has drawn that, and its
  # editor can type in it.
  def update(%{event: "block_op", uid: uid, op: op} = message, socket) do
    shown = socket.assigns.block_ops

    if op && message[:stamp] && not Ops.known?(shown, uid) do
      {:ok, ask_for_typing(socket, uid)}
    else
      socket = if op, do: socket |> assign(:input_stamp, message[:stamp]) |> apply_block_op(op), else: socket
      another? = message[:behind?] || former_form?(socket, op, message[:form_number]) || Ops.removed_rows?(shown, op)
      {:ok, socket |> assign(:input_stamp, nil) |> then(&if(another?, do: show_again(&1, uid), else: &1))}
    end
  end

  # === Translate with AI (`Form.TranslationFill`) ===

  # A run starts: the block texts it would translate as they are now
  # (`{key, uid, path}`), for the Form to choose what to send, and kept to
  # tell when the reply comes whether one changed meanwhile, by this editor
  # or another.
  def update(%{event: "translation_fill_start", run: run, field: field, targets: targets}, socket) do
    baseline = current_texts(socket, targets)

    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "translation_fill_read",
      run: run,
      field: field,
      texts: baseline
    )

    {:ok, assign(socket, :translation_fill, %{run: run, baseline: baseline})}
  end

  # The reply: each text that is still what it was at the start is set as a
  # field op, through the edit session like typed text, and the blocks are
  # shown from the store again. The Form hears what was filled and what kept
  # the editor's text.
  def update(%{event: "translation_fill", run: run, generation: generation, texts: texts}, socket) do
    baseline =
      case socket.assigns[:translation_fill] do
        %{run: ^run, baseline: baseline} -> baseline
        _ -> %{}
      end

    {socket, filled, kept} =
      if generation != nil and generation == BrandoAdmin.LiveView.Form.Tabs.edit_generation() and
           not socket.assigns.hidden and not read_only?(socket),
         do: fill_texts(socket, texts, baseline),
         else: {socket, [], Enum.map(texts, &elem(&1, 0))}

    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "translation_filled",
      run: run,
      filled: filled,
      kept: kept
    )

    {:ok, socket}
  end

  # A child dropped into another multi block on the canvas (`Block.Events`).
  def update(%{event: "move_child", uid: uid, parent_uid: parent_uid, at: at} = message, socket) do
    {:ok, move_child(socket, uid, parent_uid, at, message[:from_uid])}
  end

  # A module picked for a place under `parent_uid`
  def update(%{event: "insert_block", parent_uid: parent_uid} = message, socket) when is_binary(parent_uid) do
    %{sequence: place, module_id: module_id, type: type} = message
    %{current_user: user, block_module: block_module} = socket.assigns
    {origin, id} = reference = Brando.Content.SharedLibrary.reference(module_id)
    {parent_uid, at} = find_place(socket, parent_uid, place)

    if takes_module?(stored_block(socket, parent_uid), origin, id) do
      block_cs = build_block(reference, user.id, nil, block_module, type)
      form = Block.to_change_form(block_cs, %{sequence: at}, user.id)
      {:ok, insert_child(socket, parent_uid, block_cs, form, at)}
    else
      send(self(), {:toast, gettext("This module is not available in this collection.")})
      {:ok, socket}
    end
  end

  # INSERT ROOT BLOCK
  def update(%{event: "insert_block", sequence: place, module_id: module_id}, socket) do
    {nil, at} = find_place(socket, nil, place)
    {:ok, insert_root_module(socket, module_id, at)}
  end

  def update(%{event: "insert_container", sequence: place}, socket) do
    block_module = socket.assigns.block_module
    user_id = socket.assigns.current_user.id
    parent_id = nil
    source = socket.assigns.block_module
    empty_block_cs = build_container(user_id, parent_id, source)
    {nil, sequence} = find_place(socket, nil, place)

    entry_block_cs =
      block_module
      |> struct(%{})
      |> Changeset.change(%{entry_id: socket.assigns.entry.id})
      |> Changeset.put_assoc(:block, empty_block_cs)

    uid = Changeset.get_field(empty_block_cs, :uid)

    entry_block_form =
      to_change_form(
        block_module,
        entry_block_cs,
        %{sequence: sequence},
        socket.assigns.current_user.id
      )

    socket
    |> put_seed_form(uid, entry_block_form)
    |> apply_block_op({:insert, uid, sequence, Ops.block_diff_params(entry_block_cs)})
    |> refresh_live_preview()
    |> then(&{:ok, &1})
  end

  def update(%{event: "insert_fragment", sequence: place}, socket) do
    block_module = socket.assigns.block_module
    user_id = socket.assigns.current_user.id
    parent_id = nil
    source = socket.assigns.block_module
    empty_block_cs = build_fragment(user_id, parent_id, source)

    {nil, sequence} = find_place(socket, nil, place)

    entry_block_cs =
      block_module
      |> struct(%{})
      |> Changeset.change(%{entry_id: socket.assigns.entry.id})
      |> Changeset.put_assoc(:block, empty_block_cs)
      |> Map.put(:action, :insert)

    uid = Changeset.get_field(empty_block_cs, :uid)

    entry_block_form =
      to_form(entry_block_cs,
        as: "entry_block",
        id: "entry_block_form-#{uid}"
      )

    socket
    |> put_seed_form(uid, entry_block_form)
    |> apply_block_op({:insert, uid, sequence, Ops.block_diff_params(entry_block_cs)})
    |> refresh_live_preview()
    |> then(&{:ok, &1})
  end

  # The editor's own work from a draft (`Form.Drafts`), made again as ordinary
  # ops on what the field holds, the others' unsaved work included. `unasked`
  # leaves what somebody has changed or saved since as it is. A block whose
  # module no longer fits it, or has no place any more, stays in the draft.
  def update(%{event: "restore_edits", source: source, edits: edits} = message, socket) do
    socket = open_again(socket)
    session = session(socket)
    found = fitted(socket, edits, message.modules)
    opts = [unasked: message[:unasked] == true]
    in_place = in_place(edits, message[:beside])

    # Without a session all of it stays in the draft
    {socket, left} =
      if read_only?(socket) or is_nil(session) do
        {socket, found.values}
      else
        write_late(socket, &make_again/2, fn
          _socket, :aside ->
            {[], found.values}

          socket, _ ->
            {values, another} = Map.split(found.values, in_place.(socket))
            {ops, left} = parts_again(socket, values, socket.assigns.block_ops, opts)
            {ops, Map.merge(another, left)}
        end)
      end

    {:ok, tell_restored(socket, session, source, Map.put(found, :left, left))}
  end

  def update(%{event: "typed_in_gone_row", uid: uid, typed: typed}, socket),
    do: {:ok, keep_typed_in_gone(socket, uid, typed)}

  # What this editor typed where a colleague's change stays, by offer
  # (`Form.TypedOver`): the form's notice follows what is there
  def update(%{event: "typed_over", offers: offers}, socket) do
    offers = Map.reject(offers, fn {_offer, values} -> values == %{} end)
    # There is something to say of what is asked about, though it is nothing
    socket = socket |> assign(:typed_over, offers) |> assign(:typed_over_told, %{})
    {:ok, tell_typed_over(socket)}
  end

  # Typing a page that is back sends again, for blocks it may not show any
  # more: each input goes straight into the store, by the names its rows have.
  # The session refuses one it has taken already.
  def update(%{event: "take_inputs", inputs: inputs}, socket) do
    socket = open_again(socket)
    shown = socket.assigns.block_ops
    # Without a session it would be in this form alone
    take = if session(socket), do: &take_input/2, else: fn socket, _input -> {socket, :gone} end

    {socket, apart} =
      Enum.reduce(inputs, {socket, []}, fn input, {socket, apart} ->
        case take.(socket, input) do
          {socket, :ok} -> {socket, apart}
          {socket, {:apart, input, edit}} -> {socket, [{input, [edit]} | apart]}
          {socket, :gone} -> {socket, [{input, [PageInput.apart(socket.assigns.block_field, input.uid, input)]} | apart]}
        end
      end)

    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "block_inputs_taken",
      apart: apart |> Enum.reverse() |> Enum.map(&with_item(socket, &1))
    )

    answers = TypedInput.answers(inputs, apart, &in_block?(socket, &1))
    socket = push_event(socket, "b:recovery", %{id: socket.assigns.form_id, answers: answers})

    # Once each: a container is shown with all that was typed in it
    roots = Ops.changed_roots(shown, socket.assigns.block_ops, Enum.map(inputs, & &1.uid))
    {:ok, refresh_roots(socket, roots, :force)}
  end

  # What a field without a session shows can be behind what others have saved, so
  # a request that needs the session's rows gets none of it.
  def update(
        %{event: "fetch_root_blocks", from_session?: true, tag: tag} = message,
        %{assigns: %{edit_session: :failed}} = socket
      ) do
    socket = open_again(socket)

    if session(socket) do
      update(message, socket)
    else
      send_update(BrandoAdmin.Components.Form,
        id: socket.assigns.form_id,
        event: "provide_root_blocks",
        root_changesets: :unavailable,
        block_field: socket.assigns.block_field,
        tag: tag
      )

      {:ok, socket}
    end
  end

  # Save, live preview and share all read the op store — the store is
  # commit-complete (every commit point emits a diff op), so ONE
  # materialization pass builds all root changesets for any tag. The old
  # recursive fetch/provide gather across the component tree is gone.
  @decorate span("brando.block_field.fetch_root_blocks", block_field: [:socket, :assigns, :block_field])
  def update(%{event: "fetch_root_blocks", tag: tag}, socket) do
    Tracing.set_attributes(%{"brando.tag": tag_name(tag)})

    # The session's state, not the replica's: it holds every op this editor
    # cast before asking (a process's messages arrive in order) and every op
    # the others' did. A save marks the revision it read, so its rebase can
    # replay what arrives while it runs.
    {ops, socket} = session_ops_for(socket, tag)
    Tracing.set_attributes(%{"brando.root_count": length(ops.order)})
    identities = BlockIdentity.index(socket.assigns.entry_blocks)
    root_changesets = Enum.map(ops.order, &{&1, root_changeset(socket, ops, &1, identities)})

    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "provide_root_blocks",
      root_changesets: root_changesets,
      block_field: socket.assigns.block_field,
      collected: if(save_tag?(tag), do: collected(socket, ops, identities)),
      tag: tag
    )

    {:ok, socket}
  end

  # A block that cannot render on its own (a slot, a block in one, a single
  # module with children) has the root it belongs to materialized from the
  # store, for the form to render and patch into the preview: one root rather
  # than the whole page, and not held back by the full render's one-second
  # interval.
  def update(%{event: "preview_root", uid: uid}, socket) do
    ops = session_ops(socket)
    form = socket.assigns.form_id

    if Ops.known?(ops, uid) do
      root_uid = Ops.root_of(ops, uid)

      root =
        socket
        |> root_changeset(ops, root_uid, BlockIdentity.index(socket.assigns.entry_blocks))
        |> Brando.Utils.apply_changes_recursively()

      send_update(BrandoAdmin.Components.Form, id: form, event: "render_preview_root", uid: root_uid, root: root)
    else
      send_update(BrandoAdmin.Components.Form, id: form, event: "update_live_preview")
    end

    {:ok, socket}
  end

  def update(%{event: "reload_all_blocks"} = msg, socket) do
    {:ok, reload_all_blocks(socket, msg.scope, msg[:left] || [])}
  end

  # === Edit session ===

  # Everything the session broadcasts for this field (routed by
  # `BrandoAdmin.LiveView.Form.Hooks`): ops, rebases, rejections.
  def update(%{event: "edit_session", message: message}, socket) do
    {:ok, handle_session_message(socket, message)}
  end

  # The session process died: join a new one seeded with this replica.
  def update(%{event: "edit_session_down"}, socket) do
    {:ok, rejoin_session(socket)}
  end

  # Coalesced refresh of the roots other editors changed.
  # A module was saved: each root block takes its settings, and passes the
  # news on to its children (`Block.update/2`).
  def update(%{event: "module_updated", module_id: module_id}, socket) do
    for uid <- socket.assigns[:root_order] || [] do
      send_update(Block, id: "block-#{uid}", event: "module_updated", module_id: module_id)
    end

    {:ok, socket}
  end

  def update(%{event: "flush_remote_refresh"}, socket) do
    {:ok, flush_remote_refresh(assign(socket, :remote_refresh_scheduled?, false))}
  end

  # Where this editor works: a block (its root's uid is kept) and a field in
  # it, or nil. Other editors' changes reach a root while it is in use, but
  # the input with the focus keeps what is being typed into it; when the
  # editor moves to another field or leaves, the root is shown once more so
  # that input catches up too.
  def update(%{event: "local_focus", uid: uid} = message, socket) do
    ops = socket.assigns.block_ops
    root = if uid && Ops.known?(ops, uid), do: Ops.root_of(ops, uid)
    field = Map.get(message, :field)
    previous = {socket.assigns[:local_focus], socket.assigns[:local_focus_field]}
    socket = assign(socket, local_focus: root, local_focus_field: field, local_block: uid)

    case previous do
      {previous_root, previous_field}
      when not is_nil(previous_root) and {previous_root, previous_field} != {root, field} ->
        {targets, remaining} = Map.pop(socket.assigns.deferred_roots, previous_root)
        socket = assign(socket, :deferred_roots, remaining)

        if targets,
          do: {:ok, refresh_roots(socket, [previous_root], :force, %{previous_root => targets})},
          else: {:ok, socket}

      _ ->
        {:ok, socket}
    end
  end

  # What `tell_out/4` told of
  def update(%{event: "put_back", uid: uid}, socket) do
    with %{} = block <- Enum.find(socket.assigns.deleted_here, &(hd(&1.uids) == uid)),
         {:ok, socket, there} <- there_again(socket, block) do
      {:ok, socket |> put_in_it(block) |> push_event("b:visit_block", %{uid: there})}
    else
      # What it was in is gone too, and can come back
      {:error, {:unknown_parent, _} = reason} ->
        send(self(), {:toast, restore_failed(reason)})
        {:ok, socket}

      # Saved away, that comes back under another name: what was written in this can be copied
      {:error, {:unknown_uid, parent}} ->
        send(self(), {:toast, restore_failed({:unknown_parent, parent})})
        {:ok, to_copy(socket, uid)}

      {:error, reason} ->
        send(self(), {:toast, restore_failed(reason)})
        {:ok, socket}

      # It is on its way, or there
      nil ->
        {:ok, socket}
    end
  end

  # Its editor has answered (`Form.Drafts.leave_out/2`): what comes for it after that is asked
  # about by itself
  def update(%{event: "let_go", uid: uid}, socket),
    do: {:ok, change_gone(socket, uid, &(&1 |> without_was() |> Map.put(:answered?, true)))}

  # The Form has read the entry again: a revision was activated, or the site's own code
  # wrote the entry. The field starts over on the rows in its place, and its blocks take
  # them. What is typed in one of those meanwhile gets here before or after that, and to
  # the edit session either way.
  def update(%{event: "start_over", entry_blocks: rows}, before) do
    shown = shown(before)
    socket = before |> leave_session() |> assign(blocks_initialized: false, entry_blocks: rows)
    # The module versions of a working copy come back as it joins (`join/2`)
    socket = socket |> assign(restored_blocks: %{}, restore_later: nil) |> initialize_blocks(socket.assigns)
    release_leaving(shown, socket.assigns.block_ops)
    socket = socket |> reseed(Map.values(socket.assigns.seed_forms), remount_js: true) |> maybe_join_session(true)
    {:ok, socket |> tell_gone(before) |> hold_back(shown)}
  end

  # What `hold_back/2` left out
  def update(%{event: "draw_roots"}, socket), do: {:ok, assign(socket, :root_order, socket.assigns.block_ops.order)}

  # Another of the editor's tabs took over editing, or this one took it back
  # (`LiveView.Form.Tabs`): the field follows the others and sends nothing,
  # or edits again.
  def update(%{event: "tab_access", editing?: editing?}, socket) do
    socket = assign(socket, :tab_editing?, editing?)

    case socket.assigns[:edit_session] do
      %Replica{session: session} = replica ->
        read_only = read_only?(socket)
        EditSession.set_read_only(session, read_only)
        # what it only looked at was never sent (`submit_to_session/2`)
        pending = if replica.read_only and not read_only, do: [], else: replica.pending
        {:ok, assign(socket, :edit_session, %{replica | read_only: read_only, pending: pending})}

      _ ->
        {:ok, socket}
    end
  end

  def update(assigns, socket) do
    # On the first update no block has mounted yet: a session state shown
    # now only needs seed forms.
    mounted? = !!socket.assigns[:blocks_initialized]
    was = socket.assigns[:focus]

    socket
    |> assign(assigns)
    |> assign_new(:hidden, fn -> false end)
    |> assign_new(:focus, fn -> nil end)
    |> assign_new(:private_session, fn -> nil end)
    |> assign_new(:tab_editing?, &BrandoAdmin.LiveView.Form.Tabs.editing?/0)
    # Whether the editor shows HTML and SVG markup for editing. The server
    # holds a save to the same rule (`Brando.Content.RefGuard`).
    |> assign_new(:current_user_superuser, fn -> Brando.Authorization.Boundary.superuser?(assigns.current_user) end)
    |> initialize_blocks(assigns)
    |> maybe_join_session(mounted?)
    |> follow_focus(was)
    |> assign_module_set()
    |> assign_new(:templates, fn -> [] end)
    |> maybe_assign_starting_modules()
    |> then(&{:ok, &1})
  end

  # Frontend edit mode draws the selected block and those it is in, no others. One that is
  # drawn because the selection has moved mounts from what the store has now. In a root that
  # stays, each block hands on what it is given here (`Block`, `follow_focus/2`).
  defp follow_focus(%{assigns: %{focus: %{root: root} = focus, block_ops: ops}} = socket, was)
       when was != nil and focus != was do
    if root in ops.order, do: put_seed_form(socket, root, materialized_form(socket, ops, root)), else: socket
  end

  defp follow_focus(socket, _was), do: socket

  defp initialize_blocks(%{assigns: %{blocks_initialized: true}} = socket, _assigns), do: socket

  defp initialize_blocks(socket, assigns) do
    block_module = assigns.block_module
    user_id = assigns.current_user.id
    entry_blocks = assigns.entry_blocks || []
    ops = Ops.from_entry_blocks(entry_blocks)
    # A field that starts over has its blocks on the page, but for those that wait
    first = if is_map_key(socket.assigns, :drawn_forms), do: ops.order -- waiting(socket), else: opening(socket, ops)

    entry_blocks_forms =
      for row <- entry_blocks, row.block.uid in first, do: to_change_form(block_module, row, %{}, user_id)

    socket
    |> assign(:seed_forms, Map.new(entry_blocks_forms, &{get_form_block_uid(&1), &1}))
    |> assign(:drawn_forms, %{})
    |> assign_ops(ops)
    # Bare id, not a selector — consumed by `data-ui-modal-show`.
    |> assign(:module_picker_id, "block-field-#{assigns.block_field}-module-picker")
    |> assign_clipboard_meta(read_clipboard(user_id))
    |> clear_undo()
    |> blocks_changed(false)
    |> assign(:edit_session, nil)
    |> assign(:local_focus, nil)
    |> assign(:local_focus_field, nil)
    |> assign(:local_block, nil)
    |> assign_new(:deleted_here, fn -> [] end)
    |> assign(:form_numbers, %{})
    |> assign(:refused_blocks, [])
    |> assign(:deferred_roots, %{})
    |> assign(:remote_refresh, MapSet.new())
    |> assign(:remote_refresh_scheduled?, false)
    |> assign(:remote_shown, nil)
    |> assign(:remote_preview_dirty?, false)
    |> assign(:blocks_initialized, true)
    |> assign(:footnote_fields, assigns.opts[:footnote_fields] || %{})
    |> assign(:note_collection?, !!assigns.opts[:footnote_fields])
    |> assign(:assistant?, assistant?(assigns))
    |> assign(:manages_templates?, manages_templates?(assigns))
    |> assign_new(:source_locked, fn -> false end)
    |> assign_new(:source_url, fn -> nil end)
  end

  ## Drawn in turn
  #
  # An entry opens with its first blocks, and the page asks for the next ones each time it
  # has painted those it got (`hooks/BlockField`). Every root has its place and its
  # component from the start. One that waits is empty until it gets its form, and then
  # only its own element is patched: LiveView goes through all there is in the one it
  # patches, and this field's has every block in it. So the form is kept in
  # `@drawn_forms`, which the template doesn't read, and not in `@seed_forms`.
  #
  # One that waits (`drawn?/2`) is sent nothing else, and gets no seed.

  # So many blocks at first, and then in each step, those in blocks counted. Brando's own
  # tests take fewer, compiled in only where `config :brando, :form_load_gate?, true`.
  @in_turn {12, 6}

  if Application.compile_env(:brando, :form_load_gate?, false) do
    defp in_turn, do: Brando.RuntimeConfig.get_or(:blocks_in_turn, @in_turn)
  else
    defp in_turn, do: @in_turn
  end

  # The roots an entry opens with: all, where the page doesn't ask for more. The editor on
  # the website shows one.
  defp opening(%{assigns: %{focus: focus}}, ops) do
    if is_nil(focus) and BrandoAdmin.LiveView.Form.Tabs.asks_for_blocks?(),
      do: ops |> take_roots(ops.order, elem(in_turn(), 0)),
      else: ops.order
  end

  # As many of `roots` as it takes to have `count` blocks
  defp take_roots(ops, roots, count) do
    before = Enum.scan([0 | Enum.map(roots, &(1 + length(Ops.descendants(ops, &1))))], &+/2)
    for {root, blocks} <- Enum.zip(roots, before), blocks < count, do: root
  end

  # Whether the page has the blocks of the root `uid`
  defp drawn?(%{assigns: %{block_ops: ops, seed_forms: seeds, drawn_forms: drawn}}, uid),
    do: uid in ops.order and (is_map_key(seeds, uid) or is_map_key(drawn, uid))

  defp waiting(%{assigns: %{block_ops: ops}} = socket), do: Enum.reject(ops.order, &drawn?(socket, &1))

  # The next ones, as the store has them by now: one step, or all up to the root of the block
  # `to`. What they have that still shows in another block is let go of there first.
  defp draw_next(socket, to) do
    %{assigns: %{block_ops: ops}} = socket = release_moved_away(socket)
    waiting = waiting(socket)
    root = is_binary(to) and Ops.known?(ops, to) and Ops.root_of(ops, to)

    next =
      cond do
        to == :all -> waiting
        root in waiting -> Enum.take(waiting, Enum.find_index(waiting, &(&1 == root)) + 1)
        true -> take_roots(ops, waiting, elem(in_turn(), 1))
      end

    forms =
      for uid <- next, into: %{} do
        form = materialized_form(socket, ops, uid)
        send_update(Block, id: component_id(ops, uid), event: "draw", form: form, children: seeded_children(form))
        {uid, form}
      end

    update(socket, :drawn_forms, &Map.merge(&1, forms))
  end

  ## Edit session
  #
  # The store as a replica of `Brando.EditSession` (see `BlockField.Replica`).

  # Join in a connected process: the entry's session, or the one a new entry's or a
  # working copy's form has for itself (`SharedText.session_ref/1`)
  defp maybe_join_session(%{assigns: %{edit_session: nil}} = socket, mounted?) do
    if connected?(socket) and session_ref(socket) != nil,
      do: join(socket, mounted?: mounted?),
      else: socket
  end

  # The browser came back with the creation it had (`SharedText.recover_creation/2`):
  # its session has the blocks, and what this one took meanwhile goes along.
  defp maybe_join_session(%{assigns: %{edit_session: %Replica{ref: ref}, entry: %{id: nil}}} = socket, _mounted?) do
    if session_ref(socket).key == ref.key,
      do: socket,
      else: socket |> leave_session() |> join_session(held: socket.assigns.block_ops)
  end

  # A first save, or a working copy's, moves the field to the entry's session once
  # it has the blocks for it (`reload_state/4`)
  defp maybe_join_session(socket, _mounted?), do: socket

  defp session_ref(%{assigns: %{entry: %{id: nil}, private_session: nil}}), do: nil
  defp session_ref(%{assigns: assigns}), do: SharedText.session_ref(assigns)

  # The first field to come to a working copy puts in what the copy has there
  # (`copied/2`). The save gives the blocks it writes with the revision's content the
  # module version they had in it (`restored_blocks`, see `Brando.Content.BlockIdentity`),
  # and one that it brings back the sync uid too: a translation's is that of the source's.
  defp join(%{assigns: %{form_id: form, block_field: field}} = socket, opts),
    do: join(socket, SharedText.block_seed(form, field), opts)

  defp join(socket, nil, opts), do: join_session(socket, opts)

  defp join(socket, seed, opts) do
    blocks = BlockIdentity.index(seed.revision)
    socket = assign(socket, :restored_blocks, Map.merge(brought_back(socket, blocks), blocks))

    case EditSession.seed(session_ref(socket), socket.assigns.block_field, fn -> join_with_copy(socket, seed, opts) end) do
      :seeded -> join_session(socket, opts)
      {:error, reason} -> socket |> without_session(reason) |> assign(:rejoin, nil)
      joined -> joined
    end
  end

  defp join_with_copy(socket, seed, opts) do
    {held, restored} = copied(socket, seed)
    socket = join_session(socket, [held: held] ++ opts)

    if session = session(socket),
      do: {:ok, Enum.reduce(restored, socket, fn {source, found}, acc -> tell_restored(acc, session, source, found) end)},
      # Another try begins with the copy again
      else: {:error, assign(socket, :rejoin, nil)}
  end

  defp join_session(socket, opts) do
    field = socket.assigns.block_field
    ref = session_ref(socket)
    subscribe_session(ref)
    # A field that comes back knows the rows its work was built on (`held_work/2`)
    rows = opts[:loaded] || socket.assigns.entry_blocks || []
    base = Ops.from_entry_blocks(rows)
    held = Keyword.get(opts, :held, base)
    {asked, result} = ask(socket, ref, {base, held, rows}, opts)

    case result do
      {:ok, info} ->
        # The rows an editor's unsaved work was made on, for a session that
        # begins with it
        if held != base,
          do: EditSession.saved_parts(info.session, field, Recovery.saved_parts(rows, info.state.authors))

        in_session(asked, ref, info, rows, opts)

      # With the rows it had: what it holds was built on them
      {:error, reason} ->
        without_session(socket, reason)
    end
  end

  defp ask(socket, ref, {base, held, loaded}, opts) do
    join_opts =
      join_options(socket) ++
        [wrote: Keyword.get(opts, :wrote, [])]

    if seen = opts[:seen] do
      ask_to_rejoin(
        socket,
        ref,
        {base, held, loaded},
        [seen: seen] ++ join_opts
      )
    else
      ask_to_join(socket, ref, {base, held, loaded}, [rebase: opts[:rebase] == true] ++ join_opts)
    end
  end

  defp ask_to_join(socket, ref, {base, held, loaded}, join_opts) do
    case join_on(socket, ref, ground(socket, loaded), {base, held}, join_opts) do
      {:error, :base_mismatch} ->
        # The rows this editor loaded are not the ones the session is built
        # on. Read them again: if they still differ, they are newer, written
        # outside the session, and the session moves onto them, with what
        # this editor holds carried over (it was built on the old rows).
        with_stored(socket, ref, &join_on(socket, ref, &1, {base, held}, Keyword.put(join_opts, :rebase, true)))

      result ->
        {socket, result}
    end
  end

  # A field without a session hears of no save, and what it holds of the others'
  # is old after one, as are the rows it shows. Before one, a session in which
  # nobody has begun on the field takes everybody's work. In one that went on without
  # it, this editor's own follows (`bring_own/4`).
  defp ask_to_rejoin(socket, ref, {base, held, loaded}, join_opts) do
    with_stored(socket, ref, fn %Ground{rows: rows} = ground ->
      late = %{base: base, saved?: content(rows) != content(loaded)}
      join_on(socket, ref, ground, {base, held}, [rebase: true, late: late] ++ join_opts)
    end)
  end

  # Joins with what is `held`, built on the rows `base`, on what there is now. With
  # `:rebase`, the session goes there first when it is on other rows, or has another
  # pending version or none.
  defp join_on(%{assigns: %{block_field: field, entry: entry}}, ref, ground, {base, held}, opts) do
    {held, opts} = held_on(ground, base, held, opts)
    join = fn -> EditSession.join(ref, field, {ground.base, held}, opts) end

    with {:error, :base_mismatch} = error <- join.(),
         {true, _error} <- {opts[:rebase] == true, error},
         pid when is_pid(pid) <- EditSession.whereis(ref) do
      if EditSession.version(pid) in [:unset, ground.version],
        do: EditSession.rebase(pid, field, ground, :carry),
        else: EditSession.on_version(pid, entry)

      join.()
    else
      {false, error} -> error
      result -> result
    end
  end

  defp held_on(%Ground{version: :unset}, base, held, opts), do: {held, [held_base: base] ++ opts}

  defp held_on(ground, base, held, opts) do
    {again, gone} = Settlement.again(held, base, ground)
    opts = if opts[:late], do: put_in(opts[:late][:gone?], gone != []), else: opts
    {again, [held_base: ground.ops, over: Ground.over(ground)] ++ opts}
  end

  # What the rows `loaded` are with the pending version the form has
  defp ground(%{assigns: %{pending_version: {:version, pending}, block_field: field} = assigns}, loaded),
    do: Ground.on_entry(assigns.entry, %{field => loaded}, pending)[field]

  defp ground(_socket, loaded), do: Ground.stored(loaded)

  defp version?(socket), do: match?(%{pending_version: {:version, _pending}}, socket.assigns)

  # `join` with what there is now. The form hears of the rows from a field that
  # shows them. When the database is away, or has no connection to spare, the
  # field can't join now: it is closed, says so and tries again, as without a session.
  defp with_stored(socket, ref, join) do
    with {:ok, ground} <- read_ground(socket, ref),
         {:ok, _info} = joined <- join.(ground) do
      {put_entry_blocks(socket, ground.rows), joined}
    else
      error -> {socket, error}
    end
  end

  defp read_ground(%{assigns: %{entry: %{id: nil}, entry_blocks: rows}}, _ref), do: {:ok, Ground.stored(rows || [])}

  # An editor on the website gets a pending version when the session has one
  defp read_ground(%{assigns: %{entry: %schema{id: id}, block_field: field} = assigns} = socket, ref) do
    version? = version?(socket) or (assigns.source_locked and EditSession.version(ref) != :unset)
    {:ok, Ground.read(schema, id, [field], version?)[field]}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error.__struct__}
  end

  # What a save writes of the rows, without the module, the pictures and the entries
  # they have beside them
  defp content(entry_blocks), do: Map.new(entry_blocks, &{&1.block.uid, Brando.Drafts.Params.snapshot(&1)})

  # `loaded`: the rows this editor had before the join read them again
  defp in_session(socket, ref, info, loaded, opts) do
    # What it came with, which can be in blocks that the entry has been written without
    had = opts[:held] && assign(socket, entry_blocks: loaded, block_ops: opts[:held])

    socket
    |> assign(:session_base, Ops.from_entry_blocks(socket.assigns.entry_blocks || []))
    |> adopt_session(ref, info, Keyword.put(opts, :also, reread_roots(socket, loaded)))
    |> bring_own(info, loaded, opts)
    |> then(&if had, do: tell_gone(&1, had), else: &1)
    |> settle_gone(nil, true)
    |> tap(&if had, do: bring_gone(&1, info.session))
    |> announce_join()
  end

  # This editor's work, for a session that went on without them. What somebody has
  # done over since stays, and the form keeps the editor's, for them to look at.
  defp bring_own(%{assigns: assigns} = socket, %{late: %{seen: seen, began: began}}, loaded, opts) do
    %{held: held} = opts = Map.new(opts)
    # Their editor is asked about what was in these (`tell_gone/3`)
    asked = for %{uids: [uid | _], work: [_ | _]} <- assigns.deleted_here, do: uid

    joiner = %{
      account: account(assigns),
      held: %{held | bins: Map.drop(held.bins, asked)},
      loaded: loaded,
      confirmed: opts.confirmed,
      pending: opts.pending,
      seen: opts.seen,
      apart: LateWork.apart(held, assigns.block_ops, assigns.current_user.id)
    }

    {socket, left} =
      write_late(socket, &make_again/2, fn %{assigns: assigns}, how ->
        now = %{state: assigns.block_ops, rows: assigns.entry_blocks || [], seen: seen, began: began}
        {late, whole?} = Settlement.complete(fn -> LateWork.bring(Map.put(joiner, :aside?, how == :aside), now) end)
        unless whole?, do: tell_unread(socket)
        late
      end)

    offer(socket, left, true)
  end

  defp bring_own(socket, _info, _loaded, _opts), do: socket

  # What this editor had in blocks that are gone is kept by the session that heard of it, and
  # the next one doesn't know of it
  defp bring_gone(%{assigns: %{deleted_here: deleted, block_field: field}}, session),
    do: EditSession.gone(session, field, for(%{work: work} <- deleted, one <- work, do: one))

  # What this editor typed in a row, or for a picture, that a colleague had taken out: as far
  # as the form knew when the page sent it, or before the session had it
  defp keep_typed_in_gone(socket, uid, typed) do
    fields =
      for {address, value} <- typed, value not in [nil, ""], do: address |> Recovery.typed_field(value, %{}) |> elem(0)

    if fields == [], do: socket, else: offer(socket, %{uid => %{"fields" => fields, "module" => %{}}}, false)
  end

  # Work of this editor's without a place, by block: the form keeps it as a draft, and offers
  # it. `over?`, when that is for what somebody else has done there.
  defp offer(%{assigns: assigns} = socket, left, over?) do
    field = to_string(assigns.block_field)
    edits = for {uid, value} <- left, do: {["blocks", field, uid], value, %{}}
    message = [id: assigns.form_id, event: "late_work", edits: edits, titles: items(socket, left), over?: over?]
    if edits != [], do: send_update(BrandoAdmin.Components.Form, message)
    socket
  end

  # The blocks of a restore. One that its editor was `asked` about goes in the place of
  # what stood there then (`TypedOver.in_place/2`), and stays on offer when that is
  # another by now, or they have typed there themselves.
  defp in_place(edits, nil), do: fn _socket -> Map.keys(edits) end

  defp in_place(edits, asked) do
    edits = Map.new(edits, fn {uid, edit} -> {uid, edit.value} end)

    fn %{assigns: %{block_ops: ops, current_user: user}} = socket ->
      %{asked: edits} = unsettled(%{asked: edits}, ops, user.id)
      socket |> items(edits) |> Map.values() |> TypedOver.in_place(asked)
    end
  end

  # What the form's notice names, by block, of the work in them that stays out
  defp items(%{assigns: %{block_ops: ops, entry_blocks: rows, current_user: user}}, values),
    do: Map.new(TypedOver.in_blocks(values, rows || [], ops, user.id), &{&1.address, &1})

  defp with_item(socket, {%{over: _, uid: uid} = input, [{_address, value, _streams}] = edits}),
    do: {Map.put(input, :item, items(socket, %{uid => value})[uid]), edits}

  defp with_item(_socket, typed), do: typed

  defp tell_unread(socket) do
    BrandoAdmin.Toast.send_to(
      socket.assigns.current_user,
      gettext("Some of what you changed in the blocks while you were away could not be read. Look over your blocks."),
      %{level: :error, type: :notification}
    )
  end

  # Without its session a field takes nothing and stores nothing: nobody would hear
  # of it, and what it shows falls behind. It is inert and says so, and the form saves
  # none of it (`Form`, `"block_session"`). What it has is kept for the next try.
  defp without_session(%{assigns: %{block_field: field}} = socket, reason) do
    Logger.warning("BlockField (#{field}) could not join its edit session: #{inspect(reason)}")
    socket |> tell_closed(true) |> assign(edit_session: :failed, rejoin: held_work(socket, nil))
  end

  # What the field shows, the rows it was built on, what it has seen of the session it
  # was in and has of that, and the ops that one hasn't confirmed: what a rejoin brings,
  # however often it is tried. The form can have other rows for a closed field by then.
  defp held_work(%{assigns: %{block_ops: held, entry_blocks: loaded}}, replica) do
    in_session =
      if replica,
        do: [
          seen: Replica.seen(replica),
          confirmed: replica.confirmed,
          pending: Enum.map(replica.pending, &elem(&1, 1))
        ],
        else: [seen: [], confirmed: held, pending: []]

    [held: held, loaded: loaded || []] ++ in_session
  end

  defp tell_closed(%{assigns: %{closed?: closed?}} = socket, closed?), do: socket

  defp tell_closed(%{assigns: %{form_id: form, block_field: field}} = socket, closed?) do
    send_update(BrandoAdmin.Components.Form, id: form, event: "block_session", field: field, closed?: closed?)
    assign(socket, :closed?, closed?)
  end

  # A field that couldn't join tries again when something is to go in it, or when it
  # is to be saved
  defp open_again(%{assigns: %{edit_session: :failed}} = socket) do
    socket =
      case {connected?(socket), socket.assigns[:rejoin]} do
        {false, _opts} -> socket
        {true, nil} -> join(socket, mounted?: true)
        {true, opts} -> rejoin_with(socket, [mounted?: true] ++ opts)
      end

    with %{} = message <- socket.assigns[:restore_later], %Replica{} <- socket.assigns.edit_session do
      {:ok, socket} = update(message, assign(socket, :restore_later, nil))
      socket
    else
      _ -> socket
    end
  end

  defp open_again(socket), do: socket

  # What a rejoin that failed brings is for the next try
  defp rejoin_with(socket, opts) do
    case join_session(socket, opts) do
      %{assigns: %{edit_session: %Replica{session: session}}} = socket ->
        # Everything a working copy had came along
        if copy?(socket), do: EditSession.seeded(session, socket.assigns.block_field)
        socket

      socket ->
        assign(socket, :rejoin, opts)
    end
  end

  # The roots whose rows the join read again: their forms show the old ones
  defp reread_roots(socket, loaded) do
    old_rows = rows_by_uid(loaded)

    for {uid, row} <- rows_by_uid(socket.assigns.entry_blocks),
        Map.has_key?(old_rows, uid),
        old_rows[uid] != row,
        do: uid
  end

  defp join_options(%{assigns: %{current_user: user} = assigns} = socket),
    do: [user_id: user.id, form: assigns[:named_form], read_only: read_only?(socket), private: copy?(socket)]

  defp copy?(%{assigns: assigns}), do: EditSession.copy?(assigns.private_session)

  # The replica is let go first, so the field never rejoins with what it showed.
  defp leave_session(%{assigns: %{edit_session: %Replica{session: session, monitor: monitor}}} = socket) do
    Process.demonitor(monitor, [:flush])
    Process.delete({:brando_edit_session_monitor, monitor})
    EditSession.leave(session, socket.assigns.block_field)
    assign(socket, :edit_session, nil)
  end

  defp leave_session(socket), do: assign(socket, :edit_session, nil)

  defp adopt_session(socket, ref, info, opts) do
    socket = put_replica(socket, ref, info)

    show_state(socket, Replica.displayed(socket.assigns.edit_session), :all,
      mounted?: Keyword.get(opts, :mounted?, true),
      also: Keyword.get(opts, :also, [])
    )
  end

  defp put_replica(socket, ref, info) do
    monitor = Process.monitor(info.session)
    # The LiveView receives the :DOWN; the hooks route it here by this key.
    Process.put({:brando_edit_session_monitor, monitor}, socket.assigns.id)

    # What this editor held, its unconfirmed ops included, went to the
    # session with the join: nothing is cast again.
    replica = %{Replica.new(ref, info, monitor) | read_only: read_only?(socket)}

    # Sequence numbers start again in a new session: an undo or redo sent to
    # the old one names none of its ops
    socket |> tell_closed(false) |> assign(edit_session: replica, reverts: %{})
  end

  # Following the others, changing nothing: someone who may not change the
  # entry, or a tab that does not edit it (another of the editor's tabs does).
  defp read_only?(socket), do: socket.assigns[:tab_editing?] == false or not may_edit?(socket)

  defp may_edit?(%{assigns: %{entry: entry, current_user: user}}),
    do: Brando.Authorization.Boundary.may_edit?(user, entry)

  # One subscription per LiveView process, however many block fields join.
  defp subscribe_session(ref), do: EditSession.subscribe(ref)

  # Other editors show a joiner the block they are in once its blocks are
  # there (see `BrandoAdmin.LiveView.Form.Hooks`). Blocks need no replay:
  # the session's state already holds them. The entry fields' join is the
  # Form's. A private session has no others.
  defp announce_join(%{assigns: %{private_session: id}} = socket) when is_binary(id), do: socket

  defp announce_join(socket) do
    entry = socket.assigns.entry

    PubSub.broadcast(
      Brando.pubsub(),
      Brando.Tenant.Topic.entry("field_sync", entry.__struct__, entry.id),
      {:editor_joined, %{user_id: socket.assigns.current_user.id, tab: BrandoAdmin.Presence.tab(), part: :blocks}}
    )

    socket
  end

  # In a shared session a new or moved block names its place by the keys of
  # the neighbours it was put between (`Ops.keyed/2`), so it lands there
  # whatever the others did first.
  # A field op carries the revision the editor saw.
  defp keyed(%{assigns: %{edit_session: %Replica{rev: rev}}}, {:set_field, uid, path, value, nil}),
    do: {:set_field, uid, path, value, rev}

  defp keyed(%{assigns: %{edit_session: %Replica{rev: rev}}}, {:set_fields, uid, changes, nil}),
    do: {:set_fields, uid, changes, rev}

  defp keyed(%{assigns: %{edit_session: %Replica{}, block_ops: ops}}, op), do: Ops.keyed(ops, op)
  defp keyed(_socket, op), do: op

  # Whose work this editor's next op is, by the name the session gives it.
  # Without a session the field names it, for the one it joins with it.
  defp next_operation(%{assigns: %{edit_session: %Replica{} = replica}}), do: Replica.next_by(replica)
  defp next_operation(socket), do: own_operation(socket)

  defp own_operation(%{assigns: %{current_user: user} = assigns}),
    do: Authors.operation(user.id, assigns[:named_form], Ecto.UUID.generate())

  # Whose the work of this form is, in a draft
  defp account(%{current_user: user} = assigns), do: {user.id, to_string(assigns[:named_form] || :default)}

  # A change by someone who may not change the entry goes to the session all the
  # same. It refuses it, and the blocks go back to what the others have
  # (`rejected/4`). What is only this editor's view of the entry, a version or a
  # copy they look at and the blocks they collapse, stays with them.
  defp submit_to_session(%{assigns: %{edit_session: %Replica{session: session} = replica}} = socket, op) do
    replica = %{replica | read_only: replica.read_only or demoted?(socket)}
    {replica, seq} = Replica.local(replica, op)

    unless socket.assigns[:submitted?] == true or (replica.read_only and view_only?(op)),
      do: EditSession.submit(session, socket.assigns.block_field, op, seq, socket.assigns[:input_stamp])

    assign(socket, :edit_session, replica)
  end

  defp submit_to_session(socket, _op), do: socket

  # Asked per op: an account demoted with the form open would otherwise keep
  # writing through the flag it joined with, into the next editor's save. Only
  # the stored role, which raises rather than answers when it can't be read: a
  # form recovers from that on reconnect, but would not notice a session that
  # stopped sending. With groups this asks nothing. A new role takes effect when
  # the form is opened again.
  defp demoted?(%{assigns: %{edit_session: %Replica{session: session, read_only: read_only}, current_user: user}}) do
    demoted? = not read_only and Brando.Authorization.Boundary.read_only_account?(user)
    if demoted?, do: EditSession.set_read_only(session, true)
    demoted?
  end

  defp view_only?({:set_field, _uid, path, _value, _rev}), do: List.last(path) == "collapsed" and length(path) < 3
  defp view_only?(op) when elem(op, 0) in [:carry, :replace_state], do: true
  defp view_only?(_op), do: false

  defp session(%{assigns: %{edit_session: %Replica{session: session}}}), do: session
  defp session(_socket), do: nil

  # The session has no rows. What was saved where `now` has a change that
  # `before` hadn't is told from the ones here, before the op that makes it.
  defp tell_saved_parts(socket, %Ops{} = before, %Ops{} = now) do
    changed =
      for {uid, marks} <- now.authors,
          known = Map.get(before.authors, uid, %{}),
          marks != known,
          new = Map.reject(marks, fn {part, _} -> is_map_key(known, part) end),
          new != %{},
          into: %{},
          do: {uid, new}

    session = session(socket)

    if session && changed != %{} do
      parts = Recovery.saved_parts(socket.assigns.entry_blocks || [], changed)
      EditSession.saved_parts(session, socket.assigns.block_field, parts)
    end

    socket
  end

  defp handle_session_message(%{assigns: %{edit_session: %Replica{} = replica}} = socket, %{kind: :op} = message) do
    case Replica.receive_op(replica, message) do
      {:own, confirmed} ->
        typed = Ops.set_in_gone_rows(replica.confirmed, message.op)

        socket
        |> assign(:edit_session, confirmed)
        |> keep_typed_in_gone(List.first(Ops.op_uids(message.op)), typed)
        |> settle_gone(message.by)

      {:remote, replica, displayed} ->
        typed_here? = own_text?(socket, message)
        before = socket
        if typed_here?, do: tell_saved_parts(socket, before.assigns.block_ops, displayed)

        socket =
          socket
          |> assign(:edit_session, replica)
          |> show_state(displayed, hint_uids(message.op, socket.assigns.block_ops), op: message.op)
          |> forget_undo(message.op, :remote)
          |> settle_gone(message.by)
          |> tell_deleted(message, before)

        if typed_here?, do: typed_over_again(socket), else: socket

      :stale ->
        socket

      :resync ->
        resync_session(socket)
    end
  end

  # Typing that came a second time: the session had it
  defp handle_session_message(%{assigns: %{edit_session: %Replica{} = replica}} = socket, %{reason: :taken} = message) do
    case Replica.receive_rejected(replica, message) do
      {replica, displayed, _op} -> socket |> assign(:edit_session, replica) |> show_state(displayed, :all)
      :stale -> socket
    end
  end

  defp handle_session_message(%{assigns: %{edit_session: %Replica{} = replica}} = socket, %{kind: :rejected} = message) do
    case Replica.receive_rejected(replica, message) do
      {replica, displayed, op} ->
        {direction, reverts} = Map.pop(socket.assigns.reverts, message.seq)

        socket
        |> assign(edit_session: replica, reverts: reverts)
        |> show_state(displayed, :all)
        |> out_of_bin(op)
        |> rejected(direction, op, message.reason)

      :stale ->
        socket
    end
  end

  defp handle_session_message(%{assigns: %{edit_session: %Replica{} = replica}} = socket, %{kind: :rebase} = message) do
    if Replica.newer?(replica, message) do
      apply_rebase(socket, replica, message)
    else
      socket
    end
  end

  defp handle_session_message(socket, _message), do: socket

  # A colleague has deleted a block
  defp tell_deleted(%{assigns: %{current_user: %{id: me}}} = socket, %{op: {:delete, uid}, by: by}, before) do
    if Ops.known?(before.assigns.block_ops, uid) and by[:author_id] != me,
      do: tell_out(socket, uid, before, by[:author_id]),
      else: socket
  end

  defp tell_deleted(socket, _message, _before), do: socket

  # The entry was written without blocks that it had `before`, `by` somebody who was here
  # where that is known
  defp tell_gone(socket, before, by \\ nil)

  defp tell_gone(%{assigns: %{edit_session: %Replica{}, block_ops: now, current_user: %{id: me}}} = socket, before, by) do
    for [uid | _in_it] <- Ops.gone_blocks(before.assigns.block_ops, now), reduce: socket do
      socket -> tell_out(socket, uid, before, if(by != me, do: by))
    end
  end

  defp tell_gone(socket, _before, _by), do: socket

  # An editor who was in the block `uid` that is gone, or has written in it since it was saved,
  # is told (`DraftRecovery`), and can put it back as they had it (`"put_back"`). Not in a
  # translation, which has the blocks its source has, nor beside one that is there by its name:
  # what they wrote is there to copy. In a working copy they are alone, and what is done to the
  # entry takes nothing of theirs: it is put back there and then.
  defp tell_out(%{assigns: assigns} = socket, uid, before, by) do
    block = gone_block(socket, uid, before)
    in? = left_with?(socket, block.uids) or assigns.focus[:target] in block.uids

    if block.more? or (in? and not in_its_place?(assigns.block_ops, block)),
      do: tell_of(socket, block, before, by),
      else: socket
  end

  defp tell_of(%{assigns: assigns} = socket, %{uids: [uid | _] = uids, work: work} = block, before, by) do
    told = Map.merge(%{field: assigns.block_field, uids: uids, by: by, text?: work != []}, to_copy_from(socket, block))

    cond do
      copy?(socket) and assigns.tab_editing? != false ->
        if block.more?, do: put_back_now(socket, uid, before), else: socket

      told[:state] == :saved ->
        say_deleted(socket, told)
        put_gone(socket, without_was(block))

      true ->
        # Where nothing is stored the form shows what they have written, for them to copy
        if is_nil(SharedText.header(socket)), do: offer(before, elem(values_of(before, work), 0), false)
        say_deleted(socket, told)
        # The session hasn't what was on its way as the block went
        if session = session(socket), do: EditSession.gone(session, assigns.block_field, work)
        put_gone(socket, Map.put(block, :told, told))
    end
  end

  # Where it can't be put back
  defp to_copy_from(%{assigns: %{source_locked: true}}, _block), do: %{by: nil, state: :saved, source?: true}

  defp to_copy_from(%{assigns: %{block_ops: now}}, block),
    do: if(in_its_place?(now, block), do: %{state: :saved}, else: %{})

  defp put_back_now(socket, uid, before) do
    case put_back(socket, put_again(socket, before, uid)) do
      {:ok, socket, _uid} -> socket
      _ -> socket
    end
  end

  # What went with the block `uid`, and what of this editor's. When it went before, and was there
  # again without what they had in it, they have that still, and what it is put back with when
  # there is no `more?` of theirs: the field as it `was` on its `rows`. `stood` has whose each
  # part of it was as the session had it.
  defp gone_block(%{assigns: %{block_ops: now} = assigns}, uid, %{assigns: %{block_ops: was}} = before) do
    # Some of it can be somewhere else now
    uids = Enum.reject([uid | Ops.descendants(was, uid)], &Ops.known?(now, &1))
    work = own_work(before, uids, now)
    earlier = Enum.find(assigns.deleted_here, %{work: []}, &(hd(&1.uids) == uid and not is_map_key(&1, :answered?)))
    name = Ops.name(was, uid)
    # Others can have its name (`restored_blocks/3`)
    beside = for other <- Ops.called(was, name), other != name, was.statuses[other] == :persisted, do: other

    %{was: was, rows: before.assigns.entry_blocks || [], stood: stood(before, uids)}
    |> Map.merge(if(work == [], do: Map.take(earlier, [:was, :rows, :stood]), else: %{}))
    |> Map.merge(%{uids: uids, name: name, beside: beside, work: work ++ earlier.work, more?: work != []})
  end

  defp stood(%{assigns: %{edit_session: %Replica{confirmed: ops}}}, uids), do: Map.new(uids, &{&1, Ops.marks(ops, &1)})
  defp stood(%{assigns: %{block_ops: ops}}, uids), do: Map.new(uids, &{&1, Ops.marks(ops, &1)})

  defp without_was(block), do: Map.drop(block, [:was, :rows, :stood, :told])
  defp as_it_was(socket, %{was: was, rows: rows}), do: assign(socket, block_ops: was, entry_blocks: rows)

  # What the block `uid` went with, when it is gone and can be put back
  defp asked_about(%{assigns: %{block_ops: ops, deleted_here: deleted}}, uid),
    do: if(not Ops.known?(ops, uid), do: Enum.find(deleted, &(uid in &1.uids and is_map_key(&1, :was))))

  # Whether it is there itself, or has been put back
  defp in_its_place?(now, %{name: name, beside: beside}), do: Ops.called(now, name) -- beside != []

  defp put_gone(socket, %{uids: [uid | _]} = block),
    do: update(socket, :deleted_here, fn earlier -> [block | Enum.reject(earlier, &(hd(&1.uids) == uid))] end)

  # What this editor had in the blocks `uids`, unsaved, and `now` lacks
  defp own_work(%{assigns: %{block_ops: was, entry_blocks: rows, current_user: %{id: me}}} = before, uids, now) do
    authors = Map.new(uids, &{&1, Ops.marks(was, &1)})
    work = GoneWork.new(was, authors, Recovery.saved_parts(rows || [], authors), {:only, me})
    lacking(before, work, now, nil)
  end

  # Nothing, when all that is left is as it was saved
  defp lacking(socket, work, now, by) do
    work = Enum.flat_map(work, &GoneWork.lacking(&1, now, by))
    if edits_of(socket, work) == %{}, do: [], else: work
  end

  defp edits_of(%{assigns: %{block_field: field, current_user: %{id: me}}}, work) do
    for {{^me, _form}, edits} <- Recovery.work(field, %Ops{}, %Ops{}, %{}, gone: work),
        {[_, _, uid], edit} <- edits,
        into: %{},
        do: {uid, edit}
  end

  # As a draft has it, and whether that is all: the rest comes when some of it can't be read
  defp values_of(socket, work) do
    read = &Settlement.attempt("work in a block that is gone", nil, fn -> elem(&1.read.(), 0) end)
    edits = edits_of(socket, work)
    Settlement.complete(fn -> for {uid, edit} <- edits, value = read.(edit), into: %{}, do: {uid, value} end)
  end

  # There is nothing more to ask of a block when the session has in it what this editor had
  # (`GoneWork`), whoever brought that back, and however, now that `by` has done something. For
  # one they were only in, it is enough that it is there. On other `rows?` than before it can be
  # saved there, which no operation tells.
  defp settle_gone(socket, by, rows? \\ false)

  defp settle_gone(%{assigns: %{deleted_here: [_ | _], edit_session: %Replica{confirmed: now}}} = socket, by, rows?) do
    for %{work: had} = block <- socket.assigns.deleted_here, reduce: socket do
      socket ->
        work = lacking(socket, had, now, by)
        work = if rows? and saved?(socket, work, now), do: [], else: work
        settle_block(socket, block, work, now)
    end
  end

  defp settle_gone(socket, _by, _rows?), do: socket

  defp settle_block(socket, %{uids: [uid | _], work: had} = block, work, now) do
    there? = in_its_place?(now, block)

    cond do
      work == [] and (there? or had != []) -> over(socket, uid)
      there? and not Ops.known?(now, uid) -> socket |> put_work(uid, work) |> to_copy(uid)
      untouched?(block, work, now) -> socket |> put_work(uid, work) |> write_in_it(uid, work, unasked: true)
      true -> put_work(socket, uid, work)
    end
  end

  # Whether the block is there as it went, and lacks only what came late for it (`take_in_gone/2`):
  # that was typed in the same text, and nobody has done anything to it since
  defp untouched?(%{uids: [uid | _], stood: stood}, [_ | _] = work, now) do
    same? = fn {uid, marks} -> Enum.all?(Map.keys(marks), &(Ops.marks(now, uid)[&1] == stood[uid][&1])) end
    Ops.known?(now, uid) and Enum.all?(work, &(&1.state.row_bins == %{} and Enum.all?(&1.state.authors, same?)))
  end

  defp untouched?(_block, _work, _now), do: false

  defp saved?(%{assigns: %{entry_blocks: rows} = assigns} = socket, work, now) do
    there? = Enum.any?(work, fn %{state: %{authors: authors}} -> Enum.any?(Map.keys(authors), &Ops.known?(now, &1)) end)
    {values, whole?} = if there?, do: values_of(socket, work), else: {%{}, false}
    whole? and Recovery.left_of(values, rows || [], now, account(assigns)) == %{}
  end

  defp put_work(socket, uid, work), do: change_gone(socket, uid, &%{&1 | work: work})

  defp change_gone(socket, uid, change) do
    update(
      socket,
      :deleted_here,
      &Enum.map(&1, fn block -> if hd(block.uids) == uid, do: change.(block), else: block end)
    )
  end

  defp over(%{assigns: %{deleted_here: deleted, block_field: field}} = socket, uid) do
    {over, deleted} = Enum.split_with(deleted, &(hd(&1.uids) == uid))
    for %{uids: uids} <- over, do: say_deleted(socket, {:over, field, uids})
    assign(socket, :deleted_here, deleted)
  end

  # It can't be put back: what was written in it is there to copy
  defp to_copy(socket, uid) do
    change_gone(socket, uid, fn block ->
      if is_map_key(block, :was), do: say_deleted(socket, {:saved, uid})
      without_was(block)
    end)
  end

  # The block that went: by its own rows, once those are saved away as a new one, or as it is
  # when it is there again without what this editor had in it
  defp there_again(%{assigns: %{block_ops: now}} = socket, %{uids: [uid | _], work: work} = block) do
    cond do
      if(work == [], do: in_its_place?(now, block), else: lacking(socket, work, now, nil) == []) -> nil
      Ops.known?(now, uid) -> if(read_only?(socket), do: {:error, :read_only}, else: {:ok, socket, uid})
      not is_map_key(block, :was) -> nil
      saved_block(socket, uid) -> put_back(socket, {:restore, Ops.bin_snapshot(block.was, uid)})
      true -> put_back(socket, socket |> put_again(as_it_was(socket, block), uid) |> by_somebody(next_operation(socket)))
    end
  end

  # One that nobody had done anything in is theirs who put it back
  defp by_somebody(op, operation) do
    last = tuple_size(op) - 1
    nobodys? = &match?(%{inserted: [%{author_id: nil}]}, &1)

    authors =
      Map.new(elem(op, last), fn {uid, marks} ->
        {uid, if(nobodys?.(marks), do: %{marks | inserted: [operation]}, else: marks)}
      end)

    put_elem(op, last, authors)
  end

  # What this editor had in the block goes in it as from a draft
  defp put_in_it(%{assigns: %{block_ops: now}} = socket, %{uids: [uid | _], work: work}) do
    work = if Ops.known?(now, uid), do: lacking(socket, work, now, nil), else: []
    if work == [], do: socket, else: write_in_it(socket, uid, work, [])
  end

  # `unasked`, what somebody has changed stays, and there is still something to ask
  defp write_in_it(socket, uid, work, opts) do
    {values, whole?} = values_of(socket, work)

    {socket, left} =
      write_late(socket, &make_again/2, fn
        _socket, :aside -> {[], values}
        %{assigns: %{block_ops: now}} = socket, _ -> parts_again(socket, values, now, opts)
      end)

    if session = session(socket),
      do: EditSession.forget_gone(session, socket.assigns.block_field, Map.keys(values) -- Map.keys(left))

    cond do
      whole? and left == %{} -> over(socket, uid)
      opts[:unasked] -> socket
      true -> to_copy(socket, uid)
    end
  end

  # What comes late for a block that its editor is asked about belongs to that: it is written
  # in the block as it was, and comes back with it
  defp take_in_gone(socket, %{uid: uid} = input) do
    with %{} = block <- asked_about(socket, uid),
         {ops, :ok} <- socket |> as_it_was(block) |> placed_input(input, :gone) do
      {go_on_in_gone(socket, block, ops), :ok}
    else
      {[], rest} -> {socket, rest}
      _ -> {socket, :gone}
    end
  end

  defp go_on_in_gone(%{assigns: assigns} = socket, %{uids: [uid | _], rows: rows, told: told} = block, ops) do
    by = own_operation(socket)
    was = Enum.reduce(ops, block.was, &elem(Ops.apply_op(&2, &1, by), 1))
    late = Ops.authors_by(was, by)
    late = GoneWork.new(was, late, Recovery.saved_parts(rows, late), {:only, assigns.current_user.id})
    work = lacking(socket, late ++ GoneWork.without(block.work, late), assigns.block_ops, nil)
    told = %{told | text?: work != []}
    if told != block.told, do: say_deleted(socket, told)
    if session = session(socket), do: EditSession.gone(session, assigns.block_field, work)
    change_gone(socket, uid, &%{&1 | was: was, work: work, told: told})
  end

  defp say_deleted(%{assigns: %{form_id: id}}, deleted),
    do: send_update(BrandoAdmin.Components.Form, id: id, event: "block_deleted", deleted: deleted)

  # Whether this editor was in one of them. The element that had the focus is gone with it,
  # and says nothing: it is told here that they aren't any more.
  defp left_with?(%{assigns: %{local_block: uid}}, uids) do
    in? = uid != nil and uid in uids
    if in?, do: send(self(), :clear_block_focus)
    in?
  end

  # Text goes to the session from the input's own binding, also when nobody else is
  # there, and comes here as any op does. Its author has the rows it was typed over,
  # and may have been asked about what it is typed over (`typed_over_again/1`).
  defp own_text?(%{assigns: %{current_user: %{id: id}}}, message),
    do: match?(%{origin: :text, by: {:merged, %{author_id: ^id}}}, message)

  # The new entry this page still shows has been saved: by the process its page
  # had before a lost connection, which the server hadn't noticed was gone. There
  # is no entry here to read the rows of. The page goes on in the one there is.
  defp apply_rebase(%{assigns: %{entry: %{id: nil}}} = socket, _replica, %{base: %Ops{order: [_ | _]}}) do
    send_update(BrandoAdmin.Components.Form, id: socket.assigns.form_id, event: "created")
    socket
  end

  # Someone saved, or the entry was written outside the editor: the session
  # moved onto new rows. Read them unless they are the ones already here,
  # then show the session's state on top of them.
  defp apply_rebase(before, replica, message) do
    old_rows = rows_by_uid(before.assigns.entry_blocks)

    # The rows were written (by another editor's save, or outside the
    # editor): read them, as their content can change while their ids and
    # order stay. A join that only carried work onto the state wrote none;
    # one that moved the session onto rows a joiner read again
    # (`:rows_read`) may have changed only rows, which the signature does
    # not show.
    socket =
      if message.reason == :joined and
           Ops.signature(message.base) == Ops.signature(Ops.from_entry_blocks(before.assigns.entry_blocks || [])),
         do: before,
         else: reload_entry_blocks(before)

    new_rows = rows_by_uid(socket.assigns.entry_blocks)
    rewritten = for {uid, row} <- new_rows, Map.has_key?(old_rows, uid), old_rows[uid] != row, do: uid
    {replica, displayed} = Replica.reset(replica, message)

    socket
    |> assign(:edit_session, replica)
    |> assign(:session_base, message.base)
    |> clear_undo()
    |> show_state(displayed, :all, also: rewritten, base: message.base)
    |> settle_gone(nil, true)
    |> tell_gone(before, message[:by])
  end

  defp rows_by_uid(entry_blocks), do: Map.new(entry_blocks || [], &{&1.block.uid, &1})

  # The op that puts the block `uid` back once its rows are saved away, as it was `before`. It
  # is a new block then: a revision can link the stored one again, which goes on holding its
  # name (`Brando.Content.Blocks.list_orphaned_blocks/0`), and its refs theirs. The session takes
  # one of those that are put back (`Ops.puts_back/1`). It holds the work of those whose work it
  # is, not of the editor who puts it back.
  defp put_again(%{assigns: %{edit_session: %Replica{epoch: epoch, rev: rev}, block_ops: now}} = socket, before, uid) do
    %{block_ops: %{parents: parents, keys: keys, statuses: statuses} = was} = before.assigns
    at = {:key, keys[uid]}
    # One that was never saved keeps its own
    new = &if(statuses[&1] == :inserted, do: &1, else: uid_in_copy(socket, "#{epoch}:#{rev}:#{&1}"))

    if parent = parents[uid] do
      {:ok, child} = build_child_changeset(before, uid)
      block = child |> Ops.snapshot() |> strip_row_ids() |> left_of(was, now, copy?(socket))
      {:insert_child, parent, new.(uid), at, as_new_block(block, new), authors_again(was, uid, block, new)}
    else
      %{"block" => block} = params = before |> root_changeset(was, uid) |> Ops.snapshot() |> strip_row_ids()
      block = left_of(block, was, now, copy?(socket))
      authors = was |> authors_again(uid, block, new) |> Map.update!(new.(uid), &Authors.from_entry_block/1)
      {:insert, new.(uid), at, %{params | "block" => as_new_block(block, new)}, authors}
    end
  end

  # Without the blocks of it that are somewhere else now. Nor does a working copy go on with
  # what nobody has touched in it: that is as the entry has it. Each says which one it is, for
  # when it has another uid: one that was written past the changeset can lack a sync uid.
  defp left_of(%{"uid" => uid} = block, was, now, copy?) do
    children = List.wrap(block["children"])
    touched? = &Enum.any?([&1 | Ops.descendants(was, &1)], fn uid -> own?(was, uid) end)
    put_here? = &(Map.take(Ops.marks(was, &1), [:inserted, :place]) != %{})
    whole? = not copy? or own?(was, uid) or Enum.any?(children, &put_here?.(&1["uid"]))

    children =
      for %{"uid" => uid} = child <- children,
          not Ops.known?(now, uid) and (whole? or touched?.(uid)),
          do: left_of(child, was, now, copy? and not whole?)

    Map.merge(block, %{"children" => children, "sync_uid" => block["sync_uid"] || uid})
  end

  defp own?(was, uid), do: was |> Ops.marks(uid) |> Authors.accounts() |> MapSet.size() > 0

  defp authors_again(was, uid, block, new) do
    for {uid, marks} <- Ops.copied_authors(was, uid, block), into: %{} do
      step = fn
        {"refs", {"uid", ref}} -> {"refs", {"uid", if(new.(uid) == uid, do: ref, else: new.(ref))}}
        step -> step
      end

      {new.(uid), Authors.rename(marks, step)}
    end
  end

  # A block brought back as new owns none of the old rows.
  @row_keys ~w(id entry_id block_id parent_id)
  defp strip_row_ids(%{} = params) when not is_struct(params),
    do: params |> Map.drop(@row_keys) |> Map.new(fn {key, value} -> {key, strip_row_ids(value)} end)

  defp strip_row_ids(list) when is_list(list), do: Enum.map(list, &strip_row_ids/1)
  defp strip_row_ids(value), do: value

  # A block whose deletion was refused is there again: there is none to undo
  defp out_of_bin(socket, {:delete, uid}) do
    if Ops.known?(socket.assigns.block_ops, uid),
      do: update(socket, :block_bin, fn bin -> Enum.reject(bin, &(hd(&1.uids) == uid)) end),
      else: socket
  end

  defp out_of_bin(socket, _op), do: socket

  # An undo or redo (`direction`) another editor's op got to first
  defp rejected(socket, direction, _op, :conflict) when direction != nil, do: refuse_revert(socket, direction)
  defp rejected(socket, direction, _op, {:unknown_uid, _}) when direction != nil, do: refuse_revert(socket, direction)

  # This editor's restore of a deleted block, which went back on screen at
  # once: it goes back in the bin, as when it fails here (`keep_in_bin/3`).
  # Nothing older depended on it, so the history stays. One that somebody else
  # has put back at the same moment is there.
  defp rejected(socket, _direction, op, {:duplicate_uid, _}) when elem(op, 0) in [:restore, :insert, :insert_child],
    do: socket

  defp rejected(socket, _direction, {:restore, snapshot}, reason), do: keep_in_bin(socket, snapshot, reason)

  # A tab that lost the editing to another of the editor's tabs says so itself
  defp rejected(%{assigns: %{tab_editing?: false}} = socket, _direction, _op, :read_only), do: drop_history(socket)

  defp rejected(socket, _direction, op, reason), do: socket |> drop_history() |> report_rejection(op, reason)

  # Nothing has taken what was typed in a block that is gone. The page has it until it hears
  # that it is stored, which a later message can say of this push: it is asked here and now,
  # not by way of the form. It sends all that it has again, and its editor is offered this.
  #
  # Once for a block: the page hears of its removal first, and nobody types in it after that.
  defp ask_for_typing(socket, uid) do
    asked = socket.assigns[:typed_in_gone] || []

    if uid in asked,
      do: socket,
      else:
        socket
        |> assign(:typed_in_gone, [uid | asked])
        |> push_event("b:recovery", %{id: socket.assigns.form_id, release: true})
  end

  # An op turned away because another editor removed its block.
  defp report_rejection(socket, op, {:unknown_uid, _uid})
       when elem(op, 0) in [:update, :set_field, :set_fields, :insert_child, :move_to_parent, :reorder_children] do
    typed? = elem(op, 0) in [:update, :set_field, :set_fields]
    # The notice says so, and has what they typed (`take_in_gone/2`)
    said? = typed? and asked_about(socket, elem(op, 1)) != nil
    if not said?, do: send(self(), {:toast, gettext("Another editor removed the block you were changing.")})
    if typed?, do: ask_for_typing(socket, elem(op, 1)), else: socket
  end

  # Typing in a block is refused as often as it is sent, and told of once
  defp report_rejection(socket, op, :read_only) when op != nil do
    uids = Ops.op_uids(op)

    if uids == [] or uids != socket.assigns[:refused],
      do:
        BrandoAdmin.Toast.send_to(socket.assigns.current_user, gettext("You do not have permission for this action."), %{
          level: :error,
          type: :notification
        })

    assign(socket, :refused, uids)
  end

  defp report_rejection(socket, _op, _reason), do: socket

  # A revision went missing, or a broadcast op did not apply: take the
  # session's state as it is.
  defp resync_session(%{assigns: %{edit_session: %Replica{session: session} = replica}} = socket) do
    case EditSession.fetch(session, socket.assigns.block_field) do
      {:ok, info} ->
        {replica, displayed} = Replica.reset(replica, info)

        socket
        |> assign(:edit_session, replica)
        |> show_state(displayed, :all)
        |> settle_gone(nil, true)

      {:error, _} ->
        rejoin_session(socket)
    end
  end

  # The session died. Join a new one: the first replica back seeds it with
  # its own state, the others take that state and bring their own editor's
  # work. What one holds of the others' is older than theirs by then. Recovery
  # copies stay the safety net if every editor went away too.
  defp rejoin_session(%{assigns: %{edit_session: %Replica{} = replica}} = socket) do
    Process.delete({:brando_edit_session_monitor, replica.monitor})

    socket |> assign(:edit_session, nil) |> rejoin_with(held_work(socket, replica))
  end

  defp rejoin_session(socket), do: socket

  defp session_ops(%{assigns: %{edit_session: %Replica{session: session}}} = socket) do
    case EditSession.fetch(session, socket.assigns.block_field) do
      {:ok, %{state: %Ops{} = state}} -> state
      _ -> socket.assigns.block_ops
    end
  end

  defp session_ops(socket), do: socket.assigns.block_ops

  # What a save collects, for the Form to tell what it stored of it
  # (`Settlement.after_save/3`), and the pending version that is beneath it. A
  # guard puts back what this account may not write (`Brando.Content.RefGuard`),
  # and somebody else may have changed it.
  defp collected(socket, %Ops{} = ops, identities) do
    changed =
      ops.authors |> Map.keys() |> Enum.filter(&Ops.known?(ops, &1)) |> Enum.map(&Ops.root_of(ops, &1)) |> Enum.uniq()

    unguarded =
      if changed != [] and not Brando.Authorization.Boundary.superuser?(socket.assigns.current_user),
        do: Enum.map(changed, &root_changeset(socket, ops, &1, identities, :system))

    %{ops: ops, unguarded: unguarded, version: socket.assigns[:save_version]}
  end

  defp save_tag?({:save, _}), do: true
  defp save_tag?(tag), do: tag == :save

  defp session_ops_for(socket, {:save, _}), do: session_ops_for(socket, :save)

  defp session_ops_for(%{assigns: %{edit_session: %Replica{session: session}}} = socket, :save) do
    case EditSession.fetch(session, socket.assigns.block_field, purpose: :save) do
      {:ok, %{state: %Ops{} = state, rev: rev, version: version}} ->
        {state, assign(socket, save_rev: rev, save_version: version, rows_before: socket.assigns.entry_blocks)}

      _ ->
        {socket.assigns.block_ops, assign(socket, save_rev: nil, save_version: nil)}
    end
  end

  defp session_ops_for(socket, _tag), do: {session_ops(socket), socket}

  defp tag_name({kind, _}) when is_atom(kind), do: Atom.to_string(kind)
  defp tag_name(tag) when is_atom(tag), do: Atom.to_string(tag)
  defp tag_name(_tag), do: nil

  # After a save: hand the session the saved rows. It replays the ops that
  # arrived while the save ran and tells the other replicas.
  # `left` is what the save did not store (`Settlement`).
  defp rebase_session(%{assigns: %{edit_session: %Replica{session: session} = replica}} = socket, left) do
    mode = if socket.assigns[:save_rev], do: :own_save, else: :carry

    case EditSession.rebase(session, socket.assigns.block_field, saved_ground(socket), mode, left: left) do
      {:ok, info} ->
        {replica, displayed} = Replica.reset(replica, info)
        {:ok, assign(socket, edit_session: replica, save_rev: nil, left_out: info[:left_out] || []), displayed}

      {:error, _} ->
        :no_session
    end
  end

  # A field whose join failed: the saved rows are the newest, so join and carry
  # the others' work onto them.
  defp rebase_session(%{assigns: %{edit_session: :failed}} = socket, _left) do
    if connected?(socket), do: rejoined(join_session(socket, rebase: true, mounted?: false)), else: :no_session
  end

  defp rebase_session(_socket, _left), do: :no_session

  # The rows the form has read after its save. An editor on the website reads them again,
  # as others can have the pending version there.
  defp saved_ground(%{assigns: %{edit_session: %Replica{ref: ref}, source_locked: locked?} = assigns} = socket) do
    with true <- locked? and not version?(socket),
         {:ok, ground} <- read_ground(socket, ref),
         do: ground,
         else: (_ -> ground(socket, assigns.entry_blocks || []))
  end

  defp rejoined(%{assigns: %{edit_session: %Replica{} = replica}} = socket), do: {:ok, socket, Replica.displayed(replica)}
  defp rejoined(_socket), do: :no_session

  # Show `new` where the editor showed `socket.assigns.block_ops`: seed forms
  # for roots that appeared, none for roots that went, and a refresh for
  # roots whose subtree changed. `hint` narrows which roots to compare.
  #
  # `mounted?: false` when the blocks have not mounted yet (the connected
  # mount): their seed forms are all they need.
  defp show_state(socket, %Ops{} = new, hint, opts \\ []) do
    old = socket.assigns.block_ops
    also = Keyword.get(opts, :also, [])

    if new == old and also == [] do
      socket
    else
      added = new.order -- old.order
      removed = old.order -- new.order

      base =
        Keyword.get_lazy(opts, :base, fn ->
          socket.assigns[:session_base] || Ops.from_entry_blocks(socket.assigns.entry_blocks || [])
        end)

      changed = Enum.uniq(Ops.changed_roots(old, new, hint) ++ roots_with(also, base, new))
      mounted? = Keyword.get(opts, :mounted?, true)
      seeds = socket.assigns.seed_forms

      seeds =
        if mounted?,
          do: seeds |> Map.drop(added ++ removed) |> with_seeds(socket, new, added),
          else: with_first_seeds(seeds, socket, new, changed)

      socket =
        socket
        |> assign(:seed_forms, seeds)
        |> assign_ops(new)
        |> blocks_changed(not Ops.pristine?(new, base))

      if mounted? do
        socket
        |> assign(:remote_preview_dirty?, true)
        |> update(:remote_shown, &(&1 || old))
        |> then(&hold_back(&1, &1.assigns.remote_shown))
        |> queue_refresh(refresh_targets(changed, opts[:op]))
      else
        socket
      end
    end
  end

  # Where the roots `uids` of the rows are now, and what those have in them, which can be in
  # another block
  defp roots_with(uids, base, ops),
    do: for(root <- uids, uid <- [root | Ops.descendants(base, root)], Ops.known?(ops, uid), do: Ops.root_of(ops, uid))

  defp with_seeds(seeds, socket, ops, uids),
    do: for(uid <- uids, not is_map_key(seeds, uid), into: seeds, do: {uid, materialized_form(socket, ops, uid)})

  # Those an entry opens with, and no others
  defp with_first_seeds(seeds, socket, ops, changed) do
    first = opening(socket, ops)
    seeds |> Map.take(first -- changed) |> with_seeds(socket, ops, first)
  end

  # The uids an op names, to narrow `Ops.changed_roots/3`. Ops that move or
  # remove blocks compare every root. A child moved to another parent
  # (`move_child`) changes the root it left too, which `shown` still has it
  # under.
  defp hint_uids({:move_to_parent, uid, parent_uid, _at}, %Ops{} = shown),
    do: Enum.uniq([parent_uid | List.wrap(shown.parents[uid])])

  defp hint_uids(op, _shown), do: hint_uids(op)

  defp hint_uids({:insert_child, parent_uid, _uid, _at, _params}), do: [parent_uid]
  defp hint_uids({:update, uid, _params}), do: [uid]
  defp hint_uids({:set_field, uid, _path, _value, _rev}), do: [uid]
  defp hint_uids({:set_fields, uid, _changes, _rev}), do: [uid]
  defp hint_uids({:reorder_children, parent_uid, _uids}), do: [parent_uid]
  defp hint_uids({:move, _uid, _at}), do: []
  defp hint_uids({:move, _uid, _to, _from}), do: []
  defp hint_uids({:reorder_children, parent_uid, _uids, _expected}), do: [parent_uid]
  defp hint_uids({:reorder, _uids}), do: []
  defp hint_uids(_op), do: :all

  # A field op only touches the named block, even when it has children.
  # Keep this distinct from a structural refresh of the very same root.
  defp refresh_targets([_root], op) when elem(op, 0) in [:set_field, :set_fields], do: [{:field, elem(op, 1)}]

  defp refresh_targets(roots, _op), do: roots

  defp target_uid({:field, uid}), do: uid
  defp target_uid(root), do: root

  defp queue_refresh(socket, targets) do
    socket = update(socket, :remote_refresh, &MapSet.union(&1, MapSet.new(targets)))

    if socket.assigns.remote_refresh_scheduled? do
      socket
    else
      send_update_after(__MODULE__, [id: socket.assigns.id, event: "flush_remote_refresh"], remote_refresh_ms())
      assign(socket, :remote_refresh_scheduled?, true)
    end
  end

  # Brando's own tests refresh sooner (`:remote_refresh_ms`), compiled in
  # only where `config :brando, :form_load_gate?, true`.
  if Application.compile_env(:brando, :form_load_gate?, false) do
    defp remote_refresh_ms, do: Brando.RuntimeConfig.get_or(:remote_refresh_ms, 120)
  else
    defp remote_refresh_ms, do: 120
  end

  # A root in use is refreshed as well — two editors can work in one block —
  # without re-booting the widget that has the focus (its input is the
  # editor's while they type). It is noted, to be shown once more when the
  # editor leaves the field.
  defp flush_remote_refresh(socket) do
    ops = socket.assigns.block_ops

    targets =
      socket.assigns.remote_refresh
      |> Enum.filter(&Ops.known?(ops, target_uid(&1)))
      |> Enum.group_by(&Ops.root_of(ops, target_uid(&1)))

    focus = socket.assigns.local_focus
    {in_use, others} = Enum.split_with(Map.keys(targets), &(&1 == focus))

    socket
    |> assign(:remote_refresh, MapSet.new())
    |> update(:deferred_roots, &Map.merge(&1, Map.take(targets, in_use), fn _, old, new -> Enum.uniq(old ++ new) end))
    |> release_moved_away()
    |> refresh_roots(others, true, targets)
    |> refresh_roots(in_use, :skip_focused, targets)
    |> refresh_preview_after_remote()
  end

  # The roots are refreshed one update at a time, so a child another
  # editor put under another parent would show in both in between: the
  # parent it was shown under lets go of it first. Shown twice in one
  # render, its components reach the new place as markers for elements the
  # browser has only in the old one, and show as empty boxes.
  defp release_moved_away(%{assigns: %{remote_shown: %Ops{} = shown}} = socket) do
    release_leaving(shown, socket.assigns.block_ops)
    assign(socket, :remote_shown, nil)
  end

  defp release_moved_away(socket), do: socket

  # Other editors' changes reach the live preview once per flush, and only
  # while it is open.
  defp refresh_preview_after_remote(%{assigns: %{remote_preview_dirty?: true}} = socket) do
    socket = assign(socket, :remote_preview_dirty?, false)
    if socket.assigns.live_preview_active?, do: refresh_live_preview(socket), else: socket
  end

  defp refresh_preview_after_remote(socket), do: socket

  # `:force` renders the root even when the store holds what was rendered
  # last: the input the editor just left kept their own value while they
  # typed, and only a render puts the session's value into it.
  defp refresh_roots(socket, roots, remount \\ true, targets \\ %{}) do
    roots
    |> Enum.filter(&drawn?(socket, &1))
    |> Enum.reduce(socket, &replace_root_from_store(&2, &1, remount, Map.get(targets, &1, [&1])))
  end

  # An edit made in the form a block had before the one it has now (`number_forms/2`)
  defp former_form?(socket, op, number) when elem(op, 0) in [:set_field, :set_fields, :update] do
    latest = socket.assigns.form_numbers[elem(op, 1)]
    latest != nil and number < latest
  end

  defp former_form?(_socket, _op, _number), do: false

  # The block's own form has something else than the store after an event: what its page
  # was behind in, an edit that isn't in the form it has now, or a row somebody has taken
  # out. So has the live preview, which the block has sent.
  defp show_again(socket, uid) do
    if Ops.known?(socket.assigns.block_ops, uid),
      do: socket |> assign(:remote_preview_dirty?, true) |> queue_refresh([{:field, uid}]),
      else: socket
  end

  # A root's form built from the store. The params it was cast from are
  # dropped: a form reads a field from `params` before `data`, so a mounted
  # block would otherwise take its untouched children as raw param maps
  # (`block[:children].value`) instead of the rows.
  defp materialized_form(socket, %Ops{} = ops, root_uid) do
    # A moved child mounts with the identity a save would write.
    socket
    |> root_changeset(ops, root_uid, BlockIdentity.index(socket.assigns.entry_blocks))
    |> as_shown(socket, refused_in?(socket, ops, root_uid))
    |> to_form(as: "entry_block", id: "entry_block_form-#{root_uid}")
  end

  # What a form is made of. Without params: they say what the changes do, and a
  # block casts the forms of the blocks in it once more, over them. With `errors?`
  # the fields that are refused keep theirs: an error shows in a form with an
  # action, at an input that has been used, one there are params for.
  defp as_shown(changeset, socket, errors?) do
    shown = map_changesets(changeset, &%{&1 | params: if(errors?, do: invalid_params(&1))})
    show_galleries(if(errors?, do: %{shown | action: :validate}, else: shown), socket.assigns.current_user.id)
  end

  # A form reads a field from the changes, then from the params. A list or a map that
  # is no change is left out, as its params are not what the field holds. Of a map that
  # is one they can have more: what was taken out of it, or LiveView's `_unused_price`.
  defp invalid_params(%{errors: [_ | _] = errors, params: %{} = params, changes: changes}) do
    for {field, _error} <- errors,
        {:ok, value} <- [Map.fetch(params, to_string(field))],
        is_map_key(changes, field) or not (is_map(value) or is_list(value)),
        into: %{},
        do: {to_string(field), if(is_non_struct_map(changes[field]), do: changes[field], else: value)}
  end

  defp invalid_params(_changeset), do: nil

  defp refused_in?(%{assigns: %{refused_blocks: refused}}, ops, uid),
    do: refused != [] and Enum.any?([uid | Ops.descendants(ops, uid)], &(&1 in refused))

  # A ref of a block moved to another parent has only the id of a gallery that
  # was not changed (`Ops.moved_params/2`). In a form it also has what the
  # gallery holds, for the editor to see and change: as the ref's data, so it
  # is no change by itself. Nor is the creator the next event gives an object
  # without one. A save must not have it, as it would write the block another
  # gallery.
  defp show_galleries(changeset, user_id) do
    map_changesets(changeset, fn
      %{data: %Ref{id: nil, gallery: %Ecto.Association.NotLoaded{}}, changes: %{gallery_id: id} = changes} = ref
      when not is_nil(id) and not is_map_key(changes, :gallery) ->
        case Galleries.unsaved_copy(nil, id) do
          {:ok, gallery} ->
            objects = Enum.map(gallery.gallery_objects, &%{&1 | creator_id: &1.creator_id || user_id})
            %{ref | data: %{ref.data | gallery: %{gallery | gallery_objects: objects}}}

          {:error, _gone} ->
            ref
        end

      changeset ->
        changeset
    end)
  end

  @doc "`changeset` with `fun` applied to it and to every changeset in it, the innermost first."
  def map_changesets(%Changeset{} = changeset, fun),
    do: fun.(%{changeset | changes: Map.new(changeset.changes, fn {k, v} -> {k, map_changesets(v, fun)} end)})

  def map_changesets(list, fun) when is_list(list), do: Enum.map(list, &map_changesets(&1, fun))
  def map_changesets(other, _fun), do: other

  defp seeds_for_new_roots(socket, %Ops{} = ops, known) do
    ops.order
    |> Enum.reject(&(&1 in known))
    |> Map.new(&{&1, materialized_form(socket, ops, &1)})
  end

  # Read this field's rows again, for a rebase onto rows someone else wrote.
  # The Form's copy of the entry follows, so its save starts from them too. A
  # new entry has none to read.
  defp reload_entry_blocks(socket), do: put_entry_blocks(socket, read_entry_blocks(socket))

  defp read_entry_blocks(%{assigns: %{entry: %{id: nil}, entry_blocks: entry_blocks}}), do: entry_blocks

  defp read_entry_blocks(%{assigns: %{entry: %{__struct__: schema, id: entry_id}, block_field: field}}) do
    EditSession.saved_rows(schema, entry_id, [field])[field]
  end

  defp put_entry_blocks(%{assigns: %{entry: %{id: nil}}} = socket, _entry_blocks), do: socket

  defp put_entry_blocks(socket, entry_blocks) do
    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "entry_blocks_reloaded",
      block_field: socket.assigns.block_field,
      entry_blocks: entry_blocks
    )

    assign(socket, entry_blocks: entry_blocks, rows_before: entry_blocks)
  end

  # A recovery copy may predate blocks someone has saved since, so the blocks stay
  # where the field has them.
  @decorate span("brando.block_field.restore_draft", block_field: [:socket, :assigns, :block_field])
  defp restore_draft(socket, changesets, originals) do
    Tracing.set_attributes(%{
      "brando.block_count": length(changesets),
      "brando.shared": match?(%Replica{}, socket.assigns[:edit_session])
    })

    # The result reaches the session (and the other editors) as one op. The copy's
    # changes are carried onto what the session holds (`{:carry, ...}`), so their
    # unsaved work stays, and with it the recovery copies their next capture writes.
    ops = Ground.replace(originals, changesets, own_operation(socket), socket.assigns.current_user.id)
    socket |> assign(:restored_blocks, %{}) |> restore_into_session(ops, Ops.from_entry_blocks(originals))
  end

  # Tell each shown parent to let go of the children that `now` has under another
  # parent, or as roots, the deepest first: a parent let go of with its own
  # component is gone before its turn.
  defp release_leaving(%Ops{} = shown, %Ops{} = now) do
    shown.parents
    |> Enum.filter(fn {uid, parent} -> Ops.known?(now, uid) and now.parents[uid] != parent end)
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.sort_by(fn {parent, _uids} -> -depth(shown, parent) end)
    |> Enum.each(fn {parent, uids} ->
      send_update(Block, id: component_id(shown, parent), event: "release_children", uids: uids)
    end)
  end

  # What the page has of the blocks, also when a refresh of them is still to come
  defp shown(%{assigns: assigns}), do: assigns[:remote_shown] || assigns.block_ops

  # A root that the page hasn't, with blocks in it that it `shown` elsewhere, is drawn by
  # the field itself, and at once. So it waits until those are let go of: what is sent now
  # is taken before the root is drawn.
  defp hold_back(%{assigns: %{block_ops: now}} = socket, %Ops{} = shown) do
    taking = &Enum.any?(Ops.descendants(now, &1), fn uid -> Ops.known?(shown, uid) end)

    case Enum.filter(now.order -- shown.order, taking) do
      [] ->
        socket

      roots ->
        release_leaving(shown, now)
        send_update(__MODULE__, id: socket.assigns.id, event: "draw_roots")
        assign(socket, :root_order, now.order -- roots)
    end
  end

  defp depth(%Ops{} = shown, uid) do
    case shown.parents[uid] do
      nil -> 0
      parent -> 1 + depth(shown, parent)
    end
  end

  # A root's component is `block-<uid>`, a child's its parent's with
  # `-child-<uid>` (`Block.Render`).
  defp component_id(%Ops{} = shown, uid) do
    case shown.parents[uid] do
      nil -> "block-#{uid}"
      parent -> "#{component_id(shown, parent)}-child-#{uid}"
    end
  end

  # What a working copy has in the field, over the entry's rows as they are now: what
  # its drafts say, which can be nothing, or the revision when it has none (nil). What a
  # draft has no place for any more stays there, and is told of (`tell_restored/4`). A
  # revision from before the field has no blocks to give (nil): the entry's stay.
  defp copied(socket, %{drafts: nil, revision: revision}) do
    rows = socket.assigns.entry_blocks || []
    changesets = working_copy_changesets(socket, revision || rows, rows)
    ops = Ground.replace(rows, changesets, own_operation(socket), socket.assigns.current_user.id, whole: true)
    {%{ops | synced?: socket.assigns.source_locked}, []}
  end

  defp copied(socket, %{drafts: drafts, revision: revision}) do
    rows = %{Ops.from_entry_blocks(socket.assigns.entry_blocks || []) | synced?: socket.assigns.source_locked}
    {restored, ops} = Enum.map_reduce(drafts, rows, &draft_again(&1, &2, revision || [], socket))
    {ops, restored}
  end

  defp draft_again(draft, ops, revision, socket) do
    {ops, edits, brought} = Enum.reduce(revision, {ops, draft.edits, []}, &bring_back(&1, &2, draft, socket))
    found = edits_again(socket, draft, edits, ops)
    both = fn _key, a, b -> if is_map(a), do: Map.merge(a, b), else: a ++ b end
    {{draft.source, Enum.reduce(brought, found, &Map.merge(&1, &2, both))}, made(ops, found, socket)}
  end

  defp made(ops, found, socket),
    do: Enum.reduce(found.ops, ops, &Ground.next!(&2, Ops.keyed(&2, &1), own_operation(socket)))

  # A block of the revision with work in it, that somebody has taken out of the entry
  # since, comes back with that work, as a new one. Where a translation has it again, only
  # what has work in it does, and what that is in: the draft says nothing of the rest
  defp bring_back(%{block: %{uid: uid}} = row, {ops, edits, brought}, draft, socket) do
    held = Ops.from_entry_blocks([row])
    {own, rest} = Map.split(edits, [uid | Ops.descendants(held, uid)])

    if own == %{} or match?(%{value: %{"removed" => true}}, own[uid]) or Ops.known?(ops, uid) do
      {ops, edits, brought}
    else
      socket = assign(socket, :entry_blocks, [row])
      found = edits_again(socket, draft, own, held)
      params = socket |> root_changeset(made(held, found, socket), uid) |> Ops.snapshot()
      again? = ops.synced? and Ops.stored?(ops, Map.get(row.block, :sync_uid) || uid)
      params = if again?, do: Map.update!(params, "block", &with_work(&1, own)), else: params
      new = params |> strip_row_ids() |> Map.update!("block", &as_new_block(&1, uid_in_copy(socket)))
      at = min(row.sequence || length(ops.order), length(ops.order))

      {Ground.next!(ops, {:insert, new["block"]["uid"], at, new}, own_operation(socket)), rest,
       [%{found | ops: []} | brought]}
    end
  end

  defp with_work(block, own) do
    Map.update(block, "children", [], fn children ->
      for child <- children,
          child = with_work(child, own),
          child["children"] != [] or is_map_key(own, child["uid"]),
          do: child
    end)
  end

  # A draft's `edits`, as ops on `now`, with what stays in it
  defp edits_again(socket, %{modules: modules}, edits, now) do
    found = fitted(socket, edits, modules)
    {ops, left} = parts_again(socket, found.values, now, [])
    Map.merge(found, %{ops: ops, left: left})
  end

  # What of them fits the blocks' modules, and has its media still
  defp fitted(socket, edits, modules) do
    {values, issues} = fitting(edits, modules)
    rows = socket.assigns.entry_blocks || []
    {values, missing} = Recovery.without_missing_media(values, rows, &Brando.Drafts.Media.filter_block/2)
    %{values: values, issues: issues, missing: missing}
  end

  defp parts_again(%{assigns: assigns}, values, now, opts) do
    opts = [account: account(assigns)] ++ opts
    {ops, left} = Recovery.restore_parts(values, assigns.entry_blocks || [], now, opts)
    {Enum.map(ops, &elem(&1, 1)), left}
  end

  # The session gets to know what of the draft `source` is there now, and the form what
  # isn't
  defp tell_restored(socket, session, source, %{left: left, issues: issues} = found) do
    field = to_string(socket.assigns.block_field)
    if session, do: EditSession.restored(session, source, Recovery.made_again(field, found.values, left))

    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "edits_restored",
      source: source,
      session?: session != nil,
      issues: issues,
      left: left != %{} or issues != [] or is_nil(session),
      unavailable: Enum.map(found.missing, &missing_location(socket, &1))
    )

    socket
  end

  # Each of the revision's blocks as a change to the row it has now. A
  # block the entry no longer has comes back as a new one: its old rows (a
  # revision keeps them) still hold its uid and its refs' uids.
  defp working_copy_changesets(socket, revision_blocks, rows) do
    %{block_module: block_module, current_user: %{id: user_id}} = socket.assigns
    by_uid = Map.new(rows, &{&1.block.uid, &1})
    restored = BlockIdentity.index(revision_blocks)
    brought_back = brought_back(socket, restored)

    Enum.map(revision_blocks, fn entry_block ->
      params = Ground.saved_params(entry_block, user_id)

      case by_uid[entry_block.block.uid] do
        nil ->
          params = params |> strip_row_ids() |> Map.update!("block", &as_new_block(&1, uid_in_copy(socket)))

          block_module
          |> struct(%{})
          |> Map.put(:block, empty_block())
          |> block_module.changeset(params, user_id, true)
          |> BlockIdentity.keep_entry_block(%{}, brought_back)

        # The cast gives a block the entry no longer has a new sync uid, and
        # the copy is shown, and saved, as cast: it takes the revision's here.
        row ->
          row
          |> block_module.changeset(params, user_id, true)
          |> BlockIdentity.keep_entry_block(%{}, restored)
      end
    end)
  end

  defp empty_block, do: %Brando.Content.Block{vars: [], refs: [], table_rows: [], children: [], block_identifiers: []}

  # A revision's blocks that the entry hasn't any more, by what they are called in the copy
  defp brought_back(socket, blocks), do: Map.new(blocks, fn {uid, block} -> {uid_in_copy(socket, uid), block} end)

  # With the names `new` gives it, its refs and the blocks in it, also where a footnote names
  # one. To the entry's translations it is the block it was, and so are its table rows: the
  # sync uids stay (`sources` in `Ops`).
  defp as_new_block(%{} = block, new), do: as_new_block(block, new, Map.new(subtree_uids(block), &{&1, new.(&1)}))

  defp as_new_block(%{"uid" => uid} = block, new, names) do
    own? = names[uid] == uid
    ref_uid = fn ref -> if own?, do: ref["uid"], else: new.(ref["uid"] || "#{uid}:#{ref["name"]}") end

    block
    |> Map.put("uid", names[uid])
    |> Map.update("refs", [], fn refs ->
      Enum.map(refs, &(&1 |> Map.put("uid", ref_uid.(&1)) |> remap_ref_markers(names)))
    end)
    |> Map.update("vars", [], fn vars -> Enum.map(vars, &remap_var_markers(&1, names)) end)
    |> Map.update("children", [], fn children -> Enum.map(children, &as_new_block(&1, new, names)) end)
  end

  defp subtree_uids(%{"uid" => uid} = block),
    do: [uid | Enum.flat_map(Map.get(block, "children", []), &subtree_uids/1)]

  defp remap_ref_markers(%{"data" => %{"type" => "text", "data" => %{"text" => text} = data}} = ref, mapping),
    do: put_in(ref, ["data", "data"], %{data | "text" => Brando.Content.BlockSlots.remap_markers(text, mapping)})

  defp remap_ref_markers(ref, _mapping), do: ref

  defp remap_var_markers(%{"type" => type, "value" => value} = var, mapping)
       when type in ["rich_text", :rich_text, "html", :html],
       do: %{var | "value" => Brando.Content.BlockSlots.remap_markers(value, mapping)}

  defp remap_var_markers(var, _mapping), do: var

  # The same whenever the copy is made of its revision
  defp uid_in_copy(socket), do: &uid_in_copy(socket, &1)

  defp uid_in_copy(%{assigns: %{private_session: copy}}, uid) do
    <<name::128, _rest::binary>> = :crypto.hash(:sha256, "#{copy}:#{uid}")
    Base62.encode(name)
  end

  # Recovered blocks whose modules still fit them. The rest is told as
  # `Brando.Drafts.Modules` tells it for a whole copy.
  defp fitting(edits, modules) do
    Enum.reduce(edits, {%{}, []}, fn {uid, %{value: value}}, {values, issues} ->
      with %{"inserted" => %{} = block} <- value,
           {_, [_ | _] = found} <- Brando.Drafts.Modules.check(%{"blocks" => [block]}, modules) do
        {values, issues ++ found}
      else
        _ -> {Map.put(values, uid, value), issues}
      end
    end)
  end

  # Where media that is gone was (`Brando.Drafts.Media`), from the entry down,
  # with the positions and names of what the field shows now
  defp missing_location(%{assigns: %{block_ops: ops} = assigns}, {uid, {[_block | path], field}}) do
    saved = BlockIdentity.index(assigns.entry_blocks)[uid]
    rows = Enum.map(path, &shown_row(&1, ops.diffs[uid], saved && Ops.block_params(saved)))
    {block_location(ops, assigns.entry_blocks, assigns.block_field, uid) ++ rows, field}
  end

  defp block_location(ops, rows, field, uid) do
    params = Map.put(Recovery.module(ops, uid), "type", nil)

    params =
      case BlockIdentity.index(rows)[uid] do
        %{module_id: id, module_origin: origin} ->
          Map.merge(params, %{"module_id" => id, "module_origin" => to_string(origin)})

        nil ->
          params
      end

    case ops.parents[uid] do
      nil ->
        at = Enum.find_index(ops.order, &(&1 == uid))
        [{:"entry_#{field}", at && at + 1, %{"block" => params}}, {:block, nil, params}]

      parent ->
        at = Enum.find_index(ops.child_order[parent] || [], &(&1 == uid))
        block_location(ops, rows, field, parent) ++ [{:children, at && at + 1, params}]
    end
  end

  defp shown_row({key, index, row}, diff, saved) do
    name = to_string(key)
    diff = diff && (diff["block"] || diff)
    lists = [List.wrap(diff[name]), List.wrap(saved && saved[name])]
    at = Enum.find_value(lists, fn rows -> Enum.find_index(rows, &Ops.same_row?(&1, row, name)) end)
    known = Enum.find(List.last(lists), %{}, &Ops.same_row?(&1, row, name))
    {key, if(at, do: at + 1, else: index), Map.merge(known, row)}
  end

  # Work that isn't being done in the page now is compared with what the field has, which
  # a colleague can change before it is written. The session takes it if nobody has, and
  # says what there is otherwise, which it is compared with again. `compare` gives the ops
  # and what it says of the rest. After some tries it puts all of it `:aside`.
  @tries 10
  defp write_late(socket, make, compare, tries \\ @tries) do
    {ops, rest} = compare.(socket, if(tries > 0, do: :compare, else: :aside))
    {ops, _state} = keyed_in_turn(ops, socket)

    case if(ops != [], do: submit_late(socket, ops)) do
      nil ->
        {socket, rest}

      {:stale, message} ->
        socket |> apply_rebase(socket.assigns.edit_session, message) |> write_late(make, compare, tries - 1)

      # Without its session the field has the ops for the next one
      _ ->
        {socket |> assign(:submitted?, true) |> make.(ops) |> assign(:submitted?, false), rest}
    end
  end

  defp submit_late(%{assigns: %{edit_session: %Replica{} = replica} = assigns}, ops) do
    %{session: session, epoch: epoch, rev: rev, seq: seq} = replica
    numbered = Enum.with_index(ops, seq + 1)
    EditSession.submit_late(session, assigns.block_field, {epoch, rev}, numbered, assigns[:input_stamp])
  end

  defp submit_late(_socket, _ops), do: :ok

  defp keyed_in_turn(ops, socket) do
    Enum.map_reduce(ops, socket.assigns.block_ops, fn op, state ->
      op = Ops.keyed(state, op)

      case Ops.apply_op(state, op, own_operation(socket)) do
        {:ok, state} -> {op, state}
        {:error, _reason} -> {op, state}
      end
    end)
  end

  defp make_again(socket, ops) do
    shown = socket.assigns.block_ops
    {ops, restored} = keyed_in_turn(ops, socket)

    release_leaving(shown, restored)

    socket
    |> tell_saved_parts(shown, restored)
    |> show_state(restored, :all)
    |> then(&Enum.reduce(ops, &1, fn op, socket -> submit_to_session(socket, op) end))
    |> clear_undo()
    |> blocks_changed(true)
    |> tap(fn socket -> send_update(BrandoAdmin.Components.Form, id: socket.assigns.form_id, event: "draft_dirty") end)
  end

  defp take_input(socket, input) do
    {socket, rest} =
      socket
      |> assign(:input_stamp, input.stamp)
      |> write_late(fn socket, [op] -> apply_block_op(socket, op, :replay) end, &placed_input(&1, input, &2))

    socket = assign(socket, :input_stamp, nil)
    if rest == :gone, do: take_in_gone(socket, input), else: {socket, rest}
  end

  # The rows a page took out of a list in a block, or moved
  defp placed_input(socket, %{uid: uid, list: {_list, _drawn}} = input, how) do
    with {:ok, params} <- block_params(socket, uid),
         {:ok, address, _path} <- PageInput.list_path(input, params),
         false <- Recovery.stream(input.stamp.stream, address) |> taken?(input) do
      known = Map.take(input, [:taken, :stores?])

      # A row a colleague has typed in since stays
      if how == :aside or Enum.any?(input.holds, &changed_in_block?(socket, uid, Map.merge(&1, known), params)) do
        input = Map.put(input, :over, nil)
        {[], {:apart, input, PageInput.apart(socket.assigns.block_field, uid, address, input, params)}}
      else
        {[set_inputs(socket, uid, PageInput.rows_changes(input, params))], :ok}
      end
    else
      true -> {[], :ok}
      _ -> {[], :gone}
    end
  end

  # An input of a page that is back: the field it names, and its value there
  defp placed_input(socket, %{uid: uid} = input, how) do
    with {:ok, params} <- block_params(socket, uid),
         {:ok, address, path} <- PageInput.input_path(input.path, input.rows, params) do
      apart = &{[], {:apart, &1, PageInput.apart(socket.assigns.block_field, uid, address, input, params)}}

      cond do
        Recovery.stream(input.stamp.stream, address) |> taken?(input) ->
          {[], :ok}

        Ops.fetch_part(params, address) in [{:ok, input.value}, if(input.value == "", do: :error)] ->
          {[], :ok}

        # What a colleague has typed since the page went away stays there
        over = changed_since(socket, uid, path, Ops.fetch_part(params, address), shown(input, address)) ->
          apart.(TypedInput.over(input, over))

        how == :aside or (how != :gone and shared_text?(socket, uid, path)) ->
          apart.(input)

        true ->
          {[set_inputs(socket, uid, [PageInput.change(address, path, input.value, params)])], :ok}
      end
    else
      _ -> {[], :gone}
    end
  end

  # Whether the block has what the page sent, also when that is gone (`take_in_gone/2`)
  defp in_block?(socket, %{uid: uid} = input) do
    gone = asked_about(socket, uid)
    socket = if gone, do: as_it_was(socket, gone), else: socket

    with {:ok, params} <- block_params(socket, uid),
         {:ok, address, _path} <- PageInput.input_path(input.path, input.rows, params) do
      value = with :error <- Ops.fetch_part(params, address), do: {:ok, nil}
      TypedInput.shows?(elem(value, 1), input.value)
    else
      _gone -> false
    end
  end

  # What names a row or places it is nobody's typing
  defp changed_in_block?(socket, uid, input, params) do
    with false <- List.last(input.path) in Ops.not_input(),
         {:ok, address, path} <- PageInput.input_path(input.path, input.rows, params) do
      changed_since(socket, uid, path, Ops.fetch_part(params, address), shown(input, address)) != nil
    else
      _ -> false
    end
  end

  # `SharedText.changed_since/3` for a block's input. In a working copy its editor is alone.
  defp changed_since(socket, uid, path, there, shown),
    do: if(not copy?(socket), do: changed_in_entry(socket.assigns, uid, path, there, shown))

  defp changed_in_entry(%{block_ops: ops, current_user: user}, uid, path, there, shown) do
    value = if match?({:ok, _value}, there), do: elem(there, 1)
    path = if uid in ops.order, do: ["block" | path], else: path
    operations = Ops.marks(ops, uid)[Authors.address(path)] || []

    held = %{value: value, operation: List.first(operations), pending?: operations != []}
    Entry.changed_since(held, user.id, shown, &TypedInput.shows?(value, &1))
  end

  # The draft the page had says what of its typing was stored
  defp taken?(stream, %{stamp: %{sequence: sequence}, taken: taken}), do: Map.get(taken, stream, 0) >= sequence

  defp shown(%{taken: taken} = input, address),
    do: TypedInput.shown(input, if(input.stores?, do: &Map.get(taken, Recovery.stream(&1, address), 0)))

  # Others may be typing in it, in a document this page's text is no part of
  defp shared_text?(socket, uid, path) do
    root? = uid in socket.assigns.block_ops.order
    SharedText.shared_block_text?(socket, uid, if(root?, do: ["block" | path], else: path))
  end

  defp block_params(%{assigns: %{block_ops: ops}} = socket, uid) do
    with true <- Ops.known?(ops, uid),
         {:ok, _materialized, root_block} <- read_root(socket, ops, Ops.root_of(ops, uid)),
         %{} = block <- TextFill.find_block(root_block, uid),
         do: {:ok, Ops.block_params(block)},
         else: (_ -> :error)
  end

  defp set_inputs(socket, uid, changes) do
    root? = uid in socket.assigns.block_ops.order
    changes = for {path, value} <- changes, do: {if(root?, do: ["block" | path], else: path), value}

    case changes do
      [{path, value}] -> {:set_field, uid, path, value, nil}
      changes -> {:set_fields, uid, changes, nil}
    end
  end

  defp restore_into_session(socket, ops, base) do
    op = {:carry, ops, base}
    shown = socket.assigns.block_ops
    {:ok, restored} = Ops.apply_op(shown, op)

    # The roots are refreshed one update at a time, so a child the restore
    # puts under another parent would show in both in between: its parent
    # lets go of it first.
    release_leaving(shown, restored)

    socket
    |> show_state(restored, :all)
    |> refresh_roots(restored.order -- (restored.order -- socket.assigns.root_order))
    |> submit_to_session(op)
    |> clear_undo()
    |> blocks_changed(true)
    |> tap(fn socket -> send_update(BrandoAdmin.Components.Form, id: socket.assigns.form_id, event: "draft_dirty") end)
  end

  # This is the only visible change in the block field on the first
  # keystroke. Keep it off the component that wraps every block.
  defp blocks_changed(socket, changed?) do
    if socket.assigns[:assistant?] && socket.assigns.entry.id && socket.assigns[:blocks_changed?] != changed? do
      send_update(AssistantHint, id: socket.assigns.id, changed?: changed?)
    end

    assign(socket, :blocks_changed?, changed?)
  end

  # Build with AI opens the content assistant for this entry and field. It is
  # offered when the assistant has a model, the user may use it, and the
  # content type is one the assistant can change.
  defp assistant?(%{opts: opts}) when is_map_key(opts, :footnote_fields), do: false
  defp assistant?(%{entry: nil}), do: false

  defp assistant?(%{entry: entry, current_user: user}) do
    entry.__struct__ in Brando.Content.Transfer.Catalog.schemas() and Brando.AI.Agent.allowed?(user) and
      Brando.AI.Agent.available?()
  end

  # The empty field says where templates are added to the people who can add
  # them: whoever may create templates, or a superuser — the one who sees
  # Configuration → Templates — without the authorization engine.
  defp manages_templates?(%{templates: [_ | _]}), do: false

  defp manages_templates?(%{current_user: user}) do
    if Brando.Authorization.enabled?(),
      do: Brando.Authorization.can?(Brando.Authorization.Scope.current(user), :create, Brando.Content.Template),
      else: match?(%{role: :superuser}, user)
  end

  defp assistant_url(entry, block_field) do
    query =
      URI.encode_query(%{
        "content_type" => Brando.Content.Proposals.Codec.content_type(entry.__struct__),
        "id" => entry.id,
        "field" => block_field
      })

    "/admin/assistant?" <> query
  end

  # The changeset base for materializing a root block: its persisted entry
  # block when it exists, otherwise a fresh struct with an empty (loaded)
  # block so cast_assoc has something to cast against.
  # A child moved to another parent, dragged on the canvas or in the
  # Outline. The store takes the move first, and only a move it took is
  # shown: the parent the child leaves lets go of it and the one it joins
  # takes it, so a move the store refuses (the parent is gone, it does not
  # take the child, or the translation follows its source) leaves the child
  # where it was. The store hears of the new place and of nothing in the child
  # (`Ops.apply_op/2`). It is shown as the store holds it, not as its old
  # parent's seed form. `dragged_from` is the parent the editor dragged it
  # out of, which lets go of it too: a view of another editor's move that
  # is not shown yet still has the child there.
  defp move_child(socket, uid, parent_uid, at, dragged_from) do
    shown = socket.assigns.block_ops
    from_uid = shown.parents[uid]

    cond do
      from_uid == nil ->
        Logger.error("BlockField (#{socket.assigns.block_field}) did not move #{inspect(uid)}: it is in no block")
        socket

      from_uid == parent_uid ->
        socket

      takes_child?(socket, from_uid, parent_uid) ->
        put_moved_child(socket, uid, {from_uid, dragged_from}, parent_uid, at)

      true ->
        refuse_move(socket, uid, parent_uid)
    end
  end

  defp put_moved_child(socket, uid, {from_uid, dragged_from}, parent_uid, at) do
    shown = socket.assigns.block_ops
    moved_socket = apply_block_op(socket, {:move_to_parent, uid, parent_uid, at})

    if moved_socket.assigns.block_ops.parents[uid] == parent_uid do
      for parent <- Enum.uniq([from_uid, dragged_from]), parent && parent != parent_uid && Ops.known?(shown, parent) do
        send_update(Block, id: component_id(shown, parent), event: "release_children", uids: [uid])
      end

      {:ok, child} = build_child_changeset(moved_socket, uid)
      errors? = refused_in?(moved_socket, moved_socket.assigns.block_ops, uid)
      moved = child |> moved_child_changeset(socket.assigns.current_user.id) |> as_shown(socket, errors?)
      show_child(shown, parent_uid, Block.build_form_from_changeset(moved, uid, :child), at)

      {_number, moved_socket} = number_forms(moved_socket, [uid | Ops.descendants(shown, uid)])

      moved_socket
      |> refresh_live_preview()
      |> rebuild_outline_items()
    else
      moved_socket
    end
  end

  # The store holds the block: its parent, when it is mounted, shows it too.
  defp show_child(%Ops{} = ops, parent_uid, form, at),
    do: send_update(Block, id: component_id(ops, parent_uid), event: "insert_child", form: form, at: at)

  # A new block at `at` under `parent_uid`, which another editor can have
  # removed since the picker was opened
  defp insert_child(socket, parent_uid, block_cs, form, at) do
    uid = Changeset.get_field(block_cs, :uid)

    if Ops.known?(socket.assigns.block_ops, parent_uid) do
      socket = apply_block_op(socket, {:insert_child, parent_uid, uid, at, Ops.block_diff_params(block_cs)})
      ops = socket.assigns.block_ops

      if Ops.known?(ops, uid) do
        show_child(ops, parent_uid, form, at)
        # The page goes to it once its parent has drawn it
        socket |> refresh_live_preview() |> push_event("b:visit_block", %{uid: uid})
      else
        refresh_live_preview(socket)
      end
    else
      parent_gone(socket)
    end
  end

  defp parent_gone(socket) do
    send(self(), {:toast, gettext("Another editor removed the block you were changing.")})
    socket
  end

  # `add` puts a copy under `parent_uid`, or at the root. A copy writes the
  # galleries of its variables when it is made (`Blocks.duplicate_block/2`),
  # so what would refuse it is asked first: the right to change the entry, as
  # it is now, and the parent.
  defp if_allowed(socket, parent_uid, add) do
    cond do
      socket.assigns.tab_editing? == false ->
        socket

      not may_edit?(socket) ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        socket

      is_binary(parent_uid) and not Ops.known?(socket.assigns.block_ops, parent_uid) ->
        parent_gone(socket)

      true ->
        add.(socket)
    end
  end

  # A collection takes the modules of its set, whatever the picker was sent
  defp takes_module?(%{type: :slot, slot_module_set: set}, origin, id),
    do: Enum.any?(BlockSlots.modules(set), &(&1.id == id and &1.library_origin == origin))

  defp takes_module?(_parent, _origin, _id), do: true

  defp siblings(socket, nil), do: socket.assigns.block_ops.order
  defp siblings(socket, parent_uid), do: Map.get(socket.assigns.block_ops.child_order, parent_uid, [])

  # Where the picker puts a block, `{parent_uid, index}`, found in the store
  # when the pick is made: others can have changed the blocks there since it
  # was opened. One picked for the place above a block that is gone goes last.
  defp find_place(socket, parent_uid, {:above, uid}) do
    ops = socket.assigns.block_ops

    # A block picked for the root is a root block, one for a parent a child
    if Ops.known?(ops, uid) and is_nil(ops.parents[uid]) == is_nil(parent_uid),
      do: {ops.parents[uid], index(socket, uid)},
      else: find_place(socket, parent_uid, :end)
  end

  defp find_place(socket, parent_uid, :end), do: {parent_uid, length(siblings(socket, parent_uid))}
  defp find_place(_socket, parent_uid, at) when is_integer(at), do: {parent_uid, at}

  # Where the block `uid` is among its siblings
  defp index(socket, uid) do
    parent_uid = socket.assigns.block_ops.parents[uid]
    Enum.find_index(siblings(socket, parent_uid), &(&1 == uid))
  end

  # The note `uid` of the text `name`, in the block `owner_uid` or, for a
  # rich-text field, at the root
  defp note?(socket, uid, owner_uid, name) do
    ops = socket.assigns.block_ops

    Ops.known?(ops, uid) and ops.parents[uid] == owner_uid and
      match?(%{slot_kind: :footnote, slot_name: ^name}, stored_block(socket, uid))
  end

  # A child moves only to a block that takes the children of the one it
  # leaves: the rule the canvas and the Outline drag by.
  defp takes_child?(socket, from_uid, parent_uid) do
    [from, parent] = stored_blocks(socket, [from_uid, parent_uid])
    group = Block.children_group(from)
    group != nil and group == Block.children_group(parent)
  end

  defp refuse_move(socket, uid, parent_uid) do
    Logger.error(
      "BlockField (#{socket.assigns.block_field}) did not move #{inspect(uid)}: " <>
        "#{inspect(parent_uid)} does not take it"
    )

    socket
  end

  # Rebuild a child's changeset from the op store — the only holder of its
  # current content once its own component has been destroyed by a move.
  defp build_child_changeset(socket, uid) do
    %{entry_blocks: entry_blocks, current_user: %{id: user_id}} = socket.assigns

    with {:ok, params} <- Ops.materialize_child(socket.assigns.block_ops, uid) do
      row = child_base_struct(socket, uid)
      {:ok, params |> fill_children(row, entry_blocks, user_id) |> child_changeset(row, user_id)}
    end
  end

  defp child_changeset(params, row, user_id) do
    row
    |> Brando.Content.Block.recursive_block_changeset(params, user_id)
    |> BlockIdentity.keep(BlockIdentity.index([row]))
  end

  # A root's params from the store, to cast over its saved row
  defp root_params(socket, %Ops{} = ops, uid) do
    {:ok, params} = Ops.materialize_root(ops, uid)
    fill_moved(params, socket.assigns.entry_blocks, socket.assigns.current_user.id)
  end

  @doc """
  A root's params from the store (`Ops.materialize_root/2`) with each block in
  it that was moved there from another parent whole. The store has only what
  changed in such a block, against its saved row, which is under the parent it
  left (`entry_blocks`). Under the new one it is a new row
  (`moved_child_changeset/2`): the cast finds no saved one there.
  """
  def fill_moved(%{"block" => %{"uid" => uid} = block} = params, entry_blocks, user_id) do
    # Among the roots only: one that was a child until now is a new row too
    row = Enum.find_value(entry_blocks || [], &(&1.block.uid == uid && &1.block))
    %{params | "block" => fill_children(block, row, entry_blocks, user_id)}
  end

  # `row` is the saved row `params` are cast over, or nil for a new block
  defp fill_children(%{"children" => children} = params, row, entry_blocks, user_id) do
    in_row = for %{uid: uid} = child <- saved_children(row), into: %{}, do: {uid, child}
    children = Enum.map(children, &fill_child(&1, in_row[&1["uid"]], entry_blocks, user_id))
    Ops.with_saved_ids(%{params | "children" => children}, row)
  end

  defp fill_child(%{"id" => id, "uid" => uid} = child, nil, entry_blocks, user_id) when id not in [nil, ""] do
    case BlockIdentity.index(entry_blocks)[uid] do
      nil ->
        fill_children(child, nil, entry_blocks, user_id)

      row ->
        child
        |> fill_children(row, entry_blocks, user_id)
        |> child_changeset(row, user_id)
        |> moved_child_changeset(user_id)
        |> Ops.block_diff_params()
        |> Map.merge(Map.take(child, ["uid", "sequence"]))
    end
  end

  defp fill_child(child, row, entry_blocks, user_id), do: fill_children(child, row, entry_blocks, user_id)

  defp saved_children(%{children: children}) when is_list(children), do: children
  defp saved_children(_row), do: []

  @doc """
  The changeset a child moved to another parent goes there as: a new block
  holding everything the child holds (`Ops.moved_params/1`), as it is a new
  row under the new parent. A saved value its definition would refuse goes
  empty, as in any copy (`Brando.Content.VarGuard.clear_copied_value/2`). With
  one typed since that is refused, none does: the editor hears of it.
  """
  def moved_child_changeset(%Changeset{} = changeset, user_id) do
    params = changeset |> Ops.snapshot_params() |> Ops.moved_params(changed_galleries(changeset))
    base = %Brando.Content.Block{vars: [], refs: [], table_rows: [], children: [], block_identifiers: []}

    base
    |> Brando.Content.Block.recursive_block_changeset(params, user_id, copy: changeset.valid?)
    # its diff is its applied state: it carries them to the save
    |> BlockIdentity.keep(BlockIdentity.index([changeset.data]))
  end

  # The uids of the refs, in the block and below it, whose gallery has
  # unsaved changes.
  defp changed_galleries(%Changeset{} = changeset) do
    own =
      for %Changeset{changes: %{gallery: _}} = ref <- Changeset.get_change(changeset, :refs, []),
          into: MapSet.new(),
          do: Changeset.get_field(ref, :uid)

    changeset
    |> Changeset.get_change(:children, [])
    |> Enum.reduce(own, &MapSet.union(&2, changed_galleries(&1)))
  end

  # The persisted row a moved child should cast over, so `cast_assoc` matches
  # existing ids instead of inserting duplicates. Children live anywhere in the
  # tree, hence the walk; an unsaved child has no row and gets a fresh base.
  defp child_base_struct(socket, uid),
    do:
      saved_block(socket, uid) ||
        %Brando.Content.Block{vars: [], refs: [], table_rows: [], children: [], block_identifiers: []}

  defp saved_block(socket, uid), do: BlockIdentity.index(socket.assigns.entry_blocks)[uid]

  # A materialization failure must fail loudly — dropping a block silently is
  # worse than any crash. recursive?: true is load-bearing — the default block
  # cast drops "children" params entirely.
  defp root_changeset(socket, ops, uid, identities, user \\ nil) do
    socket
    |> materialize_base_struct(uid)
    |> socket.assigns.block_module.changeset(
      root_params(socket, ops, uid),
      user || socket.assigns.current_user.id,
      true
    )
    |> BlockIdentity.keep_entry_block(identities, restored_blocks(socket, ops, identities))
  end

  # A new block that is brought back has the sync uid of the one it was, unless that one is
  # there too, or one before it was brought back of it. Any other has its own uid, unless
  # that is the name of one that was brought back of it.
  defp restored_blocks(socket, ops, identities) do
    there = for {uid, %{sync_uid: sync_uid}} <- identities, Ops.known?(ops, uid), into: MapSet.new(), do: sync_uid

    {blocks, _there} =
      for uid <- Enum.flat_map(ops.order, &[&1 | Ops.descendants(ops, &1)]),
          ops.statuses[uid] == :inserted,
          reduce: {socket.assigns[:restored_blocks] || %{}, there} do
        {blocks, there} ->
          block = blocks[uid] || %{}
          name = new_name(uid, Map.get(block, :sync_uid) || ops.sources[uid], ops, there)
          {Map.put(blocks, uid, Map.put(block, :sync_uid, name)), MapSet.put(there, name)}
      end

    blocks
  end

  defp new_name(uid, was, ops, there) do
    cond do
      was not in [nil, uid] and was not in there and not Ops.known?(ops, was) -> was
      uid in there -> Brando.Utils.generate_uid()
      true -> uid
    end
  end

  # The texts `{key, uid, path}` as the store has them (`TextFill.read/2`),
  # by key, `:error` for a block or text the store no longer has. Each root
  # is materialized once.
  defp current_texts(socket, targets) do
    ops = socket.assigns.block_ops

    roots =
      for {_key, uid, _path} <- targets, Ops.known?(ops, uid), uniq: true do
        Ops.root_of(ops, uid)
      end
      |> Map.new(&{&1, read_root(socket, ops, &1)})

    Map.new(targets, fn {key, uid, path} ->
      text =
        with true <- Ops.known?(ops, uid),
             {:ok, _materialized, root_block} <- Map.get(roots, Ops.root_of(ops, uid), :error) do
          text_in(root_block, uid, path)
        else
          _ -> :error
        end

      {key, text}
    end)
  end

  # A root's changeset materialized from the store, and its block
  defp read_root(socket, ops, root) do
    with %Changeset{} = materialized <- root_changeset(socket, ops, root),
         %{block: %Brando.Content.Block{} = root_block} <- Changeset.apply_changes(materialized) do
      {:ok, materialized, root_block}
    else
      _ -> :error
    end
  end

  defp text_in(root_block, uid, path) do
    with %Brando.Content.Block{} = block <- TextFill.find_block(root_block, uid),
         {:ok, text} <- TextFill.read(block, path) do
      text
    else
      _ -> :error
    end
  end

  defp root_changeset(socket, ops, root) do
    if root in ops.order do
      socket
      |> materialize_base_struct(root)
      |> socket.assigns.block_module.changeset(root_params(socket, ops, root), socket.assigns.current_user.id, true)
    end
  end

  # Sets `{key, uid, path, text}` in the blocks, each text that is still
  # what it was when the run started (`baseline`): per root, read once, the
  # root's full params with the texts put in are cast, and each block's
  # change goes out as the field op an edit in it would send
  # (`Ops.field_op/5`). Returns the socket, the keys filled and the keys
  # that kept the editor's text or could not be filled.
  defp fill_texts(socket, texts, baseline) do
    ops = socket.assigns.block_ops
    {known, lost} = Enum.split_with(texts, &Ops.known?(ops, elem(&1, 1)))

    known
    |> Enum.group_by(fn {_key, uid, _path, _text} -> Ops.root_of(ops, uid) end)
    |> Enum.reduce({socket, [], Enum.map(lost, &elem(&1, 0))}, fn {root, texts}, {socket, filled, kept} ->
      {socket, root_filled, root_kept} = fill_read_root(socket, ops, root, texts, baseline)
      {socket, filled ++ root_filled, kept ++ root_kept}
    end)
  end

  defp fill_read_root(socket, ops, root, texts, baseline) do
    case read_root(socket, ops, root) do
      {:ok, materialized, root_block} ->
        {fill, changed} =
          Enum.split_with(texts, fn {key, uid, path, _text} ->
            current = text_in(root_block, uid, path)
            current != :error and Map.has_key?(baseline, key) and current == baseline[key]
          end)

        changed = Enum.map(changed, &elem(&1, 0))

        if fill == [] do
          {socket, [], changed}
        else
          {socket, keys} = fill_root(socket, root, materialized, root_block, fill)
          {refresh_filled_root(socket, root), keys, changed ++ (Enum.map(fill, &elem(&1, 0)) -- keys)}
        end

      :error ->
        {socket, [], Enum.map(texts, &elem(&1, 0))}
    end
  end

  # A filled root is shown from the store. The root the editor works in is
  # shown as another editor's change to it is (`flush_remote_refresh/1`):
  # the widget with the focus keeps what is being typed, and the root is
  # shown once more when the editor leaves the field.
  defp refresh_filled_root(%{assigns: %{local_focus: root}} = socket, root) do
    socket
    |> update(:deferred_roots, &Map.put(&1, root, [root]))
    |> refresh_roots([root], :skip_focused)
  end

  defp refresh_filled_root(socket, root), do: refresh_roots(socket, [root], :force)

  defp fill_root(socket, root, materialized, root_block, texts) do
    %{block_module: block_module, current_user: user} = socket.assigns
    base = materialize_base_struct(socket, root)
    full = Ops.snapshot_params(materialized)

    {params, keys} = Enum.reduce(texts, {full, []}, &put_fill_text(&1, &2, root_block))

    before = block_module.changeset(base, full, user.id, true)
    filled = block_module.changeset(base, params, user.id, true)
    uids = texts |> Enum.filter(&(elem(&1, 0) in keys)) |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    socket = Enum.reduce(uids, socket, &apply_fill_op(&2, before, filled, root, &1))
    {socket, Enum.reverse(keys)}
  end

  defp put_fill_text({key, uid, path, text}, {params, keys}, root_block) do
    case put_block_text(params, root_block, uid, path, text) do
      {:ok, params} -> {params, [key | keys]}
      :error -> {params, keys}
    end
  end

  # The op one block's filled texts make, as an edit in it would
  defp apply_fill_op(socket, before, filled, root, uid) do
    with {%Changeset{} = previous, %Changeset{} = changeset} <-
           {block_changeset(before, root, uid), block_changeset(filled, root, uid)},
         {:ok, op} when not is_nil(op) <- Ops.field_op(previous, changeset, uid) do
      apply_block_op(socket, op)
    else
      _ -> socket
    end
  end

  defp put_block_text(params, root_block, uid, path, text) do
    with %Brando.Content.Block{} = block <- TextFill.find_block(root_block, uid),
         %{} = block_params <- params["block"] do
      result = TextFill.update_block_params(block_params, uid, &put_text!(&1, block, path, text))
      {:ok, Map.put(params, "block", result)}
    else
      _ -> :error
    end
  catch
    :text_fill_error -> :error
  end

  defp put_text!(params, block, path, text) do
    case TextFill.put(params, block, path, text) do
      {:ok, params} -> params
      :error -> throw(:text_fill_error)
    end
  end

  # A root's changeset, or a child's below it at any depth
  defp block_changeset(changeset, root, root), do: changeset

  defp block_changeset(changeset, _root, uid) do
    changeset |> Changeset.get_assoc(:block, :changeset) |> find_child_changeset(uid)
  end

  # The place a block was moved from in its container still names it, as one that goes.
  defp find_child_changeset(%Changeset{action: action}, _uid) when action in [:replace, :delete], do: nil

  defp find_child_changeset(%Changeset{} = changeset, uid) do
    if Changeset.get_field(changeset, :uid) == uid do
      changeset
    else
      changeset
      |> Changeset.get_assoc(:children, :changeset)
      |> List.wrap()
      |> Enum.find_value(&find_child_changeset(&1, uid))
    end
  end

  defp find_child_changeset(_changeset, _uid), do: nil

  defp materialize_base_struct(socket, uid) do
    case Enum.find(socket.assigns.entry_blocks || [], &(&1.block.uid == uid)) do
      nil ->
        base_block = %Brando.Content.Block{vars: [], refs: [], table_rows: [], children: [], block_identifiers: []}
        socket.assigns.block_module |> struct(%{}) |> Map.put(:block, base_block)

      entry_block ->
        entry_block
    end
  end

  defp collection_owner(socket, uid) do
    case stored_block(socket, uid) do
      %{type: :module, multi: false} = owner -> {:ok, owner}
      nil -> {:error, :unknown_owner}
      _ -> {:error, :invalid_owner}
    end
  end

  defp media_drop_failed(socket, uid, built, params) do
    shown = socket.assigns.block_ops

    cond do
      not Ops.known?(shown, uid) ->
        socket

      media_drop_state(shown, uid) == built ->
        socket |> delete_block(uid) |> alert_media_drop_failed(params, nil)

      true ->
        alert_media_drop_failed(
          socket,
          params,
          gettext("The block made for the file was kept, as it has been changed since.")
        )
    end
  end

  # A child as the store holds it, apart from where it sits and what the
  # server keeps of it: a move to another block leaves it as it was built
  defp media_drop_state(shown, uid) do
    case Ops.materialize_child(shown, uid) do
      {:ok, params} -> Map.drop(params, ~w(sequence parent_id module_version sync_uid))
      {:error, _} -> nil
    end
  end

  defp alert_media_drop_failed(socket, %{"unavailable" => true}, kept) do
    alert_media_drop(
      socket,
      gettext("Upload failed"),
      gettext("The block made for this file shows no field for it, so it was not added."),
      kept
    )
  end

  # Its provider upload ends when the field's hook leaves the page: the block
  # moved to another block, or the field stopped uploading to the provider
  defp alert_media_drop_failed(socket, %{"aborted" => true}, kept) do
    alert_media_drop(
      socket,
      gettext("Upload failed"),
      gettext("The upload stopped before it finished. Drop the file again."),
      kept
    )
  end

  defp alert_media_drop_failed(socket, %{"error" => error}, kept) when is_binary(error) and error != "",
    do: alert_media_drop(socket, gettext("Upload failed"), error, kept)

  # Cancelled by the editor, who knows: said only when the block stays
  defp alert_media_drop_failed(socket, _cancelled, nil), do: socket

  defp alert_media_drop_failed(socket, _cancelled, kept),
    do: alert_media_drop(socket, gettext("Upload cancelled"), nil, kept)

  defp alert_media_drop(socket, title, message, kept) do
    message = [message, kept] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
    push_event(socket, "b:alert", %{title: title, message: message, type: "error"})
  end

  # A block as the store holds it, or nil for a uid it does not know.
  defp stored_block(socket, uid), do: socket |> stored_blocks([uid]) |> hd()

  # `stored_block/2` for each of `uids`, materializing each root once.
  defp stored_blocks(socket, uids) do
    ops = socket.assigns.block_ops
    roots = for uid <- uids, Ops.known?(ops, uid), uniq: true, do: Ops.root_of(ops, uid)
    blocks = roots |> Enum.map(&stored_root(socket, &1)) |> BlockIdentity.index()
    Enum.map(uids, &blocks[&1])
  end

  defp stored_root(socket, root_uid),
    do: socket |> root_changeset(socket.assigns.block_ops, root_uid) |> Changeset.get_assoc(:block, :struct)

  # The mounted root takes its new form through `replace_form`. Its seed
  # is only read when it mounts, and writing `@seed_forms` would re-render
  # every root's shell (AGENTS.md: derived assigns) — so it is left alone.
  defp replace_root_from_store(socket, root_uid, remount \\ true, targets \\ []) do
    form = materialized_form(socket, socket.assigns.block_ops, root_uid)

    # A structural refresh in the same batch subsumes all field updates.
    # Materialize once, through the same row-identity pass as a root refresh.
    if targets == [] or root_uid in targets,
      do: replace_block(socket, root_uid, form, remount, true),
      else: replace_fields(socket, root_uid, form, remount, targets)
  end

  defp replace_fields(socket, root_uid, form, remount, targets) do
    Enum.reduce(targets, socket, fn
      {:field, ^root_uid}, socket ->
        replace_block(socket, root_uid, form, remount, false)

      {:field, uid}, socket ->
        # A deferred refresh can outlive a move or removal.
        case block_changeset(form.source, root_uid, uid) do
          nil -> socket
          child -> replace_block(socket, uid, Block.child_form(child, socket.assigns.current_user.id), remount, false)
        end
    end)
  end

  defp replace_block(socket, uid, form, remount, cascade?) do
    form =
      if remount == :force,
        do: %{form | options: Keyword.put(form.options, :rendered_at, System.unique_integer())},
        else: form

    send_form(socket, uid, form, remount_js: if(remount == :force, do: true, else: remount), cascade?: cascade?)
  end

  # Every form a block gets after the one it is drawn with
  defp send_form(socket, uid, form, opts) do
    ops = socket.assigns.block_ops
    uids = if opts[:cascade?] == false, do: [uid], else: [uid | Ops.descendants(ops, uid)]
    {number, socket} = number_forms(socket, uids)

    send_update(
      Block,
      [id: component_id(ops, uid), event: "replace_form", form: form, form_number: number] ++ opts
    )

    socket
  end

  # What an editor did in the form a block had before can get here once the next one is
  # made, by the block field or by a block that is drawn: an op has the number of the form
  # it was made in, and each has a higher one than those before it.
  defp number_forms(socket, uids) do
    number = System.unique_integer([:monotonic])
    {number, update(socket, :form_numbers, &Map.merge(&1, Map.from_keys(uids, number)))}
  end

  # The op chokepoint for this editor's own mutations (structural or
  # content). A rejected op means a caller drifted from the store — log it
  # loudly, keep the socket usable. An applied op is cast to the edit session.
  # Other editors' ops do not come through here: see
  # `handle_session_message/2`.
  # A synchronized translation's structure follows its source. Structural ops
  # from this editor are refused; `:replay` ops — reconnect recovery, an
  # applied recovery copy — replay what was already accepted.
  defp apply_block_op(socket, op, mode \\ :local)

  # A tab that does not edit changes nothing (`LiveView.Form.Tabs`): its
  # closed blocks send no edits, and what comes anyway (a shortcut, a
  # recovered form) is not applied.
  defp apply_block_op(%{assigns: %{tab_editing?: false}} = socket, op, _mode) do
    Logger.info(
      "BlockField (#{socket.assigns.block_field}) is in a tab that does not edit; #{inspect(elem(op, 0))} ignored"
    )

    socket
  end

  # Its editor is told, by the field and by the form (`without_session/2`). The block
  # shows what the field has, which is what a later save will hold.
  defp apply_block_op(%{assigns: %{edit_session: :failed, block_ops: ops}} = socket, op, _mode) do
    Logger.warning("BlockField (#{socket.assigns.block_field}) has no edit session; #{inspect(elem(op, 0))} ignored")
    roots = for uid <- Ops.op_uids(op), Ops.known?(ops, uid), uniq: true, do: Ops.root_of(ops, uid)
    refresh_roots(socket, roots, :force)
  end

  defp apply_block_op(%{assigns: %{source_locked: true}} = socket, op, mode)
       when mode in [:local, :recorded] and elem(op, 0) in @structural_ops,
       do: refuse_structure(socket, elem(op, 0))

  defp apply_block_op(socket, op, mode) do
    op = socket |> keyed(op) |> with_saved_ids(socket)
    shown = socket.assigns.block_ops

    case Ops.apply_op(shown, op, next_operation(socket)) do
      {:ok, ops_state} ->
        tell_saved_parts(socket, shown, ops_state)
        send_update(BrandoAdmin.Components.Form, id: socket.assigns.form_id, event: "draft_dirty")
        # The frontend editor's own edits, not ones synced from other editors.
        if mode in [:local, :recorded, :undo] and socket.assigns.focus, do: send(self(), {:frontend_edit, :dirty})

        socket
        |> assign_ops(ops_state)
        |> typed_over_again()
        |> blocks_changed(true)
        |> forget_undo(op, mode)
        |> submit_to_session(op)

      {:error, reason} ->
        Logger.error(
          "BlockField (#{socket.assigns.block_field}) rejected block op " <>
            "#{inspect(elem(op, 0))}: #{inspect(reason)}"
        )

        socket
    end
  end

  defp with_saved_ids(op, socket) do
    block = elem(op, 0) in [:set_field, :set_fields] && saved_block(socket, elem(op, 1))
    if block && moved?(socket, elem(op, 1)), do: Ops.with_ids_of(op, block), else: op
  end

  # Whether the block, or one it is in, is saved under another parent
  defp moved?(socket, uid) do
    case socket.assigns.block_ops.parents[uid] do
      nil -> false
      parent -> not saved_in?(socket, parent, uid) or moved?(socket, parent)
    end
  end

  defp saved_in?(socket, parent, uid),
    do: socket |> child_base_struct(parent) |> saved_children() |> Enum.any?(&(&1.uid == uid))

  defp refuse_structure(socket, what) do
    Logger.warning("BlockField (#{socket.assigns.block_field}) refused #{inspect(what)} in a synchronized translation")

    send(
      self(),
      {:toast, gettext("Blocks in this translation follow the source. Add, remove or move them in the source.")}
    )

    socket
  end

  # `root_order` is the render projection of the store — assigned together
  # with `block_ops` so they can never drift. `assign/3` no-ops on equal
  # values, so content-only ops (order list untouched, reference-equal) never
  # dirty `root_order` and typing never re-evaluates the shell comprehension.
  defp assign_ops(socket, ops_state) do
    socket
    |> tell_gone_media_drops(ops_state)
    |> assign(:block_ops, ops_state)
    |> assign(:root_order, ops_state.order)
    |> assign(:typed_in_gone, for(uid <- socket.assigns[:typed_in_gone] || [], not Ops.known?(ops_state, uid), do: uid))
    |> maybe_assign_starting_modules()
    |> notify_note_observers()
    |> tell_typed_over()
  end

  # What a colleague has in the place of what the form asks its editor about
  defp tell_typed_over(%{assigns: %{typed_over: offers, typed_over_told: told} = assigns} = socket) when offers != %{} do
    %{block_ops: ops, current_user: %{id: user_id}} = assigns

    items =
      for {offer, values} <- unsettled(offers, ops, user_id), into: %{} do
        items = TypedOver.in_blocks(values, assigns.entry_blocks || [], ops, user_id)
        {offer, for(item <- items, do: %{item | address: block_address(socket, item.address)})}
      end

    if items != told do
      message = [event: "typed_over", field: assigns.block_field, items: items]
      send_update(BrandoAdmin.Components.Form, [{:id, assigns.form_id} | message])
    end

    assign(socket, :typed_over_told, items)
  end

  defp tell_typed_over(socket), do: socket

  # Its editor has just made the change that says what they mean now
  defp typed_over_again(%{assigns: %{typed_over: offers} = assigns} = socket) when offers != %{} do
    left = unsettled(offers, assigns.block_ops, assigns.current_user.id)

    settled =
      for {offer, values} <- offers,
          {uid, value} <- values,
          value != left[offer][uid],
          do: {offer, block_address(socket, uid), left[offer][uid]}

    if settled != [],
      do: send_update(BrandoAdmin.Components.Form, id: assigns.form_id, event: "typed_over_again", settled: settled)

    assign(socket, :typed_over, left)
  end

  defp typed_over_again(socket), do: socket

  defp unsettled(offers, ops, user_id) do
    Map.new(offers, fn {offer, values} ->
      {offer,
       for({uid, value} <- values, left = TypedOver.unsettled(value, uid, ops, user_id), into: %{}, do: {uid, left})}
    end)
  end

  defp block_address(socket, uid), do: ["blocks", to_string(socket.assigns.block_field), uid]

  # A dropped file waits in the browser for the child made for it to be drawn
  # (`Brando.MediaDrop`). One that is gone never is.
  defp tell_gone_media_drops(socket, ops_state) do
    gone =
      for {uid, _} <- socket.assigns[:media_drop_pending] || %{},
          Ops.known?(socket.assigns.block_ops, uid) and not Ops.known?(ops_state, uid),
          do: uid

    if gone == [], do: socket, else: push_event(socket, "b:media_drop_gone", %{uids: gone})
  end

  # The modules an empty field offers to start with (see
  # `Brando.Content.StartingModules`). Looked up once, when the field is first
  # seen empty — at mount, or when its last block is deleted — and never for a
  # field that has blocks. The counts behind them are cached per site, field
  # and language, so the connected mount after the dead render reads no rows.
  defp maybe_assign_starting_modules(
         %{assigns: %{root_order: [], note_collection?: false, focus: nil, module_set: module_set} = assigns} = socket
       )
       when not is_map_key(assigns, :starting_modules) do
    %{block_module: block_module, entry: entry, opts: opts} = assigns

    modules =
      Brando.Content.StartingModules.list(block_module, ModulePicker.root_modules(module_set),
        language: Map.get(entry, :language),
        starts_with: opts[:starts_with]
      )

    schema = entry.__struct__

    socket
    |> assign(:starting_modules, modules)
    |> assign(:welcome_title, start_title(schema))
    |> assign(:welcome_lead, start_lead(schema, modules))
  end

  defp maybe_assign_starting_modules(socket), do: socket

  # "Start this case". A blueprint can word it for a language where the
  # phrase agrees with the noun ("Start et nytt prosjekt") by translating the
  # msgid `"Start this %{type}"` in its own Gettext domain; otherwise Brando's
  # string is used.
  defp start_title(schema) do
    type = String.downcase(Brando.Blueprint.get_singular(schema))
    blueprint_start_title(schema, type) || gettext("Start this %{type}", type: type)
  end

  defp blueprint_start_title(schema, type) do
    %{domain: domain, schema: schema_name} = schema.__naming__()
    gettext_domain = String.downcase("#{domain}_#{schema_name}")
    title = Gettext.dgettext(schema.__modules__().gettext, gettext_domain, "Start this %{type}", type: type)

    # Untranslated, Gettext returns the msgid itself
    if title != "Start this #{type}", do: title
  rescue
    _ -> nil
  end

  defp start_lead(schema, modules) do
    if Enum.any?(modules, &(&1.source == :first)),
      do: gettext("%{types} usually start with one of these.", types: Brando.Blueprint.get_plural(schema)),
      else: gettext("Pick a first block.")
  end

  # A tile is named for its action ("Start with Heading"); the container it
  # comes in and its count describe it.
  defp starting_module_description(id, index, tile) do
    [tile.container && "#{id}-starting-#{index}-container", tile.count && "#{id}-starting-#{index}-count"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> then(&if(&1 == "", do: nil, else: &1))
  end

  # A tile's name, as the module picker shows it. Names often lead with a
  # group ("Tekst | Oppsummeringsliste"): a no-break space keeps the bar with
  # the group, so a name that wraps breaks after it, not before.
  defp starting_module_name(module) do
    module.name
    |> ModulePicker.translate()
    |> String.replace(" | ", "\u00A0| ")
  end

  defp field_note_slots(socket) do
    Enum.map(socket.assigns.block_ops.order, &stored_root(socket, &1))
  end

  defp notify_note_observers(socket) do
    observers = socket.assigns[:note_observers] || %{}

    if map_size(observers) > 0 do
      slots = field_note_slots(socket)

      Enum.each(observers, fn {field, observer} ->
        items =
          slots
          |> CollectionLifecycle.unused_notes(field, observer.html)
          |> Enum.map(
            &%{uid: &1.uid, kind: :footnote, name: &1.slot_name, label: CollectionLifecycle.label(&1), restore?: true}
          )

        send_update(observer.reply_to, event: "notes", items: items)
      end)
    end

    socket
  end

  # Seed forms exist for one purpose: a Block component reads its form from
  # them ONCE at first mount (update/2 drops the assign afterwards). They are
  # only ever put (insert paths) or dropped (delete) — never reordered, never
  # reconciled. Structure lives in the op store alone.
  defp put_seed_form(socket, uid, form) do
    update(socket, :seed_forms, &Map.put(&1, uid, form))
  end

  # Post-save re-seed. Blocks own their forms, so refreshed persisted data
  # (fresh db ids for rows inserted by the save) must be handed to each
  # mounted component explicitly — `replace_form` is the ONLY sanctioned
  # parent→child form handoff after mount, and it cascades down the tree.
  # Without it, a save-and-continue-editing session would keep diffing
  # against pre-save nil-id data and churn child rows on the next save.
  #
  # `:changed` (after a save) skips the roots that provably hold the saved
  # rows already. Re-seeding one re-sends its whole form (~8 KB, one frame
  # per root) even when nothing in it changed — 1.1 MB for a save at 115
  # roots. See `holds_persisted?/2` for what "provably" means.
  defp reload_all_blocks(before, scope, left) do
    socket = assign(before, :restored_blocks, %{})
    user_id = socket.assigns.current_user.id
    block_module = socket.assigns.block_module
    entry_blocks = socket.assigns.entry_blocks || []
    waiting = waiting(socket)

    entry_blocks_forms =
      for row <- entry_blocks, row.block.uid not in waiting, do: to_change_form(block_module, row, %{}, user_id)

    base = Ops.from_entry_blocks(entry_blocks)
    shown = shown(socket)

    socket =
      case reload_state(assign(socket, :session_base, base), base, scope, left) do
        {:ok, socket, state} ->
          release_leaving(shown, state)
          reseed_from_state(socket, entry_blocks_forms, state, base)

        :no_session ->
          release_leaving(shown, base)
          reseed_from_rows(socket, entry_blocks_forms, base)
      end

    # Each that is drawn has a seed now
    socket |> assign(:drawn_forms, %{}) |> tell_meanwhile(before, scope, left) |> hold_back(shown)
  end

  # A colleague's deletion, or what another wrote, between what this save read and its end is
  # in what the session answered: its message is too old by then. What the save itself left
  # out is no news.
  defp tell_meanwhile(%{assigns: %{edit_session: %Replica{}}} = socket, before, :changed, left) when is_list(left) do
    %{block_ops: %{bins: bins} = now, left_out: left_out, current_user: %{id: me}} = socket.assigns
    %{block_ops: was, entry_blocks: rows} = before.assigns
    before = assign(before, :entry_blocks, before.assigns[:rows_before] || rows)

    for [uid | _] = uids <- Ops.gone_blocks(was, now),
        uid not in left_out,
        bin <- [bins[uid]],
        bin[:by] != me,
        reduce: settle_gone(socket, nil, true) do
      socket ->
        # Of what was deleted, what is saved by now is nobody's work
        authors = if bin, do: was.authors |> Map.drop(uids) |> Map.merge(bin.authors), else: was.authors
        tell_out(socket, uid, assign(before, :block_ops, %{was | authors: authors}), bin[:by])
    end
  end

  defp tell_meanwhile(socket, _before, _scope, _left), do: settle_gone(socket, nil, true)

  # An update moves the session onto the saved rows. A first save moves the
  # creation's session onto them, and the field goes on in the entry's with
  # what is unsaved there. What a working copy's save left unsaved is on offer
  # as a recovery copy (`Drafts.saved/3`). The field joins the others with what
  # was typed after that alone.
  defp reload_state(socket, base, :created, left) do
    with {:ok, socket, state} <- rebase_session(socket, left) do
      socket |> leave_session() |> join_session(held: state, wrote: Map.keys(base.statuses)) |> rejoined()
    end
  end

  defp reload_state(socket, _base, :changed, {:offered, offered}) do
    typed = typed_since(socket, Ground.stored(socket.assigns.entry_blocks || []), offered)
    socket = socket |> leave_session() |> join_session(rebase: true)
    rejoined(if(typed != [] and session(socket), do: make_again(socket, Enum.map(typed, &elem(&1, 0))), else: socket))
  end

  defp reload_state(socket, _base, :changed, left), do: rebase_session(socket, left)

  defp typed_since(%{assigns: %{edit_session: %Replica{session: session}} = assigns}, ground, offered)
       when offered != :unknown do
    case EditSession.fetch(session, assigns.block_field, purpose: :settle) do
      {:ok, %{state: state, base: copied}} -> Settlement.unsaved(state, offered, copied, ground)
      _ -> []
    end
  end

  defp typed_since(_socket, _ground, _offered), do: []

  # Ops that are not saved yet sit on top of the rows: the roots they touch, a
  # root a block was moved or removed from too, show the session's state, not the
  # rows.
  defp reseed_from_state(socket, entry_blocks_forms, state, base) do
    changed = Ops.changed_roots(base, state)

    forms =
      Map.new(entry_blocks_forms, fn form ->
        uid = get_form_block_uid(form)
        if uid in changed, do: {uid, materialized_form(socket, state, uid)}, else: {uid, form}
      end)

    again = for {uid, form} <- forms, uid in changed or not holds_persisted?(socket, form), do: form

    socket
    |> reseed(again)
    |> assign(:seed_forms, Map.merge(forms, seeds_for_new_roots(socket, state, waiting(socket) ++ Map.keys(forms))))
    |> assign_ops(state)
    |> clear_undo()
    |> blocks_changed(not Ops.pristine?(state, base))
  end

  defp reseed_from_rows(socket, entry_blocks_forms, base) do
    again = Enum.reject(entry_blocks_forms, &holds_persisted?(socket, &1))

    socket
    |> reseed(again)
    |> assign(:seed_forms, Map.new(entry_blocks_forms, &{get_form_block_uid(&1), &1}))
    |> assign_ops(base)
    # bin snapshots don't survive a save — the save deleted the underlying
    # rows, so their captured db ids are stale.
    |> clear_undo()
    |> blocks_changed(false)
  end

  defp reseed(socket, forms, opts \\ []) do
    for form <- forms, uid = get_form_block_uid(form), drawn?(socket, uid), reduce: socket do
      socket -> send_form(socket, uid, form, opts)
    end
  end

  # Whether the mounted root behind `form` (freshly loaded after a save)
  # already holds exactly that row, so re-seeding it would change nothing.
  # All three are required; a root failing any of them is re-seeded:
  #
  #   * The store has no diff for the root or anything under it, so the
  #     mounted form is still its seed form. An edited root keeps a form
  #     rebased on pre-save data even when its values were saved verbatim.
  #   * The row it was seeded from snapshots equal to the reloaded row — ids,
  #     sequence, children, vars and refs included. A form whose data is a
  #     stale row (a reorder shifted its sequence, a child got an id) is not
  #     the saved entry, even where that difference is ignored at save time.
  #   * What the editor would save for it — the store's materialization cast
  #     onto the seeded row, exactly what the save cast — equals it too. That
  #     catches structure the editor shows but the save did not persist.
  defp holds_persisted?(socket, form) do
    alias Brando.Drafts.Params

    uid = get_form_block_uid(form)
    ops = socket.assigns.block_ops

    with %{source: %Changeset{data: seeded_row} = seed} <-
           socket.assigns.seed_forms[uid] || socket.assigns.drawn_forms[uid],
         :persisted <- Map.get(ops.statuses, uid),
         false <- Enum.any?([uid | Ops.descendants(ops, uid)], &Map.has_key?(ops.diffs, &1)),
         saved = Params.snapshot(form.source),
         true <- Params.snapshot(seed) == saved,
         true <- uid in ops.order do
      params = root_params(socket, ops, uid)
      held = socket.assigns.block_module.changeset(seeded_row, params, socket.assigns.current_user.id, true)
      Params.snapshot(held) == saved
    else
      _ -> false
    end
  end

  # Capture the doomed subtree for undo BEFORE the delete tears it down.
  # Local deletes only — the deleting editor gets the undo toast; the restore
  # is an op, so every editor's store resurrects the block (leaving a uid in
  # a remote `deleted` list would kill the rows again on their next save).
  defp stash_in_bin(socket, uid) do
    ops = socket.assigns.block_ops

    if Ops.known?(ops, uid) do
      update(socket, :block_bin, &[Ops.bin_snapshot(ops, uid) | &1])
    else
      socket
    end
  end

  # A delete with its snapshot in the bin, and its ⌘Z entry after it
  defp recorded_delete(socket, uid, delete) do
    stashed? = Ops.known?(socket.assigns.block_ops, uid)
    socket = socket |> stash_in_bin(uid) |> delete.()
    if stashed?, do: push_undo(socket, :delete), else: socket
  end

  # Structural changes of this editor's the stacks do not record empty them:
  # ⌘Z must not step over them to an older change. `:recorded` ops are the
  # ones the undo stack records, `:undo` the ones undo and redo apply.
  @unrecorded_structure @structural_ops ++ [:restore, :carry, :replace_state]

  defp forget_undo(socket, _op, mode) when mode in [:recorded, :undo], do: socket
  # This editor's own restore of a delete (the toast's Undo, or ⌘Z)
  defp forget_undo(socket, {:restore, _}, mode) when mode != :remote, do: socket
  # Another editor's change: each entry checks, when it is undone or redone,
  # that what it would put back is still as it left it (`revert_structure/2`)
  defp forget_undo(socket, _op, :remote), do: socket
  defp forget_undo(socket, op, _mode) when elem(op, 0) in @unrecorded_structure, do: drop_history(socket)
  defp forget_undo(socket, _op, _mode), do: socket

  defp clear_undo(socket), do: socket |> assign(:block_bin, []) |> drop_history()
  defp drop_history(socket), do: assign(socket, undo_stack: [], redo_stack: [], move_notice: nil)

  # A new change of this editor's: what was undone before it cannot be redone
  defp push_undo(%{assigns: %{source_locked: true}} = socket, _entry), do: socket
  defp push_undo(socket, entry), do: socket |> assign(:redo_stack, []) |> stack_undo(entry)

  # `at` orders the changes of every block field in the form, for ⌘Z. A move
  # shows its notice while it is the newest change.
  defp stack_undo(socket, entry) do
    at = System.unique_integer([:positive, :monotonic])

    socket
    |> update(:undo_stack, &[{entry, at} | &1])
    |> assign(:move_notice, if(entry == :delete, do: nil, else: at))
  end

  defp stack_redo(socket, entry),
    do: update(socket, :redo_stack, &[{entry, System.unique_integer([:positive, :monotonic])} | &1])

  defp drop_newest_delete(stack) do
    case Enum.find_index(stack, &match?({:delete, _at}, &1)) do
      nil -> stack
      index -> List.delete_at(stack, index)
    end
  end

  # A root block moved, recorded as the op that moves it back: between the
  # blocks it left, while it still sits between the ones it went to
  defp recorded_root_move(socket, uid, to) do
    case Ops.neighbours(socket.assigns.block_ops.order, uid) do
      nil ->
        apply_block_op(socket, {:move, uid, to})

      left ->
        socket = apply_block_op(socket, {:move, uid, to}, :recorded)

        case Ops.neighbours(socket.assigns.block_ops.order, uid) do
          ^left -> socket
          went -> push_undo(socket, {:move, uid, left, went})
        end
    end
  end

  # A child put elsewhere among its siblings
  defp reorder_child(socket, parent_uid, uid, to) do
    order = siblings(socket, parent_uid)

    if uid in order do
      socket = recorded_reorder(socket, parent_uid, order |> List.delete(uid) |> List.insert_at(to, uid))
      show_order(socket, parent_uid)
      refresh_live_preview(socket)
    else
      socket
    end
  end

  defp show_order(socket, parent_uid) do
    parent = component_id(socket.assigns.block_ops, parent_uid)
    send_update(Block, id: parent, event: "reorder_children", uids: siblings(socket, parent_uid))
  end

  # Undoes or redoes a move or reorder from the stacks: the entry is the op
  # to send, one that holds only while the blocks it depends on stand as the
  # change left them (`Ops.apply_op/2`). Checked here first, and again by the
  # session, which refuses it if another editor's op reached it first
  # (`note_revert/2`); either way it is `:conflict`, since putting the block
  # back by a guess would move theirs. Gives the entry that reverts it in
  # turn. Children belong to their mounted root, which takes them in the new
  # order through `replace_form`, as a restored child does.
  defp revert_structure(socket, op, direction) do
    ops = socket.assigns.block_ops

    sent = sent_seq(socket)

    with {:ok, _} <- Ops.apply_op(ops, op),
         socket = apply_block_op(socket, op, :undo),
         false <- socket.assigns.block_ops == ops do
      {:ok, socket |> note_revert(sent, direction) |> reverted(op), reverse(op)}
    else
      {:error, _} -> :conflict
      true -> :unchanged
    end
  end

  # The newest change in this field undone, or the move undone last made again
  defp undo_newest(socket) do
    case socket.assigns.undo_stack do
      [] ->
        {:noreply, socket}

      [{:delete, _at} | _] ->
        handle_event("restore_block", %{}, socket)

      [{entry, _at} | rest] ->
        case revert_structure(assign(socket, undo_stack: rest, move_notice: nil), entry, :undo) do
          {:ok, socket, back} -> {:noreply, stack_redo(socket, back)}
          :conflict -> {:noreply, refuse_revert(socket, :undo)}
          :unchanged -> {:noreply, socket}
        end
    end
  end

  defp redo_newest(socket) do
    case socket.assigns.redo_stack do
      [] ->
        {:noreply, socket}

      [{entry, _at} | rest] ->
        case revert_structure(assign(socket, :redo_stack, rest), entry, :redo) do
          {:ok, socket, back} -> {:noreply, stack_undo(socket, back)}
          :conflict -> {:noreply, refuse_revert(socket, :redo)}
          :unchanged -> {:noreply, socket}
        end
    end
  end

  # An undo or redo sent to the session and not yet confirmed
  defp revert_pending?(%{assigns: %{edit_session: %Replica{pending: pending}, reverts: reverts}}),
    do: Enum.any?(pending, fn {seq, _op} -> Map.has_key?(reverts, seq) end)

  defp revert_pending?(_socket), do: false

  defp reverted(socket, {:move, uid, _to, _from}) do
    socket
    |> refresh_live_preview()
    |> maybe_rebuild_outline()
    |> push_event("b:visit_block", %{uid: uid})
  end

  defp reverted(socket, {:reorder_children, parent_uid, _target, _expected}) do
    updated_ops = socket.assigns.block_ops
    root_uid = Ops.root_of(updated_ops, parent_uid)

    socket
    |> reseed([materialized_form(socket, updated_ops, root_uid)], remount_js: true)
    |> refresh_live_preview()
    |> maybe_rebuild_outline()
    |> push_event("b:visit_block", %{uid: parent_uid})
  end

  defp reverse({:move, uid, to, from}), do: {:move, uid, from, to}
  defp reverse({:reorder_children, parent_uid, target, expected}), do: {:reorder_children, parent_uid, expected, target}

  defp sent_seq(%{assigns: %{edit_session: %Replica{seq: seq}}}), do: seq
  defp sent_seq(_socket), do: nil

  # The session refuses an undo or redo another editor's op got to first:
  # remember which this one was, by the sequence number it went with (when
  # it went: the last one was `before`), to say so as `refuse_revert/2`
  # does. Only the ops still unconfirmed are kept.
  defp note_revert(%{assigns: %{edit_session: %Replica{seq: seq, pending: pending}}} = socket, before, direction)
       when is_integer(before) and seq > before do
    unconfirmed = MapSet.new(pending, &elem(&1, 0))
    reverts = socket.assigns.reverts |> Map.filter(fn {s, _} -> s in unconfirmed end) |> Map.put(seq, direction)
    assign(socket, :reverts, reverts)
  end

  defp note_revert(socket, _before, _direction), do: socket

  # Neither undone nor redone: the next ⌘Z would step over this change, so
  # nothing older is undone either
  defp refuse_revert(socket, :undo) do
    send(self(), {:toast, gettext("Another editor has changed the blocks here since, so the move was not undone.")})
    drop_history(socket)
  end

  defp refuse_revert(socket, :redo) do
    send(self(), {:toast, gettext("Another editor has changed the blocks here since, so the move was not redone.")})
    drop_history(socket)
  end

  # A deleted block ⌘Z or the bin's Undo could not put back, here or in the
  # session: it stays in the bin, below the others, so the next Undo or ⌘Z
  # goes on to them and to older changes. Its ⌘Z entry is gone; the bin's
  # Undo tries it again once it is the last.
  defp keep_in_bin(socket, snapshot, reason) do
    Logger.warning("BlockField (#{socket.assigns.block_field}) could not restore deleted block: #{inspect(reason)}")
    send(self(), {:toast, restore_failed(reason)})
    update(socket, :block_bin, &(&1 ++ [snapshot]))
  end

  defp restore_failed({:unknown_parent, _uid}),
    do: gettext("Another editor removed the block it was in, so the deleted block was not put back.")

  defp restore_failed(:read_only), do: gettext("You do not have permission for this action.")

  defp restore_failed(_reason), do: gettext("The deleted block could not be put back.")

  defp undo_at([{_entry, at} | _]), do: at
  defp undo_at([]), do: nil

  # The newest change, when it is a move with its notice still up
  defp move_notice?(move_notice, undo_stack), do: move_notice != nil and move_notice == undo_at(undo_stack)

  defp maybe_rebuild_outline(%{assigns: %{outline_items: []}} = socket), do: socket
  defp maybe_rebuild_outline(socket), do: rebuild_outline_items(socket)

  # Undo a delete: replay the bin snapshot into the op store (a `{:restore,
  # snapshot}` op), then bring the block back on screen. A restored ROOT
  # mounts a fresh component from its re-materialized seed form (the shell
  # comprehension picks it up from ops.order); a restored CHILD lives inside a
  # mounted parent that owns its form, so the root gets the `replace_form`
  # cascade + remount push — the same path remote ops use (the only
  # sanctioned post-mount form handoff).
  defp put_back(socket, op) do
    {uid, child?} =
      case op do
        {:restore, %{uids: [uid | _], location: location}} -> {uid, elem(location, 0) == :child}
        {:insert_child, _parent, uid, _at, _params, _authors} -> {uid, true}
        {:insert, uid, _at, _params, _authors} -> {uid, false}
      end

    with {:ok, updated_ops} <- Ops.apply_op(socket.assigns.block_ops, op) do
      root_uid = Ops.root_of(updated_ops, uid)
      new_form = materialized_form(socket, updated_ops, root_uid)
      socket = socket |> put_seed_form(root_uid, new_form) |> apply_block_op(op, :replay)
      socket = if child?, do: reseed(socket, [new_form], remount_js: true), else: socket
      {:ok, refresh_live_preview(socket), uid}
    end
  end

  defp delete_block(socket, uid) do
    shown = socket.assigns.block_ops
    socket = recorded_delete(socket, uid, &apply_block_op(&1, {:delete, uid}, :recorded))

    if Ops.known?(shown, uid) and not Ops.known?(socket.assigns.block_ops, uid) do
      if parent_uid = shown.parents[uid],
        do: send_update(Block, id: component_id(shown, parent_uid), event: "release_children", uids: [uid])

      left_with?(socket, [uid | Ops.descendants(shown, uid)])
      socket |> update(:seed_forms, &Map.delete(&1, uid)) |> refresh_live_preview()
    else
      socket
    end
  end

  # A reorder of a parent's children, remembered for ⌘Z when it only
  # reordered them (a move to another parent changes which children it has).
  defp recorded_reorder(socket, parent_uid, uids) do
    before = siblings(socket, parent_uid)
    socket = apply_block_op(socket, {:reorder_children, parent_uid, uids}, :recorded)
    now = siblings(socket, parent_uid)

    cond do
      now == before -> socket
      Enum.sort(now) == Enum.sort(before) -> push_undo(socket, {:reorder_children, parent_uid, before, now})
      true -> drop_history(socket)
    end
  end

  defp get_form_block_uid(form) do
    block_cs = Changeset.get_assoc(form.source, :block)
    Changeset.get_field(block_cs, :uid)
  end

  # The shells the keyed :for renders: order is the op store's projection,
  # the form is the per-uid mount seed. Every insert path puts a seed before
  # applying its op: a root without one waits for its turn ("Drawn in turn").
  defp focus_shells(root_order, seed_forms, %{root: root}) do
    root_order
    |> root_shells(seed_forms)
    |> Enum.filter(fn {uid, _, _} -> uid == root end)
  end

  defp root_shells(root_order, seed_forms) do
    root_order
    |> Enum.with_index()
    |> Enum.map(fn {uid, list_index} -> {uid, seed_forms[uid], list_index} end)
  end

  # What a root mounts its own blocks from
  defp seeded_children(nil), do: []
  defp seeded_children(entry_block_form), do: Block.Render.nested_block_form(entry_block_form)[:children].value

  # reposition a main block
  @locked_client_events ~w(reposition paste_block_at_end restore_block outline_root_reposition outline_reposition start_from_template
                           insert_starting_module undo_structure redo_structure)

  def handle_event(event, _params, %{assigns: %{source_locked: true}} = socket) when event in @locked_client_events,
    do: {:noreply, refuse_structure(socket, event)}

  # The page goes to the block `to`, or has room for the next ones.
  def handle_event("more_blocks", params, socket) do
    socket = draw_next(socket, params["to"])
    {:reply, %{left: length(waiting(socket))}, socket}
  end

  def handle_event("reposition", %{"new" => new_idx, "old" => old_idx}, socket) when new_idx == old_idx do
    # same index, no move needed
    {:noreply, socket}
  end

  def handle_event("reposition", %{"uid" => uid, "new" => new_idx, "old" => _old_idx}, socket) do
    socket
    |> recorded_root_move(uid, new_idx)
    |> refresh_live_preview()
    |> then(&{:noreply, &1})
  end

  # "Start from a template", offered while the field is empty: each of the
  # template's root blocks goes in as a copy, as pasting it would. Only a
  # template this field offers, and only into an empty field, so a stale
  # click can't pour a second set of blocks into a page being written.
  def handle_event("start_from_template", %{"id" => id}, socket) do
    with true <- socket.assigns.block_ops.order == [],
         {template_id, ""} <- Integer.parse(to_string(id)),
         true <- Enum.any?(socket.assigns.templates, &(&1.id == template_id)) do
      blocks = template_id |> Brando.Content.StartingTemplates.blocks() |> Enum.with_index()

      add =
        &Enum.reduce(blocks, &1, fn {block, sequence}, acc ->
          insert_pasted_root_block(acc, Changeset.change(block), sequence)
        end)

      {:noreply, if_allowed(socket, nil, add)}
    else
      _ -> {:noreply, socket}
    end
  end

  # A starting module (`@starting_modules`), offered while the field is empty:
  # the module goes in first, the same way the module picker inserts it, or
  # with the container it usually starts in. Only a tile this field offers,
  # and only into an empty field, as with templates.
  def handle_event("insert_starting_module", %{"module" => module_ref} = params, socket) do
    container_ref = params["container"] |> to_string() |> String.trim() |> then(&if(&1 == "", do: nil, else: &1))

    offered? =
      Enum.any?(
        socket.assigns[:starting_modules] || [],
        &(&1.module_ref == module_ref and &1.container_ref == container_ref)
      )

    cond do
      socket.assigns.block_ops.order != [] or not offered? ->
        {:noreply, socket}

      container_ref ->
        {:noreply, if_allowed(socket, nil, &insert_root_container_with_module(&1, container_ref, module_ref))}

      true ->
        {:noreply, insert_root_module(socket, module_ref, 0)}
    end
  end

  def handle_event("paste_block_at_end", _, socket) do
    {:noreply, paste_block(socket, nil, length(socket.assigns.root_order))}
  end

  # A paste never consumes the clipboard — copying once and pasting into
  # several spots, or several entries, is the point of it living in the cache
  # — so this is the way out. Cheap by construction: `data-paste-allow` is one
  # attribute on this component's own root, so dropping the clipboard hides
  # every root/container paste button without touching a single block.
  def handle_event("clear_clipboard", _, socket) do
    Brando.Cache.del(clipboard_key(socket.assigns.current_user.id))
    {:noreply, assign_clipboard_meta(socket, nil)}
  end

  # Undo the most recent delete (LIFO — a parent deleted after its child
  # restores first, so the child's snapshot finds its parent again).
  def handle_event("restore_block", _, socket) do
    case revert_pending?(socket) || socket.assigns.block_bin do
      # An undo or redo still waits for the session, and this restore would
      # get ahead of it, were it refused
      true ->
        {:noreply, socket}

      [] ->
        {:noreply, socket}

      [snapshot | rest] ->
        taken = socket |> assign(:block_bin, rest) |> update(:undo_stack, &drop_newest_delete/1)

        # Redo does not delete it again, and would step over the restore
        case put_back(assign(taken, :redo_stack, []), {:restore, snapshot}) do
          {:ok, socket, uid} ->
            {:noreply, push_event(socket, "b:visit_block", %{uid: uid})}

          {:error, reason} ->
            {:noreply, keep_in_bin(taken, snapshot, reason)}
        end
    end
  end

  def handle_event("clear_block_bin", _, socket) do
    {:noreply,
     socket
     |> assign(:block_bin, [])
     |> update(:undo_stack, fn stack -> Enum.reject(stack, &match?({:delete, _at}, &1)) end)}
  end

  # ⌘Z outside a text field, or a move notice's Undo: the newest structural
  # change in this field
  # The notice names its move (`at`): a second click, sent before the first
  # one's change reached the page, finds a newer entry and does nothing.
  def handle_event("undo_structure", %{"at" => at}, socket) do
    if at == to_string(undo_at(socket.assigns.undo_stack)),
      do: handle_event("undo_structure", %{}, socket),
      else: {:noreply, socket}
  end

  # An undo or redo the session has not confirmed yet holds the next back:
  # were it refused, the next would undo an older change behind it.
  def handle_event("undo_structure", _, socket) do
    if revert_pending?(socket), do: {:noreply, socket}, else: undo_newest(socket)
  end

  # ⌘⇧Z outside a text field: the move undone last, made again
  def handle_event("redo_structure", _, socket) do
    if revert_pending?(socket), do: {:noreply, socket}, else: redo_newest(socket)
  end

  def handle_event("dismiss_move_notice", _, socket) do
    {:noreply, assign(socket, :move_notice, nil)}
  end

  # Outline: rebuild items when drawer opens
  def handle_event("rebuild_outline", _, socket) do
    {:noreply, rebuild_outline_items(socket)}
  end

  # Collapse/expand: root blocks only
  def handle_event("collapse_root_blocks", _, socket),
    do: {:noreply, set_collapsed(socket, stored_blocks(socket, socket.assigns.root_order), true)}

  def handle_event("expand_root_blocks", _, socket),
    do: {:noreply, set_collapsed(socket, stored_blocks(socket, socket.assigns.root_order), false)}

  # Collapse/expand: multi block children only
  def handle_event("collapse_multi_children", _, socket),
    do: {:noreply, set_collapsed(socket, multi_children(socket), true)}

  def handle_event("expand_multi_children", _, socket),
    do: {:noreply, set_collapsed(socket, multi_children(socket), false)}

  # Outline: root block reorder
  def handle_event("outline_root_reposition", %{"new" => new_idx, "old" => old_idx}, socket)
      when new_idx == old_idx do
    {:noreply, socket}
  end

  def handle_event("outline_root_reposition", %{"uid" => uid, "new" => new_idx, "old" => _old_idx}, socket) do
    socket
    |> recorded_root_move(uid, new_idx)
    |> refresh_live_preview()
    |> rebuild_outline_items()
    |> then(&{:noreply, &1})
  end

  # Outline: child reorder or cross-parent move
  # Back where it was. A child dropped into another parent at the index it
  # left is a move all the same.
  def handle_event(
        "outline_reposition",
        %{"new" => index, "old" => index, "from" => %{"parentUid" => parent}, "to" => %{"parentUid" => parent}},
        socket
      ) do
    {:noreply, socket}
  end

  # The upload handed to a child made for a dropped file has settled
  # (`Brando.MediaDrop`). After a failure or a cancel the child goes again,
  # wherever it has moved, while it is exactly as the drop built it; a child
  # changed since stays, and the editor is told. Either way, and after a
  # success, the child is no longer pending. Only the upload handed to the
  # child, by its token, settles it.
  def handle_event("media_drop_settled", %{"uid" => uid, "token" => token} = params, socket)
      when is_binary(uid) and is_binary(token) do
    case socket.assigns.media_drop_pending do
      %{^uid => %{token: ^token, built: built}} ->
        socket = update(socket, :media_drop_pending, &Map.delete(&1, uid))
        {:noreply, if(params["failed"] == true, do: media_drop_failed(socket, uid, built, params), else: socket)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("outline_reposition", params, socket) do
    from_parent_uid = get_in(params, ["from", "parentUid"])
    to_parent_uid = get_in(params, ["to", "parentUid"])
    uid = params["uid"]
    new_idx = params["new"]

    if from_parent_uid == to_parent_uid do
      {:noreply, socket |> reorder_child(from_parent_uid, uid, new_idx) |> rebuild_outline_items()}
    else
      {:noreply, move_child(socket, uid, to_parent_uid, new_idx, from_parent_uid)}
    end
  end

  def handle_event("show_block_picker", _, socket) do
    # message block picker
    block_picker_id = "block-field-#{socket.assigns.block_field}-module-picker"
    module_set = socket.assigns.module_set

    send_update(ModulePicker,
      id: block_picker_id,
      event: :show_module_picker,
      filter: %{parent_id: nil, namespace: module_set},
      module_set: module_set,
      type: :module,
      sequence: :end,
      parent_uid: nil
    )

    {:noreply, socket}
  end

  # An old page (`Form.OldPages`) still sends its blocks when it is back. The
  # session has them. TODO: remove in 0.56
  def handle_event("recover_blocks", _params, socket), do: {:reply, %{recovered: []}, socket}

  # Structural changes update the preview directly — sequence is derived
  # from list order at materialization, so there is no per-block restamp
  # round-trip (nor an ack barrier) to wait for.
  defp refresh_live_preview(socket) do
    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "update_live_preview"
    )

    socket
  end

  attr :footnotes?, :boolean, default: false

  # A field without its session (`without_session/2`)
  defp closed_note(assigns) do
    ~H"""
    <p class="blocks-closed-note" role="alert" data-testid="blocks-closed">
      <%= if @footnotes? do %>
        {gettext(
          "The footnotes can't be edited right now. What you typed in them is kept as a recovery copy. Reload the page to go on."
        )}
      <% else %>
        {gettext(
          "The blocks can't be edited right now. What you typed in them is kept as a recovery copy. Reload the page to go on."
        )}
      <% end %>
    </p>
    """
  end

  # Frontend edit mode: the root holding the selected block, and nothing
  # around it. Structure (adding, moving and removing roots) belongs to the
  # full editor. See `BrandoAdmin.Components.Form.FrontendEditor`.
  def render(%{focus: %{}} = assigns) do
    ~H"""
    <div
      id={"#{@id}-wrapper"}
      phx-hook="Brando.BlockField"
      class={["blocks-wrapper is-frontend-focus", @source_locked && "is-source-locked"]}
      data-site={@site_key}
      data-block-field={"#{@form_name}[#{@block_field}]"}
      data-paste-allow={Block.Render.paste_allow(@clipboard_meta)}
      data-undo-at={undo_at(@undo_stack)}
      data-undo={JS.push("undo_structure", target: @myself)}
      data-redo-at={undo_at(@redo_stack)}
      data-redo={JS.push("redo_structure", target: @myself)}
    >
      <p :if={@source_locked && @focus.root} class="blocks-source-note">
        {gettext("Blocks, their order and media follow the source. Edit the text here.")}
      </p>
      <.closed_note :if={@closed?} />
      <div class="blocks-content" inert={@closed?}>
        <.live_component
          :if={@focus.root}
          module={BrandoAdmin.Components.Form.BlockField.ModulePicker}
          id={"block-field-#{@block_field}-module-picker"}
          target={@myself}
          templates={[]}
          hide_fragments={false}
          hide_sections={false}
        />
        <div id={"block-field-#{@block_field}"}>
          <div
            :for={{uid, entry_block_form, list_index} <- focus_shells(@root_order, @seed_forms, @focus)}
            :key={uid}
            id={"base-#{uid}"}
            data-id={entry_block_form && entry_block_form[:id].value}
            data-uid={uid}
            class="entry-block"
          >
            <.live_component
              module={Block}
              id={"block-#{uid}"}
              list_index={list_index}
              block_module={@block_module}
              block_field={@block_field}
              children={seeded_children(entry_block_form)}
              parent_ref={{__MODULE__, @id}}
              parent_uid={}
              parent_path={[]}
              module_set={@module_set}
              entry={@entry}
              form={entry_block_form}
              form_id={@form_id}
              current_user_id={@current_user.id}
              current_user_superuser={@current_user_superuser}
              belongs_to={:root}
              slot_open={@open_slot_uid == uid}
              slot_title={@slot_title}
              paste_multi_module_id={@paste_multi_module_id}
              live_preview_active?={@live_preview_active?}
              live_preview_cache_key={@live_preview_cache_key}
              focus={@focus}
              level={0}
              source_locked={@source_locked}
            />
          </div>
        </div>
        <.undo_notice
          block_field={@block_field}
          block_bin={@block_bin}
          move_notice?={move_notice?(@move_notice, @undo_stack)}
          move_at={@move_notice}
          myself={@myself}
        />
      </div>
    </div>
    """
  end

  def render(assigns) do
    # A hint mounted on insert or removal starts with the current state.
    # Later changes reach it directly in blocks_changed/2.
    assigns = Map.put(assigns, :hint_seed, assigns.blocks_changed?)

    ~H"""
    <div
      id={"#{@id}-wrapper"}
      phx-hook="Brando.BlockField"
      hidden={@hidden}
      data-closed={!@tab_editing?}
      tabindex={!@tab_editing? && "-1"}
      class={["blocks-wrapper", @note_collection? && "footnote-storage", @source_locked && "is-source-locked"]}
      data-site={@site_key}
      data-block-field={"#{@form_name}[#{@block_field}]"}
      data-paste-allow={Block.Render.paste_allow(@clipboard_meta)}
      data-undo-at={undo_at(@undo_stack)}
      data-undo={JS.push("undo_structure", target: @myself)}
      data-redo-at={undo_at(@redo_stack)}
      data-redo={JS.push("redo_structure", target: @myself)}
    >
      <div :if={!@note_collection?} class="label-wrapper">
        <label class="control-label" data-field-presence={"#{@form_name}[#{@block_field}]"}>
          <span>{gettext("Blocks")}</span>
          <div class="field-presence" phx-update="ignore" id={"#{@form_name}[#{@block_field}]-field-presence"}></div>
        </label>
        <div class="block-field-header-actions" inert={@closed?}>
          <%!-- With blocks, Build with AI sits by the label; an empty field
              offers it in its card instead, so it is never shown twice. --%>
          <div :if={@assistant? && @root_order != []} class="block-field-assistant">
            <.live_component
              :if={@entry.id}
              module={AssistantHint}
              id={@id}
              class="block-field-assistant-hint"
              seed={@hint_seed}
            />
            <span :if={!@entry.id} class="block-field-assistant-hint">
              {gettext("Save the entry to build it with AI")}
            </span>
            <AIAction.button
              :if={@entry.id}
              href={assistant_url(@entry, @block_field)}
              target="_blank"
              rel="noopener"
              size={:compact}
              data-testid="build-with-ai"
            >
              {gettext("Build with AI")}
            </AIAction.button>
            <AIAction.button :if={!@entry.id} size={:compact} disabled data-testid="build-with-ai">
              {gettext("Build with AI")}
            </AIAction.button>
          </div>
          <div :if={@root_order != [] or @clipboard_meta} class="blocks-actions">
            <div
              id={"block-field-#{@block_field}-config"}
              class="block-field-dropdown"
              phx-hook="Brando.FloatingDropdown"
              data-placement="bottom-end"
            >
              <button
                type="button"
                class="block-field-dropdown-toggle"
                aria-haspopup="menu"
                aria-expanded="false"
                aria-controls={"block-field-#{@block_field}-actions-dropdown"}
                popovertarget={"block-field-#{@block_field}-actions-dropdown"}
              >
                <.icon name="settings-2" />
                {gettext("Config")}
                <.icon name="chevron-down" />
              </button>
              <ul
                class="block-field-dropdown-content"
                popover="auto"
                data-floating-dropdown
                id={"block-field-#{@block_field}-actions-dropdown"}
              >
                <%= if @root_order != [] do %>
                  <li>
                    <button
                      type="button"
                      class="menu-item"
                      phx-click={
                        JS.push("rebuild_outline", target: @myself)
                        |> toggle_drawer("#block-field-#{@block_field}-outline")
                      }
                    >
                      <.icon name="text-align-start" /> {gettext("Block outline")}
                    </button>
                  </li>
                  <li class="menu-separator"></li>
                  <li>
                    <button
                      type="button"
                      class="menu-item"
                      phx-click="collapse_root_blocks"
                      phx-target={@myself}
                    >
                      <.icon name="eye-off" /> {gettext("Collapse root blocks")}
                    </button>
                  </li>
                  <li>
                    <button
                      type="button"
                      class="menu-item"
                      phx-click="expand_root_blocks"
                      phx-target={@myself}
                    >
                      <.icon name="eye" /> {gettext("Expand root blocks")}
                    </button>
                  </li>
                  <li>
                    <button
                      type="button"
                      class="menu-item"
                      phx-click="collapse_multi_children"
                      phx-target={@myself}
                    >
                      <.icon name="eye-off" /> {gettext("Collapse multi blocks")}
                    </button>
                  </li>
                  <li>
                    <button
                      type="button"
                      class="menu-item"
                      phx-click="expand_multi_children"
                      phx-target={@myself}
                    >
                      <.icon name="eye" /> {gettext("Expand multi blocks")}
                    </button>
                  </li>
                <% end %>
                <li :if={@clipboard_meta && @root_order != []} class="menu-separator"></li>
                <li :if={@clipboard_meta}>
                  <button
                    type="button"
                    class="menu-item"
                    phx-click="clear_clipboard"
                    phx-target={@myself}
                    data-testid="clear-clipboard"
                  >
                    <.icon name="clipboard-check" />
                    {gettext("Clear clipboard")}
                    <span :if={@clipboard_meta.label} class="menu-item-hint block-field-clipboard-label">
                      {@clipboard_meta.label}
                    </span>
                  </button>
                </li>
              </ul>
            </div>
          </div>
        </div>
      </div>
      <p :if={@source_locked} class="blocks-source-note">
        {gettext("Blocks, their order and media follow the source. Edit the text here.")}
        <.link :if={@source_url} navigate={@source_url}>{gettext("Change structure in the source")}</.link>
      </p>
      <.closed_note :if={@closed?} footnotes?={@note_collection?} />
      <div
        class={["blocks-content", @root_order == [] && !@note_collection? && !@source_locked && "is-empty"]}
        inert={@closed?}
      >
        <.live_component
          module={BrandoAdmin.Components.Form.BlockField.ModulePicker}
          id={"block-field-#{@block_field}-module-picker"}
          target={@myself}
          templates={[]}
          hide_fragments={false}
          hide_sections={false}
        />
        <%= if @root_order == [] && !@note_collection? && !@source_locked do %>
          <section class="blocks-welcome" data-testid="blocks-welcome" aria-labelledby={"#{@id}-welcome-title"}>
            <%= if @templates != [] do %>
              <h3 id={"#{@id}-welcome-title"}>{gettext("Start from a template")}</h3>
              <div class="blocks-welcome-templates">
                <button
                  :for={template <- @templates}
                  type="button"
                  class="blocks-welcome-template"
                  phx-click="start_from_template"
                  phx-value-id={template.id}
                  phx-target={@myself}
                  data-testid="start-from-template"
                  title={Enum.map_join(template.modules, " · ", &(Brando.Type.I18nString.localized(&1.name) || "–"))}
                >
                  <span class="blocks-welcome-stack" aria-hidden="true">
                    <span :for={_block <- Enum.take(template.modules, 5)}></span>
                  </span>
                  <strong>{template.name}</strong>
                  <span :if={template.instructions not in [nil, ""]} class="blocks-welcome-instructions">
                    {template.instructions}
                  </span>
                  <small>
                    {ngettext("%{count} block", "%{count} blocks", template.block_count, count: template.block_count)}
                  </small>
                </button>
              </div>
              <h4 :if={@starting_modules != []} class="blocks-welcome-or">{gettext("Or start with a block")}</h4>
            <% else %>
              <h3 id={"#{@id}-welcome-title"}>{@welcome_title}</h3>
              <p class="blocks-welcome-lead">{@welcome_lead}</p>
            <% end %>

            <div :if={@starting_modules != []} class="blocks-welcome-modules">
              <button
                :for={{tile, index} <- Enum.with_index(@starting_modules)}
                type="button"
                class={["blocks-welcome-module", "is-#{tile.source}"]}
                aria-label={gettext("Start with %{module}", module: ModulePicker.translate(tile.module.name))}
                aria-describedby={starting_module_description(@id, index, tile)}
                phx-click="insert_starting_module"
                phx-value-module={tile.module_ref}
                phx-value-container={tile.container_ref}
                phx-target={@myself}
                data-testid="starting-module"
                data-source={tile.source}
                data-module-ref={tile.module_ref}
                data-container-ref={tile.container_ref}
                data-first-count={tile.count}
                data-of={tile.of}
              >
                <.icon name={ModulePicker.module_icon(tile.module)} />
                <span
                  :if={tile.container}
                  id={"#{@id}-starting-#{index}-container"}
                  class="blocks-welcome-module-container"
                >
                  {tile.container.name}
                </span>
                <span class="blocks-welcome-module-name">{starting_module_name(tile.module)}</span>
                <small
                  :if={tile.count}
                  id={"#{@id}-starting-#{index}-count"}
                  class="blocks-welcome-module-count"
                  data-testid="starting-module-count"
                >
                  {gettext("first %{count}/%{total}", count: tile.count, total: tile.of)}
                </small>
                <small :if={tile.source == :used} class="blocks-welcome-module-count">
                  {gettext("often used")}
                </small>
              </button>
            </div>

            <div class="blocks-welcome-actions">
              <button
                type="button"
                class="blocks-welcome-action"
                phx-click={JS.push("show_block_picker", target: @myself)}
                data-ui-modal-show={@module_picker_id}
                data-testid="all-modules"
              >
                <.icon name="plus" />{gettext("All modules…")}
              </button>
              <button
                :if={Block.Render.paste_allow(@clipboard_meta)}
                type="button"
                class="blocks-welcome-action"
                phx-click="paste_block_at_end"
                phx-target={@myself}
                title={@clipboard_meta.label}
                data-testid="paste-first-block"
              >
                <.icon name="clipboard-check" />{gettext("Paste copied block")}
              </button>
              <AIAction.button
                :if={@assistant? && @entry.id}
                href={assistant_url(@entry, @block_field)}
                target="_blank"
                rel="noopener"
                data-testid="build-with-ai"
              >
                {gettext("Build with AI")}
              </AIAction.button>
              <AIAction.button :if={@assistant? && !@entry.id} disabled data-testid="build-with-ai">
                {gettext("Build with AI")}
              </AIAction.button>
              <span :if={@assistant? && !@entry.id} class="blocks-welcome-hint">
                {gettext("Save the entry to build it with AI")}
              </span>
              <.live_component
                :if={@assistant? && @entry.id}
                module={AssistantHint}
                id={@id}
                class="blocks-welcome-hint"
                seed={@hint_seed}
              />
            </div>

            <p :if={@templates == [] && @manages_templates?} class="blocks-welcome-note">
              {gettext("No templates for %{name} yet.", name: Brando.Blueprint.get_plural(@entry.__struct__))}
              <.link href="/admin/config/content/templates" target="_blank" rel="noopener">
                {gettext("Add one in Configuration → Templates")}
              </.link>
            </p>
          </section>
        <% end %>

        <div
          id={"block-field-#{@block_field}"}
          phx-hook="Brando.SortableBlocks"
          data-sortable-id="sortable-blocks"
          data-sortable-handle=".sort-handle"
          data-sortable-selector=".block"
        >
          <%!-- A plain element, not `<.inputs_for>`: LiveView cannot tell what
              changed in what is read off an `inputs_for` variable. --%>
          <div
            :for={{uid, entry_block_form, list_index} <- root_shells(@root_order, @seed_forms)}
            :key={uid}
            id={"base-#{uid}"}
            data-id={entry_block_form && entry_block_form[:id].value}
            data-uid={uid}
            class="entry-block draggable"
          >
            <.live_component
              module={Block}
              id={"block-#{uid}"}
              list_index={list_index}
              block_module={@block_module}
              block_field={@block_field}
              children={seeded_children(entry_block_form)}
              parent_ref={{__MODULE__, @id}}
              parent_uid={}
              parent_path={[]}
              module_set={@module_set}
              entry={@entry}
              form={entry_block_form}
              form_id={@form_id}
              current_user_id={@current_user.id}
              current_user_superuser={@current_user_superuser}
              belongs_to={:root}
              slot_open={@open_slot_uid == uid}
              slot_title={@slot_title}
              paste_multi_module_id={@paste_multi_module_id}
              live_preview_active?={@live_preview_active?}
              live_preview_cache_key={@live_preview_cache_key}
              level={0}
              source_locked={@source_locked}
            />
          </div>
        </div>

        <Block.plus
          :if={!@note_collection?}
          click={JS.push("show_block_picker", target: @myself)}
          modal={@module_picker_id}
          paste_context={:root}
          paste_event="paste_block_at_end"
          paste_target={@myself}
        />
        <.undo_notice
          block_field={@block_field}
          block_bin={@block_bin}
          move_notice?={move_notice?(@move_notice, @undo_stack)}
          move_at={@move_notice}
          myself={@myself}
        />
      </div>
      <Outline.outline_drawer
        id={"block-field-#{@block_field}-outline"}
        outline_items={@outline_items}
        block_field={@block_field}
      />
    </div>
    """
  end

  # One notice at a time, the newest change's: a move's while it is the
  # newest, else the deleted blocks'. Both sit where the field ends.
  attr :block_field, :any, required: true
  attr :block_bin, :list, required: true
  attr :move_notice?, :boolean, required: true
  attr :move_at, :integer, default: nil
  attr :myself, :any, required: true

  defp undo_notice(%{move_notice?: true} = assigns) do
    ~H"""
    <div id={"block-field-#{@block_field}-moved"} class="block-bin-toast" data-testid="block-moved" role="status">
      <span class="block-bin-message">{gettext("Block moved")}</span>
      <button
        type="button"
        class="block-bin-undo"
        phx-click="undo_structure"
        phx-value-at={@move_at}
        phx-target={@myself}
      >
        {gettext("Undo")}
      </button>
      <button
        type="button"
        class="block-bin-dismiss"
        phx-click="dismiss_move_notice"
        phx-target={@myself}
        aria-label={gettext("Dismiss")}
      >
        <.icon name="x" />
      </button>
    </div>
    """
  end

  defp undo_notice(assigns) do
    ~H"""
    <div :if={@block_bin != []} id={"block-field-#{@block_field}-bin"} class="block-bin-toast" data-testid="block-bin">
      <span class="block-bin-message">
        {ngettext("Block deleted", "%{count} blocks deleted", length(@block_bin))}
      </span>
      <button type="button" class="block-bin-undo" phx-click="restore_block" phx-target={@myself}>
        {gettext("Undo")}
      </button>
      <button
        type="button"
        class="block-bin-dismiss"
        phx-click="clear_block_bin"
        phx-target={@myself}
        aria-label={gettext("Dismiss")}
      >
        <.icon name="x" />
      </button>
    </div>
    """
  end

  def to_change_form(block_module, entry_block_or_cs, params, user_id, action \\ nil) do
    changeset =
      entry_block_or_cs
      |> block_module.changeset(params, user_id)
      |> Map.put(:action, action)

    block_cs = Changeset.get_assoc(changeset, :block)
    uid = Changeset.get_field(block_cs, :uid)

    to_form(changeset,
      as: "entry_block",
      id: "entry_block_form-#{uid}"
    )
  end

  defdelegate build_block(module_reference, user_id, parent_id, source, type),
    to: ContentBlocks,
    as: :build_module_block

  def build_fragment(user_id, parent_id, source) do
    Changeset.change(
      %Brando.Content.Block{},
      %{
        uid: Brando.Utils.generate_uid(),
        type: :fragment,
        creator_id: user_id,
        parent_id: parent_id,
        fragment_id: nil,
        multi: false,
        source: source,
        children: [],
        block_identifiers: [],
        table_rows: [],
        vars: [],
        refs: []
      }
    )
  end

  def build_container(user_id, parent_id, source) do
    Changeset.change(%Brando.Content.Block{}, %{
      uid: Brando.Utils.generate_uid(),
      type: :container,
      creator_id: user_id,
      parent_id: parent_id,
      source: source,
      children: [],
      table_rows: [],
      vars: [],
      refs: []
    })
  end

  # The outline reads the op store, not the seed forms — seeds are mount-time
  # snapshots and would show stale children after any post-mount structural
  # change. Materializing (a few ms even at 100+ blocks) gives the outline
  # live structure AND live content (descriptions, active flags).
  defp rebuild_outline_items(socket) do
    ops = socket.assigns.block_ops

    items =
      Enum.map(ops.order, fn uid ->
        socket
        |> root_changeset(ops, uid)
        |> Changeset.apply_changes()
        |> Map.fetch!(:block)
        |> Outline.build_outline_item_from_struct()
      end)

    assign(socket, :outline_items, items)
  end

  # One change of one field for each block that differs, in the store. A
  # block that is mounted then shows it.
  defp set_collapsed(socket, blocks, collapsed) do
    ops = socket.assigns.block_ops

    for %{uid: uid} = block <- blocks, (block.collapsed || false) != collapsed, reduce: socket do
      socket ->
        path = if ops.parents[uid], do: ["collapsed"], else: ["block", "collapsed"]
        send_update(Block, id: component_id(ops, uid), event: "show_collapsed", collapsed: collapsed)
        apply_block_op(socket, {:set_field, uid, path, collapsed, nil})
    end
  end

  defp multi_children(socket) do
    for %{module_id: id} = block when not is_nil(id) <- stored_blocks(socket, socket.assigns.root_order),
        match?(%{multi: true}, get_module(id, block.module_origin || :local)),
        child <- block.children,
        do: child
  end

  defp get_module(module_id, origin \\ :local), do: Brando.Content.fetch_module(module_id, origin)

  defp assign_module_set(socket) do
    assign_new(socket, :module_set, fn ->
      %{opts: opts, entry: entry, block_field: field} = socket.assigns

      opts[:module_set] || Brando.Content.Proposals.configured_module_set(entry.__struct__, field) || "all"
    end)
  end

  ## Clipboard helpers

  # The clipboard lives in the cache, keyed by user and tenant — never in the
  # socket — so a block copied in one entry can be pasted into another. Only
  # the *visibility* of the paste buttons was session-local: `clipboard_meta`
  # started nil on every mount, so a freshly opened entry rendered no
  # `data-paste-allow` and CSS hid every paste affordance (see
  # `Block.Render.paste_allow/1`). Reading the cache at init is what makes
  # cross-entry paste reachable.
  #
  # Long enough to copy in one entry, navigate to another (or several) and
  # paste — the previous 15 minute default expired mid-navigation often
  # enough to look like the feature simply did not exist across documents.
  @clipboard_ttl :timer.hours(4)

  defp clipboard_key(user_id), do: {:block_clipboard, user_id}

  defp read_clipboard(user_id), do: Brando.Cache.get(clipboard_key(user_id))

  defp assign_clipboard_meta(socket, %{type: type} = clipboard) do
    socket
    # `label` is fetched rather than matched: a clipboard cached before labels
    # existed is still perfectly pasteable, it just has nothing to name itself.
    |> assign(:clipboard_meta, %{
      type: type,
      parent_module_id: clipboard.parent_module_id,
      label: Map.get(clipboard, :label)
    })
    # Only a copied `module_entry` can change what a `{:multi, module_id}` paste
    # button decides, and that decision is an id comparison CSS cannot make. So
    # it is the one piece of clipboard state that still reaches the block tree —
    # as a scalar, so copying anything else leaves it nil and re-renders nothing.
    |> assign(:paste_multi_module_id, (type == :module_entry && clipboard.parent_module_id) || nil)
  end

  defp assign_clipboard_meta(socket, _no_clipboard) do
    socket
    |> assign(:clipboard_meta, nil)
    |> assign(:paste_multi_module_id, nil)
  end

  defp store_clipboard(socket, %{type: type, module_id: module_id} = block) do
    user_id = socket.assigns.current_user.id

    # For module_entry blocks, look up the child module definition's parent_id
    # which is the parent module definition's id (for smart matching in can_paste?)
    parent_mid =
      if type == :module_entry && module_id do
        module = get_module(module_id)
        module && module.parent_id
      end

    clipboard = %{
      block: block,
      type: type,
      parent_module_id: parent_mid,
      label: clipboard_label(type, module_id)
    }

    Brando.Cache.put(clipboard_key(user_id), clipboard, @clipboard_ttl)

    send(
      self(),
      {:toast,
       gettext(
         "“%{block}” is copied. Paste it with the clipboard button beside + between blocks, here or on another page.",
         block: clipboard.label
       )}
    )

    socket
    |> assign_clipboard_meta(clipboard)
    |> then(&{:ok, &1})
  end

  # What the clipboard holds, named at copy time so "clear" can say what it is
  # about to throw away. Snapshotted rather than resolved on read: the module
  # may have been renamed — or deleted — by the time the clipboard is dropped.
  defp clipboard_label(type, module_id) do
    module = module_id && get_module(module_id)

    case module && ModulePicker.translate(module.name) do
      name when is_binary(name) and name != "" -> name
      _ -> block_type_label(type)
    end
  end

  defp block_type_label(:module), do: gettext("Module")
  defp block_type_label(:module_entry), do: gettext("Entry")
  defp block_type_label(:container), do: gettext("Container")
  defp block_type_label(:fragment), do: gettext("Fragment")
  defp block_type_label(_type), do: gettext("Block")

  # A new module block at the root: the module picker's insert, and a starting
  # module's on an empty field.
  defp insert_root_module(socket, module_reference, sequence) do
    {module_origin, module_id} = Brando.Content.SharedLibrary.reference(module_reference)

    block_module = socket.assigns.block_module
    user_id = socket.assigns.current_user.id
    parent_id = nil
    source = socket.assigns.block_module
    empty_block_cs = build_block({module_origin, module_id}, user_id, parent_id, source, :module)

    entry_block_cs =
      block_module
      |> struct(%{})
      |> Changeset.change(%{entry_id: socket.assigns.entry.id})
      |> Changeset.put_assoc(:block, empty_block_cs)
      |> Changeset.put_change(:sequence, sequence)
      |> Map.put(:action, :insert)

    uid = Changeset.get_field(empty_block_cs, :uid)

    entry_block_form =
      to_form(entry_block_cs,
        as: "entry_block",
        id: "entry_block_form-#{uid}"
      )

    socket
    |> put_seed_form(uid, entry_block_form)
    |> apply_block_op({:insert, uid, sequence, Ops.block_diff_params(entry_block_cs)})
    |> refresh_live_preview()
    |> push_event("b:visit_block", %{uid: uid})
  end

  # A starting module that usually comes inside a container goes in with it:
  # the container, holding a new block of the module. Inserted as a template's
  # blocks are, so the child reaches the op store with its parent.
  defp insert_root_container_with_module(socket, container_reference, module_reference) do
    {container_origin, container_id} = Brando.Content.SharedLibrary.reference(container_reference)
    user_id = socket.assigns.current_user.id
    source = socket.assigns.block_module

    child_cs = build_block(module_reference, user_id, nil, source, :module)

    container_cs =
      user_id
      |> build_container(nil, source)
      |> Changeset.put_change(:container_id, container_id)
      |> Changeset.put_change(:container_origin, container_origin)
      |> Changeset.put_assoc(:children, [child_cs])

    insert_pasted_root_block(socket, container_cs, 0)
  end

  defp paste_block(socket, parent_uid, at) do
    case read_clipboard(socket.assigns.current_user.id) do
      nil ->
        socket

      %{block: block} when is_nil(parent_uid) ->
        if_allowed(socket, nil, &insert_pasted_root_block(&1, Changeset.change(block), at))

      %{block: block} ->
        if_allowed(socket, parent_uid, &insert_copy(&1, copy(&1, Changeset.change(block), at), parent_uid, at))
    end
  end

  defp insert_pasted_root_block(socket, block_cs, at) do
    copy = copy(socket, block_cs, at)
    socket |> insert_copy(copy, nil, at) |> push_event("b:visit_block", %{uid: Changeset.get_field(copy, :uid)})
  end

  # `source` is forced to the *target* field's block module: a block copied
  # from a page and pasted into a project would otherwise keep naming the
  # pages join table, and `list_orphaned_blocks/0` reads `source` to decide
  # what a block is still reachable through.
  defp copy(%{assigns: %{block_module: block_module, current_user: user}}, block_cs, at),
    do:
      ContentBlocks.duplicate_block(block_cs,
        user_id: user.id,
        sequence: at,
        source: block_module,
        galleries: :unsaved
      )

  defp insert_copy(socket, copy, nil, at) do
    %{block_module: block_module, current_user: user, entry: entry} = socket.assigns
    uid = Changeset.get_field(copy, :uid)

    entry_block_cs =
      block_module
      |> struct(%{})
      |> Changeset.change(%{entry_id: entry.id})
      |> Changeset.put_assoc(:block, copy)
      |> Map.put(:action, :insert)

    socket
    |> put_seed_form(uid, to_change_form(block_module, entry_block_cs, %{sequence: at}, user.id))
    |> apply_block_op({:insert, uid, at, Ops.block_diff_params(entry_block_cs)})
    |> refresh_live_preview()
  end

  defp insert_copy(socket, copy, parent_uid, at) do
    form = Block.build_form_from_changeset(copy, Changeset.get_field(copy, :uid), :child)
    insert_child(socket, parent_uid, copy, form, at)
  end
end

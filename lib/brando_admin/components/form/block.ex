defmodule BrandoAdmin.Components.Form.Block do
  @moduledoc """
  A single block in the block editor — the exclusive owner of its editing
  state (changeset + form), at any nesting level (root, container or multi
  child).

  ## State ownership (single owner)

  After first mount, the generic `update/2` clause **drops incoming
  `:form`/`:children` assigns** — a parent re-render can never overwrite
  local editing state with its seed copy. Structural/shared assigns
  (`list_index`, `entry`, `paste_multi_module_id`, live-preview flags, …) still flow
  through. The two exceptions that replace a mounted block's form:

  * `replace_form` — post-save re-seed / remote-sync apply, cascades down
    the child tree (sent by `BlockField`).
  * The block's own handlers, which MUST go through the
    `assign_block_form/3` chokepoint: it assigns `:form` and emits an op to
    the owning `BlockField` (a field op from `Ops.field_op/5`, or an
    `{:update, uid, diff}` when the change is not one field), keeping the op
    store save-complete. Only render-artifact stamping
    (`rendered_html`/`rendered_at`) may assign `:form` directly.

  ## Position and children

  Blocks receive their current list position as the `list_index` prop from
  the parent's keyed `:for` — use it for insert-at/paste-at, never a form's
  `sequence` field (sequence derives from list order at materialization).

  A parent block renders its children from `child_shells/2`: `@block_list`
  is the one order truth (mirrored to the owning BlockField's op store via
  `reorder_children` ops), `@children_forms` is a uid-keyed map of mount
  seeds — put on insert, dropped on delete, read once at a child's first
  mount, never reordered or reconciled.

  ## Media commits

  One-shot ref commits (picker select / reset / upload-complete / image
  editor) go through `commit_ref_data/2`. Helpers:
  `current_block_data_map/3` (ref_data payloads),
  `resolve_ref_association/4` (display media), `push_image_editor_init/3`
  (image editor).
  """
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator
  alias Brando.Content.Blocks, as: ContentBlocks
  alias Brando.Content.BlockSlots
  alias Brando.Content.BlockSlots.Lifecycle, as: CollectionLifecycle
  alias Brando.Images.Focal
  alias Brando.Tracing
  alias Brando.Utils
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Assets.MediaField
  alias BrandoAdmin.Components.Form.Block.Events
  alias BrandoAdmin.Components.Form.Block.LiquidPreview
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.ModulePicker
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.RichTextAI
  alias BrandoAdmin.LiveView.Form.ProcessingWatch
  alias Ecto.Changeset

  def mount(socket) do
    socket
    |> assign(:block_initialized, false)
    # A block can own several ref configs. Only the open one renders its modal.
    |> assign(:config_open, nil)
    |> assign(:config_options, [])
    |> assign(:container_not_found, false)
    |> assign(:fragment_not_found, false)
    |> assign(:module_not_found, false)
    |> assign(:entry_template, nil)
    |> assign(:initial_render, false)
    |> assign(:dom_id, nil)
    |> assign(:children_forms, %{})
    |> assign(:source, nil)
    |> assign(:live_preview_active?, false)
    |> assign(:live_preview_cache_key, nil)
    |> assign(:open_slot_uid, nil)
    |> assign(:slot_open, false)
    |> assign(:slot_title, nil)
    |> assign(:unused_collections, [])
    |> assign(:remap_slot_uid, nil)
    |> assign(:remap_targets, [])
    |> assign(:remap_error, nil)
    # A synchronized translation's structure follows its source: set by the
    # block field, and read where a block reorders its own children.
    |> assign(:source_locked, false)
    # Set by the block field: whether HTML and SVG refs show their markup
    |> assign(:current_user_superuser, false)
    |> assign_new(:paste_multi_module_id, fn -> nil end)
    |> Events.attach_block_events()
    |> then(&{:ok, &1})
  end

  # A module was saved. A block using it reads the settings that change its
  # editor again (Write with AI in its text blocks); the module's other
  # settings reach blocks through `Blocks.sync_module/2` and a reload. Every
  # block passes it on to its children, which can use other modules.
  def update(%{event: "module_updated", module_id: module_id}, socket) do
    for uid <- socket.assigns[:block_list] || [] do
      send_update(__MODULE__, id: "#{socket.assigns.id}-child-#{uid}", event: "module_updated", module_id: module_id)
    end

    {:ok, refresh_module_settings(socket, module_id)}
  end

  # set_collapsed — explicitly set the collapsed state (used by bulk collapse/expand)
  def update(%{event: "set_collapsed", collapsed: collapsed}, socket) do
    changeset = socket.assigns.form.source
    uid = socket.assigns.uid
    belongs_to = socket.assigns.belongs_to

    updated_changeset =
      if belongs_to == :root do
        block_cs = Changeset.get_assoc(changeset, :block)
        updated_block_cs = Changeset.put_change(block_cs, :collapsed, collapsed)
        Changeset.put_assoc(changeset, :block, updated_block_cs)
      else
        Changeset.put_change(changeset, :collapsed, collapsed)
      end

    new_form = build_form_from_changeset(updated_changeset, uid, belongs_to)

    socket
    |> assign_block_form(new_form)
    |> assign(:collapsed, collapsed)
    |> then(&{:ok, &1})
  end

  # set_children_collapsed — forward collapse state to all children of a multi/container block
  def update(%{event: "set_children_collapsed", collapsed: collapsed}, socket) do
    parent_id = socket.assigns.id
    block_list = socket.assigns.block_list

    for block_uid <- block_list do
      send_update(__MODULE__,
        id: "#{parent_id}-child-#{block_uid}",
        event: "set_collapsed",
        collapsed: collapsed
      )
    end

    {:ok, socket}
  end

  # copy_block — intermediate blocks forward copy requests up the parent chain to BlockField
  def update(%{event: "copy_block"} = msg, socket) do
    send_to_ref(socket.assigns.parent_ref, msg)
    {:ok, socket}
  end

  # paste_block — child block requests paste; forward up to BlockField
  def update(%{event: "paste_block", sequence: sequence}, socket) do
    send_to_ref(socket.assigns.parent_ref, %{
      event: "paste_child_block",
      parent_ref: {__MODULE__, socket.assigns.id},
      sequence: sequence
    })

    {:ok, socket}
  end

  # paste_child_block — already has parent_ref, forward preserving it
  def update(%{event: "paste_child_block", parent_ref: _} = msg, socket) do
    send_to_ref(socket.assigns.parent_ref, msg)
    {:ok, socket}
  end

  # paste_child_block — no parent_ref, add myself
  def update(%{event: "paste_child_block", sequence: sequence}, socket) do
    send_to_ref(socket.assigns.parent_ref, %{
      event: "paste_child_block",
      parent_ref: {__MODULE__, socket.assigns.id},
      sequence: sequence
    })

    {:ok, socket}
  end

  # insert_pasted_block — BlockField sends pasted block changeset to be inserted as child
  def update(%{event: "insert_pasted_block", block_cs: block_cs, sequence: sequence}, socket) do
    uid = Changeset.get_field(block_cs, :uid)
    selector = "[data-block-uid=\"#{uid}\"]"

    socket
    |> put_child(block_cs, sequence)
    |> emit_block_op({:insert_child, socket.assigns.uid, uid, sequence, Ops.block_diff_params(block_cs)})
    |> refresh_live_preview()
    |> push_event("b:scroll_to", %{selector: selector})
    |> then(&{:ok, &1})
  end

  # A child moved here from another parent (`BlockField`, "move_child"),
  # which the store already holds.
  def update(%{event: "insert_moved_child", block_cs: block_cs, sequence: sequence}, socket) do
    {:ok, put_child(socket, block_cs, sequence)}
  end

  # Outline: reorder a child within this parent
  def update(%{event: "outline_reorder_child", child_uid: uid, old: old_idx, new: new_idx}, socket) do
    block_list = socket.assigns.block_list
    changesets = socket.assigns.changesets

    new_block_list =
      block_list
      |> List.delete_at(old_idx)
      |> List.insert_at(new_idx, uid)

    new_changesets =
      Enum.map(new_block_list, fn block_uid ->
        Enum.find(changesets, fn
          {^block_uid, _} -> true
          _ -> false
        end)
      end)

    socket
    |> assign(:block_list, new_block_list)
    |> assign(:changesets, new_changesets)
    |> emit_block_op({:reorder_children, socket.assigns.uid, new_block_list})
    |> refresh_live_preview()
    |> then(&{:ok, &1})
  end

  # duplicate block (that is not an entry block)
  # event is received in the parent block (multi or container)
  # this is received when the block is done gathering all its children changesets
  def update(%{event: "duplicate_block", uid: uid, changeset: block_cs, populated: true}, socket) do
    block_list = socket.assigns.block_list
    changesets = socket.assigns.changesets
    sequence = Enum.find_index(block_list, &(&1 == uid))
    new_sequence = sequence + 1
    current_user_id = socket.assigns.current_user_id
    new_uid = Brando.Utils.generate_uid()

    updated_block_cs =
      ContentBlocks.duplicate_block(block_cs, user_id: current_user_id, sequence: new_sequence, uid: new_uid)

    # insert the new block uid into the block_list
    new_block_list = List.insert_at(block_list, new_sequence, new_uid)

    block_form =
      to_form(updated_block_cs,
        as: "child_block",
        id: "child_block_form-#{new_uid}"
      )

    updated_changesets = insert_child_changeset(changesets, new_uid, new_sequence)
    selector = "[data-block-uid=\"#{new_uid}\"]"

    socket
    |> put_child_seed_form(new_uid, block_form)
    |> assign(:has_children?, true)
    |> assign(:block_list, new_block_list)
    |> assign(:changesets, updated_changesets)
    |> emit_block_op({:insert_child, socket.assigns.uid, new_uid, new_sequence, Ops.block_diff_params(updated_block_cs)})
    |> refresh_live_preview()
    |> push_event("b:scroll_to", %{selector: selector})
    |> reset_changesets(uid)
    |> then(&{:ok, &1})
  end

  def update(%{event: "duplicate_block", uid: uid, changeset: block_cs, children: children}, socket) do
    block_list = socket.assigns.block_list
    changesets = socket.assigns.changesets
    sequence = Enum.find_index(block_list, &(&1 == uid))
    new_sequence = sequence + 1
    current_user_id = socket.assigns.current_user_id
    new_uid = Brando.Utils.generate_uid()

    if children do
      # the block we wish to duplicate has children so we need to message
      # them to gather their changesets. We will do the duplication once we
      # have received all changesets.
      for {id, block_uid} <- children do
        send_update(__MODULE__,
          id: id,
          event: "fetch_changeset_for_duplication",
          uid: block_uid,
          parent_uid: uid,
          root_uid: uid,
          parent_sequence: sequence,
          action: :duplicate
        )
      end

      {:ok, socket}
    else
      updated_block_cs =
        ContentBlocks.duplicate_block(block_cs, user_id: current_user_id, sequence: new_sequence, uid: new_uid)

      # insert the new block uid into the block_list
      new_block_list = List.insert_at(block_list, sequence, new_uid)

      block_form =
        to_form(updated_block_cs,
          as: "child_block",
          id: "child_block_form-#{new_uid}"
        )

      updated_changesets = insert_child_changeset(changesets, new_uid, sequence)
      selector = "[data-block-uid=\"#{new_uid}\"]"

      socket
      |> put_child_seed_form(new_uid, block_form)
      |> assign(:has_children?, true)
      |> assign(:block_list, new_block_list)
      |> assign(:changesets, updated_changesets)
      |> emit_block_op({:insert_child, socket.assigns.uid, new_uid, sequence, Ops.block_diff_params(updated_block_cs)})
      |> refresh_live_preview()
      |> push_event("b:scroll_to", %{selector: selector})
      |> then(&{:ok, &1})
    end
  end

  def update(
        %{
          event: "fetch_changeset_for_duplication",
          uid: uid,
          parent_uid: parent_uid,
          root_uid: root_uid,
          parent_sequence: parent_sequence
        } = msg,
        socket
      ) do
    action = Map.get(msg, :action, :duplicate)
    changeset = socket.assigns.form.source
    has_children? = socket.assigns.has_children?
    parent_ref = socket.assigns.parent_ref

    if has_children? do
      changesets = socket.assigns.changesets
      id = socket.assigns.id

      for {block_uid, _} <- changesets do
        id = "#{id}-child-#{block_uid}"

        send_update(__MODULE__,
          id: id,
          event: "fetch_changeset_for_duplication",
          uid: block_uid,
          parent_uid: uid,
          root_uid: root_uid,
          parent_sequence: parent_sequence,
          action: action
        )
      end

      {:ok, socket}
    else
      send_to_ref(parent_ref, %{
        event: "provide_changeset_for_duplication",
        changeset: changeset,
        uid: uid,
        parent_uid: parent_uid,
        root_uid: root_uid,
        parent_sequence: parent_sequence,
        action: action
      })

      {:ok, socket}
    end
  end

  def update(
        %{
          event: "provide_changeset_for_duplication",
          uid: uid,
          changeset: child_changeset,
          root_uid: root_uid,
          parent_uid: parent_uid,
          parent_sequence: parent_sequence
        } = msg,
        socket
      ) do
    action = Map.get(msg, :action, :duplicate)
    changeset = socket.assigns.form.source
    changesets = socket.assigns.changesets
    updated_changesets = update_child_changeset(changesets, uid, child_changeset)

    if !Enum.any?(updated_changesets, &(elem(&1, 1) == nil)) do
      updated_changesets_list = Enum.map(updated_changesets, &elem(&1, 1))

      updated_changeset = put_children(changeset, updated_changesets_list)

      send_populated_changeset(socket.assigns, updated_changeset, root_uid, parent_uid, parent_sequence, action)
    end

    {:ok, assign(socket, :changesets, updated_changesets)}
  end

  # event sent from RenderVar for :file, :image, :link vars
  def update(%{event: "update_block_var"} = params, socket) do
    %{var_key: var_key, var_type: var_type, data: data} = params

    socket
    |> update_changeset_data_block_var(var_key, var_type, data, params[:var_index])
    |> update_liquex_block_var(var_key, var_type, data)
    |> then(&{:ok, &1})
  end

  def update(%{event: "update_table_media", row_key: row_key, var_key: var_key, field: fk, value: id}, socket) do
    owned = put_in(socket.assigns[:owned_row_media] || %{}, [Access.key(row_key, %{}), var_key], fk)

    socket
    |> update_var_in_changeset({row_key, var_key}, fk, id)
    |> assign(:owned_row_media, owned)
    |> then(&{:ok, &1})
  end

  # An upload into a variable of a table row (`Render.table/1`) names the
  # row by its key: the rows may have been reordered while it uploaded. It
  # is delivered again to the variable's component in that row, wherever
  # the row is now. If the row is gone, the asset stays in the library and
  # the editor is told.
  def update(%{event: "table_row_upload", target: %{"row_key" => row_key} = target, asset: asset}, socket) do
    block_changeset = get_block_changeset(socket.assigns.form.source, socket.assigns.belongs_to)
    row_keys = SubformHelpers.row_keys(block_changeset, :table_rows)

    if row_key in row_keys do
      component_id = __MODULE__.Render.table_row_var_id(socket.assigns.uid, row_key, target["var_key"])
      send(self(), {:asset_ready, %{target | "component_id" => component_id, "row_key" => nil}, asset})
      {:ok, socket}
    else
      {:ok, BrandoAdmin.Toast.upload_row_gone(socket)}
    end
  end

  def update(%{event: "delete_block", uid: uid, dom_id: _dom_id}, socket), do: {:ok, delete_child(socket, uid)}

  def update(%{event: "clear_changesets"}, socket) do
    id = socket.assigns.id
    has_children? = socket.assigns.has_children?

    if has_children? do
      changesets = socket.assigns.changesets
      cleared_changesets = Enum.map(changesets, &{elem(&1, 0), nil})

      for {block_uid, _} <- changesets do
        id = "#{id}-child-#{block_uid}"

        send_update(__MODULE__,
          id: id,
          event: "clear_changesets"
        )
      end

      {:ok, assign(socket, :changesets, cleared_changesets)}
    else
      {:ok, socket}
    end
  end

  # Post-save re-seed from BlockField — the ONLY sanctioned parent→child form
  # handoff after mount. Rebuilds this block's editing state from freshly
  # persisted data (new db ids for rows the save inserted) and cascades down
  # the child tree. No op is emitted: the op store was just re-initialized
  # from the same persisted data, so diffs are empty by definition.
  #
  # `remount_js: true` (remote-sync/undo applies) re-boots JS widgets inside
  # the block AFTER this update's patch. The event MUST be pushed from here,
  # not from BlockField: BlockField's push_event rides ITS OWN diff frame,
  # which the client processes BEFORE this queued update — widgets would
  # re-read their inputs while the DOM still holds the old content, and
  # remote tiptap edits would stay invisible.
  # A revision's working copy puts these children under another parent
  # (`BlockField.restore_draft/4`): this block stops showing them before
  # any parent takes its new form, so none shows in two places at once.
  # The op store already has them where they go.
  def update(%{event: "release_children", uids: uids}, socket) do
    block_list = socket.assigns.block_list -- uids

    socket
    |> assign(:block_list, block_list)
    |> assign(:changesets, Enum.reject(socket.assigns.changesets, fn {uid, _} -> uid in uids end))
    |> assign(:children_forms, Map.drop(socket.assigns.children_forms, uids))
    |> assign(:has_children?, block_list != [])
    |> then(&{:ok, &1})
  end

  def update(%{event: "replace_form", form: form} = msg, socket) do
    belongs_to = socket.assigns.belongs_to
    changeset = form.source
    block_cs = get_block_changeset(changeset, belongs_to)

    if msg[:saved?], do: announce_saved_rows(socket.assigns[:form], block_cs, belongs_to)

    socket
    |> assign(:replaced, {socket.assigns[:form], form, System.monotonic_time(:millisecond)})
    |> assign(:form, form)
    |> refresh_translated_preview()
    |> assign_selected_identifiers()
    |> assign_hidden_block_fields()
    |> watch_carried_var_videos()
    |> assign(:form_is_new, false)
    |> assign(:form_has_changes, false)
    |> assign(:active, Changeset.get_field(block_cs, :active))
    |> assign(:deleted, Changeset.get_field(block_cs, :marked_as_deleted))
    |> replace_children(block_cs, msg)
    |> assign(:slot_name, Changeset.get_field(block_cs, :slot_name))
    |> assign(:slot_kind, Changeset.get_field(block_cs, :slot_kind))
    |> assign(:slot_module_set, Changeset.get_field(block_cs, :slot_module_set))
    |> assign_unused_collections()
    |> maybe_push_remount(msg)
    |> then(&{:ok, &1})
  end

  def update(%{event: "close_slot"}, socket) do
    {:ok, assign(socket, :open_slot_uid, nil)}
  end

  def update(%{event: "region_remap_targets", uid: uid, targets: targets}, socket) do
    {:ok, assign(socket, remap_slot_uid: uid, remap_targets: targets, remap_error: nil)}
  end

  def update(%{event: "region_remapped"}, socket) do
    {:ok, socket |> assign(remap_slot_uid: nil, remap_error: nil) |> assign_unused_collections()}
  end

  def update(%{event: "region_remap_failed"}, socket) do
    {:ok,
     assign(socket, :remap_error, gettext("This destination is no longer available. Choose an empty compatible region."))}
  end

  def update(%{event: "insert_block", module_id: module_id} = message, %{assigns: %{type: :slot}} = socket) do
    allowed = BlockSlots.modules(socket.assigns.slot_module_set)

    {origin, id} = Brando.Content.SharedLibrary.reference(module_id)

    if Enum.any?(allowed, &(&1.id == id && &1.library_origin == origin)) do
      insert_child_module(message, socket)
    else
      {:ok, put_flash(socket, :error, gettext("This module is not available in this collection."))}
    end
  end

  def update(%{event: "insert_block"} = message, socket), do: insert_child_module(message, socket)

  def update(%{event: "update_ref", ref: ref}, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    uid = socket.assigns.uid
    has_vars? = socket.assigns.has_vars?
    has_table_rows? = socket.assigns.has_table_rows?
    entry = socket.assigns.entry

    block_changeset = get_block_changeset(changeset, belongs_to)
    refs = Ecto.Changeset.get_assoc(block_changeset, :refs)

    new_refs =
      Enum.reduce(refs, [], fn
        %Changeset{action: :replace}, acc ->
          acc

        old_ref, acc ->
          old_ref_name = Changeset.get_field(old_ref, :name)

          if old_ref_name == ref.name do
            updated_ref_changeset =
              old_ref
              |> Changeset.change(%{
                uid: ref.uid,
                description: ref.description || Changeset.get_field(old_ref, :description)
              })
              |> Changeset.force_change(:data, ref.data)

            acc ++ List.wrap(updated_ref_changeset)
          else
            acc ++ List.wrap(old_ref)
          end
      end)

    render_html? = render_live_preview_block?(socket)

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :refs, new_refs)
        changeset = Changeset.put_assoc(changeset, :block, updated_block_changeset)
        render_and_update_entry_block_changeset(changeset, entry, has_vars?, has_table_rows?, false, render_html?)
      else
        changeset = Changeset.put_assoc(changeset, :refs, new_refs)
        render_and_update_block_changeset(changeset, entry, has_vars?, has_table_rows?, false, render_html?)
      end

    new_form =
      build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> assign_block_form(new_form)
    |> maybe_update_live_preview_block()
    |> then(&{:ok, &1})
  end

  def update(%{event: "update_ref_data", ref_name: ref_name} = params, socket) do
    ref_data = Map.get(params, :ref_data)
    force_render? = Map.get(params, :force_render, false)
    media_ref? = media_ref_change?(params)
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    uid = socket.assigns.uid
    has_vars? = socket.assigns.has_vars?
    has_table_rows? = socket.assigns.has_table_rows?
    entry = socket.assigns.entry

    block_changeset = get_block_changeset(changeset, belongs_to)
    refs = Changeset.get_assoc(block_changeset, :refs)

    new_refs = Enum.reduce(refs, [], &collect_ref_data_update(&1, &2, ref_name, ref_data, params, socket.assigns))

    render_html? = render_live_preview_block?(socket) && !media_ref?

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :refs, new_refs)
        changeset = Changeset.put_assoc(changeset, :block, updated_block_changeset)
        render_and_update_entry_block_changeset(changeset, entry, has_vars?, has_table_rows?, force_render?, render_html?)
      else
        changeset = Changeset.put_assoc(changeset, :refs, new_refs)
        render_and_update_block_changeset(changeset, entry, has_vars?, has_table_rows?, force_render?, render_html?)
      end

    new_form =
      build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket = assign_block_form(socket, new_form)

    socket
    |> maybe_reload_or_update_live_preview(media_ref?)
    |> then(&{:ok, &1})
  end

  # A child's "Move up" / "Move down" (`Events`, "move_block"): moved here,
  # where the children's order is, as a drag moves it.
  def update(%{event: "move_block", uid: uid, by: by}, socket) do
    case move_positions(socket.assigns.block_list, uid, by) do
      {old, new} ->
        params = %{"uid" => uid, "old" => old, "new" => new, "parent_uid" => socket.assigns.uid}
        {:halt, socket} = Events.handle_block_event("reposition", params, socket)
        {:ok, socket}

      nil ->
        {:ok, socket}
    end
  end

  # Entry changes refresh the editor's splits. Form renders the full preview
  # from the op store; a block render here would never be delivered.
  def update(%{event: "replace_entry", entry: entry}, socket) do
    liquid_splits = socket.assigns.liquid_splits
    updated_liquid_splits = update_liquid_splits_entry_variables(liquid_splits, entry)

    socket
    |> assign(:entry, entry)
    |> assign_entry_language()
    |> assign(:liquid_splits, updated_liquid_splits)
    |> refresh_translated_preview()
    |> then(&{:ok, &1})
  end

  # The provider reported the video of a var this block carries as hidden
  # inputs (`watch_carried_var_videos/1`), followed only while the provider
  # had it. Not an edit: the form is left alone, only the live preview
  # reloads.
  def update(%{event: "video_processed", video: video}, socket) do
    if MapSet.member?(socket.assigns[:carried_video_ids] || MapSet.new(), video.id),
      do: reload_live_preview_when_ready(socket.assigns.form_id, %{status: :processing}, video)

    {:ok, socket}
  end

  def update(%{event: "update_entry_field", path: path, change: change}, socket) do
    liquid_splits = socket.assigns.liquid_splits
    entry = put_in(socket.assigns.entry, path, change)
    updated_liquid_splits = update_liquid_splits_entry_variables(liquid_splits, entry)

    socket
    |> assign(:entry, entry)
    |> assign_entry_language()
    |> assign(:liquid_splits, updated_liquid_splits)
    |> refresh_translated_preview()
    |> then(&{:ok, &1})
  end

  def update(assigns, socket) do
    # After first mount this block owns its form exclusively — a parent
    # re-render must never overwrite local editing state with the parent's
    # seed copy (the historical clobber/FK-wipe class). Structural and shared
    # assigns (list_index, paste_multi_module_id, ...) still flow through.
    #
    # `:entry` is dropped for blocks whose module never reads it. The entry
    # struct is replaced wholesale on every save and on every entry-field
    # edit, and letting that reach a block re-renders its entire subtree —
    # measured at 115 root blocks, that alone was **1 040 KB of the 1 062 KB
    # save frame**, re-sending form markup whose values had not changed. The
    # blocks that do read entry are exactly the ones that registered for it in
    # `maybe_register_block_wanting_entry/1`, and they keep receiving it
    # through the targeted `send_update` fan-out that registration exists for.
    {entry_seed, assigns} = Map.pop(assigns, :parent_entry, Map.get(assigns, :entry, socket.assigns[:translation_seed]))
    assigns = reentry_assigns(assigns, socket, entry_seed)

    form = assigns[:form] || socket.assigns.form
    changeset = form.source
    belongs_to = assigns[:belongs_to] || socket.assigns.belongs_to
    block_cs = get_block_changeset(changeset, belongs_to)

    socket
    |> assign(assigns)
    |> assign_entry_language()
    |> assign(:active, Changeset.get_field(changeset, :active))
    |> assign(:deleted, Changeset.get_field(changeset, :marked_as_deleted))
    |> assign(:form_has_changes, changeset.changes !== %{})
    |> assign(:form_is_new, !changeset.data.id)
    |> assign_new(:uid, fn -> Changeset.get_field(block_cs, :uid) end)
    |> assign_new(:path, fn %{uid: uid} -> assigns.parent_path ++ List.wrap(uid) end)
    |> assign_new(:type, fn -> Changeset.get_field(block_cs, :type) end)
    |> assign_new(:slot_kind, fn -> Changeset.get_field(block_cs, :slot_kind) end)
    |> assign_new(:slot_name, fn -> Changeset.get_field(block_cs, :slot_name) end)
    |> assign_new(:slot_module_set, fn -> Changeset.get_field(block_cs, :slot_module_set) end)
    |> assign_new(:multi, fn -> Changeset.get_field(block_cs, :multi) end)
    |> assign_new(:has_vars?, fn -> block_has_vars?(block_cs) end)
    |> assign_new(:has_table_rows?, fn -> block_has_table_rows?(block_cs) end)
    |> assign_new(:parent_id, fn -> Changeset.get_field(block_cs, :parent_id) end)
    |> assign_new(:parent_module_id, fn -> nil end)
    |> assign_new(:parent_module_origin, fn -> nil end)
    |> assign_new(:collapsed, fn -> Changeset.get_field(changeset, :collapsed) end)
    |> assign_new(:module_id, fn -> Changeset.get_field(block_cs, :module_id) end)
    |> assign_new(:module_origin, fn -> Changeset.get_field(block_cs, :module_origin) || :local end)
    |> assign_new(:container_id, fn -> Changeset.get_field(block_cs, :container_id) end)
    |> assign_new(:container_origin, fn -> Changeset.get_field(block_cs, :container_origin) || :local end)
    |> assign_new(:palette_origin, fn -> Changeset.get_field(block_cs, :palette_origin) || :local end)
    |> assign_new(:fragment_id, fn -> Changeset.get_field(block_cs, :fragment_id) end)
    |> assign_new(:has_children?, fn -> held_children(assigns.children) !== [] end)
    |> assign_new(:available_identifiers, fn -> [] end)
    # Store original block_identifiers from database for restoring IDs when re-adding
    |> assign_new(:original_block_identifiers, fn -> loaded_block_identifiers(block_cs.data.block_identifiers) end)
    # Bare id, not a selector — it is handed to `data-ui-modal-show`, which the
    # delegated handler in `assets/src/uiCommands.js` resolves.
    |> assign_new(:module_picker_id, fn ->
      "block-field-#{assigns.block_field}-module-picker"
    end)
    |> assign_focus()
    |> maybe_assign_children()
    |> maybe_assign_module()
    |> remember_translation_seed(entry_seed)
    |> maybe_assign_container()
    |> maybe_assign_fragment()
    |> maybe_assign_datasource_meta()
    |> maybe_assign_datasource_preview()
    |> assign_selected_identifiers()
    |> maybe_parse_module()
    |> assign_hidden_block_fields()
    |> then(&if(&1.assigns[:block_initialized], do: &1, else: watch_carried_var_videos(&1)))
    |> assign(:block_initialized, true)
    |> assign_unused_collections()
    |> then(&{:ok, &1})
  end

  # A multi module's own entry gets only the fields it reads. Give its
  # translated children the snapshot from Form separately: a title edit
  # on the parent must not undo a language edit delivered to the child.
  defp remember_translation_seed(%{assigns: %{type: :module, multi: true}} = socket, entry),
    do: assign(socket, :translation_seed, entry)

  defp remember_translation_seed(%{assigns: %{module_translations: texts}} = socket, entry)
       when map_size(texts) > 0,
       do: assign(socket, :translation_seed, entry)

  defp remember_translation_seed(socket, _entry), do: socket

  defp reentry_assigns(assigns, %{assigns: %{module_translations: texts, translation_seed: previous}}, entry)
       when map_size(texts) > 0 do
    shared = Map.drop(assigns, [:form, :children, :entry])
    if entry == previous, do: shared, else: Map.put(shared, :entry, entry)
  end

  defp reentry_assigns(assigns, socket, _entry) do
    if socket.assigns[:block_initialized] do
      Map.drop(assigns, drop_on_reentry(socket))
    else
      assigns
    end
  end

  defp block_has_vars?(block_cs) do
    Changeset.get_assoc(block_cs, :vars) != []
  rescue
    _ -> false
  end

  # A saved video var in the block's settings, while they are closed, and a
  # hidden one are carried as hidden inputs: no `RenderVar` follows its video
  # while the provider has it (and one that did is gone with the closed
  # settings). The block does, whenever the videos those vars hold change,
  # so the live preview reloads when one is ready (`video_processed`).
  defp watch_carried_var_videos(socket) do
    vars = carried_video_vars(socket)
    ids = MapSet.new(vars, & &1.video_id)

    if ids == socket.assigns[:carried_video_ids] or not ProcessingWatch.enabled?() do
      socket
    else
      socket
      |> assign(:carried_video_ids, ids)
      |> ProcessingWatch.watch(__MODULE__, :video, current_videos(vars))
    end
  end

  defp carried_video_vars(%{assigns: %{has_vars?: true, form: form, belongs_to: belongs_to}}) do
    form.source
    |> get_block_changeset(belongs_to)
    |> Changeset.get_assoc(:vars, :struct)
    |> Enum.filter(&(&1.type == :video and &1.placement in [:config, :hidden] and is_integer(&1.video_id)))
  end

  defp carried_video_vars(_socket), do: []

  # The struct a var was opened with, while it is still its video (a video
  # that finished since is caught up by the watch). A pick changes only the
  # var's id, so a picked video is read.
  defp current_videos(vars) do
    {loaded, picked} = Enum.split_with(vars, &match?(%{video: %Brando.Videos.Video{id: id}, video_id: id}, &1))
    Enum.map(loaded, & &1.video) ++ read_videos(Enum.map(picked, & &1.video_id))
  end

  defp read_videos([]), do: []

  defp read_videos(ids) do
    import Ecto.Query, only: [from: 2]
    Brando.Repo.all(from(v in Brando.Videos.Video, where: v.id in ^ids))
  end

  defp block_has_table_rows?(block_cs) do
    case Changeset.get_assoc(block_cs, :table_rows) do
      %Ecto.Association.NotLoaded{} -> false
      nil -> false
      [] -> false
      _rows -> true
    end
  rescue
    _ -> false
  end

  # Even a cache hit copies the entire list onto the LiveView heap. Keep it
  # only while this block's own settings are open.
  def set_config_open(%{assigns: %{config_open: uid}} = socket, uid), do: socket

  def set_config_open(%{assigns: %{type: type, uid: block_uid}} = socket, uid) when type in [:container, :fragment] do
    options = if is_binary(uid) and uid == block_uid, do: config_options(type), else: []
    assign(socket, config_open: uid, config_options: options)
  end

  def set_config_open(socket, uid), do: assign(socket, :config_open, uid)

  defp config_options(:container) do
    library_entries(:container, %{order: "desc namespace, asc sequence", cache: {:ttl, :infinite}})
  end

  defp config_options(:fragment) do
    Brando.Pages.list_fragments!(%{order: "asc language, asc title", cache: {:ttl, :infinite}})
  end

  defp loaded_block_identifiers(%Ecto.Association.NotLoaded{}), do: []
  defp loaded_block_identifiers(nil), do: []
  defp loaded_block_identifiers(identifiers), do: identifiers

  defp collect_ref_data_update(%Changeset{action: :replace}, acc, _ref_name, _ref_data, _params, _assigns), do: acc

  defp collect_ref_data_update(ref, acc, ref_name, ref_data, params, assigns) do
    if Changeset.get_field(ref, :name) == ref_name do
      acc ++ List.wrap(apply_ref_data_update(ref, ref_data, params, assigns))
    else
      acc ++ List.wrap(ref)
    end
  end

  defp apply_ref_data_update(ref, ref_data, params, assigns) do
    block =
      ref
      |> Changeset.get_field(:data)
      |> Changeset.change()

    {updated_block, updated_ref} = put_ref_block_data(block, ref, ref_data)

    updated_ref =
      updated_ref
      |> maybe_put_ref_video(params, assigns)
      # Also update media associations if provided (including nil values)
      |> put_change_if_key_exists(:image_id, params)
      |> put_change_if_key_exists(:video_id, params)
      |> put_change_if_key_exists(:gallery_id, params)
      |> put_change_if_key_exists(:file_id, params)
      |> clear_preloaded_associations(params)

    {updated_ref, updated_block} =
      {updated_ref, updated_block}
      |> add_gallery_ref_media(params, assigns)
      |> remove_gallery_ref_media(params)
      |> replace_gallery_ref_image(params, assigns)

    updated_ref
    |> Changeset.force_change(:data, updated_block)
    |> Brando.MarkdownSources.revalidate_placement(assigns.current_user_id)
  end

  defp put_ref_block_data(block, ref, ref_data) do
    if ref_data do
      updated_block = Changeset.put_embed(block, :data, ref_data)
      updated_ref = Changeset.force_change(ref, :data, updated_block)
      {updated_block, updated_ref}
    else
      {block, ref}
    end
  end

  # Handle video_data if provided (creates/updates video association)
  defp maybe_put_ref_video(updated_ref, %{video_data: video_data}, assigns) do
    case Brando.Videos.create_video(video_data, assigns.current_user_id) do
      {:ok, video} ->
        updated_ref
        |> Changeset.put_change(:video_id, video.id)
        |> Map.put(:data, Map.put(updated_ref.data, :video, nil))

      {:error, _} ->
        updated_ref
    end
  end

  defp maybe_put_ref_video(updated_ref, _params, _assigns), do: updated_ref

  # Handle adding media (image or video) to gallery association
  defp add_gallery_ref_media({updated_ref, updated_block}, params, assigns) do
    cond do
      Map.has_key?(params, :add_gallery_image_id) ->
        current_user = %{id: assigns.current_user_id}
        id = params.add_gallery_image_id
        updated_ref = add_media_to_gallery_ref(updated_ref, :image, id, current_user)
        updated_block = add_gallery_media_override(updated_block, id, :image)
        {updated_ref, updated_block}

      Map.has_key?(params, :add_gallery_video_id) ->
        current_user = %{id: assigns.current_user_id}
        id = params.add_gallery_video_id
        updated_ref = add_media_to_gallery_ref(updated_ref, :video, id, current_user)
        updated_block = add_gallery_media_override(updated_block, id, :video)
        {updated_ref, updated_block}

      true ->
        {updated_ref, updated_block}
    end
  end

  # Handle removing media (image or video) from gallery association
  defp remove_gallery_ref_media({updated_ref, updated_block}, params) do
    cond do
      Map.has_key?(params, :remove_gallery_image_id) ->
        id = params.remove_gallery_image_id
        updated_ref = remove_media_from_gallery_ref(updated_ref, :image, id)
        updated_block = remove_gallery_object_override(updated_block, :image, id)
        {updated_ref, updated_block}

      Map.has_key?(params, :remove_gallery_video_id) ->
        id = params.remove_gallery_video_id
        updated_ref = remove_media_from_gallery_ref(updated_ref, :video, id)
        updated_block = remove_gallery_object_override(updated_block, :video, id)
        {updated_ref, updated_block}

      true ->
        {updated_ref, updated_block}
    end
  end

  # Handle replacing a gallery image (remove old, add new in same position)
  defp replace_gallery_ref_image({updated_ref, updated_block}, params, assigns) do
    cond do
      # One gallery object's image (an image editor's new copy): a gallery may
      # hold the image more than once, and the other placements keep it
      match?({_, _, _}, params[:replace_gallery_image]) ->
        {old_image_id, new_image, target} = params.replace_gallery_image
        current_user = %{id: assigns.current_user_id}
        replace_gallery_object_image({updated_ref, updated_block}, old_image_id, new_image, target, current_user)

      Map.has_key?(params, :replace_gallery_image) ->
        {old_image_id, new_image} = params.replace_gallery_image
        current_user = %{id: assigns.current_user_id}
        updated_ref = replace_media_in_gallery_ref(updated_ref, :image, old_image_id, new_image, current_user)
        updated_block = replace_gallery_media_override(updated_block, :image, old_image_id, new_image.id)
        {updated_ref, updated_block}

      Map.has_key?(params, :replace_gallery_image_id) ->
        {old_image_id, new_image_id} = params.replace_gallery_image_id
        current_user = %{id: assigns.current_user_id}
        {:ok, new_image} = fetch_media(:image, new_image_id)
        updated_ref = replace_media_in_gallery_ref(updated_ref, :image, old_image_id, new_image, current_user)
        updated_block = replace_gallery_media_override(updated_block, :image, old_image_id, new_image_id)
        {updated_ref, updated_block}

      true ->
        {updated_ref, updated_block}
    end
  end

  defp send_populated_changeset(assigns, changeset, root_uid, parent_uid, parent_sequence, action) do
    if root_uid == assigns.uid do
      # Terminal: send populated changeset to parent for duplication or copy
      event_name = if action == :copy, do: "copy_block", else: "duplicate_block"

      send_to_ref(assigns.parent_ref, %{
        event: event_name,
        uid: root_uid,
        changeset: changeset,
        populated: true
      })
    else
      send_to_ref(assigns.parent_ref, %{
        event: "provide_changeset_for_duplication",
        changeset: changeset,
        uid: assigns.uid,
        parent_uid: parent_uid,
        root_uid: root_uid,
        parent_sequence: parent_sequence,
        action: action
      })
    end
  end

  # Frontend edit mode narrows the tree to one block: its ancestors render
  # only the way down to it, and it renders as a whole. Blocks below it get
  # no focus and render as they always do.
  defp assign_focus(socket) do
    focus = socket.assigns[:focus]
    uid = socket.assigns.uid

    role =
      case focus do
        %{target: ^uid} -> :target
        %{path: path} -> if uid in path, do: :ancestor
        _ -> nil
      end

    assign(socket, focus: focus, focus_role: role)
  end

  @doc """
  Returns the focus a parent passes to its children: the focus itself while
  the parent is an ancestor of the selected block, `nil` otherwise.
  """
  def child_focus(focus, :ancestor), do: focus
  def child_focus(_focus, _role), do: nil

  @doc """
  Narrows child shells to the branch leading to the selected block when the
  parent is its ancestor, so a focused editor renders only that path. Any
  other role returns the shells unchanged.
  """
  def focus_shells(shells, focus, :ancestor) do
    keep = [focus.target | focus.path]
    Enum.filter(shells, fn {uid, _, _} -> uid in keep end)
  end

  def focus_shells(shells, _focus, _role), do: shells

  defp insert_child_module(%{sequence: sequence, module_id: module_id, type: type}, socket) do
    module_reference = Brando.Content.SharedLibrary.reference(module_id)
    sequence = (is_binary(sequence) && String.to_integer(sequence)) || sequence

    empty_block_cs =
      BlockField.build_block(module_reference, socket.assigns.current_user_id, nil, socket.assigns.block_module, type)

    uid = Changeset.get_field(empty_block_cs, :uid)

    socket
    |> put_new_child(empty_block_cs, sequence)
    |> refresh_live_preview()
    |> push_event("b:scroll_to", %{selector: "[data-block-uid=\"#{uid}\"]"})
    |> then(&{:ok, &1})
  end

  @doc """
  Removes the child `uid` from this block, with its `:delete` op.
  """
  def delete_child(socket, uid) do
    changesets = socket.assigns.changesets
    block_list = socket.assigns.block_list
    updated_changesets = delete_child_changeset(changesets, uid)
    new_block_list = List.delete(block_list, uid)
    changeset = socket.assigns.form.source
    belongs_to = socket.assigns.belongs_to
    block_cs = get_block_changeset(changeset, belongs_to)

    has_children? = new_block_list !== []

    # if we deleted the last child block, put_assoc the empty children list
    updated_block_cs =
      if has_children? do
        block_cs
      else
        Changeset.put_assoc(block_cs, :children, [])
      end

    # NOTE: the form id must use this block's own uid — the deleted child's
    # uid would change the parent form's id on every delete
    own_uid = socket.assigns.uid

    updated_form =
      if belongs_to == :root do
        updated_changeset = Changeset.put_assoc(changeset, :block, updated_block_cs)

        to_form(
          updated_changeset,
          as: "entry_block",
          id: "entry_block_form-#{own_uid}"
        )
      else
        to_form(
          updated_block_cs,
          as: "child_block",
          id: "child_block_form-#{own_uid}"
        )
      end

    socket
    |> assign(:changesets, updated_changesets)
    |> assign(:block_list, new_block_list)
    |> assign(:has_children?, has_children?)
    |> assign_block_form(updated_form)
    |> update(:children_forms, &Map.delete(&1, uid))
    |> emit_block_op({:delete, uid})
    |> refresh_live_preview()
  end

  # A new child at `sequence`, as "add child" puts one in: its seed form, its
  # place in this block's list and the `:insert_child` op
  defp put_new_child(socket, block_cs, sequence) do
    uid = Changeset.get_field(block_cs, :uid)
    block_form = to_change_form(block_cs, %{sequence: sequence}, socket.assigns.current_user_id)

    socket
    |> put_child_seed_form(uid, block_form)
    |> assign(:has_children?, true)
    |> assign(:block_list, List.insert_at(socket.assigns.block_list, sequence, uid))
    |> assign(:changesets, insert_child_changeset(socket.assigns.changesets, uid, sequence))
    |> emit_block_op({:insert_child, socket.assigns.uid, uid, sequence, Ops.block_diff_params(block_cs)})
  end

  @doc """
  The block's `media_drop` while it takes dropped files, nil otherwise: not
  in a synchronized translation, whose blocks follow the source, and not
  while the block is an ancestor of the focused block, which renders only
  the way down to it and so would show no field for a new child.
  """
  def media_drop_open(%{source_locked: true}), do: nil
  def media_drop_open(%{focus_role: :ancestor}), do: nil
  def media_drop_open(%{media_drop: media_drop}), do: media_drop

  @doc """
  Appends one child per dropped file to this multi block, in the order of
  `kinds` (`:image` or `:video` per file), each a block of the `media_drop`
  child module with its ref ready for the file
  (`ContentBlocks.build_media_drop_blocks/5`), put in as "add child" puts
  one in. Returns the socket and, per file, the child's uid, the id of its
  ref's upload field (`MediaField`), which the browser hands the file to,
  and the token that upload reports back with. The block field keeps the
  pending drops (`BlockField`, "media_drop_pending"), so the cleanup of a
  failed upload follows a child moved to another block.
  """
  def insert_media_drop_children(socket, kinds) do
    %{module_reference: reference, ref_name: ref_name} = socket.assigns.media_drop

    assigns = socket.assigns

    {children, forms} =
      reference
      |> ContentBlocks.build_media_drop_blocks(ref_name, kinds, assigns.current_user_id, assigns.block_module)
      |> Enum.with_index(length(assigns.block_list))
      |> Enum.map_reduce(assigns.children_forms, fn {block_cs, sequence}, forms ->
        uid = Changeset.get_field(block_cs, :uid)
        form = to_change_form(block_cs, %{sequence: sequence}, assigns.current_user_id)
        child = %{uid: uid, field: media_drop_field_id(block_cs, ref_name), token: Brando.Utils.random_string(16)}
        emit_block_op(socket, {:insert_child, assigns.uid, uid, sequence, Ops.block_diff_params(block_cs)})
        {child, Map.put(forms, uid, form)}
      end)

    uids = Enum.map(children, & &1.uid)

    socket =
      assign(socket,
        has_children?: assigns.has_children? or children != [],
        children_forms: forms,
        block_list: assigns.block_list ++ uids,
        changesets: assigns.changesets ++ Enum.map(uids, &{&1, nil})
      )

    send_update(BlockField,
      id: "#{socket.assigns.form_id}-blocks-#{socket.assigns.block_field}",
      event: "media_drop_pending",
      children: Enum.map(children, &Map.take(&1, [:uid, :token]))
    )

    {refresh_live_preview(socket), children}
  end

  defp media_drop_field_id(block_cs, ref_name) do
    case Enum.find(Changeset.get_assoc(block_cs, :refs, :struct), &(&1.name == ref_name)) do
      %{uid: uid, data: %Brando.Villain.Blocks.VideoBlock{}} -> "block-#{uid}-video-upload"
      %{uid: uid} -> "block-#{uid}-upload"
    end
  end

  # The block's identity inputs — uid/type/anchor/multi/module_id/parent_id/
  # creator_id/marked_as_deleted/source. They have to be in the DOM on every
  # keystroke (the params contract: `validate_block` rebuilds every child from
  # whatever params arrive), but their *values* are invariant across an edit
  # session, so re-sending their markup in every diff is pure waste — measured
  # at 115 root blocks, 1 191 B of the 12 233 B a single keystroke would cost.
  #
  # Rendering them straight off `block_form` would make them untrackable: the
  # root path renders inside `<.inputs_for>`, whose body is a comprehension,
  # and a comprehension entry re-renders every dynamic that depends on one of
  # its own vars. `block_form` is a fresh struct on every validate, so all of
  # them would. Precomputing here puts them behind an ordinary assign instead,
  # and `assign/3` is a no-op when the new value compares equal — an edit that
  # does not touch them sends nothing.
  #
  # The markup is deliberately byte-identical to what `Input.hidden` emits,
  # `f--` prefix and all (`Input.input` interpolates a nil `id_prefix`).
  @hidden_block_fields [
    :uid,
    :type,
    :anchor,
    :multi,
    :module_id,
    :module_origin,
    :container_origin,
    :palette_origin,
    :parent_id,
    :creator_id,
    :marked_as_deleted
  ]

  defp assign_hidden_block_fields(socket) do
    case block_form_for_hidden_fields(socket) do
      nil ->
        assign(socket, :hidden_block_fields, [])

      block_form ->
        field_names =
          if block_form[:type].value == :slot,
            do: @hidden_block_fields ++ [:slot_kind, :slot_name, :slot_module_set, :slot_remap],
            else: @hidden_block_fields

        fields =
          Enum.map(field_names, fn name ->
            field = block_form[name]
            {field.name, "f--" <> field.id, hidden_field_value(field.value)}
          end)

        # `source` is rendered through `Input.input` without an `id_prefix`, so
        # unlike the others it keeps the bare field id.
        source = block_form[:source]

        assign(
          socket,
          :hidden_block_fields,
          fields ++ [{source.name, source.id, socket.assigns[:block_module]}]
        )
    end
  end

  # Root blocks render their identity inputs inside `<.inputs_for field={@form[:block]}>`,
  # so the names and ids have to match the form that `inputs_for` builds —
  # including the `_<persistent_id>` suffix it appends to the id. Child blocks
  # hold the block changeset directly.
  defp block_form_for_hidden_fields(%{assigns: %{belongs_to: :root, form: form}}) do
    case Phoenix.HTML.FormData.to_form(form.source, form, :block, []) do
      [block_form | _] ->
        persistent_id = Map.get(block_form.params, "_persistent_id", "0")
        %{block_form | id: "#{form.id}_block_#{persistent_id}"}

      _ ->
        nil
    end
  end

  defp block_form_for_hidden_fields(%{assigns: %{form: form}}), do: form
  defp block_form_for_hidden_fields(_socket), do: nil

  # Mirrors `Input.input`'s `maybe_html_escape/1` so the rendered value is
  # unchanged. `nil` stays `nil`, which HEEx drops the attribute for — same as
  # before, and the browser submits an empty string either way.
  defp hidden_field_value(true), do: "true"
  defp hidden_field_value(false), do: "false"
  defp hidden_field_value(value), do: value

  # A field-only change cannot move, add or remove children. Their forms
  # belong to them and other changes in the batch reach them directly.
  defp replace_children(socket, _block_cs, %{cascade?: false}), do: socket

  defp replace_children(socket, block_cs, msg) do
    %{current_user_id: current_user_id, id: id} = socket.assigns

    children =
      case Changeset.get_field(block_cs, :children) do
        children when is_list(children) -> children
        _not_loaded -> []
      end

    children_forms = Enum.map(children, &to_change_form(&1, %{}, current_user_id))

    for child_form <- children_forms do
      child_uid = Changeset.get_field(child_form.source, :uid)

      send_update(__MODULE__,
        id: "#{id}-child-#{child_uid}",
        event: "replace_form",
        form: child_form,
        saved?: msg[:saved?]
      )
    end

    socket
    |> assign(:children_forms, Map.new(children_forms, &{Changeset.get_field(&1.source, :uid), &1}))
    |> assign(:block_list, Enum.map(children, & &1.uid))
    |> assign(:changesets, Enum.map(children, &{&1.uid, nil}))
    |> assign(:has_children?, children != [])
  end

  # remount_js on a replace_form: re-boot JS widgets after THIS update's
  # patch — pushed from the Block so the event and the patch share one frame
  defp maybe_push_remount(socket, %{remount_js: mode} = msg) when mode in [true, :skip_focused] do
    opts = %{uid: socket.assigns.uid}
    opts = if msg[:cascade?] == false, do: Map.put(opts, :own_form, true), else: opts
    opts = if mode == :skip_focused, do: Map.put(opts, :skip_focused, true), else: opts
    push_event(socket, "b:component:remount_block", opts)
  end

  defp maybe_push_remount(socket, _msg), do: socket

  defp reset_changesets(socket, block_uid) do
    id = socket.assigns.id
    block_id = "#{id}-child-#{block_uid}"
    send_update(__MODULE__, id: block_id, event: "clear_changesets")
    socket
  end

  def update_changeset_data_block_var(socket, var_key, type, data, index \\ nil)

  def update_changeset_data_block_var(socket, var_key, type, data, index)
      when type in [:file, :image, :video, :gallery] do
    # Write the foreign key (:file_id / :image_id) — the field the input renders
    # from (extract_value/2) and the changeset persists. The payload has no :type
    # key, so `Map.get(data, :type)` would always write nil and reset the var.
    fk = :"#{type}_id"
    control = if is_integer(index), do: {var_key, index}, else: var_key

    socket
    |> update_var_in_changeset(%{key: var_key, index: index}, fk, Map.get(data, fk))
    |> assign(:owned_var_media, Map.put(socket.assigns[:owned_var_media] || %{}, control, fk))
  end

  def update_changeset_data_block_var(socket, var_key, :link, data, index) do
    identifier = Map.get(data, :identifier)
    update_var_in_changeset(socket, %{key: var_key, index: index}, :identifier, identifier)
  end

  def update_changeset_data_block_var(socket, _, _, _, _), do: socket

  # The commit must land in the changeset's CHANGES (nested put_assoc), not in
  # changeset.data — a data write renders correctly (hidden inputs pick it up)
  # but Repo.update never persists it, so an upload/pick followed directly by
  # save was silently lost. It only "worked" when a later edit in the same
  # block re-submitted the hidden input as a real change.
  defp update_var_in_changeset(socket, var_key, data_key, data_value) do
    %{form: %{source: changeset}, belongs_to: belongs_to, uid: uid} = socket.assigns
    # A newly inserted block can hold its vars only in changes. Commit the
    # pick there before collection, even if the hidden input has yet to publish.
    block = get_block_changeset(changeset, belongs_to)
    relation = if is_tuple(var_key), do: :table_rows, else: :vars

    with true <- block && is_list(Changeset.get_change(block, relation, Map.fetch!(block.data, relation))),
         {updated, path} <- put_var_change(block, var_key, data_key, data_value) do
      changeset = update_block_changeset(changeset, updated, belongs_to)

      # A pick or removal can deliberately restore the value from before
      # replace_form. Only the media input at its current position is targeted.
      prefix = if belongs_to == :root, do: ~w(entry_block block), else: ~w(child_block)
      target = if data_key != :identifier, do: prefix ++ path
      assign_block_form(socket, build_form_from_changeset(changeset, uid, belongs_to), target: target)
    else
      _ -> socket
    end
  end

  defp put_var_change(block, {row_key, var_key}, field, value) do
    rows = SubformHelpers.current_entries(block, :table_rows)

    with index when is_integer(index) <- Enum.find_index(rows, &(SubformHelpers.row_key(&1) == row_key)),
         {row, path} <- put_var_change(Enum.at(rows, index), %{key: var_key, index: nil}, field, value) do
      updated = List.replace_at(rows, index, row)
      {Changeset.put_assoc(block, :table_rows, updated), ["table_rows", to_string(index) | path]}
    end
  end

  defp put_var_change(owner, %{key: var_key, index: position}, data_key, data_value) do
    # Reuse pending var changesets when present — flattening them via get_field
    # would demote other in-flight var edits from changes to data and lose them.
    vars = SubformHelpers.current_entries(owner, :vars)
    # A module can have two controls with the same key. The form's index
    # distinguishes them. Older callbacks and table cells only name the key.
    at_position = is_integer(position) && Enum.at(vars, position)

    index =
      if at_position && Changeset.get_field(at_position, :key) == var_key,
        do: position,
        else: Enum.find_index(vars, &(Changeset.get_field(&1, :key) == var_key))

    if index do
      updated = List.update_at(vars, index, &put_var_value(&1, data_key, data_value))
      {Changeset.put_assoc(owner, :vars, updated), ["vars", to_string(index), to_string(data_key)]}
    end
  end

  # Link vars store the identifier struct for display, but the FK is what persists.
  defp put_var_value(var_cs, :identifier, identifier) do
    Changeset.put_change(var_cs, :identifier_id, identifier && identifier.id)
  end

  defp put_var_value(var_cs, data_key, data_value) do
    Changeset.put_change(var_cs, data_key, data_value)
  end

  def render_module(%{assigns: %{live_preview_active?: false}} = socket), do: socket

  def render_module(%{assigns: %{belongs_to: belongs_to}} = socket) do
    changeset = socket.assigns.form.source
    entry = socket.assigns.entry
    has_vars? = socket.assigns.has_vars?
    has_table_rows? = socket.assigns.has_table_rows?

    new_form =
      if belongs_to == :root do
        updated_changeset =
          render_and_update_entry_block_changeset(
            changeset,
            entry,
            has_vars?,
            has_table_rows?,
            false,
            render_live_preview_block?(socket)
          )

        to_form(updated_changeset,
          as: "entry_block",
          id: "entry_block_form-#{socket.assigns.uid}"
        )
      else
        updated_changeset =
          render_and_update_block_changeset(
            changeset,
            entry,
            has_vars?,
            has_table_rows?,
            false,
            render_live_preview_block?(socket)
          )

        to_form(updated_changeset,
          as: "child_block",
          id: "child_block_form-#{socket.assigns.uid}"
        )
      end

    assign(socket, :form, new_form)
  end

  def register_block_wanting_entry(block_ref, form_id, fields) do
    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      event: "register_block_wanting_entry",
      block_ref: block_ref,
      fields: fields
    )
  end

  # Only a container renders a palette select.
  defp renders_palette_options?(%{type: type}), do: type == :container

  # `nil`, not `[]`. `container_config` branches on
  # `if @palette_options` to decide select-vs-hidden-input, and `[]` is truthy —
  # returning it renders a `<select>` with no options, which submits nothing for
  # `block[palette_id]` and drops an already-set palette on the next validate.
  defp palette_options_for(assigns, opts_fun) do
    if renders_palette_options?(assigns), do: library_entries(:palette, opts_fun.()), else: nil
  end

  defp palette_query_opts(%{palette_namespace: nil}), do: %{cache: {:ttl, :infinite}}

  defp palette_query_opts(%{palette_namespace: namespace}),
    do: %{filter: %{namespace: namespace}, cache: {:ttl, :timer.minutes(5)}}

  def maybe_assign_container(%{assigns: %{container_id: nil}} = socket) do
    socket
    |> assign_new(:container, fn -> nil end)
    |> assign_new(:palette_options, fn assigns ->
      palette_options_for(assigns, fn -> %{cache: {:ttl, :infinite}} end)
    end)
  end

  def maybe_assign_container(%{assigns: %{container_id: container_id}} = socket) do
    case get_container(container_id, Map.get(socket.assigns, :container_origin, :local)) do
      nil ->
        # Still assign both, or `render(%{type: :container})` — which has no
        # `container_not_found` clause of its own until the one in `render.ex`
        # matches — would read unassigned keys and take the whole editor down.
        socket
        |> assign(:container_not_found, true)
        |> assign_new(:container, fn -> nil end)
        |> assign_new(:palette_options, fn -> nil end)

      container ->
        socket
        |> assign_new(:container, fn -> container end)
        |> assign_new(:palette_options, &container_palette_options(&1, container))
    end
  end

  defp container_palette_options(assigns, container) do
    if container.allow_custom_palette do
      palette_options_for(assigns, fn -> palette_query_opts(container) end)
    end
  end

  def maybe_assign_fragment(%{assigns: %{fragment_id: nil}} = socket) do
    assign_new(socket, :fragment, fn -> nil end)
  end

  def maybe_assign_fragment(%{assigns: %{fragment_id: fragment_id}} = socket) do
    case get_fragment(fragment_id) do
      nil ->
        # As in `maybe_assign_container/1`: `render(%{type: :fragment})` reads
        # `@fragment` (`render.ex:277`), so the flag alone is not enough.
        socket
        |> assign(:fragment_not_found, true)
        |> assign_new(:fragment, fn -> nil end)

      fragment ->
        assign_new(socket, :fragment, fn -> fragment end)
    end
  end

  def maybe_assign_datasource_meta(%{assigns: %{is_datasource?: true}} = socket) do
    module_datasource_module = socket.assigns.module_datasource_module
    module_datasource_type = socket.assigns.module_datasource_type
    module_datasource_query = socket.assigns.module_datasource_query

    assign_new(socket, :datasource_meta, fn ->
      module_datasource_module
      |> Brando.Datasource.get_meta(module_datasource_type, module_datasource_query)
      |> translate_meta_labels(module_datasource_module)
    end)
  end

  def maybe_assign_datasource_meta(socket) do
    assign_new(socket, :datasource_meta, fn -> nil end)
  end

  # Meta labels are msgids in the datasource schema's gettext domain, like
  # its field labels.
  defp translate_meta_labels(meta, module) when is_list(meta) do
    schema = Brando.Datasource.Registry.module!(module)
    gettext = schema.__modules__().gettext
    naming = schema.__naming__()
    domain = String.downcase("#{naming.domain}_#{naming.schema}")

    Enum.map(meta, fn
      %{label: label} = field when is_binary(label) -> %{field | label: Gettext.dgettext(gettext, domain, label)}
      field -> field
    end)
  rescue
    _ -> meta
  end

  defp translate_meta_labels(meta, _module), do: meta

  # A list datasource fills itself, so the editor can't see from the block
  # what ends up on the page. The block names it: the count and the first
  # titles, read once when the block mounts. A list can be long; only
  # `@preview_titles` are named.
  @preview_titles 12

  def maybe_assign_datasource_preview(%{assigns: %{is_datasource?: true, module_datasource_type: :list}} = socket) do
    assign_new(socket, :datasource_preview, fn -> datasource_preview(socket) end)
  end

  def maybe_assign_datasource_preview(socket), do: assign_new(socket, :datasource_preview, fn -> nil end)

  defp datasource_preview(socket) do
    module = Brando.Datasource.Registry.module!(socket.assigns.module_datasource_module)
    language = socket.assigns[:entry] && Map.get(socket.assigns.entry, :language)

    case Brando.Datasource.list_results(
           module,
           socket.assigns.module_datasource_query,
           block_vars(socket),
           language,
           :list
         ) do
      # A list can come grouped, e.g. split into columns for the template
      {:ok, entries} when is_list(entries) ->
        entries = entries |> List.flatten() |> Enum.filter(&is_map/1)
        %{count: length(entries), titles: preview_titles(module, Enum.take(entries, @preview_titles))}

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # With what their identifiers read, for the whole list
  defp preview_titles(module, entries) do
    entries =
      if function_exported?(module, :__identifier_preloads__, 0) and Enum.all?(entries, &is_struct(&1, module)),
        do: Brando.Content.preload_identifier(module, entries),
        else: entries

    Enum.map(entries, &preview_title(module, &1))
  end

  defp preview_title(module, entry) do
    if function_exported?(module, :__identifier__, 2) do
      Brando.Content.Identifier.title_text(module.__identifier__(entry))
    else
      Map.get(entry, :title) || Map.get(entry, :name) || "##{Map.get(entry, :id)}"
    end
  rescue
    _ -> Map.get(entry, :title) || "##{Map.get(entry, :id)}"
  end

  # A selection row renders the identifier it has loaded, or finds it among
  # `available_identifiers`, which only the picker fills. Rows put in the form
  # as bare ids (a synchronized translation's pending version, a restored
  # recovery copy) had neither and rendered nothing, not even their hidden
  # inputs. Their identifiers are loaded here, only the ones not yet known.
  def assign_selected_identifiers(%{assigns: %{is_datasource?: true, module_datasource_type: type}} = socket)
      when type in [:selection, :single] do
    known = MapSet.new(socket.assigns.available_identifiers, & &1.id)

    missing =
      for row <- selected_block_identifiers(socket),
          id = Changeset.get_field(row, :identifier_id),
          not is_nil(id),
          not loaded_identifier?(row.data, id),
          not MapSet.member?(known, id),
          uniq: true,
          do: id

    if missing == [] do
      socket
    else
      import Ecto.Query
      found = Brando.Repo.all(from i in Brando.Content.Identifier, where: i.id in ^missing)
      assign(socket, :available_identifiers, socket.assigns.available_identifiers ++ found)
    end
  end

  def assign_selected_identifiers(socket), do: socket

  # The rows as the form renders them: changesets, whose `identifier_id` may
  # differ from the identifier their data has loaded.
  defp selected_block_identifiers(%{assigns: %{form: form, belongs_to: belongs_to}}) do
    form.source
    |> get_block_changeset(belongs_to)
    |> Changeset.get_assoc(:block_identifiers)
  rescue
    _ -> []
  end

  defp loaded_identifier?(%{identifier: %Brando.Content.Identifier{id: id}}, id), do: true
  defp loaded_identifier?(_data, _id), do: false

  def maybe_assign_module(%{assigns: %{module_id: nil}} = socket) do
    socket
    |> assign_new(:module_name, fn -> nil end)
    |> assign_new(:module_class, fn -> nil end)
    |> assign_new(:module_code, fn -> nil end)
    |> assign_new(:module_type, fn -> nil end)
    |> assign_new(:heex_compiled_module, fn -> nil end)
    |> assign_new(:module_color, fn -> :blue end)
    |> assign_new(:module_write_with_ai, fn -> false end)
    |> assign_new(:media_drop, fn -> nil end)
    |> assign_new(:is_datasource?, fn -> false end)
    |> assign_new(:has_table_template?, fn -> false end)
    |> assign_new(:table_template, fn -> nil end)
    |> assign_new(:table_template_name, fn -> nil end)
    |> assign_new(:module_datasource_module, fn -> nil end)
    |> assign_new(:module_datasource_module_label, fn -> nil end)
    |> assign_new(:module_datasource_type, fn -> nil end)
    |> assign_new(:module_datasource_query, fn -> nil end)
    |> assign_new(:entry_template, fn -> nil end)
  end

  def maybe_assign_module(%{assigns: %{module_id: module_id}} = socket) do
    case get_module(module_id, Map.get(socket.assigns, :module_origin, :local)) do
      nil ->
        assign(socket, :module_not_found, true)

      module ->
        module_datasource_module = datasource_module_label(module)

        socket
        |> assign_new(:module_name, fn -> module.name end)
        |> assign_new(:module_class, fn -> module.class end)
        |> assign_new(:module_code, fn -> module.code end)
        |> assign_new(:module_translations, fn -> module.translations end)
        |> assign_new(:reads_position?, fn -> LiquidPreview.reads_position?(module, socket.assigns.belongs_to) end)
        |> assign_new(:module_type, fn -> module.type end)
        |> assign_new(:heex_compiled_module, fn -> nil end)
        |> assign_new(:module_color, fn -> module.color end)
        |> assign_new(:module_write_with_ai, fn -> module.write_with_ai == true end)
        |> assign_new(:media_drop, fn -> media_drop(module) end)
        |> assign_new(:is_datasource?, fn -> module.datasource end)
        |> assign_new(:has_table_template?, fn -> (module.table_template_id && true) || false end)
        |> assign_new(:table_template, fn -> module_table_template(module.table_template_id) end)
        |> assign_new(:table_template_name, &table_template_name/1)
        |> assign_new(:module_datasource_module, fn -> module.datasource_module end)
        |> assign_new(:module_datasource_module_label, fn -> module_datasource_module end)
        |> assign_new(:module_datasource_type, fn -> module.datasource_type end)
        |> assign_new(:module_datasource_query, fn -> module.datasource_query end)
        |> assign_new(:entry_template, fn -> module.entry_template end)
        |> maybe_register_block_wanting_entry()
    end
  end

  @doc """
  Where files dropped on a block of the multi `module` go (its `media_drop`):
  the child module, offered as the module picker offers it, the ref, and what
  that ref takes from an upload by kind (`MediaField.upload_policy/2`). Nil
  for a module without the setting, or one whose child or ref is gone or
  takes no uploads.
  """
  def media_drop(%{multi: true, media_drop_child: child_uid, media_drop_ref: ref_name} = module)
      when is_binary(child_uid) and is_binary(ref_name) do
    with %{} = child <- Enum.find(ModulePicker.child_modules(module.id), &(&1.uid == child_uid)),
         %{data: ref_block} <- Enum.find(child.refs, &(&1.name == ref_name)),
         kinds when kinds != %{} <- media_drop_kinds(ref_block) do
      %{
        module_reference: {Map.get(child, :library_origin) || :local, child.id},
        module_name: child.name,
        ref_name: ref_name,
        kinds: kinds
      }
    else
      _ -> nil
    end
  end

  def media_drop(_module), do: nil

  defp media_drop_kinds(%Brando.Villain.Blocks.PictureBlock{data: data}),
    do: media_drop_policies(image: data && data.config_target)

  defp media_drop_kinds(%Brando.Villain.Blocks.VideoBlock{data: data}),
    do: media_drop_policies(video: data && data.config_target)

  defp media_drop_kinds(%Brando.Villain.Blocks.MediaBlock{data: data}) do
    available = Brando.Villain.Blocks.MediaBlock.available_blocks(data)

    media_drop_policies(
      image: "picture" in available && media_drop_template_target(data, :template_picture),
      video: "video" in available && media_drop_template_target(data, :template_video)
    )
  end

  defp media_drop_kinds(_ref_block), do: %{}

  defp media_drop_template_target(data, key), do: get_in(data, [Access.key(key), Access.key(:config_target)]) || "default"

  defp media_drop_policies(targets) do
    for {kind, target} <- targets,
        target != false,
        policy = MediaField.upload_policy(kind, target || "default"),
        into: %{},
        do: {kind, policy}
  end

  defp datasource_module_label(module) do
    if module.datasource and module.datasource_module do
      module = Brando.Datasource.Registry.module!(module.datasource_module)
      domain = module.__naming__().domain
      schema = module.__naming__().schema

      gettext_module = module.__modules__().gettext
      gettext_domain = String.downcase("#{domain}_#{schema}")
      # Plural: the block's header says what it shows, e.g. "Selected cases"
      msgid = Brando.Utils.humanize(module.__naming__().plural, :downcase)

      Gettext.dgettext(gettext_module, gettext_domain, msgid)
    else
      ""
    end
  end

  defp table_template_name(%{table_template: table_template}) do
    if table_template do
      table_template.name
    end
  end

  defp module_table_template(nil), do: nil

  defp module_table_template(table_template_id) do
    var_preloads = Brando.Content.Var.preloads()

    {:ok, table_template} =
      Brando.Content.get_table_template(%{
        matches: %{id: table_template_id},
        preload: [vars: var_preloads]
      })

    table_template
  end

  def maybe_register_block_wanting_entry(%{assigns: %{block_initialized: false, is_datasource?: true}} = socket) do
    block_ref = {__MODULE__, socket.assigns.id}
    form_id = socket.assigns.form_id

    # A datasource block's query can read anything off the entry, so it takes
    # every field.
    register_block_wanting_entry(block_ref, form_id, :all)
    assign(socket, :consumes_entry?, true)
  end

  def maybe_register_block_wanting_entry(%{assigns: %{block_initialized: false}} = socket) do
    # check if the module code contains any entry variables. these can be in for loops, if/unless,
    # assign statements, or in the module code itself
    module_code = socket.assigns.module_code

    # Even a fixed translation implicitly reads the entry's language.
    fields = entry_fields_read(socket, module_code)
    translated? = socket.assigns.module_type == :liquid and socket.assigns[:module_translations] not in [nil, %{}]
    fields = if translated?, do: LiquidPreview.translation_fields(module_code, fields), else: fields

    case fields do
      [] ->
        :ok

      fields ->
        block_ref = {__MODULE__, socket.assigns.id}
        form_id = socket.assigns.form_id

        register_block_wanting_entry(block_ref, form_id, fields)
    end

    assign(socket, :consumes_entry?, translated? or may_read_entry?(socket, module_code))
  end

  def maybe_register_block_wanting_entry(socket), do: socket

  # Which entry fields this module actually reads, so the fan-out can skip
  # blocks a given field cannot affect.
  #
  # Delivering an entry change re-renders the whole block form — `@entry` is
  # consumed inside `<.form>`, and `Phoenix.Component.form/1` rebuilds its
  # assigns above its own `~H`, so a changed slot re-emits the entire subtree.
  # Measured at 115 blocks that all read `entry.title`: **290 KB and 339 ms of
  # server time for one settled keystroke**, one frame per block. That worst
  # case is structural and stays; what this removes is the far more common
  # shape — typing in `meta_description` waking every block that only reads
  # `entry.title`.
  #
  # HEEx modules take `:all`. They receive the entry through the render context
  # (`Render.heex_assigns/1`) rather than through a source-visible `entry.x`,
  # so no regex over the source can enumerate what they read. Failing open here
  # costs a re-render; failing closed renders stale entry data forever,
  # silently — the same asymmetry `may_read_entry?/2` is built around.
  defp entry_fields_read(%{assigns: %{module_type: :heex}}, module_code) do
    if Regex.run(~r/(?:entry\.|@entry\.)[\w]+/, module_code), do: :all, else: []
  end

  defp entry_fields_read(_socket, module_code) do
    ~r/(?:entry\.|@entry\.)([\w]+)/
    |> Regex.scan(module_code, capture: :all_but_first)
    |> Enum.map(&hd/1)
    |> Enum.uniq()
  end

  # Deliberately a *wider* test than the registration regex above, because the
  # two failure modes are not symmetric. Getting this wrong in the permissive
  # direction costs a re-render on entry change, as if `:entry` were never
  # dropped. Getting it wrong in the restrictive direction means a
  # block renders stale entry data forever, silently.
  #
  # So the registration regex is not reusable here: it only catches a literal
  # `entry.<field>`, and misses aliasing (`{% assign e = entry %}` … `{{ e.x }}`)
  # — which the comment above acknowledges the check is supposed to cover. Any
  # mention of the word at all keeps the block re-rendering on entry change,
  # and a HEEx module always does: it receives `entry` through its render context
  # (`Render.heex_assigns/1`), where no regex over the source would find it.
  defp may_read_entry?(socket, module_code) do
    socket.assigns.module_type == :heex or Regex.match?(~r/\bentry\b/, module_code)
  end

  # `consumes_entry?` is only set once a module has been resolved, so a block
  # without one (containers, fragments) accepts every entry update — nil is
  # deliberately not treated as false.
  # Kept as its own assign so a keystroke in an entry field other than
  # `language` leaves it unchanged, and the inputs that read it are not re-sent.
  defp assign_entry_language(socket),
    do: assign(socket, :entry_language, __MODULE__.Render.entry_language(socket.assigns[:entry]))

  defp drop_on_reentry(socket) do
    if socket.assigns[:consumes_entry?] == false do
      [:form, :children, :entry]
    else
      [:form, :children]
    end
  end

  defp maybe_parse_module(%{assigns: %{module_not_found: true}} = socket), do: socket

  defp maybe_parse_module(%{assigns: %{module_type: :liquid} = assigns} = socket) do
    cond do
      not assigns.block_initialized ->
        assign_liquid_preview(socket)

      assigns.reads_position? and (changed?(assigns, :list_index) or changed?(assigns, :list_count)) ->
        refresh_translated_preview(socket)

      true ->
        socket
    end
  end

  defp maybe_parse_module(%{assigns: %{module_code: module_code, module_type: :heex} = assigns} = socket) do
    block_initialized = assigns.block_initialized

    if block_initialized do
      socket
    else
      heex_compiled_module =
        try do
          Brando.Villain.HeexRenderer.get_or_compile!(
            admin_template_id(socket.assigns.module_origin, socket.assigns.module_id),
            module_code
          )
        rescue
          # credo:disable-for-next-line ExSlop.Check.Warning.RescueWithoutReraise
          e ->
            require Logger
            Logger.warning("Failed to compile HEEx module template: #{Exception.message(e)}")
            nil
        end

      socket
      |> assign(:liquid_splits, [])
      |> assign(:heex_compiled_module, heex_compiled_module)
    end
  end

  defp maybe_parse_module(socket) do
    assign(socket, liquid_splits: [])
  end

  defp refresh_translated_preview(%{assigns: %{module_type: :liquid, module_translations: texts}} = socket)
       when map_size(texts) > 0,
       do: assign_liquid_preview(socket)

  defp refresh_translated_preview(socket), do: socket

  defp assign_liquid_preview(%{assigns: assigns} = socket) do
    changeset = maybe_preload_changeset_data(assigns.form.source, :vars, assigns.belongs_to)
    vars = liquid_block_vars(changeset, assigns.belongs_to)

    context =
      if assigns[:module_translations] not in [nil, %{}] do
        LiquidPreview.translation_context(assigns, get_block_changeset(changeset, assigns.belongs_to))
      end

    splits = liquid_splits(assigns.module_code, vars, assigns.entry, context)
    assign(socket, :liquid_splits, drop_empty_preview(splits))
  end

  @doc """
  What the editor compiles a HEEx module's template under: by template, never
  by block. A compiled module stays loaded until the node restarts, and a new
  block has a new uid each time. The generated name also holds the code's hash,
  which alone is too short to tell unrelated templates apart.
  """
  def admin_template_id(module_origin, module_id), do: "admin_#{module_origin || :local}_#{module_id}"

  # Only markup left, e.g. a module that is its datasource and nothing else:
  # no preview, rather than an empty strip under the block's header.
  defp liquid_block_vars(changeset, belongs_to) do
    if belongs_to == :root do
      changeset
      |> Changeset.get_field(:block)
      |> Changeset.change()
      |> Changeset.get_assoc(:vars)
    else
      Changeset.get_assoc(changeset, :vars)
    end
  end

  @doc false
  # The module's code in pieces for the editor's inline preview: markup as it
  # is, and refs, vars and pictures to render in place.
  def liquid_splits(module_code, vars, entry, context \\ nil) do
    case LiquidPreview.strip_logic(module_code, context) do
      {:ok, module_code} ->
        module_code = strip_datasources(module_code)

        ~r/{% (?:ref|headless_ref) refs.(\w+) %}|<.*?>|\{\{\s?(.*?)\s?\}\}|{% picture ([a-zA-Z0-9_.?|"-]+) {.*} %}/
        |> Regex.split(module_code, include_captures: true)
        |> Enum.map(&liquid_split(&1, vars, entry))

      {:error, reason} ->
        [{:liquid_error, reason}]
    end
  end

  defp liquid_split(chunk, vars, entry) do
    case Regex.run(
           ~r/^{% (?:ref|headless_ref) refs.(?<ref>\w+) %}$|^{{ (?<content>[\w\s.|\"\']+) }}$|^{% picture (?<picture>[a-zA-Z0-9_.?|"-]+) {.*} %}$/,
           chunk,
           capture: :all_names
         ) do
      nil ->
        chunk

      ["content", "", ""] ->
        {:content, "content"}

      ["content | renderless", "", ""] ->
        {:content, "content"}

      ["entry." <> variable, "", ""] ->
        {:entry_variable, variable, liquid_render_entry_variable(variable, entry)}

      [module_variable, "", ""] ->
        {:module_variable, module_variable, liquid_render_module_variable(module_variable, vars)}

      ["", "entry." <> pic, ""] ->
        {:entry_picture, "entry." <> pic, liquid_render_entry_picture_src(pic, entry)}

      ["", pic, ""] ->
        {:module_picture, pic, liquid_render_module_picture_src(pic, vars)}

      ["", "", ref] ->
        {:ref, ref}
    end
  end

  defp drop_empty_preview(splits) do
    if Enum.all?(splits, &is_binary/1) and
         splits |> Enum.join() |> String.replace(~r/<[^>]*>/, "") |> String.trim() == "",
       do: [],
       else: splits
  end

  # if the assoc is not preloaded, meaning it is an %Ecto.Association.NotLoaded{} struct,
  # we preload it and stick it in the data field. My least favorite part of dealing with
  # changesets + revisions
  defp maybe_preload_changeset_data(changeset, assoc, :root) do
    if assoc_is_loaded(get_in(changeset, [Access.key(:data), Access.key(:block), Access.key(:vars)])) do
      changeset
    else
      update_in(changeset.data.block, &Brando.Repo.preload(&1, assoc))
    end
  end

  defp maybe_preload_changeset_data(changeset, assoc, _) do
    if assoc_is_loaded(get_in(changeset, [Access.key(:data), Access.key(:vars)])) do
      changeset
    else
      update_in(changeset.data, &Brando.Repo.preload(&1, assoc))
    end
  end

  defp assoc_is_loaded(%Ecto.Association.NotLoaded{}), do: false
  defp assoc_is_loaded(_), do: true

  @doc """
  Ask the Form to refresh the live preview after a structural change.

  Sequence is derived from list order at materialization, so structural
  changes do not fan out per-block sequence restamps or wait for an ack
  barrier before refreshing.
  """
  def refresh_live_preview(socket) do
    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "update_live_preview"
    )

    socket
  end

  def assign_available_identifiers(socket) do
    module = Brando.Datasource.Registry.module!(socket.assigns.module_datasource_module)
    query = socket.assigns.module_datasource_query
    entry = socket.assigns.entry

    {:ok, available_identifiers} =
      Brando.Datasource.list_results(
        module,
        query,
        block_vars(socket),
        Map.get(entry, :language),
        if(socket.assigns[:module_datasource_type] in [:selection, :single],
          do: socket.assigns.module_datasource_type,
          else: :*
        )
      )

    socket
    |> assign(:available_identifiers, available_identifiers)
    |> assign_selected_identifiers()
  end

  # The var changesets, built when asked for rather than held for the
  # component's lifetime. Retaining them cost 40.3% of a Block component's
  # memory (~18 KB of 45.8 KB) across every block in an entry, to serve one
  # caller: the datasource identifier query on datasource blocks only. The
  # editing surfaces build their own forms from `@form[:vars]` and never read
  # this.
  defp block_vars(%{assigns: %{belongs_to: :root}} = socket) do
    socket.assigns.form.source
    |> maybe_preload_changeset_data(:vars, :root)
    |> Changeset.get_field(:block)
    |> Changeset.change()
    |> Changeset.get_assoc(:vars)
  end

  defp block_vars(socket) do
    socket.assigns.form.source
    |> maybe_preload_changeset_data(:vars, socket.assigns.belongs_to)
    |> Changeset.get_assoc(:vars)
  end

  # we don't touch children_forms if the block is already initialized
  def maybe_assign_children(%{assigns: %{block_initialized: true}} = socket), do: socket

  def maybe_assign_children(%{assigns: %{children: []}} = socket) do
    socket
    |> assign_new(:block_list, fn -> [] end)
    |> assign_new(:changesets, fn -> [] end)
    |> assign(:children_forms, %{})
  end

  def maybe_assign_children(%{assigns: %{type: :container}} = socket),
    do: do_assign_children(socket)

  def maybe_assign_children(%{assigns: %{type: type}} = socket) when type in [:module, :slot],
    do: do_assign_children(socket)

  def maybe_assign_children(socket) do
    socket
    |> assign_new(:block_list, fn -> [] end)
    |> assign_new(:changesets, fn -> [] end)
  end

  # A form's children (`form[:children].value`) are its changes, and those
  # name a child the form lets go as a `:replace` changeset: one a materialized
  # root (`BlockField.materialized_form/3`) no longer holds because it was
  # moved to another parent, or a restored copy left out. It is not shown,
  # and `has_children?` does not count it.
  defp held_children(children) when is_list(children),
    do: Enum.reject(children, &match?(%Ecto.Changeset{action: action} when action in [:replace, :delete], &1))

  defp held_children(children), do: children

  defp do_assign_children(%{assigns: %{children: children}} = socket) do
    current_user_id = socket.assigns.current_user_id
    children = held_children(children)

    children_forms =
      Map.new(children, &{extract_uid(&1), to_change_form(&1, %{}, current_user_id)})

    socket
    |> assign(:children_forms, children_forms)
    |> assign_new(:changesets, fn -> Enum.map(children, &{extract_uid(&1), nil}) end)
    |> assign_new(:block_list, fn -> Enum.map(children, &extract_uid(&1)) end)
  end

  defp extract_uid(%{uid: uid}), do: uid

  defp extract_uid(%Ecto.Changeset{} = cs) do
    Ecto.Changeset.get_field(cs, :uid)
  end

  # Child seed forms mirror BlockField's seed_forms: put on insert, drop on
  # delete, read once at a child's first mount — never reordered (block_list
  # is the one order truth) and never reconciled with mounted children.
  defp put_child(socket, block_cs, sequence) do
    uid = Changeset.get_field(block_cs, :uid)
    block_form = to_form(block_cs, as: "child_block", id: "child_block_form-#{uid}")

    socket
    |> put_child_seed_form(uid, block_form)
    |> assign(:has_children?, true)
    |> assign(:block_list, List.insert_at(socket.assigns.block_list, sequence, uid))
    |> assign(:changesets, insert_child_changeset(socket.assigns.changesets, uid, sequence))
  end

  defp put_child_seed_form(socket, uid, form) do
    update(socket, :children_forms, &Map.put(&1, uid, form))
  end

  @doc """
  The shells a parent's keyed `:for` renders its children from: order from
  `block_list`, form from the `children_forms` seed map. Fails loudly on a
  missing seed — every child insert path must seed before emitting its op.
  """
  def child_shells(block_list, children_forms) do
    block_list
    |> Enum.with_index()
    |> Enum.map(fn {uid, list_index} -> {uid, Map.fetch!(children_forms, uid), list_index} end)
  end

  def open_named_slot(socket, ref_name) do
    case collection_ref(socket, ref_name) do
      %{data: %{type: "blocks", data: data}} = ref ->
        ensure_collection(socket, :region, ref_name, data.module_set, nil, ref.description || ref_name)

      _ ->
        socket
    end
  end

  def assign_unused_collections(%{assigns: %{type: :module, multi: false}} = socket) do
    owner = collection_owner(socket)
    definitions = CollectionLifecycle.definitions(owner)

    unused =
      owner
      |> CollectionLifecycle.unused(definitions)
      |> Enum.map(fn slot ->
        %{
          uid: slot.uid,
          kind: slot.slot_kind,
          name: slot.slot_name,
          label: CollectionLifecycle.label(slot),
          restore?: slot.slot_kind == :footnote && CollectionLifecycle.text_ref?(definitions, slot.slot_name)
        }
      end)

    assign(socket, :unused_collections, unused)
  end

  def assign_unused_collections(socket), do: socket

  defp collection_owner(socket) do
    owner = socket.assigns.form.source |> get_block_changeset(socket.assigns.belongs_to) |> Changeset.apply_changes()
    slots = Enum.map(socket.assigns.block_list, &Changeset.apply_changes(socket.assigns.children_forms[&1].source))
    %{owner | children: slots}
  end

  def unused_collection_action(socket, action, %{"uid" => uid} = params) do
    socket = assign_unused_collections(socket)

    case Enum.find(socket.assigns.unused_collections, &(&1.uid == uid)) do
      nil ->
        socket

      slot ->
        apply_unused_collection_action(socket, action, slot, uid, params)
    end
  end

  def unused_collection_action(socket, _, _), do: socket

  defp apply_unused_collection_action(socket, action, slot, uid, params) do
    case action do
      "open_unused_collection" ->
        assign(socket, open_slot_uid: uid, slot_title: slot.name)

      "delete_unused_collection" ->
        {:ok, socket} = update(%{event: "delete_block", uid: uid, dom_id: nil}, socket)
        assign(socket, open_slot_uid: nil)

      "restore_note_reference" when slot.restore? ->
        restore_note_reference(socket, slot, uid)

      "choose_region_remap" when slot.kind == :region ->
        request_region_remap(socket, "region_remap_targets", uid, %{})

      "remap_region" when slot.kind == :region ->
        request_region_remap(socket, "remap_region", uid, %{name: params["name"]})

      _ ->
        socket
    end
  end

  defp restore_note_reference(socket, slot, uid) do
    case instance_ref(socket, slot.name) do
      %{uid: ref_uid} ->
        push_event(socket, "b:tiptap:insert_footnote:block-#{ref_uid}-rich-text", %{uid: uid, restore: true})

      _ ->
        socket
    end
  end

  defp request_region_remap(socket, event, uid, extra) do
    send_update(
      BlockField,
      Map.merge(extra, %{
        id: "#{socket.assigns.form_id}-blocks-#{socket.assigns.block_field}",
        event: event,
        owner_uid: socket.assigns.uid,
        uid: uid,
        reply_to: socket.assigns.myself
      })
    )

    socket
  end

  def create_footnote(socket, %{"ref_name" => name, "tiptap_id" => tiptap_id}) do
    case {collection_ref(socket, name), instance_ref(socket, name)} do
      {%{data: %{type: "text", data: %{footnotes: true} = data}}, %{uid: ref_uid}}
      when tiptap_id == "block-" <> ref_uid <> "-rich-text" ->
        modules = BlockSlots.modules(data.footnote_module_set)
        insert_footnote(socket, modules, name, data, tiptap_id)

      _ ->
        socket
    end
  end

  def create_footnote(socket, _params), do: socket

  defp insert_footnote(socket, [], _name, data, _tiptap_id) do
    put_flash(
      socket,
      :error,
      gettext("Add a Text module to the %{set} module set before creating a note.", set: data.footnote_module_set)
    )
  end

  defp insert_footnote(socket, [module | _], name, data, tiptap_id) do
    uid = Brando.Utils.generate_uid()

    socket
    |> ensure_collection(:footnote, name, data.footnote_module_set, {uid, module.id}, gettext("Footnote"))
    |> push_event("b:tiptap:insert_footnote:#{tiptap_id}", %{uid: uid})
  end

  # Write with AI in a text block's toolbar, when the block's module turns it
  # on. The `block_text` site prompt, when there is one, adds its
  # instructions and picks the model; the reply goes back to the editor as a
  # suggestion. The module is read again here rather than trusted from the
  # rendered toolbar.
  def generate_rich_text(socket, %{"ref_name" => name, "tiptap_id" => id} = params) do
    config = RichTextAI.block_text_config(module_write_with_ai?(socket))

    with %{data: %{type: "text"}, uid: uid} <- instance_ref(socket, name),
         true <- id == "block-#{uid}-rich-text",
         true <- RichTextAI.enabled?(config),
         {:ok, prompt} <- RichTextAI.prompt(config[:prompt], params) do
      RichTextAI.start(socket, params, prompt, RichTextAI.ai_opts(config))
    else
      _ -> push_event(socket, "b:tiptap:ai:#{id}", %{request_id: params["request_id"], error: true})
    end
  end

  def generate_rich_text(socket, _), do: socket

  defp refresh_module_settings(%{assigns: %{module_id: module_id} = assigns} = socket, module_id)
       when not is_nil(module_id) do
    module = get_module(module_id, Map.get(assigns, :module_origin, :local))

    socket
    |> assign(:module_write_with_ai, match?(%{write_with_ai: true}, module))
    |> assign(:media_drop, module && media_drop(module))
  end

  defp refresh_module_settings(socket, _module_id), do: socket

  defp module_write_with_ai?(%{assigns: %{module_id: id} = assigns}) when not is_nil(id),
    do: match?(%{write_with_ai: true}, get_module(id, Map.get(assigns, :module_origin, :local)))

  defp module_write_with_ai?(_socket), do: false

  def handle_async({:tiptap_ai, id, request}, result, socket) do
    {:noreply, RichTextAI.finish(socket, id, request, result)}
  end

  def open_footnote(socket, %{"uid" => uid} = params) do
    case socket.assigns.children_forms[uid] do
      %{source: source} ->
        if Changeset.get_field(source, :slot_kind) == :footnote &&
             Changeset.get_field(source, :slot_name) == params["ref_name"] do
          assign(socket, open_slot_uid: uid, slot_title: gettext("Footnote") <> footnote_number(params))
        else
          socket
        end

      _ ->
        put_flash(
          socket,
          :error,
          gettext("This footnote could not be found. Its marker may have been pasted without its content.")
        )
    end
  end

  defp footnote_number(params) do
    case Integer.parse(to_string(params["number"] || "")) do
      {n, ""} when n > 0 -> " #{n}"
      _ -> ""
    end
  end

  defp collection_ref(socket, name) do
    # The definition controls capabilities; hidden ref inputs are content,
    # not permission to turn a disabled feature on.
    case get_module(socket.assigns.module_id, socket.assigns.module_origin) do
      %{refs: refs} when is_list(refs) -> Enum.find(refs, &(&1.name == name))
      _ -> nil
    end
  end

  defp instance_ref(socket, name) do
    socket.assigns.form.source
    |> get_block_changeset(socket.assigns.belongs_to)
    |> Changeset.get_assoc(:refs, :struct)
    |> Enum.find(&(&1.name == name))
  end

  defp ensure_collection(socket, kind, name, module_set, initial, title) do
    existing = if kind == :region, do: existing_region_uid(socket, name)

    if existing do
      assign(socket, open_slot_uid: existing, slot_title: title)
    else
      add_collection(socket, kind, name, module_set, initial, title)
    end
  end

  defp existing_region_uid(socket, name) do
    Enum.find_value(socket.assigns.children_forms, fn {uid, form} ->
      if form[:slot_kind].value == :region && form[:slot_name].value == name, do: uid
    end)
  end

  defp add_collection(socket, kind, name, module_set, initial, title) do
    uid = if initial, do: elem(initial, 0), else: Brando.Utils.generate_uid()

    slot =
      kind
      |> BlockSlots.build(name, module_set, socket.assigns.block_module, socket.assigns.current_user_id, uid)
      |> put_initial_collection_child(initial, socket.assigns)

    sequence = length(socket.assigns.block_list)
    form = to_change_form(slot, %{}, socket.assigns.current_user_id)

    socket
    |> put_child_seed_form(uid, form)
    |> assign(:has_children?, true)
    |> assign(:block_list, socket.assigns.block_list ++ [uid])
    |> assign(:changesets, insert_child_changeset(socket.assigns.changesets, uid, sequence))
    |> assign(:open_slot_uid, uid)
    |> assign(:slot_title, title)
    |> assign_unused_collections()
    |> emit_block_op({:insert_child, socket.assigns.uid, uid, sequence, Ops.block_diff_params(slot)})
  end

  defp put_initial_collection_child(slot, initial, assigns) do
    if initial do
      child =
        BlockField.build_block(
          elem(initial, 1),
          assigns.current_user_id,
          nil,
          assigns.block_module,
          :module
        )

      Changeset.put_assoc(slot, :children, [child])
    else
      slot
    end
  end

  defdelegate update_child_changeset(changesets, uid, new_changeset),
    to: BrandoAdmin.Components.Form.BlockChangesetList,
    as: :update_changeset

  defdelegate insert_child_changeset(changesets, uid, position),
    to: BrandoAdmin.Components.Form.BlockChangesetList,
    as: :insert_changeset

  defdelegate delete_child_changeset(changesets, uid),
    to: BrandoAdmin.Components.Form.BlockChangesetList,
    as: :delete_changeset

  defp put_children(changeset, children_list) do
    actioned_children = Enum.map(children_list, &Brando.Utils.set_action/1)

    if changeset.data.__struct__ == Brando.Content.Block do
      Changeset.put_assoc(changeset, :children, actioned_children)
    else
      updated_block_changeset =
        changeset
        |> Changeset.get_assoc(:block)
        |> Changeset.put_assoc(:children, actioned_children)

      Changeset.put_assoc(changeset, :block, updated_block_changeset)
    end
  end

  ## Render delegation
  ## All render/1 clauses and function components live in Block.Render.
  ## Externally-used components are delegated below for backwards compatibility.

  defdelegate render(assigns), to: __MODULE__.Render

  @doc "Renders the block insertion control."
  defdelegate plus(assigns), to: __MODULE__.Render

  @doc "Renders a block editor block."
  defdelegate block(assigns), to: __MODULE__.Render

  @doc "Renders a block reference field."
  defdelegate ref(assigns), to: __MODULE__.Render

  @doc """
  Whether a re-render has to include the block's children rather than the
  `[$ content $]` placeholder.

  A normal validate renders with `skip_children: true` and lets the live preview
  splice its existing child DOM into the placeholder. That only works while the
  children are still on screen — while the block was inactive it rendered as
  `""`, so reactivating it leaves the preview with nothing to splice and the raw
  placeholder on screen.

  This applies at any depth, including ordinary modules with owned collections.
  Empty containers and multi modules still emit a content placeholder, so their
  ability to own children matters even before the first child is inserted.
  """
  def should_force_live_preview_update?(changeset, updated_changeset, belongs_to) do
    block_changeset = get_block_changeset(changeset, belongs_to)
    updated_block_changeset = get_block_changeset(updated_changeset, belongs_to)

    # Reading an unloaded association through get_field/2 raises for persisted
    # blocks. Inspect the stored tree without asking Ecto to load the relation.
    children = Map.get(updated_block_changeset.changes, :children, updated_block_changeset.data.children)

    owns_children? =
      Changeset.get_field(block_changeset, :type) in [:container, :slot] ||
        Changeset.get_field(block_changeset, :multi) == true ||
        match?([_ | _], children)

    owns_children? &&
      Changeset.get_field(block_changeset, :active) == false &&
      Changeset.get_field(updated_block_changeset, :active) == true
  end

  @doc """
  Build a form from a changeset based on whether it belongs to the root or not.
  """
  def build_form_from_changeset(changeset, uid, belongs_to) do
    if belongs_to == :root do
      to_form(changeset,
        as: "entry_block",
        id: "entry_block_form-#{uid}"
      )
    else
      to_form(changeset,
        as: "child_block",
        id: "child_block_form-#{uid}"
      )
    end
  end

  def maybe_put_empty_children(changeset, false) do
    updated_block_cs =
      changeset
      |> Changeset.get_assoc(:block)
      |> Changeset.put_assoc(:children, [])

    Changeset.put_assoc(changeset, :block, updated_block_cs)
  end

  def maybe_put_empty_children(changeset, true) do
    changeset
  end

  @doc """
  The drag group of a multi module block's children. A child moves between
  the multi blocks of one module, which take the same entry modules. The
  canvas and the Outline (`"outline-" <> group`) both drag by it.
  """
  def multi_children_group(module_id, module_origin), do: "multi-#{module_origin || :local}-#{module_id}"

  @doc """
  The drag group of a block's children, or nil for a block whose children
  are not dragged to another block: a multi module block's
  (`multi_children_group/2`), or a container's, whose children move between
  containers in the Outline.
  """
  def children_group(%{type: :container}), do: "container-children"

  def children_group(%{type: :module, multi: true, module_id: id, module_origin: origin}),
    do: multi_children_group(id, origin)

  def children_group(_block), do: nil

  @doc """
  Where `uid` goes when moved `by` places (-1 up, 1 down) among `order`, its
  siblings' uids: `{old_index, new_index}`, or nil when it is not there or
  is already first (up) or last (down).
  """
  def move_positions(order, uid, by) do
    count = length(order)

    with old when is_integer(old) <- Enum.find_index(order, &(&1 == uid)),
         new when new >= 0 and new < count <- old + by do
      {old, new}
    else
      _ -> nil
    end
  end

  @doc """
  Assign a rebuilt block form AND mirror its changes into the BlockField op
  state (single-owner block state).

  This is the chokepoint for content commits: every handler that rebuilds
  this block's form must assign it through here so the uid-keyed diff store
  stays save-complete. Forms never travel between components — each block
  owns its form exclusively; the parent only sees param-diff ops.

  Exceptions that intentionally assign `:form` directly: live-preview
  render stamping (`rendered_html`/`rendered_at` only — materialization
  strips render artifacts anyway).

  What reaches the edit session is the fields the event changed
  (`Ops.field_op/5`), so someone working in another field of the block
  keeps their change. `target:` is the input a `validate_block` event
  names (`_target`).
  """
  def assign_block_form(socket, form, opts \\ []) do
    op = form_op(socket, form, opts[:target])

    op =
      if opts[:target] && BrandoAdmin.Components.Form.SharedText.active?(socket),
        do: Ops.validation(op),
        else: op

    socket
    |> assign(:form, form)
    |> refresh_translated_preview()
    |> assign_hidden_block_fields()
    |> watch_carried_var_videos()
    |> emit_block_op(op)
    |> assign_unused_collections()
  end

  # How long after another editor's change replaced this block's form an
  # event can still carry the values the browser showed before it.
  @stale_ms 1_000

  defp form_op(socket, form, target) do
    uid = socket.assigns.uid

    with %{source: %Changeset{} = before} <- socket.assigns[:form],
         {:ok, op} <- Ops.field_op(before, form.source, uid, replaced(socket), target) do
      op
    else
      _ -> {:update, uid, Ops.block_diff_params(form.source)}
    end
  end

  # The form before the last replace and the one that replaced it: the
  # fields where they differ are the ones the other editor's change touched.
  defp replaced(socket) do
    case socket.assigns[:replaced] do
      {%{source: %Changeset{} = stale}, %{source: %Changeset{} = replacing}, at} ->
        if System.monotonic_time(:millisecond) - at < @stale_ms, do: {stale, replacing}

      _ ->
        nil
    end
  end

  @doc """
  Send a block op to the owning BlockField's reducer (see `Ops.apply_op/2`).

  Works from any nesting level — the BlockField component id is derived from
  `form_id` + `block_field`, which every block receives.
  """
  def emit_block_op(socket, nil), do: socket

  def emit_block_op(socket, op) do
    send_update(BlockField,
      id: "#{socket.assigns.form_id}-blocks-#{socket.assigns.block_field}",
      event: "block_op",
      op: op
    )

    socket
  end

  # A media association on a ref changed (image/video/gallery/file selected, swapped
  # or cleared). The new player must be mounted by the host frontend's JS, which a
  # block-level morphdom can't do — it would swap in inert markup and leave a gray
  # box. So fall back to a full live-preview reload (the form re-mints the cache key,
  # the iframe reloads, the frontend boots the player) — the same path used on open.
  # Non-media ref edits (captions, text) stay on the cheap block-level morphdom path.
  defp maybe_reload_or_update_live_preview(%{assigns: %{live_preview_active?: true}} = socket, true) do
    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      event: "reload_live_preview"
    )

    socket
  end

  defp maybe_reload_or_update_live_preview(socket, _media_ref?) do
    maybe_update_live_preview_block(socket)
  end

  @doc """
  The provider reported a video a ref or var shows as ready
  (`BrandoAdmin.LiveView.Form.ProcessingWatch`): reload the live preview, as
  for a newly picked video, so the frontend boots its player. Not an edit,
  so the block's state is left alone: a render reads a video still with its
  provider again by id (`Brando.Villain.Parser`). `form_id` is nil outside an
  entry form, which has no preview.
  """
  def reload_live_preview_when_ready(form_id, shown, processed)

  def reload_live_preview_when_ready(form_id, %{status: was}, %{status: :ready})
      when not is_nil(form_id) and was != :ready do
    send_update(BrandoAdmin.Components.Form, id: form_id, event: "reload_live_preview")
  end

  def reload_live_preview_when_ready(_form_id, _shown, _processed), do: :ok

  # Keys in an update_ref_data payload that introduce, swap or remove a media
  # association whose frontend player must be JS-mounted (video/gallery/image/file).
  defp media_ref_change?(params) do
    Enum.any?(
      [
        :image_id,
        :video_id,
        :gallery_id,
        :file_id,
        :video_data,
        :add_gallery_image_id,
        :add_gallery_video_id,
        :remove_gallery_image_id,
        :remove_gallery_video_id,
        :replace_gallery_image,
        :replace_gallery_image_id
      ],
      &Map.has_key?(params, &1)
    )
  end

  @doc """
  Returns whether this block can patch its own HTML into the live preview.

  Slots, single-entry modules with children and translations that read
  the current position need their root rendered from the block field.
  """
  def render_live_preview_block?(%{assigns: %{live_preview_active?: true} = assigns}) do
    assigns[:belongs_to] != :slot && assigns[:type] != :slot && !assigns[:reads_position?] &&
      !(assigns[:type] == :module && assigns[:multi] == false && assigns[:has_children?] == true)
  end

  def render_live_preview_block?(_socket), do: false

  def maybe_update_live_preview_block(%{assigns: %{live_preview_active?: true}} = socket) do
    if render_live_preview_block?(socket), do: preview_block(socket), else: preview_root(socket)
  end

  def maybe_update_live_preview_block(socket), do: socket

  defp preview_block(socket) do
    %{
      form: %{source: changeset},
      belongs_to: belongs_to,
      has_children?: has_children?,
      form_id: form_id
    } = socket.assigns

    block_cs = get_block_changeset(changeset, belongs_to)
    rendered_html = Changeset.get_field(block_cs, :rendered_html)
    uid = Changeset.get_field(block_cs, :uid)

    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      event: "update_live_preview_block",
      rendered_html: rendered_html,
      uid: uid,
      has_children?: has_children?
    )

    socket
  end

  # The block cannot render on its own, so the root it belongs to is patched
  # instead (`BlockField` "preview_root"). The op this edit emitted reaches the
  # field first: both are messages to the same process.
  defp preview_root(socket) do
    send_update(BlockField,
      id: "#{socket.assigns.form_id}-blocks-#{socket.assigns.block_field}",
      event: "preview_root",
      uid: socket.assigns.uid
    )

    socket
  end

  def get_fragment(nil), do: nil

  # Non-raising, to match `get_container/1`. The bang version meant a block
  # referencing a DELETED fragment raised `Ecto.NoResultsError` mid-render and
  # took the editor LiveView down with every unsaved block edit — and it made
  # `maybe_assign_fragment/1`'s `nil ->` branch unreachable, so the
  # `fragment_not_found` chrome could never render.
  def get_fragment(id) do
    case Brando.Pages.get_fragment(%{matches: %{id: id}}) do
      {:ok, fragment} -> fragment
      {:error, {:fragment, :not_found}} -> nil
    end
  end

  def get_container(id, origin \\ :local), do: Brando.Content.fetch_container(id, origin)
  def get_module(id, origin \\ :local), do: Brando.Content.fetch_module(id, origin)

  # `render_html?: false` skips the Villain render entirely — the output is only
  # consumed by live preview, and both preview-open and save re-render from
  # scratch, so there is no point paying a full Liquid render per validate
  # while the preview is closed.
  def render_and_update_entry_block_changeset(
        changeset,
        entry,
        has_vars?,
        has_table_rows?,
        force_render? \\ false,
        render_html? \\ true
      )

  def render_and_update_entry_block_changeset(changeset, _entry, _has_vars?, _has_table_rows?, _force_render?, false) do
    changeset
  end

  @decorate span("brando.block.render", force_render: :force_render?)
  def render_and_update_entry_block_changeset(changeset, entry, has_vars?, has_table_rows?, force_render?, true) do
    Tracing.set_attributes(render_attributes(Changeset.get_assoc(changeset, :block)))

    skip_children =
      if force_render? do
        :force_render
      else
        true
      end

    rendered_html = render_block_html(changeset, entry, has_vars?, has_table_rows?, true, skip_children)

    updated_block_changeset =
      changeset
      |> Changeset.get_assoc(:block)
      |> Changeset.put_change(:rendered_html, rendered_html)
      |> maybe_update_rendered_at()

    Changeset.put_assoc(changeset, :block, updated_block_changeset)
  end

  def render_and_update_block_changeset(
        changeset,
        entry,
        has_vars?,
        has_table_rows?,
        force_render? \\ false,
        render_html? \\ true
      )

  def render_and_update_block_changeset(changeset, _entry, _has_vars?, _has_table_rows?, _force_render?, false) do
    changeset
  end

  @decorate span("brando.block.render", force_render: :force_render?)
  def render_and_update_block_changeset(changeset, entry, has_vars?, has_table_rows?, force_render?, true) do
    Tracing.set_attributes(render_attributes(changeset))
    skip_children = if force_render?, do: :force_render, else: true
    rendered_html = render_block_html(changeset, entry, has_vars?, has_table_rows?, false, skip_children)

    changeset
    |> Changeset.put_change(:rendered_html, rendered_html)
    |> maybe_update_rendered_at()
  end

  defp render_attributes(block_changeset) do
    %{
      "brando.block.uid": Changeset.get_field(block_changeset, :uid),
      "brando.module_id": Changeset.get_field(block_changeset, :module_id)
    }
  end

  defp render_block_html(changeset, entry, has_vars?, has_table_rows?, is_root, skip_children) do
    changeset
    |> Brando.Utils.apply_changes_recursively()
    |> reset_empty_vars(has_vars?, is_root)
    |> reset_table_rows(has_table_rows?, is_root)
    |> ensure_gallery_associations_loaded(is_root)
    |> Brando.Villain.render_block(entry,
      skip_children: skip_children,
      annotate_blocks: true
    )
  end

  # Ensure gallery objects have their image/video associations loaded for live preview
  # This only modifies the struct for rendering - never touches the persistence changeset
  defp ensure_gallery_associations_loaded(block, true) do
    case get_in(block, [Access.key(:block), Access.key(:refs)]) do
      nil ->
        block

      %Ecto.Association.NotLoaded{} ->
        block

      refs when is_list(refs) ->
        put_in(block, [Access.key(:block), Access.key(:refs)], load_galleries_in_refs(refs))

      _ ->
        block
    end
  end

  defp ensure_gallery_associations_loaded(block, false) do
    case Map.get(block, :refs) do
      nil -> block
      %Ecto.Association.NotLoaded{} -> block
      refs when is_list(refs) -> Map.put(block, :refs, load_galleries_in_refs(refs))
      _ -> block
    end
  end

  defp load_galleries_in_refs(refs) do
    Enum.map(refs, fn ref ->
      case Map.get(ref, :gallery) do
        nil -> ref
        %Ecto.Association.NotLoaded{} -> ref
        gallery -> Map.put(ref, :gallery, load_gallery_objects(gallery))
      end
    end)
  end

  defp load_gallery_objects(gallery) do
    case Map.get(gallery, :gallery_objects) do
      nil -> gallery
      %Ecto.Association.NotLoaded{} -> gallery
      objects when is_list(objects) -> Map.put(gallery, :gallery_objects, Enum.map(objects, &load_media/1))
      _ -> gallery
    end
  end

  defp load_media(obj) do
    obj
    |> maybe_load_image()
    |> maybe_load_video()
  end

  defp maybe_load_image(obj) do
    case {Map.get(obj, :image_id), Map.get(obj, :image)} do
      {nil, _} ->
        obj

      {_, %{id: _}} ->
        obj

      {image_id, _} ->
        case Brando.Images.get_image(image_id) do
          {:ok, image} -> Map.put(obj, :image, image)
          _ -> obj
        end
    end
  end

  defp maybe_load_video(obj) do
    case {Map.get(obj, :video_id), Map.get(obj, :video)} do
      {nil, _} ->
        obj

      {_, %{id: _}} ->
        obj

      {video_id, _} ->
        case Brando.Videos.get_video(video_id) do
          {:ok, video} -> Map.put(obj, :video, video)
          _ -> obj
        end
    end
  end

  defp maybe_update_rendered_at(%Changeset{changes: %{rendered_html: _}} = changeset) do
    Changeset.put_change(changeset, :rendered_at, DateTime.truncate(DateTime.utc_now(), :second))
  end

  defp maybe_update_rendered_at(changeset) do
    changeset
  end

  defp reset_empty_vars(block, true, _), do: block

  # if we don't have vars, force them to an empty list, since they get set to NotLoaded.
  defp reset_empty_vars(block, false, true) do
    put_in(block, [Access.key(:block), Access.key(:vars)], [])
  end

  defp reset_empty_vars(block, false, false) do
    put_in(block, [Access.key(:vars)], [])
  end

  defp reset_table_rows(block, true, _), do: block

  # if we don't have vars, force them to an empty list, since they get set to NotLoaded.
  defp reset_table_rows(block, false, true) do
    put_in(block, [Access.key(:block), Access.key(:table_rows)], [])
  end

  defp reset_table_rows(block, false, false) do
    put_in(block, [Access.key(:table_rows)], [])
  end

  def update_liquid_splits_entry_variables(liquid_splits, entry) do
    liquid_splits
    |> Enum.reduce([], fn
      {:entry_variable, variable, _}, acc ->
        [{:entry_variable, variable, liquid_render_entry_variable(variable, entry)} | acc]

      {:entry_picture, "entry." <> pic = pic_var, _}, acc ->
        [{:entry_picture, pic_var, liquid_render_entry_picture_src(pic, entry)} | acc]

      item, acc ->
        [item | acc]
    end)
    |> Enum.reverse()
  end

  def maybe_update_container(socket, [_block_type, "block", field])
      when field in ["container_id", "container_origin"] do
    changeset = socket.assigns.form.source
    block_cs = Changeset.get_assoc(changeset, :block)
    container_id = Changeset.get_field(block_cs, :container_id)
    container_origin = Changeset.get_field(block_cs, :container_origin) || :local
    container = get_container(container_id, container_origin)

    # `:palette_options` is derived from the container's `allow_custom_palette`
    # and `palette_namespace`, so it has to move with it. Re-assigning only
    # `:container` left the palette select showing the *previous* container's
    # options — `assign_new` in `maybe_assign_container/1` will not re-run.
    palette_options =
      if container && container.allow_custom_palette do
        palette_options_for(socket.assigns, fn -> palette_query_opts(container) end)
      end

    socket
    |> assign(:container, container)
    |> assign(:container_origin, container_origin)
    |> assign(:palette_options, palette_options)
  end

  def maybe_update_container(socket, _), do: socket

  defp library_entries(kind, fallback_opts) do
    with prefix when is_binary(prefix) <- Brando.Tenant.current_prefix(),
         site_key when is_binary(site_key) <- Brando.Tenant.current_site_key(),
         %Brando.Sites.Site{} = site <- Brando.Tenant.Registry.get_site_by_key(site_key) do
      kind
      |> Brando.Content.SharedLibrary.list_available(site, prefix)
      |> filter_library_entries(Map.get(fallback_opts, :filter, %{}))
    else
      _no_tenant ->
        case kind do
          :container -> Brando.Content.list_containers!(fallback_opts)
          :palette -> Brando.Content.list_palettes!(fallback_opts)
        end
    end
  end

  defp filter_library_entries(entries, filter) do
    Enum.filter(entries, fn entry ->
      Enum.all?(filter, fn
        {:namespace, value} -> entry.namespace == value
        _other -> true
      end)
    end)
  end

  def maybe_update_fragment(socket, [_block_type, "block", "fragment_id"]) do
    changeset = socket.assigns.form.source
    block_cs = Changeset.get_assoc(changeset, :block)
    fragment_id = Changeset.get_field(block_cs, :fragment_id)
    assign(socket, :fragment, get_fragment(fragment_id))
  end

  def maybe_update_fragment(socket, _), do: socket

  # if the target param updated is a var and it's not an image or file, we extract the value
  # and update the liquex block var.
  #
  # A child block's inputs are named `child_block[vars][i][value]`; a root block
  # wraps its block in an entry_block, so its inputs are
  # `entry_block[block][vars][i][value]`. Both shapes arrive here with the form
  # name as the first segment and `value` as the last, and `params` is the map
  # under that first segment — so the var is at the path in between.
  def maybe_update_liquex_block_var(socket, [_block_type, "vars", idx, "value"] = params_target, params) do
    update_liquex_block_var_from_target(socket, params_target, idx, params)
  end

  def maybe_update_liquex_block_var(socket, [_block_type, "block", "vars", idx, "value"] = params_target, params) do
    update_liquex_block_var_from_target(socket, params_target, idx, params)
  end

  def maybe_update_liquex_block_var(socket, _, _), do: socket

  defp update_liquex_block_var_from_target(socket, params_target, idx, params) do
    value = get_in(params, List.delete_at(params_target, 0))

    # `key` and `type` describe the var's *definition*, which this screen never
    # edits — only `value` changes here. Read them from the changeset rather
    # than the submitted params: requiring the DOM to round-trip a var's whole
    # definition on every keystroke is what made these hidden inputs 227 KB of
    # a 115-block mount, and reading them from params meant dropping one input
    # crashed the preview with `binary_to_existing_atom(nil)` instead of just
    # skipping an update.
    case var_definition(socket, idx) do
      {nil, _} -> socket
      {_, nil} -> socket
      {var_key, var_type} -> update_liquex_block_var(socket, var_key, var_type, %{value: value})
    end
  end

  # The var changesets are in the same order the form rendered them, so the
  # params index addresses the same var. Returns nils rather than raising if it
  # cannot be resolved — a missed live-preview refresh is recoverable, a crashed
  # editor process is not.
  defp var_definition(socket, idx) when is_binary(idx) do
    case Integer.parse(idx) do
      {index, ""} -> var_definition(socket, index)
      _ -> {nil, nil}
    end
  end

  defp var_definition(socket, index) when is_integer(index) do
    case socket |> block_vars() |> Enum.at(index) do
      nil -> {nil, nil}
      var_cs -> {Changeset.get_field(var_cs, :key), Changeset.get_field(var_cs, :type)}
    end
  end

  def update_liquex_block_var(socket, var_key, :image, data) do
    update_liquid_split_var(socket, var_key, preview_image_src(data[:image]))
  end

  def update_liquex_block_var(socket, var_key, :video, data) do
    video = Map.get(data, :video)
    source = video && (video.source_url || video.remote_id)
    update_liquid_split_var(socket, var_key, source)
  end

  def update_liquex_block_var(socket, var_key, :gallery, data) do
    update_liquid_split_var(socket, var_key, Map.get(data, :gallery_id))
  end

  # Link vars commit an identifier struct, not a bare value — the generic
  # clause's `Map.get(data, :value)` would blank the liquid split.
  def update_liquex_block_var(socket, var_key, :link, %{identifier: identifier} = data) do
    case identifier do
      %{title: title} -> update_liquid_split_var(socket, var_key, Brando.Content.Identifier.link_url(identifier) || title)
      _ -> update_liquid_split_var(socket, var_key, Map.get(data, :value))
    end
  end

  def update_liquex_block_var(socket, var_key, _var_type, data) do
    update_liquid_split_var(socket, var_key, Map.get(data, :value))
  end

  defp update_liquid_split_var(socket, var_key, new_value) do
    liquid_splits = socket.assigns.liquid_splits

    updated_liquid_splits =
      liquid_splits
      |> Enum.reduce([], fn
        {type, ^var_key, _prev_var_value}, acc ->
          [{type, var_key, new_value} | acc]

        item, acc ->
          [item | acc]
      end)
      |> Enum.reverse()

    assign(socket, :liquid_splits, updated_liquid_splits)
  end

  @doc "Builds a child block form for a direct update or a replacement of its whole tree."
  def to_change_form(child_block_or_cs, params, user, action \\ nil) do
    changeset =
      child_block_or_cs
      |> Brando.Content.Block.block_changeset(params, user)
      |> Map.put(:action, action)

    uid = Changeset.get_field(changeset, :uid)

    to_form(changeset,
      as: "child_block",
      id: "child_block_form-#{uid}"
    )
  end

  # The block's header already says what the datasource shows; its entries
  # are left out of the module's preview.
  defp strip_datasources(code),
    do: Regex.replace(~r/{% datasource %}.*?{% enddatasource %}/s, code, "")

  # `var_path_string` is the path after `entry.`, as for entry variables
  defp liquid_render_entry_picture_src(var_path_string, entry) do
    var_path =
      var_path_string
      |> String.split(".")
      |> Enum.map(&String.to_existing_atom/1)

    preview_image_src(Utils.try_path(entry, var_path))
  rescue
    ArgumentError -> ""
  end

  # A private upload may not have a public size yet. Only the editor can
  # show the original while it is processing.
  defp preview_image_src(%{path: path} = image) when is_binary(path) do
    case Utils.img_url(image, :original, prefix: Utils.media_url()) do
      "" -> Brando.Images.URL.editor_url(image)
      url -> url
    end
  end

  defp preview_image_src(_), do: ""

  defp liquid_render_module_picture_src(var_name, vars) do
    case Enum.find(vars, &(Changeset.get_field(&1, :key) == var_name)) do
      nil -> ""
      var_cs -> var_image_src(Changeset.apply_changes(var_cs))
    end
  end

  defp var_image_src(%{image_id: nil}), do: ""
  defp var_image_src(%{image_id: id, image: %{id: id} = image}), do: preview_image_src(image)

  # The var can have only the ID, or a new ID and the old image still
  # preloaded. Cache the query so a new generation evicts the old one.
  defp var_image_src(%{image_id: id}) do
    case Brando.Images.get_image(%{matches: %{id: id}, cache: {:ttl, :timer.minutes(3)}}) do
      {:ok, image} -> preview_image_src(image)
      {:error, _} -> ""
    end
  end

  # The value is the entry's data (a title an editor typed, say), shown as
  # text: it is never markup for the block editor.
  defp liquid_render_entry_variable(var_path_string, entry) do
    var_path =
      var_path_string
      |> String.split(".")
      |> Enum.map(&String.to_existing_atom/1)

    Brando.Utils.try_path(entry, var_path)
  rescue
    ArgumentError ->
      "{{ entry.#{var_path_string} }}"
  end

  defp liquid_render_module_variable(var, vars) do
    case Enum.find(vars, &(Changeset.get_field(&1, :key) == var)) do
      nil -> var
      var_cs -> Changeset.get_field(var_cs, :value)
    end
  end

  @doc """
  Inserts an identifier into the block_identifiers list.

  If the identifier previously existed in the original data (was persisted),
  we include its id so Ecto treats it as an update rather than insert.
  This prevents unique constraint violations when re-adding removed identifiers.

  The sequence is set to place the new identifier at the end of the list.
  """
  def insert_identifier(block_identifiers, identifier_id, original_identifiers \\ []) do
    # Check if this identifier was previously persisted
    existing = Enum.find(original_identifiers, &(&1.identifier_id == identifier_id && &1.id))

    # Calculate new sequence (highest current sequence + 1)
    new_sequence = get_next_sequence(block_identifiers)

    new_block_identifier =
      if existing,
        do: %{id: existing.id, identifier_id: identifier_id, sequence: new_sequence},
        else: %{identifier_id: identifier_id, sequence: new_sequence}

    block_identifiers ++ [new_block_identifier]
  end

  defp get_next_sequence(block_identifiers) do
    block_identifiers
    |> Enum.map(&Changeset.get_field(&1, :sequence))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> 0
      sequences -> Enum.max(sequences) + 1
    end
  end

  def remove_identifier(block_identifiers, identifier_id) do
    Enum.reject(
      block_identifiers,
      &(Changeset.get_field(&1, :identifier_id) == identifier_id)
    )
  end

  @doc """
  Updates a block changeset based on whether it belongs to the root or not.
  """
  def update_block_changeset(changeset, block_changeset, :root) do
    Changeset.put_assoc(changeset, :block, block_changeset)
  end

  def update_block_changeset(_changeset, block_changeset, _) do
    block_changeset
  end

  def get_block_data_changeset(block) do
    Changeset.get_embed(block[:data].form.source, :data)
  end

  @doc """
  Fetches the current block data (with pending changeset changes applied) as
  a plain map, optionally restricted to `fields` and merged with `overrides`.

  This is the canonical way for per-type block components to build the
  `ref_data` payload for `update_ref_data` commits.
  """
  def current_block_data_map(block, fields \\ nil, overrides \\ %{}) do
    block
    |> get_block_data_changeset()
    |> Changeset.apply_changes()
    |> Map.from_struct()
    |> then(&if fields, do: Map.take(&1, fields), else: &1)
    |> Map.merge(overrides)
  end

  @doc """
  Commit a one-shot ref-data change to the owning block component.

  Sends `update_ref_data` to the block, which rebuilds its form through the
  `assign_block_form/2` chokepoint — the change lands in the BlockField op
  store automatically, so it is save-complete the moment it commits (see
  the brando-blocks skill, `.claude/skills/brando-blocks/SKILL.md`).

  Do NOT use for per-keystroke updates — discrete commits only (select /
  reset / upload-complete / image-editor).

  Expects `target_ref` (`{module, id}`) and `ref_name` in the caller's assigns;
  `opts` carries the payload (`ref_data`, `image_id`, `video_id`, `force_render`…).
  """
  def commit_ref_data(socket, opts) do
    {module, id} = socket.assigns.target_ref
    ref_name = socket.assigns.ref_name

    Phoenix.LiveView.send_update(
      module,
      Keyword.merge([id: id, event: "update_ref_data", ref_name: ref_name], opts)
    )

    socket
  end

  @doc """
  Open the image editor for `image` from a block component.

  Registers the edit target on the parent Form, then pushes the editor init
  event from the calling component in the same render cycle (no race).

  Options:
    * `:block_target` — `{module, id}` of the editing component (required)
    * `:old_image_id` — pass when the edit replaces an existing image ref
    * `:gallery_object` — the gallery object the edit replaces the image of,
      `%{gallery_object_id: id | nil, placement: {type, id, placement}}`;
      handed back with the new copy (`image_editor_new_copy`)
  """
  def push_image_editor_init(socket, image, opts) do
    form_update =
      [
        id: socket.assigns.form_id,
        action: :set_edit_image_from_block,
        image: image,
        block_target: Keyword.fetch!(opts, :block_target)
      ] ++ Keyword.take(opts, [:old_image_id, :gallery_object])

    Phoenix.LiveView.send_update(BrandoAdmin.Components.Form, form_update)
    focal = Focal.of(image)

    Phoenix.LiveView.push_event(socket, "b:image_editor:init", %{
      image_src: Brando.Images.URL.editor_url(image),
      image_width: image.width,
      image_height: image.height,
      image_id: image.id,
      focal_x: focal.x,
      focal_y: focal.y,
      focal_mode: Focal.mode(focal),
      crop_groups: BrandoAdmin.Components.Form.build_crop_groups_for(image),
      config_target: image.config_target
    })
  end

  @doc """
  Resolve a ref's media association: preloaded value, else fetch by FK, else nil.

  Shared shape for picture (`:image`/`:image_id`) and video (`:video`/`:video_id`)
  components resolving their display media from the ref form.
  """
  def resolve_ref_association(nil, _assoc_field, _id_field, _fetch), do: nil

  def resolve_ref_association(ref_form, assoc_field, id_field, fetch) do
    ref_cs = ref_form.source
    id = Changeset.get_field(ref_cs, id_field)

    case {id, Changeset.get_field(ref_cs, assoc_field)} do
      {nil, _} ->
        nil

      {id, %{id: id} = value} ->
        value

      {id, _not_loaded_or_stale} ->
        case fetch.(id) do
          {:ok, value} -> value
          _ -> nil
        end
    end
  end

  @doc """
  Reconcile display media when the owning block supplies a different ref selection.

  An unchanged parent selection must not overwrite a local picker/upload result
  awaiting its commit, or newer processed metadata for the same asset.
  """
  def assign_ref_association(socket, ref_form, assoc_field, id_field, fetch) do
    selection = {ref_form[:uid].value, Changeset.get_field(ref_form.source, id_field)}

    if socket.assigns[:ref_media_selection] == selection do
      socket
    else
      {uid, id} = selection
      current = socket.assigns[assoc_field]

      media =
        if not is_nil(id) and match?({^uid, _}, socket.assigns[:ref_media_selection]) and
             is_map(current) and Map.get(current, :id) == id do
          current
        else
          resolve_ref_association(ref_form, assoc_field, id_field, fetch)
        end

      socket
      |> assign(assoc_field, media)
      |> assign(:ref_media_selection, selection)
    end
  end

  # After a save the table rows this block showed as new have ids: an upload
  # started in one names its new key (`Hooks`, `:saved_row_keys`). Only from
  # the block's own form: the save's blocks come from the edit session,
  # without the rows' keys.
  defp announce_saved_rows(%Phoenix.HTML.Form{source: shown}, saved_block, belongs_to) do
    shown_rows = shown |> get_block_changeset(belongs_to) |> SubformHelpers.current_entries(:table_rows)
    saved_rows = SubformHelpers.current_entries(saved_block, :table_rows)

    keys =
      shown_rows
      |> SubformHelpers.saved_pairs(saved_rows)
      |> Enum.flat_map(fn {row, saved} -> SubformHelpers.saved_row_key(row, saved) end)

    if keys != [], do: send(self(), {:saved_row_keys, Map.new(keys)})
  end

  defp announce_saved_rows(_form, _saved_block, _belongs_to), do: nil

  @doc """
  Gets the block changeset depending on whether it belongs to the root or not.
  """
  def get_block_changeset(changeset, :root), do: Changeset.get_assoc(changeset, :block)
  def get_block_changeset(changeset, _), do: changeset

  defp clear_preloaded_associations(changeset, params) do
    # Clear stale preloaded associations when updating foreign keys
    # This ensures the parser gets consistent data by setting the association to nil
    # rather than deleting the field entirely
    changeset =
      if Map.has_key?(params, :image_id) do
        # Clear the preloaded :image association since we're updating image_id
        Map.put(changeset, :data, Map.put(changeset.data, :image, nil))
      else
        changeset
      end

    changeset =
      if Map.has_key?(params, :video_id) do
        # Clear the preloaded :video association since we're updating video_id
        Map.put(changeset, :data, Map.put(changeset.data, :video, nil))
      else
        changeset
      end

    changeset =
      if Map.has_key?(params, :gallery_id) do
        # Clear the preloaded :gallery association since we're updating gallery_id
        Map.put(changeset, :data, Map.put(changeset.data, :gallery, nil))
      else
        changeset
      end

    changeset =
      if Map.has_key?(params, :file_id) do
        # Clear the preloaded :file association since we're updating file_id
        Map.put(changeset, :data, Map.put(changeset.data, :file, nil))
      else
        changeset
      end

    changeset
  end

  defp put_change_if_key_exists(changeset, key, params) do
    if Map.has_key?(params, key) do
      Changeset.put_change(changeset, key, normalize_media_id(params[key]))
    else
      changeset
    end
  end

  # Media id keys (image_id/video_id/gallery_id/file_id) are `:id` fields, but these
  # values arrive straight from the client (e.g. a picker) as strings and are written
  # with `put_change`, which does NOT cast — so a string id reaches Ecto and blows up
  # on insert. Coerce to an integer here; "" / nil mean "clear the association".
  defp normalize_media_id(nil), do: nil
  defp normalize_media_id(""), do: nil
  defp normalize_media_id(id) when is_integer(id), do: id

  defp normalize_media_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp add_media_to_gallery_ref(ref_changeset, media_type, media_id, current_user) do
    if gallery_contains_media?(Changeset.get_field(ref_changeset, :gallery), media_type, media_id) do
      ref_changeset
    else
      do_add_media_to_gallery_ref(ref_changeset, media_type, media_id, current_user)
    end
  end

  # The picker adds an image or video once: selecting one the gallery holds
  # removes it (every placement of it). A second add (a double click, or a
  # picker selection racing another editor's) is a no-op rather than a second
  # placement. A gallery may still hold one media more than once (imported or
  # written by code); each placement then has its own object and override.
  defp gallery_contains_media?(nil, _media_type, _media_id), do: false

  defp gallery_contains_media?(gallery, media_type, media_id) do
    id_field = media_id_field(media_type)
    media_id = to_string(media_id)

    Enum.any?(gallery.gallery_objects || [], fn object ->
      to_string(Map.get(object, id_field)) == media_id
    end)
  end

  defp do_add_media_to_gallery_ref(ref_changeset, media_type, media_id, current_user) do
    current_gallery = Changeset.get_field(ref_changeset, :gallery)

    {:ok, media} =
      case fetch_media(media_type, media_id) do
        {:ok, _} = result ->
          result

        {:error, reason} ->
          raise "add_media_to_gallery_ref: failed to fetch #{media_type} with id #{inspect(media_id)}: #{inspect(reason)}"
      end

    new_gallery_object =
      %{creator_id: current_user.id}
      |> put_media_fields(media_type, media_id, media)

    case current_gallery do
      nil ->
        new_gallery = %{
          config_target: "ref:gallery",
          gallery_objects: [Map.put(new_gallery_object, :sequence, 0)]
        }

        Changeset.put_assoc(ref_changeset, :gallery, new_gallery)

      gallery ->
        current_gallery_objects =
          Enum.map(gallery.gallery_objects || [], &preserve_gallery_object/1)

        new_gallery_objects = current_gallery_objects ++ [new_gallery_object]

        updated_gallery = %{
          id: Map.get(gallery, :id),
          config_target: Map.get(gallery, :config_target, "ref:gallery"),
          gallery_objects: sequence_gallery_objects(new_gallery_objects)
        }

        Changeset.put_assoc(ref_changeset, :gallery, updated_gallery)
    end
  end

  defp remove_media_from_gallery_ref(ref_changeset, media_type, media_id) do
    current_gallery = Changeset.get_field(ref_changeset, :gallery)
    id_field = media_id_field(media_type)

    case current_gallery do
      nil ->
        ref_changeset

      gallery ->
        existing_objects = gallery.gallery_objects || []
        updated_objects = Enum.reject(existing_objects, &(Map.get(&1, id_field) == media_id))

        if updated_objects == [] do
          Changeset.put_assoc(ref_changeset, :gallery, nil)
        else
          updated_gallery = %{
            id: Map.get(gallery, :id),
            config_target: Map.get(gallery, :config_target, "ref:gallery"),
            gallery_objects: sequence_gallery_objects(updated_objects)
          }

          Changeset.put_assoc(ref_changeset, :gallery, updated_gallery)
        end
    end
  end

  # Replace a media item in a gallery ref association (same position).
  # `new_media` is the full struct (avoids re-fetching from DB).
  defp replace_media_in_gallery_ref(ref_changeset, media_type, old_media_id, new_media, current_user) do
    current_gallery = Changeset.get_field(ref_changeset, :gallery)
    id_field = media_id_field(media_type)

    case current_gallery do
      nil ->
        ref_changeset

      gallery ->
        existing_objects = gallery.gallery_objects || []

        updated_objects =
          Enum.map(
            existing_objects,
            &replace_gallery_object(&1, media_type, id_field, old_media_id, new_media, current_user)
          )

        updated_gallery = %{
          id: Map.get(gallery, :id),
          config_target: Map.get(gallery, :config_target, "ref:gallery"),
          gallery_objects: sequence_gallery_objects(updated_objects)
        }

        Changeset.put_assoc(ref_changeset, :gallery, updated_gallery)
    end
  end

  # The object `target` names (`GalleryBlock`'s `open_image_editor`): by its id
  # when it has been saved, else by its placement. Nothing changes when it is
  # gone or holds another image by now.
  defp replace_gallery_object_image({ref_changeset, block_changeset}, old_image_id, new_image, target, current_user) do
    gallery = Changeset.get_field(ref_changeset, :gallery)
    objects = (gallery && gallery.gallery_objects) || []
    media_keys = Enum.map(objects, &gallery_object_media_key/1)

    index = target_object_index(objects, media_keys, target)

    if index && Map.get(Enum.at(objects, index), :image_id) == old_image_id do
      new_object = put_media_fields(%{creator_id: current_user.id}, :image, new_image.id, new_image)

      updated_objects =
        objects
        |> Enum.map(&preserve_gallery_object/1)
        |> List.replace_at(index, new_object)

      updated_gallery = %{
        id: Map.get(gallery, :id),
        config_target: Map.get(gallery, :config_target, "ref:gallery"),
        gallery_objects: sequence_gallery_objects(updated_objects)
      }

      {Changeset.put_assoc(ref_changeset, :gallery, updated_gallery),
       replace_gallery_object_override(block_changeset, media_keys, index, {:image, new_image.id})}
    else
      {ref_changeset, block_changeset}
    end
  end

  defp target_object_index(objects, media_keys, target) do
    object_id = target[:gallery_object_id]

    if object_id do
      Enum.find_index(objects, &(Map.get(&1, :id) == object_id))
    else
      media_keys |> GalleryObjectOverride.placements() |> Enum.find_index(&(&1 == target[:placement]))
    end
  end

  defp gallery_object_media_key(obj) do
    cond do
      Map.get(obj, :image_id) -> {:image, to_string(obj.image_id)}
      Map.get(obj, :video_id) -> {:video, to_string(obj.video_id)}
      true -> nil
    end
  end

  defp replace_gallery_object_override(block_changeset, media_keys, index, new_key) do
    current_data = Changeset.get_field(block_changeset, :data)
    {current_overrides, data_map} = extract_gallery_data(current_data)
    updated_overrides = GalleryObjectOverride.replace_media(current_overrides, media_keys, index, new_key)
    Changeset.put_change(block_changeset, :data, Map.put(data_map, :gallery_object_overrides, updated_overrides))
  end

  defp replace_gallery_object(obj, media_type, id_field, old_media_id, new_media, current_user) do
    if Map.get(obj, id_field) == old_media_id do
      %{creator_id: current_user.id}
      |> put_media_fields(media_type, new_media.id, new_media)
    else
      preserve_gallery_object(obj)
    end
  end

  defp replace_gallery_media_override(block_changeset, media_type, old_media_id, new_media_id) do
    current_data = Changeset.get_field(block_changeset, :data)
    {current_overrides, data_map} = extract_gallery_data(current_data)
    new_id_str = to_string(new_media_id)

    updated_overrides =
      Enum.map(current_overrides, fn override ->
        if GalleryObjectOverride.for_media?(override, media_type, old_media_id),
          do: retarget_gallery_override(override, media_type, new_id_str),
          else: override
      end)

    updated_data_map = Map.put(data_map, :gallery_object_overrides, updated_overrides)
    Changeset.put_change(block_changeset, :data, updated_data_map)
  end

  defp retarget_gallery_override(%Changeset{} = override, media_type, new_id_str) do
    override
    |> Changeset.put_change(:object_id, new_id_str)
    |> Changeset.put_change(:object_type, media_type)
  end

  defp retarget_gallery_override(%{} = override, media_type, new_id_str) do
    Map.merge(override, %{object_id: new_id_str, object_type: media_type})
  end

  defp sequence_gallery_objects(gallery_objects) do
    gallery_objects
    |> Enum.with_index()
    |> Enum.map(fn {obj, index} -> Map.put(obj, :sequence, index) end)
  end

  defp maybe_add_association(base_fields, :image, obj) do
    # Always re-fetch from DB to avoid stale data (e.g. unprocessed images
    # stored in changeset that have since been processed)
    case Map.get(obj, :image_id) do
      nil ->
        base_fields

      id ->
        case Brando.Images.get_image(id) do
          {:ok, image} -> Map.put(base_fields, :image, image)
          _ -> base_fields
        end
    end
  end

  defp maybe_add_association(base_fields, :video, obj) do
    case Map.get(obj, :video) do
      %Ecto.Association.NotLoaded{} ->
        # Re-fetch if we have the ID
        refetch_video_association(base_fields, Map.get(obj, :video_id))

      nil ->
        base_fields

      video ->
        Map.put(base_fields, :video, video)
    end
  end

  defp refetch_video_association(base_fields, nil), do: base_fields

  defp refetch_video_association(base_fields, id) do
    case Brando.Videos.get_video(%{matches: %{id: id}, preload: [:thumbnail]}) do
      {:ok, video} -> Map.put(base_fields, :video, video)
      _ -> base_fields
    end
  end

  defp add_gallery_media_override(block_changeset, media_id, media_type) do
    current_data = Changeset.get_field(block_changeset, :data)
    {current_overrides, data_map} = extract_gallery_data(current_data)
    object_id_str = to_string(media_id)

    override_exists =
      Enum.any?(current_overrides, &GalleryObjectOverride.for_media?(&1, media_type, media_id))

    if override_exists do
      block_changeset
    else
      new_override = %{
        uid:
          GalleryObjectOverride.unique_uid(
            %{media_id_field(media_type) => media_id},
            MapSet.new(current_overrides, &GalleryObjectOverride.uid/1)
          ),
        object_id: object_id_str,
        object_type: media_type,
        title: nil,
        credits: nil,
        alt: nil,
        use_default_title: true,
        use_default_credits: true,
        use_default_alt: true
      }

      updated_overrides = current_overrides ++ [new_override]
      updated_data_map = Map.put(data_map, :gallery_object_overrides, updated_overrides)
      Changeset.put_change(block_changeset, :data, updated_data_map)
    end
  end

  defp remove_gallery_object_override(block_changeset, media_type, media_id) do
    current_data = Changeset.get_field(block_changeset, :data)
    {current_overrides, data_map} = extract_gallery_data(current_data)

    updated_overrides =
      Enum.reject(current_overrides, &GalleryObjectOverride.for_media?(&1, media_type, media_id))

    updated_data_map = Map.put(data_map, :gallery_object_overrides, updated_overrides)
    Changeset.put_change(block_changeset, :data, updated_data_map)
  end

  # Extracts gallery overrides and a plain map from block data that may be a changeset,
  # a struct, or a plain map (from a previous put_change call).
  defp extract_gallery_data(%Ecto.Changeset{} = cs) do
    struct = Changeset.apply_changes(cs)
    {Map.get(struct, :gallery_object_overrides, []), Map.from_struct(struct)}
  end

  defp extract_gallery_data(data) when is_struct(data) do
    {Map.get(data, :gallery_object_overrides, []), Map.from_struct(data)}
  end

  defp extract_gallery_data(data) when is_map(data) do
    {Map.get(data, :gallery_object_overrides, []), data}
  end

  # Shared helpers for gallery media operations

  defp fetch_media(:image, id), do: Brando.Images.get_image(id)
  defp fetch_media(:video, id), do: Brando.Videos.get_video(%{matches: %{id: id}, preload: [:thumbnail]})

  defp media_id_field(:image), do: :image_id
  defp media_id_field(:video), do: :video_id

  defp media_assoc_field(:image), do: :image
  defp media_assoc_field(:video), do: :video

  defp put_media_fields(map, media_type, media_id, media) do
    Map.merge(map, %{
      media_id_field(media_type) => media_id,
      media_assoc_field(media_type) => media
    })
  end

  defp preserve_gallery_object(obj) do
    Map.take(obj, [:id, :image_id, :video_id, :gallery_id, :sequence, :creator_id])
    |> maybe_add_association(:image, obj)
    |> maybe_add_association(:video, obj)
  end
end

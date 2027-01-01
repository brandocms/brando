defmodule BrandoAdmin.Components.Form.Block.Events do
  use Gettext, backend: Brando.Gettext
  import Phoenix.LiveView, only: [attach_hook: 4, push_event: 3, send_update: 2]
  import Phoenix.Component
  import Brando.Utils, only: [without_null_characters: 1]
  import BrandoAdmin.Utils, only: [send_to_ref: 2]
  alias Brando.Content.Blocks
  alias Brando.Content.IdentifierMetas
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.Block.GalleryPictures
  alias BrandoAdmin.Components.Form.Block.PostedList
  alias BrandoAdmin.Components.Form.Block.TableRows
  alias BrandoAdmin.Components.Form.BlockField.ModulePicker
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Ecto.Changeset

  def attach_block_events(socket) do
    attach_hook(socket, :block_events, :handle_event, &guard_block_event/3)
  end

  # A tab that does not edit (`BrandoAdmin.LiveView.Form.Tabs`) changes no
  # block: its blocks are inert, and an event that comes anyway is dropped.
  defp guard_block_event(event, params, socket) do
    cond do
      BrandoAdmin.Authorization.Events.component_refused?(__MODULE__, event) ->
        {:halt, BrandoAdmin.Authorization.Events.refuse(socket)}

      Tabs.editing?() ->
        params = without_null_characters(params)
        event |> handle_block_event(params, socket) |> tap(fn _ -> tell_received(params, socket) end)

      true ->
        {:halt, socket}
    end
  end

  # After the op the event gave, which goes to the block field the same way
  defp tell_received(params, %{assigns: %{form_id: form, block_field: field}}) do
    if number = SharedText.push_number(params),
      do: send_update(BrandoAdmin.Components.Form, id: form, event: "push_received", number: number, field: field)
  end

  ##
  ## Block events

  def handle_block_event("shared_text", params, socket),
    do: {:halt, SharedText.event(socket, params), socket}

  def handle_block_event("commit_tiptap", %{"form" => form, "target" => target}, socket)
      when is_binary(form) and is_list(target) do
    params = form |> Plug.Conn.Query.decode() |> without_null_characters() |> Map.put("_target", target)
    "validate_block" |> handle_block_event(params, socket) |> tap(fn _ -> tell_received(params, socket) end)
  end

  # LiveView gives a block's form back to nobody after a reconnect: the block
  # field has the blocks from its session. An old page (`Form.OldPages`) sends each
  # as this event, which the form keeps (`Form.OldPages`). TODO: remove in 0.56
  def handle_block_event("ignore", params, socket) do
    message = [id: socket.assigns.form_id, event: "old_page_block", uid: socket.assigns.uid, params: params]
    send_update(BrandoAdmin.Components.Form, message)
    {:halt, socket}
  end

  def handle_block_event("open_block_slot", %{"ref_name" => name}, socket),
    do: {:halt, Block.open_named_slot(socket, name)}

  def handle_block_event(event, params, socket)
      when event in [
             "open_unused_collection",
             "delete_unused_collection",
             "restore_note_reference",
             "choose_region_remap",
             "remap_region"
           ],
      do: {:halt, Block.unused_collection_action(socket, event, params)}

  def handle_block_event("cancel_region_remap", _, socket),
    do: {:halt, assign(socket, remap_slot_uid: nil, remap_error: nil)}

  def handle_block_event("create_footnote", params, socket),
    do: {:halt, Block.create_footnote(socket, params)}

  def handle_block_event("open_footnote", params, socket),
    do: {:halt, Block.open_footnote(socket, params)}

  # Preview cancels an in-flight open on the owner itself. Forwarding
  # through the slot's send_update could close a later selection.
  def handle_block_event("close_block_slot", %{"slot_uid" => uid}, socket) when is_binary(uid) do
    %{open_slot_uid: open, pending_slot_uid: pending} = socket.assigns
    {:halt, assign(socket, open_slot_uid: if(open != uid, do: open), pending_slot_uid: if(pending != uid, do: pending))}
  end

  def handle_block_event("close_block_slot", _, socket) do
    send_to_ref(socket.assigns.parent_ref, %{event: "close_slot"})
    {:halt, socket}
  end

  def handle_block_event("insert_slot_block", _, socket) do
    send_update(ModulePicker,
      id: socket.assigns.module_picker_id,
      event: :show_module_picker,
      filter: %{parent_id: nil, namespace: socket.assigns.slot_module_set},
      module_set: socket.assigns.slot_module_set,
      collection: true,
      type: :module,
      sequence: :end,
      parent_uid: socket.assigns.uid
    )

    {:halt, socket}
  end

  # The block field does these by uid, from its store: with what the blocks in
  # this one hold, which need not be mounted.
  def handle_block_event(event, _, socket)
      when event in ["copy_block", "duplicate_block", "paste_block", "paste_child_block", "delete_block"],
      do: {:halt, Block.send_action(socket, %{event: event, uid: socket.assigns.uid})}

  def handle_block_event("show_vars_instructions", _, socket) do
    message =
      gettext("""
      <p>
        This block has variables, which can influence settings like size and colors,
        and allow you to add images, files, and text. Adjusting these variables
        lets you customize and manipulate the block's rendering.
      </p>
      """)

    alert_params = %{
      title: gettext("Block variables"),
      html: message,
      type: "info"
    }

    socket
    |> push_event("b:alert", alert_params)
    |> then(&{:halt, &1})
  end

  def handle_block_event("show_table_instructions", _, socket) do
    message =
      gettext("""
      <p>
        This block allows you to input tabular data following a table row template.
        The data entered here will be uniformly structured and used by the block's
        template when rendering content.
      </p>
      """)

    alert_params = %{
      title: gettext("Tabular data"),
      html: message,
      type: "info"
    }

    socket
    |> push_event("b:alert", alert_params)
    |> then(&{:halt, &1})
  end

  ## Identifier events
  def handle_block_event("assign_available_identifiers", _, socket) do
    {:halt, Block.assign_available_identifiers(socket)}
  end

  # The browser says whether the click picks the entry or takes it out. Where
  # another editor has done the same since, it changes nothing.
  def handle_block_event("select_identifier", %{"id" => id, "pick" => pick?}, socket) do
    if pick? == picked?(socket, id),
      do: {:halt, socket},
      else: handle_block_event("select_identifier", %{"id" => id}, socket)
  end

  def handle_block_event("select_identifier", %{"id" => identifier_id_param}, socket) do
    identifier_id =
      if is_binary(identifier_id_param),
        do: String.to_integer(identifier_id_param),
        else: identifier_id_param

    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    uid = socket.assigns.uid

    block_changeset = Block.get_block_changeset(changeset, belongs_to)
    block_identifiers = Changeset.get_assoc(block_changeset, :block_identifiers)

    # A single datasource uses the same association and toggle behavior as a
    # selection, but choosing another entry replaces the current choice.
    block_identifiers =
      if socket.assigns[:module_datasource_type] == :single,
        do: Enum.filter(block_identifiers, &(Changeset.get_field(&1, :identifier_id) == identifier_id)),
        else: block_identifiers

    # Get original identifiers stored at mount time (not from changeset which gets mutated)
    original_identifiers = socket.assigns.original_block_identifiers

    # check if the identifier is already assigned and if it is, remove it
    # also filter out any :replace actions
    # https://elixirforum.com/t/ecto-put-change-not-working-on-nested-changeset-when-updating/32681/2
    updated_block_identifiers =
      block_identifiers
      |> Enum.find(&(Changeset.get_field(&1, :identifier_id) == identifier_id))
      |> case do
        # One that was taken out since it was saved goes last too, and is the saved row
        %{action: action} when action != :replace ->
          Block.remove_identifier(block_identifiers, identifier_id)

        _ ->
          block_identifiers
          |> Block.remove_identifier(identifier_id)
          |> Block.insert_identifier(identifier_id, original_identifiers)
      end
      |> Enum.filter(fn
        %Ecto.Changeset{action: :replace} -> false
        _ -> true
      end)

    updated_block_changeset =
      block_changeset
      |> Changeset.put_assoc(:block_identifiers, updated_block_identifiers)
      |> put_picked_metas(block_changeset, socket)

    updated_changeset =
      Block.update_block_changeset(
        changeset,
        updated_block_changeset,
        belongs_to
      )

    new_form =
      if belongs_to == :root do
        to_form(updated_changeset,
          as: "entry_block",
          id: "entry_block_form-#{uid}"
        )
      else
        to_form(updated_changeset,
          as: "child_block",
          id: "child_block_form-#{uid}"
        )
      end

    socket
    |> Block.assign_block_form(new_form)
    |> Block.render_module()
    |> Block.maybe_update_live_preview_block()
    |> then(&{:halt, &1})
  end

  ## Block events

  # Config chrome is not in the DOM until it is asked for, so opening is a
  # server round trip rather than a pure-client `show_modal/1`.
  # `Content.modal show={true}` makes it visible on arrival — no follow-up JS.
  def handle_block_event("open_block_config", %{"uid" => uid}, socket) do
    {:halt, Block.set_config_open(socket, uid)}
  end

  def handle_block_event("close_block_config", _, socket) do
    {:halt, Block.set_config_open(socket, nil)}
  end

  def handle_block_event("fetch_missing_refs", _, socket) do
    refs = config_rows(socket, :refs)
    missing = missing_defaults(module_defaults(socket).refs, refs, :name)
    put_config_rows(socket, :refs, refs ++ prepare_refs(missing))
  end

  def handle_block_event("reset_ref", %{"id" => name}, socket) do
    defaults = Enum.filter(module_defaults(socket).refs, &(&1.name == name))
    refs = config_rows(socket, :refs)
    put_config_rows(socket, :refs, reset_matching(refs, :name, name, prepare_refs(defaults)))
  end

  def handle_block_event("reset_refs", _, socket) do
    put_config_rows(socket, :refs, prepare_refs(module_defaults(socket).refs))
  end

  def handle_block_event("fetch_missing_vars", _, socket) do
    vars = config_rows(socket, :vars)
    missing = missing_defaults(module_defaults(socket).vars, vars, :key)
    put_config_rows(socket, :vars, vars ++ prepare_vars(missing))
  end

  def handle_block_event("reset_vars", _, socket) do
    put_config_rows(socket, :vars, prepare_vars(module_defaults(socket).vars))
  end

  def handle_block_event("reset_var", %{"id" => key}, socket) do
    defaults = Enum.filter(module_defaults(socket).vars, &(&1.key == key))
    vars = config_rows(socket, :vars)
    put_config_rows(socket, :vars, reset_matching(vars, :key, key, prepare_vars(defaults)))
  end

  def handle_block_event("delete_var", %{"id" => key}, socket) do
    vars = socket |> config_rows(:vars) |> Enum.reject(&(Changeset.get_field(&1, :key) == key))
    put_config_rows(socket, :vars, vars)
  end

  def handle_block_event("insert_block", value, socket) do
    # message block picker —— special case for empty container.
    block_picker_id = "block-field-#{socket.assigns.block_field}-module-picker"
    module_set = socket.assigns.module_set
    {parent_uid, sequence} = insert_place(socket, value["container"])

    send_update(ModulePicker,
      id: block_picker_id,
      event: :show_module_picker,
      filter: %{parent_id: nil, namespace: module_set},
      module_set: module_set,
      collection: socket.assigns.belongs_to == :slot || socket.assigns.type == :slot,
      type: :module,
      sequence: sequence,
      parent_uid: parent_uid
    )

    {:halt, socket}
  end

  def handle_block_event("insert_block_entry", value, socket) do
    block_picker_id = "block-field-#{socket.assigns.block_field}-module-picker"
    {parent_uid, sequence} = insert_place(socket, value["multi"])

    module_id =
      if socket.assigns.parent_module_id do
        socket.assigns.parent_module_id
      else
        socket.assigns.module_id
      end

    module_origin =
      if socket.assigns.parent_module_id do
        Map.get(socket.assigns, :parent_module_origin, :local) || :local
      else
        Map.get(socket.assigns, :module_origin, :local) || :local
      end

    send_update(ModulePicker,
      id: block_picker_id,
      event: :show_module_picker,
      filter: %{parent_id: module_id, parent_origin: module_origin, namespace: "all"},
      module_set: "all",
      type: :module_entry,
      sequence: sequence,
      parent_uid: parent_uid
    )

    {:halt, socket}
  end

  # Dropped into another multi block of this module (the drag group,
  # `Block.multi_children_group/2`). The block field moves it: it holds the
  # store, which takes the move before either parent shows it.
  def handle_block_event(
        "reposition",
        %{"uid" => uid, "new" => at, "to" => %{"parentUid" => parent_uid}},
        %{assigns: %{uid: own_uid}} = socket
      )
      when parent_uid != own_uid do
    message = %{event: "move_child", uid: uid, parent_uid: parent_uid, at: at, from_uid: own_uid}
    {:halt, Block.send_to_block_field(socket, message)}
  end

  # In a synchronized translation the children follow the source. Their
  # order is left as it is, and the block field is sent that unchanged
  # order, which it refuses with the notice that says why, so neither this
  # editor nor the others ever see a move that did not happen.
  def handle_block_event("reposition", _params, %{assigns: %{source_locked: true}} = socket) do
    {:halt, Block.emit_block_op(socket, {:reorder_children, socket.assigns.uid, socket.assigns.block_list})}
  end

  # reposition a main block
  def handle_block_event(
        "reposition",
        %{"id" => _id, "new" => new_idx, "old" => old_idx, "parent_uid" => _parent_uid},
        socket
      )
      when new_idx == old_idx do
    {:halt, socket}
  end

  # The page can have other children than this block by now, so where it had
  # the child (`old`) says nothing here.
  def handle_block_event("reposition", %{"uid" => uid, "new" => new_idx, "parent_uid" => _parent_uid}, socket) do
    block_list = socket.assigns.block_list

    if uid in block_list do
      new_block_list = block_list |> List.delete(uid) |> List.insert_at(new_idx, uid)

      socket
      |> assign(:block_list, new_block_list)
      |> Block.emit_block_op({:reorder_children, socket.assigns.uid, new_block_list})
      |> Block.refresh_live_preview()
      |> then(&{:halt, &1})
    else
      {:halt, socket}
    end
  end

  # "Move up" / "Move down" in the block's menu. The block does not hold its
  # siblings' order, so the parent that does (`BlockField` for a root block,
  # the container or multi module's `Block` for a child) moves it, through
  # the same `reposition` a drag sends.
  def handle_block_event("move_block", %{"by" => by}, socket) when by in ["-1", "1"] do
    {parent, parent_id} = socket.assigns.parent_ref
    send_update(parent, id: parent_id, event: "move_block", uid: socket.assigns.uid, by: String.to_integer(by))
    {:halt, socket}
  end

  def handle_block_event("show_dirty", _params, socket) do
    require Logger

    Logger.debug("""

    changeset.changes
    #{inspect(socket.assigns.form.source.changes)}

    """)

    {:halt, socket}
  end

  # Files dropped on a multi block whose module takes them (`media_drop`),
  # each already checked in the browser against what its ref takes: one
  # child per file, in order, up to the upload manager's batch. The reply
  # names each child's ref field, which the browser hands the file to, and
  # the token its upload reports back to the block field with
  # (`BlockField`, "media_drop_settled"). Files that make no child are
  # said, as the browser says the ones it refuses.
  def handle_block_event("media_drop", %{"files" => [_ | _] = files}, socket) do
    case Block.media_drop_open(socket.assigns) do
      %{kinds: kinds} ->
        {taken, over} = Enum.split(files, BrandoAdmin.UploadManager.max_entries())
        kinds_dropped = Enum.map(taken, &media_drop_kind(&1, kinds))

        if Enum.member?(kinds_dropped, nil) do
          {:halt, %{children: []},
           alert_media_drop_refused(socket, files, gettext("not an image or video this block takes"))}
        else
          {socket, children} = Block.insert_media_drop_children(socket, kinds_dropped)
          too_many = gettext("more than %{count} files in one drop", count: length(taken))
          {:halt, %{children: children}, alert_media_drop_refused(socket, over, too_many)}
        end

      nil ->
        {:halt, %{children: []},
         alert_media_drop_refused(socket, files, gettext("this block no longer takes dropped files"))}
    end
  end

  # Files the browser found the ref does not take, which made no child
  def handle_block_event("media_drop_rejected", %{"files" => [_ | _] = files}, socket) do
    {:halt, alert_media_drop_files(socket, Enum.map(files, &{&1["filename"], media_drop_rejection(&1)}))}
  end

  def handle_block_event("focus", %{"field" => field_name}, socket) do
    current_user_id = socket.assigns.current_user_id
    entry = socket.assigns.entry

    if Brando.Authorization.Boundary.may_update?(%{id: current_user_id}, entry),
      do: BrandoAdmin.Presence.broadcast_active_field(entry.__struct__, entry.id, field_name, current_user_id)

    {:halt, socket}
  end

  def handle_block_event("validate_block", %{"_target" => _target, "child_block" => params} = event, socket) do
    {params, params_target} = params |> SharedText.overlay_block(socket) |> settle_posted(event, socket)
    form = socket.assigns.form
    changeset = form.source
    uid = socket.assigns.uid
    current_user_id = socket.assigns.current_user_id
    entry = socket.assigns.entry
    has_vars? = socket.assigns.has_vars?
    has_table_rows? = socket.assigns.has_table_rows?

    # Use apply_changes to get struct with our in-memory modifications (like image_id updates)
    # instead of changeset.data which reverts to original database values
    applied_block = Changeset.apply_changes(changeset)

    # Keep the persisted table_rows, a removed one included - cast_assoc needs them to match against
    # params. Unsaved rows (nil IDs) come from the params: here they would give duplicate primary key warnings
    # For block_identifiers, use the ORIGINAL data from socket assigns so cast_assoc can match records
    # Clear vars/refs only for new blocks
    # See: https://github.com/elixir-ecto/ecto/issues/3514
    original_block_identifiers = socket.assigns[:original_block_identifiers] || []

    block_for_changeset =
      if(changeset.valid?, do: applied_block, else: without_refused(changeset))
      |> Map.put(:table_rows, TableRows.saved(changeset.data))
      |> Map.put(:block_identifiers, original_block_identifiers)
      |> then(fn block ->
        if is_nil(block.id) do
          Map.merge(block, %{vars: [], refs: []})
        else
          block
        end
      end)

    params = restore_media(params, applied_block, socket, media_target(%{event | "_target" => params_target}))

    updated_changeset =
      block_for_changeset
      |> Brando.Content.Block.block_changeset(params, current_user_id)
      |> Map.put(:action, :validate)

    whole? = Block.should_force_live_preview_update?(changeset, updated_changeset, socket.assigns.belongs_to)
    render_html? = Block.render_live_preview_block?(socket) and not whole?

    updated_changeset =
      Block.render_and_update_block_changeset(updated_changeset, entry, has_vars?, has_table_rows?, render_html?)

    updated_form =
      to_form(updated_changeset,
        as: "child_block",
        id: "child_block_form-#{uid}"
      )

    socket
    |> Block.assign_block_form(updated_form, target: edited(event, params_target), stamp: SharedText.identity(event))
    |> assign(:form_has_changes, updated_form.source.changes !== %{})
    |> Block.maybe_update_liquex_block_var(params_target, params)
    |> Block.maybe_update_live_preview_block(whole?)
    |> then(&{:halt, &1})
  end

  def handle_block_event("validate_block", %{"_target" => _target, "entry_block" => params} = event, socket) do
    {params, params_target} = params |> SharedText.overlay_block(socket) |> settle_posted(event, socket)
    form = socket.assigns.form
    changeset = form.source
    uid = socket.assigns.uid
    block_module = socket.assigns.block_module
    current_user_id = socket.assigns.current_user_id
    entry = socket.assigns.entry
    has_vars? = socket.assigns.has_vars?
    has_children? = socket.assigns.has_children?
    has_table_rows? = socket.assigns.has_table_rows?

    # Use changeset.data (original DB values) as the base for the new changeset.
    # The in-memory block supplies the NotLoaded fallback and the media ids
    # that the browser doesn't have yet (see restore_media/4).
    original_data = changeset.data
    applied_block = Changeset.apply_changes(changeset)

    # For block_identifiers, use the ORIGINAL data from socket assigns so cast_assoc can match records
    # See: https://github.com/elixir-ecto/ecto/issues/3514
    original_block_identifiers = socket.assigns[:original_block_identifiers] || []

    block_for_changeset =
      if Map.has_key?(original_data, :block) do
        # Entry block wrapper with nested block. The base is the DB state;
        # programmatic changes are restored via params, not merged in here.
        inner_block = original_data.block

        # Handle NotLoaded - if block is not loaded, use applied_block
        inner_block =
          if is_struct(inner_block, Ecto.Association.NotLoaded) do
            applied_block.block
          else
            inner_block
          end

        # Filter to only persisted rows (with IDs) to avoid duplicate PK warnings
        persisted_rows = Enum.filter(inner_block.table_rows || [], & &1.id)

        inner_block =
          inner_block
          |> Map.put(:table_rows, persisted_rows)
          |> Map.put(:block_identifiers, original_block_identifiers)

        inner_block =
          if is_nil(inner_block.id) do
            Map.merge(inner_block, %{vars: [], refs: []})
          else
            inner_block
          end

        put_in(original_data.block, inner_block)
      else
        # Direct block (child_block)
        persisted_rows = Enum.filter(original_data.table_rows || [], & &1.id)

        block =
          original_data
          |> Map.put(:table_rows, persisted_rows)
          |> Map.put(:block_identifiers, original_block_identifiers)

        if is_nil(block.id) do
          Map.merge(block, %{vars: [], refs: []})
        else
          block
        end
      end

    params = restore_media(params, applied_block, socket, media_target(%{event | "_target" => params_target}))

    updated_changeset =
      block_for_changeset
      |> block_module.changeset(params, current_user_id)
      |> Map.put(:action, :validate)

    # Reactivated owners have no child DOM left for an incremental render to preserve.
    whole? = Block.should_force_live_preview_update?(changeset, updated_changeset, :root)
    render_html? = Block.render_live_preview_block?(socket) and not whole?

    updated_changeset =
      updated_changeset
      |> Block.render_and_update_entry_block_changeset(entry, has_vars?, has_table_rows?, render_html?)
      |> Block.maybe_put_empty_children(has_children?)

    updated_form =
      to_form(updated_changeset,
        as: "entry_block",
        id: "entry_block_form-#{uid}"
      )

    socket
    |> Block.assign_block_form(updated_form, target: edited(event, params_target), stamp: SharedText.identity(event))
    |> assign(:form_has_changes, updated_form.source.changes !== %{})
    |> Block.maybe_update_liquex_block_var(params_target, params)
    |> Block.maybe_update_container(params_target)
    |> Block.maybe_update_fragment(params_target)
    |> Block.maybe_update_live_preview_block(whole?)
    |> then(&{:halt, &1})
  end

  ## Table row events
  def handle_block_event("add_table_row", params, socket) do
    uid = socket.assigns.uid
    belongs_to = socket.assigns.belongs_to
    table_template = socket.assigns.table_template

    # Create vars from template
    vars =
      table_template.vars
      |> Blocks.remove_pk_from_vars()
      # Ensure they are cleanly initialized for a new row
      |> Enum.map(fn var ->
        var
        |> var_struct_to_map()
        |> Map.put(:sequence, var.sequence)
      end)

    changeset = socket.assigns.form.source

    block_changeset =
      if belongs_to == :root do
        Ecto.Changeset.get_assoc(changeset, :block)
      else
        changeset
      end

    current_rows = TableRows.entries(block_changeset)

    # Calculate next sequence
    max_sequence =
      current_rows
      |> Enum.map(fn cs -> Ecto.Changeset.get_field(cs, :sequence) || 0 end)
      |> Enum.max(fn -> -1 end)

    # Its sync uid names the row from now on, before and after the first save
    # and in every editor's form (`TableRows`)
    new_row_struct = %Brando.Content.TableRow{
      sync_uid: Brando.Utils.generate_uid(),
      sequence: max_sequence + 1,
      # Do not initialize with maps here, let put_assoc handle it
      vars: []
    }

    new_row_changeset =
      new_row_struct
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_assoc(:vars, vars)
      |> Map.put(:action, :insert)

    # Insert sends the index of the row it sits above; Add row has none and
    # appends. `sequence` follows the rows' order when the block is cast.
    table_rows =
      case Integer.parse(to_string(params["index"])) do
        {index, ""} -> List.insert_at(current_rows, index, new_row_changeset)
        _ -> current_rows ++ [new_row_changeset]
      end

    updated_block_changeset = Ecto.Changeset.put_assoc(block_changeset, :table_rows, table_rows)

    updated_form =
      if belongs_to == :root do
        updated_changeset = Ecto.Changeset.put_assoc(changeset, :block, updated_block_changeset)

        to_form(
          updated_changeset,
          as: "entry_block",
          id: "entry_block_form-#{uid}"
        )
      else
        to_form(
          updated_block_changeset,
          as: "child_block",
          id: "child_block_form-#{uid}"
        )
      end

    socket
    |> Block.assign_block_form(updated_form)
    |> assign(:has_table_rows?, true)
    |> then(&{:halt, &1})
  end

  def handle_block_event("tiptap_link_dialog", params, socket) do
    content_language = Brando.Gettext |> Gettext.get_locale()

    TipTapLinkDialog.open(params, content_language)

    {:halt, socket}
  end

  def handle_block_event("tiptap_link_result", params, socket) do
    TipTapLinkDialog.receive_result(params)
    {:halt, socket}
  end

  def handle_block_event("tiptap_ai_generate", params, socket),
    do: {:halt, Block.generate_rich_text(socket, params)}

  def handle_block_event("tiptap_ai_cancel", params, socket),
    do: {:halt, BrandoAdmin.Components.Form.RichTextAI.cancel(socket, params)}

  # Fallback for any unhandled events
  def handle_block_event(event, params, socket) do
    require Logger
    Logger.warning("Unhandled block event: #{inspect(event)} params=#{inspect(params)}")
    {:cont, socket}
  end

  # Where the picker puts a block: after the blocks in this one, or above it.
  # The block field finds the place once a module is picked.
  defp insert_place(%{assigns: assigns}, into?) do
    if into?,
      do: {assigns.uid, :end},
      else: {assigns.parent_uid, {:above, assigns.uid}}
  end

  ## Block config

  defp module_defaults(%{assigns: assigns}) do
    Block.get_module(assigns.module_id, Map.get(assigns, :module_origin, :local))
  end

  defp config_rows(%{assigns: assigns}, field) do
    assigns.form.source
    |> Block.get_block_changeset(assigns.belongs_to)
    |> get_assoc_list(field)
    |> Enum.reject(&(&1.action == :replace))
  end

  defp put_config_rows(%{assigns: assigns} = socket, field, rows) do
    source = assigns.form.source
    block = Block.get_block_changeset(source, assigns.belongs_to)
    updated = Block.update_block_changeset(source, Changeset.put_assoc(block, field, rows), assigns.belongs_to)

    # Recovery keys the form by the socket uid. A root's entry_block has no uid of its own.
    form = Block.build_form_from_changeset(updated, assigns.uid, assigns.belongs_to)
    {:halt, Block.assign_block_form(socket, form)}
  end

  # Subtract one occurrence per current row. If a name is still missing,
  # fetch every default with that name in module order.
  defp missing_defaults(defaults, rows, field) do
    missing = Enum.map(defaults, &Map.fetch!(&1, field)) -- Enum.map(rows, &Changeset.get_field(&1, field))
    Enum.filter(defaults, &(Map.fetch!(&1, field) in missing))
  end

  defp reset_matching(rows, field, value, defaults) do
    replacement = List.first(defaults)

    Enum.map(rows, fn row ->
      if Changeset.get_field(row, field) == value, do: replacement, else: row
    end)
  end

  # A block owns its refs. The module's own rows would be saved with the uids
  # they have in the module, which are taken.
  defp prepare_refs(refs), do: refs |> Blocks.new_module_refs() |> Enum.map(&Changeset.change/1)

  defp prepare_vars(vars) do
    vars |> Blocks.remove_pk_from_vars() |> Enum.map(&var_struct_to_map/1)
  end

  # The associations are derived from the schema rather than listed by hand.
  # The hand-written list predated `Var`'s `:video` and `:gallery` relations and
  # was never extended, so both leaked through as `%Ecto.Association.NotLoaded{}`
  # — and `put_assoc(:vars, [map])` calls `__changeset__/0` on whatever a
  # relation key holds, raising `UndefinedFunctionError` and taking the editor
  # LiveView down with every unsaved change in it. Reachable from the "reset
  # var" and "reset vars" buttons (`block/render.ex`) on any module with vars.
  #
  # `:options` is an *embed*, not an association, and is a real var value — it
  # is deliberately kept.
  @var_owner_fks [
    :module_id,
    :block_id,
    :table_template_id,
    :table_row_id,
    :page_id,
    :global_set_id,
    :menu_item_id
  ]

  defp var_struct_to_map(%Brando.Content.Var{} = var) do
    drop =
      [:__meta__, :id, :inserted_at, :updated_at] ++
        @var_owner_fks ++ Brando.Content.Var.__schema__(:associations)

    var
    |> Map.from_struct()
    |> Map.drop(drop)
  end

  defp var_struct_to_map(var) when is_map(var), do: var

  # The block with its changes, apart from what is refused: in the params that is a change
  # again, and is checked again.
  defp without_refused(changeset), do: changeset |> drop_refused() |> Changeset.apply_changes()

  defp drop_refused(%Changeset{changes: changes, errors: errors} = changeset) do
    kept = changes |> Map.drop(Keyword.keys(errors)) |> Map.new(fn {field, value} -> {field, drop_refused(value)} end)
    %{changeset | changes: kept}
  end

  defp drop_refused(list) when is_list(list), do: Enum.map(list, &drop_refused/1)
  defp drop_refused(value), do: value

  # What a page tells of by itself when a colleague's change reaches one of its hidden
  # inputs (`Brando.PublishInput`) is nobody's edit: such an event names no input. A page
  # that is older than this word says "true" of that and of a choice.
  defp edited(%{"_publish_input" => "nobody"}, _target), do: []
  defp edited(_event, target), do: target

  # PublishInput echoes a server change that may have been superseded by
  # another pick or removal. Only a direct edit can override that choice.
  defp media_target(%{"_publish_input" => _whose}), do: nil
  defp media_target(%{"_target" => ["entry_block", "block" | path]}), do: path
  defp media_target(%{"_target" => ["child_block" | path]}), do: path
  defp media_target(_event), do: nil

  # Root params nest the block one level down. Children are block-shaped already.
  defp restore_media(%{"block" => nested} = params, %{block: inner}, socket, target) when is_map(nested) do
    Map.put(params, "block", restore_media(nested, inner, socket, target))
  end

  defp restore_media(params, applied, socket, target) do
    params
    |> restore_programmatic_ref_media(applied)
    |> restore_unposted_refs(applied)
    |> restore_var_media(applied, socket.assigns[:owned_var_media], target)
    |> restore_row_media(socket, target)
  end

  # The params of an event, and the input it names, with the rows the form has
  defp settle_posted(params, event, socket) do
    {settled, target} = settle_rows(params, about(event["_target"], params), socket)
    if "removed" in List.wrap(target), do: keep_typed(params["block"] || params, event, socket)
    {settled, target}
  end

  # A page of an older version, and a list that has no input for its order, tell of a drag by
  # the first input of the form, which nobody types in
  defp about(["entry_block", "sequence"] = first, %{"block" => %{} = params}),
    do: if(order = PostedList.dragged(params), do: ["entry_block", "block" | order], else: first)

  defp about(["child_block", "uid"] = first, params),
    do: if(order = PostedList.dragged(params), do: ["child_block" | order], else: first)

  defp about(target, _params), do: target

  # What is typed in a row, for a picture or for a picked entry that somebody has taken out
  # has no place. It is its author's to have back.
  defp keep_typed(params, event, socket) do
    with [_ | _] = target <- media_target(event) do
      typed = {typed_address(params, target, block_changeset(socket)), get_in(params, target)}
      Block.send_to_block_field(socket, %{event: "typed_in_gone_row", uid: socket.assigns.uid, typed: [typed]})
    end
  end

  defp typed_address(params, ["refs", key | in_ref], block) do
    {ref, _index} = form_ref(block, {key, params["refs"][key]})
    [{"refs", {"uid", ref.uid}} | PostedList.address(params["refs"][key], in_ref, %{})]
  end

  defp typed_address(_params, ["identifier_metas" | _] = target, _block), do: target
  defp typed_address(params, target, block), do: PostedList.address(params, target, Ops.block_params(block.data))

  # Root params nest the block one level down, as in `restore_media/4`.
  defp settle_rows(%{"block" => nested} = params, target, socket) when is_map(nested) do
    {nested, target} = settle_rows(nested, target, socket)
    {Map.put(params, "block", nested), target}
  end

  defp settle_rows(params, target, socket) do
    block = block_changeset(socket)
    {params, target} = params |> keep_unseen(socket) |> settle_selection(target, block)
    {params, target} = settle_galleries(params, target, block)
    TableRows.settle(params, target, block)
  end

  defp settle_galleries(%{"refs" => %{} = posted} = params, target, block) do
    for {key, %{"gallery" => _} = ref_params} <- posted,
        {ref, _index} <- [form_ref(block, {key, ref_params})],
        reduce: {params, target} do
      {params, target} ->
        {above, in_ref} =
          case Enum.split_while(List.wrap(target), &(&1 != "refs")) do
            {above, ["refs", ^key | in_ref]} -> {above ++ ["refs", key], in_ref}
            _ -> {target, nil}
          end

        {ref_params, in_ref} = GalleryPictures.settle(ref_params, in_ref, ref)
        {put_in(params, ["refs", key], ref_params), if(in_ref, do: above ++ in_ref, else: above)}
    end
  end

  defp settle_galleries(params, target, _block), do: {params, target}

  # The ref in the form that the page has posted
  defp form_ref(block, posted) do
    refs = block |> Changeset.apply_changes() |> Map.get(:refs) |> loaded() |> Enum.with_index()
    Enum.find(refs, fn {ref, index} -> posted_ref?(posted, ref, index) end)
  end

  # The entries of a selection, as a table's rows (`TableRows.settle/3`)
  defp settle_selection(%{"drop_block_identifier_ids" => _drop} = params, target, block) do
    there = selected(block)
    now = Enum.map(there, &elem(&1, 0))
    shown = for {index, row} <- PostedList.rows(params, "block_identifiers"), do: {index, "#{row["identifier_id"]}"}
    order = PostedList.order(shown, {params, "sort_block_identifier_ids", "drop_block_identifier_ids"}, target, now)
    there = Map.new(there)
    rows = for {name, index} <- Enum.with_index(order), into: %{}, do: {"#{index}", there[name]}
    shown = Enum.map(shown, &elem(&1, 1))
    entry = meta_entry(target)
    gone? = entry != nil and shown -- now != [] and not IdentifierMetas.picked?(entry, Map.values(there))
    params = if shown == now, do: params, else: keep_metas(params, {entry, gone?}, block)
    params = Map.replace_lazy(params, "identifier_metas", &follow_picks(&1, now, order))
    params = Map.drop(params, ~w(drop_block_identifier_ids sort_block_identifier_ids))
    {Map.put(params, "block_identifiers", rows), if(gone?, do: ["identifier_metas", "removed"], else: target)}
  end

  defp settle_selection(params, target, _block), do: {params, target}

  # An entry's metas go with it, and one that is picked starts without any
  defp follow_picks(metas, was, now) do
    metas = metas |> Kernel.||(%{}) |> Map.drop(IdentifierMetas.keys(was -- now))
    for entry <- IdentifierMetas.keys(now -- was), into: metas, do: {entry, %{}}
  end

  # The entry whose meta the event names
  defp meta_entry(target), do: target |> List.wrap() |> Enum.drop_while(&(&1 != "identifier_metas")) |> Enum.at(1)

  # Each entry has its metas posted with it. Those of one the page hasn't seen stay, and
  # none come back for one that is gone, or are set there.
  defp keep_metas(params, {entry, gone?}, block) do
    metas = Changeset.get_field(block, :identifier_metas) || %{}
    taken = if gone?, do: Map.keys(metas) -- [entry], else: [entry | Map.keys(metas)]
    Map.update(params, "identifier_metas", metas, &Map.merge(metas, Map.take(&1, taken)))
  end

  # A variable that was added after the browser drew the form isn't in what it
  # posts. No input of the form takes one out, so it stays, as a ref does
  # (`restore_unposted_refs/2`). A saved one is posted by its id alone, and one
  # that isn't by its key. The form can have either, whichever the browser has.
  # Two of a block's can have one key.
  defp keep_unseen(%{"vars" => %{} = posted} = params, %{assigns: assigns}) do
    changeset = Block.get_block_changeset(assigns.form.source, assigns.belongs_to)
    vars = changeset |> Changeset.apply_changes() |> Map.get(:vars) |> loaded()

    ids = for {_index, %{"id" => id}} <- posted, id != "", do: id
    renamed = ids -- Enum.map(vars, &to_string(&1.id))
    named = for {_index, %{} = var} <- posted, do: var["key"]
    keys = named ++ for var <- loaded(changeset.data.vars), to_string(var.id) in renamed, do: var.key

    added =
      for {var, index} <- Enum.with_index(vars, map_size(posted)),
          to_string(var.id) not in ids and var.key not in keys,
          into: %{},
          do: {"unseen-#{index}", Ops.row_params(var)}

    reset = reset_vars(changeset)
    posted = Map.new(posted, fn {index, var} -> {index, tell_reset(var, reset)} end)
    %{params | "vars" => Map.merge(posted, added)}
  end

  defp keep_unseen(params, _socket), do: params

  # A saved variable has another type, or other options, in the form once it is reset. The
  # form is made from what is stored each time, so it is told again.
  defp reset_vars(changeset) do
    for %{data: %{id: id}, changes: changes} when id != nil <- Changeset.get_change(changeset, :vars, []),
        is_map_key(changes, :type) or is_map_key(changes, :options),
        do: to_string(id)
  end

  defp tell_reset(%{} = var, reset), do: Map.put(var, "reset", var["id"] in reset)
  defp tell_reset(var, _reset), do: var

  defp loaded(rows), do: if(is_list(rows), do: rows, else: [])

  defp current_rows(socket), do: socket |> block_changeset() |> TableRows.entries()
  defp block_changeset(%{assigns: assigns}), do: Block.get_block_changeset(assigns.form.source, assigns.belongs_to)

  # A row's position can change during a reorder; its key does not.
  defp restore_row_media(%{"table_rows" => rows} = params, %{assigns: %{owned_row_media: owned}} = socket, target)
       when is_map(rows) do
    entries = current_rows(socket)
    current = entries |> TableRows.keys() |> Enum.zip(entries) |> Map.new()

    restored =
      Map.new(rows, fn {index, row} ->
        key = TableRows.posted_key(row, entries)

        if owned[key] && current[key] do
          applied = Changeset.apply_changes(current[key])
          {index, restore_var_media(row, applied, owned[key], row_target(target, index))}
        else
          {index, row}
        end
      end)

    Map.put(params, "table_rows", restored)
  end

  defp restore_row_media(params, _socket, _target), do: params

  defp row_target(["table_rows", index | path], index), do: path
  defp row_target(_target, _index), do: nil

  # A sibling can post the hidden id from before a pick, upload or removal.
  # Use this block's current form for those ids, including a cleared one.
  # The variable's own input can still explicitly change it.
  defp restore_var_media(%{"vars" => vars} = params, %{vars: current}, owned, target)
       when is_map(vars) and is_list(current) and is_map(owned) do
    media =
      for {var, index} <- Enum.with_index(current), fk = owned[{var.key, index}] || owned[var.key], into: %{} do
        {var_identity(var.id, var.key, index), {to_string(fk), to_string(Map.fetch!(var, fk))}}
      end

    Map.put(params, "vars", Map.new(vars, &restore_var_id(&1, media, target)))
  end

  defp restore_var_media(params, _block, _owned, _target), do: params

  defp var_identity(id, key, index) when id in [nil, ""], do: {:key, key, to_string(index)}
  defp var_identity(id, _key, _index), do: {:id, to_string(id)}

  defp restore_var_id({index, %{} = var} = row, media, target) do
    case media[var_identity(var["id"], var["key"], index)] do
      {fk, value} when target != ["vars", index, fk] ->
        {index, Map.put(var, fk, value)}

      _ ->
        row
    end
  end

  defp restore_var_id(row, _media, _target), do: row

  # A ref's media FKs are set programmatically — `Block.commit_ref_data/2` is a
  # pure `send_update`, and `update_ref_data` writes the id straight into the ref
  # changeset's `changes`. There is no DB write, so rebasing the cast on
  # `changeset.data` would silently revert the pick on the very next keystroke —
  # no disconnect needed.
  #
  # They are restored through *params* rather than merged onto the base struct.
  # Merging onto the base would be worse than useless: the value would show up in
  # `apply_changes` (so the UI looks right) but produce no entry in `changes`, and
  # `Ops.block_diff_params` reads `changes` — so the save would drop it anyway.
  # Going through params makes the cast emit a real change on both paths.
  #
  # Params always win when present: a value already in the DOM is the newer one.
  @ref_media_fk_params ["image_id", "video_id", "gallery_id", "file_id"]

  defp restore_programmatic_ref_media(%{"refs" => refs_params} = params, %{refs: applied_refs})
       when is_map(refs_params) and is_list(applied_refs) do
    applied_by_id =
      applied_refs
      |> Enum.filter(& &1.id)
      |> Map.new(&{to_string(&1.id), &1})

    restored =
      Map.new(refs_params, fn {index, ref_params} ->
        {index, restore_ref_media_params(ref_params, applied_by_id)}
      end)

    Map.put(params, "refs", restored)
  end

  defp restore_programmatic_ref_media(params, _applied_block), do: params

  defp restore_ref_media_params(%{"id" => id} = ref_params, applied_by_id) when is_map(ref_params) do
    case Map.get(applied_by_id, to_string(id)) do
      nil ->
        ref_params

      applied ->
        # put_new: params already carrying the FK are newer and must win
        @ref_media_fk_params
        |> Enum.reduce(ref_params, &Map.put_new(&2, &1, Map.get(applied, String.to_existing_atom(&1))))
        |> restore_emptied(applied)
    end
  end

  defp restore_ref_media_params(ref_params, _applied_by_id), do: ref_params

  # A gallery whose last picture was taken out is none. The page has no input that says so,
  # and the cast would find the saved one.
  defp restore_emptied(ref_params, %{gallery: nil, data: %{} = data}) do
    if data |> Changeset.change() |> Changeset.get_field(:type) == "gallery",
      do: Map.put(ref_params, "gallery", nil),
      else: ref_params
  end

  defp restore_emptied(ref_params, _applied), do: ref_params

  # The cast finds a saved ref by its id and leaves what the page did not post
  # of it. One without an id, in a block that is new, a copy or moved to
  # another parent, is made anew from what was posted. The page has no fields
  # for a ref the module shows only sometimes (`Render.carried_refs/1`), nor
  # for some of what others hold, so the rest comes from the form. What the page
  # sent before it heard of the save that gave the refs their ids gets them here.
  #
  # A ref is never removed on the page: one the form has stays, and one posted
  # by an id the form does not have is gone (a reset, here or by another editor).
  defp restore_unposted_refs(params, %{refs: refs}) when is_list(refs) do
    posted = if is_map(params["refs"]), do: Map.filter(params["refs"], &is_map(elem(&1, 1))), else: %{}
    {restored, left} = refs |> Enum.with_index() |> Enum.reduce({%{}, posted}, &restore_unposted_ref/2)
    # An unsaved one the form lost with its process
    unsaved = Map.filter(left, fn {_index, ref} -> blank?(ref["id"]) and not blank?(ref["name"]) end)
    Map.put(params, "refs", Map.merge(unsaved, restored))
  end

  defp restore_unposted_refs(params, _applied), do: params

  defp restore_unposted_ref({ref, index}, {restored, posted}) do
    case Enum.find(posted, &posted_ref?(&1, ref, index)) do
      {key, params} ->
        {Map.put(restored, key, restore_ref(params, ref)), Map.delete(posted, key)}

      nil ->
        params = if ref.id, do: %{"id" => to_string(ref.id)}, else: ref_snapshot(ref)
        {Map.put(restored, unused_index(Map.merge(posted, restored), index), params), posted}
    end
  end

  # The block's settings, when open, post an index for each ref and nothing else
  defp posted_ref?({key, params}, %{id: id, name: name}, index) do
    cond do
      not blank?(params["id"]) -> params["id"] == to_string(id)
      name_posted = params["name"] -> name_posted == name
      true -> key == to_string(index)
    end
  end

  defp restore_ref(params, ref) do
    params =
      if blank?(params["id"]),
        do: ref |> unposted_fields(params) |> Map.merge(params) |> Map.put("id", ref.id && to_string(ref.id)),
        else: params

    # The id a save has given its gallery since
    if is_map(params["gallery"]) and blank?(params["gallery"]["id"]) and match?(%{gallery: %{id: id}} when id != nil, ref),
      do: params |> put_in(["gallery", "id"], to_string(ref.gallery.id)) |> Map.delete("gallery_id"),
      else: params
  end

  # Its content is posted whole, or not at all
  defp unposted_fields(ref, params) do
    content = if is_map_key(params, "data"), do: ["data", "gallery" | @ref_media_fk_params], else: []
    ref |> ref_snapshot() |> Map.drop(["id" | content])
  end

  defp ref_snapshot(ref), do: ref |> Changeset.change() |> Ops.snapshot_params()

  defp unused_index(posted, index) do
    key = to_string(index)
    if is_map_key(posted, key), do: unused_index(posted, index + 1), else: key
  end

  defp blank?(value), do: value in [nil, ""]

  # As the picker shows it: by the first match (`Entries.entry_picker/1`)
  defp picked?(%{assigns: %{form: form, belongs_to: belongs_to}}, id) do
    form.source
    |> Block.get_block_changeset(belongs_to)
    |> Changeset.get_assoc(:block_identifiers)
    |> Enum.find(&(to_string(Changeset.get_field(&1, :identifier_id)) == to_string(id)))
    |> then(&(&1 != nil and &1.action != :replace))
  end

  # `block`, whose selection was that of `before`, with the metas that go with the picks
  defp put_picked_metas(block, before, %{assigns: assigns}) do
    if assigns[:datasource_meta] in [nil, []] do
      block
    else
      [was, now] = for block <- [before, block], do: block |> selected() |> Enum.map(&elem(&1, 0))
      metas = block |> Changeset.get_field(:identifier_metas) |> follow_picks(was, now)
      Changeset.put_change(block, :identifier_metas, metas)
    end
  end

  # The entries that a block's form has picked, each by its identifier's ID
  defp selected(block) do
    for %{action: action} = row when action != :replace <- get_assoc_list(block, :block_identifiers) do
      row = Map.new([:id, :identifier_id], &{"#{&1}", Changeset.get_field(row, &1)})
      {"#{row["identifier_id"]}", row}
    end
  end

  defp get_assoc_list(changeset, field) do
    case Ecto.Changeset.get_assoc(changeset, field) do
      %Ecto.Association.NotLoaded{} -> []
      nil -> []
      assoc -> assoc
    end
  end

  defp media_drop_kind(%{"kind" => "image"}, %{image: _}), do: :image
  defp media_drop_kind(%{"kind" => "video"}, %{video: _}), do: :video
  defp media_drop_kind(_file, _kinds), do: nil

  defp media_drop_rejection(%{"reason" => "size", "limit" => limit}) when is_integer(limit),
    do: gettext("larger than %{size}", size: Brando.Utils.human_size(limit))

  defp media_drop_rejection(_file), do: gettext("not an image or video this block takes")

  defp alert_media_drop_refused(socket, [], _reason), do: socket

  defp alert_media_drop_refused(socket, files, reason),
    do: alert_media_drop_files(socket, Enum.map(files, &{&1["filename"], reason}))

  defp alert_media_drop_files(socket, files) do
    items =
      Enum.map_join(files, fn {filename, reason} ->
        "<li>#{BrandoAdmin.Alert.escape(filename)}: #{BrandoAdmin.Alert.escape(reason)}</li>"
      end)

    push_event(socket, "b:alert", %{
      title: gettext("Some files were not added"),
      html: "<ul>#{items}</ul>",
      type: "error"
    })
  end
end

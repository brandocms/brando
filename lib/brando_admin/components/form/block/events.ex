defmodule BrandoAdmin.Components.Form.Block.Events do
  use Gettext, backend: Brando.Gettext
  import Phoenix.LiveView, only: [attach_hook: 4, push_event: 3, send_update: 2]
  import Phoenix.Component
  import BrandoAdmin.Utils, only: [send_to_ref: 2]
  alias Brando.Content.BlockIdentity
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.ModulePicker
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias Ecto.Changeset

  def attach_block_events(socket) do
    attach_hook(socket, :block_events, :handle_event, &guard_block_event/3)
  end

  # A tab that does not edit (`BrandoAdmin.LiveView.Form.Tabs`) changes no
  # block: its blocks are inert, and an event that comes anyway is dropped.
  # A block form LiveView recovers after a reconnect with edits typed into
  # it offline (the Form hook lists them in `__offline_edits`) goes to the
  # form, for a recovery copy the editing tab offers.
  defp guard_block_event(event, params, socket) do
    cond do
      BrandoAdmin.Authorization.Events.component_refused?(__MODULE__, event) ->
        {:halt, BrandoAdmin.Authorization.Events.refuse(socket)}

      BrandoAdmin.LiveView.Form.Tabs.editing?() ->
        handle_block_event(event, params, socket)

      event == "validate_block" and Map.get(params, "__offline_edits", "") != "" ->
        send_update(BrandoAdmin.Components.Form,
          id: socket.assigns.form_id,
          event: "offline_block_form",
          uid: socket.assigns.uid,
          params: Map.take(params, ["entry_block", "child_block"])
        )

        {:halt, socket}

      true ->
        {:halt, socket}
    end
  end

  ##
  ## Block events

  def handle_block_event("commit_tiptap", %{"form" => form, "target" => target}, socket)
      when is_binary(form) and is_list(target),
      do: handle_block_event("validate_block", Map.put(Plug.Conn.Query.decode(form), "_target", target), socket)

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
      sequence: length(socket.assigns.block_list),
      parent_ref: {Block, socket.assigns.id}
    )

    {:halt, socket}
  end

  # copy and duplicate both ship the block's changeset (+ children refs) up to
  # the parent — only the event name forwarded differs
  def handle_block_event(event, _, socket) when event in ["copy_block", "duplicate_block"] do
    changeset = socket.assigns.form.source
    changesets = socket.assigns.changesets
    has_children? = socket.assigns.has_children?
    uid = socket.assigns.uid
    parent_ref = socket.assigns.parent_ref
    id = socket.assigns.id

    children =
      if has_children? do
        prefix = "#{id}-child"
        Enum.map(changesets, fn {block_uid, _} -> {"#{prefix}-#{block_uid}", block_uid} end)
      end

    send_to_ref(parent_ref, %{
      event: event,
      changeset: changeset,
      children: children,
      uid: uid
    })

    {:halt, socket}
  end

  def handle_block_event("paste_block", _, socket) do
    parent_ref = socket.assigns.parent_ref

    send_to_ref(parent_ref, %{
      event: "paste_block",
      sequence: socket.assigns.list_index
    })

    {:halt, socket}
  end

  def handle_block_event("paste_child_block", _, socket) do
    parent_ref = socket.assigns.parent_ref

    send_to_ref(parent_ref, %{
      event: "paste_child_block",
      parent_ref: {Block, socket.assigns.id},
      sequence: length(socket.assigns.block_list)
    })

    {:halt, socket}
  end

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
        nil ->
          Block.insert_identifier(block_identifiers, identifier_id, original_identifiers)

        %{action: :replace} = replaced_changeset ->
          restore_replaced_identifier(block_identifiers, identifier_id, replaced_changeset)

        _ ->
          Block.remove_identifier(block_identifiers, identifier_id)
      end
      |> Enum.filter(fn
        %Ecto.Changeset{action: :replace} -> false
        _ -> true
      end)

    updated_block_changeset =
      Changeset.put_assoc(
        block_changeset,
        :block_identifiers,
        updated_block_identifiers
      )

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

    # A picker click deliberately changes the selection, including clearing
    # a choice another editor just sent through replace_form.
    target =
      if belongs_to == :root,
        do: ["entry_block", "block", "block_identifiers"],
        else: ["child_block", "block_identifiers"]

    socket
    |> Block.assign_block_form(new_form, target: target)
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

  def handle_block_event("collapse_block", _, socket) do
    {:halt, assign(socket, :collapsed, !socket.assigns.collapsed)}
  end

  # The uid comes from `socket.assigns`, never from `changeset`. For a root the
  # changeset is the *entry_block*, whose schema has no `:uid` — the block and
  # its uid sit on the nested `:block` assoc, and `get_field/2` would quietly
  # return its default. The uid is load-bearing in the rebuilt form's DOM id:
  # the BlockField JS hook keys its recovery snapshot on
  # `entry_block_form-${uid}`, so a nil there makes the block unrecoverable.
  # Applies to every handler below that rebuilds the form.

  # fetch all module refs and add any that are missing to the block
  def handle_block_event("fetch_missing_refs", _, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    module_id = socket.assigns.module_id
    uid = socket.assigns.uid
    module = Block.get_module(module_id, Map.get(socket.assigns, :module_origin, :local))

    module_refs = module.refs
    module_ref_names = Enum.map(module_refs, & &1.name)

    current_refs =
      if belongs_to == :root do
        changeset
        |> Changeset.get_assoc(:block)
        |> get_assoc_list(:refs)
      else
        get_assoc_list(changeset, :refs)
      end

    current_ref_names = Enum.map(current_refs, &Changeset.get_field(&1, :name))
    missing_ref_names = module_ref_names -- current_ref_names

    missing_refs =
      module_refs
      |> Enum.filter(&(&1.name in missing_ref_names))
      |> Enum.map(&Changeset.change/1)
      |> Brando.Content.Blocks.add_uid_to_ref_changesets()

    new_refs = current_refs ++ missing_refs

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :refs, new_refs)
        Changeset.put_assoc(changeset, :block, updated_block_changeset)
      else
        Changeset.put_assoc(changeset, :refs, new_refs)
      end

    new_form =
      Block.build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> Block.assign_block_form(new_form)
    |> then(&{:halt, &1})
  end

  # reset a single ref
  def handle_block_event("reset_ref", %{"id" => ref_name}, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    module_id = socket.assigns.module_id
    uid = socket.assigns.uid
    module = Block.get_module(module_id, Map.get(socket.assigns, :module_origin, :local))

    module_refs = module.refs

    prepared_ref =
      module_refs
      |> Enum.filter(&(&1.name == ref_name))
      |> Enum.map(&Changeset.change/1)
      |> Brando.Content.Blocks.add_uid_to_ref_changesets()
      |> List.first()

    current_refs =
      if belongs_to == :root do
        changeset
        |> Changeset.get_assoc(:block)
        |> get_assoc_list(:refs)
      else
        get_assoc_list(changeset, :refs)
      end

    prepared_refs =
      current_refs
      |> Enum.reject(&(&1.action == :replace))
      |> Enum.map(fn ref ->
        if Changeset.get_field(ref, :name) == ref_name do
          prepared_ref
        else
          ref
        end
      end)

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :refs, prepared_refs)
        Changeset.put_assoc(changeset, :block, updated_block_changeset)
      else
        Changeset.put_assoc(changeset, :refs, prepared_refs)
      end

    new_form =
      Block.build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> Block.assign_block_form(new_form)
    |> then(&{:halt, &1})
  end

  def handle_block_event("reset_refs", _, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    module_id = socket.assigns.module_id
    uid = socket.assigns.uid
    module = Block.get_module(module_id, Map.get(socket.assigns, :module_origin, :local))

    module_refs = module.refs

    prepared_refs =
      module_refs
      |> Enum.map(&Changeset.change/1)
      |> Brando.Content.Blocks.add_uid_to_ref_changesets()

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :refs, prepared_refs)
        Changeset.put_assoc(changeset, :block, updated_block_changeset)
      else
        Changeset.put_assoc(changeset, :refs, prepared_refs)
      end

    new_form =
      Block.build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> Block.assign_block_form(new_form)
    |> then(&{:halt, &1})
  end

  # fetch all module vars and add any that are missing to the block
  def handle_block_event("fetch_missing_vars", _, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    module_id = socket.assigns.module_id
    uid = socket.assigns.uid
    module = Block.get_module(module_id, Map.get(socket.assigns, :module_origin, :local))

    module_vars = module.vars
    module_var_names = Enum.map(module_vars, & &1.key)

    current_vars =
      if belongs_to == :root do
        changeset
        |> Changeset.get_assoc(:block)
        |> get_assoc_list(:vars)
      else
        get_assoc_list(changeset, :vars)
      end

    current_var_names = Enum.map(current_vars, &Changeset.get_field(&1, :key))
    missing_var_names = module_var_names -- current_var_names

    missing_vars =
      module_vars
      |> Enum.filter(&(&1.key in missing_var_names))
      |> Brando.Content.Blocks.remove_pk_from_vars()
      |> Enum.map(&var_struct_to_map/1)

    new_vars = current_vars ++ missing_vars

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :vars, new_vars)
        Changeset.put_assoc(changeset, :block, updated_block_changeset)
      else
        Changeset.put_assoc(changeset, :vars, new_vars)
      end

    new_form =
      Block.build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> Block.assign_block_form(new_form)
    |> then(&{:halt, &1})
  end

  # reset all vars to module defaults
  def handle_block_event("reset_vars", _, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    module_id = socket.assigns.module_id
    uid = socket.assigns.uid
    module = Block.get_module(module_id, Map.get(socket.assigns, :module_origin, :local))

    module_vars = module.vars

    original_vars =
      module_vars
      |> Brando.Content.Blocks.remove_pk_from_vars()
      |> Enum.map(&var_struct_to_map/1)

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :vars, original_vars)
        Changeset.put_assoc(changeset, :block, updated_block_changeset)
      else
        Changeset.put_assoc(changeset, :vars, original_vars)
      end

    new_form =
      Block.build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> Block.assign_block_form(new_form)
    |> then(&{:halt, &1})
  end

  # reset single var to module defaults
  def handle_block_event("reset_var", %{"id" => var_key}, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    module_id = socket.assigns.module_id
    uid = socket.assigns.uid
    module = Block.get_module(module_id, Map.get(socket.assigns, :module_origin, :local))

    module_vars = module.vars

    var_to_replace =
      module_vars
      |> Enum.filter(&(&1.key == var_key))
      |> Brando.Content.Blocks.remove_pk_from_vars()
      |> Enum.map(&var_struct_to_map/1)
      |> List.first()

    current_vars =
      if belongs_to == :root do
        changeset
        |> Changeset.get_assoc(:block)
        |> get_assoc_list(:vars)
      else
        get_assoc_list(changeset, :vars)
      end

    updated_vars =
      Enum.map(current_vars, fn var ->
        if Changeset.get_field(var, :key) == var_key do
          var_to_replace
        else
          var
        end
      end)

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :vars, updated_vars)
        Changeset.put_assoc(changeset, :block, updated_block_changeset)
      else
        Changeset.put_assoc(changeset, :vars, updated_vars)
      end

    new_form =
      Block.build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> Block.assign_block_form(new_form)
    |> then(&{:halt, &1})
  end

  # delete single var from module
  def handle_block_event("delete_var", %{"id" => var_key}, socket) do
    form = socket.assigns.form
    changeset = form.source
    belongs_to = socket.assigns.belongs_to
    uid = socket.assigns.uid

    current_vars =
      if belongs_to == :root do
        changeset
        |> Changeset.get_assoc(:block)
        |> get_assoc_list(:vars)
      else
        get_assoc_list(changeset, :vars)
      end

    updated_vars =
      current_vars
      |> Enum.reduce([], fn var, acc ->
        if Changeset.get_field(var, :key) == var_key do
          acc
        else
          [var | acc]
        end
      end)
      |> Enum.reverse()

    updated_changeset =
      if belongs_to == :root do
        block_changeset = Changeset.get_assoc(changeset, :block)
        updated_block_changeset = Changeset.put_assoc(block_changeset, :vars, updated_vars)
        Changeset.put_assoc(changeset, :block, updated_block_changeset)
      else
        Changeset.put_assoc(changeset, :vars, updated_vars)
      end

    new_form =
      Block.build_form_from_changeset(
        updated_changeset,
        uid,
        belongs_to
      )

    socket
    |> Block.assign_block_form(new_form)
    |> then(&{:halt, &1})
  end

  def handle_block_event("insert_block", value, socket) do
    # message block picker —— special case for empty container.
    block_picker_id = "block-field-#{socket.assigns.block_field}-module-picker"
    module_set = socket.assigns.module_set

    {parent_ref, sequence} =
      (Map.get(value, "container") && {{Block, socket.assigns.id}, length(socket.assigns.block_list)}) ||
        {socket.assigns.parent_ref, socket.assigns.list_index}

    send_update(ModulePicker,
      id: block_picker_id,
      event: :show_module_picker,
      filter: %{parent_id: nil, namespace: module_set},
      module_set: module_set,
      collection: socket.assigns.belongs_to == :slot || socket.assigns.type == :slot,
      type: :module,
      sequence: sequence,
      parent_ref: parent_ref
    )

    {:halt, socket}
  end

  def handle_block_event("insert_block_entry", value, socket) do
    block_picker_id = "block-field-#{socket.assigns.block_field}-module-picker"
    parent_ref = (Map.get(value, "multi") && {Block, socket.assigns.id}) || socket.assigns.parent_ref
    sequence = (Map.get(value, "multi") && length(socket.assigns.block_list)) || socket.assigns.list_index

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
      parent_ref: parent_ref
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
    send_update(BlockField,
      id: "#{socket.assigns.form_id}-blocks-#{socket.assigns.block_field}",
      event: "move_child",
      uid: uid,
      parent_uid: parent_uid,
      at: at,
      from_uid: own_uid
    )

    {:halt, socket}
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

  def handle_block_event(
        "reposition",
        %{"uid" => uid, "new" => new_idx, "old" => old_idx, "parent_uid" => _parent_uid},
        socket
      ) do
    block_list = socket.assigns.block_list
    changesets = socket.assigns.changesets

    new_block_list =
      block_list
      |> List.delete_at(old_idx)
      |> List.insert_at(new_idx, uid)

    # we must reposition the children changesets list according to the new block_list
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
    |> Block.emit_block_op({:reorder_children, socket.assigns.uid, new_block_list})
    |> Block.refresh_live_preview()
    |> then(&{:halt, &1})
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

  def handle_block_event("delete_block", _params, socket) do
    uid = socket.assigns.uid
    parent_ref = socket.assigns.parent_ref
    dom_id = socket.assigns.dom_id

    send_to_ref(parent_ref, %{
      event: "delete_block",
      uid: uid,
      dom_id: dom_id
    })

    {:halt, assign(socket, :deleted, true)}
  end

  def handle_block_event("focus", %{"field" => field_name}, socket) do
    current_user_id = socket.assigns.current_user_id
    entry = socket.assigns.entry

    if Brando.Authorization.Boundary.may_update?(%{id: current_user_id}, entry),
      do: BrandoAdmin.Presence.broadcast_active_field(entry.__struct__, entry.id, field_name, current_user_id)

    {:halt, socket}
  end

  def handle_block_event("validate_block", %{"_target" => params_target, "child_block" => params}, socket) do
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

    # Keep only persisted table_rows (with IDs) - cast_assoc needs them to match against params
    # Remove unsaved rows (nil IDs) to avoid duplicate primary key warnings
    # For block_identifiers, use the ORIGINAL data from socket assigns so cast_assoc can match records
    # Clear vars/refs only for new blocks
    # See: https://github.com/elixir-ecto/ecto/issues/3514
    original_block_identifiers = socket.assigns[:original_block_identifiers] || []

    block_for_changeset =
      applied_block
      |> Map.update!(:table_rows, fn rows -> Enum.filter(rows, & &1.id) end)
      |> Map.put(:block_identifiers, original_block_identifiers)
      |> then(fn block ->
        if is_nil(block.id) do
          Map.merge(block, %{vars: [], refs: []})
        else
          block
        end
      end)

    params = restore_programmatic_ref_media(params, applied_block)

    updated_changeset =
      block_for_changeset
      |> Brando.Content.Block.block_changeset(params, current_user_id)
      # A moved child's rows are inserts. Each may keep one sync uid from
      # the rows this child showed before the sort.
      |> BlockIdentity.keep(%{uid => applied_block})
      |> Map.put(:action, :validate)

    force_render? = Block.should_force_live_preview_update?(changeset, updated_changeset, socket.assigns.belongs_to)

    updated_changeset =
      updated_changeset
      |> Block.render_and_update_block_changeset(
        entry,
        has_vars?,
        has_table_rows?,
        force_render?,
        Block.render_live_preview_block?(socket)
      )

    updated_form =
      to_form(updated_changeset,
        as: "child_block",
        id: "child_block_form-#{uid}"
      )

    socket
    |> Block.assign_block_form(updated_form, target: params_target)
    |> assign(:form_has_changes, updated_form.source.changes !== %{})
    |> Block.maybe_update_liquex_block_var(params_target, params)
    |> Block.maybe_update_live_preview_block()
    |> then(&{:halt, &1})
  end

  def handle_block_event("validate_block", %{"_target" => params_target, "entry_block" => params}, socket) do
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
    # The params from the form contain ALL current field values, so cast will detect changes properly.
    # `applied_block` is the current in-memory state. It is used for two things:
    # the NotLoaded fallback below, and `restore_programmatic_ref_media/2`, which
    # feeds ref media FKs that params don't mention back through params (see there).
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

    params = restore_root_ref_media(params, applied_block)

    updated_changeset =
      block_for_changeset
      |> block_module.changeset(params, current_user_id)
      |> Map.put(:action, :validate)

    # Reactivated owners have no child DOM left for an incremental render to preserve.
    force_render? = Block.should_force_live_preview_update?(changeset, updated_changeset, :root)

    updated_changeset =
      updated_changeset
      |> Block.render_and_update_entry_block_changeset(
        entry,
        has_vars?,
        has_table_rows?,
        force_render?,
        Block.render_live_preview_block?(socket)
      )
      |> Block.maybe_put_empty_children(has_children?)

    updated_form =
      to_form(updated_changeset,
        as: "entry_block",
        id: "entry_block_form-#{uid}"
      )

    socket
    |> Block.assign_block_form(updated_form, target: params_target)
    |> assign(:form_has_changes, updated_form.source.changes !== %{})
    |> Block.maybe_update_liquex_block_var(params_target, params)
    |> Block.maybe_update_container(params_target)
    |> Block.maybe_update_fragment(params_target)
    |> Block.maybe_update_live_preview_block()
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
      |> Brando.Content.Blocks.remove_pk_from_vars()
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

    # Get current table_rows as changesets/structs
    # Filter out rows with :replace or :delete actions - these cannot be reused in put_assoc
    current_rows =
      block_changeset
      |> get_assoc_list(:table_rows)
      |> Enum.map(fn
        %Ecto.Changeset{} = cs -> cs
        struct -> Ecto.Changeset.change(struct)
      end)
      |> Enum.reject(fn cs -> cs.action in [:replace, :delete] end)

    # Calculate next sequence
    max_sequence =
      current_rows
      |> Enum.map(fn cs -> Ecto.Changeset.get_field(cs, :sequence) || 0 end)
      |> Enum.max(fn -> -1 end)

    new_row_struct = %Brando.Content.TableRow{
      sequence: max_sequence + 1,
      # Do not initialize with maps here, let put_assoc handle it
      vars: []
    }

    new_row_changeset =
      new_row_struct
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_assoc(:vars, vars)
      |> Map.put(:action, :insert)
      # A key of its own, which the row renders back, so an upload into it
      # reaches it after a reorder (`Render.table/1`)
      |> SubformHelpers.new_row()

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

  ## Private helpers for table row handling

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

  # Root params nest the block one level down; children are block-shaped already.
  defp restore_root_ref_media(%{"block" => block_params} = params, %{block: applied_inner})
       when is_map(block_params) do
    Map.put(params, "block", restore_programmatic_ref_media(block_params, applied_inner))
  end

  defp restore_root_ref_media(params, _applied_block), do: params

  defp restore_ref_media_params(%{"id" => id} = ref_params, applied_by_id) when is_map(ref_params) do
    case Map.get(applied_by_id, to_string(id)) do
      nil ->
        ref_params

      applied ->
        # put_new: params already carrying the FK are newer and must win
        Enum.reduce(
          @ref_media_fk_params,
          ref_params,
          &Map.put_new(&2, &1, Map.get(applied, String.to_existing_atom(&1)))
        )
    end
  end

  defp restore_ref_media_params(ref_params, _applied_by_id), do: ref_params

  defp restore_replaced_identifier(block_identifiers, identifier_id, replaced_changeset) do
    Enum.map(block_identifiers, fn block_identifier ->
      if Changeset.get_field(block_identifier, :identifier_id) == identifier_id do
        action = (Changeset.get_field(block_identifier, :id) == nil && :insert) || nil
        Map.put(replaced_changeset, :action, action)
      else
        block_identifier
      end
    end)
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

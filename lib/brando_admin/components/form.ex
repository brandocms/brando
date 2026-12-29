defmodule BrandoAdmin.Components.Form do
  @moduledoc """
  Form component for BrandoAdmin

  This component is used to render forms in BrandoAdmin, and is the heart of the admin interface.

  ## Flow

  ### Entry fields

  When changing form fields for an entry that has a block field, we will signal to update
  each block's liquex splits and also the live preview.

  In the form's "change" event, we extract the "target" and if there are blocks that want
  entry updates, we will send a message to the blocks with the "path" to the field and
  its new value to update their liquex splits and live preview.

  If we change entry fields that are assocs, for instance image fields, file fields, selects
  and multi selects, we will signal to update the entry relation from the live component.

  ### Block variables


  """
  @image_editor_max_file_size 50_000_000

  use BrandoAdmin, :live_component
  use BrandoAdmin.Translator

  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator

  import Ecto.Changeset
  import Phoenix.LiveView.TagEngine

  require Logger

  alias Brando.AI.FieldAction
  alias Brando.Blueprint.Callback
  alias Brando.Blueprint.ErrorTranslator
  alias Brando.Blueprint.Forms, as: BlueprintForms
  alias Brando.Blueprint.Sensitive
  alias Brando.Content.Blocks
  alias Brando.EditSession
  alias Brando.Images
  alias Brando.LivePreview
  alias Brando.Tracing
  alias Brando.Villain
  alias BrandoAdmin.Alert
  alias BrandoAdmin.Components.Assets.ProviderVideoUpload
  alias BrandoAdmin.Components.Button
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.FilePicker
  alias BrandoAdmin.Components.Form.Agents
  alias BrandoAdmin.Components.Form.AltTextSuggestion
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias BrandoAdmin.Components.Form.DraftRecoveryComponent
  alias BrandoAdmin.Components.Form.Drafts
  alias BrandoAdmin.Components.Form.EntryHeader
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.EntrySkeleton
  alias BrandoAdmin.Components.Form.FieldActions
  alias BrandoAdmin.Components.Form.Fields
  alias BrandoAdmin.Components.Form.Fieldset
  alias BrandoAdmin.Components.Form.FileDrawer
  alias BrandoAdmin.Components.Form.FrontendEditor
  alias BrandoAdmin.Components.Form.ImageDrawer
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog
  alias BrandoAdmin.Components.Form.Input.MultiSelect
  alias BrandoAdmin.Components.Form.Input.Select
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.LooseRows
  alias BrandoAdmin.Components.Form.NotesDrawer
  alias BrandoAdmin.Components.Form.OldPages
  alias BrandoAdmin.Components.Form.PendingRows
  alias BrandoAdmin.Components.Form.Preview
  alias BrandoAdmin.Components.Form.PreviewChooser
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.RelationRows
  alias BrandoAdmin.Components.Form.RevisionsDrawer
  alias BrandoAdmin.Components.Form.RichTextAI
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.SavedElsewhere
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.TabNotice
  alias BrandoAdmin.Components.Form.Translation
  alias BrandoAdmin.Components.Form.TranslationFill
  alias BrandoAdmin.Components.Form.TypedInput
  alias BrandoAdmin.Components.Form.UnsavedRows
  alias BrandoAdmin.Components.Form.VideoDrawer
  alias BrandoAdmin.Components.Form.Visibility
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.SplitDropdown
  alias BrandoAdmin.Components.VideoPicker
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Ecto.Changeset

  def mount(socket) do
    # Per-form-INSTANCE topic for asset delivery from the sticky UploadManager
    # ("Delivery and the orphan-safe contract" in
    # `.claude/skills/brando-uploads/architecture.md`). A UUID — not schema:id —
    # so create forms (no id yet) work, two tabs editing the same entry don't
    # share a topic, and no client can guess another form's topic.
    deliver_topic = "form:" <> Ecto.UUID.generate()

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Brando.pubsub(), "brando:modules")
      Phoenix.PubSub.subscribe(Brando.pubsub(), deliver_topic)

      # Pairs with the UploadManager's "delivering asset ## to <topic>" line.
      # Because this is minted per MOUNT, a form that remounts mid-upload
      # listens on a NEW topic while the in-flight item still carries the one
      # it was queued with; matching the two lines shows whether a delivery
      # could land.
      Logger.info("==> Form: listening for asset delivery on #{topic_ref(deliver_topic)}")
    end

    socket =
      if connected?(socket),
        do: attach_hook(socket, :entry_fields, :after_render, &update_fields/1),
        else: socket

    # TODO: maybe check oban queue for :processing_images?
    {:ok,
     socket
     |> assign(:edit_image, %{path: [], field: nil, relation_field: nil})
     |> assign(:image_editor_target, nil)
     |> assign(:edit_file, %{path: [], field: nil, relation_field: nil})
     |> assign(:edit_video, %{path: [], field: nil, relation_field: nil})
     |> assign(:updated_entry_assocs, %{})
     |> assign(:file_changeset, nil)
     |> assign(:image_changeset, nil)
     |> assign(:video_changeset, nil)
     |> assign(:initial_update, true)
     |> assign(:creation_token, nil)
     |> assign(:tiptap_epoch, Ecto.UUID.generate())
     |> assign(:entry_loading?, false)
     |> assign(:blocks_ready?, true)
     |> assign(:block_counts, %{})
     |> assign(:dirty_fields, [])
     |> assign(:synced_values, %{})
     |> assign(:unshipped_fields, MapSet.new())
     |> assign(:edited_relations, MapSet.new())
     |> assign(:rows, %Rows{})
     |> assign(:uncast_fields, MapSet.new())
     |> assign(:relation_conflicts, [])
     |> assign(:loose_rows, [])
     |> assign(:form_rev, 0)
     |> assign(:taken_relations, %{})
     |> assign(:conflict_bases, %{})
     |> assign(:take_after_save?, false)
     |> assign(:replaced_values, %{})
     |> assign(:held_remote, %{})
     |> assign(:field_clocks, %{})
     |> assign(:unsent_clocks, %{})
     |> assign(private_session: nil, replaced: nil, working_copy: nil)
     |> assign(:text_session, nil)
     |> assign(:read_only_text, %{})
     |> assign(:impact_scope, Brando.Impact.Resources.scope())
     |> assign(:impact_review, nil)
     |> assign(:review_guard, nil)
     |> assign(:impact_collection, nil)
     |> assign(:revision_collection, nil)
     |> assign(:hidden_block_fields, [])
     |> assign(:server_owned_assets, %{})
     |> assign(:draft, nil)
     |> assign(:draft_enabled?, false)
     |> assign(:draft_token, nil)
     |> assign(:draft_seed, nil)
     # One tab per user edits the entry (`LiveView.Form.Tabs`)
     |> assign(:tab_access, Tabs.current())
     |> assign(:tab_editing?, Tabs.editing?())
     |> assign(:tab_release, nil)
     # What a page that is back brings, until the blocks are there
     |> assign(:returned, nil)
     |> assign(:typed_waiting, nil)
     |> assign(:typed_in_blocks, nil)
     |> assign(:translation, nil)
     |> assign(:translation_fill, nil)
     |> assign(:save_mode, nil)
     |> assign(:draft_save_checked?, false)
     |> assign(:editing_image?, false)
     |> assign(:editing_file?, false)
     |> assign(:editing_video?, false)
     |> assign(:video_context, :asset)
     |> assign(:processing_images, [])
     |> assign(:presences, %{})
     |> assign(:notes_open_count, 0)
     |> assign(:has_meta?, false)
     |> assign(:status_revisions, :closed)
     |> assign(:processing, false)
     |> assign(:save_redirect_target, :listing)
     |> assign(:pending_permalink_redirect, nil)
     |> assign(:permalink_redirect_error, nil)
     |> assign(:live_preview_target, "desktop")
     |> assign(:live_preview_schema_target, nil)
     |> assign(:pending_live_preview_target, nil)
     |> assign(:sharing_preview?, false)
     |> assign(:preview_collections, %{})
     |> assign(:live_preview_active?, false)
     |> assign(:live_preview_cache_key, nil)
     |> assign(:preview_update, nil)
     |> assign(:blocks_wanting_entry, %{})
     # The block field skeleton's `data-site`, as on `BlockField`'s wrapper
     |> assign(:site_key, Brando.Tenant.current_site_key())
     # What its editor may read can have changed since (`assign_read_entry/2`)
     |> assign(:read_generation, Brando.Authorization.Boundary.read_generation())
     |> assign(:blocks_ready_for_sharing, false)
     |> assign(:fields_demanding_full_live_preview_rerender, [])
     |> assign(:fields_demanding_live_preview_reassign, [])
     |> assign_new(:footer, fn -> [] end)
     |> assign(:editing_drawer_type, nil)
     |> assign(:editing_resource_id, nil)
     |> assign(:editing_field, nil)
     |> assign(:editing_path, [])
     |> assign(:editing_schema, nil)
     |> assign(:editing_drawer_changes, "{}")
     |> assign(:deliver_topic, deliver_topic)}
  end

  # A local block op after collection belongs to the next save. Leaving
  # now would discard it when this editor's session expires.
  def update(%{event: "draft_dirty"}, socket), do: {:ok, socket |> keep_open_after_edit() |> Drafts.dirty()}

  # A picture block's "Suggest alt text": the block doesn't know the entry's
  # language, the form does. The text goes back to the block, which keeps it
  # as this use's alt text (saved with the entry).
  def update(%{event: "suggest_ref_alt_text", image_id: image_id, reply_to: reply_to}, socket) do
    language =
      case socket.assigns[:entry] do
        %{language: language} when not is_nil(language) -> to_string(language)
        _ -> to_string(Brando.Languages.default_language())
      end

    describe = AltTextSuggestion.describe_task(image_id, languages: [language])
    {:ok, start_async(socket, {:suggest_ref_alt_text, reply_to, image_id}, fn -> {language, describe.()} end)}
  end

  def update(%{event: event, field: field} = message, socket)
      when event in ["inspect_field_notes", "field_note_action"] do
    case Brando.Blueprint.Forms.Footnotes.field(socket.assigns.schema, field) do
      nil ->
        :ok

      config ->
        input = socket.assigns.form[config.field]

        send_update(
          BlockField,
          message
          |> Map.put(:id, "#{socket.assigns.id}-blocks-#{config.blocks}")
          |> Map.put(:field, config.field)
          |> Map.put(:html, input.value)
          |> Map.put(:input_id, "#{input.id}-rich-text")
        )
    end

    {:ok, socket}
  end

  # An editor accepted the suggestion of an AI action on `field`
  # (`FieldActions`): it goes into the field as unsaved input.
  # Not on a read-only or disabled field, and not over a value that changed
  # since the action ran (another editor's, say) unless the editor said to
  # replace it.
  def update(%{event: "accept_field_action", field_name: name, field: field, text: text} = message, socket) do
    with {_, type} <- field_ai_actions(socket, field),
         {:ok, path, key, string_path} <- parse_form_field_name(name, socket.assigns.singular) do
      panel = field_action_panel(socket, field, message[:panel])

      if message[:replace] || get_field(socket.assigns.form.source, field) == message[:original] do
        send_update(FieldActions, id: panel, accept_result: :written)
        value = FieldAction.field_value(text, type)
        {:ok, write_ai_text(socket, path, key, string_path, field, value)}
      else
        send_update(FieldActions, id: panel, accept_result: :conflict)
        {:ok, socket}
      end
    else
      _ -> {:ok, socket}
    end
  end

  # Alt text suggested by AI and accepted under its field
  # (`AltTextSuggestion`): it joins the alt text there, as unsaved input.
  # Only for the image the suggestion describes, and not over a language
  # written in since (`AltTextSuggestion.merge/3`).
  def update(%{event: "accept_alt_suggestion", scope: "suggest_entry_alt_text", image_id: id} = message, socket) do
    case socket.assigns[:entry] do
      %Images.Image{id: ^id} when not is_nil(id) ->
        changeset = socket.assigns.form.source
        alt = AltTextSuggestion.merge(Changeset.get_field(changeset, :alt), message.values, message[:original])
        {:ok, put_written_form(socket, to_form(put_change(changeset, :alt, alt), []))}

      _ ->
        {:ok, socket}
    end
  end

  def update(%{event: "accept_alt_suggestion", scope: "suggest_alt_text", image_id: id} = message, socket) do
    case {socket.assigns[:edit_image], socket.assigns[:image_changeset]} do
      {%{image: %{id: ^id}}, %Changeset{} = changeset} when not is_nil(id) ->
        alt = AltTextSuggestion.merge(Changeset.get_field(changeset, :alt), message.values, message[:original])
        {:ok, assign(socket, :image_changeset, Changeset.put_change(changeset, :alt, alt))}

      _ ->
        {:ok, socket}
    end
  end

  # What the edit session says of its writes (`Drafts.stored/2`)
  def update(%{event: "edit_text", pid: pid, message: {:recovery, event}}, socket) do
    if SharedText.joined?(socket, pid), do: {:ok, Drafts.stored(socket, event)}, else: {:ok, socket}
  end

  # A block has taken a push of the page. The ops it gave have gone ahead of
  # this, through the block field.
  def update(%{event: "push_received", number: number}, socket) do
    SharedText.received(socket, number)
    {:ok, socket}
  end

  # A block field has made a draft's edits again (`restore_draft_edits/4`)
  def update(%{event: "edits_restored"} = message, socket) do
    socket = socket |> Drafts.taken(message.source) |> Drafts.unavailable_assets(message.unavailable)

    case socket.assigns.draft do
      %{} = draft when message.issues != [] ->
        {:ok, Drafts.put_draft(socket, %{draft | issues: draft.issues ++ message.issues, open?: true})}

      _ ->
        {:ok, socket}
    end
  end

  # A block field has taken the typing of a page that is back
  def update(%{event: "block_inputs_taken", apart: apart}, socket), do: {:ok, block_inputs_taken(socket, apart)}

  ## One tab per user edits
  #
  # Of an editor's tabs on the entry, one edits (`LiveView.Form.Tabs`). The
  # others show the entry as the editing tab has it, through the field sync
  # and the edit session, and change nothing: the form and its block fields
  # are inert, events that would change the entry are ignored
  # (`@read_only_events`), its block fields send no ops, uploads finishing
  # there are not attached (`LiveView.Form.Hooks`), and what its page typed
  # offline goes to a draft the editing tab offers (`keep_typing_apart/2`).

  # This tab's mode changed. A tab that came to edit takes what the other tab
  # handed over (`handover`): what its page had typed and not sent, and the
  # session of a working copy. The rest is in the entry's session already.
  def update(%{event: "tab_access", access: access} = message, socket) do
    editing? = access.mode == :editing
    changed? = editing? != socket.assigns.tab_editing?

    socket =
      socket
      |> assign(:tab_access, access)
      |> assign(:tab_editing?, editing?)
      |> then(&if(changed?, do: tell_block_fields_access(&1, editing?), else: &1))

    socket =
      if not editing? and TranslationFill.running?(socket.assigns.translation_fill),
        do: assign(socket, :translation_fill, nil),
        else: socket

    socket = if editing?, do: socket, else: cancel_review(socket)
    socket = if changed?, do: join_text(socket), else: socket
    {:ok, tab_access_copies(socket, message, changed?)}
  end

  # Another of the editor's tabs takes over. What this form has changed is in
  # the session. What its page has typed and not sent goes along: the page
  # sends it once more (`"unstored"`).
  def update(%{event: "tab_release", to: to}, socket) do
    socket = socket |> cancel_review() |> ship_all_field_changes()
    token = make_ref()
    send_update_after(socket.assigns.myself, [event: "tab_release_timeout", token: token], 3_000)

    {:ok,
     socket
     |> assign(:tab_release, %{to: to, token: token})
     |> push_event("b:recovery", %{id: socket.assigns.id, release: true})}
  end

  # A page that is offline answers nothing. It has its typing until it is back.
  def update(%{event: "tab_release_timeout", token: token}, %{assigns: %{tab_release: %{token: token}}} = socket),
    do: {:ok, hand_over_tab(socket, [])}

  def update(%{event: "tab_release_timeout"}, socket), do: {:ok, socket}

  # Another of the editor's tabs kept edits it could not make, or a save left
  # some of a working copy.
  def update(%{event: "refresh_draft_candidates"}, socket), do: {:ok, Drafts.refresh(socket)}

  # A joining editor gets pending collections from the other tabs. It
  # reads the ordinary fields from EditSession itself.
  def update(%{event: "ship_field_changes", to: tab}, socket) do
    {:ok, socket |> ship_all_field_changes() |> ship_fields_to(tab)}
  end

  def update(%{event: "ship_field_changes"}, socket) do
    {:ok, ship_all_field_changes(socket)}
  end

  # A module was saved (`brando:modules`, routed by LiveView.Form.Hooks):
  # the blocks using it take the settings that change their editor, such as
  # Write with AI, without remounting.
  def update(%{event: "module_updated", module_id: module_id}, socket) do
    for %{name: field} <- socket.assigns.form_blueprint.blocks do
      send_update(BlockField, id: "#{socket.assigns.id}-blocks-#{field}", event: "module_updated", module_id: module_id)
    end

    {:ok, socket}
  end

  # An image, video or file field opened its drawer (see `focus_field/2`).
  def update(%{event: "focus_field", field: field}, socket), do: {:ok, focus_field(socket, field)}

  # A late joiner needs the current field presence too.
  def update(%{event: "reship_active_field"}, socket) do
    entry = socket.assigns[:entry]
    field = socket.assigns[:focused_field]

    if field && entry && entry.id, do: broadcast_active_field(socket, field)

    {:ok, socket}
  end

  def update(%{event: "edit_text", pid: pid, message: :saved}, socket) do
    if SharedText.joined?(socket, pid),
      do: {:ok, take_saved_entry(socket, %{})},
      else: {:ok, socket}
  end

  def update(%{event: "edit_text", pid: pid, message: message}, socket) do
    {socket, changes} = SharedText.receive_message(socket, pid, message)
    {:ok, apply_remote(socket, changes, :edit)}
  end

  def update(%{event: "text_session_down"}, socket), do: {:ok, join_text(socket)}

  # A collection we are editing waits until we leave it. Disregard scalar
  # messages, including old clocks left in the mailbox during an upgrade.
  def update(%{event: "apply_remote_field_changes", changes: changes} = message, socket) do
    changes = Enum.filter(changes, &collection?(socket, &1.field))
    clocks = if message[:clocks], do: Map.filter(message.clocks, fn {field, _} -> collection?(socket, field) end)
    {:ok, socket |> receive_field_changes(changes) |> merge_clocks(clocks)}
  end

  # Another tab saved the entry (`{:entry_saved, …}` in LiveView.Form): the
  # fields this editor has not edited take the saved values.
  def update(%{event: "take_saved_entry"} = message, socket),
    do: {:ok, take_saved_entry(socket, Map.take(message, [:confirmed]))}

  # The editor's permissions changed (`BrandoAdmin.Authorization`): the
  # fields draw again, and inputs that keep read decisions decide anew.
  def update(%{event: "recheck_reads"}, socket) do
    {:ok,
     socket
     |> join_text()
     |> assign(
       read_generation: Brando.Authorization.Boundary.read_generation(),
       impact_review: nil,
       impact_collection: nil,
       revision_collection: nil
     )
     |> Drafts.refresh()}
  end

  def update(%{action: :image_processed, image_id: id}, socket) do
    {:ok, update(socket, :processing_images, &Enum.reject(&1, fn proc_id -> proc_id == id end))}
  end

  # edit_file
  def update(
        %{action: :update_edit_file, file: file},
        %{assigns: %{edit_file: edit_file}} = socket
      ) do
    {:ok, select_drawer_asset(socket, :file, edit_file, file)}
  end

  def update(%{action: :update_edit_file, edit_file: %{file: nil} = edit_file}, socket) do
    file_changeset = change(%Brando.Files.File{})

    {:ok,
     socket
     |> assign(:edit_file, edit_file)
     |> assign(:editing_file?, true)
     |> assign(:file_changeset, file_changeset)
     |> assign_drawer_recovery_state()}
  end

  def update(%{action: :update_edit_file, edit_file: %{file: file} = edit_file}, socket) do
    file_changeset = change(file)

    {:ok,
     socket
     |> assign(:edit_file, edit_file)
     |> assign(:editing_file?, true)
     |> assign(:file_changeset, file_changeset)
     |> assign_drawer_recovery_state()}
  end

  # edit_image
  def update(
        %{action: :update_edit_image, image: image},
        %{assigns: %{edit_image: edit_image}} = socket
      ) do
    {:ok, select_drawer_asset(socket, :image, edit_image, image)}
  end

  def update(
        %{action: :update_edit_image, edit_image: %{image: nil} = edit_image},
        socket
      ) do
    image_changeset = change(%Images.Image{})

    {:ok,
     socket
     |> assign(:edit_image, edit_image)
     |> assign(:editing_image?, true)
     |> assign(:image_changeset, image_changeset)
     |> assign_drawer_recovery_state()}
  end

  def update(%{action: :update_edit_image, edit_image: %{image: image} = edit_image}, socket) do
    image_changeset = change(image)

    {:ok,
     socket
     |> assign(:edit_image, edit_image)
     |> assign(:editing_image?, true)
     |> assign(:image_changeset, image_changeset)
     |> assign_drawer_recovery_state()}
  end

  def update(
        %{action: :open_image_editor_from_picker, image: image},
        %{assigns: %{edit_image: edit_image}} = socket
      ) do
    {:ok, open_image_editor_from_picker(socket, edit_image, image)}
  end

  # Set edit_image for the save handler when image editor is opened from a block.
  # The block's handle_event pushes b:image_editor:init directly (same render cycle).
  def update(%{action: :set_edit_image_from_block, image: image} = params, socket) do
    {:ok,
     socket
     |> assign(:image_editor_target, nil)
     |> assign(:edit_image, %{
       path: [],
       field: nil,
       relation_field: nil,
       image: image,
       block_target: params[:block_target],
       old_image_id: params[:old_image_id],
       gallery_object: params[:gallery_object]
     })}
  end

  # edit_video
  def update(
        %{action: :update_edit_video, video: video},
        %{assigns: %{edit_video: edit_video}} = socket
      ) do
    {:ok, select_drawer_asset(socket, :video, edit_video, video)}
  end

  def update(
        %{action: :update_edit_video, edit_video: %{video: nil} = edit_video},
        socket
      ) do
    video_changeset = change(%Brando.Videos.Video{})

    {:ok,
     socket
     |> assign(:edit_video, edit_video)
     |> assign(:editing_video?, true)
     |> assign(:video_changeset, video_changeset)
     |> assign_drawer_recovery_state()}
  end

  def update(%{action: :update_edit_video, edit_video: %{video: video} = edit_video}, socket) do
    video_changeset = change(video)

    {:ok,
     socket
     |> assign(:edit_video, edit_video)
     |> assign(:editing_video?, true)
     |> assign(:video_changeset, video_changeset)
     |> assign_drawer_recovery_state()}
  end

  # Open video drawer with context awareness
  def update(
        %{action: :open_video_drawer, video_context: context, edit_video: edit_video},
        socket
      ) do
    video_changeset =
      if edit_video.video do
        # Apply defaults if this is a new video for :asset context
        video_with_defaults =
          if context == :asset && edit_video.defaults && edit_video.defaults != %{} &&
               is_nil(edit_video.video.id) do
            Map.merge(edit_video.video, edit_video.defaults)
          else
            edit_video.video
          end

        change(video_with_defaults)
      else
        # Create new video with defaults if provided
        new_video =
          if context == :asset && edit_video.defaults && edit_video.defaults != %{} do
            struct(%Brando.Videos.Video{}, edit_video.defaults)
          else
            %Brando.Videos.Video{}
          end

        change(new_video)
      end

    {:ok,
     socket
     |> assign(:video_context, context)
     |> assign(:edit_video, edit_video)
     |> assign(:editing_video?, true)
     |> assign(:video_changeset, video_changeset)
     |> assign_drawer_recovery_state()}
  end

  # Video upload actions - generic, works with any upload strategy
  def update(
        %{
          action: :get_video_upload_url,
          upload_request: %{
            "request_ref" => request_ref,
            "filename" => filename,
            "size" => size,
            "mime_type" => mime_type
          }
        },
        socket
      ) do
    edit_video = socket.assigns.edit_video

    # A locked field's drawer starts no upload, so the provider gets no file
    # the field won't take
    config_target =
      if edit_asset_locked?(socket, edit_video), do: :locked, else: video_config_target(edit_video, socket.assigns.schema)

    case config_target do
      :locked ->
        {:ok,
         push_event(socket, "video_upload_url_error", %{
           error: gettext("This field is locked"),
           filename: filename,
           request_ref: request_ref
         })}

      nil ->
        Logger.error("Failed to build video config target for #{inspect(edit_video[:field])}")

        {:ok,
         push_event(socket, "video_upload_url_error", %{
           error: gettext("Invalid video upload target"),
           filename: filename,
           request_ref: request_ref
         })}

      config_target ->
        start_provider_video_upload(socket, config_target, %{
          filename: filename,
          size: size,
          mime_type: mime_type,
          request_ref: request_ref
        })
    end
  end

  def update(%{action: :get_video_upload_url, upload_request: params}, socket) do
    {:ok,
     push_event(socket, "video_upload_url_error", %{
       error: "Invalid video upload request",
       filename: Map.get(params, "filename", ""),
       request_ref: Map.get(params, "request_ref", "")
     })}
  end

  # Video uploaded, webhook will update status. Only the upload this user
  # started here (`ProviderVideoUpload.complete/3`), and it goes to the
  # field whose drawer it started in (`remember_video_upload/3`), not to the
  # drawer open now.
  def update(%{action: :video_upload_complete, upload: params}, socket) do
    {target, socket} = pop_video_upload(socket, params["request_ref"])

    case ProviderVideoUpload.complete(ProviderVideoUpload.actor(socket), params, [:thumbnail]) do
      {:ok, video} ->
        {:ok, deliver_uploaded_video(socket, target, video)}

      # Cloudflare and Vimeo record that the file arrived; a refusal leaves
      # the video in the library and is reported, as the picker does.
      {:error, reason} ->
        send(self(), {:toast, Brando.Uploads.video_upload_error_message(reason)})
        {:ok, socket}

      :error ->
        {:ok, socket}
    end
  end

  def update(
        %{action: :video_upload_progress, video_id: _video_id, percentage: percentage},
        socket
      ) do
    # Update processing indicator
    {:ok, assign(socket, :processing, percentage)}
  end

  def update(%{action: :video_upload_error, error: error} = assigns, socket) do
    require Logger
    Logger.error("==> video upload failed for #{inspect(assigns[:filename])}: #{inspect(error)}")

    send(self(), {:toast, gettext("Video upload failed: %{error}", error: error)})

    {:ok, assign(socket, :processing, false)}
  end

  def update(
        %{event: "update_live_preview_block"},
        %{assigns: %{live_preview_cache_key: nil}} = socket
      ) do
    {:ok, socket}
  end

  def update(
        %{event: "update_live_preview_block"},
        %{assigns: %{preview_update: %{} = pending}} = socket
      ) do
    # An incremental edit may have landed after a field supplied its snapshot.
    # Recollect that generation; a still-scheduled batch will read it normally.
    {:ok, Preview.queue(socket, pending.mode, 0)}
  end

  # Notes are numbered and collected across the whole page
  # (`Brando.Villain.Footnotes`), so a block that holds any renders the page.
  def update(%{event: "update_live_preview_block", rendered_html: rendered_html} = params, socket) do
    if Villain.Footnotes.unresolved?(rendered_html),
      do: {:ok, Preview.queue(socket, :live_preview_update, 0)},
      else: send_live_preview_block(params, socket)
  end

  # The root of a block that cannot render on its own (`BlockField`
  # "preview_root"), rendered with the form's entry: a block that does not
  # read the entry keeps an old one. A slot at the root has no block of its
  # own in the page to patch.
  def update(%{event: "render_preview_root", uid: uid, root: root}, %{assigns: %{live_preview_active?: true}} = socket) do
    if root.block.type == :slot do
      {:ok, Preview.queue(socket, :live_preview_update, 0)}
    else
      entry =
        socket.assigns.form.source
        |> Brando.Utils.apply_changes_recursively()
        |> Map.merge(socket.assigns.updated_entry_assocs)

      html = render_preview_root(root, entry, socket.assigns.frontend_edit)
      update(%{event: "update_live_preview_block", rendered_html: html, uid: uid, has_children?: false}, socket)
    end
  end

  def update(%{event: "render_preview_root"}, socket), do: {:ok, socket}

  # A preview page is missing block patches (`LivePreviewChannel`), which the
  # cache does not hold: render the whole page again, and say so in the drawer.
  # While the preview is being recovered after a reconnect, the recovery
  # renders it once the recovered input is in (`maybe_finish_live_preview_recovery/1`).
  def update(%{event: "live_preview_patches_lost"}, %{assigns: %{live_preview_recovery_pending?: true}} = socket),
    do: {:ok, socket}

  def update(
        %{event: "live_preview_patches_lost", key: key},
        %{assigns: %{live_preview_active?: true, live_preview_cache_key: key}} = socket
      ) do
    socket
    |> maybe_full_rerender_live_preview(true)
    |> push_event("b:live_preview_notice", %{})
    |> then(&{:ok, &1})
  end

  def update(%{event: "live_preview_patches_lost"}, socket), do: {:ok, socket}

  def update(%{event: "update_live_preview"}, %{assigns: %{live_preview_active?: true}} = socket) do
    # update entire live preview (when deleting or inserting blocks)
    {:ok, Preview.queue(socket, :live_preview_update, 0)}
  end

  def update(%{event: "reload_live_preview"}, %{assigns: %{live_preview_active?: true}} = socket) do
    # a media association changed — reload the iframe so the host frontend re-mounts
    # the new player (morphdom can't run the frontend's JS boot for new media)
    {:ok, Preview.queue(socket, :live_preview_reload, 0)}
  end

  def update(%{event: "reload_live_preview"}, socket) do
    {:ok, socket}
  end

  def update(%{event: "update_live_preview"}, %{assigns: %{live_preview_active?: false}} = socket) do
    {:ok, socket}
  end

  def update(%{event: "flush_live_preview", token: token}, socket) do
    {:ok, Preview.flush(socket, token, &render_preview_update/3)}
  end

  # `fields` is the list of entry fields the block's module reads, or `:all`
  # when that cannot be determined from the source (datasource blocks, HEEx
  # modules — see `Block.entry_fields_read/2`). Keyed by block_ref so a
  # re-registering block replaces rather than duplicates its entry.
  def update(%{event: "register_block_wanting_entry", block_ref: block_ref} = msg, socket) do
    fields = Map.get(msg, :fields, :all)
    {mod, id} = block_ref

    # `entry_for_blocks` is deliberately not rebuilt on every main-form
    # keystroke. Existing consumers receive the changed field through the
    # targeted fan-out below, but a block mounted after that edit would
    # otherwise start with the stale snapshot from the last structural render.
    # Seed each newly registered consumer once from the current changeset;
    # subsequent edits stay on the cheaper field-delta path.
    current_entry = build_entry_for_blocks(socket.assigns.form.source, socket.assigns.block_map)
    send_update(mod, id: id, event: "replace_entry", entry: current_entry)

    {:ok, update(socket, :blocks_wanting_entry, &Map.put(&1, block_ref, fields))}
  end

  # Asset delivery from the sticky UploadManager for entry schema fields
  # ("Per-source integration" in `.claude/skills/brando-uploads/architecture.md`):
  # set the FK at the field's path and refresh the drawer state. Each clause is
  # commit_entry_field_asset/4 plus its drawer-state assigns.
  #
  # These clauses leave `editing_*?` alone. An upload started *inside* a drawer
  # leaves that drawer open, and `assign_drawer_recovery_state/1` and the save
  # guard gate on exactly these flags: clearing one would drop the drawer's
  # recovery snapshot mid-edit and let a save through while an image is still
  # processing. The `reset_*_field` handlers clear the flag when they close
  # their drawer.
  def update(%{event: "clear_entry_field_asset", field: field, path: path}, socket) do
    if locked_field?(socket, path, field),
      do: {:ok, socket},
      else: clear_entry_field_asset(socket, field, path)
  end

  # An upload into a subform row names the row by its key as well as its
  # index (`row_key` in `Brando.Uploads.AssetIntent`): the rows may have
  # been reordered while it uploaded. It goes to the row where it is now. If
  # the row is gone, the asset stays in the library and the editor is told.
  def update(%{event: "entry_field_upload_complete", row_key: row_key, path: path} = assigns, socket)
      when is_binary(row_key) do
    assigns = Map.delete(assigns, :row_key)

    case keyed_row_path(socket, path, saved_row_key(socket, row_key)) do
      {:ok, path} -> update(%{assigns | path: path}, socket)
      :gone -> {:ok, upload_row_gone(socket, assigns)}
    end
  end

  def update(
        %{event: "entry_field_upload_complete", expected_asset_id: expected, field: field, path: path} = assigns,
        socket
      ) do
    current_id = get_shown(socket.assigns.form.source, path ++ [String.to_existing_atom("#{field}_id")])

    if Brando.Uploads.AssetIntent.current_selection?(expected, current_id) do
      update(Map.delete(assigns, :expected_asset_id), socket)
    else
      {:ok, socket}
    end
  end

  # Processing finished for the image or video an entry field shows
  # (`Input.Image`, `Input.Video`, from `BrandoAdmin.LiveView.Form.ProcessingWatch`),
  # and maybe another editor uploaded it. Not an edit: the field keeps its id,
  # so nothing is marked dirty, owned or shipped. Only the struct the changeset
  # and the entry carry is refreshed, so that the field, a later validate and
  # the live preview all show the processed asset. A nested field's struct
  # comes from its subform; the input keeps showing the copy it was given.
  def update(%{event: "entry_field_asset_processed", field: field, path: [], asset: asset}, socket) do
    relation_key = String.to_existing_atom("#{field}_id")
    changeset = socket.assigns.form.source

    if to_string(get_field(changeset, relation_key)) == to_string(asset.id) do
      {:ok,
       socket
       |> put_form(to_form(put_asset_in_data(changeset, [], field, asset), []))
       |> update_entry_with_relation([field], asset)
       |> refresh_processed_in_preview(field, fn _ -> asset end)}
    else
      {:ok, socket}
    end
  end

  def update(%{event: "entry_field_asset_processed"}, socket), do: {:ok, socket}

  # The same for an image in an entry gallery (`Input.Gallery`): its objects
  # holding the image get the processed copy, in the changeset (stored and
  # unsaved objects alike) and in the entry.
  def update(%{event: "entry_gallery_image_processed", field: key, path: [], image: image}, socket) do
    changeset = socket.assigns.form.source
    refresh = &refresh_gallery_image(&1, image)

    changeset = %{
      changeset
      | data: Map.update!(changeset.data, key, refresh),
        changes:
          if(Map.has_key?(changeset.changes, key),
            do: Map.update!(changeset.changes, key, refresh),
            else: changeset.changes
          )
    }

    entry = socket.assigns.entry

    {:ok,
     socket
     |> put_form(to_form(changeset, []))
     |> assign(:entry, if(entry, do: Map.update!(entry, key, refresh), else: entry))
     |> refresh_processed_in_preview(key, refresh)}
  end

  def update(%{event: "entry_gallery_image_processed"}, socket), do: {:ok, socket}

  def update(
        %{event: "entry_field_upload_complete", asset_type: :file, field: field, path: path, asset: file},
        socket
      ) do
    {:ok, deliver_entry_field_asset(socket, :file, field, path, file)}
  end

  def update(
        %{event: "entry_field_upload_complete", asset_type: :image, field: field, path: path, asset: image},
        socket
      ) do
    {:ok, socket |> follow_new_image(image) |> deliver_entry_field_asset(:image, field, path, image)}
  end

  def update(
        %{event: "entry_field_upload_complete", asset_type: :video, field: field, path: path, asset: video},
        socket
      ) do
    {:ok, deliver_entry_field_asset(socket, :video, field, path, video)}
  end

  # Gallery entry fields: append the delivered image or video to the gallery
  # assoc. A locked gallery takes neither, and its input and the picker are
  # not told of one.
  def update(%{event: "entry_field_upload_complete", asset_type: type, field: key} = params, socket)
      when type in [:gallery, :gallery_video] do
    path = Map.get(params, :path, [])

    cond do
      locked_field?(socket, path, key) -> {:ok, socket}
      type == :gallery -> {:ok, deliver_gallery_image(socket, path, key, params)}
      true -> {:ok, deliver_gallery_video(socket, path, key, params)}
    end
  end

  # Unified handler for updating entry relations.
  # Handles live preview, entry/changeset updates, and validation in one place.
  #
  # Optional params:
  #   update_entry: false       - also update socket.assigns.entry
  #   force_validation: false   - also push b:validate + svelte remounts (implies update_entry)
  #   force_live_preview_update: false - force immediate live preview update
  def update(
        %{event: "update_entry_relation", path: path, updated_relation: updated_relation} = params,
        socket
      ) do
    if refused_relation?(socket, path, updated_relation),
      do: {:ok, socket},
      else: update_entry_relation(socket, path, updated_relation, params)
  end

  # Deprecation wrapper — delegates to the unified event handler
  def update(%{action: :update_entry_relation} = params, socket) do
    IO.warn("send_update with action: :update_entry_relation is deprecated, use event: \"update_entry_relation\"")

    params
    |> Map.delete(:action)
    |> Map.put(:event, "update_entry_relation")
    |> update(socket)
  end

  # A revision loaded as a working copy (the revisions drawer): the form
  # stays on the entry as it is saved now and takes the revision as unsaved
  # changes, its fields here and its blocks in each block field, so Save
  # writes them. Both leave the entry's edit session for one of the copy's own
  # while it is shown (`SharedText.open_copy/2`).
  #
  # Until it is saved, its recovery copies say which revision it is
  # (`:working_copy`), so one restored after a reload is again a working
  # copy of it (`apply_restored_changeset/5`).
  def update(%{action: :load_working_copy, revision_entry: revision_entry} = message, socket) do
    %{schema: schema, entry: entry, current_user: current_user, form_blueprint: blueprint} = socket.assigns
    block_assocs = Enum.map(blueprint.blocks, &:"entry_#{&1.name}")
    params = revision_entry |> Brando.Revisions.restore_params(entry, current_user, blueprint) |> Map.drop(block_assocs)

    changeset =
      entry
      |> schema.changeset(params, current_user)
      |> Map.put(:action, :validate)

    for %{name: field} <- blueprint.blocks do
      send_update(BlockField,
        id: "#{socket.assigns.id}-blocks-#{field}",
        event: "load_working_copy",
        entry_blocks: Map.get(revision_entry, :"entry_#{field}", [])
      )
    end

    socket
    |> assign(:working_copy, Map.get(message, :revision))
    |> SharedText.open_copy()
    |> join_text()
    |> reset_locked_values()
    |> put_locked_values(changeset)
    # All that differs from the stored entry is the copy's, also what the form
    # had already
    |> put_form(to_form(schema.changeset(entry, %{}, current_user), []))
    |> put_local_form(to_form(changeset, []), :restore)
    |> own_locked_server_assets(Map.keys(changeset.changes))
    |> rebuild_preview_relations()
    |> assign_entry_for_blocks()
    |> reset_block_entries()
    |> clear_blocks_root_changesets()
    |> force_svelte_remounts(:all)
    |> Drafts.dirty()
    |> then(&{:ok, &1})
  end

  def update(%{action: :update_entry_hard_reset, updated_entry: updated_entry}, socket) do
    send_update_after(__MODULE__, [id: socket.assigns.id, event: "set_block_map"], block_map_ms(1000))
    send(self(), {:progress_popup, "Setting new block map..."})

    # The block fields are mounted again from `updated_entry`, in the entry's
    # edit session.
    socket
    |> SharedText.leave_blocks()
    |> SharedText.show_entry()
    |> assign_read_entry(updated_entry)
    |> assign_refreshed_form()
    |> join_text()
    |> remount_block_fields()
    |> assign_entry_for_blocks()
    |> clear_blocks_root_changesets()
    |> force_svelte_remounts(:all)
    |> then(&{:ok, &1})
  end

  def update(%{action: :update_entry, updated_entry: updated_entry}, socket) do
    %{schema: schema, current_user: current_user} = socket.assigns
    new_changeset = schema.changeset(updated_entry, %{}, current_user)

    send_update_after(__MODULE__, [id: socket.assigns.id, event: "set_block_map"], block_map_ms(500))

    {:ok,
     socket
     |> assign_read_entry(updated_entry)
     |> then(&put_form(&1, to_form(put_row_lists(&1, new_changeset), [])))
     |> rebuild_preview_relations()
     |> clear_owned_assets()
     |> reset_locked_values()
     |> remount_block_fields()
     |> force_svelte_remounts(:all)}
  end

  def update(
        %{updated_entry: updated_entry},
        %{assigns: %{schema: schema, current_user: current_user}} = socket
      ) do
    raise "DEPRECATE form.ex:updated_entry —— use action: :update_entry instead"
    new_changeset = schema.changeset(updated_entry, %{}, current_user)

    {:ok,
     socket
     |> put_form(to_form(new_changeset, []))
     |> force_svelte_remounts()}
  end

  # A block field read its rows again because someone else wrote them (the
  # edit session moved onto them, see `Brando.EditSession`). The entry this
  # form saves from follows, so the save matches the rows by id instead of
  # replacing rows that no longer exist.
  #
  # A save that has collected its blocks but not written them yet collected
  # them from the old rows: written against the new ones, it would delete
  # whatever the other write added (`recollect_blocks/2`).
  def update(%{event: "entry_blocks_reloaded", block_field: field, entry_blocks: entry_blocks}, socket) do
    socket = recollect_blocks(socket, field)

    assoc = :"entry_#{field}"
    form = socket.assigns.form
    changeset = %{form.source | data: Map.put(form.source.data, assoc, entry_blocks)}

    block_map =
      Enum.map(socket.assigns.block_map, fn
        {^field, module, _blocks, opts} -> {field, module, entry_blocks, opts}
        other -> other
      end)

    {:ok,
     socket
     |> assign(:entry, socket.assigns.entry && Map.put(socket.assigns.entry, assoc, entry_blocks))
     |> assign(:block_map, block_map)
     |> put_form(to_form(changeset, []))
     |> Drafts.saved_elsewhere()}
  end

  def update(%{event: "set_block_map"}, socket) do
    {:ok,
     socket
     |> assign_block_map()
     |> assign_entry_for_blocks()}
  end

  # Replies from a cancelled reviewed save must not finish a new save,
  # even if this tab has already taken editing back.
  def update(%{tag: {:save, id}} = message, %{assigns: %{review_guard: {%{id: id}, _}}} = socket),
    do: update(%{message | tag: :save}, socket)

  def update(%{tag: {:save, _}}, socket), do: {:ok, socket}

  def update(%{event: "provide_root_blocks", tag: {:impact, ref}, block_field: field, root_changesets: roots}, socket) do
    rows = for {_, cs} <- roots, cs, do: Brando.Utils.set_action(cs)
    {:ok, impact_part(socket, ref, {:block, field}, rows)}
  end

  def update(
        %{event: "provide_transformer_data", tag: {:impact, ref}, transformer_field: field, transformer_data: data},
        socket
      ) do
    {:ok, impact_part(socket, ref, {:transformer, field}, data)}
  end

  def update(
        %{action: :accept_review, id: _, request_id: id, mode: mode, baseline: baseline},
        %{assigns: %{impact_review: %{id: id} = review, tab_editing?: true, processing: false}} = socket
      ) do
    socket = assign(socket, impact_review: nil)
    guard = {review, baseline}

    case mode do
      "push_submit" ->
        token = System.unique_integer([:positive])

        {:ok,
         socket
         |> assign(save_token: token, review_guard: guard)
         |> push_event("b:submit", %{token: token, collect: true})}

      "store_revision" ->
        {:ok, collect_impact(socket, {:store, guard})}
    end
  end

  def update(%{action: :accept_review}, socket), do: {:ok, socket}

  def update(
        %{event: "provide_root_blocks", tag: {:preview, action, ref}, block_field: field, root_changesets: roots},
        socket
      ) do
    {:ok, preview_part(socket, action, ref, field, roots)}
  end

  # got all root changesets for the block field
  def update(
        %{event: "provide_root_blocks", tag: {:preview_update, token}, block_field: field, root_changesets: roots},
        socket
      ) do
    {:ok, Preview.receive_blocks(socket, token, field, roots, &render_preview_update/3)}
  end

  def update(
        %{event: "provide_root_blocks", tag: {:ai_context, token}, block_field: field, root_changesets: roots},
        socket
      ) do
    {:ok, receive_ai_blocks(socket, token, field, roots)}
  end

  def update(%{event: "ai_blocks_unanswered", token: token}, socket) do
    {:ok, give_up_ai_request(socket, token)}
  end

  def update(
        %{
          event: "provide_root_blocks",
          root_changesets: root_changesets,
          block_field: block_field,
          tag: tag
        } = message,
        socket
      ) do
    block_changesets = socket.assigns.block_changesets

    list_of_changesets =
      root_changesets
      |> Enum.reduce([], fn
        {_key, nil}, acc -> acc
        {_key, cs}, acc -> [Brando.Utils.set_action(cs) | acc]
      end)
      |> Enum.reverse()

    updated_block_changesets = Map.put(block_changesets, block_field, list_of_changesets)

    {:ok,
     socket
     |> assign(:block_changesets, updated_block_changesets)
     |> update(:collected_blocks, &Map.put(&1, block_field, message[:collected]))
     |> event_tag_received(tag)}
  end

  # got transformer data from a Transformer component
  def update(
        %{
          event: "provide_transformer_data",
          transformer_field: field,
          transformer_data: data,
          tag: tag
        },
        socket
      ) do
    updated = Map.put(socket.assigns.transformer_changesets, field, data)

    {:ok,
     socket
     |> assign(:transformer_changesets, updated)
     |> event_tag_received(tag)}
  end

  def update(%{action: :collect_entry, tag: {:impact, ref}}, socket),
    do: {:ok, impact_part(socket, ref, nil, [])}

  def update(%{action: :collect_entry, tag: {:preview, action, ref}}, socket),
    do: {:ok, preview_part(socket, action, ref, nil, [])}

  # A subform's add, insert, remove or reorder, applied to this form's own
  # changeset — always the latest — rather than to the copy the subform last
  # rendered with. Two quick adds both land. See `SubformHelpers.apply_op/2`.
  #
  # Whatever a change in the form does besides, this does too, without asking
  # the browser for its fields (which could be a row behind): the other
  # editors get the rows at the click (a button sends no blur), the blocks
  # that read it get its rows, and the live preview and the website editor
  # follow it.
  def update(%{action: :update_entries, field: field, op: op} = message, socket) do
    changeset = socket.assigns.form.source
    # A multi-select in a row applying another editor's picks
    # (`multi_select_changed`) changes the list for them, not for this editor.
    remote? = message[:remote] == true
    row_list? = EntryRows.field?(socket, field)

    case SubformHelpers.apply_relation_op(changeset, field, op) do
      :stale ->
        {:ok, socket}

      # The edit session has their picks in an embedded row already
      _ when remote? and row_list? ->
        {:ok, socket}

      entries when row_list? ->
        updated = to_form(SubformHelpers.put_entries(changeset, field, entries), [])
        socket = socket |> put_local_form(updated, :edit, replaced_row(op, message[:base])) |> Drafts.dirty()
        FrontendEditor.field_changed(socket)
        {:ok, socket}

      entries ->
        put = if remote?, do: &put_received_form/2, else: &put_local_form/2
        updated = SubformHelpers.put_entries(changeset, field, entries)

        # Until the browser shows this, a change it sends lists the rows as
        # they were (`PendingRows`).
        pending =
          PendingRows.record(
            pending_rows(socket),
            field,
            SubformHelpers.row_keys(changeset, field),
            SubformHelpers.row_keys(updated, field)
          )

        socket =
          socket
          |> assign(:pending_rows, pending)
          |> put.(to_form(updated, []))
          |> Drafts.dirty()
          |> broadcast_dirty_fields()
          |> send_updated_entry_field_to_blocks(
            [Access.key(field)],
            updated |> apply_changes() |> Map.get(field),
            to_string(field)
          )
          |> tap(&FrontendEditor.field_changed/1)
          |> maybe_invalidate_live_preview_assign([field])
          |> maybe_rerender_live_preview_for([to_string(field)])
          |> Preview.queue(:live_preview_update, 0)

        {:ok, if(remote?, do: socket, else: ship_all_field_changes(socket))}
    end
  end

  def update(
        %{action: :update_changeset, changeset: updated_changeset, force_validation: true},
        socket
      ) do
    {:ok,
     socket
     |> put_local_form(to_form(updated_changeset, []), :action)
     |> Drafts.dirty()
     |> push_event("b:validate", %{})
     |> force_svelte_remounts()}
  end

  # Appends a row to an `embeds_many` field, as if the editor had pressed its
  # add button: unsaved, every other unsaved change kept, and saved with the
  # form. For views that offer a row from outside the form, like the SEO
  # view's "Redirect" on a 404. `focus` names the new row's field to scroll to
  # and focus.
  def update(%{event: "append_embed", field: field, attrs: attrs} = params, socket) do
    changeset = socket.assigns.form.source
    %Ecto.Embedded{cardinality: :many, related: module} = changeset.data.__struct__.__schema__(:embed, field)

    row =
      module
      |> struct()
      |> Changeset.change(attrs)
      |> Map.put(:action, :insert)
      |> SubformHelpers.new_row()

    rows = Changeset.get_embed(changeset, field) ++ [row]
    form = to_form(Changeset.put_embed(changeset, field, rows), [])
    socket = socket |> put_local_form(form) |> Drafts.dirty()

    case params[:focus] do
      nil ->
        {:ok, socket}

      focus ->
        index =
          Enum.find_index(
            SubformHelpers.row_keys(socket.assigns.form.source, field),
            &(&1 == SubformHelpers.row_key(row))
          )

        name = "#{form.name}[#{field}][#{index}][#{focus}]"
        {:ok, push_event(socket, "b:scroll_to", %{selector: ~s([name="#{name}"]), focus: true})}
    end
  end

  # A picker may still hold the form from before a validation. Apply
  # only the picks, whether local or from another editor.
  def update(%{action: :update_changeset} = message, socket) do
    updated =
      case message[:selection] do
        {field, entries} -> SubformHelpers.put_entries(socket.assigns.form.source, field, entries)
        nil -> Map.fetch!(message, :changeset)
      end

    put = if message[:remote], do: &put_received_form/2, else: &put_local_form(&1, &2, :action)
    {:ok, socket |> put.(to_form(updated, [])) |> Drafts.dirty()}
  end

  # Gallery picker writes. The gallery components hand back a replacement
  # gallery — `%{config_target:, gallery_objects:}` — and the PATH it lives at,
  # rather than a rebuilt entry changeset.
  #
  # They cannot build one: the changeset they hold belongs to whatever schema
  # OWNS the gallery, which for a nested gallery is not the entry. Sent through
  # `:update_changeset` it would address `"<nested singular>_form"`, a component
  # that does not exist, or replace the entry changeset with a subrecord's. This
  # mirrors how uploads deliver (`append_gallery_object/5`).
  def update(%{action: :put_gallery, path: path, key: key, gallery: new_gallery}, socket) do
    {:ok,
     socket
     |> put_gallery_at(path, key, new_gallery)
     |> push_event("b:validate", %{})
     |> force_svelte_remounts()}
  end

  def update(
        %{updated_gallery_image: %{path: path} = updated_gallery_image, key: key},
        %{assigns: %{changeset: changeset}} = socket
      ) do
    images =
      changeset
      |> get_field(key)
      |> Enum.map(fn
        %{path: ^path} -> updated_gallery_image
        img -> img
      end)

    updated_changeset = put_change(changeset, key, images)

    {:ok,
     socket
     |> put_form(to_form(updated_changeset, []))
     |> assign(:processing, false)}
  end

  def update(
        %{action: :refresh_entry},
        %{
          assigns: %{
            schema: schema,
            entry_id: entry_id,
            singular: singular,
            context: context,
            form_blueprint: form_blueprint
          }
        } = socket
      ) do
    query_params =
      entry_id
      |> maybe_query(form_blueprint)
      |> add_preloads(schema, form_blueprint)
      |> Map.put(:with_deleted, true)

    socket = EntryRows.read_at(socket)
    updated_entry = apply(context, :"get_#{singular}!", [query_params])

    # A settings screen can have moved on to another language's entry, which
    # has an edit session and recovery copies of its own.
    moved? = socket.assigns.entry.id != updated_entry.id
    socket = socket |> assign_read_entry(updated_entry) |> assign_refreshed_form()
    socket = if moved?, do: assign(socket, :draft, nil), else: socket

    {:ok, socket |> announce_join() |> force_svelte_remounts(:all)}
  end

  # only used for allowing global sets to add "select" options.
  def update(%{action: :add_select_var_option, var_key: var_key}, socket) do
    changeset = socket.assigns.form.source
    globals = get_field(changeset, :globals) || []

    updated_globals =
      Enum.reduce(globals, [], fn
        %{key: ^var_key} = var, acc ->
          acc ++
            [
              put_in(
                var,
                [Access.key(:options)],
                (var.options || []) ++
                  [%Brando.Content.Var.Option{label: "label", value: "option"}]
              )
            ]

        var, acc ->
          acc ++ [var]
      end)

    updated_changeset = put_change(changeset, :globals, updated_globals)
    updated_form = to_form(updated_changeset, [])

    {:ok, put_local_form(socket, updated_form)}
  end

  def update(%{action: :notes_count, count: count}, socket) do
    {:ok, assign(socket, :notes_open_count, count)}
  end

  # A heavy entry loaded with a custom query: its fields went out with the
  # previous render, so they are on screen while the block tree renders.
  def update(%{action: :render_blocks}, socket) do
    {:ok, socket |> assign(:blocks_ready?, true) |> Preview.resume()}
  end

  # `run_load/3` on a sandboxed E2E server: the load runs here, in the
  # LiveView, after the render that went out before it.
  def update(%{action: :run_load, key: key, load: load}, socket) do
    {:noreply, socket} = handle_async(key, {:ok, load.()}, socket)
    {:ok, socket}
  end

  # Translate with AI (`Form.TranslationFill`): a batch of the run is done.
  def update(%{action: :translation_fill_progress, run: run, step: step}, socket),
    do: {:ok, TranslationFill.progress(socket, run, step)}

  def update(%{action: :finish_translation_fill, run: run, reply: reply}, socket) do
    {socket, writes} = TranslationFill.finish(socket, run, reply)
    {:ok, write_translation_fill(socket, writes)}
  end

  # A BlockField's block texts as they are when a run starts, and one that
  # did not answer with them.
  def update(%{event: "translation_fill_read", run: run, field: field, texts: texts}, socket),
    do: {:ok, TranslationFill.block_texts_read(socket, run, field, texts)}

  def update(%{action: :translation_fill_unanswered, run: run}, socket),
    do: {:ok, TranslationFill.unanswered(socket, run)}

  # A BlockField filled the block texts of a run, or kept the editor's.
  def update(%{event: "translation_filled", run: run, filled: filled, kept: kept}, socket),
    do: {:ok, TranslationFill.blocks_filled(socket, run, filled, kept)}

  # The listing's "Create and translate": the translation opened with
  # `?translate=ai` (`LiveView.Form.Hooks`). The run starts once the form
  # holds the pending version and its blocks, as a click would start it.
  def update(%{event: "translate_with_ai_on_open"} = message, socket) do
    tries = Map.get(message, :tries, 0)

    cond do
      tries > 100 ->
        {:ok, socket}

      socket.assigns.entry_loading? or not socket.assigns.blocks_ready? or Translation.apply?(socket.assigns) or
          socket.assigns[:translation] == nil ->
        send_update_after(__MODULE__, [id: socket.assigns.id, event: "translate_with_ai_on_open", tries: tries + 1], 100)
        {:ok, socket}

      true ->
        {:ok, TranslationFill.start(socket, :all)}
    end
  end

  # The form decides which pending version it holds (`Translation.decide/2`):
  # at mount, at a reconnect, after its own save. The block fields have
  # joined the edit session by then, which holds the version their blocks
  # are built on.
  def update(%{action: :apply_translation}, socket) do
    cond do
      not Translation.apply?(socket.assigns) ->
        {:ok, socket}

      not socket.assigns.blocks_ready? or socket.assigns.entry_loading? ->
        send_update_after(__MODULE__, [id: socket.assigns.id, action: :apply_translation], 100)
        {:ok, socket}

      true ->
        {how, socket} = Translation.decide(socket, translation_session(socket))
        {:ok, load_translation(socket, how, :opening)}
    end
  end

  # Another form in the entry moved the edit session's pending version
  # (`Brando.EditSession.take_version/3`, routed by the LiveView's hooks).
  # A form left behind catches up by itself when this editor has no unsaved
  # changes in the entry's own fields (`maybe_catch_up/1`); otherwise the
  # editor does, with the translation panel's button
  # (`"load_session_version"`).
  def update(%{event: "session_version", version: version, origin: origin}, socket) do
    if origin == self(),
      do: {:ok, socket},
      else: {:ok, socket |> Translation.session_moved(version) |> maybe_catch_up()}
  end

  # The edit session died and the block fields joined a new one: it learns
  # the version this form holds, unless another form told it first. A form
  # behind the session holds a version its blocks are past: it tells nothing.
  def update(%{event: "edit_session_rejoined"}, socket) do
    with %{decided?: true, behind?: false, applied_version_id: held} <- socket.assigns[:translation],
         %{} = session <- translation_session(socket),
         {:keep, version} <- Brando.EditSession.take_version(session, held, adopt: true) do
      {:ok, Translation.session_moved(socket, version)}
    else
      _ -> {:ok, socket}
    end
  end

  def update(assigns, socket) do
    form_name = assigns[:name] || :default

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:entry_id, fn -> nil end)
      |> assign_new(:singular, fn -> assigns.schema.__naming__().singular end)
      |> assign_sync_fields()
      |> assign_new(:context, fn -> assigns.schema.__modules__().context end)
      |> assign_new(:form_blueprint, fn ->
        case assigns.schema.__form__(form_name) do
          nil ->
            raise Brando.Exception.BlueprintError,
              message: "Missing `#{form_name}` form declaration for `#{inspect(assigns.schema)}`"

          form ->
            form
        end
      end)
      |> assign_new(:row_lists, fn %{schema: schema, form_blueprint: blueprint} ->
        Rows.Grants.lists(schema, blueprint)
      end)
      # The entry layout heads the form with the entry's own title (see
      # `EntryHeader`); a `<:header>` slot is no longer shown, but older
      # LiveViews may still pass one.
      |> assign_new(:header, fn -> nil end)
      |> assign_new(:layout, fn -> :entry end)
      |> assign_settings_save_target()
      |> assign_header()
      |> assign_new(:instructions, fn -> [] end)
      |> assign_new(:video_context, fn -> :asset end)
      |> assign_new(:frontend_edit, fn -> nil end)
      |> assign_new(:frontend_status, fn -> %{} end)
      |> FrontendEditor.init()

    update_entry(socket)
  end

  defp update_entry(socket) do
    cond do
      # The entry or its blocks are still loading and the parent re-rendered
      # (presence etc.): the new props are assigned above, and the rest of the
      # pipeline runs when the load lands.
      socket.assigns.entry_loading? or not socket.assigns.blocks_ready? ->
        {:ok, socket}

      socket.assigns.initial_update && socket.assigns.entry_id ->
        {:ok, open_entry(socket)}

      socket.assigns.initial_update ->
        {:ok, socket |> SharedText.new_creation() |> assign_entry() |> finish_form_update() |> join_text()}

      true ->
        {:ok, socket |> assign_entry() |> finish_form_update()}
    end
  end

  # A tab that came to edit goes on with what the other one handed over
  defp tab_access_copies(socket, message, changed?) do
    cond do
      Map.has_key?(message, :handover) ->
        socket
        |> take_handed_copy(message.handover)
        |> take_typing((message.handover || %{})[:inputs] || [])
        |> Drafts.refresh()

      Map.has_key?(message, :late_handover) ->
        inputs = (message.late_handover || %{})[:inputs] || []
        socket |> take_typing(inputs) |> Drafts.refresh()

      changed? ->
        # the recovery state shows or hides the drafts on offer
        Drafts.put_draft(socket, socket.assigns.draft)

      true ->
        socket
    end
  end

  # A settings screen (`layout={:settings}`) is a singleton: its Save stays on
  # the screen instead of closing back to a listing.
  defp assign_settings_save_target(%{assigns: %{initial_update: true, layout: :settings}} = socket),
    do: assign(socket, :save_redirect_target, :self)

  defp assign_settings_save_target(socket), do: socket

  defp requested_save_mode(socket, params) do
    cond do
      params["mode"] == "minor" and Translation.source?(socket.assigns.translation) -> :minor
      params["mode"] == "new" and can_create_new?(socket.assigns.schema) -> :new
      params["stay"] == true -> :stay
      true -> :default
    end
  end

  # A reviewed write and the menu choices override the destination for
  # this save only. An ordinary submit keeps the form's own destination.
  defp save_target(%{assigns: %{review_guard: {_, _}}}), do: :self
  defp save_target(%{assigns: %{save_mode: :new}}), do: :new
  defp save_target(%{assigns: %{save_mode: mode}}) when mode in [:stay, :minor], do: :self
  defp save_target(socket), do: socket.assigns.save_redirect_target

  defp keep_open_after_edit(%{assigns: %{save_mode: mode, save_token: token}} = socket)
       when is_integer(token) and mode in [:default, :new],
       do: assign(socket, :save_mode, :stay)

  defp keep_open_after_edit(socket), do: socket

  defp default_save_target(%{assigns: %{layout: :settings}}), do: :self
  defp default_save_target(socket), do: FrontendEditor.save_target(socket)

  # The tail of the update pipeline — expects :entry to be assigned. Runs
  # for create forms and subsequent parent updates, and when an existing
  # entry has loaded (`open_entry/1`). A heavy entry runs the first half
  # before its blocks are loaded and the second once they are.
  defp finish_form_update(socket) do
    socket
    |> finish_form_fields()
    |> finish_form_blocks()
  end

  @decorate span("brando.form.finish_fields",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry_id]
            )
  defp finish_form_fields(socket) do
    socket
    |> assign_addon_statuses()
    |> assign_default_params()
    |> extract_tab_names()
    |> assign_form()
    |> maybe_assign_uploads()
    |> assign(:initial_update, false)
  end

  # Everything that reads the entry's blocks.
  @decorate span("brando.form.finish_blocks",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry_id]
            )
  defp finish_form_blocks(socket) do
    socket
    |> maybe_assign_block_map()
    |> maybe_assign_entry_for_blocks()
    |> Translation.assign_state()
    |> TranslationFill.refresh()
    |> FrontendEditor.unless_frontend(&schedule_translation_apply/1)
  end

  # A synchronized translation opens with its pending version in the form.
  # Applied once the block fields exist, as a recovery copy is.
  defp schedule_translation_apply(socket) do
    if connected?(socket) and Translation.apply?(socket.assigns),
      do: queue_translation_apply(id: socket.assigns.id, action: :apply_translation)

    socket
  end

  # A reconnect test can deliver this update after replaying the forms,
  # without racing the timer or blocking the LiveView that handles the replay.
  if Application.compile_env(:brando, :form_load_gate?, false) do
    defp queue_translation_apply(assigns) do
      case Brando.config(:translation_apply_gate) do
        nil -> send_update_after(__MODULE__, assigns, 100)
        test -> send(test, {:translation_apply, self(), assigns})
      end
    end
  else
    defp queue_translation_apply(assigns), do: send_update_after(__MODULE__, assigns, 100)
  end

  # After a save the form reloads the entry; its translation state and any
  # newer pending version are loaded again.
  defp refresh_translation(socket, stale?) do
    socket
    |> assign(:translation, nil)
    |> Translation.assign_state()
    |> then(fn
      %{assigns: %{translation: %{} = state}} = socket -> assign(socket, :translation, %{state | stale?: stale?})
      socket -> socket
    end)
    |> Translation.after_save()
    |> TranslationFill.refresh(saved: true)
    |> schedule_translation_apply()
  end

  # The version the form holds is loaded: into the entry fields, and with
  # `:load` into the block fields too. With `:keep` the block fields hold it
  # already, from the edit session. A version without changes is only
  # marked held, its work listed.
  #
  # A version kept from the session that was computed before the translation
  # was last saved (a write from the listing or a proposal since) is not
  # loaded into the entry's fields: its copy of the translation's own values
  # is older than what is saved, and saving it would take that write back.
  # The form shows the fields as saved; the blocks are the session's.
  #
  # The values the form holds from other editors' typing stay
  # (`keep_received/3`): they are theirs, not this editor's to ship. An
  # event the browser sent before the loaded values reached it carries the
  # older ones, which do not take them back: the fields it has inputs for
  # are recorded as the fill's are (`replace_loaded_values/4`,
  # `redraw_relations/4`). A field without an input is not: the browser
  # never sends it, and the save keeps it as saved.
  #
  # The replaced values are recorded for a form that catches up, whose
  # browser may have sent an event before the load reached it. A form that
  # opens has sent nothing but what a reconnect replays, which is the
  # editor's own typing: recorded as replaced, it would show in the browser
  # and never be saved.
  defp load_translation(socket, how, moment) do
    if socket.assigns.translation.applied_version_id && Translation.changes?(socket.assigns) &&
         not kept_from_older_save?(socket, how) do
      received = Map.take(synced_values(socket), received_fields(socket))

      case Translation.restore_changeset(socket) do
        {:ok, changeset, socket} ->
          socket = socket |> reset_locked_values() |> put_locked_values(changeset)
          changeset = keep_received(socket, changeset, received)
          previous = socket.assigns.form.source

          socket = EntryRows.open_with(socket, changeset, "v#{socket.assigns.translation.applied_version_id}")
          inputs = socket.assigns.form_blueprint |> Drafts.input_names() |> MapSet.new()
          shown? = &MapSet.member?(inputs, Atom.to_string(&1))
          recorded? = recorded(moment, shown?)

          socket
          |> apply_restored_changeset(changeset, :translation, nil, blocks: how == :load)
          |> replace_loaded_values(previous, changeset, recorded?)
          |> redraw_relations(previous, changeset, Enum.filter(relation_fields(socket), shown?))

        :error ->
          send(self(), {:toast, gettext("The changes from the source could not be loaded into the form.")})
          Translation.undecide(socket, translation_session(socket), how)
      end
    else
      socket
    end
  end

  # The form takes the edit session's version in place, as a reload would:
  # the entry's fields as saved, read again, without this editor's unsaved
  # changes to them (`discard_entry_edits/1`), then the version decided
  # again and loaded (`{:keep, version}`, as a form that joins). The block
  # fields hold the session's blocks already, this editor's edits with them.
  # Not while the editor is in an entry field: what they type there may not
  # have reached the form yet (a rich text commits after a pause), and the
  # load would replace it. Leaving the field asks again (`"blur"`).
  defp maybe_catch_up(socket) do
    if Translation.behind?(socket.assigns) and is_nil(socket.assigns[:focused_field]) and own_entry_edits(socket) == [],
      do: catch_up_translation(socket),
      else: socket
  end

  #
  # Not while the form saves, nor while a revision's working copy holds it:
  # the copy is in a session of its own (`take_saved_entry/1` waits for the
  # same).
  defp catch_up_translation(%{assigns: %{processing: true}} = socket), do: socket
  defp catch_up_translation(%{assigns: %{working_copy: revision}} = socket) when not is_nil(revision), do: socket

  defp catch_up_translation(socket) do
    case discard_entry_edits(socket) do
      {:ok, socket} ->
        {how, socket} = Translation.catch_up(socket, translation_session(socket))
        if how == :none, do: socket, else: load_translation(socket, how, :catching_up)

      :error ->
        socket
    end
  end

  defp recorded(:catching_up, shown?), do: shown?
  defp recorded(_moment, _shown?), do: &never/1

  defp never(_field), do: false

  defp replace_loaded_values(socket, previous, changeset, shown?) do
    replaced =
      socket
      |> changed_fields(previous, changeset)
      |> Enum.filter(shown?)
      |> Enum.reduce(replaced_values(socket), &replace_value(&2, previous, changeset, &1))

    assign(socket, :replaced_values, replaced)
  end

  # Values received from other editors go on the loaded changeset as
  # received, so the load changes nothing in those fields: they are neither
  # marked as this editor's (`put_local_form/2`) nor shipped back. A field
  # this editor may not change keeps what the version holds.
  defp keep_received(socket, changeset, received) do
    {_fields, belongs_to} = sync_fields(socket)
    locked = locked_keys(socket)
    asset_fk_map = build_asset_fk_map(changeset.data.__struct__)

    for {field, value} <- received, field not in locked, reduce: changeset do
      changeset -> apply_field_change(changeset, %{field: field, value: value, assoc?: field in belongs_to}, asset_fk_map)
    end
  end

  defp kept_from_older_save?(%{assigns: %{schema: schema, entry: entry, translation: translation}}, :keep),
    do: not Brando.Translations.pending_base_current?(schema, entry.id, translation.applied_version_id)

  defp kept_from_older_save?(_socket, _how), do: false

  # The entry's edit session, which holds the pending version: only a form
  # with block fields has one.
  defp translation_session(%{assigns: %{form_blueprint: %{blocks: [_ | _]}, entry: %{id: id} = entry}})
       when not is_nil(id),
       do: Brando.EditSession.ref_for(entry)

  defp translation_session(_socket), do: nil

  # Field texts from Translate with AI, written as one change of the form
  # through its local-change path (`put_written_form/2`), so they reach the
  # other editors and the recovery copy as typed text does. A text the form
  # cannot put where its item points is not filled.
  defp write_translation_fill(socket, []), do: socket

  defp write_translation_fill(socket, writes) do
    {changeset, written, failed} =
      Enum.reduce(writes, {socket.assigns.form.source, [], []}, fn {key, target, text}, {changeset, written, failed} ->
        case TranslationFill.put_field(changeset, target, text) do
          {:ok, changeset} -> {changeset, [key | written], failed}
          :error -> {changeset, written, [key | failed]}
        end
      end)

    rich_fields = for {key, {:field, field}, _text} <- writes, key in written, do: field
    subforms = for {key, {:row, subform, _key, _field}, _text} <- writes, key in written, uniq: true, do: subform
    relations = Enum.filter(relation_fields(socket), &(Atom.to_string(&1) in subforms))
    previous = socket.assigns.form.source

    socket
    |> ship_all_field_changes()
    |> put_written_form(to_form(changeset, []))
    |> replace_written_values(previous, changeset)
    |> redraw_relations(previous, changeset, relations)
    |> force_svelte_remounts(rich_fields)
    |> TranslationFill.fields_written(written, failed)
  end

  # The browser shows the fields' old values until the written ones reach
  # it: a `validate` sent meanwhile carries them, and the written values are
  # kept over them (`drop_echoes/4`), as for another editor's change. A
  # has_many's rows are kept the way another editor's save keeps them: the
  # form revision moves (`redraw_relations/4`), and an event from the form
  # before it leaves the relation as the form has it (`stale_relations/2`).
  defp replace_written_values(socket, previous, changeset) do
    replaced =
      socket
      |> changed_fields(previous, changeset)
      |> Enum.reduce(replaced_values(socket), &replace_value(&2, previous, changeset, &1))

    assign(socket, :replaced_values, replaced)
  end

  # Opening an existing entry. The entry is read before the form's first
  # render, so its heading, tabs and fields arrive real rather than as a
  # skeleton, and LiveView keeps the page the user came from on screen until
  # then (a listing marks the row they clicked: `openingRow.js`). Its blocks
  # decide the rest:
  #
  #   * at most `@light_block_limit` (every level counted) load and render in
  #     the same step, so a light entry goes straight to the complete form;
  #   * more, and the form renders without them: read-only, block outlines
  #     where they go, "Loading N blocks" in the toolbar. The blocks follow
  #     (`run_load/3`); Save and recovery copies wait for them.
  #
  # A blueprint with its own form query loads in one piece, so a heavy one
  # shows the full skeleton (`EntrySkeleton.form/1`) until it has.
  #
  # The limit, measured from the Pages listing on the flat bench entries
  # (`e2e/priv/repo/e2e_seeds_large.exs`, with 10, 20 and 30 built the same
  # way), from the click:
  #
  #   blocks                      5     10     20     30     40
  #   in one step                112    154    221    288    367 ms
  #     at 4x CPU                390    472    757  1 030  1 338 ms
  #   fields first: the fields    59     67     69     70     58 ms
  #     at 4x CPU                211    210    215    208    236 ms
  #   fields first: the blocks   114    140    178    239    280 ms
  #     at 4x CPU                415    521    673    828  1 078 ms
  #
  # Up to 20 blocks the complete form arrives in about 0.2 s (0.75 s on a
  # slow machine), and the fields-first frame would be on screen for only
  # ~0.1 s before it: a flash of outlines rather than a step. Past that the
  # wait on the listing grows by ~30 ms a block (4x CPU) while showing the
  # fields first stays at ~0.2 s, and gets to the whole form sooner.
  @light_block_limit 20

  # Events that wait for a heavy entry's blocks (`handle_event/3`)
  @wait_for_blocks ~w(save save_form
                      open_live_preview open_live_preview_standalone select_preview_target
                      share_link store_revision review_entry)

  # Events a tab that edits no more still takes (`handle_event/3`)
  @read_only_events ~w(blur noop draft_capture recover_form unstored select_tab open_live_preview open_live_preview_standalone
                       select_preview_target change_preview_target
                       refresh_live_preview recover_live_preview_state recover_drawer_state share_link
                       toggle_revisions_drawer_status)

  @doc "What the page asks when an editor leaves it with typing that isn't stored."
  def leave_message, do: gettext("Your latest edits have not reached recovery storage. Leave this editor anyway?")

  @doc "The most blocks an entry opens with in one step, see `open_entry/1`."
  def light_block_limit, do: @light_block_limit

  @decorate span("brando.form.open_entry",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry_id]
            )
  defp open_entry(socket) do
    %{schema: schema, form_blueprint: form_blueprint} = socket.assigns
    socket = EntryRows.read_at(socket)

    cond do
      not schema.has_trait(Brando.Trait.Blocks) -> open_in_one_step(socket)
      is_nil(form_blueprint.query) -> open_fields_first(socket)
      true -> open_with_custom_query(socket)
    end
  end

  defp open_in_one_step(socket) do
    case fetch_entry(entry_source(socket), []) do
      {:ok, entry} -> entry_opened(socket, entry)
      :not_found -> not_found_on_open(socket)
    end
  end

  defp open_fields_first(socket) do
    case fetch_entry(entry_source(socket), skip_blocks: true) do
      {:ok, entry} -> open_with_blocks_counted(socket, entry)
      :not_found -> not_found_on_open(socket)
    end
  end

  defp open_with_blocks_counted(%{assigns: %{schema: schema}} = socket, entry) do
    counts = Blocks.count_entry_blocks_by_field(schema, entry.id)
    attributes = %{"brando.schema": schema, "brando.entry_id": entry.id, "brando.block_count": block_total(counts)}

    load_blocks = fn ->
      Tracing.span("brando.form.load_blocks", attributes, fn ->
        Brando.Repo.preload(entry, Blocks.preloads_for(schema))
      end)
    end

    Tracing.set_attributes(%{"brando.block_count": block_total(counts), "brando.form.light": light_entry?(counts)})

    if light_entry?(counts) do
      entry_opened(socket, load_blocks.())
    else
      socket
      |> assign(:entry, entry)
      |> assign(:blocks_ready?, false)
      |> assign(:block_counts, counts)
      |> finish_form_fields()
      |> run_load(:blocks_load, load_blocks)
    end
  end

  defp open_with_custom_query(socket) do
    %{schema: schema, entry_id: entry_id} = socket.assigns
    counts = Blocks.count_entry_blocks_by_field(schema, entry_id)

    if light_entry?(counts) do
      open_in_one_step(socket)
    else
      source = entry_source(socket)

      socket
      |> assign(:entry_loading?, true)
      |> assign(:blocks_ready?, false)
      |> assign(:block_counts, counts)
      |> run_load(:entry_load, fn -> fetch_entry(source, []) end)
    end
  end

  # `update/2` can't navigate, so the answer goes round through
  # `handle_async/3`, which can (`entry_not_found/1`).
  defp not_found_on_open(socket) do
    socket
    |> assign(:entry_loading?, true)
    |> start_async(:entry_load, fn -> :not_found end)
  end

  defp light_entry?(counts), do: block_total(counts) <= @light_block_limit

  defp block_total(counts), do: counts |> Map.values() |> Enum.sum()

  defp entry_opened(socket, entry) do
    socket
    |> assign(:entry, entry)
    |> finish_form_update()
    |> announce_join()
  end

  # What reading the entry takes, without the socket: an async load gets it.
  defp entry_source(%{assigns: assigns}) do
    Map.take(assigns, [:schema, :form_blueprint, :entry_id, :singular, :context])
  end

  # A missing entry is an expected answer, not a failure, so it comes back as
  # `:not_found`. `skip_blocks: true` leaves out the block preloads, which a
  # custom form query can't (it passes through untouched).
  @decorate span("brando.form.fetch_entry", schema: :schema, entry_id: [:source, :entry_id])
  defp fetch_entry(%{schema: schema, form_blueprint: form_blueprint} = source, opts) do
    Tracing.set_attributes(%{"brando.form.skip_blocks": Keyword.get(opts, :skip_blocks, false)})

    query_params =
      source.entry_id
      |> maybe_query(form_blueprint)
      |> add_preloads(schema, form_blueprint, opts)
      |> Map.put(:with_deleted, true)

    case apply(source.context, :"get_#{source.singular}", [query_params]) do
      {:ok, entry} -> {:ok, entry}
      {:error, _err} -> :not_found
    end
  end

  # Runs a slow load off the LiveView, whose result arrives in
  # `handle_async/3` after the render that went out before it. A sandboxed
  # E2E server runs it in-process instead, in the next update cycle: there
  # an async task's fresh connection escapes the per-test sandbox
  # transaction and cannot see test-created entries (the same problem as
  # `:sql_sandbox_serial_preloads`).
  defp run_load(socket, key, load) do
    if Application.get_env(Brando.config(:otp_app), :sql_sandbox) do
      send_update(__MODULE__, id: socket.assigns.id, action: :run_load, key: key, load: load)
      socket
    else
      # The tenant prefix lives in the process dictionary, which a fresh
      # async task does not inherit; without it the query runs on `public`.
      start_async(socket, key, Brando.Tenant.capture_context(gated(key, load)))
    end
  end

  # Brando's own tests hold a load back (`:form_load_gate`) to act on the
  # form while it waits, which a real load is too quick for. Compiled in only
  # where `config :brando, :form_load_gate?, true` (config/test.exs).
  if Application.compile_env(:brando, :form_load_gate?, false) do
    defp gated(key, load) do
      case Brando.config(:form_load_gate) do
        nil ->
          load

        gate ->
          fn ->
            gate.(key)
            load.()
          end
      end
    end
  else
    defp gated(_key, load), do: load
  end

  def handle_async(:entry_load, {:ok, :not_found}, socket) do
    {:noreply, entry_not_found(socket)}
  end

  # A heavy entry with a custom query: its fields render now, read-only
  # beside the block outlines, and the block tree in the next cycle.
  def handle_async(:entry_load, {:ok, {:ok, entry}}, socket) do
    send_update(__MODULE__, id: socket.assigns.id, action: :render_blocks)

    {:noreply,
     socket
     |> assign(:entry_loading?, false)
     |> entry_opened(entry)}
  end

  # A heavy entry's blocks, for the fields already on screen. The form joins
  # the other editors now, as a light entry does once it has everything.
  def handle_async(:blocks_load, {:ok, loaded}, socket) do
    {:noreply,
     socket
     |> put_loaded_blocks(loaded)
     |> finish_form_blocks()
     |> assign(:blocks_ready?, true)
     |> Preview.resume()
     |> announce_join()}
  end

  # Translate with AI's reply: field texts are written here, through the
  # local-change path, as typed text is; block texts by their BlockFields.
  def handle_async(:translation_fill, result, socket) do
    run =
      case result do
        {:ok, {run, _}} -> run
        _ -> socket.assigns[:translation_fill] && socket.assigns.translation_fill.run
      end

    reply = with {:ok, {_run, reply}} <- result, do: {:ok, reply}

    # An earlier field shipment has queued its Form update. Finish through
    # the same queue so the baseline check sees that editor's change.
    send_update(socket.assigns.myself, action: :finish_translation_fill, run: run, reply: reply)
    {:noreply, socket}
  end

  def handle_async({:tiptap_ai, id, request}, result, socket) do
    {:noreply, RichTextAI.finish(socket, id, request, result)}
  end

  # The reply names the image it describes: the block may have another by now.
  def handle_async({:suggest_ref_alt_text, {module, id}, image_id}, result, socket) do
    reply =
      case result do
        {:ok, {language, {:ok, %{values: values}}}} when is_map_key(values, language) ->
          {:ok, language, values[language]}

        _ ->
          :error
      end

    send_update(module, id: id, event: "alt_text_suggested", result: reply, image_id: image_id)
    {:noreply, socket}
  end

  # The image form's own "Suggest alt text": a suggestion under the field
  # (`AltTextSuggestion`), written by "accept_alt_suggestion".
  def handle_async({:suggest_entry_alt_text, image_id, panel, original}, result, socket) do
    socket = assign(socket, :alt_text_suggesting, false)

    case {result, socket.assigns[:entry]} do
      {{:ok, {:ok, %{values: values}}}, %{id: ^image_id}} ->
        send_update(AltTextSuggestion, id: panel, values: values, image_id: image_id, original: original)
        {:noreply, socket}

      {{:ok, {:ok, _}}, _} ->
        {:noreply, socket}

      _ ->
        send(self(), {:toast, gettext("The alt text could not be suggested. Try again, or write it yourself.")})
        {:noreply, socket}
    end
  end

  # "Suggest alt text" in the image drawer: a suggestion under the field;
  # accepted, it goes into the drawer's form, saved with it.
  def handle_async({:suggest_alt_text, image_id, panel, original}, result, socket) do
    socket = assign(socket, :alt_text_suggesting, false)

    case {result, socket.assigns[:edit_image]} do
      {{:ok, {:ok, %{values: values}}}, %{image: %{id: ^image_id}}} ->
        send_update(AltTextSuggestion, id: panel, values: values, image_id: image_id, original: original)
        {:noreply, socket}

      # The drawer moved on to another image; its suggestion is not wanted
      {{:ok, {:ok, _}}, _} ->
        {:noreply, socket}

      _ ->
        send(self(), {:toast, gettext("The alt text could not be suggested. Try again, or write it yourself.")})
        {:noreply, socket}
    end
  end

  def handle_async(key, {:exit, reason}, _socket) when key in [:entry_load, :blocks_load] do
    # surface load failures exactly like a synchronous load does
    case reason do
      {exception, stacktrace} when is_exception(exception) -> reraise(exception, stacktrace)
      other -> exit(other)
    end
  end

  # A missing entry (a stale link, or one deleted in another tab) is not a crash.
  # Raising for it took the LiveView down after it had connected, and the
  # client's rejoin mounted it again straight into the same load — forever. Say
  # so and go back to the listing instead.
  defp entry_not_found(socket) do
    %{schema: schema, current_user: current_user} = socket.assigns

    BrandoAdmin.Toast.send_to(
      current_user,
      gettext("%{name} #%{id} was not found. It may have been deleted.",
        name: Brando.Blueprint.get_singular(schema),
        id: socket.assigns.entry_id
      ),
      %{level: :error, type: :notification}
    )

    push_navigate(socket, to: schema.__admin_route__(:list, [schema.__modules__().admin_list_view]))
  end

  # Commit exactly like handle_event("save_file") does: write the FK into a
  # fresh changeset (so the main save's cast against the entry still diffs),
  # put the asset struct on the entry assoc only (NOT the _id column), and
  # push a targeted b:validate that sets the hidden input's DOM value —
  # Input.File/Image/Video render it from the assoc, so a put_change alone
  # never reaches the submit params.
  # A picker SELECT has to commit the FK exactly like an upload does, rather
  # than leave the id to the drawer's form submit: that submit is dispatched by
  # the close BUTTON (`close_image/2`), so dismissing the drawer any other way
  # (Esc, backdrop, navigating away) would lose the selection silently.
  #
  # Block-level picks are excluded: they carry a `block_target` and commit
  # through `Block.commit_ref_data/2` instead, and `field` is nil for them.
  defp deliver_gallery_image(socket, path, key, %{asset: image} = params) do
    component_id = Map.get(params, :component_id) || "#{socket.assigns.singular}_#{key}"
    config_target = Map.get(params, :config_target)
    gallery = gallery_at(socket.assigns.form.source, path, key)

    new_gallery_image = %{
      image_id: image.id,
      creator_id: socket.assigns.current_user.id,
      gallery_id: gallery && gallery.id,
      image: image
    }

    current_gallery_objects = (gallery && gallery.gallery_objects) || []

    unloaded_image_ids =
      current_gallery_objects
      |> Enum.filter(&(&1.image != nil && &1.image.__struct__ == Ecto.Association.NotLoaded))
      |> Enum.map(& &1.image_id)

    loaded_image_ids =
      current_gallery_objects
      |> Enum.filter(&(&1.image != nil && &1.image.__struct__ != Ecto.Association.NotLoaded))
      |> Enum.map(& &1.image_id)

    selected_images = loaded_image_ids ++ unloaded_image_ids ++ [image.id]

    send_update(ImagePicker, id: "image-picker", selected_images: selected_images)

    send_update(BrandoAdmin.Components.Form.Input.Gallery,
      id: component_id,
      new_image: %{image_id: image.id, image: image},
      selected_images: selected_images
    )

    # Already-processed deliveries (inline-Oban race) get no later [:image,
    # :updated] broadcast — an unconditional add would leave a stale
    # never-cleared processing_images entry.
    socket =
      if image.status != :processed do
        update(socket, :processing_images, &[image.id | &1])
      else
        socket
      end

    append_gallery_object(socket, path, key, new_gallery_image, config_target)
  end

  defp deliver_gallery_video(socket, path, key, %{asset: video} = params) do
    component_id = Map.get(params, :component_id) || "#{socket.assigns.singular}_#{key}"
    config_target = Map.get(params, :config_target)
    gallery = gallery_at(socket.assigns.form.source, path, key)

    new_gallery_video = %{
      video_id: video.id,
      creator_id: socket.assigns.current_user.id,
      gallery_id: gallery && gallery.id,
      video: video
    }

    selected_videos =
      ((gallery && gallery.gallery_objects) || [])
      |> Enum.filter(& &1.video_id)
      |> Enum.map(& &1.video_id)
      |> Kernel.++([video.id])

    send_update(VideoPicker, id: "video-picker", selected_videos: selected_videos)

    send_update(BrandoAdmin.Components.Form.Input.Gallery,
      id: component_id,
      new_video: %{video_id: video.id, video: video},
      selected_videos: selected_videos
    )

    append_gallery_object(socket, path, key, new_gallery_video, config_target)
  end

  defp clear_entry_field_asset(socket, field, path) do
    relation_key = String.to_existing_atom("#{field}_id")

    changeset =
      socket.assigns.form.source
      |> put_key_at(path, relation_key, nil)
      |> put_asset_in_data(path, field, nil)

    {:ok,
     socket
     |> put_local_form(to_form(changeset, []))
     |> update_entry_with_relation(path ++ [field], nil)
     |> relation_changed(path, field, nil)
     |> own_asset(path, relation_key, :id)
     |> ship_all_field_changes()
     |> push_event("b:validate", %{})}
  end

  # The picker's "edit image" from an image field's open drawer: the drawer,
  # and its save, take the image. The drawer is modal and every way of
  # closing it saves it (`editing_image?: false`), so a picker opened while it
  # is shut is another opener's: a block's, a var's, a gallery's. That editor
  # belongs to no field, and its copy stays in the library. A block or gallery
  # that opened the editor before left its keys in `edit_image`: its copy goes
  # back to none of them either. A locked field's drawer takes no image and
  # keeps showing and saving the field's own: its editor works on the picked
  # image for no field (`image_editor_target`), as the browser has opened it.
  defp open_image_editor_from_picker(%{assigns: %{editing_image?: true}} = socket, %{field: field} = edit_image, image)
       when not is_nil(field) do
    if edit_asset_locked?(socket, edit_image) do
      socket
      |> assign(:image_editor_target, %{path: [], field: nil, relation_field: nil, image: image, id: image.id})
      |> push_event("b:image_editor:init", image_editor_payload(image))
    else
      edit_image =
        edit_image
        |> Map.drop([:block_target, :old_image_id, :gallery_object])
        |> Map.merge(%{image: image, id: image.id})

      socket
      |> assign(:image_editor_target, nil)
      |> assign(:edit_image, edit_image)
      |> assign(:image_changeset, change(image))
      |> assign_drawer_recovery_state()
      |> push_event("b:image_editor:init", field_image_editor_payload(socket, edit_image, image))
    end
  end

  defp open_image_editor_from_picker(socket, _edit_image, image) do
    socket
    |> assign(:image_editor_target, nil)
    |> assign(:edit_image, %{path: [], field: nil, relation_field: nil, image: image, id: image.id})
    |> assign(:image_changeset, change(image))
    |> push_event("b:image_editor:init", image_editor_payload(image))
  end

  # A picker's selection (or a duplicate) in the image, file or video drawer.
  # A locked field's drawer keeps its asset.
  defp select_drawer_asset(socket, asset_type, edit_asset, asset) do
    if edit_asset_locked?(socket, edit_asset) do
      socket
    else
      updated_edit_asset = Map.merge(edit_asset, %{asset_type => asset, :id => asset.id})

      socket
      |> assign(:"edit_#{asset_type}", updated_edit_asset)
      |> assign(:"#{asset_type}_changeset", change(asset))
      |> commit_selected_asset(updated_edit_asset, asset)
      |> assign_drawer_recovery_state()
    end
  end

  defp commit_selected_asset(socket, %{field: field} = edit_asset, asset) when not is_nil(field) do
    if Map.get(edit_asset, :block_target) do
      socket
    else
      commit_entry_field_asset(socket, field, Map.get(edit_asset, :path) || [], asset)
    end
  end

  defp commit_selected_asset(socket, _edit_asset, _asset), do: socket

  # A new image for an entry field, uploaded in its drawer or made by the
  # image editor (`own_or_field_copy/3`): followed while it processes, and
  # shown in the picker.
  defp follow_new_image(socket, image) do
    socket =
      if image.status != :processed do
        update(socket, :processing_images, &[image.id | &1])
      else
        socket
      end

    send_update(ImagePicker, id: "image-picker", refresh_images: true)
    socket
  end

  # Delivery for the three single-asset entry fields. They differ only in which
  # pair of assigns they write (`edit_image`/`image_changeset` and so on), so one
  # function keeps their `editing_*?` handling from drifting apart. Galleries are
  # genuinely different — they append to an assoc — and stay on their own
  # clauses.
  defp deliver_entry_field_asset(socket, asset_type, field, path, asset) do
    if locked_field?(socket, path, field),
      do: socket,
      else: deliver_unlocked_entry_field_asset(socket, asset_type, field, path, asset)
  end

  # The drawer shows the asset only if it is on the field: an upload that
  # lands after its drawer closed leaves another field's open drawer alone.
  defp deliver_unlocked_entry_field_asset(socket, asset_type, field, path, asset) do
    socket
    |> commit_entry_field_asset(field, path, asset)
    |> show_delivered_asset(asset_type, %{field: field, path: path}, asset)
  end

  defp commit_entry_field_asset(socket, field, path, asset) do
    case safe_to_existing_atom("#{field}_id") do
      {:ok, relation_key} -> commit_entry_field_asset(socket, field, path, relation_key, asset)
      _ -> socket
    end
  end

  defp commit_entry_field_asset(socket, field, path, relation_key, asset) do
    if locked_field?(socket, path, field),
      do: socket,
      else: commit_unlocked_entry_field_asset(socket, field, path, relation_key, asset)
  end

  defp commit_unlocked_entry_field_asset(socket, field, path, relation_key, asset) do
    full_path = path ++ [relation_key]

    # The path counts rows as the form shows them, a row marked for deletion
    # included (`put_key_at/4`).
    updated_changeset =
      socket.assigns.form.source
      |> put_key_at(path, relation_key, asset.id)
      |> put_asset_in_data(path, field, asset)

    socket
    |> relation_changed(path, field, asset)
    |> put_local_form(to_form(updated_changeset, []))
    |> update_entry_with_relation(path ++ [field], asset)
    |> own_asset(path, relation_key, :id)
    |> Drafts.dirty()
    |> ship_all_field_changes()
    |> push_event("b:validate", %{
      target: socket.assigns.singular <> Enum.map_join(full_path, &"[#{&1}]"),
      value: asset.id
    })
  end

  # The live preview renders the changeset with `updated_entry_assocs` merged
  # over it, so a struct an earlier relation update put there is refreshed
  # too, and then the preview renders again, as after a validate.
  defp refresh_processed_in_preview(socket, field, refresh) do
    assocs = socket.assigns.updated_entry_assocs

    socket
    |> assign(
      :updated_entry_assocs,
      if(Map.has_key?(assocs, field), do: Map.update!(assocs, field, refresh), else: assocs)
    )
    |> maybe_invalidate_live_preview_assign([field])
    |> Preview.queue(:live_preview_update, 0)
  end

  defp refresh_gallery_image(%Changeset{} = gallery, image) do
    changes =
      case gallery.changes do
        %{gallery_objects: objects} when is_list(objects) ->
          %{gallery.changes | gallery_objects: Enum.map(objects, &refresh_object_image(&1, image))}

        changes ->
          changes
      end

    %{gallery | data: refresh_gallery_image(gallery.data, image), changes: changes}
  end

  defp refresh_gallery_image(%{gallery_objects: objects} = gallery, image) when is_list(objects),
    do: %{gallery | gallery_objects: Enum.map(objects, &refresh_object_image(&1, image))}

  defp refresh_gallery_image(gallery, _image), do: gallery

  defp refresh_object_image(%Changeset{} = object, %{id: id} = image) do
    if get_field(object, :image_id) == id do
      changes =
        case object.changes do
          %{image: %Changeset{} = change} -> %{object.changes | image: %{change | data: image}}
          %{image: %{}} -> %{object.changes | image: image}
          changes -> changes
        end

      %{object | data: refresh_object_image(object.data, image), changes: changes}
    else
      object
    end
  end

  defp refresh_object_image(%{image_id: id} = object, %{id: id} = image), do: Map.put(object, :image, image)
  defp refresh_object_image(object, _image), do: object

  # Change tracking re-renders an input only when `@form[field]` changes, and
  # the asset inputs are keyed on the association, not the id. Without the
  # asset in `data` the field kept showing the previous asset until some later
  # validate happened to re-render it.
  defp put_asset_in_data(changeset, [], field, asset), do: %{changeset | data: Map.put(changeset.data, field, asset)}

  # A one-to-one subform's struct (`[:author]`) or a subform row
  # (`[:vars, 0]`), found as `struct_at/2` finds it. It goes in its pending
  # changeset and in `data` (a row by id): a subform with no changes is only
  # in `data`, and `put_assoc` drops an unchanged one.
  defp put_asset_in_data(changeset, [key | path], field, asset) when is_atom(key) do
    case subform_struct(Map.get(changeset.changes, key, Map.get(changeset.data, key)), path) do
      {%{} = shown, rest} when not is_struct(shown, Ecto.Association.NotLoaded) ->
        put = &put_asset_in_data(Changeset.change(&1), rest, field, asset)
        id = shown |> Changeset.change() |> Changeset.get_field(:id)

        %{
          changeset
          | changes: put_in_subform_changes(changeset.changes, key, shown, put),
            data: put_in_subform_data(changeset.data, key, id, put)
        }

      _ ->
        changeset
    end
  end

  defp put_asset_in_data(changeset, _nested_path, _field, _asset), do: changeset

  # Rows are counted as `inputs_for` counts them (`form_row_at/2`).
  defp subform_struct(rows, [index | rest]) when is_list(rows) and is_integer(index),
    do: {form_row_at(rows, index), rest}

  defp subform_struct(rows, _path) when is_list(rows), do: nil
  defp subform_struct(one, path), do: {one, path}

  defp put_in_subform_changes(changes, key, shown, put) do
    case changes do
      %{^key => rows} when is_list(rows) -> %{changes | key => Enum.map(rows, &if(&1 == shown, do: put.(&1), else: &1))}
      %{^key => ^shown} -> %{changes | key => put.(shown)}
      changes -> changes
    end
  end

  defp put_in_subform_data(data, key, id, put) do
    case Map.get(data, key) do
      rows when is_list(rows) and not is_nil(id) ->
        Map.put(data, key, Enum.map(rows, &if(&1.id == id, do: put.(&1).data, else: &1)))

      %{} = one when not is_struct(one, Ecto.Association.NotLoaded) ->
        Map.put(data, key, put.(one).data)

      _ ->
        data
    end
  end

  # Append a delivered asset to the gallery assoc: existing objects are
  # slimmed to plain maps (put_assoc with mixed nil-ID structs would raise
  # duplicate-PK — see the brando-changesets skill, "New records"),
  # the new object rides along with its loaded struct, and the whole list is
  # re-sequenced. The gallery is created on first upload.
  defp append_gallery_object(socket, path, key, new_object, config_target) do
    changeset = socket.assigns.form.source
    gallery = gallery_at(changeset, path, key)

    slimmed_objects =
      if gallery do
        Enum.map(
          gallery.gallery_objects || [],
          &Brando.Galleries.slim_gallery_object/1
        )
      else
        []
      end

    new_gallery = %{
      config_target:
        (gallery && gallery.config_target) || config_target ||
          Brando.Assets.ConfigTarget.serialize({"gallery", socket.assigns.schema, key}),
      gallery_objects: sequence(slimmed_objects ++ [new_object])
    }

    put_gallery_at(socket, path, key, new_gallery)
  end

  # The single write point for a gallery living anywhere in the entry
  # changeset. `path == []` is the entry's own field; anything deeper is a
  # gallery on a nested (subform) record, which only `update_at/3` can reach.
  defp put_gallery_at(socket, path, key, new_gallery) do
    if locked_field?(socket, path, key),
      do: socket,
      else: put_unlocked_gallery_at(socket, path, key, new_gallery)
  end

  defp put_unlocked_gallery_at(socket, path, key, new_gallery) do
    updated_changeset = put_gallery_into(socket.assigns.form.source, path, key, new_gallery)

    socket
    |> put_local_form(to_form(updated_changeset, []))
    |> own_asset(path, key, :gallery)
    |> Drafts.dirty()
  end

  defp put_gallery_into(changeset, [], key, nil), do: put_assoc(changeset, key, nil)

  defp put_gallery_into(changeset, path, key, new_gallery) do
    current_gallery = gallery_at(changeset, path, key) || %Brando.Galleries.Gallery{}

    gallery_changeset =
      current_gallery
      |> forget_unsaved_objects()
      |> change(%{config_target: new_gallery.config_target})
      |> put_assoc(:gallery_objects, new_gallery.gallery_objects)

    if path == [] do
      put_assoc(changeset, key, gallery_changeset)
    else
      put_key_at(changeset, path, key, gallery_changeset)
    end
  end

  # `gallery_at/3` reads the *applied* gallery, so objects the editor added but
  # has not saved sit in `data` with `id: nil`. `put_assoc` then keys that data
  # by primary key to match the incoming params against it
  # (`Ecto.Changeset.Relation.process_current/3`), and every nil-id object keys
  # on `[nil]` — so all but the last silently shadow each other, Ecto logs
  # "found duplicate primary keys for association/embed :gallery_objects", and
  # each nil-id param is matched against whichever object happened to survive.
  #
  # The result comes out right today only because `slim_gallery_object/1` pins
  # every writable field, so the mismatched base contributes nothing — an
  # accident, not a guarantee. An unsaved object has no identity to match on, so
  # drop it from the base and let it be the plain insert it already is. Objects
  # that carry a real id still match, and still update rather than duplicate.
  defp forget_unsaved_objects(%{gallery_objects: objects} = gallery) when is_list(objects) do
    %{gallery | gallery_objects: Enum.filter(objects, &(Map.get(&1, :id) != nil))}
  end

  defp forget_unsaved_objects(gallery), do: gallery

  defp gallery_at(changeset, [], key), do: get_field(changeset, key)
  defp gallery_at(changeset, path, key), do: get_shown(changeset, path ++ [key])

  # -- Server-owned asset fields --
  #
  # Asset ids and galleries only ever change through server events (upload
  # delivery, picker selection, removal, gallery edits, remote sync, draft
  # restore). The hidden inputs that carry them in the DOM lag behind those
  # events by a render, so a `validate` or `save` the browser serialized before
  # that render still holds the previous value — and casting it onto `entry`
  # (which never receives the unsaved asset) silently drops the asset.
  #
  # Once this process has written such a field it owns it: params never supply
  # it again, and every cast carries the value over from the current
  # changeset. The set starts empty in a fresh process, so the recovery
  # `validate` after a reconnect still restores unsaved assets from the DOM,
  # and it is cleared whenever the form is rebuilt from a stored entry.
  #
  # Only top-level fields are tracked. Nested (subform) records are addressed
  # by list index, and their order and membership are still decided by params,
  # so a carried-over value could land on the wrong row.
  #
  #     %{meta_image_id: :id, photos: :gallery}
  #
  # A locked field is never owned (`locked_field?/3`): params never supply it
  # either (`LockedFields.lock/6`), so a save keeps the entry's value whatever
  # wrote the form, a recovery copy or another editor's change included. The
  # exception is a value the server built (`server?`), a translation's or a
  # revision's working copy's: its gallery objects reach the save no other
  # way.
  defp own_asset(socket, path, key, kind, server? \\ false)

  defp own_asset(socket, [], key, kind, server?) do
    if not server? and locked_field?(socket, [], key) do
      socket
    else
      owned = if server?, do: {:server, kind}, else: kind
      assign(socket, :server_owned_assets, Map.put(owned_assets(socket), key, owned))
    end
  end

  defp own_asset(socket, _nested_path, _key, _kind, _server?), do: socket

  defp own_changed_assets(socket, changed_fields, server? \\ false) do
    socket.assigns.schema
    |> asset_field_kinds()
    |> Map.take(changed_fields)
    |> Enum.reduce(socket, fn {key, kind}, socket -> own_asset(socket, [], key, kind, server?) end)
  end

  # A revision's working copy, which the server built: its locked assets are
  # the form's, as its locked scalars are (`put_locked_values/2`). The others
  # come back from the browser as before.
  defp own_locked_server_assets(socket, changed_fields),
    do: own_changed_assets(socket, Enum.filter(changed_fields, &locked_field?(socket, [], &1)), true)

  # The form takes values from elsewhere (a recovery copy, another tab's
  # handover): a locked asset the server put in it before (a working copy's,
  # a translation's) is not the form's any more. Owned, it would carry the
  # restored value into the save. A handover takes some fields only
  # (`taken`, as params keys), and the form keeps the others' assets.
  defp disown_locked_assets(socket, taken \\ nil) do
    locked = for key <- locked_keys(socket), taken == nil or to_string(key) in taken, do: key
    assign(socket, :server_owned_assets, Map.drop(owned_assets(socket), locked))
  end

  defp clear_owned_assets(socket), do: assign(socket, :server_owned_assets, %{})

  # -- Locked media inputs --
  #
  # A top-level input the user may not change (`LockedFields`) takes no asset:
  # every writer of an asset field (a picker's selection, an upload delivery,
  # a removal, a drawer's reset, new copy or provider upload, a gallery edit,
  # the preview's relation) leaves a locked one as it is, and `own_asset/4`
  # never owns one, so a save keeps the entry's value whatever a writer
  # missed. No locked
  # field ships to the other editors (`pending_changes/1`). `key` is the
  # field (`:cover`), its foreign key (`:cover_id`) or a gallery's name.
  # A locked input in a subform's row is not asked here: its writers write
  # it, and the save puts back the value the server gives it
  # (`lock_rows/3`).
  defp locked_field?(socket, [], key) when is_atom(key) or is_binary(key) do
    key = to_string(key)
    socket |> locked_keys() |> Enum.any?(&(Atom.to_string(&1) == key))
  end

  defp locked_field?(_socket, _path, _key), do: false

  # The field a drawer edits, unless a block's ref opened it
  defp edit_asset_locked?(socket, %{field: field} = edit_asset) when not is_nil(field) do
    is_nil(Map.get(edit_asset, :block_target)) and locked_field?(socket, Map.get(edit_asset, :path) || [], field)
  end

  defp edit_asset_locked?(_socket, _edit_asset), do: false

  # The preview's copy of a locked media field takes the asset the field holds
  # (refreshed once processed, say), not another one. Other relations are
  # not refused here.
  defp refused_relation?(socket, [field], relation) when is_atom(field) do
    source = socket.assigns.form.source
    fk = "#{field}_id"

    locked_field?(socket, [], field) and Enum.any?(Map.keys(source.data), &(is_atom(&1) and Atom.to_string(&1) == fk)) and
      not holds_relation?(source, field, relation)
  end

  defp refused_relation?(_socket, _path, _relation), do: false

  # The fields and foreign keys of the user's locked inputs
  defp locked_keys(%{assigns: assigns} = socket),
    do: LockedFields.keys(assigns[:schema], assigns[:form_blueprint], superuser?(socket))

  # Whether the editor is a superuser as the form shows it (no read: the
  # view's authorization, which an `{:authorization_changed, _}` refreshes
  # before `"recheck_reads"` draws the fields again). A save decides on
  # the fresh grants from `SharedText.save_access/2`.
  defp superuser?(socket), do: BrandoAdmin.Authorization.superuser?(socket.assigns[:current_user])

  # The values the server put in the form for its locked inputs where they
  # differ from the entry (`LockedFields.server_values/5`): a new entry's
  # default params, a translation's or a revision's. A cast keeps them; the
  # browser can't supply one. With the inputs' defaults (resolved once),
  # taken while the entry's value is empty. Reset whenever the form is
  # rebuilt from a stored entry, and when a translation, a working copy or a
  # recovery copy replaces the form.
  defp locked_values(socket), do: socket.assigns[:locked_values] || {%{}, %{}}

  defp put_locked_values(socket, changeset) do
    %{schema: schema, entry: entry} = socket.assigns
    {values, defaults} = locked_values(socket)
    blueprint = socket.assigns[:form_blueprint]
    server = LockedFields.server_values(changeset, schema, blueprint, superuser?(socket), entry || struct(schema))
    assign(socket, :locked_values, {Map.merge(values, server), defaults})
  end

  # A new entry's default params stay its values. The defaults are those of
  # every input that can be locked: a save decides on the user's standing
  # then, which may lock an input this form drew open.
  defp reset_locked_values(socket) do
    %{schema: schema, current_user: user} = socket.assigns
    defaults = LockedFields.defaults(schema, socket.assigns[:form_blueprint], false)
    socket = assign(socket, :locked_values, {%{}, defaults})

    case socket.assigns do
      %{entry: %{id: nil} = entry, default_params: params} when is_map(params) and map_size(params) > 0 ->
        put_locked_values(socket, schema.changeset(entry, params, user))

      _ ->
        socket
    end
  end

  defp owned_assets(socket), do: socket.assigns[:server_owned_assets] || %{}

  # Ownership protects against the browser's old hidden inputs. A
  # collected edit can be newer than the last delivery on this form, and
  # grants can have changed since then. Only server-built values (a
  # translation or working copy) may still supply a locked asset.
  defp retained_assets(%{assigns: %{server_owned_assets: owned}}, _, _, _) when map_size(owned) == 0, do: %{}

  defp retained_assets(socket, shared, purpose, superuser?) do
    locked = LockedFields.keys(socket.assigns.schema, socket.assigns[:form_blueprint], superuser?)

    for {key, kind} <- owned_assets(socket),
        key not in shared,
        match?({:server, _}, kind) or (key not in locked and asset_allowed?(purpose, key)),
        into: %{},
        do: {key, asset_kind(kind)}
  end

  defp asset_kind({:server, kind}), do: kind
  defp asset_kind(kind), do: kind

  defp asset_allowed?({:collect_for_save, member}, key) when is_map(member),
    do: Map.has_key?(member.visible, key) or (is_nil(member.frontend) and key not in member.fields.declared)

  defp asset_allowed?(_, _), do: true

  defp asset_field_kinds(schema) do
    gallery_fields =
      if function_exported?(schema, :__gallery_fields__, 0),
        do: Enum.map(schema.__gallery_fields__(), &{&1.name, :gallery}),
        else: []

    schema
    |> build_asset_fk_map()
    |> Map.new(fn {key, _} -> {key, :id} end)
    |> Map.merge(Map.new(gallery_fields))
  end

  defp pending_rows(socket), do: socket.assigns[:pending_rows] || %{}

  # The rows of associations the browser has not caught up with
  # (`PendingRows`). Recovery is the browser's own rows. What an event changed
  # in the embedded rows is taken already (`take_row_event/3`).
  defp submitted_rows(socket, params, recovery? \\ false) do
    params = PendingRows.drop(params, socket.assigns.schema, EntryRows.fields(socket))
    if recovery?, do: {params, %{}}, else: PendingRows.correct(params, pending_rows(socket), socket.assigns.form.source)
  end

  # What a browser event changed in the entry's embedded rows. `target` is
  # `_target` below the entry, nil for an event that names nothing.
  defp take_row_event(socket, params, target) do
    entry_params = params[socket.assigns.singular]
    entry_params = if is_map(entry_params), do: Map.put(entry_params, Rows.rev_param(), params[Rows.rev_param()])
    EntryRows.take_event(socket, entry_params, target, SharedText.identity(params))
  end

  defp take_validated_rows(socket, _params, true = _recovery?), do: socket

  defp take_validated_rows(socket, params, false),
    do: take_row_event(socket, params, row_target(socket, params["_target"]))

  defp row_target(%{assigns: %{singular: singular}}, target) do
    case target do
      nil -> nil
      # A server push asks the form to validate again after a control of its
      # own wrote to it (`b:validate`)
      [^singular, "__force_change"] -> nil
      [^singular | path] -> path
      _ -> :other
    end
  end

  # A save decides on the editor's superuser standing as stored now
  # (`SharedText.save_access/2`), for the entry's fields and its rows'. The rows'
  # locked inputs are cast as the server gives them, so the rows' own
  # changesets see what is written (`LockedFields.lock_row_params/5`).
  defp cast_entry_params(socket, entry, params, stale, access) do
    %{schema: schema} = socket.assigns
    {changeset, snapshot} = collect_entry(socket, entry, params, stale, access)
    asset_keys = Map.keys(build_asset_fk_map(schema))
    snapshot = Map.merge(snapshot, %{superuser?: access.superuser?, asset_keys: asset_keys})
    {changeset, check_omitted_source(socket, changeset, snapshot, params)}
  end

  defp collect_entry(socket, entry, params, stale, access) do
    {changeset, _, snapshot} =
      cast_entry_edit(socket, entry, params, nil, stale, access.superuser?, {:collect_for_save, access.member})

    case SharedText.restrict_collection(access.member, changeset) do
      :ok -> {changeset, snapshot}
      {:retry, member} -> collect_entry(socket, entry, params, stale, %{access | member: member})
    end
  end

  # The normal translation check must still refuse a forged change to a
  # source-controlled field, even on a form that omits it. Check a copy.
  # None of the omitted values can enter the changeset used for the write.
  defp check_omitted_source(socket, changeset, %{omitted: [_ | _] = names} = snapshot, params) do
    %{schema: schema, entry: entry} = socket.assigns

    with true <- not is_nil(entry.id) and Brando.Translations.synchronized?(schema),
         fields =
           Enum.filter(
             schema.__translatable_config__().source_controlled_fields,
             &(is_atom(&1) and to_string(&1) in names)
           ),
         [_ | _] <- fields,
         check = Changeset.cast(changeset, params, fields),
         {:error, reason} <-
           Brando.Translations.check_target_save(schema, entry.id, check, Translation.version_id(socket.assigns)) do
      Map.put(snapshot, :refusal, reason)
    else
      _ -> snapshot
    end
  end

  defp check_omitted_source(_, _, snapshot, _), do: snapshot

  # What the form renders locked in a subform's rows, its save protects: on
  # the changeset the save writes, once the transformers' rows are in it
  # (`LockedFields.lock_rows/4`)
  defp lock_rows(changeset, socket, superuser?),
    do: LockedFields.lock_rows(changeset, socket.assigns.schema, socket.assigns[:form_blueprint], superuser?)

  # The one place entry params become a changeset (validate, commit_tiptap,
  # recover_form and both save paths, which go through `cast_entry_params/5`).
  # Also returns the fields whose value was kept over the browser's old form,
  # sent before another editor's change reached it (`drop_echoes/4`).
  # Fields the user may not change (`LockedFields`, by `superuser?`) are
  # taken out first.
  # `target` is the entry field the event names. The relations in `stale`
  # stay as the form has them: the browser sent the rows it showed before
  # another editor's save replaced them (`stale_relations/2`), so their
  # params don't reach the cast, where a relation that can't replace a row
  # would raise for the rows they lack. The schema's changeset checks the
  # rich text that was cast, by the default form; the form checks last
  # (`check_rich_text/3`), on the changeset it will save: a value put back
  # from the form (another editor's, which entered it with no cast) is
  # checked too.
  @decorate span("brando.form.cast", schema: [:socket, :assigns, :schema], entry_id: [:entry, :id])
  defp cast_entry_edit(socket, entry, params, target, stale, superuser?, purpose) do
    %{schema: schema, current_user: current_user} = socket.assigns
    blueprint = socket.assigns[:form_blueprint]
    current = socket.assigns.form.source

    {params, shared, snapshot} = SharedText.overlay(params, socket, stale, purpose, target)
    {params, rows} = put_rows(params, socket, purpose, snapshot)
    params = lock_rows_for_save(params, schema, blueprint, superuser?, entry, purpose)
    owned = retained_assets(socket, shared, purpose, superuser?)
    params = keep_refused(params, current, target)
    stored = snapshot[:stored] || %{}
    entry = Map.merge(entry, stored)

    params =
      params
      |> LockedFields.lock(schema, blueprint, superuser?, locked_values(socket), entry)
      |> PendingRows.drop(schema, stale)
      |> owned_params(owned, current)

    entry = EntryRows.base_entry(entry, rows)

    entry
    |> schema.changeset(params, current_user)
    |> derive_locked_slugs(entry, params, socket, superuser?)
    |> reapply_owned_assets(owned, current)
    |> EntryRows.dress(rows)
    |> drop_echoes(current, Map.drop(replaced_values(socket), shared), target)
    |> keep_fields(current, stale)
    |> then(fn {changeset, echoed} ->
      # A hidden media input can itself trigger an old validation.
      # Don't publish its raw id after retaining the server's selection.
      echoed = Map.keys(stored) ++ Map.keys(owned) ++ echoed
      {check_rich_text(changeset, socket, &Brando.RichText.validate_form/2), echoed, snapshot}
    end)
  end

  # The embedded lists of the form in place of the ones the browser posted.
  # A save takes the rows it collected from the session.
  defp put_rows(params, socket, {:collect_for_save, _}, snapshot) do
    registers = snapshot[:operations] && Brando.EditSession.Rows.registers(snapshot.operations)
    EntryRows.put_params(socket, params, :collect, if(registers, do: [registers: registers], else: []))
  end

  defp put_rows(params, socket, _, _), do: EntryRows.put_params(socket, params, :cast)

  defp lock_rows_for_save(params, schema, blueprint, superuser?, entry, {:collect_for_save, _}),
    do: LockedFields.lock_row_params(params, schema, blueprint, superuser?, entry)

  defp lock_rows_for_save(params, _, _, _, _, _), do: params

  # A refused server action belongs only to this form. A subsequent
  # validation or stale submit must still report it, including an error in
  # a hidden sibling the browser cannot send.
  defp keep_refused(params, current, target) when is_map(params) do
    for {key, _} <- current.errors,
        key != target,
        Brando.RichText.refused?(current, key),
        value when is_binary(value) <- [get_field(current, key)],
        reduce: params do
      acc -> Map.put(acc, to_string(key), value)
    end
  end

  defp keep_refused(params, _, _), do: params

  # The rich text of the changeset the form saves, by the default form, as
  # the schema's changeset checked what was cast, and by the form in use: a
  # value put back from the form after the cast has passed neither check.
  defp check_rich_text(changeset, socket, check) do
    schema = socket.assigns.schema
    default = if function_exported?(schema, :__form__, 0), do: schema.__form__()

    [default, socket.assigns[:form_blueprint]]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.reduce(changeset, &check.(&2, &1))
  end

  # A locked slug left empty is generated from its source, which the cast
  # has, and cast with the rest (`LockedFields.derive_slugs/5`)
  defp derive_locked_slugs(changeset, entry, params, socket, superuser?) do
    %{schema: schema, current_user: current_user} = socket.assigns

    case LockedFields.derive_slugs(params, changeset, schema, socket.assigns[:form_blueprint], superuser?) do
      ^params -> changeset
      params -> schema.changeset(entry, params, current_user)
    end
  end

  # Ids are substituted rather than dropped so the schema's own validations
  # (a required asset) still see them. Galleries are dropped and put back
  # after the cast.
  defp owned_params(params, owned, current) when is_map(params) do
    Enum.reduce(owned, params, fn
      {key, :id}, params -> Map.put(params, Atom.to_string(key), id_param(get_field(current, key)))
      {key, :gallery}, params -> Map.delete(params, Atom.to_string(key))
    end)
  end

  defp owned_params(params, _owned, _current), do: params

  defp id_param(nil), do: ""
  defp id_param(id), do: to_string(id)

  defp reapply_owned_assets(changeset, owned, current) do
    Enum.reduce(owned, changeset, fn
      {key, :id}, changeset -> put_change(changeset, key, get_field(current, key))
      {key, :gallery}, changeset -> put_gallery_into(changeset, [], key, owned_gallery(get_field(current, key)))
    end)
  end

  defp owned_gallery(nil), do: nil

  defp owned_gallery(gallery) do
    objects = if is_list(gallery.gallery_objects), do: gallery.gallery_objects, else: []

    %{
      config_target: gallery.config_target,
      gallery_objects: objects |> Enum.map(&Brando.Galleries.slim_gallery_object/1) |> sequence()
    }
  end

  defp assign_entry(%{assigns: %{initial_update: false}} = socket) do
    socket
  end

  defp assign_entry(%{assigns: %{entry_id: nil}} = socket) do
    schema = socket.assigns.schema
    current_user = socket.assigns.current_user
    assign(socket, :entry, prepare_empty_entry(schema, current_user))
  end

  # Editing an existing entry never reaches this far — the update-form path
  # loads the entry itself (`open_entry/1`) before the pipeline runs, so only
  # the skip- and create-clauses above remain.

  # The fields went out before the blocks were loaded. The entry and the form
  # keep what they hold (an asset delivered meanwhile, values other editors
  # sent, a recovered form) and take only the loaded block associations: the
  # form into its data, where saving puts the block changesets.
  defp put_loaded_blocks(%{assigns: %{entry: entry, form: %{source: changeset} = form, schema: schema}} = socket, loaded) do
    take_blocks = fn into ->
      Enum.reduce(schema.__blocks_fields__(), into, fn %{name: name}, acc ->
        Map.put(acc, :"entry_#{name}", Map.fetch!(loaded, :"entry_#{name}"))
      end)
    end

    data = take_blocks.(changeset.data)

    socket
    |> assign(:entry, take_blocks.(entry))
    |> put_form(%{form | source: %{changeset | data: data}, data: data})
  end

  defp assign_refreshed_entry(
         %{
           assigns: %{
             schema: schema,
             entry_id: entry_id,
             singular: singular,
             context: context,
             form_blueprint: form_blueprint
           }
         } = socket
       ) do
    query_params =
      entry_id
      |> maybe_query(form_blueprint)
      |> add_preloads(schema, form_blueprint)
      |> Map.put(:with_deleted, true)

    socket = EntryRows.read_at(socket)
    entry = apply(context, :"get_#{singular}!", [query_params])

    assign_read_entry(socket, entry)
  end

  # The entry read again, as the form's base: what its relations name may be
  # readable otherwise now (a record read policy, with the same grants), so
  # the read decisions inputs kept go (`Boundary.read_generation/0`). The
  # fields draw again on `read_generation` (`form_tabs/1`), even when the
  # entry reads as before: a policy may decide on another record.
  defp assign_read_entry(socket, entry) do
    socket
    |> assign(:read_generation, Brando.Authorization.Boundary.next_read_generation())
    |> assign(:entry, entry)
  end

  defp maybe_query(id, form_blueprint) do
    BlueprintForms.resolve_query(form_blueprint.query, id)
  end

  defp maybe_assign_uploads(socket) do
    if connected?(socket) && socket.assigns[:initial_update] do
      allow_uploads(socket)
    else
      socket
    end
  end

  # -- Helpers for unified update_entry_relation handler --

  # The live preview merges these over the entry one level deep, so they hold
  # the entry's own fields only. A relation in a subform row rides in the
  # changeset instead, as `put_asset_in_data/4` leaves it.
  defp update_entry_relation(socket, path, updated_relation, params) do
    update_entry? = Map.get(params, :update_entry, false)
    force_validation? = Map.get(params, :force_validation, false)
    live_preview_active? = socket.assigns.live_preview_active?

    force_live_preview_update =
      live_preview_active? && Map.get(params, :force_live_preview_update, false)

    # 1. Always update updated_entry_assocs (for live preview)
    socket = update_entry_assocs(socket, path, updated_relation)
    socket = if params[:draft_dirty], do: Drafts.dirty(socket), else: socket

    # 2. Optionally update entry
    socket =
      if update_entry? or force_validation? do
        update_entry_with_relation(socket, path, updated_relation)
      else
        socket
      end

    # 4. Optionally trigger validation + svelte remounts
    socket =
      if force_validation? do
        socket |> push_event("b:validate", %{}) |> force_svelte_remounts()
      else
        socket
      end

    # 5. Always handle live preview. A forced update queued after a full
    # rerender merges into it.
    socket
    |> maybe_invalidate_live_preview_assign(path)
    |> maybe_rerender_live_preview_for(path_to_strings(path))
    |> then(&if(force_live_preview_update, do: Preview.queue(&1, :live_preview_update, 0), else: &1))
    |> then(&{:ok, &1})
  end

  defp update_entry_assocs(socket, [field], updated_relation) do
    assign(socket, :updated_entry_assocs, Map.put(socket.assigns.updated_entry_assocs, field, updated_relation))
  end

  defp update_entry_assocs(socket, _nested_path, _updated_relation), do: socket

  # A drawer save changes the asset an entry field shows, and the entry the
  # next `validate` casts onto; the preview's copy of it follows, and the
  # triggers declared on the field fire (the `validate` names only its key).
  defp refresh_asset_in_preview(socket, path, field, asset) do
    full_path = path ++ [field]

    socket =
      if path == [] and Map.has_key?(socket.assigns.updated_entry_assocs, field),
        do: update_entry_assocs(socket, full_path, asset),
        else: socket

    socket
    |> maybe_invalidate_live_preview_assign(full_path)
    |> maybe_rerender_live_preview_for(path_to_strings(full_path))
  end

  # Transformer changeset updates are now handled by the Transformer component

  defp set_thumbnail_elsewhere(socket, video_id, image_id) do
    with {:ok, video} <- Brando.Videos.get_video(video_id),
         {:ok, image} <- Brando.Images.get_image(image_id),
         {:ok, _video} <-
           video
           |> change(%{thumbnail_id: image.id})
           |> Map.put(:action, :update)
           |> Brando.Videos.update_video(socket.assigns.current_user) do
      send(self(), {:toast, gettext("The thumbnail was set on the video it was picked for")})
    else
      _ -> send(self(), {:toast, gettext("Could not set video thumbnail")})
    end

    socket
  end

  # `validate` casts its params onto the entry, so a relation in a subform row
  # goes on that row too, or the row's input shows the entry's stale one.
  defp update_entry_with_relation(socket, path, updated_relation) do
    case Enum.split(path, -1) do
      {parents, [field]} when is_atom(field) ->
        entry = socket.assigns.entry || struct(socket.assigns.schema)
        source = socket.assigns.form.source
        assign(socket, :entry, put_entry_relation(entry, parents, field, fn _ -> updated_relation end, source, false))

      _ ->
        socket
    end
  end

  # The entry with `update` applied to the relation at `path`, a path as the
  # form names it (`source` is the form's changeset). `update` gets the
  # entry's current relation there.
  defp entry_with_relation(entry, source, path, update) do
    case Enum.split(path, -1) do
      {parents, [field]} when is_atom(field) -> put_entry_relation(entry, parents, field, update, source, false)
      _ -> entry
    end
  end

  # `source` is the form's changeset at the same level as `data`. A row is
  # found by the form's index, which counts the rows the form shows, and then
  # in the entry by its id. A path can be older than the rows (a processing
  # job carries it), so a row takes the relation only while its form row
  # holds it.
  defp put_entry_relation(%{} = data, [], field, update, source, row?) do
    value = update.(Map.get(data, field))
    if row? and not holds_relation?(source, field, value), do: data, else: Map.put(data, field, value)
  end

  defp put_entry_relation(%{} = data, [key, index | rest], field, update, %Changeset{} = source, _row?)
       when is_atom(key) and is_integer(index) do
    with rows when is_list(rows) <- Map.get(data, key),
         form_rows when is_list(form_rows) <- Map.get(source.changes, key, Map.get(source.data, key)),
         %{} = row <- form_row_at(form_rows, index),
         row = Changeset.change(row),
         id when not is_nil(id) <- Changeset.get_field(row, :id),
         at when is_integer(at) <- Enum.find_index(rows, &(Map.get(&1, :id) == id)) do
      Map.put(data, key, List.update_at(rows, at, &put_entry_relation(&1, rest, field, update, row, true)))
    else
      _ -> data
    end
  end

  defp put_entry_relation(%{} = data, [key | rest], field, update, %Changeset{} = source, _row?) when is_atom(key) do
    with %{} = nested <- Map.get(data, key),
         false <- is_struct(nested, Ecto.Association.NotLoaded),
         %{} = row <- SubformHelpers.current_entries(source, key) do
      Map.put(data, key, put_entry_relation(nested, rest, field, update, Changeset.change(row), true))
    else
      _ -> data
    end
  end

  defp put_entry_relation(data, _path, _field, _update, _source, _row?), do: data

  defp holds_relation?(%Changeset{} = row, field, value) do
    fk = "#{field}_id"

    case Enum.find(Map.keys(row.data), &(is_atom(&1) and Atom.to_string(&1) == fk)) do
      nil -> false
      key -> Changeset.get_field(row, key) == (value && Map.get(value, :id))
    end
  end

  defp maybe_full_rerender_live_preview(
         %{assigns: %{has_blocks?: false, live_preview_active?: true}} = socket,
         true
       ) do
    # Non-block schemas have no block fields to collect from, so this renders
    # now, under the same cache key. "rerender" carries the whole document;
    # "update" would carry only `<main>`.
    changeset = socket.assigns.form.source
    updated_entry_assocs = socket.assigns.updated_entry_assocs
    schema = socket.assigns.schema
    cache_key = socket.assigns.live_preview_cache_key

    LivePreview.rerender(schema, changeset, cache_key, updated_entry_assocs)

    socket
  end

  defp maybe_full_rerender_live_preview(%{assigns: %{has_blocks?: true}} = socket, true) do
    Preview.queue(socket, :live_preview_full_rerender, 0)
  end

  defp maybe_assign_block_map(socket) do
    blocks = socket.assigns.form_blueprint.blocks

    socket
    |> assign_new(:block_map, fn -> build_block_map(socket) end)
    |> assign_new(:block_changesets, fn -> Map.new(blocks, &{&1.name, nil}) end)
    |> assign_new(:collected_blocks, fn -> %{} end)
    |> assign_new(:starting_templates, fn -> starting_templates(socket) end)
  end

  # The templates each block field offers to start from, by field name (see
  # `Brando.Content.StartingTemplates`). Looked up once, here, and only for a
  # field that starts out empty: a field with blocks never shows them. The
  # block fields themselves mount later and stay free of queries.
  defp starting_templates(%{assigns: %{has_blocks?: false}}), do: %{}

  defp starting_templates(%{assigns: %{schema: schema, form_blueprint: form_blueprint, entry: entry}}) do
    for %{name: name, opts: opts} <- form_blueprint.blocks,
        Map.get(entry, :"entry_#{name}") in [nil, []],
        into: %{} do
      {name, Brando.Content.StartingTemplates.list(schema, opts[:template_namespace])}
    end
  end

  defp assign_block_map(socket) do
    blocks = socket.assigns.form_blueprint.blocks

    socket
    |> assign(:block_map, build_block_map(socket))
    |> assign(:block_changesets, Map.new(blocks, &{&1.name, nil}))
  end

  # Every change to the form goes through here, so the block fields a
  # `hidden:`/`show_if:` option hides (e.g. `hidden: {:type, :external_link}`)
  # follow the form. They are kept as their own assign rather than read from
  # `@form` in the template: `assign/3` only marks it changed when the list
  # does, so a keystroke doesn't re-render every block field. Hidden block
  # fields stay mounted, since saving waits for each one's changesets.
  #
  # The embedded rows a browser event names later are those drawn here.
  defp put_form(socket, form, delivery \\ :now) do
    before = socket.assigns[:rows]
    {socket, changeset} = EntryRows.drawn(socket, form.source)
    form = if changeset == form.source, do: form, else: %{form | source: changeset, params: changeset.params}

    hidden_block_fields =
      case socket.assigns do
        %{form_blueprint: %{blocks: blocks}} ->
          for %{name: name, opts: opts} <- blocks, Visibility.hidden?(opts, form), do: name

        _ ->
          []
      end

    socket
    |> assign(:form, form)
    |> assign_fields_seed(delivery)
    |> TranslationFill.assign_visibility()
    |> assign(:hidden_block_fields, hidden_block_fields)
    |> assign(:undrawn_errors, undrawn_errors(socket, form))
    |> assign(:loose_rows, UnsavedRows.loose(socket))
    |> follow_rows(before)
    |> assign_header_status(form)
  end

  # An open drawer, and an upload or a copy under way, name the row they are
  # for by its place in an embedded list (`EntryRows.follow/3`).
  defp follow_rows(socket, before) do
    if is_nil(before) or before.rev == EntryRows.state(socket).rev,
      do: socket,
      else: socket |> follow_uploads(before) |> follow_drawers(before)
  end

  defp follow_drawers(socket, before) do
    for name <- [:edit_image, :edit_file, :edit_video, :image_editor_target, :image_editor_copy_of],
        target = socket.assigns[name],
        reduce: socket,
        do: (socket -> assign(socket, name, follow_row(socket, target, before)))
  end

  defp follow_uploads(%{assigns: %{video_uploads: uploads}} = socket, before) when uploads != %{} do
    uploads =
      Map.new(uploads, fn {ref, %{edit_video: edit_video, rows: rows} = target} ->
        followed = follow_row(socket, Map.put(edit_video, :rows, rows), before)
        {ref, %{target | edit_video: %{edit_video | path: followed.path}, rows: followed.rows}}
      end)

    assign(socket, :video_uploads, uploads)
  end

  defp follow_uploads(socket, _), do: socket

  defp follow_row(socket, %{path: [field | _] = path} = target, before) do
    if EntryRows.field?(socket, field) and is_nil(Map.get(target, :block_target)),
      do: name_target_rows(socket, %{target | path: EntryRows.follow(socket, before, path)}),
      else: target
  end

  defp follow_row(_, target, _), do: target

  # A copy or an upload checks that its rows are still there (`same_rows?/2`)
  defp name_target_rows(socket, %{path: path, rows: _} = target) do
    rows = path_row_keys(socket.assigns.form.source, path)
    if :gone in rows, do: target, else: %{target | rows: rows}
  end

  defp name_target_rows(_, target), do: target

  # A save, recovery or row/asset operation needs its new DOM in the
  # same response as the event that uses it (scroll to an error, focus a
  # new row, remount a widget). A fresh reference invalidates any typing
  # update still queued for the previous form, even after a reset to the
  # very same values.
  defp assign_fields_seed(socket, delivery) do
    if Phoenix.Component.changed?(socket, :fields_seed) or
         (delivery == :now and Phoenix.Component.changed?(socket, :form)) or
         not is_map_key(socket.assigns, :fields_seed) do
      assign(socket, :fields_seed, %{ref: make_ref(), form: socket.assigns.form})
    else
      socket
    end
  end

  # Reading the changing form in the template, even just to pass it to
  # Fields, would put every block in the browser patch. On a keystroke
  # send the final form once: a shared edit can both change a value and
  # recheck its errors. The frontend editor renders its one field here.
  defp update_fields(socket) do
    if pending_fields?(socket) do
      send_update(Fields, id: socket.assigns.id, ref: socket.assigns.fields_seed.ref, form: socket.assigns.form)
    end

    socket
  end

  defp pending_fields?(socket) do
    is_nil(socket.assigns[:frontend_edit]) and Phoenix.Component.changed?(socket, :form) and
      not Phoenix.Component.changed?(socket, :fields_seed)
  end

  # A field this form does not draw has no input to show a failed save's
  # error under: the save's alert names it (`push_errors/5`). Its messages
  # also go in a hidden error container under the field's id, as a drawn
  # field's would, so `Brando.Test.form_errors/2` reads them.
  defp undrawn_errors(
         %{assigns: %{form_blueprint: blueprint, schema: schema}},
         %{source: %Changeset{action: action} = changeset} = form
       )
       when action in [:insert, :update] do
    {_drawn, undrawn} = split_error_keys(changeset, blueprint, schema)

    for key <- undrawn,
        do: {form[key].id, ErrorTranslator.undrawn_messages(changeset, key, &Primitives.translate_error/1)}
  end

  defp undrawn_errors(_socket, _form), do: []

  # The heading's status control reads these instead of `@form`, so a
  # keystroke in another field doesn't re-render it: `assign/3` marks them
  # changed only when the status, its errors or the choices do.
  defp assign_header_status(%{assigns: %{status_field: field}} = socket, form) when not is_nil(field) do
    %{source: changeset} = form

    socket
    |> assign(:status_input_name, "#{form.name}[#{field}]")
    |> assign(:status_error_id, "#{form[field].id}-error")
    |> assign(:status_errors, status_errors(socket, form[field]))
    |> assign(:entry_status, Changeset.get_field(changeset, field))
    |> assign(
      :status_options,
      EntryHeader.status_options(Map.get(changeset.data, field), socket.assigns.can_publish?)
    )
  end

  defp assign_header_status(socket, _form), do: socket

  # No radio is posted while no status is chosen, so `used_input?/1`, which
  # gates the other fields' errors, never holds for a missing one. Its error
  # shows from the save it failed until a status is chosen.
  defp status_errors(socket, field) do
    shown? =
      Phoenix.Component.used_input?(field) or field.form.source.action in [:insert, :update] or
        Map.get(socket.assigns, :status_errors, []) != []

    if shown?, do: Enum.map(field.errors, &Primitives.translate_error/1), else: []
  end

  defp build_block_map(%{assigns: %{has_blocks?: false}}), do: []

  defp build_block_map(%{
         assigns: %{schema: schema, form_blueprint: form_blueprint, entry: entry}
       }) do
    Enum.map(
      form_blueprint.blocks,
      &{
        &1.name,
        Module.concat(schema, &1.name |> to_string() |> Macro.camelize()),
        Map.get(entry, :"entry_#{&1.name}"),
        &1.opts
      }
    )
  end

  defp add_preloads(query_params, schema, form_blueprint, opts \\ [])

  defp add_preloads(query_params, schema, %{query: nil}, opts) do
    default_preloads = Map.get(query_params, :preload, [])
    schema_preloads = Brando.Blueprint.preloads_for(schema, opts)
    preloads = Enum.uniq(schema_preloads ++ default_preloads)

    Map.put(
      query_params,
      :preload,
      preloads
    )
  end

  # if we have a custom form_query, just pass it through.
  defp add_preloads(query_params, _schema, _form, _opts) do
    query_params
  end

  # Runs from `finish_form_update/1`, which the generic `update/2` clause reaches
  # on EVERY parent re-render — Presence diffs included. Everything below except
  # `has_alternates?` is fixed for the life of the component: it comes off the
  # schema module or the form blueprint, neither of which changes after mount.
  # Recomputing it meant five `has_trait` lookups, a `Code.ensure_compiled!` and
  # a transformer map rebuild per diff.
  #
  # Two stay plain assigns, both deliberately:
  #   * `has_alternates?` reads `entry.id`, which is nil until a create form saves;
  #   * `has_meta?` is pre-assigned `false` by `mount/1` so the loading render has
  #     it (the async-load branch returns before this pipeline ever runs), and
  #     `assign_new` would therefore pin it to `false` forever.
  # Both are a single generated `has_trait/1` call, so neither is what this costs.
  defp assign_addon_statuses(%{assigns: %{schema: schema, entry: entry}} = socket) do
    socket
    |> assign_new(:has_blocks?, fn -> schema.has_trait(Brando.Trait.Blocks) end)
    |> assign(:has_meta?, schema.has_trait(Brando.Trait.Meta))
    |> assign_new(:has_revisioning?, fn -> schema.has_trait(Brando.Trait.Revisioned) end)
    |> assign_new(:has_scheduled_publishing?, fn ->
      schema.has_trait(Brando.Trait.ScheduledPublishing)
    end)
    |> assign_new(:has_live_preview?, fn -> check_live_preview(schema) end)
    |> assign_new(:live_preview_targets, fn -> LivePreview.get_targets(schema) end)
    |> assign_new(:live_preview_default_target, fn ->
      if LivePreview.has_live_preview_target(schema), do: LivePreview.get_target_config(schema).name
    end)
    |> assign_transformer_statuses()
    |> assign(
      :has_alternates?,
      (schema.has_trait(Brando.Trait.Translatable) and schema.has_alternates?()) && entry.id
    )
  end

  # The heading's fixed parts, once: the breadcrumb, the tabs without the
  # status input when the heading shows it instead, and whether this user may
  # publish. The title and status follow the entry and the form; see
  # `put_form/2` and the template.
  defp assign_header(%{assigns: %{body_tabs: _}} = socket), do: socket

  defp assign_header(%{assigns: %{schema: schema, form_blueprint: blueprint, layout: layout}} = socket) do
    {tabs, status_field} =
      if layout == :entry,
        do: EntryHeader.lift_status(blueprint.tabs),
        else: {blueprint.tabs, nil}

    socket
    |> assign(:entry_crumbs, EntryHeader.crumbs(schema))
    |> assign(:body_tabs, tabs)
    |> assign(:status_field, status_field)
    |> assign(:can_publish?, BrandoAdmin.Authorization.allowed?(:publish, schema))
  end

  # These two are STATE, not derived facts, and `reset_transformer_changesets/1`
  # owns resetting them after a save. Re-initialising them here would discard any
  # changeset a transformer had already reported if a re-render landed while the
  # form was still collecting them. Initialise once, then leave alone.
  defp assign_transformer_statuses(%{assigns: %{transformer_changesets: _}} = socket), do: socket

  defp assign_transformer_statuses(socket) do
    transformers = extract_transformers(socket.assigns.form_blueprint)

    assign(socket,
      has_transformers?: transformers != [],
      all_transformers_received?: transformers == [],
      transformer_changesets: Map.new(transformers, fn {name, _, _} -> {name, nil} end)
    )
  end

  defp check_live_preview(schema) do
    Code.ensure_compiled!(Brando.live_preview())
    LivePreview.has_live_preview_target(schema)
  end

  defp assign_default_params(%{assigns: %{initial_params: initial_params}} = socket)
       when not is_nil(initial_params) and map_size(initial_params) > 0 do
    assign_new(socket, :default_params, fn -> initial_params end)
  end

  defp assign_default_params(%{assigns: %{form_blueprint: %{default_params: default_params}}} = socket)
       when is_map(default_params) and map_size(default_params) > 0 do
    assign_new(socket, :default_params, fn -> default_params end)
  end

  defp assign_default_params(%{assigns: %{form_blueprint: %{default_params: %{}}}} = socket) do
    assign_new(socket, :default_params, fn -> %{} end)
  end

  defp assign_default_params(%{assigns: %{name: name, schema: schema}}) do
    raise Brando.Exception.BlueprintError,
      message: "Missing form `#{inspect(name)}` for `#{inspect(schema)}`"
  end

  defp force_svelte_remounts(socket, fields \\ []) do
    revision = Map.get(socket.assigns, :tiptap_revision, 0) + 1
    names = if fields == :all, do: :all, else: Enum.map(fields, &to_string/1)

    rich_fields =
      if function_exported?(socket.assigns.schema, :__rich_text_fields__, 0),
        do: socket.assigns.schema.__rich_text_fields__(),
        else: []

    socket =
      Enum.reduce(rich_fields, socket, fn field, current ->
        if names == :all or to_string(field) in names do
          input = current.assigns.form[field]

          push_event(current, "b:tiptap:update", %{
            id: "#{input.id}-rich-text",
            html: input.value || "",
            epoch: current.assigns[:tiptap_epoch],
            revision: revision,
            source: "replacement"
          })
        else
          current
        end
      end)

    socket = assign(socket, :tiptap_revision, revision)
    # A shared entry keystroke only needs the targeted rich-text update
    # above. A global remount would also visit every block editor.
    if pending_fields?(socket), do: socket, else: push_event(socket, "b:component:remount", %{skip_rich_text: true})
  end

  # A value equal to the saved one leaves no change, and the form shows a
  # field's param before its saved value: the param this editor's browser
  # sent for the field goes, or the field keeps showing what it typed.
  defp apply_field_change(cs, %{field: field, value: rows, rows?: true}, _) do
    cs = SubformHelpers.put_entries(cs, field, rows)
    %{cs | params: drop_param(cs.params, field)}
  end

  defp apply_field_change(cs, %{field: field, value: value, assoc?: assoc?}, asset_fk_map) do
    cs =
      if assoc? do
        Changeset.put_assoc(cs, field, value)
      else
        Changeset.put_change(cs, field, value)
      end

    cs = %{cs | params: drop_param(cs.params, field)}

    # If this is an asset FK (e.g. :cover_id), load the record
    # and put it directly on the changeset data (not via put_assoc,
    # which can fail with :on_replace => :update)
    case Map.get(asset_fk_map, field) do
      nil -> cs
      {assoc_field, asset_schema} -> put_loaded_asset(cs, assoc_field, asset_schema, value)
    end
  end

  # A cleared asset: the field shows the record in `data`, so it goes too.
  defp put_loaded_asset(cs, assoc_field, _asset_schema, nil), do: %{cs | data: Map.put(cs.data, assoc_field, nil)}

  defp put_loaded_asset(cs, assoc_field, asset_schema, value) do
    case Brando.Repo.get(asset_schema, value) do
      nil ->
        cs

      record ->
        updated_data = Map.put(cs.data, assoc_field, record)
        %{cs | data: updated_data}
    end
  end

  # Maps FK fields (e.g. :cover_id) to {assoc_field, schema_module}
  # for loading associated records when receiving remote field changes.
  defp build_asset_fk_map(schema) do
    image_fields =
      if function_exported?(schema, :__image_fields__, 0),
        do: Enum.map(schema.__image_fields__(), &{:"#{&1.name}_id", {&1.name, Images.Image}}),
        else: []

    video_fields =
      if function_exported?(schema, :__video_fields__, 0),
        do: Enum.map(schema.__video_fields__(), &{:"#{&1.name}_id", {&1.name, Brando.Videos.Video}}),
        else: []

    file_fields =
      if function_exported?(schema, :__file_fields__, 0),
        do: Enum.map(schema.__file_fields__(), &{:"#{&1.name}_id", {&1.name, Brando.Files.File}}),
        else: []

    Map.new(image_fields ++ video_fields ++ file_fields)
  end

  ## Collection sync
  #
  # Galleries still travel on the field_sync topic. Ordinary inputs and
  # embedded rows are ordered as they are typed by EditSession, including
  # clears and raw casting errors. They never travel on this topic.
  #
  #   * `synced_values`: field => the value the other editors hold, because
  #     we shipped it or received it from them.
  #   * `unshipped_fields`: the fields this editor changed since its last
  #     shipment. The field a `validate` names, any other input whose value
  #     the event changed, and fields the form writes itself (an asset
  #     chosen, a subform row added, `put_local_form/2`).
  #   * `edited_relations`: the has_many, has_one and many_to_many relations
  #     this editor changed since its last save (`RelationRows`). They don't
  #     ship; another editor's save keeps them (`take_saved_entry/1`). Marked
  #     like `unshipped_fields`, and never by a list another editor's
  #     multi-select sent (`put_received_form/2`).
  #   * `replaced_values`: field => values the browser may still show for a
  #     field another editor's change replaced. An event that carries one of
  #     them for a field it does not name is the browser's old form, sent
  #     before the change reached it, and the replacing value is kept.
  #   * `held_remote`: another editor's change to the field this editor is
  #     in. It applies when the editor leaves the field without having
  #     changed it; otherwise what they typed wins and is shipped.
  #   * `field_clocks`: field => the clock of the value the other editors
  #     hold (`stamp/2`, `take_newer/2`).
  #   * `unsent_clocks`: field => the clock of a value this editor holds
  #     back, typed offline and refused by the rich-text check
  #     (`share_recovered/3`). A value older than it doesn't enter the form,
  #     and it is never sent: it protects this form alone.

  # Ships the fields this editor changed since its last shipment. Used on
  # field blur and focus, save, and after an asset, a multi-select or a
  # subform row change.
  # A field whose value the rich-text check refused doesn't ship
  # (`pending_changes/1`) and stays unshipped: it is still this editor's
  # edit, which another editor's save keeps (`unsaved_edits/6`), and ships
  # once corrected.
  defp ship_all_field_changes(socket) do
    entry = socket.assigns[:entry]

    if entry && entry.id && socket.assigns[:singular] && not SharedText.copy?(socket) do
      socket = apply_held_remote(socket)

      pending =
        if MapSet.size(unshipped_fields(socket)) > 0 and may_update?(socket), do: pending_changes(socket), else: []

      {changes, socket} = stamp(pending, socket)
      changeset = socket.assigns.form.source

      if changes != [], do: broadcast_field_changes(socket, entry.id, changes, nil)

      socket
      |> mark_synced(changes)
      |> assign(:unshipped_fields, MapSet.filter(unshipped_fields(socket), &Brando.RichText.refused?(changeset, &1)))
      |> broadcast_dirty_fields()
    else
      socket
    end
  end

  # A joining editor loaded the saved entry. It gets every unsaved value the
  # editors hold, as we know them (`synced_values`, which our own changes
  # have just joined), addressed to it alone: the editors who already have
  # them would otherwise take back values they have since changed. A change
  # held for the field we are in goes as the others have it, not as our
  # form still shows it.
  defp ship_fields_to(socket, user_id) do
    entry = socket.assigns[:entry]

    if entry && entry.id && not SharedText.copy?(socket) && may_update?(socket) do
      {_fields, belongs_to} = sync_fields(socket)

      changes =
        socket
        |> synced_values()
        |> Enum.sort()
        |> Enum.map(fn {field, value} ->
          %{field: field, value: value, assoc?: field in belongs_to, clock: clock(socket, field)}
        end)

      clocks = field_clocks(socket)

      if changes != [] or clocks != %{},
        do: broadcast_field_changes(socket, entry.id, changes, user_id, clocks)
    end

    socket
  end

  defp broadcast_field_changes(socket, entry_id, changes, to, clocks \\ nil) do
    Phoenix.PubSub.broadcast(
      Brando.pubsub(),
      Brando.Tenant.Topic.entry("field_sync", socket.assigns.schema, entry_id),
      {:fields_shipped,
       %{
         changes: changes,
         clocks: clocks,
         user_id: socket.assigns.current_user.id,
         tab: BrandoAdmin.Presence.tab(),
         to: to
       }}
    )
  end

  # A saved entry joins the same session with or without block fields.
  # The other editors reply with their field presence and collections.
  defp announce_join(%{assigns: %{entry: %{id: id} = entry}} = socket) when not is_nil(id) do
    if connected?(socket) do
      Phoenix.PubSub.broadcast(
        Brando.pubsub(),
        Brando.Tenant.Topic.entry("field_sync", entry.__struct__, id),
        {:editor_joined, %{user_id: socket.assigns.current_user.id, tab: BrandoAdmin.Presence.tab(), part: :fields}}
      )
    end

    socket |> follow_saves() |> join_text()
  end

  defp announce_join(socket), do: socket

  # The LiveView subscribes to the entry its URL names. A settings screen
  # finds its entry itself, and shows another one after the content language
  # changes, so its form asks for the notices of other editors' saves.
  defp follow_saves(%{assigns: %{layout: :settings, schema: schema, entry: %{id: id}}} = socket) do
    topic = Brando.Tenant.Topic.entry("field_sync", schema, id)
    previous = socket.assigns[:saves_topic]

    cond do
      not connected?(socket) or topic == previous ->
        socket

      topic in Registry.keys(Brando.pubsub(), self()) ->
        socket

      true ->
        if previous, do: Phoenix.PubSub.unsubscribe(Brando.pubsub(), previous)
        Phoenix.PubSub.subscribe(Brando.pubsub(), topic)
        assign(socket, :saves_topic, topic)
    end
  end

  defp follow_saves(socket), do: socket

  defp join_text(socket) do
    {socket, changes} = SharedText.join(socket)

    socket
    |> apply_remote(changes)
    |> FrontendEditor.unless_frontend(&Drafts.init/1)
    |> assign(:draft_token, Drafts.token(socket))
    |> take_waiting()
  end

  defp collection?(%{assigns: %{collection_fields: fields}}, field), do: field in fields
  defp collection?(%{assigns: %{schema: schema}}, field), do: field in collection_fields(schema)

  defp collection_fields(schema), do: for({field, :gallery} <- asset_field_kinds(schema), do: field)

  # The fields this editor changed whose value the other editors don't
  # hold. A field typed back to what they hold has nothing to ship, and
  # neither has one cleared or typed into that didn't cast (`uncast?/2`).
  # Nor has a field this editor may not change (`LockedFields`), whatever put
  # it in the form (a recovery copy, another tab's): an editor it is not
  # locked for would take it and could save it. Nor has a value the form's
  # rich-text check refused (`Brando.RichText.refused?/2`), in the field or
  # in one of its rows: the others keep the last value it sent until the
  # editor corrects it, which ships as any edit.
  defp pending_changes(socket) do
    changeset = socket.assigns.form.source
    synced = synced_values(socket)
    {_fields, belongs_to} = sync_fields(socket)
    locked = locked_keys(socket)

    for field <- socket |> unshipped_fields() |> Enum.sort(),
        collection?(socket, field),
        field not in locked,
        not Sensitive.field?(changeset.data.__struct__, field),
        not uncast?(changeset, field),
        not Brando.RichText.refused?(changeset, field),
        %{value: value} = change <- List.wrap(field_change(changeset, field, belongs_to)),
        Sensitive.safe?(value),
        value != Map.get(synced, field, Map.get(changeset.data, field)),
        do: change
  end

  @doc """
  What a refused event does here (`BrandoAdmin.Authorization.Events.refuse/3`).
  A refused drawer save still closes the drawer: the browser has hidden it, and
  the form's save waits for it. Nothing to tell: only looking is left.
  """
  def __event_refused__("save_image", socket), do: close_refused_drawer(socket, :editing_image?)
  def __event_refused__("save_video", socket), do: close_refused_drawer(socket, :editing_video?)
  def __event_refused__("save_file", socket), do: close_refused_drawer(socket, :editing_file?)
  def __event_refused__(_event, _socket), do: nil

  defp close_refused_drawer(socket, flag), do: socket |> assign(flag, false) |> assign_drawer_recovery_state()

  # A drawer save the event check let through, which the asset's context
  # refuses: a grant to change the entry, none to change the asset. The drawer
  # closes as for a refused event, and the entry keeps what was typed in it.
  # Closing the drawer submits it, so one that only looked is refused too:
  # that closes without a word.
  defp refused_drawer_save(socket, type, changeset) do
    if drawer_changed?(changeset, type),
      do: send(self(), {:toast, gettext("You do not have permission for this action.")})

    {:noreply, close_refused_drawer(socket, :"editing_#{type}?")}
  end

  # What the editor changed in the drawer, not what a save fills in (who and
  # when). A translated field comes back with every language, blank where the
  # asset has none: blank is no change, and all blank is none, as stored.
  defp drawer_changed?(%Changeset{data: data} = changeset, type) do
    Enum.any?([:focal | drawer_fields(type)], fn field ->
      Map.has_key?(changeset.changes, field) and
        without_blanks(Changeset.get_field(changeset, field)) != without_blanks(drawer_shown(data, field))
    end)
  end

  # An image with no focal point shows, and sends back, the middle
  defp drawer_shown(%Images.Image{} = image, :focal), do: Images.Focal.of(image)
  defp drawer_shown(data, field), do: Map.get(data, field)

  defp without_blanks(%{} = value) when not is_struct(value) do
    case Map.reject(value, fn {_, v} -> v in [nil, ""] end) do
      empty when empty == %{} -> nil
      present -> present
    end
  end

  defp without_blanks(value), do: value

  # Someone who may not change the entry follows the others and sends nothing,
  # as in a block field: whoever saves a value that reached their form stores
  # it as their own.
  defp may_update?(%{assigns: %{entry: entry, current_user: user}}),
    do: Brando.Authorization.Boundary.may_update?(user, entry)

  # A required field cleared, or a value that didn't cast, is no change,
  # only an error. Shipped, it would be the value the form opened with,
  # which this editor didn't type, so the others keep the last one it sent.
  # A field opened blank ships its clear as usual, and so does one flagged
  # by another rule (a group constraint).
  defp uncast?(changeset, field) do
    not Map.has_key?(changeset.changes, field) and Map.get(changeset.data, field) not in [nil, ""] and
      changeset.errors
      |> Keyword.get_values(field)
      |> Enum.any?(fn {_message, opts} -> opts[:validation] in [:required, :cast] end)
  end

  # A field as it ships: the change, or the saved value when the field was
  # set back to it. A belongs_to association ships only as a change (its
  # foreign key carries the revert).
  defp field_change(changeset, field, belongs_to) do
    assoc? = field in belongs_to

    case Map.fetch(changeset.changes, field) do
      {:ok, value} -> %{field: field, value: without_replaced_rows(value), assoc?: assoc?}
      :error when assoc? -> nil
      :error -> %{field: field, value: Map.get(changeset.data, field), assoc?: false}
    end
  end

  # An embeds_many's change lists the rows it removed as `:replace`
  # changesets, which the receiver can't put (Ecto raises): the rows left are
  # the value, and the receiver's `on_replace` removes the others.
  defp without_replaced_rows([%Changeset{} | _] = rows), do: Enum.reject(rows, &(&1.action == :replace))
  defp without_replaced_rows(value), do: value

  # The fields that sync, and which of them are belongs_to associations.
  # has_many/many_to_many associations hold nested changesets the receiver
  # can't put_assoc, so they don't ship; multi-selects sync those
  # themselves.
  # Computed once per form (`assign_sync_fields/1`).
  defp sync_fields(%Phoenix.LiveView.Socket{assigns: %{sync_fields: sync_fields}}), do: sync_fields
  defp sync_fields(%Phoenix.LiveView.Socket{assigns: %{schema: schema}}), do: compute_sync_fields(schema)
  defp sync_fields(%Phoenix.LiveView.Socket{assigns: %{form: form}}), do: compute_sync_fields(form.source.data.__struct__)

  defp assign_sync_fields(%{assigns: %{schema: schema}} = socket) do
    socket
    |> assign_new(:sync_fields, fn -> compute_sync_fields(schema) end)
    |> assign_new(:collection_fields, fn -> collection_fields(schema) end)
  end

  defp compute_sync_fields(schema) do
    belongs_to =
      Enum.filter(
        schema.__schema__(:associations),
        &match?(%Ecto.Association.BelongsTo{}, schema.__schema__(:association, &1))
      )

    fields = schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields) ++ belongs_to
    {fields -- (unsynced_field_keys(schema) ++ schema.__schema__(:embeds)), belongs_to}
  end

  # Timestamps and block fields never ship as entry fields: blocks sync
  # through their own ops.
  defp unsynced_field_keys(schema) do
    block_fields =
      if function_exported?(schema, :__blocks_fields__, 0) do
        Enum.flat_map(schema.__blocks_fields__(), fn %{name: name} ->
          [name, :"rendered_#{name}", :"entry_#{name}"]
        end)
      else
        []
      end

    [:updated_at, :inserted_at | block_fields]
  end

  # Fields this editor changed.
  defp mark_local(socket, fields), do: mark_local(socket, fields, socket.assigns.form.source)
  defp mark_local(socket, [], _), do: socket

  defp mark_local(socket, fields, changeset) do
    fields = Enum.filter(fields, &(collection?(socket, &1) or Brando.RichText.refused?(changeset, &1)))

    socket
    |> assign(:unshipped_fields, MapSet.union(unshipped_fields(socket), MapSet.new(fields)))
    |> assign(:replaced_values, Map.drop(replaced_values(socket), fields))
  end

  # Relations this editor changed. A relation another editor's save
  # replaced stays replaced while the browser sends the rows it showed
  # before: an edit is in one row (`drop_echoes/5`).
  defp mark_relations(socket, []), do: socket

  defp mark_relations(socket, fields),
    do: assign(socket, :edited_relations, MapSet.union(edited_relations(socket), MapSet.new(fields)))

  # A change the form makes itself (an asset chosen, a subform row added, a
  # recovery copy restored). Order scalar replacements immediately and
  # mark changed collections for delivery.
  # `built_on` is set for a row that a component worked on its own copy of
  # (`replaced_row/2`).
  defp put_local_form(socket, form, mode \\ :edit, built_on \\ nil) do
    drawn = socket.assigns[:rows]

    form =
      if mode == :action do
        socket
        |> keep_omitted(form.source, :action, nil)
        |> check_rich_text(socket, &Brando.RichText.recheck_form/2)
        |> to_form([])
      else
        form
      end

    previous = socket.assigns.form.source
    changed = changed_fields(socket, previous, form.source)

    socket =
      socket
      |> take_rows(form.source, mode, built_on)
      |> SharedText.reset_fields(changed, form.source, mode)
      |> then(&put_form(&1, to_form(put_row_lists(&1, form.source), [])))
      |> follow_changed_rows(drawn)
      |> mark_local(changed)
      |> mark_relations(changed_relations(socket, previous, form.source))

    case socket.assigns[:entry] do
      %{id: id} when not is_nil(id) -> broadcast_dirty_fields(socket)
      _ -> socket
    end
  end

  # What `changeset` changes in the embedded rows. A translation's are the
  # form's opening rows already.
  defp take_rows(socket, _, :translation, _), do: socket
  defp take_rows(socket, changeset, :restore, _), do: UnsavedRows.replace(socket, changeset)
  defp take_rows(socket, changeset, _, built_on), do: EntryRows.take_changeset(socket, changeset, :action, built_on)

  # A custom row input hands back the row it was given with its change in
  # it. What the rest of the row held then is no change.
  defp replaced_row({:replace, key, _}, base) when is_binary(key), do: {key, base}
  defp replaced_row(_, _), do: nil

  # `changeset` with the embedded rows as this form has them now.
  defp put_row_lists(socket, changeset) do
    action = changeset.action

    lists =
      Enum.reject(EntryRows.changes(socket), &(&1.value == :stored and not Map.has_key?(changeset.changes, &1.field)))

    if lists == [], do: changeset, else: %{cast_remote(socket, changeset, lists, %{}) | action: action}
  end

  # A field's value as the form has it. An association is compared as it is
  # held: one the entry didn't preload can't be read through the changeset.
  defp field_value(%Changeset{data: %schema{}} = changeset, field) do
    if schema.__schema__(:association, field),
      do: Map.get(changeset.changes, field, Map.get(changeset.data, field)),
      else: get_field(changeset, field)
  end

  # A value the form wrote itself, with no event from the browser to follow
  # (AI text, an uploaded video, an image copy): ship it now. Its rich text
  # is checked as a `validate` checks it (`cast_entry_edit/7`): a value the
  # check refuses stays this editor's (`pending_changes/1`).
  defp put_written_form(socket, form) do
    changeset = check_rich_text(form.source, socket, &Brando.RichText.recheck_form/2)

    socket
    |> put_local_form(to_form(changeset, []))
    |> Drafts.dirty()
    |> ship_all_field_changes()
  end

  defp changed_fields(socket, previous, changeset) do
    {fields, _belongs_to} = sync_fields(socket)
    Enum.filter(fields, &(field_value(previous, &1) != field_value(changeset, &1)))
  end

  # The relations `changeset` changed that aren't marked as this editor's yet.
  defp changed_relations(socket, previous, changeset) do
    edited = edited_relations(socket)

    for field <- relation_fields(socket),
        not MapSet.member?(edited, field),
        RelationRows.rows(previous, field) != RelationRows.rows(changeset, field),
        do: field
  end

  # Another editor's multi-select picks (`multi_select_changed`): the list
  # is theirs now, not an edit of this editor's.
  defp put_received_form(socket, form) do
    previous = socket.assigns.form.source

    received =
      for field <- relation_fields(socket),
          RelationRows.rows(previous, field) != RelationRows.rows(form.source, field),
          do: field

    socket
    |> put_form(form)
    |> assign(:edited_relations, MapSet.difference(edited_relations(socket), MapSet.new(received)))
    |> drop_conflicts(received)
  end

  # A `validate` from this editor's browser: the field it names (a relation
  # too, by an input in one of its rows), and any other input whose value it
  # changed, are this editor's changes. Fields kept over the browser's old
  # form (`echoed`, `drop_echoes/4`) are not. A replaced field stays
  # replaced while the browser sends what it showed before; it has caught
  # up once it sends anything else.
  defp take_local_edit(socket, previous, changeset, echoed, target, entry_params) do
    {fields, _belongs_to} = sync_fields(socket)
    sent = if is_map(entry_params), do: entry_params, else: %{}
    sent? = &Map.has_key?(sent, Atom.to_string(&1))

    # A kept field can still differ from the form's: the rich-text check
    # stores a value another editor typed as browsers parse it.
    edited =
      for field <- fields,
          field not in echoed,
          field == target or (sent?.(field) and field_value(previous, field) != field_value(changeset, field)),
          do: field

    relations = locally_edited_relations(socket, previous, changeset, target, sent?)
    replaced = Map.filter(replaced_values(socket), fn {field, _} -> field in echoed or not sent?.(field) end)
    uncast = still_uncast(socket, fields, changeset, target)

    socket
    |> assign(:replaced_values, replaced)
    |> assign(:uncast_fields, uncast)
    |> mark_local(edited, changeset)
    |> mark_relations(relations)
  end

  defp locally_edited_relations(socket, previous, changeset, target, sent?) do
    edited_relations = edited_relations(socket)

    for field <- relation_fields(socket),
        not MapSet.member?(edited_relations, field),
        field == target or
          (sent?.(field) and RelationRows.rows(previous, field) != RelationRows.rows(changeset, field)),
        do: field
  end

  # Keep local errors across a form rebuild, including inputs the session
  # cannot share and changes seen for the first time at submit.
  defp still_uncast(socket, fields, changeset, target) do
    for field <- fields,
        field == target or MapSet.member?(uncast_fields(socket), field),
        Keyword.has_key?(changeset.errors, field),
        not Map.has_key?(changeset.changes, field),
        into: MapSet.new(),
        do: field
  end

  # What a `validate` changed is this editor's edit; a recovered form is not
  # one, except in the fields typed into while the tab was offline.
  defp settle_edit(false = _recovery?, socket, changeset, edit) do
    %{previous: previous, echoed: echoed, target: target, entry_params: entry_params} = edit

    {changeset, take_local_edit(socket, previous, changeset, echoed, target, entry_params), []}
  end

  # Relations don't ship. When the entry's rows changed since the form was
  # built (`_relation_bases`), a browser still showing that base takes the
  # saved rows. If both changed, the form keeps the recovered rows and
  # asks which to keep (`relation_conflicts`), and keeps asking
  # after another reconnect (`conflict_bases`). A page rendered without
  # bases asks nothing.
  defp settle_edit(true = _recovery?, socket, changeset, %{previous: previous, params: params}) do
    offline = offline_fields(socket, params)
    relations = relation_fields(socket)
    differs? = &(RelationRows.rows(previous, &1) != RelationRows.rows(changeset, &1))
    recovered = for field <- relations, field in offline or differs?.(field), do: field
    bases = recovered_bases(params)
    entry = socket.assigns.entry

    conflict_bases =
      for field <- recovered,
          field not in relation_conflicts(socket),
          differs?.(field),
          base = bases[Atom.to_string(field)],
          is_binary(base),
          base != RelationRows.base(entry, field),
          into: %{},
          do: {field, base}

    # A fresh disconnect clears __offline_edits. A conflict left unanswered
    # still counts as an edit, even if the editor typed the original value.
    unanswered = List.wrap(params["_relation_conflicts"])

    unchanged =
      for {field, base} <- conflict_bases,
          field not in offline,
          Atom.to_string(field) not in unanswered,
          not Keyword.has_key?(changeset.errors, field),
          not RelationRows.invalid?(changeset, field),
          RelationRows.base(changeset, field) == base,
          do: field

    changeset = Enum.reduce(unchanged, changeset, &keep_field(&2, previous, &1))
    recovered = recovered -- unchanged
    conflict_bases = Map.drop(conflict_bases, unchanged)
    conflicts = Enum.filter(recovered, &Map.has_key?(conflict_bases, &1))

    socket =
      socket
      |> mark_relations(recovered)
      |> update(:relation_conflicts, &(&1 ++ conflicts))
      |> update(:conflict_bases, &Map.merge(&1, conflict_bases))

    # The recovered rows are the tab's own, as before the reconnect
    changeset = keep_received(socket, previous, changeset, offline)
    {changeset, socket, offline -- relations}
  end

  # A recovered form keeps what the other editors sent this tab since it
  # loaded, except in the fields typed into while it was offline.
  defp keep_received(socket, previous, changeset, offline) do
    socket
    |> synced_values()
    |> Map.keys()
    |> Kernel.--(offline)
    |> Enum.reduce(changeset, fn field, changeset ->
      if field_value(changeset, field) == field_value(previous, field),
        do: changeset,
        else: keep_field(changeset, previous, field)
    end)
  end

  # The entry fields typed into while the tab was offline, which the Form
  # hook lists in the recovered form (`__offline_edits`, input names).
  defp offline_fields(socket, params) do
    singular = socket.assigns.singular

    params
    |> offline_inputs()
    |> Enum.flat_map(fn name ->
      case Regex.run(~r/^#{Regex.escape(singular)}\[([^\]]+)\]/, name) do
        [_, key] -> List.wrap(target_field(socket, singular, [singular, key]))
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp offline_inputs(params), do: String.split(params["__offline_edits"] || "", " ", trim: true)

  # After a recovery, what the tab holds reaches the others: fields typed
  # into offline as fresh edits, which win, and other recovered values that
  # differ from the saved entry with the oldest clock, `{0, tab}`, so they
  # fill fields nobody else holds and lose to every real edit. Otherwise a
  # value restored in a tab that was alone would be in nobody else's form,
  # and their save would revert it.
  #
  # A recovered value whose field has a newer clock known (the others sent
  # it with their join reply, but no value: they saved since) is older than
  # the saved entry, and the field goes back to the saved value. A value the
  # rich-text check refuses stays in this tab, as in `pending_changes/1`,
  # marked as this editor's unshipped edit, so another editor's save keeps
  # it (`unsaved_edits/6`) and it ships once corrected.
  #
  # A refused value typed offline gets a clock stamped now, as an offline
  # value that ships does, but kept apart (`unsent_clocks`): a value from
  # before the recovery, in a join reply that arrives after it, doesn't
  # replace it (`receive_field_changes/2`), and a real edit made since
  # wins. A refused value typed before the tab went offline gets none: an
  # edit another editor made meanwhile is newer.
  defp share_recovered(socket, offline, entry_params) do
    changeset = socket.assigns.form.source

    refused_offline =
      for field <- offline, collection?(socket, field), Brando.RichText.refused?(changeset, field), do: %{field: field}

    {unsent, _socket} = stamp(refused_offline, socket)

    socket =
      socket
      |> assign(:unsent_clocks, Map.merge(unsent_clocks(socket), Map.new(unsent, &{&1.field, &1.clock})))
      |> mark_local(offline ++ refused_recovered(socket, entry_params))
      |> ship_all_field_changes()

    entry = socket.assigns[:entry]

    if entry && entry.id && is_map(entry_params) && may_update?(socket) do
      changeset = socket.assigns.form.source
      synced = synced_values(socket)
      {fields, belongs_to} = sync_fields(socket)
      tab = BrandoAdmin.Presence.tab()

      recovered =
        for field <- fields,
            collection?(socket, field),
            not Sensitive.field?(changeset.data.__struct__, field),
            Map.has_key?(entry_params, Atom.to_string(field)),
            not Map.has_key?(synced, field),
            not Brando.RichText.refused?(changeset, field),
            %{value: value} = change <- List.wrap(field_change(changeset, field, belongs_to)),
            Sensitive.safe?(value),
            value != Map.get(changeset.data, field),
            do: Map.put(change, :clock, {0, tab})

      {outdated, changes} = Enum.split_with(recovered, &(clock(socket, &1.field) > &1.clock))
      socket = restore_saved(socket, Enum.map(outdated, & &1.field))

      if changes != [], do: broadcast_field_changes(socket, entry.id, changes, nil)

      clocks =
        Enum.reduce(changes, field_clocks(socket), &Map.update(&2, &1.field, &1.clock, fn c -> max(c, &1.clock) end))

      socket
      |> mark_synced(changes)
      |> assign(:field_clocks, clocks)
    else
      socket
    end
  end

  # The recovered fields whose value the rich-text check refuses, other than
  # those holding a value received from the other editors.
  defp refused_recovered(socket, entry_params) when is_map(entry_params) do
    changeset = socket.assigns.form.source
    synced = synced_values(socket)
    {fields, _belongs_to} = sync_fields(socket)

    for field <- fields,
        Map.has_key?(entry_params, Atom.to_string(field)),
        not Map.has_key?(synced, field),
        Brando.RichText.refused?(changeset, field),
        do: field
  end

  defp refused_recovered(_socket, _entry_params), do: []

  # The entry field `_target` names (`["page", "title"]` or a path into a
  # subform, `["page", "items", "0", "name"]`, which names the relation). A
  # relation's drop or sort param names the relation: a row removed or moved
  # is this editor's edit, never the browser's old form (`drop_echoes/4`).
  defp target_field(socket, singular, [singular, key | _]) do
    {fields, _belongs_to} = sync_fields(socket)
    fields = fields ++ relation_fields(socket) ++ EntryRows.fields(socket)
    Enum.find(fields, &(Atom.to_string(&1) == key)) || control_target(socket, fields, key)
  end

  defp target_field(_socket, _singular, _target), do: nil

  # A `_target` naming a synced relation's drop or sort param: a row removed
  # or moved by the browser rather than typed into
  defp row_control?(%{assigns: %{singular: singular}} = socket, [singular, key | _]) do
    {fields, _belongs_to} = sync_fields(socket)
    control_target(socket, fields ++ EntryRows.fields(socket), key) != nil
  end

  defp row_control?(_socket, _target), do: false

  defp control_target(socket, fields, key),
    do: Enum.find(fields, &(key in PendingRows.control_params(socket.assigns.schema, &1)))

  # A replaced field that arrives with a value the browser showed before the
  # change replaced it, in an event that does not name it, is the browser's
  # old form: the replacing value stays. Returns the fields kept.
  defp drop_echoes(changeset, previous, replaced, target) do
    Enum.reduce(replaced, {changeset, []}, fn {field, stale}, {changeset, echoed} ->
      value = field_value(changeset, field)

      if field != target and value in stale and value != field_value(previous, field),
        do: {keep_field(changeset, previous, field), [field | echoed]},
        else: {changeset, echoed}
    end)
  end

  defp keep_fields({changeset, echoed}, previous, fields),
    do: {Enum.reduce(fields, changeset, &keep_field(&2, previous, &1)), echoed}

  # The relations another editor's save replaced (`take_saved_entry/2`)
  # after the form the browser sent was drawn: the form revision it carries
  # (`_form_rev`) is older. A keystroke typed in that window is in a form
  # the browser then redraws; while its input has focus it keeps the text
  # and sends it again with the next keystroke.
  defp stale_relations(socket, params), do: RelationRows.stale(taken_relations(socket), params)

  defp keep_field(changeset, previous, field) do
    changes =
      case Map.fetch(previous.changes, field) do
        {:ok, value} -> Map.put(changeset.changes, field, value)
        :error -> Map.delete(changeset.changes, field)
      end

    errors = Keyword.delete(changeset.errors, field)
    # A row the cast refused in another field keeps the changeset refused:
    # the repo raises for an invalid embed in a valid changeset
    valid? = errors == [] and Enum.all?(Map.values(changes), &valid_change?/1)

    %{changeset | changes: changes, errors: errors, valid?: valid?, params: drop_param(changeset.params, field)}
  end

  # The form shows a field's param before its saved value, so a field put
  # back to its saved value has to lose the param the browser sent for it.
  defp drop_param(%{} = params, field), do: Map.delete(params, Atom.to_string(field))
  defp drop_param(params, _field), do: params

  # Another editor's changes. The field this editor is in is held until it
  # leaves it (`apply_held_remote/1`); the rest apply now, except a value
  # older than one this editor holds back (`unsent_clocks`): the others hold
  # it, this form keeps its own.
  # A change to a field this editor may not change (`LockedFields`), from an
  # editor it isn't locked for, doesn't enter the form: its save keeps what
  # the form has (the entry's value, or a working copy's or translation's).
  defp receive_field_changes(socket, changes) do
    locked = locked_keys(socket)
    changes = Enum.reject(changes, &(&1.field in locked))
    {changes, socket} = take_newer(changes, socket)
    unsent = unsent_clocks(socket)
    {outdone, changes} = Enum.split_with(changes, &(Map.get(&1, :clock, {0, ""}) <= Map.get(unsent, &1.field, {0, ""})))
    {held, changes} = Enum.split_with(changes, &focused_field?(socket, &1.field))

    socket
    |> apply_remote(changes)
    |> mark_synced(held ++ outdone)
    |> assign(:held_remote, Map.merge(held_remote(socket), Map.new(held, &{&1.field, &1})))
  end

  # Cast raw operations through the Blueprint, including an empty required
  # field or a date Ecto cannot cast. The other changes can include rows
  # and picker state that cannot be reconstructed from this event.
  defp cast_remote(socket, previous, changes, assets) do
    {ordered, collections} = Enum.split_with(changes, & &1[:ordered?])
    current = Enum.reduce(collections, previous, &apply_field_change(&2, &1, assets))

    if ordered == [] do
      current
    else
      schema = current.data.__struct__
      fields = Enum.map(ordered, & &1.field)
      columns = Enum.reject(schema.__schema__(:fields) -- schema.__schema__(:embeds), &Sensitive.field?(schema, &1))
      params = Map.take(current.params || %{}, Enum.map(columns, &to_string/1))
      {stored, ordered} = Enum.split_with(ordered, &(&1.value == :stored and &1[:list?] == true))
      params = Enum.reduce(ordered, params, &Map.put(&2, to_string(&1.field), &1.value))
      # A row's own data can hold what a component put there
      lists = EntryRows.base_lists(socket)

      current = %{
        current
        | data: Map.merge(current.data, lists),
          params: Map.drop(current.params || %{}, Enum.map(stored, &to_string(&1.field)))
      }

      checked = schema.changeset(current.data, params, socket.assigns.current_user)
      checked = check_rich_text(checked, socket, &Brando.RichText.validate_form/2)
      checked = EntryRows.dress_changes(socket, checked, ordered)
      changes = Map.merge(Map.drop(current.changes, fields), Map.take(checked.changes, fields))
      # Recasting a column can change an error on a different column
      # (publication and expiry). Other rows and private inputs were not cast.
      columns = Enum.uniq(columns ++ fields)
      errors = Keyword.drop(current.errors, columns) ++ Keyword.take(checked.errors, columns)
      valid? = errors == [] and Enum.all?(Map.values(changes), &valid_change?/1)
      params = Map.merge(current.params, Map.take(params, Enum.map(fields, &to_string/1)))
      params = Map.drop(params, Enum.map(fields, &"_unused_#{&1}"))
      current = %{current | changes: changes, errors: errors, params: params, valid?: valid?, action: :validate}

      for field <- fields, {name, module} <- [assets[field]], reduce: current do
        cs -> put_loaded_asset(cs, name, module, get_field(cs, field))
      end
    end
  end

  defp apply_remote(socket, changes, delivery \\ :now)
  defp apply_remote(socket, [], _delivery), do: socket

  defp apply_remote(socket, changes, delivery) do
    previous = socket.assigns.form.source
    asset_fk_map = build_asset_fk_map(previous.data.__struct__)
    changeset = cast_remote(socket, previous, changes, asset_fk_map)
    revealed = SharedText.revealed(socket, changeset)
    changeset = cast_remote(socket, changeset, revealed, asset_fk_map)
    changes = changes ++ revealed
    collections = Enum.reject(changes, & &1[:ordered?])
    fields = Enum.map(changes, & &1.field)

    replaced =
      Enum.reduce(collections, replaced_values(socket), fn change, replaced ->
        replace_value(replaced, previous, changeset, change.field)
      end)

    # An asset arrives as its key (`:cover_id`); the relation (`:cover`) is
    # what this editor's own pick reports, the preview merges and the blocks
    # read.
    assets = for field <- fields, {name, _schema} <- [asset_fk_map[field]], do: name
    relations = remote_relations(changeset.data.__struct__, fields)

    socket
    |> put_form(to_form(changeset, []), delivery)
    |> refresh_focused_input(previous, changes)
    |> follow_focused_row(socket.assigns[:rows])
    |> assign(:replaced_values, replaced)
    |> assign(:unshipped_fields, MapSet.difference(unshipped_fields(socket), MapSet.new(fields)))
    |> assign(:uncast_fields, MapSet.difference(uncast_fields(socket), MapSet.new(fields)))
    |> assign(:held_remote, Map.drop(held_remote(socket), fields))
    |> mark_synced(collections)
    |> own_changed_assets(fields)
    |> then(fn socket ->
      if Enum.any?(changes, & &1[:local?]), do: Drafts.dirty(socket), else: socket
    end)
    |> force_svelte_remounts(fields)
    |> put_assets_on_entry(changeset, assets)
    |> put_remote_relations_in_preview(changeset, relations, asset_fk_map)
    |> send_remote_fields_to_blocks(changeset, fields ++ assets)
    |> preview_changed_fields(fields ++ Enum.map(relations, & &1.field))
  end

  # LiveView preserves a focused text input through a patch. A failed
  # submit can focus an empty field just as its author corrects it in
  # another browser. Let the hook replace only the value it still shows.
  defp refresh_focused_input(%{assigns: %{focused_field: name, singular: root}} = socket, previous, changes)
       when is_binary(name) do
    Enum.reduce(changes, socket, fn
      %{ordered?: true, field: key, value: value} = change, socket
      when not is_map_key(change, :local?) and not is_map_key(change, :list?) ->
        before = Map.get(previous.params || %{}, to_string(key), get_field(previous, key))
        refresh_input(socket, name, "#{root}[#{key}]", before, value)

      _, socket ->
        socket
    end)
  end

  defp refresh_focused_input(socket, _, _), do: socket

  # The row this editor is in can have a new place, and so its input a new
  # name. The other editors' lock follows it. A colleague's change to that
  # very input replaces what the editor has not typed over.
  defp follow_focused_row(%{assigns: %{focused_field: name, singular: root}} = socket, %Rows{} = before)
       when is_binary(name) do
    case EntryRows.focused(socket, before, name, root) do
      nil ->
        socket

      {name, from, to} ->
        moved? = name != socket.assigns.focused_field
        socket = assign(socket, :focused_field, name)
        if moved? and socket.assigns.entry.id, do: broadcast_active_field(socket, name)
        refresh_input(socket, name, name, from, to)
    end
  end

  defp follow_focused_row(socket, _), do: socket

  defp refresh_input(socket, name, name, before, value)
       when (is_nil(before) or is_binary(before)) and
              (is_nil(value) or is_binary(value)) do
    push_event(socket, "b:entry_field", %{form: socket.assigns.id, name: name, from: before || "", to: value || ""})
  end

  defp refresh_input(socket, name, field, before, values) when is_map(before) and is_map(values) do
    for {lang, value} <- values, "#{field}[#{lang}]" == name, reduce: socket do
      socket -> refresh_input(socket, name, name, before[lang], value)
    end
  end

  defp refresh_input(socket, _, _, _, _), do: socket

  # A field whose value another editor's change replaced: the browser may
  # still send the value it showed before (`drop_echoes/4`).
  defp replace_value(replaced, previous, changeset, field) do
    stale = field_value(previous, field)

    if stale == field_value(changeset, field),
      do: replaced,
      else: Map.update(replaced, field, [stale], &Enum.take(Enum.uniq([stale | &1]), 5))
  end

  # The preview merges `updated_entry_assocs` over the changeset, so a
  # relation this editor picked earlier would hide the one another editor
  # picked now. An asset's record is in the changeset already
  # (`apply_field_change/3`); another relation loaded in it is the old one,
  # and one not loaded the preview preloads by its key.
  defp put_remote_relations_in_preview(socket, changeset, relations, asset_fk_map) do
    Enum.reduce(relations, socket, fn %{field: name, owner_key: key} = assoc, socket ->
      stale? =
        Map.has_key?(socket.assigns.updated_entry_assocs, name) or
          (not Map.has_key?(asset_fk_map, key) and Ecto.assoc_loaded?(Map.get(changeset.data, name)))

      if stale?,
        do: update_entry_assocs(socket, [name], remote_relation(socket, changeset, assoc, asset_fk_map)),
        else: socket
    end)
  end

  defp remote_relation(socket, changeset, %{field: name, owner_key: key} = assoc, asset_fk_map) do
    if Map.has_key?(asset_fk_map, key),
      do: Map.get(changeset.data, name),
      else: load_relation(socket, assoc, Changeset.get_field(changeset, key))
  end

  # A relation a select sets (`update_relation: {relation, fetcher}`) is
  # fetched as this editor's own pick is (`Select.fetch_relation/2`, with the
  # option's value as the browser sends it), so it has what the fetcher
  # preloads; another is loaded by its key.
  defp load_relation(_socket, _assoc, nil), do: nil

  defp load_relation(socket, %{field: name, owner_key: key, related: related, related_key: related_key}, value) do
    case relation_fetcher(socket.assigns[:form_blueprint], key, name) do
      nil -> Brando.Repo.get_by(related, [{related_key, value}])
      fetcher -> Select.fetch_relation(to_string(value), fetcher)
    end
  end

  # The relations the preview merges over the changeset, rebuilt when the
  # form's changeset is replaced wholesale (a revision, a recovery copy, a
  # translation, the entry reloaded): only a relation the changeset holds
  # for another key than its own, loaded for that key. The rest the preview
  # reads from the changeset, as at mount.
  defp rebuild_preview_relations(socket) do
    changeset = socket.assigns.form.source
    schema = changeset.data.__struct__

    relations =
      for name <- schema.__schema__(:associations),
          %Ecto.Association.BelongsTo{} = assoc <- [schema.__schema__(:association, name)],
          stale_relation?(changeset, assoc),
          into: %{},
          do: {name, load_relation(socket, assoc, Changeset.get_field(changeset, assoc.owner_key))}

    assign(socket, :updated_entry_assocs, relations)
  end

  defp stale_relation?(changeset, %{field: name, owner_key: key, related_key: related_key}) do
    case Map.get(changeset.data, name) do
      %Ecto.Association.NotLoaded{} -> false
      nil -> not is_nil(Changeset.get_field(changeset, key))
      held -> Map.get(held, related_key) != Changeset.get_field(changeset, key)
    end
  end

  defp relation_fetcher(%BlueprintForms.Form{} = form_blueprint, key, relation) do
    with %BlueprintForms.Input{name: ^key, type: :select, opts: opts} <- BlueprintForms.get_field(key, form_blueprint),
         {^relation, fetcher} when is_function(fetcher, 1) <- Keyword.get(opts, :update_relation) do
      fetcher
    else
      _ -> nil
    end
  end

  defp relation_fetcher(_form_blueprint, _key, _relation), do: nil

  # The next `validate` casts onto the entry, so an asset another editor
  # picked, or a recovery copy restored, goes on it too, as this editor's
  # own pick does (`commit_entry_field_asset/4`).
  defp put_assets_on_entry(socket, changeset, assets) do
    Enum.reduce(assets, socket, &update_entry_with_relation(&2, [&1], Map.get(changeset.data, &1)))
  end

  # The blocks that read the entry follow another editor's change as they
  # follow this editor's typing (`send_target_to_blocks/3`).
  defp send_remote_fields_to_blocks(socket, changeset, fields) do
    entry = apply_changes(changeset)

    Enum.reduce(fields, socket, fn field, socket ->
      send_updated_entry_field_to_blocks(socket, [Access.key(field)], Map.get(entry, field), to_string(field))
    end)
  end

  # The `belongs_to` associations whose foreign keys are among `fields`. A
  # preview option names a relation (`[:cover]`, `[:category]`) as this
  # editor's own pick reports it (`update_entry_relation`).
  defp remote_relations(schema, fields) do
    for name <- schema.__schema__(:associations),
        %Ecto.Association.BelongsTo{owner_key: key} = assoc <- [schema.__schema__(:association, name)],
        key in fields,
        do: assoc
  end

  # The open live preview follows another editor's changes as it follows
  # this editor's typing (`validate`). Between the two halves of a recovery
  # it waits: the render that ends the recovery has them, and a render
  # before it would show the form without its recovered input.
  defp preview_changed_fields(%{assigns: %{live_preview_recovery_pending?: true}} = socket, _fields), do: socket

  defp preview_changed_fields(socket, fields) do
    fields
    |> Enum.reduce(socket, fn field, socket ->
      socket
      |> maybe_invalidate_live_preview_assign([field])
      |> maybe_rerender_live_preview_for([to_string(field)])
    end)
    |> Preview.queue(:live_preview_update, 0)
  end

  # Changes held while this editor was in their field apply once it has left
  # it without changing it.
  defp apply_held_remote(socket) do
    {left, still_in} = socket |> held_remote() |> Map.values() |> Enum.split_with(&(not focused_field?(socket, &1.field)))
    unshipped = unshipped_fields(socket)

    socket
    |> assign(:held_remote, Map.new(still_in, &{&1.field, &1}))
    |> apply_remote(Enum.reject(left, &MapSet.member?(unshipped, &1.field)))
  end

  # Each field's value carries a clock, `{n, tab}`, a hybrid logical clock:
  # `n` is the wall-clock time in milliseconds, or one more than the newest
  # `n` known for the field if that is later, and the tab id breaks a tie.
  # An editor takes a value only if its clock is newer than the one it
  # holds, so two editors who send the same field at once both end with the
  # same one, and a value relayed late to a joiner can't replace a newer
  # one. Because `n` follows the wall clock, an edit made after another one
  # wins without either tab having heard of the other: a tab that opened
  # after a save, knowing no clocks, still beats the edits before it.
  defp clock(socket, field), do: Map.get(field_clocks(socket), field, {0, ""})

  defp stamp(changes, socket) do
    tab = BrandoAdmin.Presence.tab()

    {changes, clocks} =
      Enum.map_reduce(changes, field_clocks(socket), fn %{field: field} = change, clocks ->
        {n, _tab} = Map.get(clocks, field, {0, ""})
        clock = {max(System.os_time(:millisecond), n + 1), tab}
        {Map.put(change, :clock, clock), Map.put(clocks, field, clock)}
      end)

    {changes, assign(socket, :field_clocks, clocks)}
  end

  defp take_newer(changes, socket) do
    {changes, clocks} =
      Enum.flat_map_reduce(changes, field_clocks(socket), fn %{field: field} = change, clocks ->
        incoming = Map.get(change, :clock, {0, ""})

        if incoming > Map.get(clocks, field, {0, ""}),
          do: {[change], Map.put(clocks, field, incoming)},
          else: {[], clocks}
      end)

    {changes, assign(socket, :field_clocks, clocks)}
  end

  defp field_clocks(socket), do: socket.assigns[:field_clocks] || %{}
  defp unsent_clocks(socket), do: socket.assigns[:unsent_clocks] || %{}

  # Fields back to the saved value, as the entry loaded, like a change from
  # another editor: the browser's old value for them is an echo from then on.
  defp restore_saved(socket, []), do: socket

  defp restore_saved(socket, fields) do
    data = socket.assigns.form.source.data
    {_fields, belongs_to} = sync_fields(socket)

    restored =
      for field <- fields, field not in belongs_to, do: %{field: field, value: Map.get(data, field), assoc?: false}

    apply_remote(socket, restored)
  end

  # The clocks a joining tab is sent with the values: each field's newest.
  # A field this tab shipped from its recovered form (`{0, tab}`) that has a
  # newer clock but came without a value was saved since by the editor who
  # sent the clock: it goes back to the saved value (`share_recovered/3`).
  defp merge_clocks(socket, clocks) when is_map(clocks) and map_size(clocks) > 0 do
    ours = field_clocks(socket)
    recovered = {0, BrandoAdmin.Presence.tab()}
    outdated = for {field, theirs} <- clocks, Map.get(ours, field) == recovered, theirs > recovered, do: field
    merged = Map.merge(ours, clocks, fn _field, ours, theirs -> max(ours, theirs) end)

    socket
    |> assign(:field_clocks, merged)
    |> restore_saved(outdated)
  end

  defp merge_clocks(socket, _clocks), do: socket

  # The value of each field the other editors already hold, because we
  # shipped it or received it from them.
  defp mark_synced(socket, changes) do
    synced = Enum.reduce(changes, synced_values(socket), &Map.put(&2, &1.field, &1.value))
    assign(socket, :synced_values, synced)
  end

  defp synced_values(socket), do: socket.assigns[:synced_values] || %{}
  defp unshipped_fields(socket), do: socket.assigns[:unshipped_fields] || MapSet.new()
  defp uncast_fields(socket), do: socket.assigns[:uncast_fields] || MapSet.new()
  defp edited_relations(socket), do: socket.assigns[:edited_relations] || MapSet.new()
  defp relation_conflicts(socket), do: socket.assigns[:relation_conflicts] || []
  defp conflict_bases(socket), do: socket.assigns[:conflict_bases] || %{}
  defp form_rev(socket), do: socket.assigns[:form_rev] || 0
  defp taken_relations(socket), do: socket.assigns[:taken_relations] || %{}
  defp replaced_values(socket), do: socket.assigns[:replaced_values] || %{}
  defp held_remote(socket), do: socket.assigns[:held_remote] || %{}

  defp focused_field?(socket, field) do
    case socket.assigns[:focused_field] do
      name when is_binary(name) -> String.starts_with?(name, "#{socket.assigns.singular}[#{field}]")
      _ -> false
    end
  end

  # This editor moved to `field` (an input name): the other editors lock it,
  # and leaving the field it was in ships what we changed there.
  defp focus_field(socket, field) do
    entry = socket.assigns.entry
    old_field = socket.assigns[:focused_field]

    if entry && entry.id do
      broadcast_active_field(socket, field)

      # Clear block focus/lock when a regular field gets focus
      send(self(), :clear_block_focus)
    end

    socket = assign(socket, :focused_field, field)

    if old_field && old_field != field,
      do: ship_all_field_changes(socket),
      else: socket
  end

  defp entry_field?(socket, field), do: String.starts_with?(field, "#{socket.assigns.singular}[")

  # Leaving the field we are in (any field, for a drawer's close) releases it.
  defp leave_field(socket, field \\ nil) do
    case socket.assigns[:focused_field] do
      focused when is_binary(focused) and (is_nil(field) or field == focused) ->
        socket = assign(socket, :focused_field, nil)
        entry = socket.assigns[:entry]
        if entry && entry.id, do: broadcast_active_field(socket, nil)
        socket

      _ ->
        socket
    end
  end

  # The field this editor is in (an input name, `page[title]`), or `nil`
  # when it left it: the other editors lock and release the field, and the
  # editor's presence carries it for those who join later.
  # The others see this field as locked: not by someone who sends them nothing.
  # Leaving always tells, as a lock taken before a demotion has to come off.
  defp broadcast_active_field(socket, field) do
    %{schema: schema, entry: entry, current_user: user} = socket.assigns

    if is_nil(field) or may_update?(socket),
      do: BrandoAdmin.Presence.broadcast_active_field(schema, entry.id, field, user.id)
  end

  # Tells the other editors which of our changed fields they do not have yet,
  # as input names (`page[title]`). Their forms mark those fields. That
  # includes has_many lists, which don't ship (`sync_fields/1`) and so stay
  # ours until saved, and a field held back because the rich-text check
  # refused its value (`pending_changes/1`): its value stays here, but the
  # others see it is being edited.
  defp broadcast_dirty_fields(%{assigns: %{singular: singular, schema: schema}} = socket) do
    changeset = socket.assigns.form.source
    {_fields, belongs_to} = sync_fields(socket)
    unshipped = schema.__schema__(:associations) -- (belongs_to ++ unsynced_field_keys(schema))
    unshipped = unshipped ++ RelationRows.embeds(schema)
    locked = locked_keys(socket)

    lists = for {field, _} <- changeset.changes, field in unshipped, do: field

    refused =
      for field <- unshipped_fields(socket),
          field not in locked,
          Brando.RichText.refused?(changeset, field),
          do: field

    socket
    |> pending_changes()
    |> Enum.map(& &1.field)
    |> Kernel.++(lists)
    |> Kernel.++(refused)
    |> Kernel.++(EntryRows.unshared(socket) -- locked)
    |> Enum.uniq()
    |> Enum.map(&"#{singular}[#{&1}]")
    |> Enum.sort()
    |> then(&put_dirty_fields(socket, &1))
  end

  defp broadcast_dirty_fields(socket), do: socket

  defp put_dirty_fields(%{assigns: %{dirty_fields: dirty_fields}} = socket, dirty_fields), do: socket

  defp put_dirty_fields(socket, dirty_fields) do
    entry = socket.assigns.entry

    # This runs on a keystroke, and a mark carries no value: the role the view holds
    # will do, which `BrandoAdmin.Authorization` keeps up to date.
    if entry && entry.id && (dirty_fields == [] or BrandoAdmin.Authorization.allowed?(:update, entry)) do
      Phoenix.PubSub.broadcast(
        Brando.pubsub(),
        Brando.Tenant.Topic.entry("dirty_fields", socket.assigns.schema, entry.id),
        {:dirty_fields, dirty_fields, socket.assigns.current_user.id}
      )
    end

    assign(socket, :dirty_fields, dirty_fields)
  end

  # The form now matches the database, so nothing is pending for anyone.
  defp clear_dirty_fields(socket) do
    socket =
      socket
      |> assign(:synced_values, %{})
      |> assign(:edited_relations, MapSet.new())
      |> assign(:uncast_fields, MapSet.new())
      |> assign(:relation_conflicts, [])
      |> assign(:conflict_bases, %{})

    case socket.assigns[:dirty_fields] do
      [_ | _] -> put_dirty_fields(socket, [])
      _ -> socket
    end
  end

  ## Saves by other editors
  #
  # A tab that saves the entry tells the others (`announce_save/3`), and
  # each of their forms takes the saved entry as its base
  # (`take_saved_entry/1`). Without this a form keeps the values it opened
  # with in every field nobody edited in it: a has_many list (it doesn't
  # ship, `sync_fields/1`) or a value the save set itself (`publish_at`).
  # Its next save, or a recovery copy, would revert them.
  #
  # The form keeps the fields this editor changed and has not saved, as
  # they are and still its edits: a field it changed since its last
  # shipment, or one whose value the editors hold unsaved (shipped,
  # received) if the save has another, and a relation it changed
  # (`edited_relations`) whose rows differ from the saved ones, with its
  # rows as it holds them (`RelationRows.keep/4`). Every other field takes
  # the saved value, as a change from another editor does
  # (`apply_remote/2`): the browser's old value for it is an echo from then
  # on (`drop_echoes/4`). The blocks sync through the edit session: the
  # entry is read back without them, and the form keeps the ones it holds.
  #
  # Ordinary fields and embedded rows need none of that. The saved entry is
  # their new base, and the session's pending edits go over it again
  # (`SharedText.after_save/2`).
  #
  # An association's rows are not merged. A relation the save changed too is
  # a conflict (`relation_conflicts`): the form keeps this editor's rows and
  # asks which to keep, its own (`keep_own_relation`) or the saved ones
  # (`take_saved_relation`). A relation's rows the browser shows change with
  # the form revision (`form_rev`, rendered as `_form_rev`): until the
  # browser sends the new one, the rows it sends are the ones it showed
  # before, and the form keeps its own (`stale_relations/2`).

  # Tell the session what the context returned before callbacks, so an
  # earlier read is retried, and the next writer of a list may go on.
  # Publish the save only after the callbacks.
  defp record_written_rows(socket, entry, save) do
    # A list without row ids goes by its new names from here on
    save = Map.put(save, :named, EntryRows.named(socket, Map.get(save, :prepared, save.changeset), entry))
    save = SharedText.accepted_versions(socket, save, entry)
    SharedText.record_written(socket, save, entry)
    save
  end

  # A working copy's save has two receipts: its own session's, for what it
  # wrote, and the entry's session's, for what the copy replaced there. The
  # other forms hear of the second alone, as they know nothing of the first.
  defp announce_save(socket, %{id: id} = entry, save) do
    mode = {:save, SharedText.written_versions(socket, save, entry), %{}}
    {result, stored} = verify_save(socket, entry, mode, save)

    {receipts, operations, confirmed} =
      result || SharedText.interrupted(socket, save.text_snapshot, mode, entry, stored)

    confirmed = if SharedText.copy?(socket), do: settle_replaced(socket, entry), else: confirmed

    if save.mutation_type == :update do
      Phoenix.PubSub.broadcast(
        Brando.pubsub(),
        Brando.Tenant.Topic.entry("field_sync", socket.assigns.schema, id),
        {:entry_saved,
         %{
           tab: BrandoAdmin.Presence.tab(),
           user_id: socket.assigns.current_user.id,
           node: node(),
           confirmed: confirmed
         }}
      )
    end

    # The scoped read verifies the entry columns after callbacks. Keep
    # the save's loaded rows and blocks, which that read can omit.
    baseline = if stored, do: Map.merge(entry, Map.take(stored, save.schema.__schema__(:fields)))
    {SharedText.committed(socket, entry, {receipts, operations}), baseline}
  end

  # What the save collected of the blocks and did not store, by block field
  # (`Settlement.after_save/3`), and the rows it is told from, read once the
  # callbacks have run. A save that collected no change to a field's blocks
  # reads nothing.
  defp blocks_left(socket, %{blocks: collected} = save, entry) do
    changed = for {field, %{ops: %{authors: authors}}} <- collected, authors != %{}, do: field
    # The session of a working copy ends with its save. What was typed in it
    # since is left too, also where the save had nothing to write.
    fields = if SharedText.copy?(socket), do: Map.keys(collected), else: changed

    if fields == [] do
      %{}
    else
      for {field, rows} <- EditSession.saved_rows(save.schema, entry.id, fields),
          into: %{},
          do: {field, save |> field_left(entry, field, rows) |> settle_copied_blocks(socket, field)}
    end
  end

  defp field_left(%{blocks: blocks, changeset: changeset}, entry, field, rows) do
    assoc = :"entry_#{field}"
    %{ops: ops, unguarded: unguarded} = blocks[field]

    save = %{
      before: Map.get(changeset.data, assoc),
      changesets: get_assoc(changeset, assoc),
      returned: Map.get(entry, assoc),
      unguarded: unguarded
    }

    %{left: Settlement.after_save(ops, save, rows), rows: rows}
  end

  # The first receipt of a working copy's save, in its own session
  defp settle_copied_blocks(%{left: left, rows: rows} = blocks, socket, field) do
    session = SharedText.copy?(socket) && EditSession.whereis(SharedText.session_ref(socket.assigns))

    with pid when is_pid(pid) <- session,
         {:ok, %{state: state}} <- EditSession.rebase(pid, field, Ops.from_entry_blocks(rows), :own_save, left: left) do
      Map.put(blocks, :state, state)
    else
      _ -> blocks
    end
  end

  # What the block fields take along to the entry's session
  defp left_in_session(save) do
    for {field, blocks} <- Map.get(save, :blocks_left, %{}), into: %{} do
      case blocks do
        %{state: state} -> {field, {:offered, Ops.operation_ids(state)}}
        %{left: left} -> {field, left}
      end
    end
  end

  # The entry's session after the save of a working copy: what the copy
  # replaced there goes, in the fields and in the blocks, and what others have
  # done since stays, on the rows the copy wrote.
  defp settle_replaced(%{assigns: %{replaced: replaced}} = socket, entry) do
    EditSession.replaced(entry, replaced.blocks)

    if pid = EditSession.whereis(EditSession.ref_for(entry)) do
      source = %{entry_source(socket) | entry_id: entry.id}
      reply = {:receipts, %{}, nil}
      {result, _} = announce_text_save(pid, entry, {:working_copy, replaced.fields}, %{}, nil, source, reply)
      if result, do: elem(result, 2), else: %{}
    else
      %{}
    end
  end

  defp verify_save(socket, %{id: id} = entry, mode, save) do
    snapshot = save.text_snapshot
    pid = snapshot[:pid] || EditSession.whereis(SharedText.session_ref(socket.assigns))

    # A form callback can move or delete the row even when the first
    # change arrived on submit and no text version was collected.
    callback = save.form_blueprint.after_save
    seen = unless callback, do: snapshot[:seen]

    if pid || callback do
      source = %{entry_source(socket) | entry_id: id}
      reply = {:receipts, SharedText.displaced(socket), snapshot[:written_at]}
      announce_text_save(pid, entry, mode, save[:named] || %{}, seen, source, reply)
    else
      {{%{}, nil, %{}}, entry}
    end
  end

  # The exact operations this save committed can include another editor's
  # work. A later edit of the same field or an intervening write cannot be
  # inferred from the returned struct. Verify against one scoped read.
  defp announce_text_save(pid, entry, mode, named, seen, source, reply) do
    case pid && EditSession.text(pid, {:saved, entry, mode, named, seen, reply}) do
      {:verify, request} ->
        case fetch_entry(source, skip_blocks: true) do
          {:ok, stored} -> announce_text_save(pid, stored, mode, named, {:verified, request}, source, reply)
          :not_found -> {{%{}, nil, %{}}, nil}
        end

      {:ok, receipts, operations, confirmed} ->
        {{receipts, operations, confirmed}, entry}

      _ ->
        # The session can exit during a callback. The context's return
        # predates that callback, so only the scoped read can settle a copy.
        stored =
          case fetch_entry(source, skip_blocks: true) do
            {:ok, stored} -> stored
            :not_found -> nil
          end

        {nil, stored}
    end
  end

  # Not while this form saves: its own save rebuilds it, and if the save
  # fails the form takes the other save then (`take_after_save/1`). Not while
  # it loads, or shows a revision's working copy, which is not the entry. An
  # entry gone since the save (deleted, or out of what this editor may read)
  # is left as the form has it.
  defp take_saved_entry(%{assigns: %{processing: true}} = socket, notice) do
    # The other editor's proof belongs to the replica now. Only the
    # refresh of the form and rows waits for this submit to finish.
    if is_map(notice[:confirmed]) and map_size(notice.confirmed) > 0, do: read_saved_entry(socket, notice)
    assign(socket, :take_after_save?, true)
  end

  defp take_saved_entry(%{assigns: %{entry_loading?: true}} = socket, _notice), do: socket
  defp take_saved_entry(%{assigns: %{working_copy: revision}} = socket, _notice) when not is_nil(revision), do: socket

  defp take_saved_entry(%{assigns: %{entry: %{id: id}}} = socket, notice) when not is_nil(id) do
    socket = EntryRows.read_at(socket)

    case read_saved_entry(socket, notice) do
      {:ok, entry} ->
        socket
        |> take_saved_entry(with_form_blocks(entry, socket.assigns.entry), fn _ -> true end)
        |> hand_rows_saved_elsewhere()

      :not_found ->
        socket
    end
  end

  defp take_saved_entry(socket, _notice), do: socket

  defp read_saved_entry(socket, notice) do
    with {:ok, entry} <- fetch_entry(entry_source(socket), skip_blocks: true) do
      SharedText.confirmed(socket, entry, notice[:confirmed])
      {:ok, entry}
    end
  end

  # `keep?` narrows the unsaved fields the form keeps
  # (`discard_entry_edits/1`).
  defp take_saved_entry(socket, entry, keep?) do
    %{schema: schema, current_user: user, form: %{source: previous}} = socket.assigns
    saved = schema.changeset(entry, %{}, user)
    {fields, belongs_to} = sync_fields(socket)
    relations = relation_fields(socket)
    opened = socket.assigns.entry
    drawn = socket.assigns[:rows]

    kept = socket |> unsaved_edits(previous, saved, fields, belongs_to, relations) |> Enum.filter(keep?)
    changeset = Enum.reduce(kept, saved, &carry_edit(&2, previous, opened, &1, relations))
    taken = Enum.filter((fields -- belongs_to) ++ relations, &(&1 not in kept))
    changeset = carry_form_state(changeset, previous, kept, taken ++ relations)
    changed = Enum.filter(taken, &(echo_value(previous, &1) != echo_value(changeset, &1)))
    replaced = Enum.reduce(changed -- relations, replaced_values(socket), &replace_value(&2, previous, changeset, &1))
    kept_relations = Map.take(socket.assigns[:updated_entry_assocs] || %{}, kept)
    conflicts = conflicts(socket, saved, kept)
    synced = socket |> synced_values() |> Map.take(kept)

    socket =
      socket
      |> drop_conflicts(relation_conflicts(socket) -- kept)
      |> update(:relation_conflicts, &(&1 ++ conflicts))
      |> update(
        :conflict_bases,
        &Map.merge(&1, Map.new(conflicts, fn field -> {field, RelationRows.base(opened, field)} end))
      )
      |> assign_read_entry(entry)
      |> SharedText.refresh()

    # The rows of the embedded lists, on the ones stored now
    changeset = put_row_lists(socket, changeset)
    socket = put_form(socket, to_form(changeset, []))
    changed = changed ++ EntryRows.redrawn(socket, drawn)

    socket
    |> redraw_relations(previous, changeset, relations)
    |> assign(:replaced_values, replaced)
    |> assign(:unshipped_fields, MapSet.intersection(unshipped_fields(socket), MapSet.new(kept)))
    |> assign(:synced_values, synced)
    |> assign(:edited_relations, MapSet.intersection(edited_relations(socket), MapSet.new(kept)))
    |> assign(:uncast_fields, MapSet.intersection(uncast_fields(socket), MapSet.new(kept)))
    |> own_changed_assets(changed)
    |> rebuild_preview_relations()
    |> update(:updated_entry_assocs, &Map.merge(&1, kept_relations))
    |> force_svelte_remounts(changed)
    |> follow_focused_row(drawn)
    |> send_remote_fields_to_blocks(changeset, changed)
    |> preview_changed_fields(changed)
    |> then(&apply_remote(&1, SharedText.after_save(&1)))
    |> Drafts.saved_elsewhere()
    |> broadcast_dirty_fields()
  end

  # This editor's own unsaved changes to the entry's fields: what a save by
  # another editor would leave in the form (`unsaved_edits/6`), less the
  # values it only received from other editors (their typing, which the
  # form shows as they do), those the pending version it holds put there,
  # and the last-editor stamp the cast puts on any change
  # (`Brando.Trait.Creator`).
  defp own_entry_edits(%{assigns: %{schema: schema, current_user: user, entry: entry, form: form}} = socket) do
    {fields, belongs_to} = sync_fields(socket)
    relations = relation_fields(socket)
    saved = schema.changeset(entry, %{}, user)

    ((SharedText.authored(socket) ++ unsaved_edits(socket, form.source, saved, fields, belongs_to, relations)) --
       [:updated_by_id, :edited_at | received_fields(socket)])
    |> Enum.uniq()
    |> Enum.reject(&from_version?(socket, &1, relations))
  end

  defp from_version?(%{assigns: %{form: form, translation: %{payload: %_{} = payload}}} = socket, field, relations) do
    version = Changeset.change(payload)

    cond do
      # What an editor changed in embedded rows is told from the version
      EntryRows.field?(socket, field) -> false
      field in relations -> RelationRows.rows(form.source, field) == RelationRows.rows(version, field)
      true -> field_value(form.source, field) == field_value(version, field)
    end
  end

  defp from_version?(_socket, _field, _relations), do: false

  # Fields whose value the form holds from another editor's shipment: not
  # changed here since, and stamped by another tab.
  defp received_fields(socket) do
    tab = BrandoAdmin.Presence.tab()
    unshipped = unshipped_fields(socket)

    for {field, _value} <- synced_values(socket),
        not MapSet.member?(unshipped, field),
        elem(clock(socket, field), 1) != tab,
        do: field
  end

  # The entry's fields go back to the saved entry, read again, keeping only
  # the values received from other editors: this editor's unsaved changes
  # to them are dropped. Those it shipped are shipped again as saved, so
  # the other editors drop them too.
  defp discard_entry_edits(%{assigns: %{entry: %{id: id}}} = socket) when not is_nil(id) do
    socket = EntryRows.read_at(socket)

    case fetch_entry(entry_source(socket), skip_blocks: true) do
      {:ok, entry} ->
        received = received_fields(socket)
        shipped = Map.drop(synced_values(socket), received)

        socket =
          socket
          |> SharedText.discard(entry)
          |> EntryRows.reset()
          |> take_saved_entry(with_form_blocks(entry, socket.assigns.entry), &(&1 in received))
          |> then(&assign(&1, :synced_values, Map.merge(synced_values(&1), shipped)))
          |> mark_local(Map.keys(shipped))
          |> ship_all_field_changes()

        {:ok, socket}

      :not_found ->
        :error
    end
  end

  defp discard_entry_edits(_socket), do: :error

  # While the form asks whether to redirect the entry's old address, its
  # transformers still hold the rows its save wrote as new: the refresh
  # after the answer gives them the rows that save wrote, and the entry's
  # rows with the other save's in them (`hand_saved_rows_to_transformers/2`).
  defp hand_rows_saved_elsewhere(%{assigns: %{pending_permalink_redirect: %{}}} = socket), do: socket
  defp hand_rows_saved_elsewhere(socket), do: hand_saved_rows_to_transformers(socket, :elsewhere)

  # Another editor saved while this form's save ran, and the save didn't
  # write: the form takes the other save in now.
  defp take_after_save(%{assigns: %{processing: true}} = socket), do: socket

  defp take_after_save(%{assigns: %{take_after_save?: true}} = socket),
    do: socket |> assign(:take_after_save?, false) |> take_saved_entry(%{})

  defp take_after_save(socket), do: socket

  # Each relation's rows in the entry the form is built on (its base,
  # `RelationRows.base/2`), as the browser holds them (`_relation_bases`)
  # for recovery to tell whether the entry was saved otherwise since
  # (`settle_edit/4`). A relation with a conflict this editor hasn't
  # answered keeps the base it had before the save it is with
  # (`conflict_bases`), so a reconnect still asks.
  defp relation_bases(nil, _schema, _blueprint, _conflict_bases), do: ""

  defp relation_bases(entry, schema, blueprint, conflict_bases) do
    for(
      field <- relation_fields(schema, blueprint),
      base = RelationRows.base(entry, field),
      into: %{},
      do: {field, base}
    )
    |> Map.merge(conflict_bases)
    |> Jason.encode!()
  end

  defp recovered_bases(params) do
    with json when is_binary(json) <- params["_relation_bases"],
         {:ok, %{} = bases} <- Jason.decode(json) do
      bases
    else
      _ -> %{}
    end
  end

  # Conflicts settled, or gone with the rows that made them.
  defp drop_conflicts(socket, fields) do
    socket
    |> assign(:relation_conflicts, relation_conflicts(socket) -- fields)
    |> assign(:conflict_bases, Map.drop(conflict_bases(socket), fields))
  end

  # The block associations the form holds, as `put_loaded_blocks/2` puts
  # them: not loaded yet while a heavy entry's blocks load.
  defp with_form_blocks(%schema{} = entry, held) do
    if function_exported?(schema, :__blocks_fields__, 0) do
      Enum.reduce(schema.__blocks_fields__(), entry, fn %{name: name}, entry ->
        key = :"entry_#{name}"
        Map.put(entry, key, Map.get(held, key))
      end)
    else
      entry
    end
  end

  # The fields of `previous` to keep over the saved entry.
  defp unsaved_edits(socket, previous, saved, fields, belongs_to, relations) do
    own = MapSet.union(unshipped_fields(socket), socket |> synced_values() |> Map.keys() |> MapSet.new())
    edited_relations = edited_relations(socket)

    uncast = uncast_fields(socket)
    private = for field <- Map.keys(previous.changes), SharedText.private_input?(socket, previous, field), do: field
    own = MapSet.union(own, MapSet.new(private))

    values =
      for field <- fields -- belongs_to,
          MapSet.member?(uncast, field) or
            (MapSet.member?(own, field) and field_value(previous, field) != field_value(saved, field)),
          do: field

    belongs_to =
      for field <- belongs_to,
          Map.has_key?(previous.changes, field),
          MapSet.member?(own, field) or owner_key(saved, field) in values,
          do: field

    # An edit that didn't cast is not in the rows: it is in a row's params,
    # with its error.
    relations =
      for field <- relations,
          MapSet.member?(edited_relations, field),
          RelationRows.rows(previous, field) != :not_loaded,
          RelationRows.invalid?(previous, field) or RelationRows.rows(previous, field) != RelationRows.rows(saved, field),
          do: field

    values ++ belongs_to ++ relations
  end

  defp owner_key(%Changeset{data: %schema{}}, field), do: schema.__schema__(:association, field).owner_key

  # A field the form keeps goes onto the saved entry as it was: its change,
  # or the value it opened with if it was set back to that. A relation keeps
  # its rows (`RelationRows.keep/4`; `base` is the entry the form was built
  # on): the rows the editor didn't change take the saved values.
  defp carry_edit(changeset, previous, base, field, relations) do
    cond do
      field in relations ->
        RelationRows.keep(changeset, previous, base, field)

      Map.has_key?(previous.changes, field) ->
        %{changeset | changes: Map.put(changeset.changes, field, previous.changes[field])}

      # A value that didn't cast is its param and error (`carry_form_state/4`)
      Keyword.has_key?(previous.errors, field) ->
        changeset

      true ->
        Changeset.put_change(changeset, field, Map.get(previous.data, field))
    end
  end

  # The params, errors and asset records of the fields the form keeps; the
  # fields that take the saved value, and the relations, which are rows
  # built again, lose the param the browser sent.
  defp carry_form_state(changeset, previous, kept, dropped) do
    params = Map.drop(previous.params || %{}, Enum.map(dropped, &Atom.to_string/1))
    errors = Keyword.drop(changeset.errors, kept) ++ Keyword.take(previous.errors, kept)

    data =
      changeset.data.__struct__
      |> build_asset_fk_map()
      |> Map.take(kept)
      |> Enum.reduce(changeset.data, fn {_key, {name, _schema}}, data ->
        Map.put(data, name, Map.get(previous.data, name))
      end)

    valid? = errors == [] and Enum.all?(Map.values(changeset.changes), &valid_change?/1)
    %{changeset | params: params, errors: errors, valid?: valid?, action: previous.action, data: data}
  end

  defp valid_change?(%Changeset{valid?: valid?}), do: valid?
  defp valid_change?(rows) when is_list(rows), do: Enum.all?(rows, &valid_change?/1)
  defp valid_change?(_value), do: true

  # The relations this editor kept that the save changed as well: the saved
  # rows are not the ones its form was built on.
  defp conflicts(socket, saved, kept) do
    opened = Changeset.change(socket.assigns.entry)
    held = relation_conflicts(socket)

    for field <- relation_fields(socket),
        field in kept,
        field not in held,
        RelationRows.rows(opened, field) not in [:not_loaded, RelationRows.rows(saved, field)],
        do: field
  end

  # The relations whose rows the browser shows otherwise from now on: the
  # rows it sends until it has drawn them are the old ones. A relation the
  # entry leaves unloaded is not in the form.
  defp redraw_relations(socket, previous, changeset, relations) do
    redrawn =
      for field <- relations,
          :not_loaded not in [echo_value(previous, field), echo_value(changeset, field)],
          echo_value(previous, field) != echo_value(changeset, field) or
            relation_keys(previous, field) != relation_keys(changeset, field),
          do: field

    if redrawn == [] do
      socket
    else
      rev = form_rev(socket) + 1
      taken = Map.merge(taken_relations(socket), Map.new(redrawn, &{&1, rev}))
      socket |> assign(:form_rev, rev) |> assign(:taken_relations, taken)
    end
  end

  defp relation_keys(changeset, field),
    do: changeset |> SubformHelpers.current_entries(field) |> List.wrap() |> Enum.map(&SubformHelpers.row_key/1)

  # The saved rows, over this editor's (`relation_conflicts`).
  defp take_saved_relation(socket, field) do
    previous = socket.assigns.form.source
    params = Map.delete(previous.params || %{}, Atom.to_string(field))
    changeset = %{previous | changes: Map.delete(previous.changes, field), params: params}

    socket
    |> put_form(to_form(changeset, []))
    |> redraw_relations(previous, changeset, [field])
    |> drop_conflicts([field])
    |> assign(:edited_relations, MapSet.delete(edited_relations(socket), field))
    |> assign(:pending_rows, Map.delete(pending_rows(socket), field))
    |> update(:updated_entry_assocs, &Map.delete(&1 || %{}, field))
    |> rebuild_preview_relations()
    |> Drafts.dirty()
    |> force_svelte_remounts([field])
    |> send_remote_fields_to_blocks(changeset, [field])
    |> preview_changed_fields([field])
  end

  # has_many, has_one and many_to_many relations the form edits, which don't
  # ship as field changes. Block fields sync through their own ops, and a
  # transformer's rows are its component's.
  defp relation_fields(%{assigns: %{schema: schema} = assigns}), do: relation_fields(schema, assigns[:form_blueprint])

  defp relation_fields(schema, blueprint) do
    transformers =
      case blueprint do
        %{transformers: transformers} -> Enum.map(transformers, &elem(&1, 0))
        _ -> []
      end

    RelationRows.fields(schema, unsynced_field_keys(schema) ++ transformers) ++
      (RelationRows.embeds(schema) -- transformers)
  end

  # A field as the browser shows it, to tell its echo: a relation by its
  # rows' content (`RelationRows.rows/2`), since the rows it sends back are
  # rebuilt.
  defp echo_value(changeset, field) do
    if RelationRows.relation?(changeset, field),
      do: RelationRows.rows(changeset, field),
      else: field_value(changeset, field)
  end

  defp extract_tab_names(%{assigns: %{form_blueprint: %{tabs: tabs}}} = socket) do
    socket
    |> assign_new(:active_tab, fn ->
      first_tab = List.first(tabs)
      Map.get(first_tab, :name)
    end)
    |> assign_new(:tabs, fn -> Enum.map(tabs, & &1.name) end)
  end

  # An alert's `show_if`, given the form; alerts without one always show.
  defp alert_shown?(%{show_if: show_if}, form) when is_function(show_if, 1) do
    show_if.(form) == true
  rescue
    _ -> false
  end

  defp alert_shown?(_alert, _form), do: true

  def prepare_empty_entry(schema, current_user) do
    schema
    |> struct()
    |> maybe_put_language(current_user)
    |> nil_relations(schema)
  end

  def nil_relations(entry, schema) do
    preloads = Brando.Blueprint.preloads_for(schema)
    Brando.Repo.preload(entry, preloads)
  end

  def maybe_put_language(%{language: _} = entry, current_user) do
    lang_atom = String.to_existing_atom(current_user.config.content_language)
    Map.put(entry, :language, lang_atom)
  end

  def maybe_put_language(entry, _) do
    entry
  end

  def event_tag_received(socket, {:save, _}), do: event_tag_received(socket, :save)

  def event_tag_received(socket, :save) do
    blocks_ready? = !Enum.any?(Map.values(socket.assigns.block_changesets), &is_nil/1)
    transformers_ready? = !Enum.any?(Map.values(socket.assigns.transformer_changesets), &is_nil/1)

    if blocks_ready? && transformers_ready? do
      # The write that answers this `b:submit` carries its token; a save
      # that wrote already leaves a later one stale (`"save_form"`).
      token = System.unique_integer([:positive])
      Tracing.set_attributes(%{"brando.form.collect_ms": collect_ms(socket.assigns[:save_collecting_since])})

      socket
      |> assign(:all_blocks_received?, true)
      |> assign(:all_transformers_received?, true)
      # Keep the first save's destination and rows until the browser
      # answers. A second shortcut cannot stand in for the token.
      |> assign(:save_collecting_since, System.monotonic_time(:millisecond))
      |> assign(:save_token, token)
      |> push_event("b:submit", %{token: token})
    else
      socket
      |> assign_received(:all_blocks_received?, blocks_ready?)
      |> assign_received(:all_transformers_received?, transformers_ready?)
    end
  end

  def event_tag_received(socket, tag) do
    socket
    |> clear_blocks_root_changesets()
    |> push_event("b:alert", %{
      title: gettext("Received unknown event tag"),
      message: "Tag received: #{inspect(tag)}",
      type: "info"
    })
  end

  defp assign_received(socket, key, true), do: assign(socket, key, true)
  defp assign_received(socket, _key, false), do: socket

  # An entry can be previewed while a save waits for its token. Give each
  # action its own replies so it cannot use or clear the save's rows. A
  # later request for the same action supersedes only that request.
  defp collect_preview(socket, action) do
    ref = make_ref()
    tag = {:preview, action, ref}
    parts = Map.new(socket.assigns.block_map, fn {field, _, _, _} -> {field, nil} end)
    pending = Map.put(socket.assigns.preview_collections, action, {ref, parts})

    collect_entry(socket, Map.keys(parts), tag)

    assign(socket, :preview_collections, pending)
  end

  defp preview_part(socket, action, ref, field, roots) do
    pending = socket.assigns.preview_collections

    case pending[action] do
      {^ref, parts} when is_map_key(parts, field) or (is_nil(field) and map_size(parts) == 0) ->
        rows = for {_, cs} <- roots, cs, do: Brando.Utils.set_action(cs)
        parts = if field, do: Map.put(parts, field, rows), else: parts

        if nil in Map.values(parts) do
          assign(socket, :preview_collections, Map.put(pending, action, {ref, parts}))
        else
          changeset = assoc_all_block_fields(parts, socket.assigns.form.source)

          socket
          |> assign(:preview_collections, Map.delete(pending, action))
          |> open_preview(action, changeset)
        end

      _ ->
        socket
    end
  end

  defp open_preview(socket, :share, changeset) do
    schema = socket.assigns.schema
    user = socket.assigns.current_user
    updated_entry_assocs = socket.assigns.updated_entry_assocs
    socket = assign(socket, :sharing_preview?, false)

    case LivePreview.share(
           schema,
           changeset,
           user,
           updated_entry_assocs,
           socket.assigns.live_preview_schema_target
         ) do
      {:ok, preview_url, expiration_days} ->
        message =
          gettext(
            ~s(A shareable time limited URL has been created. The URL will expire %{expiration_days} days from now.<br><br><a href="%{preview_url}" target="_blank">OPEN LINK</a>),
            %{expiration_days: expiration_days, preview_url: Alert.escape(preview_url)}
          )

        socket
        |> push_event("b:alert", %{
          title: gettext("Get shareable link"),
          html: message,
          type: "info"
        })

      {:error, :forbidden} ->
        push_event(socket, "b:alert", %{
          title: gettext("Cannot share preview"),
          message: gettext("You do not have permission to export this entry."),
          type: "error"
        })

      {:error, :no_frontend_assets} ->
        push_event(socket, "b:alert", %{
          title: gettext("Cannot share preview"),
          message:
            gettext(
              "The site has no frontend build to share this preview with, so no link was created. Build it into priv/static with pnpm build in assets/frontend, then try again."
            ),
          type: "error"
        })

      {:error, :dev_site_without_set} ->
        push_event(socket, "b:alert", %{
          title: gettext("Cannot share preview"),
          message:
            gettext(
              "This site loads its frontend from the Vite dev server, which a shared link cannot use, and it has no uploaded asset set, so no link was created. Build the site's frontend and upload the build as its asset set, then try again."
            ),
          type: "error"
        })

      {:error, reason} ->
        Logger.error("Sharing a preview failed: #{inspect(reason)}")

        push_event(socket, "b:alert", %{
          title: gettext("Cannot share preview"),
          message:
            gettext(
              "The frontend assets for this preview could not be captured, so no link was created. Check the server log and try again."
            ),
          type: "error"
        })
    end
  end

  defp open_preview(socket, :live_preview_target, changeset) do
    target = socket.assigns.pending_live_preview_target
    socket = assign(socket, :pending_live_preview_target, nil)

    cond do
      is_nil(target) -> socket
      changeset.errors == [] -> switch_live_preview_target(socket, socket.assigns.schema, changeset, target)
      true -> push_errors(socket, changeset, socket.assigns.form_blueprint, socket.assigns.schema, :live_preview)
    end
  end

  defp open_preview(socket, :live_preview_refresh, _changeset), do: maybe_full_rerender_live_preview(socket, true)

  defp open_preview(socket, _, %{errors: [_ | _]} = changeset),
    do: push_errors(socket, changeset, socket.assigns.form_blueprint, socket.assigns.schema, :live_preview)

  defp open_preview(socket, :live_preview_standalone, changeset) do
    cache_key = socket.assigns.live_preview_cache_key
    LivePreview.update_cache(cache_key, socket.assigns.schema, changeset, socket.assigns.updated_entry_assocs)
    send(self(), {:toast, gettext("Opening standalone live preview...")})
    push_event(socket, "b:open_window", %{url: "/__livepreview?key=#{cache_key}&mode=standalone"})
  end

  defp open_preview(socket, :live_preview, changeset) do
    schema = socket.assigns.schema
    updated_entry_assocs = socket.assigns.updated_entry_assocs

    case LivePreview.initialize(
           schema,
           changeset,
           updated_entry_assocs,
           socket.assigns.live_preview_schema_target
         ) do
      {:ok, cache_key} ->
        socket
        |> assign(:live_preview_active?, true)
        |> put_live_preview_key(cache_key)
        |> assign_entry_fields_demanding_live_preview_rerender(schema)
        |> assign_entry_fields_demanding_live_preview_reassign(schema)
        |> push_event("b:live_preview", %{cache_key: cache_key})

      {:error, err} ->
        Logger.error("""
        => Live Preview error: #{inspect(err)}
        """)

        push_event(socket, "b:alert", %{
          title: "Live Preview error",
          message: err,
          type: "error"
        })
    end
  end

  defp switch_live_preview_target(socket, schema, changeset, target) do
    case LivePreview.switch_target(
           schema,
           changeset,
           socket.assigns.live_preview_cache_key,
           target,
           socket.assigns.updated_entry_assocs
         ) do
      {:ok, _key} ->
        socket
        |> assign(:live_preview_schema_target, target)
        |> assign_entry_fields_demanding_live_preview_rerender(schema)
        |> assign_entry_fields_demanding_live_preview_reassign(schema)

      {:error, _reason} ->
        push_event(socket, "b:alert", %{
          title: gettext("Could not switch preview"),
          message:
            gettext("The previous preview is still open. Check the target configuration and your access, then try again."),
          type: "error"
        })
    end
  end

  def assign_entry_fields_demanding_live_preview_rerender(socket, schema) do
    lp_opts = LivePreview.get_target_config(schema, socket.assigns.live_preview_schema_target)
    assign(socket, :fields_demanding_full_live_preview_rerender, lp_opts.rerender_on_change)
  end

  def assign_entry_fields_demanding_live_preview_reassign(socket, schema) do
    lp_opts = LivePreview.get_target_config(schema, socket.assigns.live_preview_schema_target)
    assign(socket, :fields_demanding_live_preview_reassign, lp_opts.reassign_on_change)
  end

  # The whole form as a skeleton while a heavy entry with a custom form query
  # loads in one piece (`open_with_custom_query/1`). Deliberately a separate
  # DOM id without the Brando.Form hook — the hook's mounted() expects the
  # real form markup, and hooks only mount when their element enters the DOM,
  # so the real form must arrive as a fresh element.
  def render(%{entry_loading?: true, frontend_edit: %{}} = assigns) do
    ~H"""
    <div class="frontend-edit-form-wrapper">
      <div id={"#{@id}-loading"} class="frontend-edit-loading">
        <EntrySkeleton.load_state label={gettext("Opening")} />
        <EntrySkeleton.blocks count={2} label?={false} site={@site_key} />
      </div>
    </div>
    """
  end

  def render(%{entry_loading?: true} = assigns) do
    assigns = assign(assigns, :skeleton, EntrySkeleton.describe(assigns.schema, assigns[:name] || :default))

    ~H"""
    <div>
      <EntrySkeleton.form id={"#{@id}-loading"} skeleton={@skeleton} header?={@layout == :entry} site={@site_key} />
    </div>
    """
  end

  def render(%{frontend_edit: %{}} = assigns), do: FrontendEditor.render(assigns)

  def render(assigns) do
    ~H"""
    <%!-- `data-entry-form`: where the content language switch sends
         `create_translation` (`ContentLanguageSwitch`) --%>
    <div data-entry-form={@entry_id}>
      <Content.modal
        :if={@pending_permalink_redirect}
        id={"#{@id}-permalink-redirect"}
        title={gettext("URL changed")}
        show
        medium
        close={JS.push("skip_permalink_redirect", target: @myself)}
      >
        <p>{gettext("Your changes have been saved. Create a permanent redirect from the previous URL?")}</p>
        <div class="field-wrapper">
          <label for={"#{@id}-permalink-from"}>{gettext("From")}</label>
          <input
            id={"#{@id}-permalink-from"}
            class="text"
            type="text"
            readonly
            value={@pending_permalink_redirect.redirect.from}
          />
        </div>
        <div class="field-wrapper">
          <label for={"#{@id}-permalink-to"}>{gettext("To")}</label>
          <input
            id={"#{@id}-permalink-to"}
            class="text"
            type="text"
            readonly
            value={@pending_permalink_redirect.redirect.to}
          />
        </div>
        <p>{gettext("Permanent redirect (301)")}</p>
        <p :if={@permalink_redirect_error} role="alert">{@permalink_redirect_error}</p>
        <:footer>
          <button type="button" class="btn" phx-click={JS.push("skip_permalink_redirect", target: @myself)}>
            {gettext("Continue without redirect")}
          </button>
          <button
            type="button"
            class="btn btn--primary"
            phx-click={JS.push("create_permalink_redirect", target: @myself)}
            phx-disable-with={gettext("Creating redirect...")}
          >
            {gettext("Create redirect")}
          </button>
        </:footer>
      </Content.modal>
      <div
        id={"#{@id}-el"}
        class={[
          "brando-form",
          assigns[:alt_text_suggesting] && "is-suggesting-alt",
          !@blocks_ready? && "is-loading-blocks"
        ]}
        aria-busy={!@blocks_ready? && "true"}
        phx-hook="Brando.Form"
        data-text-session={@text_session || nil}
        data-text-unavailable={@text_session && refused_save_text(:text_unavailable)}
        data-collection-unavailable={@text_session && gettext("Could not collect the shared text. Please try again.")}
        data-text-mixed={@text_session && SharedText.mixed_inputs(@id)}
        data-deliver-topic={@deliver_topic}
        data-entry-id={@entry_id}
        data-draft-enabled={@draft_enabled? && "true"}
        data-draft-form-id={@id}
        data-draft-leave-message={leave_message()}
        data-notes={notes?(@layout, @entry_id) && "#{@id}-notes"}
      >
        <%!-- Typing that isn't stored is sent again from this empty element, see `draftRecovery.js` --%>
        <span id={"#{@id}-draft-capture"} data-draft-capture phx-target={@myself} hidden></span>
        <%!-- Saves are pushed from this one, see `saveForm.js` --%>
        <span id={"#{@id}-save-source"} data-save-source phx-target={@myself} hidden></span>
        <.follow_frame id={@id} />
        <div class={["form-content", @live_preview_active? && "with-live-preview"]}>
          <EntryHeader.header
            :if={@layout == :entry}
            crumbs={@entry_crumbs}
            language={EntryHeader.language(@entry)}
            title={EntryHeader.title(@schema, @entry)}
          >
            <EntryHeader.status_control
              :if={@status_field}
              id={"#{@id}-status"}
              form_id={"#{@id}_form"}
              name={@status_input_name}
              value={@entry_status}
              options={@status_options}
              errors={@status_errors}
              error_id={@status_error_id}
              disabled={!@blocks_ready? or !@tab_editing?}
            />
          </EntryHeader.header>

          <%!-- The entry layout's breadcrumb names the language already. --%>
          <.creating_language
            :if={@layout != :entry}
            entry_id={@entry_id}
            schema={@schema}
            form_blueprint={@form_blueprint}
            current_user={@current_user}
          />

          <div :if={@instructions} class="form-instructions">
            {render_slot(@instructions)}
          </div>

          <TabNotice.render
            id={"#{@id}-tab-notice"}
            access={@tab_access}
            ready?={@blocks_ready?}
            close_to={tab_close_path(@schema)}
          />

          <.live_component
            module={DraftRecoveryComponent}
            id={DraftRecoveryComponent.id(@id)}
            dom_id={"#{@id}-draft-recovery"}
            part={:panels}
            seed={@draft_seed}
            target={@myself}
            entry_id={@entry_id}
          />

          <SavedElsewhere.notices
            id={"#{@id}-saved-elsewhere"}
            conflicts={@relation_conflicts}
            schema={@schema}
            form_blueprint={@form_blueprint}
            target={@myself}
          />

          <LooseRows.notice id={"#{@id}-loose-rows"} rows={@loose_rows} target={@myself} />

          <%!-- Leaves the viewport when the toolbar below it sticks; the Form
                hook then gives the bar its page-coloured band (`is-stuck`). --%>
          <div :if={@layout == :entry} class="form-tabs-sentinel" aria-hidden="true"></div>
          <div
            :if={@layout == :entry or length(@tabs) > 1 or @has_meta? or @has_revisioning?}
            id={"#{@id}-toolbar"}
            class={[
              "form-tabs",
              @layout == :settings && "form-tabs--plain",
              @layout == :entry && "form-tabs--split"
            ]}
          >
            <nav
              class={["form-tab-customs pill-tabs", @layout == :entry && "pill-tabs--small"]}
              aria-label={gettext("Sections")}
              inert={!@blocks_ready?}
            >
              <button
                :for={tab <- @tabs}
                :key={tab}
                type="button"
                class={[@active_tab == tab && "active"]}
                aria-pressed={to_string(@active_tab == tab)}
                phx-click={JS.dispatch("b:form-tab")}
                data-form-tab={tab}
                phx-value-name={tab}
              >
                <span class="form-tab-label">{g(@schema, tab)}</span>
              </button>
              <button
                :if={@has_meta?}
                class="form-tool-meta"
                aria-controls={"#{@id}-meta-drawer"}
                aria-expanded="false"
                phx-click={toggle_drawer("##{@id}-meta-drawer")}
                type="button"
                aria-haspopup="dialog"
              >
                <span class="tab-text">Meta</span>
              </button>
              <button
                :if={@has_revisioning?}
                class="form-tool-revisions"
                aria-controls={"#{@id}-revisions-drawer"}
                aria-expanded="false"
                phx-click={toggle_revisions(@entry_id, @id, @myself)}
                type="button"
                aria-haspopup="dialog"
              >
                <span class="tab-text">{gettext("History")}</span>
              </button>
              <button
                :if={@has_scheduled_publishing?}
                class="form-tool-schedule"
                aria-controls={"#{@id}-scheduled-publishing-drawer"}
                aria-expanded="false"
                phx-click={toggle_drawer("##{@id}-scheduled-publishing-drawer")}
                type="button"
                aria-haspopup="dialog"
              >
                <span class="tab-text">{gettext("Scheduled publishing")}</span>
              </button>
            </nav>

            <.form_presences
              :if={@layout != :entry}
              form_id={@id}
              presences={@presences}
              current_user={@current_user}
              schema={@schema}
              entry_id={@entry_id && @entry.id}
              read_generation={@read_generation}
            />

            <div :if={@layout == :entry} class="form-tab-builtins">
              <.form_presences
                form_id={@id}
                presences={@presences}
                current_user={@current_user}
                schema={@schema}
                entry_id={@entry_id && @entry.id}
                read_generation={@read_generation}
              />
              <%!-- Where the save state goes, while a heavy entry's blocks
                    load. The status mounts once they have, with the
                    recovery state they come with. --%>
              <EntrySkeleton.load_state
                :if={!@blocks_ready?}
                label={EntrySkeleton.loading_blocks_label(@block_counts |> Map.values() |> Enum.sum())}
              />
              <.live_component
                :if={@blocks_ready?}
                module={DraftRecoveryComponent}
                id={DraftRecoveryComponent.status_id(@id)}
                dom_id={"#{@id}-save-state"}
                part={:toolbar}
                seed={@draft_seed}
                saved_at={Map.get(@entry, :updated_at)}
                target={@myself}
                entry_id={@entry_id}
              />
              <button
                :if={notes?(@layout, @entry_id)}
                id={"#{@id}-notes-toggle"}
                class="form-tool-notes form-tool-icon"
                disabled={!@blocks_ready?}
                phx-click={JS.dispatch("brando:notes:toggle")}
                type="button"
                aria-controls={"#{@id}-notes"}
                aria-expanded="false"
                aria-label={notes_label(@notes_open_count)}
                data-tooltip={notes_label(@notes_open_count)}
              >
                <.icon name="message-square" class="s" />
                <span :if={@notes_open_count > 0} class="form-tool-count" aria-hidden="true">{@notes_open_count}</span>
              </button>
              <button
                :if={@has_live_preview? && length(@live_preview_targets) == 1}
                id={"#{@id}-preview-trigger"}
                phx-click={JS.push("open_live_preview", target: @myself)}
                data-collect-entry={!@live_preview_active? && "preview"}
                data-toggle-preview={JS.push("open_live_preview", target: @myself)}
                class={["live-preview-toggle form-tool-preview form-tool-icon", @live_preview_active? && "active"]}
                type="button"
                disabled={!@blocks_ready? && !@live_preview_active?}
                aria-label={gettext("Live preview")}
                data-tooltip={gettext("Live preview")}
                aria-pressed={to_string(@live_preview_active?)}
              >
                <.icon name="eye" class="s" />
              </button>
              <.live_component
                :if={length(@live_preview_targets) > 1}
                module={PreviewChooser}
                id={@id}
                form_cid={@myself}
                targets={@live_preview_targets}
                selected={@live_preview_schema_target || @live_preview_default_target}
                active?={@live_preview_active?}
                blocks_ready?={@blocks_ready?}
              />
              <.toolbar_more
                id={@id}
                target={@myself}
                languages?={@has_alternates?}
                review?={
                  @impact_scope != :unavailable and
                    (@has_live_preview? or @has_revisioning? or @schema in [Brando.Navigation.Menu, Brando.Sites.GlobalSet])
                }
                share?={@has_live_preview? && BrandoAdmin.Authorization.allowed?(:export, @schema)}
                sharing?={@sharing_preview?}
                disabled={!@blocks_ready? or !@tab_editing?}
              />
              <div class="split-dropdown form-tool-save">
                <%!-- Saves and closes, like the bottom button and ⇧⌘S; the menu
                      beside it has "save and continue editing". --%>
                <button
                  phx-click={JS.dispatch("brando:save-entry")}
                  type="button"
                  class="form-tool-save-button"
                  title={gettext("Save and close")}
                  disabled={!@blocks_ready? or !@tab_editing?}
                >
                  <.icon name="check" class="s" />
                  <span>{gettext("Save and close")}</span>
                </button>
                <SplitDropdown.render
                  id="save-dropdown"
                  label={gettext("Save options")}
                  disabled={!@blocks_ready? or !@tab_editing?}
                >
                  <Button.dropdown
                    value="close"
                    event={JS.dispatch("brando:save-entry")}
                  >
                    {gettext("Save and close")}<Primitives.shortcut key="S" shift class="menu-item-hint" />
                  </Button.dropdown>
                  <Button.dropdown value="stay" event={JS.dispatch("brando:save-entry", detail: %{stay: true})}>
                    {gettext("Save and continue editing")}<Primitives.shortcut key="S" class="menu-item-hint" />
                  </Button.dropdown>
                  <Button.dropdown
                    :if={can_create_new?(@schema)}
                    value="new"
                    event={JS.dispatch("brando:save-entry", detail: %{mode: "new"})}
                  >
                    {gettext("Save and create new")}
                  </Button.dropdown>
                  <Button.dropdown
                    :if={Translation.source?(@translation)}
                    value="minor"
                    event={JS.dispatch("brando:save-entry", detail: %{mode: "minor"})}
                  >
                    {gettext("Save minor text corrections")}
                  </Button.dropdown>
                </SplitDropdown.render>
              </div>
            </div>
            <EntrySkeleton.progress :if={!@blocks_ready?} label={gettext("Loading blocks")} />
          </div>

          <.live_component
            :if={@layout == :entry && @blocks_ready?}
            module={DraftRecoveryComponent}
            id={DraftRecoveryComponent.details_id(@id)}
            dom_id={"#{@id}-save-details"}
            part={:details}
            seed={@draft_seed}
            target={@myself}
            entry_id={@entry_id}
          />

          <.live_component module={FilePicker} id="file-picker" current_user={@current_user} />
          <.live_component module={ImagePicker} id="image-picker" current_user={@current_user} upload_in_form? />
          <.live_component module={VideoPicker} id="video-picker" current_user={@current_user} />
          <.live_component module={TipTapLinkDialog} id="tiptap-link-dialog" />

          <FileDrawer.render
            file_changeset={@file_changeset}
            myself={@myself}
            schema={@schema}
            edit_file={@edit_file}
            processing={@processing}
          />

          <ImageDrawer.render
            image_changeset={@image_changeset}
            myself={@myself}
            schema={@schema}
            edit_image={@edit_image}
            processing={@processing}
          />

          <ImageDrawer.editor
            edit_image={@edit_image}
            myself={@myself}
          />

          <VideoDrawer.render
            video_changeset={@video_changeset}
            myself={@myself}
            schema={@schema}
            edit_video={@edit_video}
            video_context={@video_context}
          />

          <.form
            id={"#{@id}_form"}
            class="main-form"
            for={@fields_seed.form}
            phx-target={@myself}
            phx-submit="save"
            data-save-event="save_form"
            phx-change="validate"
            phx-auto-recover="recover_form"
            inert={!@blocks_ready? or !@tab_editing?}
          >
            <input type="hidden" name={"#{@fields_seed.form.name}[#{:__force_change}]"} phx-debounce="0" />
            <input :if={@creation_token} type="hidden" name="__entry_creation" value={@creation_token} />
            <input :if={@draft_token} type="hidden" name="__entry_draft" value={@draft_token} />
            <input type="hidden" name="__entry_operation" id={"#{@id}-operation"} phx-update="ignore" />
            <input type="hidden" name="_form_rev" value={@form_rev} />
            <input
              type="hidden"
              name="_relation_bases"
              value={relation_bases(@entry, @schema, @form_blueprint, @conflict_bases)}
            />
            <input :for={field <- @relation_conflicts} type="hidden" name="_relation_conflicts[]" value={field} />
            <div :for={{id, messages} <- @undrawn_errors} id={"#{id}-error"} class="field-errors" hidden>
              <span :for={message <- messages} class="field-error">{message}</span>
            </div>
            <Translation.panel
              :if={@translation}
              state={@translation}
              form_name={@fields_seed.form.name}
              target={@myself}
              fill={@translation_fill}
              actionable={
                TranslationFill.actionable(%{
                  translation: @translation,
                  schema: @schema,
                  form_blueprint: @form_blueprint,
                  current_user: @current_user,
                  translation_visibility: @translation_visibility
                })
              }
              editing={@tab_editing?}
              loadable={not @processing and is_nil(@working_copy)}
            />
            <div style="display:none">
              <.live_file_input upload={@uploads[:image_editor_upload]} />
            </div>
            <.live_component
              module={Fields}
              id={@id}
              seed={@fields_seed}
              form_cid={@myself}
              entry={@entry}
              entry_id={@entry_id}
              schema={@schema}
              current_user={@current_user}
              form_blueprint={@form_blueprint}
              has_meta?={@has_meta?}
              has_revisioning?={@has_revisioning?}
              status_revisions={@status_revisions}
              has_scheduled_publishing?={@has_scheduled_publishing?}
              has_alternates?={@has_alternates?}
              body_tabs={@body_tabs}
              active_tab={@active_tab}
              read_only_text={@read_only_text}
              read_generation={@read_generation}
              source_locked={Translation.locked?(@translation)}
            />
          </.form>

          <.live_component
            :if={@impact_review}
            module={BrandoAdmin.Components.EntryReview}
            id={"#{@id}-impact"}
            request={@impact_review}
            form_id={@id}
            user={@current_user}
            form_cid={@myself}
            origin={@impact_review.origin}
          />

          <.drawer_recovery_form
            id={@id}
            myself={@myself}
            type={@editing_drawer_type}
            resource_id={@editing_resource_id}
            field={@editing_field}
            path={@editing_path}
            schema={@editing_schema}
            changes={@editing_drawer_changes}
          />

          <%!-- A heavy entry's block fields as outlines until its blocks
                have loaded; `@block_map` is built from them. --%>
          <EntrySkeleton.blocks
            :for={%{name: block_field, opts: field_opts} <- @form_blueprint.blocks}
            :if={
              @has_blocks? && !@blocks_ready? && !field_opts[:footnote_fields] &&
                block_field not in @hidden_block_fields
            }
            count={Map.get(@block_counts, block_field, 0)}
            site={@site_key}
          />
          <.live_component
            :for={{block_field, block_module, entry_blocks, field_opts} <- (@blocks_ready? && @block_map) || []}
            :if={@has_blocks?}
            :key={block_field}
            module={BlockField}
            block_module={block_module}
            block_field={block_field}
            form_name={@fields_seed.form.name}
            named_form={@form_blueprint.name}
            opts={field_opts}
            hidden={block_field in @hidden_block_fields}
            id={"#{@id}-blocks-#{block_field}"}
            entry={@entry_for_blocks}
            entry_blocks={entry_blocks}
            templates={Map.get(@starting_templates, block_field, [])}
            current_user={@current_user}
            form_id={@id}
            live_preview_active?={@live_preview_active?}
            live_preview_cache_key={@live_preview_cache_key}
            source_locked={Translation.locked?(@translation)}
            source_url={Translation.source_url(@translation)}
            private_session={@private_session}
          />

          <Primitives.submit_button
            :if={@layout == :entry && @blocks_ready?}
            disabled={!@tab_editing?}
            processing={@processing}
            form_id={@id}
            label={gettext("Save and close")}
            shortcut={%{key: "S", shift: true}}
            icon="check"
            class="btn btn--lg btn--save submit-button"
          />

          <%!-- A settings screen has one Save, in a bar that stays in view. --%>
          <div :if={@layout == :settings} class="settings-save-bar">
            <.live_component
              module={DraftRecoveryComponent}
              id={DraftRecoveryComponent.status_id(@id)}
              dom_id={"#{@id}-save-state"}
              part={:status}
              seed={@draft_seed}
              saved_at={Map.get(@entry, :updated_at)}
              target={@myself}
              entry_id={@entry_id}
            />
            <Primitives.submit_button
              processing={@processing}
              disabled={!@blocks_ready? or !@tab_editing?}
              form_id={@id}
              label={gettext("Save")}
              shortcut={%{key: "S"}}
              icon="check"
              class="btn btn--lg btn--save submit-button"
            />
          </div>

          <div :if={@footer} class="form-footer">
            {render_slot(@footer)}
          </div>
        </div>

        <.live_component
          :if={notes?(@layout, @entry_id)}
          module={NotesDrawer}
          id={"#{@id}-notes"}
          schema={@schema}
          entry_id={@entry_id}
          entry_title={EntryHeader.title(@schema, @entry)}
          current_user={@current_user}
          form_id={@id}
        />

        <.live_preview
          has_blocks?={@has_blocks?}
          live_preview_active?={@live_preview_active?}
          live_preview_cache_key={@live_preview_cache_key}
          live_preview_target={@live_preview_target}
          target={@myself}
          trigger_id={"#{@id}-preview-trigger"}
        />
      </div>
    </div>
    """
  end

  # Notes belong to a saved entry, in the entry editor (not settings screens).
  defp notes?(layout, entry_id), do: layout == :entry and not is_nil(entry_id)

  defp notes_label(0), do: gettext("Notes")
  defp notes_label(count), do: ngettext("Notes, %{count} open", "Notes, %{count} open", count)

  attr :id, :string, required: true
  attr :target, :any, required: true
  attr :languages?, :any, required: true
  attr :review?, :boolean, required: true
  attr :share?, :any, required: true
  attr :sharing?, :boolean, required: true
  attr :disabled, :boolean, default: false

  # The entry toolbar's "⋯" menu: the tools an editor reaches for now and
  # then. Each item does what its toolbar button did; a form with none of
  # them has no menu. `Brando.FloatingDropdown` opens it in the top layer,
  # keeps the trigger's `aria-expanded`, closes it on Escape or a choice and
  # gives the focus back to the trigger.
  defp toolbar_more(assigns) do
    ~H"""
    <div
      :if={@languages? || @share? || @review?}
      id={"#{@id}-more"}
      class="form-tool-more"
      phx-hook="Brando.FloatingDropdown"
      data-placement="bottom-end"
    >
      <button
        id={"#{@id}-more-trigger"}
        type="button"
        class="form-tool-more-trigger form-tool-icon"
        popovertarget={"#{@id}-more-menu"}
        aria-expanded="false"
        aria-label={gettext("More")}
        data-tooltip={gettext("More")}
        aria-busy={to_string(@sharing?)}
        disabled={@disabled}
      >
        <%!-- Sharing takes a moment while the blocks are gathered; the menu
              has closed by then, so its trigger spins until the link is ready. --%>
        <span class="form-tool-share-spinner" aria-hidden="true"></span>
        <.icon name="ellipsis" class="s" />
      </button>
      <div id={"#{@id}-more-menu"} class="form-tool-more-menu" popover="auto">
        <button
          :if={@languages?}
          type="button"
          class="menu-item"
          phx-click={toggle_drawer("##{@id}-alternates-drawer")}
          aria-haspopup="dialog"
        >
          <.icon name="languages" />
          <span>{gettext("Languages")}</span>
        </button>
        <button
          :if={@review?}
          type="button"
          class="menu-item"
          data-collect-entry="review"
          phx-click={JS.push("review_entry", target: @target)}
        >
          <.icon name="copy" />
          <span>{gettext("Review changes")}</span>
        </button>
        <button
          :if={@share?}
          type="button"
          class="menu-item"
          data-collect-entry="share"
          phx-click={JS.push("share_link", target: @target)}
          aria-busy={to_string(@sharing?)}
          disabled={@sharing?}
        >
          <.icon name="external-link" />
          <span>{gettext("Share preview")}</span>
        </button>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :myself, :any, required: true
  attr :type, :string
  attr :resource_id, :any
  attr :field, :string
  attr :path, :list
  attr :schema, :string
  attr :changes, :string

  @doc """
  The hidden form that names the open image, video or file drawer, so that
  `recover_drawer_state` can reopen it after a reconnect.

  Render it after the main form: LiveView sends recovery events in document
  order, and a drawer is only restored for a struct the form holds at its
  path, so the main form has to recover its rows first.
  """
  def drawer_recovery_form(assigns) do
    ~H"""
    <form
      id={"#{@id}-drawer-recovery"}
      phx-change="noop"
      phx-auto-recover="recover_drawer_state"
      phx-target={@myself}
      class="hidden"
    >
      <input type="hidden" name="drawer[type]" value={@type} />
      <input type="hidden" name="drawer[resource_id]" value={@resource_id} />
      <input type="hidden" name="drawer[field]" value={@field} />
      <input type="hidden" name="drawer[path]" value={Jason.encode!(@path || [])} />
      <input type="hidden" name="drawer[schema]" value={@schema} />
      <input type="hidden" name="drawer[form_id]" value={@id} />
      <input type="hidden" name="drawer[changes]" value={@changes} />
    </form>
    """
  end

  attr :form_id, :string, required: true
  attr :schema, :atom, required: true
  attr :entry_id, :any, required: true
  attr :read_generation, :integer, required: true
  attr :presences, :map
  attr :current_user, :map, required: true

  # The editors present, each dotted in the colour their field presence has
  # (`data-presence-color-index`, by position, as fieldPresence.js counts it).
  # Another editor's avatar is a button: it follows
  # where they work (the `Brando.Form` hook scrolls to the block and field
  # they move to, until this editor scrolls or clicks), shown by
  # `follow_frame/1`. The count of editors is in each avatar's tooltip.
  def form_presences(assigns) do
    assigns = assign(assigns, :count, map_size(assigns.presences))

    ~H"""
    <div class="page-presences" data-presence-count={@count}>
      <%= for {{_, user}, index} <- Enum.with_index(@presences) do %>
        <div
          :if={user.id == @current_user.id}
          class={["user-presence visible", user[:frontend?] && "is-frontend"]}
          data-presence-user-id={user.id}
          data-presence-color-index={rem(index, 6)}
          title={presence_title(user, @count)}
        >
          <.presence_avatar user={user} />
        </div>
        <button
          :if={user.id != @current_user.id}
          type="button"
          class={["user-presence visible", user[:frontend?] && "is-frontend"]}
          data-presence-user-id={user.id}
          data-presence-color-index={rem(index, 6)}
          data-presence-name={user.name}
          data-follow-user={user.id}
          aria-pressed="false"
          aria-label={gettext("Follow %{name}", name: user.name)}
          data-tooltip={presence_title(user, @count)}
        >
          <.presence_avatar user={user} />
        </button>
      <% end %>
      <.live_component
        :if={is_integer(@entry_id)}
        module={Agents}
        id={"#{@form_id}-agents"}
        schema={@schema}
        entry_id={@entry_id}
        current_user={@current_user}
        read_generation={@read_generation}
      />
    </div>
    """
  end

  attr :id, :string, required: true

  # Follow mode (`assets/src/Presence/follow.js`): while this editor follows
  # another one, a frame in that editor's presence colour runs round the
  # editing area, and a chip under the toolbar names them, with × to stop.
  # Neither takes a click but the chip. Shown and coloured with sticky
  # attributes (`is-following`, `data-presence-color-index`); the name is the
  # client's, in an ignored span.
  defp follow_frame(assigns) do
    ~H"""
    <div class="follow-frame" data-testid="follow-frame" aria-hidden="true"></div>
    <div class="follow-chip" data-testid="follow-chip">
      <.icon name="eye" />
      <span
        id={"#{@id}-follow-label"}
        class="follow-chip-label"
        phx-update="ignore"
        aria-live="polite"
        data-label={gettext("Following %{name}", name: "%{name}")}
      ></span>
      <button type="button" class="follow-chip-stop" data-testid="follow-stop" aria-label={gettext("Stop following")}>
        <.icon name="x" />
      </button>
    </div>
    """
  end

  attr :user, :map, required: true

  defp presence_avatar(assigns) do
    ~H"""
    <div class="avatar" data-popover={presence_label(@user)} role="img" aria-label={presence_label(@user)}>
      <%= if @user.avatar do %>
        <Content.image image={@user.avatar} size={:thumb} />
      <% else %>
        <.icon name="user" class="avatar-placeholder" />
      <% end %>
      <span :if={@user[:frontend?]} class="user-presence-website" aria-hidden="true">
        <.icon name="globe" />
      </span>
    </div>
    """
  end

  # Someone editing from the website (frontend edit mode) says so.
  defp presence_label(%{frontend?: true, name: name}), do: gettext("%{name} · editing on the website", name: name)
  defp presence_label(user), do: user.name

  # An avatar's tooltip: who it is, and how many are here when there are several.
  defp presence_title(user, count) when count > 1,
    do: presence_label(user) <> " · " <> ngettext("%{count} editing", "%{count} editing", count)

  defp presence_title(user, _count), do: presence_label(user)

  # A change of `read_generation` draws every fieldset again, down to a
  # subform's rows (`Fieldset`, `Subform`), so inputs that keep read
  # decisions (`Input.Entries`) update and decide anew. The frontend editor's
  # field gets it the same way. EntriesInputMaskingTest covers it.
  def form_tabs(assigns) do
    ~H"""
    <div
      :for={tab <- @tabs}
      :key={tab.name}
      class={["form-tab", @active_tab == tab.name && "active"]}
      data-tab-name={tab.name}
      data-form-tab-panel
    >
      <div class="row">
        <.tab_fields
          tab={tab}
          read_only_text={@read_only_text}
          current_user={@current_user}
          schema={@schema}
          form={@form}
          form_cid={@form_cid}
          form_id={@form_id}
          read_generation={@read_generation}
          source_locked={@source_locked}
        />
      </div>
    </div>
    """
  end

  def tab_fields(assigns) do
    ~H"""
    <.alert :for={alert <- Map.get(@tab, :alerts) || []} :if={alert_shown?(alert, @form)} type={alert.type}>
      <:icon>
        <.icon name="triangle-alert" />
      </:icon>
      <%= if is_binary(alert.content) do %>
        {g(@form.source.data.__struct__, alert.content)}
      <% else %>
        {component(
          BlueprintForms.alert_component(alert.content),
          [
            form: @form,
            schema: @schema,
            current_user: @current_user,
            form_cid: @form_cid,
            form_id: @form_id
          ],
          {__ENV__.module, __ENV__.function, __ENV__.file, __ENV__.line}
        )}
      <% end %>
    </.alert>
    <%= for {fieldset, idx} <- Enum.with_index(@tab.fields) do %>
      <%= if fieldset.__struct__ == Brando.Blueprint.Forms.Alert do %>
        <.alert :if={alert_shown?(fieldset, @form)} type={fieldset.type}>
          <:icon>
            <.icon name="triangle-alert" />
          </:icon>
          <%= if is_binary(fieldset.content) do %>
            {g(@form.source.data.__struct__, fieldset.content)}
          <% else %>
            {component(
              BlueprintForms.alert_component(fieldset.content),
              [
                form: @form,
                schema: @schema,
                current_user: @current_user,
                form_cid: @form_cid,
                form_id: @form_id
              ],
              {__ENV__.module, __ENV__.function, __ENV__.file, __ENV__.line}
            )}
          <% end %>
        </.alert>
      <% else %>
        <Fieldset.render
          id={"#{@form.id}-fieldset-#{@tab.name}-#{idx}"}
          relations={Brando.Blueprint.Relations.__relations__(@schema)}
          form={@form}
          fieldset={fieldset}
          read_only_text={@read_only_text}
          current_user={@current_user}
          form_cid={@form_cid}
          form_id={@form_id}
          read_generation={@read_generation}
          source_locked={@source_locked}
        />
      <% end %>
    <% end %>
    """
  end

  defp extract_transformers(%Brando.Blueprint.Forms.Form{transformers: transformers}), do: transformers

  def allow_uploads(socket) do
    # Field, gallery, block and var uploads (images, files, videos, including
    # direct-to-CDN transport) go through the sticky UploadManager
    # (`.claude/skills/brando-uploads/architecture.md`); Mux/Bunny/
    # Cloudflare video strategies keep their provider hooks, and the Transformer
    # component manages its own uploads. Only the image editor's "save as new
    # copy" upload is form-owned.
    default_socket =
      socket
      |> allow_upload(:image_editor_upload,
        accept: ~w(.jpg .jpeg .png .webp),
        max_file_size: @image_editor_max_file_size,
        max_entries: 1,
        auto_upload: true,
        progress: &__MODULE__.handle_image_editor_upload_progress/3
      )

    socket_with_image_uploads = default_socket
    socket_with_gallery_uploads = socket_with_image_uploads

    socket_with_file_uploads =
      socket_with_gallery_uploads

    socket_with_video_uploads = socket_with_file_uploads

    socket_with_video_uploads
  end

  # A tab that edits no more (`## One tab per user edits`) takes what reads
  # the entry: the live preview, sections, and what its page has typed, which
  # goes to the editing tab or to a draft it offers. The rest would change the
  # entry.
  def handle_event(event, _params, %{assigns: %{tab_editing?: false}} = socket) when event not in @read_only_events,
    do: {:noreply, socket}

  # What the page has typed that it hasn't heard is stored: it is back after a
  # lost connection, or another of the editor's tabs takes over.
  def handle_event("unstored", %{"inputs" => inputs, "push" => number}, socket) when is_list(inputs) do
    inputs = Enum.flat_map(inputs, &TypedInput.read/1)

    if socket.assigns.tab_release,
      do: {:noreply, socket |> forget_typing(inputs) |> hand_over_tab(inputs)},
      else: {:noreply, socket |> assign(:typed_waiting, %{inputs: inputs, number: number}) |> take_waiting()}
  end

  # A page opened before 0.55 sends its whole form when it is back, and holds
  # its text nowhere else. TODO: remove in 0.56
  def handle_event("draft_capture", params, socket), do: {:noreply, OldPages.keep_capture(socket, params)}

  def handle_event("draft_open", _, socket) do
    case socket.assigns.draft.offers do
      [offer | _] -> {:noreply, Drafts.review(socket, offer.id)}
      [] -> {:noreply, socket}
    end
  end

  def handle_event("draft_review", %{"id" => id}, socket), do: {:noreply, Drafts.review(socket, id)}
  def handle_event("draft_dismiss", _, socket), do: {:noreply, Drafts.dismiss(socket)}

  # A relation another editor's save changed while this editor had changed
  # it too ("Saves by other editors").
  def handle_event("keep_own_relation", %{"field" => name}, socket) do
    {:noreply, drop_conflicts(socket, Enum.filter(relation_conflicts(socket), &(Atom.to_string(&1) == name)))}
  end

  # Text of this editor's whose row is gone (`Form.LooseRows`)
  def handle_event("dismiss_loose_row", %{"id" => id}, socket) do
    socket = UnsavedRows.dismiss(socket, id)
    {:noreply, socket |> assign(:loose_rows, UnsavedRows.loose(socket)) |> Drafts.dirty()}
  end

  def handle_event("take_saved_relation", %{"field" => name}, socket) do
    case Enum.find(relation_conflicts(socket), &(Atom.to_string(&1) == name)) do
      nil -> {:noreply, socket}
      field -> {:noreply, socket |> take_saved_relation(field) |> broadcast_dirty_fields()}
    end
  end

  def handle_event("draft_discard", %{"id" => id}, socket), do: {:noreply, Drafts.discard(socket, id)}

  def handle_event("draft_clean", _, socket) do
    socket = Drafts.dismiss(socket)
    schema = socket.assigns.schema

    url =
      if socket.assigns.entry.id,
        do: schema.__admin_route__(:update, [socket.assigns.entry.id]),
        else: schema.__admin_route__(:create, [])

    {:noreply, push_navigate(socket, to: url)}
  end

  def handle_event(event, %{"id" => id}, socket) when event in ["draft_restore", "draft_restore_compatible"] do
    opts = if event == "draft_restore_compatible", do: [accept_conflict: true, compatible_only: true], else: []

    case Drafts.restore(socket, id, opts) do
      {:draft, socket, draft} ->
        {:noreply, restore_draft(socket, draft, [])}

      {:copy, socket, changeset, unavailable} ->
        payload = socket.assigns.draft.restored.payload
        socket = if payload["working_copy"], do: socket, else: leave_copy(socket)

        # The copy is restored onto the entry that was read again for it
        {:noreply,
         socket
         |> assign_read_entry(socket.assigns.entry)
         |> apply_restored_changeset(changeset, :recovery_copy, payload["working_copy"], unavailable: unavailable)}

      {:error, socket} ->
        {:noreply, socket}
    end
  end

  # The save button and ⌘S push the form's fields rather than submit it, so
  # the focused input keeps the focus and what is typed while the save runs
  # (assets/src/hooks/Form/saveForm.js).
  #
  # The second half of a save carries the token its `b:submit` came with: a
  # token the form no longer holds is a save that already wrote (two quick
  # saves, a button press and ⌘S), and is ignored.
  # ⌘S says to stay with the save, rather than in a push of its own.
  # A heavy entry's blocks are still loading: its tools are disabled, and a
  # shortcut or a click that gets through anyway does nothing. A save would
  # write without the blocks; the rest read the block fields.
  # Closing a preview (recovered after a reconnect) needs no blocks.
  def handle_event(event, _params, %{assigns: %{blocks_ready?: false}} = socket)
      when event in @wait_for_blocks and
             not (event == "open_live_preview" and socket.assigns.live_preview_active?),
      do: {:noreply, socket}

  def handle_event("save_form", %{"form" => form, "token" => token} = request, socket) when is_binary(form) do
    cond do
      not is_integer(token) or token != socket.assigns[:save_token] ->
        {:noreply, socket}

      socket.assigns[:review_guard] && not Tabs.editing?() ->
        {:noreply, cancel_review(socket)}

      true ->
        # An edit waiting for its debounce or shared binding may not have
        # reached the block field yet. The first request owns the baseline.
        socket =
          if request["input_revision"] != socket.assigns[:save_input_revision],
            do: keep_open_after_edit(socket),
            else: socket

        # A collection or a write consumes this token. An early return
        # leaves it in place, so release all the rows that submit collected.
        params = Plug.Conn.Query.decode(form)
        {:noreply, result} = handle_event("save", params, assign(socket, :save_token, :submit))

        # A stale frontend or translation clears processing on refusal.
        # The incoming socket tells us whether this submit collected rows.
        if result.assigns[:save_token] == :submit,
          do: {:noreply, discard_submit(result, socket.assigns.processing)},
          else: {:noreply, result}
    end
  end

  # A toolbar choice travels with the collection it belongs to. A cancelled
  # request never reaches here, and a retry starts with its own options.
  def handle_event("save_form", %{"form" => form} = params, socket) when is_binary(form) do
    if collecting_save?(socket) do
      {:noreply, socket}
    else
      # A missed continuation must never let a retry write the old rows.
      socket = if is_integer(socket.assigns[:save_token]), do: discard_submit(socket), else: socket

      socket =
        assign(socket, save_mode: requested_save_mode(socket, params), save_input_revision: params["input_revision"])

      {:noreply, result} = handle_event("save", Plug.Conn.Query.decode(form), socket)

      # Only a collection needs the choice on the next round trip. Even an
      # early refusal (e.g. an open drawer) must leave a native submit free.
      if result.assigns[:processing], do: {:noreply, result}, else: {:noreply, assign(result, :save_mode, nil)}
    end
  end

  def handle_event("commit_tiptap", %{"form" => form, "target" => target}, socket)
      when is_binary(form) and is_list(target),
      do: handle_event("validate", Map.put(Plug.Conn.Query.decode(form), "_target", target), socket)

  def handle_event("shared_text", params, socket) do
    reply = SharedText.event(socket, params)
    if number = SharedText.push_number(params), do: SharedText.received(socket, number)
    {:reply, reply, socket}
  end

  def handle_event("validate", params, socket) do
    result = validate(params, socket, false)
    if number = SharedText.push_number(params), do: SharedText.received(socket, number)
    result
  end

  # LiveView's form recovery after a reconnect (`phx-auto-recover` on the main
  # form). The browser's form is not an edit: the session has what was typed, or
  # the draft the page names. What had not arrived comes by itself
  # (`"unstored"`). Of the form this takes that name, the new entry it is for,
  # the ticks of a translation's review, and the relations no session has.
  def handle_event("recover_form", params, socket) do
    socket =
      case SharedText.recover_creation(socket, params) do
        {:ok, socket} -> join_text(socket)
        :unchanged -> socket
      end

    # A rich text takes what this leaves in its input, drawn again or not
    # (`reconnected` in assets/src/hooks/TipTap)
    socket = push_event(socket, "b:form_recovered", %{form: "#{socket.assigns.id}_form"})
    socket = socket |> assign(:returned, params["__entry_draft"]) |> take_waiting()

    case recovered_relations(socket, params) do
      nil ->
        socket = socket |> assign(:form_recovered?, true) |> Translation.put_acknowledged(params)
        {:noreply, maybe_finish_live_preview_recovery(socket)}

      params ->
        validate(params, socket, true)
    end
  end

  def handle_event("open_block_upload_folder_browser", params, socket) do
    # upload_name is an opaque correlation key from the UploadTrigger hook —
    # it round-trips as-is through the folder browser and comes back in the
    # `b:block_upload_folder_confirmed` push so the right trigger can match it.
    upload_name = params["upload_name"]
    config_target = params["config_target"] || "default"

    recent_folders =
      case params["recent_folders"] do
        folders when is_list(folders) -> folders
        _ -> []
      end

    file_count = upload_file_count(params["file_count"])

    {video_config, _} = Brando.Uploads.resolve_video_config(params["video_config_target"] || "default")

    send_update(ImagePicker,
      id: "image-picker",
      event: "open_block_upload_browser",
      upload_name: upload_name,
      request_id: params["request_id"],
      file_count: file_count,
      video_count: params["video_count"] || 0,
      video_folder: video_config.upload_path,
      target_label: params["target_label"],
      config_target: config_target,
      initial_folder: params["initial_folder"],
      recent_folders: recent_folders,
      form_id: socket.assigns.id
    )

    # drawer visibility is pushed by the ImagePicker itself (avoids patch race)
    {:noreply, socket}
  end

  def handle_event(event, %{"field" => field} = params, socket)
      when event in ["create_footnote", "open_footnote"] do
    # Resolve both the owning relation and palette from the Blueprint. The
    # client only supplies the field name and marker, never its permissions.
    case Brando.Blueprint.Forms.Footnotes.field(socket.assigns.schema, field) do
      nil ->
        :ok

      config ->
        send_update(BlockField,
          id: "#{socket.assigns.id}-blocks-#{config.blocks}",
          event: event,
          field: config.field,
          params: params
        )
    end

    {:noreply, socket}
  end

  def handle_event("tiptap_link_dialog", params, socket) do
    content_language = socket.assigns.current_user.config.content_language

    TipTapLinkDialog.open(params, content_language)

    {:noreply, socket}
  end

  def handle_event("tiptap_link_result", params, socket) do
    TipTapLinkDialog.receive_result(params)
    {:noreply, socket}
  end

  # Others see the field we are in as locked (`active_field`) until we leave
  # it. Leaving a field ships what we changed; the focus moves first, so a
  # change another editor made to the field we left applies. An image,
  # video or file field is "in" while its drawer is open: the drawer's close
  # sends the blur (without a field), and the inputs inside the drawer, which
  # are not the entry's (`image[alt]`), neither take nor leave the field.
  #
  # Every blur ships: after a reconnect the input still has the focus, but
  # this process never saw it arrive.
  def handle_event("focus", %{"field" => field}, socket) do
    if entry_field?(socket, field),
      do: {:noreply, focus_field(socket, field)},
      else: {:noreply, socket}
  end

  def handle_event("focus", _, socket) do
    {:noreply, socket}
  end

  def handle_event("blur", params, socket) do
    case params["field"] do
      nil ->
        {:noreply, socket |> leave_field() |> ship_all_field_changes() |> maybe_catch_up()}

      field ->
        if entry_field?(socket, field),
          do: {:noreply, socket |> leave_field(field) |> ship_all_field_changes() |> maybe_catch_up()},
          else: {:noreply, socket}
    end
  end

  def handle_event("create_permalink_redirect", _, %{assigns: %{pending_permalink_redirect: nil}} = socket) do
    {:noreply, socket}
  end

  def handle_event("create_permalink_redirect", _, socket) do
    %{redirect: redirect} = socket.assigns.pending_permalink_redirect

    case Brando.Sites.Redirects.create_permalink_redirect(redirect, socket.assigns.current_user) do
      {:ok, _seo} ->
        send(self(), {:toast, gettext("Redirect created")})
        {:noreply, finish_permalink_redirect(socket)}

      {:error, _reason} ->
        {:noreply,
         assign(
           socket,
           :permalink_redirect_error,
           gettext("The entry was saved, but the redirect could not be created. Please try again or continue without it.")
         )}
    end
  end

  def handle_event("skip_permalink_redirect", _, %{assigns: %{pending_permalink_redirect: nil}} = socket) do
    {:noreply, socket}
  end

  def handle_event("skip_permalink_redirect", _, socket) do
    {:noreply, finish_permalink_redirect(socket)}
  end

  # Enter in a field is a native submit. It cannot finish a button or
  # shortcut save either, even one using the form's default destination.
  def handle_event("save", params, %{assigns: %{save_mode: mode, save_token: token}} = socket)
      when not is_nil(mode) and is_integer(token) do
    if collecting_save?(socket),
      do: {:noreply, socket},
      else: handle_event("save", params, discard_submit(socket))
  end

  # The browser never answered a reviewed b:submit. This is an ordinary
  # save, so don't reuse either its guard or the rows it collected.
  def handle_event("save", params, %{assigns: %{review_guard: guard, save_token: token}} = socket)
      when not is_nil(guard) and is_integer(token),
      do: handle_event("save", params, discard_submit(socket))

  # Someone else saved the entry after the frontend editor loaded it. Saving
  # now would write this editor's copy of the blocks over their save.
  def handle_event("save", _params, %{assigns: %{frontend_edit: %{}, frontend_status: %{stale: %{} = stale}}} = socket) do
    {:noreply,
     socket
     |> assign(:processing, false)
     |> push_event("b:alert", %{
       title: gettext("Not saved"),
       message:
         gettext(
           "%{name} saved this page after you opened the editor. Reload the block to get their changes, then make yours again.",
           name: stale.name
         ),
       type: "error"
     })}
  end

  # The translation panel's button on a form behind its edit session: the
  # form takes the session's version, replacing this editor's unsaved
  # changes to the entry's own fields.
  def handle_event("load_session_version", _params, socket) do
    if Translation.behind?(socket.assigns),
      do: {:noreply, catch_up_translation(socket)},
      else: {:noreply, socket}
  end

  # A synchronized translation whose edit session moved on to a version
  # this form does not hold (another editor saved): its blocks are that
  # version's, its other fields are not. The panel's button loads it.
  def handle_event("save", _params, %{assigns: %{translation: %{behind?: true}}} = socket) do
    {:noreply,
     socket
     |> assign(:processing, false)
     |> push_event("b:alert", %{
       title: gettext("Not saved"),
       message:
         gettext(
           "Another editor saved this translation, and its blocks now have newer changes from the source. Load them in the translation panel to save. Your unsaved changes to the other fields are replaced; your block changes are kept."
         ),
       type: "error"
     })}
  end

  def handle_event("save", params, %{assigns: %{draft_save_checked?: false}} = socket) do
    case Drafts.check_save(socket) do
      {:error, socket} ->
        {:noreply, discard_submit(socket, true)}

      :ok ->
        {:noreply, result} = handle_event("save", params, assign(socket, :draft_save_checked?, true))
        {:noreply, result |> assign(:draft_save_checked?, false) |> take_after_save()}
    end
  end

  def handle_event("save", _, %{assigns: %{pending_permalink_redirect: pending}} = socket) when not is_nil(pending) do
    {:noreply, socket}
  end

  def handle_event("save", _params, %{assigns: %{editing_image?: true}} = socket) do
    {:noreply,
     push_event(socket, "b:alert", %{
       title: gettext("Error"),
       message:
         gettext(
           "You must close the image drawer before saving this form. You might have changes to an image that has not been processed, which might lead to broken image links. Close the image drawer, allow processing to finish (if any), then try to save again."
         ),
       type: "error"
     })}
  end

  def handle_event("save", _params, %{assigns: %{editing_file?: true}} = socket) do
    {:noreply,
     push_event(socket, "b:alert", %{
       title: gettext("Error"),
       message:
         gettext(
           "You must close the file drawer before saving this form. You might have changes to a file that has not been processed, which might lead to broken links. Close the file drawer, allow processing to finish (if any), then try to save again."
         ),
       type: "error"
     })}
  end

  @decorate span("brando.form.save",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry_id]
            )
  def handle_event(
        "save",
        params,
        %{
          assigns: %{
            has_blocks?: true,
            all_blocks_received?: true,
            all_transformers_received?: true
          }
        } = socket
      ) do
    socket = socket |> assign(save_token: nil, save_collecting_since: nil) |> apply_held_remote()

    case cast_save(take_row_event(socket, params, nil), params) do
      {:ok, socket, cast} -> write_with_blocks(socket, params, cast)
      :busy -> refused_save_with_blocks(socket, :try_again)
    end
  end

  def handle_event("save", params, %{assigns: assigns} = socket)
      when assigns.has_blocks? or (assigns.has_transformers? and not assigns.all_transformers_received?) do
    if is_nil(socket.assigns[:save_token]) and collecting_save?(socket),
      do: {:noreply, socket},
      else:
        socket
        |> take_row_event(params, nil)
        |> assign(:save_inputs, SharedText.collect_inputs(socket, params))
        |> collect_for_save()
  end

  @decorate span("brando.form.save",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry_id]
            )
  def handle_event(
        "save",
        params,
        %{assigns: %{has_blocks?: false, all_transformers_received?: true}} = socket
      ) do
    # The token of the `b:submit` this write answers is used up, as in the
    # save with blocks: the same token again is a save that wrote already.
    socket =
      socket |> assign(save_token: nil, save_collecting_since: nil) |> apply_held_remote() |> ship_all_field_changes()

    case cast_save(take_row_event(socket, params, nil), params) do
      {:ok, socket, cast} ->
        write_without_blocks(socket, params, cast)

      :busy ->
        {:noreply,
         socket |> assign(:processing, false) |> reset_transformer_changesets() |> refused_save_error(:try_again)}
    end
  end

  def handle_event(
        "duplicate_image",
        %{"image_id" => image_id},
        %{assigns: %{singular: singular, current_user: current_user}} = socket
      ) do
    case Images.duplicate_image(image_id, current_user) do
      {:ok, image} ->
        send_update(__MODULE__,
          id: "#{singular}_form",
          action: :update_edit_image,
          image: image
        )

        send(self(), {:toast, gettext("Image duplicated")})

      {:error, :forbidden} ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})

      _error ->
        :ok
    end

    {:noreply, socket}
  end

  # An image's own form: the entry is the image, so the editor works on it
  # directly rather than on an image field of the entry.
  def handle_event("open_own_image_editor", _, %{assigns: %{entry: %Images.Image{} = image}} = socket) do
    {:noreply,
     socket
     |> assign(:image_editor_target, nil)
     |> assign(:edit_image, %{path: [], field: nil, relation_field: nil, image: image, id: image.id, own: true})
     |> assign(:image_changeset, change(image))
     |> push_event("b:image_editor:init", image_editor_payload(image))}
  end

  def handle_event("open_own_image_editor", _, socket), do: {:noreply, socket}

  def handle_event("open_image_editor", %{"image_id" => _image_id}, socket) do
    %{edit_image: edit_image} = socket.assigns

    {:noreply,
     socket
     |> assign(:image_editor_target, nil)
     |> push_event("b:image_editor:init", field_image_editor_payload(socket, edit_image, edit_image.image))}
  end

  def handle_event(
        "image_editor_save",
        %{"mode" => "replace", "focal_x" => _x, "focal_y" => _y} = params,
        %{assigns: %{current_user: current_user}} = socket
      ) do
    edit_image = image_editor_target(socket)
    block_target = Map.get(edit_image, :block_target)

    saved =
      if params["crop_applied"],
        do: cropped_editor_image(params, edit_image),
        else: refocused_editor_image(params, edit_image, current_user)

    case saved do
      {:ok, updated_image} ->
        # Subscribe to PubSub BEFORE queuing processing so inline Oban
        # broadcasts aren't missed. Always subscribe — both block and non-block
        # paths need processing notifications to update their UI.
        Phoenix.PubSub.subscribe(Brando.pubsub(), Images.image_topic(updated_image.id))

        if block_target do
          send(self(), {:register_pending_block_image, updated_image.id, block_target})
        end

        # For non-crop case, queue processing after subscribing.
        unless params["crop_applied"] do
          # Silent: the editor and drawer show the image processing themselves; the
          # old top-of-page progress bar would be a second, older indicator.
          Images.Processing.queue_processing(updated_image, current_user, [], silent: true)
        end

        # For crop_applied, processing was already queued by the controller.
        # With Oban inline testing, the broadcast was sent before we subscribed.
        # Re-fetch to get the latest state (may already be processed).
        updated_image =
          if params["crop_applied"] do
            {:ok, fresh} = Images.get_image(updated_image.id)
            fresh
          else
            updated_image
          end

        send(self(), {:toast, gettext("Changes saved. Image is reprocessing.")})

        if block_target do
          # Block path: update image drawer; PubSub hooks handle the block component.
          singular = socket.assigns.singular

          send_update(__MODULE__,
            id: "#{singular}_form",
            action: :update_edit_image,
            image: updated_image
          )

          {:noreply, socket}
        else
          {:noreply, show_saved_editor_image(socket, edit_image, updated_image)}
        end

      # No grant to change the image: the editor has closed, and what it was
      # opened from stays as it was.
      {:error, :forbidden} ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        {:noreply, socket}
    end
  end

  def handle_event(
        "image_editor_save",
        %{"mode" => "new_copy", "focal_x" => _x, "focal_y" => _y} = params,
        socket
      ) do
    # Store focal and config_target so they can be applied once the upload completes.
    # Used by both block and non-block paths.
    config_target = Map.get(params, "config_target", "default")

    # The image the copy is made from, and the block, gallery or field it goes
    # back to (`image_editor_copy_created/2`): the drawer closes at once, and an
    # editor opened elsewhere before the upload finishes replaces `edit_image`.
    {:noreply,
     socket
     |> assign(:image_editor_focal, editor_focal(params))
     |> assign(:image_editor_config_target, config_target)
     |> assign(:image_editor_copy_of, copy_destination(socket, image_editor_target(socket)))}
  end

  # A locked field keeps its video; the drawer closes.
  def handle_event("reset_video_field", _, %{assigns: %{edit_video: edit_video}} = socket) do
    if edit_asset_locked?(socket, edit_video),
      do: {:noreply, socket |> assign(:editing_video?, false) |> assign_drawer_recovery_state()},
      else: reset_video_field(socket)
  end

  def handle_event("browse_video_thumbnail", _, socket) do
    video = socket.assigns.edit_video.video

    send_update(ImagePicker,
      id: "image-picker",
      config_target: Brando.Assets.ConfigTarget.serialize({"image", Brando.Videos.Video, :thumbnail}),
      event_target: socket.assigns.myself,
      multi: false,
      selected_images: if(video && video.thumbnail_id, do: [video.thumbnail_id], else: []),
      pick_values: if(video && video.id, do: %{"video_id" => video.id}, else: %{}),
      form_id: socket.assigns.id
    )

    {:noreply, socket}
  end

  # The image picker's pick, when the video drawer opened it for a thumbnail
  # (`browse_video_thumbnail`) — the only time the form is its target. Saved
  # at once, like `reset_video_thumbnail`.
  # A copy from the whole library can be ready after the drawer moved on to
  # another video: the pick names its video, and goes to that one.
  def handle_event("select_image", %{"id" => image_id, "video_id" => video_id}, socket) do
    case socket.assigns.edit_video do
      %{video: %{id: current_id}} when current_id != nil ->
        if to_string(current_id) == to_string(video_id),
          do: handle_event("select_image", %{"id" => image_id}, socket),
          else: {:noreply, set_thumbnail_elsewhere(socket, video_id, image_id)}

      _ ->
        {:noreply, set_thumbnail_elsewhere(socket, video_id, image_id)}
    end
  end

  def handle_event("select_image", %{"id" => image_id}, socket) do
    edit_video = socket.assigns.edit_video

    with %{video: %{id: video_id} = video} when not is_nil(video_id) <- edit_video,
         {:ok, image} <- Brando.Images.get_image(image_id),
         {:ok, updated_video} <-
           video
           |> change(%{thumbnail_id: image.id})
           |> Map.put(:action, :update)
           |> Brando.Videos.update_video(socket.assigns.current_user) do
      send_update(ImagePicker, id: "image-picker", selected_images: [image.id])
      {:noreply, assign(socket, :edit_video, %{edit_video | video: %{updated_video | thumbnail: image}})}
    else
      _ ->
        send(self(), {:toast, gettext("Could not set video thumbnail")})
        {:noreply, socket}
    end
  end

  def handle_event("reset_video_thumbnail", _, socket) do
    edit_video = socket.assigns.edit_video

    case edit_video.video do
      # Persist immediately — save_video rebuilds its changeset from the
      # struct, so an in-memory-only reset would silently never reach the DB.
      %{id: id} = video when not is_nil(id) ->
        changeset =
          video
          |> change(%{thumbnail_id: nil})
          |> Map.put(:action, :update)

        case Brando.Videos.update_video(changeset, socket.assigns.current_user) do
          {:ok, updated_video} ->
            updated_video = %{updated_video | thumbnail: nil}
            {:noreply, assign(socket, :edit_video, %{edit_video | video: updated_video})}

          # No grant to change the video: its drawer stays open as it was.
          {:error, :forbidden} ->
            send(self(), {:toast, gettext("You do not have permission for this action.")})
            {:noreply, socket}

          {:error, %Changeset{} = failed_changeset} ->
            require Logger
            Logger.error("==> reset_video_thumbnail failed: #{inspect(failed_changeset.errors)}")
            send(self(), {:toast, gettext("Could not reset video thumbnail")})
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("change_preview_target", %{"target" => target}, socket) do
    {:noreply, assign(socket, :live_preview_target, target)}
  end

  # A locked field keeps its file; the drawer closes.
  def handle_event("reset_file_field", _, %{assigns: %{edit_file: edit_file}} = socket) do
    if edit_asset_locked?(socket, edit_file),
      do: {:noreply, socket |> assign(:editing_file?, false) |> assign_drawer_recovery_state()},
      else: reset_file_field(socket)
  end

  # A locked field keeps its image; the drawer closes.
  def handle_event("reset_image_field", _, %{assigns: %{edit_image: edit_image}} = socket) do
    if edit_asset_locked?(socket, edit_image),
      do: {:noreply, socket |> assign(:editing_image?, false) |> assign_drawer_recovery_state()},
      else: reset_image_field(socket)
  end

  def handle_event("validate_file", %{"file" => file_params}, socket) do
    file = socket.assigns.edit_file.file || %Brando.Files.File{}

    file_changeset =
      file
      |> Brando.Files.File.changeset(file_params, socket.assigns.current_user)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :file_changeset, file_changeset)}
  end

  def handle_event("validate_file", _, socket) do
    {:noreply, socket}
  end

  # Write with AI in a top-level rich text field's toolbar. The reply goes
  # back to the editor as a suggestion; nothing here writes the field.
  def handle_event("tiptap_ai_generate", params, socket) do
    with {:ok, field} <- safe_to_existing_atom(params["field_key"]),
         true <- is_binary(params["field_name"]),
         %BlueprintForms.Input{type: :rich_text, opts: opts} <-
           BlueprintForms.get_field(field, socket.assigns.form_blueprint),
         config = RichTextAI.input_config(opts || []),
         true <- RichTextAI.enabled?(config),
         false <- FieldActions.locked?(opts, socket.assigns.current_user),
         {:ok, _path, ^field, _segments} <- parse_form_field_name(params["field_name"], socket.assigns.singular),
         {:ok, _prompt} <- RichTextAI.prompt(nil, params) do
      request = {:tiptap, params["tiptap_id"], params["request_id"]}

      {:noreply,
       with_ai_blocks(socket, request, config[:from] || [], fn
         socket, {:ok, blocks} ->
           RichTextAI.start(
             socket,
             params,
             write_with_ai_prompt(socket, config, params, blocks),
             RichTextAI.ai_opts(config)
           )

         socket, :unanswered ->
           push_event(socket, "b:tiptap:ai:#{params["tiptap_id"]}", %{request_id: params["request_id"], error: true})
       end)}
    else
      _ ->
        {:noreply,
         push_event(socket, "b:tiptap:ai:#{params["tiptap_id"]}", %{request_id: params["request_id"], error: true})}
    end
  end

  def handle_event("tiptap_ai_cancel", params, socket) do
    {:noreply, socket |> cancel_ai_blocks(params) |> RichTextAI.cancel(params)}
  end

  # An AI action on the field (`ai_actions:`, a deprecated `ai:`, or a meta
  # field's site prompt): the prompt is built here, from the unsaved form, and
  # the field's suggestion panel asks the model and shows the reply until the
  # editor accepts or discards it.
  def handle_event("run_field_action", %{"field" => field, "action" => action} = params, socket) do
    with {:ok, field_atom} <- safe_to_existing_atom(field),
         {:ok, action_atom} <- safe_to_existing_atom(action),
         {actions, type} <- field_ai_actions(socket, field_atom),
         %BlueprintForms.AIAction{} = ai_action <- Enum.find(actions, &(&1.name == action_atom)),
         true <- FieldAction.available?(ai_action) do
      panel = field_action_panel(socket, field_atom, params["panel"])

      {:noreply,
       with_ai_blocks(socket, {:field_action, panel}, ai_action.from, fn
         socket, {:ok, blocks} ->
           send_update(FieldActions, id: panel, run: field_action_run(socket, field_atom, ai_action, type, blocks))
           socket

         socket, :unanswered ->
           run = field_action_run(socket, field_atom, ai_action, type, nil)
           send_update(FieldActions, id: panel, run: %{run | build: fn -> {:error, :blocks_unanswered} end})
           socket
       end)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(
        "save_file",
        %{"file" => file_params},
        %{
          assigns: %{
            form: form,
            entry: entry,
            schema: schema,
            singular: singular,
            edit_file: %{file: file, path: path, field: field, relation_field: relation_field} = edit_file,
            current_user: current_user
          }
        } = socket
      ) do
    entry_or_default = entry || struct(schema)

    validated_changeset =
      file
      |> Brando.Files.File.changeset(drawer_params(file_params, "file"), current_user)
      |> Map.put(:action, :update)
      |> Brando.Trait.run_trait_before_save_callbacks(
        Brando.Files.File,
        current_user
      )

    case Brando.Files.update_file(validated_changeset, current_user) do
      {:ok, updated_file} ->
        Brando.Blueprint.AfterSave.run(
          Brando.Files.File,
          updated_file,
          validated_changeset,
          current_user
        )

        edit_file = Map.put(edit_file, :file, updated_file)
        relation_key = relation_field_key(relation_field, field)

        updated_changeset =
          form.source
          |> put_key_at(path, relation_key, file.id)
          |> put_asset_in_data(path, field, updated_file)

        updated_entry =
          entry_with_relation(entry_or_default, updated_changeset, path ++ [field], fn _ -> updated_file end)

        # this is only for fresh uploads.
        if !updated_file.cdn && Brando.CDN.enabled?(Brando.Files) do
          # TODO __ FIGURE OUT FULL_PATH
          full_field_path = []
          Brando.CDN.queue_upload(updated_file, current_user, full_field_path)
        end

        {:noreply,
         socket
         |> ship_all_field_changes()
         |> assign(:entry, updated_entry)
         |> refresh_asset_in_preview(path, field, updated_file)
         |> put_form(to_form(updated_changeset, []))
         |> assign(:file_changeset, validated_changeset)
         |> assign(:editing_file?, false)
         |> assign(:edit_file, edit_file)
         |> assign_drawer_recovery_state()
         |> push_event("b:validate", %{
           target: field_name(singular, path ++ [relation_key]),
           value: file.id
         })}

      {:error, :forbidden} ->
        refused_drawer_save(socket, "file", validated_changeset)
    end
  end

  # without file in params
  def handle_event("save_file", _, socket) do
    {:noreply, assign_drawer_recovery_state(socket)}
  end

  def handle_event("validate_image", %{"image" => image_params}, socket) do
    # Cast rather than change: the fields are language → text maps, and a
    # plain string (older recovery state) must land under the default language.
    image_changeset =
      socket.assigns.edit_image.image
      |> cast(Map.take(image_params, ["title", "credits", "alt"]), [:title, :credits, :alt])
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :image_changeset, image_changeset)}
  end

  def handle_event("validate_image", _, socket) do
    {:noreply, socket}
  end

  # The image form's own "Suggest alt text" (`suggest_alt: true` on its alt
  # field) and the image drawer's: the reply is a suggestion in the field's
  # panel (`AltTextSuggestion`), which the button names.
  def handle_event("suggest_entry_alt_text", params, %{assigns: %{entry: %Images.Image{id: id}}} = socket) do
    case alt_suggestion_panel(params) do
      nil ->
        {:noreply, socket}

      panel ->
        {:noreply,
         socket
         |> assign(:alt_text_suggesting, true)
         |> start_alt_suggestion(
           :suggest_entry_alt_text,
           id,
           panel,
           Changeset.get_field(socket.assigns.form.source, :alt)
         )}
    end
  end

  def handle_event("suggest_alt_text", params, %{assigns: %{edit_image: %{image: %{id: id}}}} = socket) do
    case alt_suggestion_panel(params) do
      nil ->
        {:noreply, socket}

      panel ->
        {:noreply,
         socket
         |> assign(:alt_text_suggesting, true)
         |> start_alt_suggestion(:suggest_alt_text, id, panel, Changeset.get_field(socket.assigns.image_changeset, :alt))}
    end
  end

  # A block opens the image editor, not this drawer, and sets `edit_image`
  # with no field (`:set_edit_image_from_block`), as does the picker's "edit
  # image" after it; the editor's copy goes through `image_editor_upload`. A
  # drawer save in that state has nothing to save: its form is the last image
  # drawer's, so it closes. The next clause would write the image to a field
  # that isn't there.
  def handle_event("save_image", _params, %{assigns: %{edit_image: %{field: nil}}} = socket) do
    {:noreply,
     socket
     |> assign(:editing_image?, false)
     |> assign_drawer_recovery_state()}
  end

  def handle_event(
        "save_image",
        %{"image" => image_params},
        %{assigns: %{edit_image: %{image: image} = edit_image, current_user: current_user}} = socket
      ) do
    validated_changeset =
      image
      |> Images.Image.changeset(drawer_params(image_params, "image"), current_user)
      |> Map.put(:action, :update)
      |> Brando.Trait.run_trait_before_save_callbacks(
        Images.Image,
        current_user
      )

    case Images.update_image(validated_changeset, current_user) do
      {:ok, _} ->
        # Reload from DB — the Oban processing job may have updated
        # status/sizes since the drawer was opened.
        {:ok, updated_image} = Images.get_image(image.id)

        Brando.Blueprint.AfterSave.run(
          Images.Image,
          updated_image,
          validated_changeset,
          current_user
        )

        edit_image = Map.put(edit_image, :image, updated_image)

        {:noreply,
         socket
         |> ship_all_field_changes()
         |> put_drawer_image(edit_image, validated_changeset)
         |> assign(:image_changeset, validated_changeset)
         |> assign(:edit_image, edit_image)
         |> assign(:editing_image?, false)
         |> assign_drawer_recovery_state()}

      {:error, :forbidden} ->
        refused_drawer_save(socket, "image", validated_changeset)

      # The browser has hidden the drawer already: it closes, and says why
      {:error, %Changeset{}} ->
        BrandoAdmin.Toast.send_to(socket.assigns.current_user, gettext("The image details could not be saved"), %{
          level: :error,
          type: :notification
        })

        {:noreply, close_refused_drawer(socket, :editing_image?)}
    end
  end

  # without image in params
  def handle_event("save_image", _params, socket) do
    {:noreply,
     socket
     |> assign(:editing_image?, false)
     |> ship_all_field_changes()
     |> assign_drawer_recovery_state()}
  end

  def handle_event("validate_video", %{"video" => video_params}, socket) do
    video = socket.assigns.edit_video.video || %Brando.Videos.Video{}

    video_changeset =
      video
      |> Brando.Videos.Video.changeset(video_params, socket.assigns.current_user)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :video_changeset, video_changeset)}
  end

  def handle_event("validate_video", _, socket) do
    {:noreply, socket}
  end

  # The drawer's ratio presets. They write the same `aspect_ratio` its custom
  # input does, which then re-renders with the preset, so closing the drawer
  # submits it like any typed value.
  def handle_event(
        "set_video_aspect_ratio",
        %{"value" => value},
        %{assigns: %{video_changeset: %Changeset{}}} = socket
      ) do
    value = if value in [nil, ""], do: nil, else: value
    {:noreply, update(socket, :video_changeset, &Changeset.put_change(&1, :aspect_ratio, value))}
  end

  def handle_event("set_video_aspect_ratio", _, socket), do: {:noreply, socket}

  # The drawer's preview reports the size of the file it loaded, so a video
  # without stored dimensions still shows its shape. Display only; nothing is
  # saved.
  def handle_event(
        "video_preview_dimensions",
        %{"width" => w, "height" => h},
        %{assigns: %{edit_video: %{} = edit_video}} = socket
      )
      when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    {:noreply, assign(socket, :edit_video, Map.put(edit_video, :preview_dimensions, {w, h}))}
  end

  def handle_event("video_preview_dimensions", _, socket), do: {:noreply, socket}

  def handle_event("save_video", %{"video" => video_params} = params, socket) do
    if external_video_params?(video_params) and not external_video_urls_allowed?(socket) do
      send(self(), {:toast, gettext("External video URLs are disabled for this field")})
      {:noreply, socket}
    else
      handle_event("save_video_authorized", params, assign(socket, :video_save_authorized?, true))
    end
  end

  # The drawer can be saved before there is anything to save: opened on a field
  # that has no video, nothing picked and nothing uploaded, and the editor hits
  # save. `edit_video.video` is nil then, and the clause below binds it straight
  # into `Brando.Videos.Video.changeset/3` — where `ChangesetRunner.run/1` reads
  # `schema.__struct__` on nil, raises KeyError, and takes the entry form
  # process down with every unsaved change in it (params like
  # `video[type]=upload` with an empty drawer).
  #
  # Defaulting to `%Video{}` would not do: `update_video/2` further down expects
  # a persisted record, so a struct with no id only moves the failure. There is
  # genuinely nothing to persist here, so close the drawer — which is exactly
  # what the "no video in params" clause below already does.
  #
  # `validate_video/2` guards the same case with `edit_video.video || %Video{}`.
  def handle_event(
        "save_video_authorized",
        %{"video" => _video_params},
        %{assigns: %{edit_video: %{video: nil}, video_save_authorized?: true}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:video_save_authorized?, false)
     |> assign(:editing_video?, false)
     |> assign_drawer_recovery_state()}
  end

  def handle_event(
        "save_video_authorized",
        %{"video" => video_params},
        %{
          assigns: %{
            form: form,
            entry: entry,
            schema: schema,
            singular: singular,
            edit_video:
              %{video: video, path: path, field: field, relation_field: relation_field} =
                edit_video,
            current_user: current_user,
            video_save_authorized?: true
          }
        } = socket
      ) do
    socket = assign(socket, :video_save_authorized?, false)
    entry_or_default = entry || struct(schema)

    validated_changeset =
      video
      |> Brando.Videos.Video.changeset(video_params, current_user)
      |> Map.put(:action, :update)
      |> Brando.Trait.run_trait_before_save_callbacks(
        Brando.Videos.Video,
        current_user
      )

    case Brando.Videos.update_video(validated_changeset, current_user) do
      {:ok, updated_video} ->
        Brando.Blueprint.AfterSave.run(
          Brando.Videos.Video,
          updated_video,
          validated_changeset,
          current_user
        )

        edit_video = Map.put(edit_video, :video, updated_video)
        relation_key = relation_field_key(relation_field, field)
        relation_full_path = path ++ [relation_key]
        field_full_path = path ++ [field]

        updated_changeset =
          form.source
          |> put_key_at(path, relation_key, video.id)
          |> put_asset_in_data(path, field, updated_video)

        updated_entry =
          entry_with_relation(entry_or_default, updated_changeset, field_full_path, fn _ -> updated_video end)

        target_field_name =
          Enum.join([singular | Enum.map(relation_full_path, &"[#{to_string(&1)}]")])

        {:noreply,
         socket
         |> ship_all_field_changes()
         |> assign(:entry, updated_entry)
         |> refresh_asset_in_preview(path, field, updated_video)
         |> put_form(to_form(updated_changeset, []))
         |> assign(:video_changeset, validated_changeset)
         |> assign(:edit_video, edit_video)
         |> assign(:editing_video?, false)
         |> assign_drawer_recovery_state()
         |> push_event("b:validate", %{
           target: target_field_name,
           value: video.id
         })}

      {:error, :forbidden} ->
        refused_drawer_save(socket, "video", validated_changeset)
    end
  end

  # without video in params
  def handle_event("save_video", _, socket) do
    {:noreply,
     socket
     |> assign(:editing_video?, false)
     |> assign_drawer_recovery_state()}
  end

  def handle_event("save_video_authorized", _params, socket), do: {:noreply, socket}

  def handle_event("noop", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("recover_drawer_state", %{"drawer" => drawer_params}, socket) do
    case drawer_params do
      %{"type" => "image", "resource_id" => id} when id != "" ->
        with_drawer_target(socket, drawer_params, &restore_image_drawer/3)

      %{"type" => "video", "resource_id" => id} when id != "" ->
        with_drawer_target(socket, drawer_params, &restore_video_drawer/3)

      %{"type" => "file", "resource_id" => id} when id != "" ->
        with_drawer_target(socket, drawer_params, &restore_file_drawer/3)

      # A drawer was open but carried no resource id — recovery cannot rebuild
      # it, and any edits inside it are gone. Rare, so log it; the clause below
      # is the ordinary "no drawer was open" case and is correctly silent.
      %{"type" => type} when type not in [nil, ""] ->
        require Logger

        Logger.warning(
          "Form (#{socket.assigns.id}) could not recover an open #{type} drawer: " <>
            "no resource_id in the recovery params. In-progress edits in that drawer are lost."
        )

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("share_link", _, socket) do
    send(self(), {:toast, gettext("Gathering blocks for sharing...")})
    socket = assign(socket, :sharing_preview?, true)
    {:noreply, collect_preview(socket, :share)}
  end

  def handle_event("close_entry_review", _, socket) do
    {:noreply, assign(socket, impact_review: nil, impact_collection: nil)}
  end

  def handle_event("review_entry", params, socket) do
    {:noreply, collect_impact(socket, {:open, params["revision"]})}
  end

  def handle_event("store_revision", _, socket) do
    send(self(), {:toast, gettext("Saving a revision...")})

    {:noreply, collect_impact(socket, {:store, nil})}
  end

  def handle_event("select_preview_target", %{"name" => name}, socket) do
    case Enum.find(socket.assigns.live_preview_targets, &(to_string(&1.name) == name)) do
      nil ->
        {:noreply, socket}

      target ->
        close_preview_chooser(socket)

        if socket.assigns.live_preview_active? do
          socket = socket |> Preview.cancel() |> assign(:pending_live_preview_target, target.name)
          {:noreply, collect_preview(socket, :live_preview_target)}
        else
          socket = assign(socket, :live_preview_schema_target, target.name)
          handle_event("open_live_preview", %{}, socket)
        end
    end
  end

  # restore live preview after reconnect via form recovery
  def handle_event(
        "recover_live_preview_state",
        %{"live_preview" => %{"cache_key" => cache_key}},
        socket
      )
      when cache_key != "" do
    if Brando.Authorization.Preview.authorize_write(cache_key, socket.assigns.form.source) == :ok do
      schema = socket.assigns.schema

      socket =
        socket
        |> assign(:live_preview_active?, true)
        |> put_live_preview_key(cache_key)
        |> assign(:live_preview_schema_target, LivePreview.target_name(cache_key))
        |> assign_entry_fields_demanding_live_preview_rerender(schema)
        |> assign_entry_fields_demanding_live_preview_reassign(schema)
        |> push_event("b:live_preview", %{cache_key: cache_key})
        |> push_event("js-exec", %{to: "#sidebar", attr: "data-js-hide"})

      # Do not render the preview here. Recovery is two independent
      # `phx-auto-recover` forms — this one and the main form's `validate` — and
      # LiveView orders them however it likes; measured locally they land about a
      # millisecond apart. `validate` is what rebuilds the entry from the
      # recovered params, so rendering from this handler produces an empty page
      # whenever it happens to go first.
      #
      # Instead both sides mark their half done and whichever finishes last does
      # the render. See `maybe_finish_live_preview_recovery/1`.
      socket
      |> assign(:live_preview_recovery_pending?, true)
      |> maybe_finish_live_preview_recovery()
      |> then(&{:noreply, &1})
    else
      {:noreply, socket}
    end
  end

  def handle_event("recover_live_preview_state", _params, socket) do
    {:noreply, socket}
  end

  # manually re-ship a fresh live preview while the drawer stays open
  def handle_event("refresh_live_preview", _, %{assigns: %{live_preview_active?: true}} = socket) do
    send(self(), {:toast, gettext("Refreshing Live Preview...")})

    if socket.assigns.has_blocks?,
      do: {:noreply, maybe_full_rerender_live_preview(socket, true)},
      else: {:noreply, collect_preview(socket, :live_preview_refresh)}
  end

  # close live_preview
  def handle_event("open_live_preview", _, %{assigns: %{live_preview_active?: true}} = socket) do
    close_preview_chooser(socket)
    LivePreview.cleanup_cache(socket.assigns.live_preview_cache_key)

    socket
    |> Preview.cancel()
    |> assign(:live_preview_active?, false)
    |> assign(:pending_live_preview_target, nil)
    |> assign(:preview_collections, Map.take(socket.assigns.preview_collections, [:share]))
    |> put_live_preview_key(nil)
    |> push_event("js-exec", %{to: "#sidebar", attr: "data-js-show"})
    |> then(&{:noreply, &1})
  end

  def handle_event("open_live_preview", _, socket) do
    message =
      if socket.assigns.has_blocks?,
        do: gettext("Starting Live Preview — fetching initial render..."),
        else: gettext("Starting Live Preview...")

    send(self(), {:toast, message})
    socket = collect_preview(socket, :live_preview)
    {:noreply, push_event(socket, "js-exec", %{to: "#sidebar", attr: "data-js-hide"})}
  end

  def handle_event("open_live_preview_standalone", _, socket) do
    send(self(), {:toast, gettext("Opening stand alone live preview window...")})
    {:noreply, collect_preview(socket, :live_preview_standalone)}
  end

  def handle_event("translate_with_ai", params, socket) do
    keys =
      case params do
        %{"key" => key} when is_binary(key) -> [key]
        _ -> :all
      end

    {:noreply, TranslationFill.start(socket, keys)}
  end

  # A language whose version is in the trash is confirmed first, and the event
  # carries `replace`: that version is deleted for good and the new one created.
  # From the content language switch it carries `content_language`: the new
  # entry's language becomes the person's content language, as when the switch
  # opens a version.
  def handle_event("create_translation", %{"language" => language} = params, socket) do
    %{schema: schema, current_user: user, translation: state} = socket.assigns
    source_id = (state && state.source && state.source.id) || socket.assigns.entry.id

    create =
      if params["replace"] in [true, "true"],
        do: &Brando.Translations.replace_trashed_target/4,
        else: &Brando.Translations.create_target/4

    with :ok <- Brando.Authorization.Boundary.authorize(user, :create, schema),
         {:ok, target} <- create.(schema, source_id, language, user) do
      BrandoAdmin.LiveView.Listing.update_list_entries(schema)

      if params["content_language"] in [true, "true"],
        do:
          {:ok, _user} =
            Brando.Users.update_user(user, %{config: %{content_language: language}}, :system, show_notification: false)

      {:noreply, push_navigate(socket, to: schema.__admin_route__(:update, [target.id]))}
    else
      error -> {:noreply, translation_action_failed(socket, error)}
    end
  end

  def handle_event("make_translation_independent", _, socket) do
    %{schema: schema, current_user: user, entry: entry} = socket.assigns

    with :ok <- Brando.Authorization.Boundary.authorize(user, :update, entry),
         # Copied only when it follows the source now
         shared =
           if(Translation.locked?(socket.assigns.translation),
             do: Brando.Translations.shared_galleries(schema, entry.id),
             else: []
           ),
         {:ok, _member} <- Brando.Translations.make_independent(schema, entry.id, user) do
      BrandoAdmin.LiveView.Listing.update_list_entries(schema)
      send(self(), {:toast, gettext("This translation is now independent.")})

      # Its galleries are copies now (`make_independent/3`). Gallery variables
      # take theirs in the open form (`RenderVar`). A gallery ref shares only
      # when an earlier Brando saved one the source added (`Sync` gives it a
      # copy now); its block holds the source's until the form is opened again.
      if Enum.any?(shared, &match?({Brando.Content.Ref, _, _, _}, &1)),
        do:
          send(self(), {:toast, gettext("Open the translation again before you change the media in its gallery blocks.")})

      # The form keeps its unsaved changes; only the translation state changes.
      {:noreply, Translation.assign_state(socket)}
    else
      error -> {:noreply, translation_action_failed(socket, error)}
    end
  end

  def handle_event("make_translation_source", _, socket) do
    %{schema: schema, current_user: user, entry: entry, translation: state} = socket.assigns

    with :ok <- Brando.Authorization.Boundary.authorize(user, :update, entry),
         :ok <- authorize_source(schema, user, state),
         {:ok, _member} <- Brando.Translations.transfer_source(schema, entry.id, user) do
      BrandoAdmin.LiveView.Listing.update_list_entries(schema)
      send(self(), {:toast, gettext("This translation is now the source.")})
      {:noreply, Translation.assign_state(socket)}
    else
      error -> {:noreply, translation_action_failed(socket, error)}
    end
  end

  def handle_event("toggle_revisions_drawer_status", _, socket) do
    if socket.assigns.entry_id do
      new_status = (socket.assigns.status_revisions == :open && :closed) || :open

      # Send update to revision drawer component to trigger loading if opening
      if new_status == :open do
        send_update(BrandoAdmin.Components.Form.RevisionsDrawer,
          id: "#{socket.assigns.id}-revisions-drawer",
          action: :fetch_revisions
        )
      end

      {:noreply, assign(socket, :status_revisions, new_status)}
    else
      error_title = gettext("Notice")

      error_msg =
        gettext("To create and administrate revisions, the entry must be saved at least one time first.")

      {:noreply, push_event(socket, "b:alert", %{title: error_title, message: error_msg, type: "error"})}
    end
  end

  def handle_event("select_tab", %{"name" => tab_name}, socket) do
    {:noreply,
     socket
     |> assign(:active_tab, tab_name)
     |> push_event("b:select_form_tab", %{id: "#{socket.assigns.id}-el", name: tab_name})}
  end

  def handle_event("save_redirect_target", _, socket) do
    {:noreply, assign(socket, :save_redirect_target, :self)}
  end

  # An entry that was never saved has no revisions: the button only asks the
  # server, which says so, and the drawer stays shut. Opening it here too left
  # it open, and closing it asked again.
  # What a save writes: collected from the session, and cast. Only that says
  # whether it writes a list, which can hold rows this form has yet to hear
  # of. Writers of a list take turns. Once it is ours the stored rows are read
  # and all of it is collected again: what was collected before can lack rows
  # that another writer has stored since, and would write them away.
  defp cast_save(socket, params, turn \\ nil) do
    %{schema: schema, singular: singular} = socket.assigns
    {entry_params, _listed_rows} = submitted_rows(socket, Map.get(params, singular))
    entry_or_default = socket.assigns.entry || struct(schema)
    access = SharedText.save_access(socket, params)

    {cast, snapshot} =
      cast_entry_params(socket, entry_or_default, entry_params, stale_relations(socket, params), access)

    case if(turn || not EntryRows.writes?(socket, cast), do: :none, else: SharedText.begin_write(socket)) do
      {:ok, session} ->
        socket |> read_rows_again() |> cast_save(params, %{turn: session})

      :none ->
        snapshot = Map.merge(snapshot, turn || %{})
        cast = %{changeset: cast, snapshot: snapshot, entry: entry_or_default, superuser?: access.superuser?}
        {:ok, assign(socket, :save_inputs, nil), cast}

      :busy ->
        :busy
    end
  end

  # The rows alone: the browser's other values are the ones it was drawn
  # with, and a newer base would make edits of them.
  defp read_rows_again(%{assigns: %{entry: entry}} = socket) do
    socket = EntryRows.read_at(socket)

    case fetch_entry(entry_source(socket), skip_blocks: true) do
      {:ok, stored} -> assign(socket, :entry, Map.merge(entry, Map.take(stored, EntryRows.fields(socket))))
      :not_found -> socket
    end
  end

  defp write_with_blocks(socket, params, %{snapshot: snapshot, superuser?: superuser?} = cast) do
    schema = socket.assigns.schema
    current_user = socket.assigns.current_user
    form_blueprint = socket.assigns.form_blueprint
    save_redirect_target = save_target(socket)
    block_changesets = socket.assigns.block_changesets
    block_map = socket.assigns.block_map

    changeset =
      cast.changeset
      |> Brando.Utils.set_action()
      |> Brando.Trait.run_trait_before_save_callbacks(schema, current_user)

    singular = schema.__naming__().singular
    context = schema.__modules__().context
    mutation_type = (get_field(changeset, :id) && :update) || :create
    Tracing.set_attributes(%{"brando.mutation": mutation_type})

    send(self(), {:progress_popup, "Associating block fields..."})

    # The blocks join the entry only here, after its changeset ran, so the
    # creator trait is asked again whether this save edited anything — before
    # rendering, which would otherwise read as an edit.
    new_changeset =
      block_changesets
      |> assoc_all_block_fields(changeset)
      |> then(&assoc_all_transformer_fields(&1, socket.assigns.transformer_changesets, socket.assigns.form_blueprint))
      |> lock_rows(socket, superuser?)
      |> Brando.Trait.Creator.stamp_if_edited(schema, current_user)

    new_changeset = guard_review(socket.assigns[:review_guard], new_changeset, current_user, :save)
    socket = assign(socket, :review_guard, nil)
    fence = Blocks.render_fence(new_changeset)

    send(self(), {:progress_popup, "Rendering blocks for entry..."})

    {rendered_changeset, render_failures} = render_blocks_for_save(block_map, new_changeset)

    send(self(), {:progress_popup, "Saving entry..."})

    socket = Translation.put_acknowledged(socket, params)
    if FrontendEditor.frontend?(socket), do: FrontendEditor.saving(socket)

    save = %{
      text_snapshot: snapshot,
      schema: schema,
      current_user: current_user,
      form_blueprint: form_blueprint,
      save_redirect_target: save_redirect_target,
      mutation_type: mutation_type,
      entry_or_default: cast.entry,
      changeset: rendered_changeset,
      blocks: socket.assigns.collected_blocks,
      render_failures: render_failures
    }

    # A background render that stored while this one rendered gets another
    # after the save
    SharedText.with_row_ids(socket, rendered_changeset, save, fn socket, prepared, save ->
      fence
      |> Blocks.store_fenced(prepared, &save_entry(socket, context, mutation_type, singular, &1, snapshot))
      |> stored_with_blocks(socket, save)
    end)
  end

  defp write_without_blocks(socket, params, %{snapshot: snapshot, superuser?: superuser?} = cast) do
    schema = socket.assigns.schema
    current_user = socket.assigns.current_user
    form_blueprint = socket.assigns.form_blueprint
    save_redirect_target = save_target(socket)

    changeset =
      cast.changeset
      |> Brando.Utils.set_action()
      |> Brando.Trait.run_trait_before_save_callbacks(schema, current_user)
      |> assoc_all_transformer_fields(socket.assigns.transformer_changesets, form_blueprint)
      |> lock_rows(socket, superuser?)

    singular = schema.__naming__().singular
    context = schema.__modules__().context

    mutation_type = (get_field(changeset, :id) && :update) || :create

    socket = Translation.put_acknowledged(socket, params)

    save = %{
      text_snapshot: snapshot,
      schema: schema,
      current_user: current_user,
      form_blueprint: form_blueprint,
      save_redirect_target: save_redirect_target,
      mutation_type: mutation_type,
      entry_or_default: cast.entry,
      changeset: changeset
    }

    changeset = guard_review(socket.assigns[:review_guard], changeset, current_user, :save)
    socket = assign(socket, :review_guard, nil)

    SharedText.with_row_ids(socket, changeset, save, fn socket, prepared, save ->
      socket
      |> save_entry(context, mutation_type, singular, prepared, snapshot)
      |> stored_without_blocks(socket, save)
    end)
  end

  defp toggle_revisions(nil, _id, myself), do: JS.push("toggle_revisions_drawer_status", target: myself)

  defp toggle_revisions(_entry_id, id, myself) do
    "toggle_revisions_drawer_status"
    |> JS.push(target: myself)
    |> toggle_drawer("##{id}-revisions-drawer")
  end

  defp upload_file_count(count) when is_integer(count), do: count

  defp upload_file_count(count) when is_binary(count) do
    case Integer.parse(count) do
      {parsed, _} -> parsed
      _ -> 0
    end
  end

  defp upload_file_count(_count), do: 0

  defp stored_with_blocks({:ok, entry}, socket, save), do: saved_entry_with_blocks(socket, entry, save)

  defp stored_with_blocks({:error, {:source_controlled, paths}}, socket, _save),
    do: source_controlled_save_with_blocks(socket, paths)

  defp stored_with_blocks({:error, reason}, socket, _save)
       when reason in [:forbidden, :try_again, :text_unavailable, :content_replaced],
       do: refused_save_with_blocks(socket, reason)

  defp stored_with_blocks({:error, {:already_saved, id}}, socket, _save), do: open_saved_entry(socket, id)

  defp stored_with_blocks({:error, {:module_in_trash, _} = reason}, socket, _save),
    do: refused_save_with_blocks(socket, reason)

  defp stored_with_blocks({:error, %Changeset{} = changeset}, socket, save),
    do: failed_save_with_blocks(socket, changeset, save)

  @decorate span("brando.form.after_save",
              schema: [:save, :schema],
              entry_id: [:entry, :id],
              save_target: [:save, :save_redirect_target]
            )
  defp saved_entry_with_blocks(socket, entry, save) do
    save = record_written_rows(socket, entry, save)
    %{schema: schema, current_user: current_user, mutation_type: mutation_type} = save
    translated_singular = Brando.Blueprint.get_singular(schema)

    send(self(), {:progress_popup, "Entry saved."})
    if FrontendEditor.frontend?(socket), do: FrontendEditor.saved(socket, entry)
    {socket, save} = render_failed_after_save(socket, entry, save)

    Brando.Blueprint.AfterSave.run(schema, entry, save.changeset, current_user)

    {socket, stale?} = after_translation_save(socket, schema, entry)

    maybe_run_form_after_save(save.form_blueprint, entry, current_user)
    # The other tabs read the entry back: once all of the save is written.
    {socket, baseline} = announce_save(socket, entry, save)
    save = Map.put(save, :blocks_left, blocks_left(socket, save, entry))
    socket = remember_saved_rows(socket, save, entry)

    mutation_message =
      Brando.Gettext
      |> Gettext.dgettext("mutations", "#{mutation_type}", singular: translated_singular)
      |> String.capitalize()

    send(self(), {:toast, mutation_message})

    finish_save(socket, entry, baseline, save, &redirect_after_save_with_blocks(&1, entry, stale?, save))
  end

  # The entry saved, but a block template failed, so its stored HTML is
  # what it was (`render_blocks_for_save/2`). The editor stays on the entry
  # to read why, whatever the save would have gone on to.
  defp render_failed_after_save(socket, _entry, %{render_failures: []} = save), do: {socket, save}

  defp render_failed_after_save(socket, entry, %{render_failures: failures} = save) do
    Blocks.log_render_failure(save.schema, entry.id, failures)

    intro =
      if save.mutation_type == :create,
        do:
          gettext(
            "A block template failed, so the page has no content yet. Your changes are saved. Once the template is fixed, the page is rendered."
          ),
        else:
          gettext(
            "A block template failed, so the published page still shows what it showed before this save. Your changes are saved. Once the template is fixed, the page is rendered again."
          )

    lines = Enum.map(failures, &render_failure_line/1)
    items = Enum.map_join(lines, "", &("<li>" <> Alert.escape(&1) <> "</li>"))
    if FrontendEditor.frontend?(socket), do: FrontendEditor.render_failed(socket, lines)

    socket =
      push_event(socket, "b:alert", %{
        title: gettext("Saved, but the page was not updated"),
        html: "<p>" <> Alert.escape(intro) <> "</p><ul>" <> items <> "</ul>",
        type: "error"
      })

    {socket, %{save | save_redirect_target: :self}}
  end

  defp render_failure_line(%Brando.Villain.RenderFailure{} = failure) do
    block =
      case failure do
        %{module_name: name} when is_binary(name) -> gettext("%{module} block", module: name)
        %{block_type: type} when not is_nil(type) -> gettext("%{type} block", type: type)
        _ -> gettext("A block")
      end

    message = failure.message |> to_string() |> String.split("\n", parts: 2) |> hd()

    if failure.line,
      do: gettext("%{block}, line %{line}: %{error}", block: block, line: failure.line, error: message),
      else: gettext("%{block}: %{error}", block: block, error: message)
  end

  defp redirect_after_save_with_blocks(socket, entry, stale?, save) do
    %{schema: schema, mutation_type: mutation_type} = save

    # Leaving the editor: the block fields that would hand the saved rows to
    # the edit session are going away, so the form does it. Without it the
    # others' sessions keep this save's new blocks as unsaved, and their next
    # save inserts them again.
    if save.save_redirect_target in [:listing, :new] and not SharedText.copy?(socket),
      do: EditSession.saved(entry, left_in_session(save))

    maybe_redirected_socket =
      case save.save_redirect_target do
        :self ->
          refresh_saved_entry_with_blocks(socket, entry, stale?, save)

        :listing ->
          # if redirect_on_save is set in form, use this
          redirect_fn =
            save.form_blueprint.redirect_on_save ||
              fn _socket, _entry, _mutation_type ->
                schema.__admin_route__(:list, [schema.__modules__().admin_list_view])
              end

          push_navigate(socket, to: Callback.call(redirect_fn, [socket, entry, mutation_type]))

        :new ->
          # redirect to "create new"
          push_navigate(socket, to: schema.__admin_route__(:create, []))
      end

    assign(maybe_redirected_socket, :save_redirect_target, default_save_target(socket))
  end

  defp refresh_saved_entry_with_blocks(socket, entry, stale?, %{schema: schema, mutation_type: :create} = save) do
    update_url = schema.__admin_route__(:update, [entry.id])

    socket
    |> assign(:processing, false)
    |> assign(:all_blocks_received?, false)
    |> reset_transformer_changesets()
    |> assign(:entry_id, entry.id)
    |> assign_refreshed_entry()
    |> assign_refreshed_form()
    |> hand_saved_rows_to_transformers(entry)
    |> clear_blocks_root_changesets()
    |> assign_block_map()
    |> assign_entry_for_blocks()
    # The entry has a session of its own now: the form and its blocks go from
    # the creation's to it, with what is left unsaved there.
    |> SharedText.show_entry()
    |> join_text()
    |> reload_all_blocks(:created, left_in_session(save))
    |> refresh_translation(stale?)
    |> push_patch(to: update_url)
  end

  defp refresh_saved_entry_with_blocks(socket, entry, stale?, %{schema: schema} = save) do
    maybe_refresh_revisions(socket, schema)

    # update entry!
    socket
    |> assign(:processing, false)
    |> assign(:all_blocks_received?, false)
    |> reset_transformer_changesets()
    |> assign(:entry_id, entry.id)
    |> assign_refreshed_entry()
    |> assign_refreshed_form()
    |> hand_saved_rows_to_transformers(entry)
    |> clear_blocks_root_changesets()
    |> assign_block_map()
    |> assign_entry_for_blocks()
    # A saved working copy is the entry now: the form and its blocks join the
    # others in its edit session.
    |> SharedText.show_entry()
    |> join_text()
    |> reload_all_blocks(:changed, left_in_session(save))
    |> refresh_translation(stale?)
  end

  defp maybe_refresh_revisions(socket, schema) do
    if schema.has_trait(Brando.Trait.Revisioned) do
      id = "#{socket.assigns.id}-revisions-drawer"
      send_update(RevisionsDrawer, id: id, action: :refresh_revisions)
    end
  end

  defp source_controlled_save_with_blocks(socket, paths) do
    if FrontendEditor.frontend?(socket), do: FrontendEditor.save_failed(socket, :source_controlled)
    if socket.assigns.entry, do: EditSession.save_failed(SharedText.session_ref(socket.assigns))

    {:noreply,
     socket
     |> assign(:processing, false)
     |> assign(:all_blocks_received?, false)
     |> clear_blocks_root_changesets()
     |> reset_transformer_changesets()
     |> source_controlled_error(paths)}
  end

  # The save collected the blocks first, so it reaches the context outside the
  # event that started it; a refusal there must not crash the form.
  defp refused_save_with_blocks(socket, reason) do
    if FrontendEditor.frontend?(socket), do: FrontendEditor.save_failed(socket, reason)
    if socket.assigns.entry, do: EditSession.save_failed(SharedText.session_ref(socket.assigns))

    {:noreply,
     socket
     |> assign(:processing, false)
     |> assign(:all_blocks_received?, false)
     |> clear_blocks_root_changesets()
     |> reset_transformer_changesets()
     |> refused_save_error(reason)}
  end

  defp refused_save_error(socket, reason) do
    send(self(), {:progress_popup, "Saving entry failed..."})

    BrandoAdmin.Toast.send_to(socket.assigns.current_user, refused_save_text(reason), %{
      level: :error,
      type: :notification
    })

    assign(socket, :save_mode, nil)
  end

  defp refused_save_text(:forbidden), do: gettext("You do not have permission for this action.")

  defp refused_save_text(:text_unavailable),
    do: gettext("Could not collect the shared text. Nothing was saved. Try saving again.")

  defp refused_save_text(:try_again),
    do: gettext("Another change to the same content was saved at the same moment, and nothing was saved. Save again.")

  defp refused_save_text(:content_replaced),
    do:
      gettext(
        "This environment's content was replaced while you were editing, and nothing was saved. Open the entry again: your changes are on offer there."
      )

  defp refused_save_text({:module_in_trash, refusal}), do: Brando.Content.module_in_trash_message(refusal)

  # The errors only: the changes hold what was typed, passwords and email addresses too.
  defp log_rejected_save(changeset) do
    Logger.error(
      "Saving #{inspect(changeset.data.__struct__)} failed: #{inspect(traverse_errors(changeset, & &1), pretty: true)}"
    )
  end

  # The final submit can be the first time we see a cleared input.
  # Keep its param and error through queued save notices just as a
  # validate before the shared save would have done.
  #
  # The write had the rows it could store. The form has all of them.
  defp put_rejected_form(socket, changeset, save) do
    drawn = socket |> put_row_lists(changeset) |> EntryRows.keep_errors(changeset, socket)
    socket = put_form(socket, to_form(drawn, []))

    if is_map(save.text_snapshot[:versions]) do
      uncast = for {field, _} <- changeset.errors, uncast?(changeset, field), into: uncast_fields(socket), do: field
      assign(socket, :uncast_fields, uncast)
    else
      socket
    end
  end

  defp failed_save_with_blocks(socket, changeset, save) do
    log_rejected_save(changeset)
    send(self(), {:progress_popup, "Saving entry failed..."})
    if socket.assigns.entry, do: EditSession.save_failed(SharedText.session_ref(socket.assigns))

    if FrontendEditor.frontend?(socket),
      do: FrontendEditor.save_failed(socket, {:invalid, changeset |> traverse_errors(& &1) |> Map.keys()})

    # The next save reads the blocks again rather than writing the ones this
    # save collected: another editor's save may have written some of them
    # since (a retry after two overlapping saves).
    {:noreply,
     socket
     |> assign(:processing, false)
     |> assign(:save_mode, nil)
     |> assign(:all_blocks_received?, false)
     |> clear_blocks_root_changesets()
     |> reset_transformer_changesets()
     |> put_rejected_form(changeset, save)
     |> push_errors(changeset, save.form_blueprint, save.schema)}
  end

  defp stored_without_blocks(result, socket, save) do
    %{schema: schema, form_blueprint: form_blueprint} = save

    case result do
      {:ok, entry} ->
        saved_entry(socket, entry, save)

      {:error, %Changeset{} = changeset} ->
        log_rejected_save(changeset)

        # A rejected save leaves the editor on the form by definition, so this
        # path always renders the button and must clear `processing`: errors
        # under a spinner that never stops (say a `one_of` listing_image/
        # listing_video constraint) read as "saving is broken" rather than
        # "fix these fields".
        #
        # The next save collects the transformer rows again, as a failed
        # save with blocks does: the editor may have corrected a row this
        # save refused.
        {:noreply,
         socket
         |> assign(:processing, false)
         |> assign(:save_mode, nil)
         |> reset_transformer_changesets()
         |> put_rejected_form(changeset, save)
         |> push_errors(changeset, form_blueprint, schema)}

      # A synchronized translation that changed what its source controls. The
      # block-editor clause above refuses it the same way; without this an
      # entry without blocks crashed the form instead.
      {:error, {:source_controlled, paths}} ->
        {:noreply,
         socket
         |> assign(:processing, false)
         |> reset_transformer_changesets()
         |> source_controlled_error(paths)}

      # The context refused the account: a role or grant that may not write
      # this entry, or Postgres cancelled the save. The form stays open with
      # what was typed.
      {:error, {:already_saved, id}} ->
        open_saved_entry(socket, id)

      {:error, reason} when reason in [:forbidden, :try_again, :text_unavailable, :content_replaced] ->
        {:noreply,
         socket
         |> assign(:processing, false)
         |> reset_transformer_changesets()
         |> refused_save_error(reason)}
    end
  end

  defp saved_entry(socket, entry, save) do
    save = record_written_rows(socket, entry, save)
    %{schema: schema, current_user: current_user, mutation_type: mutation_type} = save
    singular = schema.__naming__().singular

    Brando.Blueprint.AfterSave.run(schema, entry, save.changeset, current_user)

    {socket, stale?} = after_translation_save(socket, schema, entry)
    maybe_run_form_after_save(save.form_blueprint, entry, current_user)
    {socket, baseline} = announce_save(socket, entry, save)
    socket = remember_saved_rows(socket, save, entry)
    send(self(), {:toast, "#{String.capitalize(singular)} #{mutation_type}d"})

    finish_save(socket, entry, baseline, save, &redirect_after_save(&1, entry, stale?, save))
  end

  defp finish_save(socket, entry, baseline, save, continue) do
    socket = socket |> assign(:take_after_save?, false) |> Drafts.saved(baseline)

    # A callback can delete the row or move it out of this form's scope.
    # Keep its recovery copy and avoid refreshing a row we could not read.
    if is_nil(baseline) and save.save_redirect_target == :self do
      {:noreply, socket |> assign(:entry_id, entry.id) |> assign(:processing, false) |> entry_not_found()}
    else
      {:noreply, maybe_offer_permalink_redirect(socket, save, entry, continue)}
    end
  end

  defp redirect_after_save(socket, entry, stale?, save) do
    %{schema: schema, mutation_type: mutation_type} = save

    maybe_redirected_socket =
      case save.save_redirect_target do
        :self ->
          refresh_saved_entry(socket, entry, stale?, save)

        :listing ->
          # if redirect_on_save is set in form, use this
          redirect_fn =
            save.form_blueprint.redirect_on_save ||
              fn _socket, _entry, _mutation_type ->
                schema.__admin_route__(:list, [schema.__modules__().admin_list_view])
              end

          push_navigate(socket, to: Callback.call(redirect_fn, [socket, entry, mutation_type]))

        :new ->
          # redirect to "create new"
          push_navigate(socket, to: schema.__admin_route__(:create, []))
      end

    # `:processing` is cleared here rather than per-branch: `:listing` and
    # `:new` navigate away, so only `:self` ever renders the button again —
    # and it was the one branch that forgot. The button is `disabled` while
    # the flag is set, so a stuck flag does not just look wrong, it locks
    # the form until the page is reloaded. Its sibling clause above sets
    # the flag in each `:self` sub-branch; one place is harder to forget.
    maybe_redirected_socket
    |> assign(:save_redirect_target, if(socket.assigns[:layout] == :settings, do: :self, else: :listing))
    |> assign(:processing, false)
  end

  defp refresh_saved_entry(socket, entry, _stale?, %{schema: schema, mutation_type: :create}) do
    generated_route = schema.__admin_route__(:update, [entry.id])

    push_navigate(socket, to: generated_route)
  end

  defp refresh_saved_entry(socket, entry, stale?, %{schema: schema}) do
    maybe_refresh_revisions(socket, schema)

    # update entry! A revision's working copy is saved: it is the entry now.
    # A synchronized translation decides again, from what the save left
    # pending, as one with block fields does. The next save collects the
    # transformer rows again, as one with block fields does.
    socket
    |> reset_transformer_changesets()
    |> assign(:entry_id, entry.id)
    |> SharedText.show_entry()
    |> assign_refreshed_entry()
    |> assign_refreshed_form()
    |> hand_saved_rows_to_transformers(entry)
    |> join_text()
    |> refresh_translation(stale?)
  end

  # Crop was already applied via the HTTP replace_crop endpoint.
  # The controller's Crop.save_replace already queued processing.
  defp cropped_editor_image(params, edit_image) do
    image_id = params["image_id"] || edit_image.image.id
    Images.get_image(image_id)
  end

  # No crop — just update focal point and reprocess from the original file.
  defp refocused_editor_image(params, edit_image, current_user) do
    image =
      case edit_image do
        %{image: image} when not is_nil(image) ->
          image

        _ ->
          {:ok, img} = Images.get_image(params["image_id"])
          img
      end

    changeset =
      image
      |> Images.Image.changeset(
        %{focal: editor_focal(params), status: :unprocessed},
        current_user
      )
      |> Map.put(:action, :update)

    Images.update_image(changeset, current_user)
  end

  # The image editor's point with the mode the editor shows it in. A mode sent
  # with the point is stored as sent, moved or not (`Images.Focal.cast/2`). A
  # page loaded before the editor sent its mode sends none, and the cast decides.
  defp editor_focal(%{"focal_mode" => mode} = params),
    do: %{x: params["focal_x"], y: params["focal_y"], mode: Images.Focal.mode(%{mode: mode})}

  defp editor_focal(params), do: %{x: params["focal_x"], y: params["focal_y"]}

  # A form field's input name at a path as the form names it:
  # `article[items][1][cover_id]`.
  defp field_name(singular, path), do: singular <> Enum.map_join(path, &"[#{&1}]")

  defp reset_video_field(
         %{assigns: %{form: form, edit_video: edit_video, entry: entry, schema: schema, singular: singular}} = socket
       ) do
    relation_key = relation_field_key(edit_video.relation_field, edit_video.field)

    changeset =
      form.source
      |> put_key_at(edit_video.path, relation_key, nil)
      |> put_asset_in_data(edit_video.path, edit_video.field, nil)

    {:noreply,
     socket
     |> assign(
       :entry,
       entry_with_relation(entry || struct(schema), changeset, edit_video.path ++ [edit_video.field], fn _ -> nil end)
     )
     |> relation_changed(edit_video.path, edit_video.field, nil)
     |> assign(:video_changeset, nil)
     |> assign(:editing_video?, false)
     |> assign(:edit_video, %{edit_video | video: nil})
     |> put_local_form(to_form(changeset, []))
     |> own_asset(edit_video.path, relation_key, :id)
     |> assign_drawer_recovery_state()
     |> push_event("b:validate", %{target: field_name(singular, edit_video.path ++ [relation_key]), value: ""})}
  end

  defp reset_file_field(
         %{assigns: %{form: form, edit_file: edit_file, entry: entry, schema: schema, singular: singular}} = socket
       ) do
    changeset = form.source
    relation_key = relation_field_key(edit_file.relation_field, edit_file.field)

    updated_changeset =
      changeset
      |> put_key_at(edit_file.path, relation_key, nil)
      |> put_asset_in_data(edit_file.path, edit_file.field, nil)

    updated_edit_file = Map.put(edit_file, :file, nil)

    {:noreply,
     socket
     |> assign(
       :entry,
       entry_with_relation(entry || struct(schema), updated_changeset, edit_file.path ++ [edit_file.field], fn _ ->
         nil
       end)
     )
     |> relation_changed(edit_file.path, edit_file.field, nil)
     |> assign(:file_changeset, nil)
     # `reset_file_field/2` closes the drawer (`toggle_drawer`), so the flag has
     # to come down with it — leaving it set stranded the main save behind
     # "close the file drawer before saving" with no drawer to close.
     |> assign(:editing_file?, false)
     |> assign(:edit_file, updated_edit_file)
     |> put_local_form(to_form(updated_changeset, []))
     |> own_asset(edit_file.path, relation_key, :id)
     |> assign_drawer_recovery_state()
     |> push_event("b:validate", %{
       target: field_name(singular, edit_file.path ++ [relation_key]),
       value: ""
     })}
  end

  defp reset_image_field(
         %{assigns: %{form: form, edit_image: edit_image, entry: entry, schema: schema, singular: singular}} =
           socket
       ) do
    changeset = form.source
    relation_key = relation_field_key(edit_image.relation_field, edit_image.field)

    updated_changeset =
      changeset
      |> put_key_at(edit_image.path, relation_key, nil)
      |> put_asset_in_data(edit_image.path, edit_image.field, nil)

    updated_edit_image = Map.put(edit_image, :image, nil)

    {:noreply,
     socket
     |> assign(
       :entry,
       entry_with_relation(entry || struct(schema), updated_changeset, edit_image.path ++ [edit_image.field], fn _ ->
         nil
       end)
     )
     |> relation_changed(edit_image.path, edit_image.field, nil)
     |> assign(:image_changeset, nil)
     # Same as reset_file_field above — this closes the image drawer, so the
     # guard flag must come down or the entry can never be saved again.
     |> assign(:editing_image?, false)
     |> assign(:edit_image, updated_edit_image)
     |> put_local_form(to_form(updated_changeset, []))
     |> own_asset(edit_image.path, relation_key, :id)
     |> assign_drawer_recovery_state()
     |> push_event("b:validate", %{
       target: field_name(singular, edit_image.path ++ [relation_key]),
       value: ""
     })}
  end

  # The picker's editor in a locked field's drawer: the drawer keeps the
  # field's image
  defp show_saved_editor_image(%{assigns: %{image_editor_target: %{}}} = socket, target, updated_image),
    do: assign(socket, :image_editor_target, Map.put(target, :image, updated_image))

  # The image's own form: the entry is the image; show it as saved.
  defp show_saved_editor_image(socket, %{own: own} = edit_image, updated_image) when own not in [nil, false] do
    socket
    |> assign(:entry, updated_image)
    |> assign(:edit_image, Map.merge(edit_image, %{image: updated_image}))
    |> assign(:image_changeset, change(updated_image))
    |> assign_refreshed_form()
  end

  # The picker's editor with no field drawer open: the library image is
  # saved, and no field of the entry holds it.
  defp show_saved_editor_image(socket, %{field: nil} = edit_image, updated_image) do
    socket
    |> assign(:edit_image, Map.merge(edit_image, %{image: updated_image}))
    |> assign(:image_changeset, change(updated_image))
  end

  # Non-block path: update entry with the image so the Image input
  # detects the change when the form re-validates (same pattern as new_copy).
  # A locked field keeps what it holds, checked at the save: the field may
  # have locked since the editor opened. The drawer shows the saved image.
  defp show_saved_editor_image(socket, edit_image, updated_image) do
    socket =
      socket
      |> assign(:edit_image, Map.merge(edit_image, %{image: updated_image}))
      |> assign(:image_changeset, change(updated_image))

    if edit_asset_locked?(socket, edit_image) do
      socket
    else
      field_atom = String.to_existing_atom("#{edit_image.field}")

      socket
      |> update_entry_with_relation(edit_image.path ++ [field_atom], updated_image)
      |> push_event("b:validate", %{})
    end
  end

  defp external_video_params?(%{"type" => type}) when type in ["external_file", "vimeo", "youtube"], do: true
  defp external_video_params?(%{type: type}) when type in [:external_file, :vimeo, :youtube], do: true
  defp external_video_params?(_params), do: false

  defp external_video_urls_allowed?(socket) do
    case socket.assigns.edit_video do
      %{schema: schema, field: field} when is_atom(schema) and is_atom(field) ->
        %{cfg: cfg} = Brando.Blueprint.Assets.__asset_opts__(schema, field)
        Map.get(cfg, :allow_external_urls, true)

      _ ->
        true
    end
  rescue
    _ -> false
  end

  defp maybe_invalidate_live_preview_assign(socket, path, path_type \\ :atom_path)

  defp maybe_invalidate_live_preview_assign(
         %{assigns: %{live_preview_active?: true, fields_demanding_live_preview_reassign: fdlpr}} =
           socket,
         path,
         path_type
       )
       when fdlpr != [] do
    path = if path_type == :string_path, do: path, else: path_to_strings(path)
    cache_key = socket.assigns.live_preview_cache_key

    for {key, trigger_path} <- fdlpr, path_covers?(trigger_path, path) do
      LivePreview.invalidate_var(cache_key, key)
    end

    socket
  end

  defp maybe_invalidate_live_preview_assign(socket, _string_path, _) do
    socket
  end

  # A field in the target's `rerender_on_change` renders the whole page: an
  # ordinary update sends only `<main>`, so the layout around it would keep
  # what it showed. Queued like every other preview render, so the `update`
  # the same change queues next merges into it.
  defp maybe_rerender_live_preview_for(
         %{assigns: %{live_preview_active?: true, fields_demanding_full_live_preview_rerender: [_ | _] = paths}} =
           socket,
         string_path
       ) do
    if Enum.any?(paths, &path_covers?(&1, string_path)),
      do: Preview.queue(socket, :live_preview_full_rerender, 0),
      else: socket
  end

  defp maybe_rerender_live_preview_for(socket, _string_path), do: socket

  # Form paths are compared as strings: an input name can hold segments no
  # atom exists for (a language key, say), and those must not raise.
  defp path_to_strings(path), do: Enum.map(path, &to_string/1)

  # A declared path covers a change to itself, to anything below it (a
  # subform row's field) and to what holds it (a whole field another editor
  # sent), compared whole segment by segment: `[:title]` does not cover
  # `["title_en"]`.
  defp path_covers?(_declared, []), do: false

  defp path_covers?(declared, string_path) do
    declared = path_to_strings(declared)
    depth = min(length(declared), length(string_path))
    Enum.take(declared, depth) == Enum.take(string_path, depth)
  end

  defp request_select_options_update(socket) do
    form_blueprint = socket.assigns.form_blueprint
    singular = socket.assigns.singular

    form_blueprint
    |> Brando.Blueprint.Forms.list_fields(:select)
    |> Enum.reject(&(&1 == :language))
    |> build_lc_ids(singular)
    |> send_select_options_update(Select)

    form_blueprint
    |> Brando.Blueprint.Forms.list_fields(:multi_select)
    |> build_lc_ids(singular)
    |> send_select_options_update(MultiSelect)

    socket
  end

  defp send_select_options_update(field_ids, component) do
    Enum.map(field_ids, fn field_id ->
      send_update(component, id: field_id, action: :force_refresh_options)
    end)
  end

  defp build_lc_ids(fields, singular) do
    Enum.map(fields, fn field -> "#{singular}_#{field}" end)
  end

  # Rendezvous between the two halves of a live preview recovery.
  #
  # `recover_live_preview_state` knows the cache key and that the preview was
  # open; `validate` is what rebuilds the entry from the recovered form params.
  # Neither can render alone — the first to arrive would render an entry the
  # other has not restored yet — and LiveView does not order them. So each
  # marks its half done and the second one through renders. Without this the
  # preview stays blank whenever the validate arrives first, until the editor
  # toggles it off and on.
  defp maybe_finish_live_preview_recovery(
         %{assigns: %{live_preview_recovery_pending?: true, form_recovered?: true}} = socket
       ) do
    socket
    |> assign(:live_preview_recovery_pending?, false)
    |> maybe_full_rerender_live_preview(true)
  end

  defp maybe_finish_live_preview_recovery(socket), do: socket

  defp close_preview_chooser(socket) do
    if length(socket.assigns.live_preview_targets) > 1,
      do: send_update(PreviewChooser, id: socket.assigns.id, open?: false)
  end

  # Listens for `LivePreview.report_lost_patches/1` while a preview is open,
  # routed back here by `LiveView.Form.Hooks`.
  defp put_live_preview_key(socket, key) do
    previous = socket.assigns[:live_preview_cache_key]

    if connected?(socket) and previous != key do
      if previous, do: Phoenix.PubSub.unsubscribe(Brando.pubsub(), LivePreview.form_topic(previous))
      if key, do: Phoenix.PubSub.subscribe(Brando.pubsub(), LivePreview.form_topic(key))
    end

    assign(socket, :live_preview_cache_key, key)
  end

  # Frontend edit mode renders as the page was rendered, so embedded fragments
  # and datasource entries keep their own markers (`FrontendEditor.replace_fields/3`).
  defp render_preview_root(root, entry, nil), do: Villain.render_block(root, entry, annotate_blocks: true)

  defp render_preview_root(root, entry, _frontend_edit),
    do: Brando.FrontendEdit.with_active(fn -> render_preview_root(root, entry, nil) end)

  defp send_live_preview_block(%{rendered_html: rendered_html, uid: uid, has_children?: has_children?}, socket) do
    payload = %{uid: uid, rendered_html: rendered_html, has_children: has_children?}

    if socket.assigns.frontend_edit do
      FrontendEditor.update_block(payload)
    else
      LivePreview.broadcast(socket.assigns.live_preview_cache_key, "update_block", payload)
    end

    {:ok, socket}
  end

  # A ref or var sends its edit to Block, which then sends the op to
  # BlockField. If the action was already queued behind the edit, asking
  # BlockField directly would get there before the op. Forward the request
  # through the LiveView so it follows both messages. With no block fields,
  # the reply to Form also follows a gallery edit or shared text notification.
  defp collect_entry(socket, fields, tag) do
    send(self(), {:collect_entry, socket.assigns.id, fields, tag})
  end

  # Repeated saves are one request while collecting rows and while
  # waiting for the browser to answer `b:submit`. Each round can time out,
  # so a lost reply leaves the editor free to try again.
  @save_collect_ms 10_000

  defp collecting_save?(socket) do
    case socket.assigns[:save_collecting_since] do
      nil -> false
      since -> System.monotonic_time(:millisecond) - since < @save_collect_ms
    end
  end

  defp collect_ms(nil), do: nil
  defp collect_ms(since), do: System.monotonic_time(:millisecond) - since

  defp collect_review_guard(%{assigns: %{save_token: :submit}} = socket), do: assign(socket, :save_token, nil)
  defp collect_review_guard(socket), do: assign(socket, :review_guard, nil)

  defp save_tag(%{assigns: %{review_guard: {%{id: id}, _}}}), do: {:save, id}
  defp save_tag(_socket), do: :save

  defp cancel_review(socket) do
    socket = assign(socket, impact_review: nil, impact_collection: nil, revision_collection: nil)
    if socket.assigns[:review_guard], do: discard_submit(socket), else: socket
  end

  defp discard_submit(socket), do: discard_submit(socket, socket.assigns.processing)

  defp discard_submit(socket, collected?) do
    socket = assign(socket, save_token: nil, save_inputs: nil, review_guard: nil, save_mode: nil)

    if collected? do
      if socket.assigns.entry, do: EditSession.save_failed(SharedText.session_ref(socket.assigns))

      socket
      |> assign(processing: false, all_blocks_received?: false, save_collecting_since: nil)
      |> clear_blocks_root_changesets()
      |> reset_transformer_changesets()
      |> take_after_save()
    else
      socket
    end
  end

  defp collect_for_save(socket) do
    socket = collect_review_guard(socket)
    fetch_transformer_data(socket, save_tag(socket))
    send(self(), {:progress_popup, "Saving..."})

    socket =
      socket
      |> ship_all_field_changes()
      |> assign(:processing, true)
      |> assign(:save_collecting_since, System.monotonic_time(:millisecond))

    cond do
      not socket.assigns.has_blocks? ->
        # A transformer alone will answer.
        {:noreply, socket}

      socket.assigns.block_map == [] ->
        # The form declares none of the schema's block fields. Keep the
        # socket carrying the submit when there is no component to answer.
        {:noreply, event_tag_received(socket, save_tag(socket))}

      true ->
        collect_entry(socket, Map.keys(socket.assigns.block_changesets), save_tag(socket))
        {:noreply, socket}
    end
  end

  # All collected: the blocks are dropped, and the write that follows (the
  # `b:submit` already on its way) collects them again first. Still
  # collecting: the field that moved on is asked again.
  defp recollect_blocks(%{assigns: %{all_blocks_received?: true}} = socket, _field),
    do: socket |> assign(:all_blocks_received?, false) |> clear_blocks_root_changesets()

  defp recollect_blocks(%{assigns: %{processing: true, block_changesets: collected}} = socket, field)
       when is_map_key(collected, field) and not is_nil(:erlang.map_get(field, collected)) do
    send_update(BlockField, id: "#{socket.assigns.id}-blocks-#{field}", event: "fetch_root_blocks", tag: save_tag(socket))
    assign(socket, :block_changesets, Map.put(collected, field, nil))
  end

  defp recollect_blocks(socket, _field), do: socket

  # Reset the per-field accumulator between provide_root_blocks rounds.
  # (BlockFields materialize their answer from the op store, so there is no
  # per-component gather state left to clear.)
  defp clear_blocks_root_changesets(socket) do
    blocks = socket.assigns.form_blueprint.blocks
    assign(socket, block_changesets: Map.new(blocks, &{&1.name, nil}), collected_blocks: %{})
  end

  @decorate span("brando.form.preview_update",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry_id],
              "preview.mode": :mode
            )
  defp render_preview_update(%{assigns: %{frontend_edit: %{}}} = socket, mode, block_changesets) do
    changeset = assoc_all_block_fields(block_changesets, socket.assigns.form.source)
    FrontendEditor.replace_fields(socket, changeset, mode)
    socket
  end

  @decorate span("brando.form.preview_update",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry_id],
              "preview.mode": :mode
            )
  defp render_preview_update(socket, mode, block_changesets) do
    changeset = assoc_all_block_fields(block_changesets, socket.assigns.form.source)

    # Reload newly introduced media so frontend players initialize. Preserve the
    # key held by the iframe and every block's channel subscription.
    function =
      case mode do
        :live_preview_update -> :update
        :live_preview_full_rerender -> :rerender
        :live_preview_reload -> :reload
      end

    apply(LivePreview, function, [
      socket.assigns.schema,
      changeset,
      socket.assigns.live_preview_cache_key,
      socket.assigns.updated_entry_assocs
    ])

    socket
  end

  # Out of the render now, and in again with the next block map
  # (`set_block_map`); a block field still there then starts over
  # (`BlockField` "remount").
  defp remount_block_fields(socket) do
    for {field, _schema, _entry_blocks, _opts} <- socket.assigns.block_map do
      send_update(BlockField, id: "#{socket.assigns.id}-blocks-#{field}", event: "remount")
    end

    assign(socket, :block_map, [])
  end

  # After a save each field skips roots that already hold the saved rows.
  # A newly created entry joined its session on those same rows.
  defp reload_all_blocks(socket, scope, left) do
    block_map = socket.assigns.block_map
    id = socket.assigns.id

    for {block_field_name, _schema, _entry_blocks, _opts} <- block_map do
      block_field_id = "#{id}-blocks-#{block_field_name}"

      send_update(BlockField,
        id: block_field_id,
        event: "reload_all_blocks",
        scope: scope,
        left: left[block_field_name]
      )
    end

    socket
  end

  defp maybe_offer_permalink_redirect(socket, %{entry_or_default: previous} = save, saved, continue) do
    case Brando.Trait.Permalink.redirect_for(previous, saved, Brando.Languages.default_language()) do
      nil ->
        continue.(socket)

      redirect ->
        language = to_string(Map.get(saved, :language) || Brando.Languages.default_language())

        error =
          case Brando.Sites.Redirects.delete_permalink_redirect(redirect.to, language, socket.assigns.current_user) do
            {:ok, _} ->
              nil

            {:error, _} ->
              gettext(
                "The entry was saved, but an existing redirect on its new URL could not be removed. Please check the SEO redirect settings."
              )
          end

        # The entry is saved: the edit session moves onto it now, not when
        # the prompt is answered, which may be never.
        unless SharedText.copy?(socket), do: EditSession.saved(saved, left_in_session(save))

        socket
        |> assign(:processing, false)
        |> assign(:pending_permalink_redirect, %{redirect: redirect, continue: continue})
        |> assign(:permalink_redirect_error, error)
    end
  end

  defp finish_permalink_redirect(socket) do
    %{continue: continue} = socket.assigns.pending_permalink_redirect

    socket
    |> assign(:pending_permalink_redirect, nil)
    |> assign(:permalink_redirect_error, nil)
    |> continue.()
    |> Drafts.dirty()
  end

  defp maybe_run_form_after_save(%{after_save: nil}, _, _), do: nil

  defp maybe_run_form_after_save(%{after_save: after_save}, entry, current_user) do
    Callback.call(after_save, [entry, current_user])
  end

  # Puts a changeset built on the saved entry — a recovery copy, or a
  # translation's pending version — into the form as unsaved changes: the main
  # form, every block field and every transformer.
  #
  # `source` is `:translation` when the form loads a pending version
  # (`load_translation/2`); an editor who joins a translation others already
  # work in finds the version in the edit session, and the form then loads
  # only its own fields (`blocks: false`).
  #
  # A recovery copy of a revision's working copy (`working_copy`, which
  # revision) is again a working copy of it: the block fields put its blocks
  # where it has them and take the revision's module versions, read here
  # (`BlockField`'s `load_working_copy`).
  # Close, in a tab that does not edit, when the browser keeps the tab open
  defp tab_close_path(schema) do
    schema.__admin_route__(:list, [schema.__modules__().admin_list_view])
  rescue
    _ -> nil
  end

  # The block fields follow the tab: they send no ops while it does not edit.
  defp tell_block_fields_access(socket, editing?) do
    for field <- socket.assigns.form_blueprint.blocks do
      send_update(BlockField, id: "#{socket.assigns.id}-blocks-#{field.name}", event: "tab_access", editing?: editing?)
    end

    socket
  end

  ## Unsaved work that comes back
  #
  # The edit session stores it (`Form.Drafts`). It comes back in two ways, and
  # both make ordinary edits of this editor's in the live session:
  #
  #   * a draft its editor chose to restore, or that the page names when it is
  #     back (`restore_draft/3`). Its edits then belong to this session's own
  #     draft; one with no place any more stays where it was;
  #   * what the page had typed and not heard is stored (`take_typing/3`).

  # `unasked`: the editor hasn't been asked, so what somebody has changed or
  # saved since stays as it is, and the rest is offered
  defp restore_draft(socket, draft, opts) do
    source = draft.id
    draft = if opts[:unasked], do: Drafts.unasked(socket, draft), else: draft

    case Drafts.given(socket, draft) do
      {:ok, given} ->
        payload = draft.payload || %{}
        {socket, revision} = open_restored_copy(socket, payload["working_copy"])
        Drafts.hand_to_session(socket, draft)
        {fields, unavailable} = available_fields(socket, given.fields)
        {addresses, changes} = SharedText.make_again(socket, fields, List.wrap(payload["actions"]))
        {socket, rows, row_changes} = restore_rows(socket, given.rows)

        for {field, edits} <- given.blocks,
            %{name: name} <- socket.assigns.form_blueprint.blocks,
            to_string(name) == field do
          send_update(BlockField,
            id: "#{socket.assigns.id}-blocks-#{field}",
            event: "restore_edits",
            source: source,
            edits: edits,
            modules: payload["modules"] || %{},
            unasked: opts[:unasked],
            working_copy: revision && (Map.get(revision, :"entry_#{field}") || [])
          )
        end

        SharedText.restored(socket, source, addresses ++ rows)

        socket
        |> apply_remote(changes ++ row_changes, :edit)
        |> Drafts.taken(source)
        |> Drafts.unavailable_assets(unavailable)
        |> force_svelte_remounts(:all)
        |> Drafts.dirty()

      :error ->
        Drafts.refresh(socket)
    end
  end

  defp restore_rows(socket, %{"own" => []}), do: {socket, [], []}

  defp restore_rows(socket, rows) do
    drawn = socket.assigns[:rows]
    {socket, unavailable} = UnsavedRows.restore(socket, rows)
    fields = EntryRows.fields(socket)
    addresses = Enum.map(rows["own"], & &1["address"])
    socket = socket |> follow_changed_rows(drawn) |> Drafts.unavailable_assets(unavailable)
    {socket, Enum.uniq(addresses), SharedText.row_changes(socket, fields)}
  end

  # A picked asset can be in the trash, or gone, since. The field keeps what it
  # has, and the editor is told.
  defp available_fields(%{assigns: %{schema: schema}}, fields) do
    assets = Map.new(build_asset_fk_map(schema), fn {key, asset} -> {to_string(key), asset} end)

    Enum.reduce(fields, {[], []}, fn {_address, field, _language, value} = edit, {kept, unavailable} ->
      case assets[field] do
        {name, asset} ->
          if available_asset?(asset, value), do: {[edit | kept], unavailable}, else: {kept, [name | unavailable]}

        nil ->
          {[edit | kept], unavailable}
      end
    end)
  end

  # What was edited in a revision's working copy goes into one again, in a
  # session of its own: on the entry as it is stored, without what others are
  # doing to it
  defp open_restored_copy(socket, nil), do: {leave_copy(socket), nil}

  defp open_restored_copy(socket, working_copy) do
    revision = working_copy_revision(socket, working_copy)

    socket =
      socket
      |> assign(:working_copy, working_copy["revision"])
      |> SharedText.open_copy(working_copy)
      |> show_revision(revision)
      |> join_text()

    {socket, revision || %{}}
  end

  # What of a working copy isn't its editor's work, nor in its session: the
  # fields that are locked, and the galleries, as the revision has them
  defp show_revision(%{assigns: %{schema: schema, entry: entry, current_user: user}} = socket, revision) do
    revised = revised_changeset(socket, revision)
    socket = put_revision_locked_values(socket, revised)
    stored = schema.changeset(entry, %{}, user)
    {changeset, assets} = put_revision_locked_fields(socket, stored, revised, :recovery_copy)
    galleries = if revised, do: collection_fields(schema) -- assets, else: []

    changeset =
      Enum.reduce(galleries, changeset, &put_gallery_into(&2, [], &1, owned_gallery(get_field(revised, &1))))

    socket |> put_form(to_form(changeset, [])) |> own_locked_server_assets(assets)
  end

  # Work on the entry itself comes back to the entry. What was done in the
  # working copy the form shows stays in a draft of its own.
  defp leave_copy(%{assigns: %{schema: schema, entry: entry, current_user: user}} = socket) do
    if SharedText.copy?(socket) do
      for %{name: field} <- socket.assigns.form_blueprint.blocks,
          do: send_update(BlockField, id: "#{socket.assigns.id}-blocks-#{field}", event: "leave_copy")

      socket
      |> SharedText.show_entry()
      |> reset_locked_values()
      |> put_form(to_form(schema.changeset(entry, %{}, user), []))
      |> join_text()
    else
      socket
    end
  end

  # Another tab of this editor's hands over the working copy it shows: this one
  # goes on in the copy's session
  defp take_handed_copy(socket, %{copy: %{} = copy}) do
    revision = working_copy_revision(socket, %{"revision" => copy.working_copy})
    socket = socket |> SharedText.take_copy(copy) |> show_revision(revision) |> join_text()

    for %{name: field} <- socket.assigns.form_blueprint.blocks do
      send_update(BlockField,
        id: "#{socket.assigns.id}-blocks-#{field}",
        event: "take_copy",
        private_session: copy.private_session,
        working_copy: Map.get(revision || %{}, :"entry_#{field}") || []
      )
    end

    force_svelte_remounts(socket, :all)
  end

  defp take_handed_copy(socket, _handover), do: socket

  defp hand_over_tab(%{assigns: %{tab_release: %{to: to}}} = socket, inputs) do
    Tabs.hand_over(to, %{inputs: inputs, copy: SharedText.handed_copy(socket)})
    assign(socket, :tab_release, nil)
  end

  # A page that is back names its draft in the recovered form, and sends its
  # typing after it. Both wait for a heavy entry's blocks.
  defp take_waiting(%{assigns: %{blocks_ready?: false}} = socket), do: socket

  defp take_waiting(%{assigns: assigns} = socket) do
    token = assigns[:returned]
    typed = assigns[:typed_waiting]

    if token || typed,
      do: socket |> assign(returned: nil, typed_waiting: nil) |> take_waiting(Drafts.returned(socket, token), typed),
      else: socket
  end

  # The new entry it was for is saved, and the reply was lost
  defp take_waiting(%{assigns: %{schema: schema}} = socket, %{created: id}, typed) when not is_nil(id) do
    if typed, do: Drafts.keep_apart(socket, Enum.flat_map(typed.inputs, &typed_edit/1), id)
    push_navigate(socket, to: schema.__admin_route__(:update, [id]))
  end

  defp take_waiting(socket, returned, typed) do
    streams = if returned, do: returned.streams, else: socket.assigns[:stored_streams] || %{}
    socket = assign(socket, :stored_streams, streams)

    socket =
      with %{draft: %{} = draft} <- returned,
           true <- socket.assigns.tab_editing?,
           {:ok, draft} <- Drafts.take(draft) do
        restore_draft(socket, draft, unasked: true)
      else
        _ -> socket
      end

    if typed, do: take_typing(socket, typed.inputs, typed.number), else: socket
  end

  # The inputs one by one, as the events that would have brought them. `number`
  # is the page's for the push they came in, nil when another tab sent them.
  defp take_typing(socket, inputs, number \\ nil)

  defp take_typing(%{assigns: %{tab_editing?: false}} = socket, inputs, _number) do
    keep_typing_apart(socket, Enum.flat_map(inputs, &typed_edit/1))
    forget_typing(socket, inputs)
  end

  defp take_typing(socket, inputs, number) do
    streams = socket.assigns[:stored_streams] || %{}
    {main, blocks} = Enum.split_with(inputs, &(&1.form == :main))
    {socket, apart} = main |> Enum.sort_by(& &1.stamp.sequence) |> Enum.reduce({socket, []}, &take_input(&1, &2, streams))
    fields = Enum.map(socket.assigns.form_blueprint.blocks, &to_string(&1.name))
    {known, gone} = Enum.split_with(blocks, &(&1.field in fields))
    by_field = Enum.group_by(known, & &1.field)

    for {field, inputs} <- by_field do
      inputs = Enum.map(inputs, &Map.merge(&1, %{uid: &1.form, taken: Map.get(streams, ["blocks", field, &1.form], %{})}))
      send_update(BlockField, id: "#{socket.assigns.id}-blocks-#{field}", event: "take_inputs", inputs: inputs)
    end

    typed = %{fields: map_size(by_field), number: number, apart: apart ++ Enum.flat_map(gone, &typed_edit/1)}
    socket |> assign(:typed_in_blocks, typed) |> typing_taken()
  end

  defp take_input(input, {socket, apart}, streams) do
    address = TypedInput.address(input)
    taken = get_in(streams, [Access.key(address, %{}), input.stamp.stream]) || 0

    if taken >= input.stamp.sequence do
      {socket, apart}
    else
      shown = socket.assigns.form.source
      {:noreply, socket} = input |> TypedInput.event(socket.assigns.singular) |> validate(socket, false)
      socket = keep_unposted(socket, shown, hd(input.path))
      if typed_in?(socket, address, input), do: {socket, apart}, else: {socket, typed_edit(input) ++ apart}
    end
  end

  # The input comes alone. What else the form holds that no session has stays.
  defp keep_unposted(%{assigns: %{schema: schema, form: %{source: source}}} = socket, shown, posted) do
    lists = EntryRows.fields(socket)
    fields = for field <- relation_fields(socket) ++ collection_fields(schema), field not in lists, do: field
    kept = shown.changes |> Map.take(fields) |> Map.reject(fn {field, _} -> to_string(field) == posted end)
    if kept == %{}, do: socket, else: put_form(socket, to_form(%{source | changes: Map.merge(source.changes, kept)}, []))
  end

  # A text that others may be typing in, in a document this page's is no part
  # of, keeps what it has
  defp typed_in?(_socket, nil, _input), do: true
  defp typed_in?(_socket, _address, %{list: {_field, _keys}}), do: true
  defp typed_in?(socket, ["rows" | _] = address, input), do: EntryRows.holds?(socket, address, input.value)
  defp typed_in?(socket, address, input), do: SharedText.holds?(socket, address, input.value)

  defp typed_edit(input) do
    streams = %{input.stamp.stream => input.stamp.sequence}

    if input.form == :main,
      do: for({address, value} <- TypedInput.edits(input), do: {address, value, streams}),
      else: [BlockField.Recovery.apart(input.field, input.form, input)]
  end

  defp block_inputs_taken(%{assigns: %{typed_in_blocks: %{fields: fields, apart: earlier} = typed}} = socket, apart),
    do: socket |> assign(:typed_in_blocks, %{typed | fields: fields - 1, apart: earlier ++ apart}) |> typing_taken()

  defp block_inputs_taken(socket, _apart), do: socket

  defp typing_taken(%{assigns: %{typed_in_blocks: %{fields: 0, number: number, apart: apart}}} = socket) do
    keep_typing_apart(socket, apart)
    if number, do: SharedText.received(socket, number)
    socket = assign(socket, :typed_in_blocks, nil)
    if apart == [], do: socket, else: Drafts.refresh(socket)
  end

  defp typing_taken(socket), do: socket

  defp keep_typing_apart(_socket, []), do: :ok

  defp keep_typing_apart(socket, edits) do
    Drafts.keep_apart(socket, edits)
    Tabs.offer_copy()
  end

  # The page lets go of what is kept elsewhere
  defp forget_typing(socket, inputs),
    do: push_event(socket, "b:recovery", %{id: socket.assigns.id, forget: Enum.map(inputs, & &1.key)})

  # The relations that no session has are the browser's own when it is back.
  # Nil when the form has none.
  defp recovered_relations(%{assigns: %{tab_editing?: false}}, _params), do: nil

  defp recovered_relations(%{assigns: %{singular: singular, schema: schema}} = socket, params) do
    lists = EntryRows.fields(socket)
    names = for field <- relation_fields(socket) ++ collection_fields(schema), field not in lists, do: to_string(field)

    names = names ++ Enum.flat_map(names, &["sort_#{&1}_ids", "drop_#{&1}_ids"])
    relations = Map.take(params[singular] || %{}, names)
    if relations != %{}, do: Map.put(params, singular, relations)
  end

  defp keep_omitted(socket, changeset, source, working_copy) when working_copy in [nil, false] do
    case SharedText.keep_missing(socket, changeset, source) do
      [] -> changeset
      kept -> cast_remote(socket, changeset, kept, build_asset_fk_map(socket.assigns.schema))
    end
  end

  defp keep_omitted(_, changeset, _, _), do: changeset

  # `blocks: false`: the block fields hold the blocks already (a pending
  # version the edit session holds, `load_translation/2`).
  defp apply_restored_changeset(socket, changeset, source, working_copy, opts) do
    changeset = keep_omitted(socket, changeset, source, working_copy)
    revision_entry = working_copy_revision(socket, working_copy)
    revised = revised_changeset(socket, revision_entry)
    {changeset, revised_assets} = put_revision_locked_fields(socket, changeset, revised, source)
    {changeset, assets, unavailable} = put_restored_assets(socket, changeset, source)
    form = to_form(changeset)
    block_fields = if Keyword.get(opts, :blocks, true), do: socket.assigns.form_blueprint.blocks, else: []

    restore_block_fields(socket, block_fields, changeset, source, working_copy, revision_entry)

    socket =
      if working_copy,
        do:
          socket
          |> SharedText.open_copy(working_copy)
          |> assign(:working_copy, working_copy["revision"])
          |> join_text()
          |> put_revision_locked_values(revised),
        else: socket |> leave_working_copy_locked_values(source) |> assign(:working_copy, nil)

    for {name, _, _} <- socket.assigns.form_blueprint.transformers do
      send_update(BrandoAdmin.Components.Form.Transformer,
        id: "#{form.id}-transformer-#{name}",
        event: "restore_draft",
        field: form[name]
      )
    end

    socket
    |> put_local_form(form, if(source == :translation, do: :translation, else: :restore))
    |> put_assets_on_entry(changeset, assets)
    |> rebuild_preview_relations()
    |> disown_locked_assets()
    |> own_changed_assets(Map.keys(changeset.changes), source == :translation)
    |> own_locked_server_assets(revised_assets)
    |> assign_entry_for_blocks()
    |> force_svelte_remounts(:all)
    |> Drafts.unavailable_assets(Enum.sort(unavailable) ++ Keyword.get(opts, :unavailable, []))
    |> Drafts.dirty()
  end

  defp restore_block_fields(socket, block_fields, changeset, source, working_copy, revision_entry) do
    for field <- block_fields do
      message = [
        id: "#{socket.assigns.id}-blocks-#{field.name}",
        event: "restore_draft",
        source: source,
        entry_blocks: Map.get(changeset.data, :"entry_#{field.name}") || [],
        changesets: get_assoc(changeset, :"entry_#{field.name}")
      ]

      message =
        if working_copy,
          do: Keyword.put(message, :working_copy, Map.get(revision_entry || %{}, :"entry_#{field.name}") || []),
          else: message

      send_update(BlockField, message)
    end
  end

  # A restored asset key (`:meta_image_id`) brings its record into the
  # changeset's data and the entry, as another editor's pick does
  # (`apply_remote/2`): an asset field is drawn from its relation
  # (`@form[:meta_image]`), which LiveView compares alone, so with the key
  # changed and the relation not, the field kept showing the old asset.
  #
  # A recovery copy's asset that is in the trash or gone since is not
  # restored: the field keeps the entry's, and the editor is told
  # (`unavailable`). A lookup by `matches` leaves trashed assets out; one by
  # a bare id, as the image and file inputs make, does not.
  defp put_restored_assets(socket, changeset, source) do
    asset_fk_map = build_asset_fk_map(socket.assigns.schema)

    for {key, value} <- changeset.changes, {name, schema} <- [asset_fk_map[key]], reduce: {changeset, [], []} do
      {changeset, names, unavailable} ->
        if source == :recovery_copy and not available_asset?(schema, value) do
          changeset = %{Changeset.delete_change(changeset, key) | params: drop_param(changeset.params, key)}
          {changeset, names, [name | unavailable]}
        else
          {put_loaded_asset(changeset, name, schema, value), [name | names], unavailable}
        end
    end
  end

  defp available_asset?(_schema, nil), do: true
  defp available_asset?(Images.Image, id), do: match?({:ok, _}, Images.get_image(%{matches: %{id: id}}))
  defp available_asset?(Brando.Files.File, id), do: match?({:ok, _}, Brando.Files.get_file(%{matches: %{id: id}}))
  defp available_asset?(Brando.Videos.Video, id), do: match?({:ok, _}, Brando.Videos.get_video(%{matches: %{id: id}}))

  # The revision a recovered working copy is of, if it is still there: its
  # blocks then go where the copy has them without the revision's module
  # versions.
  # A recovery copy of a working copy holds what the browser sent: the
  # revision itself gives the locked inputs' values.
  # A recovery copy that isn't a working copy replaces what a translation or
  # a working copy put in the form; it gives the locked inputs no values
  defp leave_working_copy_locked_values(socket, :recovery_copy), do: reset_locked_values(socket)
  defp leave_working_copy_locked_values(socket, _source), do: socket

  # The revision a recovered working copy is of, cast onto the entry
  defp revised_changeset(_socket, nil), do: nil

  defp revised_changeset(%{assigns: %{schema: schema, entry: entry, current_user: user} = assigns}, revision_entry),
    do:
      schema.changeset(entry, Brando.Revisions.restore_params(revision_entry, entry, user, assigns.form_blueprint), user)

  # A recovered working copy's locked fields are the revision's, as its
  # locked values are (`put_revision_locked_values/2`): the copy holds what
  # the browser sent. Returns the changeset with them, and the asset fields,
  # which the form owns. Those of another recovery copy are the entry's, as
  # the save keeps them, so the form, the preview and a stored revision have
  # them too. A translation's are the server's (`own_changed_assets/3`).
  defp put_revision_locked_fields(socket, changeset, nil, :recovery_copy),
    do: {hold_recovered_fields(socket, changeset), []}

  defp put_revision_locked_fields(_socket, changeset, nil, _source), do: {changeset, []}

  defp put_revision_locked_fields(socket, changeset, revised, _source) do
    locked = locked_asset_kinds(socket)
    assets = Keyword.keys(locked)
    fields = socket.assigns.schema.__schema__(:fields)

    changeset =
      Enum.reduce(locked_keys(socket) -- assets, changeset, fn key, changeset ->
        if key in fields, do: put_change(changeset, key, get_field(revised, key)), else: delete_change(changeset, key)
      end)

    changeset =
      Enum.reduce(locked, changeset, fn
        {key, :id}, changeset -> put_change(changeset, key, get_field(revised, key))
        {key, :gallery}, changeset -> put_gallery_into(changeset, [], key, owned_gallery(get_field(revised, key)))
      end)

    {drop_locked_params(socket, changeset, assets), assets}
  end

  # A recovery copy's locked fields are none of its own: they have a new
  # entry's default params, an empty field's default and an empty slug derived
  # from its source, as a cast gives them
  defp hold_recovered_fields(socket, changeset) do
    {values, defaults} = socket |> reset_locked_values() |> locked_values()
    empty = Map.filter(defaults, fn {key, _} -> is_nil(Map.get(changeset.data, key)) end)
    server = Map.merge(empty, values)

    changeset =
      socket
      |> locked_keys()
      |> Enum.reduce(changeset, &delete_change(&2, &1))
      |> then(&Enum.reduce(server, &1, fn {key, value}, changeset -> put_change(changeset, key, value) end))

    %{schema: schema, form_blueprint: blueprint} = socket.assigns

    changeset =
      %{}
      |> LockedFields.derive_slugs(changeset, schema, blueprint, superuser?(socket))
      |> Enum.reduce(changeset, fn {key, slug}, changeset ->
        put_change(changeset, String.to_existing_atom(key), slug)
      end)

    drop_locked_params(socket, changeset)
  end

  # The form shows a param before a saved value, so a locked input loses the
  # param the copy holds for it: it shows the change the server made, or the
  # saved value.
  defp drop_locked_params(socket, changeset, assets \\ []),
    do: Enum.reduce(locked_keys(socket) ++ assets, changeset, &%{&2 | params: drop_param(&2.params, &1)})

  defp locked_asset_kinds(%{assigns: %{schema: schema}} = socket),
    do: for({key, kind} <- asset_field_kinds(schema), locked_field?(socket, [], key), do: {key, kind})

  # A working copy whose revision is gone since still puts its blocks back,
  # but nothing gives its locked inputs other values than the entry's: they
  # have them as in another recovery copy (`put_revision_locked_assets/4`).
  defp put_revision_locked_values(socket, nil), do: reset_locked_values(socket)

  defp put_revision_locked_values(socket, revised), do: socket |> reset_locked_values() |> put_locked_values(revised)

  defp working_copy_revision(_socket, nil), do: nil

  defp working_copy_revision(%{assigns: %{schema: schema, entry: entry}}, %{"revision" => number}) do
    case Brando.Revisions.get_revision(schema, entry.id, number) do
      {:ok, {_revision, {_number, revision_entry}}} -> revision_entry
      _ -> nil
    end
  end

  defp working_copy_revision(_socket, _working_copy), do: nil

  # A synchronized translation is checked against the version its editor
  # worked from before it is written (`Brando.Translations.check_target_save/4`).
  @decorate span("brando.form.save_entry",
              schema: [:socket, :assigns, :schema],
              entry_id: [:changeset, :data, :id],
              mutation: :mutation_type
            )
  defp save_entry(socket, context, mutation_type, singular, changeset, snapshot) do
    case check_save(socket, changeset, snapshot) do
      {:ok, changeset} ->
        # Without a snapshot the browser may still have an earlier value.
        # Keep any validation errors, but never write that fallback cast.
        cond do
          not SharedText.may_save?(socket, snapshot) -> {:error, :forbidden}
          snapshot[:unavailable?] -> {:error, :text_unavailable}
          not SharedText.holds_turn?(snapshot) -> {:error, :try_again}
          true -> write_entry(socket, context, mutation_type, singular, changeset, snapshot)
        end

      error ->
        error
    end
  rescue
    # Postgres cancelled the save to break a wait on the same rows (another
    # save, a release apply moving values in its blocks). A context's save is
    # one transaction (`Brando.Query.Mutations`): nothing was written
    error in Postgrex.Error ->
      if error.postgres[:code] in [:deadlock_detected, :serialization_failure],
        do: {:error, :try_again},
        else: reraise(error, __STACKTRACE__)
  end

  # In the transaction that writes the entry, the edits this save collected are
  # marked in their editors' drafts: if it ends before it has told, they are
  # offered as possibly saved. The first save of a new entry leaves a receipt
  # there, so that one that is repeated finds the entry.
  defp write_entry(socket, context, mutation_type, singular, changeset, snapshot) do
    user = socket.assigns.current_user
    flushes = SharedText.collected(socket, Map.keys(snapshot[:versions] || %{}))
    own = Enum.find(flushes, &(&1.draft.owner_id == user.id))

    changeset =
      cond do
        flushes == [] -> changeset
        mutation_type == :create -> Brando.Drafts.first_save(changeset, own)
        true -> Brando.Drafts.collect(changeset, flushes)
      end

    case apply(context, :"#{mutation_type}_#{singular}", [changeset, user | mutation_opts(socket)]) do
      {:error, %Changeset{} = refused} = error ->
        saved_id = Brando.Drafts.saved_entry(refused)

        cond do
          Brando.Drafts.content_replaced?(refused) -> {:error, :content_replaced}
          saved_id -> {:error, {:already_saved, saved_id}}
          mutation_type == :create -> {:error, Brando.Drafts.clear_reserved_id(refused)}
          true -> error
        end

      result ->
        result
    end
  end

  # This page's first save went through, and its reply was lost, or another
  # one was quicker. What has been typed since is on offer in the entry.
  defp open_saved_entry(%{assigns: %{schema: schema}} = socket, id) do
    if session = EditSession.whereis(SharedText.session_ref(socket.assigns)), do: EditSession.flush(session)
    {:noreply, push_navigate(socket, to: schema.__admin_route__(:update, [id]))}
  end

  defp check_save(_, _, %{refusal: reason}), do: {:error, reason}

  defp check_save(socket, changeset, _) do
    if id = get_field(changeset, :id) do
      Brando.Translations.check_target_save(socket.assigns.schema, id, changeset, Translation.version_id(socket.assigns))
    else
      {:ok, changeset}
    end
  end

  # Options for the translation sync the mutation queues. A minor save (Save
  # minor text corrections) of a synchronized source raises no review work. A
  # synchronized translation is recomputed by `after_translation_save/3`, so
  # the mutation queues no recompute of its own. Other saves keep the
  # two-argument call, which hand-written contexts define.
  defp mutation_opts(socket) do
    opts =
      [
        minor: socket.assigns[:save_mode] == :minor,
        editor_review: Translation.locked?(socket.assigns[:translation])
      ]
      |> Enum.filter(&elem(&1, 1))

    if opts == [], do: [], else: [opts]
  end

  defp after_translation_save(socket, schema, entry) do
    socket = assign(socket, :save_mode, nil)

    case Brando.Translations.target_saved(schema, entry.id, Translation.review(socket.assigns)) do
      {:ok, %{stale: stale?}} -> {socket, stale?}
      _ -> {socket, false}
    end
  end

  # The current source becomes a translation, so the user must be allowed to
  # change it too.
  defp authorize_source(schema, user, %{source: %{id: id}}) do
    case Brando.Repo.get(schema, id) do
      nil -> {:error, :source_not_found}
      source -> Brando.Authorization.Boundary.authorize(user, :update, source)
    end
  end

  defp authorize_source(_schema, _user, _state), do: {:error, :not_enrolled}

  defp translation_action_failed(socket, error) do
    message =
      case error do
        {:error, :language_exists} ->
          gettext("This language already has a version.")

        {:error, :language_in_trash} ->
          gettext("This language's version is in the trash. Restore it from the trash instead.")

        {:error, :not_duplicable} ->
          gettext("Translations can't be created: this content type can't be copied.")

        {:error, {:module_in_trash, refusal}} ->
          Brando.Content.module_in_trash_message(refusal, :duplicate)

        {:error, :unauthorized} ->
          gettext("You do not have permission to do this.")

        {:error, %{__exception__: true}} ->
          gettext("You do not have permission to do this.")

        _ ->
          gettext("The translation could not be changed.")
      end

    require Logger
    Logger.warning("Translation action failed: #{inspect(error)}")
    send(self(), {:toast, message})
    socket
  end

  defp source_controlled_error(socket, paths) do
    socket = assign(socket, :save_mode, nil)
    require Logger
    Logger.warning("Refused a translation save that changed source-controlled content: #{inspect(paths)}")
    send(self(), {:progress_popup, "Saving entry failed..."})

    send(
      self(),
      {:toast,
       gettext(
         "Not saved: this translation's structure, media and shared values follow the source. Change them in the source."
       )}
    )

    socket
  end

  @decorate span("brando.form.assoc_blocks")
  defp assoc_all_block_fields(block_changesets, changeset) do
    Tracing.set_attributes(%{"brando.field_count": map_size(block_changesets)})

    Enum.reduce(block_changesets, changeset, fn {field_name, block_cs}, updated_changeset ->
      updated_block_cs =
        block_cs
        |> Blocks.reject_deleted(true)
        |> Blocks.strip_render_artifacts()
        |> Brando.Utils.set_action()

      Changeset.put_assoc(updated_changeset, :"entry_#{field_name}", updated_block_cs)
    end)
  end

  # The rows join the entry after its changeset ran, so their rich text is
  # checked here as a cast row's is, by the form that draws them.
  defp assoc_all_transformer_fields(changeset, transformer_changesets, form_blueprint) do
    delivered = for {field_name, data} <- transformer_changesets, data != nil, do: {field_name, data}

    delivered
    |> Enum.reduce(changeset, fn {field_name, data}, acc -> Changeset.put_assoc(acc, field_name, data) end)
    |> Brando.RichText.validate_subform_rows(form_blueprint, Keyword.keys(delivered))
  end

  # The rows of `fields` a refused revision or save left in the form: the
  # revision puts them again from what the block fields and transformers
  # send now, so they no longer decide whether it is valid.
  defp without_rows(changeset, fields) do
    changes = Map.drop(changeset.changes, fields)

    # A stale comparison only refused the previous save. Keep other
    # :base errors and the validations on fields the editor hasn't changed.
    errors =
      changeset.errors
      |> Keyword.drop(fields)
      |> Enum.reject(fn {field, {_, opts}} -> field == :base and opts[:validation] == :stale_review end)

    %{
      changeset
      | changes: changes,
        errors: errors,
        valid?: errors == [] and Enum.all?(Map.values(changes), &valid_change?/1)
    }
  end

  # A second review supersedes the first even when the last transformer
  # has yet to answer. Storing a revision from History uses the same rows
  # but must survive opening or closing a comparison while it collects.
  defp collect_impact(socket, action) do
    ref = make_ref()
    blocks = Map.keys(socket.assigns.block_changesets)
    transformers = Map.keys(socket.assigns.transformer_changesets)

    pending = %{
      ref: ref,
      assign_key: if(action == {:store, nil}, do: :revision_collection, else: :impact_collection),
      generation: Tabs.edit_generation(),
      count: length(blocks) + length(transformers),
      parts: %{},
      action: action
    }

    fetch_transformer_data(socket, {:impact, ref})

    # With no rows to collect, the reply still follows a queued gallery edit.
    if blocks != [] or transformers == [], do: collect_entry(socket, blocks, {:impact, ref})
    assign(socket, pending.assign_key, pending)
  end

  defp impact_part(socket, ref, key, rows) do
    case pending_impact(socket, ref) do
      nil -> socket
      pending when is_nil(key) -> finish_impact(socket, pending)
      pending -> finish_impact(socket, %{pending | parts: Map.put(pending.parts, key, rows)})
    end
  end

  defp pending_impact(%{assigns: %{impact_collection: %{ref: ref} = pending}}, ref), do: pending
  defp pending_impact(%{assigns: %{revision_collection: %{ref: ref} = pending}}, ref), do: pending
  defp pending_impact(_, _), do: nil

  defp finish_impact(socket, %{parts: parts, count: count} = pending) when map_size(parts) < count,
    do: assign(socket, pending.assign_key, pending)

  # The parent changes editing access before the Form gets tab_access.
  # A reply already in the mailbox can arrive between those two events.
  defp finish_impact(socket, %{generation: generation} = pending) do
    if generation && generation == Tabs.edit_generation(),
      do: complete_impact(socket, pending),
      else: cancel_review(socket)
  end

  defp complete_impact(socket, %{parts: parts, action: action, assign_key: assign_key}) do
    assigns = socket.assigns
    blocks = for {{:block, field}, rows} <- parts, into: %{}, do: {field, rows}
    transformers = for {{:transformer, field}, rows} <- parts, into: %{}, do: {field, rows}
    fields = Enum.map(Map.keys(blocks), &:"entry_#{&1}") ++ Map.keys(transformers)

    changeset =
      blocks
      |> assoc_all_block_fields(without_rows(assigns.form.source, fields))
      |> assoc_all_transformer_fields(transformers, assigns.form_blueprint)
      |> check_rich_text(socket, &Brando.RichText.recheck_form/2)

    socket = assign(socket, assign_key, nil)

    case action do
      {:store, guard} ->
        # A failed comparison belongs to this request. Only validation
        # errors on the form itself should survive into a fresh review.
        guarded = guard_review(guard, changeset, assigns.current_user, :store)

        if changeset.valid? and not guarded.valid?,
          do: stale_revision(socket),
          else: store_revision(socket, changeset, fields, guard)

      {:open, revision} ->
        open_impact(socket, changeset, revision)
    end
  end

  defp open_impact(socket, changeset, revision) do
    assigns = socket.assigns

    request = %{
      id: System.unique_integer([:positive]),
      entry: Brando.Impact.Dynamic.working(changeset, assigns.updated_entry_assocs),
      blueprint: assigns.form_blueprint,
      target: assigns.live_preview_schema_target,
      scope: assigns.impact_scope,
      origin: socket.host_uri,
      revision: revision,
      revisioned?: assigns.has_revisioning?
    }

    assign(socket, :impact_review, request)
  end

  defp guard_review({review, baseline}, changeset, user, mode),
    do: BrandoAdmin.Components.EntryReview.guard(changeset, review, baseline, user, mode)

  defp guard_review(nil, changeset, _, _), do: changeset

  defp store_revision(socket, changeset, put_again, guard) do
    user = socket.assigns.current_user
    current? = fn -> is_nil(guard) or BrandoAdmin.Components.EntryReview.current?(guard, user) end

    result =
      with :ok <- Brando.Authorization.Boundary.change(user, :update, changeset),
           do: Changeset.apply_action(changeset, :update)

    case result do
      {:ok, entry} ->
        case Brando.Revisions.create_revision(entry, user, false, current?) do
          {:ok, _revision} ->
            send(self(), {:toast, gettext("Revision saved")})

            send_update(RevisionsDrawer,
              id: "#{socket.assigns.id}-revisions-drawer",
              action: :refresh_revisions
            )

            clear_refused_values(socket, put_again)

          {:error, :stale_review} ->
            stale_revision(socket)

          {:error, reason} ->
            revision_error(socket, reason)
        end

      {:error, :forbidden} ->
        revision_error(socket, :forbidden)

      {:error, invalid_changeset} ->
        socket
        |> put_form(to_form(invalid_changeset, []))
        |> push_errors(
          invalid_changeset,
          socket.assigns.form_blueprint,
          socket.assigns.schema
        )
    end
  end

  defp stale_revision(socket) do
    push_event(socket, "b:alert", %{
      title: gettext("Could not save revision"),
      message: gettext("The entry changed during review. Review the changes again."),
      type: "error"
    })
  end

  # A refused revision left its errors in the form; a value corrected
  # without a cast (another editor's) would show them until its next cast.
  # The stored revision put the rows of `put_again` from what the block
  # fields and transformers sent, so the refused ones go.
  defp clear_refused_values(%{assigns: %{form: %{source: %{valid?: true}}}} = socket, _put_again), do: socket

  defp clear_refused_values(socket, put_again) do
    source =
      socket.assigns.form.source
      |> without_rows(put_again)
      |> check_rich_text(socket, &Brando.RichText.recheck_form/2)

    put_form(socket, to_form(source, []))
  end

  defp revision_error(socket, reason) do
    require Logger
    Logger.error("Could not store revision: #{inspect(reason)}")

    push_event(socket, "b:alert", %{
      title: gettext("Could not save revision"),
      message: gettext("The revision was not saved. Please try again."),
      type: "error"
    })
  end

  defp fetch_transformer_data(socket, tag) do
    transformers = extract_transformers(socket.assigns.form_blueprint)

    for {relation_key, _field, _default} <- transformers do
      transformer_id = "#{socket.assigns.form.id}-transformer-#{relation_key}"

      send_update(BrandoAdmin.Components.Form.Transformer, id: transformer_id, event: "fetch_transformer_data", tag: tag)
    end

    socket
  end

  # A save that stays on the form gives each transformer the rows it wrote,
  # as the save returned them (`saved`), and as the entry holds them now:
  # the rows a transformer added are saved rows from then on, and the next
  # save does not insert them again. Another editor's save gives each the
  # rows that save wrote (`entry_saved_elsewhere`), which it takes in under
  # its own unsaved changes, so its next save keeps them.
  defp hand_saved_rows_to_transformers(socket, saved) do
    %{entry: entry, form: form, form_blueprint: form_blueprint} = socket.assigns

    for {relation_key, _field, _default} <- extract_transformers(form_blueprint),
        rows = Map.get(entry, relation_key),
        is_list(rows) do
      send_update(
        BrandoAdmin.Components.Form.Transformer,
        [id: "#{form.id}-transformer-#{relation_key}", rows: rows] ++ saved_rows_event(saved, relation_key)
      )
    end

    socket
  end

  defp saved_rows_event(:elsewhere, _relation_key), do: [event: "entry_saved_elsewhere"]

  defp saved_rows_event(saved, relation_key) do
    case Map.get(saved, relation_key) do
      written when is_list(written) -> [event: "entry_saved", written: written]
      _not_loaded -> [event: "entry_saved"]
    end
  end

  defp reset_transformer_changesets(socket) do
    transformers = extract_transformers(socket.assigns.form_blueprint)

    socket
    |> assign(:all_transformers_received?, transformers == [])
    |> assign(:transformer_changesets, Map.new(transformers, fn {name, _, _} -> {name, nil} end))
  end

  defp loaded_image?(nil), do: false
  defp loaded_image?(%Ecto.Association.NotLoaded{}), do: false
  defp loaded_image?(%Images.Image{}), do: true

  # The image a drawer save puts on the entry in place of `current`
  defp drawer_image(current, %{id: id, status: :processed} = updated_image) do
    if loaded_image?(current) && current.id == id do
      # the image has already been marked as processed, do not
      # update the image but merge in title, credits and alt text
      Map.merge(current, Map.take(updated_image, [:title, :credits, :alt]))
    else
      updated_image
    end
  end

  defp drawer_image(_current, updated_image), do: updated_image

  # `env` says what the errors stopped: a save, or opening the live preview.
  defp push_errors(socket, changeset, form, schema, env \\ :save) do
    error_title = gettext("Error")

    error_notice =
      case env do
        :save ->
          gettext("Error while saving form. Please correct marked fields and resubmit<br><br>Fields marked invalid:")

        :live_preview ->
          gettext(
            "Cannot open Live Preview with errors in form. Please correct marked fields and try again<br><br>Fields marked invalid:"
          )
      end

    traversed_errors =
      traverse_errors(changeset, fn {msg, opts} ->
        String.replace(msg, "%{count}", to_string(opts[:count]))
      end)

    error_keys = Map.keys(traversed_errors)

    {group_items, _grouped_keys} = group_constraint_items(changeset, form, schema)

    # A field this form does not draw (a named form that leaves it out) can
    # still be refused: no input marks it, so the alert gives its messages
    {drawn_keys, undrawn_keys} = split_error_keys(changeset, form, schema)

    tab_with_first_error =
      (drawn_keys ++ error_keys)
      |> List.first()
      |> Brando.Blueprint.Forms.get_tab_for_field(form)

    translated_error_keys =
      drawn_keys
      |> Brando.Blueprint.Utils.translate_error_keys(form, schema)
      |> Kernel.++(group_items)

    # Include nested association errors as "parent → child → field" paths
    nested_error_paths = traversed_errors |> Map.drop(undrawn_keys) |> flatten_nested_errors()

    all_error_items =
      for key <- translated_error_keys do
        "<li class=\"text-mono\">#{Alert.escape(key)}</li>"
      end ++
        for {path, messages} <- nested_error_paths do
          "<li class=\"text-mono\">#{Alert.escape(path)}: #{Alert.escape(Enum.join(messages, ", "))}</li>"
        end

    undrawn_items =
      for key <- undrawn_keys do
        {label, message} = ErrorTranslator.undrawn_entry(changeset, key, schema, &Primitives.translate_error/1)
        "<li class=\"text-mono\">#{Alert.escape(label)}: #{Alert.escape(message)}</li>"
      end

    undrawn_notice =
      if undrawn_items != [] do
        """
        <br>#{gettext("This form does not show these fields:")}<br><br>
        <ul class="error-keys">#{undrawn_items}</ul>
        """
      end

    error_msg = """
    #{error_notice}<br><br>
    <ul class="error-keys">#{all_error_items}</ul>
    #{undrawn_notice}
    """

    require Logger

    Logger.error("""


    Changeset errors:

    #{inspect(traversed_errors, pretty: true)}

    """)

    socket
    |> assign(:active_tab, tab_with_first_error)
    |> push_event("b:select_form_tab", %{id: "#{socket.assigns.id}-el", name: tab_with_first_error})
    |> push_event("b:alert", %{title: error_title, html: error_msg, type: "error"})
    |> push_event("b:scroll_to_first_error", %{})
  end

  # The fields `changeset` refuses, apart from those in a `one_of` or
  # `exactly_one_of` set, as `{drawn, undrawn}` by `form`.
  defp split_error_keys(changeset, form, schema) do
    {_items, grouped_keys} = group_constraint_items(changeset, form, schema)
    error_keys = changeset |> traverse_errors(& &1) |> Map.keys()

    Enum.split_with(error_keys -- grouped_keys, &ErrorTranslator.drawn?(&1, form, schema))
  end

  @doc false
  # `one_of`/`exactly_one_of` mark every field in the set, which would list each
  # of them separately — reading as "all of these are wrong" when the point is
  # that one of them will do. Collapse each set into a single entry.
  #
  # Returns `{items, consumed_keys}`; the caller subtracts the consumed keys so
  # the grouped fields are not also listed individually.
  def group_constraint_items(changeset, form, schema) do
    changeset.errors
    |> Enum.flat_map(fn {_key, {_msg, opts}} ->
      case opts[:one_of] || opts[:exactly_one_of] do
        nil -> []
        fields -> [fields]
      end
    end)
    |> Enum.uniq()
    |> Enum.reduce({[], []}, fn fields, {items, keys} ->
      labels = Enum.map(fields, &ErrorTranslator.label_in(&1, form, schema))
      item = Enum.join(labels, " #{gettext("or")} ")

      {items ++ [item], keys ++ Enum.map(fields, &group_error_key(changeset, &1))}
    end)
  end

  # Mirrors Brando.Blueprint.Constraints: an asset's error lives on its _id.
  defp group_error_key(changeset, field) do
    relation_key = :"#{field}_id"
    if Map.has_key?(changeset.data, relation_key), do: relation_key, else: field
  end

  defp flatten_nested_errors(errors, prefix \\ []) do
    Enum.flat_map(errors, fn
      {field, messages} when is_list(messages) ->
        flatten_error_messages(messages, prefix, prefix ++ [field])

      {field, nested} when is_map(nested) ->
        flatten_nested_errors(nested, prefix ++ [field])

      _ ->
        []
    end)
  end

  defp flatten_error_messages(messages, prefix, path) do
    if Enum.all?(messages, &is_binary/1) do
      # Only include if this is a nested path (not top-level, those are handled separately)
      if prefix == [], do: [], else: [{Enum.join(path, " → "), messages}]
    else
      # messages contains nested maps (from associations)
      Enum.flat_map(messages, fn
        nested when is_map(nested) -> flatten_nested_errors(nested, path)
        _ -> []
      end)
    end
  end

  @doc """
  Handle upload progress for the image editor's "save as new copy" feature.

  Applies stored focal point and config_target to the new image, then queues
  processing and forwards the result to the block component (if from a block).
  """
  # A new copy for a locked field is dropped before it is stored. The field is
  # the one "Save as new copy" was pressed in (`image_editor_copy_of`), not one
  # an editor opened since left in `edit_image`.
  def handle_image_editor_upload_progress(:image_editor_upload, entry, socket) do
    cond do
      edit_asset_locked?(socket, socket.assigns[:image_editor_copy_of] || image_editor_target(socket)) ->
        send(self(), {:toast, gettext("This field is locked")})
        {:noreply, cancel_upload(socket, :image_editor_upload, entry.ref)}

      entry.done? ->
        consume_image_editor_upload(entry, socket)

      true ->
        {:noreply, socket}
    end
  end

  defp consume_image_editor_upload(entry, socket) do
    current_user = socket.assigns.current_user
    config_target = Map.get(socket.assigns, :image_editor_config_target, "default")

    {cfg, resolved_target} = resolve_block_image_config(config_target)

    case consume_uploaded_entry(socket, entry, fn meta ->
           safe_handle_upload(
             Map.put(meta, :config_target, resolved_target),
             entry,
             cfg,
             current_user
           )
         end) do
      {:upload_error, message} ->
        upload_error_noreply(socket, message)

      new_image ->
        refocus_image_editor_copy(socket, new_image)
    end
  end

  @doc """
  Give an image editor copy, which the editor upload has put in the library,
  the editor's focal point, queue its processing and hand it to the block or
  gallery field it was made in.
  """
  def refocus_image_editor_copy(socket, new_image) do
    current_user = socket.assigns.current_user
    focal = Map.get(socket.assigns, :image_editor_focal, %{x: 50, y: 50})

    # Apply focal and mark for reprocessing
    changeset =
      new_image
      |> Images.Image.changeset(
        %{focal: focal, status: :unprocessed},
        current_user
      )
      |> Map.put(:action, :update)

    case Images.update_image(changeset, current_user) do
      {:ok, updated_image} ->
        image_editor_copy_created(socket, updated_image)

      {:error, reason} ->
        {:noreply,
         push_event(socket, "b:alert", %{
           title: gettext("Error creating image"),
           type: "error",
           message: inspect(reason)
         })}
    end
  end

  defp image_editor_copy_created(socket, updated_image) do
    current_user = socket.assigns.current_user
    # `edit_image` as it was when "Save as new copy" was pressed, not as an
    # editor opened since left it
    edit_image = socket.assigns[:image_editor_copy_of] || copy_destination(socket, image_editor_target(socket))

    Phoenix.PubSub.subscribe(Brando.pubsub(), Images.image_topic(updated_image.id))

    if block_target = Map.get(edit_image, :block_target) do
      send(self(), {:register_pending_block_image, updated_image.id, block_target})
    end

    Images.Processing.queue_processing(updated_image, current_user, [], silent: true)

    if block_target = Map.get(edit_image, :block_target) do
      {module, id} = block_target

      send_update(module,
        id: id,
        event: "image_editor_new_copy",
        new_image: updated_image,
        old_image_id: Map.get(edit_image, :old_image_id),
        gallery_object: Map.get(edit_image, :gallery_object)
      )

      send(self(), {:toast, gettext("New image created.")})
      {:noreply, socket}
    else
      own_or_field_copy(socket, edit_image, updated_image)
    end
  end

  # A copy made from an image's own form opens its own form; a copy made for
  # an entry's image field takes the field's place, if the field still shows
  # what it did when the copy started (`copy_destination/2`). Otherwise, and
  # for the picker's editor with no field, the copy stays in the library.
  defp own_or_field_copy(socket, %{own: true}, new_image) do
    send(self(), {:toast, gettext("New image created.")})
    {:noreply, push_navigate(socket, to: Images.Image.__admin_route__(:update, [new_image.id]))}
  end

  defp own_or_field_copy(socket, %{field: field, path: path, rows: _} = copy_of, image) when not is_nil(field) do
    changeset = socket.assigns.form.source
    relation_key = relation_field_key(copy_of.relation_field, field)
    rows = path_row_keys(changeset, path)
    shown = shown_asset(changeset, path, rows, relation_key)

    if edit_asset_locked?(socket, copy_of) or not same_rows?(copy_of.rows, rows) or
         not Brando.Uploads.AssetIntent.current_selection?(copy_of.shown, shown) do
      copy_left_in_library(
        socket,
        gettext("The copy is in the library. The form could not add it to the field it was made for.")
      )
    else
      {:noreply,
       socket
       |> follow_new_image(image)
       |> commit_entry_field_asset(field, path, relation_key, image)
       |> show_delivered_asset(:image, copy_of, image)}
    end
  end

  defp own_or_field_copy(socket, _edit_image, _image), do: copy_left_in_library(socket, gettext("New image created."))

  defp copy_left_in_library(socket, message) do
    send_update(ImagePicker, id: "image-picker", refresh_images: true)
    send(self(), {:toast, message})
    {:noreply, socket}
  end

  # Where the image editor's copy goes, as it was when "Save as new copy" was
  # pressed. For an image field, with the image it shows and the subform rows
  # its path runs through, as for a video upload (`remember_video_upload/3`).
  defp copy_destination(socket, %{field: field} = edit_image) when not is_nil(field) do
    path = Map.get(edit_image, :path) || []
    changeset = socket.assigns.form.source
    rows = path_row_keys(changeset, path)
    relation_key = relation_field_key(edit_image.relation_field, field)

    Map.merge(edit_image, %{
      path: path,
      shown: shown_asset(changeset, path, rows, relation_key) || "none",
      rows: rows
    })
  end

  defp copy_destination(_socket, edit_image), do: edit_image

  # What the open image editor works on: the drawer's image, a block's or a
  # gallery's (`edit_image`), or the picker's image in a locked field's
  # drawer, which keeps its own
  defp image_editor_target(socket), do: socket.assigns[:image_editor_target] || socket.assigns.edit_image

  defp resolve_block_image_config(config_target) do
    resolved_target = normalize_upload_config_target(config_target) || "default"

    case Images.get_config_for(resolved_target) do
      {:ok, cfg} ->
        {cfg, resolved_target}

      _ ->
        default_config =
          Brando.config(Images)[:default_config] ||
            Brando.Type.ImageConfig.default_config()

        cfg =
          case default_config do
            %Brando.Type.ImageConfig{} = c -> c
            config -> struct(Brando.Type.ImageConfig, config)
          end

        {cfg, "default"}
    end
  end

  defp normalize_upload_config_target(nil), do: nil

  defp normalize_upload_config_target(config_target) when is_binary(config_target),
    do: config_target

  defp normalize_upload_config_target(%{config_target: config_target}),
    do: normalize_upload_config_target(config_target)

  defp normalize_upload_config_target({type, schema, :function, function_name}) do
    "#{type}:#{inspect(schema)}:function:#{function_name}"
  end

  defp normalize_upload_config_target({type, schema, field}) do
    "#{type}:#{inspect(schema)}:#{field}"
  end

  defp normalize_upload_config_target(_), do: nil

  # The copy's size is the editor's own JPEG export, not what the editor chose
  # to upload: an image within the field's limit can export over it. So the
  # transport's bound stands in for the limit, and the rest is checked as usual.
  defp safe_handle_upload(meta, upload_entry, cfg, current_user) do
    cfg = Map.put(cfg, :size_limit, @image_editor_max_file_size)

    case Brando.Uploads.store_upload(meta, upload_entry, cfg, current_user) do
      {:ok, asset} -> {:ok, asset}
      {:error, message} -> {:ok, {:upload_error, message}}
    end
  end

  defp upload_error_noreply(socket, message) do
    {:noreply,
     push_event(socket, "b:alert", %{
       title: gettext("Error uploading"),
       type: "error",
       message: message
     })}
  end

  def assign_form(
        %{
          assigns: %{
            default_params: default_params,
            entry: %{id: nil} = default_entry,
            schema: schema,
            current_user: current_user
          }
        } = socket
      ) do
    if is_map_key(socket.assigns, :form) do
      put_form(socket, socket.assigns.form)
    else
      # this is the initial assignment of changeset with an empty entry,
      # so we add default_params here
      changeset = schema.changeset(default_entry, default_params, current_user)
      socket = EntryRows.open_with(socket, changeset, "default")
      put_form(socket, to_form(put_row_lists(socket, changeset)))
    end
    |> then(fn socket ->
      if Map.has_key?(socket.assigns, :locked_values), do: socket, else: reset_locked_values(socket)
    end)
  end

  # No `Map.put(:action, :validate)` on any of these three: they all build from
  # EMPTY params, and the error gate that actually fires here goes through
  # `Phoenix.Component.used_input?/1`, which reads `form.params` alone — so no
  # field of an empty-params form can surface an error, action or no action.
  # Forcing the action only made `Phoenix.HTML.FormData` copy `changeset.errors`
  # onto a form nothing reads them from, while implying to the next reader that
  # it was load-bearing.
  #
  # Note the qualifier: only `has_error/2`'s `true` clause gates on
  # `used_input?`. Its fallback clauses (`:5562-5563`) read `field.errors` raw.
  # They are not reached for an empty-params form, which is why this is safe —
  # but "every gate routes through `used_input?`" would be false, and is not the
  # reason to keep it.
  # Pinned by `test/brando_admin/components/form/empty_params_errors_test.exs`.
  def assign_form(%{assigns: %{entry: entry, schema: schema, current_user: current_user}} = socket) do
    socket
    |> assign_new(:form, fn ->
      entry
      |> schema.changeset(%{}, current_user)
      |> to_form()
    end)
    |> then(&put_form(&1, &1.assigns.form))
    |> then(&if(Map.has_key?(&1.assigns, :locked_values), do: &1, else: reset_locked_values(&1)))
  end

  def assign_refreshed_form(%{assigns: %{entry: entry, schema: schema, current_user: current_user}} = socket) do
    socket
    |> EntryRows.reset()
    |> then(&put_form(&1, to_form(put_row_lists(&1, schema.changeset(entry, %{}, current_user)), [])))
    |> rebuild_preview_relations()
    |> clear_owned_assets()
    |> reset_locked_values()
    |> clear_dirty_fields()
  end

  @doc """
  Assigns a stripped down entry to be used in block fields
  """
  def assign_entry_for_blocks(%{assigns: %{has_blocks?: true}} = socket) do
    changeset = socket.assigns.form.source
    block_map = socket.assigns.block_map
    entry_for_blocks = build_entry_for_blocks(changeset, block_map)
    assign(socket, :entry_for_blocks, entry_for_blocks)
  end

  # A schema without blocks has no block fields to give it to (a working
  # copy of one of its revisions loaded).
  def assign_entry_for_blocks(socket), do: socket

  # Loading a revision can restore the exact snapshot already held by Form.
  # Blocks may have received field edits since then, so the unchanged assign
  # alone cannot reset their previews.
  defp reset_block_entries(socket) do
    Enum.each(socket.assigns.blocks_wanting_entry, fn {{mod, id}, _fields} ->
      send_update(mod, id: id, event: "replace_entry", entry: socket.assigns.entry_for_blocks)
    end)

    socket
  end

  @doc """
  Assigns a stripped down entry to be used in block fields
  """
  def maybe_assign_entry_for_blocks(%{assigns: %{has_blocks?: true}} = socket) do
    assign_new(socket, :entry_for_blocks, fn ->
      changeset = socket.assigns.form.source
      block_map = socket.assigns.block_map
      build_entry_for_blocks(changeset, block_map)
    end)
  end

  def maybe_assign_entry_for_blocks(socket), do: socket

  defp build_entry_for_blocks(changeset, block_map) do
    blocks_field_names =
      Enum.reduce(block_map, [], fn {block_field_name, _schema, _entry_blocks, _opts}, acc ->
        entry_field_name = :"entry_#{block_field_name}"
        rendered_field_name = :"rendered_#{block_field_name}"
        rendered_at_field_name = :"rendered_#{block_field_name}_at"

        [
          entry_field_name
          | [block_field_name | [rendered_field_name | [rendered_at_field_name | acc]]]
        ]
      end)

    changeset
    |> apply_changes()
    |> Map.drop(blocks_field_names)
  end

  @doc """
  Renders the block fields of `changeset`, which the form is about to save,
  with the entry as the save stores it. Returns `{changeset, failures}`.

  When a block template fails (`Brando.Content.Blocks.render_fields/3`), no
  `rendered_*` column is changed and `failures` lists the blocks: the entry
  keeps the HTML it had, and the rest of the save goes ahead.
  """
  def render_blocks_for_save(block_map, changeset) do
    # The save sets the status the dates call for (a cleared `publish_at`
    # publishes a pending entry); blocks that load the entry itself
    # (`get_entry`) show it with that status
    changeset = Brando.Publisher.maybe_override_status(changeset)
    entry = changeset |> build_entry_for_blocks(block_map) |> with_stored_fields(changeset)

    block_map
    |> Enum.map(fn {name, _schema, _entry_blocks, _opts} ->
      {name, changeset |> get_assoc(:"entry_#{name}") |> Brando.Utils.apply_changes_recursively()}
    end)
    |> Blocks.render_field_blocks(entry)
    |> case do
      {:ok, rendered} ->
        rendered_changeset =
          Enum.reduce(rendered, changeset, fn {name, html}, acc ->
            acc
            |> put_change(:"rendered_#{name}", html)
            # Written even when unchanged: a background render checks the row
            # (`Brando.Content.Blocks.render_entry/2`)
            |> force_change(:"rendered_#{name}_at", DateTime.truncate(DateTime.utc_now(), :second))
          end)

        {rendered_changeset, []}

      {:error, {:render_failed, failures}} ->
        {changeset, failures}
    end
  end

  # The save writes its changes over the row as it is then. A field it leaves
  # as it is keeps the row's value, which may have changed since the form
  # loaded the entry (a publish at its `publish_at`, a status toggled in the
  # listing, a title changed elsewhere). A relation the save changes (an asset
  # field's `put_assoc`) sets its key in the entry, not in the changes. A row
  # in the trash has the trash's values (an obfuscated `uri`), and is
  # rendered as the form has it, to be right once it is restored.
  defp with_stored_fields(entry, %Changeset{changes: changes, data: %schema{id: id}}) when not is_nil(id) do
    import Ecto.Query, only: [from: 2, where: 3]

    changed = Map.keys(changes) ++ changed_relation_keys(schema, changes)

    case Enum.filter(schema.__schema__(:query_fields), &(is_map_key(entry, &1) and &1 not in changed)) do
      [] ->
        entry

      fields ->
        query = from(e in schema, where: e.id == ^id, select: map(e, ^fields))
        query = if :deleted_at in schema.__schema__(:fields), do: where(query, [e], is_nil(e.deleted_at)), else: query
        Map.merge(entry, Brando.Repo.one(query) || %{})
    end
  end

  defp with_stored_fields(entry, _changeset), do: entry

  defp changed_relation_keys(schema, changes) do
    for name <- schema.__schema__(:associations),
        is_map_key(changes, name),
        %Ecto.Association.BelongsTo{owner_key: key} <- [schema.__schema__(:association, name)],
        do: key
  end

  @decorate span("brando.form.render_blocks", entry_id: [:entry, :id])
  def render_blocks_for_entry(block_map, changeset, entry) do
    Tracing.set_attributes(%{"brando.schema": changeset.data.__struct__, "brando.field_count": length(block_map)})

    Enum.reduce(block_map, changeset, fn {block_field_name, _schema, _entry_blocks, _opts}, updated_changeset ->
      entry_field_name = :"entry_#{block_field_name}"
      rendered_field_name = :"rendered_#{block_field_name}"
      rendered_at_field_name = :"rendered_#{block_field_name}_at"
      blocks_to_parse = get_assoc(changeset, entry_field_name)
      applied_blocks = Brando.Utils.apply_changes_recursively(blocks_to_parse)
      rendered_blocks = Villain.parse(applied_blocks, entry, [])

      updated_changeset
      |> put_change(rendered_field_name, rendered_blocks)
      # Written even when unchanged: a background render checks the row
      # (`Brando.Content.Blocks.render_entry/2`)
      |> force_change(rendered_at_field_name, DateTime.truncate(DateTime.utc_now(), :second))
    end)
  end

  # An asset field's relation committed or cleared (a pick, an upload, a
  # removal). The form's own change is its `_id`, and the blocks that read the
  # entry read the relation (`{% picture entry.cover %}`), so they are sent
  # the relation itself. The preview merges it over the entry and fires the
  # triggers declared on it (`[:cover]`), as for a relation the input reports
  # (`update_entry_relation`).
  defp relation_changed(socket, path, field, asset) do
    full_path = path ++ [field]

    socket
    |> send_updated_entry_field_to_blocks(Brando.Utils.build_access_path(full_path), asset, to_string(hd(full_path)))
    |> update_entry_assocs(full_path, asset)
    |> maybe_invalidate_live_preview_assign(full_path)
    |> maybe_rerender_live_preview_for(path_to_strings(full_path))
  end

  defp send_updated_entry_field_to_blocks(socket, path, change, field) do
    # Delivering an entry change re-renders the receiving block's whole form
    # subtree — `@entry` is consumed inside `<.form>`, which rebuilds its
    # assigns above its own `~H`, so a changed slot re-emits everything under
    # it. At 115 blocks all reading `entry.title` that is 290 KB and 339 ms for
    # a single settled keystroke, one frame per block. Skipping the blocks
    # whose module cannot read the field that changed is what keeps typing in
    # one entry field from waking every block that reads a different one.
    Enum.each(socket.assigns.blocks_wanting_entry, fn {{mod, id}, fields} ->
      if fields == :all or field in fields do
        send_update(mod, id: id, event: "update_entry_field", path: path, change: change)
      end
    end)

    socket
  end

  # A Write with AI request's prompt, built in its task: the input's
  # `write_with_ai:` instructions (or the deprecated `ai:` they come from)
  # with the fields they read as the form has them now. `blocks` is the
  # block editor's content (`with_ai_blocks/4`), rendered in the task.
  defp write_with_ai_prompt(socket, config, params, blocks) do
    context = ai_context_fun(socket, config[:from] || [], blocks)

    fn ->
      instructions =
        case config[:prompt] do
          prompt when is_binary(prompt) -> Brando.AI.Context.build_prompt(String.trim(prompt), context.())
          _ -> nil
        end

      RichTextAI.prompt(instructions, params)
    end
  end

  # The suggestion panel an event names: the field's own, or the Meta
  # drawer's for a meta field (`FieldActions.id/2`).
  defp field_action_panel(socket, field, panel) do
    ids = FieldActions.ids(socket.assigns.form[field])
    if panel in ids, do: panel, else: hd(ids)
  end

  # Asks for the languages the field has no text in as the form has it now,
  # and keeps its values, so Accept leaves alone what is written since.
  defp start_alt_suggestion(socket, kind, image_id, panel, current) do
    describe = AltTextSuggestion.describe_task(image_id, languages: AltTextSuggestion.languages(current))
    start_async(socket, {kind, image_id, panel, current || %{}}, describe)
  end

  defp alt_suggestion_panel(%{"panel" => panel}) do
    if AltTextSuggestion.id?(panel), do: panel
  end

  defp alt_suggestion_panel(_params), do: nil

  defp field_ai_actions(socket, field) do
    {actions, type, opts} = FieldAction.for_field(socket.assigns.schema, socket.assigns.form_blueprint, field)

    unless actions == [] or FieldActions.locked?(opts, socket.assigns.current_user) or
             SharedText.locked?(socket, field, type) do
      {actions, type}
    end
  end

  # The values of the fields an AI action reads, as a function to call later:
  # it holds the form and the blocks, not the socket, so a task can render
  # the blocks. Block fields read the editor's unsaved blocks: `blocks` is
  # what the block fields answered (`with_ai_blocks/4`), by field, or nil
  # when there was no editor to ask. `:blocks` reads every block field the
  # form shows, a block field's own name just that one. Every other field
  # reads the applied changeset headlessly.
  defp ai_context_fun(socket, context_fields, blocks) do
    form = socket.assigns.form
    block_map = if socket.assigns.has_blocks?, do: socket.assigns.block_map
    context_fields = Brando.AI.Context.normalize_fields(context_fields)

    fn ->
      entry = apply_changes(form.source)
      changeset = assoc_all_block_fields(blocks || %{}, form.source)
      read = %{changeset: changeset, block_map: block_map, live: Map.keys(blocks || %{})}
      Enum.flat_map(context_fields, &ai_context_value(&1, form, entry, read))
    end
  end

  defp ai_context_value(:blocks, _form, _entry, %{changeset: changeset, block_map: block_map}) do
    case render_ai_blocks_context(changeset, block_map, :all) do
      value when value in [nil, ""] -> []
      value -> [{:blocks, value}]
    end
  end

  # A field's text as the editor sees it: the form's params, where the
  # browser sent one. The changeset keeps a required field's saved value when
  # it is cleared, and that is not what the editor asked about. A block field
  # whose blocks were not collected (the form does not show it, or its blocks
  # had not loaded) reads what was last saved.
  defp ai_context_value(field, form, entry, %{changeset: changeset, block_map: block_map, live: live}) do
    if field in live do
      case render_ai_blocks_context(changeset, block_map, [field]) do
        value when value in [nil, ""] -> []
        value -> [{field, value}]
      end
    else
      form_field_context(field, form, entry)
    end
  end

  defp form_field_context(field, form, entry) do
    case Phoenix.HTML.Form.input_value(form, field) do
      value when is_binary(value) ->
        case Brando.AI.Context.format_value(value) do
          "" -> []
          text -> [{field, text}]
        end

      _ ->
        Brando.AI.Context.for_entry(entry, [field])
    end
  end

  # The text of the block fields in `fields` (`:all` for every one), each cut
  # to the length `Brando.AI.Context` gives a saved entry's blocks.
  defp render_ai_blocks_context(_changeset, nil, _fields), do: nil

  defp render_ai_blocks_context(changeset, block_map, fields) do
    entry_for_blocks = build_entry_for_blocks(changeset, block_map)
    read = if fields == :all, do: block_map, else: Enum.filter(block_map, &(elem(&1, 0) in fields))
    rendered_changeset = render_blocks_for_entry(read, changeset, entry_for_blocks)

    read
    |> Enum.map(fn {block_field_name, _schema, _entry_blocks, _opts} ->
      rendered_field_name = :"rendered_#{block_field_name}"

      Changeset.get_change(rendered_changeset, rendered_field_name) ||
        Changeset.get_field(rendered_changeset, rendered_field_name)
    end)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map_join("\n\n", &block_context_text/1)
    |> String.trim()
  end

  # An AI request that reads block fields asks their BlockFields for the
  # editor's blocks first (as save and preview do: the op store, not the
  # rows the form loaded), and `continue.(socket, {:ok, blocks})` makes the
  # request once every one has answered (`receive_ai_blocks/4`). Without
  # blocks to ask for, or before they have loaded, it goes at once with
  # `blocks` nil. `request` names what asks; asking again for the same thing
  # replaces the request that is still waiting, also when the new one needs
  # no blocks.
  #
  # A block field that has not answered in `@ai_blocks_collect_ms` (its
  # blocks reloaded while asked) is given up on as a save gives up on its
  # collection: nothing is sent without the blocks, and
  # `continue.(socket, :unanswered)` tells the editor, who can try again.
  @ai_blocks_collect_ms 10_000

  # The block map is cleared, and set again only after the client has
  # removed the old block fields, so they mount again from the new entry.
  # Brando's own tests wait less (`:form_block_map_ms`), compiled in only
  # where `config :brando, :form_load_gate?, true`.
  if Application.compile_env(:brando, :form_load_gate?, false) do
    defp block_map_ms(default), do: Application.get_env(:brando, :form_block_map_ms, default)
  else
    defp block_map_ms(default), do: default
  end

  # Brando's own tests shorten the wait (`:ai_blocks_collect_ms`), compiled
  # in only where `config :brando, :form_load_gate?, true`.
  if Application.compile_env(:brando, :form_load_gate?, false) do
    defp ai_blocks_collect_ms, do: Brando.RuntimeConfig.get_or(:ai_blocks_collect_ms, @ai_blocks_collect_ms)
  else
    defp ai_blocks_collect_ms, do: @ai_blocks_collect_ms
  end

  defp with_ai_blocks(socket, request, context_fields, continue) do
    waiting =
      socket.assigns
      |> Map.get(:ai_block_requests, %{})
      |> Map.reject(fn {_token, waiting} -> same_ai_request?(waiting.request, request) end)

    socket = assign(socket, :ai_block_requests, waiting)

    case ai_block_fields(socket, context_fields) do
      [] ->
        continue.(socket, {:ok, nil})

      fields ->
        token = make_ref()

        send_update_after(
          __MODULE__,
          [id: socket.assigns.id, event: "ai_blocks_unanswered", token: token],
          ai_blocks_collect_ms()
        )

        for field <- fields do
          send_update(BlockField,
            id: "#{socket.assigns.id}-blocks-#{field}",
            event: "fetch_root_blocks",
            tag: {:ai_context, token}
          )
        end

        request = %{request: request, parts: Map.new(fields, &{&1, nil}), continue: continue}
        assign(socket, :ai_block_requests, Map.put(waiting, token, request))
    end
  end

  defp ai_block_fields(%{assigns: %{has_blocks?: true, blocks_ready?: true, block_map: block_map}}, context_fields) do
    fields = Brando.AI.Context.normalize_fields(context_fields)
    names = Enum.map(block_map, &elem(&1, 0))
    if :blocks in fields, do: names, else: Enum.filter(names, &(&1 in fields))
  end

  defp ai_block_fields(_socket, _context_fields), do: []

  # A Write with AI request is one editor's, whichever request id it has.
  defp same_ai_request?({:tiptap, id, _}, {:tiptap, id, _}), do: true
  defp same_ai_request?(request, request), do: true
  defp same_ai_request?(_waiting, _request), do: false

  defp receive_ai_blocks(socket, token, field, roots) do
    waiting = Map.get(socket.assigns, :ai_block_requests, %{})

    case waiting do
      %{^token => %{parts: parts} = request} when is_map_key(parts, field) ->
        parts = Map.put(parts, field, for({_uid, cs} <- roots, not is_nil(cs), do: cs))
        maybe_continue_ai_request(socket, waiting, token, %{request | parts: parts})

      _ ->
        socket
    end
  end

  defp maybe_continue_ai_request(socket, waiting, token, %{parts: parts, continue: continue} = request) do
    if Enum.any?(parts, fn {_field, part} -> is_nil(part) end) do
      assign(socket, :ai_block_requests, Map.put(waiting, token, request))
    else
      socket
      |> assign(:ai_block_requests, Map.delete(waiting, token))
      |> continue.({:ok, parts})
    end
  end

  defp give_up_ai_request(socket, token) do
    case Map.pop(Map.get(socket.assigns, :ai_block_requests, %{}), token) do
      {%{continue: continue}, waiting} ->
        socket
        |> assign(:ai_block_requests, waiting)
        |> continue.(:unanswered)

      {nil, _waiting} ->
        socket
    end
  end

  # A Write with AI request cancelled while its blocks were on their way.
  defp cancel_ai_blocks(socket, %{"tiptap_id" => id} = params) do
    expected = params["request_id"]

    waiting =
      socket.assigns
      |> Map.get(:ai_block_requests, %{})
      |> Map.reject(fn
        {_token, %{request: {:tiptap, ^id, request_id}}} -> is_nil(expected) or request_id == expected
        _ -> false
      end)

    assign(socket, :ai_block_requests, waiting)
  end

  defp cancel_ai_blocks(socket, _params), do: socket

  defp block_context_text(html) do
    html |> HtmlSanitizeEx.strip_tags() |> String.trim() |> String.slice(0, Brando.AI.Context.block_text_length())
  end

  defp parse_form_field_name(field_name, singular) do
    segments = Regex.scan(~r/[^\[\]]+/, field_name) |> List.flatten()

    with [root | field_segments] <- segments,
         true <- root == singular,
         false <- field_segments == [],
         {:ok, path, key} when is_atom(key) <- cast_form_path_segments(field_segments) do
      {:ok, path, key, field_segments}
    else
      _ -> {:error, :invalid_field_name}
    end
  end

  defp cast_form_path_segments(segments) do
    segments
    |> Enum.reduce_while({:ok, []}, fn segment, {:ok, reversed} ->
      case cast_form_path_segment(segment) do
        {:ok, casted} -> {:cont, {:ok, [casted | reversed]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, [key | reversed_path]} -> {:ok, Enum.reverse(reversed_path), key}
      error -> error
    end
  end

  defp cast_form_path_segment(segment) do
    case Integer.parse(segment) do
      {idx, ""} ->
        {:ok, idx}

      _ ->
        {:ok, String.to_existing_atom(segment)}
    end
  rescue
    ArgumentError -> {:error, :invalid_field_segment}
  end

  defp maybe_send_ai_update_to_blocks(
         %{assigns: %{has_blocks?: false}} = socket,
         _string_path,
         _generated_text
       ),
       do: socket

  defp maybe_send_ai_update_to_blocks(socket, string_path, generated_text) do
    case entry_access_path(socket.assigns.schema, string_path) do
      {:ok, access_path} -> send_updated_entry_field_to_blocks(socket, access_path, generated_text, hd(string_path))
      :error -> socket
    end
  end

  # An accepted AI suggestion written into a field as if typed: shipped to
  # the other editors, passed to the blocks that read the field and to the
  # preview.
  defp write_ai_text(socket, path, key, string_path, field_atom, text) do
    socket
    |> update_changeset(path, key, text)
    |> maybe_send_ai_update_to_blocks(string_path, text)
    |> maybe_invalidate_live_preview_assign(string_path, :string_path)
    |> maybe_rerender_live_preview_for(string_path)
    |> Preview.queue(:live_preview_update, 0)
    |> maybe_force_ai_component_remount(socket.assigns.form_blueprint, field_atom)
  end

  # What the suggestion panel needs to ask the model. The prompt is built in
  # its task (`build`), from the fields the action reads as the form has them
  # now; nothing to read is an error, not a prompt for the model to make
  # something up from. `original` is the field's value now, so Accept can
  # tell whether it changed since.
  defp field_action_run(socket, field, ai_action, type, blocks) do
    original = get_field(socket.assigns.form.source, field)
    context = ai_context_fun(socket, ai_action.from, blocks)
    language = field_action_language(socket)

    # An action from `ai:` or a site prompt sends its prompt even with
    # nothing to read, as `ai:` did.
    needs_inputs? = FieldAction.needs_inputs?(ai_action)

    build = fn ->
      case context.() do
        [] when needs_inputs? -> {:error, :empty_inputs}
        values -> {:ok, FieldAction.prompt(ai_action, values, language: language, type: type)}
      end
    end

    %{
      action: ai_action.name,
      label: FieldActions.label(socket.assigns.schema, ai_action),
      max: ai_action.max,
      original: original,
      warning: field_action_warning(type, original),
      build: build,
      ai_opts: FieldAction.ai_opts(ai_action)
    }
  end

  defp field_action_warning(:rich_text, html) do
    if FieldAction.formatting_lost?(html),
      do: gettext("Accepting replaces the field's text, with its formatting, links and footnotes.")
  end

  defp field_action_warning(_type, _value), do: nil

  # A translatable entry is written in its language, as the form has it now.
  defp field_action_language(%{assigns: %{schema: schema, form: form}}) do
    if schema.has_trait(Brando.Trait.Translatable) do
      case get_field(form.source, :language) do
        language when language not in [nil, ""] -> to_string(language)
        _ -> nil
      end
    end
  end

  defp maybe_force_ai_component_remount(socket, form_blueprint, field_atom) do
    case BlueprintForms.get_field(field_atom, form_blueprint) do
      %{type: :rich_text} -> force_svelte_remounts(socket, [field_atom])
      _ -> socket
    end
  end

  defp safe_to_existing_atom(value) when is_atom(value), do: {:ok, value}

  defp safe_to_existing_atom(value) when is_binary(value) do
    {:ok, String.to_existing_atom(value)}
  rescue
    ArgumentError -> {:error, :invalid_field}
  end

  defp safe_to_existing_atom(_), do: {:error, :invalid_field}

  # used for updating schema assets

  def update_changeset(socket, [], key, arg) do
    # empty path, treat as root field
    update_changeset(socket, key, arg)
  end

  def update_changeset(socket, path, key, list) when is_list(list) do
    changeset = socket.assigns.form.source

    new_changeset =
      EctoNestedChangeset.update_at(changeset, path ++ [key], fn _ ->
        Enum.map(list, &Map.from_struct/1)
      end)

    socket |> put_written_form(to_form(new_changeset, []))
  end

  def update_changeset(socket, path, key, map) when is_list(path) and is_map(map) do
    changeset = socket.assigns.form.source

    new_changeset =
      EctoNestedChangeset.update_at(changeset, path ++ [key], fn _ -> Map.from_struct(map) end)

    socket |> put_written_form(to_form(new_changeset, []))
  end

  def update_changeset(socket, path, key, value) when is_list(path) do
    socket = ship_all_field_changes(socket)
    new_changeset = put_key_at(socket.assigns.form.source, path, key, value)

    socket |> put_written_form(to_form(new_changeset, []))
  end

  def update_changeset(socket, key, list) when is_list(list) do
    changeset = socket.assigns.form.source
    new_changeset = put_change(changeset, key, Enum.map(list, &Map.from_struct/1))

    socket |> put_written_form(to_form(new_changeset, []))
  end

  def update_changeset(socket, key, value) when is_map(value) do
    changeset = socket.assigns.form.source
    new_changeset = put_change(changeset, key, Map.from_struct(value))

    socket |> put_written_form(to_form(new_changeset, []))
  end

  def update_changeset(socket, key, value) do
    changeset = socket.assigns.form.source
    new_changeset = put_change(changeset, key, value)

    socket |> put_written_form(to_form(new_changeset, []))
  end

  defp sequence(gallery_images) do
    gallery_images
    |> Enum.with_index()
    |> Enum.map(fn {gi, idx} -> Map.put(gi, :sequence, idx) end)
  end

  # The access path into the entry for a form path below the singular
  # (`["items", "0", "name"]`), which the browser sends. The first segment
  # must name a field or association of the schema; later ones are an index
  # or the name of an existing atom. Anything else is `:error`, and no atom is
  # created. Below the field the steps leave data of another shape untouched
  # (an index into a struct, a key into nil or one a struct lacks), since
  # nothing checks the path against a block's copy of the entry.
  defp entry_access_path(schema, [field | rest]) do
    fields = schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields) ++ schema.__schema__(:associations)

    with key when not is_nil(key) <- Enum.find(fields, &(Atom.to_string(&1) == field)),
         {:ok, steps} <- entry_access_steps(rest) do
      {:ok, [Access.key(key) | steps]}
    else
      _ -> :error
    end
  end

  defp entry_access_path(_schema, _path), do: :error

  defp entry_access_steps(segments) do
    Enum.reduce_while(Enum.reverse(segments), {:ok, []}, fn segment, {:ok, steps} ->
      case entry_access_step(segment) do
        {:ok, step} -> {:cont, {:ok, [step | steps]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp entry_access_step(segment) when segment in ["__struct__", "__meta__"], do: :error

  defp entry_access_step(segment) when is_binary(segment) do
    case Integer.parse(segment) do
      {index, ""} ->
        {:ok, entry_step(&is_list/1, Access.at(index))}

      _ ->
        case safe_to_existing_atom(segment) do
          {:ok, key} -> {:ok, entry_step(&(is_map(&1) and (not is_struct(&1) or is_map_key(&1, key))), Access.key(key))}
          {:error, _} -> :error
        end
    end
  end

  defp entry_access_step(_segment), do: :error

  # `access` where `fits?` holds for the data, a no-op elsewhere.
  defp entry_step(fits?, access) do
    fn op, data, next ->
      cond do
        fits?.(data) -> access.(op, data, next)
        op == :get -> nil
        true -> {nil, data}
      end
    end
  end

  # `get_in/2` over params, which hold maps, lists and strings: a path that
  # leaves the maps reads nil.
  defp param_at(value, []), do: value
  defp param_at(%{} = params, [key | rest]), do: param_at(Map.get(params, key), rest)
  defp param_at(_value, _path), do: nil

  ##
  ## Function components

  def live_preview(assigns) do
    ~H"""
    <form
      id="live-preview-recovery"
      phx-change="noop"
      phx-auto-recover="recover_live_preview_state"
      phx-target={@target}
      class="hidden"
    >
      <input type="hidden" name="live_preview[cache_key]" value={@live_preview_cache_key} />
    </form>
    <%= if @live_preview_active? do %>
      <div
        class="live-preview-wrapper"
        phx-update="ignore"
        id="live-preview"
        phx-hook="Brando.LivePreview"
      >
        <div class="live-preview">
          <div
            class="live-preview-divider"
            role="separator"
            aria-label={gettext("Resize preview")}
            aria-orientation="vertical"
            aria-valuemin="320"
            aria-controls="live-preview-frame"
            tabindex="0"
          >
          </div>
          <div class="live-preview-targets">
            <div class="live-preview-actions">
              <span class="live-preview-heading">{gettext("Live preview")}</span>
              <button
                :if={@has_blocks?}
                type="button"
                class="live-preview-link"
                aria-label={gettext("Link preview and block editor")}
                data-tooltip={gettext("Link preview and block editor")}
                aria-pressed="true"
              >
                <.icon name="link" />
                <.icon name="unlink" />
              </button>
              <button
                type="button"
                class="live-preview-refresh"
                data-collect-entry="refresh"
                phx-click="refresh_live_preview"
                phx-target={@target}
                aria-label={gettext("Refresh")}
                data-tooltip={gettext("Refresh")}
              >
                <.icon name="refresh-cw" />
              </button>
              <button
                type="button"
                class="live-preview-blank"
                data-collect-entry="standalone"
                phx-click="open_live_preview_standalone"
                phx-target={@target}
                aria-label={gettext("Open preview in new window")}
                data-tooltip={gettext("Open preview in new window")}
              >
                <.icon name="external-link" />
              </button>
              <button
                type="button"
                class="live-preview-close"
                phx-click={JS.push("open_live_preview", target: @target) |> JS.focus(to: "##{@trigger_id}")}
                aria-label={gettext("Close preview")}
                data-tooltip={gettext("Close preview")}
              >
                <.icon name="x" />
              </button>
            </div>
            <div class="live-preview-targets-buttons segmented-buttons" role="group" aria-label={gettext("Preview size")}>
              <button type="button" class="media-button" data-live-preview-target="desktop" aria-pressed="true">
                <.icon name="monitor" />
                <span>1440px</span>
              </button>
              <button type="button" class="media-button" data-live-preview-target="tablet" aria-pressed="false">
                <.icon name="tablet" />
                <span>768px</span>
              </button>
              <button type="button" class="media-button" data-live-preview-target="mobile" aria-pressed="false">
                <.icon name="smartphone" />
                <span>375px</span>
              </button>
            </div>
          </div>
          <div class="live-preview-iframe-wrapper">
            <p
              class="live-preview-notice"
              role="status"
              data-message={gettext("The preview was missing some changes, so it was refreshed.")}
              data-unavailable-message={gettext("Live updates are unavailable, so the preview does not follow your changes.")}
            >
            </p>
            <iframe
              id="live-preview-frame"
              title={gettext("Live preview")}
              data-live-preview-device={@live_preview_target}
              src={"/__livepreview?key=#{@live_preview_cache_key}"}
              sandbox={Brando.Plug.LivePreview.sandbox_flags()}
            ></iframe>
          </div>
        </div>
      </div>
    <% end %>
    """
  end

  # Extract user-friendly error message from various video provider error formats
  # Supports: Mux, Cloudflare, S3, Bunny, Vimeo, etc.
  #
  # Errors Brando itself produces — `Brando.Uploads`' pre-flight validators and
  # the facade's backstop rescue — are atoms, and they come first: they are the
  # ones a site operator can act on, and the `inspect/1` fallback at the bottom
  # of this chain would otherwise put an internal atom in front of an editor.
  # `Brando.Uploads` owns the text so the picker and the transformer say the
  # same thing.
  defp extract_video_error_message(reason) when is_atom(reason) and not is_nil(reason),
    do: Brando.Uploads.video_upload_error_message(reason)

  defp extract_video_error_message({:unknown_strategy, _strategy} = reason),
    do: Brando.Uploads.video_upload_error_message(reason)

  defp extract_video_error_message(%{"error" => %{"messages" => messages}})
       when is_list(messages) do
    # Mux format: %{"error" => %{"messages" => [...]}}
    Enum.join(messages, ". ")
  end

  defp extract_video_error_message(%{"error" => %{"message" => message}})
       when is_binary(message) do
    # Generic format: %{"error" => %{"message" => "..."}}
    message
  end

  defp extract_video_error_message(%{"message" => message}) when is_binary(message) do
    # Simplified format: %{"message" => "..."}
    message
  end

  defp extract_video_error_message(error) when is_binary(error) do
    # Plain string error
    error
  end

  defp extract_video_error_message(error) do
    inspect(error)
  end

  # A delivery topic is a bearer token: anyone who can present it can subscribe
  # a form to another form's asset deliveries, and unguessability is the only
  # thing stopping them. So logs get enough to correlate the two sides of one
  # delivery and no more — printing it whole put a replayable credential into
  # every log aggregator.
  defp topic_ref("form:" <> uuid), do: "form:" <> String.slice(uuid, 0, 8) <> "…"
  defp topic_ref(other), do: inspect(other)

  # The drawer's image goes into its field, which the form validates. A
  # locked field keeps another image (it may have locked since the drawer
  # opened): only the image is saved, and processed for no field.
  defp put_drawer_image(socket, %{image: image, path: path, field: field} = edit_image, validated_changeset) do
    leave_field? =
      edit_asset_locked?(socket, edit_image) and not holds_relation?(socket.assigns.form.source, field, image)

    field_full_path = if leave_field?, do: [], else: path ++ [field]

    if requeue_processing?(validated_changeset, image) do
      Images.Processing.queue_processing(image, socket.assigns.current_user, field_full_path, silent: true)
    end

    if leave_field?, do: socket, else: put_drawer_image_in_field(socket, edit_image)
  end

  defp put_drawer_image_in_field(
         %{assigns: %{form: form, entry: entry, schema: schema, singular: singular}} = socket,
         %{image: image, path: path, field: field, relation_field: relation_field}
       ) do
    relation_key = relation_field_key(relation_field, field)
    relation_full_path = path ++ [relation_key]
    field_full_path = path ++ [field]

    updated_changeset =
      form.source
      |> put_key_at(path, relation_key, image.id)
      |> put_asset_in_data(path, field, image)

    updated_entry =
      entry_with_relation(entry || struct(schema), updated_changeset, field_full_path, &drawer_image(&1, image))

    # Subscribe parent live view to changes to this image
    Phoenix.PubSub.subscribe(Brando.pubsub(), Images.image_topic(image.id))

    target_field_name =
      Enum.join([singular | Enum.map(relation_full_path, &"[#{to_string(&1)}]")])

    socket
    |> assign(:entry, updated_entry)
    |> refresh_asset_in_preview(path, field, Map.get(updated_entry, field))
    |> put_form(to_form(updated_changeset, []))
    |> push_event("b:validate", %{target: target_field_name, value: image.id})
  end

  # Inputs the image pipeline actually derives its output from. The drawer's
  # other fields (title / credits / alt) are metadata — the sizes on disk do
  # not depend on them.
  @processing_inputs [:focal, :path, :formats, :config_target]

  # Requeue on what changed, not on `status !== :processed` alone, which is
  # wrong in both directions:
  #
  #   * it MISSES a focal-point change on an already-processed image — the
  #     drawer renders `FocalPoint` bound to this same form, so `:focal` arrives
  #     in these params, and without a re-queue every crop stays stale;
  #   * it FIRES on an unprocessed image even when the user only touched the alt
  #     text, and `queue_processing/4` deletes any matching job before inserting
  #     a new one, so closing the drawer twice while the first job is still
  #     running discards it and starts a second pass over the same files.
  defp requeue_processing?(%Changeset{changes: changes}, image) do
    if Enum.any?(@processing_inputs, &Map.has_key?(changes, &1)) do
      true
    else
      # Nothing processing-relevant changed. Still queue an unprocessed image —
      # the upload that created it may never have processed, and the drawer is
      # the only place the editor can recover that from — but not if a pass is
      # already in flight, or closing the drawer would restart it.
      image.status != :processed and not Images.Processing.processing_queued?(image)
    end
  end

  # `socket.assigns.schema` is the ENTRY schema. A nested video field — or a
  # block media ref — belongs to a different one, which the drawer carries on
  # `edit_video.schema`; the sibling upload trigger in `VideoDrawer.render/1` already
  # reads it that way. A hand-built `"video:<entry schema>:<field>"` would send
  # provider (Mux/Bunny/Cloudflare) uploads to the entry's config instead of the
  # field's, hiding the video from the originating picker and losing its
  # field-level configuration.
  #
  # The upload strategy + provider settings come from `get_config_for/1`;
  # `field` may be a block media ref (not a registered schema asset), so we
  # still don't look up `__asset_opts__` — that would crash for blocks.
  defp video_config_target(edit_video, entry_schema) do
    schema = Map.get(edit_video, :schema) || entry_schema

    # `nil` is an atom, so `serialize/1` accepts it as a field segment and emits
    # a trailing-colon target that resolves to nothing. Guard it here rather
    # than relying on the rescue.
    case Map.get(edit_video, :field) do
      field when field in [nil, ""] -> nil
      field -> Brando.Assets.ConfigTarget.serialize({"video", schema, field})
    end
  rescue
    # serialize/1 raises on a non-blueprint schema. A hard match here would take
    # the whole entry form down with it.
    ArgumentError -> nil
  end

  # No rescue here, deliberately. Provider clients raise on some configuration
  # failures, and an escaping exception would take the entry form process down
  # with every unsaved change in it. That is handled a layer down, for all three
  # call sites (this one, the picker and the transformer):
  # `Brando.Uploads.validate_provider_video_intake/2` rejects a missing
  # credential before dispatch, and `Videos.Uploader.initiate_upload/3`, which
  # documents itself as total, rescues unexpected provider exceptions. A second
  # rescue here would only make that guarantee look untrusted.
  defp initiate_provider_upload(video_config, config_target, filename, user, file_meta) do
    Brando.Videos.Uploader.initiate_upload(filename, user,
      config: video_config,
      config_target: config_target,
      file_meta: file_meta
    )
  end

  defp start_provider_video_upload(socket, config_target, %{
         filename: filename,
         size: size,
         mime_type: mime_type,
         request_ref: request_ref
       }) do
    edit_video = socket.assigns.edit_video
    user = socket.assigns.current_user

    case Brando.Videos.get_config_for(config_target) do
      {:ok, video_config} ->
        case initiate_provider_upload(video_config, config_target, filename, user, %{
               name: filename,
               size: size,
               type: mime_type
             }) do
          {:ok, %{upload_url: _url, video: _video} = result} ->
            provider_video_upload_ready(socket, edit_video, result, filename, request_ref)

          {:error, reason} ->
            Logger.error("Failed to get video upload URL: #{inspect(reason)}")
            error_message = extract_video_error_message(reason)

            # Push error event to JavaScript hook
            {:ok,
             push_event(socket, "video_upload_url_error", %{
               error: error_message,
               filename: filename,
               request_ref: request_ref
             })}
        end

      {:error, reason} ->
        Logger.error("Failed to get video config: #{inspect(reason)}")
        error_message = extract_video_error_message(reason)

        # Push error event to JavaScript hook
        {:ok,
         push_event(socket, "video_upload_url_error", %{
           error: error_message,
           filename: filename,
           request_ref: request_ref
         })}
    end
  end

  defp provider_video_upload_ready(socket, edit_video, %{video: video} = result, filename, request_ref) do
    # Subscribe to video updates
    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Videos.video_topic(video.id), link: true)

    # Update edit_video with the created video
    edit_video = Map.put(edit_video, :video, video)
    video_changeset = change(video)
    payload = ProviderVideoUpload.ready_payload(result, socket.assigns.current_user, filename, request_ref)

    # Push event to JavaScript hook with upload URL
    {:ok,
     socket
     |> remember_video_upload(request_ref, edit_video)
     |> assign(:edit_video, edit_video)
     |> assign(:video_changeset, video_changeset)
     |> push_event("video_upload_url_ready", payload)}
  end

  # The field a drawer's provider upload goes to once it completes, as the
  # drawer had it when the upload started: the editor may open another
  # field's drawer meanwhile (`image_editor_copy_of` does the same for the
  # image editor). With the video the field showed and the subform rows its
  # path runs through, which tell at delivery whether it is still the field.
  defp remember_video_upload(socket, request_ref, edit_video) do
    path = Map.get(edit_video, :path) || []
    changeset = socket.assigns.form.source

    rows = path_row_keys(changeset, path)
    relation_key = relation_field_key(edit_video.relation_field, edit_video.field)

    target = %{
      edit_video: Map.put(edit_video, :path, path),
      shown: shown_asset(changeset, path, rows, relation_key) || "none",
      rows: rows
    }

    assign(socket, :video_uploads, Map.put(socket.assigns[:video_uploads] || %{}, request_ref, target))
  end

  defp pop_video_upload(socket, request_ref) do
    {target, uploads} = Map.pop(socket.assigns[:video_uploads] || %{}, request_ref)
    {target, assign(socket, :video_uploads, uploads)}
  end

  # A completed upload the form has no record of (it mounted again since)
  # or whose row is gone (removed, or moved under a removed one) stays in
  # the library, and the editor is told. So does one for a locked field,
  # and one whose field shows another video by then, picked since.
  # A drawer in a row names the row by its key too (`row_key`): the video
  # goes to the row where it is now, as an upload manager's delivery does.
  defp deliver_uploaded_video(socket, nil, _video), do: video_left_in_library(socket)

  defp deliver_uploaded_video(socket, %{edit_video: %{row_key: row_key, path: path} = edit_video} = target, video)
       when is_binary(row_key) do
    case keyed_row_path(socket, path, row_key) do
      {:ok, path} ->
        deliver_uploaded_video(socket, %{target | edit_video: %{edit_video | row_key: nil, path: path}}, video)

      :gone ->
        video_left_in_library(socket)
    end
  end

  defp deliver_uploaded_video(socket, %{edit_video: %{path: path, field: field} = edit_video} = target, video) do
    changeset = socket.assigns.form.source
    relation_key = relation_field_key(edit_video.relation_field, field)
    rows = path_row_keys(changeset, path)
    shown = shown_asset(changeset, path, rows, relation_key)

    cond do
      edit_asset_locked?(socket, edit_video) ->
        socket

      not same_rows?(target.rows, rows) ->
        video_left_in_library(socket)

      not (Brando.Uploads.AssetIntent.current_selection?(target.shown, shown) or to_string(shown) == to_string(video.id)) ->
        socket

      true ->
        socket
        |> commit_entry_field_asset(field, path, relation_key, video)
        |> show_delivered_asset(:video, edit_video, video)
    end
  end

  # The drawer shows the asset if it is open on the field it was delivered to.
  # Its path and name tell the field: an upload's delivery names no schema.
  defp show_delivered_asset(socket, asset_type, edit_asset, asset) do
    open = socket.assigns[:"edit_#{asset_type}"]

    if Map.take(open, [:path, :field]) == Map.take(edit_asset, [:path, :field]) do
      socket
      |> assign(:"edit_#{asset_type}", Map.merge(open, %{:id => asset.id, asset_type => asset}))
      |> assign(:"#{asset_type}_changeset", change(asset))
      |> assign_drawer_recovery_state()
    else
      socket
    end
  end

  defp video_left_in_library(socket) do
    send(
      self(),
      {:toast, gettext("The video is in the library. The form could not add it to the field it was uploaded for.")}
    )

    socket
  end

  defp upload_row_gone(socket, %{asset_type: asset_type}) do
    if asset_type in [:image, :gallery], do: send_update(ImagePicker, id: "image-picker", refresh_images: true)
    BrandoAdmin.Toast.upload_row_gone(socket)
  end

  # The keys this save's new rows had, by the saved rows' keys: an upload
  # started in a new row still names its new key, and is delivered to the
  # saved row (`Hooks`, `:saved_row_keys`). A list whose saved rows are not
  # the changeset's, one for one in order, gives none, so the upload is
  # told its row is gone rather than placed by position. A block's table
  # rows come from the block's own form (`Block`, `"replace_form"`): the
  # save's blocks are built from the edit session, without the rows' keys.
  # An embedded row is told by the id reserved for it, wherever the context
  # has put it.
  #
  # The form keeps them too: an upload that finished while the save ran is
  # already waiting in the LiveView's mailbox, ahead of the message to
  # `Hooks`, and is delivered naming the new key (`saved_row_key/2`).
  defp remember_saved_rows(socket, %{changeset: changeset, prepared: prepared}, entry) do
    changeset = %{changeset | changes: Map.drop(changeset.changes, EntryRows.fields(socket))}
    keys = changeset |> saved_row_keys(entry) |> Map.new() |> Map.merge(EntryRows.saved_keys(socket, prepared))
    if keys != %{}, do: send(self(), {:saved_row_keys, keys})
    assign(socket, :saved_row_keys, Map.merge(socket.assigns[:saved_row_keys] || %{}, keys))
  end

  defp saved_row_key(socket, key), do: Map.get(socket.assigns[:saved_row_keys] || %{}, key, key)

  defp saved_row_keys(%Changeset{changes: changes}, %{} = saved),
    do: Enum.flat_map(changes, fn {field, change} -> saved_row_keys(change, Map.get(saved, field)) end)

  defp saved_row_keys([%Changeset{} | _] = rows, saved) when is_list(saved) do
    rows
    |> Enum.reject(&(&1.action in [:replace, :delete]))
    |> SubformHelpers.saved_pairs(saved)
    |> Enum.flat_map(fn {row, saved} -> SubformHelpers.saved_row_key(row, saved) ++ saved_row_keys(row, saved) end)
  end

  defp saved_row_keys(_change, _saved), do: []

  # `path` with the index the row `key` names has now in its list, counted
  # as the form shows the rows (`SubformHelpers.row_key/1`); the rows above
  # it in the path are taken by index. :gone when the form shows no such
  # row, or shows it marked for deletion: every row is given a key when it
  # is added (`SubformHelpers.new_row/1`), so a row without one is another
  # row. A path through no list is as it is.
  # An embedded row is found by any of its names, also one a colleague's
  # save gave it.
  defp keyed_row_path(socket, path, key) do
    with :other <- EntryRows.row_path(socket, path, key) do
      if Enum.any?(path, &is_integer/1), do: keyed_path(socket.assigns.form.source, path, key), else: {:ok, path}
    end
  end

  defp keyed_path(data, [field, index | rest], key) when is_atom(field) and is_integer(index) do
    rows = path_child(data, field)

    cond do
      not is_list(rows) ->
        :gone

      Enum.any?(rest, &is_integer/1) ->
        with row when not is_nil(row) <- form_row_at(rows, index),
             {:ok, rest} <- keyed_path(row, rest, key),
             do: {:ok, [field, index | rest]},
             else: (_ -> :gone)

      true ->
        case keyed_index(rows, key) do
          nil -> :gone
          index -> {:ok, [field, index | rest]}
        end
    end
  end

  defp keyed_path(data, [field | rest], key) when is_atom(field) do
    case path_child(data, field) do
      %{} = row when not is_struct(row, Ecto.Association.NotLoaded) ->
        with {:ok, rest} <- keyed_path(row, rest, key), do: {:ok, [field | rest]}

      _ ->
        :gone
    end
  end

  defp keyed_path(_data, path, _key), do: {:ok, path}

  defp keyed_index(rows, key) do
    shown = rows |> shown_rows() |> Enum.map(&elem(&1, 0))
    index = Enum.find_index(shown, &(SubformHelpers.row_key(&1) == key))
    if index && not marked_for_deletion?(Enum.at(shown, index)), do: index
  end

  # The asset id a field shows, unless its row is gone
  defp shown_asset(changeset, path, rows, relation_key),
    do: if(:gone in rows, do: nil, else: get_shown(changeset, path ++ [relation_key]))

  # The subform rows a form path runs through, a one-to-one's included, as
  # `{key, rows in its list}` (`SubformHelpers.row_key/1`, rows counted as
  # the form shows them); `:gone` for a row the form doesn't show, or one
  # marked for deletion.
  defp path_row_keys(data, [key, index | rest]) when is_atom(key) and is_integer(index) do
    with rows when is_list(rows) <- path_child(data, key),
         row when not is_nil(row) <- form_row_at(rows, index),
         false <- marked_for_deletion?(row) do
      [{SubformHelpers.row_key(row), length(shown_rows(rows))} | path_row_keys(row, rest)]
    else
      _ -> [:gone]
    end
  end

  defp path_row_keys(data, [key | rest]) when is_atom(key) do
    case path_child(data, key) do
      %Changeset{action: :replace} ->
        [:gone]

      %{} = row when not is_struct(row, Ecto.Association.NotLoaded) ->
        [{SubformHelpers.row_key(row), 1} | path_row_keys(row, rest)]

      _ ->
        [:gone]
    end
  end

  defp path_row_keys(_data, _path), do: []

  defp marked_for_deletion?(%Changeset{action: action}), do: action in [:delete, :ignore]
  defp marked_for_deletion?(_row), do: false

  # Whether a path runs through the rows it did (`path_row_keys/2`). A saved
  # row keeps its key. A new row's (`_key`) is gone once the form is rebuilt
  # from its changeset (`apply_changes/1`), so a new row is the one at its
  # index while its list has as many rows.
  defp same_rows?([recorded | recorded_rest], [current | current_rest]),
    do: same_row?({recorded, current}) and same_rows?(recorded_rest, current_rest)

  defp same_rows?([], []), do: true
  defp same_rows?(_recorded, _current), do: false

  defp same_row?({{"id-" <> _ = key, _}, {key, _}}), do: true
  defp same_row?({{"id-" <> _, _}, _current}), do: false
  defp same_row?({{key, count}, {current, count}}), do: current in [key, nil]
  defp same_row?(_rows), do: false

  defp path_child(%Changeset{changes: changes, data: data}, key), do: Map.get(changes, key, Map.get(data, key))
  defp path_child(%{} = data, key), do: Map.get(data, key)
  defp path_child(_data, _key), do: nil

  defp relation_field_key(%{field: relation_key}, _field) when not is_nil(relation_key),
    do: relation_key

  defp relation_field_key(_relation_field, field) when is_atom(field) do
    candidate = "#{field}_id"

    try do
      String.to_existing_atom(candidate)
    rescue
      ArgumentError -> field
    end
  end

  defp relation_field_key(_relation_field, field), do: field

  # The fields each drawer lets you type into. The drawer's own edit form is
  # `:if={@image_changeset}`-gated, so on reconnect it exists in neither the old
  # nor the new DOM when LiveView's recovery diff runs, and LiveView only
  # recovers forms it can see. The always-rendered recovery form below carries
  # these values instead.
  @image_drawer_fields [:title, :credits, :alt]
  @video_drawer_fields [
    :source_url,
    :type,
    :title,
    :caption,
    :aspect_ratio,
    :autoplay,
    :muted,
    :controls,
    :loop,
    :preload,
    :quality
  ]
  @file_drawer_fields [:title]

  # What a drawer's save takes: the fields it lets you type into, and an
  # image's focal point. The rest of the record (an image's path and sizes, a
  # file's name) is the upload's and processing's, and the crop editor writes
  # to the file at an image's path.
  defp drawer_params(params, "image"),
    do: Map.take(params, ["focal" | Enum.map(@image_drawer_fields, &to_string/1)])

  defp drawer_params(params, "file"), do: Map.take(params, Enum.map(@file_drawer_fields, &to_string/1))

  # The largest id a bigint primary key holds; a larger one fails to encode.
  @max_id 9_223_372_036_854_775_807

  # The drawer the recovery form names, read from browser params: an id, a
  # blueprint schema, one of its asset fields of the drawer's type, and the
  # path to that schema's struct in this form. Anything else is not restored:
  # the restored drawer commits a pick as `<field>_id` at that path.
  # A locked field's drawer is recovered on the asset the field holds only:
  # its save would put another one in the form and the preview
  defp recovered_asset_locked?(socket, path, field, resource_id) do
    locked_field?(socket, path, field) and
      get_field(socket.assigns.form.source, relation_field_key(nil, field)) != resource_id
  end

  defp with_drawer_target(socket, params, restore) do
    with id when is_binary(id) <- params["resource_id"],
         {resource_id, ""} when resource_id in 1..@max_id//1 <- Integer.parse(id),
         schema when is_binary(schema) <- params["schema"],
         {:ok, %{name: field, type: type}} <- Brando.Assets.ConfigTarget.blueprint_asset(schema, params["field"]),
         true <- Atom.to_string(type) == params["type"],
         {:ok, schema} <- Brando.Assets.ConfigTarget.schema_module(schema),
         {:ok, path} <- decode_recovery_path(params["path"]),
         %^schema{} <- form_struct_at(socket.assigns[:form], path),
         false <- recovered_asset_locked?(socket, path, field, resource_id) do
      target = %{
        id: resource_id,
        path: path,
        field: field,
        relation_field: nil,
        schema: schema,
        form_id: params["form_id"]
      }

      restore.(socket, target, params)
    else
      _ ->
        Logger.debug("Form (#{socket.assigns.id}) ignored drawer recovery params it could not read: #{inspect(params)}")
        {:noreply, socket}
    end
  end

  defp restore_image_drawer(socket, target, params) do
    case Images.get_image(target.id) do
      {:ok, image} ->
        edit_image = Map.put(target, :image, image)

        {:noreply,
         socket
         |> assign(:edit_image, edit_image)
         |> assign(:editing_image?, true)
         |> assign(:image_changeset, replay_drawer_changes(image, params, @image_drawer_fields))
         |> assign_drawer_recovery_state()
         |> push_event("b:show_drawer", %{drawer_id: "image-drawer"})}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  defp restore_video_drawer(socket, target, params) do
    case Brando.Videos.get_video(%{matches: %{id: target.id}, preload: [:thumbnail, :file]}) do
      {:ok, video} ->
        edit_video = Map.put(target, :video, video)

        {:noreply,
         socket
         |> assign(:edit_video, edit_video)
         |> assign(:editing_video?, true)
         |> assign(:video_changeset, replay_drawer_changes(video, params, @video_drawer_fields))
         |> assign_drawer_recovery_state()
         |> push_event("b:show_drawer", %{drawer_id: "video-drawer"})}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  defp restore_file_drawer(socket, target, params) do
    case Brando.Files.get_file(target.id) do
      {:ok, file} ->
        edit_file = Map.put(target, :file, file)

        {:noreply,
         socket
         |> assign(:edit_file, edit_file)
         |> assign(:editing_file?, true)
         |> assign(:file_changeset, replay_drawer_changes(file, params, @file_drawer_fields))
         |> assign_drawer_recovery_state()
         |> push_event("b:show_drawer", %{drawer_id: "file-drawer"})}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  defp drawer_fields("image"), do: @image_drawer_fields
  defp drawer_fields("video"), do: @video_drawer_fields
  defp drawer_fields("file"), do: @file_drawer_fields
  defp drawer_fields(_type), do: []

  # Replay the drawer edits that were in flight when the process died, on top of
  # the freshly loaded resource. `cast/3` rather than `change/2` on purpose: the
  # values arrive as strings from a hidden input, and `type` on a video is an
  # enum that `change/2` would happily store unconverted.
  defp replay_drawer_changes(resource, params, allowed_fields) do
    case decode_drawer_changes(params["changes"]) do
      changes when map_size(changes) == 0 -> Changeset.change(resource)
      changes -> Changeset.cast(resource, changes, allowed_fields)
    end
  end

  defp decode_drawer_changes(json) when is_binary(json) and json != "" do
    case Jason.decode(json) do
      {:ok, %{} = changes} -> changes
      _ -> %{}
    end
  end

  defp decode_drawer_changes(_json), do: %{}

  defp assign_drawer_recovery_state(socket) do
    {type, resource_id, field, path, schema, changeset} = editing_drawer(socket.assigns)

    socket
    |> assign(:editing_drawer_type, type)
    |> assign(:editing_resource_id, resource_id)
    |> assign(:editing_field, field && to_string(field))
    |> assign(:editing_path, path || [])
    |> assign(:editing_schema, schema && to_string(schema))
    |> assign(:editing_drawer_changes, encode_drawer_changes(type, changeset))
  end

  defp editing_drawer(assigns) do
    %{
      editing_image?: editing_image?,
      editing_video?: editing_video?,
      editing_file?: editing_file?,
      edit_image: edit_image,
      edit_video: edit_video,
      edit_file: edit_file
    } = assigns

    cond do
      editing_image? and edit_image[:id] ->
        {"image", edit_image.id, edit_image[:field], edit_image[:path], edit_image[:schema], assigns[:image_changeset]}

      editing_video? and edit_video[:id] ->
        {"video", edit_video.id, edit_video[:field], edit_video[:path], edit_video[:schema], assigns[:video_changeset]}

      editing_file? and edit_file[:id] ->
        {"file", edit_file.id, edit_file[:field], edit_file[:path], edit_file[:schema], assigns[:file_changeset]}

      true ->
        {nil, nil, nil, [], nil, nil}
    end
  end

  # Only what the user actually changed, and only the fields the drawer edits —
  # everything else in a drawer changeset either is not JSON-encodable or is
  # not something the drawer can edit. An empty map is the common case and encodes to "{}".
  defp encode_drawer_changes(type, %Changeset{changes: changes}) do
    changes
    |> Map.take(drawer_fields(type))
    |> Jason.encode!()
  end

  defp encode_drawer_changes(_type, _changeset), do: "{}"

  defp decode_recovery_path(path_json) when is_binary(path_json) do
    case Jason.decode(path_json) do
      {:ok, list} when is_list(list) -> map_ok(list, &recovery_path_segment/1)
      _ -> {:ok, []}
    end
  end

  defp decode_recovery_path(_), do: {:ok, []}

  # The struct a path names in the form: the entry, a one-to-one subform's
  # struct, or a subform row.
  defp form_struct_at(%Phoenix.HTML.Form{source: %Changeset{} = changeset}, path), do: struct_at(changeset, path)
  defp form_struct_at(_form, _path), do: nil

  # Rows are counted as `inputs_for` counts them (`form_row_at/2`).
  defp struct_at(%Changeset{action: :replace}, _path), do: nil
  defp struct_at(%Changeset{data: data}, []), do: data
  defp struct_at(data, []), do: data

  defp struct_at(%Changeset{changes: changes, data: data}, [key | rest]) when is_atom(key),
    do: struct_at(Map.get(changes, key, Map.get(data, key)), rest)

  defp struct_at(%{} = data, [key | rest]) when is_atom(key), do: struct_at(Map.get(data, key), rest)

  defp struct_at(rows, [index | rest]) when is_list(rows) and is_integer(index),
    do: rows |> form_row_at(index) |> struct_at(rest)

  defp struct_at(_data, _path), do: nil

  # The rows `inputs_for` shows, each with its index in the relation's own
  # list: it leaves out a row being replaced and keeps one marked for deletion.
  defp shown_rows(rows), do: rows |> Enum.with_index() |> Enum.reject(&match?({%Changeset{action: :replace}, _}, &1))

  # The row at a form index.
  defp form_row_at(rows, index) do
    case Enum.at(shown_rows(rows), index) do
      {row, _raw} -> row
      nil -> nil
    end
  end

  # A path as the form names it, rows counted as `struct_at/2` counts them,
  # as `EctoNestedChangeset` reads it: its indexes count the relation's own
  # list, where a row being replaced still is (first). `:error` when the
  # form shows no such row (a path older than the rows).
  defp nested_path(%Changeset{changes: changes, data: data}, [key, index | rest])
       when is_atom(key) and is_integer(index) do
    case Map.get(changes, key, Map.get(data, key)) do
      rows when is_list(rows) ->
        shown = rows |> shown_rows() |> Enum.at(index)

        with {row, raw} <- shown || :error,
             {:ok, rest} <- nested_path(row, rest),
             do: {:ok, [key, raw | rest]}

      _ ->
        :error
    end
  end

  defp nested_path(%Changeset{changes: changes, data: data}, [key | rest]) when is_atom(key) do
    with {:ok, rest} <- nested_path(Map.get(changes, key, Map.get(data, key)), rest), do: {:ok, [key | rest]}
  end

  defp nested_path(_data, path), do: {:ok, path}

  # What the form shows at a path (`EctoNestedChangeset.get_at/2` on the row
  # the form shows there).
  defp get_shown(changeset, path) do
    case nested_path(changeset, path) do
      {:ok, path} -> EctoNestedChangeset.get_at(changeset, path)
      :error -> nil
    end
  end

  # A value at a path as the form names it. EctoNestedChangeset writes a
  # relation back with `put_assoc`, which raises for a row being replaced
  # still in its changes (a row the editor removed), so a row there is
  # changed in place. A path to a row the form no longer shows changes nothing.
  # The form shows a param before a saved value, so the key loses the param
  # the browser sent for it: a value set back to the saved one would show it.
  defp put_key_at(changeset, [], key, value),
    do: %{Changeset.put_change(changeset, key, value) | params: drop_param(changeset.params, key)}

  defp put_key_at(%Changeset{changes: changes} = changeset, [field, index | rest] = path, key, value)
       when is_atom(field) and is_integer(index) and is_list(:erlang.map_get(field, changes)) do
    case nested_path(changeset, path) do
      {:ok, [^field, raw | _]} ->
        rows = List.update_at(changes[field], raw, &put_key_at(Changeset.change(&1), rest, key, value))
        %{changeset | changes: %{changes | field => rows}}

      :error ->
        changeset
    end
  end

  # A one-to-one subform with no row yet: the form shows an empty one, and
  # a value starts it. Clearing the key leaves it unstarted.
  defp put_key_at(%Changeset{changes: changes, data: data} = changeset, [field], key, value)
       when is_atom(field) and not is_map_key(changes, field) and is_nil(:erlang.map_get(field, data)) do
    if is_nil(value), do: changeset, else: Changeset.put_change(changeset, field, %{key => value})
  end

  defp put_key_at(changeset, path, key, value) do
    case nested_path(changeset, path) do
      {:ok, path} -> EctoNestedChangeset.update_at(changeset, path ++ [key], fn _ -> value end)
      :error -> changeset
    end
  end

  # A field name, or the index of a subform row (`[:clients, 0]`).
  defp recovery_path_segment(index) when is_integer(index) and index >= 0, do: {:ok, index}
  defp recovery_path_segment(name), do: existing_atom(name)

  defp existing_atom(name) when is_binary(name), do: safe_to_existing_atom(name)
  defp existing_atom(_name), do: :error

  defp map_ok(values, fun) do
    Enum.reduce_while(Enum.reverse(values), {:ok, []}, fn value, {:ok, mapped} ->
      case fun.(value) do
        {:ok, result} -> {:cont, {:ok, [result | mapped]}}
        _ -> {:halt, :error}
      end
    end)
  end

  # An image field's editor: its copy is made for the field, so it takes the
  # field's sizes, and the editor shows the field's cuts, whichever field the
  # image was uploaded for. A field with no image config of its own (not a
  # Blueprint image asset) keeps the image's.
  defp field_image_editor_payload(socket, %{field: field} = edit_image, image) when not is_nil(field) do
    schema = Map.get(edit_image, :schema) || socket.assigns.schema

    case Brando.Assets.ConfigTarget.blueprint_asset(inspect(schema), to_string(field)) do
      {:ok, %{type: :image}} ->
        config_target = Brando.Assets.ConfigTarget.serialize({"image", schema, field})
        %{image_editor_payload(image) | config_target: config_target, crop_groups: build_crop_groups_for(config_target)}

      _ ->
        image_editor_payload(image)
    end
  end

  defp field_image_editor_payload(_socket, _edit_image, image), do: image_editor_payload(image)

  defp image_editor_payload(image) do
    crop_groups =
      case Images.get_config_for(image) do
        {:ok, config} -> build_crop_groups(config.sizes)
        _ -> []
      end

    focal = Images.Focal.of(image)

    %{
      image_id: image.id,
      image_src: Brando.Images.URL.editor_url(image),
      image_width: image.width,
      image_height: image.height,
      focal_x: focal.x,
      focal_y: focal.y,
      focal_mode: Images.Focal.mode(focal),
      crop_groups: crop_groups,
      config_target: image.config_target
    }
  end

  @doc """
  Build crop groups from image config sizes.

  Groups crop sizes by their aspect ratio and returns a list of maps
  with `ratio`, `label`, and `size_keys` for the image editor.
  """
  def build_crop_groups(nil), do: []

  def build_crop_groups(sizes) when is_map(sizes) do
    sizes
    |> Enum.filter(fn {key, cfg} ->
      is_map(cfg) and cfg["crop"] == true and to_string(key) != "thumb"
    end)
    |> Enum.map(fn {key, cfg} ->
      {w, h} = Images.Operations.Sizing.get_crop_dimensions_from_cfg(cfg)
      ratio = w / h
      %{key: to_string(key), width: w, height: h, ratio: ratio}
    end)
    |> Enum.group_by(fn s -> Float.round(s.ratio, 4) end)
    |> Enum.map(fn {ratio, group_sizes} ->
      {num, den} = rationalize(ratio)

      %{
        ratio: ratio,
        label: "#{num}:#{den}",
        size_keys: Enum.map(group_sizes, & &1.key)
      }
    end)
  end

  def build_crop_groups(_), do: []

  @doc """
  Build crop groups from the resolved config of an image or a config target.

  Convenience over `build_crop_groups/1` for call sites that hold an image
  struct or a target rather than a size config.
  """
  def build_crop_groups_for(image_or_target) do
    case Images.get_config_for(image_or_target) do
      {:ok, config} -> build_crop_groups(config.sizes)
      _ -> []
    end
  end

  defp rationalize(ratio) when is_float(ratio) do
    # Try common ratios first
    common_ratios = [
      {1.0, {1, 1}},
      {4 / 3, {4, 3}},
      {3 / 2, {3, 2}},
      {16 / 9, {16, 9}},
      {21 / 9, {21, 9}},
      {3 / 4, {3, 4}},
      {2 / 3, {2, 3}},
      {9 / 16, {9, 16}},
      {5 / 4, {5, 4}},
      {4 / 5, {4, 5}}
    ]

    Enum.find_value(common_ratios, fn {r, label} ->
      if abs(ratio - r) < 0.01, do: label
    end) ||
      approximate_ratio(ratio)
  end

  defp approximate_ratio(ratio) do
    # Find closest integer ratio within reasonable bounds
    best =
      for den <- 1..20, reduce: {round(ratio), 1} do
        {best_num, best_den} ->
          num = round(ratio * den)

          if abs(num / den - ratio) < abs(best_num / best_den - ratio),
            do: {num, den},
            else: {best_num, best_den}
      end

    best
  end

  # "Save and create new" needs somewhere to go: singletons such as the
  # identity have no create route.
  defp can_create_new?(schema) do
    BrandoAdmin.Authorization.allowed?(:create, schema) and is_binary(schema.__admin_route__(:create, []))
  rescue
    UndefinedFunctionError -> false
    FunctionClauseError -> false
    ArgumentError -> false
  end

  # A new entry of a translatable schema takes the content language chosen in
  # the sidebar. Where the form has no language field of its own, say which.
  attr :entry_id, :any, required: true
  attr :schema, :atom, required: true
  attr :form_blueprint, :any, required: true
  attr :current_user, :map, required: true

  defp creating_language(assigns) do
    assigns = assign(assigns, :language, creating_language_label(assigns))

    ~H"""
    <p :if={@language} class="form-creating-language">
      {gettext("Creating in %{language}", language: @language)}
    </p>
    """
  end

  defp creating_language_label(%{entry_id: nil, schema: schema, form_blueprint: blueprint, current_user: user}) do
    languages = Brando.Languages.languages()

    if schema.has_trait(Brando.Trait.Translatable) and length(languages) > 1 and
         not language_input?(blueprint) do
      code = user.config.content_language
      language_text(languages, code)
    end
  end

  defp creating_language_label(_assigns), do: nil

  defp language_text(languages, code) do
    Enum.find_value(languages, code, fn language ->
      if to_string(language[:value]) == to_string(code), do: language[:text]
    end)
  end

  defp language_input?(%{tabs: tabs}), do: Enum.any?(tabs, &has_language_input?/1)
  defp language_input?(_blueprint), do: false

  defp has_language_input?(%{fields: fields}), do: Enum.any?(fields, &has_language_input?/1)
  defp has_language_input?(%{name: :language}), do: true
  defp has_language_input?(_field), do: false

  # `rest` is the path *below* the singular, so it has to be read out of
  # `entry_params`, not out of the top-level params map — `params` is
  # `%{"page" => %{"title" => …}}`, so `get_in(params, ["title"])` is
  # always nil. Every block rendering `{{ entry.title }}` therefore blanked
  # its entry variables the moment you typed in that field, and stayed
  # blank until reload. Invisible until a fixture had a module that reads
  # the entry — see `/bench-entry-consumers`.
  #
  # The two representations differ on purpose: `path` walks the entry
  # *struct* (list indices as `Access.at/1`), `rest` walks the params
  # *map* (list indices as "0" keys).
  defp send_target_to_blocks(%{assigns: %{has_blocks?: true, schema: schema}} = socket, entry_params, rest)
       when rest != ["__force_change"] do
    case entry_access_path(schema, rest) do
      {:ok, path} -> send_updated_entry_field_to_blocks(socket, path, param_at(entry_params, rest), hd(rest))
      :error -> socket
    end
  end

  defp send_target_to_blocks(socket, _entry_params, _rest), do: socket

  defp validate(params, socket, recovery?) do
    # This is also the recovery event for the main form, and it is what
    # rebuilds the entry from the recovered params — see
    # `maybe_finish_live_preview_recovery/1`.
    socket = socket |> assign(:form_recovered?, true) |> Translation.put_acknowledged(params)
    schema = socket.assigns.schema
    entry = socket.assigns.entry
    singular = socket.assigns.singular

    drawn = socket.assigns[:rows]
    socket = take_validated_rows(socket, params, recovery?)
    previous = socket.assigns.form.source
    # Relations the browser sent as it showed them before another editor's
    # save; the form keeps its own, so an input in one names nothing.
    stale = if recovery?, do: [], else: stale_relations(socket, params)
    target = target_field(socket, singular, params["_target"])
    target = if target in stale, do: nil, else: target

    # Rows added or removed since the browser last drew them (`PendingRows`).
    # Recovery is the browser's own rows, so nothing is pending after it.
    {entry_params, listed_rows} = submitted_rows(socket, Map.get(params, singular), recovery?)

    listed_rows = Map.drop(listed_rows, stale)
    entry_or_default = entry || struct(schema)

    offline = if recovery?, do: offline_inputs(params)
    identity = SharedText.identity(params)
    purpose = {:validate, params, offline, identity}

    {changeset, echoed, snapshot} =
      cast_entry_edit(socket, entry_or_default, entry_params, target, stale, superuser?(socket), purpose)

    changeset = Map.put(changeset, :action, :validate)

    edit = %{
      previous: previous,
      echoed: echoed,
      target: target,
      params: params,
      entry_params: entry_params,
      identity: identity
    }

    {changeset, socket, offline} = settle_edit(recovery?, socket, changeset, edit)
    revealed = SharedText.accept(snapshot, changeset, edit)

    changeset =
      if revealed == [], do: changeset, else: cast_remote(socket, changeset, revealed, build_asset_fk_map(schema))

    socket =
      assign(
        socket,
        :pending_rows,
        if(recovery?, do: %{}, else: PendingRows.settle(pending_rows(socket), listed_rows, changeset))
      )

    # The recomputed form is assigned before the `_target` branch, and that
    # placement is load-bearing. Form *recovery* pushes this same event with a
    # `_target` naming the first non-hidden input in the form — which here is
    # the `image_editor_upload` file input a few lines into the markup, not an
    # entry field (LiveView's `pushFormRecovery` in `view.ts`, and
    # `decode_merge_target/1` in `channel.ex`). Assigning inside the
    # `[^singular | rest]` branch meant every recovered value was recomputed and
    # then dropped, so a reconnect silently restored nothing.
    row_control? = row_control?(socket, params["_target"])
    delivery = validation_delivery(target, recovery?, row_control?)
    socket = socket |> put_form(to_form(changeset, []), delivery) |> broadcast_dirty_fields() |> Drafts.dirty()
    socket = follow_changed_rows(socket, drawn)
    socket = if recovery?, do: share_recovered(socket, offline, entry_params), else: socket
    # A row removed (its button sends no blur) ships at the click, as an add does
    socket = if row_control?, do: ship_all_field_changes(socket), else: socket

    validated_target(socket, Map.get(params, "_target"), singular, entry_params)
  end

  # The blocks and preview follow an embedded list as a whole: the event has
  # the browser's rows, which are not the form's.
  defp follow_changed_rows(socket, drawn) do
    case EntryRows.redrawn(socket, drawn) do
      [] ->
        socket

      fields ->
        socket |> send_remote_fields_to_blocks(socket.assigns.form.source, fields) |> preview_changed_fields(fields)
    end
  end

  # A language change refreshes selects from the form they just took.
  # Recovery and row controls need the new DOM with the response too.
  defp validation_delivery(target, recovery?, row_control?) do
    if recovery? or row_control? or target == :language, do: :now, else: :edit
  end

  defp row_list_target?(socket, [name | _]), do: Enum.any?(EntryRows.fields(socket), &(Atom.to_string(&1) == name))
  defp row_list_target?(_, _), do: false

  defp validated_target(socket, [singular | rest], singular, entry_params) do
    unless row_list_target?(socket, rest), do: send_target_to_blocks(socket, entry_params, rest)

    if rest == ["language"] do
      request_select_options_update(socket)
    end

    if rest != ["__force_change"], do: FrontendEditor.field_changed(socket)

    socket
    |> maybe_invalidate_live_preview_assign(rest, :string_path)
    |> maybe_rerender_live_preview_for(rest)
    |> Preview.queue(:live_preview_update, 0)
    |> maybe_finish_live_preview_recovery()
    |> then(&{:noreply, &1})
  end

  # Anything else — a target outside the entry, or none at all. This clause
  # keeps a missing `_target` from raising `CaseClauseError` and taking the
  # form LiveView down with every unsaved edit in it.
  defp validated_target(socket, _target, _singular, _entry_params),
    do: {:noreply, maybe_finish_live_preview_recovery(socket)}
end

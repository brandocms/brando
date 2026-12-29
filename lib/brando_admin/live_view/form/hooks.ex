defmodule BrandoAdmin.LiveView.Form.Hooks do
  @moduledoc """
  Runtime hooks for the public `BrandoAdmin.LiveView.Form` entry point.
  """
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView
  import Phoenix.Component
  use Gettext, backend: Brando.Gettext

  alias Brando.AgentPresence
  alias Brando.Authorization.Engine
  alias Brando.Content.Proposals.Pending
  alias Brando.Tenant.Topic
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Phoenix.PubSub

  def on_mount({:setup, schema}, %{"entry_id" => entry_id}, _session, socket) do
    if connected?(socket) do
      socket =
        socket
        |> assign(:socket_connected, true)
        |> BrandoAdmin.Hooks.set_admin_locale()
        |> assign_action(:update)
        |> assign_schema(schema)
        |> assign_entry_id(entry_id)
        |> assign_title()
        |> assign_language_entry()
        |> assign(:mutation_listeners, %{})
        |> attach_translate_with_ai()

      subscribe_entry_topics(socket.assigns.schema, entry_id)

      {:cont, assign(socket, :current_focused_block_uid, nil)}
    else
      # The dead render gets a title too, so the tab isn't "Admin" first, and
      # the form as a skeleton for the layout to show until LiveView connects
      # and the entry has loaded (a reload, a link from elsewhere).
      socket = if socket.assigns[:current_user], do: BrandoAdmin.Hooks.set_admin_locale(socket), else: socket

      {:cont,
       socket
       |> assign(:socket_connected, false)
       |> assign(:page_title, Brando.Blueprint.get_singular(schema))
       |> assign(:entry_skeleton, entry_skeleton(schema))}
    end
  end

  def on_mount({:setup, schema}, _params, _session, socket) do
    if connected?(socket) do
      socket =
        socket
        |> assign(:socket_connected, true)
        |> BrandoAdmin.Hooks.set_admin_locale()
        |> assign_action(:create)
        |> assign_schema(schema)
        |> assign_entry_id(nil)
        |> assign_title()
        |> assign(:mutation_listeners, %{})
        |> assign(:current_focused_block_uid, nil)
        # create + save-and-continue push_patches to the update route without
        # remounting — arm entry-scoped collaboration (entry_id + presence/
        # sync topics) when the patched params first carry an entry_id, or
        # block sync/presence stay silently disarmed until a full reload
        |> attach_hook(:b_form_arm_entry, :handle_params, &maybe_arm_entry_scope/3)
        |> attach_translate_with_ai()

      {:cont, socket}
    else
      {:cont,
       socket
       |> assign(:socket_connected, false)
       |> assign(
         :page_title,
         gettext("New %{singular}", singular: String.downcase(Brando.Blueprint.get_singular(schema)))
       )}
    end
  end

  # One tab per user edits an entry (`BrandoAdmin.LiveView.Form.Tabs`). The
  # frontend editor is a view of its own and takes no part.
  def on_mount({:hooks_tabs, schema}, _params, _session, socket) do
    if connected?(socket) and not frontend?(socket) do
      {:cont,
       socket
       |> Tabs.connect()
       |> Tabs.arm(schema, socket.assigns[:entry_id])
       |> attach_hook(:b_form_tabs, :handle_info, &Tabs.handle_info/2)
       |> attach_hook(:b_form_tab_events, :handle_event, &Tabs.handle_event/3)}
    else
      {:cont, socket}
    end
  end

  def on_mount({:hooks_images, _schema}, _params, _session, socket) do
    {:cont,
     socket
     |> assign(:pending_block_image_updates, %{})
     |> attach_hook(:b_form_images, :handle_info, &handle_image_message/2)}
  end

  # Every editor's fields, refs and vars follow the assets they show in
  # processing, whoever uploaded them.
  def on_mount({:hooks_processing_watch, _schema}, _params, _session, socket) do
    {:cont, BrandoAdmin.LiveView.Form.ProcessingWatch.attach(socket)}
  end

  def on_mount({:hooks_asset_delivery, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_asset_delivery, :handle_info, &handle_asset_delivery_info/2)}
  end

  def on_mount({:hooks_videos, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_videos, :handle_info, &handle_hooks_video_info/2)}
  end

  def on_mount({:hooks_video_events, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_video_events, :handle_event, &handle_hooks_video_event/3)}
  end

  def on_mount({:hooks_port_exits, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_port_exits, :handle_info, &handle_hooks_port_exits/2)}
  end

  def on_mount({:hooks_toast, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_toast, :handle_info, &handle_hooks_toast_info/2)}
  end

  def on_mount({:hooks_progress_popup, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_progress_popup,
       :handle_info,
       &handle_hooks_progress_popup_info/2
     )}
  end

  def on_mount({:hooks_alert, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_alert, :handle_info, &handle_hooks_alert_info/2)}
  end

  # In place of `BrandoAdmin.Hooks.handle_content_language/2`, which would
  # take the message first.
  def on_mount({:hooks_content_language, _schema}, _params, _session, socket) do
    {:cont,
     socket
     |> detach_hook(:content_language, :handle_info)
     |> attach_hook(
       :b_form_content_language,
       :handle_info,
       &handle_hooks_content_language_info/2
     )}
  end

  def on_mount({:hooks_dirty_fields, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_dirty_fields,
       :handle_info,
       &handle_hooks_dirty_fields_info/2
     )}
  end

  def on_mount({:hooks_active_field, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_active_field,
       :handle_info,
       &handle_hooks_active_field_info/2
     )}
  end

  def on_mount({:hooks_agents, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_agents, :handle_info, &handle_agents/2)}
  end

  def on_mount({:hooks_block_presence, _schema}, _params, _session, socket) do
    {:cont,
     socket
     |> attach_hook(
       :b_form_block_presence,
       :handle_info,
       &handle_hooks_block_presence_info/2
     )
     |> attach_hook(
       :b_form_block_focused,
       :handle_event,
       &handle_hooks_block_focused_event/3
     )}
  end

  def on_mount({:hooks_block_sync, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_block_sync,
       :handle_info,
       &handle_hooks_block_sync_info/2
     )}
  end

  def on_mount({:hooks_modules, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_modules,
       :handle_info,
       &handle_hooks_modules_info/2
     )}
  end

  def on_mount({:hooks_live_preview, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_live_preview, :handle_info, &handle_hooks_live_preview_info/2)}
  end

  def on_mount({:hooks_mutation_listener, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_mutation_listener,
       :handle_info,
       &handle_hooks_mutation_listener_info/2
     )}
  end

  def on_mount({:hooks_mutations, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_mutations,
       :handle_info,
       &handle_hooks_mutations_info/2
     )}
  end

  def on_mount({:hooks_focus, _schema}, _params, _session, socket) do
    {:cont,
     attach_hook(
       socket,
       :b_form_focus,
       :handle_event,
       &handle_hooks_focus_event/3
     )}
  end

  def on_mount({:hooks_notes, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_notes, :handle_info, &handle_hooks_notes_info/2)}
  end

  def on_mount({:hooks_tiptap_link, _schema}, _params, _session, socket) do
    {:cont, attach_hook(socket, :b_form_tiptap_link, :handle_info, &handle_hooks_tiptap_link_info/2)}
  end

  defp maybe_arm_entry_scope(%{"entry_id" => entry_id}, _uri, %{assigns: %{entry_id: nil}} = socket) do
    subscribe_entry_topics(socket.assigns.schema, entry_id)

    {:cont,
     socket
     |> assign_action(:update)
     |> assign_entry_id(entry_id)
     |> assign_title()
     |> assign_language_entry()
     |> then(&if(frontend?(&1), do: &1, else: Tabs.arm(&1, &1.assigns.schema, entry_id)))}
  end

  defp maybe_arm_entry_scope(_params, _uri, socket), do: {:cont, socket}

  # The listing's "Create and translate" opens the new translation with
  # `?translate=ai`: its form starts Translate with AI once it holds the
  # pending version (`Form.TranslationFill`). The parameter is taken off the
  # URL, so a reload does not start another run. The form exists after the
  # first render, which comes before this message.
  defp attach_translate_with_ai(socket) do
    socket
    |> attach_hook(:b_form_translate_with_ai, :handle_params, &maybe_translate_with_ai/3)
    |> attach_hook(:b_form_translate_with_ai, :handle_info, &handle_translate_with_ai_info/2)
  end

  defp maybe_translate_with_ai(%{"translate" => "ai"}, uri, socket) do
    send(self(), {:brando_translate_with_ai, URI.parse(uri).path})
    {:cont, socket}
  end

  defp maybe_translate_with_ai(_params, _uri, socket), do: {:cont, socket}

  defp handle_translate_with_ai_info({:brando_translate_with_ai, path}, socket) do
    singular = socket.assigns.schema.__naming__().singular
    send_update(BrandoAdmin.Components.Form, id: "#{singular}_form", event: "translate_with_ai_on_open")
    {:halt, push_patch(socket, to: path, replace: true)}
  end

  defp handle_translate_with_ai_info(_message, socket), do: {:cont, socket}

  defp frontend?(socket), do: match?(%{frontend: true}, socket.assigns[:presence_meta])

  defp subscribe_entry_topics(schema, entry_id) do
    Enum.each(
      ~w(dirty_fields active_field block_presence field_sync notes),
      &PubSub.subscribe(Brando.pubsub(), Topic.entry(&1, schema, entry_id))
    )
  end

  # Catch-all for focus events from portal forms (multi-select create modals, etc)
  defp handle_hooks_focus_event("focus", _, socket), do: {:halt, socket}
  defp handle_hooks_focus_event(_, _, socket), do: {:cont, socket}

  # Image workers broadcast a job's field path as the job stored it, as
  # strings. A worker's node may not have loaded the schema the path names
  # yet, as an interactive release just after it starts; this node shows the
  # form, so it has the atoms.
  defp handle_image_message({image, [:image, _status] = event, path}, socket) when is_list(path),
    do: handle_hooks_image_info({image, event, Brando.Utils.existing_atom_path(path)}, socket)

  defp handle_image_message(message, socket), do: handle_hooks_image_info(message, socket)

  defp handle_hooks_image_info({image, [:image, :processing], path}, socket) do
    case String.split(image.config_target, ":") do
      ["image", image_schema_binary, field_name] ->
        field_atom = String.to_existing_atom(field_name)
        schema = socket.assigns.schema
        image_schema = Brando.Utils.existing_module(image_schema_binary)

        full_path =
          if image_schema == schema do
            [field_atom]
          else
            path
          end

        singular = schema.__naming__().singular
        target_id = "#{singular}_form"

        image = Map.put(image, :status, :unprocessed)

        route_image_update(socket, singular, target_id, full_path, image, :cont)

      ["gallery", _schema, field_name] ->
        update_gallery_image(socket, field_name, image)

      _ ->
        pending = Map.get(socket.assigns, :pending_block_image_updates, %{})

        if Map.has_key?(pending, image.id) do
          {:halt, socket}
        else
          {:cont, socket}
        end
    end
  end

  defp handle_hooks_image_info({image, [:image, :updated], path}, socket) do
    maybe_unsubscribe_from_image(image)
    send_update(BrandoAdmin.Components.ImagePicker, id: "image-picker", refresh_images: true)

    case String.split(image.config_target, ":") do
      ["image", image_schema_binary, field_name] ->
        field_atom = String.to_existing_atom(field_name)
        schema = socket.assigns.schema
        image_schema = Brando.Utils.existing_module(image_schema_binary)

        full_path =
          if image_schema != schema do
            path
          else
            [field_atom]
          end

        singular = schema.__naming__().singular
        target_id = "#{singular}_form"

        send_update(BrandoAdmin.Components.Form,
          id: target_id,
          action: :image_processed,
          image_id: image.id
        )

        route_image_update(socket, singular, target_id, full_path, image, :deliver_pending)

      ["gallery", _schema, field_name] ->
        update_gallery_image(socket, field_name, image)

      _ ->
        deliver_pending_image(socket, image)
    end
  end

  # ImageProcessor's final attempt failed. Nothing more will arrive on this
  # topic, so drop the subscription; `{:cont, socket}` because this hook has no
  # UI to update for it.
  #
  # "Final" is guaranteed by the producer, not assumed here:
  # `ImageProcessor.handle_processing_error/4` broadcasts `:error` only when
  # `job.attempt >= job.max_attempts`, so an intermediate attempt that later
  # succeeds never reaches this clause.
  defp handle_hooks_image_info({%Brando.Images.Image{id: id}, [:image, :error], _path}, socket) do
    PubSub.unsubscribe(Brando.pubsub(), Brando.Images.image_topic(id))
    {:cont, socket}
  end

  defp handle_hooks_image_info({:register_pending_block_image, image_id, {module, id}}, socket) do
    {:halt, update(socket, :pending_block_image_updates, &Map.put(&1, image_id, {module, id}))}
  end

  defp handle_hooks_image_info({:register_pending_block_image, _image_id, invalid_target}, socket) do
    require Logger
    Logger.warning("Ignoring register_pending_block_image with non-stable target: #{inspect(invalid_target)}")
    {:halt, socket}
  end

  defp handle_hooks_image_info(_, socket), do: {:cont, socket}

  # Route transformer image updates to the Transformer component
  defp route_image_update(socket, singular, target_id, full_path, image, on_invalid_path) do
    case full_path do
      [:transformer, relation_key | _] ->
        update_transformer_image(socket, singular, relation_key, image)

      _ ->
        # Only send update_entry_relation if the path is a valid struct field path.
        if valid_struct_path?(full_path) do
          send_update(BrandoAdmin.Components.Form,
            id: target_id,
            event: "update_entry_relation",
            updated_relation: image,
            path: full_path,
            force_validation: true
          )

          {:halt, socket}
        else
          invalid_path_image_update(on_invalid_path, socket, image)
        end
    end
  end

  defp invalid_path_image_update(:cont, socket, _image), do: {:cont, socket}

  # A manager upload carries no struct path — its destination lives
  # in the pending registry instead.
  defp invalid_path_image_update(:deliver_pending, socket, image), do: deliver_pending_image(socket, image)

  # Currently unreachable: no producer emits a path headed by
  # `:transformer`. `field_full_path` comes from `queue_processing/4`,
  # whose callers pass either the default `[]` (crop.ex and several
  # form.ex paths), `edit_image.path ++ [field]` (and `edit_image.path` is
  # only ever set by `Input.Image`, which a transformer never renders; it
  # draws its own `asset_picker` because "a transformer item deliberately
  # has none"), or the UploadManager's `image_field_path(target)`, which
  # returns a path only for `"kind" => "entry_field"` while the transformer
  # enqueues `"transformer_image"`. Transformer image cards are updated
  # through `pending_block_image_updates` instead, not through here.
  #
  # Kept for a future producer. The Transformer component is registered
  # under the HTML form id (`<singular>`), not the Form component id
  # (`<singular>_form`), so the id is built from that.
  defp update_transformer_image(socket, singular, relation_key, image) do
    relation_atom = String.to_existing_atom(relation_key)
    transformer_id = "#{singular}-transformer-#{relation_atom}"

    send_update(BrandoAdmin.Components.Form.Transformer,
      id: transformer_id,
      event: "image_updated",
      image: image
    )

    {:halt, socket}
  end

  defp update_gallery_image(socket, field_name, image) do
    singular = socket.assigns.schema.__naming__().singular

    send_update(BrandoAdmin.Components.Form.Input.Gallery,
      id: "#{singular}_#{field_name}",
      action: :update_image,
      updated_image: image,
      force_validation: true
    )

    {:halt, socket}
  end

  # Every form-side subscribe to `Brando.Images.image_topic/1` sits immediately before a
  # processing round is queued (the form's upload, focal re-crop and block
  # re-crop paths, and `deliver_asset/3` on upload completion). So the
  # subscription is dropped once that round finishes, and a later round started
  # here re-subscribes before queueing; otherwise subscriptions pile up for the
  # life of the form, one per uploaded or re-cropped image. The sticky
  # `UploadManager` does the same.
  #
  # This scopes the form's interest to rounds IT starts. A round started
  # elsewhere (another admin re-cropping, a re-process from the image list)
  # does not reach this form through this topic; a form that must follow an
  # image it did not touch needs a change here. The focal re-crop path subscribes and only
  # conditionally requeues, so it can leave a subscription with no round
  # pending; whichever round completes next drops it.
  #
  # It must be `:processed`, not merely `[:image, :updated]` — `ImageUploader`
  # broadcasts `:updated` for the freshly uploaded, still-UNPROCESSED image, and
  # unsubscribing there would drop the notification the form is waiting for.
  defp maybe_unsubscribe_from_image(%{id: id, status: :processed}) do
    PubSub.unsubscribe(Brando.pubsub(), Brando.Images.image_topic(id))
  end

  defp maybe_unsubscribe_from_image(_image), do: :ok

  # Check if this is a pending block image update (e.g. block upload or "save as
  # new copy" from a block). Uses stable {module, id} tuples.
  defp deliver_pending_image(socket, image) do
    pending = Map.get(socket.assigns, :pending_block_image_updates, %{})

    case Map.fetch(pending, image.id) do
      :error ->
        {:cont, socket}

      {:ok, {module, id}} ->
        send_update(module, id: id, event: "image_processed", image: image)

        # An image row is broadcast as :updated before its sizes exist, so
        # consuming the registration on that first update throws away the one
        # that matters and leaves the card stuck on "Processing" forever.
        if image.status == :processed do
          {:halt, assign(socket, :pending_block_image_updates, Map.delete(pending, image.id))}
        else
          {:halt, socket}
        end

      {:ok, unexpected_target} ->
        require Logger

        Logger.warning("Dropping pending block image update with unexpected target: #{inspect(unexpected_target)}")

        {:halt, assign(socket, :pending_block_image_updates, Map.delete(pending, image.id))}
    end
  end

  # Asset delivery from the sticky UploadManager. See "Delivery and the
  # orphan-safe contract" in `.claude/skills/brando-uploads/architecture.md`.
  # Orphan-safe: the asset is already persisted when this fires; if the target
  # component is gone, send_update logs a miss and nothing else happens.
  # An upload finishing in a tab that edits no more (another of the editor's
  # tabs took over) is in the library, and goes nowhere in the entry.
  defp handle_asset_delivery_info({:asset_ready, _target, asset}, %{assigns: %{tab_access: %{mode: mode}}} = socket)
       when mode != :editing do
    require Logger
    Logger.info("==> asset_ready: this tab edits no more; asset ##{asset.id} remains in the library")

    send(self(), {:toast, upload_elsewhere_message()})
    {:halt, socket}
  end

  # The keys of the rows a save gave an id (`Form`, `announce_saved_rows`).
  defp handle_asset_delivery_info({:saved_row_keys, keys}, socket),
    do: {:halt, assign(socket, :saved_row_keys, Map.merge(socket.assigns[:saved_row_keys] || %{}, keys))}

  defp handle_asset_delivery_info({:asset_ready, target, asset}, socket) do
    target = saved_row(target, socket)

    # Gallery additions must land ONE PER RENDER CYCLE — parallel uploads
    # deliver in quick succession and LiveView batches the resulting
    # send_updates, making the block process multiple adds against the same
    # initial state, and adds get lost. Queue them with a small spacing.
    if target["kind"] in [
         "block_ref_gallery",
         "entry_field_gallery",
         "block_var_gallery",
         "entry_var_gallery",
         "resource_gallery"
       ] do
      queue = socket.assigns[:gallery_delivery_queue] || []

      if queue == [] do
        Process.send_after(self(), :deliver_next_gallery_asset, 25)
      end

      {:halt, assign(socket, :gallery_delivery_queue, queue ++ [{target, asset}])}
    else
      safe_deliver_asset(target, asset, socket)
      {:halt, socket}
    end
  end

  # Gallery additions queued before another tab took over editing.
  defp handle_asset_delivery_info(:deliver_next_gallery_asset, %{assigns: %{tab_access: %{mode: mode}}} = socket)
       when mode != :editing do
    if socket.assigns[:gallery_delivery_queue] not in [nil, []], do: send(self(), {:toast, upload_elsewhere_message()})
    {:halt, assign(socket, :gallery_delivery_queue, [])}
  end

  defp handle_asset_delivery_info(:deliver_next_gallery_asset, socket) do
    case socket.assigns[:gallery_delivery_queue] || [] do
      [] ->
        {:halt, socket}

      [{target, asset} | rest] ->
        safe_deliver_asset(target, asset, socket)

        if rest != [] do
          Process.send_after(self(), :deliver_next_gallery_asset, 25)
        end

        {:halt, assign(socket, :gallery_delivery_queue, rest)}
    end
  end

  defp handle_asset_delivery_info(_, socket), do: {:cont, socket}

  # An upload started in a new row names the key the row had then; a save
  # since has given the row an id, which the form names it by now.
  defp saved_row(%{"row_key" => "new-" <> _ = key} = target, socket),
    do: %{target | "row_key" => Map.get(socket.assigns[:saved_row_keys] || %{}, key, key)}

  defp saved_row(target, _socket), do: target

  defp upload_elsewhere_message,
    do: gettext("The upload finished in a tab that is no longer editing. It is in the library, not in the entry.")

  defp safe_deliver_asset(target, asset, socket) do
    deliver_asset(target, asset, socket)
  rescue
    error ->
      require Logger

      Logger.error(
        "==> asset_ready: delivery failed for target #{inspect(target)}: #{Exception.message(error)} — " <>
          "asset ##{asset.id} remains in the library"
      )
  end

  defguardp is_var_asset(asset)
            when is_struct(asset, Brando.Images.Image) or is_struct(asset, Brando.Files.File) or
                   is_struct(asset, Brando.Videos.Video)

  # A variable in a block's table row: the target names the block and the
  # row's key, and the block delivers it to the row where it is now
  # (`Block`, `"table_row_upload"`).
  defp deliver_asset(%{"kind" => kind, "component_id" => block_id, "row_key" => row_key} = target, asset, _socket)
       when kind in ["block_var", "entry_var", "block_var_gallery", "entry_var_gallery"] and
              is_binary(block_id) and is_binary(row_key) and is_var_asset(asset) do
    send_update(BrandoAdmin.Components.Form.Block, id: block_id, event: "table_row_upload", target: target, asset: asset)
  end

  # Scalar vars hold image/file/video FKs — classify by struct (the target's
  # "asset_type" string can lie for e.g. self-hosted video), and refuse
  # anything else rather than writing a foreign id into file_id.
  defp deliver_asset(%{"kind" => kind, "component_id" => component_id} = target, asset, _socket)
       when kind in ["block_var", "entry_var", "block_var_gallery", "entry_var_gallery"] and
              is_binary(component_id) and is_var_asset(asset) do
    asset_type = var_asset_type(asset)
    asset = refresh_processed_image(asset)

    if asset_type == :image do
      PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(asset.id))
    end

    send_update(BrandoAdmin.Components.Form.Input.RenderVar,
      id: component_id,
      event: "upload_complete",
      expected_asset_id: target["expected_asset_id"],
      asset_type: asset_type,
      asset: asset
    )

    if asset_type == :image && asset.status != :processed do
      send(self(), {:register_pending_block_image, asset.id, {BrandoAdmin.Components.Form.Input.RenderVar, component_id}})
      maybe_forward_already_processed(asset, BrandoAdmin.Components.Form.Input.RenderVar, component_id)
    end
  end

  # Attach the uploaded image immediately, then refresh its preview after
  # processing without replacing a newer selection in the ref.
  defp deliver_asset(
         %{"kind" => "block_ref_picture", "component_id" => component_id} = target,
         %Brando.Images.Image{} = image,
         _socket
       )
       when is_binary(component_id) do
    send_update(BrandoAdmin.Components.Form.Input.Blocks.PictureBlock,
      id: component_id,
      event: "image_uploaded",
      image: image,
      expected_asset_id: target["expected_asset_id"]
    )

    PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(image.id))

    send(
      self(),
      {:register_pending_block_image, image.id, {BrandoAdmin.Components.Form.Input.Blocks.PictureBlock, component_id}}
    )

    maybe_forward_already_processed(image, BrandoAdmin.Components.Form.Input.Blocks.PictureBlock, component_id)
  end

  defp deliver_asset(
         %{"kind" => "block_ref_file", "component_id" => component_id} = target,
         %Brando.Files.File{} = file,
         _socket
       )
       when is_binary(component_id) do
    send_update(BrandoAdmin.Components.Form.Input.Blocks.FileBlock,
      id: component_id,
      event: "live_upload_complete",
      expected_asset_id: target["expected_asset_id"],
      file: file
    )
  end

  defp deliver_asset(
         %{"kind" => "block_ref_video", "component_id" => component_id} = target,
         %Brando.Videos.Video{} = video,
         _socket
       )
       when is_binary(component_id) do
    send_update(BrandoAdmin.Components.Form.Input.Blocks.VideoBlock,
      id: component_id,
      event: "select_video",
      expected_asset_id: target["expected_asset_id"],
      video_id: video.id
    )
  end

  # An upload from the image picker is already in the library; the open
  # picker only has to list it. It lists processed images, and processing
  # usually finishes after delivery, so follow the image: its `:updated`
  # broadcast refreshes the picker (`handle_hooks_image_info/2`). Subscribed
  # before this refresh, so an image processed in between is still listed.
  defp deliver_asset(%{"kind" => "image_picker", "component_id" => component_id}, %Brando.Images.Image{} = image, _socket)
       when is_binary(component_id) do
    PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(image.id))
    send_update(BrandoAdmin.Components.ImagePicker, id: component_id, refresh_images: true)
  end

  # The picker hands the video to the target of the opening it was uploaded
  # in (`ref`), not to the one it is open for now.
  defp deliver_asset(
         %{"kind" => "video_picker", "component_id" => component_id} = target,
         %Brando.Videos.Video{} = video,
         _socket
       )
       when is_binary(component_id) do
    send_update(BrandoAdmin.Components.VideoPicker,
      id: component_id,
      event: "upload_complete",
      asset: video,
      ref: target["ref"],
      expected_asset_id: target["expected_asset_id"]
    )
  end

  defp deliver_asset(
         %{"kind" => "transformer_video", "component_id" => component_id} = target,
         %Brando.Videos.Video{} = video,
         _socket
       )
       when is_binary(component_id) do
    send_update(BrandoAdmin.Components.Form.Transformer,
      id: component_id,
      event: "upload_complete",
      asset: video,
      ref: Map.get(target, "ref")
    )
  end

  # The transformer takes the image id immediately — the card renders its
  # placeholder while processing — and the `Brando.Images.image_topic/1` machinery swaps in
  # the processed struct when the sizes are done.
  defp deliver_asset(
         %{"kind" => "transformer_image", "component_id" => component_id} = target,
         %Brando.Images.Image{} = image,
         _socket
       )
       when is_binary(component_id) do
    PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(image.id))

    send_update(BrandoAdmin.Components.Form.Transformer,
      id: component_id,
      event: "upload_complete",
      asset: image,
      ref: Map.get(target, "ref")
    )

    # Subscribing is only half of it — the processed struct still needs somewhere
    # to go, or the card sits on "Processing" forever with no thumbnail.
    send(
      self(),
      {:register_pending_block_image, image.id, {BrandoAdmin.Components.Form.Transformer, component_id}}
    )

    # And subscribing plus registering is still only two thirds of it. Both only
    # catch a broadcast that has yet to happen: a local libvips run over a JPEG
    # finishes in well under a second, so `:processed` is regularly broadcast
    # before this LiveView even handles `:asset_ready`. The registration is then
    # stranded in `pending_block_image_updates` with nothing left to consume it,
    # and the card sits on "Processing" for the life of the form — which is the
    # exact failure the comment above says the registration prevents.
    maybe_forward_already_processed(image, BrandoAdmin.Components.Form.Transformer, component_id)
  end

  # Gallery refs add the image_id immediately (placeholder renders while
  # processing), then the pending registration swaps in the processed struct.
  defp deliver_asset(
         %{"kind" => "block_ref_gallery", "component_id" => component_id},
         %Brando.Images.Image{} = image,
         _socket
       )
       when is_binary(component_id) do
    PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(image.id))

    send_update(BrandoAdmin.Components.Form.Input.Blocks.GalleryBlock,
      id: component_id,
      event: "live_upload_complete",
      image_id: image.id
    )

    send(
      self(),
      {:register_pending_block_image, image.id, {BrandoAdmin.Components.Form.Input.Blocks.GalleryBlock, component_id}}
    )

    maybe_forward_already_processed(image, BrandoAdmin.Components.Form.Input.Blocks.GalleryBlock, component_id)
  end

  defp deliver_asset(
         %{"kind" => "block_ref_gallery", "component_id" => component_id},
         %Brando.Videos.Video{} = video,
         _socket
       )
       when is_binary(component_id) do
    send_update(BrandoAdmin.Components.Form.Input.Blocks.GalleryBlock,
      id: component_id,
      event: "video_created_from_url",
      video_data: %{id: video.id}
    )
  end

  # Entry schema fields — route to the Form component, which updates
  # the entry changeset at the field's (possibly nested) path.
  defp deliver_asset(%{"kind" => "entry_field", "field" => field} = target, asset, socket)
       when is_binary(field) and
              (is_struct(asset, Brando.Files.File) or is_struct(asset, Brando.Images.Image) or
                 is_struct(asset, Brando.Videos.Video)) do
    singular = socket.assigns.schema.__naming__().singular

    asset_type =
      case asset do
        %Brando.Images.Image{} -> :image
        %Brando.Videos.Video{} -> :video
        _ -> :file
      end

    # processed-image updates ride the existing `Brando.Images.image_topic/1` machinery
    # (config_target "image:Schema:field" routes image_processed +
    # update_entry_relation back to the form)
    if asset_type == :image do
      PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(asset.id))
    end

    # Inline-Oban / fast-queue race (same recovery block refs get via
    # maybe_forward_already_processed): processing may complete before this
    # delivery runs, and the broadcast fired before we subscribed — refetch so
    # the processed struct lands in the changeset, not the :unprocessed one.
    asset = refresh_processed_image(asset)

    path = target_path(target)

    send_update(BrandoAdmin.Components.Form,
      id: "#{singular}_form",
      event: "entry_field_upload_complete",
      asset_type: asset_type,
      expected_asset_id: target["expected_asset_id"],
      field: String.to_existing_atom(field),
      path: path,
      row_key: target["row_key"],
      asset: asset
    )
  end

  defp deliver_asset(
         %{"kind" => "entry_field_gallery", "field" => field} = target,
         %Brando.Images.Image{} = image,
         socket
       )
       when is_binary(field) do
    singular = socket.assigns.schema.__naming__().singular

    PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(image.id))

    send_update(BrandoAdmin.Components.Form,
      id: "#{singular}_form",
      event: "entry_field_upload_complete",
      asset_type: :gallery,
      field: String.to_existing_atom(field),
      path: target_path(target),
      row_key: target["row_key"],
      component_id: target["component_id"],
      config_target: target["config_target"],
      asset: refresh_processed_image(image)
    )
  end

  defp deliver_asset(
         %{"kind" => "entry_field_gallery", "field" => field} = target,
         %Brando.Videos.Video{} = video,
         socket
       )
       when is_binary(field) do
    singular = socket.assigns.schema.__naming__().singular

    send_update(BrandoAdmin.Components.Form,
      id: "#{singular}_form",
      event: "entry_field_upload_complete",
      asset_type: :gallery_video,
      field: String.to_existing_atom(field),
      path: target_path(target),
      row_key: target["row_key"],
      component_id: target["component_id"],
      config_target: target["config_target"],
      asset: video
    )
  end

  defp deliver_asset(%{"kind" => "resource_gallery", "component_id" => component_id}, asset, _socket)
       when is_struct(asset, Brando.Images.Image) or is_struct(asset, Brando.Videos.Video) do
    module = BrandoAdmin.Components.Form.Input.GalleryObjects
    send_update(module, id: component_id, event: "upload_complete", asset: refresh_processed_image(asset))

    if is_struct(asset, Brando.Images.Image) do
      PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(asset.id))
      send(self(), {:register_pending_block_image, asset.id, {module, component_id}})
      maybe_forward_already_processed(asset, module, component_id)
    end
  end

  defp deliver_asset(target, asset, _socket) do
    require Logger

    Logger.debug(
      "==> asset_ready: no deliverable target (#{inspect(target)}) — asset ##{asset.id} remains in the library"
    )
  end

  defp var_asset_type(%Brando.Images.Image{}), do: :image
  defp var_asset_type(%Brando.Files.File{}), do: :file
  defp var_asset_type(%Brando.Videos.Video{}), do: :video

  defp target_path(target) do
    (target["path"] || [])
    |> Enum.map(fn
      segment when is_integer(segment) -> segment
      segment when is_binary(segment) -> String.to_existing_atom(segment)
    end)
  end

  # Processing can finish before this LV handles :asset_ready (Oban
  # testing: :inline runs it synchronously in the manager; a fast queue can
  # win the race in prod too) — the [:image, :updated] broadcast is then
  # already gone. Re-read the image and forward image_processed directly if
  # it is already done.
  defp refresh_processed_image(%Brando.Images.Image{} = image) do
    case Brando.Images.get_image(image.id) do
      {:ok, fresh} -> fresh
      _ -> image
    end
  end

  defp refresh_processed_image(asset), do: asset

  defp maybe_forward_already_processed(image, module, component_id) do
    case Brando.Images.get_image(image.id) do
      {:ok, %{status: :processed} = processed_image} ->
        send_update(module, id: component_id, event: "image_processed", image: processed_image)

      _ ->
        :ok
    end
  end

  @doc """
  Transformer component ids on `schema`'s form that own a `related_schema`.

  Extracted from the webhook routing below so it can be tested without mounting
  a LiveView — both halves of it have been wrong in production:

    * `__relations__` is `Brando.Blueprint.Relations.__relations__/1`, taking the
      module. It is NOT a function on the blueprint, so `schema.__relations__()`
      raises `UndefinedFunctionError` and takes the form down.

    * the id is keyed off the HTML form id (`<singular>`), not the Form
      *component* id (`<singular>_form`). `fieldset/field.ex` renders the
      component as `"\#{@form.id}-transformer-\#{@input.name}"`, so the `_form`
      variant silently addressed a component that does not exist — no crash, no
      log, just a card that never updates.

  Only the webhook path reaches this, which is why neither surfaced until a Mux
  callback arrived: a site with no tunnel in development never runs it.
  """
  @spec transformer_ids_for(module(), module()) :: [String.t()]
  def transformer_ids_for(schema, related_schema) do
    singular = schema.__naming__().singular

    for rel <- Brando.Blueprint.Relations.__relations__(schema),
        rel.type == :has_many,
        get_in(rel.opts, [:module]) == related_schema do
      "#{singular}-transformer-#{rel.name}"
    end
  end

  # Video hooks - handle PubSub updates
  defp handle_hooks_video_info({video, [:video, :updated], path}, socket) do
    case String.split(video.config_target, ":") do
      ["video", video_schema_binary, field_name] ->
        field_atom = String.to_existing_atom(field_name)
        schema = socket.assigns.schema
        video_schema = Brando.Utils.existing_module(video_schema_binary)

        full_path =
          if video_schema != schema do
            path
          else
            [field_atom]
          end

        singular = schema.__naming__().singular
        target_id = "#{singular}_form"

        # Only send update_entry_relation if the path is a valid struct field path
        if valid_struct_path?(full_path) do
          send_update(BrandoAdmin.Components.Form,
            id: target_id,
            event: "update_entry_relation",
            updated_relation: video,
            path: full_path,
            force_validation: true
          )

          {:halt, socket}
        else
          {:cont, socket}
        end

      _ ->
        {:cont, socket}
    end
  end

  # 2-tuple video updates (from webhook PubSub, no path) — route to Transformer components
  defp handle_hooks_video_info({video, [:video, :updated]}, socket) do
    case String.split(video.config_target || "", ":") do
      ["video", video_schema_binary, _field_name] ->
        schema = socket.assigns.schema
        video_schema = Brando.Utils.existing_module(video_schema_binary)

        if video_schema != schema do
          # Video belongs to a relation module — route to all Transformer components.
          # Each component checks internally if it owns this video.
          send_transformer_video_updates(schema, video_schema, video)
          {:halt, socket}
        else
          {:cont, socket}
        end

      _ ->
        {:cont, socket}
    end
  end

  defp handle_hooks_video_info(_, socket), do: {:cont, socket}

  defp send_transformer_video_updates(schema, video_schema, video) do
    for transformer_id <- transformer_ids_for(schema, video_schema) do
      send_update(BrandoAdmin.Components.Form.Transformer,
        id: transformer_id,
        event: "video_updated",
        video: video
      )
    end
  end

  # Port exit hooks - catch normal exits from image processing ports (ImageMagick, etc.)
  defp handle_hooks_port_exits({:EXIT, _port, :normal}, socket), do: {:halt, socket}
  defp handle_hooks_port_exits(_, socket), do: {:cont, socket}

  # Video event hooks - handle generic video uploader events
  # These work with the supported direct provider strategies (Mux, Bunny, and Cloudflare).

  # Generic event for getting an upload URL. Keep the complete request intact:
  # its opaque ref is the response correlation key, while size/type feed the
  # server-side provider intake policy.
  defp handle_hooks_video_event("get_video_upload_url", params, socket) when is_map(params) do
    schema = socket.assigns.schema
    singular = schema.__naming__().singular
    form_id = "#{singular}_form"

    # Delegate to Form component - it will push event back to JS when ready
    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      action: :get_video_upload_url,
      upload_request: params
    )

    # Halt so the event doesn't propagate to LiveView-specific handlers
    {:halt, socket}
  end

  # A provider upload finishing in a tab that edits no more stays in the
  # library, as any upload does there (`handle_asset_delivery_info/2`).
  defp handle_hooks_video_event("video_upload_complete", _params, %{assigns: %{tab_access: %{mode: mode}}} = socket)
       when mode != :editing do
    send(self(), {:toast, upload_elsewhere_message()})
    {:halt, socket}
  end

  # Generic event for upload completion - works with any strategy
  defp handle_hooks_video_event("video_upload_complete", params, socket) when is_map(params) do
    schema = socket.assigns.schema
    singular = schema.__naming__().singular
    form_id = "#{singular}_form"

    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      action: :video_upload_complete,
      upload: params
    )

    {:halt, socket}
  end

  # Generic event for upload progress - works with any strategy
  defp handle_hooks_video_event("video_upload_progress", %{"video_id" => video_id, "percentage" => percentage}, socket) do
    schema = socket.assigns.schema
    singular = schema.__naming__().singular
    form_id = "#{singular}_form"

    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      action: :video_upload_progress,
      video_id: video_id,
      percentage: percentage
    )

    {:halt, socket}
  end

  # Provider failures (Mux/Bunny/Cloudflare hooks push this untargeted) — route to the
  # Form component; without a clause here the event falls through to a
  # LiveView with no handle_event and crashes the whole form view.
  defp handle_hooks_video_event("upload_error", %{"error" => error} = params, socket) do
    schema = socket.assigns.schema
    singular = schema.__naming__().singular
    form_id = "#{singular}_form"

    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      action: :video_upload_error,
      filename: params["filename"],
      error: error
    )

    {:halt, socket}
  end

  defp handle_hooks_video_event(_, _, socket), do: {:cont, socket}

  defp handle_hooks_alert_info({:alert, message}, %{assigns: %{current_user: current_user}} = socket) do
    BrandoAdmin.Alert.send_to(current_user, message)
    {:halt, socket}
  end

  defp handle_hooks_alert_info(_, socket), do: {:cont, socket}

  defp handle_hooks_toast_info({:toast, message}, %{assigns: %{current_user: current_user}} = socket) do
    BrandoAdmin.Toast.send_to(current_user, message)
    {:halt, socket}
  end

  defp handle_hooks_toast_info(_, socket), do: {:cont, socket}

  defp handle_hooks_progress_popup_info({:progress_popup, message}, %{assigns: %{current_user: current_user}} = socket) do
    BrandoAdmin.ProgressPopup.send_to(current_user, message)
    {:halt, socket}
  end

  defp handle_hooks_progress_popup_info(_, socket), do: {:cont, socket}

  defp handle_hooks_content_language_info(
         {:set_content_language, language},
         %{assigns: %{current_user: current_user}} = socket
       ) do
    updated_data = %{config: %{content_language: language}}

    {:ok, updated_current_user} =
      Brando.Users.update_user(
        current_user,
        updated_data,
        :system,
        show_notification: false
      )

    toast_message =
      gettext("Content language is now %{language}", language: String.upcase(language))

    send(self(), {:toast, toast_message})
    # send a message that the language has switched. we use this
    # for special views like identity_live and seo_live
    send(self(), {:content_language, language})

    {:halt, assign(socket, :current_user, updated_current_user)}
  end

  defp handle_hooks_content_language_info(_, socket), do: {:cont, socket}

  defp handle_hooks_dirty_fields_info({:dirty_fields, fields, user_id}, socket) do
    socket =
      if user_id == socket.assigns.current_user.id do
        Brando.presence().update_dirty_fields(socket.assigns.uri.path, user_id, fields)
        socket
      else
        BrandoAdmin.Hooks.push_dirty_fields(socket, user_id, fields)
      end

    {:halt, socket}
  end

  defp handle_hooks_dirty_fields_info(_, socket), do: {:cont, socket}

  # The field a tab is in; `field` is nil when it left the field, which
  # releases it. Locks are per tab: our own tab records its field in its
  # presence meta (for editors who join later), our other tabs are not shown
  # as locks to us, and another editor's tabs each lock their own field.
  defp handle_hooks_active_field_info({:active_field, field, user_id, tab}, socket) do
    socket =
      cond do
        tab == BrandoAdmin.Presence.tab() ->
          schedule_active_field_write(socket.assigns.uri.path, field)
          socket

        user_id == socket.assigns.current_user.id ->
          socket

        true ->
          push_event(socket, "b:set_active_field", %{user_id: user_id, field: field, tab: tab})
      end

    {:halt, socket}
  end

  defp handle_hooks_active_field_info({:brando_active_field_write, token, path, field}, socket) do
    with ^token <- Process.get(:brando_active_field_write),
         false <- Process.get(:brando_active_field_written, nil) == field do
      Brando.presence().update_active_field(path, socket.assigns.current_user.id, field)
      Process.put(:brando_active_field_written, field)
    end

    {:halt, socket}
  end

  defp handle_hooks_active_field_info(_, socket), do: {:cont, socket}

  # The presence meta only tells editors who join later which field this tab
  # is in; the others hear it at once from the broadcast. Each write costs a
  # presence diff (a join and a leave, and a user lookup in every editor's
  # process), so a blur followed by a focus within 300 ms writes once, and a
  # field the meta already has is not written again.
  #
  # The write goes to the page it was scheduled on; navigating away drops it
  # (`BrandoAdmin.Hooks.handle_params/3`).
  defp schedule_active_field_write(path, field) do
    token = make_ref()
    Process.put(:brando_active_field_write, token)
    Process.send_after(self(), {:brando_active_field_write, token, path, field}, active_field_write_ms())
  end

  # Brando's own tests write sooner (`:active_field_write_ms`), compiled in
  # only where `config :brando, :form_load_gate?, true`.
  if Application.compile_env(:brando, :form_load_gate?, false) do
    defp active_field_write_ms, do: Application.get_env(:brando, :active_field_write_ms, 300)
  else
    defp active_field_write_ms, do: 300
  end

  defp handle_agents({source, :changed}, socket) when source in [AgentPresence, Pending] do
    refresh_agents(socket.assigns.schema, source)
    {:halt, socket}
  end

  defp handle_agents(_, socket), do: {:cont, socket}

  defp refresh_agents(schema, source) do
    singular = schema.__naming__().singular
    send_update(BrandoAdmin.Components.Form.Agents, id: "#{singular}_form-agents", refresh: source)
  end

  # Field presence: the block and the field in it another editor is in, with
  # their name for the label ("Ingrid · Caption").
  defp handle_hooks_block_presence_info({:block_focus, %{uid: uid, user_id: user_id} = focus}, socket) do
    socket =
      if user_id == socket.assigns.current_user.id do
        socket
      else
        push_event(socket, "b:set_active_block", %{
          uid: uid,
          user_id: user_id,
          field: Map.get(focus, :field),
          label: Map.get(focus, :label),
          name: presence_name(socket, user_id)
        })
      end

    {:halt, socket}
  end

  defp handle_hooks_block_presence_info({:block_blur, %{uid: uid, user_id: user_id}}, socket) do
    socket =
      if user_id == socket.assigns.current_user.id do
        socket
      else
        push_event(socket, "b:clear_block_lock", %{uid: uid, user_id: user_id})
      end

    {:halt, socket}
  end

  defp handle_hooks_block_presence_info(_, socket), do: {:cont, socket}

  # The others see the block as in use: not by someone who sends them nothing,
  # as `Form.broadcast_active_field`. The event's check has just read the role the
  # view holds, and this carries no value, so it reads no other.
  defp may_send_presence?(%{assigns: %{schema: schema}}),
    do: BrandoAdmin.Authorization.allowed?(:update, schema)

  defp presence_name(socket, user_id) do
    case socket.assigns[:presences] do
      %{^user_id => %{name: name}} when is_binary(name) -> name
      _ -> nil
    end
  end

  # Block and field presence — fired by the Brando.Block JS hook on focusin
  # and pointerdown, with the field (its element id) and a label for it.
  defp handle_hooks_block_focused_event("block_focused", %{"uid" => uid} = params, socket) do
    entry_id = socket.assigns[:entry_id]
    current_user_id = socket.assigns.current_user.id
    old_uid = socket.assigns[:current_focused_block_uid]
    old_field = socket.assigns[:current_focused_block_field]
    field = string_or_nil(params["field"])
    label = string_or_nil(params["label"])

    if entry_id && old_uid && old_uid != uid do
      PubSub.broadcast(
        Brando.pubsub(),
        Topic.entry("block_presence", socket.assigns.schema, entry_id),
        {:block_blur, %{uid: old_uid, user_id: current_user_id}}
      )
    end

    if entry_id && may_send_presence?(socket) do
      PubSub.broadcast(
        Brando.pubsub(),
        Topic.entry("block_presence", socket.assigns.schema, entry_id),
        {:block_focus, %{uid: uid, field: field, label: label, user_id: current_user_id}}
      )
    end

    if {old_uid, old_field} != {uid, field},
      do: send_to_block_fields(socket, event: "local_focus", uid: uid, field: field)

    {:halt,
     socket
     |> assign(:current_focused_block_uid, uid)
     |> assign(:current_focused_block_field, field)
     |> assign(:current_focused_block_label, label)}
  end

  # Fired by the Block JS hook when focus settles after a focusout.
  # `still_inside` distinguishes moving between refs in the same block (keep
  # presence) from leaving the block entirely (presence blur, and the block
  # takes the other editors' changes it held back while it was in use).
  defp handle_hooks_block_focused_event("block_blurred", %{"uid" => uid} = params, socket) do
    if Map.get(params, "still_inside", false) or socket.assigns[:current_focused_block_uid] != uid do
      {:halt, socket}
    else
      {:halt, clear_block_focus(socket)}
    end
  end

  defp handle_hooks_block_focused_event(_, _, socket), do: {:cont, socket}

  defp string_or_nil(value) when is_binary(value) and value != "", do: String.slice(value, 0, 200)
  defp string_or_nil(_value), do: nil

  defp clear_block_focus(socket) do
    current_uid = socket.assigns[:current_focused_block_uid]
    entry_id = socket.assigns[:entry_id]

    if current_uid do
      # Always told: a block entered before a demotion has to be left.
      if entry_id do
        PubSub.broadcast(
          Brando.pubsub(),
          Topic.entry("block_presence", socket.assigns.schema, entry_id),
          {:block_blur, %{uid: current_uid, user_id: socket.assigns.current_user.id}}
        )
      end

      send_to_block_fields(socket, event: "local_focus", uid: nil, field: nil)
    end

    socket
    |> assign(:current_focused_block_uid, nil)
    |> assign(:current_focused_block_field, nil)
    |> assign(:current_focused_block_label, nil)
  end

  # An entry field took the focus, or a save started: no block is in use.
  defp handle_hooks_block_sync_info(:clear_block_focus, socket) do
    {:halt, clear_block_focus(socket)}
  end

  defp handle_hooks_block_sync_info({:collect_entry, id, [], tag}, socket) do
    send_update(BrandoAdmin.Components.Form, id: id, action: :collect_entry, tag: tag)
    {:halt, socket}
  end

  defp handle_hooks_block_sync_info({:collect_entry, id, fields, tag}, socket) do
    for field <- fields do
      send_update(BrandoAdmin.Components.Form.BlockField,
        id: "#{id}-blocks-#{field}",
        event: "fetch_root_blocks",
        tag: tag
      )
    end

    {:halt, socket}
  end

  # What a block's menu does, behind the changes that were on their way to its
  # block field (`Block.send_action/2`)
  defp handle_hooks_block_sync_info({:block_action, message}, socket) do
    send_update(BrandoAdmin.Components.Form.BlockField, message)
    {:halt, socket}
  end

  defp handle_hooks_block_sync_info({:edit_text, pid, message}, socket) do
    if schema = socket.assigns[:schema] do
      send_update(BrandoAdmin.Components.Form,
        id: "#{schema.__naming__().singular}_form",
        event: "edit_text",
        pid: pid,
        message: message
      )
    end

    {:halt, socket}
  end

  # The entry's edit session (`Brando.EditSession`) broadcast an op or a
  # rebase for one block field, or rejected one of ours. The field's
  # BlockField applies it to its replica.
  defp handle_hooks_block_sync_info({:edit_session, field, message}, socket) do
    send_to_block_field(socket, field, event: "edit_session", message: message)
    {:halt, socket}
  end

  # The edit session's pending version moved (`Brando.EditSession.take_version/3`):
  # the Form decides whether it still holds what the block fields do.
  defp handle_hooks_block_sync_info({:edit_session_version, %{version: version, origin: origin}}, socket) do
    if schema = socket.assigns[:schema] do
      send_update(BrandoAdmin.Components.Form,
        id: "#{schema.__naming__().singular}_form",
        event: "session_version",
        version: version,
        origin: origin
      )
    end

    {:halt, socket}
  end

  # The session a BlockField replicates died (BlockField put the monitor).
  # The BlockField joins a new one; then the Form tells it the pending
  # version it holds.
  defp handle_hooks_block_sync_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    case Process.delete({:brando_edit_session_monitor, ref}) do
      nil ->
        case Process.delete({BrandoAdmin.Components.Form.SharedText, :monitor, ref}) do
          nil ->
            {:cont, socket}

          id ->
            send_update(BrandoAdmin.Components.Form, id: id, event: "text_session_down")
            {:halt, socket}
        end

      component_id ->
        send_update(BrandoAdmin.Components.Form.BlockField, id: component_id, event: "edit_session_down")

        if schema = socket.assigns[:schema],
          do:
            send_update(BrandoAdmin.Components.Form,
              id: "#{schema.__naming__().singular}_form",
              event: "edit_session_rejoined"
            )

        {:halt, socket}
    end
  end

  # Another tab opened the entry (another editor's, or one that reconnected).
  # Its form (`part: :fields`) gets our unsaved ENTRY FIELD values (title,
  # slug, ...), addressed to it, and the field we are in. Its block fields
  # (`part: :blocks`) need no values, since the edit session gives them their
  # state, but get our current block focus: presence is event-driven, so the
  # joiner would otherwise not see where we are until our next focus.
  defp handle_hooks_block_sync_info({:editor_joined, %{tab: tab, part: :fields}}, socket) do
    if tab != BrandoAdmin.Presence.tab() do
      if schema = socket.assigns[:schema] do
        singular = schema.__naming__().singular
        send_update(BrandoAdmin.Components.Form, id: "#{singular}_form", event: "ship_field_changes", to: tab)
        send_update(BrandoAdmin.Components.Form, id: "#{singular}_form", event: "reship_active_field")
      end
    end

    {:halt, socket}
  end

  defp handle_hooks_block_sync_info({:editor_joined, %{tab: tab, part: :blocks}}, socket) do
    if tab != BrandoAdmin.Presence.tab() do
      focused_uid = socket.assigns[:current_focused_block_uid]
      entry_id = socket.assigns[:entry_id]

      if focused_uid && entry_id && may_send_presence?(socket) do
        PubSub.broadcast(
          Brando.pubsub(),
          Topic.entry("block_presence", socket.assigns.schema, entry_id),
          {:block_focus,
           %{
             uid: focused_uid,
             field: socket.assigns[:current_focused_block_field],
             label: socket.assigns[:current_focused_block_label],
             user_id: socket.assigns.current_user.id
           }}
        )
      end
    end

    {:halt, socket}
  end

  # Field sync: the entry fields another tab changed, or, addressed to this
  # tab (`to`) when it joined, the unsaved values they hold. Two tabs of one
  # editor sync like two editors.
  defp handle_hooks_block_sync_info({:fields_shipped, %{tab: from} = msg}, socket) do
    me = BrandoAdmin.Presence.tab()

    if from != me and Map.get(msg, :to) in [nil, me] do
      schema = socket.assigns[:schema]

      if schema && sender_may_update?(socket, msg.user_id, schema) do
        singular = schema.__naming__().singular
        form_id = "#{singular}_form"

        send_update(BrandoAdmin.Components.Form,
          id: form_id,
          event: "apply_remote_field_changes",
          changes: msg.changes,
          clocks: Map.get(msg, :clocks)
        )
      end
    end

    {:halt, socket}
  end

  # Another tab saved the entry: the form takes the saved values in the
  # fields this tab has not edited ("Saves by other editors" in Form), and
  # tells the new embedded rows by the saver's keys for them, and the
  # changes it holds from the saver by its tab.
  defp handle_hooks_block_sync_info({:entry_saved, %{tab: from} = saved}, socket) do
    schema = socket.assigns[:schema]
    # A save may change the entry's language
    socket = assign_language_entry(socket)

    # Changing a field such as the owner can change read access without
    # a grant change. The form keeps its edits if it can no longer reload.
    if Engine.record_policy?(schema), do: refresh_agents(schema, :all)

    if schema && from != BrandoAdmin.Presence.tab() do
      # The saved row reaches the cluster. Edit and verification counters
      # are ordered only on the node running the entry's session.
      send_update(BrandoAdmin.Components.Form,
        id: "#{schema.__naming__().singular}_form",
        event: "take_saved_entry",
        confirmed: if(saved[:node] == node(), do: saved[:confirmed]),
        keys: saved[:keys],
        tab: from
      )
    end

    {:halt, socket}
  end

  # Multi-select sync — forward selected IDs directly to the multi-select
  # component. Skipped by tab, not by user: two tabs of one editor sync like
  # two editors, so the tab that takes over editing has the picks.
  defp handle_hooks_block_sync_info({:multi_select_changed, %{tab: tab} = msg}, socket) do
    if tab != BrandoAdmin.Presence.tab() and sender_may_update?(socket, msg.user_id, socket.assigns[:schema]) do
      send_update(BrandoAdmin.Components.Form.Input.MultiSelect,
        id: msg.component_id,
        event: "apply_remote_selections",
        selected_ids: msg.selected_ids
      )
    end

    {:halt, socket}
  end

  defp handle_hooks_block_sync_info(_, socket), do: {:cont, socket}

  # A value in this form comes only from someone who may change the entry: it
  # is stored as this editor's when they save. The sender checks too.
  defp sender_may_update?(%{assigns: %{current_user: %{id: id}}}, id, _schema), do: true
  defp sender_may_update?(_socket, _user_id, nil), do: false

  defp sender_may_update?(_socket, user_id, schema),
    do: Brando.Authorization.Boundary.authorize(%{id: user_id}, :update, schema) == :ok

  defp send_to_block_fields(socket, opts) do
    schema = socket.assigns[:schema]

    if schema && function_exported?(schema, :__blocks_fields__, 0) do
      for %{name: field} <- schema.__blocks_fields__() do
        send_to_block_field(socket, field, opts)
      end
    end
  end

  defp send_to_block_field(socket, field, opts) do
    if schema = socket.assigns[:schema] do
      block_field_id = "#{schema.__naming__().singular}_form-blocks-#{field}"
      send_update(BrandoAdmin.Components.Form.BlockField, [{:id, block_field_id} | opts])
    end
  end

  # Someone added, answered, resolved or reopened a note on this entry, or a
  # save moved an anchor: the notes panel reloads them (`Brando.Notes`).
  defp handle_hooks_notes_info({:notes_changed, msg}, socket) do
    if schema = socket.assigns[:schema] do
      send_update(BrandoAdmin.Components.Form.NotesDrawer,
        id: "#{schema.__naming__().singular}_form-notes",
        event: :refresh,
        origin: msg.origin,
        note_event: msg.event
      )
    end

    {:halt, socket}
  end

  defp handle_hooks_notes_info(_, socket), do: {:cont, socket}

  defp handle_hooks_tiptap_link_info({:tiptap_set_link, tiptap_id, link_data}, socket) do
    {:halt, push_event(socket, "b:tiptap:set_link:#{tiptap_id}", link_data)}
  end

  defp handle_hooks_tiptap_link_info(_, socket), do: {:cont, socket}

  defp handle_hooks_modules_info({module, [:module, action]}, socket) when action in [:created, :updated] do
    schema = socket.assigns.schema

    for %{name: field} <- schema.__blocks_fields__() do
      target_id = "block-field-#{field}-module-picker"

      send_update(BrandoAdmin.Components.Form.BlockField.ModulePicker,
        id: target_id,
        event: :refresh_modules
      )
    end

    # Blocks using an updated module take its editor settings (Write with AI)
    if action == :updated and schema.__blocks_fields__() != [] do
      send_update(BrandoAdmin.Components.Form,
        id: "#{schema.__naming__().singular}_form",
        event: "module_updated",
        module_id: module.id
      )
    end

    {:halt, socket}
  end

  defp handle_hooks_modules_info(_, socket), do: {:cont, socket}

  # A preview page is missing block patches (`Brando.LivePreview.report_lost_patches/1`)
  defp handle_hooks_live_preview_info({:live_preview_patches_lost, key}, socket) do
    send_update(BrandoAdmin.Components.Form,
      id: "#{socket.assigns.schema.__naming__().singular}_form",
      event: "live_preview_patches_lost",
      key: key
    )

    {:halt, socket}
  end

  defp handle_hooks_live_preview_info(_, socket), do: {:cont, socket}

  defp handle_hooks_mutation_listener_info({:register_mutation_listener, schema, target}, socket) do
    PubSub.subscribe(Brando.pubsub(), Topic.scoped("brando:mutations:#{inspect(schema)}"))

    {:halt,
     update(socket, :mutation_listeners, fn mls ->
       Map.update(mls, schema, [target], &[target | &1])
     end)}
  end

  defp handle_hooks_mutation_listener_info(_, socket), do: {:cont, socket}

  defp handle_hooks_mutations_info({:mutation, module, _entry, _action}, socket) do
    targets = Map.get(socket.assigns.mutation_listeners, module, [])

    for target <- targets do
      send_update(
        target,
        action: :force_refresh_options
      )
    end

    {:halt, socket}
  end

  defp handle_hooks_mutations_info(_, socket), do: {:cont, socket}

  defp assign_schema(socket, schema) do
    assign_new(socket, :schema, fn ->
      schema
    end)
  end

  # The browser tab: "mmmMarbles — Project" for an entry, "New project" on
  # create. Several open forms are told apart by what they edit, not by id.
  defp assign_title(%{assigns: %{schema: schema}} = socket) do
    assign(socket, :page_title, form_title(schema, socket.assigns[:entry_id]))
  end

  @doc false
  def form_title(schema, entry_id) do
    singular = Brando.Blueprint.get_singular(schema)

    case entry_id && entry_title(schema, entry_id) do
      nil when is_nil(entry_id) -> gettext("New %{singular}", singular: String.downcase(singular))
      nil -> singular
      title -> "#{title} — #{singular}"
    end
  end

  defp entry_title(schema, entry_id) do
    with true <- function_exported?(schema, :__has_identifier__, 0) and schema.__has_identifier__(),
         %{} = entry <- Brando.Repo.get(schema, entry_id),
         entry = Brando.Repo.preload(entry, schema.__identifier_preloads__()),
         %{title: title} when is_binary(title) and title != "" <- schema.__identifier__(entry) do
      Brando.Content.Identifier.title_text(schema, title)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp assign_entry_id(socket, entry_id) do
    assign(socket, :entry_id, entry_id)
  end

  # The entry the content language switch opens the language versions of
  # (`BrandoAdmin.Components.ContentLanguageSwitch`), with its language: only
  # for a schema with languages. Without it the switch sets the preference only.
  defp assign_language_entry(%{assigns: %{schema: schema, entry_id: id}} = socket) do
    language = if id && schema.has_trait(Brando.Trait.Translatable), do: entry_language(schema, id)
    assign(socket, :content_language_entry, language && %{schema: schema, id: id, language: to_string(language)})
  end

  defp entry_language(schema, id) do
    Brando.Repo.one(from e in schema, where: e.id == ^id, select: e.language)
  rescue
    Ecto.Query.CastError -> nil
  end

  # Only a picture of what is coming: a blueprint it can't describe gets the
  # empty page the layout had before, not an error.
  defp entry_skeleton(schema) do
    BrandoAdmin.Components.Form.EntrySkeleton.describe(schema)
  rescue
    _ -> nil
  end

  defp assign_action(socket, action) do
    assign(socket, :form_action, action)
  end

  # Check if a path is a valid struct field path (contains at least one atom)
  # vs metadata path (contains only integers, which are IDs).
  # Valid paths: [:listing_image], [:media_items, 0, :image]
  # Metadata paths: [132] (just an ID)
  defp valid_struct_path?(path) when is_list(path) do
    Enum.any?(path, &is_atom/1)
  end

  defp valid_struct_path?(_), do: false
end

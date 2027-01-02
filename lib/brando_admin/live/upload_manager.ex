defmodule BrandoAdmin.UploadManager do
  @moduledoc """
  Sticky LiveView that owns manager-backed admin uploads (see
  `.claude/skills/brando-uploads/architecture.md`).

  Runs in its own process next to `BrandoAdmin.Chrome`, so upload progress
  re-renders only this view's drawer — never the editor form. Sources hand
  files over through the `window.BrandoUploads.enqueue(files, target)` JS
  bridge (registered by the `Brando.UploadManager` hook); the manager
  validates each file at intake, uploads through its own `allow_upload`,
  stores the asset, and delivers it to the originating target with a
  best-effort PubSub broadcast (orphan-safe: the asset always ends up in
  the library even if the target UI is gone).

  Entry ↔ item matching: the JS bridge renames each file to
  `"<ref>::<original name>"`; we strip the prefix before storage.
  """

  use Phoenix.LiveView
  use Gettext, backend: Brando.Gettext

  require Logger

  alias Brando.Uploads
  alias Brando.Uploads.AssetIntent

  # Finished items clear themselves; errors stay until dismissed.
  @auto_dismiss_ms 4_000
  @max_entries 20

  # e2e/acceptance runs use the Ecto SQL sandbox — the manager writes to the
  # DB at consume, so it must join the test's sandbox connection like every
  # other admin LiveView (see BrandoAdmin.live_view/0).
  # `RuntimeConfig`, not `Brando.config/1`: this is evaluated while the module is
  # being compiled, and `Brando` is inside Blueprint's compile-connected
  # component — see the same note in `BrandoAdmin.live_view/0` and issue #2737.
  if Application.compile_env(Brando.RuntimeConfig.get(:otp_app), :sql_sandbox) do
    on_mount({BrandoAdmin.Mounts.LiveAcceptance, {:default, __MODULE__}})
  end

  on_mount({BrandoAdmin.UserAuth, :mount_current_user})
  # Uploads are stored, processed and reported in the editor's environment
  on_mount({Brando.Tenant.LiveView, :default})

  @doc "How many files the manager's queue takes at once."
  def max_entries, do: @max_entries

  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:socket_connected, connected?(socket))
     |> assign(:items, %{})
     |> assign(:order, [])
     |> assign(:open?, true)
     |> attach_hook(:track_transfers, :after_render, &track_transfers/1)
     |> allow_upload(:queue,
       accept: :any,
       max_entries: @max_entries,
       # Intake applies the resolved target config's size_limit to the declared
       # size, and consuming the entry applies it to the file that arrived. This
       # larger value is the Phoenix transport backstop; using the 50 MB fallback
       # here rejected otherwise-valid 100 MB+ file/video configs.
       max_file_size: Uploads.manager_max_file_size(),
       auto_upload: true,
       progress: &handle_progress/3
     )}
  end

  ## Intake — validate each file against its target before any bytes move.
  ## Replies with a decision per file; the JS bridge only starts uploads for
  ## accepted files (tagging them "<ref>::<name>").

  def handle_event("intake", _params, %{assigns: %{current_user: nil}} = socket) do
    {:reply, %{decisions: []}, socket}
  end

  def handle_event("intake", %{"files" => files, "target" => target}, socket) do
    single_file? = match?([_], files)

    case AssetIntent.normalize(target) do
      {:ok, %{"kind" => "file_replace"} = target} when not single_file? ->
        reject_intake(files, target, gettext("Choose one replacement file at a time"), socket)

      {:ok, %{"kind" => kind} = target}
      when kind in ["entry_field", "block_var", "entry_var", "block_ref_picture", "block_ref_file", "block_ref_video"] and
             not single_file? ->
        reject_intake(files, target, gettext("Choose one file for this field"), socket)

      {:ok, target} ->
        accept_intake(files, target, socket)

      {:error, message} ->
        reject_intake(files, target, message, socket)
    end
  end

  # Entries rejected at validation never reach handle_progress. Resurrected
  # entries are swept first, because they are what silently fills the config.
  def handle_event("validate_queue", _params, socket) do
    {:noreply, socket |> drop_resurrected_entries() |> sweep_entry_errors()}
  end

  ## Client-direct transport — the browser PUTs to the presigned URL and
  ## reports back here. finalize uses only server-side item state.

  def handle_event("direct_progress", %{"ref" => ref, "progress" => progress}, socket)
      when is_integer(progress) do
    {:noreply, client_progress(socket, ref, :direct, progress)}
  end

  def handle_event("direct_complete", _params, %{assigns: %{current_user: nil}} = socket) do
    {:noreply, socket}
  end

  # A page that connects again asks its new manager, also while the one before is still
  # at it. The second waits for the first, and finds no intent any more.
  def handle_event("direct_complete", %{"ref" => ref}, socket),
    do: :global.trans({{__MODULE__, ref}, self()}, fn -> direct_complete(socket, ref) end)

  def handle_event("direct_error", %{"ref" => ref} = params, socket) do
    message = Map.get(params, "message", "Upload failed")
    Logger.error("==> UploadManager: direct upload failed: #{message}")

    # The transfer will not complete, so the intent has nothing left to recover.
    # Any partial object in the bucket is the reaper's to clean up — dropping
    # the intent here only stops a later forged `direct_complete` from
    # finalizing a half-written object.
    Uploads.delete_pending_intent(ref)

    {:noreply, update_item(socket, ref, %{status: :error, error: message})}
  end

  ## External transports (Mux/Bunny/Cloudflare provider hooks) — tracked in the drawer for
  ## visibility only; the provider hooks own the transfer and delivery.

  def handle_event("external_track", _params, %{assigns: %{current_user: nil}} = socket) do
    {:noreply, socket}
  end

  def handle_event("external_track", %{"ref" => ref}, socket)
      when is_map_key(socket.assigns.items, ref) do
    # Never clobber an existing item (a tracked intake item holds the
    # delivery target — overwriting it would break that upload's delivery).
    {:noreply, socket}
  end

  def handle_event("external_track", %{"ref" => ref, "filename" => filename} = params, socket)
      when is_binary(ref) and byte_size(ref) <= 64 do
    item = %{
      ref: ref,
      filename: filename,
      size: Map.get(params, "size", 0),
      asset_type: :video,
      transport: :external,
      direct: nil,
      status: :uploading,
      progress: 0,
      error: nil,
      target: %{},
      asset_id: nil
    }

    socket =
      socket
      |> update(:items, &Map.put(&1, ref, item))
      |> update(:order, &(&1 ++ [ref]))
      |> assign(:open?, true)

    {:noreply, socket}
  end

  def handle_event("external_progress", %{"ref" => ref, "progress" => progress}, socket)
      when is_integer(progress) do
    {:noreply, client_progress(socket, ref, :external, progress)}
  end

  def handle_event("external_complete", %{"ref" => ref}, socket) do
    Process.send_after(self(), {:auto_dismiss_item, ref}, @auto_dismiss_ms)
    {:noreply, update_item(socket, ref, %{status: :done, progress: 100})}
  end

  def handle_event("external_error", %{"ref" => ref} = params, socket) do
    message = Map.get(params, "message", "Upload failed")
    {:noreply, update_item(socket, ref, %{status: :error, error: message})}
  end

  def handle_event("toggle", _params, socket) do
    {:noreply, update(socket, :open?, &(!&1))}
  end

  # A client timeout can beat the channel's own timer. The upload channel
  # knows only its entry ref. Leave the item for track_transfers to fail.
  def handle_event("cancel_item", %{"entry_ref" => ref, "reason" => "timeout"}, socket) do
    case Enum.find(socket.assigns.uploads.queue.entries, &(&1.ref == ref)) do
      %{preflighted?: true, cancelled?: false, done?: false} = entry -> {:noreply, cancel_transfer(socket, entry)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("cancel_item", %{"ref" => ref}, socket) do
    socket =
      case Map.get(socket.assigns.items, ref) do
        %{transport: :direct} ->
          # A cancelled transfer must not stay finalizable — see direct_error.
          Uploads.delete_pending_intent(ref)
          # the hook aborts the in-flight XHR (and frees the transfer slot)
          push_event(socket, "b:uploads:cancel", %{ref: ref})

        _ ->
          socket =
            case find_entry(socket, ref) do
              nil -> socket
              entry -> cancel_transfer(socket, entry)
            end

          push_event(socket, "b:uploads:cancel", %{ref: ref})
      end

    {:noreply, drop_item(socket, ref)}
  end

  # The upload is the same file as an image the library already has: put the
  # existing one where the upload went, and delete the new copy.
  def handle_event("use_existing", %{"ref" => ref}, socket) do
    user = socket.assigns.current_user

    case Map.get(socket.assigns.items, ref) do
      %{duplicate: %{id: existing_id}, asset_id: new_id} = item when is_integer(new_id) ->
        {:ok, existing} = Brando.Images.get_image(existing_id)

        # The upload is the field's selection now; the swap replaces it
        target = Map.put(item.target, "expected_asset_id", to_string(new_id))
        deliver(%{item | target: target}, existing)
        Brando.Images.delete_images([new_id])
        Logger.info("==> UploadManager: user ##{user.id} used image ##{existing_id} instead of upload ##{new_id}")

        Process.send_after(self(), {:auto_dismiss_item, ref}, @auto_dismiss_ms)
        {:noreply, update_item(socket, ref, %{duplicate: nil, status: :done, asset_id: existing_id})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("keep_new", %{"ref" => ref}, socket) do
    socket = update_item(socket, ref, %{duplicate: nil})

    if match?(%{status: :done}, socket.assigns.items[ref]),
      do: Process.send_after(self(), {:auto_dismiss_item, ref}, @auto_dismiss_ms)

    {:noreply, socket}
  end

  def handle_event("dismiss_item", %{"ref" => ref}, socket) do
    {:noreply, drop_item(socket, ref)}
  end

  # Catch-all: the sticky manager must never crash on a malformed event —
  # that would kill the queue for every in-flight upload.
  def handle_event(event, params, socket) do
    Logger.warning("==> UploadManager: unhandled event #{inspect(event)}: #{inspect(params)}")
    {:noreply, socket}
  end

  defp cancel_transfer(socket, entry) do
    cancel_upload(socket, :queue, entry.ref)
  catch
    # The channel timed out first. LiveView will remove it on :DOWN.
    :exit, {reason, {GenServer, :call, [_, :cancel, _]}} when reason in [:noproc, {:shutdown, :closed}] ->
      socket
  end

  defp sweep_entry_errors(socket) do
    queue = socket.assigns.uploads.queue

    Enum.reduce(queue.errors, socket, fn {entry_ref, reason}, socket ->
      # Config-level errors carry the upload config's ref, not an entry's —
      # nothing to cancel for those. One does reach here: `:too_many_files`,
      # which `drop_resurrected_entries/1` above exists to prevent and
      # `UploadConfig.recalculate_errors/1` clears as soon as the entry count
      # falls back under the limit. If it survives that, the queue is wedged
      # and every further file will be dropped without a word — so say so.
      case Enum.find(queue.entries, &(&1.ref == entry_ref)) do
        nil ->
          Logger.error(
            "==> UploadManager: upload config error #{inspect(reason)} with " <>
              "#{length(queue.entries)} entries (max #{queue.max_entries}) — " <>
              "further files will not be uploaded until this clears."
          )

          socket

        entry ->
          item_ref = ref_from_entry(entry)

          socket
          |> cancel_upload(:queue, entry.ref)
          |> push_released(item_ref)
          |> mark_item_error(item_ref, upload_error_label(reason))
      end
    end)
  end

  # LiveView's client re-serializes every file still tracked on the input on
  # each change, and `UploadConfig.put_entries/2` mints a fresh entry for any
  # ref it does not currently hold. A file is untracked only once the browser
  # has processed the reply to its final progress push — and this manager frees
  # the next transfer slot from `consume_and_deliver/3`, inside that same round
  # trip. So the change event that starts the next file still carries the file
  # that was just consumed, and the entry we dropped comes straight back:
  # never preflighted, no upload channel behind it, never done. Nothing will
  # ever consume or cancel it, and it holds one of the config's `max_entries`
  # slots for the life of the page.
  #
  # Past that limit `Phoenix.LiveView.Upload.generate_preflight_response/4`
  # caps the refs it answers at `i < conf.max_entries` and simply omits the
  # rest — no error, no entry token. Under `auto_upload: true` the client
  # cancels an entry that gets no token without telling the server, so the file
  # is never uploaded: no error item, nothing in the log, and the source's
  # placeholder sits on "Waiting…" until the page is reloaded. It is also why
  # the failure looks intermittent — a page uploads perfectly well until the
  # accumulated ghosts reach `max_entries`, and then stops dead.
  #
  # The item is what tells the two apart. An entry registered moments ago
  # belongs to an item still in `:queued`; a resurrected one belongs to an item
  # that has already moved on to `:processing`/`:done`/`:error`, or that was
  # auto-dismissed and is gone. Cancelling drops the entry outright (there is
  # no channel to stop), which also recalculates the config's errors and so
  # releases a queue already wedged on `:too_many_files`.
  defp drop_resurrected_entries(socket) do
    items = socket.assigns.items

    socket.assigns.uploads.queue.entries
    |> Enum.filter(&resurrected?(&1, items))
    |> Enum.reduce(socket, &cancel_upload(&2, :queue, &1.ref))
  end

  # A live entry is either mid-transfer (preflighted) or about to be consumed
  # (done) — neither is a ghost, whatever its item says.
  defp resurrected?(%{done?: true}, _items), do: false
  defp resurrected?(%{preflighted?: true}, _items), do: false

  defp resurrected?(entry, items) do
    case Map.get(items, ref_from_entry(entry)) do
      nil -> true
      %{status: status} -> status in [:processing, :done, :error]
    end
  end

  defp accept_intake(files, target, socket) do
    asset_type = parse_asset_type(target["asset_type"])
    user = socket.assigns.current_user

    {decisions, socket} =
      Enum.map_reduce(files, socket, &intake_decision(&1, &2, asset_type, target, user))

    announce_reservations(target, decisions, files)
    {:reply, %{decisions: decisions}, assign(socket, :open?, true)}
  end

  defp intake_decision(file, socket, asset_type, target, user) do
    name = Map.get(file, "name", "")
    size = Map.get(file, "size", 0)
    mime_type = Map.get(file, "type", "")
    index = Map.get(file, "index", 0)

    file_meta = %{name: name, size: size, type: mime_type}

    case Brando.Authorization.Media.with_intent(target, user, fn ->
           initiate_upload(asset_type, target, file_meta, user)
         end) do
      {:ok, :server} ->
        {item, socket} =
          put_intake_item(socket, name, size, asset_type, target, transport: :server, mime_type: mime_type)

        {%{index: index, ref: item.ref, transport: "server"}, socket}

      {:ok, {:direct, %{upload_url: upload_url} = direct}} ->
        # key/resolved_target stay server-side on the item — finalize never
        # trusts client-provided keys.
        {item, socket} =
          put_intake_item(socket, name, size, asset_type, target,
            transport: :direct,
            direct: %{
              key: direct.key,
              resolved_target: direct.resolved_target,
              mime_type: mime_type
            }
          )

        # ...and are also written down, because this process may not be here
        # when the browser reports back (see `Uploads.PendingIntent`).
        record_pending_intent(item, direct, mime_type, user)

        {%{
           index: index,
           ref: item.ref,
           transport: "direct",
           upload_url: upload_url,
           upload_headers: direct.upload_headers
         }, socket}

      {:error, message} ->
        # Keep a visible :error item — a silently dropped file looks like
        # a broken drop zone to the user.
        {item, socket} =
          put_intake_item(socket, name, size, asset_type, target,
            transport: :server,
            status: :error,
            error: message
          )

        {%{index: index, ref: item.ref, error: message}, socket}
    end
  end

  # A conversation names its attachments in the order the user chose them.
  # Tell it which files were accepted, in that order, before any of them
  # finishes — completion order depends on file size and must not decide names.
  defp announce_reservations(%{"kind" => "ai_conversation", "deliver_topic" => topic} = target, decisions, files) do
    accepted =
      for %{ref: ref, index: index} = decision <- decisions, !Map.has_key?(decision, :error) do
        file = Enum.find(files, &(Map.get(&1, "index", 0) == index)) || %{}
        %{ref: ref, filename: Map.get(file, "name", ""), asset_type: target["asset_type"]}
      end

    Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {:assets_reserved, target, accepted})
  end

  defp announce_reservations(_target, _decisions, _files), do: :ok

  defp initiate_upload(:file, %{"kind" => "file_replace", "file_id" => file_id}, meta, user),
    do: Brando.Files.Replacement.initiate(file_id, meta, user)

  defp initiate_upload(asset_type, target, meta, user),
    do: Uploads.initiate(asset_type, target["config_target"], meta, user)

  defp reject_intake(files, target, message, socket) do
    asset_type_value =
      if is_map(target),
        do: Map.get(target, "asset_type", Map.get(target, :asset_type)),
        else: nil

    asset_type = parse_asset_type(asset_type_value)

    {decisions, socket} =
      Enum.map_reduce(files, socket, fn file, socket ->
        name = Map.get(file, "name", "")
        size = Map.get(file, "size", 0)
        index = Map.get(file, "index", 0)

        {item, socket} =
          put_intake_item(socket, name, size, asset_type, target,
            transport: :server,
            status: :error,
            error: message
          )

        {%{index: index, ref: item.ref, error: message}, socket}
      end)

    {:reply, %{decisions: decisions}, assign(socket, :open?, true)}
  end

  ## Progress — runs in the manager's own process; only the drawer re-renders.

  # On a size error or a timeout LiveView drops the entry when its channel
  # closes, without a final progress callback. Watch the preflighted entries
  # so we can release the slot even if the first chunk never succeeded.
  defp track_transfers(socket) do
    refs = for entry <- socket.assigns.uploads.queue.entries, entry.preflighted?, do: ref_from_entry(entry)

    for ref <- Map.get(socket.private, :transfers, []) -- refs do
      send(self(), {:upload_closed, ref})
    end

    put_private(socket, :transfers, refs)
  end

  defp handle_progress(:queue, entry, socket) do
    # A failed writer retains its entry and reports the error here, without
    # another change event on the queue form.
    case upload_errors(socket.assigns.uploads.queue, entry) do
      [] -> advance_transfer(socket, entry)
      _errors -> {:noreply, sweep_entry_errors(socket)}
    end
  end

  defp advance_transfer(socket, entry) do
    case Map.get(socket.assigns.items, ref_from_entry(entry)) do
      nil ->
        # Untracked entry (shouldn't happen) — free both the LiveView slot
        # and the JS scheduler slot when finished.
        if entry.done? do
          socket =
            socket
            |> cancel_upload(:queue, entry.ref)
            |> push_released(ref_from_entry(entry))

          {:noreply, socket}
        else
          {:noreply, socket}
        end

      %{transport: :server, status: status} = item when status in [:queued, :uploading] ->
        if entry.done? do
          consume_and_deliver(socket, entry, item)
        else
          {:noreply, update_item(socket, item.ref, %{status: :uploading, progress: entry.progress})}
        end

      # Intake refused this ref, it uploads directly, or it already has its file:
      # no bytes are accepted under it.
      item ->
        {:noreply,
         if(entry.done?, do: socket |> cancel_upload(:queue, entry.ref) |> push_released(item.ref), else: socket)}
    end
  end

  defp consume_and_deliver(socket, entry, item) do
    case Brando.Authorization.Media.with_intent(item.target, socket.assigns.current_user, fn ->
           do_consume_and_deliver(socket, entry, item)
         end) do
      {:error, message} ->
        socket = socket |> cancel_upload(:queue, entry.ref) |> push_released(item.ref)
        {:noreply, update_item(socket, item.ref, %{status: :error, error: message})}

      result ->
        result
    end
  end

  defp do_consume_and_deliver(socket, entry, item) do
    user = socket.assigns.current_user
    clean_entry = %{entry | client_name: strip_ref(entry.client_name)}

    {cfg, config_target} = resolve_config(item.asset_type, item.target["config_target"])
    cfg = maybe_override_upload_path(cfg, item.asset_type, item.target["folder"])

    result =
      consume_uploaded_entry(socket, entry, fn meta ->
        meta =
          meta
          |> Map.put(:config_target, config_target)
          |> maybe_put_folder_id(item.target["folder_id"])

        # Always {:ok, _} so the entry is consumed (and its temp file cleaned)
        # even on storage failure; store_upload normalizes every error shape.
        with :ok <- matches_intake(clean_entry, item),
             {:ok, asset} <- store_upload(item.target, meta, clean_entry, cfg, user) do
          {:ok, asset}
        else
          {:error, message} -> {:ok, {:upload_error, message}}
        end
      end)

    # The transfer slot is free either way — let the JS scheduler start the
    # next queued file.
    socket = push_released(socket, item.ref)

    case result do
      {:upload_error, message} ->
        {:noreply, update_item(socket, item.ref, %{status: :error, error: message})}

      asset ->
        # Deliver BEFORE queueing processing — with Oban testing: :inline the
        # ImageProcessor runs synchronously right here, and the form must have
        # the :asset_ready message (to subscribe + register pending) first.
        deliver(item, asset)
        {:noreply, track_stored_asset(socket, item, asset, user)}
    end
  end

  # Intake judged the name and type the client announced. The hook tags the same
  # file it announced, so anything else was not the file that was judged.
  defp matches_intake(%{client_name: name, client_type: type}, %{filename: name, mime_type: type}), do: :ok
  defp matches_intake(_entry, _item), do: {:error, gettext("The file does not match the one that was checked.")}

  defp track_stored_asset(socket, %{asset_type: :image} = item, asset, user) do
    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Images.image_topic(asset.id))

    Brando.Images.Processing.queue_processing(asset, user, image_field_path(item.target), silent: true)

    duplicate = duplicate_of(asset)

    socket
    |> update_item(item.ref, %{status: :processing, progress: 100, asset_id: asset.id, duplicate: duplicate})
    # The choice must be seen, not wait in a closed drawer
    |> then(&if(duplicate, do: assign(&1, :open?, true), else: &1))
  end

  defp track_stored_asset(socket, item, asset, user) do
    # Parity with save_file: server-transport files on CDN-enabled
    # sites must still be pushed to the CDN (images push from the
    # processing worker; direct transport is already in the bucket).
    if item.target["kind"] != "file_replace", do: maybe_queue_cdn_upload(asset, user)
    Process.send_after(self(), {:auto_dismiss_item, item.ref}, @auto_dismiss_ms)
    update_item(socket, item.ref, %{status: :done, progress: 100, asset_id: asset.id})
  end

  defp store_upload(%{"kind" => "file_replace", "file_id" => file_id}, meta, entry, _cfg, user),
    do: Brando.Files.Replacement.store(file_id, meta, entry, user)

  defp store_upload(_target, meta, entry, cfg, user), do: Uploads.store_upload(meta, entry, cfg, user)

  defp record_pending_intent(item, direct, mime_type, user) do
    attrs = %{
      ref: item.ref,
      key: direct.key,
      resolved_target: direct.resolved_target,
      asset_type: item.asset_type,
      mime_type: mime_type,
      filename: item.filename,
      filesize: item.size,
      target: item.target,
      creator_id: user && user.id
    }

    case Uploads.create_pending_intent(attrs) do
      {:ok, _intent} ->
        :ok

      {:error, changeset} ->
        # Non-fatal: the in-process item still finalizes normally. What is lost
        # is only the ability to recover this one upload across a remount, and
        # failing intake over it would be a worse trade.
        Logger.error("==> UploadManager: could not record pending intent: #{inspect(changeset.errors)}")

        :ok
    end
  end

  defp direct_complete(socket, ref) do
    user = socket.assigns.current_user

    case Map.get(socket.assigns.items, ref) do
      # A replayed complete for an already-finalized ref must not create a
      # duplicate asset row.
      %{transport: :direct, status: :done} ->
        {:noreply, socket}

      %{transport: :direct} = item ->
        case finalize_item(item, user) do
          {:ok, asset} ->
            Uploads.delete_pending_intent(ref)
            Process.send_after(self(), {:auto_dismiss_item, ref}, @auto_dismiss_ms)

            {:noreply, update_item(socket, ref, %{status: :done, progress: 100, asset_id: asset.id})}

          {:error, reason} ->
            Logger.error("==> UploadManager: finalize_direct failed: #{inspect(reason)}")
            {:noreply, update_item(socket, ref, %{status: :error, error: format_error(reason)})}
        end

      # No item under this ref: this process was not the one that authorized the
      # upload. `mount/1` hard-assigns `items: %{}`, so a manager that remounted
      # mid-transfer (reconnect, or navigation that rebuilt the Chrome) has no
      # memory of it, while the bytes are already in the bucket.
      #
      # The intent recorded at presign carries everything finalize needs, so
      # recover from it. There is no drawer row to update (that UI went with the
      # previous process), but the asset lands in the library either way: the
      # orphan-safe contract delivery already has.
      nil ->
        {:noreply, finalize_orphaned_complete(socket, ref, user)}

      item ->
        Logger.error(
          "==> UploadManager: direct_complete for ref #{inspect(ref)} with " <>
            "transport #{inspect(item.transport)}, expected :direct — ignoring."
        )

        {:noreply, socket}
    end
  end

  # One finalize for both paths, so a recovered completion cannot drift from an
  # in-process one. Everything it reads is server-side: the key and target come
  # from intake, never from the completion event.
  defp finalize_item(item, user) do
    Brando.Authorization.Media.with_intent(item.target, user, fn -> do_finalize_item(item, user) end)
  end

  defp do_finalize_item(item, user) do
    finalize_params =
      maybe_put_folder_id(
        %{
          key: item.direct.key,
          resolved_target: item.direct.resolved_target,
          title: item.filename,
          mime_type: item.direct.mime_type,
          filesize: item.size
        },
        item.target["folder_id"]
      )

    with {:ok, asset} <- Uploads.finalize_direct(item.asset_type, finalize_params, user) do
      deliver(item, asset)
      {:ok, asset}
    end
  rescue
    # `Brando.CDN.get_s3_config/2` raises outright when a target's CDN config
    # has gone missing or malformed — and this runs in the STICKY manager, so
    # an exception here takes every other in-flight upload down with it. The
    # module's catch-all `handle_event/3` exists for exactly this reason; the
    # finalize path has to honour it too.
    exception ->
      Logger.error(
        "==> UploadManager: finalize raised for #{inspect(item.direct.key)}: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      {:error, Exception.message(exception)}
  end

  defp finalize_orphaned_complete(socket, ref, user) do
    case Uploads.get_pending_intent(ref) do
      nil ->
        # Either a forged/stale ref, or an intent the reaper already swept. Both
        # are safe to ignore: nothing was authorized under this ref that we still
        # believe in, and finalize would have nothing trustworthy to work from.
        Logger.warning("==> UploadManager: direct_complete for unknown ref #{inspect(ref)} — no pending intent")

        socket

      %{creator_id: creator_id} when is_integer(creator_id) and creator_id != user.id ->
        # The intent records who authorized the upload. Finalizing with the
        # CALLING socket's user instead would misattribute the asset to whoever
        # happened to send the ref — so refuse rather than guess. The two can
        # only differ if a ref leaked between sessions; the reaper cleans up
        # whatever is left in the bucket.
        Logger.warning(
          "==> UploadManager: refusing direct_complete for ref #{inspect(ref)} — " <>
            "intent belongs to user ##{creator_id}, not ##{user.id}"
        )

        socket

      intent ->
        Logger.info(
          "==> UploadManager: recovering direct_complete for ref #{inspect(ref)} " <>
            "from its pending intent — the authorizing manager is gone"
        )

        case finalize_item(item_from_intent(intent), user) do
          {:ok, asset} ->
            Uploads.delete_pending_intent(intent)
            Logger.info("==> UploadManager: recovered upload as asset ##{asset.id}")

            socket

          {:error, reason} ->
            # Keep the intent: the object may still be there, and the reaper is
            # the one allowed to decide it is abandoned.
            Logger.error("==> UploadManager: recovering direct_complete failed: #{inspect(reason)}")

            socket
        end
    end
  end

  # The persisted intent rehydrated into the same shape `finalize_item/2` reads
  # off a live item.
  defp item_from_intent(intent) do
    %{
      ref: intent.ref,
      filename: intent.filename,
      size: intent.filesize,
      asset_type: intent.asset_type,
      transport: :direct,
      direct: %{
        key: intent.key,
        resolved_target: intent.resolved_target,
        mime_type: intent.mime_type
      },
      target: intent.target || %{}
    }
  end

  # Delivery is best-effort and orphan-safe: the asset is already persisted;
  # broadcasting to a topic nobody subscribes to is a no-op.
  #
  # The topic is logged because a miss is otherwise invisible. `deliver_topic`
  # is minted per form MOUNT (`form.ex`, `"form:" <> Ecto.UUID.generate()`),
  # while the item captured its copy at intake, so a form that remounted
  # mid-upload listens on a different topic: the asset lands in the library and
  # the field never hears about it. Pair this line with the one `form.ex` logs
  # at mount: same topic means the delivery could land, different means it could
  # not. See "Delivery and the orphan-safe contract" in
  # `.claude/skills/brando-uploads/architecture.md`.
  defp deliver(%{superseded: true}, _asset), do: :ok

  defp deliver(%{target: %{"deliver_topic" => topic} = target, ref: ref}, asset) when is_binary(topic) do
    Logger.info("==> UploadManager: delivering asset ##{asset.id} to #{topic_ref(topic)}")
    Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {:asset_ready, named(target, ref), asset})
  end

  defp deliver(item, asset) do
    Logger.debug("==> UploadManager: no deliver_topic for item #{item.ref}; asset ##{asset.id} kept in library")

    :ok
  end

  # A conversation matches the asset to the alias it reserved for this file,
  # and a gallery takes an upload once
  defp named(%{"kind" => kind} = target, ref) when kind in ["ai_conversation", "entry_field_gallery", "resource_gallery"],
    do: Map.put(target, "upload_ref", ref)

  defp named(target, _ref), do: target

  def handle_info({:upload_closed, ref}, socket) do
    case socket.assigns.items[ref] do
      %{transport: :server, status: status} when status in [:queued, :uploading] ->
        {:noreply, socket |> push_released(ref) |> mark_item_error(ref, gettext("Could not store uploaded file"))}

      # Consumed, failed or cancelled by the editor. The slot is already free.
      _ ->
        {:noreply, socket}
    end
  end

  ## Oban ImageProcessor broadcasts on `Brando.Images.image_topic/1` — flip :processing → :done.

  def handle_info({%Brando.Images.Image{id: id}, [:image, :updated], _path}, socket) do
    socket =
      socket.assigns.items
      |> Enum.filter(fn {_ref, item} -> item.asset_id == id and item.status == :processing end)
      |> Enum.reduce(socket, fn {ref, _item}, socket ->
        Process.send_after(self(), {:auto_dismiss_item, ref}, @auto_dismiss_ms)
        update_item(socket, ref, %{status: :done})
      end)

    # Per-image subscriptions would otherwise accumulate for the whole admin
    # session — the manager is sticky and never dies on navigation.
    Phoenix.PubSub.unsubscribe(Brando.pubsub(), Brando.Images.image_topic(id))

    {:noreply, socket}
  end

  # ImageProcessor broadcasts [:image, :error] when its final attempt fails —
  # without it the drawer item pins at :processing forever.
  def handle_info({%Brando.Images.Image{id: id}, [:image, :error], _path}, socket) do
    socket =
      socket.assigns.items
      |> Enum.filter(fn {_ref, item} -> item.asset_id == id and item.status == :processing end)
      |> Enum.reduce(socket, fn {ref, _item}, socket ->
        update_item(socket, ref, %{status: :error, error: gettext("Image processing failed")})
      end)

    Phoenix.PubSub.unsubscribe(Brando.pubsub(), Brando.Images.image_topic(id))

    {:noreply, socket}
  end

  def handle_info({:auto_dismiss_item, ref}, socket) do
    case Map.get(socket.assigns.items, ref) do
      # A choice about a duplicate stays until it is made
      %{duplicate: %{}} -> {:noreply, socket}
      %{status: :done} -> {:noreply, drop_item(socket, ref)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info(_msg, socket) do
    {:noreply, socket}
  end

  ## Render — the drawer plus the hidden live_file_input the JS upload API needs.

  def render(assigns) do
    ~H"""
    <div
      :if={@socket_connected && @current_user}
      id="brando-upload-manager"
      phx-hook="Brando.UploadManager"
      data-max-concurrent-transfers={Uploads.max_concurrent_transfers()}
    >
      <%!-- The id is what makes this form eligible for LiveView's form recovery
            (`getFormsForRecovery()` skips any form without one) — and this
            manager is sticky, so it is exactly the form that outlives a
            reconnect.

            `brando-` prefixed, like the wrapper above: ids are global, and this
            is a library rendering into somebody else's page. An unprefixed
            `upload-manager-queue-form` is a name a host application could
            plausibly pick, and a duplicate id would break recovery for both.
            Styling hangs off the class, so the prefix costs nothing. --%>
      <form
        id="brando-upload-manager-queue-form"
        phx-change="validate_queue"
        class="upload-manager-queue-form"
      >
        <.live_file_input upload={@uploads.queue} />
      </form>

      <div :if={@order != []} class={["upload-manager-drawer", (@open? && "open") || "closed"]}>
        <header phx-click="toggle">
          <span class="title">{gettext("Uploads")}</span>
          <span class="count">{finished_count(@items)}/{map_size(@items)}</span>
        </header>
        <ul :if={@open?}>
          <li :for={ref <- @order} :if={item = @items[ref]} class={"upload-item status-#{item.status}"}>
            <div class="meta">
              <span class="filename" title={target_label(item.target)}>{item.filename}</span>
              <span :if={item.status == :processing} class="processing-label">{gettext("Processing…")}</span>
              <span :if={item.status == :done} class="done-label"><Brando.HTML.Icon.icon name="check" /></span>
              <button
                :if={item.status in [:queued, :uploading] and item.transport != :external}
                type="button"
                class="icon-button"
                phx-click="cancel_item"
                phx-value-ref={ref}
                aria-label={gettext("Cancel")}
                data-tooltip={gettext("Cancel")}
              >
                <Brando.HTML.Icon.icon name="x" />
              </button>
              <button
                :if={item.status in [:error, :processing]}
                type="button"
                class="icon-button"
                phx-click="dismiss_item"
                phx-value-ref={ref}
                aria-label={gettext("Dismiss")}
                data-tooltip={gettext("Dismiss")}
              >
                <Brando.HTML.Icon.icon name="x" />
              </button>
            </div>
            <progress :if={item.status in [:queued, :uploading]} value={item.progress} max="100">
              {item.progress}%
            </progress>
            <div :if={item.status == :error} class="error-label" title={item.error}>{item.error}</div>
            <div :if={item[:duplicate]} class="duplicate-choice">
              <p>
                {gettext("The library already has this image:")}
                <span class="duplicate-name">{item.duplicate.name}</span>
              </p>
              <div class="duplicate-actions">
                <button type="button" phx-click="use_existing" phx-value-ref={ref}>{gettext("Use existing")}</button>
                <button type="button" phx-click="keep_new" phx-value-ref={ref}>{gettext("Upload anyway")}</button>
              </div>
            </div>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  ## Helpers

  # An earlier image of the same file, named for the choice
  defp duplicate_of(%Brando.Images.Image{} = image) do
    case Brando.Images.find_duplicate(image) do
      nil -> nil
      existing -> %{id: existing.id, name: Path.basename(existing.path)}
    end
  end

  defp duplicate_of(_asset), do: nil

  defp parse_asset_type("image"), do: :image
  defp parse_asset_type("file"), do: :file
  defp parse_asset_type("video"), do: :video
  defp parse_asset_type(_), do: :unknown

  # Folder browser support: the trigger carries the confirmed folder in the
  # target, and images and files store under that folder.
  defp maybe_override_upload_path(cfg, type, folder)
       when type in [:image, :file] and is_binary(folder) and folder != "" do
    case BrandoAdmin.Images.FolderBrowser.absolute_folder(folder, cfg.upload_path) do
      nil -> cfg
      resolved -> %{cfg | upload_path: resolved}
    end
  end

  defp maybe_override_upload_path(cfg, _asset_type, _folder), do: cfg

  defp maybe_put_folder_id(meta, folder_id) when is_integer(folder_id),
    do: Map.put(meta, :folder_id, folder_id)

  defp maybe_put_folder_id(meta, folder_id) when is_binary(folder_id) do
    case Integer.parse(folder_id) do
      {id, ""} -> Map.put(meta, :folder_id, id)
      _ -> meta
    end
  end

  defp maybe_put_folder_id(meta, _), do: meta

  # Entry-field images must carry their (possibly nested) field path into the
  # Oban job — the [:image, :updated] broadcast routes by it, and an empty
  # path never reaches nested (subform) fields. The target's `path` is the
  # form the field is in, so the field goes on the end: `[:author]` alone
  # reads as the entry's own `author` field. The worker converts string
  # segments back through existing atoms only.
  defp image_field_path(%{"kind" => "entry_field", "path" => path, "field" => field})
       when is_list(path) and is_binary(field),
       do: path ++ [field]

  defp image_field_path(%{"kind" => "entry_field", "path" => path}) when is_list(path), do: path
  defp image_field_path(_target), do: []

  defp resolve_config(:image, config_target), do: Uploads.resolve_image_config(config_target)
  defp resolve_config(:file, config_target), do: Uploads.resolve_file_config(config_target)
  defp resolve_config(:video, config_target), do: Uploads.resolve_video_config(config_target)

  defp ref_from_entry(entry) do
    case String.split(entry.client_name, "::", parts: 2) do
      [ref, _name] -> ref
      _ -> nil
    end
  end

  defp strip_ref(client_name) do
    case String.split(client_name, "::", parts: 2) do
      [_ref, name] -> name
      _ -> client_name
    end
  end

  defp find_entry(socket, ref) do
    Enum.find(socket.assigns.uploads.queue.entries, &(ref_from_entry(&1) == ref))
  end

  defp put_intake_item(socket, filename, size, asset_type, target, opts) do
    ref = Ecto.UUID.generate()

    item = %{
      ref: ref,
      filename: filename,
      size: size,
      asset_type: asset_type,
      transport: Keyword.fetch!(opts, :transport),
      direct: Keyword.get(opts, :direct),
      mime_type: Keyword.get(opts, :mime_type),
      status: Keyword.get(opts, :status, :queued),
      progress: 0,
      error: Keyword.get(opts, :error),
      target: target,
      asset_id: nil
    }

    singular? =
      target["kind"] in [
        "entry_field",
        "entry_var",
        "block_var",
        "block_ref_picture",
        "block_ref_file",
        "block_ref_video"
      ]

    destination = destination_key(target)

    socket =
      if singular? && item.status != :error do
        update(socket, :items, &supersede_destination(&1, destination))
      else
        socket
      end

    socket =
      socket
      |> update(:items, &Map.put(&1, ref, item))
      |> update(:order, &(&1 ++ [ref]))

    {item, socket}
  end

  defp supersede_destination(items, destination) do
    Map.new(items, fn {ref, previous} ->
      if destination_key(previous.target) == destination do
        {ref, Map.put(previous, :superseded, true)}
      else
        {ref, previous}
      end
    end)
  end

  defp destination_key(target) do
    # Rows of a table hold the same variables: the row's key tells them apart
    key = Map.take(target, ~w(deliver_topic kind component_id row_key var_key field path asset_type))
    if target["kind"] in ["entry_field", "entry_field_gallery"], do: Map.delete(key, "component_id"), else: key
  end

  defp update_item(socket, ref, attrs) do
    case Map.get(socket.assigns.items, ref) do
      nil ->
        socket

      item ->
        updated = Map.merge(item, attrs)

        socket
        |> update(:items, &Map.put(&1, ref, updated))
        |> push_event("b:uploads:state", Map.take(updated, [:ref, :status, :progress, :error]))
    end
  end

  # What the client reports about a transfer it runs itself. `:uploading` is what
  # lets a ref take a server transfer (`handle_progress/3`), so a report moves only
  # an unfinished item of that transport.
  defp client_progress(socket, ref, transport, progress) do
    case Map.get(socket.assigns.items, ref) do
      %{transport: ^transport, status: status} when status in [:queued, :uploading] ->
        update_item(socket, ref, %{status: :uploading, progress: min(progress, 100)})

      _other ->
        socket
    end
  end

  defp maybe_queue_cdn_upload(%Brando.Files.File{cdn: cdn} = file, user) when cdn != true do
    if Brando.CDN.enabled?(Brando.Files) do
      Brando.CDN.queue_upload(file, user, [])
    end
  end

  defp maybe_queue_cdn_upload(_asset, _user), do: :ok

  defp mark_item_error(socket, nil, _message), do: socket

  defp mark_item_error(socket, ref, message),
    do: update_item(socket, ref, %{status: :error, error: message})

  # Frees the JS scheduler's transfer slot (b:uploads:released is its only
  # release signal for server-transport files).
  defp push_released(socket, nil), do: socket
  defp push_released(socket, ref), do: push_event(socket, "b:uploads:released", %{ref: ref})

  defp upload_error_label(reason) when reason in [:too_large, :too_many_files, :not_accepted],
    do: Brando.Uploads.Store.error_to_string(reason)

  defp upload_error_label({:writer_failure, _reason}), do: gettext("Could not store uploaded file")
  defp upload_error_label(reason), do: inspect(reason)

  defp drop_item(socket, ref) do
    socket
    |> update(:items, &Map.delete(&1, ref))
    |> update(:order, &List.delete(&1, ref))
  end

  defp finished_count(items) do
    Enum.count(items, fn {_ref, item} -> item.status in [:done, :error] end)
  end

  defp target_label(%{"var_key" => var_key}) when is_binary(var_key), do: var_key
  defp target_label(_), do: nil

  # Enough to pair this line with the form's "listening on" line, not enough to
  # replay. See the matching helper in `BrandoAdmin.Components.Form`.
  defp topic_ref("form:" <> uuid), do: "form:" <> String.slice(uuid, 0, 8) <> "…"
  defp topic_ref(other), do: inspect(other)

  # Used by the direct-transport finalize path; server-transport errors are
  # normalized to user-safe messages by `Brando.Uploads.store_upload/4`.
  defp format_error(message) when is_binary(message), do: message

  defp format_error(%Ecto.Changeset{} = changeset) do
    Logger.error("==> UploadManager: changeset errors: #{inspect(changeset.errors, pretty: true)}")

    gettext("Could not store uploaded file")
  end

  defp format_error(reason), do: inspect(reason)
end

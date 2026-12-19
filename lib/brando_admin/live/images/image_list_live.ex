defmodule BrandoAdmin.Images.ImageListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.Images.Image
  use Gettext, backend: Brando.Gettext

  import Ecto.Query

  alias Brando.Authorization.Boundary
  alias Brando.Images
  alias Brando.Images.Image
  alias BrandoAdmin.Components.Assets.FileBrowser
  alias BrandoAdmin.Components.Assets.SortByUse
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Workspace
  alias BrandoAdmin.Images.FolderBrowser
  alias BrandoAdmin.LiveView.AssetListEvents
  alias BrandoAdmin.LiveView.AssetListFolders
  alias BrandoAdmin.LiveView.AssetListHelpers

  @asset_events ~w(
    assets_go_root assets_go_folder assets_go_parent assets_go_recent
    assets_show_new_folder_form assets_cancel_new_folder_form assets_create_folder
    assets_move_selected_to_folder assets_cut_selected assets_paste_selected assets_clear_clipboard
    sweep_open sweep_close sweep_apply sweep_undo sweep_dismiss
  )

  @impl true
  def mount(_params, _session, socket) do
    deliver_topic = "form:" <> Ecto.UUID.generate()
    if connected?(socket), do: Phoenix.PubSub.subscribe(Brando.pubsub(), deliver_topic)

    socket =
      socket
      |> assign(:deliver_topic, deliver_topic)
      |> assign(:recent_folders, [])
      |> assign(:custom_folders, [])
      |> assign(:upload_root, FolderBrowser.scope_for(nil))
      |> assign(:upload_folder, nil)
      |> assign(:new_folder, "")
      |> assign(:show_new_folder_form, false)
      |> assign(:all_folders?, false)
      |> assign(:clipboard_ids, [])
      |> assign(:missing_alt_count, Brando.Images.AltText.missing_count())
      |> assign(:arrived?, false)
      |> assign(:sweep, nil)
      |> assign(:sweep_result, nil)
      |> assign(:unused_count, 0)
      |> assign(:unused_ids, [])
      |> assign(:deleting_unused?, false)
      |> assign_folder_state(nil)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case AssetListHelpers.upgrade_folder_link(socket, params) do
      {:patched, socket} -> {:noreply, socket}
      {:ok, socket} -> {:noreply, assign_listing(socket, params)}
    end
  end

  defp assign_listing(socket, params) do
    folder_filter = AssetListHelpers.folder_filter(params)

    socket =
      socket
      |> assign_folder_state(folder_filter)
      |> AssetListHelpers.assign_unused_count(params, &Images.list_images/1)
      |> AssetListHelpers.assign_all_folders(params, &Images.list_images/1, :visible_image_count)

    # Arriving without a folder at an empty root (uploads land in the default
    # config's folder, e.g. images/site/default) shows nothing. Open that
    # folder instead, on arrival only: "Root" must still show the root, and a
    # search searches the root it arrived at.
    if is_nil(folder_filter) and params["filter:path"] in [nil, ""] and !socket.assigns.arrived? and
         connected?(socket) and socket.assigns.visible_image_count == 0 do
      socket |> assign(:arrived?, true) |> open_default_upload_folder()
    else
      assign(socket, :arrived?, connected?(socket))
    end
  end

  defp open_default_upload_folder(socket) do
    with {:ok, %{upload_path: path}} <- Images.get_config_for(%{config_target: "default"}),
         folder_id when is_integer(folder_id) <- AssetListFolders.folder_id_for(socket, path) do
      AssetListHelpers.patch_folder_filter(socket, folder_id)
    else
      _ -> socket
    end
  end

  @impl true
  def handle_event("focus", _, socket), do: {:noreply, socket}
  def handle_event("blur", _, socket), do: {:noreply, socket}

  def handle_event("validate", params, socket) do
    folder = get_in(params, ["upload", "folder"]) || socket.assigns.current_folder_abs
    {:noreply, assign(socket, :upload_folder, folder)}
  end

  def handle_event(event, params, socket) when event in @asset_events do
    {:noreply, AssetListEvents.handle(event, params, socket, :image, &refresh/1)}
  end

  # With the "Not in use" filter on: delete every unused image in view, this
  # folder's or, at the root, the whole library's. A soft delete.
  def handle_event("delete_unused", _, socket) do
    {:noreply, AssetListHelpers.delete_unused(socket, :image, &Images.list_images/1)}
  end

  @impl true
  def handle_info({:asset_ready, %{"kind" => "asset_library"}, image}, socket) do
    Phoenix.PubSub.subscribe(Brando.pubsub(), Images.image_topic(image.id))
    AssetListHelpers.update_list_entries(socket.assigns.schema)

    socket =
      if socket.assigns.current_folder == "" && image.folder_id do
        AssetListHelpers.patch_folder_filter(socket, image.folder_id)
      else
        refresh(socket)
      end

    {:noreply, socket}
  end

  def handle_info({%Image{} = image, [:image, :updated], _path}, socket) do
    if image.status == :processed, do: Phoenix.PubSub.unsubscribe(Brando.pubsub(), Images.image_topic(image.id))
    AssetListHelpers.update_list_entries(socket.assigns.schema)
    {:noreply, refresh(socket)}
  end

  def handle_info({%Image{}, [:image, _event], _path}, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_async(:delete_unused, result, socket) do
    socket = AssetListHelpers.finish_delete_unused(socket, result)

    {:noreply,
     socket
     |> refresh()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="admin-workspace media-workspace images-workspace workspace-list">
      <Workspace.header
        icon={@page_icon}
        title={gettext("Images")}
        subtitle={gettext("Browse folders, upload images, and manage your library.")}
      >
        <.link
          navigate={Brando.routes().admin_live_path(@socket, BrandoAdmin.Images.AltTextLive)}
          class="btn"
          data-testid="alt-text-link"
        >
          {gettext("Alt text")}
          <span :if={@missing_alt_count > 0} class="alt-text-missing">
            {ngettext("%{count} missing", "%{count} missing", @missing_alt_count)}
          </span>
        </.link>
      </Workspace.header>

      <.live_component
        module={FileBrowser}
        id="assets-image-browser"
        mode={:inline}
        root_name={gettext("Images")}
        folders_description={gettext("Browse this location")}
        upload_root={@upload_root}
        current_folder={@current_folder}
        breadcrumbs={@breadcrumbs}
        recent_folders={@recent_folders}
        child_folders={@child_folders}
        show_new_folder_form={@show_new_folder_form}
        new_folder={@new_folder}
        go_root_event="assets_go_root"
        go_folder_event="assets_go_folder"
        go_parent_event="assets_go_parent"
        go_recent_event="assets_go_recent"
        enable_folder_drop={BrandoAdmin.Authorization.allowed?(:update, @schema)}
        allow_new_folder={BrandoAdmin.Authorization.allowed?(:update, @schema)}
        folder_drop_event="assets_move_selected_to_folder"
        show_new_folder_event="assets_show_new_folder_form"
        cancel_new_folder_event="assets_cancel_new_folder_form"
        create_folder_event="assets_create_folder"
        main_id="assets-image-browser-main"
      >
        <:main_header>
          <div class="image-picker-main-header">
            <h3>
              {cond do
                @all_folders? -> gettext("All folders")
                @current_folder == "" -> gettext("Root folder")
                true -> Path.basename(@current_folder)
              end}
            </h3>
            <div class="image-picker-main-actions">
              <span>
                {ngettext("%{count} image", "%{count} images", @visible_image_count, count: @visible_image_count)}
              </span>
              <span :if={@clipboard_ids != []} class="clipboard-status">
                {gettext("Cut queue")}: {length(@clipboard_ids)}
              </span>
              <div
                id="library-image-upload"
                phx-hook="Brando.UploadTrigger"
                data-kind="asset_library"
                data-component-id="assets-image-browser"
                data-asset-type="image"
                data-deliver-topic={@deliver_topic}
                data-config-target={@current_folder_config_target || "default"}
                data-folder={@effective_upload_folder}
                data-folder-id={@effective_upload_folder_id}
                data-click-mode="trigger"
                class="library-upload-trigger"
              >
                <button type="button" class="folder-action upload-trigger"><.icon name="upload" />{if @current_folder ==
                                                                                                        "",
                                                                                                      do:
                                                                                                        gettext(
                                                                                                          "Upload to %{folder}",
                                                                                                          folder:
                                                                                                            upload_folder_label(
                                                                                                              @effective_upload_folder
                                                                                                            )
                                                                                                        ),
                                                                                                      else: gettext("Upload")}</button>
                <input type="file" class="file-input" multiple aria-label={gettext("Upload images")} />
              </div>
              <SortByUse.sort_button
                :if={
                  @current_folder != "" and @visible_image_count > 0 and !AssetListHelpers.unused_filter?(@params) and
                    !AssetListHelpers.search_active?(@params, @schema) and
                    BrandoAdmin.Authorization.allowed?(:update, @schema)
                }
                asset_type={:image}
              />
              <SortByUse.delete_unused_button
                :if={
                  AssetListHelpers.unused_filter?(@params) and @unused_count > 0 and
                    BrandoAdmin.Authorization.allowed?(:delete, @schema)
                }
                asset_type={:image}
                count={@unused_count}
                busy={@deleting_unused?}
              />
              <button
                :if={@clipboard_ids != [] and BrandoAdmin.Authorization.allowed?(:update, @schema)}
                type="button"
                class="folder-action"
                phx-click="assets_paste_selected"
              >
                {gettext("Paste")}
              </button>
              <button
                :if={@clipboard_ids != []}
                type="button"
                class="folder-action"
                phx-click="assets_clear_clipboard"
              >
                {gettext("Clear")}
              </button>
            </div>
          </div>
        </:main_header>

        <SortByUse.result :if={@sweep_result} asset_type={:image} result={@sweep_result} />
        <SortByUse.modal :if={@sweep} sweep={@sweep} />

        <.live_component
          module={Content.List}
          id={"content_listing_#{@schema}_default"}
          schema={@schema}
          current_user={@current_user}
          uri={@uri}
          params={AssetListHelpers.list_params(@params, @root_folder_ids)}
          listing={:default}
          saved_views={false}
          hidden_filters={[:folder_id, :folder_path]}
          empty_title={gettext("No images in this view")}
          empty_description={gettext("Choose a folder, upload an image, or adjust your search.")}
          extra_selection_actions={
            if BrandoAdmin.Authorization.allowed?(:update, @schema),
              do: [%{event: "assets_cut_selected", label: gettext("Cut selected")}],
              else: []
          }
        />
      </.live_component>
    </div>
    """
  end

  # After a change: the folders, and the counts the header shows (unused,
  # all folders), as handle_params assigns them.
  defp refresh(socket) do
    socket
    |> assign_folder_state(socket.assigns.current_folder)
    |> AssetListHelpers.refresh_counts(&Images.list_images/1, :visible_image_count)
  end

  defp assign_folder_state(socket, folder_filter) do
    {:ok, images} =
      Images.list_images(%{select: [:id, :path, :folder_id, :config_target], order: "desc id"})

    images = ensure_image_folder_ids(images, socket)

    {socket, visible} = AssetListFolders.assign(socket, images, folder_filter)
    target = AssetListFolders.config_target(socket, images, visible, &Images.get_config_for/1)
    {upload_cfg, _} = Brando.Uploads.resolve_image_config(target)
    destination = socket.assigns.current_folder_abs || upload_cfg.upload_path

    assign(socket,
      visible_image_count: length(visible),
      current_folder_config_target: target,
      effective_upload_folder: destination,
      effective_upload_folder_id: AssetListFolders.folder_id_for(socket, destination)
    )
  end

  # "site › default" for images/site/default: the folders as the library
  # shows them, not the storage path.
  defp upload_folder_label(folder) do
    folder |> AssetListHelpers.folder_label(FolderBrowser.scope_for(nil)) |> String.replace("/", " › ")
  end

  # Keeps folder browsing correct for legacy assets by assigning folder_id
  # from existing image paths the first time we encounter unassigned entries.
  # That creates folders and moves images, so only for someone who may
  # organize the library; anyone else sees them by their paths.
  defp ensure_image_folder_ids(images, socket) do
    upload_root = socket.assigns.upload_root

    updates =
      if Boundary.authorize(socket.assigns.current_user, :update, socket.assigns.schema) == :ok,
        do: pending_image_folder_updates(images, upload_root),
        else: []

    if updates == [] do
      images
    else
      timestamp = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      Enum.each(updates, &assign_image_folder_id(&1, upload_root, timestamp))

      {:ok, refreshed} =
        Images.list_images(%{select: [:id, :path, :folder_id, :config_target], order: "desc id"})

      refreshed
    end
  end

  defp assign_image_folder_id({folder, ids}, upload_root, timestamp) do
    relative = FolderBrowser.relative_folder(folder, upload_root)

    if relative not in [nil, ""] do
      folder_id = FolderBrowser.folder_id_for(relative, upload_root)

      if folder_id do
        from(i in Image, where: i.id in ^ids and is_nil(i.folder_id))
        |> Brando.Repo.update_all(set: [folder_id: folder_id, updated_at: timestamp])
      end
    end
  end

  defp pending_image_folder_updates(images, upload_root) do
    root = FolderBrowser.normalize_folder(upload_root)

    images
    |> Enum.reduce(%{}, &collect_image_folder_update(&1, &2, root))
    |> Enum.map(fn {folder, ids} -> {folder, Enum.uniq(ids)} end)
  end

  defp collect_image_folder_update(image, acc, root) do
    cond do
      not is_nil(image.folder_id) ->
        acc

      not is_integer(Map.get(image, :id)) ->
        acc

      not is_binary(image.path) or image.path == "" ->
        acc

      true ->
        put_image_folder_update(acc, image, root)
    end
  end

  defp put_image_folder_update(acc, image, root) do
    folder =
      image.path
      |> Path.dirname()
      |> FolderBrowser.absolute_folder(root)
      |> FolderBrowser.normalize_folder()

    cond do
      is_nil(folder) or is_nil(root) ->
        acc

      folder == root ->
        acc

      String.starts_with?(folder, root <> "/") ->
        id = Map.fetch!(image, :id)
        Map.update(acc, folder, [id], &[id | &1])

      true ->
        acc
    end
  end
end

defmodule BrandoAdmin.Files.FileListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.Files.File
  use Gettext, backend: Brando.Gettext

  alias Brando.Files
  alias Brando.Files.Replacement
  alias Brando.Uploads.AssetIntent
  alias BrandoAdmin.Components.Assets.FileBrowser
  alias BrandoAdmin.Components.Assets.SortByUse
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Workspace
  alias BrandoAdmin.Images.FolderBrowser
  alias BrandoAdmin.LiveView.AssetListEvents
  alias BrandoAdmin.LiveView.AssetListFolders
  alias BrandoAdmin.LiveView.AssetListHelpers
  alias Phoenix.LiveView.JS

  @asset_events ~w(
    assets_go_root assets_go_folder assets_go_parent assets_go_recent
    assets_show_new_folder_form assets_cancel_new_folder_form assets_create_folder
    assets_move_selected_to_folder assets_cut_selected assets_paste_selected assets_clear_clipboard
    sweep_open sweep_close sweep_apply sweep_undo sweep_dismiss
  )

  @impl true
  def mount(_params, _session, socket) do
    {:ok, default_cfg} = Files.get_config_for(%{config_target: "default"})
    upload_root = FolderBrowser.scope_for(default_cfg.upload_path)
    deliver_topic = "form:" <> Ecto.UUID.generate()
    if connected?(socket), do: Phoenix.PubSub.subscribe(Brando.pubsub(), deliver_topic)

    socket =
      socket
      |> assign(:recent_folders, [])
      |> assign(:deliver_topic, deliver_topic)
      |> assign(:replacement_file, nil)
      |> assign(:replacement_target, nil)
      |> assign(:replacement_accept, nil)
      |> assign(:custom_folders, [])
      |> assign(:upload_root, upload_root)
      |> assign(:new_folder, "")
      |> assign(:show_new_folder_form, false)
      |> assign(:all_folders?, false)
      |> assign(:clipboard_ids, [])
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
      {:patched, socket} ->
        {:noreply, socket}

      {:ok, socket} ->
        {:noreply,
         socket
         |> assign_folder_state(AssetListHelpers.folder_filter(params))
         |> AssetListHelpers.assign_unused_count(params, &Files.list_files/1)
         |> AssetListHelpers.assign_all_folders(params, &Files.list_files/1, :visible_file_count)}
    end
  end

  @impl true
  def handle_event("focus", _, socket), do: {:noreply, socket}
  def handle_event("blur", _, socket), do: {:noreply, socket}

  def handle_event("validate", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("replace_file", %{"id" => id}, socket) do
    with {:ok, %{deleted_at: nil} = file} <- Files.get_file(id),
         {:ok, target} <-
           AssetIntent.normalize(%{
             kind: "file_replace",
             asset_type: "file",
             file_id: file.id,
             config_target: file.config_target,
             deliver_topic: socket.assigns.deliver_topic
           }) do
      {:noreply,
       socket
       |> assign(:replacement_file, file)
       |> assign(:replacement_target, target)
       |> assign(:replacement_accept, Replacement.accept(file))}
    else
      _ ->
        send(self(), {:toast, gettext("The file is no longer available")})
        {:noreply, socket}
    end
  end

  def handle_event("close_file_replacement", _, socket) do
    {:noreply, socket |> assign(:replacement_file, nil) |> assign(:replacement_target, nil)}
  end

  def handle_event(event, params, socket) when event in @asset_events do
    {:noreply, AssetListEvents.handle(event, params, socket, :file, &refresh/1)}
  end

  # With the "Not in use" filter on: delete every unused file in view, this
  # folder's or, at the root, the whole library's, as the listing's Delete does.
  def handle_event("delete_unused", _, socket) do
    {:noreply, AssetListHelpers.delete_unused(socket, :file, &Files.list_files/1)}
  end

  @impl true
  def handle_info({:asset_ready, %{"kind" => "file_replace"}, file}, socket) do
    AssetListHelpers.update_list_entries(socket.assigns.schema)
    send(self(), {:toast, gettext("File replaced")})

    socket =
      if socket.assigns.replacement_file && socket.assigns.replacement_file.id == file.id do
        socket |> assign(:replacement_file, nil) |> assign(:replacement_target, nil)
      else
        socket
      end

    {:noreply, refresh(socket)}
  end

  @impl true
  def handle_info({:asset_ready, %{"kind" => "asset_library"}, _asset}, socket) do
    AssetListHelpers.update_list_entries(socket.assigns.schema)
    {:noreply, refresh(socket)}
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
    <div class="admin-workspace workspace-list media-workspace files-workspace">
      <Workspace.header icon={@page_icon} title={gettext("Files")} />

      <Content.modal
        :if={@replacement_file}
        id="file-replacement-modal"
        title={gettext("Replace file")}
        show
        medium
        close={JS.push("close_file_replacement")}
      >
        <p class="replacement-intro">
          {gettext(
            "The new file takes over this one's contents everywhere it is used. Its filename, URL and references stay as they are."
          )}
        </p>

        <div class="asset-field asset-field--single file-preview replacement-current">
          <div class="img-placeholder">
            <.icon name="file-text" />
          </div>
          <div class="file-info">
            <div class="info-wrapper">
              <div class="name">
                {@replacement_file.filename} ({Brando.Utils.human_size(@replacement_file.filesize)})
              </div>
              <div class="updated">{Brando.Utils.media_url(@replacement_file)}</div>
            </div>
          </div>
        </div>

        <div
          id={"file-replacement-upload-#{@replacement_file.id}"}
          class="replacement-dropzone"
          phx-hook="Brando.UploadTrigger"
          data-kind={@replacement_target["kind"]}
          data-asset-type={@replacement_target["asset_type"]}
          data-file-id={@replacement_target["file_id"]}
          data-config-target={@replacement_target["config_target"]}
          data-deliver-topic={@replacement_target["deliver_topic"]}
          data-accept={@replacement_accept}
        >
          <input type="file" class="file-input hidden" aria-label={gettext("Replacement file")} />
          <p class="replacement-prompt">
            {gettext("Drop a %{extension} file here", extension: Path.extname(@replacement_file.filename))}
          </p>
          <button type="button" class="btn btn--sm upload-trigger">{gettext("Choose file")}</button>
        </div>
        <:footer>
          <button type="button" class="btn" phx-click="close_file_replacement">{gettext("Close")}</button>
        </:footer>
      </Content.modal>

      <.live_component
        module={FileBrowser}
        id="assets-file-browser"
        mode={:inline}
        root_name={gettext("Files")}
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
        main_id="assets-file-browser-main"
      >
        <:main_header>
          <div class="image-picker-main-header">
            <h3>
              {cond do
                @all_folders? -> gettext("All folders")
                @current_folder == "" -> gettext("Library root")
                true -> Path.basename(@current_folder)
              end}
            </h3>
            <div class="image-picker-main-actions">
              <span>
                {ngettext("%{count} file", "%{count} files", @visible_file_count, count: @visible_file_count)}
              </span>
              <span :if={@clipboard_ids != []} class="clipboard-status">
                {gettext("Cut queue")}: {length(@clipboard_ids)}
              </span>
              <div
                id="library-file-upload"
                phx-hook="Brando.UploadTrigger"
                data-kind="asset_library"
                data-component-id="assets-file-browser"
                data-asset-type="file"
                data-deliver-topic={@deliver_topic}
                data-config-target={@current_folder_config_target || "default"}
                data-folder={@current_folder_abs}
                data-folder-id={@current_folder_id}
                data-click-mode="trigger"
                class="library-upload-trigger"
              >
                <button type="button" class="folder-action upload-trigger"><.icon name="upload" />{gettext("Upload")}</button>
                <input type="file" class="file-input" multiple aria-label={gettext("Upload files")} />
              </div>
              <SortByUse.sort_button
                :if={
                  @visible_file_count > 0 and AssetListHelpers.folder_listed?(@params, @current_folder) and
                    !AssetListHelpers.unused_filter?(@params) and
                    !AssetListHelpers.search_active?(@params, @schema) and
                    BrandoAdmin.Authorization.allowed?(:update, @schema)
                }
                asset_type={:file}
              />
              <SortByUse.delete_unused_button
                :if={
                  AssetListHelpers.unused_filter?(@params) and @unused_count > 0 and
                    BrandoAdmin.Authorization.allowed?(:delete, @schema)
                }
                asset_type={:file}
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

        <SortByUse.result :if={@sweep_result} asset_type={:file} result={@sweep_result} />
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
          empty_title={gettext("No files in this view")}
          empty_description={gettext("Choose a folder or adjust your search.")}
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
    |> AssetListHelpers.refresh_counts(&Files.list_files/1, :visible_file_count)
  end

  defp assign_folder_state(socket, folder_filter) do
    {:ok, files} = Files.list_files(%{select: [:filename, :folder_id, :config_target], order: "desc id"})

    {socket, visible} = AssetListFolders.assign(socket, files, folder_filter)

    assign(socket,
      visible_file_count: AssetListFolders.visible_count(socket, files, visible),
      current_folder_config_target: AssetListFolders.config_target(socket, files, visible, &Files.get_config_for/1),
      current_folder_id: AssetListFolders.folder_id_for(socket, socket.assigns.current_folder)
    )
  end
end

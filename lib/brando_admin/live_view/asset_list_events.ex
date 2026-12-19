defmodule BrandoAdmin.LiveView.AssetListEvents do
  @moduledoc false
  use Gettext, backend: Brando.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [send_update: 2]

  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Images.FolderBrowser
  alias BrandoAdmin.LiveView.AssetListHelpers

  # Each view names these events in its handle_event/3 guard so
  # EventClassificationTest can check the permissions declared for that view.
  def handle("assets_go_root", _, socket, _type, _refresh), do: AssetListHelpers.patch_folder_filter(socket, nil)

  def handle("assets_go_folder", %{"folder" => folder}, socket, _type, _refresh),
    do: AssetListHelpers.open_folder(socket, folder)

  def handle("assets_go_parent", _, socket, _type, _refresh), do: AssetListHelpers.go_parent(socket)

  def handle("assets_go_recent", %{"folder" => folder}, socket, _type, _refresh) do
    relative = FolderBrowser.relative_folder(folder, socket.assigns.upload_root)
    AssetListHelpers.open_folder(socket, relative)
  end

  def handle("assets_show_new_folder_form", _, socket, _type, _refresh),
    do: assign(socket, :show_new_folder_form, true)

  def handle("assets_cancel_new_folder_form", _, socket, _type, _refresh) do
    socket
    |> assign(:new_folder, "")
    |> assign(:show_new_folder_form, false)
  end

  def handle("assets_create_folder", %{"folder" => %{"name" => name}}, socket, _type, _refresh),
    do: AssetListHelpers.create_folder(socket, name)

  def handle("assets_move_selected_to_folder", %{"folder" => folder, "ids" => ids}, socket, type, refresh) do
    %{schema: schema, upload_root: root} = socket.assigns
    ids = AssetListHelpers.parse_selected_ids(ids)
    absolute = FolderBrowser.absolute_folder(folder, root)

    if ids != [] and AssetListHelpers.folder_under_root?(absolute, root) and
         AssetListHelpers.move_entries_to_folder(socket, schema, ids, folder) == :ok do
      AssetListHelpers.update_list_entries(schema)
      send(self(), {:toast, moved(type, length(ids))})
      clear_selection(schema)
      refresh.(socket)
    else
      socket
    end
  end

  def handle("assets_cut_selected", %{"ids" => ids}, socket, type, _refresh) do
    case AssetListHelpers.parse_selected_ids(ids) do
      [] ->
        socket

      ids ->
        send(self(), {:toast, cut(type, length(ids))})
        clear_selection(socket.assigns.schema)
        assign(socket, :clipboard_ids, ids)
    end
  end

  def handle("assets_paste_selected", _, %{assigns: %{clipboard_ids: []}} = socket, _type, _refresh), do: socket

  def handle("assets_paste_selected", _, socket, type, refresh) do
    %{schema: schema, clipboard_ids: ids, current_folder: folder} = socket.assigns

    if AssetListHelpers.move_entries_to_folder(socket, schema, ids, folder) == :ok do
      AssetListHelpers.update_list_entries(schema)
      label = AssetListHelpers.folder_label(socket.assigns.current_folder_abs, socket.assigns.upload_root)
      send(self(), {:toast, pasted(type, length(ids), label)})

      socket
      |> assign(:clipboard_ids, [])
      |> refresh.()
    else
      socket
    end
  end

  def handle("assets_clear_clipboard", _, socket, _type, _refresh), do: assign(socket, :clipboard_ids, [])

  def handle("sweep_open", _, socket, type, _refresh), do: AssetListHelpers.open_sweep(socket, type)
  def handle("sweep_close", _, socket, _type, _refresh), do: assign(socket, :sweep, nil)
  def handle("sweep_apply", params, socket, _type, refresh), do: refresh.(AssetListHelpers.apply_sweep(socket, params))
  def handle("sweep_undo", _, socket, _type, refresh), do: refresh.(AssetListHelpers.undo_sweep(socket))
  def handle("sweep_dismiss", _, socket, _type, _refresh), do: assign(socket, :sweep_result, nil)

  defp clear_selection(schema) do
    send_update(Content.List, id: AssetListHelpers.listing_id(schema), action: :clear_selection)
  end

  defp cut(:image, count), do: gettext("Cut %{count} images", count: count)
  defp cut(:video, count), do: gettext("Cut %{count} videos", count: count)
  defp cut(:file, count), do: gettext("Cut %{count} files", count: count)

  defp moved(:image, count), do: gettext("Moved %{count} images", count: count)
  defp moved(:video, count), do: gettext("Moved %{count} videos", count: count)
  defp moved(:file, count), do: gettext("Moved %{count} files", count: count)

  defp pasted(:image, count, folder), do: gettext("Moved %{count} images to %{folder}", count: count, folder: folder)
  defp pasted(:video, count, folder), do: gettext("Moved %{count} videos to %{folder}", count: count, folder: folder)
  defp pasted(:file, count, folder), do: gettext("Moved %{count} files to %{folder}", count: count, folder: folder)
end

defmodule BrandoAdmin.Components.PickerFoldersTest do
  # The pickers share their upload paths with the media libraries.
  use Brando.ConnCase, async: true, group: :shared_locks

  alias Brando.Factory
  alias Brando.Files.File, as: MediaFile
  alias Brando.Repo
  alias BrandoAdmin.Components.FilePicker
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.VideoPicker
  alias BrandoAdmin.Images.FolderBrowser

  test "files at the root include unfiled files but exclude files moved outside the target" do
    root = FolderBrowser.folder_id_for("files/default")
    loose = file(nil)
    filed = file(root)
    file(FolderBrowser.folder_id_for("files/default-old"))
    nested = file(FolderBrowser.folder_id_for("files/default/docs"))

    socket = open(FilePicker, selected_files: [loose.id])
    assert socket.assigns.visible_item_ids == [filed.id, loose.id]
    assert socket.assigns.file_count == 2

    {:noreply, socket} = FilePicker.handle_event("go_folder", %{"folder" => "docs"}, socket)
    assert socket.assigns.visible_item_ids == [nested.id]
    assert socket.assigns.selected_files == [loose.id]
    assert socket.assigns.recent_folders_for_root == ["files/default/docs"]
  end

  test "images require an exact folder and use the path only without a stored folder" do
    root = FolderBrowser.folder_id_for("images/site/default")
    filed = image("old/stale.jpg", root)
    legacy = image("images/site/default/cover.jpg", nil)
    image("loose.jpg", nil)
    image("images/site/default/outside.jpg", FolderBrowser.folder_id_for("images/other"))
    nested = image("news/cover.jpg", nil)

    socket = open(ImagePicker, selected_images: [])
    assert socket.assigns.visible_item_ids == [legacy.id, filed.id]
    assert socket.assigns.image_count == 2
    assert socket.assigns.child_folders == ["news"]

    {:noreply, socket} = ImagePicker.handle_event("search_images", %{"search" => "COVER"}, socket)
    assert socket.assigns.visible_item_ids == [legacy.id]
    assert socket.assigns.rendered_count == 1

    {:ok, socket} = ImagePicker.update(%{refresh_images: true, requested_folder: "images/site/default/news"}, socket)
    assert socket.assigns.visible_item_ids == [nested.id]
    assert socket.assigns.current_folder == "news"
  end

  test "videos moved outside the root stay visible there and only uploads supply paths" do
    other = FolderBrowser.folder_id_for("videos/default-old")
    moved = Factory.insert(:upload_video, config_target: "default", folder_id: other, remote_id: "old/stale.mp4")
    provider = Factory.insert(:video, config_target: "default", remote_id: "provider/key")
    upload = Factory.insert(:upload_video, config_target: "default", remote_id: "videos/default/shows/a.mp4")
    FolderBrowser.folder_id_for("videos/default/empty")

    socket = open(VideoPicker, selected_videos: [])
    assert socket.assigns.visible_item_ids == [provider.id, moved.id]
    assert socket.assigns.video_count == 2
    assert socket.assigns.folders == ["", "empty", "shows"]

    FolderBrowser.folder_id_for("videos/default/shows/new")
    {:ok, socket} = VideoPicker.update(%{refresh_videos: true, requested_folder: "shows"}, socket)
    assert socket.assigns.child_folders == ["shows/new"]
    assert socket.assigns.visible_item_ids == [upload.id]

    {:ok, socket} = VideoPicker.update(%{refresh_videos: true, requested_folder: "gone"}, socket)
    assert socket.assigns.current_folder == ""
    assert socket.assigns.visible_item_ids == [provider.id, moved.id]
  end

  defp file(folder_id) do
    Repo.insert!(%MediaFile{filename: "document.pdf", filesize: 1, config_target: "default", folder_id: folder_id})
  end

  defp image(path, folder_id), do: Factory.insert(:image, status: :processed, path: path, folder_id: folder_id)

  # Measure a single opening with filed assets. No form upload target here,
  # which would separately look up or create the destination for an upload.
  defp open(picker, selection) do
    {:ok, socket} =
      picker.mount(%Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, flash: %{}},
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
      })

    params = Map.merge(%{config_target: "default", event_target: nil, multi: true}, Map.new(selection))
    event = Brando.repo().config()[:telemetry_prefix] ++ [:query]
    id = make_ref()
    :ok = :telemetry.attach(id, event, &__MODULE__.folder_query/4, self())

    try do
      {:ok, socket} = picker.update(params, socket)
      assert_received :folder_query
      refute_received :folder_query
      socket
    after
      :telemetry.detach(id)
    end
  end

  def folder_query(_, _, %{source: "media_folders"}, pid) when pid == self(), do: send(pid, :folder_query)
  def folder_query(_, _, _, _), do: :ok
end

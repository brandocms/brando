defmodule BrandoAdmin.Components.PickerFolders do
  @moduledoc """
  Folder state shared by the image, video and file pickers.
  """

  import Phoenix.Component, only: [assign: 2, assign_new: 3]

  alias BrandoAdmin.Images.FolderBrowser

  @max_recent_folders_for_root 5

  def assign_defaults(socket, upload_root) do
    socket
    |> assign_new(:folders, fn -> [""] end)
    |> assign_new(:custom_folders, fn -> [] end)
    |> assign_new(:child_folders, fn -> [] end)
    |> assign_new(:breadcrumbs, fn -> [%{label: "Root", folder: ""}] end)
    |> assign_new(:current_folder, fn -> "" end)
    |> assign_new(:new_folder, fn -> "" end)
    |> assign_new(:show_new_folder_form, fn -> false end)
    |> assign_new(:upload_root, fn -> upload_root end)
    |> assign_new(:recent_folders, fn -> [] end)
    |> assign_new(:recent_folders_for_root, fn -> [] end)
  end

  def assign_folder(socket, entries, upload_root, requested_folder, kind) do
    requested =
      case requested_folder do
        nil -> socket.assigns.current_folder
        folder -> FolderBrowser.relative_folder(folder, upload_root)
      end

    {folders, current, visible} =
      FolderBrowser.browse(entries, upload_root, requested, socket.assigns.custom_folders, kind)

    socket =
      assign(socket,
        upload_root: upload_root,
        folders: folders,
        current_folder: current,
        child_folders: FolderBrowser.child_folders(folders, current),
        breadcrumbs: FolderBrowser.breadcrumbs(current),
        recent_folders_for_root:
          recent_folders_for_root(socket.assigns.recent_folders, upload_root, &folder_under_root?/2)
      )

    {socket, visible}
  end

  @doc """
  Returns up to five recently used folders that sit below `upload_root`,
  normalised and excluding the root itself.

  `under_root?` decides whether a folder belongs to the root.
  """
  def recent_folders_for_root(recent_folders, upload_root, under_root?) do
    recent_folders
    |> Enum.map(&FolderBrowser.normalize_folder/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&under_root?.(&1, upload_root))
    |> Enum.reject(&(FolderBrowser.relative_folder(&1, upload_root) == ""))
    |> Enum.take(@max_recent_folders_for_root)
  end

  @doc "Whether `folder` is `root` or below it. Without a root, any folder is."
  def folder_under_root?(folder, nil), do: not is_nil(FolderBrowser.normalize_folder(folder))

  def folder_under_root?(folder, root) do
    normalized_folder = FolderBrowser.normalize_folder(folder)
    normalized_root = FolderBrowser.normalize_folder(root)

    normalized_folder == normalized_root ||
      String.starts_with?(normalized_folder || "", (normalized_root || "") <> "/")
  end
end

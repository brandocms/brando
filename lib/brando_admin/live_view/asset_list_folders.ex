defmodule BrandoAdmin.LiveView.AssetListFolders do
  @moduledoc false

  alias BrandoAdmin.Images.FolderBrowser
  alias BrandoAdmin.LiveView.AssetListHelpers
  alias Phoenix.Component

  # Return the visible entries separately so the list can discard them
  # once it has the count and upload target.
  def assign(%{assigns: assigns} = socket, entries, folder_filter) do
    root = assigns.upload_root

    folders =
      FolderBrowser.folders_from_entries(entries, root)
      |> Kernel.++(assigns.custom_folders)
      |> Enum.map(&(FolderBrowser.normalize_folder(&1) || ""))
      |> Enum.uniq()
      |> Enum.sort()

    requested = AssetListHelpers.resolve_current_folder(folder_filter, root)
    current = if requested in folders, do: requested, else: ""
    absolute = if current != "", do: FolderBrowser.absolute_folder(current, root)

    socket =
      Component.assign(socket,
        root_folder_ids: FolderBrowser.root_folder_ids(root),
        folders: folders,
        child_folders: FolderBrowser.child_folders(folders, current),
        current_folder: current,
        current_folder_abs: absolute,
        breadcrumbs: FolderBrowser.breadcrumbs(current),
        recent_folders: FolderBrowser.push_recent_folder(assigns.recent_folders, absolute)
      )

    {socket, FolderBrowser.entries_in_folder(entries, current, root)}
  end

  def folder_id_for(%{assigns: assigns}, folder) do
    FolderBrowser.folder_id_for(folder, assigns.upload_root, assigns.current_user, assigns.schema)
  end

  # File and video roots list unfiled entries alongside those in the root's own folder.
  def visible_count(%{assigns: %{current_folder: "", root_folder_ids: ids}}, entries, _visible) do
    Enum.count(entries, &(is_nil(&1.folder_id) or &1.folder_id in ids))
  end

  def visible_count(_socket, _entries, visible), do: length(visible)

  # Images and files inherit the most common target here, then the deepest
  # matching upload path among the library's targets, in listing order.
  def config_target(%{assigns: assigns}, entries, visible, get_config) do
    most_common_target(visible) || target_by_path(assigns, entries, get_config) || "default"
  end

  defp most_common_target(entries) do
    entries |> config_targets() |> Enum.frequencies() |> best_target()
  end

  defp target_by_path(assigns, entries, get_config) do
    folder = FolderBrowser.normalize_folder(assigns.current_folder_abs)
    root = FolderBrowser.normalize_folder(assigns.upload_root)

    if folder && root && folder != root do
      matches =
        for target <- Enum.uniq(config_targets(entries)),
            path = upload_path(target, get_config),
            folder == path or String.starts_with?(folder, path <> "/"),
            do: {target, String.length(path)}

      best_target(matches)
    end
  end

  defp best_target(candidates) do
    {target, _} = Enum.max_by(candidates, fn {_target, score} -> score end, fn -> {nil, 0} end)
    target
  end

  defp config_targets(entries) do
    for %{config_target: target} <- entries,
        is_binary(target),
        trimmed = String.trim(target),
        trimmed != "",
        do: trimmed
  end

  defp upload_path(target, get_config) do
    case get_config.(%{config_target: target}) do
      {:ok, cfg} -> FolderBrowser.normalize_folder(cfg.upload_path)
      _ -> nil
    end
  end
end

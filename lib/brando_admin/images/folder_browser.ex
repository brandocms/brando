defmodule BrandoAdmin.Images.FolderBrowser do
  @moduledoc false

  import Ecto.Query, only: [limit: 2, select: 3, where: 3]

  alias Brando.Images
  alias Brando.Media.Folder
  alias Brando.Repo

  @max_recent_folders 5
  @default_scope "images"

  def upload_root(config_target) do
    resolved_target =
      config_target
      |> normalize_config_target()
      |> Kernel.||("default")

    case Images.get_config_for(%{config_target: resolved_target}) do
      {:ok, %{upload_path: upload_path}} -> normalize_folder(upload_path)
      _ -> normalize_folder("images/default")
    end
  end

  def normalize_folder(nil), do: nil

  def normalize_folder(folder) when is_binary(folder) do
    folder
    |> String.trim()
    |> String.replace("\\", "/")
    |> String.split("/", trim: true)
    |> Enum.reject(&(&1 in [".", ".."]))
    |> Enum.join("/")
    |> case do
      "" -> nil
      cleaned -> cleaned
    end
  end

  def scope_for(upload_root), do: normalize_folder(upload_root) || @default_scope

  def absolute_folder(nil, upload_root), do: normalize_folder(upload_root)
  def absolute_folder("", upload_root), do: normalize_folder(upload_root)

  def absolute_folder(folder, upload_root) do
    normalized_root = normalize_folder(upload_root)
    normalized_folder = normalize_folder(folder)

    cond do
      is_nil(normalized_folder) ->
        normalized_root

      is_nil(normalized_root) ->
        normalized_folder

      normalized_folder == normalized_root ->
        normalized_root

      String.starts_with?(normalized_folder, normalized_root <> "/") ->
        normalized_folder

      true ->
        Path.join(normalized_root, normalized_folder)
        |> normalize_folder()
    end
  end

  def relative_folder(nil, _upload_root), do: ""
  def relative_folder("", _upload_root), do: ""

  def relative_folder(folder, upload_root) do
    normalized_root = normalize_folder(upload_root)
    normalized_folder = normalize_folder(folder)

    cond do
      is_nil(normalized_folder) ->
        ""

      is_nil(normalized_root) ->
        normalized_folder

      normalized_folder == normalized_root ->
        ""

      String.starts_with?(normalized_folder, normalized_root <> "/") ->
        String.replace_prefix(normalized_folder, normalized_root <> "/", "")

      true ->
        normalized_folder
    end
  end

  @doc """
  Lists folders and visible picker entries for a relative folder request.
  An unknown folder falls back to the root, whose visibility rules depend
  on the kind of asset. The caller supplies entries already in scope.
  """
  def browse(entries, upload_root, requested, custom_folders, kind) when kind in [:image, :file, :video] do
    root = normalize_folder(upload_root)
    # Listing empty folders already needs every stored path. Use that same
    # read to resolve entry IDs and filter the original rows.
    paths = folder_paths(Folder)

    folders =
      entries
      |> folder_names(root, paths, kind)
      |> Kernel.++(custom_folders)
      |> Enum.map(&(normalize_folder(&1) || ""))
      |> Enum.uniq()
      |> Enum.sort()

    current = if requested in folders, do: requested, else: ""
    {folders, current, entries_in_folder(entries, current, root, paths, kind)}
  end

  def folders_from_entries(entries, upload_root) do
    entries
    |> folder_names(normalize_folder(upload_root), folder_paths(Folder), :path)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp folder_names(entries, root, paths, kind) do
    occupied =
      entries
      |> Enum.map(fn entry -> paths[Map.get(entry, :folder_id)] || legacy_folder(entry, kind, root) end)
      |> Enum.uniq()
      |> Enum.map(&normalize_folder/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(&folder_under_root?(&1, root))
      |> Enum.flat_map(&folder_prefixes(&1, root))

    # Only occupied paths imply their parent folders.
    stored = for {_, path} <- paths, path && folder_under_root?(path, root), do: path
    relative = (stored ++ occupied) |> Enum.uniq() |> Enum.map(&relative_folder(&1, root))
    ["" | relative]
  end

  @doc """
  Ids of stored folders that resolve to `upload_root` itself. Entries in them
  belong at the root, alongside entries without a folder: the video backfill
  filed every video under its config's upload path, which is also the root of
  the video list.
  """
  def root_folder_ids(upload_root) do
    case normalize_folder(upload_root) do
      nil ->
        []

      root ->
        Folder
        |> select([f], {f.id, f.scope, f.path})
        |> Repo.all()
        |> Enum.filter(fn {_id, scope, path} -> absolute_folder(path, scope) == root end)
        |> Enum.map(fn {id, _scope, _path} -> id end)
    end
  end

  def child_folders(folders, current_folder) do
    current = normalize_folder(current_folder) || ""

    prefix =
      if current == "" do
        ""
      else
        current <> "/"
      end

    folders
    |> Enum.map(&(normalize_folder(&1) || ""))
    |> Enum.filter(&String.starts_with?(&1, prefix))
    |> Enum.reject(&(&1 == current))
    |> Enum.map(&String.replace_prefix(&1, prefix, ""))
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&(String.split(&1, "/", parts: 2) |> hd()))
    |> Enum.map(fn child ->
      if current == "", do: child, else: current <> "/" <> child
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def breadcrumbs(current_folder) do
    current = normalize_folder(current_folder) || ""

    if current == "" do
      [%{label: "Root", folder: ""}]
    else
      segments = String.split(current, "/", trim: true)

      [%{label: "Root", folder: ""}]
      |> Kernel.++(
        Enum.scan(segments, fn segment, acc -> "#{acc}/#{segment}" end)
        |> Enum.with_index()
        |> Enum.map(fn {folder, idx} ->
          %{label: Enum.at(segments, idx), folder: folder}
        end)
      )
    end
  end

  def entries_in_folder(entries, current_folder, upload_root) do
    entries_in_folder(entries, current_folder, normalize_folder(upload_root), paths_for_entries(entries), :path)
  end

  defp entries_in_folder(entries, current_folder, root, paths, kind) do
    current = normalize_folder(current_folder) || ""
    target = if current == "", do: root, else: absolute_folder(current, root)

    filter_entries(entries, paths, root, kind, fn folder, id ->
      folder == target or (current == "" and include_at_root?(kind, folder, id, root))
    end)
  end

  # Pre-folder files have no ID. Videos filed elsewhere in the library
  # must also stay in reach of the field they were added for.
  defp include_at_root?(:file, _folder, id, _root), do: is_nil(id)
  defp include_at_root?(:video, folder, _id, root), do: outside_root?(folder, root)
  defp include_at_root?(_, _, _, _), do: false

  @doc """
  Entries with no folder, or a folder outside `upload_root`. A picker lists
  them at its root, so an entry filed outside the picker's root stays in reach.
  """
  def entries_outside_root(entries, upload_root) do
    root = normalize_folder(upload_root)
    filter_entries(entries, paths_for_entries(entries), root, :path, fn folder, _ -> outside_root?(folder, root) end)
  end

  defp outside_root?(folder, root), do: is_nil(folder) or not folder_under_root?(folder, root)

  defp filter_entries(entries, paths, root, kind, matches?) do
    by_id = Map.new(paths, fn {id, path} -> {id, path && matches?.(normalize_folder(path), id)} end)

    Enum.filter(entries, fn entry ->
      id = Map.get(entry, :folder_id)

      # A known folder that didn't match wins over a stale path.
      case by_id[id] do
        nil -> matches?.(normalize_folder(legacy_folder(entry, kind, root)), id)
        match -> match
      end
    end)
  end

  def push_recent_folder(recent_folders, folder) do
    normalized = normalize_folder(folder)

    if is_nil(normalized) do
      recent_folders || []
    else
      [normalized | Enum.reject(recent_folders || [], &(&1 == normalized))]
      |> Enum.take(@max_recent_folders)
    end
  end

  def create_folder(folder, upload_root \\ nil) do
    case storage_location(folder, upload_root) do
      nil ->
        {:error, :invalid_folder}

      {scope, relative} ->
        case ensure_folder(scope, relative) do
          {:ok, _folder} -> {:ok, absolute_folder(relative, scope)}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  def folder_id_for(folder, upload_root \\ nil) do
    case storage_location(folder, upload_root) do
      nil ->
        nil

      {scope, relative} ->
        case ensure_folder(scope, relative) do
          {:ok, folder} -> folder.id
          _ -> nil
        end
    end
  end

  @doc """
  The id of the stored folder `folder` for a screen showing it to `actor`.
  Drawing a folder is reading: it is created if need be only for someone
  who may add or organize `schema` assets (`:create` or `:update`). For
  anyone else a folder not stored yet is nil, and shows empty.
  """
  def folder_id_for(folder, upload_root, actor, schema) do
    if may_add_folders?(actor, schema),
      do: folder_id_for(folder, upload_root),
      else: find_folder_id(folder, upload_root)
  end

  defp may_add_folders?(nil, _schema), do: false

  defp may_add_folders?(actor, schema),
    do: Enum.any?([:create, :update], &(Brando.Authorization.Boundary.authorize(actor, &1, schema) == :ok))

  @doc """
  The id of the stored folder `folder` (relative to `upload_root`, or
  absolute), or nil. Unlike `folder_id_for/2` it never creates one.
  """
  def find_folder_id(folder, upload_root \\ nil) do
    with {scope, relative} <- storage_location(folder, upload_root),
         %Folder{id: id} <- get_folder(scope, relative),
         do: id,
         else: (_ -> nil)
  end

  # Folders are stored under the top-level scope ("images", "videos") with
  # the rest as their path, whoever creates them. `folder` is relative to
  # `upload_root` or already absolute. Pickers are rooted at a field's upload
  # path ("images/site/default"), and storing their folders under that as the
  # scope made a second tree the library couldn't see.
  defp storage_location(folder, upload_root) do
    absolute = absolute_folder(folder, upload_root)
    scope = storage_scope(absolute || upload_root)

    case absolute |> relative_folder(scope) |> normalize_folder() do
      nil -> nil
      relative -> {scope, relative}
    end
  end

  defp storage_scope(folder) do
    case normalize_folder(folder) do
      nil -> @default_scope
      normalized -> normalized |> String.split("/") |> hd()
    end
  end

  def folder_path_for_id(folder_id, upload_root \\ nil)

  def folder_path_for_id(nil, _upload_root), do: ""
  def folder_path_for_id("", _upload_root), do: ""

  def folder_path_for_id(folder_id, upload_root) do
    root = scope_for(upload_root)

    # Absolute, so a folder stored under the top-level scope and one stored
    # the older way, under a picker's upload root, both resolve.
    with id when is_integer(id) <- parse_folder_id(folder_id),
         %Folder{scope: scope, path: path} <- Repo.get(Folder, id),
         absolute when is_binary(absolute) <- absolute_folder(path, scope),
         true <- folder_under_root?(absolute, root) do
      relative_folder(absolute, root)
    else
      _ -> ""
    end
  end

  defp directory_from_path(path) when is_binary(path) do
    case Path.dirname(path) do
      "." -> nil
      dir -> dir
    end
  end

  defp folder_under_root?(_folder, nil), do: true
  defp folder_under_root?(folder, root), do: folder == root or String.starts_with?(folder, root <> "/")

  defp folder_prefixes(folder, nil) do
    segments = String.split(folder, "/", trim: true)
    Enum.scan(segments, fn segment, acc -> "#{acc}/#{segment}" end)
  end

  defp folder_prefixes(folder, root) do
    relative = relative_folder(folder, root)
    segments = String.split(relative, "/", trim: true)

    [root | Enum.scan(segments, root, fn segment, acc -> "#{acc}/#{segment}" end)]
  end

  defp legacy_folder(entry, kind, root) do
    case entry_path(entry, kind) do
      path when is_binary(path) -> path |> directory_from_path() |> normalize_legacy_folder_path(root)
      _ -> nil
    end
  end

  # Only uploads store a path in the remote ID. Provider IDs may also contain slashes.
  defp entry_path(%{type: :upload, remote_id: path}, :video), do: path
  defp entry_path(%{path: path}, kind) when kind in [:image, :path], do: path
  defp entry_path(_, _), do: nil

  defp normalize_legacy_folder_path(nil, _upload_root), do: nil

  defp normalize_legacy_folder_path(folder, upload_root) do
    normalized_folder = normalize_folder(folder)
    normalized_root = normalize_folder(upload_root)

    cond do
      is_nil(normalized_folder) ->
        nil

      is_nil(normalized_root) ->
        normalized_folder

      normalized_folder == normalized_root ->
        normalized_folder

      String.starts_with?(normalized_folder, normalized_root <> "/") ->
        normalized_folder

      true ->
        absolute_folder(normalized_folder, normalized_root)
    end
  end

  defp paths_for_entries(entries) do
    ids = for %{folder_id: id} <- entries, is_integer(id), uniq: true, do: id
    if ids == [], do: %{}, else: folder_paths(where(Folder, [f], f.id in ^ids))
  end

  defp folder_paths(query) do
    query
    |> select([f], {f.id, f.scope, f.path})
    |> Repo.all()
    |> Map.new(fn {id, scope, path} -> {id, absolute_folder(path, scope)} end)
  end

  defp ensure_folder(scope, path) do
    segments = String.split(path, "/", trim: true)

    Enum.reduce_while(segments, {:ok, nil, ""}, fn segment, {:ok, parent, parent_path} ->
      folder_path =
        case parent_path do
          "" -> segment
          path -> path <> "/" <> segment
        end

      case get_folder(scope, folder_path) do
        %Folder{} = folder ->
          {:cont, {:ok, folder, folder_path}}

        nil ->
          attrs = %{scope: scope, name: segment, path: folder_path, parent_id: parent && parent.id}

          insert_or_get_folder(scope, attrs, folder_path)
      end
    end)
    |> case do
      {:ok, %Folder{} = folder, _path} -> {:ok, folder}
      {:error, reason} -> {:error, reason}
    end
  end

  defp get_folder(scope, path) do
    Folder
    |> where([f], f.scope == ^scope and f.path == ^path)
    |> limit(1)
    |> Repo.one()
  end

  defp insert_or_get_folder(scope, attrs, folder_path) do
    case %Folder{} |> Folder.changeset(attrs) |> Repo.insert() do
      {:ok, folder} ->
        {:cont, {:ok, folder, folder_path}}

      {:error, _changeset} ->
        case get_folder(scope, folder_path) do
          %Folder{} = folder -> {:cont, {:ok, folder, folder_path}}
          nil -> {:halt, {:error, :create_failed}}
        end
    end
  end

  defp parse_folder_id(folder_id) when is_integer(folder_id), do: folder_id

  defp parse_folder_id(folder_id) when is_binary(folder_id) do
    case Integer.parse(folder_id) do
      {id, ""} -> id
      _ -> nil
    end
  end

  defp parse_folder_id(_), do: nil

  defp normalize_config_target(nil), do: nil
  defp normalize_config_target(config_target) when is_binary(config_target), do: config_target
  defp normalize_config_target(%{config_target: config_target}), do: normalize_config_target(config_target)

  defp normalize_config_target({type, schema, :function, function_name}) do
    "#{type}:#{inspect(schema)}:function:#{function_name}"
  end

  defp normalize_config_target({type, schema, field}) do
    "#{type}:#{inspect(schema)}:#{field}"
  end

  defp normalize_config_target(_), do: nil
end

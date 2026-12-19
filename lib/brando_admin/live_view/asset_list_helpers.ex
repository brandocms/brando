defmodule BrandoAdmin.LiveView.AssetListHelpers do
  @moduledoc """
  Shared folder browsing and utility functions for asset list LiveViews
  (ImageListLive, FileListLive, VideoListLive).
  """

  require Phoenix.LiveView

  use Gettext, backend: Brando.Gettext

  alias Brando.Authorization.Boundary
  alias Brando.Media.Folders
  alias BrandoAdmin.Components.Assets.SortByUse
  alias BrandoAdmin.Images.FolderBrowser
  alias BrandoAdmin.Media.Sweep
  alias Phoenix.Component

  @doc "Navigates to the parent folder by patching the URL filter."
  def go_parent(%{assigns: %{current_folder: ""}} = socket), do: socket

  def go_parent(socket) do
    parent =
      socket.assigns.current_folder
      |> String.split("/", trim: true)
      |> Enum.drop(-1)
      |> Enum.join("/")

    open_folder(socket, parent)
  end

  @doc """
  Creates a new folder and navigates to it. Organizing the library takes
  `:update` on the view's asset schema.
  """
  def create_folder(socket, folder_name) do
    cleaned = FolderBrowser.normalize_folder(folder_name)

    if cleaned && Boundary.authorize(socket.assigns.current_user, :update, socket.assigns.schema) == :ok do
      absolute =
        if socket.assigns.current_folder in ["", nil] do
          cleaned
        else
          Path.join(socket.assigns.current_folder, cleaned)
        end
        |> FolderBrowser.normalize_folder()

      case FolderBrowser.create_folder(absolute, socket.assigns.upload_root) do
        {:ok, _folder} ->
          folder_id = FolderBrowser.folder_id_for(absolute, socket.assigns.upload_root)

          socket
          |> Component.assign(:custom_folders, Enum.uniq([absolute | socket.assigns.custom_folders]))
          |> Component.assign(:show_new_folder_form, false)
          |> Component.assign(:new_folder, "")
          |> patch_folder_filter(folder_id)

        {:error, _reason} ->
          socket
      end
    else
      socket
    end
  end

  @doc """
  The id of the folder to open from a client-named `folder`. It is created
  if need be only for someone who may organize the library: opening a
  folder is reading.
  """
  def folder_id_to_open(socket, folder) do
    if Boundary.authorize(socket.assigns.current_user, :update, socket.assigns.schema) == :ok,
      do: FolderBrowser.folder_id_for(folder, socket.assigns.upload_root),
      else: FolderBrowser.find_folder_id(folder, socket.assigns.upload_root)
  end

  @doc """
  Opens `folder` (relative to the upload root, "" for the root) by its stored
  id (`folder_id_to_open/2`). A folder not stored, known only by its assets'
  paths, is opened by its path (`filter:folder_path`), so a user who may not
  store it still can. The root opens as `root`, which lists its loose assets
  too: its folder record's id would list only that record's. A search
  (`filter:path`, `filter:filename`) stays on.
  """
  def open_folder(socket, folder, opts \\ [])
  def open_folder(socket, folder, opts) when folder in [nil, ""], do: patch_folder_filter(socket, nil, opts)

  def open_folder(socket, folder, opts) do
    case folder_id_to_open(socket, folder) do
      nil ->
        absolute = FolderBrowser.absolute_folder(folder, socket.assigns.upload_root)
        patch_filter(socket, "filter:folder_path", absolute, opts)

      folder_id ->
        patch_folder_filter(socket, folder_id, opts)
    end
  end

  @doc "Patches the URL to filter by the given folder."
  def patch_folder_filter(socket, folder, opts \\ []) do
    patch_filter(socket, "filter:folder_id", if(is_nil(folder), do: "root", else: to_string(folder)), opts)
  end

  defp patch_filter(socket, key, value, opts) do
    uri = socket.assigns.uri
    current_params = URI.decode_query(uri.query || "")

    new_params =
      current_params
      |> Map.drop(["filter:folder_path", "filter:folder_id", "page" | Keyword.get(opts, :drop, [])])
      |> Map.put(key, value)
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> URI.encode_query()

    to =
      if new_params == "" do
        uri.path
      else
        uri.path <> "?" <> new_params
      end

    Phoenix.LiveView.push_patch(socket, to: to, replace: Keyword.get(opts, :replace, false))
  end

  @doc """
  The folder `params` name: a stored folder's id (`filter:folder_id`, or
  `root` or `all`), or the absolute path of a folder known only by its
  assets' paths (`filter:folder_path`). The search the listing applies
  (`filter:path` in the Images and Videos libraries) never names one.
  """
  def folder_filter(params) when is_map(params), do: params["filter:folder_id"] || params["filter:folder_path"]

  @doc """
  Brings a link in the shape the libraries used before the search and the
  folder had parameters of their own up to date: a folder known by its path
  was `filter:path`, which is also the Images and Videos search. Such a link
  is `filter:path` alone, with the absolute path of a folder under the
  upload root (`open_folder/3` wrote nothing else there) that the library
  knows (`:folders`), and opens that folder as `open_folder/3` does,
  replacing the URL. A search inside a folder, or for anything else (an
  asset's own path), stays a search.

  Only the URL the library opens at is read so: a search typed in the
  library that happens to be a folder's absolute path is a search, until a
  reload or reconnect opens that URL again, which can't be told from an old
  link. Returns
  `{:patched, socket}`, or `{:ok, socket}` for a URL that is up to date.
  """
  def upgrade_folder_link(socket, params) do
    first? = !socket.assigns[:folder_link_checked?]
    socket = Component.assign(socket, :folder_link_checked?, true)

    with true <- first?,
         path when is_binary(path) <- params["filter:path"],
         nil <- folder_filter(params),
         true <- under_root?(path, socket.assigns.upload_root),
         folder = FolderBrowser.relative_folder(path, socket.assigns.upload_root),
         true <- folder in socket.assigns.folders do
      {:patched, open_folder(socket, folder, drop: ["filter:path"], replace: true)}
    else
      _ -> {:ok, socket}
    end
  end

  defp under_root?(path, upload_root) do
    root = FolderBrowser.normalize_folder(upload_root)
    folder = FolderBrowser.normalize_folder(path)
    is_binary(root) and is_binary(folder) and String.starts_with?(folder, root <> "/")
  end

  @doc "Resolves a folder filter parameter to a relative folder path."
  def resolve_current_folder(folder_filter, upload_root) do
    cond do
      is_nil(folder_filter) or folder_filter in ["", "root", "all"] ->
        ""

      is_integer(folder_filter) ->
        FolderBrowser.folder_path_for_id(folder_filter, upload_root)

      is_binary(folder_filter) ->
        case Integer.parse(folder_filter) do
          {folder_id, ""} ->
            FolderBrowser.folder_path_for_id(folder_id, upload_root)

          _ ->
            FolderBrowser.relative_folder(folder_filter, upload_root) || ""
        end

      true ->
        ""
    end
  end

  @doc "A library folder relative to its upload root, or the root itself."
  def folder_label(folder, upload_root) do
    case FolderBrowser.relative_folder(folder, upload_root) do
      "" -> "Root"
      relative -> relative
    end
  end

  @doc "Parses selected entry IDs from various input formats."
  def parse_selected_ids(ids) when is_list(ids) do
    ids
    |> Enum.map(&parse_int/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  def parse_selected_ids(ids) when is_binary(ids) do
    case Jason.decode(ids) do
      {:ok, parsed} -> parse_selected_ids(parsed)
      _ -> []
    end
  end

  def parse_selected_ids(_), do: []

  @doc "Checks whether a folder path is within the upload root."
  def folder_under_root?(folder, upload_root) do
    normalized_folder = FolderBrowser.normalize_folder(folder)
    normalized_root = FolderBrowser.normalize_folder(upload_root)

    normalized_folder == normalized_root ||
      String.starts_with?(normalized_folder || "", (normalized_root || "") <> "/")
  end

  @doc """
  Moves the `schema_module` entries `ids` to `folder` (relative to the upload
  root, created if need be) as the view's user, who needs `:update` on
  `schema_module` (`Brando.Media.Folders.move/4`). Returns `:ok`, or says the
  user may not and returns `{:error, :forbidden}`.
  """
  def move_entries_to_folder(socket, schema_module, ids, folder) when is_list(ids) do
    folder_id = fn -> FolderBrowser.folder_id_for(folder, socket.assigns.upload_root) end

    case Folders.move(schema_module, ids, folder_id, socket.assigns.current_user) do
      {:ok, _moved} ->
        :ok

      {:error, reason} ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        {:error, reason}
    end
  end

  @doc "Broadcasts a listing update for the given schema."
  def update_list_entries(schema) do
    topic = Brando.Tenant.Topic.scoped("brando:listing:content_listing_#{schema}_default")
    Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {schema, [:entries, :updated], []})
  end

  @doc "Returns the listing component ID for a schema."
  def listing_id(schema), do: "content_listing_#{schema}_default"

  @doc """
  Adds default folder filter to listing params.

  `filter:folder_id=all` lists every library folder and the root, leaving out
  hidden folders as the library always does: the command palette's "Images
  matching …" links search the whole library that way.
  """
  def list_params(params, root_folder_ids \\ []) when is_map(params) do
    case Map.get(params, "filter:folder_id") do
      "all" -> Map.put(params, "filter:folder_id", {:library, Brando.Media.Folders.hidden_folder_ids()})
      folder when folder in [nil, "", "root"] -> Map.put(params, "filter:folder_id", {:root, root_folder_ids})
      _ -> params
    end
  end

  @all_folders_filters ~w(path filename unused)

  @doc """
  Marks the library as listing all folders (`filter:folder_id=all`) and puts
  the number of assets it lists in `count_key`, for the folder header. `list`
  is the context's list function, such as `&Brando.Images.list_images/1`.
  """
  def assign_all_folders(socket, params, list, count_key) do
    if Map.get(params, "filter:folder_id") == "all" do
      filter =
        params
        |> list_params()
        |> Enum.flat_map(fn
          {"filter:folder_id", value} ->
            [{:folder_id, value}]

          {"filter:" <> key, value} when key in @all_folders_filters and value not in [nil, ""] ->
            [{String.to_existing_atom(key), value}]

          _ ->
            []
        end)
        |> Map.new()

      {:ok, entries} = list.(%{filter: filter, select: [:id]})

      socket
      |> Component.assign(:all_folders?, true)
      |> Component.assign(count_key, length(entries))
    else
      Component.assign(socket, :all_folders?, false)
    end
  end

  # "Sort by use" and "Delete unused" (see `BrandoAdmin.Media.Sweep` and
  # `BrandoAdmin.Components.Assets.SortByUse`). The LiveView keeps `:sweep`
  # (the open preview) and `:sweep_result` (what Undo puts back), and redraws
  # its folder state after each call.

  @doc """
  Opens the preview of sorting the current folder's `asset_type` assets. At
  the root, the root's loose assets (`Sweep.plan/2` with `:root`), which the
  image library does not sort.
  """
  def open_sweep(socket, asset_type) do
    # A preview moves nothing, and a folder not stored yet has nothing to sort
    folder =
      case socket.assigns.current_folder do
        "" -> :root
        current -> FolderBrowser.find_folder_id(current, socket.assigns.upload_root)
      end

    case Sweep.plan(asset_type, folder) do
      {:ok, plan} -> Component.assign(socket, :sweep, %{plan: plan, samples: Sweep.samples(plan)})
      {:error, _} -> socket
    end
  end

  @doc """
  Moves what the preview's form keeps (`include[key]`, `name[key]`) and keeps
  the result for Undo. Without an open preview, nothing happens.
  """
  def apply_sweep(%{assigns: %{sweep: %{plan: plan}}} = socket, params) do
    included = params |> Map.get("include", %{}) |> Enum.filter(&(elem(&1, 1) == "true")) |> Enum.map(&elem(&1, 0))
    {:ok, result} = Sweep.apply(plan, only: included, names: Map.get(params, "name", %{}))
    update_list_entries(socket.assigns.schema)

    socket
    |> Component.assign(:sweep, nil)
    |> Component.assign(:sweep_result, if(result.moved > 0, do: result))
  end

  def apply_sweep(socket, _params), do: socket

  @doc "Puts back what the last sort moved, with a toast."
  def undo_sweep(%{assigns: %{sweep_result: %{asset_type: asset_type} = result}} = socket) do
    {:ok, count} = Sweep.undo(result)
    update_list_entries(socket.assigns.schema)
    send(self(), {:toast, SortByUse.moved_back(asset_type, count)})
    Component.assign(socket, :sweep_result, nil)
  end

  def undo_sweep(socket), do: socket

  @doc "Whether the listing's \"Not in use\" filter is on."
  def unused_filter?(params), do: Map.get(params || %{}, "filter:unused") in ["true", true]

  @doc """
  Whether `params` search the listing: a text filter of `schema`'s listing
  (the Images "Path" and "Config target", the Videos "Title or source", the
  Files "Filename") holds something. The listing then shows only the
  matching assets, while Sort by use would sort the whole folder.
  """
  def search_active?(params, schema) do
    params = params || %{}
    Enum.any?(search_keys(schema), &(Map.get(params, &1) not in [nil, ""]))
  end

  defp search_keys(schema) do
    listing = Enum.find(schema.__listings__(), &(&1.name == :default))
    for %{key: key, type: :text} <- listing.filters, do: "filter:" <> key
  end

  @doc """
  Whether the listing shows the folder the header names (`current_folder`,
  "" for the root). A folder filter the library can't resolve (deleted,
  hidden, another library's) heads the page as the root, while the listing
  still filters on that folder.
  """
  def folder_listed?(params, "") do
    params = params || %{}
    Map.get(params, "filter:folder_id") in [nil, "", "root"] and Map.get(params, "filter:folder_path") in [nil, ""]
  end

  def folder_listed?(_params, _current_folder), do: true

  @doc """
  The filter the library's listing applies for `params`: every `filter:`
  parameter, as `Content.List` passes them on, with the folder as
  `list_params/2` resolves it.
  """
  def listing_filter(params, root_folder_ids) do
    params
    |> list_params(root_folder_ids)
    |> Enum.flat_map(fn
      {"filter:" <> key, value} ->
        try do
          [{String.to_existing_atom(key), value}]
        rescue
          ArgumentError -> []
        end

      _ ->
        []
    end)
    |> Map.new()
  end

  @doc """
  With the "Not in use" filter on, keeps the ids of the unused assets the
  listing shows (`:unused_ids`) and their number (`:unused_count`): what the
  Delete unused confirmation offers. `list` is the context's list function.
  """
  def assign_unused_count(socket, params, list) do
    ids = if unused_filter?(params), do: listed_ids(socket, params, list), else: []

    socket
    |> Component.assign(:unused_ids, ids)
    |> Component.assign(:unused_count, length(ids))
  end

  @doc """
  Recounts what the header shows after a change, as `handle_params` does:
  the unused assets (`assign_unused_count/3`) and, in the "All folders"
  view, everything it lists (`assign_all_folders/4`).
  """
  def refresh_counts(socket, list, count_key) do
    params = socket.assigns[:params] || %{}

    socket
    |> assign_unused_count(params, list)
    |> assign_all_folders(params, list, count_key)
  end

  @doc """
  Deletes the unused assets the confirmation offered (`:unused_ids`) that
  the listing still shows as unused: one used or moved away since stays, and
  one added since is not deleted unseen. Runs in the background
  (`:delete_unused`); the LiveView passes the result to
  `finish_delete_unused/2` from its `handle_async/3`.

  Images are soft deleted in one go; videos and files one by one through
  their delete mutation, as the listing's Delete does, which checks the
  user's permission and removes a video's remote copy when its provider
  deletes on delete.
  """
  def delete_unused(%{assigns: %{deleting_unused?: true}} = socket, _asset_type, _list), do: socket

  def delete_unused(socket, asset_type, list) do
    still_unused = MapSet.new(listed_ids(socket, socket.assigns.params, list))
    ids = Enum.filter(socket.assigns.unused_ids, &MapSet.member?(still_unused, &1))
    user = socket.assigns.current_user

    # The task works as this process would: in its site and environment,
    # with its authorization scope, and in the E2E server's test sandbox.
    scope = Boundary.current_scope()
    parent = self()

    work =
      Brando.Tenant.capture_context(fn ->
        if Application.get_env(Brando.config(:otp_app), :sql_sandbox),
          do: Ecto.Adapters.SQL.Sandbox.allow(Brando.Repo.repo(), parent, self())

        Boundary.with_scope(scope, fn -> {asset_type, delete_assets(asset_type, ids, user)} end)
      end)

    socket
    |> Component.assign(:deleting_unused?, true)
    |> Phoenix.LiveView.start_async(:delete_unused, work)
  end

  @doc "Reports what `delete_unused/3` did and refreshes the listing."
  def finish_delete_unused(socket, result) do
    message =
      case result do
        {:ok, {asset_type, count}} -> SortByUse.deleted(asset_type, count)
        {:exit, _reason} -> SortByUse.delete_failed()
      end

    update_list_entries(socket.assigns.schema)
    send(self(), {:toast, message})
    Component.assign(socket, :deleting_unused?, false)
  end

  defp delete_assets(:image, ids, user) do
    case Brando.Images.delete_images(ids, user) do
      {:error, _} -> 0
      {count, _} -> count
    end
  end

  defp delete_assets(:video, ids, user), do: Enum.count(ids, &match?({:ok, _}, Brando.Videos.delete_video(&1, user)))
  defp delete_assets(:file, ids, user), do: Enum.count(ids, &match?({:ok, _}, Brando.Files.delete_file(&1, user)))

  defp listed_ids(socket, params, list) do
    {:ok, entries} = list.(%{filter: listing_filter(params, socket.assigns.root_folder_ids), select: [:id]})
    Enum.map(entries, & &1.id)
  end

  @doc "Toggles children row visibility for the navigation component and legacy child buttons."
  def toggle_children_row(socket) do
    %{fields: child_fields, singular: singular, entry: %{id: id}} = socket.assigns
    row_id = "list-row-#{singular}-#{id}"

    Phoenix.LiveView.send_update(BrandoAdmin.Components.Content.List.Row,
      id: row_id,
      show_children: !socket.assigns.active,
      child_fields: child_fields
    )

    Phoenix.Component.assign(socket, :active, !socket.assigns.active)
  end

  defp parse_int(value) when is_integer(value), do: value

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} -> id
      _ -> nil
    end
  end

  defp parse_int(_), do: nil
end

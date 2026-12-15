defmodule Brando.Media.OrphanCleanup do
  @moduledoc """
  Conservatively removes local media files that no environment references.

  An asset row is local to an environment schema while the underlying file is
  shared by every environment for the site. Cleanup therefore builds one union
  of image and file paths across all current environment schemas before it
  considers deleting anything. A final check protects paths still present
  in rendered HTML and recovery copies, including superseded generations.
  If any environment can't be inspected, the run fails without deleting files.

  An install without tenancy has one schema and one media root: `run(nil)`
  reads the image and file rows of the repo's own schema.

  A soft-deleted row still references its files, so an image in the trash can
  be restored with them. Purging the row releases its claim on the files.

  Only regular files below the managed `images`, `videos`, `files`,
  `brando-images` and `brando-private` directories are candidates. Symlinks, SVG files, dotfiles, and files newer
  than the grace period are never removed. Pass `dry_run: true` to inspect the result.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Files.File, as: MediaFile
  alias Brando.Images.Image
  alias Brando.Media.RenderedPaths
  alias Brando.Sites.Site
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Tenant.Storage

  @managed_directories ~w(images videos files brando-images brando-private)
  @default_grace_seconds :timer.hours(24) |> div(1_000)

  @type report :: %{
          root: String.t(),
          referenced_count: non_neg_integer(),
          candidate_count: non_neg_integer(),
          deleted: [String.t()],
          dry_run: boolean()
        }

  @doc """
  Removes files not referenced by any environment schema for `site`, or, with
  `nil` for an install without tenancy, by the repo's own schema.

  Options:

    * `:dry_run` — report orphan paths without deleting them (default `false`)
    * `:older_than_seconds` — minimum file age (default 24 hours)
    * `:media_root` — override the site media root, primarily for operations
      tooling and tests
  """
  @spec run(Site.t() | nil, keyword()) :: {:ok, report()} | {:error, term()}
  def run(site, opts \\ [])

  def run(site, opts) when is_struct(site, Site) or is_nil(site) do
    dry_run? = Keyword.get(opts, :dry_run, false)
    grace_seconds = Keyword.get(opts, :older_than_seconds, @default_grace_seconds)
    root = Keyword.get_lazy(opts, :media_root, fn -> media_root(site) end) |> Path.expand()

    with :ok <- validate_grace_period(grace_seconds),
         {:ok, references, prefixes} <- referenced_paths(site),
         {:ok, candidates} <- candidate_files(root),
         orphans <- orphan_paths(candidates, root, references, grace_seconds),
         {:ok, unused} <- RenderedPaths.unused(orphans, root, prefixes),
         {:ok, deleted} <- maybe_delete(unused, root, dry_run?) do
      {:ok,
       %{
         root: root,
         referenced_count: MapSet.size(references),
         candidate_count: length(candidates),
         deleted: deleted,
         dry_run: dry_run?
       }}
    end
  end

  @doc """
  Restarts the grace period of `image`'s files (its original and its sizes,
  in each of its formats), counted from now, so a run removes none of them
  for the next 24 hours: for files no row names any more that a page rendered
  before, or a visitor's cached copy of it, still links (an image whose file
  was replaced: `Brando.Content.Proposals.ImageReplacement`). A file that
  isn't in the media folder (kept only on a CDN) is left alone.
  """
  @spec hold_image_files(Image.t()) :: :ok
  def hold_image_files(%Image{path: path, sizes: sizes, formats: formats}) do
    now = System.os_time(:second)

    for relative <- image_paths({path, sizes, formats}),
        is_binary(relative),
        {:ok, file} <- [Storage.media_file(relative)],
        # `File.touch/2` would create one that isn't there
        File.regular?(file) do
      File.touch(file, now)
    end

    :ok
  end

  @doc "Returns the local media root reserved for a site."
  @spec media_root(Site.t() | nil) :: String.t()
  def media_root(nil), do: Brando.config(:media_path)

  def media_root(%Site{} = site) do
    case Tenant.mode() do
      :multi -> Storage.media_root(site)
      _single_or_none -> Brando.config(:media_path)
    end
  end

  # Without tenancy there are no environment schemas to union. With it, the
  # repo's own schema says nothing about what the environments hold, so a run
  # without a site is refused instead of trusted.
  defp referenced_paths(nil) do
    if Tenant.enabled?() do
      {:error, :site_required}
    else
      case schema_paths(nil, nil) do
        {:ok, paths} -> {:ok, paths, [nil]}
        {:error, reason} -> {:error, {:schema_scan_failed, reason}}
      end
    end
  end

  defp referenced_paths(site) do
    case Registry.list_environments(site) do
      [] ->
        {:error, :no_environments}

      environments ->
        Enum.reduce_while(environments, {:ok, MapSet.new(), []}, &collect_environment_paths(&1, &2, site))
    end
  end

  defp collect_environment_paths(environment, {:ok, paths, prefixes}, site) do
    prefix = Tenant.prefix(site, environment)

    case schema_paths(prefix, site) do
      {:ok, environment_paths} ->
        {:cont, {:ok, MapSet.union(paths, environment_paths), [prefix | prefixes]}}

      {:error, reason} ->
        {:halt, {:error, {:environment_scan_failed, environment.key, reason}}}
    end
  end

  defp schema_paths(prefix, site) do
    repo_opts = if prefix, do: [prefix: prefix], else: []

    try do
      image_paths =
        from(image in Image, select: {image.path, image.sizes, image.formats, image.delivery})
        |> Brando.Repo.all(repo_opts)
        |> Enum.flat_map(&image_paths/1)

      file_paths =
        from(file in MediaFile, select: {file.filename, file.config_target})
        |> Brando.Repo.all(repo_opts)
        |> Enum.map(&file_path/1)

      paths =
        (image_paths ++ file_paths)
        |> Enum.map(&normalize_reference(&1, site))
        |> MapSet.new()

      {:ok, paths}
    rescue
      error -> {:error, error}
    end
  end

  defp image_paths({path, sizes, formats, delivery}) do
    pending = get_in(delivery, ["pending", "keys"]) || []
    image_paths({path, sizes, formats}) ++ for "media/" <> key <- pending, do: key
  end

  defp image_paths({path, sizes, formats}) do
    sized_paths = sizes |> Kernel.||(%{}) |> Map.values()

    formatted_paths =
      for format <- formats || [],
          format not in [:original, "original"],
          sized_path <- sized_paths do
        Brando.Utils.change_extension(sized_path, to_string(format))
      end

    [path | sized_paths] ++ formatted_paths
  end

  defp file_path({filename, config_target}) do
    {:ok, config} = Brando.Files.get_config_for(config_target)
    Path.join(config.upload_path, filename)
  end

  defp normalize_reference(path, site) when is_binary(path) do
    path = path |> String.trim_leading("/") |> Path.expand("/") |> Path.relative_to("/")

    with %Site{key: key} <- site,
         true <- Tenant.mode() == :multi and String.starts_with?(path, key <> "/") do
      String.replace_prefix(path, key <> "/", "")
    else
      _ -> path
    end
  end

  defp normalize_reference(_path, _site), do: ""

  defp candidate_files(root) do
    @managed_directories
    |> Enum.map(&Path.join(root, &1))
    |> Enum.reduce_while({:ok, []}, fn directory, {:ok, files} ->
      case regular_files(directory) do
        {:ok, found} -> {:cont, {:ok, found ++ files}}
        {:error, reason} -> {:halt, {:error, {:media_scan_failed, directory, reason}}}
      end
    end)
  end

  defp regular_files(directory) do
    case File.ls(directory) do
      {:ok, entries} ->
        Enum.reduce_while(entries, {:ok, []}, &collect_regular_file(&1, &2, directory))

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp collect_regular_file(entry, {:ok, files}, directory) do
    path = Path.join(directory, entry)

    case File.lstat(path) do
      {:ok, %{type: :regular}} -> {:cont, {:ok, [path | files]}}
      {:ok, %{type: :directory}} -> continue_file_scan(regular_files(path), files)
      {:ok, _symlink_or_special} -> {:cont, {:ok, files}}
      {:error, reason} -> {:halt, {:error, {path, reason}}}
    end
  end

  defp continue_file_scan({:ok, nested}, files), do: {:cont, {:ok, nested ++ files}}
  defp continue_file_scan({:error, reason}, _files), do: {:halt, {:error, reason}}

  defp orphan_paths(candidates, root, references, grace_seconds) do
    candidates
    |> Enum.reject(&skipped_file?/1)
    |> Enum.filter(&old_enough?(&1, grace_seconds))
    |> Enum.reject(fn path -> MapSet.member?(references, Path.relative_to(path, root)) end)
    |> Enum.sort()
  end

  # Dotfiles (`.gitkeep`, `.DS_Store`) are never media Brando wrote.
  defp skipped_file?(path) do
    String.starts_with?(Path.basename(path), ".") or String.ends_with?(String.downcase(path), ".svg")
  end

  defp old_enough?(path, grace_seconds) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: modified_at}} -> System.os_time(:second) - modified_at >= grace_seconds
      _ -> false
    end
  end

  defp maybe_delete(paths, root, true), do: {:ok, Enum.map(paths, &Path.relative_to(&1, root))}

  defp maybe_delete(paths, root, false) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, deleted} ->
      case File.rm(path) do
        :ok -> {:cont, {:ok, [Path.relative_to(path, root) | deleted]}}
        {:error, reason} -> {:halt, {:error, {:delete_failed, path, reason}}}
      end
    end)
    |> case do
      {:ok, deleted} -> {:ok, Enum.reverse(deleted)}
      error -> error
    end
  end

  defp validate_grace_period(seconds) when is_integer(seconds) and seconds >= 0, do: :ok
  defp validate_grace_period(seconds), do: {:error, {:invalid_grace_period, seconds}}
end

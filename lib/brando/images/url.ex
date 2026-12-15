defmodule Brando.Images.URL do
  @moduledoc """
  Resolves image URLs without depending on the database-backed Images context.

  Supports named sizes, `:smallest`, `:largest`, originals, field-specific CDN
  configuration, prefixes, defaults, and cache strings.
  """

  alias Brando.Images.ConfigResolver
  alias Brando.RuntimeConfig

  @doc "Resolves the requested image size to a URL."
  @spec url(map() | nil | String.t(), atom() | String.t(), keyword()) :: String.t()
  def url(image, size, opts \\ [])

  def url(image, _size, opts) when image in [nil, ""] do
    Keyword.get(opts, :default) || cache_string(opts)
  end

  def url(image, "largest", opts), do: url(image, :largest, opts)

  def url(image, :largest, opts) do
    {:ok, config} = ConfigResolver.get(image)

    # A tie on width goes to the better quality: a "blur" placeholder is often
    # cut at the full width, and map order would otherwise pick it
    size =
      config.sizes
      |> Enum.map(fn {key, %{"size" => dimensions} = size_cfg} ->
        {key, {dimension(dimensions), Map.get(size_cfg, "quality", 100)}}
      end)
      |> Enum.max_by(&elem(&1, 1))
      |> elem(0)

    url(image, size, opts)
  end

  def url(image, "smallest", opts), do: url(image, :smallest, opts)

  # Thumb and micro are cropped or placeholder sizes. A config with nothing
  # else falls back to :largest, which picks thumb over micro
  def url(image, :smallest, opts) do
    {:ok, config} = ConfigResolver.get(image)

    config.sizes
    |> Map.drop(["thumb", "micro"])
    |> Enum.map(fn {key, %{"size" => dimensions}} -> {key, dimension(dimensions)} end)
    |> case do
      [] -> url(image, :largest, opts)
      sizes -> url(image, sizes |> Enum.min_by(&elem(&1, 1)) |> elem(0), opts)
    end
  end

  def url(image, "original", opts), do: url(image, :original, opts)

  def url(%{cdn: true, delivery: %{"active" => %{"public" => true, "source" => key}}} = image, :original, opts) do
    case cdn_prefix(image) do
      nil -> public_size(image, opts)
      base -> Path.join(base, key) <> cache_string(opts)
    end
  end

  def url(%{delivery: %{"active" => _}} = image, :original, opts), do: public_size(image, opts)
  def url(%{path: "brando-private/" <> _} = image, :original, opts), do: public_size(image, opts)

  def url(image, :original, opts) do
    prefix = build_prefix(image, Keyword.get(opts, :prefix))
    ((prefix && Path.join([prefix, image.path])) || image.path) <> cache_string(opts)
  end

  def url(image, size, opts) do
    size = if is_atom(size), do: Atom.to_string(size), else: size
    size_path = extract_size_path(image, size)
    prefix = build_prefix(image, Keyword.get(opts, :prefix))

    resolved_url = (prefix && Path.join([prefix, size_path])) || size_path
    resolved_url <> cache_string(opts)
  end

  defp public_size(%{sizes: sizes} = image, opts) when is_map(sizes) and map_size(sizes) > 0,
    do: url(image, :largest, opts)

  defp public_size(_image, opts), do: Keyword.get(opts, :default) || ""

  @doc "The authenticated editor needs the original pixels even for private sources."
  def editor_url(%{id: id, delivery: %{"active" => _}}) when is_integer(id),
    do: editor_path(id)

  def editor_url(%{id: id, path: "brando-private/" <> _}) when is_integer(id),
    do: editor_path(id)

  def editor_url(image), do: url(image, :original, prefix: Brando.Media.URL.base())

  defp editor_path(id) do
    router = Brando.router()

    base =
      if Code.ensure_loaded?(router) and function_exported?(router, :__brando_admin_path__, 0),
        do: router.__brando_admin_path__(),
        else: "/admin"

    Path.join(base, "api/content/image/#{id}/original")
  end

  defp dimension(dimensions) do
    dimensions
    |> Integer.parse()
    |> elem(0)
  end

  # A newly configured size may still be uploading. Stay on a real file
  # from the published generation until all of the new sizes are available.
  defp extract_size_path(%{delivery: %{"active" => _}, sizes: sizes}, size) when map_size(sizes) > 0 do
    sizes[size] || sizes["xlarge"] || sizes["large"] || List.first(Map.values(sizes))
  end

  defp extract_size_path(image, size) do
    if is_map(image.sizes) && Map.has_key?(image.sizes, size) do
      image.sizes[size]
    else
      IO.warn("""
      Wrong size key for img_url function.

      Size `#{size}` does not exist for image struct:

      #{inspect(image, pretty: true)})
      """)

      "non_existing"
    end
  rescue
    KeyError ->
      if Map.has_key?(image["sizes"], size), do: image["sizes"][size]
  end

  defp build_prefix(%{cdn: true} = image, prefix) do
    case cdn_prefix(image) do
      nil -> prefix
      base -> public_prefix(image, base, prefix)
    end
  end

  defp build_prefix(_, prefix), do: prefix

  defp public_prefix(%{delivery: %{"active" => _}}, base, _), do: Path.join(base, "media")
  defp public_prefix(_, base, nil), do: base
  defp public_prefix(_, base, prefix), do: Path.join(base, prefix)

  defp cdn_prefix(image) do
    {:ok, image_config} = ConfigResolver.get(image)
    image_cdn = Map.get(image_config, :cdn)
    global_cdn = Brando.CDN.Config.normalize(RuntimeConfig.images(:cdn))

    cond do
      enabled?(image_cdn) -> Map.get(image_cdn, :media_url)
      enabled?(global_cdn) -> Map.get(global_cdn, :media_url)
      true -> nil
    end
  end

  defp enabled?(%{enabled: true}), do: true
  defp enabled?(_config), do: false

  defp cache_string(opts) do
    case Keyword.get(opts, :cache) do
      nil -> ""
      cache when cache in [:timestamp, "timestamp"] -> "?#{DateTime.utc_now() |> DateTime.to_unix()}"
      cache when is_binary(cache) -> "?#{cache}"
      cache -> "?#{cache |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()}"
    end
  end
end

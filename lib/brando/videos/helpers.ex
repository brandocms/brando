defmodule Brando.Videos.Helpers do
  @moduledoc """
  Helper functions for working with Brando.Videos.Video records.
  """

  alias Brando.Images.Image
  alias Brando.Videos.Video
  alias Brando.Villain.RenderScope

  @doc """
  Get a value from the video's provider-specific meta.

  ## Examples

      iex> get_meta_field(video, "mux", "asset_id")
      "abc123"

      iex> get_meta_field(video, "mux", "nonexistent")
      nil
  """
  def get_meta_field(%Video{meta: meta}, provider, key) do
    get_in(meta, [provider, key])
  end

  @doc """
  Update a video's provider-specific meta field.

  ## Examples

      iex> put_meta_field(video, "mux", "asset_id", "abc123")
      %Video{meta: %{"provider" => "mux", "mux" => %{"asset_id" => "abc123"}}}
  """
  def put_meta_field(%Video{meta: meta} = video, provider, key, value) do
    provider_meta = Map.get(meta, provider, %{})
    updated_provider_meta = Map.put(provider_meta, key, value)
    updated_meta = Map.put(meta, provider, updated_provider_meta)

    %{video | meta: updated_meta}
  end

  @doc """
  Get the Mux asset ID from a video.
  """
  def get_mux_asset_id(video) do
    get_meta_field(video, "mux", "asset_id")
  end

  @doc """
  Get the Mux playback ID from a video.
  """
  def get_mux_playback_id(video) do
    get_meta_field(video, "mux", "playback_id")
  end

  @doc """
  Get the playback URL for a video using its provider.

  ## Examples

      iex> get_playback_url(%Video{type: :mux, meta: %{"mux" => %{"playback_id" => "xyz"}}, status: :ready})
      {:ok, "https://stream.mux.com/xyz.m3u8"}
  """
  def get_playback_url(%Video{type: :mux} = video) do
    Brando.Videos.Uploaders.Mux.get_playback_url(video)
  end

  def get_playback_url(%Video{type: :bunny} = video) do
    Brando.Videos.Uploaders.Bunny.get_playback_url(video)
  end

  def get_playback_url(%Video{type: :cloudflare} = video) do
    Brando.Videos.Uploaders.Cloudflare.get_playback_url(video)
  end

  def get_playback_url(%Video{type: :vimeo_account} = video) do
    Brando.Videos.Uploaders.Vimeo.get_playback_url(video)
  end

  def get_playback_url(%Video{type: :upload, file: %Brando.Files.File{} = file}) do
    {:ok, Brando.Utils.media_url(file)}
  end

  def get_playback_url(%Video{type: :upload, remote_id: remote_id}) when is_binary(remote_id) do
    {:ok, Brando.Utils.media_url() <> "/" <> remote_id}
  end

  def get_playback_url(%Video{type: :upload}) do
    {:error, :file_not_loaded}
  end

  def get_playback_url(%Video{type: :external_file, source_url: url}) when is_binary(url) do
    {:ok, url}
  end

  def get_playback_url(%Video{type: :external_file}) do
    {:error, :missing_source_url}
  end

  def get_playback_url(%Video{}) do
    {:error, :unsupported_type}
  end

  @doc """
  The Brando image to show for this use of the video. A block's own
  cover takes priority. A site's datasource may have preloaded only
  the video, leaving its thumbnail association unloaded.
  """
  def cover_image(%Video{cover_image: %Image{deleted_at: nil} = image}), do: image
  def cover_image(%Video{thumbnail: %Image{deleted_at: nil} = image}), do: image

  def cover_image(%Video{type: type, thumbnail_id: id, thumbnail: %Ecto.Association.NotLoaded{}} = video)
      when type in [:bunny, :mux] and is_integer(id) do
    Brando.Tenant.ensure_current!(video)
    live_cover(id)
  end

  def cover_image(_), do: nil

  @doc "The image chosen as a cover, unless it has been removed."
  def live_cover(nil), do: nil

  def live_cover(id) do
    RenderScope.fetch({__MODULE__, :cover, id}, fn -> Brando.Images.get_live_image(id) end)
  end

  @doc """
  Get the thumbnail URL for a video.

  Returns the URL as a string or nil if no thumbnail is available. A thumbnail
  image set on the video is used at any time; the provider's own thumbnail
  only once the video is `:ready`.

  ## Examples

      iex> thumbnail_url(%Video{thumbnail: %Image{path: "images/thumb.jpg"}})
      "/media/images/thumb.jpg"

      iex> thumbnail_url(%Video{type: :mux, meta: %{"mux" => %{"playback_id" => "xyz"}}})
      "https://image.mux.com/xyz/thumbnail.jpg"

      iex> thumbnail_url(%Video{type: :youtube})
      nil
  """
  def thumbnail_url(%Video{} = video) do
    case cover_image(video) do
      nil -> provider_frame(video)
      image -> Brando.Utils.img_url(image, :original, prefix: Brando.Utils.media_url()) |> nonempty_url()
    end
  end

  defp nonempty_url(""), do: nil
  defp nonempty_url(url), do: url

  # A provider makes its thumbnail as it encodes: before the video is ready,
  # its URL is a broken image.
  defp provider_frame(%Video{status: status}) when status in [:uploading, :processing, :errored], do: nil

  defp provider_frame(%Video{type: :mux, meta: %{"mux" => %{"playback_policy" => "signed"}}}), do: nil

  defp provider_frame(%Video{type: :mux, meta: %{"mux" => %{"playback_id" => playback_id}}})
       when is_binary(playback_id) do
    "https://image.mux.com/#{playback_id}/thumbnail.jpg"
  end

  defp provider_frame(%Video{type: :bunny, meta: %{"bunny" => %{"video_guid" => guid}}} = video)
       when is_binary(guid) do
    bunny_thumbnail_url(video)
  end

  defp provider_frame(%Video{type: :cloudflare, meta: %{"cloudflare" => %{"require_signed_urls" => true}}}),
    do: nil

  defp provider_frame(%Video{type: :cloudflare, meta: %{"cloudflare" => %{"thumbnail_url" => url}}})
       when is_binary(url),
       do: url

  defp provider_frame(%Video{type: :vimeo_account, meta: %{"vimeo" => %{"thumbnail_url" => url}}})
       when is_binary(url),
       do: url

  defp provider_frame(%Video{}), do: nil

  @doc """
  The URL of a Bunny video's thumbnail on the library's CDN. Bunny names the
  file `thumbnail.jpg`, and renames it when a custom thumbnail is set; the name
  is kept in `meta.bunny.thumbnail_url`. A video stored before Brando kept it,
  or a name that is not a plain file name, gets `thumbnail.jpg`. Without a
  configured CDN hostname there is no provider URL.

      iex> bunny_thumbnail_url(%Video{meta: %{"bunny" => %{"video_guid" => "abc", "thumbnail_url" => "thumbnail_2bbb8a75.jpg"}}})
      "https://vz-123.b-cdn.net/abc/thumbnail_2bbb8a75.jpg"
  """
  @spec bunny_thumbnail_url(Video.t()) :: String.t() | nil
  def bunny_thumbnail_url(%Video{meta: meta}) do
    host = get_bunny_cdn_hostname()

    if is_binary(host) and String.trim(host) != "" do
      guid = get_in(meta, ["bunny", "video_guid"])
      "https://#{host}/#{guid}/#{bunny_thumbnail_file(get_in(meta, ["bunny", "thumbnail_url"]))}"
    end
  end

  defp bunny_thumbnail_file(name) when is_binary(name) do
    if name =~ ~r/\A[A-Za-z0-9_-][A-Za-z0-9._-]*\z/ and not String.contains?(name, ".."),
      do: name,
      else: "thumbnail.jpg"
  end

  defp bunny_thumbnail_file(_name), do: "thumbnail.jpg"

  @doc """
  Formats a provider duration in seconds as an `HH:MM:SS` string.
  """
  @spec format_duration(number()) :: String.t()
  def format_duration(seconds) when is_number(seconds) do
    total_seconds = round(seconds)
    hours = div(total_seconds, 3600)
    minutes = div(rem(total_seconds, 3600), 60)
    remaining_seconds = rem(total_seconds, 60)

    Enum.map_join([hours, minutes, remaining_seconds], ":", &String.pad_leading(to_string(&1), 2, "0"))
  end

  @common_ratios [{16, 9}, {9, 16}, {4, 3}, {3, 4}, {3, 2}, {2, 3}, {1, 1}, {4, 5}, {5, 4}, {21, 9}, {2, 1}]

  @doc """
  The video's shape as a label like `"16:9"`: its set `aspect_ratio` when that
  reads as a ratio, else its own width and height. `nil` when neither is known.
  """
  @spec aspect_ratio_label(map() | nil) :: String.t() | nil
  def aspect_ratio_label(%{aspect_ratio: ratio} = video) when is_binary(ratio) do
    case parse_ratio(ratio) do
      {w, h} -> ratio_label(w, h)
      nil -> aspect_ratio_label(%{video | aspect_ratio: nil})
    end
  end

  def aspect_ratio_label(%{width: w, height: h}) when is_integer(w) and is_integer(h) and w > 0 and h > 0,
    do: ratio_label(w, h)

  def aspect_ratio_label(_), do: nil

  @doc """
  Labels a width and height as a ratio. Exact when that stays short
  (`1920×1080` is `"16:9"`, `720×900` is `"4:5"`), a common ratio it is within
  1.5% of after `≈` (`1920×1088` is `"≈ 16:9"`), else a decimal against 1
  (`"2.39:1"`).
  """
  @spec ratio_label(number(), number()) :: String.t()
  def ratio_label(w, h) when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    d = Integer.gcd(w, h)
    {rw, rh} = {div(w, d), div(h, d)}

    if max(rw, rh) <= 21, do: "#{rw}:#{rh}", else: approximate_label(w / h)
  end

  def ratio_label(w, h) when is_number(w) and is_number(h) and w > 0 and h > 0 do
    if w == trunc(w) and h == trunc(h), do: ratio_label(trunc(w), trunc(h)), else: approximate_label(w / h)
  end

  defp approximate_label(ratio) do
    case Enum.find(@common_ratios, fn {cw, ch} -> abs(ratio / (cw / ch) - 1) <= 0.015 end) do
      {cw, ch} -> "≈ #{cw}:#{ch}"
      nil when ratio >= 1 -> "#{Float.round(ratio, 2)}:1"
      nil -> "1:#{Float.round(1 / ratio, 2)}"
    end
  end

  # "16/9", "16:9" and "1.91/1" read as ratios; anything else doesn't.
  defp parse_ratio(ratio) do
    with [w, h] <- ratio |> String.split(["/", ":"]) |> Enum.map(&String.trim/1),
         {w, ""} when w > 0 <- Float.parse(w),
         {h, ""} when h > 0 <- Float.parse(h) do
      {w, h}
    else
      _ -> nil
    end
  end

  @doc """
  The thumbnail a video's provider shows for it, for a video without a
  thumbnail image of its own: the provider's (`thumbnail_url/1`), or one derived
  from an external file's source URL (`derive_external_thumbnail_url/1`). The
  admin's previews use it, so a Bunny or Mux video shows its frame there too.
  """
  def provider_thumbnail_url(%Video{} = video),
    do: provider_frame(video) || derive_external_thumbnail_url(video)

  def provider_thumbnail_url(_video), do: nil

  @doc """
  Attempt to derive a thumbnail URL from an external file video's source URL
  by matching against known provider URL patterns.

  Currently supports:
    - Bunny CDN Stream: `https://vz-*.b-cdn.net/{guid}/playlist.m3u8`
    - Mux Stream: `https://stream.mux.com/{playback_id}.m3u8`
  """
  def derive_external_thumbnail_url(%Video{type: :external_file, source_url: url})
      when is_binary(url) do
    derive_external_thumbnail(url)
  end

  def derive_external_thumbnail_url(_), do: nil

  defp derive_external_thumbnail(url) do
    cond do
      bunny_stream_url?(url) ->
        String.replace_trailing(url, "/playlist.m3u8", "/thumbnail.jpg")

      mux_stream_url?(url) ->
        case Regex.run(~r{^/([^/.]+)}, URI.parse(url).path) do
          [_, playback_id] -> "https://image.mux.com/#{playback_id}/thumbnail.jpg"
          _ -> nil
        end

      true ->
        nil
    end
  end

  @doc """
  Whether `url` is a Bunny Stream playlist: `https` on the default port, a
  host under `b-cdn.net`, and a path ending in `/playlist.m3u8`, with no query
  or fragment. The host is read from the parsed URL, so `.b-cdn.net/`
  elsewhere in it does not count.
  """
  @spec bunny_stream_url?(term()) :: boolean()
  def bunny_stream_url?(url) when is_binary(url) do
    case provider_uri(url) do
      %URI{host: host, path: path, query: nil, fragment: nil} ->
        String.ends_with?(host, ".b-cdn.net") and String.ends_with?(path, "/playlist.m3u8")

      _ ->
        false
    end
  end

  def bunny_stream_url?(_url), do: false

  @doc "Whether `url` is a Mux stream: `https://stream.mux.com/…`."
  @spec mux_stream_url?(term()) :: boolean()
  def mux_stream_url?(url) when is_binary(url), do: match?(%URI{host: "stream.mux.com"}, provider_uri(url))
  def mux_stream_url?(_url), do: false

  # An https URL on the default port with a path and no credentials, its host
  # lowercased
  defp provider_uri(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, port: 443, userinfo: nil, path: "/" <> _} = uri}
      when is_binary(host) ->
        %{uri | host: String.downcase(host)}

      _ ->
        nil
    end
  end

  defp get_bunny_cdn_hostname do
    Brando.RuntimeConfig.get_or(Brando.Videos.Uploaders.Bunny, [])
    |> Keyword.get(:cdn_hostname, "")
  end
end

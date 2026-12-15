defmodule Brando.Uploads do
  @moduledoc """
  The uploads context: intake, transport and finalize for the unified upload
  manager (see `.claude/skills/brando-uploads/architecture.md`) and for a
  site's own upload forms (`Brando.Uploads.Direct`). Storing the bytes and
  creating the asset row is `Brando.Uploads.Store`.

  Transports:

  - `:server` — bytes travel through the `BrandoAdmin.UploadManager` sticky
    LiveView's own `allow_upload` and are stored via
    `Brando.Uploads.Store.handle_upload/4`. Files, videos and images on local
    storage or when the CDN config doesn't opt into direct uploads.
  - `:direct` (files/videos/images → S3-compatible storage) — the browser PUTs the bytes
    straight to the bucket via a short-lived presigned URL; the server only
    presigns at intake and creates a `File` row (`cdn: true`) — plus its
    wrapping `Video` for video uploads — at finalize, after verifying the
    object's size and content type. A direct image's original is then fetched
    back, stored as an `Image` row and processed into its sizes, which are
    delivered to the bucket like any other image's. Opt-in per config:
    `cdn: %Brando.CDN.Config{enabled: true, direct: true}`. Configs with
    `content_disposition` set stay on `:server` transport (the header can't
    ride an unsigned presigned PUT). Direct files and videos leave no local
    copy; a direct image keeps its fetched original and sizes on disk unless
    `keep_local_copy: false`. **Ops prerequisite:** the
    bucket CORS must allow `PUT` from the admin origin.

  Intake validation happens here, *before* any bytes are transferred.
  The size ceiling is the resolved field config's `:size_limit`, falling
  back to a global 50 MB default (plus an image extension allowlist);
  for `:server` transport, mimetype validation
  against the resolved config still runs at consume time via
  `Brando.Uploads.Store.check_mimetype` — for `:direct` it runs at intake.
  """

  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator

  import Ecto.Query, only: [from: 2]

  alias Brando.CDN
  alias Brando.Images.PixelLimit
  alias Brando.Uploads.ContentType
  alias Brando.Uploads.PendingIntent
  alias Brando.Uploads.Store
  alias Brando.Utils

  require Logger

  @image_exts ~w(.jpg .jpeg .png .gif .webp .svg)
  @video_exts ~w(.mp4 .webm .mov .avi .ogv)
  @max_file_size 50_000_000
  # This is the Phoenix transport envelope, not the per-asset authorization
  # limit. Intake applies the target config's size_limit to the size the client
  # declares, and `store_upload/4` to the bytes that arrived. Keep the envelope
  # comfortably above normal media configs; installations accepting larger
  # source files can raise it explicitly.
  @manager_max_file_size 5_000_000_000
  @presign_expiry_seconds 600

  @doc """
  Decide the transport for an intake file and prepare it.

  Returns:
  - `{:ok, :server}` — upload through the manager's `allow_upload`
  - `{:ok, {:direct, %{upload_url, key, filename, resolved_target}}}` —
    browser PUTs to `upload_url`; finalize with `finalize_direct/3`
  - `{:error, message}` — reject before any bytes move
  """
  def initiate(:file, config_target, %{name: name, size: size} = file_meta, user) do
    {cfg, resolved_target} = resolve_file_config(config_target)

    with :ok <- Brando.Authorization.Media.authorize(user, :file),
         :ok <- validate_intake(:file, name, size, size_limit(cfg)) do
      if direct_transport?(cfg) do
        initiate_direct_file(cfg, resolved_target, file_meta)
      else
        {:ok, :server}
      end
    end
  end

  def initiate(:image, config_target, %{name: name, size: size} = file_meta, user) do
    {cfg, resolved_target} = resolve_image_config(config_target)

    with :ok <- Brando.Authorization.Media.authorize(user, :image),
         :ok <- validate_intake(:image, name, size, size_limit(cfg)) do
      if direct_image_transport?(cfg) do
        initiate_direct_asset(with_image_cdn(cfg), resolved_target, file_meta)
      else
        {:ok, :server}
      end
    end
  end

  def initiate(:video, config_target, %{name: name, size: size} = file_meta, user) do
    {cfg, resolved_target} = resolve_video_config(config_target)

    with :ok <- Brando.Authorization.Media.authorize(user, :video),
         :ok <- validate_upload_enabled(cfg),
         :ok <- validate_intake(:video, name, size, size_limit(cfg)),
         :ok <- validate_optional_mimetype(cfg, Map.get(file_meta, :type), name) do
      case cfg.upload_strategy do
        :local ->
          {:ok, :server}

        :none ->
          {:error, "Video uploads are not set up for this field"}

        :s3 ->
          initiate_s3_video(cfg, resolved_target, file_meta)

        strategy ->
          {:error, "Video upload strategy #{inspect(strategy)} does not use the upload manager"}
      end
    end
  end

  # Catch-all. The clauses above claim every asset type `validate_intake/3` can
  # answer `:ok` for, so this one is only ever reached with a type it rejects —
  # there is no success path left to guard, and the error it returns is the
  # single source of that message.
  def initiate(asset_type, _config_target, %{name: name, size: size}, _user) do
    validate_intake(asset_type, name, size)
  end

  @doc """
  Store a consumed server-transport upload, normalizing every error shape.

  `Brando.Uploads.Store.handle_upload/4` leaks mixed error shapes from its `with`
  chain (`{:error, reason}`, `{:error, :mkdir, reason}`,
  `{:error, :content_type, type, allowed}`, ...). The upload manager consumes
  in a singleton sticky LiveView — an unmatched error shape there would crash
  the manager and kill every in-flight upload — so this facade guarantees
  `{:ok, asset} | {:error, message}` where `message` is safe to show the user.

  What was checked before the bytes moved was only what the client declared, so
  the file's real size and the entry's name go through `validate_intake/4` again
  here, and the real size is what gets recorded. The optional digest is for
  `Brando.Images.Intake`'s completed, immutable local staging file only.
  """
  def store_upload(meta, entry, cfg, user, copied_hash \\ nil) do
    with {:ok, entry} <- validate_received(meta, entry, cfg),
         {:ok, asset} <- Store.handle_upload(meta, entry, cfg, user, copied_hash) do
      {:ok, asset}
    else
      error ->
        Logger.error("==> Uploads: store_upload failed: #{inspect(error)}")
        {:error, format_upload_error(error)}
    end
  end

  # A temp file that cannot be read cannot be copied either: storage reports it
  defp validate_received(%{path: path}, %{client_name: name} = entry, cfg) do
    case File.stat(path) do
      {:ok, %{size: size}} ->
        with :ok <- validate_intake(cfg_asset_type(cfg), name, size, size_limit(cfg)) do
          {:ok, Map.put(entry, :client_size, size)}
        end

      {:error, _} ->
        {:ok, entry}
    end
  end

  defp cfg_asset_type(%Brando.Type.ImageConfig{}), do: :image
  defp cfg_asset_type(%Brando.Type.VideoConfig{}), do: :video
  defp cfg_asset_type(_cfg), do: :file

  defp format_upload_error({:error, :content_type, rejected_type, allowed_types}) do
    gettext("Rejected type [%{rejected}]. Allowed: %{allowed}", %{
      rejected: rejected_type,
      allowed: inspect(allowed_types)
    })
  end

  defp format_upload_error({:error, :mkdir, _} = error), do: upload_error_message(error)
  defp format_upload_error({:error, :cp, _} = error), do: upload_error_message(error)
  defp format_upload_error({:error, :empty_filename}), do: gettext("Empty filename")

  defp format_upload_error({:error, %Ecto.Changeset{}}),
    do: gettext("Could not store uploaded file")

  defp format_upload_error({:error, {:handle_upload_type, message}}) when is_binary(message), do: message
  defp format_upload_error({:error, message}) when is_binary(message), do: message
  defp format_upload_error(error), do: inspect(error)

  defp upload_error_message(error) do
    {:error, message} = Store.handle_upload_error(error)
    message
  end

  @doc """
  Record an authorized client-direct upload so it can be finalized even if the
  upload manager's process does not survive the transfer.

  Called at intake, right after presigning. See `Brando.Uploads.PendingIntent`
  for why the manager's in-memory item is not enough on its own.
  """
  def create_pending_intent(attrs) do
    attrs
    |> PendingIntent.changeset()
    |> Brando.Repo.insert()
  end

  @doc """
  Fetch an authorized client-direct upload by the manager's item ref.

  Returns `nil` for an unknown or malformed ref — a `direct_complete` carries a
  client-supplied ref, so this must not raise on garbage.
  """
  def get_pending_intent(ref) when is_binary(ref) do
    case Ecto.UUID.cast(ref) do
      {:ok, ref} -> Brando.Repo.get_by(PendingIntent, ref: ref)
      :error -> nil
    end
  end

  def get_pending_intent(_ref), do: nil

  @doc """
  Forget an authorized client-direct upload.

  Called once it has been finalized, cancelled, or failed — after which the
  object either has an asset row pointing at it or is the reaper's problem.
  """
  def delete_pending_intent(%PendingIntent{} = intent) do
    Brando.Repo.delete(intent)
  end

  def delete_pending_intent(ref) do
    case get_pending_intent(ref) do
      nil -> {:ok, :not_found}
      intent -> delete_pending_intent(intent)
    end
  end

  @doc """
  Authorized client-direct uploads older than `hours` that were never finalized.

  Used by `Brando.Worker.UploadIntentReaper`. The cutoff has to clear the
  presigned URL's own lifetime (#{@presign_expiry_seconds}s) by a wide margin,
  or a transfer that is merely slow gets reaped out from under itself.
  """
  def list_stale_pending_intents(hours, limit \\ 500) when is_integer(hours) do
    cutoff = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

    Brando.Repo.all(
      from i in PendingIntent,
        where: i.inserted_at < ^cutoff,
        order_by: [asc: i.inserted_at],
        limit: ^limit
    )
  end

  @doc """
  Remove the bucket object behind an abandoned client-direct upload.

  Resolves the same CDN config the presign used, so the object is deleted from
  the bucket it was actually written to. Returns `:ok` or `{:error, reason}` —
  a missing key is `:ok`, since S3 `DELETE` is idempotent and the transfer may
  have died before its first byte.
  """
  def delete_direct_object(asset_type, resolved_target, key) do
    with {:ok, cdn_config} <- direct_cdn_config(asset_type, resolved_target) do
      case CDN.delete_object(key, %{cdn: cdn_config}) do
        {:ok, _response} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    # `get_s3_config/2` raises when a site references a config that has since
    # been removed. A nightly sweep must not die on one misconfigured target.
    exception -> {:error, Exception.message(exception)}
  end

  defp direct_cdn_config(:file, resolved_target) do
    {cfg, _} = resolve_file_config(resolved_target)
    {:ok, file_cdn_config(cfg)}
  end

  defp direct_cdn_config(:video, resolved_target) do
    {cfg, _} = resolve_video_config(resolved_target)

    case video_cdn_config(cfg) do
      nil -> {:error, "no video CDN config for #{resolved_target}"}
      cdn_config -> {:ok, cdn_config}
    end
  end

  defp direct_cdn_config(:image, resolved_target) do
    {cfg, _} = resolve_image_config(resolved_target)

    case image_cdn_config(cfg) do
      nil -> {:error, "no image CDN config for #{resolved_target}"}
      cdn_config -> {:ok, cdn_config}
    end
  end

  # Every asset type is handled above, so this is the reaper being told about
  # an intent that should never have been written. Report rather than crash
  # the nightly sweep.
  defp direct_cdn_config(asset_type, _resolved_target),
    do: {:error, "#{asset_type} has no client-direct transport"}

  @doc """
  Create the asset record for a completed client-direct upload.

  Verifies the object's size and content type before creating the row — the key
  and expected metadata come from server-side item state (never from the
  completion event), so the client's "complete" signal is not trusted alone.
  """
  @decorate span("brando.uploads.finalize", asset_type: "file", config_target: :resolved_target)
  def finalize_direct(:file, %{key: key, resolved_target: resolved_target} = params, user) do
    {cfg, _} = resolve_file_config(resolved_target)
    cdn_config = file_cdn_config(cfg)

    with {:ok, object} <- CDN.head_object(key, %{cdn: cdn_config}),
         :ok <- validate_direct_object(object, params[:filesize], params[:mime_type]) do
      # Reuse the storage layer's :direct_to_s3 record creation so both
      # transports produce identical File rows (incl. folder_id).
      upload = %{
        cfg: cfg,
        meta: %{key: key, config_target: resolved_target, folder_id: params[:folder_id]},
        upload_entry: %{
          client_name: params[:title],
          client_type: params[:mime_type],
          client_size: params[:filesize]
        }
      }

      Store.handle_upload_type(upload, user, :direct_to_s3)
    else
      {:error, :not_found} -> {:error, "Uploaded object not found in bucket (#{key})"}
      {:error, reason} -> {:error, reason}
    end
  end

  @decorate span("brando.uploads.finalize", asset_type: "video", config_target: :resolved_target)
  def finalize_direct(:video, %{key: key, resolved_target: resolved_target} = params, user) do
    {cfg, _} = resolve_video_config(resolved_target)
    cdn_config = video_cdn_config(cfg)

    with true <- direct_video_transport?(cfg),
         {:ok, object} <- CDN.head_object(key, %{cdn: cdn_config}),
         :ok <- validate_direct_object(object, params[:filesize], params[:mime_type]) do
      upload = %{
        cfg: cfg,
        meta: %{key: key, config_target: resolved_target, folder_id: params[:folder_id]},
        upload_entry: %{
          client_name: params[:title],
          client_type: params[:mime_type],
          client_size: params[:filesize]
        }
      }

      Store.handle_upload_type(upload, user, :direct_to_s3)
    else
      false -> {:error, "S3 video CDN is not configured for direct uploads"}
      {:error, :not_found} -> {:error, "Uploaded object not found in bucket (#{key})"}
      {:error, reason} -> {:error, reason}
    end
  end

  @decorate span("brando.uploads.finalize", asset_type: "image", config_target: :resolved_target)
  def finalize_direct(:image, %{key: key, resolved_target: resolved_target} = params, user) do
    {cfg, _} = resolve_image_config(resolved_target)
    cfg = with_image_cdn(cfg)
    field_cfg = %{cdn: cfg.cdn}

    with true <- direct_image_transport?(cfg),
         :ok <- check_staging_key(cfg, key),
         {:ok, object} <- CDN.head_object(key, field_cfg),
         :ok <- validate_direct_object(object, params[:filesize], params[:mime_type]),
         {:ok, body} <- CDN.get_object(key, field_cfg),
         :ok <- validate_direct_body(body, key, params, cfg),
         :ok <- check_direct_pixels(body, [key, params[:mime_type]]),
         local_key = if(cfg.cdn.versioned, do: "media/" <> Brando.Images.Delivery.source_path(cfg, key), else: key),
         {:ok, media_path} <- write_direct_original(local_key, body),
         {:ok, image} <- create_direct_image(cfg, media_path, resolved_target, params, user),
         {:ok, _job} <- Brando.Images.Processing.queue_processing(image, user, [], silent: true) do
      if cfg.cdn.versioned, do: CDN.delete_object(key, field_cfg)
      {:ok, image}
    else
      false -> {:error, "Image CDN is not configured for direct uploads"}
      {:error, :not_found} -> {:error, "Uploaded object not found in bucket (#{key})"}
      {:error, {:handle_upload_type, message}} -> {:error, message}
      {:error, reason} -> {:error, reason}
    end
  end

  # The object can have been replaced since the HEAD (the presigned URL stays
  # valid), and only here do the bytes themselves reach the server.
  defp validate_direct_body(body, key, %{filesize: expected_size, mime_type: mime_type}, cfg) do
    size = byte_size(body)

    with :ok <- validate_direct_size(Integer.to_string(size), expected_size),
         :ok <- validate_intake(:image, key, size, size_limit(cfg)) do
      ContentType.verify_image(body, key, mime_type, Map.get(cfg, :allowed_mimetypes) || [])
    end
  end

  # Before the original is written over one an `overwrite` config shares a
  # name with. An SVG is not decoded to pixels.
  defp check_direct_pixels(body, names) do
    if Enum.any?(names, &(&1 == "image/svg+xml")) do
      :ok
    else
      with {:ok, image} <- Image.from_binary(body, PixelLimit.open_options(names)),
           :ok <- PixelLimit.check(image) do
        :ok
      else
        {:error, :too_many_pixels} -> {:error, PixelLimit.error_message()}
        {:error, _} -> {:error, "Failed to read image dimensions."}
      end
    end
  end

  # The original lands where a server upload would have put it, so processing
  # (which reads local files) and delivery (which uploads the original and its
  # sizes to the same keys) run unchanged. `keep_local_copy: false` removes the
  # local files again once delivered.
  defp write_direct_original("media/" <> media_path = key, body) do
    with {:ok, path} <- direct_original_path(media_path, key),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, body) do
      {:ok, media_path}
    end
  end

  defp write_direct_original(key, _body), do: {:error, "Unexpected object key #{inspect(key)}"}

  defp direct_original_path(media_path, key) do
    case Brando.Tenant.Storage.media_file(media_path) do
      {:ok, path} -> {:ok, path}
      :error -> {:error, "Unexpected object key #{inspect(key)}"}
    end
  end

  defp create_direct_image(cfg, media_path, resolved_target, params, user) do
    upload = %{
      cfg: cfg,
      meta: %{media_path: media_path, config_target: resolved_target, folder_id: params[:folder_id]},
      upload_entry: %{
        client_name: params[:title],
        client_type: params[:mime_type],
        client_size: params[:filesize]
      }
    }

    Store.handle_upload_type(upload, user)
  end

  @doc """
  True when images for this config upload straight to the bucket: the field's
  (or the global) image CDN is enabled with direct uploads.
  """
  def direct_image_transport?(cfg) do
    case image_cdn_config(cfg) do
      %Brando.CDN.Config{enabled: true, direct: true, bucket: bucket}
      when is_binary(bucket) and bucket != "" ->
        true

      _ ->
        false
    end
  end

  defp image_cdn_config(cfg) do
    case Map.get(cfg, :cdn) do
      nil -> Brando.CDN.config(Brando.Images) |> normalize_cdn_config()
      other -> normalize_cdn_config(other)
    end
  end

  # Presigning reads `cfg.cdn`; an image config relying on the global image
  # CDN config gets it filled in, so it is not taken for the files one.
  defp with_image_cdn(cfg), do: Map.put(cfg, :cdn, image_cdn_config(cfg))

  @doc """
  Checks the HEAD response for a directly uploaded object against the size and
  MIME type the client declared. Returns `:ok` or `{:error, message}`.
  """
  def validate_direct_object(%{headers: headers}, expected_size, expected_mime_type)
      when is_list(headers) do
    normalized_headers =
      Map.new(headers, fn {key, value} ->
        {key |> to_string() |> String.downcase(), to_string(value)}
      end)

    with :ok <- validate_direct_size(normalized_headers["content-length"], expected_size),
         do: validate_direct_mimetype(normalized_headers["content-type"], expected_mime_type)
  end

  def validate_direct_object(_response, _expected_size, _expected_mime_type),
    do: {:error, "Uploaded object metadata is unavailable"}

  @doc """
  True when files for this config upload straight to the CDN bucket: the CDN is
  enabled with direct uploads and no `content_disposition` has to be set.
  """
  def direct_transport?(cfg) do
    cdn_config = file_cdn_config(cfg)

    !!(cdn_config && cdn_config.enabled && cdn_config.direct &&
         is_nil(Map.get(cfg, :content_disposition)))
  end

  @doc """
  True when videos for this config upload straight to S3: the video CDN is
  enabled with direct uploads and has both a bucket and a media URL.
  """
  def direct_video_transport?(%{upload_strategy: :s3} = cfg) do
    case video_cdn_config(cfg) do
      %Brando.CDN.Config{
        enabled: true,
        direct: true,
        bucket: bucket,
        media_url: media_url
      }
      when is_binary(bucket) and bucket != "" and is_binary(media_url) and media_url != "" ->
        true

      _ ->
        false
    end
  end

  def direct_video_transport?(_cfg), do: false

  @doc """
  Whether a video field can offer uploads: they must be allowed, and the strategy
  must be local, direct S3, or a provider with complete credentials.
  """
  def video_upload_available?(%{allow_uploads: true, upload_strategy: :local}), do: true
  def video_upload_available?(%{allow_uploads: true, upload_strategy: :s3} = cfg), do: direct_video_transport?(cfg)

  def video_upload_available?(%{allow_uploads: true, upload_strategy: strategy}) do
    Brando.Videos.upload_available?(strategy)
  end

  def video_upload_available?(_cfg), do: false

  defp file_cdn_config(cfg) do
    case Map.get(cfg, :cdn) do
      %Brando.CDN.Config{} = cdn_config -> cdn_config
      list when is_list(list) -> normalize_cdn_config(list)
      %{} = map -> normalize_cdn_config(map)
      _ -> normalize_cdn_config(Brando.CDN.config(Brando.Files))
    end
  end

  defp video_cdn_config(cfg) do
    case Map.get(cfg, :cdn) do
      %Brando.CDN.Config{} = cdn_config -> cdn_config
      list when is_list(list) -> normalize_cdn_config(list)
      %{} = map -> normalize_cdn_config(map)
      _ -> nil
    end
  end

  # App configs may give the CDN config as a struct, plain map or keyword list.
  defp normalize_cdn_config(%Brando.CDN.Config{} = cdn_config), do: cdn_config
  defp normalize_cdn_config(list) when is_list(list), do: struct(Brando.CDN.Config, list)
  defp normalize_cdn_config(%{} = map), do: struct(Brando.CDN.Config, Map.to_list(map))
  defp normalize_cdn_config(_), do: %Brando.CDN.Config{}

  defp initiate_s3_video(cfg, resolved_target, file_meta) do
    if direct_video_transport?(cfg) do
      initiate_direct_asset(cfg, resolved_target, file_meta)
    else
      {:error, "S3 video uploads require an enabled direct CDN configuration"}
    end
  end

  defp initiate_direct_file(cfg, resolved_target, file_meta) do
    initiate_direct_asset(cfg, resolved_target, file_meta)
  end

  defp staging_prefix, do: "brando-staging/#{Brando.Images.Delivery.site()}/"

  defp check_staging_key(%{cdn: %{versioned: true}}, key) do
    if String.starts_with?(key, staging_prefix()) and Path.dirname(key) <> "/" == staging_prefix() and
         Brando.Tenant.Storage.safe_media_path?(key), do: :ok, else: {:error, :invalid_staging_key}
  end

  defp check_staging_key(_, _), do: :ok

  defp initiate_direct_asset(cfg, resolved_target, %{name: name, type: mime_type, size: size}) do
    with :ok <- validate_mimetype(cfg, mime_type) do
      filename = build_direct_filename(name, cfg)

      {key, cfg} =
        if is_struct(cfg, Brando.Type.ImageConfig) && cfg.cdn.versioned do
          {staging_prefix() <> Ecto.UUID.generate() <> Path.extname(filename), put_in(cfg.cdn.direct_acl, nil)}
        else
          {Path.join(["media", cfg.upload_path, filename]), cfg}
        end

      case presign_put(key, cfg, mime_type: mime_type, size: size) do
        {:ok, %{upload_url: upload_url, headers: headers}} ->
          {:ok,
           {:direct,
            %{
              upload_url: upload_url,
              upload_headers: headers,
              key: key,
              filename: filename,
              resolved_target: resolved_target
            }}}

        {:error, reason} ->
          Logger.error("==> Uploads: presign failed for #{key}: #{inspect(reason)}")
          {:error, "Could not presign upload"}
      end
    end
  end

  # Mirror the server pipeline's filename processing (get_valid_filename +
  # ensure_correct_ext). The server dedupes on filesystem collision; we can't
  # cheaply check the bucket, so always uniquify unless the config overwrites.
  defp build_direct_filename(name, cfg) do
    # A client's name for a file never selects a directory in the key
    name = Path.basename(name)

    cond do
      Map.get(cfg, :random_filename, false) ->
        Utils.random_filename(name)

      Map.get(cfg, :overwrite, false) ->
        maybe_slugify(name, cfg)

      true ->
        name |> maybe_slugify(cfg) |> Utils.unique_filename()
    end
    |> Utils.ensure_correct_extension()
  end

  defp maybe_slugify(name, cfg) do
    if Map.get(cfg, :slugify_filename, false) do
      Utils.slugify_filename(name)
    else
      name
    end
  end

  defp validate_mimetype(cfg, mime_type) do
    allowed = Map.get(cfg, :allowed_mimetypes) || []

    if allowed == ["*"] or mime_type in allowed do
      :ok
    else
      {:error, "Rejected file type [#{mime_type}]. Allowed: #{Enum.join(allowed, ", ")}"}
    end
  end

  @doc """
  Presign a PUT to the file CDN bucket for `key`.

  The URL is short-lived (#{@presign_expiry_seconds}s). `Content-Type` is a
  signed header, and so is `Content-Length` with the `:size` option, so the
  store refuses a body of any other size. A browser sets that header itself and
  refuses to let a script do it, so it is not in the returned `headers`, which
  are what the client must send. An object ACL is included only when the CDN
  config explicitly sets `direct_acl`; modern AWS buckets should keep this nil
  and use a bucket policy instead.

  S3 has no single-use URL: until it expires, the holder can PUT another body
  of the same size and type to the same key.
  """
  def presign_put(key, cfg, opts \\ []) do
    cdn_config = file_cdn_config(cfg)
    mime_type = Keyword.get(opts, :mime_type, "application/octet-stream")
    headers = presign_headers(cdn_config, mime_type)
    signed = signed_length(Keyword.get(opts, :size)) ++ headers

    s3_config =
      %{cdn: cdn_config}
      |> Brando.CDN.get_s3_config(as: :keyword_list)
      |> Keyword.take([:access_key_id, :secret_access_key, :scheme, :host, :region])

    aws_config = ExAws.Config.new(:s3, s3_config)

    case ExAws.S3.presigned_url(aws_config, :put, cdn_config.bucket, key,
           expires_in: @presign_expiry_seconds,
           headers: signed
         ) do
      {:ok, upload_url} -> {:ok, %{upload_url: upload_url, headers: Map.new(headers)}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Validate a browser-to-provider video upload against its resolved config.

  Provider transfers do not pass through Phoenix's upload consumer, so this is
  their authoritative size, extension, MIME type, strategy, and feature gate.
  """
  def validate_provider_video_intake(cfg, %{name: name, size: size} = file_meta) do
    with :ok <- validate_upload_enabled(cfg),
         :ok <- validate_provider_strategy(cfg),
         :ok <- validate_provider_credentials(cfg),
         :ok <- validate_intake(:video, name, size, size_limit(cfg)) do
      validate_optional_mimetype(cfg, Map.get(file_meta, :type), name)
    end
  end

  def validate_provider_video_intake(_cfg, _file_meta),
    do: {:error, "Invalid video upload metadata"}

  @doc """
  Max file size accepted by the upload manager (bytes).
  """
  def max_file_size, do: @max_file_size

  @doc """
  Maximum payload accepted by the UploadManager's Phoenix transport.

  This is only a transport backstop. `initiate/4` applies the resolved
  image/file/video config's `size_limit` to the declared size, and
  `store_upload/4` applies it again to the file that arrived.

      config :brando, Brando.Uploads,
        manager_max_file_size: 10_000_000_000
  """
  def manager_max_file_size do
    config = Application.get_env(:brando, __MODULE__) || []
    Keyword.get(config, :manager_max_file_size, @manager_max_file_size)
  end

  @doc """
  Max number of files transferring simultaneously (per client).

  Enforced by the UploadManager JS hook for both server uploads and
  client-direct PUTs. Configure per site:

      config :brando, Brando.Uploads, max_concurrent_transfers: 2

  Defaults to 3. Set to 1 for strictly sequential transfers. Queued files
  wait for a free slot; the drawer shows them as queued. Note this caps
  *transfer* only — image processing concurrency is still governed by the
  `:image_processing` Oban queue limit and
  `config :brando, :concurrent_image_jobs`.
  """
  def max_concurrent_transfers do
    config = Application.get_env(:brando, __MODULE__) || []
    Keyword.get(config, :max_concurrent_transfers, 3)
  end

  @doc """
  Extensions accepted for image uploads.
  """
  def image_exts, do: @image_exts

  @doc """
  Extensions accepted for video uploads.
  """
  def video_exts, do: @video_exts

  @doc """
  Validate an intake request for a single file before any bytes move.

  `size_limit` comes from the resolved field config's `:size_limit` (see
  `Brando.Blueprint.Assets`), falling back to the global
  #{@max_file_size} byte ceiling when the config doesn't set one.

  Returns `:ok` or `{:error, message}` (message is safe to show the user).
  """
  def validate_intake(asset_type, filename, size, size_limit \\ @max_file_size)

  def validate_intake(_asset_type, _filename, size, _size_limit)
      when not is_integer(size) or size < 0 do
    {:error, "Invalid file size"}
  end

  def validate_intake(_asset_type, _filename, size, size_limit)
      when is_integer(size) and is_integer(size_limit) and size > size_limit do
    {:error, "File is too large (max #{Utils.human_size(size_limit)})"}
  end

  def validate_intake(:image, filename, _size, _size_limit) do
    ext = filename |> Path.extname() |> String.downcase()

    if ext in @image_exts do
      :ok
    else
      {:error, "Unsupported image type [#{ext}]. Allowed: #{Enum.join(@image_exts, ", ")}"}
    end
  end

  def validate_intake(:file, _filename, _size, _size_limit), do: :ok

  def validate_intake(:video, filename, _size, _size_limit) do
    ext = filename |> Path.extname() |> String.downcase()

    if ext in @video_exts do
      :ok
    else
      {:error, "Unsupported video type [#{ext}]"}
    end
  end

  def validate_intake(_asset_type, _filename, _size, _size_limit),
    do: {:error, "Unsupported asset type"}

  defp validate_upload_enabled(%{allow_uploads: true}), do: :ok
  defp validate_upload_enabled(_cfg), do: {:error, "Video uploads are disabled for this field"}

  defp validate_provider_strategy(%{upload_strategy: strategy})
       when strategy in [:mux, :bunny, :cloudflare, :vimeo],
       do: :ok

  defp validate_provider_strategy(%{upload_strategy: strategy}),
    do: {:error, "Video upload strategy #{inspect(strategy)} is not available for provider uploads"}

  # Missing provider credentials are a pre-flight condition, checked here with
  # the other pre-flight checks. The provider clients raise on missing
  # credentials (a deploy-time config error), and not every caller of
  # `Videos.Uploader.initiate_upload/3` rescues, so checking first keeps a file
  # pick in the admin from taking the LiveView and its unsaved edits down. The
  # raises stay as a last-resort guard for other callers.
  #
  # Runs after `validate_provider_strategy/1`, so a non-provider strategy is
  # reported as such rather than as a credentials problem, and before
  # `validate_intake/4`, since an upload that cannot start needs no size check.
  #
  # One clause with a map lookup rather than a clause per provider: Elixir 1.20
  # narrows the strategy through the `with` chain and would flag a catch-all
  # clause as unreachable under `--warnings-as-errors`. `Map.fetch/2`'s `:error`
  # branch still returns an error tuple (mirroring `Videos.Uploader`'s
  # `{:error, {:unknown_strategy, strategy}}`) if a provider is added to
  # `validate_provider_strategy/1` without an entry here. The map is the single
  # registry of providers.
  @provider_modules %{
    mux: Brando.Videos.Uploaders.Mux,
    bunny: Brando.Videos.Uploaders.Bunny,
    cloudflare: Brando.Videos.Uploaders.Cloudflare,
    vimeo: Brando.Videos.Uploaders.Vimeo
  }

  defp validate_provider_credentials(%{upload_strategy: strategy}) do
    case Map.fetch(@provider_modules, strategy) do
      {:ok, provider} ->
        if provider.configured?(), do: :ok, else: {:error, :provider_not_configured}

      :error ->
        {:error, {:unknown_strategy, strategy}}
    end
  end

  @doc """
  User-facing text for a failed provider video upload.

  One owner, because three surfaces report the same failures to the same
  browser channel (`VideoPicker`, `Form` for the video drawer, and
  `Form.Transformer`) and must word them the same.

  The atom clauses matter more than the shapes below them. They are the errors
  this module *produces*, so they are the ones a site operator can act on, and
  leaving them to an `inspect/1` fallback is how an internal atom ends up in
  front of an editor.
  """
  def video_upload_error_message(reason)

  def video_upload_error_message(:provider_not_configured),
    do: gettext("Video provider is not configured. Check server configuration.")

  def video_upload_error_message({:unknown_strategy, _strategy}),
    do: gettext("This video upload strategy is not available.")

  # Raised past `Videos.Uploader.initiate_upload/3`'s backstop rescue — an
  # unexpected provider exception, already logged with its stacktrace there.
  def video_upload_error_message(:provider_error),
    do: gettext("The video provider could not be reached. Please try again.")

  def video_upload_error_message({:error, reason}), do: video_upload_error_message(reason)

  def video_upload_error_message(:no_creator),
    do: gettext("This upload was not started by an editor, so it cannot be finished here.")

  def video_upload_error_message(reason) when is_binary(reason), do: reason
  def video_upload_error_message(reason) when is_atom(reason), do: to_string(reason)

  # Anything else is the provider's own answer — a refused request's body, a
  # transport error — which the uploader has logged. Its raw term means nothing
  # to an editor.
  def video_upload_error_message(_reason),
    do: gettext("The video provider refused the upload. Check its settings, or try again.")

  defp validate_optional_mimetype(cfg, mime_type, filename) do
    effective_mime_type =
      case mime_type do
        value when is_binary(value) and value != "" -> value
        _ -> inferred_video_mimetype(filename)
      end

    validate_mimetype(cfg, effective_mime_type)
  end

  defp inferred_video_mimetype(filename) do
    case filename |> Path.extname() |> String.downcase() do
      ".mp4" -> "video/mp4"
      ".webm" -> "video/webm"
      ".mov" -> "video/quicktime"
      ".avi" -> "video/x-msvideo"
      ".ogv" -> "video/ogg"
      _ -> "application/octet-stream"
    end
  end

  defp signed_length(size) when is_integer(size) and size >= 0, do: [{"content-length", Integer.to_string(size)}]
  defp signed_length(_size), do: []

  defp presign_headers(cdn_config, mime_type) do
    [{"content-type", mime_type}]
    |> maybe_add_acl_header(Map.get(cdn_config, :direct_acl))
  end

  defp maybe_add_acl_header(headers, acl) when acl in [nil, false, ""], do: headers
  defp maybe_add_acl_header(headers, acl) when is_atom(acl), do: maybe_add_acl_header(headers, Atom.to_string(acl))
  defp maybe_add_acl_header(headers, acl) when is_binary(acl), do: headers ++ [{"x-amz-acl", acl}]

  defp validate_direct_size(nil, _expected_size),
    do: {:error, "Uploaded object is missing Content-Length metadata"}

  defp validate_direct_size(content_length, expected_size) when is_integer(expected_size) do
    case Integer.parse(content_length) do
      {^expected_size, ""} -> :ok
      {actual_size, ""} -> {:error, "Uploaded object size mismatch (expected #{expected_size}, got #{actual_size})"}
      _ -> {:error, "Uploaded object has invalid Content-Length metadata"}
    end
  end

  defp validate_direct_size(_content_length, _expected_size),
    do: {:error, "Expected upload size is invalid"}

  defp validate_direct_mimetype(nil, _expected_mime_type),
    do: {:error, "Uploaded object is missing Content-Type metadata"}

  defp validate_direct_mimetype(content_type, expected_mime_type) when is_binary(expected_mime_type) do
    actual_mime_type = content_type |> String.split(";", parts: 2) |> hd() |> String.trim()

    if actual_mime_type == expected_mime_type do
      :ok
    else
      {:error, "Uploaded object type mismatch (expected #{expected_mime_type}, got #{actual_mime_type})"}
    end
  end

  defp validate_direct_mimetype(_content_type, _expected_mime_type),
    do: {:error, "Expected upload type is invalid"}

  defp size_limit(cfg) do
    case Map.get(cfg, :size_limit) do
      limit when is_integer(limit) and limit > 0 -> limit
      _ -> @max_file_size
    end
  end

  @doc """
  Resolve an image config target to `{cfg, resolved_target}`.

  Falls back to the default image config (and `"default"` target) when the
  target has no registered config.
  """
  def resolve_image_config(config_target),
    do: resolve_config(Brando.Images, Brando.Type.ImageConfig, config_target)

  @doc """
  Resolve a video config target to `{cfg, resolved_target}`.

  Falls back to the default video config when unresolvable. The resolved cfg
  is guaranteed to be a `%Brando.Type.VideoConfig{}` — a plain-map cfg would
  miss the VideoConfig clause in `Brando.Uploads.Store.handle_upload_type/2` and fall
  into the generic image path.
  """
  def resolve_video_config(config_target),
    do: resolve_config(Brando.Videos, Brando.Type.VideoConfig, config_target)

  @doc """
  Resolve a file config target to `{cfg, resolved_target}`.

  Falls back to the default file config (and `"default"` target) when the
  target has no registered config. Note the resolved cfg may be a
  `%Brando.Type.VideoConfig{}` for `"video:"` targets (files wrapped by
  `:upload` videos resolve through the owning video asset's cfg).
  """
  def resolve_file_config(config_target),
    do: resolve_config(Brando.Files, Brando.Type.FileConfig, config_target)

  # Videos require the exact config struct (see resolve_video_config/1);
  # file targets may legitimately resolve to another cfg struct type.
  defp resolve_config(Brando.Videos = context, struct_mod, config_target) do
    resolved_target = normalize_config_target(config_target) || "default"

    case {valid_video_target_shape?(resolved_target), safe_get_config(context, resolved_target)} do
      {true, {:ok, cfg}} when is_struct(cfg, struct_mod) -> {cfg, resolved_target}
      _ -> {default_config(context, struct_mod), "default"}
    end
  end

  defp resolve_config(context, struct_mod, config_target) do
    resolved_target = normalize_config_target(config_target) || "default"

    case safe_get_config(context, resolved_target) do
      {:ok, cfg} when not is_nil(cfg) -> {cfg, resolved_target}
      _ -> {default_config(context, struct_mod), "default"}
    end
  end

  defp default_config(context, struct_mod) do
    case safe_get_config(context, "default") do
      {:ok, cfg} when is_struct(cfg, struct_mod) -> cfg
      _ -> struct_mod.default_config()
    end
  end

  # get_config_for raises on unknown target shapes — the upload manager must
  # never crash mid-consume over a config target, so treat any raise as
  # "unresolvable" and let the caller fall back to the default config.
  defp safe_get_config(context, resolved_target) do
    context.get_config_for(resolved_target)
  rescue
    _ -> :error
  end

  defp normalize_config_target(config_target) do
    Brando.Assets.ConfigTarget.serialize(config_target)
  rescue
    ArgumentError -> nil
  end

  defp valid_video_target_shape?("default"), do: true

  defp valid_video_target_shape?(target) do
    case String.split(target, ":") do
      [type, schema, field] when type in ["gallery", "video"] ->
        schema != "" and field != ""

      [type, schema, "function", function] when type in ["gallery", "video"] ->
        schema != "" and function != ""

      _ ->
        false
    end
  end
end

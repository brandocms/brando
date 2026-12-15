defmodule Brando.Uploads.Store do
  @moduledoc """
  Stores an uploaded file and creates its asset.

  `handle_upload/4` checks a file the server received (its name, extension
  and mimetype against the field's config), copies it into the media root and
  creates the `Image`, `File` or `Video` row; `process_upload/3` then makes an
  image's sizes. `handle_upload_type/3` with `:direct_to_s3` creates the row
  for an object the browser already put in the bucket.

  The upload manager reaches it through `Brando.Uploads`, which decides the
  transport and turns these errors into messages.
  """
  defstruct upload_entry: nil,
            cfg: nil,
            meta: nil,
            copied_hash: nil

  @type t :: %__MODULE__{}
  @type img_config :: Brando.Type.ImageConfig.t()
  @type upload_error_input :: :error | {:error, any}
  @type upload_error_result :: {:error, binary}

  use Gettext, backend: Brando.Gettext
  use Brando.Tracing.Decorator
  import Brando.Utils

  alias Brando.Assets.CompletedCallback
  alias Brando.Files
  alias Brando.Images
  alias Brando.Images.PixelLimit
  alias Brando.Tenant.Storage
  alias Brando.Tracing
  alias Brando.Type.FileConfig
  alias Brando.Type.ImageConfig
  alias Brando.Type.VideoConfig
  alias Brando.Uploads.ContentType

  @doc """
  Initiate the upload handling.

  Create an upload struct and preprocess the filename, check mimetype etc
  and copy the uploaded file to intended target destination

  Finally returns an image struct
  """
  def handle_upload(meta, upload_entry, cfg, user, copied_hash \\ nil)

  @decorate span("brando.uploads.handle", config_target: [:meta, :config_target])
  def handle_upload(%{uploader: "S3"} = meta, upload_entry, cfg, user, _copied_hash) do
    Tracing.set_attributes(%{"brando.asset_type": asset_type(cfg)})

    with :ok <- Brando.Authorization.Media.authorize_config(user, cfg),
         {:ok, upload} <- create_upload_struct(meta, upload_entry, cfg) do
      handle_upload_type(upload, user, :direct_to_s3)
    end
  end

  @decorate span("brando.uploads.handle", config_target: [:meta, :config_target])
  def handle_upload(meta, upload_entry, cfg, user, copied_hash) do
    Tracing.set_attributes(%{"brando.asset_type": asset_type(cfg)})

    with :ok <- Brando.Authorization.Media.authorize_config(user, cfg),
         {:ok, upload} <- create_upload_struct(meta, upload_entry, cfg),
         {:ok, upload} <- get_valid_filename(upload),
         {:ok, upload} <- ensure_correct_ext(upload),
         {:ok, upload} <- check_mimetype(upload),
         {:ok, upload} <- check_contents(upload),
         {:ok, upload} <- check_pixels(upload),
         {:ok, upload} <- create_upload_path(upload),
         {:ok, upload} <- copy_uploaded_file(upload) do
      # Only the unchanged local copy of an owned staging file can reuse its hash.
      hash = if match?(%ImageConfig{overwrite: false}, cfg), do: copied_hash
      handle_upload_type(%{upload | copied_hash: hash}, user)
    end
  end

  def process_upload(%{status: :processed} = image, cfg, user) do
    if Images.Delivery.versioned?(cfg) && !image.cdn && is_nil(image.delivery) do
      process_image(image, cfg, user)
    else
      with {:ok, _} <- Brando.CDN.maybe_upload_image(image, [], user, cfg), do: {:ok, image}
    end
  end

  @decorate span("brando.uploads.process", image_id: [:image, :id], config_target: [:image, :config_target])
  def process_upload(%{id: _} = image, cfg, user) do
    Tracing.set_attributes(%{"brando.asset_type": :image})
    process_image(image, cfg, user)
  end

  defp process_image(image, cfg, user) do
    with :ok <- PixelLimit.check_image(image),
         {:ok, result, pending} <- Images.Delivery.generate(image, cfg, user, []),
         params = %{
           sizes: result.sizes,
           formats: result.formats,
           status: :processed,
           config_fingerprint: ImageConfig.fingerprint(cfg)
         },
         {:ok, saved} <- Images.Delivery.store(image, params, pending, cfg) do
      unless image.status == :processed, do: CompletedCallback.run(cfg, saved, user)
      with {:ok, _} <- Brando.CDN.maybe_upload_image(saved, [], user, cfg), do: {:ok, saved}
    end
  end

  defp asset_type(%ImageConfig{}), do: :image
  defp asset_type(%FileConfig{}), do: :file
  defp asset_type(%VideoConfig{}), do: :video
  defp asset_type(_cfg), do: nil

  @doc """
  Handle upload by type.

  Image or file
  """
  def handle_upload_type(%{cfg: %FileConfig{}} = upload, user, :direct_to_s3) do
    upload
    |> direct_file_params()
    |> Files.create_file(user)
    |> run_completed_callback(upload.cfg, user)
  end

  def handle_upload_type(%{cfg: %VideoConfig{}} = upload, user, :direct_to_s3) do
    file_params = direct_file_params(upload)

    with {:ok, file} <- Files.create_file(file_params, user),
         {:ok, video} <-
           Brando.Videos.create_video(
             %{
               type: :upload,
               status: :ready,
               title: upload.upload_entry.client_name,
               file_id: file.id,
               folder_id: upload_folder_id(upload),
               config_target: upload.meta.config_target
             },
             user
           ) do
      CompletedCallback.run(upload.cfg, video, user)
      {:ok, video}
    end
  end

  def handle_upload_type(
        %{cfg: %ImageConfig{}, upload_entry: %{client_type: "image/svg+xml"}} = upload,
        user
      ) do
    # Both transports have stored it by now: the server's copy, a direct upload's original
    svg_size = upload.meta.media_path |> Images.Utils.media_path() |> Images.Utils.svg_size()
    dominant_color = Images.Operations.Info.get_dominant_color(upload.meta.media_path)

    image_params = %{
      config_target: upload.meta.config_target,
      path: upload.meta.media_path,
      width: svg_size.width,
      height: svg_size.height,
      dominant_color: dominant_color,
      focal: %{x: 50, y: 50},
      sizes: %{},
      status: :processed,
      folder_id: upload_folder_id(upload)
    }

    # What the uploader gave with the file, as for other images below
    image_params
    |> Map.merge(upload.meta[:image_attrs] || %{})
    |> Map.put(:content_hash, stored_hash(upload))
    |> Images.create_image(user)
    |> run_completed_callback(upload.cfg, user)
  end

  def handle_upload_type(%{cfg: %FileConfig{}} = upload, user) do
    upload
    |> create_local_file(user)
    |> run_completed_callback(upload.cfg, user)
  end

  # A local (:upload type) video wraps a File record (`Video` has
  # `asset :file, :file`) — store the file first, then the Video pointing at
  # it. The file keeps the video's config_target so its URL resolves through
  # the video asset's cfg (see Files.get_config_for/1 "video:" handling).
  def handle_upload_type(%{cfg: %VideoConfig{}} = upload, user) do
    with {:ok, file} <- create_local_file(upload, user),
         {:ok, video} <-
           Brando.Videos.create_video(
             %{
               type: :upload,
               status: :ready,
               title: upload.upload_entry.client_name,
               file_id: file.id,
               folder_id: upload_folder_id(upload),
               config_target: upload.meta.config_target
             },
             user
           ) do
      CompletedCallback.run(upload.cfg, video, user)
      {:ok, video}
    end
  end

  def handle_upload_type(%{meta: meta, upload_entry: _upload_entry, cfg: cfg} = upload, user) do
    media_path = meta.media_path

    full_path = Images.Utils.media_path(media_path)

    with {:ok, img} <- Image.open(full_path),
         :ok <- PixelLimit.check(full_path, PixelLimit.open_options(media_path)) do
      # As shown and processed: turned upright by its EXIF orientation.
      {width, height} = Images.Utils.upright_dimensions(img)
      dominant_color = Images.Operations.Info.get_dominant_color(media_path)

      image_params = %{
        config_target: meta.config_target,
        path: media_path,
        width: width,
        height: height,
        dominant_color: dominant_color,
        focal: %{x: 50, y: 50},
        sizes: %{},
        status: :unprocessed,
        folder_id: Brando.Media.Folders.upload_folder_id(meta[:folder_id], cfg)
      }

      # What the uploader gave with the file (`Brando.Images.Intake`): its
      # focal point and texts, set as the image is created
      image_params
      |> Map.merge(meta[:image_attrs] || %{})
      |> Map.put(:content_hash, stored_hash(upload))
      |> Images.create_image(user)
    else
      # Refused before anything decodes it. Server and direct uploads are
      # checked before they are written; this is a last check.
      {:error, :too_many_pixels} ->
        unless Map.get(cfg, :overwrite), do: File.rm(full_path)
        {:error, {:handle_upload_type, PixelLimit.error_message()}}

      {:error, _} ->
        unless Map.get(cfg, :overwrite), do: File.rm(full_path)
        {:error, {:handle_upload_type, "Failed to read image dimensions."}}
    end
  end

  defp stored_hash(%__MODULE__{copied_hash: hash}) when is_binary(hash), do: hash
  defp stored_hash(upload), do: content_hash(upload.meta.media_path)

  # SHA-256 of the stored original, read in chunks; nil when it can't be read
  defp content_hash(media_path) do
    media_path
    |> Images.Utils.media_path()
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  rescue
    _ -> nil
  end

  @doc """
  Filters out all fields except `%Plug.Upload{}` fields.
  """
  def filter_plugs(params) do
    Enum.filter(params, fn param ->
      case param do
        {_, %Plug.Upload{}} -> true
        {_, _} -> false
      end
    end)
  end

  @spec handle_upload_error(upload_error_input) :: upload_error_result
  def handle_upload_error(err) do
    message =
      case err do
        {:error, {:create_image_sizes, reason}} ->
          gettext("Error while creating image sizes") <> " -> #{inspect(reason)}"

        {:error, :mkdir, reason} ->
          gettext("Path creation failed") <> " -> #{inspect(reason)}"

        {:error, :cp, {reason, src, dest}} ->
          gettext("Error while copying") <>
            " -> #{inspect(reason)}\nsrc..: #{src}\ndest.: #{dest}"

        :error ->
          gettext("Unknown error while creating image sizes.")
      end

    {:error, message}
  end

  def error_to_string(:too_large), do: gettext("File is too large")
  def error_to_string(:too_many_files), do: gettext("You have selected too many files")
  def error_to_string(:not_accepted), do: gettext("You have selected an unacceptable file type")

  defp create_upload_struct(meta, upload_entry, cfg_struct) do
    {:ok, %__MODULE__{meta: meta, upload_entry: upload_entry, cfg: cfg_struct}}
  end

  # A client's name for a file never selects a directory, whatever the
  # filename options, so every later step sees the last segment alone.
  defp get_valid_filename(%__MODULE__{upload_entry: %{client_name: client_name} = entry} = upload) do
    case Path.basename(client_name) do
      name when name in ["", ".", ".."] -> {:error, :empty_filename}
      name -> put_valid_filename(%{upload | upload_entry: %{entry | client_name: name}})
    end
  end

  defp put_valid_filename(
         %__MODULE__{
           upload_entry: %{client_name: _},
           cfg: %{force_filename: forced_filename, overwrite: true}
         } = upload
       )
       when is_binary(forced_filename) do
    new_meta = Map.merge(upload.meta, %{filename: forced_filename})
    upload = put_in(upload.meta, new_meta)

    {:ok, upload}
  end

  defp put_valid_filename(%__MODULE__{upload_entry: %{client_name: filename}, cfg: cfg} = upload) do
    random_filename? = Map.get(cfg, :random_filename, false)
    slugify_filename? = Map.get(cfg, :slugify_filename, false)

    upload =
      case random_filename? do
        true ->
          new_meta = Map.merge(upload.meta, %{filename: random_filename(filename)})
          put_in(upload.meta, new_meta)

        _ ->
          new_filename = (slugify_filename? && slugify_filename(filename)) || filename
          new_meta = Map.merge(upload.meta, %{filename: new_filename})
          put_in(upload.meta, new_meta)
      end

    {:ok, upload}
  end

  defp ensure_correct_ext(%__MODULE__{meta: %{filename: ""}}) do
    {:error, :empty_filename}
  end

  # Normalize .jpeg extension to .jpg
  defp ensure_correct_ext(%__MODULE__{meta: %{filename: filename}} = upload) do
    upload = put_in(upload.meta.filename, ensure_correct_extension(filename))

    {:ok, upload}
  end

  defp check_mimetype(%__MODULE__{upload_entry: %{client_type: content_type}, cfg: cfg} = upload) do
    if content_type in Map.get(cfg, :allowed_mimetypes) do
      {:ok, upload}
    else
      if Map.get(cfg, :allowed_mimetypes) == ["*"] do
        {:ok, upload}
      else
        {:error, :content_type, content_type, Map.get(cfg, :allowed_mimetypes)}
      end
    end
  end

  # Judged while it is still the temporary upload, by what arrived: see
  # `Brando.Uploads.ContentType`.
  defp check_contents(%__MODULE__{cfg: %ImageConfig{} = cfg, upload_entry: entry, meta: meta} = upload) do
    with {:ok, head} <- ContentType.head(meta.path),
         :ok <- ContentType.verify_image(head, meta.filename, entry.client_type, cfg.allowed_mimetypes) do
      {:ok, upload}
    else
      {:error, message} when is_binary(message) -> {:error, {:handle_upload_type, message}}
      {:error, _} -> {:error, {:handle_upload_type, "Failed to read image dimensions."}}
    end
  end

  defp check_contents(%__MODULE__{cfg: %VideoConfig{} = cfg, meta: meta} = upload) do
    with {:ok, head} <- ContentType.head(meta.path),
         :ok <- ContentType.verify_video(head, cfg.allowed_mimetypes) do
      {:ok, upload}
    else
      {:error, message} when is_binary(message) -> {:error, {:handle_upload_type, message}}
      {:error, _} -> {:error, {:handle_upload_type, gettext("Could not store uploaded file")}}
    end
  end

  defp check_contents(upload), do: {:ok, upload}

  # A raster image over the pixel limit or that cannot be read is refused while
  # it is still the temporary upload, before it can replace a stored original
  # (`overwrite`).
  defp check_pixels(%__MODULE__{cfg: %ImageConfig{}, upload_entry: %{client_type: type}} = upload)
       when type != "image/svg+xml" do
    case PixelLimit.check(upload.meta.path, PixelLimit.open_options([type, upload.meta[:filename]])) do
      :ok -> {:ok, upload}
      {:error, :too_many_pixels} -> {:error, {:handle_upload_type, PixelLimit.error_message()}}
      {:error, _} -> {:error, {:handle_upload_type, "Failed to read image dimensions."}}
    end
  end

  defp check_pixels(upload), do: {:ok, upload}

  defp create_upload_path(%__MODULE__{cfg: cfg} = upload) do
    with {:ok, upload_path} <- Storage.media_file(relative_upload_path(cfg)),
         :ok <- File.mkdir_p(upload_path) do
      {:ok, put_in(upload.meta, Map.put(upload.meta, :upload_path, upload_path))}
    else
      :error -> {:error, :mkdir, :outside_media_root}
      {:error, reason} -> {:error, :mkdir, reason}
    end
  end

  defp copy_uploaded_file(
         %__MODULE__{
           meta: %{filename: fname, path: src},
           cfg: %{upload_path: media_target_path} = cfg
         } = upload
       ) do
    requested = Path.join(relative_upload_path(cfg), fname)

    requested =
      cond do
        not is_struct(cfg, ImageConfig) -> requested
        Images.Delivery.versioned?(cfg) -> Images.Delivery.source_path(cfg, requested)
        Images.effective_cdn(cfg).enabled && !cfg.overwrite -> unique_filename(requested)
        true -> requested
      end

    with {:ok, joined_dest} <- Storage.media_file(requested),
         :ok <- File.mkdir_p(Path.dirname(joined_dest)),
         {:ok, dest} <- copy_to_destination(src, joined_dest, cfg) do
      media_path =
        Path.join(
          if(is_struct(cfg, ImageConfig), do: Path.dirname(requested), else: media_target_path),
          Path.basename(dest)
        )

      {:ok,
       put_in(
         upload.meta,
         Map.merge(upload.meta, %{
           filename: Path.basename(dest),
           uploaded_file: dest,
           media_path: media_path
         })
       )}
    else
      :error -> {:error, :cp, {:outside_media_root, src, fname}}
      {:error, reason, dest} -> {:error, :cp, {reason, src, dest}}
    end
  end

  # A file or video config's "/files/x" means the media root's "files/x". An
  # image's stored path is built from its config's and has to be relative
  # (`Images.Utils.media_path/1`), so such a config is refused before the copy.
  defp relative_upload_path(%ImageConfig{upload_path: upload_path}), do: upload_path

  defp relative_upload_path(%{upload_path: upload_path}) when is_binary(upload_path),
    do: String.trim_leading(upload_path, "/")

  defp relative_upload_path(cfg), do: Map.get(cfg, :upload_path)

  defp copy_to_destination(src, dest, %{overwrite: true}) do
    case File.cp(src, dest) do
      :ok -> {:ok, dest}
      {:error, reason} -> {:error, reason, dest}
    end
  end

  defp copy_to_destination(src, dest, _cfg), do: copy_exclusively(src, dest, dest)

  # Claim the name before copying: a simultaneous upload with another file's
  # bytes must choose a different name, even when both stores start together.
  defp copy_exclusively(src, requested, dest) do
    case File.write(dest, "", [:exclusive]) do
      :ok ->
        case File.cp(src, dest) do
          :ok ->
            {:ok, dest}

          {:error, reason} ->
            File.rm(dest)
            {:error, reason, dest}
        end

      {:error, :eexist} ->
        sibling = Path.join(Path.dirname(requested), unique_filename(Path.basename(requested)))
        copy_exclusively(src, requested, sibling)

      {:error, reason} ->
        {:error, reason, dest}
    end
  end

  # File record params for an object the client already PUT to S3.
  defp direct_file_params(upload) do
    %{
      title: upload.upload_entry.client_name,
      mime_type: upload.upload_entry.client_type,
      filesize: upload.upload_entry.client_size,
      filename: extract_filename_from_key(upload.meta.key),
      config_target: upload.meta.config_target,
      cdn: true,
      folder_id: upload_folder_id(upload)
    }
  end

  defp extract_filename_from_key(key) do
    {_, filename} = Brando.Utils.split_path(key)
    filename
  end

  defp create_local_file(upload, user) do
    Files.create_file(
      %{
        title: upload.upload_entry.client_name,
        mime_type: upload.upload_entry.client_type,
        filesize: upload.upload_entry.client_size,
        filename: upload.meta.filename,
        config_target: upload.meta.config_target,
        cdn: false,
        folder_id: upload_folder_id(upload)
      },
      user
    )
  end

  # The uploader's chosen folder, else the field's hidden folder
  defp upload_folder_id(%{meta: meta, cfg: cfg}),
    do: Brando.Media.Folders.upload_folder_id(meta[:folder_id], cfg)

  defp run_completed_callback({:ok, asset}, config, user) do
    CompletedCallback.run(config, asset, user)
    {:ok, asset}
  end

  defp run_completed_callback(error, _config, _user), do: error
end

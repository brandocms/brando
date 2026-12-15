defmodule Brando.Images.Crop do
  @moduledoc """
  Handles saving cropped/edited images from the Image Editor.
  """

  alias Brando.Authorization.Boundary
  alias Brando.Images
  alias Brando.Tenant.Storage

  @doc """
  Save a cropped image as a new copy.

  Writes the binary data as a new file with unique filename,
  creates a new Image record with same `config_target` as original,
  sets the provided focal point, and queues image processing.

  ## Examples

      iex> save_as_new_copy(original_image, binary_data, %{x: 50, y: 50}, user)
      {:ok, %Brando.Images.Image{}}
  """
  def save_as_new_copy(original_image, binary_data, focal, user) do
    Boundary.run(user, :create, Images.Image, fn user ->
      with :ok <- Boundary.authorize(user, :read, original_image),
           {:ok, original} <- Images.get_image(original_image.id),
           do: do_save_as_new_copy(original, binary_data, focal, user)
    end)
  end

  defp do_save_as_new_copy(original_image, binary_data, focal, user) do
    with {:ok, dimensions} <- measure(binary_data, {nil, nil}),
         do: save_as_new_copy(original_image, binary_data, dimensions, focal, user)
  end

  defp save_as_new_copy(original_image, binary_data, {width, height}, focal, user) do
    {:ok, cfg} = Images.get_config_for(original_image)
    new_path = crop_path(cfg, Brando.Utils.unique_filename(original_image.path), binary_data)

    new_image_params = %{
      path: new_path,
      content_hash: Images.Delivery.hash(binary_data),
      width: width,
      height: height,
      focal: focal,
      config_target: original_image.config_target,
      status: :unprocessed,
      sizes: %{},
      formats: []
    }

    changeset = Images.Image.changeset(%Images.Image{}, new_image_params, user)

    result =
      with :ok <- Boundary.change(user, :create, changeset),
           {:ok, _} <- Ecto.Changeset.apply_action(changeset, :insert),
           :ok <- write(new_path, binary_data) do
        Images.create_image(new_image_params, user)
      end

    case result do
      {:ok, image} ->
        Images.Processing.queue_processing(image, user)
        {:ok, image}

      error ->
        error
    end
  end

  @doc """
  Replace an existing image's original file with cropped binary data.

  Updates dimensions and focal point and queues reprocessing. A versioned
  image gets a new source path and keeps its last published sizes.

  ## Examples

      iex> save_replace(image, binary_data, %{x: 50, y: 50}, user)
      {:ok, %Brando.Images.Image{}}
  """
  def save_replace(image, binary_data, focal, user) do
    Boundary.run(user, :update, Images.Image, fn user ->
      with :ok <- Boundary.authorize(user, :update, image),
           {:ok, current} <- Images.get_image(image.id),
           do: do_save_replace(current, binary_data, focal, user)
    end)
  end

  defp do_save_replace(image, binary_data, focal, user) do
    with {:ok, dimensions} <- measure(binary_data, {image.width, image.height}),
         do: save_replace(image, binary_data, dimensions, focal, user)
  end

  defp save_replace(image, binary_data, {width, height}, focal, user) do
    {:ok, cfg} = Images.get_config_for(image)
    versioned = Images.Delivery.versioned?(cfg)
    path = if versioned, do: crop_path(cfg, image.path, binary_data), else: image.path

    update_params = %{
      path: path,
      content_hash: Images.Delivery.hash(binary_data),
      width: width,
      height: height,
      focal: focal,
      status: :unprocessed,
      sizes: if(versioned && image.cdn, do: image.sizes, else: %{}),
      formats: if(versioned && image.cdn, do: image.formats, else: [])
    }

    changeset =
      image
      |> Brando.Images.Image.changeset(update_params, user)
      |> Map.put(:action, :update)

    result =
      with :ok <- Boundary.change(user, :update, changeset),
           {:ok, _} <- Ecto.Changeset.apply_action(changeset, :update),
           :ok <- if(versioned, do: write(path, binary_data), else: overwrite(image, binary_data)) do
        Images.update_image(changeset, user)
      end

    case result do
      {:ok, updated_image} ->
        Images.Processing.queue_processing(updated_image, user)
        {:ok, updated_image}

      error ->
        error
    end
  end

  # The path comes from the image record, so it is checked before anything is
  # written: it stays in the media root and names an image. A replace writes
  # over a file that is there and creates none, but for an image on the CDN,
  # whose upload may have removed the local original: its file comes back here
  # for processing to upload again.
  defp overwrite(%{cdn: true, path: path}, binary_data), do: write(path, binary_data)

  defp overwrite(%{path: path}, binary_data) do
    with {:ok, dest_file} <- Storage.media_file(path),
         true <- File.regular?(dest_file) do
      write(path, binary_data)
    else
      _ -> {:error, :unsafe_media_path}
    end
  end

  # The editor can export a JPEG for a PNG source.
  defp crop_path(cfg, path, bytes) do
    if Images.Delivery.versioned?(cfg) do
      ext =
        case Brando.Uploads.ContentType.image(bytes) do
          "image/jpeg" -> ".jpg"
          "image/png" -> ".png"
          "image/webp" -> ".webp"
          _ -> Path.extname(path)
        end

      Images.Delivery.source_path(cfg, Path.rootname(path) <> ext)
    else
      path
    end
  end

  defp write(path, binary_data) do
    with {:ok, dest_file} <- Storage.media_file(path),
         true <- image_path?(path) do
      File.mkdir_p!(Path.dirname(dest_file))
      File.write!(dest_file, binary_data)
    else
      _ -> {:error, :unsafe_media_path}
    end
  end

  # Any stored original the image pipeline reads, which is more than an upload
  # may be now (`Brando.Uploads.image_exts/0`)
  defp image_path?(path), do: is_atom(Images.Metadata.type(path))

  # An image over the pixel limit is refused before it is written.
  defp measure(binary_data, fallback_dimensions) do
    # Use Image.from_binary instead of Image.open(path) to bypass the libvips
    # file cache, which returns stale dimensions when overwriting an existing file.
    case Image.from_binary(binary_data) do
      {:ok, img} ->
        with :ok <- Images.PixelLimit.check(img), do: {:ok, {Image.width(img), Image.height(img)}}

      {:error, _reason} ->
        {:ok, fallback_dimensions}
    end
  end
end

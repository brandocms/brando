defmodule Brando.Images.Processor.Vix do
  @moduledoc """
  Process images using the Image library (kipcole9/image) backed by libvips via Vix NIFs.

  Replaces the sharp-cli processor, eliminating the need for Node.js and external
  CLI tools (sharp-cli, dominant-color, gifsicle) on production servers.
  """

  @behaviour Brando.Images.Processor

  alias Brando.Images
  alias Brando.Images.PixelLimit

  require Logger

  @dominant_color_thumbnail 256

  @doc """
  Process image conversion without cropping.

  Scales the source image to the given width, the given height, or to fit
  inside both, preserving its aspect ratio, and never enlarges it. Output
  format and quality are applied according to the conversion parameters.
  """
  def process_image(%Images.ConversionParameters{
        image_id: image_id,
        size_key: size_key,
        crop: false,
        quality: quality,
        format: format,
        image_src_path: image_src_path,
        image_dest_path: image_dest_path,
        image_dest_rel_path: image_dest_rel_path,
        resize_values: resize_values
      }) do
    image_dest_dir = Path.dirname(image_dest_path)
    image_dest_path = Path.join(image_dest_dir, Path.basename(image_dest_path))

    quality = parse_quality(quality)
    {width, height} = extract_dimensions(resize_values)

    debug_desc = "vix:thumbnail(#{width || 0}x#{height || 0})"

    with {:ok, img} <- open_image(image_src_path),
         :ok <- PixelLimit.check(img),
         {box_width, box_height} = fit_box(img, width, height),
         {:ok, resized} <- Image.thumbnail(img, box_width, crop: :none, height: box_height, resize: :down),
         :ok <- write_image(resized, image_dest_path, format, quality) do
      {:ok,
       %Images.TransformResult{
         image_id: image_id,
         size_key: size_key,
         image_path: image_dest_rel_path,
         format: format,
         cmd_params: debug_desc
       }}
    else
      # Nothing was written: say so, rather than report a size that isn't there
      {:error, :too_many_pixels} = error ->
        Logger.error("==> process_image/ERROR: #{image_src_path} is over the pixel limit")
        error

      {:error, reason} ->
        Logger.error("""
        ==> process_image/ERROR (no crop)

        Error: #{inspect(reason)}
        Source: #{image_src_path}
        Dest: #{image_dest_path}
        Resize values: #{inspect(resize_values)}
        """)

        {:error, reason}
    end
  end

  def process_image(%Images.ConversionParameters{
        image_id: image_id,
        size_key: size_key,
        crop: true,
        quality: quality,
        format: format,
        image_src_path: image_src_path,
        image_dest_path: image_dest_path,
        image_dest_rel_path: image_dest_rel_path,
        resize_values: resize_values,
        crop_values: crop_values
      }) do
    image_dest_dir = Path.dirname(image_dest_path)
    image_dest_path = Path.join(image_dest_dir, Path.basename(image_dest_path))

    quality = parse_quality(quality)
    {resize_w, resize_h} = extract_dimensions(resize_values)

    debug_desc =
      "vix:thumbnail(#{resize_w || 0}x#{resize_h || 0})+crop(#{crop_values.left},#{crop_values.top},#{crop_values.width}x#{crop_values.height})"

    # Fitting inside the size that covers the crop can come out a pixel short
    # of it, as libvips rounds. A pixel of room keeps both sides at least as
    # large; the crop then takes the exact size. Sizing never asks for more
    # than the original, so only shrinking keeps that pixel from enlarging it.
    with {:ok, img} <- open_image(image_src_path),
         :ok <- PixelLimit.check(img),
         {:ok, resized} <- Image.thumbnail(img, resize_w + 1, height: resize_h + 1, resize: :down),
         {:ok, cropped} <- crop_image(resized, crop_values),
         :ok <- write_image(cropped, image_dest_path, format, quality) do
      {:ok,
       %Images.TransformResult{
         image_id: image_id,
         size_key: size_key,
         image_path: image_dest_rel_path,
         format: format,
         cmd_params: debug_desc
       }}
    else
      # Nothing was written: say so, rather than report a size that isn't there
      {:error, :too_many_pixels} = error ->
        Logger.error("==> process_image/ERROR: #{image_src_path} is over the pixel limit")
        error

      {:error, reason} ->
        Logger.error("""
        ==> process_image/ERROR (crop)

        Error: #{inspect(reason)}
        Source: #{image_src_path}
        Dest: #{image_dest_path}
        Resize values: #{inspect(resize_values)}
        Crop values: #{inspect(crop_values)}
        """)

        {:error, reason}
    end
  end

  @doc """
  Extract the dominant color from an image as a hex string.

  Reads a small thumbnail, which libvips shrinks while loading, so the
  original is never decoded at full size. Returns a `"#RRGGBB"` string, or
  `nil` on failure or for an image over `Brando.Images.PixelLimit`.
  """
  def get_dominant_color(image_path) do
    prefixed_image_path = Images.Utils.media_path(image_path)

    with :ok <- PixelLimit.check(prefixed_image_path),
         {:ok, img} <- Image.thumbnail(prefixed_image_path, @dominant_color_thumbnail),
         {:ok, [{r, g, b} | _]} <- Image.dominant_color(img, method: :imagequant, effort: 3) do
      r = round(r) |> min(255) |> max(0)
      g = round(g) |> min(255) |> max(0)
      b = round(b) |> min(255) |> max(0)

      "#" <>
        String.pad_leading(Integer.to_string(r, 16), 2, "0") <>
        String.pad_leading(Integer.to_string(g, 16), 2, "0") <>
        String.pad_leading(Integer.to_string(b, 16), 2, "0")
    else
      _ -> nil
    end
  rescue
    err ->
      Logger.error("==> get_dominant_color errored: #{inspect(err, pretty: true)}")
      nil
  end

  @doc """
  Verify that the Vix NIF is available by checking that the module is loaded.
  """
  def confirm_executable_exists do
    if Code.ensure_loaded?(Vix.Vips) do
      {:ok, {:executable, :exists}}
    else
      {:error, {:executable, :missing, "vix/libvips"}}
    end
  end

  # -- Private helpers --

  defp open_image(path) do
    if gif?(path) do
      Image.open(path, pages: :all)
    else
      Image.open(path)
    end
  end

  defp gif?(path), do: Path.extname(path) |> String.downcase() == ".gif"

  defp crop_image(img, %{left: left, top: top, width: width, height: height}) do
    # Clamp crop area to image dimensions
    img_width = Image.width(img)
    img_height = Image.height(img)

    left = min(left, max(0, img_width - width))
    top = min(top, max(0, img_height - height))
    width = min(width, img_width - left)
    height = min(height, img_height - top)

    Image.crop(img, left, top, width, height)
  end

  # Flat paths can still be serving the last successful render. Replace a
  # size only once its encoder finished, and leave retired paths for the
  # orphan sweep, which checks other environments and saved HTML.
  defp write_image(img, dest_path, format, quality) do
    file = Path.join(Path.dirname(dest_path), Ecto.UUID.generate() <> Path.extname(dest_path))

    try do
      with :ok <- encode(img, file, format, quality), do: File.rename(file, dest_path)
    after
      File.rm(file)
    end
  end

  defp encode(img, dest_path, "jpg", quality) do
    # Flatten alpha channel to white background for JPEGs
    img =
      case Vix.Vips.Operation.flatten(img, background: [255.0, 255.0, 255.0]) do
        {:ok, flattened} -> flattened
        {:error, _} -> img
      end

    case Image.write(img, dest_path, quality: quality) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp encode(img, dest_path, "png", quality) do
    Vix.Vips.Operation.pngsave(img, dest_path,
      palette: true,
      Q: quality,
      dither: 1.0,
      effort: 7,
      compression: 6
    )
  end

  defp encode(img, dest_path, _format, quality) do
    case Image.write(img, dest_path, quality: quality) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp extract_dimensions(resize_values) do
    width = Map.get(resize_values, :width)
    height = Map.get(resize_values, :height)
    {width, height}
  end

  # libvips fits a thumbnail inside width × height, and needs a width. A
  # geometry that gives one side gets, for the other, a length the image
  # can't reach at that side, so the given side alone decides: "700" is 700
  # wide, "x400" 400 tall. The bound holds for either orientation, since
  # thumbnail turns the image upright first.
  defp fit_box(img, width, nil), do: {width, beyond(img, width)}
  defp fit_box(img, nil, height), do: {beyond(img, height), height}
  defp fit_box(_img, width, height), do: {width, height}

  defp beyond(img, side) do
    {width, height} = {Image.width(img), Image.height(img)}
    ceil(side * max(width, height) / min(width, height)) + 1
  end

  defp parse_quality(q) when is_binary(q), do: String.to_integer(q)
  defp parse_quality(q) when is_integer(q), do: q
  defp parse_quality(_), do: 80
end

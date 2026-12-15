defmodule BrandoAdmin.API.Content.Upload.ImageController do
  @moduledoc """
  Controller for image crop replacement in the image editor.
  """
  use BrandoAdmin, :controller

  def original(conn, %{"id" => id}) do
    user = Brando.Utils.current_user(conn)

    with {id, ""} <- Integer.parse(id),
         :ok <- Brando.Authorization.Boundary.authorize_record(user, :read, Brando.Images.Image, id),
         %Brando.Images.Image{} = image <- Brando.Images.get_live_image(id),
         :ok <- Brando.Authorization.Boundary.authorize(user, :read, image),
         {:ok, bytes} <- Brando.Images.read_original(image) do
      conn
      |> merge_resp_headers(Brando.Plug.Media.media_headers(image.path))
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_content_type(MIME.from_path(image.path), nil)
      |> send_resp(200, bytes)
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  @doc """
  Replace an existing image's file with a cropped version.

  Receives the image blob and image_id, replaces the original file,
  updates dimensions/focal/status, and queues reprocessing.
  """
  def replace_crop(conn, %{"image_id" => image_id, "image" => upload, "focal_x" => fx, "focal_y" => fy} = params) do
    user = Brando.Utils.current_user(conn)
    mode = Brando.Images.Focal.mode(%{mode: params["focal_mode"]})
    focal = %{x: String.to_integer(fx), y: String.to_integer(fy), mode: mode}

    with {:ok, image} <- Brando.Images.get_image(image_id),
         {:ok, binary_data} <- File.read(upload.path),
         {:ok, _updated_image} <- Brando.Images.Crop.save_replace(image, binary_data, focal, user) do
      json(conn, %{status: 200, image_id: image.id})
    else
      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{status: 403, error: "You do not have permission to edit this image."})

      {:error, :too_many_pixels} ->
        conn |> put_status(:unprocessable_entity) |> json(%{status: 422, error: Brando.Images.PixelLimit.error_message()})

      {:error, reason} ->
        json(conn, %{status: 500, error: "Error replacing image: #{inspect(reason)}"})
    end
  end
end

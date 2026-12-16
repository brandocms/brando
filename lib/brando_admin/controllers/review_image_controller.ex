defmodule BrandoAdmin.ReviewImageController do
  use BrandoAdmin, :controller

  def show(conn, %{"token" => token}) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case Brando.Impact.Photos.resolve(token, conn.assigns[:current_user], conn.assigns[:current_site]) do
      {:ok, path} ->
        conn
        |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
        |> put_resp_header("cross-origin-resource-policy", "same-origin")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_content_type(MIME.from_path(path), nil)
        |> send_file(200, path)

      :error ->
        send_resp(conn, 404, "")
    end
  end
end

defmodule E2eProjectWeb.LockdownController do
  use BrandoWeb, :controller

  alias Brando.Plug.Lockdown

  plug :put_layout, false
  plug :put_root_layout, html: {E2eProjectWeb.Layouts, :lockdown}

  def index(conn, _params), do: render_form(conn, false)

  def unlock(conn, %{"password" => password}) do
    if Lockdown.password?(conn, password) do
      conn |> Lockdown.authorize_session() |> redirect(to: "/")
    else
      conn |> put_status(:unauthorized) |> render_form(true)
    end
  end

  defp render_form(conn, failed?) do
    language = get_session(conn, :language) || "en"
    Gettext.put_locale(Brando.Gettext, language)

    render(conn, :index,
      language: language,
      failed?: failed?,
      password?: Lockdown.password() != nil
    )
  end
end

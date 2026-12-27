defmodule Brando.Test.VisitorController do
  @moduledoc false
  use Phoenix.Controller, formats: [:html]

  plug Brando.Plug.Tenant

  def index(conn, _params), do: send_resp(conn, 200, "Visitor form")

  def unlock(conn, %{"password" => password}) do
    if Brando.Plug.Lockdown.password?(conn, password),
      do: conn |> Brando.Plug.Lockdown.authorize_session() |> redirect(to: "/"),
      else: send_resp(conn, 401, "Visitor form")
  end
end

defmodule Brando.Test.LockdownRouter do
  @moduledoc false
  use Phoenix.Router
  import Brando.Router
  import Phoenix.LiveView.Router

  admin_routes do
  end

  pipeline :browser do
    plug :fetch_session
  end

  pipeline :brando_site do
    plug Brando.Plug.Lockdown
    plug Brando.Plug.Tenant
  end

  scope "/" do
    pipe_through :browser
    get "/visitor", Brando.Test.VisitorController, :index, as: :lockdown
    post "/visitor", Brando.Test.VisitorController, :unlock, as: :lockdown
  end

  scope "/" do
    pipe_through [:browser, :brando_site]
    page_routes()
  end
end

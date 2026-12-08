defmodule Brando.IgniterCase.Site do
  @moduledoc false
  # The projects, install and generator the Mix.Brando.Igniter.Site*Test files
  # share

  alias Brando.IgniterCase

  # A new phx.new application, before Brando: its homepage as phx.new wrote it.
  @external_resource Path.expand("../../fixtures/phx_new/home.html.heex", __DIR__)
  @phx_home File.read!(Path.expand("../../fixtures/phx_new/home.html.heex", __DIR__))
  @phx_page_controller """
  defmodule StudioWeb.PageController do
    use StudioWeb, :controller

    def home(conn, _params) do
      render(conn, :home)
    end
  end
  """

  def phx_home, do: @phx_home
  def phx_page_controller, do: @phx_page_controller

  def project(extra_routes \\ ~s(get "/", PageController, :home), files \\ %{}) do
    IgniterCase.phoenix_project(
      files:
        %{
          "lib/studio_web/router.ex" => """
          defmodule StudioWeb.Router do
            use StudioWeb, :router
            import Brando.Router
            pipeline :browser do
              plug :accepts, ["html"]
            end
            admin_routes "/admin" do
              live "/", StudioAdmin.DashboardLive
            end
            scope "/", StudioWeb do
              pipe_through :browser
              get "/health", HealthController, :show
              #{extra_routes}
            end
          end
          """,
          "lib/studio_web/controllers/page_controller.ex" => "# Existing Phoenix controller\n",
          "lib/studio_web/controllers/page_html/home.html.heex" => "Existing Phoenix homepage",
          "lib/studio_web/components/layouts/root.html.heex" => "Existing Phoenix layout"
        }
        |> Map.merge(files)
    )
  end

  def generate(project, options \\ []), do: Igniter.compose_task(project, Mix.Tasks.Brando.Gen.Site, options)

  def fresh(files \\ %{}) do
    IgniterCase.phoenix_project(
      files:
        Map.merge(
          %{
            "lib/studio_web/router.ex" => """
            defmodule StudioWeb.Router do
              use StudioWeb, :router
              pipeline :browser do
                plug :accepts, ["html"]
              end
              scope "/", StudioWeb do
                pipe_through :browser
                get "/", PageController, :home
              end
            end
            """,
            "lib/studio_web/controllers/page_controller.ex" => @phx_page_controller,
            "lib/studio_web/controllers/page_html/home.html.heex" => @phx_home
          },
          files
        )
    )
  end

  def install(project, options \\ ["--yes"]), do: Igniter.compose_task(project, Mix.Tasks.Brando.Install, options)

  # install(fresh(), options), run once per VM (IgniterCase.shared_task/3)
  def planned(options \\ ["--yes"]), do: IgniterCase.shared_task(fresh(), Mix.Tasks.Brando.Install, options)
end

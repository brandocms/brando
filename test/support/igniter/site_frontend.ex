defmodule Brando.IgniterCase.SiteFrontend do
  @moduledoc false
  # The project, install and generator the Mix.Brando.Igniter.SiteFrontend*Test
  # files share

  alias Brando.IgniterCase

  @external_resource Path.expand("../../fixtures/phx_new/home.html.heex", __DIR__)
  @phx_home File.read!(Path.expand("../../fixtures/phx_new/home.html.heex", __DIR__))

  defp fresh do
    IgniterCase.phoenix_project(
      files: %{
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
        "lib/studio_web/controllers/page_controller.ex" => """
        defmodule StudioWeb.PageController do
          use StudioWeb, :controller

          def home(conn, _params) do
            render(conn, :home)
          end
        end
        """,
        "lib/studio_web/controllers/page_html/home.html.heex" => @phx_home
      }
    )
  end

  # install/1, installed/1 and generated/2 run once per VM for their arguments
  # (IgniterCase.shared_task/3)
  def install(options), do: IgniterCase.shared_task(fresh(), Mix.Tasks.Brando.Install, ["--yes" | options])

  def installed(options),
    do:
      IgniterCase.shared({__MODULE__, :installed, options}, fn ->
        options |> install() |> tap(&([] = &1.issues)) |> IgniterCase.apply_and_reload()
      end)

  def generate(igniter, options), do: Igniter.compose_task(igniter, Mix.Tasks.Brando.Gen.Site, options)
  def generated(igniter, options), do: IgniterCase.shared_task(igniter, Mix.Tasks.Brando.Gen.Site, options)

  def config(igniter, file \\ "config/brando.exs"), do: IgniterCase.source(igniter, file)

  def notice?(igniter, text), do: Enum.any?(igniter.notices, &(&1 =~ text))
end

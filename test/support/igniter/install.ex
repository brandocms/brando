defmodule Brando.IgniterCase.Install do
  @moduledoc false
  # The project and install the Mix.Brando.Igniter.Install*Test files share

  alias Brando.IgniterCase
  alias Mix.Tasks.Brando.Install

  def project(files \\ %{}) do
    IgniterCase.phoenix_project(
      files:
        Map.merge(
          %{
            "config/config.exs" => """
            import Config
            config :studio, StudioWeb.Endpoint, secret_key_base: "existing-secret", live_view: [signing_salt: "existing-lv-salt"]
            import_config "dev.exs"
            """,
            "config/dev.exs" => "import Config\n",
            "assets/css/app.css" => "/* Existing Phoenix assets */",
            "lib/studio_web/gettext.ex" => "defmodule StudioWeb.Gettext do\n use Gettext.Backend, otp_app: :studio\nend\n"
          },
          files
        )
    )
  end

  def install(igniter, args \\ []), do: Igniter.compose_task(igniter, Install, args)

  # install(project(), args), run once per VM (IgniterCase.shared_task/3)
  def planned(args \\ []), do: IgniterCase.shared_task(project(), Install, args)
end

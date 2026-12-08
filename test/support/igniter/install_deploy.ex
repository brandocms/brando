defmodule Brando.IgniterCase.InstallDeploy do
  @moduledoc false
  # The project and install the Mix.Brando.Igniter.InstallDeploy*Test files
  # share

  alias Brando.IgniterCase
  alias Mix.Tasks.Brando.Install

  def project(files \\ %{}) do
    IgniterCase.phoenix_project(
      files:
        Map.merge(
          %{
            "config/config.exs" => "import Config\nimport_config \"\#{config_env()}.exs\"\n",
            "config/dev.exs" => "import Config\n",
            "config/prod.exs" => "import Config\nconfig :logger, level: :info\n"
          },
          files
        )
    )
  end

  def install(igniter, args \\ ["--yes"]), do: Igniter.compose_task(igniter, Install, args)

  # install(project()), run once per VM (IgniterCase.shared_task/3)
  def planned, do: IgniterCase.shared_task(project(), Install, ["--yes"])

  def notice?(igniter, text), do: Enum.any?(igniter.notices, &(&1 =~ text))
end

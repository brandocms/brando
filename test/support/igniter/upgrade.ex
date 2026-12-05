defmodule Brando.IgniterCase.Upgrade do
  @moduledoc false
  # What the Mix.Brando.Igniter.Upgrade*Test files share

  alias Brando.IgniterCase

  def installed_version, do: Application.spec(:brando, :vsn) |> to_string()

  def version_change(files) do
    IgniterCase.phoenix_project(files: files)
    |> Igniter.compose_task(Mix.Tasks.Brando.Upgrade, ["0.54.0", installed_version()])
  end

  def migrate55(files), do: IgniterCase.phoenix_project(files: files) |> Igniter.compose_task("brando.migrate55", [])
end

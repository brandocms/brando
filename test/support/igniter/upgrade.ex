defmodule Brando.IgniterCase.Upgrade do
  @moduledoc false
  # What the Mix.Brando.Igniter.Upgrade*Test files share

  def installed_version, do: Application.spec(:brando, :vsn) |> to_string()
end

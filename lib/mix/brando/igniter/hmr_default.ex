if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.HMRDefault do
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    @moduledoc false

    # An application's `hmr` decides where the site loads its assets from
    # (`Brando.HTML`): unset, it is not `false`, so every environment but
    # production loads them from the Vite dev server, `:test` and `:e2e`
    # included. `config.exs` turns it off for all of them, and `dev.exs` back
    # on for development.

    alias Igniter.Project.Config

    @doc """
    Sets `hmr: false` in `config/config.exs` when it sets no `hmr` for
    `otp_app`, and then `hmr: true` in `config/dev.exs` when that sets none.
    An application with `hmr` in `config.exs` is left as it is.
    """
    def plan(igniter, otp_app) do
      if Config.configures_key?(igniter, "config.exs", otp_app, [:hmr]) do
        igniter
      else
        igniter
        |> Config.configure_new("config.exs", otp_app, [:hmr], false)
        |> Config.configure_new("dev.exs", otp_app, [:hmr], true)
      end
    end
  end
else
  defmodule Mix.Brando.Igniter.HMRDefault do
    @moduledoc false
    # Revisit this source when the optional dependency becomes available.
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end

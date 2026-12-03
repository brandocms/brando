defmodule Brando.Doctor.Checks.SiteAssetsOutsideDev do
  @moduledoc """
  Whether the site loads its built assets under `:test`, `:e2e` and
  `:staging`, each checked when its `config/<env>.exs` exists. Outside
  production the site loads its assets from the Vite dev server unless the
  application sets `hmr: false` (`Brando.HTML`), so an application that sets
  `hmr` only in `dev.exs` and `prod.exs` renders its pages there with the
  scripts and styles of whatever answers on Vite's port, or none.

  Each environment's configuration is read as
  `Brando.Doctor.Checks.TestDatabase` reads the test configuration. Runs in
  development only.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  alias Brando.Doctor.Checks.TestDatabase
  alias Brando.Doctor.Context

  @envs [:test, :e2e, :staging]

  @impl true
  def id, do: "site_assets_outside_dev"

  @impl true
  def label, do: dgettext("doctor", "Site assets outside development")

  @impl true
  def needs_source?, do: true

  @impl true
  def run(%Context{root: root}) do
    if Brando.env() == :dev,
      do: check(root, Brando.otp_app()),
      else: skipped(dgettext("doctor", "checked in development"))
  end

  @doc "Checks the configuration of the project at `root` for `otp_app`."
  def check(root, otp_app) do
    case Enum.filter(@envs, &File.exists?(Path.join(root, "config/#{&1}.exs"))) do
      [] ->
        skipped(dgettext("doctor", "no config/test.exs, e2e.exs or staging.exs"))

      envs ->
        case hmr(root, envs, otp_app) do
          {:ok, hmr} -> evaluate(hmr, otp_app)
          {:error, reason} -> skipped(reason)
        end
    end
  end

  # Each environment's `hmr`, or the first configuration that cannot be read
  defp hmr(root, envs, otp_app) do
    Enum.reduce_while(envs, {:ok, []}, fn env, {:ok, hmr} ->
      case TestDatabase.env_config(root, env) do
        {:ok, config} -> {:cont, {:ok, hmr ++ [{env, config |> Keyword.get(otp_app, []) |> Keyword.get(:hmr)}]}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Whether each `{env, hmr}` loads the site's built assets: `hmr` is `false`."
  def evaluate(hmr, otp_app) do
    envs = Enum.map_join(hmr, ", ", fn {env, _hmr} -> inspect(env) end)

    case for({env, value} <- hmr, value !== false, do: inspect(env)) do
      [] ->
        ok(dgettext("doctor", "the site loads its built assets under %{envs}", envs: envs))

      dev_server ->
        warning(
          dgettext("doctor", "the site loads its assets from the Vite dev server under %{envs}",
            envs: Enum.join(dev_server, ", ")
          ),
          fix:
            dgettext(
              "doctor",
              "add config :%{app}, hmr: false to config/config.exs, and set hmr: true in config/dev.exs only",
              app: otp_app
            )
        )
    end
  end
end

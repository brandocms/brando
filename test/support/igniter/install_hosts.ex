defmodule Brando.IgniterCase.InstallHosts do
  @moduledoc false
  # The project, install and readers the Mix.Brando.Igniter.InstallHosts*Test
  # files share

  alias Brando.IgniterCase
  alias Mix.Tasks.Brando.Install

  def project(files \\ %{}) do
    IgniterCase.phoenix_project(
      files:
        Map.merge(
          %{
            "config/config.exs" => "import Config\nimport_config \"\#{config_env()}.exs\"\n",
            "config/dev.exs" => "import Config\nconfig :studio, StudioWeb.Endpoint, check_origin: false\n",
            "config/prod.exs" => """
            import Config
            config :studio, StudioWeb.Endpoint, cache_static_manifest: "priv/static/cache_manifest.json"
            config :brando, media_path: "./media", log_dir: "./log"
            """
          },
          files
        )
    )
  end

  def install(igniter, args), do: Igniter.compose_task(igniter, Install, args)

  def check_origin(igniter) do
    quoted = igniter.rewrite |> Rewrite.source!("config/prod.exs") |> Rewrite.Source.get(:quoted)

    {_, origins} =
      Macro.prewalk(quoted, nil, fn
        {{:__block__, _, [:check_origin]}, value} = node, nil -> {node, value}
        node, found -> {node, found}
      end)

    origins |> Code.eval_quoted() |> elem(0)
  end

  def host(igniter, path) do
    [_, host] = Regex.run(~r/^export PHX_HOST="([^"]*)"$/m, IgniterCase.source(igniter, path))
    host
  end
end

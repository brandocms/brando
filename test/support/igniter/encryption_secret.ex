defmodule Brando.IgniterCase.EncryptionSecret do
  @moduledoc false
  # What the Mix.Brando.Igniter.EncryptionSecret*Test files share

  alias Brando.IgniterCase
  alias Mix.Brando.Igniter.Install.Docker
  alias Mix.Tasks.Brando.Install

  @secret_files ~w(.envrc.prod .envrc.staging config/dev.secret.exs)

  def project(files \\ %{}) do
    IgniterCase.phoenix_project(
      files:
        Map.merge(
          %{
            "config/config.exs" => "import Config\nimport_config \"\#{config_env()}.exs\"\n",
            "config/dev.exs" => "import Config\nconfig :studio, StudioWeb.Endpoint, check_origin: false\n",
            "config/prod.exs" => "import Config\nconfig :logger, level: :info\n",
            "config/runtime.exs" => """
            import Config

            if config_env() == :prod do
              config :studio, StudioWeb.Endpoint, secret_key_base: System.get_env("SECRET_KEY_BASE")
            end
            """
          },
          files
        )
    )
  end

  def install(igniter), do: Igniter.compose_task(igniter, Install, ["--yes"])

  # install(project()), run once per VM (IgniterCase.shared_task/3)
  def planned, do: IgniterCase.shared_task(project(), Install, ["--yes"])

  def upgrade(igniter),
    do:
      Igniter.compose_task(igniter, Mix.Tasks.Brando.Upgrade, ["0.54.0", Application.spec(:brando, :vsn) |> to_string()])

  def notice?(igniter, text), do: Enum.any?(igniter.notices, &(&1 =~ text))

  def secrets_task(igniter),
    do: for({"do", ["loadpaths", "--no-deps-check", "+", "brando.install.secrets" | paths]} <- igniter.tasks, do: paths)

  # What the secrets task writes, in place of the markers.
  def filled(igniter) do
    @secret_files
    |> Enum.filter(&Igniter.exists?(igniter, &1))
    |> Enum.reduce(igniter, &fill(&2, &1))
  end

  def fill(igniter, path) do
    Igniter.update_file(igniter, path, fn source ->
      Rewrite.Source.update(source, :content, &String.replace(&1, ~r/__BRANDO_[A-Z_]+__/, "filled-in"))
    end)
  end

  def in_docker_context?(igniter, path),
    do: not Docker.context_excludes?(IgniterCase.source(igniter, ".dockerignore"), path)

  def write!(dir, files) do
    for {path, contents} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), contents)
    end
  end

  # The configuration a config file evaluates to, with the environment
  # variable set to `value` (nil: unset).
  def read_config(path, env, value) do
    previous = System.get_env("BRANDO_ENCRYPTION_SECRET")
    if value, do: System.put_env("BRANDO_ENCRYPTION_SECRET", value), else: System.delete_env("BRANDO_ENCRYPTION_SECRET")

    try do
      path |> Config.Reader.read!(env: env, target: :host) |> get_in([:brando, Brando.Crypto, :secret])
    after
      if previous,
        do: System.put_env("BRANDO_ENCRYPTION_SECRET", previous),
        else: System.delete_env("BRANDO_ENCRYPTION_SECRET")
    end
  end
end

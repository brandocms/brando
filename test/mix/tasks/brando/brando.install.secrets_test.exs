defmodule Mix.Tasks.Brando.Install.SecretsTest do
  # How Igniter runs the secrets task after an install: as `mix <task> <argv>`
  # in the application, which has Brando as a path dependency here, the case
  # where Mix compiles Brando in full whenever `config :brando` changes.
  use ExUnit.Case, async: true

  alias Mix.Tasks.Brando.Install.Secrets

  @moduletag :tmp_dir

  @tag timeout: :timer.minutes(3)
  test "fills the secret in without compiling Brando, so one compile follows the install", %{tmp_dir: dir} do
    write!(dir, %{
      "mix.exs" => """
      defmodule Site.MixProject do
        use Mix.Project
        def project, do: [app: :site, version: "0.1.0", deps: [{:brando, path: "brando"}]]
      end
      """,
      "config/config.exs" => """
      import Config
      if File.exists?(Path.join(__DIR__, "dev.secret.exs")), do: import_config("dev.secret.exs")
      """,
      "brando/mix.exs" => """
      defmodule Brando.MixProject do
        use Mix.Project
        def project, do: [app: :brando, version: "0.1.0"]
      end
      """,
      "brando/lib/brando.install.secrets.ex" => File.read!("lib/mix/tasks/brando.install.secrets.ex")
    })

    # The installer runs on a compiled Brando, then writes its configuration.
    # Mix looks at a changed configuration only when the newest config file is
    # newer, in whole seconds, than the newest one at Brando's last compile.
    # In an install, Brando's own compile of several seconds lies between the
    # two; here the writes below can land in the same second as the first
    # configuration, so that one is dated back.
    File.touch!(Path.join(dir, "config/config.exs"), System.os_time(:second) - 60)
    assert brando_compiles(mix(dir, ["compile"])) == 1

    write!(dir, %{
      "config/brando.exs" => "import Config\nconfig :brando, installed: true\n",
      "config/dev.secret.exs" =>
        ~s|import Config\nconfig :brando, Brando.Crypto, secret: "__BRANDO_ENCRYPTION_SECRET__"\n|
    })

    File.write!(Path.join(dir, "config/config.exs"), "import_config \"brando.exs\"\n", [:append])

    {task, argv} = Secrets.task(["config/dev.secret.exs"])
    filled = mix(dir, [task | argv])
    assert filled =~ "Generated the secrets in config/dev.secret.exs"
    assert brando_compiles(filled) == 0
    refute File.read!(Path.join(dir, "config/dev.secret.exs")) =~ "__BRANDO_"

    assert brando_compiles(mix(dir, ["compile"])) == 1
    assert brando_compiles(mix(dir, ["compile"])) == 0
  end

  defp write!(dir, files) do
    for {path, contents} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), contents)
    end
  end

  defp mix(dir, args) do
    env = [
      {"MIX_ENV", "dev"},
      {"MIX_BUILD_PATH", nil},
      {"MIX_BUILD_ROOT", nil},
      {"MIX_DEPS_PATH", nil},
      {"MIX_LOCKFILE", nil}
    ]

    options = [cd: dir, env: env, stderr_to_stdout: true]
    {output, status} = System.cmd(System.find_executable("elixir"), ["-S", "mix" | args], options)
    assert status == 0, output
    output
  end

  # Mix names a dependency (`==> brando`) before it compiles it.
  defp brando_compiles(output) do
    output
    |> String.split("\n")
    |> Enum.map_reduce(nil, fn
      "==> " <> app, _app -> {nil, app}
      line, app -> {{app, line}, app}
    end)
    |> elem(0)
    |> Enum.count(fn
      {"brando", line} -> line =~ ~r/^Compiling \d+ files? \(\.ex\)$/
      _line -> false
    end)
  end
end

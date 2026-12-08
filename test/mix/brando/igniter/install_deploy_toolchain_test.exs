defmodule Mix.Brando.Igniter.InstallDeployToolchainTest do
  # The .tool-versions brando.install pins a Florist deploy's build to.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1; sets environment variables
  use ExUnit.Case, async: false

  import Brando.IgniterCase.InstallDeploy, only: [project: 0, project: 1, install: 1, notice?: 2]

  alias Brando.IgniterCase
  alias Mix.Brando.Igniter.Install.Toolchain
  alias Mix.Brando.Install.Templates

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  # A version manager's data folder (asdf's or mise's) with a folder for each
  # `{tool, name}` install, and the folder itself.
  defp data_dir(installs) do
    dir = Path.join(System.tmp_dir!(), "brando-toolchain-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    for {tool, name} <- installs, do: File.mkdir_p!(Path.join([dir, "installs", tool, name]))
    dir
  end

  defp installed(dir, tool, name), do: Path.join([dir, "installs", tool, name])

  # The install runs the Erlang and Elixir a version manager installed under
  # the names the pin gives, and no folder above the application pins a
  # toolchain.
  defp toolchain(igniter, overrides \\ fn _data -> %{} end) do
    data = data_dir([{"erlang", "28.5.0.8"}, {"elixir", "1.20.4-otp-28"}])

    defaults = %{
      running: %{
        "erlang" => installed(data, "erlang", "28.5.0.8"),
        "elixir" => installed(data, "elixir", "1.20.4-otp-28")
      },
      data_dirs: [data],
      parents: []
    }

    Igniter.assign(igniter, :brando_toolchain, Map.merge(defaults, overrides.(data)))
  end

  defp no_pin_notice?(igniter, reason),
    do:
      Enum.any?(
        igniter.notices,
        &(&1 =~ "No .tool-versions was written: #{reason}" and &1 =~ "erlang 28.5.0.8" and
            &1 =~ "`mise install erlang elixir nodejs pnpm`")
      )

  test "a new application gets a .tool-versions when it runs the pinned Erlang and Elixir, once" do
    igniter = project() |> toolchain() |> install()
    assert igniter.issues == []
    assert IgniterCase.source(igniter, ".tool-versions") == Templates.contents(:copy, "tool-versions")
    assert notice?(igniter, "Run `mise install nodejs pnpm` (or `asdf install nodejs` and `asdf install pnpm`)")
    assert notice?(igniter, "`mise plugins update pnpm`")

    rerun = igniter |> IgniterCase.apply_and_reload() |> install()
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun, ".tool-versions")
    refute notice?(rerun, ".tool-versions")
  end

  test "a new application that pins its own toolchain gets a suggestion, not a .tool-versions" do
    for path <-
          ~w(.tool-versions .mise.toml mise.toml mise.local.toml .mise/config.toml .config/mise/config.toml .nvmrc .node-version) do
      igniter = project(%{path => "22\n"}) |> toolchain() |> install()
      assert igniter.issues == []
      Igniter.Test.assert_unchanged(igniter, path)
      if path != ".tool-versions", do: refute(Igniter.exists?(igniter, ".tool-versions"), path)
      assert no_pin_notice?(igniter, "the application pins its toolchain in #{path}"), path
    end
  end

  test "a new application below a folder that pins a toolchain gets a suggestion, not a .tool-versions" do
    parent = Path.join(System.tmp_dir!(), "brando-toolchain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    on_exit(fn -> File.rm_rf!(parent) end)
    File.write!(Path.join(parent, ".tool-versions"), "elixir 1.19.5-otp-28\n")

    igniter = project() |> toolchain(fn _data -> %{parents: [Path.join(parent, "empty"), parent]} end) |> install()
    assert igniter.issues == []
    refute Igniter.exists?(igniter, ".tool-versions")
    assert no_pin_notice?(igniter, "#{parent}/.tool-versions pins a toolchain for the folders below it")
  end

  test "a new install that does not run the version manager's pinned installs suggests the .tool-versions" do
    # Another version; the same Elixir under another name (asdf's 1.20.4,
    # built from source), whose shim would not find 1.20.4-otp-28; an Elixir
    # outside the version managers (Homebrew), with theirs installed too.
    for {tool, running} <- [
          {"erlang", &installed(&1, "erlang", "27.2")},
          {"elixir", &installed(&1, "elixir", "1.19.5-otp-28")},
          {"elixir", &installed(&1, "elixir", "1.20.4")},
          {"elixir", fn _ -> "/opt/homebrew/Cellar/elixir/1.20.4" end}
        ] do
      igniter =
        project()
        |> toolchain(fn data ->
          %{
            running:
              %{"erlang" => installed(data, "erlang", "28.5.0.8"), "elixir" => installed(data, "elixir", "1.20.4-otp-28")}
              |> Map.put(tool, running.(data))
          }
        end)
        |> install()

      assert igniter.issues == []
      refute Igniter.exists?(igniter, ".tool-versions"), running.("data")

      assert no_pin_notice?(igniter, "this install does not run the Erlang 28.5.0.8 and Elixir 1.20.4-otp-28"),
             running.("data")
    end
  end

  test "a new install run through a version manager's alias of the pinned install gets the .tool-versions" do
    igniter =
      project()
      |> toolchain(fn data ->
        File.ln_s!("./1.20.4-otp-28", installed(data, "elixir", "1.20"))
        %{running: %{"erlang" => installed(data, "erlang", "28.5.0.8"), "elixir" => installed(data, "elixir", "1.20")}}
      end)
      |> install()

    assert IgniterCase.source(igniter, ".tool-versions") == Templates.contents(:copy, "tool-versions")
  end

  test "the running Erlang and Elixir are pinned installs only where asdf or mise installed them under the pinned names" do
    pins = %{"erlang" => "28.5.0.8", "elixir" => "1.20.4-otp-28"}
    elixir = :code.lib_dir(:elixir) |> Path.join("../..") |> Path.expand()
    erlang = to_string(:code.root_dir())
    mise = data_dir([])
    asdf = data_dir([])
    env = Map.new(~w(MISE_DATA_DIR ASDF_DATA_DIR), &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(env, fn {key, value} -> if value, do: System.put_env(key, value), else: System.delete_env(key) end)
    end)

    System.put_env(%{"MISE_DATA_DIR" => mise, "ASDF_DATA_DIR" => asdf})

    link = fn dir, tool, name, target ->
      File.mkdir_p!(Path.join([dir, "installs", tool]))
      File.ln_s!(target, installed(dir, tool, name))
    end

    refute Toolchain.pinned_install?(pins)

    # The running Elixir, named as asdf names one it built from source.
    link.(mise, "erlang", "28.5.0.8", erlang)
    link.(mise, "elixir", "1.20.4", elixir)
    refute Toolchain.pinned_install?(pins)

    # The pinned names, but Elixir with another manager than Erlang.
    link.(asdf, "elixir", "1.20.4-otp-28", elixir)
    refute Toolchain.pinned_install?(pins)

    link.(asdf, "erlang", "28.5.0.8", erlang)
    assert Toolchain.pinned_install?(pins)
  end

  test "the folders searched for a pin stop at the home folder, a symlinked one included" do
    base = data_dir([]) |> Brando.Utils.real_path()
    home = Path.join(base, "home")
    File.mkdir_p!(Path.join(home, "dev/app"))
    File.write!(Path.join(home, ".tool-versions"), "elixir 1.19.5-otp-28\n")
    File.ln_s!(home, Path.join(base, "link"))

    # As File.cwd!/0 gives it: the real path.
    for given <- [home, Path.join(base, "link")] do
      assert Toolchain.parents(Path.join(home, "dev/app"), given) == [Path.join(home, "dev")], given
    end
  end

  test "a rerun on an application without a .tool-versions leaves it so, without a notice" do
    installed =
      project()
      |> toolchain(
        &%{running: %{"erlang" => installed(&1, "erlang", "27.2"), "elixir" => installed(&1, "elixir", "1.20.4-otp-28")}}
      )
      |> install()

    rerun = installed |> IgniterCase.apply_and_reload() |> toolchain() |> install()
    assert rerun.issues == []
    refute Igniter.exists?(rerun, ".tool-versions")
    refute notice?(rerun, ".tool-versions")
  end

  test "the .tool-versions template pins what the Dockerfile and asset templates build with" do
    pins =
      for line <- String.split(Templates.contents(:copy, "tool-versions"), "\n", trim: true), into: %{} do
        [tool, version] = String.split(line)
        {tool, version}
      end

    assert pins |> Map.keys() |> Enum.sort() == ~w(elixir erlang nodejs pnpm)

    dockerfile = Templates.contents(:copy, "Dockerfile")
    assert [_ | _] = pnpm = Regex.scan(~r/pnpm@(\S+)/, dockerfile, capture: :all_but_first)
    assert Enum.uniq(pnpm) == [[pins["pnpm"]]]

    for package <- ~w(assets/backend/package.json assets/frontend/package.json) do
      assert Jason.decode!(Templates.contents(:copy, package))["packageManager"] == "pnpm@#{pins["pnpm"]}", package
    end

    assert [_ | _] = node = Regex.scan(~r/^FROM\s+node:(\d+)/m, dockerfile, capture: :all_but_first)
    assert Enum.uniq(node) == [[pins["nodejs"] |> String.split(".") |> hd()]]

    # The Erlang and Elixir each twined/fehn tag the Dockerfile may build on
    # has (4.2 and 4.2-noble are Ubuntu 24.04, 4.2-jammy 22.04, 4.2-focal
    # 20.04); a new tag goes here when the pins move to it.
    fehn =
      ~w(4.2 4.2-noble 4.2-jammy)
      |> Map.new(&{&1, %{"erlang" => "28.5.0.8", "elixir" => "1.20.4-otp-28"}})
      |> Map.put("4.2-focal", %{"erlang" => "28.4.3", "elixir" => "1.19.5-otp-28"})

    assert [[tag]] = Regex.scan(~r/^FROM\s+(?:--\S+\s+)*twined\/fehn:(\S+)/m, dockerfile, capture: :all_but_first)

    assert Map.take(pins, ~w(erlang elixir)) == fehn[tag],
           "twined/fehn:#{tag} does not build with the pinned Erlang and Elixir"

    # Brando's own toolchain, which CI tests with.
    mise = File.read!(".mise.toml")

    for {tool, key} <- [{"erlang", "erlang"}, {"elixir", "elixir"}, {"nodejs", "node"}] do
      assert mise =~ ~s(#{key} = "#{pins[tool]}"), tool
    end
  end
end

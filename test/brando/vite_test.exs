defmodule Brando.ViteTest do
  # Changes PATH, which the watcher reads to find node
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  doctest Brando.Vite

  # What Vite 8.3 prints with FORCE_COLOR, for a port another process holds
  # (strictPort) and once it listens
  @taken_port_output """
  \e[2m11:14:00 AM\e[22m \e[36m\e[1m[vite]\e[22m\e[39m \e[90m\e[2m(client)\e[22m\e[39m Re-optimizing dependencies because vite config has changed
  \e[31merror when starting dev server:
  Error: Port 4999 is already in use
      at httpServerStart (file:///srv/site/assets/backend/node_modules/.pnpm/vite@8.3.4/node_modules/vite/dist/node/chunks/node.js:14706:10)
      at process.processTicksAndRejections (node:internal/process/task_queues:105:5)
      at async startServer (file:///srv/site/assets/backend/node_modules/.pnpm/vite@8.3.4/node_modules/vite/dist/node/chunks/node.js:25156:30)
      at async CAC.<anonymous> (file:///srv/site/assets/backend/node_modules/.pnpm/vite@8.3.4/node_modules/vite/dist/node/cli.js:725:3)\e[39m
  """
  @ready_output "  \e[32m\e[1mVITE\e[22m v8.3.4\e[39m  \e[2mready in \e[0m\e[1m258\e[22m\e[2m\e[0m ms\e[22m\n\n"

  setup %{tmp_dir: tmp_dir} do
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)

    # A `node` that runs the "Vite" script it is given with sh, so each test
    # says what Vite does in node_modules/vite/bin/vite.js
    bin = Path.join(tmp_dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "node"), "#!/bin/sh\nexec /bin/sh \"$@\"\n")
    File.chmod!(Path.join(bin, "node"), 0o755)
    System.put_env("PATH", bin <> ":" <> path)

    # A failure recorded here would make Brando.HTML render built assets in later tests
    clear_start_failures()
    on_exit(&clear_start_failures/0)

    %{backend: Path.join(tmp_dir, "assets/backend")}
  end

  defp clear_start_failures do
    for role <- [:admin, :site], do: :persistent_term.erase({Brando.Vite, :start_failure, role})
  end

  defp fake_vite(dir, script) do
    vite = Path.join(dir, "node_modules/vite/bin/vite.js")
    File.mkdir_p!(Path.dirname(vite))
    File.write!(vite, script)
  end

  # The watcher as Phoenix runs it: a :transient child of the endpoint's supervisor
  defp start_watcher(dir) do
    watcher = {Phoenix.Endpoint.Watcher, {:vite_admin, {Brando.Vite, :watch, [dir]}}}

    start_supervised!(%{
      id: :endpoint,
      start: {Supervisor, :start_link, [[watcher], [strategy: :one_for_one]]},
      type: :supervisor
    })
  end

  defp watcher_pid(supervisor) do
    [{_, pid, :worker, _}] = Supervisor.which_children(supervisor)
    pid
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(50) && eventually(fun, attempts - 1)
    end
  end

  defp os_alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  defp read_pid(dir) do
    pid_file = Path.join(dir, "vite.pid")
    eventually(fn -> File.exists?(pid_file) and File.read!(pid_file) =~ "\n" end)
    pid_file |> File.read!() |> String.trim()
  end

  # Errors other processes log while a test runs (a Presence shard left by an
  # earlier test, say) land in the same capture; count only Vite's own.
  defp vite_errors(log) do
    log |> String.split("[error]") |> Enum.filter(&(&1 =~ "Vite for"))
  end

  test "without node_modules, logs once what to run and returns", %{backend: backend} do
    File.mkdir_p!(backend)

    log = capture_log(fn -> assert Brando.Vite.watch(backend) == :ok end)

    assert log =~ "Vite for the admin did not start"
    assert log =~ "node_modules/vite/bin/vite.js"
    assert log =~ "mix brando.assets.setup"
    assert length(vite_errors(log)) == 1
  end

  test "a directory that does not exist is named", %{tmp_dir: tmp_dir} do
    log = capture_log(fn -> assert Brando.Vite.watch(Path.join(tmp_dir, "assets/frontend")) == :ok end)

    assert log =~ "Vite for the site did not start"
    assert log =~ "assets/frontend does not exist"
  end

  test "without node on the PATH, says so", %{backend: backend, tmp_dir: tmp_dir} do
    fake_vite(backend, "exit 0\n")
    File.mkdir_p!(Path.join(tmp_dir, "empty"))
    System.put_env("PATH", Path.join(tmp_dir, "empty"))

    log = capture_log(fn -> assert Brando.Vite.watch(backend) == :ok end)

    assert log =~ "node is not on the PATH"
  end

  test "a taken port is logged once, naming the port variables, and Phoenix does not restart the watcher",
       %{backend: backend} do
    fake_vite(backend, """
    echo started >> runs
    echo "error when starting dev server:"
    echo "Error: Port 4999 is already in use" >&2
    exit 1
    """)

    output =
      capture_io(fn ->
        log =
          capture_log(fn ->
            supervisor = start_watcher(backend)
            eventually(fn -> watcher_pid(supervisor) == :undefined end)
            Process.sleep(300)
            assert watcher_pid(supervisor) == :undefined
          end)

        assert [error] = vite_errors(log)
        assert error =~ "Vite for the admin"
        assert error =~ "port 4999 is already in use"
        assert error =~ "BRANDO_VITE_ADMIN_PORT and BRANDO_VITE_FRONTEND_PORT"
      end)

    assert output =~ "Error: Port 4999 is already in use"
    assert File.read!(Path.join(backend, "runs")) == "started\n"
  end

  test "any other failure is logged once, and points at the output", %{backend: backend} do
    fake_vite(backend, "echo 'Cannot find package vite'\nexit 3\n")

    capture_io(fn ->
      log = capture_log(fn -> assert Brando.Vite.watch(backend) == :ok end)
      assert [error] = vite_errors(log)
      assert error =~ "exited with status 3; its output is above"
    end)
  end

  test "stopping the endpoint stops Vite before the watcher exits", %{backend: backend} do
    fake_vite(backend, "echo $$ > vite.pid\nexec sleep 300\n")

    log =
      capture_log(fn ->
        supervisor = start_watcher(backend)
        os_pid = read_pid(backend)
        assert os_alive?(os_pid)

        # Gone before the watcher exits, so a restarted endpoint finds its port free
        {microseconds, :ok} = :timer.tc(fn -> stop_supervised!(:endpoint) end)
        refute Process.alive?(supervisor)
        refute os_alive?(os_pid)
        assert microseconds < 2_000_000
      end)

    refute log =~ "[error]"
  end

  test "a character split across writes reaches the console whole", %{backend: backend} do
    # ➜ is E2 9E 9C, and an incomplete character at exit is replaced
    fake_vite(backend, """
    printf '\\342\\236'
    sleep 0.2
    printf '\\234 ready\\n'
    sleep 0.2
    printf 'end \\342'
    """)

    output = capture_io(fn -> assert Brando.Vite.watch(backend) == :ok end)

    assert output == "➜ ready\nend �"
  end

  test "a SIGTERM while the wrapper starts leaves no Vite behind", %{tmp_dir: tmp_dir} do
    for n <- 0..29 do
      delay = Enum.at([0, 1, 2, 3, 5, 8], rem(n, 6))
      dir = Path.join(tmp_dir, "run#{n}")
      File.mkdir_p!(dir)
      test = self()

      watcher =
        spawn(fn ->
          capture_log(fn -> Brando.Vite.run(dir, "/bin/sh", ["-c", "echo $$ > vite.pid; exec sleep 300"]) end)
          send(test, {:returned, self()})
        end)

      os_pid = wrapper_os_pid(watcher)
      Process.sleep(delay)
      System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)
      assert_receive {:returned, ^watcher}, 5_000

      # A command that outlived the wrapper could still be writing its pid
      Process.sleep(100)
      pid_file = Path.join(dir, "vite.pid")

      if File.exists?(pid_file) do
        os_pid = pid_file |> File.read!() |> String.trim()
        if os_pid != "", do: eventually(fn -> not os_alive?(os_pid) end, 20)
      end
    end
  end

  # Another process can see the port while Port.open/2 is still starting it,
  # with an OS pid of 0. The pid is known as soon as the VM's erl_child_setup has
  # forked the process, which inherits erl_child_setup's ignored SIGTERM until it
  # restores the default, on its way to exec the wrapper. The kernel discards a
  # SIGTERM sent before that, and the process runs the wrapper as if none came,
  # so the test signals the wrapper from when SIGTERM is no longer ignored.
  defp wrapper_os_pid(watcher) do
    port = Enum.find(Port.list(), &(Port.info(&1, :connected) == {:connected, watcher}))

    case port && Port.info(port, :os_pid) do
      {:os_pid, os_pid} when os_pid > 0 ->
        if ignores_sigterm?(os_pid), do: wrapper_os_pid(watcher), else: os_pid

      _ ->
        Process.sleep(1) && wrapper_os_pid(watcher)
    end
  end

  # Linux shows the ignored signals in /proc (SIGTERM is bit 14 of the hex mask),
  # read without starting a process, so the test signals the wrapper early in its
  # start. Elsewhere, as on macOS, whose ps does not show them, the test waits
  # until the process has execed, which is after it restored the default. ps
  # prints nothing for a process that is gone.
  defp ignores_sigterm?(os_pid) do
    with {:ok, status} <- File.read("/proc/#{os_pid}/status"),
         [mask] <- Regex.run(~r/^SigIgn:\s*([0-9a-f]+)$/m, status, capture: :all_but_first) do
      Bitwise.band(String.to_integer(mask, 16), Bitwise.bsl(1, 14)) != 0
    else
      _ ->
        {command, _status} = System.cmd("ps", ["-o", "comm=", "-p", Integer.to_string(os_pid)])
        Path.basename(String.trim(command)) == "erl_child_setup"
    end
  end

  describe "the record of a Vite that did not start" do
    test "names the taken port, for the admin's directory", %{backend: backend} do
      fake_vite(backend, "echo 'Error: Port 4999 is already in use' >&2\nexit 1\n")

      capture_io(fn -> capture_log(fn -> Brando.Vite.watch(backend) end) end)

      assert %{reason: {:port_in_use, "4999"}, dir: dir} = Brando.Vite.start_failure(:admin)
      assert String.ends_with?(dir, "assets/backend")
      assert Brando.Vite.start_failure(:site) == nil
    end

    test "keeps what to do when a check fails before Vite runs", %{tmp_dir: tmp_dir} do
      frontend = Path.join(tmp_dir, "assets/frontend")
      File.mkdir_p!(frontend)

      capture_log(fn -> Brando.Vite.watch(frontend) end)

      assert %{reason: {:not_started, detail}} = Brando.Vite.start_failure(:site)
      assert detail =~ "has no node_modules/vite/bin/vite.js. Run mix brando.assets.setup"
      assert Brando.Vite.start_failure(:admin) == nil
    end

    test "keeps the exit status of any other failure before Vite is ready", %{backend: backend} do
      fake_vite(backend, "echo 'Cannot find package vite'\nexit 3\n")

      capture_io(fn -> capture_log(fn -> Brando.Vite.watch(backend) end) end)

      assert %{reason: {:exited, 3}} = Brando.Vite.start_failure(:admin)
    end

    test "is cleared once a later start is ready, and an exit with an error after that is kept",
         %{backend: backend} do
      fake_vite(backend, "echo 'Error: Port 4999 is already in use' >&2\nexit 1\n")
      capture_io(fn -> capture_log(fn -> Brando.Vite.watch(backend) end) end)
      assert Brando.Vite.start_failure(:admin)

      # Vite 8's banner, in colour, as with FORCE_COLOR
      fake_vite(backend, """
      cat output
      while [ ! -f stop ]; do sleep 0.05; done
      exit 1
      """)

      File.write!(Path.join(backend, "output"), @ready_output)

      # In a process of its own: the watcher traps exits
      {watcher, ref} =
        spawn_monitor(fn -> capture_io(fn -> capture_log(fn -> Brando.Vite.watch(backend) end) end) end)

      eventually(fn -> Brando.Vite.start_failure(:admin) == nil end)
      File.write!(Path.join(backend, "stop"), "")
      assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}, 5_000

      assert %{reason: {:stopped, 1}} = Brando.Vite.start_failure(:admin)
    end

    test "is kept for Vite 8's output for a taken port, colour codes and all", %{backend: backend} do
      fake_vite(backend, "cat output >&2\nexit 1\n")
      File.write!(Path.join(backend, "output"), @taken_port_output)

      capture_io(fn -> capture_log(fn -> Brando.Vite.watch(backend) end) end)

      assert %{reason: {:port_in_use, "4999"}} = Brando.Vite.start_failure(:admin)
    end

    test "is kept when the error names a variable with VITE in it", %{backend: backend} do
      # "already in use" has "ready in" in it
      fake_vite(backend, """
      printf '\\033[31merror when starting dev server:\\nError: BRANDO_VITE_ADMIN_PORT: Port 4999 is already in use\\033[39m\\n' >&2
      exit 1
      """)

      capture_io(fn -> capture_log(fn -> Brando.Vite.watch(backend) end) end)

      assert %{reason: {:port_in_use, "4999"}} = Brando.Vite.start_failure(:admin)
    end

    test "is kept as the site's for a site's own project in assets/sites", %{tmp_dir: tmp_dir} do
      project = Path.join(tmp_dir, "assets/sites/acme")
      File.mkdir_p!(project)

      capture_log(fn -> Brando.Vite.watch(project) end)

      assert %{reason: {:not_started, _detail}, dir: dir} = Brando.Vite.start_failure(:site)
      assert String.ends_with?(dir, "assets/sites/acme")
      assert Brando.Vite.start_failure(:admin) == nil
    end

    # `backend` and `frontend` are valid site keys
    for key <- ["backend", "frontend"] do
      test "is kept as the site's for a site keyed #{key} in assets/sites", %{tmp_dir: tmp_dir} do
        project = Path.join(tmp_dir, "assets/sites/#{unquote(key)}")
        File.mkdir_p!(project)

        capture_log(fn -> Brando.Vite.watch(project) end)

        assert %{dir: dir} = Brando.Vite.start_failure(:site)
        assert String.ends_with?(dir, "assets/sites/#{unquote(key)}")
        assert Brando.Vite.start_failure(:admin) == nil
      end
    end

    test "is kept as the admin's for assets/backend and the site's for assets/frontend", %{tmp_dir: tmp_dir} do
      for name <- ["backend", "frontend"], do: File.mkdir_p!(Path.join(tmp_dir, "assets/#{name}"))

      capture_log(fn -> Brando.Vite.watch(Path.join(tmp_dir, "assets/backend")) end)
      assert %{dir: admin_dir} = Brando.Vite.start_failure(:admin)
      assert String.ends_with?(admin_dir, "assets/backend")
      assert Brando.Vite.start_failure(:site) == nil

      capture_log(fn -> Brando.Vite.watch(Path.join(tmp_dir, "assets/frontend")) end)
      assert %{dir: site_dir} = Brando.Vite.start_failure(:site)
      assert String.ends_with?(site_dir, "assets/frontend")
    end

    test "is not kept for a directory that is neither the admin's nor the site's", %{tmp_dir: tmp_dir} do
      capture_log(fn -> Brando.Vite.watch(Path.join(tmp_dir, "assets/other")) end)

      assert Brando.Vite.start_failure(:admin) == nil
      assert Brando.Vite.start_failure(:site) == nil
    end
  end

  describe "following Yalc publishes" do
    setup do
      follow = System.get_env("BRANDO_YALC_FOLLOW")
      System.delete_env("BRANDO_YALC_FOLLOW")

      on_exit(fn ->
        if follow, do: System.put_env("BRANDO_YALC_FOLLOW", follow), else: System.delete_env("BRANDO_YALC_FOLLOW")
      end)
    end

    test "follows for Brando from a path or the umbrella" do
      assert Brando.Vite.yalc_follow(nil, [{:phoenix, "~> 1.8"}, {:brando, path: "../brando"}]) == "1"
      assert Brando.Vite.yalc_follow(nil, [{:brando, "~> 0.55", path: "../brando", override: true}]) == "1"
      assert Brando.Vite.yalc_follow(nil, [{:brando, in_umbrella: true}]) == "1"
    end

    test "does not follow for Brando from git, GitHub or Hex, or without Brando" do
      for deps <- [
            [{:brando, github: "brandocms/brando", ref: "992d1c9"}],
            [{:brando, git: "https://github.com/brandocms/brando.git", branch: "main"}],
            [{:brando, "~> 0.55"}],
            [{:brando, "~> 0.55", only: [:dev, :prod]}],
            [{:phoenix, path: "../phoenix"}],
            []
          ] do
        assert Brando.Vite.yalc_follow(nil, deps) == "0", inspect(deps)
      end
    end

    test "BRANDO_YALC_FOLLOW overrides the dependency both ways" do
      for value <- ["1", "true", " TRUE "] do
        assert Brando.Vite.yalc_follow(value, [{:brando, "~> 0.55"}]) == "1", value
      end

      for value <- ["0", "false"] do
        assert Brando.Vite.yalc_follow(value, [{:brando, path: "../brando"}]) == "0", value
      end

      # Neither: the dependency decides
      assert Brando.Vite.yalc_follow("", [{:brando, path: "../brando"}]) == "1"
      assert Brando.Vite.yalc_follow("maybe", [{:brando, "~> 0.55"}]) == "0"
    end

    test "Vite starts with the decision in its environment", %{backend: backend} do
      fake_vite(backend, "printf 'follow=%s\\n' \"$BRANDO_YALC_FOLLOW\"\n")

      # Brando's own mix.exs has no Brando dependency
      assert vite_output(backend) == "follow=0\n"

      System.put_env("BRANDO_YALC_FOLLOW", "true")
      assert vite_output(backend) == "follow=1\n"
    end

    # In a process of its own: the watcher traps exits, and a later watch/1 in
    # the same process would take the earlier port's exit for its own stop
    defp vite_output(backend) do
      test = self()
      spawn_link(fn -> send(test, {:output, capture_io(fn -> Brando.Vite.watch(backend) end)}) end)
      assert_receive {:output, output}, 5_000
      output
    end
  end

  test "Vite stops when the watcher dies without shutting down, as when the VM exits",
       %{backend: backend} do
    fake_vite(backend, "echo $$ > vite.pid\nexec sleep 300\n")

    {watcher, ref} = spawn_monitor(fn -> Brando.Vite.watch(backend) end)
    os_pid = read_pid(backend)
    assert os_alive?(os_pid)

    Process.exit(watcher, :kill)
    assert_receive {:DOWN, ^ref, :process, ^watcher, :killed}
    eventually(fn -> not os_alive?(os_pid) end)
  end
end

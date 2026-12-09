# Load with elixir -r scripts/test_timings.exs -S mix test --formatter
# ExUnit.CLIFormatter --formatter Brando.TestTimingsFormatter.
# Unlike --slowest, this does not enable trace mode or serialize async tests.
#
# Besides its tests' seconds, each module gets `started` (seconds into the
# run) and `wall` (seconds from its start to its end). A module whose wall is
# far above its tests' seconds spent the difference outside them: in
# `setup_all`, between its tests or in `on_exit`.
defmodule Brando.TestTimingsFormatter do
  use GenServer

  def init(_opts), do: {:ok, %{tests: [], started: %{}, walls: %{}, t0: now()}}

  defp now, do: System.monotonic_time(:microsecond)

  # A parameterized module starts once per parameter set, and the sets can
  # run at the same time: its wall runs from the first start to the last end
  def handle_cast({:module_started, %{name: module}}, state),
    do: {:noreply, %{state | started: Map.put_new(state.started, module, now())}}

  def handle_cast({:module_finished, %{name: module}}, state) do
    started = Map.fetch!(state.started, module)
    {:noreply, put_in(state.walls[module], {started - state.t0, now() - started})}
  end

  # An excluded or skipped test takes no time, and would record its file as
  # one that takes none (`--only`, `--exclude`, `--failed`)
  def handle_cast({:test_finished, %{state: {status, _}}}, state) when status in [:excluded, :skipped],
    do: {:noreply, state}

  def handle_cast({:test_finished, test}, state), do: {:noreply, %{state | tests: [test | state.tests]}}

  def handle_cast({:suite_finished, timing}, %{tests: tests, walls: walls} = state) do
    modules =
      tests
      |> Enum.group_by(& &1.module)
      |> Enum.map(fn {module, tests} ->
        %{
          module: inspect(module),
          file: Path.relative_to_cwd(hd(tests).tags.file),
          async: hd(tests).tags.async,
          tests: length(tests),
          seconds: Enum.reduce(tests, 0, &((&1.time || 0) + &2)) / 1_000_000
        }
        |> Map.merge(wall(walls[module]))
      end)
      |> Enum.sort_by(& &1.seconds, :desc)

    path = System.get_env("BRANDO_TEST_TIMINGS", "tmp/test-timings.json")
    File.mkdir_p!(Path.dirname(path))
    # The standard library's JSON: this file is loaded before Mix starts, when
    # no dependency is on the code path, and a call to one is reported as
    # undefined in every run's log.
    File.write!(path, JSON.encode!(%{timing: timing, modules: modules}))
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp wall({started, wall}), do: %{started: started / 1_000_000, wall: wall / 1_000_000}
  defp wall(nil), do: %{}
end

defmodule Brando.Test.GatedSuites do
  @moduledoc """
  Leaves the installer and generator tests (`test/mix`) and the upgrade-replay
  tests (`test/brando/migrations`) out of a run that does not ask for them.

  They take about two fifths of the suite's time and test code most changes do
  not touch, so a plain `mix test` skips them. A run includes a suite when its
  command line names a file or directory inside it
  (`mix test test/mix/brando/igniter/agent_files_test.exs`), and both with
  `mix test --include gated`. A run with `--failed` or `--stale` leaves
  nothing out: those already choose the tests to run, and a failed or stale
  gated test is one the developer asked for. `scripts/test-partitions` names
  the files of each partition, so its `--all` and `--gated` runs include them
  the same way.
  CI runs them when a pull request changes what they test
  (`.github/scripts/gated-suites-needed.sh`) and on every push to `main`.

  The suites are excluded by their files' path, matched against the `:file`
  tag every test carries, so no test file needs a tag of its own.

  It also leaves out the tests tagged `every_combination: true`, further
  combinations of settings that the same test has run with
  (`Brando.Test.Combinations`), also in a file the command line names. A run
  includes those with `mix test --include every_combination`, and with
  `--failed` or `--stale`.

  When any of these are left out, the run ends with a line that says how many
  and how to run them.
  """

  @suites ["test/mix", "test/brando/migrations"]

  @doc """
  Excludes each suite the command line (`System.argv/0`) does not name, unless
  the run includes `gated`, and the further combinations. Call it from
  `test_helper.exs`: Mix has configured ExUnit from the command line by then.
  """
  @spec configure([String.t()]) :: :ok
  def configure(argv \\ System.argv()) do
    # --failed and --stale already narrow the run to the tests they choose
    if not Enum.any?(argv, &(&1 in ["--failed", "--stale"])) do
      suites = left_out(argv, ExUnit.configuration()[:include] || [])
      pattern = ~r/^#{Regex.escape(File.cwd!())}\/(#{Enum.map_join(suites, "|", &Regex.escape/1)})\//
      :persistent_term.put(__MODULE__, suites)

      ExUnit.configure(
        exclude: [every_combination: true] ++ if(suites == [], do: [], else: [file: pattern]),
        formatters: ExUnit.configuration()[:formatters] ++ [__MODULE__.Count]
      )

      ExUnit.after_suite(fn _result -> report() end)
    end

    :ok
  end

  @doc false
  @spec left_out([String.t()], list()) :: [String.t()]
  def left_out(argv, include) do
    if Enum.any?(include, &(&1 == :gated or match?({:gated, _}, &1))) do
      []
    else
      named = for arg <- argv, do: Path.expand(String.replace(arg, ~r/(:\d+)+$/, ""))
      Enum.reject(@suites, fn suite -> Enum.any?(named, &inside?(&1, Path.expand(suite))) end)
    end
  end

  defp inside?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  defp report do
    count = :persistent_term.get({__MODULE__, :count}, %{})

    if gated = count["file"] do
      IO.puts(
        "Left out #{gated} tests of #{Enum.join(:persistent_term.get(__MODULE__), " and ")} (the installer and " <>
          "upgrade-replay suites). Run them with `mix test --include gated`, or name their files or directories " <>
          "(CONTRIBUTING.md says when they are needed)."
      )
    end

    if combinations = count["every_combination"] do
      IO.puts(
        "Left out #{combinations} further combinations of the settings that tests here ran with. " <>
          "Run them with `mix test --include every_combination`, as a weekly workflow does."
      )
    end
  end

  defmodule Count do
    @moduledoc false
    # An ExUnit formatter that counts the tests the filters above excluded. The
    # after_suite callback reads the count: ExUnit stops the formatters, after
    # they handled every event, before it calls the callbacks.
    use GenServer

    @impl true
    def init(_opts), do: {:ok, %{}}

    @impl true
    def handle_cast({:test_finished, %ExUnit.Test{state: {:excluded, "due to " <> filter}}}, count),
      do: {:noreply, Map.update(count, String.replace_suffix(filter, " filter", ""), 1, &(&1 + 1))}

    def handle_cast({:suite_finished, _times}, count) do
      :persistent_term.put({Brando.Test.GatedSuites, :count}, count)
      {:noreply, count}
    end

    def handle_cast(_event, count), do: {:noreply, count}
  end
end

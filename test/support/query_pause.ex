defmodule Brando.Test.QueryPause do
  @moduledoc """
  Stops a process at a query until the test lets it go on, to line two
  transactions up. `attach/3` the handler, then in the process to stop,
  `Process.put(id, {test_pid, point})`: at the first query `pause_point`
  names `point`, it sends `{:paused, point, pid}` to the test and waits for
  `{:resume, point}` (10 seconds at most). It stops there once.
  """

  @doc "Attaches the handler as `id` to the repo's query `event`."
  def attach(id, event, pause_point),
    do: :telemetry.attach(id, event, &__MODULE__.pause_at/4, {id, pause_point})

  @doc """
  Runs `fun` in a task of its own, outside `repo`'s sandbox, and returns the task
  and the process to resume once it has stopped at `point`. Detach `id` after
  the test.
  """
  def start(repo, id, pause_point, point, fun) do
    :ok = attach(id, repo.config()[:telemetry_prefix] ++ [:query], pause_point)
    parent = self()

    task =
      Task.async(fn ->
        Ecto.Adapters.SQL.Sandbox.unboxed_run(repo, fn ->
          Process.put(id, {parent, point})
          fun.()
        end)
      end)

    receive do
      {:paused, ^point, pid} -> {task, pid}
    after
      5_000 -> raise "#{inspect(point)} was not reached"
    end
  end

  @doc false
  def pause_at(_event, _measurements, metadata, {id, pause_point}) do
    with {test_pid, point} <- Process.get(id),
         ^point <- pause_point.(metadata),
         false <- Process.get({id, point}, false) do
      Process.put({id, point}, true)
      send(test_pid, {:paused, point, self()})

      receive do
        {:resume, ^point} -> :ok
      after
        10_000 -> :ok
      end
    end

    :ok
  end
end

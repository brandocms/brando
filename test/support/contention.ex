defmodule Brando.Test.Contention do
  @moduledoc """
  Lines two pieces of work up on the locks one takes from the other, each on
  a connection of its own with real commits: `hold/1` runs the first in a
  transaction that ends when told to (`commit/1`, `roll_back/1`), or
  `pause/2` stops it at a query of its own (`resume/1`), and `waiter/1`
  starts the second and returns once it waits for a lock.

  Runs on `Brando.repo/0`: on the suite's own outside the sandbox, so its
  test removes what it commits, or on a `Brando.Test.Committed` database.
  """
  import ExUnit.Assertions

  alias Brando.Tenant
  alias Brando.Test.QueryPause
  alias Ecto.Adapters.SQL.Sandbox

  @doc "Runs `fun` in a transaction and returns once it has run. The task ends with the transaction."
  def hold(fun) do
    test = self()
    task = connected(fn -> Brando.Repo.transaction(fn -> run_and_hold(fun, test) end, timeout: 60_000) end)
    %{pid: pid} = task
    assert_receive {:holding, ^pid}, 30_000
    task
  end

  defp run_and_hold(fun, test) do
    result = fun.()
    send(test, {:holding, self()})

    receive do
      :commit -> result
      :roll_back -> Brando.Repo.rollback(:told_to)
    end
  end

  @doc "Commits what `hold/1` ran, and returns its result."
  def commit(holder) do
    send(holder.pid, :commit)
    {:ok, result} = Task.await(holder, 60_000)
    result
  end

  def roll_back(holder) do
    send(holder.pid, :roll_back)
    assert {:error, :told_to} = Task.await(holder, 60_000)
  end

  @doc "A task running `fun`, once it has run the first query with `text` in it, and stopped there."
  def pause(fun, text) do
    test = self()
    event = Brando.repo().config()[:telemetry_prefix] ++ [:query]
    :ok = QueryPause.attach(__MODULE__, event, fn %{query: query} -> if query =~ text, do: text end)
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(__MODULE__) end)

    task =
      connected(fn ->
        Process.put(__MODULE__, {test, text})
        fun.()
      end)

    %{pid: pid} = task
    assert_receive {:paused, ^text, ^pid}, 10_000
    {task, text}
  end

  @doc "Lets what `pause/2` stopped go on, and returns its result."
  def resume({task, text}) do
    send(task.pid, {:resume, text})
    Task.await(task, 60_000)
  end

  @doc "A task running `fun`, once it waits for a lock another connection holds."
  def waiter(fun) do
    test = self()

    task =
      connected(fn ->
        %{rows: [[backend]]} = Brando.repo().query!("SELECT pg_backend_pid()")
        send(test, {:backend, self(), backend})
        fun.()
      end)

    %{pid: pid} = task
    assert_receive {:backend, ^pid, backend}, 10_000
    wait_for_lock(backend, 1_000)
    task
  end

  defp wait_for_lock(_backend, 0), do: flunk("it never waited for the other")

  defp wait_for_lock(backend, attempts) do
    unless Brando.repo().query!("SELECT cardinality(pg_blocking_pids($1)) > 0", [backend]).rows == [[true]] do
      Process.sleep(10)
      wait_for_lock(backend, attempts - 1)
    end
  end

  # One connection for all of `fun`, in the caller's environment
  defp connected(fun) do
    prefix = Tenant.current_prefix()

    Task.async(fn ->
      if prefix, do: Tenant.put_prefix(prefix)
      repo = Brando.repo()

      if repo == BrandoIntegration.Repo,
        do: Sandbox.unboxed_run(repo, fun),
        else: repo.checkout(fun, timeout: :infinity)
    end)
  end
end

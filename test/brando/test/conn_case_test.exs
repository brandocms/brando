defmodule Brando.ConnCaseTest do
  # Not async: a synchronous test's sandbox is shared with every process
  use ExUnit.Case, async: false

  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :capture_log

  @lock_class 1_970_000_002

  # A statement of the sandbox waits for a lock another connection holds when
  # the owner stops. The proxy cancels it and closes the connection, but the
  # statement goes on waiting through the cancel, and the backend rolls back
  # only once that lock is released: stop_sandbox/2 must not return before.
  test "stop_sandbox/2 returns once the sandbox's transaction has rolled back" do
    [held, started, blocked] = for _ <- 1..3, do: key()
    blocker = session()
    query(blocker, "SELECT pg_advisory_xact_lock($1, $2)", [@lock_class, blocked])
    observer = session()

    sandbox = Brando.ConnCase.start_sandbox(async: true)
    Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@lock_class, held])
    Repo.query!("SELECT pg_advisory_lock($1, $2)", [@lock_class, started])

    client =
      Task.async(fn ->
        Repo.query("""
        DO $$ BEGIN
          PERFORM pg_advisory_unlock(#{@lock_class}, #{started});
          LOOP
            BEGIN
              PERFORM pg_advisory_xact_lock(#{@lock_class}, #{blocked});
              EXIT;
            EXCEPTION WHEN query_canceled THEN
            END;
          END LOOP;
        END $$
        """)
      end)

    # Returns once the client's statement runs
    query(observer, "SELECT pg_advisory_xact_lock($1, $2)", [@lock_class, started])

    stopper = Task.async(fn -> Brando.ConnCase.stop_sandbox(sandbox, async: true) end)

    # Without the wait it returns while the blocker still holds its lock
    unless Task.yield(stopper, 200) do
      send(blocker, :close)
      Task.await(stopper, :infinity)
    end

    assert %{rows: [[true]]} = query(observer, "SELECT pg_try_advisory_xact_lock($1, $2)", [@lock_class, held])
    Task.await(client, :infinity)
  end

  test "stop_sandbox/2 waits for the rollback when the owner is gone already" do
    held = key()
    {owner, _key} = sandbox = Brando.ConnCase.start_sandbox(async: true)
    Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@lock_class, held])
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)

    receive do
      {:DOWN, ^ref, :process, ^owner, _reason} -> :ok
    end

    # From another process, as `on_exit` does: the test's allowance on the
    # owner lasts until the ownership manager has seen it exit
    assert :ok = Task.await(Task.async(fn -> Brando.ConnCase.stop_sandbox(sandbox, async: true) end), :infinity)
    assert %{rows: [[true]]} = query(session(), "SELECT pg_try_advisory_xact_lock($1, $2)", [@lock_class, held])
  end

  test "start_sandbox/1 stops the owner when its lock fails" do
    # The test's queries go to a second instance of the repo, where it owns no
    # connection: the sandbox's lock fails after its owner has started. (The
    # mode is reset on that instance too, so this checks only the owner.)
    other = start_supervised!({Repo, name: nil, pool_size: 1})
    Sandbox.mode(other, :manual)
    Repo.put_dynamic_repo(other)
    assert_raise DBConnection.OwnershipError, fn -> Brando.ConnCase.start_sandbox(async: false) end
    Repo.put_dynamic_repo(Repo)

    test = self()
    assert [] = Enum.filter(Process.list(), &match?({:sql_sandbox_owner, %{started_by: ^test}}, :proc_lib.get_label(&1)))
    refute match?({:ok, _}, query_from_unrelated_process())
  end

  defp key, do: rem(System.unique_integer([:positive]), 2_147_483_647)

  defp query_from_unrelated_process do
    test = self()

    spawn(fn ->
      result =
        try do
          Repo.query("SELECT 1")
        rescue
          error -> error
        catch
          :exit, reason -> {:exit, reason}
        end

      send(test, {:probe, result})
    end)

    receive do
      {:probe, result} -> result
    end
  end

  # A connection outside the sandbox, in a transaction until it is closed
  defp session do
    test = self()

    spawn_link(fn -> Sandbox.unboxed_run(Repo, fn -> serve_in_transaction(test) end) end)
  end

  defp serve_in_transaction(test), do: Repo.transaction(fn -> serve(test) end)

  defp serve(test) do
    receive do
      {:query, sql, params} ->
        send(test, {:queried, self(), Repo.query!(sql, params)})
        serve(test)

      :close ->
        :ok
    end
  end

  defp query(session, sql, params) do
    send(session, {:query, sql, params})

    receive do
      {:queried, ^session, result} -> result
    end
  end
end

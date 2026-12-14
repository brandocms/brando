defmodule Brando.Crypto.MarkerStartTest do
  # The check at start as a serving node runs it: outside the SQL sandbox,
  # each process on a connection of its own, so two nodes meet at the row
  # lock and a hung check waits on Postgres. What a test commits is removed
  # after it.
  # Not async: sets :repo_module, BrandoIntegration.Repo and BrandoIntegrationWeb.Endpoint
  # for the node, commits outside the sandbox and changes the Logger configuration
  use ExUnit.Case, async: false

  import Brando.Test.Support
  import Ecto.Query, only: [from: 2]

  alias Brando.Activity.Event
  alias Brando.Crypto.Marker
  alias Brando.Notifications.Route
  alias Brando.Test.ForeignSecret
  alias Brando.Webhooks.Webhook
  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @context "brando.crypto_marker"

  defmodule MarkerRepo do
    use Ecto.Repo, otp_app: :brando, adapter: Ecto.Adapters.Postgres
  end

  setup do
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      Repo.delete_all(Marker)
      Repo.delete_all(from(e in Event, where: e.schema == ^to_string(Webhook)))
      Repo.delete_all(Webhook)
      Sandbox.mode(Repo, :manual)
    end)
  end

  # Only the check uses this connection. Its checkout timeout cannot
  # affect the separate transaction holding the marker lock.
  defp use_marker_repo(opts \\ []) do
    config = Keyword.drop(Repo.config(), [:pool, :ownership_pool, :name])
    start_supervised!({MarkerRepo, Keyword.merge(config, [pool_size: 1] ++ opts)})
    put_test_env(:repo_module, MarkerRepo)
  end

  defp moved_marker!,
    do: Repo.insert!(%Marker{id: 1, value: Brando.Crypto.encrypt("brando", @context), host: "prod.example.com"})

  # A transaction elsewhere that holds `query`'s rows until it is told to let go
  defp hold(query) do
    parent = self()

    holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.all(query)
          send(parent, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held, 5_000
    holder
  end

  defp release(holder) do
    send(holder.pid, :release)
    Task.await(holder)
  end

  # Deduct the simulated wait from the task timeout. Keep the real row
  # locked for hold_ms after the check blocks, so the repo's clock runs too.
  defp start_after(delay, hold_ms \\ 0) do
    holder = hold(from(m in Marker, lock: "FOR UPDATE"))

    yield = fn task, timeout ->
      await_lock_waiters(1)
      send(self(), {:check, task.pid, timeout})
      if delay < timeout, do: Process.send_after(holder.pid, :release, hold_ms)
      Task.yield(task, max(timeout - delay, 0))
    end

    try do
      capture(fn -> Marker.start_link(yield) end)
    after
      release(holder)
    end
  end

  # Until `count` backends of this database wait for a lock
  defp await_lock_waiters(count, tries \\ 100) do
    %{rows: [[waiting]]} =
      Repo.query!(
        "SELECT count(*)::int FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
      )

    cond do
      waiting >= count ->
        :ok

      tries == 0 ->
        flunk("#{waiting} of #{count} sessions came to wait on a lock")

      true ->
        Process.sleep(50)
        await_lock_waiters(count, tries - 1)
    end
  end

  defp capture(fun) do
    previous = Logger.level()
    Logger.configure(level: :warning)

    try do
      ExUnit.CaptureLog.with_log([level: :warning], fun)
    after
      Logger.configure(level: previous)
    end
  end

  describe "children/0" do
    test "a node that serves the endpoint, outside the SQL sandbox, gets the check" do
      assert Marker.children() == []

      put_test_env(
        BrandoIntegrationWeb.Endpoint,
        Keyword.put(Brando.config(BrandoIntegrationWeb.Endpoint), :server, true)
      )

      # Still the sandbox
      assert Marker.children() == []

      put_test_env(
        BrandoIntegration.Repo,
        Keyword.put(Brando.config(BrandoIntegration.Repo), :pool, DBConnection.ConnectionPool)
      )

      assert [%{id: Marker, start: {Marker, :start_link, []}}] = Marker.children()
    end
  end

  describe "start_link/0" do
    test "a check that raises lets the node start" do
      # No marker: the check writes one, and an unusable secret raises
      put_test_env(Brando.Crypto, secret: "too short")

      {result, log} = capture(fn -> Marker.start_link() end)

      assert result == :ignore
      assert log =~ "Could not check the encryption marker at start"
    end

    test "a lock wait past the repo timeout still pauses a copied database's webhook and route before boot continues" do
      moved_marker!()
      hook = ForeignSecret.webhook!(nil, true)
      slack = ForeignSecret.route!(nil, :slack, true)

      on_exit(fn ->
        Repo.delete_all(from(e in Event, where: e.schema == ^to_string(Route) and e.entry_id == ^slack.id))
        Repo.delete!(slack)
      end)

      # Scale down the repo's usual 15-second limit.
      checkout_ms = 250
      use_marker_repo(timeout: checkout_ms)

      assert {:ignore, log} = start_after(20_000, 2 * checkout_ms)
      assert %Route{active: false, paused_reason: :manual} = Repo.reload!(slack)
      assert %Webhook{active: false, paused_reason: :manual} = Repo.reload!(hook)
      refute log =~ "did not finish in time"
    end

    test "after 30 seconds the node kills the check, logs the timeout and continues" do
      moved_marker!()
      use_marker_repo()

      assert {:ignore, log} = start_after(31_000)
      assert log =~ "did not finish in time"
      assert_received {:check, pid, 30_000}
      refute Process.alive?(pid)

      # The pool's only connection is available again and nothing changed.
      assert %Marker{host: "prod.example.com", moved_at: nil} = MarkerRepo.one(Marker)
    end
  end

  test "two nodes starting at once on their own connections pause once" do
    moved_marker!()
    hook = ForeignSecret.webhook!(nil, true)

    # Both nodes have read the marker before either writes: the first waits
    # here for the webhook, the second for the marker's lock
    holder = hold(from(w in Webhook, where: w.id == ^hook.id, lock: "FOR UPDATE"))
    nodes = for _ <- 1..2, do: Task.async(fn -> capture(&Marker.check_at_start/0) end)
    await_lock_waiters(2)
    release(holder)

    assert [{:ok, _}, {:ok, _}] = Task.await_many(nodes, 10_000)
    assert %Marker{paused: [%{"count" => 1}]} = Repo.one(Marker)
    assert Repo.aggregate(from(e in Event, where: e.schema == ^to_string(Webhook)), :count) == 1
  end
end

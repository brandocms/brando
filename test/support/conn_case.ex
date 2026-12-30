defmodule Brando.ConnCase do
  @moduledoc """
  Use this case template for tests that need a Plug connection and
  transactional database access.

  Such tests rely on `Phoenix.ConnTest` and also
  imports other functionality to make it easier
  to build and query schema data.

  Finally, if the test case interacts with the database,
  it cannot be async. For this reason, every test runs
  inside a transaction which is reset at the beginning
  of the test unless the test case is marked as async.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import Brando.Test.Support

      # Alias the data repository and import query/schema functions
      alias BrandoIntegration.Repo
      import Ecto.Schema
      import Ecto.Query, only: [from: 2]

      # Import URL helpers from the router
      alias BrandoIntegrationWeb.Router.Helpers
      use Oban.Testing, repo: BrandoIntegration.Repo

      # The default endpoint for testing
      @endpoint Brando.endpoint()
    end
  end

  setup tags do
    setup_sandbox(tags)

    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  def setup_sandbox(tags) do
    # Registered first, so it runs after everything else on exit. Async tests
    # share the cache with each other while they run.
    unless tags[:async], do: Brando.Test.Support.preserve_tenant_query_cache()
    unless tags[:async], do: Brando.Test.PresenceSandbox.release()
    own_cache(tags)
    sandbox = start_sandbox(tags)
    on_exit(fn -> stop_sandbox(sandbox, tags) end)
    test = self()
    on_exit(fn -> Brando.Test.EditSessionFlushes.stop(test) end)

    # A synchronous test shares its sandbox with the presence tracker. When the
    # test joined presence, its leave is recorded (`last_seen`) after the test
    # ends: wait for that before the owner stops (on_exit runs last-first).
    unless tags[:async] do
      clock = presence_clock()
      on_exit(fn -> await_presence_since(clock) end)
    end

    :ok
  end

  # The query cache entries and the site caches this test makes are its own
  # (Brando.Test.ScopedEnv), removed after every other `on_exit` has run. A
  # synchronous test shares its sandbox with every process, so it is their
  # fallback owner too: a GenServer reads and fills the test's copy, not the
  # node's from the test's rows. ExUnit runs the synchronous modules after
  # every async one has finished, so no async test is running to get it.
  defp own_cache(tags) do
    owner = self()
    :ok = Brando.Test.ScopedEnv.own_cache()
    on_exit(fn -> Brando.Test.ScopedEnv.release_cache(owner) end)
    unless tags[:async], do: Brando.Test.Support.put_test_env(:test_cache_owner, owner)
  end

  # The advisory lock class of the sandboxes' rollback locks
  @rollback_lock 1_970_000_001

  @doc """
  Starts the test's sandbox owner and takes, in its transaction, a lock of
  its own that `stop_sandbox/2` waits for.
  """
  @spec start_sandbox(map() | keyword()) :: {pid(), pos_integer()}
  def start_sandbox(tags) do
    owner = Sandbox.start_owner!(BrandoIntegration.Repo, shared: not tags[:async])
    key = rem(System.unique_integer([:positive]), 2_147_483_647)

    # Until the caller registers `on_exit`, nothing else stops the owner: an
    # unlinked process that, when shared, serves every process
    try do
      BrandoIntegration.Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@rollback_lock, key])
    catch
      kind, reason ->
        release_owner(owner, tags)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end

    {owner, key}
  end

  @doc """
  Stops the sandbox owner and returns once its transaction is rolled back.

  The owner exits before its proxy rolls back, and the rollback of a large
  sandbox (a site's tenant schemas) outlasts the test: the locks it took, the
  host lock of a test that bound a domain included, were still held when
  the next synchronous module started. The rollback releases them all at
  once, the sandbox's own lock with them.
  """
  @spec stop_sandbox({pid(), pos_integer()}, map() | keyword()) :: :ok
  def stop_sandbox({owner, key}, tags) do
    release_owner(owner, tags)

    # The statement's own transaction takes the lock and releases it
    Sandbox.unboxed_run(BrandoIntegration.Repo, fn ->
      BrandoIntegration.Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@rollback_lock, key])
    end)

    :ok
  end

  # The owner may be gone already: it crashed, or the test stopped it
  defp release_owner(owner, tags) do
    try do
      Sandbox.stop_owner(owner)
    catch
      :exit, {:noproc, _call} -> :ok
    end

    # Until the manager leaves shared mode it can route the next test's tasks
    # to the stopped owner
    unless tags[:async], do: Sandbox.mode(BrandoIntegration.Repo, :manual)
  end

  defp await_presence_since(clock) do
    if presence_clock() != clock, do: Brando.LiveCase.await_presence_idle()
  end

  defp presence_clock do
    case Process.whereis(:"Elixir.BrandoIntegration.Presence_shard0") do
      nil -> nil
      shard -> with %{presences: %{replica: replica, context: context}} <- :sys.get_state(shard), do: context[replica]
    end
  end
end

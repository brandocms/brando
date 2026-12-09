defmodule Brando.Test.PresenceSandbox do
  @moduledoc """
  The database connection the presence tracker reads users through in tests.

  The tracker looks users up for every join and leave in a task of its own
  (`BrandoAdmin.Presence.users/1`), outside every test's `$callers`. A
  synchronous test shares its sandbox, and the task reads the test's rows.
  An async test's sandbox is out of the task's reach, so each lookup failed
  and logged an error, two for every admin LiveView an async test mounted.

  While the async tests run, the tracker uses an owner of its own, started by
  `start/0` from `test_helper.exs`. It sees no test's rows, so every user
  looks deleted, which no async test depends on. Its connection is outside
  the sandbox's transaction: one transaction for the whole async run kept the
  locks of the tracker's reads and `last_seen` writes on `users`, and a
  synchronous test's DDL on that table waited for them until it timed out.
  ExUnit runs the synchronous tests after every async one, and the first
  synchronous `Brando.ConnCase` test stops the owner (`release/0`): the tracker
  then reads that test's shared sandbox, or none at all. With
  `--repeat-until-failure`, `test_helper.exs` starts it again after each
  round, for the next round's async tests.
  """

  alias Ecto.Adapters.SQL.Sandbox

  @shard :"Elixir.BrandoIntegration.Presence_shard0"

  @spec start() :: :ok
  def start do
    if Process.whereis(__MODULE__) do
      :ok
    else
      owner = Sandbox.start_owner!(BrandoIntegration.Repo, sandbox: false, ownership_timeout: :infinity)
      Process.register(owner, __MODULE__)
      :ok = Sandbox.allow(BrandoIntegration.Repo, owner, @shard)
    end
  end

  @spec release() :: :ok
  def release do
    case Process.whereis(__MODULE__) do
      nil ->
        :ok

      owner ->
        # A lookup of the last async tests' leaves may still run on it
        Brando.LiveCase.await_presence_idle()
        Sandbox.stop_owner(owner)
    end
  end
end

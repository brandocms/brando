defmodule Brando.ConnCaseTest do
  use ExUnit.Case, async: true

  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  # Tables in the sandbox make its rollback take a while, as a site's tenant
  # schemas do. The sandbox is a task's, and the test stops it as `on_exit`
  # does, from a process the sandbox never allowed.
  test "stop_sandbox/2 returns once the sandbox's locks are released" do
    schema = "conn_case_rollback_#{System.unique_integer([:positive])}"
    sandbox = Task.await(Task.async(fn -> sandbox_with_tables_and_lock(schema) end))

    :ok = Brando.ConnCase.stop_sandbox(sandbox, async: true)

    assert {:ok, %{rows: [[true]]}} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transaction(fn ->
                 Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))", [schema])
               end)
             end)
  end

  defp sandbox_with_tables_and_lock(schema) do
    sandbox = Brando.ConnCase.start_sandbox(async: true)

    Repo.query!("""
    DO $$
    BEGIN
      CREATE SCHEMA #{schema};
      FOR i IN 1..200 LOOP
        EXECUTE format('CREATE TABLE #{schema}.%I (id integer PRIMARY KEY, body text)', 't' || i);
      END LOOP;
    END
    $$
    """)

    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [schema])
    sandbox
  end
end

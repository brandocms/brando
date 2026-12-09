defmodule Brando.Test.DatabaseTest do
  use ExUnit.Case, async: true

  alias Brando.Test.Database
  alias BrandoIntegration.Repo

  # The drops not finished yet (`drop_later/1`)
  @drops __MODULE__.Drops

  # A test's database is dropped in the background once the test is done, and
  # the run ends when every drop has finished. A drop waits for a PostgreSQL
  # checkpoint, seconds each on a busy server: one in each test's `on_exit`
  # made these tests take 220 s, the others of their partition waiting behind
  # them. As `Brando.UpgradeFromVillainCase` drops its databases.
  setup_all do
    case Task.Supervisor.start_link(name: @drops) do
      {:ok, drops} ->
        Process.unlink(drops)
        ExUnit.after_suite(fn _result -> finish_drops() end)

      {:error, {:already_started, _}} ->
        :ok
    end

    :ok
  end

  defp finish_drops do
    for pid <- Task.Supervisor.children(@drops) do
      ref = Process.monitor(pid)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  # Migrates an isolated database, as the suite's repo migrates its own
  defmodule MigrationRepo do
    use Ecto.Repo, otp_app: :brando, adapter: Ecto.Adapters.Postgres
  end

  test "setup and startup refuse a populated, unmarked database and keep its contents" do
    config = isolated_database()
    :ok = Ecto.Adapters.Postgres.storage_up(config)
    drop_later(config)

    with_connection(config, fn conn ->
      Postgrex.query!(conn, "CREATE TABLE sentinel AS SELECT 25 AS value", [])
      Postgrex.query!(conn, "CREATE SCHEMA retained", [])
      assert_raise RuntimeError, ~r/not provisioned/, fn -> Database.require_fixture!(conn, :unit) end
    end)

    assert_raise RuntimeError, ~r/not provisioned/, fn -> Database.provision!(config) end

    with_connection(config, fn conn ->
      assert %{rows: [[25, true]]} =
               Postgrex.query!(conn, "SELECT value, to_regnamespace('retained') IS NOT NULL FROM sentinel", [])
    end)

    assert synchronous_commit_setting(config) == nil
  end

  test "a provisioned database of either kind has synchronous_commit off on every new connection" do
    for kind <- [:unit, :upgrade] do
      config = isolated_database()
      :ok = Database.provision!(config, kind)
      drop_later(config)

      assert synchronous_commit_setting(config) == "off"
      assert synchronous_commit(config) == "off"
    end
  end

  test "an existing provisioned database gets synchronous_commit off when a run checks it" do
    config = isolated_database()
    :ok = Database.provision!(config)
    drop_later(config)

    with_connection(config, fn conn ->
      Postgrex.query!(conn, ~s(ALTER DATABASE "#{config[:database]}" RESET synchronous_commit), [])
    end)

    assert synchronous_commit_setting(config) == nil

    # As start_repo!/0 does, connected to the database itself
    with_connection(config, fn conn -> assert :ok = Database.require_fixture!(conn, :unit) end)

    assert synchronous_commit_setting(config) == "off"
    assert synchronous_commit(config) == "off"

    # A database that has the setting is not altered again
    with_connection(config, fn conn -> assert :ok = Database.require_fixture!(conn, :unit) end)
    assert synchronous_commit_setting(config) == "off"
  end

  test "a newly provisioned database is recognized on later connections only for its fixture kind" do
    config = isolated_database()
    first = Task.async(fn -> Database.provision!(config) end)
    second = Task.async(fn -> Database.provision!(config) end)
    assert :ok = Task.await(first, :timer.seconds(30))
    drop_later(config)
    assert :ok = Task.await(second, :timer.seconds(30))
    assert :ok = Database.provision!(config)

    with_connection(config, fn conn ->
      assert :ok = Database.require_fixture!(conn, :unit)
      assert_raise RuntimeError, ~r/not provisioned/, fn -> Database.require_fixture!(conn, :upgrade) end
    end)

    # A database created FROM TEMPLATE can have exactly the same tables.
    # Restoring its comment as well still cannot authorize resetting the copy.
    copy = isolated_database()
    :ok = Ecto.Adapters.Postgres.storage_up(Keyword.put(copy, :template, config[:database]))
    drop_later(copy)

    with_connection(copy, fn conn ->
      %{rows: [[restore_comment]]} =
        Postgrex.query!(
          conn,
          """
          SELECT format('COMMENT ON DATABASE %I IS %L', current_database(), shobj_description(oid, 'pg_database'))
          FROM pg_database WHERE datname = $1
          """,
          [config[:database]]
        )

      Postgrex.query!(conn, restore_comment, [])
      assert_raise RuntimeError, ~r/not provisioned/, fn -> Database.require_fixture!(conn, :unit) end
    end)
  end

  test "an upgrade test never reuses an existing database" do
    config = isolated_database()
    :ok = Database.provision!(config, :upgrade)
    drop_later(config)

    with_connection(config, fn conn ->
      assert :ok = Database.require_fixture!(conn, :upgrade)
      assert_raise RuntimeError, ~r/not provisioned/, fn -> Database.require_fixture!(conn, :unit) end
    end)

    assert_raise RuntimeError, ~r/already_up/, fn -> Database.provision!(config, :upgrade) end
  end

  test "a run drops the databases a killed run of its checkout left, and no other" do
    owner = isolated_database()[:database]
    left = Keyword.put(isolated_database(), :database, Database.upgrade_database(owner))
    unmarked = Keyword.put(isolated_database(), :database, Database.upgrade_database(owner))
    other_checkout = Keyword.put(isolated_database(), :database, Database.upgrade_database(owner <> "1"))

    # Each drop is registered before its database is made: a failure halfway
    # leaves none behind, and no later run would find these names
    for config <- [left, unmarked, other_checkout], do: drop_later(config)
    :ok = Database.provision!(left, :upgrade)
    :ok = Ecto.Adapters.Postgres.storage_up(unmarked)
    :ok = Database.provision!(other_checkout, :upgrade)

    with_connection(Keyword.delete(Repo.config(), :url), &Database.drop_upgrade_databases!(&1, owner))

    assert Ecto.Adapters.Postgres.storage_status(left) == :down
    assert Ecto.Adapters.Postgres.storage_status(unmarked) == :up
    assert Ecto.Adapters.Postgres.storage_status(other_checkout) == :up
  end

  test "a new database records the test migrations it is migrated from, and an older one is rebuilt from them" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)
    with_connection(config, fn conn -> assert Database.schema_change(conn) == nil end)

    directory = migrations_directory(:email)
    start_supervised!({MigrationRepo, Keyword.merge(config, pool: DBConnection.ConnectionPool, pool_size: 2)})

    with_connection(config, fn conn ->
      # As migrated from the test migrations, before they gained a table
      assert Database.schema_change(conn, directory) =~ "changed"
      Postgrex.query!(conn, "CREATE TABLE sentinel (value integer)", [])
      Postgrex.query!(conn, "CREATE SCHEMA tenant", [])

      Database.rebuild!(conn, MigrationRepo, directory)

      assert Database.schema_change(conn, directory) == nil
      assert Database.schema_change(conn) =~ "changed"
      assert tables(conn) == ["people", "schema_migrations"]
      assert columns(conn, "people") == ["email", "id"]
      assert %{rows: [[nil]]} = Postgrex.query!(conn, "SELECT to_regnamespace('tenant')::oid", [])

      # As a new database has it, not owned by the role that rebuilt it
      assert %{rows: [["pg_database_owner"]]} =
               Postgrex.query!(conn, "SELECT nspowner::regrole::text FROM pg_namespace WHERE nspname = 'public'", [])

      # A migration that did not finish: recorded, but a version is missing
      Postgrex.query!(conn, "DELETE FROM schema_migrations", [])
      assert Database.schema_change(conn, directory) =~ "have not run"
      Database.rebuild!(conn, MigrationRepo, directory)
      assert Database.schema_change(conn, directory) == nil

      # The migration edited in place, under the same version
      File.write!(Path.join(directory, "20160219000000_people.exs"), migration(:name))
      assert Database.schema_change(conn, directory) =~ "changed"
      Database.rebuild!(conn, MigrationRepo, directory)

      assert Database.schema_change(conn, directory) == nil
      assert columns(conn, "people") == ["id", "name"]

      # A database provisioned before the record, as Postgres made its public schema
      Postgrex.query!(conn, "COMMENT ON SCHEMA public IS 'standard public schema'", [])
      assert Database.schema_change(conn, directory) =~ "not recorded"
      Postgrex.query!(conn, "COMMENT ON SCHEMA public IS NULL", [])
      assert Database.schema_change(conn, directory) =~ "not recorded"
    end)
  end

  test "a stale database is left to the rebuild, not migrated: a new migration can need an edit to an older one" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)
    directory = migrations_directory(:email)
    start_supervised!({MigrationRepo, Keyword.merge(config, pool: DBConnection.ConnectionPool, pool_size: 2)})

    with_connection(config, fn conn ->
      Database.rebuild!(conn, MigrationRepo, directory)
      assert Database.migrate!(conn, MigrationRepo, directory) == nil

      # The older migration gains a column, and a new one indexes it
      File.write!(Path.join(directory, "20160219000000_people.exs"), migration(:name))
      File.write!(Path.join(directory, "20160220000000_people_name.exs"), name_index_migration())

      assert Database.migrate!(conn, MigrationRepo, directory) =~ "changed"
      assert columns(conn, "people") == ["email", "id"]

      Database.rebuild!(conn, MigrationRepo, directory)
      assert columns(conn, "people") == ["id", "name"]

      # As a new database is: its record made, no migration run
      Postgrex.query!(conn, "DROP TABLE people, schema_migrations", [])
      assert Database.migrate!(conn, MigrationRepo, directory) == nil
      assert columns(conn, "people") == ["id", "name"]
      assert %{rows: [[true]]} = Postgrex.query!(conn, "SELECT to_regclass('people_name_index') IS NOT NULL", [])
    end)
  end

  test "a database short only of new migrations is migrated, and records them" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)
    directory = migrations_directory(:email)
    start_supervised!({MigrationRepo, Keyword.merge(config, pool: DBConnection.ConnectionPool, pool_size: 2)})

    with_connection(config, fn conn ->
      Database.rebuild!(conn, MigrationRepo, directory)
      File.write!(Path.join(directory, "20160220000000_pets.exs"), pets_migration())
      assert Database.schema_change(conn, directory) =~ "changed"

      assert Database.migrate!(conn, MigrationRepo, directory) == nil
      assert tables(conn) == ["people", "pets", "schema_migrations"]
      assert Database.schema_change(conn, directory) == nil
    end)
  end

  test "a new migration dated before one that has run is left to the rebuild" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)
    directory = migrations_directory(:email)
    start_supervised!({MigrationRepo, Keyword.merge(config, pool: DBConnection.ConnectionPool, pool_size: 2)})

    with_connection(config, fn conn ->
      Database.rebuild!(conn, MigrationRepo, directory)
      # A new database would run it before the people migration, not after
      File.write!(Path.join(directory, "20160218000000_pets.exs"), pets_migration())

      assert Database.migrate!(conn, MigrationRepo, directory) =~ "changed"
      assert tables(conn) == ["people", "schema_migrations"]
    end)
  end

  test "two migrations of one database at once run each migration once" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)
    directory = migrations_directory(:email)
    File.write!(Path.join(directory, "20160220000000_pets.exs"), pets_migration())
    start_supervised!({MigrationRepo, Keyword.merge(config, pool: DBConnection.ConnectionPool, pool_size: 4)})

    with_connection(config, fn conn ->
      Database.rebuild!(conn, MigrationRepo, directory)
      # As a new database is: its record made, no migration run
      Postgrex.query!(conn, "DROP TABLE people, pets, schema_migrations", [])
    end)

    results =
      [config, config]
      |> Enum.map(fn config ->
        Task.async(fn -> with_connection(config, &Database.migrate!(&1, MigrationRepo, directory)) end)
      end)
      |> Task.await_many(:timer.minutes(1))

    assert results == [nil, nil]
    with_connection(config, fn conn -> assert tables(conn) == ["people", "pets", "schema_migrations"] end)
  end

  test "the catalog tables with dead rows past the limit are vacuumed, and only those" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)

    with_connection(config, fn conn ->
      Postgrex.query!(conn, "CREATE TABLE dropped (value integer)", [])
      Postgrex.query!(conn, "DROP TABLE dropped", [])
      # Statistics reach other transactions when the session is next idle
      Postgrex.query!(conn, "SELECT pg_stat_force_next_flush()", [])

      assert Database.vacuum_catalog!(conn, 1_000_000_000) == []
      vacuumed = Database.vacuum_catalog!(conn, 0)

      assert "pg_attribute" in vacuumed
      assert "pg_class" in vacuumed

      # None of the catalogs every database of the server shares
      %{rows: shared} = Postgrex.query!(conn, "SELECT relname::text FROM pg_class WHERE relisshared", [])
      assert "pg_database" in List.flatten(shared)
      assert vacuumed -- List.flatten(shared) == vacuumed

      assert %{rows: [[true]]} =
               Postgrex.query!(
                 conn,
                 "SELECT last_vacuum IS NOT NULL FROM pg_stat_sys_tables WHERE relid = 'pg_attribute'::regclass",
                 []
               )
    end)
  end

  test "a catalog past the floor is rewritten whatever its statistics say, shared catalogs and the cluster untouched" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)

    with_connection(config, fn conn ->
      leave_dead_rows(conn)
      Postgrex.query!(conn, "SELECT pg_stat_force_next_flush()", [])
      # As after a vacuum, a crash or pg_stat_reset: the space stays, the count is gone
      Postgrex.query!(conn, "VACUUM pg_catalog.pg_attribute", [])
      Postgrex.query!(conn, "SELECT pg_stat_force_next_flush()", [])
      assert dead_rows(conn) == 0

      own = filenodes(conn, "pg_attribute", "pg_class", "pg_type")
      shared = filenodes(conn, "pg_database", "pg_authid", "pg_db_role_setting")
      settings = Postgrex.query!(conn, "SELECT name, setting FROM pg_settings ORDER BY name", []).rows

      assert {before, now} = Database.shrink_catalog!(conn, 0)
      assert now < before

      rewritten = filenodes(conn, "pg_attribute", "pg_class", "pg_type")
      assert Enum.zip_with(rewritten, own, &(&1 != &2)) == [true, true, true]
      assert filenodes(conn, "pg_database", "pg_authid", "pg_db_role_setting") == shared
      assert Postgrex.query!(conn, "SELECT name, setting FROM pg_settings ORDER BY name", []).rows == settings

      # The next reset: under the floor, nothing to do
      assert Database.shrink_catalog!(conn) == nil
      assert filenodes(conn, "pg_attribute", "pg_class", "pg_type") == rewritten

      # A rewrite that gives nothing back is not reported
      assert Database.shrink_catalog!(conn, 0) == nil
    end)
  end

  test "a catalog under the floor is left as it is, however many dead rows it counts" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)

    with_connection(config, fn conn ->
      leave_dead_rows(conn)
      Postgrex.query!(conn, "SELECT pg_stat_force_next_flush()", [])
      assert dead_rows(conn) > 1_000

      own = filenodes(conn, "pg_attribute", "pg_class", "pg_type")
      assert Database.shrink_catalog!(conn, 1_000_000_000_000) == nil
      assert filenodes(conn, "pg_attribute", "pg_class", "pg_type") == own
    end)
  end

  test "a role that may not rewrite the catalog leaves it as it is, quietly" do
    config = isolated_database()
    drop_later(config)
    :ok = Database.provision!(config)

    with_connection(config, fn conn ->
      leave_dead_rows(conn)
      own = filenodes(conn, "pg_attribute", "pg_class", "pg_type")

      # A role that owns neither the database nor the cluster, and exists on
      # every server. A login that is neither a superuser nor a member of it
      # (one with CREATEDB that owns its database) cannot take it: there the
      # test checks only that the owner may rewrite.
      case Postgrex.query(conn, "SET ROLE pg_monitor", []) do
        {:ok, _} ->
          assert Database.shrink_catalog!(conn, 0) == nil
          Postgrex.query!(conn, "RESET ROLE", [])
          assert filenodes(conn, "pg_attribute", "pg_class", "pg_type") == own

        {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} ->
          assert {_before, _now} = Database.shrink_catalog!(conn, 0)
      end
    end)
  end

  # Dead rows in pg_attribute, pg_class and pg_type
  defp leave_dead_rows(conn) do
    for n <- 1..100, do: Postgrex.query!(conn, "CREATE TABLE dropped_#{n} (a integer, b text, c date)", [])
    for n <- 1..100, do: Postgrex.query!(conn, "DROP TABLE dropped_#{n}", [])
  end

  defp dead_rows(conn) do
    %{rows: [[dead]]} = Postgrex.query!(conn, "SELECT pg_stat_get_dead_tuples('pg_attribute'::regclass)", [])
    dead
  end

  # A rewrite gives a table a new file
  defp filenodes(conn, a, b, c) do
    %{rows: [row]} =
      Postgrex.query!(
        conn,
        "SELECT pg_relation_filenode($1::text::regclass), pg_relation_filenode($2::text::regclass), pg_relation_filenode($3::text::regclass)",
        [a, b, c]
      )

    row
  end

  defp migrations_directory(column) do
    directory = Path.join(System.tmp_dir!(), "brando-migrations-" <> Base.encode16(:crypto.strong_rand_bytes(6)))
    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    File.write!(Path.join(directory, "20160219000000_people.exs"), migration(column))
    directory
  end

  defp migration(column) do
    """
    defmodule Brando.Test.DatabaseTest.People do
      use Ecto.Migration

      def change do
        create table(:people) do
          add :#{column}, :text
        end
      end
    end
    """
  end

  defp name_index_migration do
    """
    defmodule Brando.Test.DatabaseTest.PeopleName do
      use Ecto.Migration

      def change do
        create index(:people, [:name])
      end
    end
    """
  end

  defp pets_migration do
    """
    defmodule Brando.Test.DatabaseTest.Pets do
      use Ecto.Migration

      def change do
        create table(:pets)
      end
    end
    """
  end

  defp tables(conn) do
    %{rows: rows} = Postgrex.query!(conn, "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY 1", [])
    List.flatten(rows)
  end

  defp columns(conn, table) do
    %{rows: rows} =
      Postgrex.query!(
        conn,
        "SELECT column_name FROM information_schema.columns WHERE table_name = $1 ORDER BY 1",
        [table]
      )

    List.flatten(rows)
  end

  defp isolated_database do
    name = "brando_fixture_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    Repo.config() |> Keyword.delete(:url) |> Keyword.put(:database, name)
  end

  defp with_connection(config, fun) do
    {:ok, conn} =
      config
      |> Keyword.take([:hostname, :port, :socket_dir, :username, :password, :database, :ssl, :parameters])
      |> Postgrex.start_link()

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end

  # Registered before the database is made: a test that fails halfway leaves
  # none behind, and no later run would find these names
  defp drop_later(config) do
    on_exit(fn -> {:ok, _} = Task.Supervisor.start_child(@drops, fn -> drop(config) end) end)
  end

  defp drop(config) do
    case Ecto.Adapters.Postgres.storage_down(Keyword.merge(config, timeout: :timer.minutes(2), force_drop: true)) do
      :ok -> :ok
      # Dropped by its test, or never made
      {:error, :already_down} -> :ok
      error -> IO.puts(:stderr, "Not dropped: #{config[:database]} (#{inspect(error)})")
    end
  end

  # The database's own setting, not a role's or the server's
  defp synchronous_commit_setting(config) do
    with_connection(config, fn conn ->
      %{rows: rows} =
        Postgrex.query!(
          conn,
          """
          SELECT substring(setting FROM '^synchronous_commit=(.*)$')
          FROM pg_db_role_setting
          JOIN pg_database ON pg_database.oid = setdatabase
          CROSS JOIN unnest(setconfig) AS setting
          WHERE datname = current_database() AND setrole = 0 AND setting LIKE 'synchronous\\_commit=%'
          """,
          []
        )

      case rows do
        [[value]] -> value
        [] -> nil
      end
    end)
  end

  defp synchronous_commit(config) do
    with_connection(config, fn conn ->
      %{rows: [[value]]} = Postgrex.query!(conn, "SHOW synchronous_commit", [])
      value
    end)
  end

  test "an upgrade test's database is named after the test database, with a random suffix" do
    name = Database.upgrade_database("brando_test")

    assert name =~ ~r/^brando_test-villain-[0-9a-f]{8}$/
    assert Database.upgrade_database?(name, "brando_test")
    refute Database.upgrade_database("brando_test") == name
  end

  test "a worktree's test database is not taken for an upgrade test's" do
    # A worktree in a directory named villain_deadbeef
    refute Database.upgrade_database?("brando_test_villain_deadbeef", "brando_test")
    # A partition's
    refute Database.upgrade_database?(Database.upgrade_database("brando_test1"), "brando_test")
  end

  test "a long test database name leaves an upgrade database within 63 bytes, apart from its partitions'" do
    database = "brando_test_" <> String.duplicate("x", 51)
    name = Database.upgrade_database(database)
    partition = Database.upgrade_database(database <> "1")

    assert byte_size(name) <= 63
    assert name =~ ~r/-villain-[0-9a-f]{8}$/
    assert Database.upgrade_database?(name, database)
    refute Database.upgrade_database?(partition, database)
    refute Database.upgrade_database?(name, database <> "1")
  end

  test "a multibyte name is cut between characters" do
    database = String.duplicate("ø", 30)

    assert String.valid?(Database.upgrade_database(database))
    assert byte_size(Database.upgrade_database(database)) <= 63
  end
end

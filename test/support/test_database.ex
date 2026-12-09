defmodule Brando.Test.Database do
  @moduledoc """
  The test database a `mix test` run starts from (`test/test_helper.exs`).

  A run that was killed leaves the rows its tests had committed (a Site, a
  Superuser) and the schemas they made, which fail the next run's tests, and
  the databases of the upgrade tests (`Brando.UpgradeFromVillainCase`) and
  the committed tests (`Brando.Test.Committed`), named by
  `upgrade_database/1`. So a run empties its database and seeds it,
  as a new one would be, and drops those databases, when no other session
  uses the database. Faster than dropping the database, which waits for a
  checkpoint.

  Only databases provisioned by Brando’s unit-test tools are eligible. Their
  database comments identify the kind of fixture, the database OID and its
  name, so copying or renaming a database does not authorize resetting it.

  Those databases run with `synchronous_commit` off, a setting of the
  database, so every connection to it has it, `pg_dump` and `psql` included:
  a commit does not wait for the disk, which on some machines takes 10 ms. A
  server crash can lose the last commits, never corrupt the database, and
  every run empties and seeds it.

  Several sessions share a machine's Postgres, and two runs in one checkout
  share its database. Each run holds an advisory lock on the database,
  shared, until it ends; the reset takes it exclusive first, and needs no
  other session connected, so it never empties a database that another run,
  a console or an older checkout without the lock is using. One of those
  that connects between the check and the reset is not seen. A run that finds
  another there starts on the database as it is, and says so.

  The monolithic test migration is edited in place and keeps its version, so
  `ecto.migrate` finds nothing to run on a database migrated from an older
  copy. The schema `public` carries a digest of the migrations it was built
  from, and a reset that finds it differs rebuilds the database in place:
  drops its schemas, migrates and seeds it.

  Tests create and drop schemas and tables, which leaves dead rows in the
  database's own catalog. Autovacuum does not reach them on a server with
  hundreds of databases, and a catalog query (`information_schema`) slows to
  seconds, so a reset vacuums the catalog tables past `@dead_rows`.
  """

  alias BrandoIntegration.Repo

  # An advisory lock is the database's own: other databases' runs take theirs
  @lock 3_885_001

  # Dropping the schemas or the databases a killed run left can take long on
  # a busy server
  @ddl [timeout: :infinity]

  # Stored on the database itself, outside any schema we reset. Use the
  # catalog value, independent of the connection's search path and settings.
  @identity "pg_catalog.format('Brando %s test fixture %s %s', $1::text, oid, datname)"
  @marked "pg_catalog.shobj_description(oid, 'pg_database') = " <> @identity

  # A whole-suite run leaves about a million in pg_attribute; one test file a
  # few thousand. Vacuuming a few hundred thousand takes about a second.
  @dead_rows 200_000

  @doc """
  Creates a disposable unit-test database, or verifies a previously provisioned
  one. Only a successful creation authorizes writing the mark.
  """
  def provision!(config \\ Repo.config(), kind \\ :unit) when kind in [:unit, :upgrade] do
    {:ok, _} = Application.ensure_all_started(:postgrex)

    name = Keyword.fetch!(config, :database)
    maintenance = Keyword.put(config, :database, Keyword.get(config, :maintenance_database, "postgres"))
    {:ok, conn} = Postgrex.start_link(connection_options(maintenance))

    try do
      # Two setups can provision the same new partition. The second must see
      # the first's mark before it decides whether the database is disposable.
      query!(conn, "SELECT pg_catalog.pg_advisory_lock($1, pg_catalog.hashtext($2))", [@lock, name], @ddl)

      case Ecto.Adapters.Postgres.storage_up(config) do
        :ok ->
          [[statement]] =
            query!(
              conn,
              """
              SELECT pg_catalog.format('COMMENT ON DATABASE %I IS %L', datname, #{@identity})
              FROM pg_catalog.pg_database WHERE datname = $2
              """,
              [to_string(kind), name]
            )

          query!(conn, statement, [])
          if kind == :unit, do: record_new_schema!(config)
          commit_without_flush!(conn, name)

        {:error, :already_up} when kind == :unit ->
          require_fixture!(conn, kind, name)

        {:error, reason} ->
          raise "Could not create test database #{inspect(name)}: #{inspect(reason)}"
      end
    after
      GenServer.stop(conn)
    end
  end

  @doc """
  Raises unless the database is a provisioned fixture of `kind`, then turns
  its synchronous_commit off, for a database provisioned before that was.
  """
  def require_fixture!(conn, kind, name \\ nil) when kind in [:unit, :upgrade] do
    [[database, marked?]] =
      query!(
        conn,
        """
        SELECT datname, #{@marked} FROM pg_catalog.pg_database
        WHERE datname = coalesce($2::text, current_database())
        """,
        [to_string(kind), name]
      )

    unless marked? do
      raise "Database #{inspect(database)} is not provisioned as a disposable Brando #{kind} test database. " <>
              "Run `scripts/worktree-setup my_new_slug` with an unused slug, then export the environment it prints."
    end

    commit_without_flush!(conn, database)
  end

  # For later sessions: one already connected keeps its setting. A database
  # that has it is left alone: two runs altering one database at the same
  # moment fail with "tuple concurrently updated".
  defp commit_without_flush!(conn, name) do
    [[statement, set?]] =
      query!(
        conn,
        """
        SELECT pg_catalog.format('ALTER DATABASE %I SET synchronous_commit = off', d.datname),
               EXISTS (
                 SELECT 1 FROM pg_catalog.pg_db_role_setting s
                 WHERE s.setdatabase = d.oid AND s.setrole = 0 AND 'synchronous_commit=off' = ANY (s.setconfig)
               )
        FROM pg_catalog.pg_database d WHERE d.datname = $1::text
        """,
        [name]
      )

    case set? || Postgrex.query(conn, statement, []) do
      {:error, %Postgrex.Error{} = error} ->
        IO.puts(
          :stderr,
          "Test database #{name}: synchronous_commit not turned off (#{Exception.message(error)}), " <>
            "so every committed write waits for the disk"
        )

      _set_or_altered ->
        :ok
    end
  end

  @doc """
  Starts the test repo, on its database emptied and seeded when no other
  session uses it. The lock's connection is linked to the caller, and its
  lock goes with it.
  """
  def start_repo! do
    {:ok, conn} = Postgrex.start_link(connection_options(Repo.config()))
    require_fixture!(conn, :unit)
    exclusive? = query!(conn, "SELECT pg_try_advisory_lock($1)", [@lock]) == [[true]]

    # Before the repo connects: its connections would count as another session
    connected = if exclusive?, do: others(conn), else: 0

    {:ok, _} = Repo.start_link()

    cond do
      not exclusive? ->
        IO.puts(:stderr, "Test database #{database()} not reset: another test run is using it")

      connected > 0 ->
        IO.puts(:stderr, "Test database #{database()} not reset: #{connected} other session(s) connected")

      change = schema_change(conn) ->
        IO.puts(:stderr, "Test database #{database()} rebuilt, as #{change}")
        rebuild!(conn, Repo)
        reset!(conn)

      # Without tables, not migrated: test_helper.exs says how to rebuild it
      tables?(conn) ->
        empty!(conn)
        reset!(conn)

      true ->
        :ok
    end

    # Waits while another run resets
    query!(conn, "SELECT pg_advisory_lock_shared($1)", [@lock], @ddl)
    if exclusive?, do: query!(conn, "SELECT pg_advisory_unlock($1)", [@lock])

    if change = schema_change(conn) do
      IO.puts(:stderr, "Test database #{database()} not rebuilt, so tests may fail, though #{change}")
    end

    :ok
  end

  defp reset!(conn) do
    Code.eval_file("priv/repo/seeds.exs")
    drop_upgrade_databases!(conn, database())
    vacuum_catalog!(conn)
  end

  @doc """
  Why the database's schema is not what `directory`'s migrations build, or
  nil when it is.
  """
  def schema_change(conn, directory \\ migrations()) do
    current = "Brando test schema " <> schema_digest(directory)

    case query!(conn, "SELECT pg_catalog.obj_description(to_regnamespace('public'), 'pg_namespace')", []) do
      [[^current]] -> nil
      [["Brando test schema " <> _other]] -> "its test migrations changed since it was built"
      # Postgres's own comment, "standard public schema", or none
      _unrecorded -> "the migrations it was built from are not recorded"
    end
  end

  @doc """
  Empties the database in place, schemas and all, and migrates it with
  `repo` from `directory`. Faster than dropping it, which waits for a
  checkpoint. Records the digest last: a rebuild that fails leaves none,
  and the next run rebuilds again.
  """
  def rebuild!(conn, repo, directory \\ migrations()) do
    query!(
      conn,
      """
      DO $$
      DECLARE name text;
      BEGIN
        FOR name IN
          SELECT nspname FROM pg_namespace
          WHERE nspname <> 'information_schema' AND nspname NOT LIKE 'pg\\_%'
        LOOP
          EXECUTE format('DROP SCHEMA %I CASCADE', name);
        END LOOP;
        CREATE SCHEMA public;
      END $$
      """,
      [],
      @ddl
    )

    Brando.MigrationTemplates.migrate(directory, :up, repo)
    record_schema!(conn, directory)
  end

  # A new database is empty: the migrations `ecto.migrate` runs next are the tree's
  defp record_new_schema!(config) do
    {:ok, conn} = Postgrex.start_link(connection_options(config))

    try do
      record_schema!(conn, migrations())
    after
      GenServer.stop(conn)
    end
  end

  defp record_schema!(conn, directory) do
    query!(conn, "COMMENT ON SCHEMA public IS 'Brando test schema #{schema_digest(directory)}'", [])
  end

  # What the test schema is built from: the migrations, and the version of
  # Oban, whose `Oban.Migrations.up/0` the test migration runs
  defp schema_digest(directory) do
    files =
      for path <- Enum.sort(Path.wildcard(Path.join(directory, "*.exs"))), do: {Path.basename(path), File.read!(path)}

    source = :erlang.term_to_binary({Application.spec(:oban, :vsn), files})
    :sha256 |> :crypto.hash(source) |> Base.encode16(case: :lower)
  end

  defp migrations, do: Application.app_dir(:brando, "priv/repo/migrations")

  @doc """
  Vacuums the tables of the database's own catalog with more than
  `dead_rows` dead rows, and returns their names. Where the role may not
  (it owns neither the database nor the table), Postgres skips the table
  with a warning.
  """
  def vacuum_catalog!(conn, dead_rows \\ @dead_rows) do
    tables =
      query!(
        conn,
        """
        SELECT s.relname, pg_catalog.format('VACUUM pg_catalog.%I', s.relname) FROM pg_catalog.pg_stat_sys_tables s
        JOIN pg_catalog.pg_class c ON c.oid = s.relid
        WHERE s.schemaname = 'pg_catalog' AND NOT c.relisshared AND s.n_dead_tup > $1
        """,
        [dead_rows]
      )

    for [table, statement] <- tables do
      query!(conn, statement, [], @ddl)
      table
    end
  end

  @doc """
  A new name for an upgrade test's or a committed test's database, made
  from `database` and a random suffix. The `-` marks it: a worktree's test database has only
  `[a-z0-9_]` in its name. A `database` too long to leave room within
  Postgres's 63 bytes keeps its start and a digest of the whole, so a
  partition's name never shares the prefix of another's.
  """
  def upgrade_database(database) do
    upgrade_prefix(database) <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
  end

  @doc "Whether `name` is one `upgrade_database/1` gives for `database`."
  def upgrade_database?(name, database), do: name =~ ~r/^#{Regex.escape(upgrade_prefix(database))}[0-9a-f]{8}$/

  defp upgrade_prefix(database) when byte_size(database) <= 46, do: database <> "-villain-"

  defp upgrade_prefix(database) do
    digest = :sha256 |> :crypto.hash(database) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    clip(database, 37) <> "-" <> digest <> "-villain-"
  end

  defp clip(string, bytes) when byte_size(string) <= bytes, do: string
  defp clip(string, bytes), do: clip(String.slice(string, 0..-2//1), bytes)

  defp database, do: Repo.config()[:database]

  defp connection_options(config) do
    config
    |> Keyword.drop([:name, :pool, :ownership_pool, :pool_overflow, :url])
    |> Keyword.put(:pool_size, 1)
  end

  defp others(conn) do
    [[count]] =
      query!(
        conn,
        # Postgres hides most columns of another role's sessions from a role
        # without pg_read_all_stats (backend_type reads NULL), so only the
        # background workers it shows (autovacuum, parallel workers) are left out
        """
        SELECT count(*) FROM pg_stat_activity
        WHERE datname = current_database() AND pid <> pg_backend_pid()
          AND coalesce(backend_type, 'client backend') = 'client backend'
        """,
        []
      )

    count
  end

  defp tables?(conn) do
    query!(conn, "SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename <> 'schema_migrations' LIMIT 1", []) !=
      []
  end

  defp empty!(conn) do
    query!(
      conn,
      """
      DO $$
      DECLARE name text;
      BEGIN
        FOR name IN
          SELECT nspname FROM pg_namespace
          WHERE nspname NOT IN ('public', 'information_schema') AND nspname NOT LIKE 'pg\\_%'
        LOOP
          EXECUTE format('DROP SCHEMA %I CASCADE', name);
        END LOOP;

        EXECUTE (
          SELECT 'TRUNCATE ' || string_agg(format('%I', tablename), ', ') || ' RESTART IDENTITY CASCADE'
          FROM pg_tables
          WHERE schemaname = 'public' AND tablename <> 'schema_migrations'
        );
      END $$
      """,
      [],
      @ddl
    )
  end

  @doc """
  Drops the databases `upgrade_database/1` named for `database` that carry the
  upgrade fixture's mark: what a killed run of that database left. No run uses
  them while none uses `database`, but a console may: one in use is left.
  """
  def drop_upgrade_databases!(conn, database) do
    candidates =
      query!(
        conn,
        """
        SELECT datname, pg_catalog.format('DROP DATABASE IF EXISTS %I', datname)
        FROM pg_catalog.pg_database WHERE #{@marked}
        """,
        ["upgrade"]
      )

    for [name, statement] <- candidates, upgrade_database?(name, database) do
      case Postgrex.query(conn, statement, [], @ddl) do
        {:ok, _} -> :ok
        {:error, %Postgrex.Error{postgres: %{code: :object_in_use}}} -> IO.puts(:stderr, "Not dropped, in use: #{name}")
      end
    end
  end

  defp query!(conn, sql, params, opts \\ []), do: Postgrex.query!(conn, sql, params, opts).rows
end

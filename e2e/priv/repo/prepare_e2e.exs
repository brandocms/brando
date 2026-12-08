# Invoked by test_e2e.sh, scripts/server.sh and run_e2e.sh after compilation,
# before the application starts. Keep all database tasks in the same VM; only
# the final seed needs the server.
{opts, [], []} =
  OptionParser.parse(System.argv(), strict: [reset: :boolean, check_migrations: :boolean])

Mix.Task.run("ecto.create", ["--quiet"])

if opts[:reset] do
  Mix.shell().info("Resetting database with seed data...")

  # Empties the database in place rather than dropping it: DROP DATABASE waits
  # for a checkpoint, which on a busy machine outlasts Ecto's 15 s limit for
  # storage commands. Every schema goes, tenant schemas included, and `public`
  # comes back with the owner, grants and comment it had, as a new database
  # has it. Large objects live outside schemas.
  {:ok, _} = Application.ensure_all_started(:postgrex)

  {:ok, conn} =
    E2eProject.Repo.config()
    |> Keyword.drop([:name, :pool, :pool_size, :url])
    |> Postgrex.start_link()

  database = E2eProject.Repo.config()[:database]
  stop_server = "stop the E2E server on it (scripts/server.sh stop) and try again"

  # Another session would block the reset on its locks, or keep using tables
  # that are gone: refuse, as dropping the database did
  %{rows: [[others]]} =
    Postgrex.query!(
      conn,
      """
      SELECT count(*) FROM pg_stat_activity
      WHERE datname = current_database() AND pid <> pg_backend_pid()
        AND coalesce(backend_type, 'client backend') = 'client backend'
      """,
      []
    )

  if others > 0, do: Mix.raise("#{others} other session(s) use #{database}: #{stop_server}")

  # A session that connects after that count and holds a lock would make a
  # drop wait for it without end: give up instead
  Postgrex.query!(conn, "SET lock_timeout = '15s'", [])

  # The other schemas go one statement each. In one transaction with `public`
  # they could hold more locks than the server has room for (about 17 per
  # table, against 64 per allowed connection).
  %{rows: other_schemas} =
    Postgrex.query!(
      conn,
      """
      SELECT format('DROP SCHEMA %I CASCADE', nspname) FROM pg_namespace
      WHERE nspname NOT IN ('public', 'information_schema') AND nspname NOT LIKE 'pg\\_%'
      """,
      []
    )

  # `public` is dropped and made again in one transaction, so an interrupted
  # reset never leaves the database without it
  replace_public = """
  DO $$
  DECLARE
    old pg_namespace%ROWTYPE;
    comment text := obj_description('public'::regnamespace, 'pg_namespace');
    statement text;
  BEGIN
    SELECT * INTO old FROM pg_namespace WHERE nspname = 'public';

    DROP SCHEMA public CASCADE;
    EXECUTE format('CREATE SCHEMA public AUTHORIZATION %I', pg_get_userbyid(old.nspowner));
    EXECUTE format('COMMENT ON SCHEMA public IS %L', comment);

    FOR statement IN
      SELECT format(
        'GRANT %s ON SCHEMA public TO %s%s',
        privilege_type,
        CASE grantee WHEN 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END,
        CASE WHEN is_grantable THEN ' WITH GRANT OPTION' ELSE '' END
      )
      FROM aclexplode(old.nspacl)
      WHERE grantee <> old.nspowner
    LOOP
      EXECUTE statement;
    END LOOP;

    PERFORM lo_unlink(oid) FROM pg_largeobject_metadata;
  END $$
  """

  try do
    for [statement] <- other_schemas ++ [[replace_public]],
        do: Postgrex.query!(conn, statement, [], timeout: :infinity)
  rescue
    error in Postgrex.Error ->
      case error do
        %{postgres: %{code: :lock_not_available}} ->
          Mix.raise(
            "A session that connected during the reset holds a lock in #{database}: #{stop_server}"
          )

        _ ->
          reraise error, __STACKTRACE__
      end
  end

  GenServer.stop(conn)
end

Mix.Task.run("ecto.migrate", ["--quiet"])

if opts[:check_migrations] do
  Mix.shell().info("Validating post-baseline migration rollback and forward execution...")
  # --to is inclusive: preserve the monolithic baseline and roll back its successors.
  Mix.Task.run("ecto.rollback", ["--to", "20250528084352", "--quiet"])
  Mix.Task.reenable("ecto.migrate")
  Mix.Task.run("ecto.migrate", ["--quiet"])
end

Mix.Task.run("app.start")
Code.eval_file(Path.join(__DIR__, "ensure_e2e_seeds.exs"))

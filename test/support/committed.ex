defmodule Brando.Test.Committed do
  @moduledoc """
  Gives synchronous multi-connection tests a private PostgreSQL database.
  `template/0` in `setup_all` gives the run's migrated template, then
  `start/1` a fresh copy of it for each test. The main repo stays in manual
  sandbox mode throughout.

  Dropping a database waits for a PostgreSQL checkpoint, seconds each on a
  busy server, so the template is migrated once per run and every database
  is dropped when the run ends, all at once: concurrent drops share their
  checkpoints. A run killed before then leaves them, named and marked as an
  upgrade test's are, and the next run in this checkout drops them
  (`Brando.Test.Database.start_repo!/0`).
  """

  alias Brando.Test.Database
  alias Brando.Test.Support
  import ExUnit.Callbacks, only: [start_supervised!: 1, stop_supervised!: 1]

  defmodule Repo do
    @moduledoc false
    use Ecto.Repo, otp_app: :brando, adapter: Ecto.Adapters.Postgres
    use Brando.SoftDelete.Repo
  end

  def template do
    case :persistent_term.get({__MODULE__, :template}, nil) do
      nil ->
        config = create_database!([])
        start_supervised!({Repo, config})
        Brando.MigrationTemplates.migrate(Application.app_dir(:brando, "priv/repo/migrations"), :up, Repo)
        stop_supervised!(Repo)
        :persistent_term.put({__MODULE__, :template}, config[:database])
        # Dropped with the copies when the run ends: a later round of
        # `--repeat-until-failure` migrates a new one
        ExUnit.after_suite(fn _result -> :persistent_term.erase({__MODULE__, :template}) end)
        %{template: config[:database]}

      template ->
        %{template: template}
    end
  end

  def start(template) do
    # Ecto puts the template's name in the statement as it is
    config = create_database!(template: ~s("#{template}"))
    Support.put_test_env(Repo, config)
    start_supervised!(Repo)
    Support.put_test_env(:test_query_cache_owner, self())
    Support.put_test_env(:repo_module, Repo)
    Code.eval_file(Application.app_dir(:brando, "priv/repo/seeds.exs"))
    :ok
  end

  # Oban is started once for the suite. Its inserts and user queries must
  # reach the same database, including in processes the renderer starts.
  def oban_repo do
    if Brando.repo() == Repo, do: Repo, else: BrandoIntegration.Repo.get_dynamic_repo()
  end

  defp create_database!(opts) do
    name = Database.upgrade_database(BrandoIntegration.Repo.config()[:database])

    config =
      BrandoIntegration.Repo.config()
      |> Keyword.drop([:url, :ownership_pool, :pool_overflow, :name])
      |> Keyword.merge(database: name, pool: DBConnection.ConnectionPool)

    # Creating and dropping databases can wait for a PostgreSQL checkpoint.
    # A copy of the template does not inherit its database settings or its
    # mark, so each is provisioned like an upgrade test's: new, never reused,
    # and dropped by the next run if this one is killed first.
    storage = Keyword.put(config, :timeout, :timer.minutes(2))
    :ok = Database.provision!(Keyword.merge(storage, opts), :upgrade)
    Database.drop_after_run(storage)
    config
  end
end

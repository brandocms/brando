defmodule Brando.Doctor.TestObanTest do
  use ExUnit.Case, async: false

  alias Brando.Doctor.Checks.TestDatabase
  alias Brando.Doctor.Checks.TestOban
  alias Brando.Doctor.Context
  alias Brando.Doctor.Result

  @config """
  import Config
  config :lett, ecto_repos: [Lett.Repo]
  config :brando, Oban, repo: Lett.Repo, queues: [default: 10], cron: [crontab: [{"* * * * *", Lett.Worker}]]
  import_config "\#{config_env()}.exs"
  """

  defp project(files) do
    root = Path.join(System.tmp_dir!(), "brando_doctor_test_oban_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    for {path, contents} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), contents)
    end

    root
  end

  defp lett(test_exs) do
    project(%{
      "config/config.exs" => @config,
      "config/test.exs" => "import Config\n" <> test_exs,
      "test/lett_test.exs" => ""
    })
  end

  # The test environment's `:brando` configuration
  defp test_brando(test_exs) do
    {:ok, config} = TestDatabase.test_config(lett(test_exs))
    Keyword.get(config, :brando, [])
  end

  test "passes with the configuration mix brando.install writes" do
    brando = test_brando(TestOban.snippet(Lett.Repo) <> "\n")
    assert brando[Oban][:testing] == :inline
    assert %Result{status: :ok} = TestOban.evaluate(brando, Lett.Repo)
  end

  test "warns when the tests get the site's Oban, and gives the configuration as the fix" do
    assert %Result{status: :warning, fix: fix} = TestOban.evaluate(test_brando(""), Lett.Repo)
    assert fix =~ "config :brando, Oban, repo: Lett.Repo, queues: false, plugins: false, testing: :inline"

    # Without any config :brando, Oban, the tests run Brando's default
    assert %Result{status: :warning} = TestOban.evaluate([], Lett.Repo)

    # Queues off alone leaves the plugins and the stager running
    assert %Result{status: :warning} = TestOban.evaluate(test_brando("config :brando, Oban, queues: false\n"), Lett.Repo)
  end

  test "the fix for a configuration that is there says more than to add one" do
    assert %Result{fix: add} = TestOban.evaluate([], Lett.Repo)
    assert %Result{status: :warning, fix: change} = TestOban.evaluate([{Oban, queues: [default: 10]}], Lett.Repo)

    assert change =~ TestOban.snippet(Lett.Repo)
    assert change =~ "config/runtime.exs"
    refute add =~ "config/runtime.exs"
  end

  test "passes with any configuration that starts no queues, plugins or stager" do
    for test_exs <- [
          "config :brando, Oban, testing: :manual\n",
          "config :brando, Oban, repo: Lett.Repo, testing: :inline\n",
          "config :brando, Oban, queues: false, plugins: false, stager: false\n"
        ] do
      assert %Result{status: :ok} = TestOban.evaluate(test_brando(test_exs), Lett.Repo), test_exs
    end
  end

  # Brando lays the test configuration over its default, whose queues query
  # outside the sandbox: only `queues: false` runs none (brandocms/brando#4047)
  test "judges the configuration as Brando lays it over its default" do
    sandboxed = [plugins: false, stager: false]

    for {oban, merged, as_written} <- [
          {sandboxed, :warning, :ok},
          {[queues: []] ++ sandboxed, :warning, :ok},
          {[queues: false] ++ sandboxed, :ok, :ok},
          {[queues: false], :warning, :warning},
          {[testing: :manual], :ok, :ok},
          {[queues: [], testing: :inline], :ok, :ok},
          {nil, :warning, :warning}
        ] do
      assert %Result{status: ^merged} = TestOban.evaluate([{Oban, oban}], Lett.Repo), inspect(oban)

      assert %Result{status: ^as_written} = TestOban.evaluate([{Oban, oban}, oban_defaults: false], Lett.Repo),
             inspect(oban)
    end
  end

  test "reads the project's test configuration" do
    assert %Result{status: :ok} = TestOban.check(lett(TestOban.snippet(Lett.Repo) <> "\n"), Lett.Repo)
    assert %Result{status: :warning} = TestOban.check(lett(""), Lett.Repo)
  end

  test "skips a project without config/test.exs or without tests, and outside development" do
    assert %Result{status: :skipped} = TestOban.check(project(%{"config/config.exs" => @config}), Lett.Repo)

    no_tests = project(%{"config/config.exs" => @config, "config/test.exs" => "import Config\n"})
    assert %Result{status: :skipped} = TestOban.check(no_tests, Lett.Repo)

    # A project the doctor cannot read for :test is skipped as well
    assert %Result{status: :skipped} =
             TestOban.check(project(%{"config/test.exs" => "", "test/a_test.exs" => ""}), Lett.Repo)

    # The suite runs in :test, where the check does not read the files
    assert %Result{status: :skipped} = TestOban.run(Context.new(root: lett(""), now: DateTime.utc_now()))
    assert TestOban.needs_source?()
    assert TestOban in Brando.Doctor.default_checks()
  end
end

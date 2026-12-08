defmodule Brando.IgniterCase do
  @moduledoc false

  def phoenix_project(options \\ []) do
    app = options[:app] || :studio
    module = options[:module] || "Studio"
    web = options[:web] || "#{module}Web"
    app_path = Atom.to_string(app)
    web_path = Macro.underscore(web)

    files = %{
      "mix.exs" => """
      defmodule #{module}.MixProject do
        use Mix.Project
        def project, do: [app: :#{app}, version: "0.1.0", deps: deps()]
        def application, do: [mod: {#{module}.Application, []}]
        defp deps, do: [{:brando, path: "../framework"}]
      end
      """,
      "lib/#{app_path}/application.ex" => """
      defmodule #{module}.Application do
        use Application
        def start(_type, _args) do
          children = [#{module}.Repo, {Phoenix.PubSub, name: #{module}.PubSub}, #{web}.Endpoint]
          Supervisor.start_link(children, strategy: :one_for_one)
        end
      end
      """,
      "lib/#{app_path}/repo.ex" => """
      defmodule #{module}.Repo do
        use Ecto.Repo, otp_app: :#{app}, adapter: Ecto.Adapters.Postgres
      end
      """,
      "lib/#{web_path}.ex" => """
      defmodule #{web} do
        def router, do: quote(do: use(Phoenix.Router, helpers: false))
        defmacro __using__(which), do: apply(__MODULE__, which, [])
      end
      """,
      "lib/#{web_path}/router.ex" => """
      defmodule #{web}.Router do
        use #{web}, :router
        pipeline :browser do
          plug :accepts, ["html"]
          plug :fetch_session
        end
        scope "/", #{web} do
          pipe_through :browser
          get "/health", HealthController, :show
        end
      end
      """,
      "lib/#{web_path}/endpoint.ex" => """
      defmodule #{web}.Endpoint do
        use Phoenix.Endpoint, otp_app: :#{app}
        @session_options [store: :cookie, key: "_#{app}_key", signing_salt: "preserve-this-salt"]
        socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]
        plug Plug.Static, at: "/", from: :#{app}, only: ~w(assets)
        plug Plug.Session, @session_options
        plug #{web}.Router
      end
      """,
      "assets/backend/package.json" => ~s({"dependencies":{"@brandocms/brandojs":"file:.yalc/@brandocms/brandojs"}}),
      "test/existing_test.exs" => "# Existing application tests must stay here.\n"
    }

    # Set up Igniter before supplying the consumer files: its setup formatter
    # evaluates config/config.exs, whereas source discovery must only read it.
    igniter = Igniter.Test.test_project(app_name: app)

    files =
      igniter.assigns.test_files
      |> Map.merge(files)
      |> Map.merge(options[:files] || %{})
      |> Map.drop(options[:without] || [])

    # Igniter may already have loaded its base project into Rewrite. Reload
    # these paths from the consumer fixture instead of retaining cached source.
    igniter =
      igniter
      |> Igniter.assign(:test_files, files)
      |> Map.update!(:rewrite, &Rewrite.drop(&1, Map.keys(files)))

    include_files(igniter, files)
  end

  @doc """
  `Igniter.compose_task/3` on a project with no changes yet, run once per VM
  for the same files, assigns, task and arguments: every caller gets the same
  result.

  An Igniter is plain data, so a test that goes on to change the result
  changes its own copy. For a task whose result is all a test reads: not for
  one whose Mix shell messages a test asserts, nor for one a test compares
  with another run of the same task, nor for one in a test that changes what
  else the task reads (the environment variables of the toolchain check).
  """
  def shared_task(igniter, task, argv) do
    if changed?(igniter), do: raise(ArgumentError, "shared_task/3 runs a task on a project with no changes yet")

    # Not :igniter_exs, read from the files' .igniter.exs: its regexes hold a
    # reference of their own each time
    assigns = Map.delete(igniter.assigns, :igniter_exs)

    shared({task, argv, assigns, Map.keys(igniter.rewrite.sources)}, fn ->
      Igniter.compose_task(igniter, task, argv)
    end)
  end

  @doc """
  `fun`'s result, computed once per VM for `key`.

  For synchronous modules and `setup_all`: two processes that miss at the
  same moment would both run `fun`, and the second would replace the first's
  term.
  """
  def shared(key, fun) do
    key = {__MODULE__, :crypto.hash(:sha256, :erlang.term_to_binary(key, [:deterministic]))}

    case :persistent_term.get(key, nil) do
      nil -> tap(fun.(), &:persistent_term.put(key, &1))
      result -> result
    end
  end

  # The files describe a project only until a task changes it
  defp changed?(igniter) do
    [igniter.issues, igniter.warnings, igniter.notices, igniter.tasks, igniter.rms, igniter.mkdirs] !=
      [[], [], [], [], [], []] or
      igniter.moves != %{} or Enum.any?(Rewrite.sources(igniter.rewrite), &Rewrite.Source.updated?/1)
  end

  def source(igniter, path) do
    igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)
  end

  @doc """
  Runs Igniter's write step, which parses each `.ex` source to place its
  modules, as a real run does.

  Not `Igniter.Test.apply_igniter!/1`: it then re-reads every test file whose
  absolute path its glob matches, and so parses a consumer's EEx template
  named `.ex` as Elixir, which a real run never reads that way.
  """
  def prepare_for_write!(igniter) do
    case Igniter.prepare_for_write(igniter) do
      %{issues: []} = igniter -> igniter
      %{issues: issues} -> raise "Igniter's write step reported issues: #{inspect(issues)}"
    end
  end

  def apply_and_reload(igniter) do
    igniter = Igniter.Test.apply_igniter!(igniter)
    files = igniter.assigns.test_files

    # Igniter.Test re-includes every file before it applies moves, so a moved
    # file stays in the rewrite under its old path. Its glob skips dot
    # directories in the checkout's absolute path, so this only shows where
    # there are none, as in CI.
    moved_away = for source <- Rewrite.sources(igniter.rewrite), not Map.has_key?(files, source.path), do: source.path
    igniter = %{igniter | rewrite: Rewrite.drop(igniter.rewrite, moved_away)}

    include_files(igniter, files)
  end

  # Not the consumer's generator templates, which a task reads when it uses
  # them, as from disk: Igniter parses each `.ex` source it writes, and an EEx
  # template named `.ex` does not parse.
  defp include_files(igniter, files) do
    files
    |> Enum.reject(fn {path, _contents} -> String.starts_with?(path, "priv/templates/") end)
    |> Enum.reduce(igniter, &include_file(&2, &1))
  end

  # What `Igniter.include_existing_file/2` does in test mode, less its
  # `Igniter.exists?/2` check: that always passes for a path of the test files,
  # and it scans every source with path operations, which made including a
  # whole project quadratic in its files.
  defp include_file(igniter, {path, contents}) do
    if Rewrite.has_source?(igniter.rewrite, path) do
      igniter
    else
      handler = if Path.extname(path) in Rewrite.Source.Ex.extensions(), do: Rewrite.Source.Ex, else: Rewrite.Source
      source = contents |> handler.from_string(path: path) |> Map.put(:from, :file)
      %{igniter | rewrite: Rewrite.put!(igniter.rewrite, source)}
    end
  end
end

defmodule Brando.Doctor.Checks.TestOban do
  @moduledoc """
  Whether `mix test` would start Oban's queues, plugins and stager. Without a
  `config :brando, Oban` in `config/test.exs` the tests run Brando's default
  Oban, whose processes query the database outside the SQL sandbox's owners:
  the output fills with `DBConnection.OwnershipError`, and whether a job a
  test enqueues runs depends on timing.

  Any test configuration that keeps them from starting passes: Oban's
  `testing: :inline` or `:manual`, or no queues with `plugins: false` and
  `stager: false`. It is judged as Oban gets it, laid over Brando's default
  (`Brando.ObanConfig.resolve/3`): queues left out or empty are Brando's, so
  no queues takes `queues: false`, unless the test configuration sets
  `config :brando, :oban_defaults, false`. The test configuration is read as
  `Brando.Doctor.Checks.TestDatabase` reads it. Runs in development only, and
  is skipped for a project without `config/test.exs` or without tests.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  alias Brando.Doctor.Checks.TestDatabase
  alias Brando.Doctor.Context

  @impl true
  def id, do: "test_oban"

  @impl true
  def label, do: dgettext("doctor", "Background jobs in tests")

  @impl true
  def needs_source?, do: true

  @impl true
  def run(%Context{root: root}) do
    if Brando.env() == :dev,
      do: check(root, Brando.repo()),
      else: skipped(dgettext("doctor", "checked in development"))
  end

  @doc "Checks the test configuration of the project at `root`, with `repo` in the fix."
  def check(root, repo) do
    cond do
      not File.exists?(Path.join(root, "config/test.exs")) ->
        skipped(dgettext("doctor", "no config/test.exs"))

      Path.wildcard(Path.join(root, "test/**/*_test.exs")) == [] ->
        skipped(dgettext("doctor", "no tests"))

      true ->
        case TestDatabase.test_config(root) do
          {:ok, config} -> config |> Keyword.get(:brando, []) |> evaluate(repo)
          {:error, reason} -> skipped(reason)
        end
    end
  end

  @doc """
  The `config :brando, Oban` for `config/test.exs`, as `mix brando.install`
  writes it: no queues or plugins, and jobs run in the test that enqueues
  them, inside its sandbox.
  """
  def config(repo), do: [repo: repo, queues: false, plugins: false, testing: :inline]

  @doc "`config/1` as the line to add to `config/test.exs`."
  def snippet(repo) do
    "config :brando, Oban, " <> Enum.map_join(config(repo), ", ", fn {key, value} -> "#{key}: #{inspect(value)}" end)
  end

  @doc "Whether the test environment's `:brando` configuration starts Oban sandboxed, with `repo` in the fix."
  def evaluate(brando, repo) do
    oban = brando[Oban]

    if sandboxed?(Brando.ObanConfig.resolve(oban, brando[:oban_defaults], [])) do
      ok(dgettext("doctor", "Oban starts no queues, plugins or stager in tests"))
    else
      warning(dgettext("doctor", "mix test runs Oban's queues, plugins and stager outside the SQL sandbox"),
        fix: fix(oban, repo)
      )
    end
  end

  defp fix(nil, repo), do: dgettext("doctor", "add %{config} to config/test.exs", config: snippet(repo))

  # A configuration that is there and does not pass is either the one to
  # change, or one `config/runtime.exs` sets over it for every environment.
  defp fix(_oban, repo) do
    dgettext(
      "doctor",
      "set %{config} in config/test.exs, and keep a config :brando, Oban in config/runtime.exs out of the test environment",
      config: snippet(repo)
    )
  end

  defp sandboxed?(oban) do
    oban[:testing] in [:inline, :manual] or
      (Keyword.get(oban, :queues, []) in [false, []] and oban[:plugins] == false and oban[:stager] == false)
  end
end

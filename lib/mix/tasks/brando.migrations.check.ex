defmodule Mix.Tasks.Brando.Migrations.Check do
  @shortdoc "Lists copies of Brando migrations that differ from their templates"

  @moduledoc """
  Lists copies of Brando's upgrade migrations that have not run yet and no
  longer match Brando's templates (see `Brando.Migration.TemplateDrift`):

      mix brando.migrations.check
      mix brando.migrations.check --update

  Run it against a copy of the production database before replaying an
  upgrade. `--update` replaces each outdated copy with its template; review
  the diff, since a copy may have been edited on purpose. A renumbered copy
  is only listed: delete it once `mix brando.gen.migrations` has copied the
  template under its new number.

  It then lists the copies that have run and differ from their templates.
  They change nothing in the database that ran them, but a database migrated
  from scratch (a new server, a CI run, a fresh test database) runs them again
  and may not migrate. `mix brando.gen.migrations --refresh` rewrites them,
  and every other copy that differs; `--update` leaves them.

  Exits with status 1 while a copy that has not run is left to act on. Copies
  that have run do not change the exit status: `mix brando.upgrade.database`
  runs this check before it migrates, and they do not touch the database it
  migrates.
  """

  use Mix.Task

  alias Brando.Migration.TemplateDrift

  @switches [update: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _positional} = OptionParser.parse!(args, strict: @switches)
    Mix.Task.run("app.config")

    drift =
      Enum.map(Mix.Ecto.parse_repo([]), fn repo ->
        # The source tree, not the copy under _build, so --update edits the
        # files that get committed
        directory = Path.join(Mix.EctoSQL.source_repo_priv(repo), "migrations")
        {:ok, drift, _apps} = Ecto.Migrator.with_repo(repo, &TemplateDrift.for_repo(&1, directory))
        drift
      end)

    findings = Enum.flat_map(drift, & &1.pending)

    remaining =
      if opts[:update] do
        Enum.reject(findings, &update/1)
      else
        Enum.each(findings, &report/1)
        findings
      end

    cond do
      findings == [] ->
        Mix.shell().info("No pending Brando migration differs from its template.")

      remaining == [] ->
        Mix.shell().info("\nUpdated #{length(findings)} migration(s). Review the diff before committing.")

      !opts[:update] ->
        Mix.shell().info("""

        Run with --update to replace the outdated copies with their templates, or run
        mix brando.gen.migrations --refresh to rewrite every copy that differs, run or not.\
        """)

      true ->
        :ok
    end

    report_ran(Enum.flat_map(drift, & &1.ran))

    if remaining != [], do: exit({:shutdown, 1})
  end

  defp report_ran([]), do: :ok

  defp report_ran(ran) do
    Mix.shell().info("")

    Enum.each(ran, fn {:outdated, path, template} ->
      Mix.shell().info([
        :yellow,
        "* outdated (run) ",
        :reset,
        "#{Path.relative_to_cwd(path)} differs from #{Path.basename(template)}"
      ])
    end)

    Mix.shell().info("""

    #{ran_summary(length(ran))}: a new database (a new server, a CI run, a fresh test
    database) may not migrate. Run mix brando.gen.migrations --refresh to rewrite
    them, and review the diff.\
    """)
  end

  defp ran_summary(1), do: "1 copy that has run differs from Brando's template"
  defp ran_summary(count), do: "#{count} copies that have run differ from Brando's templates"

  defp update({:outdated, path, _template} = finding) do
    TemplateDrift.update!(finding)
    Mix.shell().info([:green, "* updated ", :reset, Path.relative_to_cwd(path)])
    true
  end

  defp update(finding) do
    report(finding)
    false
  end

  defp report({:outdated, path, template}) do
    Mix.shell().info([
      :yellow,
      "* outdated ",
      :reset,
      "#{Path.relative_to_cwd(path)} differs from #{Path.basename(template)}"
    ])
  end

  defp report({:renumbered, path, template}) do
    Mix.shell().info([
      :yellow,
      "* renumbered ",
      :reset,
      "#{Path.relative_to_cwd(path)} is now #{Path.basename(template)}; delete it once that is copied"
    ])
  end
end

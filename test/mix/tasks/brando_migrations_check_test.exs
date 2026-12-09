defmodule Mix.Tasks.Brando.Migrations.CheckTest do
  # Not async: sets Mix.shell/1 and the :priv of the Repo configuration, which every test reads
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Migration.TemplateDrift
  alias BrandoIntegration.Repo
  alias Mix.Tasks.Brando.Migrations.Check

  @template "brando_53_convert_fragments_data_to_jsonb_rerun_module_renaming.exs"

  # The task reads the migrations under the Repo's `:priv`, which it takes
  # relative to the project
  setup do
    priv = Path.join("tmp", "brando_migrations_check_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(priv, "migrations"))
    config = Application.fetch_env!(:brando, Repo)
    Application.put_env(:brando, Repo, Keyword.put(config, :priv, priv))
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Application.put_env(:brando, Repo, config)
      Mix.shell(Mix.Shell.IO)
      File.rm_rf!(priv)
    end)

    # Versions the test database has run, for copies that have run
    ran = for {:up, version, _name} <- Ecto.Migrator.migrations(Repo), do: version
    %{migrations: Path.join(priv, "migrations"), ran: ran}
  end

  defp output do
    receive do
      {:mix_shell, :info, [text]} -> [text | output()]
    after
      0 -> []
    end
  end

  defp outdated, do: String.replace(template(), "Brando.Pages.Fragment\n", "Brando.Pages.Fragment,\n  MyApp.Thing\n")
  defp template, do: File.read!(Path.join(TemplateDrift.templates_dir(), @template))

  test "lists the copies that have run and differ, and still exits normally",
       %{migrations: migrations, ran: [first, second | _]} do
    File.write!(Path.join(migrations, "#{first}_#{@template}"), outdated())
    # The site's own migration is never a copy
    File.write!(Path.join(migrations, "#{second}_brando_site_own.exs"), "own")

    Check.run([])

    output = Enum.join(output(), "\n")
    assert output =~ "No pending Brando migration differs from its template."
    assert output =~ "* outdated (run) #{migrations}/#{first}_#{@template} differs from #{@template}"
    assert output =~ "1 copy that has run differs from Brando's template"
    assert output =~ "mix brando.gen.migrations --refresh"
    refute output =~ "brando_site_own"
  end

  test "a pending copy that differs still fails the check, with the copies that have run listed after it",
       %{migrations: migrations, ran: [first | _]} do
    File.write!(Path.join(migrations, "#{first}_#{@template}"), outdated())

    File.write!(
      Path.join(migrations, "29990101000000_brando_102_remove_legacy_entries_fields.exs"),
      "defmodule Old do\nend\n"
    )

    assert catch_exit(Check.run([])) == {:shutdown, 1}

    output = Enum.join(output(), "\n")
    assert output =~ "* outdated #{migrations}/29990101000000_brando_102_remove_legacy_entries_fields.exs"
    assert output =~ "* outdated (run) #{migrations}/#{first}_#{@template}"
  end

  test "copies that match their templates, run or not, report nothing", %{migrations: migrations, ran: [first | _]} do
    File.write!(Path.join(migrations, "#{first}_#{@template}"), template())
    File.write!(Path.join(migrations, "29990101000000_#{@template}"), template())

    Check.run([])

    assert output() == ["No pending Brando migration differs from its template."]
  end
end

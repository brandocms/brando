defmodule Mix.Brando.Igniter.IgniterCaseTest do
  # Not async: Igniter's formatter puts the project's config/config.exs and
  # config/test.exs into the application environment while it formats
  use ExUnit.Case, async: false

  alias Brando.IgniterCase

  # IgniterCase reads a project's files into the rewrite itself, without
  # Igniter.include_existing_file/2's scan of every source
  test "apply_and_reload/1 reads the files back as Igniter.include_existing_file/2 does" do
    installed = IgniterCase.Install.install(IgniterCase.Install.project(), ["--tenancy-mode", "multi"])
    assert installed.issues == []

    applied = Igniter.Test.apply_igniter!(installed)

    included =
      applied.assigns.test_files
      |> Map.keys()
      |> Enum.reject(&String.starts_with?(&1, "priv/templates/"))
      |> Enum.reduce(applied, &Igniter.include_existing_file(&2, &1))

    assert without_timestamps(IgniterCase.apply_and_reload(installed)) == without_timestamps(included)
  end

  # Each source, and the formatter, records the second it was read
  defp without_timestamps(igniter) do
    rewrite = igniter.rewrite
    sources = Map.new(rewrite.sources, fn {path, source} -> {path, %{source | timestamp: 0}} end)
    %{igniter | rewrite: %{rewrite | sources: sources, dot_formatter: %{rewrite.dot_formatter | timestamp: 0}}}
  end
end

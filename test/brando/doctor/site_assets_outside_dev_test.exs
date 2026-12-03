defmodule Brando.Doctor.SiteAssetsOutsideDevTest do
  use ExUnit.Case, async: true

  alias Brando.Doctor.Checks.SiteAssetsOutsideDev
  alias Brando.Doctor.Result

  defp project(files) do
    root = Path.join(System.tmp_dir!(), "brando_doctor_site_assets_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    for {path, contents} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), contents)
    end

    root
  end

  defp config(line), do: "import Config\n#{line}\nimport_config \"\#{config_env()}.exs\"\n"

  # A ported site: hmr in dev.exs and prod.exs only (brandocms/brando#4111)
  @ported %{
    "config/config.exs" => "import Config\nimport_config \"\#{config_env()}.exs\"\n",
    "config/dev.exs" => "import Config\nconfig :lett, hmr: true\n",
    "config/prod.exs" => "import Config\nconfig :lett, hmr: false\n",
    "config/test.exs" => "import Config\n",
    "config/e2e.exs" => "import Config\nimport_config \"test.exs\"\n"
  }

  test "warns for each environment where hmr is not false, with config.exs's line as the fix" do
    assert %Result{status: :warning, summary: summary, fix: fix} = SiteAssetsOutsideDev.check(project(@ported), :lett)
    assert summary =~ ":test, :e2e"
    assert fix =~ "config :lett, hmr: false"
    assert fix =~ "config/config.exs"
  end

  test "passes with the default mix brando.install writes" do
    files = Map.put(@ported, "config/config.exs", config("config :lett, hmr: false"))
    assert %Result{status: :ok} = SiteAssetsOutsideDev.check(project(files), :lett)
  end

  test "an environment that turns hmr back on is named, and staging is read when it exists" do
    files =
      @ported
      |> Map.put("config/config.exs", config("config :lett, hmr: false"))
      |> Map.put("config/staging.exs", "import Config\nconfig :lett, hmr: true\n")

    assert %Result{status: :warning, summary: summary} = SiteAssetsOutsideDev.check(project(files), :lett)
    assert summary =~ ":staging"
    refute summary =~ ":test"
  end

  test "an environment whose config cannot be read does not hide the others" do
    files = Map.put(@ported, "config/staging.exs", "import Config\nraise \"no STAGING_DATABASE_URL\"\n")

    assert %Result{status: :warning, summary: summary} = SiteAssetsOutsideDev.check(project(files), :lett)
    assert summary =~ ":test, :e2e"
    refute summary =~ ":staging"
  end

  test "is skipped without the environments' files, or when no config can be read" do
    assert %Result{status: :skipped} =
             SiteAssetsOutsideDev.check(project(Map.drop(@ported, ["config/test.exs", "config/e2e.exs"])), :lett)

    mix_env = Map.put(@ported, "config/test.exs", "import Config\nif Mix.env() == :test, do: :ok\n")
    assert %Result{status: :skipped} = SiteAssetsOutsideDev.check(project(mix_env), :lett)
  end
end

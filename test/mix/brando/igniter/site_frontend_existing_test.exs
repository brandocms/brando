defmodule Mix.Brando.Igniter.SiteFrontendExistingTest do
  # mix brando.gen.site --site on an application that has a site or an entry
  # of its own.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); changes the working directory
  use ExUnit.Case, async: false

  import Brando.IgniterCase.SiteFrontend,
    only: [installed: 1, generate: 2, config: 1, config: 2, notice?: 2]

  alias Brando.IgniterCase

  setup_all do
    %{
      multi: installed(["--tenancy-mode", "multi"]),
      none: installed([])
    }
  end

  test "the binary copier writes a site project's favicon from the frontend's template" do
    directory = Path.join(System.tmp_dir!(), "brando-site-favicon-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    contents = Mix.Brando.Install.Templates.contents(:copy, "assets/frontend/public/favicon.ico")
    digest = :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower)

    try do
      File.cd!(directory, fn ->
        Mix.Tasks.Brando.Assets.Copy.run(["assets/sites/acme-travel/public/ico/favicon.ico", digest])
        assert File.read!("assets/sites/acme-travel/public/ico/favicon.ico") == contents

        for target <- ["assets/sites/Acme/public/favicon.ico", "assets/sites/../frontend/public/favicon.ico"],
            do:
              assert_raise(Mix.Error, ~r/Unknown Brando binary asset/, fn ->
                Mix.Tasks.Brando.Assets.Copy.run([target, digest])
              end)
      end)
    after
      File.rm_rf!(directory)
    end
  end

  test "the entry goes to config.exs when the application configures tenancy there", %{multi: multi} do
    brando = config(multi)
    assert brando =~ "tenancy_mode: :multi"

    moved =
      multi
      |> Igniter.update_file(
        "config/brando.exs",
        &Rewrite.Source.update(&1, :content, fn _ -> String.replace(brando, ~r/\s*tenancy_mode: :multi,/, "") end)
      )
      |> Igniter.update_file(
        "config/config.exs",
        &Rewrite.Source.update(&1, :content, fn config -> config <> "\nconfig :brando, tenancy_mode: :multi\n" end)
      )
      |> IgniterCase.apply_and_reload()

    result = generate(moved, ["--site", "acme-travel"])
    assert result.issues == []
    assert config(result, "config/config.exs") =~ ~s(site_frontends: %{"acme-travel" => StudioWeb.Sites.AcmeTravel})
    refute config(result) =~ "site_frontends"
  end

  test "an existing entry for the key is kept, with a notice", %{multi: multi} do
    own =
      multi
      |> Igniter.update_file(
        "config/brando.exs",
        &Rewrite.Source.update(&1, :content, fn config ->
          config <> ~s(\nconfig :brando, site_frontends: %{"acme-travel" => StudioWeb.Sites.Acme}\n)
        end)
      )
      |> IgniterCase.apply_and_reload()

    result = generate(own, ["--site", "acme-travel"])
    assert result.issues == []
    Igniter.Test.assert_unchanged(result, "config/brando.exs")
    assert notice?(result, ~s(already registers StudioWeb.Sites.Acme for "acme-travel"))
    assert notice?(result, ~s(is not the frontend of the site with key "acme-travel"))
    refute notice?(result, ~s(is the frontend of the site with key "acme-travel"))
  end

  test "refuses, saying what to do", %{multi: multi, none: none} do
    no_site = installed(["--tenancy-mode", "multi", "--no-public-site"])

    for {project, options, message} <- [
          {none, ["--site", "acme"], "tenancy is off (tenancy_mode :none)"},
          {no_site, ["--site", "acme"], "Run mix brando.gen.site without --site first"},
          {multi, ["--site", "Acme"], ~s(--site "Acme" is not a site key)},
          {multi, ["--site", "acme_travel"], ~s(--site "acme_travel" is not a site key)},
          {multi, ["--site", "2025"], "Name the module with --module"},
          {multi, ["--site", "acme", "--module", "acme"], ~s(--module "acme" is not a module name)}
        ] do
      result = generate(project, options)
      assert [issue] = result.issues, inspect(options)
      assert issue =~ message
      Igniter.Test.assert_unchanged(result)
    end
  end
end

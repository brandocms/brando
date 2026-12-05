defmodule Mix.Brando.Igniter.InstallPlanTest do
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 0, project: 1, install: 1, install: 2]

  alias Brando.IgniterCase
  alias Mix.Tasks.Brando.Install

  test "plans core installation without replacing Phoenix files, secrets or dependencies" do
    igniter = project() |> install()
    assert igniter.issues == []
    assert igniter.warnings == []
    refute_received {:mix_shell, :prompt, _}

    for path <- ["assets/css/app.css", "test/existing_test.exs", "lib/studio_web/gettext.ex"] do
      Igniter.Test.assert_unchanged(igniter, path)
    end

    assert IgniterCase.source(igniter, "mix.exs") =~ ~s({:brando, path: "../framework"})
    assert IgniterCase.source(igniter, "config/config.exs") =~ "existing-secret"
    assert IgniterCase.source(igniter, "config/config.exs") =~ "existing-lv-salt"
    assert IgniterCase.source(igniter, "config/brando.exs") =~ "tenancy_mode: :none"
    assert IgniterCase.source(igniter, "lib/studio_web/endpoint.ex") =~ "preserve-this-salt"

    # The release's own module definitions, planned after boot
    assert IgniterCase.source(igniter, "config/brando.exs") =~
             ~r/config :brando, Brando.Content.Definitions,\s+release_path: "priv\/modules"\n/

    # Live previews are sandboxed and connect from origin null, to a socket of their own
    assert IgniterCase.source(igniter, "lib/studio_web/endpoint.ex") =~
             ~r{socket\(?\s*"/__livepreview/socket",\s*BrandoAdmin.LivePreviewSocket,\s*websocket: \[check_origin: false\],\s*longpoll: false}

    # Each site's requests are counted first, whatever answers them
    assert IgniterCase.source(igniter, "lib/studio_web/endpoint.ex") =~
             ~r/plug\(?Brando.Plug.Usage\)?\n\s*plug\(?Brando.Plug.SiteAssets\)?\n\s*plug\(?Plug.Static/

    assert IgniterCase.source(igniter, "lib/studio_web.ex") =~ "helpers: true"

    router = IgniterCase.source(igniter, "lib/studio_web/router.ex")
    assert router =~ ~s("/health", HealthController, :show)
    assert router =~ "api_pipeline: :brando_api"
    assert router =~ "StudioAdmin.DashboardLive"

    application = IgniterCase.source(igniter, "lib/studio/application.ex")
    assert application =~ "Studio.Presence"

    # The endpoint stops first, draining its sockets while presence still runs
    [before_endpoint, _] = String.split(application, "StudioWeb.Endpoint", parts: 2)
    assert before_endpoint =~ "Studio.Presence"
    assert before_endpoint =~ ~r/^\s*Brando,?$/m
    assert application =~ "Brando.System.initialize()"
    assert application =~ "case Supervisor.start_link"
    assert application =~ "error ->"

    Igniter.Test.assert_creates(igniter, "lib/studio_admin/gettext.ex")
    Igniter.Test.assert_creates(igniter, "priv/repo/migrations/20260101000250_brando_170_add_authorization_groups.exs")
    assert IgniterCase.source(igniter, "assets/backend/package.json") =~ "file:.yalc/@brandocms/brandojs"
    assert [{"deps.get", []} | _] = igniter.tasks

    assert Enum.all?(igniter.tasks, fn {task, _} ->
             task in ["brando.assets.copy", "brando.install.secrets", "deps.get"]
           end)
  end

  test "existing admin route ownership blocks before planning source changes" do
    for route <- [
          ~s(get "/admin", ExistingController, :index),
          ~s(scope "/admin" do\n get "/reports", ReportsController, :index\nend)
        ] do
      result =
        project(%{
          "lib/studio_web/router.ex" => """
          defmodule StudioWeb.Router do
            use StudioWeb, :router
            #{route}
          end
          """
        })
        |> install(["--yes"])

      assert Enum.any?(result.issues, &String.contains?(&1, "already owns /admin"))
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "existing Phoenix authentication tables require explicit integration" do
    for migration <- ["20200101000000_create_users.exs", "20200101000000_create_users_auth_tables.exs"],
        table <- [:users, :users_tokens],
        operation <- [:create, :create_if_not_exists] do
      result =
        project(%{
          "priv/repo/migrations/#{migration}" => """
          defmodule Studio.Repo.Migrations.ExistingUsers do
            use Ecto.Migration
            def change do
              #{operation} table(#{inspect(table)}) do
                add :email, :string
              end
            end
          end
          """
        })
        |> install(["--yes"])

      assert Enum.any?(result.issues, &String.contains?(&1, "authentication schema"))
      Igniter.Test.assert_unchanged(result)
    end
  end

  test "admin routes precede an existing public catch-all" do
    catchall =
      project(%{
        "lib/studio_web/router.ex" => """
        defmodule StudioWeb.Router do
          use StudioWeb, :router
          get "/*path", StudioWeb.ExistingController, :show
        end
        """
      })

    # The CMS site's own catch-all would compete with it, so the site is left
    # out, as with --no-public-site.
    for args <- [["--yes"], ["--yes", "--no-public-site"]] do
      result = install(catchall, args)
      assert result.issues == []
      refute Igniter.exists?(result, "lib/studio_web/cms/page_controller.ex")
      router = IgniterCase.source(result, "lib/studio_web/router.ex")
      assert [before_catchall, _] = Regex.split(~r/get\(?\s*"\/\*path"/, router)
      assert before_catchall =~ "admin_routes"
    end
  end

  test "direct and composed installation produce equivalent source plans" do
    base = project()
    args = ["--tenancy-mode", "single", "--site-key", "studio", "--yes", "--dry-run"]
    direct = Igniter.Mix.Task.configure_and_run(base, Install, args)
    composed = install(base, args)
    assert direct.issues == []
    assert composed.issues == []

    assert Map.new(direct.rewrite.sources, fn {path, source} -> {path, Rewrite.Source.get(source, :content)} end) ==
             Map.new(composed.rewrite.sources, fn {path, source} -> {path, Rewrite.Source.get(source, :content)} end)
  end

  test "AI's req_llm dependency comes with --ai, also on a rerun; without it the notice says how to add it" do
    plain = project() |> install()
    refute IgniterCase.source(plain, "mix.exs") =~ "req_llm"
    assert Enum.any?(plain.notices, &(&1 =~ ~s|mix brando.install --ai, or add {:req_llm, "~> 1.29"} to deps in mix.exs|))

    ai = project() |> install(["--ai"])
    assert ai.issues == []
    assert IgniterCase.source(ai, "mix.exs") =~ ~s({:req_llm, "~> 1.29"})
    assert Enum.any?(ai.notices, &(&1 =~ "mix.exs has the req_llm dependency"))

    applied = Igniter.Test.apply_igniter!(plain)
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded, ["--ai"])
    assert rerun.issues == []
    assert IgniterCase.source(rerun, "mix.exs") =~ ~s({:req_llm, "~> 1.29"})

    # The notice follows mix.exs, not the flag: a later rerun without --ai keeps it.
    applied = Igniter.Test.apply_igniter!(rerun)
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    again = install(reloaded)
    assert Enum.any?(again.notices, &(&1 =~ "mix.exs has the req_llm dependency"))
    refute Enum.any?(again.notices, &(&1 =~ "which was not added"))
  end

  test "a rerun keeps the site's europa.json5, an earlier template's or edited, and adds the example beside it" do
    example = File.read!("priv/templates/brando.install/assets/frontend/europa.example.json5")
    edited = String.replace(example, "{", "{\n  // the site's own palette", global: false)
    applied = project() |> install() |> Igniter.Test.apply_igniter!()

    for theme <- [example, edited] do
      earlier =
        applied
        |> Igniter.update_file("assets/frontend/europa.json5", &Rewrite.Source.update(&1, :content, theme))
        |> Igniter.rm("assets/frontend/europa.example.json5")
        |> Igniter.Test.apply_igniter!()

      reloaded = Enum.reduce(Map.keys(earlier.assigns.test_files), earlier, &Igniter.include_existing_file(&2, &1))
      rerun = install(reloaded, ["--ai"])
      assert rerun.issues == []
      Igniter.Test.assert_unchanged(rerun, "assets/frontend/europa.json5")
      assert IgniterCase.source(rerun, "assets/frontend/europa.example.json5") == example
    end
  end

  test "an applied install can be rerun with no changes or duplicate initialization" do
    igniter = project() |> install(["--tenancy-mode", "single", "--site-key", "studio"]) |> Igniter.Test.apply_igniter!()
    reloaded = Enum.reduce(Map.keys(igniter.assigns.test_files), igniter, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded)
    assert rerun.issues == []
    Igniter.Test.assert_unchanged(rerun)
    assert IgniterCase.source(rerun, "config/brando.exs") =~ "tenancy_mode: :single"
  end

  test "historical migration timestamps and edits are preserved and new files follow them" do
    name = "brando_170_add_authorization_groups.exs"
    historical = "priv/repo/migrations/20300101000000_#{name}"

    original =
      "# Historical migration customization\ndefmodule Existing.HistoricalMigration do\n use Ecto.Migration\n def change, do: :ok\nend"

    result = project(%{historical => original}) |> install()
    assert result.issues == []
    Igniter.Test.assert_unchanged(result, historical)
    matching = result.rewrite.sources |> Map.keys() |> Enum.filter(&String.ends_with?(&1, name))
    assert matching == [historical]
    versions = result.rewrite.sources |> Map.keys() |> Enum.filter(&String.starts_with?(&1, "priv/repo/migrations/"))
    assert Enum.all?(versions, &(Path.basename(&1) >= "20300101000000"))
  end
end

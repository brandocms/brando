defmodule Mix.Brando.Igniter.InstallPlanTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 0, project: 1, install: 1, install: 2, planned: 0]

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
    Igniter.Test.assert_creates(igniter, "priv/repo/migrations/20260101000418_brando_258_add_module_translations.exs")
    Igniter.Test.assert_creates(igniter, "priv/repo/migrations/20260101000419_brando_259_add_site_lockdowns.exs")

    Igniter.Test.assert_creates(
      igniter,
      "priv/repo/migrations/20260101000420_brando_260_add_undo_to_content_proposal_receipts.exs"
    )

    assert IgniterCase.source(igniter, "assets/backend/package.json") =~ "file:.yalc/@brandocms/brandojs"

    # The secrets are filled in before any task compiles Brando, so the first
    # compile after the install sees the finished configuration.
    secrets = Mix.Tasks.Brando.Install.Secrets.task(~w(.envrc.prod .envrc.staging config/dev.secret.exs))
    assert [{"deps.get", []}, ^secrets | copies] = igniter.tasks
    assert copies != [] and Enum.all?(copies, &match?({"brando.assets.copy", _}, &1))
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
    plain = planned()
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
end

defmodule Brando.Doctor.ChecksTest do
  # Not async: sets Brando.CDN.S3Config, Brando.Mailer, Oban and other keys for the node; creates
  # tenant schemas; writes the shared cache; changes the application environment; sets OS
  # environment variables; changes the Logger configuration
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Ecto.Query, only: [from: 2]

  alias Brando.Deprecated.RenamedModules
  alias Brando.Doctor.Checks
  alias Brando.Doctor.Context
  alias Brando.Doctor.Result
  alias Brando.Factory
  alias Brando.ImageFileFixtures
  alias Brando.Images.Image
  alias Brando.Images.Processing

  @now ~U[2026-10-07 12:00:00Z]

  defp context(opts \\ []), do: Context.new(Keyword.merge([now: @now, locale: "en"], opts))

  defp tmp_dir(name) do
    dir = Path.join(System.tmp_dir!(), "brando_doctor_#{name}_#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  describe "Versions" do
    @requirements %{elixir: "~> 1.18", otp: 27, phoenix: "1.8.18", live_view: "1.2.16"}
    @versions %{brando: "0.55.0", elixir: "1.20.3", otp: "28", phoenix: "1.8.18", live_view: "1.2.16"}

    @git %{
      type: :git,
      url: "https://github.com/brandocms/brando.git",
      commit: "12c2289e98fa058a8168720b802c13b42a2c21b4",
      branch: "main",
      tag: nil,
      ref: nil
    }

    test "supported versions pass" do
      assert %Result{status: :ok, summary: "Brando 0.55.0 · Elixir 1.20.3 · OTP 28"} =
               Checks.Versions.evaluate(@versions, @requirements)
    end

    test "names where Brando came from" do
      result = Checks.Versions.evaluate(Map.put(@versions, :brando_source, @git), @requirements)
      assert result.summary == "Brando 0.55.0 (git 12c2289, branch main) · Elixir 1.20.3 · OTP 28"

      assert "commit 12c2289e98fa058a8168720b802c13b42a2c21b4 from https://github.com/brandocms/brando.git" in result.items

      hex = Checks.Versions.evaluate(Map.put(@versions, :brando_source, %{type: :hex, version: "0.55.0"}), @requirements)
      assert hex.summary =~ "Brando 0.55.0 (Hex)"
    end

    test "notes a branch that has moved past the locked commit, without warning" do
      versions = Map.put(@versions, :brando_source, @git)

      result = Checks.Versions.evaluate(versions, @requirements, "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678")
      assert result.status == :ok
      assert result.summary =~ "Brando 0.55.0 (git 12c2289, branch main; main is now at a1b2c3d)"
      assert Enum.any?(result.items, &(&1 =~ "mix deps.update brando"))

      unmoved = Checks.Versions.evaluate(versions, @requirements, @git.commit)
      refute unmoved.summary =~ "now at"
    end

    test "an unsupported version is an error that names it" do
      result = Checks.Versions.evaluate(%{@versions | otp: "26", phoenix: "1.8.10"}, @requirements)
      assert result.status == :error
      assert result.summary =~ "OTP 26, needs >= 27"
      assert result.summary =~ "Phoenix 1.8.10, needs 1.8.18"
    end

    test "the requirements come from Brando's mix.exs" do
      assert %{elixir: "~> " <> _, phoenix: phoenix, live_view: live_view} = Checks.Versions.requirements()
      assert phoenix && live_view
      assert %Result{status: :ok, summary: summary} = Checks.Versions.run(context())
      assert summary =~ "Brando #{Brando.version()} (this checkout)"
    end
  end

  describe "Migrations" do
    @empty %{public: [], tenants: [], drift: [], ran_drift: [], missing: [], ran: 12}

    test "up to date" do
      assert %Result{status: :ok, summary: "up to date", items: ["12 run"]} = Checks.Migrations.evaluate(@empty)
      assert %Result{status: :ok} = Checks.Migrations.run(context())
    end

    # A page that shows this waited for a migration, with a connection of the site's
    test "doesn't wait for migrations that are running, nor hold them up" do
      held = "SELECT count(*) FROM pg_locks WHERE pid = pg_backend_pid() AND mode = 'ShareUpdateExclusiveLock'"
      assert %{rows: [[0]]} = Brando.Repo.repo().query!(held)
      Checks.Migrations.run(context())
      assert %{rows: [[0]]} = Brando.Repo.repo().query!(held)
    end

    test "pending migrations are an error, with the command for each kind" do
      public = Checks.Migrations.evaluate(%{@empty | public: [{20_260_101_000_000, "add_things"}]})
      assert public.status == :error
      assert public.summary == "1 migration not run"
      assert public.fix == "run mix brando.migrate"
      assert public.items == ["20260101000000_add_things"]

      tenants = Checks.Migrations.evaluate(%{@empty | tenants: [{"acme/live", [{1, "a"}, {2, "b"}]}]})
      assert tenants.summary == "2 migrations not run"
      assert tenants.fix == "run mix brando.migrate --tenants"
      assert "[acme/live] 1_a" in tenants.items
    end

    test "pending copies that differ from Brando's templates are a warning" do
      result =
        Checks.Migrations.evaluate(%{
          @empty
          | drift: [{:outdated, "priv/repo/migrations/1_brando_02_x.exs", "t/brando_02_x.exs"}]
        })

      assert result.status == :warning
      assert result.fix =~ "mix brando.migrations.check --update"
      assert result.items == ["1_brando_02_x.exs differs from brando_02_x.exs"]
    end

    test "copies that have run and differ from Brando's templates are a warning that names the refresh" do
      ran_drift = [
        {:outdated, "priv/repo/migrations/1_brando_02_x.exs", "t/brando_02_x.exs"},
        {:outdated, "priv/repo/migrations/2_brando_03_y.exs", "t/brando_03_y.exs"}
      ]

      result = Checks.Migrations.evaluate(%{@empty | ran_drift: ran_drift})
      assert result.status == :warning
      assert result.fix =~ "mix brando.gen.migrations --refresh"
      assert length(result.items) == 2

      # A pending copy that differs keeps its own result, and lists the copies that have run beside it
      pending_drift = [{:outdated, "priv/repo/migrations/3_brando_04_z.exs", "t/brando_04_z.exs"}]
      both = Checks.Migrations.evaluate(%{@empty | drift: pending_drift, ran_drift: ran_drift})
      assert both.status == :warning
      assert both.fix =~ "mix brando.migrations.check --update"
      assert length(both.items) == 3

      pending = Checks.Migrations.evaluate(%{@empty | public: [{3, "brando_04_z"}], ran_drift: ran_drift})
      assert pending.status == :error
      assert pending.fix == "run mix brando.migrate"
      assert length(pending.items) == 3
    end

    test "lists Brando migrations a project that copies them has not copied" do
      templates = tmp_dir("templates")
      migrations = tmp_dir("migrations")
      for name <- ~w(brando_01_a.exs brando_02_b.exs brando_03_c.exs), do: File.write!(Path.join(templates, name), "")

      # A project without copies is built some other way: nothing to report
      assert Checks.Migrations.missing_templates(migrations, templates) == []

      File.write!(Path.join(migrations, "20200101000000_brando_01_a.exs"), "")
      # Renumbered since: matched by what follows the number
      File.write!(Path.join(migrations, "20200101000001_brando_09_b.exs"), "")
      assert Checks.Migrations.missing_templates(migrations, templates) == ["brando_03_c.exs"]

      result = Checks.Migrations.evaluate(%{@empty | missing: ["brando_03_c.exs"]})
      assert result.status == :warning
      assert result.fix =~ "mix brando.gen.migrations"
    end

    test "a gap in Brando's numbering is not a missing migration" do
      # 206 and 208 were reserved and never used
      migrations = tmp_dir("migrations")

      for {_format, "../brando.upgrade/migrations/" <> _, target} <- Mix.Brando.Install.Templates.manifest(),
          do: File.write!(Path.join(migrations, Path.basename(target)), "")

      copied = migrations |> File.ls!() |> Enum.map(&String.replace(&1, ~r/^\d+_/, ""))
      refute Enum.any?(copied, &String.starts_with?(&1, ["brando_206_", "brando_208_"]))
      assert Enum.any?(copied, &String.starts_with?(&1, "brando_207_"))
      assert Checks.Migrations.missing_templates(migrations) == []
    end
  end

  describe "Oban" do
    @queues for name <- ~w(default content_events webhooks search_index notifications),
                do: %{queue: name, limit: 1, paused: false, live: false}

    test "configured queues and no stuck or discarded jobs" do
      assert %Result{status: :ok, summary: "5 queues, 0 stuck"} =
               Checks.Oban.evaluate(%{testing: nil, queues: @queues, stuck: [], discarded: []})
    end

    test "warns when the queues for content events, webhooks and search are missing" do
      queues = Enum.reject(@queues, &(&1.queue == "webhooks"))
      result = Checks.Oban.evaluate(%{testing: nil, queues: queues, stuck: [], discarded: []})
      assert result.status == :warning
      assert result.summary == "4 queues, 0 stuck · no webhooks queue"
      assert result.fix =~ "webhooks: [limit: …]"

      queues = [%{queue: "default", limit: 1, paused: false, live: false}]
      result = Checks.Oban.evaluate(%{testing: nil, queues: queues, stuck: [], discarded: []})
      assert result.summary =~ "no content_events, webhooks, search_index, notifications queue"

      # Not when jobs run inline
      assert %Result{status: :ok} = Checks.Oban.evaluate(%{testing: :inline, queues: queues, stuck: [], discarded: []})
    end

    test "warns when the crontab has no scheduled publishing sweep" do
      result = Checks.Oban.evaluate(%{testing: nil, queues: @queues, stuck: [], discarded: [], sweep: false})
      assert result.status == :warning
      assert result.summary =~ "no scheduled publishing sweep"
      assert result.fix =~ "Brando.Worker.ScheduledPublishingSweep"

      assert %Result{status: :ok} =
               Checks.Oban.evaluate(%{testing: nil, queues: @queues, stuck: [], discarded: [], sweep: true})
    end

    test "warns when each site's usage is not measured, with several sites" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          result = Checks.Oban.evaluate(%{testing: nil, queues: @queues, stuck: [], discarded: [], site_usage: false})
          assert result.status == :warning
          assert result.fix =~ ~s({"45 5 * * *", Brando.Worker.SiteUsage, args: %{"all" => true}})
          assert result.fix =~ "site_usage: [limit: 1]"
        end)

      refute log =~ "missing Gettext bindings"

      assert %Result{status: :ok} =
               Checks.Oban.evaluate(%{testing: nil, queues: @queues, stuck: [], discarded: [], site_usage: true})
    end

    test "site usage is measured with its cron entry and its queue" do
      crontab = [crontab: [{"45 5 * * *", Brando.Worker.SiteUsage, args: %{"all" => true}}]]

      assert Checks.Oban.site_usage_scheduled?(queues: [site_usage: [limit: 1]], cron: crontab)
      refute Checks.Oban.site_usage_scheduled?(queues: [default: 1], cron: crontab)
      refute Checks.Oban.site_usage_scheduled?(queues: [site_usage: 1], cron: [crontab: []])
      refute Checks.Oban.site_usage_scheduled?(queues: false, cron: false)
    end

    test "its job queries are not logged" do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log = ExUnit.CaptureLog.capture_log([level: :debug], fn -> Checks.Oban.run(context()) end)
      refute log =~ "oban_jobs"
    end

    test "finds the sweep in Brando's default crontab, or the cron plugin's" do
      assert Checks.Oban.sweep_scheduled?(cron: [crontab: [{"*/10 * * * *", Brando.Worker.ScheduledPublishingSweep}]])

      assert Checks.Oban.sweep_scheduled?(
               plugins: [{Oban.Plugins.Cron, crontab: [{"*/10 * * * *", Brando.Worker.ScheduledPublishingSweep}]}]
             )

      refute Checks.Oban.sweep_scheduled?(cron: [crontab: [{"0 2 * * *", Brando.Worker.SitemapGenerator}]])
      refute Checks.Oban.sweep_scheduled?(plugins: false)
      refute Checks.Oban.sweep_scheduled?(cron: false)
    end

    # The cron service does not run there, so it schedules nothing
    # (brandocms/brando#4047)
    test "finds no sweep where Oban runs no cron, and finds it in top-level crontab:" do
      sweep = [{"*/10 * * * *", Brando.Worker.ScheduledPublishingSweep}]

      assert Checks.Oban.sweep_scheduled?(crontab: sweep)

      for off <- [[plugins: false], [testing: :inline], [testing: :manual]] do
        refute Checks.Oban.sweep_scheduled?(Keyword.merge([cron: [crontab: sweep]], off)), inspect(off)

        refute Checks.Oban.sweep_scheduled?(Keyword.merge([plugins: [{Oban.Plugins.Cron, crontab: sweep}]], off)),
               inspect(off)
      end
    end

    # The context reads what the supervisor hands Oban: an application's
    # configuration laid over Brando's default
    test "judges the configuration Oban gets" do
      oban = Application.get_env(:brando, Oban)
      on_exit(fn -> Application.put_env(:brando, Oban, oban) end)
      Application.put_env(:brando, Oban, repo: Brando.Repo.repo(), queues: [mailers: 5])

      context = context()
      assert context.oban[:queues][:webhooks] == [limit: 5]
      assert Checks.Oban.sweep_scheduled?(context.oban)
    end

    test "queues read from the running Oban, with a paused one" do
      queues = [
        %{queue: "default", limit: 1, paused: false, live: true},
        %{queue: "content_events", limit: 1, paused: false, live: true},
        %{queue: "webhooks", limit: 5, paused: false, live: true},
        %{queue: "search_index", limit: 2, paused: false, live: true},
        %{queue: "notifications", limit: 2, paused: false, live: true},
        %{queue: "mail", limit: 2, paused: true, live: true}
      ]

      result = Checks.Oban.evaluate(%{testing: nil, queues: queues, stuck: [], discarded: []})
      assert result.status == :warning
      assert result.summary == "5 running, 0 stuck · 1 paused"
    end

    test "no queues is an error, unless jobs run inline" do
      assert %Result{status: :error} = Checks.Oban.evaluate(%{testing: nil, queues: [], stuck: [], discarded: []})
      assert %Result{status: :ok} = Checks.Oban.evaluate(%{testing: :inline, queues: [], stuck: [], discarded: []})
    end

    test "finds jobs stuck for an hour and jobs discarded in the last day" do
      repo = Brando.Repo.repo()
      long_ago = usec(DateTime.add(@now, -2 * 3600, :second))

      insert = fn attrs ->
        repo.insert!(struct(Oban.Job, Map.merge(%{worker: "MyApp.Worker", queue: "default", args: %{}}, attrs)))
      end

      stuck = insert.(%{state: "available", scheduled_at: long_ago})
      insert.(%{state: "available", scheduled_at: usec(@now)})

      discarded =
        insert.(%{state: "discarded", discarded_at: long_ago, errors: [%{"error" => "** (RuntimeError) nope\nstack"}]})

      insert.(%{state: "discarded", discarded_at: usec(DateTime.add(@now, -3 * 86_400, :second))})

      result =
        Checks.Oban.run(
          context(
            oban: [
              queues: [default: 1, content_events: 1, webhooks: 5, search_index: 2, notifications: 2],
              cron: [crontab: [{"*/10 * * * *", Brando.Worker.ScheduledPublishingSweep}]]
            ]
          )
        )

      assert result.status == :warning
      assert result.summary == "5 queues, 1 stuck, 1 discarded in 24 h"
      assert Enum.any?(result.items, &(&1 =~ "##{stuck.id} MyApp.Worker (available"))

      assert Enum.any?(
               result.items,
               &(&1 =~ ~r/##{discarded.id} MyApp.Worker \(discarded.*\): \*\* \(RuntimeError\) nope$/)
             )
    end
  end

  defp usec(datetime), do: %{datetime | microsecond: {0, 6}}

  describe "Configuration" do
    test "the test application's settings are in place" do
      put_test_env(Brando.Mailer, from: {"Brando", "noreply@brandocms.com"})
      assert %Result{status: :ok, items: items} = Checks.Configuration.run(context())
      assert Enum.any?(items, &(&1 =~ "Mailer: "))
    end

    test "no mailer is a warning, with the task that creates one" do
      put_test_env(:mailer, nil)
      assert {:warning, "Mailer: not set", "no mailer", _fix} = Checks.Configuration.mailer()
      assert %Result{status: :warning, summary: "no mailer", fix: fix} = Checks.Configuration.run(context())
      assert fix =~ "run `mix brando.gen.mail`, then set `config :brando, Brando.Mailer, from: …`"
      assert fix =~ "production adapter in runtime.exs"
      refute fix =~ "see the guides"
    end

    test "a placeholder sender is an error: Brando sends nothing from it in production" do
      put_test_env(Brando.Mailer, from: {"Lett", "noreply@example.com"})

      assert {:error, "Mailer: " <> item, "placeholder sender address", fix} = Checks.Configuration.mailer()
      assert item =~ "placeholder sender Lett <noreply@example.com>"
      assert fix =~ "an address your mail provider sends for"
    end

    test "checks the sender each site sends from" do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, "acme")

      # A valid general sender, but the site's own is a placeholder.
      put_test_env(Brando.Mailer,
        from: {"Brando", "noreply@brandocms.com"},
        sites: %{"acme" => [from: {"Acme", "noreply@example.com"}]}
      )

      assert {:error, item, "placeholder sender address", _fix} = Checks.Configuration.mailer()
      assert item =~ "placeholder sender Acme <noreply@example.com> for site acme"

      # A placeholder general sender, though the site sends from its own: a
      # password reset from the login page is sent outside any site.
      put_test_env(Brando.Mailer,
        from: {"Brando", "noreply@example.com"},
        sites: %{"acme" => [from: {"Acme", "post@acme.no"}]}
      )

      assert {:error, item, "placeholder sender address", _fix} = Checks.Configuration.mailer()
      assert item =~ "placeholder sender Brando <noreply@example.com>"
      refute item =~ "for site"

      put_test_env(Brando.Mailer,
        from: {"Brando", "post@brando.no"},
        sites: %{"acme" => [from: {"Acme", "post@acme.no"}]}
      )

      assert {:ok, _item, nil} = Checks.Configuration.mailer()
    end

    test "a placeholder sender is reported over a missing one" do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, "acme")

      # No general sender, and the site's own is a placeholder.
      put_test_env(Brando.Mailer, sites: %{"acme" => [from: {"Acme", "noreply@example.com"}]})

      assert {:error, item, "placeholder sender address", _fix} = Checks.Configuration.mailer()
      assert item =~ "for site acme"
    end

    test "a development adapter in production is a warning" do
      put_test_env(Brando.Mailer, from: {"Brando", "noreply@brandocms.com"})
      put_test_env(:env, :prod)

      assert {:warning, _item, "no production mail adapter", fix} = Checks.Configuration.mailer()
      assert fix =~ "config/runtime.exs"
    end

    test "an enabled CDN without a bucket or credentials is an error" do
      images = Brando.config(Brando.Images)
      put_test_env(Brando.Images, Keyword.put(images, :cdn, %Brando.CDN.Config{enabled: true, s3: :default}))
      put_test_env(Brando.CDN.S3Config, nil)

      assert {:error, item, "Images CDN incomplete"} = Checks.Configuration.cdn(Brando.Images)
      assert item == "Images CDN: missing bucket, media_url, Brando.CDN.S3Config"
      assert %Result{status: :error} = Checks.Configuration.run(context())
    end

    test "a configured Assistant needs its key" do
      put_test_env(Brando.AI.Agent, model: "anthropic:claude-opus-5-5")
      put_test_env(Brando.AI, providers: [anthropic: [api_key: nil]])
      System.delete_env("ANTHROPIC_API_KEY")

      assert {:warning, _item, "no API key for the Assistant"} = Checks.Configuration.assistant()
    end

    test "with several sites, a deploy target without {site_key} is a warning" do
      put_test_env(Brando.Mailer, from: {"Brando", "noreply@brandocms.com"})
      put_test_env(:tenancy_mode, :multi)

      put_test_env(Brando.Sites.DeployConfig,
        rsync_targets: ["deploy@static.example.com:/srv/sites/{site_key}"],
        s3_targets: ["s3://acme-www", "s3://{site_key}-www"]
      )

      assert [{:warning, item, "deploy targets shared by every site", fix}] = Checks.Configuration.deploy_targets()
      assert item == "Deploy targets: every site may use s3_targets s3://acme-www"
      assert fix =~ ~s(`s3_targets: %{"acme" => ["s3://acme-www"]}`)
      assert %Result{status: :warning, summary: summary} = Checks.Configuration.run(context())
      assert summary =~ "deploy targets shared by every site"

      put_test_env(Brando.Sites.DeployConfig,
        rsync_targets: ["deploy@static.example.com:/srv/sites/{site_key}"],
        s3_targets: %{"acme" => ["s3://acme-www"], "beta" => ["s3://beta-www"]}
      )

      assert [{:ok, _item, nil}] = Checks.Configuration.deploy_targets()
    end

    test "a site administrator sees that some deploy targets are every site's, not which" do
      put_test_env(:tenancy_mode, :multi)
      put_test_env(Brando.Sites.DeployConfig, rsync_targets: ["deploy@static.example.com:/srv/sites/"])

      assert [{:warning, item, "deploy targets shared by every site", _fix}] = Checks.Configuration.deploy_targets()
      assert item == "Deploy targets: every site may use rsync_targets deploy@static.example.com:/srv/sites/"

      assert [{:warning, item, "deploy targets shared by every site", _fix}] =
               Checks.Configuration.deploy_targets(false)

      assert item == "Deploy targets: 1 entry every site may use; a superuser can see which"
      refute item =~ "static.example.com"
    end

    test "with several sites, a list entry that tells sites apart only by the rsync user is named once" do
      put_test_env(:tenancy_mode, :multi)
      put_test_env(Brando.Sites.DeployConfig, rsync_targets: ["{site_key}@static.example.com:/www"])

      for key <- ~w(doctor-acme doctor-beta doctor-gamma doctor-delta) do
        {:ok, _site} =
          Brando.Tenant.Registry.create_site(%{
            name: key,
            key: key,
            languages: ["en"],
            default_language: "en",
            delivery_mode: :static
          })
      end

      assert [{:warning, item, "deploy targets told apart only by account", fix}] =
               Checks.Configuration.deploy_targets()

      assert item ==
               "Deploy targets: rsync_targets {site_key}@static.example.com:/www gives every site the same path under its own account. That is safe only if each account is confined to its own directory (chroot)."

      assert fix =~ "chroot"

      assert [{:warning, item, "deploy targets told apart only by account", _fix}] =
               Checks.Configuration.deploy_targets(false)

      assert item ==
               "Deploy targets: 1 entry gives every site the same path under its own account; a superuser can see which. That is safe only if each account is confined to its own directory (chroot)."
    end

    test "a site administrator sees that another site's sender has a problem, not which site" do
      put_test_env(:tenancy_mode, :multi)

      put_test_env(Brando.Mailer,
        from: {"Brando", "noreply@brandocms.com"},
        sites: %{"beta" => [from: {"Beta", "noreply@example.com"}]}
      )

      assert {:error, item, "placeholder sender address", _fix} = Checks.Configuration.mailer()
      assert item =~ "for site beta"

      assert {:error, item, "placeholder sender address", _fix} = Checks.Configuration.mailer(false)
      assert item =~ "a site's sender is a placeholder; a superuser can see which"
      refute item =~ "beta"
      refute item =~ "example.com"

      put_test_env(Brando.Mailer, from: nil, sites: %{"beta" => []})
      assert {:warning, item, "no sender address", _fix} = Checks.Configuration.mailer(false)
      # The general sender is no site's
      refute item =~ "superuser"
    end

    test "with several sites, map entries of two sites that reach one destination are a warning" do
      put_test_env(:tenancy_mode, :multi)

      put_test_env(Brando.Sites.DeployConfig,
        s3_targets: %{"acme" => ["s3://shared-bucket/"], "beta" => ["s3://shared-bucket/beta"]}
      )

      assert [{:warning, item, "deploy targets shared between sites", _fix}] = Checks.Configuration.deploy_targets()
      assert item =~ "s3_targets s3://shared-bucket/ for acme and s3_targets s3://shared-bucket/beta for beta"

      # The admin shows a site administrator that some do, not which
      assert [{:warning, item, "deploy targets shared between sites", _fix}] =
               Checks.Configuration.deploy_targets(false)

      assert item == "Deploy targets: 1 pair of sites' entries reaches the same destination; a superuser can see which"
    end

    test "the terminal's context shows everything, the admin's only what its viewer may see" do
      assert Brando.Doctor.Context.new(mode: :mix).superuser?
      refute Brando.Doctor.Context.new(mode: :admin).superuser?
      assert Brando.Doctor.Context.new(mode: :admin, superuser?: true).superuser?
    end

    test "with several sites, sites' own allowed targets that reach one destination are a warning" do
      put_test_env(:tenancy_mode, :multi)
      put_test_env(Brando.Sites.DeployConfig, s3_targets: %{"doctor-beta" => ["s3://shared-bucket/beta"]})

      sites =
        for key <- ["doctor-acme", "doctor-beta"] do
          {:ok, site} =
            Brando.Tenant.Registry.create_site(%{
              name: key,
              key: key,
              languages: ["en"],
              default_language: "en",
              delivery_mode: :static
            })

          site
        end

      assert [{:ok, _item, nil}] = Checks.Configuration.deploy_targets()

      {:ok, _acme} =
        Brando.Tenant.Registry.update_site_deploy_targets(
          hd(sites),
          %{allowed_s3_targets: ["s3://shared-bucket/"]},
          :system
        )

      assert [{:warning, item, "deploy targets shared between sites", fix}] = Checks.Configuration.deploy_targets()
      # Each entry says where it is set, so the fix is made in the right place
      assert item =~
               "s3://shared-bucket/ in doctor-acme's allowed deploy targets under Sites and s3_targets s3://shared-bucket/beta for doctor-beta"

      assert fix =~ "under Sites"
    end

    test "a deploy target setting no target can pass is a warning" do
      put_test_env(Brando.Sites.DeployConfig, s3_targets: %{acme: ["s3://acme-www"]})

      for mode <- [:single, :multi] do
        put_test_env(:tenancy_mode, mode)

        assert [
                 {:warning, "Deploy targets: s3_targets have entries no target can pass",
                  "deploy target entries that allow nothing", _fix}
               ] = Checks.Configuration.deploy_targets()
      end

      # A struct is no map of sites, and the rest of the check still runs
      put_test_env(Brando.Sites.DeployConfig, s3_targets: MapSet.new(["s3://acme-www"]))
      assert [{:warning, _item, "deploy target entries that allow nothing", _fix}] = Checks.Configuration.deploy_targets()
      assert %Result{items: items} = Checks.Configuration.run(context())
      assert Enum.any?(items, &(&1 =~ "Mailer"))
    end

    test "with one site, a deploy target without {site_key} is fine" do
      put_test_env(Brando.Sites.DeployConfig, s3_targets: ["s3://acme-www"])

      for mode <- [:none, :single] do
        put_test_env(:tenancy_mode, mode)
        assert [{:ok, _item, nil}] = Checks.Configuration.deploy_targets()
      end
    end

    test "findings combine into one summary at the worst status" do
      result =
        Checks.Configuration.evaluate([
          {:ok, "Endpoint URL: https://example.com", nil},
          {:warning, "Mailer: not set", "no mailer"},
          {:error, "Images CDN: missing bucket", "Images CDN incomplete"}
        ])

      assert result.status == :error
      assert result.summary == "no mailer, Images CDN incomplete"
      assert result.fix == "see the guides for email, CDN delivery and the content assistant"

      result =
        Checks.Configuration.evaluate([
          {:warning, "Mailer: not set", "no mailer", "run `mix brando.gen.mail`"},
          {:error, "Images CDN: missing bucket", "Images CDN incomplete"}
        ])

      assert result.fix == "run `mix brando.gen.mail`; see the guides for email, CDN delivery and the content assistant"
    end
  end

  describe "AdminAssets" do
    defp backend(package, files \\ %{}, lockfile \\ "pnpm-lock.yaml") do
      root = tmp_dir("assets")
      backend = Path.join(root, "assets/backend")
      File.mkdir_p!(backend)
      File.write!(Path.join(backend, "package.json"), Jason.encode!(package))
      File.write!(Path.join(backend, lockfile), "")

      for {path, json} <- files do
        File.mkdir_p!(Path.dirname(Path.join(backend, path)))
        File.write!(Path.join(backend, path), Jason.encode!(json))
      end

      root
    end

    @yalc %{"dependencies" => %{"@brandocms/brandojs" => "file:.yalc/@brandocms/brandojs"}}

    test "the .yalc copy matches Brando's version" do
      root = backend(@yalc, %{".yalc/@brandocms/brandojs/package.json" => %{"version" => Brando.version()}})
      assert %Result{status: :ok, summary: ".yalc brandojs " <> _} = Checks.AdminAssets.run(context(root: root))
    end

    test "an older .yalc publish is a warning, with the fix" do
      root = backend(@yalc, %{".yalc/@brandocms/brandojs/package.json" => %{"version" => "0.55.0-beta.0"}})
      dir = Path.join(root, "assets/backend")

      result = Checks.AdminAssets.evaluate(dir, "0.55.0-dev")
      assert result.status == :warning
      assert result.summary =~ "0.55.0-beta.0"
      assert result.fix =~ "0.55.0-dev"
    end

    test "an npm version reads node_modules, not a .yalc copy left from a local setup" do
      root =
        backend(%{"dependencies" => %{"@brandocms/brandojs" => "0.55.0"}}, %{
          ".yalc/@brandocms/brandojs/package.json" => %{"version" => "0.54.0"},
          "node_modules/@brandocms/brandojs/package.json" => %{"version" => "0.55.0"}
        })

      result = Checks.AdminAssets.evaluate(Path.join(root, "assets/backend"), "0.55.0")
      assert result.status == :ok
      assert result.summary == "brandojs 0.55.0"
    end

    test "an npm install of another version is a warning, fixed by switching to npm at Brando's version" do
      root =
        backend(%{"dependencies" => %{"@brandocms/brandojs" => "0.55.0-beta.0"}}, %{
          "node_modules/@brandocms/brandojs/package.json" => %{"version" => "0.55.0-beta.0"}
        })

      result = Checks.AdminAssets.evaluate(Path.join(root, "assets/backend"), "0.55.0")
      assert result.status == :warning
      assert result.fix == "expected 0.55.0, run mix brando.assets.setup --npm --backend-only"
    end

    test "an npm install with a development Brando, which has no npm release, is fixed with a local copy" do
      root =
        backend(%{"dependencies" => %{"@brandocms/brandojs" => "0.55.0"}}, %{
          "node_modules/@brandocms/brandojs/package.json" => %{"version" => "0.55.0"}
        })

      result = Checks.AdminAssets.evaluate(Path.join(root, "assets/backend"), "0.56.0-dev")
      assert result.status == :warning

      assert result.fix ==
               "expected 0.56.0-dev, a development version without an npm release: run mix brando.assets.setup --local --backend-only"
    end

    test "an npm version that is not installed yet" do
      root = backend(%{"dependencies" => %{"@brandocms/brandojs" => "0.55.0"}}, %{})
      assert %Result{status: :error} = Checks.AdminAssets.evaluate(Path.join(root, "assets/backend"), "0.55.0")
    end

    test "a backend that is not a pnpm project yet is upgraded first" do
      root = backend(@yalc, %{".yalc/@brandocms/brandojs/package.json" => %{"version" => "0.52.0"}}, "yarn.lock")
      result = Checks.AdminAssets.evaluate(Path.join(root, "assets/backend"), "0.55.0")

      assert result.status == :warning
      assert result.summary == ".yalc brandojs 0.52.0"
      assert result.fix =~ "mix brando.gen.backend --upgrade, then mix brando.assets.setup --backend-only"

      pnpm = Map.put(@yalc, "packageManager", "pnpm@10.32.1")
      root = backend(pnpm, %{".yalc/@brandocms/brandojs/package.json" => %{"version" => "0.52.0"}}, "yarn.lock")
      refute Checks.AdminAssets.evaluate(Path.join(root, "assets/backend"), "0.55.0").fix =~ "gen.backend"
    end

    test "a checkout linked by path" do
      root = tmp_dir("linked")
      File.mkdir_p!(Path.join(root, "brandojs"))
      File.write!(Path.join(root, "brandojs/package.json"), Jason.encode!(%{"version" => "0.55.0"}))
      backend = Path.join(root, "assets/backend")
      File.mkdir_p!(backend)

      File.write!(
        Path.join(backend, "package.json"),
        Jason.encode!(%{"dependencies" => %{"@brandocms/brandojs" => "link:../../brandojs"}})
      )

      assert %Result{status: :ok, summary: "linked to ../../brandojs, brandojs 0.55.0"} =
               Checks.AdminAssets.evaluate(backend, "0.55.0")

      assert %Result{status: :warning} = Checks.AdminAssets.evaluate(backend, "0.56.0")
    end

    test "not installed is an error, and no backend is skipped" do
      root = backend(%{"dependencies" => %{"@brandocms/brandojs" => "0.55.0"}})
      assert %Result{status: :error, summary: "brandojs not installed"} = Checks.AdminAssets.run(context(root: root))
      assert %Result{status: :skipped} = Checks.AdminAssets.run(context(root: tmp_dir("empty")))
    end

    test "reads the source tree" do
      assert Checks.AdminAssets.needs_source?()
    end
  end

  describe "AdminCss" do
    @pins Brando.EuropaCSS.pins()

    defp europa_backend(dev_dependencies, installed \\ @pins) do
      files = Map.new(installed, fn {name, version} -> {"node_modules/#{name}/package.json", %{"version" => version}} end)
      root = backend(%{"devDependencies" => dev_dependencies}, files)
      Path.join(root, "assets/backend")
    end

    test "the template's packages, installed, pass" do
      result = Checks.AdminCss.evaluate(europa_backend(@pins))
      assert result.status == :ok
      assert result.summary == "EuropaCSS #{@pins["@brandocms/europacss-cli"]}"
    end

    test "the legacy PostCSS plugin is a warning with the upgrade as the fix" do
      result = Checks.AdminCss.evaluate(europa_backend(%{"@brandocms/europacss" => "^0.13.1"}, %{}))

      assert result.status == :warning
      assert result.summary == "builds with the legacy @brandocms/europacss ^0.13.1"
      assert "@brandocms/vite-plugin-europacss is not a dependency" in result.items
      assert result.fix == "run mix brando.gen.backend --upgrade, then mix brando.assets.setup --backend-only"
    end

    test "a Yalc copy of the Vite plugin, or another version, is a warning" do
      yalc = Map.put(@pins, "@brandocms/vite-plugin-europacss", "file:.yalc/@brandocms/vite-plugin-europacss")
      result = Checks.AdminCss.evaluate(europa_backend(yalc))

      assert result.summary ==
               "@brandocms/vite-plugin-europacss from file:.yalc/@brandocms/vite-plugin-europacss, not npm"

      older = Map.put(@pins, "@brandocms/europacss-cli", "0.0.1")
      result = Checks.AdminCss.evaluate(europa_backend(older))
      assert result.status == :warning
      assert result.summary == "@brandocms/europacss-cli 0.0.1, Brando's is #{@pins["@brandocms/europacss-cli"]}"
    end

    test "packages missing from node_modules, or at an older install, need pnpm install" do
      result = Checks.AdminCss.evaluate(europa_backend(@pins, %{}))
      assert result.status == :warning
      assert result.summary == "@brandocms/vite-plugin-europacss not installed"
      assert result.fix == "run pnpm install in assets/backend"

      stale = Map.put(@pins, "@brandocms/europacss-cli", "0.0.1")
      result = Checks.AdminCss.evaluate(europa_backend(@pins, stale))

      assert result.summary ==
               "@brandocms/europacss-cli 0.0.1 installed, package.json has #{@pins["@brandocms/europacss-cli"]}"
    end

    test "without a backend there is nothing to check" do
      assert %Result{status: :skipped} = Checks.AdminCss.run(context(root: tmp_dir("no_backend")))
    end
  end

  describe "ImageConfigs" do
    test "images made with an older config are a warning per config" do
      for target <-
            Brando.Repo.all(from i in Image, where: not is_nil(i.config_target), distinct: true, select: i.config_target) do
        Brando.Repo.update_all(from(i in Image, where: i.config_target == ^target),
          set: [config_fingerprint: Processing.current_fingerprint(target)]
        )
      end

      assert %Result{status: :ok} = Checks.ImageConfigs.run(context())

      Factory.insert(:image, config_fingerprint: "0123456789ab")
      Factory.insert(:image, config_fingerprint: nil, path: "image/2.jpg")
      ImageFileFixtures.write_image("image/2.jpg", {300, 292})

      result = Checks.ImageConfigs.run(context())
      assert result.status == :warning

      # Factory images have five sizes where the config has six.
      assert result.summary ==
               "1 config changed since its images were made (1 image); 1 image was made before Brando recorded its settings: it differs from its config (recreate it); of those: 1 in sizes"

      assert result.items == ["default: 1 image", "default: 1 image without recorded settings"]
      # The link only scrolls to Utilities → Image sizes, so it says so
      # rather than naming the button there that recreates them.
      assert result.link == {"#utils-image-sizes", "Go to image sizes"}

      assert result.fix ==
               "Utilities → Recreate changed images recreates the images that differ; mix brando.images.adopt --dry-run --verbose lists why each one differs"
    end
  end

  describe "ImageConfigs, images made before configs were recorded" do
    setup do
      Brando.Repo.update_all(from(i in Image, where: not is_nil(i.config_target)),
        set: [config_fingerprint: "0123456789ab"]
      )

      for target <- Brando.Repo.all(from i in Image, distinct: true, select: i.config_target), target do
        Brando.Repo.update_all(from(i in Image, where: i.config_target == ^target),
          set: [config_fingerprint: Processing.current_fingerprint(target)]
        )
      end

      :ok
    end

    test "all of them match: adopt them" do
      for n <- 1..3, do: ImageFileFixtures.unrecorded_image("doctor-match-#{n}")

      result = Checks.ImageConfigs.run(context())
      assert result.status == :warning

      assert result.summary ==
               "3 images were made before Brando recorded their settings: all already match (mix brando.images.adopt records that)"

      assert result.fix =~ "mix brando.images.adopt"
      refute result.summary =~ "config changed"
      # Only a dry run.
      assert Brando.Repo.aggregate(from(i in Image, where: is_nil(i.config_fingerprint)), :count) == 3
    end

    test "some differ" do
      ImageFileFixtures.unrecorded_image("doctor-some-1")
      ImageFileFixtures.unrecorded_image("doctor-some-2")
      ImageFileFixtures.unrecorded_image("doctor-some-3", formats: [:jpg, :webp])

      result = Checks.ImageConfigs.run(context())

      assert result.summary ==
               "3 images were made before Brando recorded their settings: 2 already match (mix brando.images.adopt records that), 1 differs (recreate it); of those: 1 in formats"

      assert result.fix ==
               "Utilities → Recreate changed images recreates the images that differ; mix brando.images.adopt --dry-run --verbose lists why each one differs"
    end

    test "none match" do
      Factory.insert(:image, config_fingerprint: nil, path: "image/3.jpg")
      Factory.insert(:image, config_fingerprint: nil, path: "image/4.jpg")
      ImageFileFixtures.write_image("image/3.jpg", {300, 292})

      result = Checks.ImageConfigs.run(context())

      assert result.summary ==
               "2 images were made before Brando recorded their settings: all 2 differ from their config (recreate them); of those: 2 in sizes"

      assert result.items == ["default: 2 images without recorded settings"]

      assert result.fix ==
               "Utilities → Recreate changed images recreates the images that differ; mix brando.images.adopt --dry-run --verbose lists why each one differs"
    end

    test "counts config differences apart from missing files" do
      ImageFileFixtures.unrecorded_image("doctor-kinds-match")
      ImageFileFixtures.unrecorded_image("doctor-kinds-formats", formats: [:jpg, :webp], write: [:jpg])
      ImageFileFixtures.unrecorded_image("doctor-kinds-missing")
      File.rm!(Brando.Images.Utils.media_path("images/adoption/large/doctor-kinds-missing.jpg"))

      result = Checks.ImageConfigs.run(context())

      assert result.summary ==
               "3 images were made before Brando recorded their settings: 1 already matches (mix brando.images.adopt records that), 2 differ (recreate them); of those: 1 in formats, 1 with a missing file"
    end

    test "no image files in the media folder: asks for the media, not a recreate" do
      Brando.Repo.update_all(from(i in Image, where: is_nil(i.deleted_at)), set: [deleted_at: DateTime.utc_now()])
      Factory.insert(:image, config_fingerprint: nil, path: "images/unsynced/1.jpg")
      Factory.insert(:image, config_fingerprint: nil, path: "images/unsynced/2.jpg", formats: [:jpg, :webp])
      root = Brando.Images.Utils.media_path()

      result = Checks.ImageConfigs.run(context())

      # Without files, only formats and size keys are compared, and nothing
      # here can adopt or recreate them.
      assert result.summary ==
               "no image files under #{root} (is the media synced?); 2 images were made before Brando recorded their settings: by their records all 2 differ; of those: 1 in formats, 1 in sizes"

      assert result.link == nil

      assert result.fix ==
               "where the media is (on the server, or here once it is synced or mounted), run mix brando.images.adopt to record the images that match, then Utilities → Recreate changed images for the rest; here neither works, as adopting needs the files and recreating the originals"
    end

    test "no image files, some match by their records: one plain account, no advice to adopt here" do
      Brando.Repo.update_all(from(i in Image, where: is_nil(i.deleted_at)), set: [deleted_at: DateTime.utc_now()])
      Factory.insert(:image, config_fingerprint: nil, path: "images/unsynced/3.jpg", formats: [:jpg, :webp])

      # The config's size keys and formats: a match by its record.
      for n <- 1..2 do
        Factory.insert(:image,
          config_fingerprint: nil,
          path: "images/unsynced/match-#{n}.jpg",
          sizes:
            Map.new(ImageFileFixtures.standard_sizes(), fn {key, _} -> {key, "images/unsynced/#{key}/match-#{n}.jpg"} end)
        )
      end

      result = Checks.ImageConfigs.run(context())

      assert result.summary ==
               "no image files under #{Brando.Images.Utils.media_path()} (is the media synced?); 3 images were made before Brando recorded their settings: by their records 2 likely match, 1 differs; of those: 1 in formats"

      refute result.summary =~ "checks and records that"
      refute result.summary =~ "recreate"
      assert result.fix =~ "here neither works"
    end

    test "images whose config target no longer resolves are listed, not warned about" do
      for n <- 1..10 do
        Factory.insert(:image,
          path: "images/gallery/#{n}.jpg",
          config_target: "image:Brando.Pages.Page:gallery",
          config_fingerprint: nil
        )
      end

      result = Checks.ImageConfigs.run(context())

      assert %Result{status: :ok, summary: "all images match their settings"} = result

      assert result.items == [
               "image:Brando.Pages.Page:gallery: 10 images whose config target no longer resolves use the default image config"
             ]
    end

    test "none left to record" do
      assert %Result{status: :ok, summary: "all images match their settings"} = Checks.ImageConfigs.run(context())
    end

    test "compared by records only, a match is likely" do
      result =
        Checks.ImageConfigs.evaluate([
          {nil, %{changed: %{}, unrecorded: %{"default" => 10}, matching: %{"default" => 7}, check: :records}}
        ])

      assert result.summary ==
               "10 images were made before Brando recorded their settings: 7 likely match (mix brando.images.adopt checks and records that), 3 differ (recreate them)"
    end

    test "only changed configs: recreate them" do
      result =
        Checks.ImageConfigs.evaluate([
          {nil, %{changed: %{"default" => 2}, unrecorded: %{}, matching: %{}, check: :files}}
        ])

      assert result.fix == "Utilities → Recreate changed images"
    end

    test "each environment is checked against its own images and media" do
      put_test_env(:tenancy_mode, :multi)
      prefixes = ["tenant_adoption_one", "tenant_adoption_two"]

      for prefix <- prefixes do
        Repo.query!(~s(CREATE SCHEMA "#{prefix}"))
        Repo.query!(~s|CREATE TABLE "#{prefix}"."images" (LIKE public."images" INCLUDING ALL)|)
      end

      on_exit(fn -> Brando.Tenant.put_prefix(nil) end)

      Brando.Tenant.with_prefix("tenant_adoption_one", fn -> ImageFileFixtures.unrecorded_image("doctor-env-one") end)

      Brando.Tenant.with_prefix("tenant_adoption_two", fn ->
        # Environments of a site share its media folder: another name.
        ImageFileFixtures.unrecorded_image("doctor-env-two", formats: [:jpg, :webp], write: [:jpg])
      end)

      result =
        Checks.ImageConfigs.run(
          context(environments: [{"adoption/one", "tenant_adoption_one"}, {"adoption/two", "tenant_adoption_two"}])
        )

      assert result.summary ==
               "2 images were made before Brando recorded their settings: 1 already matches (mix brando.images.adopt records that), 1 differs (recreate it); of those: 1 in formats"

      assert result.items == [
               "[adoption/one] default: 1 image without recorded settings",
               "[adoption/two] default: 1 image without recorded settings"
             ]
    end
  end

  describe "Stored colours" do
    test "lists colours and palette names stored before they were checked" do
      assert %Result{status: :ok} = Checks.Colors.run(context())

      user = Factory.insert(:random_user)
      bad = "red;background:url(x)"
      color_var = fn key, value -> %Brando.Content.Var{type: :color, key: key, label: %{"en" => key}, value: value} end

      module =
        Factory.insert(:module,
          name: %{"en" => "Hero"},
          uid: "hero-colours",
          vars: [color_var.("bg", bad), color_var.("fg", "#000")]
        )

      for _ <- 1..2 do
        %Brando.Content.Block{}
        |> Ecto.Changeset.change(%{
          uid: Brando.Utils.generate_uid(),
          type: :module,
          module_id: module.id,
          creator_id: user.id
        })
        |> Ecto.Changeset.put_assoc(:vars, [color_var.("bg", bad), color_var.("fg", "#fff")])
        |> Brando.Repo.insert!()
      end

      Factory.insert(:palette,
        name: "Dark",
        key: "Dark section",
        namespace: "site",
        colors: [
          %Brando.Content.Palette.Color{name: "Ink", key: "ink", hex_value: bad},
          %Brando.Content.Palette.Color{name: "Paper", key: "paper colour", hex_value: "#fff"}
        ]
      )

      image = Factory.insert(:image, creator: user, dominant_color: bad)
      Factory.insert(:image, creator: user, dominant_color: "#abcdef")

      result = Checks.Colors.run(context())
      assert result.status == :warning
      assert result.summary == "6 stored colours are not colours"

      assert result.items == [
               ~s|Blocks of module Hero (hero-colours): var bg in 2 blocks|,
               ~s|Module Hero (hero-colours): default of var bg: "red;background:url(x)"|,
               ~s|Palette [site] Dark: key "Dark section" is not a CSS name|,
               ~s|Palette [site] Dark: colour ink: "red;background:url(x)"|,
               ~s|Palette [site] Dark: colour key "paper colour" is not a CSS name|,
               ~s|Brando.Images.Image #{image.id}: dominant_color: "red;background:url(x)"|
             ]

      assert result.fix =~ "#1a2b3c"
    end

    test "loads a subform's rows and the rows of its own subforms" do
      spec = [{:entry_blocks, [{:block, [{:vars, [:value]}]}]}]
      assert Checks.Colors.preloads(Brando.Pages.Page, spec) == [entry_blocks: [block: [vars: []]]]
    end
  end

  describe "Modules" do
    test "blocks behind their module's version are a warning" do
      assert %Result{status: :ok} = Checks.Modules.run(context())

      user = Factory.insert(:random_user)
      module = Factory.insert(:module, name: %{"en" => "Hero"}, uid: "hero-doctor")

      for version <- [nil, 0] do
        %Brando.Content.Block{}
        |> Ecto.Changeset.change(%{
          uid: Brando.Utils.generate_uid(),
          type: :module,
          module_id: module.id,
          module_version: version,
          creator_id: user.id,
          sequence: 0
        })
        |> Brando.Repo.insert!()
      end

      result = Checks.Modules.run(context())
      assert result.status == :warning
      assert result.summary == "2 blocks on outdated module versions"
      assert result.items == ["Hero (hero-doctor): 2 blocks"]
      # the fix is resolving the leftovers, not a refresh
      assert {"/admin/config/content/modules/stale-blocks", _} = result.link
      assert result.fix =~ "mix brando.modules resolve --uid UID"
      refute result.fix =~ "refresh"
    end
  end

  describe "ModuleMediaDrop" do
    test "names a multi module whose media drop setting no longer fits its children" do
      assert %Result{status: :ok} = Checks.ModuleMediaDrop.run(context())

      row = Factory.insert(:module, name: %{"en" => "Image row"}, uid: "image-row-doctor", multi: true)
      card = Factory.insert(:module, name: %{"en" => "Image card"}, uid: "image-card-doctor", parent_id: row.id)

      Brando.Repo.update_all(from(m in Brando.Content.Module, where: m.id == ^row.id),
        set: [media_drop_child: card.uid, media_drop_ref: "photo"]
      )

      result = Checks.ModuleMediaDrop.run(context())
      assert result.status == :warning
      assert result.summary == "1 module with a media drop setting that no longer fits"
      assert result.items == ["Image row (image-row-doctor): image-card-doctor has no ref photo"]
    end
  end

  describe "BlockUids" do
    defp block_with_uid(user, uid) do
      Brando.Repo.insert!(%Brando.Content.Block{uid: uid, type: :container, creator_id: user.id, sequence: 0})
    end

    test "counts rows with a uid of another shape, and never prints one" do
      user = Factory.insert(:random_user)
      block_with_uid(user, Brando.Utils.generate_uid() <> "-kept-2")
      assert %Result{status: :ok} = Checks.BlockUids.run(context())

      block_with_uid(user, "hero.block")
      assert %Result{status: :warning, summary: "1 block with a badly shaped uid"} = Checks.BlockUids.run(context())

      block_with_uid(user, "x>] --><script>document.title='MARKER'</script><!-- [+:B<y")
      result = Checks.BlockUids.run(context())
      assert result.status == :warning
      assert result.summary == "2 blocks with badly shaped uids"
      assert result.items == []
      assert result.fix =~ Brando.Content.Block.uid_sql_pattern()
      refute inspect(result) =~ "MARKER"
      refute inspect(result) =~ "hero.block"
    end

    test "matches in SQL as Block.valid_uid?/1 does" do
      pattern = Brando.Content.Block.uid_sql_pattern()

      for uid <- [
            "a",
            "-a",
            "_",
            "snake_case-uid9",
            String.duplicate("a", 255),
            "",
            "-",
            "trailing-",
            "line\n",
            "\nline",
            "two\nlines",
            "has space",
            "hero.block",
            "æøå",
            "{{ x }}",
            String.duplicate("a", 256)
          ] do
        %{rows: [[matches?]]} =
          Ecto.Adapters.SQL.query!(BrandoIntegration.Repo, "SELECT $1::text ~ $2::text", [uid, pattern])

        assert matches? == Brando.Content.Block.valid_uid?(uid), "the two disagree on #{inspect(uid)}"
      end
    end

    test "names the environment with tenancy" do
      result = Checks.BlockUids.evaluate([{"site/live", 2}, {"site/staging", 0}])
      assert result.summary == "2 blocks with badly shaped uids"
      assert result.items == ["[site/live] 2 blocks"]
    end
  end

  describe "FragmentPages" do
    test "names the fragments on a trashed page, and counts those with no page as a note" do
      assert %Result{status: :ok, summary: "every fragment's page is live"} = Checks.FragmentPages.run(context())

      live = Factory.insert(:page, uri: "live")
      Factory.insert(:fragment, page_id: live.id, key: "attached")
      Factory.insert(:fragment, page_id: nil, key: "loose")

      assert %Result{status: :ok, summary: summary} = Checks.FragmentPages.run(context())
      assert summary =~ "1 fragment has no page, listed under Fragments without a page"

      trashed = Factory.insert(:page, uri: "trashed")
      Factory.insert(:fragment, page_id: trashed.id, parent_key: "partials", key: "footer", language: :no)
      Factory.insert(:fragment, page_id: trashed.id, key: "in-trash", deleted_at: DateTime.utc_now())
      {:ok, _} = Brando.Repo.soft_delete(trashed)

      result = Checks.FragmentPages.run(context())
      assert result.status == :warning
      assert result.summary == "1 fragment on a page that is in the trash or gone"
      assert result.fix =~ "Fragments without a page"
      assert [item] = result.items
      assert item =~ "partials/footer [no]"
      assert item =~ "the page is in the trash"
    end

    test "names the environment with tenancy, and counts past the first ones" do
      found = %{orphaned: [{"partials/footer [en] (id 1, page 2)", :page_missing}], orphaned_count: 3, no_page: 0}
      result = Checks.FragmentPages.evaluate([{"site/live", found}])

      assert result.summary == "3 fragments on pages that are in the trash or gone"
      assert result.items == ["[site/live] partials/footer [en] (id 1, page 2): the page is gone", "[site/live] 2 more"]
    end
  end

  describe "Module entry paths" do
    test "module code reading entries through .data.vars or .data.refs is a warning" do
      assert %Result{status: :ok} = Checks.ModuleEntryPaths.run(context())

      services =
        Factory.insert(:module,
          name: %{"en" => "Services"},
          multi: true,
          code: """
          <ul>
            {% for link in entries %}
              <li><a href="{{ link.data.vars.url }}">{% if link.data.refs.cover %}x{% endif %}</a></li>
            {% endfor %}
          </ul>
          {% assign sorted = entries | sort: "data.vars.order" %}
          """
        )

      # Datasource entries are records, HTML text and quoted strings are not
      # Liquid paths, and the rewritten form is right
      Factory.insert(:module, datasource: true, code: "{% for e in entries %}{{ e.data.vars.x }}{% endfor %}")
      Factory.insert(:module, code: ~s(<p class="data.vars">{{ 'x.data.vars.y' }}</p>{{ link.vars.url }}))

      result = Checks.ModuleEntryPaths.run(context())
      assert result.status == :warning
      assert result.summary == "1 module reads its entries through .data.vars or .data.refs, which renders nothing"
      assert result.fix =~ "brando_219"

      assert result.items == [
               ~s|Services (##{services.id}), line 3: {{ link.data.vars.url }}|,
               ~s|Services (##{services.id}), line 3: {% if link.data.refs.cover %}|,
               ~s|Services (##{services.id}), line 6: {% assign sorted = entries \| sort: "data.vars.order" %}|
             ]
    end
  end

  describe "Link globals in HEEx" do
    test "HEEx code using a link global as a string is a warning" do
      Brando.Test.Support.preserve_cache(:globals)
      user = Factory.insert(:user)

      {:ok, _} =
        Brando.Sites.create_global_set(
          %{
            label: "Footer",
            key: "footer",
            language: "en",
            vars: [
              %{type: :link, key: "email", label: "E-mail", link_type: :url, value: "mailto:a@example.com"},
              %{type: :text, key: "address", label: "Address", value: "Street 1"}
            ]
          },
          user
        )

      assert %Result{status: :ok} = Checks.HeexLinkGlobals.run(context())

      footer =
        Factory.insert(:module,
          name: %{"en" => "Footer"},
          type: :heex,
          code: ~S"""
          <footer>
            <.entry_link :if={@globals["footer"]["email"]} var={@globals["footer"]["email"]} />
            <a href={@globals["footer"]["email"] || "/contact"}>{@globals["footer"]["email"]}</a>
            <a href={"mailto:" <> @globals["footer"]["email"]}>x</a>
            <%= if @globals["footer"]["email"] == "" do %>none<% end %>
            <span>{String.upcase(get_in(@globals, ["footer", "email"]))} {"Street: " <> @globals["footer"]["address"]}</span>
            <.link class="x" href={@globals["footer"]["email"]}>x</.link>
            <.entry_link class="x" href={@globals["footer"]["email"]}>x</.entry_link>
            <a href={"#{@globals["footer"]["email"]}?x"}>{Brando.Villain.Filters.link_url(@globals["footer"]["email"]) <> "?x"}</a>
          </footer>
          """
        )

      # Liquid reads link globals as before, and a deleted HEEx module is gone
      Factory.insert(:module, code: ~S({{ globals.footer.email | append: "?x" }}))
      Factory.insert(:module, type: :heex, deleted_at: DateTime.utc_now(), code: ~S({"x" <> @globals["footer"]["email"]}))

      container =
        Brando.Repo.insert!(%Brando.Content.Container{
          name: "Section",
          namespace: "general",
          type: :heex,
          code: ~S(<section data-mail={@globals["footer"]["email"] <> "?x"}><.content /></section>)
        })

      result = Checks.HeexLinkGlobals.run(context())
      assert result.status == :warning

      assert result.summary ==
               "2 HEEx templates use a link global as a string, which raises or compares false since link globals are vars"

      assert result.fix =~ "Brando.Villain.Filters.link_url/1"

      assert result.items == [
               ~s|Footer (##{footer.id}), line 4: <a href={"mailto:" <> @globals["footer"]["email"]}>x</a>|,
               ~s|Footer (##{footer.id}), line 5: <%= if @globals["footer"]["email"] == "" do %>none<% end %>|,
               ~s|Footer (##{footer.id}), line 6: <span>{String.upcase(get_in(@globals, ["footer", "email"]))} {"Street: " <> @globals["footer"]["address"]}</span>|,
               ~s|Footer (##{footer.id}), line 7: <.link class="x" href={@globals["footer"]["email"]}>x</.link>|,
               ~s|container Section (##{container.id}), line 1: <section data-mail={@globals["footer"]["email"] <> "?x"}><.content /></section>|
             ]
    end
  end

  describe "Liquid in editor text" do
    test "a ref or var holding Liquid is a warning; an SVG or HTML ref is a template" do
      assert %Result{status: :ok} = Checks.EditorLiquid.run(context())

      module = Factory.insert(:module, code: "{% ref refs.text %}")

      for {name, data} <- [
            {"copy", %{type: "text", data: %{text: "<p>{{ entry.title }}</p>"}}},
            {"tag", %{type: "text", data: %{text: "<p>{% if x %}</p>"}}},
            {"plain", %{type: "text", data: %{text: "<p>{ one brace }</p>"}}},
            {"embed", %{type: "html", data: %{text: "<div>{{ entry.title }}</div>"}}}
          ] do
        Brando.Repo.insert_all("content_refs", [
          %{
            name: name,
            uid: Brando.Utils.generate_uid(),
            module_id: module.id,
            data: data,
            inserted_at: NaiveDateTime.utc_now(:second),
            updated_at: NaiveDateTime.utc_now(:second)
          }
        ])
      end

      result = Checks.EditorLiquid.run(context())
      assert result.status == :warning
      assert result.summary == "2 refs and vars hold Liquid, which prints as text"
      assert Enum.sort(result.items) == ["copy on module ##{module.id}", "tag on module ##{module.id}"]
    end
  end

  describe "Sitemap" do
    test "not generated is an error" do
      assert %Result{status: :error, summary: "not generated"} = Checks.Sitemap.evaluate([{nil, nil}], @now)
    end

    test "links to the Utilities row that generates it, by the row's name" do
      for generated_at <- [nil, DateTime.add(@now, -3 * 86_400, :second)] do
        assert Checks.Sitemap.evaluate([{nil, generated_at}], @now).link == {"#utils-sitemap", "Go to sitemap"}
      end
    end

    test "older than two days is a warning" do
      result = Checks.Sitemap.evaluate([{nil, DateTime.add(@now, -3 * 86_400, :second)}], @now)
      assert result.status == :warning
      assert result.summary == "last generated 3 days ago"
    end

    test "recent passes" do
      assert %Result{status: :ok, summary: "generated 5 hours ago"} =
               Checks.Sitemap.evaluate([{nil, DateTime.add(@now, -5 * 3600, :second)}], @now)
    end

    test "an application without a sitemap module is told how to add one" do
      assert %Result{status: :warning, fix: "run mix brando.gen.sitemap"} = Checks.Sitemap.run(context(), false)
    end
  end

  describe "VideoProviders" do
    setup do
      put_test_env(Brando.Videos.Uploaders.Mux, [])
      put_test_env(Brando.Videos.Uploaders.Bunny, [])
      put_test_env(Brando.Videos.Uploaders.Cloudflare, [])
      put_test_env(Brando.Videos.Uploaders.Vimeo, [])
      put_test_env(:default_video_upload_strategy, :local)
      :ok
    end

    test "no provider problems is OK, with nothing listed" do
      assert %Result{status: :ok, items: []} = Checks.VideoProviders.run(context())
    end

    test "each problem the boot check finds is listed, in the log's words" do
      put_test_env(:default_video_upload_strategy, :bunny)
      put_test_env(Brando.Videos.Uploaders.Mux, access_token_id: "id")

      result = Checks.VideoProviders.run(context())

      assert result.status == :warning
      assert result.summary == "2 video provider problems: video uploads can fail"
      assert result.items == Brando.Videos.ProviderConfigCheck.problems()
      assert Enum.any?(result.items, &(&1 =~ "default_video_upload_strategy is :bunny"))
      assert Enum.any?(result.items, &(&1 =~ "access_token_secret"))
      assert result.fix =~ "restart"
    end
  end

  describe "Node" do
    test "an even LTS major from the tested one on passes" do
      assert %Result{status: :ok, summary: "v24.9.0"} = Checks.Node.evaluate("v24.9.0")
      assert %Result{status: :ok} = Checks.Node.evaluate("v26.1.0")
    end

    test "an odd release is a warning that names what to use" do
      result = Checks.Node.evaluate("v25.2.0")
      assert result.status == :warning
      assert result.summary == "v25.2.0: Node 25 is an odd release"
      assert result.fix == "use Node 24 (or another even LTS major ≥ 24): odd releases are not LTS"
    end

    test "older than tested" do
      assert %Result{status: :warning, summary: "v22.23.3: Node 22 is older than Brando is tested on"} =
               Checks.Node.evaluate("v22.23.3")
    end

    test "no node on the PATH is skipped, with what to install" do
      result = Checks.Node.evaluate(nil)
      assert result.status == :skipped
      assert result.fix =~ "Node 24"
    end

    test "the advice comes from Brando.Toolchain" do
      assert Brando.Toolchain.node_advice() ==
               "Node #{Brando.Toolchain.node_major()} (or another even LTS major ≥ #{Brando.Toolchain.node_major()})"

      assert Brando.Toolchain.check_node("23.1.0") == {:odd, 23}
      assert Brando.Toolchain.check_node("not a version") == :unknown
    end
  end

  describe "Robots" do
    test "served by Brando" do
      assert %Result{status: :ok} = Checks.Robots.evaluate(BrandoWeb.SEOController, false)
      # Through the deprecated name, which the Deprecations check reports
      assert %Result{status: :ok} = Checks.Robots.evaluate(Brando.SEOController, false)
    end

    test "routed elsewhere, or behind a static file" do
      assert %Result{status: :warning, summary: "not served by Brando"} = Checks.Robots.evaluate(nil, false)
      assert %Result{status: :warning} = Checks.Robots.evaluate(BrandoWeb.SEOController, true)
    end

    @endpoint_source """
    defmodule MyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :my_app

      plug Brando.Plug.Media, at: "/media"

      plug Plug.Static,
        at: "/",
        from: :my_app,
        gzip: Brando.env() == :prod,
        ONLY

      plug MyAppWeb.Router
    end
    """

    defp static(only), do: Checks.Robots.static_serving(String.replace(@endpoint_source, "ONLY", only), "endpoint.ex")

    test "a static robots.txt the endpoint's Plug.Static never serves is no warning" do
      # The pre-1.7 layout Brando's installer writes: a literal `only:`.
      static = static("only: ~w(assets js fonts images ico favicon.ico)")
      assert {:not_served, _layout} = static

      result = Checks.Robots.evaluate(BrandoWeb.SEOController, static)
      assert %Result{status: :ok, summary: "served from SEO settings"} = result

      assert result.items == [
               "priv/static/robots.txt is not served (not in Plug.Static's only: in endpoint.ex); delete it"
             ]
    end

    test "the fix names the setting the endpoint has" do
      literal = Checks.Robots.evaluate(BrandoWeb.SEOController, static(~s|only: ~w(assets robots.txt)|))
      assert literal.status == :warning
      assert literal.summary == "a static robots.txt stands in front of the SEO text"
      assert literal.fix == "delete priv/static/robots.txt and remove robots.txt from Plug.Static's only: in endpoint.ex"

      everything = Checks.Robots.evaluate(BrandoWeb.SEOController, static("cache_control_for_etags: false"))

      assert everything.fix ==
               "delete priv/static/robots.txt: Plug.Static in endpoint.ex has no only:, so it serves every file in priv/static"

      # Plug.Static takes empty lists as no filter at all.
      empty = Checks.Robots.evaluate(BrandoWeb.SEOController, static("only: []"))
      assert empty.status == :warning
      assert empty.fix =~ "has no only:, so it serves every file in priv/static"

      matching = Checks.Robots.evaluate(BrandoWeb.SEOController, static(~s|only_matching: ~w(robots)|))
      assert matching.fix =~ "remove robots from Plug.Static's only_matching: in endpoint.ex"
    end

    test "only: from static_paths/0 is called" do
      defmodule StaticPathsWeb do
        def static_paths, do: ~w(assets fonts images favicon.ico robots.txt)
      end

      result =
        Checks.Robots.evaluate(
          BrandoWeb.SEOController,
          static("only: Brando.Doctor.ChecksTest.StaticPathsWeb.static_paths()")
        )

      assert result.status == :warning

      assert result.fix ==
               "delete priv/static/robots.txt and remove robots.txt from static_paths/0 in Brando.Doctor.ChecksTest.StaticPathsWeb"
    end

    test "an endpoint it can't read keeps the warning, worded for both layouts" do
      assert {:unknown, nil} = Checks.Robots.static_serving(nil, nil)
      assert {:unknown, nil} = static("only: paths()")

      result = Checks.Robots.evaluate(BrandoWeb.SEOController, {:unknown, nil})
      assert result.summary == "a static robots.txt may stand in front of the SEO text"

      assert result.fix ==
               "delete priv/static/robots.txt, and remove robots.txt from the only: list of the endpoint's Plug.Static (static_paths/0 in the web module on Phoenix 1.7 and later), if it is there"
    end
  end

  describe "StaticPaths" do
    @narrow_endpoint """
    defmodule MyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :my_app

      plug Plug.Static, at: "/", from: :my_app, only: ~w(assets js fonts images ico favicon.ico)
      plug MyAppWeb.Router
    end
    """

    test "the endpoint's only: read from its source" do
      assert Checks.Robots.static_only(@narrow_endpoint) == {:literal, ~w(assets js fonts images ico favicon.ico)}

      assert Checks.Robots.static_only(
               String.replace(@narrow_endpoint, ", only: ~w(assets js fonts images ico favicon.ico)", "")
             ) == :none

      assert Checks.Robots.static_only(nil) == :unknown
    end

    test "the same list is no warning" do
      assert %Result{status: :ok} = Checks.StaticPaths.evaluate({:literal, ~w(assets fonts)}, ~w(fonts assets))
      assert %Result{status: :ok} = Checks.StaticPaths.evaluate({:call, MyAppWeb, ~w(assets)}, ~w(assets))
    end

    test "lists that differ, or no static_paths/0, are a warning naming the difference" do
      result = Checks.StaticPaths.evaluate({:literal, ~w(assets js ico)}, ~w(assets robots.txt))
      assert result.status == :warning

      assert result.items == [
               "js: in the endpoint's only: but not in static_paths/0, its files answer the build's 404 page",
               "ico: in the endpoint's only: but not in static_paths/0, its files answer the build's 404 page",
               "robots.txt: in static_paths/0 but not in the endpoint's only:"
             ]

      assert %Result{status: :warning} = Checks.StaticPaths.evaluate({:literal, ~w(assets)}, nil)
      assert %Result{status: :warning} = Checks.StaticPaths.evaluate(:none, ~w(assets))
      assert %Result{status: :skipped} = Checks.StaticPaths.evaluate(:unknown, ~w(assets))
    end

    # A release has no source to read; the missing function shows at runtime
    test "no static_paths/0 is a warning when the endpoint's source can't be read" do
      assert %Result{status: :warning, summary: "the web module has no static_paths/0"} =
               Checks.StaticPaths.evaluate(:unknown, nil)
    end

    test "without the endpoint's source, as in a release, is skipped saying it runs in development" do
      assert %Result{status: :skipped, summary: summary} = Checks.StaticPaths.evaluate(:no_source, ~w(assets))
      assert summary =~ "as in development"
      assert %Result{status: :warning} = Checks.StaticPaths.evaluate(:no_source, nil)
    end

    test "is skipped without a site served by the installation" do
      put_test_env(:tenancy_mode, :none)
      assert %Result{status: :skipped} = Checks.StaticPaths.run(Context.new([]))
    end
  end

  describe "JSONLD" do
    test "a complete identity passes" do
      identities = [{nil, [%{language: "en", name: "Studio", logo?: true}]}]
      assert %Result{status: :ok} = Checks.JSONLD.evaluate(identities, "https://studio.test")
    end

    test "a missing logo or name is a warning per language" do
      identities = [{nil, [%{language: "en", name: "Studio", logo?: false}, %{language: "no", name: "", logo?: true}]}]
      result = Checks.JSONLD.evaluate(identities, "https://studio.test")
      assert result.status == :warning
      assert result.items == ["en: no logo", "no: no name"]
    end

    test "counts the languages, and the environments when there are several" do
      incomplete = [%{language: "en", name: "Acme", logo?: false}]
      environments = for env <- ~w(live staging dev preview), do: {"acme/#{env}", incomplete}

      assert Checks.JSONLD.evaluate(environments, "https://acme.test").summary ==
               "identity incomplete in 1 language, in 4 environments"

      assert Checks.JSONLD.evaluate([{"acme/live", incomplete}], "https://acme.test").summary ==
               "identity incomplete in 1 language"
    end

    test "no identity or no URL is an error" do
      assert %Result{status: :error} = Checks.JSONLD.evaluate([{"acme/live", []}], "https://studio.test")
      assert %Result{status: :error} = Checks.JSONLD.evaluate([{nil, [%{language: "en", name: "U", logo?: true}]}], "")
    end

    test "reads the identities" do
      assert %Result{status: status} = Checks.JSONLD.run(context())
      assert status in [:ok, :warning]
    end
  end

  describe "AltText" do
    test "counts images without alt text per language" do
      insert = fn path, alt -> Factory.insert(:image, path: path, status: :processed, alt: alt) end
      insert.("images/doctor/bare.jpg", nil)
      insert.("images/doctor/half.jpg", %{"en" => "A ferry"})
      insert.("images/doctor/done.jpg", %{"en" => "A ferry", "no" => "En ferje"})

      result = Checks.AltText.run(context())
      assert result.status == :warning
      assert result.summary =~ "1 image without alt (en)"
      assert result.summary =~ "2 images without alt (no)"
      assert Enum.any?(result.items, &(&1 =~ ~r/^no: 2 of \d+ without alt text/))
    end

    test "full coverage passes" do
      assert %Result{status: :ok} = Checks.AltText.evaluate([{nil, %{"en" => {0, 4}, "no" => {0, 4}}}])
    end

    test "points at the AI drafter only when an AI provider can describe images" do
      missing = [{nil, %{"en" => {2, 4}}}]

      assert %Result{fix: fix, link: {BrandoAdmin.Images.AltTextLive, _}} = Checks.AltText.evaluate(missing, true)
      assert fix =~ "drafts it with AI"

      assert %Result{fix: fix, link: {BrandoAdmin.Images.ImageListLive, "Open images"}} =
               Checks.AltText.evaluate(missing, false)

      assert fix =~ "marked “No alt text” under Images and write its Alt. text"
      refute fix =~ "drafts it with AI"
    end
  end

  describe "MediaPaths" do
    test "lists the images and files whose stored path leaves the media folder" do
      safe = Factory.insert(:image, path: "images/doctor/fine.jpg", sizes: %{"thumb" => "images/doctor/thumb/fine.jpg"})
      climbing = Factory.insert(:image, path: "images/../../../srv/app/priv/static/x.jpg")
      sized = Factory.insert(:image, path: "images/doctor/sized.jpg", sizes: %{"thumb" => "/etc/cron.d/x"})
      deleted = Factory.insert(:image, path: "~/x.jpg", deleted_at: @now)
      file = Brando.Repo.insert!(%Brando.Files.File{filename: "../../x.pdf", filesize: 1, config_target: "default"})
      Brando.Repo.insert!(%Brando.Files.File{filename: "rates..2026.pdf", filesize: 1, config_target: "default"})

      result = Checks.MediaPaths.run(context())

      assert result.status == :error
      assert result.summary == "4 images or files stored with a path outside the media folder"

      assert result.items == [
               "image #{climbing.id}: images/../../../srv/app/priv/static/x.jpg",
               "image #{sized.id}: /etc/cron.d/x",
               "image #{deleted.id}: ~/x.jpg",
               "file #{file.id}: ../../x.pdf"
             ]

      refute Enum.any?(result.items, &(&1 =~ "image #{safe.id}:"))
    end

    test "passes when every path is inside the media folder" do
      Factory.insert(:image, path: "images/doctor/a/../fine.jpg")
      assert %Result{status: :ok} = Checks.MediaPaths.run(context())
    end
  end

  describe "ReleaseDependencies" do
    test "a development or test library reaches the release without an only: that leaves out :prod" do
      deps = [
        {:ex_machina, "~> 2.3"},
        {:mox, "~> 1.2", only: :test},
        {:bypass, "~> 2.1", only: [:dev, :test]},
        {:mimic, "~> 1.7", only: [:test, :prod]},
        {:lazy_html, ">= 0.1.0"},
        {:excoveralls, "~> 0.18", runtime: false},
        {:wallaby, github: "elixir-wallaby/wallaby"},
        {:tidewave, "~> 0.9"},
        {:phoenix, "~> 1.8"}
      ]

      assert Checks.ReleaseDependencies.from_deps(deps) == [:ex_machina, :mimic, :wallaby, :tidewave]
      assert Checks.ReleaseDependencies.from_deps([{:tidewave, "~> 0.9", only: :dev}]) == []
      assert Checks.ReleaseDependencies.from_deps([{:tidewave, "~> 0.9", only: [:dev, :e2e]}]) == []
    end

    test "names the libraries and how to keep them out" do
      assert %Result{status: :ok} = Checks.ReleaseDependencies.evaluate([])

      result = Checks.ReleaseDependencies.evaluate([:ex_machina])
      assert result.status == :warning
      assert result.summary == "the release ships :ex_machina"
      assert result.fix =~ "only: [:test, :e2e]"
      assert result.fix =~ "test/support"
      refute result.fix =~ "Tidewave"
    end

    test "Tidewave in mix.exs is a warning, loaded in a production release an error" do
      result = Checks.ReleaseDependencies.evaluate([:tidewave, :ex_machina], :mix_exs)
      assert result.status == :warning
      assert result.summary == "the release ships :tidewave, :ex_machina"
      assert result.fix =~ "only: :dev"
      assert result.fix =~ "test/support"

      assert %Result{status: :error} = Checks.ReleaseDependencies.evaluate([:tidewave], :release)
      assert %Result{status: :warning} = Checks.ReleaseDependencies.evaluate([:ex_machina], :release)
    end

    test "under MIX_ENV=test the dependency list can differ from production's" do
      assert %Result{status: :skipped} = Checks.ReleaseDependencies.run(context(mode: :mix))
    end

    test "the admin of a development server cannot tell what a release ships" do
      assert %Result{status: :skipped} = Checks.ReleaseDependencies.run(context(mode: :admin))
    end

    test "a production release reports the libraries it loaded" do
      put_test_env(:env, :prod)

      # Brando's own test dependencies are loaded here, as in a release that ships them.
      result = Checks.ReleaseDependencies.run(context(mode: :admin))
      assert result.status == :warning
      assert result.summary =~ ":ex_machina"
      refute result.summary =~ ":wallaby"

      # A release's remote shell runs the doctor in :mix mode, without the source.
      assert %Result{status: :warning} = Checks.ReleaseDependencies.run(context(mode: :mix, source?: false))
    end

    test "a production release that loaded Tidewave is an error" do
      put_test_env(:env, :prod)

      # Brando has no Tidewave dependency; a stand-in application is enough
      # for Application.spec/2.
      :ok = :application.load({:application, :tidewave, [vsn: ~c"0.9.2", modules: [], applications: [:kernel, :stdlib]]})
      on_exit(fn -> :application.unload(:tidewave) end)

      result = Checks.ReleaseDependencies.run(context(mode: :admin))
      assert result.status == :error
      assert result.summary =~ ":tidewave"
      assert result.fix =~ "only: :dev"
    end
  end

  describe "Deprecations" do
    @deprecated_calls %{
      {Brando.HTML, :picture_tag, 2} => "Use <.picture>",
      {Brando.HTML, :video_tag, 2} => "Use <.video>"
    }

    defp scan(code), do: code |> Code.string_to_quoted!() |> Checks.Deprecations.scan(@deprecated_calls)

    test "follows aliases, imports and pipes" do
      code = """
      defmodule MyApp.Page do
        alias Brando.HTML
        alias Brando.HTML, as: Markup
        import Brando.HTML, only: [video_tag: 2]

        def a(img), do: HTML.picture_tag(img, [])
        def b(img), do: img |> Markup.picture_tag([])
        def c(img), do: Brando.HTML.picture_tag(img, [])
        def d(video), do: video_tag(video, [])
        def e(img), do: HTML.picture_tag(img)
        def f(img), do: MyApp.HTML.picture_tag(img, [])
      end
      """

      assert [
               %{line: 6, call: "Brando.HTML.picture_tag/2", reason: "Use <.picture>"},
               %{line: 7},
               %{line: 8},
               %{line: 9, call: "Brando.HTML.video_tag/2"}
             ] = scan(code)
    end

    # koi's Project datasource: only the list form of the second argument is
    # deprecated, so the function carries no `@deprecated`.
    test "reports get_entries_from_identifiers with a list of preloads" do
      code = """
      defmodule MyApp.Project do
        alias Brando.Content

        def a(ids), do: Brando.Content.get_entries_from_identifiers(ids, [:cover, :palette])
        def b(ids), do: Content.get_entries_from_identifiers(ids, %{preload: [:cover]})
        def c(ids), do: ids |> Content.get_entries_from_identifiers([:cover])
        def d(ids, preloads), do: Content.get_entries_from_identifiers(ids, preloads)
      end
      """

      assert [
               %{line: 4, call: "Brando.Content.get_entries_from_identifiers/2", reason: reason},
               %{line: 6}
             ] = scan(code)

      assert reason =~ "%{preload: preloads}"
    end

    test "a local function of the same name is not a call without an import" do
      assert scan("defmodule A do\n  def x(v), do: video_tag(v, [])\nend") == []
    end

    test "scans the project's lib/ and reports file and line" do
      root = tmp_dir("lib")
      File.mkdir_p!(Path.join(root, "lib/my_app"))

      File.write!(Path.join(root, "lib/my_app/page.ex"), """
      defmodule MyApp.Page do
        def cover(img), do: Brando.HTML.picture_tag(img, [])
      end
      """)

      File.write!(Path.join(root, "lib/my_app/clean.ex"), "defmodule MyApp.Clean do\nend\n")

      result = Checks.Deprecations.run(context(root: root))
      assert result.status == :warning
      assert result.summary == "1 call in lib/ (1 file)"
      assert [item] = result.items
      assert item =~ "lib/my_app/page.ex:2 Brando.HTML.picture_tag/2: "

      assert %Result{status: :ok, summary: "none in lib/"} = Checks.Deprecations.run(context(root: tmp_dir("clean")))
    end

    test "reports the modules renamed in 0.55 where they are named, once per reference" do
      code = """
      defmodule MyAppWeb.Router do
        scope "/" do
          get "/robots.txt", Brando.SEOController, :robots
          get "/sitemaps/:file", BrandoWeb.SitemapController, :show
        end
      end

      defmodule MyApp.Notify do
        alias Brando.UserChannel
        def a(user), do: UserChannel.alert(user, "Hi")
        def b(user), do: Brando.UserChannel.set_progress(user, 1)
        def c(conn), do: Brando.Meta.HTML.render_meta(conn)
      end
      """

      deprecated = Map.put(@deprecated_calls, {Brando.UserChannel, :alert, 2}, "Use BrandoAdmin.UserChannel.alert/2")

      # The alias on line 9 is reported where it is used
      assert [
               %{line: 3, call: "Brando.SEOController", reason: "renamed to BrandoWeb.SEOController" <> _},
               %{line: 10, call: "Brando.UserChannel.alert/2"},
               %{line: 11, call: "Brando.UserChannel"}
             ] = code |> Code.string_to_quoted!() |> Checks.Deprecations.scan(deprecated)
    end

    test "joins a router scope's alias to its routes, as Phoenix does" do
      code = """
      defmodule MyAppWeb.Router do
        scope "/", Brando do
          get "/robots.txt", SEOController, :robots
          get "/new", BrandoWeb.SitemapController, :show, alias: false

          scope "/p", alias: false do
            get "/:preview_key", PreviewController, :show
          end
        end

        scope "/", MyAppWeb do
          get "/sitemaps/:file", Brando.SitemapController, :show
          get "/old", Brando.SitemapController, :show, alias: false
        end

        scope path: "/x", alias: Brando do
          scope "/" do
            get "/__p__/:preview_key", PreviewController, :show
          end
        end
      end
      """

      assert [
               %{line: 3, call: "Brando.SEOController"},
               %{line: 13, call: "Brando.SitemapController"},
               %{line: 18, call: "Brando.PreviewController"}
             ] = code |> Code.string_to_quoted!() |> Checks.Deprecations.scan(@deprecated_calls)
    end

    test "resolves a scope's alias through the file's aliases, and reports routes migrate55 leaves" do
      code = """
      defmodule MyAppWeb.Router do
        alias Brando, as: B

        scope "/", B do
          get "/robots.txt", SEOController, :robots
        end

        scope "/", Brando, alias: false do
          match :get, "/m", PreviewController, :show
          forward "/f", SitemapController
        end
      end
      """

      assert [
               %{line: 5, call: "Brando.SEOController", reason: reason},
               %{line: 9, call: "Brando.PreviewController"},
               %{line: 10, call: "Brando.SitemapController"}
             ] = code |> Code.string_to_quoted!() |> Checks.Deprecations.scan(@deprecated_calls)

      assert reason =~ "name the controller BrandoWeb.SEOController and add alias: false"
    end

    test "reads an alias from where it is declared, in its own module and function" do
      code = """
      defmodule MyAppWeb.Router do
        alias MyAppWeb, as: B

        scope "/", B do
          get "/robots.txt", SEOController, :robots
        end
      end

      defmodule MyApp.Files do
        alias Brando.Upload
        def a, do: %Upload{}
        def b do
          alias Plug.Upload
          %Upload{}
        end
        def c, do: Upload.x()
      end

      defmodule MyApp.Later do
        alias Brando, as: B
        def d, do: B.Upload
      end
      """

      assert [
               %{line: 11, call: "Brando.Upload"},
               %{line: 16, call: "Brando.Upload"},
               %{line: 21, call: "Brando.Upload"}
             ] = scan(code)
    end

    test "an import reaches the code after it in its own module or function" do
      code = """
      defmodule MyApp.A do
        import Brando.HTML, only: [picture_tag: 2]
        def a(img), do: picture_tag(img, [])
      end

      defmodule MyApp.B do
        def b(img), do: picture_tag(img, [])
        defp picture_tag(img, _), do: img

        def c(video) do
          import Brando.HTML, except: [picture_tag: 2]
          {video_tag(video, []), picture_tag(video, [])}
        end

        def d(video), do: video_tag(video, [])
      end
      """

      assert [%{line: 3, call: "Brando.HTML.picture_tag/2"}, %{line: 12, call: "Brando.HTML.video_tag/2"}] = scan(code)
    end

    test "reads module names in templates: ~H and the files embed_templates compiles in" do
      root = tmp_dir("templates")
      File.mkdir_p!(Path.join(root, "lib/my_app_web/layouts"))

      File.write!(Path.join(root, "lib/my_app_web/layouts.ex"), ~S'''
      defmodule MyAppWeb.Layouts do
        use Phoenix.Component
        alias Brando.Upload

        embed_templates "layouts/*"

        def head(assigns) do
          ~H"""
          <title>{@title}</title>
          <Brando.Meta.HTML.render_meta conn={@conn} />
          {Upload.url(@upload)}
          """
        end
      end
      ''')

      File.write!(Path.join(root, "lib/my_app_web/layouts/app.html.heex"), "<main>\n  {Upload.url(@upload)}\n</main>\n")

      result = Checks.Deprecations.run(context(root: root))

      assert result.items == [
               "lib/my_app_web/layouts.ex:11 Brando.Upload: " <> RenamedModules.reason(Brando.Upload),
               "lib/my_app_web/layouts/app.html.heex:2 Brando.Upload: " <> RenamedModules.reason(Brando.Upload)
             ]
    end

    test "a later import of a module replaces the earlier one, and only: :macros brings in no functions" do
      code = """
      defmodule MyApp.A do
        import Brando.HTML

        def a(img), do: picture_tag(img, [])

        def b(img) do
          import Brando.HTML, except: [picture_tag: 2]
          picture_tag(img, [])
        end

        def c(img) do
          import Brando.HTML, only: []
          picture_tag(img, [])
        end

        def d(img) do
          import Brando.HTML, only: :macros
          picture_tag(img, [])
        end

        def e(img) do
          import Brando.HTML, only: :functions
          picture_tag(img, [])
        end
      end
      """

      assert [%{line: 4}, %{line: 23}] = scan(code)
    end

    test "an alias of a name that may be either module is checked as both" do
      code = """
      defmodule MyApp.A do
        alias Brando.Upload

        Some.Dsl.settings do
          alias Plug.Upload
        end

        alias Upload, as: U
        def a, do: %U{}
      end
      """

      assert [%{line: 9, call: "Brando.Upload"}] = scan(code)
    end

    test "follows as: aliases" do
      code = """
      defmodule A do
        alias Brando.Upload, as: U
        alias Brando.Meta, as: M
        def new, do: %U{}
        def tags(c), do: M.HTML.render_meta(c)
      end
      """

      assert [%{line: 4, call: "Brando.Upload"}] = scan(code)
    end

    test "an alias used only for a module that kept its name is not a reference" do
      code = "defmodule A do\n  alias Brando.Meta\n  def tags(c), do: Meta.HTML.render_meta(c)\nend"
      assert scan(code) == []
    end

    test "knows Brando's deprecated functions" do
      assert Map.has_key?(Checks.Deprecations.deprecated(), {Brando.HTML, :picture_tag, 2})
      assert Checks.Deprecations.needs_source?()
    end
  end
end

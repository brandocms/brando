defmodule Brando.Worker.SiteUsageTest do
  # Not async: sets :media_path, :sites_path for the node; creates tenant schemas; writes the shared
  # and tenant caches; changes the application environment
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Brando.Repo
  alias Brando.SiteAssetsFixtures
  alias Brando.Sites.Usage
  alias Brando.Sites.Usage.Day
  alias Brando.Sites.Usage.Measure
  alias Brando.SSG.Builds
  alias Brando.Tenant
  alias Brando.Tenant.Storage
  alias Brando.Worker.SiteUsage

  setup do
    root = Path.join(System.tmp_dir!(), "brando-site-usage-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "media"))
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:media_path, Path.join(root, "media"))
    put_test_env(:sites_path, Path.join(root, "sites"))
    Tenant.Cache.clear()

    on_exit(fn ->
      File.chmod(root, 0o755)
      System.cmd("chmod", ["-R", "u+rwx", root])
      File.rm_rf(root)
      Tenant.Cache.clear()
    end)

    {:ok, acme} = SiteAssetsFixtures.create_site("Acme", "usage-job-acme", "acme.usage-job.test")
    {:ok, beta} = SiteAssetsFixtures.create_site("Beta", "usage-job-beta", "beta.usage-job.test")

    {:ok, _staging} =
      Tenant.Registry.create_environment(acme, %{name: "Staging", key: "staging", live: false}, actor: :system)

    %{acme: Tenant.Registry.get_site(acme.id), beta: beta, root: root}
  end

  defp write(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, String.duplicate("x", bytes))
  end

  defp create_schema(schema, rows) do
    Repo.repo().query!(~s(CREATE SCHEMA "#{schema}"))
    Repo.repo().query!(~s|CREATE TABLE "#{schema}".things (id bigserial PRIMARY KEY, body text)|)

    Repo.repo().query!(
      ~s|INSERT INTO "#{schema}".things (body) SELECT repeat('y', 500) FROM generate_series(1, $1)|,
      [rows]
    )

    Measure.schema_bytes(schema)
  end

  defp today, do: Date.utc_today()

  describe "measuring" do
    test "a site with two environments, one archived, its media and its kept builds", %{acme: acme, root: root} do
      production = create_schema("tenant_usage-job-acme_production", 200)
      staging = create_schema("tenant_usage-job-acme_staging", 1)
      archive = create_schema("tenant_usage-job-acme_staging_archive_20261101120000", 5)
      # Another site's schema, whose key starts with this one's
      create_schema("tenant_usage-job-acme-two_production", 1)

      write(Path.join([Storage.media_root(acme), "images", "a.jpg"]), 1_000)
      write(Path.join([Storage.media_root(acme), "b.pdf"]), 200)
      # Never followed: a link inside the folder, to a big folder elsewhere
      write(Path.join([root, "elsewhere", "big.bin"]), 50_000)
      File.ln_s!(Path.join(root, "elsewhere"), Path.join(Storage.media_root(acme), "linked"))

      # Measured although the site is dynamic today
      write(Path.join([Builds.build_root(acme), "v1", "index.html"]), 300)

      assert %{media_bytes: 1_200, builds_bytes: 300, databases: databases} = Measure.site(acme)

      assert Enum.sort_by(databases, & &1["schema"]) == [
               %{
                 "schema" => "tenant_usage-job-acme_production",
                 "environment" => "production",
                 "archive" => false,
                 "bytes" => production
               },
               %{
                 "schema" => "tenant_usage-job-acme_staging",
                 "environment" => "staging",
                 "archive" => false,
                 "bytes" => staging
               },
               %{
                 "schema" => "tenant_usage-job-acme_staging_archive_20261101120000",
                 "environment" => "staging",
                 "archive" => true,
                 "bytes" => archive
               }
             ]

      assert production > staging
    end

    test "a child that cannot be statted leaves the day's complete sample intact", %{acme: acme} do
      folder = Path.join(Storage.media_root(acme), "images")
      child = Path.join(folder, "photo.jpg")
      write(child, 4_096)
      args = %{"site_id" => acme.id}
      assert :ok = perform_job(SiteUsage, args)
      assert [%Day{media_bytes: 4_096} = previous] = Usage.days(acme, today())

      File.chmod!(folder, 0o400)
      assert {:ok, ["photo.jpg"]} = File.ls(folder)
      assert {:error, :eacces} = File.lstat(child)
      assert capture_log(fn -> perform_job(SiteUsage, args) end) =~ "Could not measure"
      assert [^previous] = Usage.days(acme, today())
    end

    test "follows a media root that is itself a link", %{acme: acme, root: root} do
      write(Path.join([root, "shared-media", "a.jpg"]), 700)
      File.mkdir_p!(Path.dirname(Storage.media_root(acme)))
      File.ln_s!(Path.join(root, "shared-media"), Storage.media_root(acme))

      assert Measure.site(acme).media_bytes == 700
    end

    test "never follows a link between the site's folder and its builds", %{acme: acme, beta: beta} do
      write(Path.join([Builds.build_root(beta), "v1", "index.html"]), 900)
      File.mkdir_p!(Storage.site_root(acme))
      # The site's `ssg` is a link into another site's
      File.ln_s!(Path.join(Storage.site_root(beta), "ssg"), Path.join(Storage.site_root(acme), "ssg"))

      assert Measure.site(acme).builds_bytes == 0

      File.rm!(Path.join(Storage.site_root(acme), "ssg"))
      File.mkdir_p!(Path.join(Storage.site_root(acme), "ssg"))
      # Its `builds` is
      File.ln_s!(Builds.build_root(beta), Builds.build_root(acme))

      assert Measure.site(acme).builds_bytes == 0
      assert Measure.site(beta).builds_bytes == 900
    end

    test "a site keyed archive has its own schemas, not archives" do
      {:ok, site} = SiteAssetsFixtures.create_site("Archive", "archive", "archive.usage-job.test")
      live = create_schema("tenant_archive_production", 1)
      archived = create_schema("tenant_archive_production_archive_20261101120000", 1)

      assert Enum.sort_by(Measure.site(site).databases, & &1["schema"]) == [
               %{
                 "schema" => "tenant_archive_production",
                 "environment" => "production",
                 "archive" => false,
                 "bytes" => live
               },
               %{
                 "schema" => "tenant_archive_production_archive_20261101120000",
                 "environment" => "production",
                 "archive" => true,
                 "bytes" => archived
               }
             ]
    end

    test "archives of a site with a long key, whose names are cut short" do
      # 23 and 30 characters: the archive names are cut inside the key, or
      # right after it
      for key <- ["usage-job-long-key-abcd", "usage-job-a-very-long-key-abcd"] do
        {:ok, site} = SiteAssetsFixtures.create_site("Long", key, "#{key}.usage-job.test")
        base = "tenant_#{key}_production"
        hash = :sha256 |> :crypto.hash(base) |> Base.encode16(case: :lower) |> binary_part(0, 8)
        cut = "#{binary_part(base, 0, 31)}_archive_20261101120000_#{hash}"
        live = create_schema(base, 1)
        archived = create_schema(cut, 1)

        assert Enum.sort_by(Measure.site(site).databases, & &1["archive"]) == [
                 %{"schema" => base, "environment" => "production", "archive" => false, "bytes" => live},
                 %{"schema" => cut, "environment" => "production", "archive" => true, "bytes" => archived}
               ]
      end
    end

    test "an archive whose cut name no environment of the site carries any more is the site's when its log says so" do
      key = "usage-job-a-very-long-key-abcd"
      {:ok, site} = SiteAssetsFixtures.create_site("Long", key, "#{key}.usage-job.test")
      cut = "#{binary_part("tenant_#{key}_gone", 0, 31)}_archive_20261101120000_0123abcd"
      # Another site's, with the same first characters
      other = "#{binary_part("tenant_#{key}_gone", 0, 31)}_archive_20261101120000_4567abcd"
      archived = create_schema(cut, 1)
      create_schema(other, 1)

      Repo.insert!(%Brando.Environments.OperationLog{site_id: site.id, operation: :copy, archive_schema: cut})

      assert %{"schema" => ^cut, "environment" => nil, "archive" => true, "bytes" => ^archived} =
               Enum.find(Measure.site(site).databases, & &1["archive"])

      assert Enum.count(Measure.site(site).databases, & &1["archive"]) == 1
    end

    test "the free space of the volume holding a path", %{root: root} do
      assert Measure.free_bytes(root) > 0
      assert Measure.free_bytes(Path.join(root, "missing")) == nil
    end

    # A LiveView traps exits: the port `df` runs in must not message it
    test "asking for the free space leaves the caller no message", %{root: root} do
      Process.flag(:trap_exit, true)
      Measure.free_bytes(root)
      refute_receive {:EXIT, _port, _reason}, 100
    end

    test "a sweep skips a schema dropped since discovery, and a manual sample discovers new schemas", %{acme: acme} do
      dropped = "tenant_usage-job-acme_staging"
      created = "tenant_usage-job-acme_production"
      Repo.repo().query!(~s(CREATE SCHEMA "#{dropped}"))
      inventory = Measure.tenant_schemas()
      Repo.repo().query!(~s(DROP SCHEMA "#{dropped}"))
      bytes = create_schema(created, 1)

      assert Measure.site(acme, inventory).databases == []
      assert [%{"schema" => ^created, "bytes" => ^bytes}] = Measure.site(acme).databases
    end

    test "a schema that does not exist has no size" do
      assert Measure.schema_bytes("tenant_usage-job-gone_production") == nil
    end

    # Any other failure fails the measurement, so the site keeps its last
    # snapshot instead of a smaller total. It ends the test's transaction.
    test "a sizing query that fails raises" do
      assert_raise Postgrex.Error, fn -> Measure.schema_bytes("tenant_usage-job-bad\0name") end
    end
  end

  describe "the daily job" do
    test "measures every site, and one's failure stops neither the next nor the pruning", %{
      acme: acme,
      beta: beta
    } do
      old = Date.shift(today(), month: -13) |> Date.add(-1)
      kept = Date.shift(today(), month: -13)
      :ok = Usage.add_traffic([{beta.id, old, 1, 1}, {beta.id, kept, 1, 1}])
      :ok = Usage.put_measurement(acme.id, Date.add(today(), -1), %{media_bytes: 5, builds_bytes: 0, databases: []})

      unreadable = Path.join(Storage.media_root(acme), "unreadable")
      File.mkdir_p!(unreadable)
      File.chmod!(unreadable, 0o000)
      write(Path.join(Storage.media_root(beta), "a.jpg"), 40)

      log = capture_log(fn -> assert :ok = perform_job(SiteUsage, %{"all" => true}) end)
      assert log =~ "Could not measure usage-job-acme"

      # Acme keeps its last snapshot, from yesterday
      assert %{measured: %Day{media_bytes: 5}} = Usage.overview(today())[acme.id]
      assert %{measured: %Day{media_bytes: 40, day: day}} = Usage.overview(today())[beta.id]
      assert day == today()

      assert Repo.all(from(day in Day, where: day.site_id == ^beta.id, order_by: day.day, select: day.day),
               prefix: "public"
             ) == [kept, today()]
    end

    # An application that moves Brando's entry to another hour writes the
    # schedule only; the entry keeps Brando's `args` (brandocms/brando#4047)
    test "runs from an application's own schedule for it, as from Brando's entry", %{acme: acme, beta: beta} do
      oban = Application.get_env(:brando, Oban)
      on_exit(fn -> Application.put_env(:brando, Oban, oban) end)
      Application.put_env(:brando, Oban, repo: Repo.repo(), cron: [crontab: [{"0 6 * * *", SiteUsage}]])

      %Oban.Config{plugins: plugins} = Oban.Config.new(Brando.Supervisor.oban_config())
      {Oban.Cron, cron} = List.keyfind(plugins, Oban.Cron, 0)
      assert [{"0 6 * * *", SiteUsage, opts}] = for(entry <- cron[:crontab], elem(entry, 1) == SiteUsage, do: entry)

      write(Path.join(Storage.media_root(beta), "a.jpg"), 40)
      capture_log(fn -> assert :ok = perform_job(SiteUsage, opts[:args]) end)

      assert %{measured: %Day{day: day}} = Usage.overview(today())[acme.id]
      assert day == today()
      assert %{measured: %Day{media_bytes: 40}} = Usage.overview(today())[beta.id]
    end

    test "is unique per day, and Measure now once per waiting job", %{acme: acme} do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, first} = Oban.insert(SiteUsage.new(%{"all" => true}))
        {:ok, second} = Oban.insert(SiteUsage.new(%{"all" => true}))
        assert second.conflict?
        assert second.id == first.id

        {:ok, measure} = SiteUsage.measure_now(acme)
        refute measure.conflict?
        {:ok, again} = SiteUsage.measure_now(acme)
        assert again.conflict?
      end)
    end

    test "Measure now measures one site, and announces it", %{acme: acme, beta: beta} do
      Usage.subscribe()
      write(Path.join(Storage.media_root(acme), "a.jpg"), 10)

      assert :ok = perform_job(SiteUsage, %{"site_id" => acme.id})

      assert_receive {:site_usage_measured, site_id}
      assert site_id == acme.id
      assert [%Day{media_bytes: 10}] = Usage.days(acme, today())
      assert Usage.days(beta, today()) == []

      # A site deleted since it was queued is skipped
      Repo.delete!(beta)
      assert :ok = perform_job(SiteUsage, %{"site_id" => beta.id})
    end

    test "Oban retries a failed manual measurement and announces its successful attempt", %{acme: acme} do
      Usage.subscribe()
      media = Storage.media_root(acme)
      write(media, 1)
      site_id = acme.id

      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, job} = SiteUsage.measure_now(acme)

        assert capture_log(fn ->
                 assert %{failure: 1} = Oban.drain_queue(queue: :site_usage)
               end) =~ "Could not measure"

        assert %{state: "retryable", attempt: 1} = Repo.get!(Oban.Job, job.id)
        assert Usage.days(acme, today()) == []
        refute_received {:site_usage_measured, ^site_id}

        File.rm!(media)
        write(Path.join(media, "image.jpg"), 25)
        assert %{success: 1} = Oban.drain_queue(queue: :site_usage, with_scheduled: true)
        assert %{state: "completed", attempt: 2} = Repo.get!(Oban.Job, job.id)
        assert [%Day{media_bytes: 25}] = Usage.days(acme, today())
        assert_receive {:site_usage_measured, ^site_id}
      end)
    end

    test "does nothing outside :multi, also a job queued before the mode changed", %{acme: acme} do
      for mode <- [:none, :single] do
        put_test_env(:tenancy_mode, mode)
        assert :ok = perform_job(SiteUsage, %{"all" => true})
        assert :ok = perform_job(SiteUsage, %{"site_id" => acme.id})
      end

      assert Repo.all(Day, prefix: "public") == []
    end
  end
end

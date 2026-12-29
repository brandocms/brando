defmodule Brando.Environments.ReviewSwitchTest do
  # Not async: swaps the repo and tenant settings to exercise real transactions.
  use ExUnit.Case, async: false

  import Brando.Test.Contention, only: [commit: 1, hold: 1, waiter: 1]
  import Brando.Test.RecoveryDrafts, only: [draft: 3, edit: 3, store: 2]
  import Brando.Test.Support, only: [put_test_env: 2]
  alias Brando.Assets.SiteAssets
  alias Brando.Authorization.{Groups, Migration, Scope}
  alias Brando.Environments
  alias Brando.Environments.Schema
  alias Brando.Impact.Environments, as: Impact
  alias Brando.Notifications.Route
  alias Brando.Pages.Page
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Test.Committed
  alias Brando.Test.Committed.Repo
  alias Brando.Webhooks.Webhook
  alias Brando.Worker.EnvironmentSetLive

  @moduletag :tmp_dir

  defmodule Cloner do
    @behaviour Brando.Environments.SchemaCloner
    @impl true
    def clone_schema(_source, target) do
      :ok = Schema.create(target)
      if fun = Process.get(:after_archive), do: fun.()
      :ok
    end
  end

  setup_all do
    Committed.template()
  end

  setup tags do
    :ok = Committed.start(tags.template)
    put_test_env(:sites_path, Path.join(tags.tmp_dir, "sites"))
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:environment_schema_cloner, Cloner)
    Tenant.Cache.clear()
    Tenant.put_prefix(nil)

    on_exit(fn ->
      Tenant.Cache.clear()
      Tenant.put_prefix(nil)
      SiteAssets.invalidate_cache()
    end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Review",
        key: "review",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    [live, staging] =
      for key <- ["live", "staging"] do
        {:ok, env} =
          Registry.create_environment(site, %{name: key, key: key, live: key == "live", domain: key <> ".review.test"},
            actor: :system
          )

        prefix = Tenant.prefix(site, env)
        :ok = Schema.create(prefix)
        :ok = Brando.TenantCloners.clone_structure("public", prefix)
        env
      end

    user = Brando.Factory.insert(:random_user, role: :superuser)
    {:ok, report} = Impact.review(site.id, staging.id, user)

    args = %{
      "site_id" => site.id,
      "reviewed_environment_id" => staging.id,
      "creator_id" => user.id,
      "review" => report.fingerprint
    }

    %{
      site: site,
      live: live,
      staging: staging,
      prefix: Tenant.prefix(site, staging),
      job: %Oban.Job{args: args},
      user: user
    }
  end

  for mode <- [:groups, :legacy] do
    @tag mode: mode
    test "promotion and revocation serialize through commit in #{mode} mode",
         %{site: site, staging: staging, job: job, user: owner, mode: mode} do
      user = Brando.Factory.insert(:random_user, role: :editor)
      revoke = grant_promotion(mode, site, owner, user)
      {:ok, report} = Impact.review(site.id, staging.id, user)
      job = %{job | args: %{job.args | "creator_id" => user.id, "review" => report.fingerprint}}

      assert {:error, {:error, :review_busy}} =
               Repo.transaction(fn ->
                 revoke.()
                 result = Task.async(fn -> EnvironmentSetLive.perform(job) end) |> Task.await(10_000)
                 Repo.rollback(result)
               end)

      refute Registry.get_environment(staging.id).live
      assert Environments.list_operation_logs(site) == []

      during_switch(job, fn ->
        refused(revoke)
        refused(fn -> Repo.update!(Ecto.Changeset.change(user, active: false)) end)
      end)

      assert Registry.get_environment(staging.id).live
      revoke.()
      refute Environments.scheduler_authorized?(user.id, site.id)
    end
  end

  defp grant_promotion(:groups, site, owner, user) do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Migration.run()
    scope = Scope.site(owner, site)
    {:ok, group} = Groups.create(scope, %{name: "Promote"}, ["brando.admin.access", "brando.environments.promote"])
    {:ok, :ok} = Groups.add_member(scope, group.id, user.id)
    fn -> {:ok, :ok} = Groups.remove_member(scope, group.id, user.id) end
  end

  defp grant_promotion(:legacy, site, _owner, user) do
    {:ok, _} = Tenant.Access.grant(user, site, :admin)
    fn -> :ok = Tenant.Access.revoke(user, site) end
  end

  test "a busy host registry cannot keep the promotion waiting with authorization locks held", %{job: job} do
    assert {:ok, {:error, :review_busy}} =
             Repo.transaction(fn ->
               Registry.lock_hosts()
               Task.async(fn -> EnvironmentSetLive.perform(job) end) |> Task.await(10_000)
             end)
  end

  test "a busy job preserves archive slots and succeeds after the writer leaves",
       %{site: site, staging: staging, live: live, job: job, prefix: prefix} do
    previous =
      for year <- [2024, 2025] do
        archive = Environments.archive_prefix(Tenant.prefix(site, live), "#{year}0101000000")
        :ok = Schema.create(archive)
        archive
      end

    assert {:ok, {:error, :review_busy}} =
             Repo.transaction(fn ->
               Repo.query!(~s|UPDATE "#{prefix}".content_identifiers SET url = NULL WHERE false|)
               Task.async(fn -> EnvironmentSetLive.perform(job) end) |> Task.await(10_000)
             end)

    assert Registry.get_environment(live.id).live
    assert Enum.map(Environments.list_archives(site), & &1.schema) == Enum.reverse(previous)
    assert Environments.list_operation_logs(site) == []

    assert :ok = EnvironmentSetLive.perform(job)
    assert Registry.get_environment(staging.id).domain == live.domain
    assert Registry.get_environment(staging.id).live
    assert [%{operation: :set_live}, _, _] = Environments.list_archives(site)
    assert Enum.all?(previous, &Schema.exists?/1)
  end

  test "a busy last attempt records why the reviewed switch was cancelled",
       %{site: site, staging: staging, prefix: prefix, job: job} do
    job = %{job | attempt: 3, max_attempts: 3}

    assert {:ok, {:cancel, :review_busy}} =
             Repo.transaction(fn ->
               Repo.query!(~s|UPDATE "#{prefix}".content_identifiers SET url = NULL WHERE false|)
               Task.async(fn -> EnvironmentSetLive.perform(job) end) |> Task.await(10_000)
             end)

    assert [%{cancelled_reason: :review_busy, target_environment_id: target}] = Environments.list_operation_logs(site)
    assert target == staging.id
    refute Registry.get_environment(staging.id).live
    assert Environments.list_archives(site) == []
  end

  for locked <- [:target, :creator] do
    @tag locked: locked
    test "a busy last attempt keeps its history while the #{locked} is locked for update",
         %{site: site, staging: staging, user: user, job: job, locked: locked} do
      job = %{queued(job) | attempt: 3, max_attempts: 3}
      {table, id} = if locked == :target, do: {"environments", staging.id}, else: {"users", user.id}

      Repo.transaction(fn ->
        Repo.query!("SELECT id FROM public.#{table} WHERE id = $1 FOR UPDATE", [id])
        attempt = Task.async(fn -> EnvironmentSetLive.perform(job) end)
        assert {:cancel, :review_busy} = Task.await(attempt, 5_000)

        assert [%{cancelled_reason: :review_busy} = log] = Environments.list_operation_logs(site)
        assert log.target_environment_id == if(locked == :target, do: nil, else: staging.id)
        assert log.creator_id == if(locked == :creator, do: nil, else: user.id)
        assert Repo.reload!(job).meta["cancelled_because"] == "review_busy"
      end)
    end
  end

  test "a busy last attempt records the cancellation on the job when the site row is locked",
       %{site: site, job: job} do
    job = %{queued(job) | attempt: 3, max_attempts: 3}

    previous = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous) end)

    {result, warning} =
      ExUnit.CaptureLog.with_log(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT id FROM public.sites WHERE id = $1 FOR UPDATE", [site.id])
          Task.async(fn -> EnvironmentSetLive.perform(job) end) |> Task.await(5_000)
        end)
      end)

    assert {:ok, {:cancel, :review_busy}} = result
    assert %{"cancelled_because" => "review_busy", "cancelled_attempt" => 3} = Repo.reload!(job).meta
    assert warning =~ "site ##{site.id}"
    assert warning =~ "review_busy"
    assert warning =~ "operation log"
    assert Environments.list_operation_logs(site) == []
  end

  for reason <- [:stale_review, :scheduler_not_authorized] do
    @tag reason: reason, capture_log: true
    test "a #{reason} cancellation skips locked references",
         %{site: site, staging: staging, user: user, job: job, reason: reason} do
      job = queued(%{job | args: %{job.args | "review" => "stale"}})

      if reason == :scheduler_not_authorized do
        Repo.update!(Ecto.Changeset.change(user, active: false))
      end

      Repo.transaction(fn ->
        Repo.query!("SELECT id FROM public.environments WHERE id = $1 FOR UPDATE", [staging.id])
        Repo.query!("SELECT id FROM public.users WHERE id = $1 FOR UPDATE", [user.id])
        assert {:cancel, ^reason} = Task.async(fn -> EnvironmentSetLive.perform(job) end) |> Task.await(5_000)

        assert [%{cancelled_reason: ^reason, target_environment_id: nil, creator_id: nil}] =
                 Environments.list_operation_logs(site)

        assert Repo.reload!(job).meta["cancelled_because"] == to_string(reason)
      end)
    end
  end

  @tag :capture_log
  test "a retry after commit refreshes host routing and resumes only deliveries paused by the copy",
       %{site: site, live: live, staging: staging, job: job, prefix: prefix} do
    job = queued(job)
    hook = %Webhook{name: "Deploy", url: "https://deploy.test", secret_ciphertext: "test", active: false}
    hook = Repo.insert!(%{hook | paused_reason: :environment_copy}, prefix: prefix)
    route = %Route{name: "Updates", kind: :email, active: false}
    copied = Repo.insert!(%{route | paused_reason: :environment_copy}, prefix: prefix)
    manual = Repo.insert!(%{route | paused_reason: :manual}, prefix: prefix)
    Tenant.Cache.warm()

    switch = pause_switch(job, :commit)
    Task.shutdown(switch, :brutal_kill)
    assert Registry.get_environment(staging.id).live
    assert Tenant.Cache.get_live_env(site.key).id == live.id
    refute Repo.reload!(hook).active
    refute Repo.reload!(copied).active

    :ok = Phoenix.PubSub.subscribe(Brando.pubsub(), Environments.topic(site.id))
    assert :ok = EnvironmentSetLive.perform(job)
    assert {_, %{id: target}} = Tenant.Cache.get_env_by_domain(live.domain)
    assert target == staging.id
    assert Repo.reload!(hook).active
    assert Repo.reload!(copied).active
    refute Repo.reload!(manual).active
    assert_receive {:environments_updated, _}
    assert [%{operation: :set_live, cancelled_reason: nil}] = Environments.list_operation_logs(site)

    assert {:ok, _} = Environments.set_live(live)
    replaced = Repo.insert!(%{route | paused_reason: :environment_copy}, prefix: prefix)
    assert :ok = EnvironmentSetLive.perform(job)
    refute Repo.reload!(replaced).active
    assert Tenant.Cache.get_live_env(site.key).id == live.id
  end

  test "a retry leaves a newer copy into the live target paused", %{
    site: site,
    staging: staging,
    job: job,
    prefix: prefix
  } do
    job = queued(job)
    assert :ok = EnvironmentSetLive.perform(job)
    Repo.insert!(%Environments.OperationLog{site_id: site.id, operation: :copy, target_environment_id: staging.id})

    route =
      Repo.insert!(%Route{name: "New copy", kind: :email, active: false, paused_reason: :environment_copy},
        prefix: prefix
      )

    assert :ok = EnvironmentSetLive.perform(job)
    refute Repo.reload!(route).active
  end

  @tag :capture_log
  test "a retry refreshes hosts but leaves a replacement schema paused even before the copy is logged",
       %{site: site, live: live, staging: staging, prefix: prefix, job: job} do
    job = queued(job)
    Tenant.Cache.warm()
    switch = pause_switch(job, :commit)
    Task.shutdown(switch, :brutal_kill)
    assert Tenant.Cache.get_live_env(site.key).id == live.id

    put_test_env(:environment_schema_cloner, Brando.TenantCloners)
    source = Tenant.prefix(site, live)
    hook = %Webhook{name: "Deploy", url: "https://deploy.test", secret_ciphertext: "test", active: true}
    Repo.insert!(hook, prefix: source)
    Repo.insert!(%Route{name: "Updates", kind: :email, active: true}, prefix: source)

    Repo.query!("ALTER TABLE public.environment_operation_logs ADD CONSTRAINT refuse_copy CHECK (operation <> 'copy')")

    assert_raise Ecto.ConstraintError, fn -> Environments.copy_environment(live, staging) end
    assert [%{operation: :set_live}] = Environments.list_operation_logs(site)
    assert %{paused_reason: :environment_copy} = copied_hook = Repo.one!(Webhook, prefix: prefix)
    assert %{paused_reason: :environment_copy} = copied_route = Repo.one!(Route, prefix: prefix)

    assert :ok = EnvironmentSetLive.perform(job)
    assert Tenant.Cache.get_live_env(site.key).id == staging.id
    refute Repo.reload!(copied_hook).active
    refute Repo.reload!(copied_route).active
  end

  @tag :capture_log
  test "a committed job awaiting recovery is neither pending nor cancellable from a stale screen",
       %{site: site, job: job} do
    job = queued(job)
    assert [pending] = Environments.list_scheduled_operations(site)
    switch = pause_switch(job, :commit)
    Task.shutdown(switch, :brutal_kill)

    assert {:error, :job_not_found} = cancel(site, pending)
    assert Environments.list_scheduled_operations(site) == []
    assert Repo.reload!(job).state == "available"
    assert :ok = EnvironmentSetLive.perform(job)
  end

  test "a cancellation racing the final switch cannot cancel recovery", %{site: site, job: job} do
    job = queued(job)

    during_switch(job, fn ->
      assert {:error, :job_not_found} = cancel(site, job)
    end)

    assert Repo.reload!(job).state == "available"
    assert Environments.list_scheduled_operations(site) == []
  end

  test "a due job restaged after cancellation cannot switch live", %{site: site, live: live, job: job} do
    due = DateTime.add(DateTime.utc_now(), -60, :second)
    job = Repo.update!(Ecto.Changeset.change(queued(job), state: "scheduled", scheduled_at: due))
    conf = Oban.config()

    # The stager sees the due row before the cancellation commits. Its
    # update by id then waits for our lock and leaves cancelled_at intact.
    {:ok, stager} =
      Repo.transaction(fn ->
        assert :ok = cancel(site, job)
        task = Task.async(fn -> conf.engine.stage_jobs(conf, Oban.Job, limit: 1) end)
        wait_for_stager(500)
        task
      end)

    assert {:ok, [_]} = Task.await(stager)
    fetched = fetch(job)
    assert fetched.cancelled_at
    assert {:cancel, :job_cancelled} = EnvironmentSetLive.perform(fetched)
    assert Registry.get_environment(live.id).live
    assert Environments.list_operation_logs(site) == []
    assert Environments.list_archives(site) == []
  end

  defp wait_for_stager(0), do: flunk("the stager never waited for the cancellation")

  defp wait_for_stager(tries) do
    waiting = Repo.query!("SELECT pid FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid))")

    if waiting.rows == [] do
      Process.sleep(10)
      wait_for_stager(tries - 1)
    end
  end

  test "Lifeline discarding the final attempt during the archive stops the switch",
       %{site: site, live: live, job: job} do
    job = fetch(Repo.update!(Ecto.Changeset.change(queued(job), attempt: 2)))

    Process.put(:after_archive, fn ->
      conf = Oban.config()
      assert {:ok, [%{state: "discarded"}]} = conf.engine.rescue_jobs(conf, Oban.Job, rescue_after: 0)
    end)

    assert {:cancel, :job_cancelled} = EnvironmentSetLive.perform(job)
    assert Registry.get_environment(live.id).live
    assert Environments.list_operation_logs(site) == []
    assert Environments.list_archives(site) == []
  end

  test "a switch cancelled while waiting for the site lock skips the archive", %{site: site, job: job} do
    job = fetch(queued(job))
    parent = self()

    worker =
      Environments.with_site_lock(site, fn ->
        worker =
          Task.async(fn ->
            Process.put(:after_archive, fn -> send(parent, :archive_created) end)
            EnvironmentSetLive.perform(job)
          end)

        wait_for_site_lock(500)
        assert :ok = cancel(site, job)
        worker
      end)

    assert {:cancel, :job_cancelled} = Task.await(worker)
    refute_received :archive_created
    assert Environments.list_operation_logs(site) == []
  end

  test "a cancellation during archiving stops the switch without killing the worker",
       %{site: site, live: live, job: job} do
    job = fetch(queued(job))
    id = job.id
    site_id = site.id
    watch_signals()

    Process.put(:after_archive, fn ->
      # Oban checks the testing mode of both the task and its caller.
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert :ok = Task.async(fn -> cancel(site, job) end) |> Task.await(5_000)
        assert Repo.reload!(job).state == "cancelled"
      end)

      # The screen's refresh on cancellation can still see the in-progress copy.
      assert [_] = Environments.list_archives(site)
      :ok = Phoenix.PubSub.subscribe(Brando.pubsub(), Environments.topic(site_id))
    end)

    assert {:cancel, :job_cancelled} = EnvironmentSetLive.perform(job)
    refute_received {:pkill, ^id}
    assert_receive {:environments_updated, ^site_id}
    assert Registry.get_environment(live.id).live
    assert Environments.list_operation_logs(site) == []
    assert Environments.list_archives(site) == []

    # Unlike the stager, an explicit retry clears the cancellation.
    Process.delete(:after_archive)
    :ok = Oban.Testing.with_testing_mode(:manual, fn -> Oban.retry_job(id) end)
    assert :ok = EnvironmentSetLive.perform(fetch(job))
  end

  test "cancelling an executing ordinary switch still signals its worker", %{site: site, staging: staging} do
    job = fetch(queued(%Oban.Job{args: %{"site_id" => site.id, "environment_id" => staging.id}}))
    id = job.id
    watch_signals()
    assert :ok = cancel(site, job)
    assert_received {:pkill, ^id}
  end

  defp watch_signals do
    id = make_ref()
    :ok = :telemetry.attach(id, [:oban, :notifier, :notify, :stop], &__MODULE__.signal/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def signal(_, _, %{channel: :signal, payload: payload}, parent) do
    for %{action: :pkill, job_id: id} <- payload, do: send(parent, {:pkill, id})
  end

  def signal(_, _, _, _), do: :ok

  defp fetch(job) do
    conf = Oban.config()
    {:ok, meta} = conf.engine.init(conf, queue: job.queue, limit: 1)
    {:ok, {_, [fetched]}} = conf.engine.fetch_jobs(conf, meta, %{})
    assert fetched.id == job.id
    assert fetched.state == "executing"
    fetched
  end

  defp cancel(site, job) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      Environments.cancel_scheduled_operation(site, job.id)
    end)
  end

  test "an overlapping attempt acknowledges the commit made while it waited for the site lock",
       %{job: job, site: site} do
    job = queued(job)

    retry =
      during_switch(job, fn ->
        retry = Task.async(fn -> EnvironmentSetLive.perform(job) end)
        wait_for_site_lock(500)
        retry
      end)

    assert :ok = Task.await(retry, 10_000)
    assert Repo.reload!(job).meta["committed_review_job_id"] == job.id
    assert [%{operation: :set_live, cancelled_reason: nil}] = Environments.list_operation_logs(site)
    assert [_] = Environments.list_archives(site)
  end

  defp queued(job), do: job.args |> EnvironmentSetLive.new() |> Repo.insert!() |> Repo.reload!()

  defp wait_for_site_lock(0), do: flunk("the second attempt never waited for the site lock")

  defp wait_for_site_lock(tries) do
    waiting =
      Repo.query!("""
      SELECT pid FROM pg_stat_activity
      WHERE datname = current_database() AND wait_event = 'advisory'
      """)

    if waiting.rows == [] do
      Process.sleep(10)
      wait_for_site_lock(tries - 1)
    end
  end

  test "a recovered job acknowledges only its own committed switch",
       %{site: site, staging: staging, user: user, job: job} do
    [first, second] =
      Oban.Testing.with_testing_mode(:manual, fn ->
        for _ <- 1..2 do
          {:ok, queued} =
            Environments.schedule_set_live(staging, DateTime.utc_now(), creator: user, review: job.args["review"])

          Repo.reload!(queued)
        end
      end)

    assert :ok = EnvironmentSetLive.perform(first)
    assert :ok = EnvironmentSetLive.perform(Repo.reload!(first))
    assert :ok = EnvironmentSetLive.perform(first)
    assert [%{operation: :set_live, cancelled_reason: nil}] = Environments.list_operation_logs(site)
    assert {:cancel, :stale_review} = EnvironmentSetLive.perform(second)
    assert [%{cancelled_reason: :stale_review}, %{cancelled_reason: nil}] = Environments.list_operation_logs(site)
    assert [_] = Environments.list_archives(site)
  end

  test "the job marker and the live switch commit together",
       %{site: site, live: live, job: job} do
    queued = queued(job)
    Repo.query!("ALTER TABLE public.oban_jobs ADD CONSTRAINT keep_meta CHECK (meta = '{}'::jsonb) NOT VALID")

    assert_raise Postgrex.Error, fn -> EnvironmentSetLive.perform(queued) end
    assert Registry.get_environment(live.id).live
    assert Environments.list_operation_logs(site) == []
    assert Environments.list_archives(site) == []
  end

  test "an edit committed during the copy cancels the job and drops only the unused archive",
       %{site: site, live: live, staging: staging, job: job} do
    old = Environments.archive_prefix(Tenant.prefix(site, live), "20250101000000")
    :ok = Schema.create(old)

    Process.put(:after_archive, fn ->
      {:ok, _} = Registry.update_environment(staging, %{domain: "changed.review.test"}, actor: :system)
    end)

    assert {:cancel, :stale_review} = EnvironmentSetLive.perform(job)
    assert [%{cancelled_reason: :stale_review}] = Environments.list_operation_logs(site)
    assert [%{schema: ^old}] = Environments.list_archives(site)
    assert Registry.get_environment(live.id).live
  end

  test "a missing column invalidates confirmation and cancels the job before archiving",
       %{site: site, staging: staging, prefix: prefix, job: job} do
    Repo.query!(~s|ALTER TABLE "#{prefix}".navigation_menus DROP COLUMN title|)
    assert {:error, :stale_review} = Impact.check(staging, job.args["creator_id"], job.args["review"])
    assert {:cancel, :stale_review} = EnvironmentSetLive.perform(job)
    assert [%{cancelled_reason: :stale_review}] = Environments.list_operation_logs(site)
    assert Environments.list_archives(site) == []
  end

  test "a database error before commit rolls back the hosts and discards the unused archive",
       %{site: site, live: live, job: job} do
    Repo.query!(
      "ALTER TABLE public.environment_operation_logs ADD CONSTRAINT refuse_switch CHECK (operation <> 'set_live')"
    )

    assert_raise Ecto.ConstraintError, fn -> EnvironmentSetLive.perform(job) end
    assert Registry.get_environment(live.id).live
    assert Registry.get_environment(live.id).domain == live.domain
    assert Environments.list_archives(site) == []
  end

  test "a retry checks a concurrent writer's committed change before taking another archive",
       %{site: site, live: live, prefix: prefix, job: job} do
    assert {:ok, {:error, :review_busy}} =
             Repo.transaction(fn ->
               Repo.insert!(%Brando.Navigation.Menu{title: "Main", key: "main", status: :published, language: :en},
                 prefix: prefix
               )

               Task.async(fn -> EnvironmentSetLive.perform(job) end) |> Task.await(10_000)
             end)

    assert {:cancel, :stale_review} = EnvironmentSetLive.perform(job)
    assert [%{cancelled_reason: :stale_review}] = Environments.list_operation_logs(site)
    assert Registry.get_environment(live.id).live
    assert Environments.list_archives(site) == []
  end

  test "visitors can read while the switch excludes a second writer and first asset activation",
       %{site: site, live: live, staging: staging, prefix: prefix, job: job} do
    set =
      during_switch(job, fn ->
        assert Registry.get_environment(live.id).live
        assert Repo.query!(~s|SELECT count(*) FROM "#{prefix}".content_identifiers|).rows == [[0]]
        refused(fn -> Repo.query!("UPDATE public.sites SET delivery_mode='static' WHERE id=$1", [site.id]) end)
        refused(fn -> Repo.query!("UPDATE public.environments SET domain=NULL WHERE id=$1", [staging.id]) end)
        refused(fn -> Repo.query!(~s|UPDATE "#{prefix}".content_identifiers SET url=NULL WHERE false|) end)
        refused(fn -> Repo.query!(~s|UPDATE "#{prefix}".navigation_menus SET title=NULL WHERE false|) end)
        path = Brando.SiteAssetsFixtures.create_set(site, "first", "first", "first.css")
        {:ok, set} = SiteAssets.register_set(site, path, %{})
        refused(fn -> SiteAssets.activate_set(set.id) end)
        assert SiteAssets.active_set(site) == nil
        set
      end)

    assert {:ok, %{active: true}} = SiteAssets.activate_set(set.id)
  end

  describe "unsaved work" do
    # A page in each environment, and a write of an edit to it. The live
    # site's host moves with the switch, so both rows are written.
    setup %{live: live, prefix: prefix, site: site, user: user} do
      writes =
        for prefix <- [Tenant.prefix(site, live), prefix] do
          page = %Page{title: "Page", uri: "page", language: :en, template: "default.html", status: :draft}
          page = Repo.insert!(page, prefix: prefix)
          {:ok, content_id} = Registry.content_id(prefix)
          draft = Tenant.with_prefix(prefix, fn -> draft(page, user, content_id: content_id) end)
          fn -> store(draft, [edit("title", "Typed", 1)]) end
        end

      %{writes: writes}
    end

    test "being stored does not hold up the switch", %{staging: staging, job: job, writes: writes} do
      held = Enum.map(writes, &hold/1)
      assert :ok = Task.await(Task.async(fn -> EnvironmentSetLive.perform(job) end), 10_000)
      assert Registry.get_environment(staging.id).live
      for write <- held, do: assert({:ok, :open} = commit(write))
    end

    test "is stored while the switch has the environments", %{job: job, writes: writes} do
      during_switch(job, fn ->
        for write <- writes, do: assert({:ok, :open} = Task.await(Task.async(write), 5_000))
      end)
    end

    # An account's own form: its table is not the environment's
    test "is stored before the content is named anew, or finds it so", %{prefix: prefix, user: user} do
      {:ok, content_id} = Registry.content_id(prefix)
      draft = Tenant.with_prefix(prefix, fn -> draft(user, user, content_id: content_id) end)
      write = hold(fn -> store(draft, [edit("name", "Typed", 1)]) end)
      rename = waiter(fn -> Registry.put_content_id(prefix, Ecto.UUID.generate()) end)
      assert {:ok, :open} = commit(write)
      assert :ok = Task.await(rename)
      assert {:error, :content_replaced} = store(draft, [edit("name", "Late", 2)])
    end
  end

  defp during_switch(job, check) do
    switch = pause_switch(job, :update)

    try do
      check.()
    after
      send(switch.pid, :resume)
      assert :ok = Task.await(switch, 10_000)
    end
  end

  defp pause_switch(job, point) do
    id = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(id, event, &__MODULE__.pause/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    switch =
      Task.async(fn ->
        Process.put(:pause_switch, point)
        EnvironmentSetLive.perform(job)
      end)

    assert_receive {:switching, _pid}, 10_000
    switch
  end

  def pause(_, _, %{source: "environments", query: "UPDATE " <> _}, parent), do: pause_at(:update, parent)
  def pause(_, _, %{query: "commit"}, parent), do: pause_at(:commit, parent)
  def pause(_, _, _, _), do: :ok

  defp pause_at(point, parent) do
    if Process.get(:pause_switch) == point do
      Process.delete(:pause_switch)
      send(parent, {:switching, self()})

      receive do
        :resume -> :ok
      after
        10_000 -> raise "switch was never released"
      end
    end
  end

  defp refused(fun) do
    error =
      assert_raise Postgrex.Error, fn ->
        Repo.transaction(fn ->
          Repo.query!("SET LOCAL lock_timeout = '150ms'")
          fun.()
          Repo.rollback(:unexpected_success)
        end)
      end

    assert error.postgres.code == :lock_not_available
  end
end

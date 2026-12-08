defmodule Brando.EnvironmentsTest do
  # Not async: sets :cache_sync_settle_ms, :environment_schema_cloner, :tenant_migrator,
  # :tenant_structure_cloner for the node; creates tenant schemas; writes the shared and tenant caches
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Environments
  alias Brando.Environments.Environment
  alias Brando.Environments.OperationLog
  alias Brando.Environments.Schema
  alias Brando.Tenant
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry
  alias Brando.Worker.EnvironmentCopy
  alias Brando.Worker.EnvironmentSetLive

  defmodule SuccessfulMigrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(site, environment) do
      send(self(), {:tenant_migrated, site.key, environment.key})
      {:ok, [20_260_816_000_001]}
    end
  end

  defmodule FailingMigrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(_site, _environment), do: {:error, :migration_broke}
  end

  defmodule SuccessfulSchemaCloner do
    @behaviour Brando.Environments.SchemaCloner

    @impl true
    def clone_schema(source_prefix, target_prefix) do
      send(self(), {:schema_cloned, source_prefix, target_prefix})
      Brando.Environments.Schema.create(target_prefix)
    end
  end

  defmodule SuccessfulStructureCloner do
    @behaviour Brando.Environments.StructureCloner

    @impl true
    def clone_structure(source_prefix, target_prefix) do
      send(self(), {:structure_cloned, source_prefix, target_prefix})
      :ok
    end
  end

  # Like pg_dump without rows: the search index table comes with its comment.
  defmodule SearchIndexStructureCloner do
    @behaviour Brando.Environments.StructureCloner

    @impl true
    def clone_structure("public", target_prefix) do
      repo = Brando.Repo.repo()

      repo.query!(~s|CREATE TABLE "#{target_prefix}".search_documents (LIKE public.search_documents INCLUDING ALL)|)

      %{rows: [[comment]]} =
        repo.query!("SELECT obj_description('public.search_documents'::regclass, 'pg_class')")

      repo.query!(~s|COMMENT ON TABLE "#{target_prefix}".search_documents IS '#{comment}'|)
      :ok
    end
  end

  defmodule RecoveringSchemaCloner do
    @behaviour Brando.Environments.SchemaCloner

    @impl true
    def clone_schema(source_prefix, target_prefix) do
      send(self(), {:schema_cloned, source_prefix, target_prefix})

      if target_prefix == Process.get(:fail_clone_target) and
           is_nil(Process.get(:target_clone_failed)) do
        Process.put(:target_clone_failed, true)
        Brando.Environments.Schema.create(target_prefix)
        {:error, :simulated_copy_failure}
      else
        Brando.Environments.Schema.create(target_prefix)
      end
    end
  end

  # What resolves the new environment's hosts while its migrations run
  defmodule HostWatchingMigrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(site, environment) do
      row = Registry.get_environment(environment.id)

      send(
        self(),
        {:hosts_while_migrating, Cache.get_env_by_domain("preview.acme.test"),
         Cache.get_redirect("www.preview.acme.test"), row.domain, row.redirect_hosts, Brando.Tenant.Cache.bound_hosts(),
         site.key}
      )

      {:ok, []}
    end
  end

  # Another environment binds the host while the migrations run
  defmodule RivalMigrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(_site, _environment) do
      {:ok, _rival} = Registry.update_environment(Process.get(:rival), Process.get(:rival_hosts), actor: :system)
      {:ok, []}
    end
  end

  # The row is deleted while the migrations run
  defmodule DeletingMigrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(_site, environment) do
      {:ok, _deleted} = Registry.delete_environment(environment)
      {:ok, []}
    end
  end

  defmodule OptionsMigrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(_site, _environment), do: {:error, :called_without_options}

    @impl true
    def migrate(_site, _environment, opts) do
      send(self(), {:migrate_options, opts})
      {:ok, []}
    end
  end

  @site_attrs %{
    name: "Acme",
    key: "acme",
    languages: ["en"],
    default_language: "en",
    status: :active,
    delivery_mode: :dynamic
  }

  setup do
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:tenant_migrator, SuccessfulMigrator)
    put_test_env(:tenant_structure_cloner, SuccessfulStructureCloner)
    put_test_env(:environment_schema_cloner, SuccessfulSchemaCloner)
    Tenant.put_prefix("tenant_unrelated-context_preview")
    Cache.clear()

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Cache.clear()
      Process.delete(:fail_clone_target)
      Process.delete(:target_clone_failed)
    end)

    {:ok, site} = Registry.create_site(@site_attrs)
    %{site: site}
  end

  test "creates a schema and migrates a named environment", %{site: site} do
    assert {:ok, %Environment{} = environment} =
             Environments.create_environment(site, %{
               name: "Spring Redesign",
               key: "spring-redesign",
               live: false
             })

    assert_received {:tenant_migrated, "acme", "spring-redesign"}
    assert Schema.exists?(Tenant.prefix(site, environment))
    assert Registry.get_environment(environment.id)
    assert Cache.get_env("acme", "spring-redesign")

    assert [%OperationLog{operation: :create, target_environment_id: environment_id}] =
             operation_logs(site)

    assert environment_id == environment.id
  end

  test "a new environment's search index was never rebuilt, whatever public's was", %{site: site} do
    put_test_env(:tenant_structure_cloner, SearchIndexStructureCloner)
    Tenant.with_prefix(nil, fn -> Brando.Search.Indexer.mark_rebuilt(~U[2026-10-01 08:30:00Z]) end)

    assert {:ok, environment} = Environments.create_environment(site, %{name: "Fresh", key: "fresh", live: false})

    prefix = Tenant.prefix(site, environment)
    assert Tenant.with_prefix(prefix, &Brando.Search.rebuilt_at/0) == nil
    assert Tenant.with_prefix(nil, &Brando.Search.rebuilt_at/0) == ~U[2026-10-01 08:30:00Z]
  end

  test "compensates the registry and schema when migrations fail", %{site: site} do
    put_test_env(:tenant_migrator, FailingMigrator)

    assert {:error, {:migration_failed, :migration_broke}} =
             Environments.create_environment(site, %{
               name: "Broken",
               key: "broken",
               live: false
             })

    refute Schema.exists?(Tenant.prefix("acme", "broken"))
    refute Registry.get_environment_by_key(site, "broken")
    refute Cache.get_env("acme", "broken")
  end

  test "deletes non-live environments but protects the live environment", %{site: site} do
    {:ok, preview} =
      Environments.create_environment(site, %{
        name: "Preview",
        key: "preview",
        live: false
      })

    {:ok, production} =
      Environments.create_environment(site, %{
        name: "Production",
        key: "production",
        live: true
      })

    assert {:error, :live_environment} = Environments.delete_environment(production)
    assert Schema.exists?(Tenant.prefix(site, production))

    assert {:ok, %Environment{id: preview_id}} = Environments.delete_environment(preview)
    assert preview_id == preview.id
    refute Schema.exists?(Tenant.prefix(site, preview))
    refute Registry.get_environment(preview.id)

    assert Enum.any?(operation_logs(site), &(&1.operation == :delete))
  end

  test "records the actor and note for create and delete operations", %{site: site} do
    creator = Brando.Factory.insert(:random_user)

    assert {:ok, environment} =
             Environments.create_environment(
               site,
               %{name: "Audited", key: "audited", live: false},
               creator: creator,
               note: "Created from environment manager"
             )

    assert {:ok, _deleted} =
             Environments.delete_environment(environment,
               creator: creator,
               note: "Cancelled launch"
             )

    assert [
             %OperationLog{
               operation: :create,
               creator_id: creator_id,
               note: "Created from environment manager"
             },
             %OperationLog{
               operation: :delete,
               creator_id: creator_id,
               note: "Cancelled launch"
             }
           ] = operation_logs(site)

    assert creator_id == creator.id
  end

  test "sets one environment live atomically and refreshes routing cache", %{site: site} do
    {:ok, production} =
      Environments.create_environment(site, %{
        name: "Production",
        key: "production",
        live: true
      })

    {:ok, staging} =
      Environments.create_environment(site, %{
        name: "Staging",
        key: "staging",
        live: false
      })

    assert {:ok, %Environment{id: staging_id, live: true}} = Environments.set_live(staging)
    assert staging_id == staging.id
    assert %Environment{id: ^staging_id} = Cache.get_live_env("acme")
    refute Registry.get_environment(production.id).live
    assert Registry.get_environment(staging.id).live

    # The original struct is stale (`live: true`) after the first switch. The
    # operation must consult public registry state and still switch it back.
    assert {:ok, %Environment{id: production_id, live: true}} =
             Environments.set_live(production)

    assert production_id == production.id
    assert %Environment{id: ^production_id} = Cache.get_live_env("acme")
    assert Enum.count(operation_logs(site), &(&1.operation == :set_live)) == 2
    assert Enum.count(Environments.list_archives(site), &(&1.operation == :set_live)) == 2
  end

  test "stale structs cannot delete the current live environment", %{site: site} do
    {:ok, production} =
      Environments.create_environment(site, %{
        name: "Production",
        key: "production",
        live: true
      })

    stale_non_live = %{production | live: false}

    assert {:error, :live_environment} = Environments.delete_environment(stale_non_live)
    assert Schema.exists?(Tenant.prefix(site, production))
    assert Registry.get_environment(production.id)
  end

  test "migrates every environment for a site or installation", %{site: site} do
    {:ok, first} =
      Environments.create_environment(site, %{name: "One", key: "one", live: true})

    {:ok, second} =
      Environments.create_environment(site, %{name: "Two", key: "two", live: false})

    assert {:ok, site_results} = Environments.migrate_site(site)
    assert Enum.map(site_results, &elem(&1, 0).id) == [first.id, second.id]

    assert {:ok, all_results} = Environments.migrate_all()
    assert Enum.map(all_results, &elem(&1, 0).id) == [first.id, second.id]
  end

  test "archives the target before copying and supports pruning", %{site: site} do
    {:ok, source} =
      Environments.create_environment(site, %{name: "Source", key: "source", live: true})

    {:ok, target} =
      Environments.create_environment(site, %{name: "Target", key: "target", live: false})

    assert {:ok, %{archive_schema: archive_schema, target: copied_target}} =
             Environments.copy_environment(source, target, note: "Approved release")

    assert copied_target.id == target.id
    assert Schema.exists?(archive_schema)
    assert Schema.exists?(Tenant.prefix(site, target))

    assert [%{schema: ^archive_schema, operation: :copy, note: "Approved release"}] =
             Environments.list_archives(site)

    # The note is only ever written to the log, so the screen reads it back here.
    assert [%OperationLog{operation: :copy, note: "Approved release"} | _] =
             Environments.list_operation_logs(site)

    assert Enum.count(Environments.list_operation_logs(site, 1)) == 1

    assert [%OperationLog{operation: :copy, note: "Approved release"}] =
             Enum.filter(operation_logs(site), &(&1.operation == :copy))

    assert {:ok, [^archive_schema]} = Environments.prune_archives(site, 0)
    refute Schema.exists?(archive_schema)
    assert Environments.list_archives(site) == []
  end

  test "restores the target archive when a copy fails", %{site: site} do
    put_test_env(:environment_schema_cloner, RecoveringSchemaCloner)

    {:ok, source} =
      Environments.create_environment(site, %{name: "Source", key: "source", live: true})

    {:ok, target} =
      Environments.create_environment(site, %{name: "Target", key: "target", live: false})

    target_prefix = Tenant.prefix(site, target)
    Process.put(:fail_clone_target, target_prefix)

    assert {:error, {:copy_failed, :simulated_copy_failure, :ok}} =
             Environments.copy_environment(source, target)

    assert Schema.exists?(target_prefix)
    assert [%{schema: archive_schema}] = Environments.list_archives(site)
    assert Schema.exists?(archive_schema)
    refute Enum.any?(operation_logs(site), &(&1.operation == :copy))
  end

  test "restores the newest archive as a new non-live environment", %{site: site} do
    {:ok, source} =
      Environments.create_environment(site, %{name: "Source", key: "source", live: true})

    {:ok, target} =
      Environments.create_environment(site, %{name: "Target", key: "target", live: false})

    assert {:ok, %{archive_schema: archive_schema}} =
             Environments.copy_environment(source, target)

    assert {:ok, %Environment{live: false} = restored} =
             Environments.rollback(site, note: "Restore checkpoint")

    assert String.starts_with?(restored.key, "rollback-")
    assert Schema.exists?(Tenant.prefix(site, restored))

    assert [%OperationLog{archive_schema: ^archive_schema, note: "Restore checkpoint"}] =
             Enum.filter(operation_logs(site), &(&1.operation == :rollback))
  end

  test "restores a chosen archive and refuses one that is not the site's", %{site: site} do
    {:ok, source} =
      Environments.create_environment(site, %{name: "Source", key: "source", live: true})

    {:ok, target} =
      Environments.create_environment(site, %{name: "Target", key: "target", live: false})

    assert {:ok, %{archive_schema: first_archive}} =
             Environments.copy_environment(source, target, note: "First checkpoint")

    assert {:ok, %{archive_schema: second_archive}} =
             Environments.copy_environment(source, target, note: "Second checkpoint")

    refute first_archive == second_archive

    # Without a schema the newest wins; naming one reaches past it.
    assert {:ok, %Environment{} = restored} =
             Environments.rollback(site, archive_schema: first_archive)

    assert Schema.exists?(Tenant.prefix(site, restored))

    assert [%OperationLog{archive_schema: ^first_archive}] =
             Enum.filter(operation_logs(site), &(&1.operation == :rollback))

    assert {:error, :archive_not_found} =
             Environments.rollback(site, archive_schema: "tenant_other-site_production_archive_1")
  end

  test "schedules, lists, and cancels environment operations", %{site: site} do
    {:ok, source} =
      Environments.create_environment(site, %{name: "Source", key: "source", live: true})

    {:ok, target} =
      Environments.create_environment(site, %{name: "Target", key: "target", live: false})

    scheduled_at = DateTime.add(DateTime.utc_now(), 3600, :second)

    {copy_job, live_job} =
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, copy_job} =
                 Environments.schedule_copy(source, target, scheduled_at, note: "Nightly release")

        assert {:ok, live_job} = Environments.schedule_set_live(target, scheduled_at)
        {copy_job, live_job}
      end)

    assert copy_job.worker == Oban.Worker.to_string(EnvironmentCopy)
    assert live_job.worker == Oban.Worker.to_string(EnvironmentSetLive)

    assert Enum.map(Environments.list_scheduled_operations(site), & &1.id) ==
             [copy_job.id, live_job.id]

    assert :ok =
             Oban.Testing.with_testing_mode(:manual, fn ->
               Environments.cancel_scheduled_operation(site, copy_job.id)
             end)

    assert Enum.map(Environments.list_scheduled_operations(site), & &1.id) == [live_job.id]
  end

  test "scheduled workers execute through the environment lifecycle API", %{site: site} do
    {:ok, source} =
      Environments.create_environment(site, %{name: "Source", key: "source", live: true})

    {:ok, target} =
      Environments.create_environment(site, %{name: "Target", key: "target", live: false})

    assert :ok =
             EnvironmentCopy.perform(%Oban.Job{
               args: %{
                 "source_environment_id" => source.id,
                 "target_environment_id" => target.id,
                 "note" => "Scheduled copy"
               }
             })

    assert :ok =
             EnvironmentSetLive.perform(%Oban.Job{
               args: %{"environment_id" => target.id, "note" => "Scheduled promotion"}
             })

    assert Registry.get_environment(target.id).live
  end

  test "a scheduled live switch refreshes routing on every node", %{site: site} do
    {:ok, _live} = Environments.create_environment(site, %{name: "Live", key: "live", live: true})
    {:ok, target} = Environments.create_environment(site, %{name: "Target", key: "target", live: false})
    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.CacheSync.topic())

    assert :ok = EnvironmentSetLive.perform(%Oban.Job{args: %{"environment_id" => target.id}})

    assert_received {:brando_cache_sync, _origin, {Cache, :registry}}
    assert %Environment{key: "target"} = Cache.get_live_env("acme")
  end

  describe "a scheduled operation, when it runs" do
    setup %{site: site} do
      {:ok, source} = Environments.create_environment(site, %{name: "Source", key: "source", live: true})
      {:ok, target} = Environments.create_environment(site, %{name: "Target", key: "target", live: false})
      scheduler = Brando.Factory.insert(:random_user, role: :editor)
      {:ok, _} = Brando.Tenant.Access.grant(scheduler, site, :admin)
      %{source: source, target: target, scheduler: scheduler}
    end

    defp set_live(target, scheduler),
      do: EnvironmentSetLive.perform(%Oban.Job{args: %{"environment_id" => target.id, "creator_id" => scheduler.id}})

    defp copy(source, target, scheduler),
      do:
        EnvironmentCopy.perform(%Oban.Job{
          args: %{
            "source_environment_id" => source.id,
            "target_environment_id" => target.id,
            "creator_id" => scheduler.id
          }
        })

    test "runs while whoever scheduled it may still manage the site", ctx do
      assert :ok = copy(ctx.source, ctx.target, ctx.scheduler)
      assert :ok = set_live(ctx.target, ctx.scheduler)
      assert Registry.get_environment(ctx.target.id).live
    end

    test "is cancelled once they may not", %{site: site} = ctx do
      {:ok, _} = Brando.Tenant.Access.grant(ctx.scheduler, site, :editor)

      assert {:cancel, :scheduler_not_authorized} = copy(ctx.source, ctx.target, ctx.scheduler)
      assert {:cancel, :scheduler_not_authorized} = set_live(ctx.target, ctx.scheduler)
      refute Registry.get_environment(ctx.target.id).live
      refute_received {:schema_cloned, _, _}
    end

    test "is cancelled when their account is disabled or deleted", ctx do
      Brando.Repo.update_all(from_user(ctx.scheduler), set: [active: false])
      assert {:cancel, :scheduler_not_authorized} = set_live(ctx.target, ctx.scheduler)

      Brando.Repo.update_all(from_user(ctx.scheduler), set: [active: true, deleted_at: DateTime.utc_now()])
      assert {:cancel, :scheduler_not_authorized} = set_live(ctx.target, ctx.scheduler)
      refute Registry.get_environment(ctx.target.id).live
    end

    # Oban prunes a cancelled job within minutes; the operation log keeps it
    test "once cancelled, is in the operation log with who scheduled it", %{site: site} = ctx do
      Phoenix.PubSub.subscribe(Brando.pubsub(), Environments.topic(site.id))
      site_id = site.id
      scheduler_id = ctx.scheduler.id
      target_id = ctx.target.id

      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, _job} =
          %{site_id: site.id, environment_id: ctx.target.id, creator_id: ctx.scheduler.id, note: "Friday release"}
          |> EnvironmentSetLive.new()
          |> Oban.insert()

        {:ok, _} = Brando.Tenant.Access.grant(ctx.scheduler, site, :editor)
        assert %{cancelled: 1} = Oban.drain_queue(queue: :environment_operations)
      end)

      assert [
               %OperationLog{
                 operation: :set_live,
                 cancelled_reason: :scheduler_not_authorized,
                 creator_id: ^scheduler_id,
                 target_environment_id: ^target_id,
                 note: "Friday release"
               }
             ] = Enum.filter(operation_logs(site), & &1.cancelled_reason)

      assert Environments.list_scheduled_operations(site) == []
      assert_received {:environments_updated, ^site_id}
      refute Registry.get_environment(ctx.target.id).live
    end

    test "a cancelled copy of a deleted account is logged without them", %{site: site} = ctx do
      source_id = ctx.source.id

      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, _job} =
          %{
            site_id: site.id,
            source_environment_id: ctx.source.id,
            target_environment_id: ctx.target.id,
            creator_id: ctx.scheduler.id
          }
          |> EnvironmentCopy.new()
          |> Oban.insert()

        Brando.Repo.delete_all(from_user(ctx.scheduler))
        assert %{cancelled: 1} = Oban.drain_queue(queue: :environment_operations)
      end)

      assert [%OperationLog{operation: :copy, source_environment_id: ^source_id, creator_id: nil}] =
               Enum.filter(operation_logs(site), & &1.cancelled_reason)
    end

    # Until Oban marks it cancelled, a job the worker has cancelled is not pending
    test "a job being cancelled is no longer listed as pending", %{site: site} = ctx do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, job} = Environments.schedule_set_live(ctx.target, DateTime.add(DateTime.utc_now(), 3600, :second))
        Brando.Repo.update_all(from_job(job), [set: [state: "executing", attempt: 1]], prefix: "public")
        assert [_] = Environments.list_scheduled_operations(site)

        assert {:cancel, :scheduler_not_authorized} =
                 Environments.cancel_unauthorized(%{job | attempt: 1}, :set_live, ctx.target)

        assert Environments.list_scheduled_operations(site) == []

        # Rescued or retried by hand, it is pending again, and running again
        Brando.Repo.update_all(from_job(job), [set: [state: "available"]], prefix: "public")
        assert [%{id: job_id}] = Environments.list_scheduled_operations(site)
        assert job_id == job.id

        Brando.Repo.update_all(from_job(job), [set: [state: "executing", attempt: 2]], prefix: "public")
        assert [%{id: ^job_id}] = Environments.list_scheduled_operations(site)
      end)
    end

    test "an operation cancelled by hand is not logged as cancelled", %{site: site} = ctx do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, job} = Environments.schedule_set_live(ctx.target, DateTime.add(DateTime.utc_now(), 3600, :second))
        :ok = Environments.cancel_scheduled_operation(site, job.id)
      end)

      assert Enum.filter(operation_logs(site), & &1.cancelled_reason) == []
    end

    test "with one site, takes an admin or superuser", %{site: site} do
      put_test_env(:tenancy_mode, :single)
      admin = Brando.Factory.insert(:random_user, role: :admin)
      demoted = Brando.Factory.insert(:random_user, role: :editor)

      assert Environments.scheduler_authorized?(admin.id, site.id)
      refute Environments.scheduler_authorized?(demoted.id, site.id)
      assert Environments.scheduler_authorized?(nil, site.id)
    end
  end

  describe "an environment's hosts" do
    @hosts %{domain: "preview.acme.test", redirect_hosts: ["www.preview.acme.test"]}

    defp create_preview(site, attrs \\ %{}),
      do: Environments.create_environment(site, Map.merge(%{name: "Preview", key: "preview"}, attrs), actor: :system)

    defp other_environment(site, hosts) do
      {:ok, other} =
        Registry.create_environment(site, Map.merge(%{name: "Other", key: "other"}, hosts), actor: :system)

      other
    end

    test "are bound once its schema is migrated", %{site: site} do
      put_test_env(:tenant_migrator, HostWatchingMigrator)

      assert {:ok, %Environment{domain: "preview.acme.test", redirect_hosts: ["www.preview.acme.test"]} = preview} =
               create_preview(site, @hosts)

      assert_received {:hosts_while_migrating, nil, nil, nil, [], bound, "acme"}
      refute "preview.acme.test" in bound

      assert {_site, %Environment{id: id}} = Cache.get_env_by_domain("preview.acme.test")
      assert id == preview.id
      assert {_site, %Environment{id: ^id}} = Cache.get_redirect("www.preview.acme.test")
      assert Registry.get_environment(id).domain == "preview.acme.test"
    end

    test "that another environment binds are refused before any schema work", %{site: site} do
      other_environment(site, %{domain: "taken.acme.test", redirect_hosts: ["www.taken.acme.test"]})

      for {attrs, field} <- [
            {%{domain: "taken.acme.test"}, :domain},
            {%{domain: "www.taken.acme.test"}, :domain},
            {%{domain: "fresh.acme.test", redirect_hosts: ["taken.acme.test"]}, :redirect_hosts},
            {%{domain: "fresh.acme.test", redirect_hosts: ["www.taken.acme.test"]}, :redirect_hosts}
          ] do
        assert {:error, %Ecto.Changeset{action: :insert} = changeset} = create_preview(site, attrs)
        assert changeset.errors[field], inspect(attrs)
        refute_received {:structure_cloned, _source, _target}
        refute_received {:tenant_migrated, _site, _environment}
        refute Schema.exists?(Tenant.prefix(site.key, "preview"))
        refute Registry.get_environment_by_key(site, "preview")
      end
    end

    test "a refusal of who may bind them comes before any schema work", %{site: site} do
      editor = Brando.Factory.insert(:random_user, role: :editor)
      {:ok, _} = Brando.Tenant.Access.grant(editor, site, :admin)

      assert {:error, changeset} =
               Environments.create_environment(site, Map.merge(%{name: "Preview", key: "preview"}, @hosts),
                 creator: editor
               )

      assert changeset.errors[:domain]
      refute_received {:structure_cloned, _source, _target}
      refute Registry.get_environment_by_key(site, "preview")
    end

    test "bound by another write while the migrations ran undo the create", %{site: site} do
      Process.put(:rival, other_environment(site, %{domain: "other.acme.test"}))
      Process.put(:rival_hosts, %{domain: "preview.acme.test"})
      put_test_env(:tenant_migrator, RivalMigrator)

      assert {:error, %Ecto.Changeset{} = changeset} = create_preview(site, @hosts)
      assert changeset.errors[:domain]

      refute Schema.exists?(Tenant.prefix(site.key, "preview"))
      refute Registry.get_environment_by_key(site, "preview")
      refute Cache.get_env("acme", "preview")
      assert {_site, %Environment{key: "other"}} = Cache.get_env_by_domain("preview.acme.test")
      refute Cache.get_redirect("www.preview.acme.test")
    end

    test "a redirect host bound by another write while the migrations ran undoes the create", %{site: site} do
      Process.put(:rival, other_environment(site, %{domain: "other.acme.test"}))
      Process.put(:rival_hosts, %{redirect_hosts: ["www.preview.acme.test"]})
      put_test_env(:tenant_migrator, RivalMigrator)

      assert {:error, %Ecto.Changeset{} = changeset} = create_preview(site, @hosts)
      assert changeset.errors[:redirect_hosts]
      refute Registry.get_environment_by_key(site, "preview")
      refute Cache.get_env_by_domain("preview.acme.test")
    end

    test "whose row was deleted while the migrations ran fail the create and drop its schema", %{site: site} do
      put_test_env(:tenant_migrator, DeletingMigrator)

      assert {:error, :environment_not_found} = create_preview(site, @hosts)

      refute Schema.exists?(Tenant.prefix(site.key, "preview"))
      refute Registry.get_environment_by_key(site, "preview")
      refute Cache.get_env_by_domain("preview.acme.test")
    end

    test "a failed migration leaves none bound and nothing in the cache", %{site: site} do
      put_test_env(:tenant_migrator, FailingMigrator)

      assert {:error, {:migration_failed, :migration_broke}} = create_preview(site, @hosts)

      refute Registry.get_environment_by_key(site, "preview")
      refute Cache.get_env("acme", "preview")
      refute Cache.get_env_by_domain("preview.acme.test")
      refute Cache.get_redirect("www.preview.acme.test")
      assert Cache.bound_hosts() == []
    end

    test "a delete releases them before the schema goes", %{site: site} do
      put_test_env(:cache_sync_settle_ms, 0)
      {:ok, preview} = create_preview(site, @hosts)

      assert {:ok, _deleted} = Environments.delete_environment(preview)

      refute Cache.get_env_by_domain("preview.acme.test")
      refute Cache.get_redirect("www.preview.acme.test")
      refute Schema.exists?(Tenant.prefix(site, preview))
      # Free for another environment
      assert %Environment{} = other_environment(site, @hosts)
    end

    test "a delete waits for the other nodes also when the environment binds none now", %{site: site} do
      assert Process.whereis(Brando.CacheSync)
      put_test_env(:cache_sync_settle_ms, 200)
      {:ok, preview} = create_preview(site)

      {elapsed, {:ok, _deleted}} = :timer.tc(fn -> Environments.delete_environment(preview) end, :millisecond)
      assert elapsed >= 200
    end

    test "release_hosts/1 is refused while this node's cache resolves a host after a refresh", %{site: site} do
      {:ok, preview} = create_preview(site, @hosts)

      # As a node whose copy is behind the row: its struct binds nothing
      assert {:error, {:hosts_still_resolve, hosts}} =
               Environments.release_hosts([%{preview | domain: nil, redirect_hosts: []}])

      assert Enum.sort(hosts) == ["preview.acme.test", "www.preview.acme.test"]
    end

    test "the migrations run at debug level", %{site: site} do
      put_test_env(:tenant_migrator, OptionsMigrator)

      assert {:ok, _preview} = create_preview(site)
      assert_received {:migrate_options, [log: :debug]}
    end
  end

  defp from_job(job) do
    import Ecto.Query, only: [from: 2]
    from(j in Oban.Job, where: j.id == ^job.id)
  end

  defp from_user(user) do
    import Ecto.Query, only: [from: 2]
    from(u in Brando.Users.User, where: u.id == ^user.id)
  end

  defp operation_logs(site) do
    import Ecto.Query, only: [from: 2]

    from(log in OperationLog,
      where: log.site_id == ^site.id,
      order_by: [asc: log.id]
    )
    |> Brando.Repo.all(prefix: "public")
  end
end

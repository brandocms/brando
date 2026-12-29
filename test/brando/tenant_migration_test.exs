defmodule Brando.TenantMigrationTest do
  # Not async: sets :environment_schema_cloner, :media_path, :sites_path, :tenant_migrator and 1
  # more for the node; creates tenant schemas; writes the shared and tenant caches
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Drafts
  alias Brando.Environments.Schema
  alias Brando.Sites.Lockdown
  alias Brando.Tenant.Migration
  alias Brando.Tenant.Registry
  alias Brando.Test.RecoveryDrafts

  defmodule Migrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(_site, _environment), do: {:ok, [20_260_816_000_001]}
  end

  defmodule SchemaCloner do
    @behaviour Brando.Environments.SchemaCloner

    @impl true
    def clone_schema(_source_prefix, target_prefix), do: Schema.create(target_prefix)
  end

  defmodule StructureCloner do
    @behaviour Brando.Environments.StructureCloner

    @impl true
    def clone_structure(_source_prefix, _target_prefix), do: :ok
  end

  defmodule PublicMigrator do
    @behaviour Brando.Tenant.PublicDataMigrator

    @impl true
    def migrate(source_prefix, target_prefix) do
      send(self(), {:public_data_migrated, source_prefix, target_prefix})
      :ok
    end
  end

  defmodule FailingPublicMigrator do
    @behaviour Brando.Tenant.PublicDataMigrator

    @impl true
    def migrate(_source_prefix, _target_prefix), do: {:error, :public_copy_failed}
  end

  defmodule RaisingPublicMigrator do
    @behaviour Brando.Tenant.PublicDataMigrator

    @impl true
    def migrate(_source_prefix, _target_prefix), do: raise("copy blew up")
  end

  defmodule RelocatingPublicMigrator do
    @behaviour Brando.Tenant.PublicDataMigrator

    @impl true
    def migrate(source_prefix, target_prefix) do
      send(self(), {:public_data_migrated, source_prefix, target_prefix})
      :ok
    end

    @impl true
    def relocates?, do: true
  end

  defmodule FailingRelocatingPublicMigrator do
    @behaviour Brando.Tenant.PublicDataMigrator

    @impl true
    def migrate(_source_prefix, _target_prefix), do: {:error, :public_copy_failed}

    @impl true
    def relocates?, do: true
  end

  defmodule FailingMediaMigrator do
    @behaviour Brando.Tenant.PublicMediaMigrator

    @impl true
    def migrate(_site), do: {:error, :media_copy_failed}
  end

  defmodule RaisingMediaMigrator do
    @behaviour Brando.Tenant.PublicMediaMigrator

    @impl true
    def migrate(_site), do: raise("media blew up")
  end

  setup do
    put_test_env(:router_module, Brando.Test.LockdownRouter)
    root = Path.join(System.tmp_dir!(), "brando-tenant-migration-#{System.unique_integer([:positive])}")
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:tenant_migrator, Migrator)
    put_test_env(:tenant_structure_cloner, StructureCloner)
    put_test_env(:environment_schema_cloner, SchemaCloner)
    put_test_env(:media_path, Path.join(root, "media"))
    put_test_env(:sites_path, Path.join(root, "sites"))
    Brando.Tenant.Cache.clear()

    on_exit(fn ->
      File.rm_rf(root)
      Brando.Tenant.put_prefix(nil)
      Brando.Tenant.Cache.clear()
    end)

    creator = Brando.Factory.insert(:random_user, role: :superuser)
    %{creator: creator}
  end

  defp lock_standalone(creator) do
    put_test_env(:tenancy_mode, :none)
    put_test_env(:lockdown_password, "fixture-visitor")
    put_test_env(:lockdown, true)
    :ok = Lockdown.set_enabled(Brando.Authorization.Scope.standalone(creator), true)
    put_test_env(:lockdown, false)
    put_test_env(:tenancy_mode, :multi)
    Lockdown.id(nil)
  end

  test "a failed copy preserves standalone protection and the retry locks only the converted site", %{creator: creator} do
    original = lock_standalone(creator)
    attrs = site_attrs("protected")

    assert {:error, {:public_migration_failed, _, :ok}} =
             Migration.migrate_public(attrs, creator, public_data_migrator: FailingPublicMigrator)

    assert Lockdown.id(nil) == original

    assert {:ok, site} = Migration.migrate_public(attrs, creator, public_data_migrator: PublicMigrator)
    assert Lockdown.id(site.id)
    refute Lockdown.id(site.id) == original
    put_test_env(:tenancy_mode, :single)
    put_test_env(:site_key, site.key)
    visitor = :get |> Plug.Test.conn("/") |> Plug.Test.init_test_session(%{}) |> Brando.Test.LockdownRouter.call([])
    assert redirected_to(visitor) == "/visitor"
    put_test_env(:tenancy_mode, :multi)
    {:ok, other} = Registry.create_site(site_attrs("other"))
    refute Lockdown.id(other.id)
  end

  test "copies public content into Production before creating Staging", %{creator: creator} do
    legacy_file = Path.join([Brando.config(:media_path), "images", "legacy.txt"])
    File.mkdir_p!(Path.dirname(legacy_file))
    File.write!(legacy_file, "legacy media")

    assert {:ok, site} =
             Migration.migrate_public(site_attrs("legacy-migration"), creator, public_data_migrator: PublicMigrator)

    assert_received {:public_data_migrated, "public", "tenant_legacy-migration_production"}

    assert Enum.map(site.environments, &{&1.key, &1.live}) |> Enum.sort() ==
             [{"production", true}, {"staging", false}]

    assert Schema.exists?("tenant_legacy-migration_production")
    assert Schema.exists?("tenant_legacy-migration_staging")

    assert File.read!(Path.join([Brando.config(:media_path), site.key, "images", "legacy.txt"])) ==
             "legacy media"

    assert File.read!(legacy_file) == "legacy media"
  end

  # Unsaved work on a record that is not in the copied schema: these stubs copy no tables
  defp unsaved!(creator) do
    {:ok, _} =
      Drafts.write(Drafts.identity(Brando.Users.User, creator.id, creator.id), Ecto.UUID.generate(), 1, %{}, "base", 0)

    draft = RecoveryDrafts.draft(creator, creator, scope: "public")
    {:ok, :open} = RecoveryDrafts.store(draft, [RecoveryDrafts.edit("name", "Unsaved", 1)])
    draft
  end

  defp unsaved_in(scope, creator) do
    identity = %{Drafts.identity(Brando.Users.User, creator.id, creator.id) | scope: scope}
    %{drafts: drafts, copies: copies} = Drafts.offers(identity)
    {length(copies), Enum.map(drafts, & &1.review_only)}
  end

  test "gives the editors' unsaved work to the site once it is whole", %{creator: creator} do
    draft = unsaved!(creator)

    assert {:error, {:public_migration_failed, :media_copy_failed, :ok}} =
             Migration.migrate_public(site_attrs("unsaved"), creator,
               public_data_migrator: PublicMigrator,
               public_media_migrator: FailingMediaMigrator
             )

    assert unsaved_in("public", creator) == {1, [false]}

    assert {:ok, _} = Migration.migrate_public(site_attrs("unsaved"), creator, public_data_migrator: PublicMigrator)
    assert unsaved_in("public", creator) == {0, []}
    # Not for review only: it was made on this content
    assert unsaved_in("tenant_unsaved_production", creator) == {1, [false]}
    assert RecoveryDrafts.values(draft) == %{"name" => "Unsaved"}
  end

  test "removes the partial site when public data copying fails", %{creator: creator} do
    assert {:error, {:public_migration_failed, :public_copy_failed, :ok}} =
             Migration.migrate_public(site_attrs("failed-legacy-migration"), creator,
               public_data_migrator: FailingPublicMigrator
             )

    refute Registry.get_site_by_key("failed-legacy-migration")
    refute Schema.exists?("tenant_failed-legacy-migration_production")
  end

  test "removes the partial tenant but preserves legacy media when media copying fails", %{creator: creator} do
    legacy_file = Path.join([Brando.config(:media_path), "files", "legacy.txt"])
    File.mkdir_p!(Path.dirname(legacy_file))
    File.write!(legacy_file, "keep me")

    assert {:error, {:public_migration_failed, :media_copy_failed, :ok}} =
             Migration.migrate_public(site_attrs("failed-media-migration"), creator,
               public_data_migrator: PublicMigrator,
               public_media_migrator: FailingMediaMigrator
             )

    refute Registry.get_site_by_key("failed-media-migration")
    assert File.read!(legacy_file) == "keep me"
    refute File.exists?(Path.join(Brando.config(:media_path), "failed-media-migration"))
  end

  test "removes the partial site under group authorization, with no scope in the process" do
    put_test_env(:authorization_mode, :groups)
    owner = Brando.Factory.insert(:random_user, role: :superuser)
    {:ok, _} = Brando.Authorization.Migration.run()
    scope = Brando.Authorization.Scope.installation(owner)

    # May create sites, not delete them
    {:ok, group} =
      Brando.Authorization.Groups.create(scope, %{name: "Site provisioners"}, [
        "brando.admin.access",
        "brando.sites.create"
      ])

    provisioner = Brando.Factory.insert(:random_user, role: :admin)
    {:ok, :ok} = Brando.Authorization.Groups.add_member(scope, group.id, provisioner.id)
    refute Brando.Authorization.Boundary.current_scope()

    assert {:error, {:public_migration_failed, :public_copy_failed, :ok}} =
             Migration.migrate_public(site_attrs("grouped-failed-migration"), provisioner,
               public_data_migrator: FailingPublicMigrator
             )

    refute Registry.get_site_by_key("grouped-failed-migration")
    refute Schema.exists?("tenant_grouped-failed-migration_production")
    refute File.exists?(Path.join(Brando.config(:media_path), "grouped-failed-migration"))
  end

  test "removes the partial site when the copy raises", %{creator: creator} do
    assert {:error, {:public_migration_failed, {:raised, message}, :ok}} =
             Migration.migrate_public(site_attrs("raising-migration"), creator,
               public_data_migrator: RaisingPublicMigrator
             )

    assert message =~ "copy blew up"
    refute Registry.get_site_by_key("raising-migration")
    refute Schema.exists?("tenant_raising-migration_production")
  end

  describe "after a migrator that relocates the content" do
    test "keeps the site and its Production schema when a later step fails", %{creator: creator} do
      unsaved!(creator)

      assert {:error, {:migration_incomplete, :media, :media_copy_failed}} =
               Migration.migrate_public(site_attrs("relocated-media"), creator,
                 public_data_migrator: RelocatingPublicMigrator,
                 public_media_migrator: FailingMediaMigrator
               )

      assert_received {:public_data_migrated, "public", "tenant_relocated-media_production"}
      assert %{} = Registry.get_site_by_key("relocated-media")
      assert Schema.exists?("tenant_relocated-media_production")
      # With the entries, which are nowhere else
      assert unsaved_in("tenant_relocated-media_production", creator) == {1, [false]}
    end

    test "the task says where the content is and how to finish, and its commands do", %{creator: creator} do
      lock_standalone(creator)
      legacy_file = Path.join([Brando.config(:media_path), "images", "legacy.txt"])
      File.mkdir_p!(Path.dirname(legacy_file))
      File.write!(legacy_file, "legacy media")

      assert {:error, reason} =
               Migration.migrate_public(site_attrs("relocated-finish"), creator,
                 public_data_migrator: RelocatingPublicMigrator,
                 public_media_migrator: FailingMediaMigrator
               )

      site = Registry.get_site_by_key("relocated-finish")
      assert lock_id = Lockdown.id(site.id)
      message = Mix.Tasks.Brando.MigrateToTenant.failure_message("relocated-finish", reason)
      assert message =~ "Copying the media failed: :media_copy_failed"
      assert message =~ "now lives in the schema tenant_relocated-finish_production"
      refute message =~ "removed"

      [_, command] = Regex.run(~r/mix run -e '(.*)'/s, message)
      Code.eval_string(command)

      site = Registry.get_site_by_key("relocated-finish")
      assert Lockdown.id(site.id) == lock_id
      assert Enum.map(site.environments, & &1.key) |> Enum.sort() == ["production", "staging"]
      assert File.read!(Path.join([Brando.config(:media_path), site.key, "images", "legacy.txt"])) == "legacy media"
    end

    # Creating Staging failed after its row was written and its schema dropped
    test "its commands replace a Staging row that a failed run left without a schema", %{creator: creator} do
      assert {:error, reason} =
               Migration.migrate_public(site_attrs("relocated-row"), creator,
                 public_data_migrator: RelocatingPublicMigrator,
                 public_media_migrator: FailingMediaMigrator
               )

      site = Registry.get_site_by_key("relocated-row")
      {:ok, left} = Registry.create_environment(site, %{name: "Staging", key: "staging", live: false})
      refute Schema.exists?("tenant_relocated-row_staging")

      message = Mix.Tasks.Brando.MigrateToTenant.failure_message("relocated-row", reason)
      [_, command] = Regex.run(~r/mix run -e '(.*)'/s, message)
      Code.eval_string(command)

      staging = Registry.get_environment_by_key(Registry.get_site_by_key("relocated-row"), "staging")
      assert staging.id != left.id
      assert Schema.exists?("tenant_relocated-row_staging")
    end

    test "keeps the site when a later step raises", %{creator: creator} do
      assert {:error, {:migration_incomplete, :media, {:raised, message}}} =
               Migration.migrate_public(site_attrs("relocated-raise"), creator,
                 public_data_migrator: RelocatingPublicMigrator,
                 public_media_migrator: RaisingMediaMigrator
               )

      assert message =~ "media blew up"
      assert Registry.get_site_by_key("relocated-raise")
      assert Schema.exists?("tenant_relocated-raise_production")
    end

    test "removes the site when the relocation itself fails", %{creator: creator} do
      assert {:error, {:public_migration_failed, :public_copy_failed, :ok}} =
               Migration.migrate_public(site_attrs("relocation-failed"), creator,
                 public_data_migrator: FailingRelocatingPublicMigrator
               )

      refute Registry.get_site_by_key("relocation-failed")
    end
  end

  defp site_attrs(key) do
    %{
      name: "Legacy",
      key: key,
      languages: ["en"],
      default_language: "en",
      status: :active,
      delivery_mode: :dynamic
    }
  end
end

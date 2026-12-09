defmodule Brando.Translations.QueueSyncsTenancyTest do
  # `mix brando.translations.resync` with tenancy: each environment's groups
  # are queued under its prefix, and group ids repeat across prefixes.
  # Not async: sets :environment_schema_cloner, :media_path, :sites_path, :tenant_migrator and 1
  # more for the node; creates tenant schemas; writes the shared and tenant caches; sets an
  # authorization or tenancy mode for the node
  use Brando.ConnCase, async: false

  @moduletag :capture_log

  alias Brando.Repo
  alias Brando.SyncTest.Article
  alias Brando.Tenant
  alias Brando.Translations
  alias Brando.Translations.Group
  alias Brando.Translations.Member

  @production "tenant_acme_production"
  @staging "tenant_acme_staging"

  defmodule Migrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(_site, _environment), do: {:ok, []}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "brando-queue-syncs-#{System.unique_integer([:positive])}")
    put_test_env(:media_path, Path.join(root, "media"))
    put_test_env(:sites_path, Path.join(root, "sites"))
    put_test_env(:tenant_migrator, Migrator)
    put_test_env(:tenant_structure_cloner, Brando.TenantCloners)
    put_test_env(:environment_schema_cloner, Brando.TenantCloners)
    put_test_env(:tenancy_mode, :multi, global: true)
    put_test_env(:authorization_mode, :legacy, global: true)
    Tenant.put_prefix(nil)
    Tenant.Cache.clear()

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Tenant.Cache.clear()
      File.rm_rf(root)
    end)

    user = Brando.Factory.insert(:random_user, role: :superuser, avatar: nil)

    {:ok, _site} =
      Tenant.Setup.create_site(
        %{name: "Acme", key: "acme", languages: ["en"], default_language: "en", status: :active},
        user,
        environments: [
          %{name: "Production", key: "production", live: true},
          %{name: "Staging", key: "staging", live: false}
        ],
        seed: false
      )

    :ok
  end

  defp group_with_translation!(group_id, synchronized) do
    type = to_string(Article)
    Repo.insert!(%Group{id: group_id, entry_type: type})

    Repo.insert!(%Member{
      group_id: group_id,
      entry_type: type,
      entry_id: group_id * 10 + 1,
      language: "no",
      role: :source
    })

    Repo.insert!(%Member{
      group_id: group_id,
      entry_type: type,
      entry_id: group_id * 10 + 2,
      language: "en",
      role: :target,
      synchronized: synchronized
    })
  end

  test "queues each environment's groups under its prefix" do
    Tenant.with_prefix(@production, fn -> group_with_translation!(7, true) end)

    Tenant.with_prefix(@staging, fn ->
      group_with_translation!(7, true)
      group_with_translation!(8, false)
    end)

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert Enum.sort(Translations.queue_syncs()) == [{@production, 1}, {@staging, 1}]

      assert all_enqueued(worker: Brando.Worker.TranslationSync)
             |> Enum.map(&{&1.args["group_id"], &1.args["tenant_prefix"]})
             |> Enum.sort() == [{7, @production}, {7, @staging}]
    end)
  end
end

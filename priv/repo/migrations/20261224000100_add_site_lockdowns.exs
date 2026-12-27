defmodule BrandoIntegration.Repo.Migrations.AddSiteLockdowns do
  use Ecto.Migration

  # One row while a site is locked, shared by all its environments.
  # Without tenancy the one site has no registry id.
  def up do
    create_if_not_exists table(:site_lockdowns, prefix: "public") do
      add :site_id, references(:sites, on_delete: :delete_all, prefix: "public")
    end

    create_if_not_exists unique_index(:site_lockdowns, ["coalesce(site_id, 0)"],
                           name: :site_lockdowns_site_index,
                           prefix: "public"
                         )
  end

  def down, do: drop_if_exists(table(:site_lockdowns, prefix: "public"))
end

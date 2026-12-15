defmodule BrandoIntegration.Repo.Migrations.AddImageDelivery do
  use Ecto.Migration

  def change do
    alter table(:images) do
      add :delivery, :map
    end
  end
end

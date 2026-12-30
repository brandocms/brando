defmodule BrandoIntegration.Repo.Migrations.AddPlansToRowstestTourStops do
  use Ecto.Migration

  @moduledoc "A second gallery in a row (`BrandoAdmin.GalleryPlacementsTest`)."

  def change do
    alter table(:rowstest_tour_stops) do
      add :plans_id, references(:galleries, on_delete: :nilify_all)
    end
  end
end

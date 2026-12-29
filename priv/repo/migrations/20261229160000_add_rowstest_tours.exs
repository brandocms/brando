defmodule BrandoIntegration.Repo.Migrations.AddRowstestTours do
  use Ecto.Migration

  @moduledoc """
  An entry with every shape of association rows
  (`BrandoAdmin.AssociationRowSequencesTest`).
  """

  def change do
    create table(:rowstest_tours) do
      add :title, :text
    end

    create table(:rowstest_tour_stops) do
      add :tour_id, references(:rowstest_tours, on_delete: :delete_all)
      add :label, :text
      add :minutes, :integer
      add :note, :jsonb
      add :cover_id, references(:images, on_delete: :nilify_all)
      add :photos_id, references(:galleries, on_delete: :nilify_all)
      add :sequence, :integer
    end

    create table(:rowstest_tour_stop_modules) do
      add :stop_id, references(:rowstest_tour_stops, on_delete: :delete_all)
      add :module_id, references(:content_modules, on_delete: :delete_all)
      add :sequence, :integer
    end

    create table(:rowstest_tour_guides) do
      add :tour_id, references(:rowstest_tours, on_delete: :delete_all)
      add :name, :text
      add :phone, :text
    end

    create unique_index(:rowstest_tour_guides, [:tour_id])

    create table(:rowstest_tour_modules) do
      add :tour_id, references(:rowstest_tours, on_delete: :delete_all)
      add :module_id, references(:content_modules, on_delete: :delete_all)
      add :sequence, :integer
    end

    create table(:rowstest_tours_palettes, primary_key: false) do
      add :tour_id, references(:rowstest_tours, on_delete: :delete_all)
      add :palette_id, references(:content_palettes, on_delete: :delete_all)
    end

    create table(:rowstest_tours_related_entries_identifiers) do
      add :parent_id, references(:rowstest_tours, on_delete: :delete_all)
      add :identifier_id, references(:content_identifiers, on_delete: :delete_all)
      add :sequence, :integer
      timestamps()
    end

    create unique_index(:rowstest_tours_related_entries_identifiers, [:parent_id, :identifier_id])
  end
end

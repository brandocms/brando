defmodule BrandoIntegration.Repo.Migrations.AddRedactedtestStations do
  use Ecto.Migration

  @moduledoc """
  An entry with redacted attributes, in its rows too
  (`Brando.Content.TransferRedactedFieldsTest`).
  """
  def change do
    create table(:redactedtest_stations) do
      add :title, :text
      add :code, :text
      add :relay_password, :text
      add :stamps, :jsonb
      add :links, :jsonb
    end

    create table(:redactedtest_doors) do
      add :station_id, references(:redactedtest_stations, on_delete: :delete_all)
      add :label, :text
      add :key, :text
      add :hinges, :jsonb
      add :sequence, :integer
    end

    create table(:redactedtest_keepers) do
      add :station_id, references(:redactedtest_stations, on_delete: :delete_all)
      add :name, :text
      add :phone, :text
    end

    create unique_index(:redactedtest_keepers, [:station_id])
  end
end

defmodule BrandoIntegration.Repo.Migrations.AddRedactedtestStations do
  use Ecto.Migration

  @moduledoc """
  An entry with redacted attributes, in its rows too, and one whose rows have blocks
  (`Brando.Content.TransferRedactedFieldsTest`).
  """
  def change do
    create table(:redactedtest_vaults) do
      add :name, :text
      add :title, :text
    end

    create table(:redactedtest_stations) do
      add :vault_id, references(:redactedtest_vaults, on_delete: :nilify_all)
      add :title, :text
      add :code, :text
      add :relay_password, :text
      add :settings, :jsonb
      add :stamps, :jsonb
      add :links, :jsonb
    end

    create table(:redactedtest_doors) do
      add :station_id, references(:redactedtest_stations, on_delete: :delete_all)
      add :label, :text
      add :key, :text
      add :settings, :jsonb
      add :hinges, :jsonb
      add :sequence, :integer
    end

    create table(:redactedtest_keepers) do
      add :station_id, references(:redactedtest_stations, on_delete: :delete_all)
      add :name, :text
      add :phone, :text
    end

    create unique_index(:redactedtest_keepers, [:station_id])

    create table(:redactedtest_towers) do
      add :title, :text
      add :masts, :jsonb
    end

    create table(:redactedtest_floors) do
      add :tower_id, references(:redactedtest_towers, on_delete: :delete_all)
      add :label, :text
      add :alarm, :text
      add :plan, :jsonb
      add :rendered_blocks, :text
      add :rendered_blocks_at, :utc_datetime
    end

    create table(:redactedtest_floors_blocks) do
      add :entry_id, references(:redactedtest_floors, on_delete: :delete_all)
      add :block_id, references(:content_blocks, on_delete: :delete_all)
      add :sequence, :integer
    end

    create unique_index(:redactedtest_floors_blocks, [:entry_id, :block_id])
  end
end

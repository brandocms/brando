defmodule BrandoIntegration.Repo.Migrations.AddRenderStates do
  use Ecto.Migration

  def change do
    create table(:content_render_states) do
      add :entry_schema, :text, null: false
      add :entry_id, :text, null: false
      add :previous, :map
      add :version, :text
      add :failure, :map
      add :pending, :uuid
      add :confirmed, :boolean, null: false, default: false
      add :token, :uuid, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:content_render_states, [:entry_schema, :entry_id])
    create unique_index(:content_render_states, [:token])
    create index(:content_render_states, [:updated_at, :id])
  end
end

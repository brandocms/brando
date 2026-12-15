defmodule Brando.Repo.Migrations.Brando257AddRenderStates do
  use Ecto.Migration

  def up do
    for prefix <- prefixes() do
      create_if_not_exists table(:content_render_states, prefix: prefix) do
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

      create_if_not_exists unique_index(:content_render_states, [:entry_schema, :entry_id],
                             prefix: prefix
                           )

      create_if_not_exists unique_index(:content_render_states, [:token], prefix: prefix)
      create_if_not_exists index(:content_render_states, [:updated_at, :id], prefix: prefix)
    end
  end

  def down do
    for prefix <- prefixes() do
      drop_if_exists table(:content_render_states, prefix: prefix)
    end
  end

  # Every site environment, or only the one named by the migrator's prefix:
  # `Brando.Environments.ArchiveUpgrade` runs this again in an archive
  # restored from before it ran.
  defp prefixes do
    case prefix() do
      "tenant_" <> _ = environment ->
        [environment]

      _ ->
        %{rows: rows} =
          repo().query!(
            "SELECT nspname FROM pg_namespace WHERE nspname = 'public' OR nspname ~ '^tenant_[a-z0-9-]+_[a-z0-9-]+$'"
          )

        Enum.map(rows, &hd/1)
    end
  end
end

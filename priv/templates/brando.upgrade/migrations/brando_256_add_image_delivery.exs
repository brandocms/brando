defmodule Brando.Repo.Migrations.Brando256AddImageDelivery do
  use Ecto.Migration

  def up do
    for prefix <- prefixes() do
      alter table(:images, prefix: prefix) do
        add_if_not_exists :delivery, :map
      end
    end
  end

  def down do
    for prefix <- prefixes() do
      alter table(:images, prefix: prefix) do
        remove_if_exists :delivery, :map
      end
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

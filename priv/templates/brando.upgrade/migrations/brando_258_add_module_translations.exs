defmodule Brando.Repo.Migrations.Brando258AddModuleTranslations do
  use Ecto.Migration

  @moduledoc """
  Each module owns its Liquid translations. Existing modules start with
  an empty dictionary, including those with a variable named `t`.
  """

  def up do
    for prefix <- prefixes() do
      alter table(:content_modules, prefix: prefix) do
        add_if_not_exists :translations, :map, null: false, default: %{}
      end
    end
  end

  def down do
    for prefix <- prefixes() do
      alter table(:content_modules, prefix: prefix) do
        remove_if_exists :translations, :map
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

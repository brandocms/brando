defmodule BrandoIntegration.Repo.Migrations.AddModuleTranslations do
  use Ecto.Migration

  def change do
    alter table(:content_modules) do
      add :translations, :map, null: false, default: %{}
    end
  end
end

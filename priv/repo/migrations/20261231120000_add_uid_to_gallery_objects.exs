defmodule BrandoIntegration.Repo.Migrations.AddUidToGalleryObjects do
  use Ecto.Migration

  # As `brando_262_name_gallery_pictures`
  def change do
    alter table(:galleries_gallery_objects) do
      add :uid, :text
    end
  end
end

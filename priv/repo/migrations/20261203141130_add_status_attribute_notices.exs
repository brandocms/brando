defmodule BrandoIntegration.Repo.Migrations.AddStatusAttributeNotices do
  use Ecto.Migration

  @moduledoc """
  Notices whose Blueprint declares its status as an attribute instead of
  through `Brando.Trait.Status` (`Brando.StatusAttributeTest`): publishing
  them in groups mode.
  """

  def change do
    create table(:status_attribute_notices) do
      add :title, :text
      add :status, :integer
      add :creator_id, references(:users)
      add :updated_by_id, references(:users, on_delete: :nilify_all)
      add :edited_at, :utc_datetime
      timestamps()
    end
  end
end

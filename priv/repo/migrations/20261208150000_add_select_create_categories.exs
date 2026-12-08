defmodule BrandoIntegration.Repo.Migrations.AddSelectCreateCategories do
  use Ecto.Migration

  @moduledoc """
  Categories whose form creates categories from its select and multi-select
  (`Brando.SelectCreateTest`): the inputs' Create dialog.
  """

  def change do
    create table(:select_create_categories) do
      add :title, :text
      add :kind, :text
      add :note, :text
      add :slug, :text
      add :tags, {:array, :text}
      add :parent_id, references(:select_create_categories, on_delete: :nilify_all)
      timestamps()
    end
  end
end

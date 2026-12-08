defmodule BrandoIntegration.Repo.Migrations.AddSelectCreateCategories do
  use Ecto.Migration

  @moduledoc """
  Categories whose form creates categories from its select and multi-select
  (`Brando.SelectCreateTest`): the inputs' Create dialog, and cards their
  `form:` can point at instead.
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

    create table(:select_create_cards) do
      add :title, :text
      add :slug, :text
      add :body, :text
      add :rows, :jsonb
      timestamps()
    end
  end
end

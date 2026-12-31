defmodule BrandoIntegration.Repo.Migrations.AddLockedtestSheets do
  use Ecto.Migration

  @moduledoc """
  An entry whose rows have locked inputs, two galleries among them
  (`Brando.Content.TransferLockedFieldsTest`).
  """
  def change do
    create table(:lockedtest_sheets) do
      add :title, :text
    end

    create table(:lockedtest_items) do
      add :sheet_id, references(:lockedtest_sheets, on_delete: :delete_all)
      add :label, :text
      add :minutes, :integer
      add :cover_id, references(:images, on_delete: :nilify_all)
      add :photos_id, references(:galleries, on_delete: :nilify_all)
      add :plans_id, references(:galleries, on_delete: :nilify_all)
      add :sequence, :integer
    end

    create table(:lockedtest_authors) do
      add :sheet_id, references(:lockedtest_sheets, on_delete: :delete_all)
      add :name, :text
      add :phone, :text
    end

    create unique_index(:lockedtest_authors, [:sheet_id])
  end
end

defmodule BrandoIntegration.Repo.Migrations.AddLockedtestPeople do
  use Ecto.Migration

  @moduledoc """
  Rows that point at another record, with all of their inputs locked or some, rows with
  nothing but a locked input, and rows whose relation has a name like that of a block
  field (`Brando.Content.Proposals.LockedFieldsTest`,
  `Brando.Content.TransferLockedFieldsTest`).
  """
  def change do
    create table(:lockedtest_people) do
      add :sheet_id, references(:lockedtest_sheets, on_delete: :delete_all)
      add :page_id, references(:pages, on_delete: :delete_all)
      add :credit, :text
      add :sequence, :integer
    end

    create table(:lockedtest_crew) do
      add :sheet_id, references(:lockedtest_sheets, on_delete: :delete_all)
      add :page_id, references(:pages, on_delete: :delete_all)
      add :stand_in_id, references(:pages, on_delete: :nilify_all)
      add :role, :text
      add :credit, :text
      add :sequence, :integer
    end

    alter table(:lockedtest_sheets) do
      add :home_id, references(:pages, on_delete: :nilify_all)
      add :seals, :jsonb
    end

    alter table(:synctest_articles) do
      add :entry_quotes, :jsonb
    end
  end
end

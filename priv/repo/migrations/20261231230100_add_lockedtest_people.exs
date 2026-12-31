defmodule BrandoIntegration.Repo.Migrations.AddLockedtestPeople do
  use Ecto.Migration

  @moduledoc """
  A list whose rows point at one other record and have a locked input, and rows whose
  relation has a name like that of a block field
  (`Brando.Content.Proposals.LockedFieldsTest`).
  """
  def change do
    create table(:lockedtest_people) do
      add :sheet_id, references(:lockedtest_sheets, on_delete: :delete_all)
      add :page_id, references(:pages, on_delete: :delete_all)
      add :credit, :text
      add :sequence, :integer
    end

    alter table(:synctest_articles) do
      add :entry_quotes, :jsonb
    end
  end
end

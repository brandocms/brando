defmodule BrandoIntegration.Repo.Migrations.AddRowstestLedgers do
  use Ecto.Migration

  @moduledoc "A list whose rows have no `:id` (`Brando.RowsTest.Ledger`)."

  def change do
    create table(:rowstest_ledgers) do
      add :title, :text
      add :language, :text
      add :account, :text
    end

    create table(:rowstest_ledger_lines, primary_key: false) do
      add :ledger_id, references(:rowstest_ledgers, on_delete: :delete_all), primary_key: true
      add :module_id, references(:content_modules, on_delete: :delete_all), primary_key: true
      add :label, :text
      add :receipt_id, references(:images, on_delete: :nilify_all)
      add :pictures_id, references(:galleries, on_delete: :nilify_all)
    end
  end
end

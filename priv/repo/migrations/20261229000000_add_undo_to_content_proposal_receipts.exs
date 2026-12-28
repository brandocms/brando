defmodule BrandoIntegration.Repo.Migrations.AddUndoToContentProposalReceipts do
  use Ecto.Migration

  # Mirrors the brando_260 upgrade migration for the test schema.
  def change do
    alter table(:content_proposal_receipts, prefix: "public") do
      add :undo, :binary
    end
  end
end

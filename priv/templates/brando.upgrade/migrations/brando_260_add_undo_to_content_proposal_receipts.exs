defmodule Brando.Repo.Migrations.Brando260AddUndoToContentProposalReceipts do
  use Ecto.Migration

  @moduledoc """
  `content_proposal_receipts.undo`: the entries an applied proposal changed, as
  they were before it, for undoing it (`Brando.Content.Proposals.Baseline`).
  Receipts from before it have none; undo then uses the revision and the
  snapshot they do have, or is refused. Receipts live in the `public` schema only.
  """

  def up do
    alter table(:content_proposal_receipts, prefix: "public") do
      add_if_not_exists :undo, :binary
    end
  end

  def down do
    alter table(:content_proposal_receipts, prefix: "public") do
      remove_if_exists :undo, :binary
    end
  end
end

defmodule BrandoIntegration.Repo.Migrations.IndexContentVarsByBlock do
  use Ecto.Migration

  @moduledoc """
  Sites have this index from `brando_138_add_performance_indexes`. Without it a
  query that joins the blocks of a module with their variables reads every
  variable once for each block: with the 3000 blocks of an apply's limit
  (`DefinitionRenamesTest`), two to three seconds a time.
  """

  def change do
    create index(:content_vars, [:block_id, :sequence], name: :idx_content_vars_block_id_sequence)
  end
end

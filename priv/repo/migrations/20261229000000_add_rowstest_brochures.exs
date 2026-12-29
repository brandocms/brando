defmodule BrandoIntegration.Repo.Migrations.AddRowstestBrochures do
  use Ecto.Migration

  @moduledoc """
  An entry with every shape of embedded rows
  (`BrandoAdmin.EmbeddedRowSequencesTest`).
  """

  def change do
    create table(:rowstest_brochures) do
      add :title, :text
      add :sections, :jsonb
      add :feature, :jsonb
    end
  end
end

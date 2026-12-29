defmodule BrandoIntegration.Repo.Migrations.AddRowstestBrochures do
  use Ecto.Migration

  @moduledoc """
  An entry with every shape of embedded rows
  (`BrandoAdmin.EmbeddedRowSequencesTest`).
  """

  def change do
    create table(:rowstest_brochures) do
      add :title, :text
      add :subtitle, :text
      add :sections, :jsonb
      add :feature, :jsonb
      add :terms, :jsonb
      add :chapters, :jsonb
    end
  end
end

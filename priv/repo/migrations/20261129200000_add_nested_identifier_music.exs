defmodule BrandoIntegration.Repo.Migrations.AddNestedIdentifierMusic do
  use Ecto.Migration

  @moduledoc """
  Artists, albums, tracks and singles whose identifiers read associations more
  than one level down, and playlists that pick tracks through a join
  (`Brando.NestedIdentifierTest`).
  """

  def change do
    create table(:nested_identifier_artists) do
      add :name, :text
      add :updated_by_id, references(:users, on_delete: :nilify_all)
      add :edited_at, :utc_datetime
      timestamps()
    end

    create table(:nested_identifier_albums) do
      add :title, :text
      add :liner, :jsonb
      add :artist_id, references(:nested_identifier_artists)
      add :creator_id, references(:users)
      add :updated_by_id, references(:users, on_delete: :nilify_all)
      add :edited_at, :utc_datetime
      timestamps()
    end

    for table <- [:nested_identifier_tracks, :nested_identifier_singles] do
      create table(table) do
        add :title, :text
        add :status, :integer
        add :publish_at, :utc_datetime
        add :unpublish_at, :utc_datetime
        add :album_id, references(:nested_identifier_albums)
        add :updated_by_id, references(:users, on_delete: :nilify_all)
        add :edited_at, :utc_datetime
        timestamps()
      end
    end

    create table(:nested_identifier_playlists) do
      add :title, :text
      add :updated_by_id, references(:users, on_delete: :nilify_all)
      add :edited_at, :utc_datetime
      timestamps()
    end

    create table(:nested_identifier_playlist_tracks) do
      add :playlist_id, references(:nested_identifier_playlists, on_delete: :delete_all)
      add :track_id, references(:nested_identifier_tracks, on_delete: :delete_all)
      add :updated_by_id, references(:users, on_delete: :nilify_all)
      add :edited_at, :utc_datetime
      timestamps()
    end
  end
end

# Identifiers that read associations more than one level down
# (`Brando.NestedIdentifierTest`), on their own `nested_identifier_*` tables:
# a track is named with its album's artist, an album with its creator, and a
# single with its album's liner notes, an embed. A bootleg is named with its
# own title only, and its URL reads its album's artist. A playlist picks
# tracks in a multi-select, through a has_many join.
defmodule Brando.NestedIdentifierTest.Artist do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "Artist",
    singular: "artist",
    plural: "artists",
    gettext_module: Brando.Gettext

  table "nested_identifier_artists"

  trait :timestamped

  identifier ~H"{@entry.name}"
  persist_identifier false

  attributes do
    attribute :name, :string, required: true
  end
end

defmodule Brando.NestedIdentifierTest.Liner do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "Liner",
    singular: "liner",
    plural: "liners",
    gettext_module: Brando.Gettext

  @primary_key false
  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
  end
end

defmodule Brando.NestedIdentifierTest.Album do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "Album",
    singular: "album",
    plural: "albums",
    gettext_module: Brando.Gettext

  table "nested_identifier_albums"

  trait :creator
  trait :timestamped

  identifier ~H"{@entry.title} ({@entry.creator.name})"
  persist_identifier false

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :artist, :belongs_to, module: Brando.NestedIdentifierTest.Artist
    relation :liner, :embeds_one, module: Brando.NestedIdentifierTest.Liner
  end
end

defmodule Brando.NestedIdentifierTest.Track do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "Track",
    singular: "track",
    plural: "tracks",
    gettext_module: Brando.Gettext

  table "nested_identifier_tracks"

  trait :status
  trait :scheduled_publishing
  trait :timestamped

  identifier ~H"{@entry.title} ({@entry.album.artist.name})"

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :album, :belongs_to, module: Brando.NestedIdentifierTest.Album, required: true
  end
end

defmodule Brando.NestedIdentifierTest.Single do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "Single",
    singular: "single",
    plural: "singles",
    gettext_module: Brando.Gettext

  table "nested_identifier_singles"

  trait :status
  trait :timestamped

  identifier "{{ entry.title }} ({{ entry.album.liner.label }})"

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :album, :belongs_to, module: Brando.NestedIdentifierTest.Album, required: true
  end
end

# On the singles' table, which only these tests write, under its own
# authorization key
defmodule Brando.NestedIdentifierTest.Bootleg do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "Bootleg",
    singular: "bootleg",
    plural: "bootlegs",
    gettext_module: Brando.Gettext

  table "nested_identifier_singles"
  authorization key: "brando.nested_identifier_bootlegs"

  trait :status
  trait :timestamped

  identifier ~H"{@entry.title}"
  absolute_url ~H"/bootlegs/{@entry.album.artist.name}/{@entry.title}"

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :album, :belongs_to, module: Brando.NestedIdentifierTest.Album, required: true
  end
end

defmodule Brando.NestedIdentifierTest.PlaylistTrack do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "PlaylistTrack",
    singular: "playlist_track",
    plural: "playlist_tracks",
    gettext_module: Brando.Gettext

  table "nested_identifier_playlist_tracks"

  @allow_mark_as_deleted true

  trait :timestamped

  identifier false
  persist_identifier false

  relations do
    relation :playlist, :belongs_to, module: Brando.NestedIdentifierTest.Playlist
    relation :track, :belongs_to, module: Brando.NestedIdentifierTest.Track
  end
end

defmodule Brando.NestedIdentifierTest.Playlist do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "NestedIdentifierTest",
    schema: "Playlist",
    singular: "playlist",
    plural: "playlists",
    gettext_module: Brando.Gettext

  table "nested_identifier_playlists"

  trait :timestamped

  identifier ~H"{@entry.title}"
  persist_identifier false

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :playlist_tracks, :has_many,
      module: Brando.NestedIdentifierTest.PlaylistTrack,
      on_replace: :delete_if_exists,
      cast: true
  end
end

defmodule Brando.NestedIdentifierTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.NestedIdentifierTest.Album
  alias Brando.NestedIdentifierTest.Artist
  alias Brando.NestedIdentifierTest.Bootleg
  alias Brando.NestedIdentifierTest.Single
  alias Brando.NestedIdentifierTest.Track

  query :list, Album, do: fn query -> from(q in query) end
  query :single, Artist, do: fn query -> from(q in query) end
  query :single, Album, do: fn query -> from(q in query) end
  query :single, Track, do: fn query -> from(q in query) end
  query :single, Single, do: fn query -> from(q in query) end
  query :single, Bootleg, do: fn query -> from(q in query) end

  matches Artist do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  matches Album do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  matches Track do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  matches Single do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  matches Bootleg do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :update, Artist
  mutation :create, Album
  mutation :update, Album
  mutation :create, Track
  mutation :update, Track
  mutation :create, Single
  mutation :create, Bootleg
  mutation :update, Bootleg
end

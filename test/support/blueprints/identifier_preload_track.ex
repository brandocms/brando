# Tracks whose identifier reads their album, a belongs_to (IdentifierPreloadsTest),
# on the `synctest_categorized_articles` table: its category is the album.
defmodule Brando.IdentifierPreloadsTest.Track do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "IdentifierPreloadsTest",
    schema: "Track",
    singular: "track",
    plural: "tracks",
    gettext_module: Brando.Gettext

  table "synctest_categorized_articles"

  trait :status
  trait :timestamped

  identifier ~H"{@entry.title} ({@entry.category.title})"

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :category, :belongs_to, module: Brando.SyncCategoryTest.Category, required: true
  end
end

defmodule Brando.IdentifierPreloadsTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.IdentifierPreloadsTest.Track

  query :single, Track, do: fn query -> from(q in query) end

  matches Track do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :create, Track
  mutation :update, Track
  mutation :delete, Track
end

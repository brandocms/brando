# A synchronized content type with a gallery as a relation that no form casts
# (PendingPayloadTest), on the `synctest_articles` table.
defmodule Brando.SyncGalleryTest.Article do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "SyncGalleryTest",
    schema: "Article",
    singular: "article",
    plural: "articles",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  # The articles' table, not their permissions
  authorization(key: "brando.sync_gallery_test.article")

  trait :creator
  trait :status
  trait :timestamped
  trait :translatable, mode: :synchronized

  identifier "{{ entry.title }}"

  attributes do
    attribute :title, :string, required: true
    attribute :slug, :slug, required: true
  end

  relations do
    relation :photos, :belongs_to, module: Brando.Galleries.Gallery
  end

  listings do
    listing do
      query %{order: [{:asc, :id}]}
    end
  end

  forms do
    form do
      tab "Content" do
        fieldset do
          input :title, :text
          input :slug, :slug, source: :title
        end
      end
    end
  end
end

defmodule Brando.SyncGalleryTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.SyncGalleryTest.Article

  query :single, Article, do: fn query -> from(q in query) end

  matches Article do
    fn
      {:id, id}, query -> from t in query, where: t.id == ^id
    end
  end

  query :list, Article, do: fn query -> from(q in query) end
  mutation :create, Article
  mutation :update, Article
  mutation :delete, Article
  mutation :duplicate, {Article, change_fields: [:title, :slug]}
end

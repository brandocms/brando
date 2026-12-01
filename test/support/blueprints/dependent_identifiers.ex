# Identifiers that read another entry, rebuilt when it is saved
# (`Brando.Content.Identifier.DependentsTest`), all on the
# `synctest_articles` table through its `parent_id`, each under its own
# authorization key: a chapter is named with its section's title, has its
# slug in its URL and has blocks of its own, a note with its parent note's title (and fails to be named
# without a title of its own), and a ping and a pong each with the other's.
defmodule Brando.DependentIdentifiersTest.Section do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "DependentIdentifiersTest",
    schema: "Section",
    singular: "dependent_section",
    plural: "dependent_sections",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  authorization(key: "brando.dependent_identifiers_test.section")

  trait :timestamped

  identifier "{{ entry.title }}"
  persist_identifier false

  attributes do
    attribute :title, :string, required: true
    attribute :slug, :string
  end
end

defmodule Brando.DependentIdentifiersTest.Chapter do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "DependentIdentifiersTest",
    schema: "Chapter",
    singular: "dependent_chapter",
    plural: "dependent_chapters",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  authorization(key: "brando.dependent_identifiers_test.chapter")

  trait :timestamped
  trait :blocks

  identifier ~H"{@entry.title} ({@entry.parent.title})"
  absolute_url ~H"/{@entry.parent.slug}/{@entry.slug}"

  attributes do
    attribute :title, :string, required: true
    attribute :slug, :string
  end

  relations do
    relation :parent, :belongs_to, module: Brando.DependentIdentifiersTest.Section
    relation :blocks, :has_many, module: :blocks
  end

  # An editor of its own, so the search index holds it
  forms do
    form do
      tab "Content" do
        fieldset do
          input :title, :text
        end
      end
    end
  end
end

defmodule Brando.DependentIdentifiersTest.Note do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "DependentIdentifiersTest",
    schema: "Note",
    singular: "dependent_note",
    plural: "dependent_notes",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  authorization(key: "brando.dependent_identifiers_test.note")

  trait :timestamped

  # A note without a title fails to name
  identifier ~H"{String.trim(@entry.title)} ({@entry.parent && @entry.parent.title})"

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :parent, :belongs_to, module: __MODULE__
  end
end

defmodule Brando.DependentIdentifiersTest.Ping do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "DependentIdentifiersTest",
    schema: "Ping",
    singular: "dependent_ping",
    plural: "dependent_pings",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  authorization(key: "brando.dependent_identifiers_test.ping")

  trait :timestamped

  identifier ~H"{@entry.title} ({@entry.parent.title})"

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :parent, :belongs_to, module: Brando.DependentIdentifiersTest.Pong
  end
end

defmodule Brando.DependentIdentifiersTest.Pong do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "DependentIdentifiersTest",
    schema: "Pong",
    singular: "dependent_pong",
    plural: "dependent_pongs",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  authorization(key: "brando.dependent_identifiers_test.pong")

  trait :timestamped

  identifier ~H"{@entry.title} ({@entry.parent.title})"

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :parent, :belongs_to, module: Brando.DependentIdentifiersTest.Ping
  end
end

defmodule Brando.DependentIdentifiersTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.DependentIdentifiersTest.Chapter
  alias Brando.DependentIdentifiersTest.Note
  alias Brando.DependentIdentifiersTest.Ping
  alias Brando.DependentIdentifiersTest.Pong
  alias Brando.DependentIdentifiersTest.Section

  query :single, Section, do: fn query -> from(q in query) end

  matches Section do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :update, Section

  query :single, Chapter, do: fn query -> from(q in query) end

  matches Chapter do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :update, Chapter

  query :single, Note, do: fn query -> from(q in query) end

  matches Note do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :update, Note

  query :single, Ping, do: fn query -> from(q in query) end

  matches Ping do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :update, Ping

  query :single, Pong, do: fn query -> from(q in query) end

  matches Pong do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :update, Pong
end

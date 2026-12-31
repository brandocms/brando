# A content type a proposal can change whose `status`, `subtitle`, required `year`
# and required `slug` are locked for anyone but a superuser in every form, the
# last three with a default or a source (Proposals.LockedFieldsTest), on the
# `synctest_articles` table. Its identifier shows the two required ones, so a draft
# needs them too. In its quotes `credit` and `anchor` are locked the same way, and
# `note`, which shows for one text only, and `tags`, a list. Another form locks their
# `source`.
defmodule Brando.LockedProposalTest.Note do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedProposalTest",
    schema: "Note",
    singular: "note",
    plural: "notes",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  # The articles' table, not their permissions
  authorization(key: "brando.locked_proposal_test.note")

  trait :status
  trait :timestamped

  identifier "{{ entry.title }} ({{ entry.slug }}, {{ entry.year }})"

  attributes do
    attribute :title, :string, required: true
    attribute :slug, :slug, required: true
    attribute :subtitle, :text
    attribute :year, :integer, required: true
  end

  relations do
    relation :quotes, :embeds_many,
      module: Brando.LockedProposalTest.Quote,
      on_replace: :delete,
      sort_param: :sort_quotes_ids,
      drop_param: :drop_quotes_ids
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
          input :status, :status, readonly: :unless_superuser
          input :title, :text
          input :slug, :slug, source: :title, readonly: :unless_superuser
          input :subtitle, :text, readonly: :unless_superuser, default: "Standard"
          input :year, :number, readonly: :unless_superuser, default: 2024
        end

        fieldset do
          inputs_for :quotes do
            cardinality :many

            input :text, :text
            input :credit, :text, readonly: :unless_superuser, default: "Desk"
            input :anchor, :slug, source: :text, readonly: :unless_superuser
            input :note, :text, show_if: {:text, "Noted"}, readonly: :unless_superuser

            input :tags, :multi_select,
              options: [%{label: "News", value: "news"}, %{label: "Sport", value: "sport"}],
              disabled: :unless_superuser
          end
        end
      end
    end

    form :sources do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :quotes do
            cardinality :many

            input :text, :text
            input :source, :text, readonly: :unless_superuser
          end
        end
      end
    end
  end
end

defmodule Brando.LockedProposalTest.Quote do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedProposalTest",
    schema: "Quote",
    singular: "quote",
    plural: "quotes",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :text, :string
    attribute :credit, :string
    attribute :anchor, :string
    attribute :note, :string
    attribute :tags, {:array, :string}
    attribute :source, :string
  end
end

defmodule Brando.LockedProposalTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.LockedProposalTest.Note

  query :single, Note, do: fn query -> from(q in query) end

  matches Note do
    fn
      {:id, id}, query -> from t in query, where: t.id == ^id
    end
  end

  query :list, Note, do: fn query -> from(q in query) end

  mutation :create, Note
  mutation :update, Note
end

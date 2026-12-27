# A form without a block field for `Brando.Test`'s form helpers
# (Brando.Test.FormsTest), on the `synctest_articles` table: a status with no
# default, a `belongs_to` select and a required date, whose inputs keep their
# values in hidden inputs; and a subform of quotes, each with a status.
defmodule Brando.TestForms.Event do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "TestForms",
    schema: "Event",
    singular: "event",
    plural: "events",
    gettext_module: Brando.Gettext

  table "synctest_articles"
  # The articles' table, not their permissions
  authorization(key: "brando.test_forms.event")

  trait :status
  trait :timestamped

  identifier "{{ entry.title }}"

  attributes do
    attribute :title, :string, required: true
    # The table's free datetime column
    attribute :edited_at, :datetime, required: true
  end

  relations do
    relation :parent, :belongs_to, module: Brando.SyncTest.Article

    # The articles' `quotes` column
    relation :quotes, :embeds_many,
      module: Brando.TestForms.EventQuote,
      on_replace: :delete,
      sort_param: :sort_quotes_ids,
      drop_param: :drop_quotes_ids
  end

  forms do
    form do
      tab "Content" do
        fieldset do
          input :status, :status
          input :title, :text
          input :edited_at, :datetime
          input :parent_id, :select, options: &__MODULE__.parent_options/2, options_depends_on: [:status]
        end
      end
    end

    # The status in the form's body, with `layout={:settings}`, and the
    # compact one in a subform row
    form :body_status do
      tab "Content" do
        fieldset do
          input :status, :status
          input :title, :text
          input :edited_at, :datetime

          inputs_for :quotes do
            label "Quotes"
            style :inline
            cardinality :many
            default %{text: "New quote"}

            input :status, :status, compact: true
            input :text, :text
          end
        end
      end
    end

    # The status drawn as plain radios, in the body and in a subform row,
    # with `layout={:settings}`
    form :radio_status do
      tab "Content" do
        fieldset do
          input :status, :radios, options: &__MODULE__.status_options/2
          input :title, :text
          input :edited_at, :datetime

          inputs_for :quotes do
            label "Quotes"
            style :inline
            cardinality :many
            default %{text: "New quote"}

            input :status, :radios, options: &__MODULE__.status_options/2
            input :text, :text
          end
        end
      end
    end

    # Leaves out the required date
    form :without_date do
      tab "Content" do
        fieldset do
          input :status, :status
          input :title, :text
        end
      end
    end
  end

  def status_options(_form, _opts) do
    [%{label: "Draft", value: :draft}, %{label: "Published", value: :published}]
  end

  # Also reads the title when opened, without reloading on every keystroke.
  def parent_options(form, _opts) do
    for article <- Brando.Repo.all(Brando.SyncTest.Article),
        article.title != form[:title].value,
        do: %{label: article.title, value: article.id}
  end
end

defmodule Brando.TestForms.EventQuote do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "TestForms",
    schema: "EventQuote",
    singular: "event_quote",
    plural: "event_quotes",
    gettext_module: Brando.Gettext

  data_layer :embedded

  trait :ensure_uid

  identifier false
  persist_identifier false

  attributes do
    attribute :uid, :string
    attribute :status, :status, required: true
    attribute :text, :string
  end
end

defmodule Brando.TestForms do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.TestForms.Event

  query :single, Event, do: fn query -> from(q in query) end

  matches Event do
    fn
      {:id, id}, query -> from t in query, where: t.id == ^id
    end
  end

  query :list, Event, do: fn query -> from(q in query) end

  mutation :create, Event
  mutation :update, Event
end

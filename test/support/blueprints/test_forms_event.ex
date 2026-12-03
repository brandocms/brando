# A form without a block field for `Brando.Test`'s form helpers
# (Brando.Test.FormsTest), on the `synctest_articles` table: a status with no
# default, a `belongs_to` select and a required date, whose inputs keep their
# values in hidden inputs.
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
  end

  forms do
    form do
      tab "Content" do
        fieldset do
          input :status, :status
          input :title, :text
          input :edited_at, :datetime
          input :parent_id, :select, options: &__MODULE__.parent_options/2
        end
      end
    end
  end

  def parent_options(_form, _opts) do
    for article <- Brando.Repo.all(Brando.SyncTest.Article), do: %{label: article.title, value: article.id}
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

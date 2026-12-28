# Categories whose form creates categories (Input.SelectCreateTest): a select
# of the parent and a multi-select of tags, each with `form:` pointing back at
# the same form. The form's `default_params` set a `kind` it has no input
# for, and a `note` it locks for anyone but a superuser.
defmodule Brando.SelectCreateTest.Category do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "SelectCreateTest",
    schema: "Category",
    singular: "category",
    plural: "categories",
    gettext_module: Brando.Gettext

  import Ecto.Query, only: [from: 2]

  table "select_create_categories"

  trait :timestamped

  identifier "{{ entry.title }}"
  persist_identifier false

  attributes do
    attribute :title, :string, required: true
    attribute :kind, :string
    attribute :note, :string, redact: true
    attribute :slug, :string
    attribute :tags, {:array, :string}
  end

  relations do
    relation :parent, :belongs_to, module: __MODULE__
  end

  forms do
    form do
      default_params %{"kind" => "special", "note" => "Standard"}

      tab "Content" do
        fieldset do
          input :title, :text
          input :note, :text, readonly: :unless_superuser
          input :parent_id, :select, options: &__MODULE__.all_options/2, form: {__MODULE__, :default}
          input :tags, :multi_select, options: &__MODULE__.all_options/2, form: {__MODULE__, :default}
        end
      end
    end
  end

  def all_options(_form, _opts), do: Brando.Repo.all(from(c in __MODULE__, order_by: c.id))

  # A provider that filters: categories whose title starts with "Listed"
  def listed_options(_form, _opts),
    do: Brando.Repo.all(from(c in __MODULE__, where: like(c.title, "Listed%"), order_by: c.id))

  # Values that are not IDs
  def slug_options(_form, _opts) do
    for category <- all_options(nil, nil), do: %{label: category.title, value: category.slug || "none"}
  end
end

# Cards a category's select creates with the `:quick` form, which does more
# than the default one (Input.CreateEntryTest): its `body` is rich text, a
# row's `code` is locked, and its required slug is locked and derived from
# the title.
defmodule Brando.SelectCreateTest.Card do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "SelectCreateTest",
    schema: "Card",
    singular: "card",
    plural: "cards",
    gettext_module: Brando.Gettext

  table "select_create_cards"

  trait :timestamped

  identifier "{{ entry.title }}"
  persist_identifier false

  attributes do
    attribute :title, :string, required: true
    attribute :slug, :slug, required: true
    attribute :body, :text
  end

  relations do
    relation :rows, :embeds_many,
      module: Brando.SelectCreateTest.CardRow,
      on_replace: :delete,
      sort_param: :sort_rows_ids,
      drop_param: :drop_rows_ids
  end

  forms do
    form do
      tab "Content" do
        fieldset do
          input :title, :text
          input :slug, :slug, source: :title
          input :body, :text
        end
      end
    end

    form :quick do
      tab "Content" do
        fieldset do
          input :title, :text
          input :slug, :slug, source: :title, readonly: true
          input :body, :rich_text

          inputs_for :rows do
            cardinality :many
            style :inline
            default %{}

            input :label, :text
            input :code, :text, readonly: true, default: "standard"
          end
        end
      end
    end
  end
end

defmodule Brando.SelectCreateTest.CardRow do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "SelectCreateTest",
    schema: "CardRow",
    singular: "card_row",
    plural: "card_rows",
    gettext_module: Brando.Gettext

  data_layer :embedded

  trait :ensure_uid

  identifier false
  persist_identifier false

  attributes do
    attribute :uid, :string
    attribute :label, :string
    attribute :code, :string
  end
end

# Entries whose context answers an error that is neither a changeset nor a
# refusal (Input.CreateEntryTest): nothing reaches its table.
defmodule Brando.SelectCreateTest.Stub do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "SelectCreateTest",
    schema: "Stub",
    singular: "stub",
    plural: "stubs",
    gettext_module: Brando.Gettext

  table "select_create_stubs"

  identifier false
  persist_identifier false

  attributes do
    attribute :title, :string
  end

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

defmodule Brando.SelectCreateTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.SelectCreateTest.Card
  alias Brando.SelectCreateTest.Category

  query :single, Category, do: fn query -> from(q in query) end
  query :list, Category, do: fn query -> from(q in query) end

  matches Category do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :create, Category
  mutation :update, Category
  mutation :create, Card

  def create_stub(_changeset, _user), do: {:error, :unavailable}
end

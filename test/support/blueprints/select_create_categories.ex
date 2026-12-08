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
    attribute :note, :string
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

defmodule Brando.SelectCreateTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.SelectCreateTest.Category

  query :single, Category, do: fn query -> from(q in query) end
  query :list, Category, do: fn query -> from(q in query) end

  matches Category do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :create, Category
end

# Notices whose status is an attribute of the `:status` type, without
# `Brando.Trait.Status`: their own `publish` permission in groups mode
# (`Brando.Authorization.StatusAttributeTest`), and a publication status
# wherever a type with the trait has one (#4121). An identifier, a page of
# their own and a JSON-LD mapping take them through the render filter and
# the SEO report.
defmodule Brando.StatusAttributeTest.Notice do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "StatusAttributeTest",
    schema: "Notice",
    singular: "notice",
    plural: "notices",
    gettext_module: Brando.Gettext

  table "status_attribute_notices"

  trait :creator
  trait :timestamped

  identifier "{{ entry.title }}"
  absolute_url ~H"/notices/{@entry.id}"

  attributes do
    attribute :title, :string, required: true
    attribute :status, :status, required: true
  end

  json_ld_schema Brando.JSONLD.Schema.Article do
    field :headline, :string, & &1.title
    field :url, :current_url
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
          input :status, :status
          input :title, :text
        end
      end
    end
  end
end

defmodule Brando.StatusAttributeTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.StatusAttributeTest.Notice

  query :single, Notice, do: fn query -> from(q in query) end
  query :list, Notice, do: fn query -> from(q in query) end

  matches Notice do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :create, Notice
  mutation :update, Notice
  mutation :delete, Notice
end

defmodule Brando.Content.TableTemplate do
  @moduledoc """
  Blueprint for table templates

  Table templates are used in blocks that require a table structure.
  """

  use Brando.Blueprint,
    application: "Brando",
    domain: "Content",
    schema: "TableTemplate",
    singular: "table_template",
    plural: "table_templates",
    gettext_module: Brando.Gettext

  use Gettext, backend: Brando.Gettext
  import Brando.Blueprint.Listings.Components.Core

  content_icon "table"

  @type t :: %__MODULE__{}

  trait :creator
  trait :timestamped
  trait :ensure_uid
  trait :validate_var_keys

  identifier "{{ entry.name }}"
  persist_identifier false

  attributes do
    attribute :uid, :string, required: true
    attribute :name, :string, required: true
  end

  relations do
    relation :vars, :has_many,
      module: Brando.Content.Var,
      on_replace: :delete_if_exists,
      preload_order: [asc: :sequence, asc: :id],
      cast: true,
      drop_param: :drop_var_ids,
      sort_param: :sort_var_ids
  end

  listings do
    listing do
      query %{order: [{:asc, :name}]}
      filter label: gettext("Name"), key: "name"
      component &__MODULE__.listing_row/1
    end
  end

  forms do
    form do
      tab t("Content") do
        fieldset do
          size :half
          input :name, :text
        end

        fieldset do
          inputs_for :vars do
            label t("Columns")
            component :vars
          end
        end
      end
    end
  end

  def listing_row(assigns) do
    ~H"""
    <.update_link entry={@entry} columns={11}>
      {@entry.name}
    </.update_link>
    """
  end

  translations do
    context :naming do
      translate :singular, t("table template")
      translate :plural, t("table templates")
    end
  end
end

defmodule Brando.RowsTest.Brochure do
  @moduledoc false
  # Every shape of embedded rows an entry form can have
  # (BrandoAdmin.EmbeddedRowSequencesTest): a list with media, a list inside
  # its rows, a one-to-one, and forms that draw some of it.
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Brochure",
    singular: "brochure",
    plural: "brochures",
    gettext_module: Brando.Gettext

  table "rowstest_brochures"
  identifier "{{ entry.title }}"
  persist_identifier false
  authorization(key: "brando.rows_test.brochure")

  trait Brando.RowsTest.BeforeSave
  # A row's required heading is locked in one form (RevisionLockedRowsTest)
  trait :revisioned

  attributes do
    attribute :title, :string, required: true
    attribute :subtitle, :string
  end

  relations do
    relation :sections, :embeds_many,
      module: Brando.RowsTest.Section,
      on_replace: :delete,
      sort_param: :sort_sections_ids,
      drop_param: :drop_sections_ids

    relation :feature, :embeds_one, module: Brando.RowsTest.Feature, on_replace: :update
    relation :terms, :embeds_one, module: Brando.RowsTest.Terms, on_replace: :delete

    relation :chapters, :embeds_many,
      module: Brando.RowsTest.Chapter,
      on_replace: :delete,
      sort_param: :sort_chapters_ids,
      drop_param: :drop_chapters_ids
  end

  forms do
    form do
      query %{preload: [sections: [:cover], feature: [:cover]]}
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text
        end

        fieldset do
          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :pages, :number
            input :cover, :image
            input :note, :i18n_text
            input :kind, :radios, options: [%{label: "Page", value: "page"}, %{label: "Link", value: "link"}]
            input :target, :text, show_if: {:kind, "link"}
          end

          inputs_for :feature do
            cardinality :one

            input :title, :text
            input :cover, :image
          end
        end
      end
    end

    # A component of the site's own, which draws the links in each section too
    form :custom do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            component BrandoAdmin.RowsTest.SectionsInput
          end
        end
      end
    end

    # A component of the site's own says which section it is in
    form :placed do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :kind, &BrandoAdmin.RowsTest.PlaceInput.render/1
          end
        end
      end
    end

    # A new brochure starts with a section
    form :starting do
      default_params %{"sections" => [%{"heading" => "Contents"}]}
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :pages, :number
          end
        end
      end
    end

    form :title_only do
      tab "Content" do
        fieldset do
          input :title, :text
        end
      end
    end

    form :locked_pages do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :pages, :number, readonly: true
          end
        end
      end
    end

    form :locked_heading do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text, readonly: true
            input :pages, :number
          end
        end
      end
    end

    # An input of the entry's own that the title can hide
    form :conditional do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text
          input :subtitle, :text, hidden: {:title, "Plain"}

          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :pages, :number
          end
        end
      end
    end

    form :terms do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :terms do
            cardinality :one

            input :signed_by, :text
            input :code, :text
            input :accepted, :toggle
          end
        end
      end
    end

    # The browser writes a slug for the heading (`assets/src/hooks/Slug`)
    form :slugs do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :slug, :slug, source: :heading
          end
        end
      end
    end

    # Every form of a schema checks the inputs of all of them, so no other
    # form writes text in this one
    form :colors do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :color, :color, default: "#00ff00"
          end
        end
      end
    end

    # Rows without an id, one of which a new brochure starts with
    form :chapters do
      default_params %{"chapters" => [%{"heading" => "Contents"}]}
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :chapters do
            cardinality :many
            style :inline
            default %{}

            input :heading, :text
            input :color, :color, default: "#00ff00"
          end
        end
      end
    end

    # Rows without an id, inside rows with and without one
    form :nested do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :sections do
            component BrandoAdmin.RowsTest.NestedInput
          end

          inputs_for :chapters do
            component BrandoAdmin.RowsTest.NestedInput
          end

          inputs_for :feature do
            component BrandoAdmin.RowsTest.NestedInput
          end
        end
      end
    end
  end
end

defmodule Brando.RowsTest.Section do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Section",
    singular: "section",
    plural: "sections",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :heading, :string, required: true
    attribute :slug, :string
    attribute :pages, :integer
    attribute :note, :i18n_string
    attribute :kind, :string
    attribute :target, :string
    attribute :color, :string
  end

  assets do
    asset :cover, :image, cfg: :default
  end

  relations do
    relation :links, :embeds_many,
      module: Brando.RowsTest.Link,
      on_replace: :delete,
      sort_param: :sort_links_ids,
      drop_param: :drop_links_ids

    relation :colors, :embeds_many,
      module: Brando.RowsTest.Color,
      on_replace: :delete,
      sort_param: :sort_colors_ids,
      drop_param: :drop_colors_ids

    relation :frame, :embeds_one, module: Brando.RowsTest.Color, on_replace: :delete
  end
end

defmodule Brando.RowsTest.Chapter do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Chapter",
    singular: "chapter",
    plural: "chapters",
    gettext_module: Brando.Gettext

  data_layer :embedded
  @primary_key false
  identifier false
  persist_identifier false

  attributes do
    attribute :heading, :string
    attribute :color, :string
  end

  relations do
    relation :links, :embeds_many,
      module: Brando.RowsTest.Link,
      on_replace: :delete,
      sort_param: :sort_links_ids,
      drop_param: :drop_links_ids

    relation :colors, :embeds_many,
      module: Brando.RowsTest.Color,
      on_replace: :delete,
      sort_param: :sort_colors_ids,
      drop_param: :drop_colors_ids
  end
end

defmodule Brando.RowsTest.Color do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Color",
    singular: "color",
    plural: "colors",
    gettext_module: Brando.Gettext

  data_layer :embedded
  @primary_key false
  identifier false
  persist_identifier false

  attributes do
    attribute :name, :string
    attribute :hex, :string
  end
end

defmodule Brando.RowsTest.Feature do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Feature",
    singular: "feature",
    plural: "features",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :title, :string
  end

  assets do
    asset :cover, :image, cfg: :default
  end

  relations do
    relation :colors, :embeds_many,
      module: Brando.RowsTest.Color,
      on_replace: :delete,
      sort_param: :sort_colors_ids,
      drop_param: :drop_colors_ids
  end
end

defmodule Brando.RowsTest.Terms do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Terms",
    singular: "terms",
    plural: "terms",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :signed_by, :string
    attribute :code, :string, redact: true
    attribute :accepted, :boolean, virtual: true, constraints: [acceptance: true]
  end
end

defmodule Brando.RowsTest.Link do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Link",
    singular: "link",
    plural: "links",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
    attribute :url, :string
  end
end

defmodule Brando.RowsTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query, only: [from: 1, from: 2, where: 3, limit: 2]

  alias Brando.RowsTest.Brochure
  alias Brando.RowsTest.Ledger
  alias Brando.RowsTest.Tour

  query :single, Brochure, do: fn query -> from(q in query) end
  query :single, Ledger, do: fn query -> from(q in query) end
  query :single, Tour, do: fn query -> from(q in query) end

  matches Brochure do
    fn
      {:id, id}, query -> from q in query, where: q.id == ^id
    end
  end

  matches Ledger do
    fn
      {:id, id}, query -> from q in query, where: q.id == ^id
    end
  end

  matches Tour do
    fn
      {:id, id}, query -> from q in query, where: q.id == ^id
    end
  end

  mutation :create, Brochure
  mutation :update, Brochure
  mutation :create, Ledger
  mutation :update, Ledger
  mutation :create, Tour
  mutation :update, Tour

  # A site's own code can change a write before it is stored
  defoverridable update_brochure: 2, update_tour: 2

  def update_brochure(changeset, user), do: super(prepared(changeset), user)
  def update_tour(changeset, user), do: super(prepared(changeset), user)

  defp prepared(changeset) do
    case Process.delete({:rows_test, :prepare_update}) do
      nil -> changeset
      prepare -> prepare.(changeset)
    end
  end
end

defmodule BrandoAdmin.RowsTest.SectionsInput do
  @moduledoc false
  # Draws its rows with `inputs_for` and Ecto's sort and drop params alone,
  # with none of the hidden inputs of Brando's own subform.
  use Phoenix.LiveComponent

  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.inputs_for :let={section} field={@field}>
        <input type="hidden" name={"#{@field.form.name}[sort_sections_ids][]"} value={section.index} />
        <input type="text" name={section[:heading].name} value={section[:heading].value} />
        <.inputs_for :let={link} field={section[:links]}>
          <input type="hidden" name={"#{section.name}[sort_links_ids][]"} value={link.index} />
          <input type="text" name={link[:label].name} value={link[:label].value} />
        </.inputs_for>
        <input type="hidden" name={"#{section.name}[drop_links_ids][]"} />
      </.inputs_for>
      <input type="hidden" name={"#{@field.form.name}[drop_sections_ids][]"} />
    </div>
    """
  end
end

defmodule BrandoAdmin.RowsTest.PlaceInput do
  @moduledoc false
  use Phoenix.Component

  def render(assigns) do
    ~H"""
    <output data-testid="place">{"Section #{@field.form.index + 1}"}</output>
    """
  end
end

defmodule BrandoAdmin.RowsTest.NestedInput do
  @moduledoc false
  # Every text and every list of its rows, however deep
  use Phoenix.LiveComponent

  def render(assigns) do
    ~H"""
    <div id={@id}><.rows field={@field} /></div>
    """
  end

  defp rows(%{field: field} = assigns) do
    %{related: schema, cardinality: cardinality} = field.form.data.__struct__.__schema__(:embed, field.field)
    texts = for name <- schema.__schema__(:fields), name != :id, schema.__schema__(:type, name) == :string, do: name

    assigns =
      Map.merge(assigns, %{many?: cardinality == :many, texts: texts, lists: schema.__schema__(:embeds), __changed__: nil})

    ~H"""
    <.inputs_for :let={row} field={@field}>
      <input :if={@many?} type="hidden" name={"#{@field.form.name}[sort_#{@field.field}_ids][]"} value={row.index} />
      <input :for={name <- @texts} type="text" name={row[name].name} value={row[name].value} />
      <.rows :for={name <- @lists} field={row[name]} />
    </.inputs_for>
    <input :if={@many?} type="hidden" name={"#{@field.form.name}[drop_#{@field.field}_ids][]"} />
    """
  end
end

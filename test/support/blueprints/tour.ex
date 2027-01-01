defmodule Brando.RowsTest.Tour do
  @moduledoc false
  # Every shape of association rows an entry form can have
  # (BrandoAdmin.AssociationRowSequencesTest): a sequenced list with an image,
  # a gallery and picks in its rows, a one-to-one, picks over a join, related
  # entries, and links to other records.
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Tour",
    singular: "tour",
    plural: "tours",
    gettext_module: Brando.Gettext

  table "rowstest_tours"
  identifier "{{ entry.title }}"
  persist_identifier false
  authorization(key: "brando.rows_test.tour")

  trait Brando.RowsTest.BeforeSave
  trait :revisioned

  attributes do
    attribute :title, :string, required: true
  end

  relations do
    relation :stops, :has_many,
      module: Brando.RowsTest.TourStop,
      on_replace: :delete,
      preload_order: [asc: :sequence, asc: :id],
      sort_param: :sort_stop_ids,
      drop_param: :drop_stop_ids,
      cast: true

    relation :guide, :has_one, module: Brando.RowsTest.TourGuide, on_replace: :delete, cast: true

    relation :tour_modules, :has_many,
      module: Brando.RowsTest.TourModule,
      on_replace: :delete,
      preload_order: [asc: :sequence, asc: :id],
      sort_param: :sort_tour_module_ids,
      cast: true

    relation :palettes, :many_to_many,
      module: Brando.Content.Palette,
      join_through: "rowstest_tours_palettes",
      on_replace: :delete,
      cast: true

    relation :related_entries, :entries
  end

  def modules(_, _), do: Brando.Content.list_modules!(%{filter: %{namespace: "tour"}, order: "asc id"})

  forms do
    form do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text

          input :tour_modules, :multi_select,
            options: &__MODULE__.modules/2,
            relation_key: :module_id,
            relation: :module,
            resetable: true

          input :related_entries, :entries, sources: [{Brando.Pages.Page, %{}}]

          inputs_for :palettes do
            component BrandoAdmin.RowsTest.PalettesInput
          end
        end

        fieldset do
          inputs_for :stops do
            cardinality :many
            style :inline
            default %{}

            input :label, :text
            input :minutes, :number
            input :note, :i18n_text
            input :cover, :image
            input :photos, :gallery

            input :stop_modules, :multi_select,
              options: &__MODULE__.modules/2,
              relation_key: :module_id,
              relation: :module
          end

          inputs_for :guide do
            cardinality :one

            input :name, :text
            input :phone, :phone
          end
        end
      end
    end

    # The stops as cards, a new one of which has a name to start with
    form :cards do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :stops do
            cardinality :many
            style {:transformer, :cover}
            default %{label: "New stop"}

            input :label, :text
            input :minutes, :number
            input :note, :i18n_text
            input :photos, :gallery
          end
        end
      end
    end

    # The same in a grid, where a card's inputs are in a modal
    form :grid_cards do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :stops do
            cardinality :many
            style {:transformer, :cover}
            layout :grid
            listing &Brando.SyncTest.ItemSummary.row/1
            default %{label: "New stop"}

            input :label, :text
            input :photos, :gallery

            input :stop_modules, :multi_select,
              options: &__MODULE__.modules/2,
              relation_key: :module_id,
              relation: :module
          end
        end
      end
    end

    # The stops' galleries are locked
    form :locked_photos do
      tab "Content" do
        fieldset do
          input :title, :text

          inputs_for :stops do
            cardinality :many
            style :inline
            default %{}

            input :label, :text
            input :photos, :gallery, readonly: true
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
  end
end

defmodule Brando.RowsTest.TourStop do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "TourStop",
    singular: "tour_stop",
    plural: "tour_stops",
    gettext_module: Brando.Gettext

  table "rowstest_tour_stops"
  trait :sequenced

  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string, required: true
    attribute :minutes, :integer
    attribute :note, :i18n_string
  end

  assets do
    asset :cover, :image, cfg: :default
    asset :photos, :gallery, cfg: :default
    # In no form. It can show the gallery `photos` has.
    asset :plans, :gallery, cfg: :default
  end

  relations do
    relation :tour, :belongs_to, module: Brando.RowsTest.Tour

    # Its rows say themselves that they go (`@allow_mark_as_deleted`), as a
    # multi-select asks for
    relation :stop_modules, :has_many,
      module: Brando.RowsTest.TourStopModule,
      foreign_key: :stop_id,
      preload_order: [asc: :sequence, asc: :id],
      sort_param: :sort_stop_module_ids,
      cast: true
  end
end

defmodule Brando.RowsTest.TourStopModule do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "TourStopModule",
    singular: "tour_stop_module",
    plural: "tour_stop_modules",
    gettext_module: Brando.Gettext

  table "rowstest_tour_stop_modules"
  @allow_mark_as_deleted true
  trait :sequenced

  identifier false
  persist_identifier false

  relations do
    relation :stop, :belongs_to, module: Brando.RowsTest.TourStop
    relation :module, :belongs_to, module: Brando.Content.Module
  end
end

defmodule Brando.RowsTest.TourModule do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "TourModule",
    singular: "tour_module",
    plural: "tour_modules",
    gettext_module: Brando.Gettext

  table "rowstest_tour_modules"
  @allow_mark_as_deleted true
  trait :sequenced

  identifier false
  persist_identifier false

  relations do
    relation :tour, :belongs_to, module: Brando.RowsTest.Tour
    relation :module, :belongs_to, module: Brando.Content.Module
  end
end

defmodule Brando.RowsTest.TourGuide do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "TourGuide",
    singular: "tour_guide",
    plural: "tour_guides",
    gettext_module: Brando.Gettext

  table "rowstest_tour_guides"

  identifier false
  persist_identifier false

  attributes do
    attribute :name, :string
    attribute :phone, :string
  end

  relations do
    relation :tour, :belongs_to, module: Brando.RowsTest.Tour
  end
end

defmodule BrandoAdmin.RowsTest.PalettesInput do
  @moduledoc false
  # A site's own checkboxes, one for each palette: the ids of those chosen
  use Phoenix.LiveComponent

  alias Ecto.Changeset

  def render(assigns) do
    chosen = for %Changeset{action: action, data: palette} <- rows(assigns.field), action != :replace, do: palette.id
    assigns = assign(assigns, chosen: chosen, palettes: Brando.Content.list_palettes!(%{order: "asc id"}))

    ~H"""
    <div id={@id}>
      <input type="hidden" name={"#{@field.name}[]"} value="" />
      <input
        :for={palette <- @palettes}
        type="checkbox"
        name={"#{@field.name}[]"}
        value={palette.id}
        checked={palette.id in @chosen}
      />
    </div>
    """
  end

  defp rows(field), do: Changeset.get_assoc(field.form.source, field.field)
end

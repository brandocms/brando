defmodule E2eProject.Projects.Client do
  @moduledoc """
  Blueprint for Client
  """

  use Brando.Blueprint,
    application: "E2eProject",
    domain: "Projects",
    schema: "Client",
    singular: "client",
    plural: "clients"

  use Gettext, backend: E2eProjectAdmin.Gettext
  import Brando.Blueprint.Listings.Components.Core

  alias E2eProject.Projects

  content_icon "handshake"

  trait Brando.Trait.Creator
  trait Brando.Trait.Status
  trait Brando.Trait.Timestamped
  trait Brando.Trait.Translatable

  identifier "{{ entry.name }}"
  absolute_url ~H|{route_i18n(@entry, :client_path, :detail, [@entry.slug])}|

  attributes do
    attribute :name, :text, required: true
    attribute :slug, :slug, unique: [prevent_collision: true], required: true
  end

  relations do
    relation :projects, :has_many, module: Projects.Project

    relation :inline_rows, :has_many,
      module: Projects.InlineRow,
      cast: true,
      drop_param: :drop_inline_rows_ids,
      sort_param: :sort_inline_rows_ids,
      on_replace: :delete,
      preload_order: [asc: :sequence]
  end

  listings do
    listing do
      query %{
        order: [{:asc, :name}]
      }

      filter(
        label: gettext("Name"),
        key: "name"
      )

      component &__MODULE__.listing_row/1
    end
  end

  forms do
    # The project form's Create client dialog (select-create.spec.js):
    # published, so the client select's options list it
    form :quick do
      default_params %{"status" => "published"}

      tab gettext("Content") do
        fieldset do
          size :full
          input :name, :text, label: t("Name")
          input :slug, :slug, source: :name, label: t("Slug")
        end
      end
    end

    # An `:entries` input in each row. Opened at
    # /admin/projects/clients/related_rows/:entry_id.
    form :related_rows do
      tab gettext("Content") do
        fieldset do
          size :half
          input :name, :text, label: t("Name")
          input :slug, :slug, source: :name, label: t("Slug")
        end

        fieldset do
          size :full

          inputs_for :inline_rows do
            label "Rows"
            cardinality :many
            default %{title: "New row", status: :published}

            input :title, :text, label: "Title"

            input :related_entries, :entries,
              label: "Related entries",
              sources: [{Projects.Project, %{order: "asc title", status: :published}}]
          end
        end
      end
    end

    # New clients and their rows start without a status, and the form is
    # drawn outside the entry layout, so both status inputs are in the body
    # (status-error.spec.js). Opened at /admin/projects/clients/create/unset-status.
    form :unset_status do
      tab gettext("Content") do
        fieldset do
          size :full
          input :status, :status
        end

        fieldset do
          size :half
          input :name, :text, label: t("Name")
          input :slug, :slug, source: :name, label: t("Slug")
        end

        fieldset do
          size :full

          inputs_for :inline_rows do
            label "Rows"
            style :inline
            cardinality :many
            default %{title: "New row"}

            input :status, :status, compact: true
            input :title, :text, label: "Title"
          end
        end
      end
    end

    # The status drawn as plain radios, in the body and in each row, outside
    # the entry layout (radio-error.spec.js). New clients and their rows
    # start without a status. Opened at /admin/projects/clients/create/radio-status
    # and /admin/projects/clients/update/:id/radio-status.
    form :radio_status do
      tab gettext("Content") do
        fieldset do
          size :half
          input :status, :radios, label: "Status", options: &__MODULE__.status_options/2
          input :name, :text, label: t("Name")
        end

        fieldset do
          size :full

          inputs_for :inline_rows do
            label "Rows"
            style :inline
            cardinality :many
            default %{title: "New row"}

            input :status, :radios, label: "Status", options: &__MODULE__.status_options/2
            input :title, :text, label: "Title"
          end
        end
      end
    end

    # The same persisted rows through the transformer state/save path.
    form :transformer do
      tab gettext("Content") do
        fieldset do
          input :name, :text, label: t("Name")
          # A card has one too
          input :slug, :text, label: "Address"

          inputs_for :inline_rows do
            cardinality :many
            style {:transformer, :cover}
            default %{status: :published}

            input :title, :text, label: t("Title")
            input :slug, :text, label: "Card address"
            input :label, :i18n_text
            input :description, :i18n_textarea
            input :phone, :phone, label: "Phone"
            input :notes, :code, debounce: "blur"
            input :aliases, :string_list

            input :tags, :multi_select,
              options: [%{label: "Red", value: "red"}, %{label: "Green", value: "green"}, %{label: "Blue", value: "blue"}]

            input :featured, :checkbox
            input :size, :radios, options: &__MODULE__.size_options/2
            input :kind, :select, options: &__MODULE__.kind_options/2
          end
        end
      end
    end

    # A new client with cards
    form :transformer_create do
      default_params %{"status" => "draft"}

      tab gettext("Content") do
        fieldset do
          input :status, :status
          input :name, :text, label: t("Name")
          input :slug, :text, label: "Address"

          inputs_for :inline_rows do
            cardinality :many
            style {:transformer, :cover}
            default %{status: :draft}

            input :title, :text, label: t("Title")
            input :slug, :text, label: "Card address"
          end
        end
      end
    end

    form :transformer_grid do
      tab gettext("Content") do
        fieldset do
          inputs_for :inline_rows do
            cardinality :many
            style {:transformer, :cover}
            layout :grid
            listing &__MODULE__.row_title/1

            input :notes, :code
            input :key, :code, debounce: 1000
          end
        end
      end
    end

    form do
      default_params %{"status" => "draft"}

      tab gettext("Content") do
        fieldset do
          size :full
          input :status, :status
        end

        fieldset do
          size :half
          input :name, :text, label: t("Name")
          input :slug, :slug, source: :name, label: t("Slug")
        end
      end

      # Every input an inline subform can hold, on one line per row
      tab "Inline fields" do
        fieldset do
          size :full

          inputs_for :inline_rows do
            label "Inline rows"
            style :inline
            cardinality :many
            instructions "One of every input that fits on a line."
            default %{title: "New row", status: :published}

            input :status, :status, compact: true
            input :cover, :image, label: "Image"
            input :title, :text, label: "Title"
            input :slug, :slug, source: :title, label: "Slug"
            input :key, :text, monospace: true, label: "Key"
            input :notes, :textarea, label: "Notes"
            input :email, :email, label: "Email"
            input :phone, :phone, label: "Phone"
            input :amount, :number, label: "Amount"
            input :starts_on, :date, label: "Date", default: ~D[2027-01-01]
            input :starts_at, :datetime, label: "Date and time", default: ~U[2027-01-01 12:00:00Z]
            input :color, :color, label: "Colour", default: "#112233"
            input :kind, :select, label: "Kind", options: &__MODULE__.kind_options/2

            input :size, :radios,
              label: "Size",
              show_if: {:kind, ["exhibition"]},
              options: &__MODULE__.size_options/2

            input :featured, :toggle, label: "Featured"
            input :confirmed, :checkbox, label: "Confirmed"
            input :aliases, :string_list, label: "Aliases"
            input :attachment, :file, label: "File"
            input :clip, :video, label: "Video"
          end
        end
      end
    end
  end

  def row_title(assigns) do
    ~H"""
    <span>{@entry.title}</span>
    """
  end

  def kind_options(_, _) do
    [
      %{label: "Talk", value: "talk"},
      %{label: "Exhibition", value: "exhibition"},
      %{label: "Party", value: "party"}
    ]
  end

  def status_options(_form, _opts) do
    [%{label: "Draft", value: "draft"}, %{label: "Published", value: "published"}]
  end

  def size_options(_form, _opts) do
    [%{label: "S", value: "s"}, %{label: "M", value: "m"}, %{label: "L", value: "l"}]
  end

  def listing_row(assigns) do
    ~H"""
    <.update_link entry={@entry} columns={10}>
      {@entry.name}
    </.update_link>
    """
  end

  translations do
    context :naming do
      translate :singular, t("client")
      translate :plural, t("clients")
    end
  end
end

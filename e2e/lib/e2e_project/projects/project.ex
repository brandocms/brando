defmodule E2eProject.Projects.Project do
  @moduledoc """
  Blueprint for Project
  """

  use Brando.Blueprint,
    application: "E2eProject",
    domain: "Projects",
    schema: "Project",
    singular: "project",
    plural: "projects",
    extensions: [BrandoJsonApi.Resource, BrandoGraphql.Resource]

  import Brando.Blueprint.Listings.Components.Core
  import Ecto.Query

  alias E2eProject.Projects

  content_icon "folder-kanban"

  trait Brando.Trait.Creator
  trait Brando.Trait.Meta
  trait Brando.Trait.Revisioned
  trait Brando.Trait.ScheduledPublishing
  trait Brando.Trait.Sequenced
  trait Brando.Trait.SoftDelete, obfuscated_fields: [:slug]
  trait Brando.Trait.Status
  trait Brando.Trait.Timestamped
  trait Brando.Trait.Translatable
  trait Brando.Trait.Blocks

  identifier "{{ entry.title }}"
  absolute_url ~H|{route_i18n(@entry, :project_path, :detail, [@entry.slug])}|
  table "projects_projects"

  attributes do
    attribute :title, :text, required: true
    attribute :slug, :slug, unique: [prevent_collision: true], required: true
    attribute :full_case, :boolean, default: false
    attribute :introduction, :text, required: true
    attribute :summary, :text
  end

  assets do
    asset :listing_image, :image,
      cfg: %{
        upload_path: Path.join(["images", "projects", "listing_images"]),
        sizes: %{
          "micro" => %{"size" => "25", "quality" => 20, "crop" => false},
          "thumb" => %{"size" => "300x300>", "quality" => 70, "crop" => true},
          "small" => %{"size" => "700", "quality" => 70},
          "medium" => %{"size" => "1100", "quality" => 70},
          "large" => %{"size" => "1700", "quality" => 70},
          "xlarge" => %{"size" => "2100", "quality" => 70},
          "xlarge_crop" => %{"size" => "2100x1400>", "quality" => 70, "crop" => true}
        },
        srcset: %{
          default: [
            {"small", "700w"},
            {"medium", "1100w"},
            {"large", "1700w"},
            {"xlarge", "2100w"}
          ]
        }
      }

    asset :cover_video, :video,
      cfg: %{
        upload_path: Path.join(["videos", "projects", "cover_videos"])
      }

    # Uploads to Bunny, which the E2E app fakes (E2EFakeBunny)
    asset :bunny_video, :video,
      cfg: %{
        upload_strategy: :bunny
      }

    asset :no_upload_video, :video,
      cfg: %{
        upload_strategy: :none
      }

    asset :cover_file, :file,
      cfg: %{
        allowed_mimetypes: ["application/pdf"],
        upload_path: Path.join(["files", "projects", "cover_files"])
      }

    asset :project_gallery, :gallery,
      cfg: %{
        upload_path: Path.join(["images", "projects", "project_gallery"]),
        sizes: %{
          "micro" => %{"size" => "25", "quality" => 20, "crop" => false},
          "thumb" => %{"size" => "300x300>", "quality" => 70, "crop" => true},
          "small" => %{"size" => "700", "quality" => 70, "crop" => true, "ratio" => "3/2"},
          "medium" => %{"size" => "1100", "quality" => 70, "crop" => true, "ratio" => "3/2"},
          "large" => %{"size" => "1700", "quality" => 70, "crop" => true, "ratio" => "3/2"},
          "xlarge" => %{"size" => "2100", "quality" => 70, "crop" => true, "ratio" => "3/2"}
        },
        srcset: %{
          default: [
            {"small", "700w"},
            {"medium", "1100w"},
            {"large", "1700w"},
            {"xlarge", "2100w"}
          ]
        }
      }
  end

  relations do
    relation :project_categories, :has_many,
      module: Projects.ProjectCategory,
      preload_order: [{:asc, :sequence}],
      drop_param: :drop_category_ids,
      sort_param: :sort_category_ids,
      on_replace: :delete_if_exists,
      cast: true

    relation :client, :belongs_to, module: Projects.Client, required: true
    relation :related_entries, :entries, constraints: [max_length: 3]
    relation :blocks, :has_many, module: :blocks
    relation :introduction_notes, :has_many, module: :blocks
  end

  translations do
    context :naming do
      translate :singular, t("case")
      translate :plural, t("cases")
    end
  end

  listings do
    listing do
      query %{
        order: [{:asc, :sequence}, {:desc, :inserted_at}]
      }

      # Text filter
      filter(
        label: gettext("Title"),
        key: "title"
      )

      # Boolean filter
      filter(
        label: gettext("Full case only"),
        key: "full_case",
        type: :boolean,
        default: false
      )

      # Select filter with static options
      filter do
        label gettext("Status")
        key("status_filter")
        type :select
        default nil

        option("All", nil)
        option("Published", "published")
        option("Draft", "draft")
      end

      component &__MODULE__.listing_row/1
    end
  end

  forms do
    # A second editor can open the same rich column in a plain text input.
    form :plain do
      tab gettext("Content") do
        fieldset do
          input :title, :text, label: t("Title")
          input :introduction, :text, label: t("Introduction")
        end
      end
    end

    # The inputs the inline row fixture can't hold, declared locked
    # (locked-inputs.spec.js). Opened at /admin/projects/projects/locked/:entry_id.
    form :locked do
      tab gettext("Content") do
        fieldset do
          size :half
          input :title, :text, label: t("Title"), readonly: true
          input :introduction, :rich_text, label: t("Introduction"), extensions: ["p", "bold"], readonly: true
          input :full_case, :toggle, label: t("Full case"), disabled: true

          input :project_categories, :multi_select,
            options: &__MODULE__.get_categories/2,
            relation_key: :category_id,
            relation: :category,
            resetable: true,
            label: t("Categories"),
            disabled: true

          input :client_id, :select,
            options: &__MODULE__.get_clients/2,
            resetable: true,
            label: t("Client"),
            readonly: true
        end

        fieldset do
          size :half
          input :project_gallery, :gallery, label: t("Project gallery"), readonly: true

          input :related_entries, :entries,
            sources: [{__MODULE__, %{preload: [], order: "asc title", status: :published}}],
            label: t("Related entries"),
            disabled: true
        end
      end
    end

    form do
      default_params %{"status" => "draft"}
      blocks :blocks, label: "Blocks"

      tab gettext("Content") do
        fieldset do
          size :full
          input :status, :status
        end

        fieldset do
          size :half
          # AI actions (`ai_actions:`) show only where Brando.AI is
          # configured: the field-actions spec switches on a fake model
          # (`POST /e2e/field-ai/on`, E2eProject.FieldActionModel).
          input :title, :text,
            label: t("Title"),
            ai_actions: [
              suggest: [
                label: t("Suggest a title"),
                prompt: "Suggest a short title for the project.",
                from: [:introduction, :blocks],
                max: 60
              ],
              shorten: [
                label: t("Shorten"),
                prompt: "Shorten the title, keeping its meaning.",
                from: [:title],
                max: 40
              ]
            ]

          input :slug, :slug, source: :title, show_url: true, label: t("Slug")
          input :full_case, :toggle, label: t("Full case")

          input :introduction, :rich_text,
            label: t("Introduction"),
            footnotes: [blocks: :introduction_notes, module_set: "Footnotes"],
            instructions:
              t("Used for case listings and also the heading for the case detail page"),
            extensions: ["p", "bold", "link", "color"],
            write_with_ai: true,
            ai_actions: [
              summarize: [
                label: t("Write from the content"),
                prompt: "Write a short introduction to the project from its title and content.",
                from: [:title, :blocks],
                max: 300,
                tone: "plain and factual"
              ]
            ]

          # Rich text without `write_with_ai:`: no Write with AI
          # (write-with-ai.spec.js)
          input :summary, :rich_text, label: t("Summary"), extensions: ["p", "bold", "link"]

          input :project_categories, :multi_select,
            options: &__MODULE__.get_categories/2,
            relation_key: :category_id,
            relation: :category,
            resetable: true,
            label: t("Categories")

          input :client_id, :select,
            options: &__MODULE__.get_clients/2,
            update_relation: {:client, &__MODULE__.get_client/1},
            form: {Projects.Client, :quick},
            resetable: true,
            label: t("Client")
        end

        fieldset do
          size :half
          shaded true
          align :end

          input :listing_image, :image,
            label: t("Listing image"),
            instructions: t("Image for the project's listing page")

          input :cover_video, :video,
            label: t("Cover video"),
            instructions: t("Video for the project's cover")

          input :bunny_video, :video,
            label: t("Bunny video"),
            instructions: t("Uploads to Bunny Stream")

          input :no_upload_video, :video,
            label: t("Library video"),
            instructions: t("Picked from the library; uploads are off")

          input :cover_file, :file,
            label: t("Cover file"),
            instructions: t("PDF for the project's cover")

          input :project_gallery, :gallery,
            label: t("Project gallery"),
            instructions: t("Images are cropped to 3/2")

          input :related_entries, :entries,
            sources: [
              {__MODULE__, %{preload: [], order: "asc title", status: :published}}
            ],
            label: t("Related entries"),
            instructions: t("Max 3")
        end
      end
    end
  end

  def listing_row(assigns) do
    ~H"""
    <.field columns={2}>
      <%= if @entry.full_case do %>
        <div class="badge tiny">Case</div>
      <% end %>
    </.field>
    <.update_link entry={@entry} columns={6}>
      {@entry.title}
    </.update_link>
    <.url entry={@entry} />
    """
  end

  def get_categories(_, _) do
    Projects.list_categories!(%{status: :published, order: "asc title"})
  end

  def get_clients(_, _) do
    Projects.list_clients!(%{status: :published, order: "asc name"})
  end

  def get_client(client_id) do
    Projects.get_client!(client_id)
  end

  datasources do
    datasource :one_project do
      type :single

      list fn module, _language, _vars ->
        Brando.Content.list_identifiers(module, %{status: :published})
      end

      get fn identifier ->
        Projects.get_project(%{matches: %{id: identifier.entry_id}})
      end
    end

    datasource :all do
      type :list

      list fn _, _, _ ->
        Projects.list_projects(%{
          status: :published,
          order: [{:asc, :sequence}, {:desc, :inserted_at}],
          preload: [:categories, project_gallery: [gallery_objects: :image]]
        })
      end
    end

    datasource :featured do
      type :selection

      list &__MODULE__.published_identifiers/3
      get &__MODULE__.in_selection_order/1
    end

    # The featured projects, each with a day, a start time and a note for its
    # placement: the meta types with a date picker, and a text.
    datasource :dated do
      type :selection

      list &__MODULE__.published_identifiers/3
      get &__MODULE__.in_selection_order/1

      meta :day, :date, label: "Day"
      meta :starts_at, :datetime, label: "Starts"
      meta :note, :text, label: "Note"
    end
  end

  @doc "The published projects' identifiers, for a selection datasource to choose from."
  def published_identifiers(module, _language, _vars),
    do: Brando.Content.list_identifiers(module, %{status: :published})

  @doc "The projects `identifiers` name, in their order."
  def in_selection_order(identifiers) do
    entry_ids = Enum.map(identifiers, & &1.entry_id)

    results =
      from t in __MODULE__,
        where: t.id in ^entry_ids,
        order_by: fragment("array_position(?, ?)", ^entry_ids, t.id)

    {:ok, E2eProject.Repo.all(results)}
  end

  # The creator is credited as the author; the cover video and preloaded
  # video blocks become VideoObjects without being listed here.
  json_ld_schema Brando.JSONLD.Schema.Article do
    field :author, :person, & &1.creator
    field :headline, :string, & &1.title
    field :name, :string, & &1.title
    field :publisher, :identity
    field :datePublished, :datetime, & &1.inserted_at
    field :dateModified, :datetime, &Brando.Blueprint.Value.modified_at/1
    field :mainEntityOfPage, :current_url
    field :url, :current_url
  end

  json_api do
    type "projects"

    routes do
      index(:list_projects)
      show(:get_project)
    end

    hide_fields([:creator_id, :deleted_at, :marked_as_deleted])
  end

  graphql do
    type_name(:project)

    queries do
      list(:list_projects)
      get(:get_project)
    end

    hide_fields([:creator_id, :deleted_at, :marked_as_deleted])
  end
end

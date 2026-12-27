defmodule Brando.Pages.Page do
  @moduledoc """
  Ecto schema for the Page schema.
  """

  use Brando.Blueprint,
    application: "Brando",
    domain: "Pages",
    schema: "Page",
    singular: "page",
    plural: "pages",
    gettext_module: Brando.Gettext

  use Gettext, backend: Brando.Gettext
  import Brando.Blueprint.Listings.Components.Children, only: [children_button: 1]
  import Brando.Blueprint.Listings.Components.Core

  alias Brando.JSONLD
  alias Brando.Pages

  content_icon "file-text"

  @type t :: %__MODULE__{}

  @fragment_module Module.concat(["Brando", "Pages", "Fragment"])

  # Schema version for revision compatibility
  @schema_version 1

  def __schema_version__, do: @schema_version

  # ++ Traits
  trait :cast_polymorphic_embeds
  trait :creator
  trait :permalink

  trait :meta,
    ai_prompts: [
      meta_title: [
        prompt:
          "Write an SEO title tag based on the page title and rendered content. The `language` context value is the CMS language code (for example `en` = English, `no` = Norwegian); always write the output in that language. Return plain text only (no Markdown, no quotes, no emojis). Keep it clear, specific, and unique. Put the primary topic first. Target 50-60 characters; do not exceed 65 characters. If a brand name is clearly present in the source, place it at the end only if it fits naturally. Return exactly one title string.",
        context: [:title, :blocks, :language]
      ],
      meta_description: [
        prompt:
          "Write an SEO meta description based on the page title and rendered content. The `language` context value is the CMS language code (for example `en` = English, `no` = Norwegian); always write the output in that language. Return plain text only (no Markdown, no quotes, no emojis, no line breaks). Use one concise sentence in active voice with concrete value. Include key topic terms from the source naturally and avoid keyword stuffing. Target 140-155 characters; do not exceed 160 characters. Return exactly one description string.",
        context: [:title, :blocks, :language]
      ]
    ]

  trait :revisioned
  trait :scheduled_publishing
  trait :sequenced, append: true
  trait :soft_delete, obfuscated_fields: [:uri]
  trait :status
  trait :timestamped
  # Independent unless the application configures it, per site if need be:
  # `config :brando, Brando.Pages.Page, translatable: [mode: :synchronized, ...]`
  # (see Brando.Trait.Translatable.RuntimeConfig and the i18n guide).
  trait :translatable, runtime_config: true
  trait :blocks
  trait Brando.Pages.Page.PreventParentCycles, compile_with: Brando.Trait.NoopCompiler

  # --

  @derived_fields ~w(
    id
    uri
    language
    title
    has_url
    is_homepage
    template
    status
    css_classes
    creator_id
    parent_id
    meta_title
    meta_description
    meta_image
    sequence
    breadcrumbs
    vars
    inserted_at
    updated_at
    deleted_at
    publish_at
  )a

  identifier "{{ entry.title }}"

  # A page with has_url: false (an organisational section, the 404 and 410
  # pages) has no public URL.
  absolute_url ~H"""
               {if(@entry.uri == "index",
                 do: route_i18n(@entry, :page_path, :index),
                 else: route_i18n(@entry, :page_path, :show, [@entry.uri])
               )}
               """,
               only: %{has_url: true}

  attributes do
    attribute :title, :string, required: true
    attribute :uri, :string, required: true, unique: [prevent_collision: :language]
    attribute :template, :string, required: true
    attribute :is_homepage, :boolean
    attribute :has_url, :boolean, default: true
    attribute :css_classes, :string
    attribute :json_ld_type, :string, default: "WebPage"
    attribute :breadcrumbs, {:array, :map}, default: []
  end

  relations do
    relation :parent, :belongs_to, module: __MODULE__
    relation :children, :has_many, module: __MODULE__, foreign_key: :parent_id
    relation :fragments, :has_many, module: @fragment_module
    relation :blocks, :has_many, module: :blocks

    relation :vars, :has_many,
      module: Brando.Content.Var,
      on_replace: :delete_if_exists,
      preload_order: [asc: :sequence, asc: :id],
      cast: true,
      sort_param: :sort_var_ids,
      drop_param: :drop_var_ids
  end

  @derive {Jason.Encoder, only: @derived_fields}

  listings do
    listing do
      query %{
        filter: %{parents: true},
        preload: [
          fragments: %{
            module: @fragment_module,
            order: [asc: :sequence, asc: :id],
            preload: [creator: :avatar, updated_by: :avatar],
            hide_deleted: true
          },
          children: %{
            module: __MODULE__,
            order: [asc: :sequence, asc: :id],
            preload: [:alternate_entries, creator: :avatar, updated_by: :avatar],
            hide_deleted: true
          }
        ],
        order: [{:asc, :sequence}, {:desc, :inserted_at}]
      }

      sort :default, label: t("Default"), order: [{:asc, :sequence}, {:desc, :inserted_at}]
      sort :title_asc, label: t("Title &darr;"), order: "asc title"
      sort :title_desc, label: t("Title &uarr;"), order: "desc title"

      filter label: t("URI"), key: "uri"
      filter label: t("Title"), key: "title"

      action label: t("Create subpage"), event: "create_subpage"
      action label: t("Create fragment"), event: "create_fragment"

      child_listing name: :page_children, schema: Brando.Pages.Page
      child_listing name: :fragment_children, schema: @fragment_module, style: :chips, add: "create_fragment"

      component &__MODULE__.listing_row/1
    end

    listing :fragment_children do
      action label: t("Edit fragment"), event: "edit_fragment"
      action label: t("Duplicate fragment"), event: "duplicate_fragment"
      action label: t("Delete fragment"), event: "delete_fragment", confirm: t("Are you sure?")
      default_actions false
      component &__MODULE__.listing_fragment_row/1
    end

    listing :page_children do
      action label: t("Edit sub page"), event: "edit_subpage"
      action label: t("Duplicate sub page"), event: "duplicate_entry"
      action label: t("Delete sub page"), event: "delete_entry", confirm: t("Are you sure?")
      default_actions false
      component &__MODULE__.listing_child_row/1
    end
  end

  def listing_row(assigns) do
    assigns =
      assign(
        assigns,
        :url,
        assigns.entry.has_url && (Brando.Blueprint.URL.resolve(assigns.entry) || gettext("<no URL>"))
      )

    ~H"""
    <.update_link class="listing-title" entry={@entry} columns={7}>
      {@entry.title}
      <:before>
        <span :if={@entry.is_homepage} class="listing-home" title={gettext("This page is marked as the homepage.")}>
          <Brando.HTML.Icon.icon name="house" />
        </span>
      </:before>
      <:outside>
        <br />
        <div :if={@entry.has_url} class="badge lowercase no-border">
          <a class="flex-h" href={@url} target="_blank">
            <Brando.HTML.Icon.icon name="globe" class="s mr-1" />
            {@url}
          </a>
        </div>
      </:outside>
    </.update_link>
    <.children_button entry={@entry} fields={[:children, :fragments]} />
    """
  end

  # A chip under its page (`style: :chips`): the title and the key the
  # templates use.
  def listing_fragment_row(assigns) do
    ~H"""
    <.update_link class="listing-title" entry={@entry} columns={nil}>
      {@entry.title}
      <:outside>
        <span class="child-chip-key">{@entry.parent_key}/{@entry.key}</span>
      </:outside>
    </.update_link>
    """
  end

  def listing_child_row(assigns) do
    assigns =
      assign(assigns, :url, Brando.Blueprint.URL.resolve(assigns.entry))

    ~H"""
    <.update_link class="listing-title" entry={@entry} columns={6}>
      {@entry.title}
      <:outside>
        <br />

        <div class="badge no-border lowercase">
          <a class="flex-h" href={@url} target="_blank">
            <Brando.HTML.Icon.icon name="globe" class="s mr-1" />
            {@url}
          </a>
        </div>
      </:outside>
    </.update_link>
    """
  end

  forms do
    form do
      default_params %{status: :draft, template: "default.html"}
      blocks :blocks, label: t("Blocks")

      tab t("Content") do
        fieldset do
          input :status, :status, label: t("Status")
        end

        fieldset do
          size :half
          input :title, :text, label: t("Title")

          input :uri, :slug,
            source: :title,
            prefix: &__MODULE__.uri_prefix/1,
            show_url: true,
            monospace: true,
            label: t("URI")
        end

        fieldset do
          size :half

          input :language, :select,
            options: :languages,
            hidden: &Brando.I18n.SingleLanguage.single_language?/1,
            narrow: true,
            label: t("Language")

          input :parent_id, :select,
            options: &__MODULE__.get_parents/2,
            options_depends_on: [:id, :language],
            resetable: true,
            label: t("Parent page")
        end
      end

      tab t("Advanced") do
        fieldset do
          size :half

          input :is_homepage, :toggle,
            label: t("Homepage"),
            instructions: t("Page is loaded at root address")

          input :has_url, :toggle,
            label: t("Has URL"),
            instructions: t("Page has an URL and should be included in sitemap")

          input :template, :select,
            options: &__MODULE__.get_templates/2,
            options_depends_on: [],
            monospace: true,
            label: t("Template")

          input :css_classes, :text, label: t("CSS classes")

          input :json_ld_type, :select,
            options: [
              %{value: "WebPage", label: t("Web Page"), instructions: t("Default. Generic web page")},
              %{value: "AboutPage", label: t("About Page"), instructions: t("About the organization")},
              %{value: "CollectionPage", label: t("Collection Page"), instructions: t("Listings, archives, indexes")},
              %{value: "ContactPage", label: t("Contact Page"), instructions: t("Contact information")},
              %{value: "FAQPage", label: t("FAQ Page"), instructions: t("Frequently asked questions")},
              %{value: "ItemPage", label: t("Item Page"), instructions: t("Individual item in a collection")},
              %{value: "ProfilePage", label: t("Profile Page"), instructions: t("Person or user profile")},
              %{value: "SearchResultsPage", label: t("Search Results Page"), instructions: t("Search results")}
            ],
            label: t("Structured data type")
        end

        fieldset do
          inputs_for :vars do
            label t("Page variables")
            component :vars
          end
        end
      end
    end
  end

  meta_schema do
    field ["description", "og:description"], & &1.meta_description
    field ["title", "og:title"], &fallback([Map.get(&1, :meta_title), Map.get(&1, :title)])
    field "og:image", &Map.get(&1, :meta_image)
    field "og:locale", &encode_locale(Map.get(&1, :language))
  end

  json_ld_schema JSONLD.Schema.Article do
    field :author, :identity
    field :copyrightHolder, :identity
    field :creator, :identity
    field :publisher, :identity
    field :copyrightYear, :integer, & &1.inserted_at.year
    field :dateModified, :datetime, &Brando.Blueprint.Value.modified_at/1
    field :datePublished, :datetime, & &1.inserted_at
    field :description, :string, & &1.meta_description
    field :headline, :string, & &1.title
    field :image, :image, & &1.meta_image
    field :inLanguage, :language
    field :mainEntityOfPage, :current_url
    field :name, :string, & &1.title
    field :url, :current_url
  end

  translations do
    context :naming do
      translate :singular, t("page")
      translate :plural, t("pages")
    end
  end

  def get_templates(_, _) do
    {:ok, templates} = Pages.list_templates()
    Enum.map(templates, &%{value: &1, label: &1})
  end

  def get_parents(form, _) do
    id = Ecto.Changeset.get_field(form.source, :id)
    language = Ecto.Changeset.get_field(form.source, :language)

    # Only a loaded enum value matches. Ecto would also cast "en" to :en in a query.
    cond do
      is_nil(language) -> parent_options(%{parents: true}, id)
      language in Ecto.Enum.values(__MODULE__, :language) -> parent_options(%{parents: true, language: language}, id)
      true -> []
    end
  end

  defp parent_options(filter, id) do
    # Select builds the page identifier, including its URL, with skip_cover: true.
    Pages.list_pages!(%{
      filter: filter,
      select: {:struct, [:id, :language, :title, :status, :uri, :has_url, :updated_at]}
    })
    |> Enum.reject(&(&1.id == id))
  end

  @doc """
  What a new page's URI starts with: its parent's URI and a slash, since a
  page resolves by its whole path (a child of `about` is `about/team`). Empty
  without a parent, or under the homepage.
  """
  def uri_prefix(%Ecto.Changeset{} = changeset) do
    with parent_id when not is_nil(parent_id) <- Ecto.Changeset.get_field(changeset, :parent_id),
         {:ok, %{uri: uri}} when uri not in [nil, "", "index"] <- Pages.get_page(parent_id) do
      uri <> "/"
    else
      _ -> ""
    end
  end

  defimpl Phoenix.HTML.Safe do
    def to_iodata(page) do
      page
      |> Brando.FrontendEdit.rendered_html(:blocks)
      |> Phoenix.HTML.raw()
      |> Phoenix.HTML.Safe.to_iodata()
      |> Brando.HTML.replace_timestamp()
      |> Brando.Forms.Delivery.finalize()
    end
  end

  factory %{
    uri: "a-key",
    language: "en",
    title: "Page Title",
    html: nil,
    template: "default.html",
    data: nil,
    vars: [],
    status: :published,
    creator: nil,
    parent_id: nil,
    meta_image: nil
  }
end

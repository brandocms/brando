defmodule Brando.Pages.Fragment do
  @moduledoc """
  Ecto schema for the Fragment schema.
  """

  @type t :: %__MODULE__{}

  # Schema version for revision compatibility
  @schema_version 1

  def __schema_version__, do: @schema_version

  use Brando.Blueprint,
    application: "Brando",
    domain: "Pages",
    schema: "Fragment",
    singular: "fragment",
    plural: "fragments",
    gettext_module: Brando.Gettext

  use Gettext, backend: Brando.Gettext
  alias Brando.Pages

  content_icon "puzzle"

  trait :creator
  trait :revisioned
  trait :scheduled_publishing
  trait :sequenced
  trait :soft_delete
  trait :status
  trait :timestamped
  # Language versions keep the same keys. Independent unless the application
  # configures it, as for pages: `config :brando, Brando.Pages.Fragment,
  # translatable: [mode: :synchronized, ...]` (see the i18n guide). A
  # synchronized translation belongs to its page's version in its language.
  trait :translatable,
    runtime_config: true,
    matched_by: [:parent_key, :key],
    always_source_controlled: [:page]

  trait :blocks
  trait :blocks_prevent_circular_references
  trait Brando.Pages.Fragment.KeyFormat

  identifier "[{{ entry.parent_key }}/{{ entry.key }}] {{ entry.title }}"
  persist_identifier false

  @derived_fields ~w(
    id
    title
    parent_key
    key
    language
    wrapper
    sequence
    creator_id
    page_id
    inserted_at
    updated_at
    deleted_at
  )a

  @derive {Jason.Encoder, only: @derived_fields}

  attributes do
    attribute :title, :string

    # Identifiers, held to their format by `Brando.Pages.Fragment.KeyFormat`
    attribute :parent_key, :string, required: true
    attribute :key, :string, required: true

    attribute :wrapper, :string
  end

  relations do
    relation :page, :belongs_to, module: Brando.Pages.Page
    relation :blocks, :has_many, module: :blocks
  end

  translations do
    context :naming do
      translate :singular, t("fragment")
      translate :plural, t("fragments")
    end
  end

  forms do
    form do
      redirect_on_save &__MODULE__.redirect/3

      blocks :blocks, label: t("Blocks")

      tab t("Content") do
        fieldset do
          input :status, :status, label: t("Status")
        end

        alert :warning,
              t(
                "Templates look this fragment up by its parent key and key. Pages that use it " <>
                  "won't find it under the new ones until their templates are changed too."
              ),
              show_if: &__MODULE__.key_changed?/1

        fieldset do
          size :half
          input :title, :text, label: t("Title")

          input :parent_key, :text,
            monospace: true,
            label: t("Parent key"),
            placeholder: t("parent_key"),
            instructions: t("Letters, digits, spaces and _ - . / ( ), with no space first or last")

          input :key, :text,
            monospace: true,
            label: t("Key"),
            placeholder: t("key"),
            instructions: t("Letters, digits, spaces and _ - . / ( ), with no space first or last")
        end

        fieldset do
          size :half

          input :language, :select,
            hidden: &Brando.I18n.SingleLanguage.single_language?/1,
            options: :languages,
            narrow: true,
            label: t("Language")

          input :page_id, :select,
            options: &__MODULE__.get_pages/2,
            resetable: true,
            label: t("Parent page")
        end
      end

      tab t("Advanced") do
        # Markup around the fragment, printed as it is: a superuser's, as
        # module code is (`Brando.Authorization.Catalog.superuser_only_fields/1`)
        fieldset do
          superuser true

          input :wrapper, :code,
            label: t("Wrapper"),
            instructions: t("You can access the fragment's rendered content as <code>{{ content }}</code>")
        end
      end
    end
  end

  def redirect(socket, _entry, _) do
    Brando.routes().admin_live_path(socket, BrandoAdmin.Pages.PageListLive)
  end

  @doc false
  # A saved fragment whose parent key or key is being edited.
  def key_changed?(%{source: %Ecto.Changeset{data: %{id: id}, changes: changes}}) when not is_nil(id),
    do: Map.has_key?(changes, :parent_key) or Map.has_key?(changes, :key)

  def key_changed?(_form), do: false

  def get_pages(_, _) do
    {:ok, pages} = Pages.list_pages(%{select: [:id, :language, :title]})

    Enum.map(
      pages,
      &%{value: to_string(&1.id), label: "[#{String.upcase(to_string(&1.language))}] #{&1.title}"}
    )
  end

  # An unpublished fragment renders nothing, as when a block embeds it.
  defimpl Phoenix.HTML.Safe do
    def to_iodata(%{status: status}) when status != :published, do: []

    def to_iodata(%{wrapper: nil} = fragment) do
      fragment
      |> Brando.FrontendEdit.rendered_html(:blocks)
      |> Brando.Forms.Delivery.finalize()
      |> Phoenix.HTML.raw()
      |> Phoenix.HTML.Safe.to_iodata()
    end

    def to_iodata(%{wrapper: wrapper} = fragment) do
      wrapper
      |> String.replace("{{ content }}", Brando.FrontendEdit.rendered_html(fragment, :blocks) || "")
      |> String.replace("{{ parent_key }}", text(fragment.parent_key))
      |> String.replace("{{ key }}", text(fragment.key))
      |> String.replace("{{ language }}", to_string(fragment.language))
      |> Brando.Forms.Delivery.finalize()
      |> Phoenix.HTML.raw()
      |> Phoenix.HTML.Safe.to_iodata()
    end

    # An editor's value in a superuser's markup. Its braces are entities, so it
    # can't bring a placeholder of its own.
    defp text(value) do
      value
      |> Phoenix.HTML.html_escape()
      |> Phoenix.HTML.safe_to_string()
      |> Brando.Villain.InertLiquid.encode()
    end
  end
end

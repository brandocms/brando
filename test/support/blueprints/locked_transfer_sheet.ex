# A content type to import whose rows are records of their own, with inputs that
# are locked for anyone but a superuser (TransferLockedFieldsTest): in its items `cover`,
# the gallery `plans` and `minutes`, which may not be shown, and in its one author `phone`.
# Its people are a list of pages, each with a locked `credit` (Proposals.LockedFieldsTest).
# So are its crew, which have an open `role` and a locked `stand_in` too, and its seals have
# a locked `mark` and nothing else. Its `home` and `banner`, and the `sketches` of an item,
# are locked by their keys. Of the crew, `second` is open by its key in one form and locked by
# its name in the other. The pages that a member has are in no form, and those of a person
# are.
defmodule Brando.LockedTransferTest.Sheet do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedTransferTest",
    schema: "Sheet",
    singular: "sheet",
    plural: "sheets",
    gettext_module: Brando.Gettext

  table "lockedtest_sheets"
  authorization(key: "brando.locked_transfer_test.sheet")

  identifier "{{ entry.title }}"

  attributes do
    attribute :title, :string, required: true
  end

  assets do
    asset :banner, :gallery, cfg: :default
  end

  relations do
    relation :items, :has_many,
      module: Brando.LockedTransferTest.Item,
      on_replace: :delete,
      preload_order: [asc: :sequence],
      cast: true,
      sort_param: :sort_items_ids,
      drop_param: :drop_items_ids

    relation :author, :has_one,
      module: Brando.LockedTransferTest.Author,
      on_replace: :delete,
      cast: true

    relation :people, :has_many,
      module: Brando.LockedTransferTest.Person,
      on_replace: :delete,
      preload_order: [asc: :sequence],
      cast: true,
      sort_param: :sort_people_ids,
      drop_param: :drop_people_ids

    relation :crew, :has_many,
      module: Brando.LockedTransferTest.Member,
      on_replace: :delete,
      preload_order: [asc: :sequence],
      cast: true,
      sort_param: :sort_crew_ids,
      drop_param: :drop_crew_ids

    relation :seals, :embeds_many,
      module: Brando.LockedTransferTest.Seal,
      on_replace: :delete,
      sort_param: :sort_seals_ids,
      drop_param: :drop_seals_ids

    relation :home, :belongs_to, module: Brando.Pages.Page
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
          input :title, :text
          input :home_id, :select, options: [], readonly: :unless_superuser
          input :banner_id, :number, readonly: :unless_superuser
        end

        fieldset do
          inputs_for :items do
            cardinality :many

            input :label, :text
            input :photos, :gallery
            input :minutes, :number, readonly: :unless_superuser, default: 5
            input :cover, :image, disabled: :unless_superuser
            input :plans, :gallery, disabled: :unless_superuser
            input :sketches_id, :number, disabled: :unless_superuser
          end

          inputs_for :author do
            cardinality :one
            default &__MODULE__.unsigned/2

            input :name, :text
            input :phone, :phone, disabled: :unless_superuser
          end

          inputs_for :people do
            cardinality :many

            input :credit, :text, readonly: :unless_superuser, default: "Desk"
            input :places, :multi_select, options: []
          end

          inputs_for :crew do
            cardinality :many

            input :role, :text
            input :credit, :text, readonly: :unless_superuser, default: "Desk"
            input :stand_in_id, :select, options: [], readonly: :unless_superuser
            input :second_id, :select, options: []
          end

          inputs_for :seals do
            cardinality :many

            input :mark, :text, readonly: :unless_superuser
          end
        end
      end
    end

    form :seconds do
      tab "Content" do
        fieldset do
          inputs_for :crew do
            cardinality :many

            input :second, :text, readonly: :unless_superuser
          end
        end
      end
    end
  end

  def unsigned(_sheet, _asset) do
    send(self(), :asked_author)
    struct!(Brando.LockedTransferTest.Author)
  end
end

defmodule Brando.LockedTransferTest.Item do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedTransferTest",
    schema: "Item",
    singular: "item",
    plural: "items",
    gettext_module: Brando.Gettext

  table "lockedtest_items"
  trait :sequenced

  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
    attribute :minutes, :integer, redact: true
  end

  assets do
    asset :cover, :image, cfg: :default
    asset :photos, :gallery, cfg: :default
    asset :plans, :gallery, cfg: :default
    asset :sketches, :gallery, cfg: :default
  end

  relations do
    relation :sheet, :belongs_to, module: Brando.LockedTransferTest.Sheet
  end
end

defmodule Brando.LockedTransferTest.Author do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedTransferTest",
    schema: "Author",
    singular: "author",
    plural: "authors",
    gettext_module: Brando.Gettext

  table "lockedtest_authors"

  identifier false
  persist_identifier false

  attributes do
    attribute :name, :string
    attribute :phone, :string
  end

  relations do
    relation :sheet, :belongs_to, module: Brando.LockedTransferTest.Sheet
  end
end

defmodule Brando.LockedTransferTest.Person do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedTransferTest",
    schema: "Person",
    singular: "person",
    plural: "people",
    gettext_module: Brando.Gettext

  table "lockedtest_people"
  trait :sequenced

  identifier false
  persist_identifier false

  attributes do
    attribute :credit, :string
  end

  relations do
    relation :sheet, :belongs_to, module: Brando.LockedTransferTest.Sheet
    relation :page, :belongs_to, module: Brando.Pages.Page

    relation :places, :many_to_many,
      module: Brando.Pages.Page,
      join_through: "lockedtest_people_pages",
      on_replace: :delete,
      cast: true
  end
end

defmodule Brando.LockedTransferTest.Member do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedTransferTest",
    schema: "Member",
    singular: "member",
    plural: "members",
    gettext_module: Brando.Gettext

  table "lockedtest_crew"
  trait :sequenced

  identifier false
  persist_identifier false

  attributes do
    attribute :role, :string
    attribute :credit, :string
  end

  relations do
    relation :sheet, :belongs_to, module: Brando.LockedTransferTest.Sheet
    relation :page, :belongs_to, module: Brando.Pages.Page
    relation :stand_in, :belongs_to, module: Brando.Pages.Page
    relation :second, :belongs_to, module: Brando.Pages.Page

    relation :places, :many_to_many,
      module: Brando.Pages.Page,
      join_through: "lockedtest_crew_pages",
      on_replace: :delete,
      cast: true
  end
end

defmodule Brando.LockedTransferTest.Seal do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "LockedTransferTest",
    schema: "Seal",
    singular: "seal",
    plural: "seals",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :mark, :string
  end
end

defmodule Brando.LockedTransferTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.LockedTransferTest.Sheet

  query :single, Sheet, do: fn query -> from(q in query) end

  matches Sheet do
    fn
      {:id, id}, query -> from t in query, where: t.id == ^id
    end
  end

  query :list, Sheet, do: fn query -> from(q in query) end

  mutation :create, Sheet
  mutation :update, Sheet
end

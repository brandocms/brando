# A code goes with the title "Recoded", whatever it was
defmodule Brando.RedactedTransferTest.Recoded do
  @moduledoc false
  use Brando.Trait

  @impl true
  def changeset_mutator(_module, _config, changeset, _user, _opts) do
    if Ecto.Changeset.get_change(changeset, :title) == "Recoded",
      do: Ecto.Changeset.put_change(changeset, :code, "another-code"),
      else: changeset
  end
end

# A content type with redacted attributes (TransferRedactedFieldsTest): its `code` and its
# `relay_password`, which goes by its name, the `key` of its doors, the `pin` of a door's
# hinges, which no form shows, the `secret` of its links, whose `service` is locked for
# anyone but a superuser and whose `place` no form shows, and the `phone` of its one
# keeper, which is required. A station and a door have `settings`, a map. Its
# stamps, with a `seal` and an `ink_password`, have no id to tell them by.
defmodule Brando.RedactedTransferTest.Station do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Station",
    singular: "station",
    plural: "stations",
    gettext_module: Brando.Gettext

  table "redactedtest_stations"
  authorization(key: "brando.redacted_transfer_test.station")

  trait Brando.RedactedTransferTest.Recoded

  identifier "{{ entry.title }}"

  attributes do
    attribute :title, :string, required: true
    attribute :code, :text, redact: true
    attribute :relay_password, :string
    attribute :settings, :map
  end

  relations do
    relation :vault, :belongs_to, module: Brando.RedactedTransferTest.Vault

    relation :doors, :has_many,
      module: Brando.RedactedTransferTest.Door,
      on_replace: :delete,
      preload_order: [asc: :sequence],
      cast: true,
      sort_param: :sort_doors_ids,
      drop_param: :drop_doors_ids

    relation :keeper, :has_one,
      module: Brando.RedactedTransferTest.Keeper,
      on_replace: :delete,
      cast: true

    relation :stamps, :embeds_many,
      module: Brando.RedactedTransferTest.Stamp,
      on_replace: :delete

    relation :links, :embeds_many,
      module: Brando.RedactedTransferTest.Link,
      on_replace: :delete,
      sort_param: :sort_links_ids,
      drop_param: :drop_links_ids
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
          input :code, :text, label: "Door code"
        end

        fieldset do
          inputs_for :doors do
            cardinality :many

            input :label, :text
            input :key, :text
          end

          inputs_for :keeper do
            cardinality :one

            input :name, :text
            input :phone, :phone
          end

          inputs_for :links do
            cardinality :many

            input :service, :text, readonly: :unless_superuser
            input :secret, :text
          end
        end
      end
    end
  end
end

# What a station points at, by a name that is redacted
defmodule Brando.RedactedTransferTest.Vault do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Vault",
    singular: "vault",
    plural: "vaults",
    gettext_module: Brando.Gettext

  table "redactedtest_vaults"
  authorization(key: "brando.redacted_transfer_test.vault")

  identifier "{{ entry.name }}"

  attributes do
    attribute :name, :string, redact: true
    attribute :title, :string, redact: true
  end
end

defmodule Brando.RedactedTransferTest.Door do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Door",
    singular: "door",
    plural: "doors",
    gettext_module: Brando.Gettext

  table "redactedtest_doors"
  trait :sequenced

  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
    attribute :key, :string, redact: true
    attribute :settings, :map
  end

  relations do
    relation :station, :belongs_to, module: Brando.RedactedTransferTest.Station

    relation :hinges, :embeds_many,
      module: Brando.RedactedTransferTest.Hinge,
      on_replace: :delete
  end
end

defmodule Brando.RedactedTransferTest.Hinge do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Hinge",
    singular: "hinge",
    plural: "hinges",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
    attribute :pin, :string, redact: true
  end
end

defmodule Brando.RedactedTransferTest.Keeper do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Keeper",
    singular: "keeper",
    plural: "keepers",
    gettext_module: Brando.Gettext

  table "redactedtest_keepers"

  identifier false
  persist_identifier false

  attributes do
    attribute :name, :string
    attribute :phone, :string, redact: true, required: true
  end

  relations do
    relation :station, :belongs_to, module: Brando.RedactedTransferTest.Station
  end
end

defmodule Brando.RedactedTransferTest.Link do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Link",
    singular: "link",
    plural: "links",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :service, :string
    attribute :place, :string
    attribute :secret, :string, redact: true
  end
end

defmodule Brando.RedactedTransferTest.Stamp do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Stamp",
    singular: "stamp",
    plural: "stamps",
    gettext_module: Brando.Gettext

  @primary_key false
  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :text, :string
    attribute :seal, :string, redact: true
    attribute :ink_password, :string
  end
end

# One whose rows have blocks of their own and data of one type or another. Its masts have
# nothing redacted, and `settings`, a map.
defmodule Brando.RedactedTransferTest.Tower do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Tower",
    singular: "tower",
    plural: "towers",
    gettext_module: Brando.Gettext

  table "redactedtest_towers"
  authorization(key: "brando.redacted_transfer_test.tower")

  identifier "{{ entry.title }}"

  attributes do
    attribute :title, :string
  end

  relations do
    relation :floors, :has_many,
      module: Brando.RedactedTransferTest.Floor,
      on_replace: :delete,
      cast: true

    relation :masts, :embeds_many,
      module: Brando.RedactedTransferTest.Mast,
      on_replace: :delete
  end
end

defmodule Brando.RedactedTransferTest.Floor do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Floor",
    singular: "floor",
    plural: "floors",
    gettext_module: Brando.Gettext

  table "redactedtest_floors"
  trait Brando.Trait.Blocks
  trait :cast_polymorphic_embeds

  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
    attribute :alarm, :string, redact: true

    attribute :plan, PolymorphicEmbed,
      types: [text: Brando.Villain.Blocks.TextBlock],
      type_field_name: :type,
      on_type_not_found: :raise,
      on_replace: :update
  end

  relations do
    relation :blocks, :has_many, module: :blocks
    relation :tower, :belongs_to, module: Brando.RedactedTransferTest.Tower
  end
end

defmodule Brando.RedactedTransferTest.Mast do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RedactedTransferTest",
    schema: "Mast",
    singular: "mast",
    plural: "masts",
    gettext_module: Brando.Gettext

  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
    attribute :settings, :map
  end
end

defmodule Brando.RedactedTransferTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.RedactedTransferTest.{Station, Tower, Vault}

  query :single, Tower, do: fn query -> from(q in query) end

  matches Tower do
    fn
      {:id, id}, query -> from t in query, where: t.id == ^id
    end
  end

  query :list, Tower, do: fn query -> from(q in query) end

  mutation :create, Tower
  mutation :update, Tower

  query :single, Vault, do: fn query -> from(q in query) end

  matches Vault do
    fn
      {:id, id}, query -> from t in query, where: t.id == ^id
    end
  end

  query :list, Vault, do: fn query -> from(q in query) end

  mutation :create, Vault
  mutation :update, Vault

  query :single, Station, do: fn query -> from(q in query) end

  matches Station do
    fn
      {:id, id}, query -> from t in query, where: t.id == ^id
    end
  end

  query :list, Station, do: fn query -> from(q in query) end

  mutation :create, Station
  mutation :update, Station
end

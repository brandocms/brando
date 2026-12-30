# An entry whose key is a UUID, which no recovery copy can be stored for
# (UuidEntryTest). The test makes its table.
defmodule Brando.UuidTest.Note do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "UuidTest",
    schema: "Note",
    singular: "note",
    plural: "notes",
    gettext_module: Brando.Gettext

  primary_key :uuid
  table "uuid_notes"

  identifier false
  persist_identifier false

  attributes do
    attribute :title, :string, required: true
    attribute :text, :text
  end

  forms do
    form do
      tab "Content" do
        fieldset do
          input :title, :text
          input :text, :textarea
        end
      end
    end
  end
end

defmodule Brando.UuidTest do
  @moduledoc false
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.UuidTest.Note

  query :single, Note, do: fn query -> from(q in query) end

  matches Note do
    fn {:id, id}, query -> from t in query, where: t.id == ^id end
  end

  mutation :update, Note
end

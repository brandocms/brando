defmodule Brando.RowsTest.Ledger do
  @moduledoc false
  # Lists whose rows have no `:id` (BrandoAdmin.RowsWithoutIdTest): one whose rows
  # are told by what they join, with media (Brando.Content.UsageTest), and one whose
  # rows have no key. And a select whose
  # options are those of the entry's language (BrandoAdmin.SelectOptionsLanguageTest).
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "Ledger",
    singular: "ledger",
    plural: "ledgers",
    gettext_module: Brando.Gettext

  table "rowstest_ledgers"
  identifier "{{ entry.title }}"
  persist_identifier false

  attributes do
    attribute :title, :string, required: true
    attribute :language, :string
    attribute :account, :string
  end

  relations do
    relation :lines, :has_many,
      module: Brando.RowsTest.LedgerLine,
      on_replace: :delete,
      preload_order: [asc: :sequence],
      sort_param: :sort_line_ids,
      drop_param: :drop_line_ids,
      cast: true

    relation :marks, :has_many,
      module: Brando.RowsTest.LedgerMark,
      on_replace: :delete,
      sort_param: :sort_mark_ids,
      drop_param: :drop_mark_ids,
      cast: true
  end

  forms do
    form do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text
          input :language, :select, options: [%{label: "English", value: "en"}, %{label: "Norwegian", value: "no"}]
          input :account, :select, options: &__MODULE__.accounts/2

          inputs_for :lines do
            cardinality :many
            style :inline
            default %{}
            input :module_id, :number
            input :label, :text
          end

          inputs_for :marks do
            cardinality :many
            style :listing
            listing &Brando.RowsTest.LedgerMark.row/1
            default %{}
            input :label, :text
          end
        end
      end
    end
  end

  def accounts(form, _) do
    language = Ecto.Changeset.get_field(form.source, :language)
    for name <- ~w(sales stock), do: %{label: "#{language} #{name}", value: name}
  end
end

defmodule Brando.RowsTest.LedgerLine do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "LedgerLine",
    singular: "ledger_line",
    plural: "ledger_lines",
    gettext_module: Brando.Gettext

  table "rowstest_ledger_lines"
  primary_key false
  trait :sequenced

  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
  end

  assets do
    asset :receipt, :image, cfg: :default
    asset :pictures, :gallery, cfg: :default
  end

  relations do
    relation :ledger, :belongs_to, module: Brando.RowsTest.Ledger, primary_key: true
    relation :module, :belongs_to, module: Brando.Content.Module, primary_key: true
  end
end

defmodule Brando.RowsTest.LedgerMark do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "LedgerMark",
    singular: "ledger_mark",
    plural: "ledger_marks",
    gettext_module: Brando.Gettext

  table "rowstest_ledger_marks"
  primary_key false

  identifier false
  persist_identifier false

  attributes do
    attribute :label, :string
  end

  relations do
    relation :ledger, :belongs_to, module: Brando.RowsTest.Ledger
  end

  def row(assigns) do
    import Phoenix.Component, only: [sigil_H: 2]
    ~H"{@entry.label}"
  end
end

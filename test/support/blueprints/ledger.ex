defmodule Brando.RowsTest.Ledger do
  @moduledoc false
  # A list whose rows have no `:id` (`LedgerLine`), which no form draws
  # (BrandoAdmin.FormRowIdsTest), and a select whose options are those of the
  # entry's language (BrandoAdmin.SelectOptionsLanguageTest).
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
    relation :lines, :has_many, module: Brando.RowsTest.LedgerLine, cast: true
  end

  forms do
    form do
      redirect_on_save fn _socket, _entry, _type -> "/admin" end

      tab "Content" do
        fieldset do
          input :title, :text
          input :language, :select, options: [%{label: "English", value: "en"}, %{label: "Norwegian", value: "no"}]
          input :account, :select, options: &__MODULE__.accounts/2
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
  # Told by what it joins, with media of its own (Brando.Content.UsageTest)
  use Brando.Blueprint,
    application: "Brando",
    domain: "RowsTest",
    schema: "LedgerLine",
    singular: "ledger_line",
    plural: "ledger_lines",
    gettext_module: Brando.Gettext

  table "rowstest_ledger_lines"
  primary_key false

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

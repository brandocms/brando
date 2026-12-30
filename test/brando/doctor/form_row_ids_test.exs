defmodule Brando.Doctor.FormRowIdsTest do
  use ExUnit.Case, async: true

  alias Brando.Doctor.Checks.FormRowIds
  alias Brando.Doctor.Context
  alias Brando.Doctor.Result

  # The form as its Blueprint gives it, without the error that would print when a
  # Blueprint compiled with it
  defmodule Book do
    @moduledoc false
    use Ecto.Schema

    alias Brando.Blueprint.Forms

    schema "books" do
      has_many :lines, Brando.RowsTest.LedgerLine, foreign_key: :ledger_id
    end

    def __forms__ do
      lines = %Forms.Subform{name: :lines, sub_fields: [%Forms.Input{name: :label, type: :text}]}
      [%Forms.Form{name: :default, tabs: [%Forms.Tab{fields: [%Forms.Fieldset{fields: [lines]}]}]}]
    end
  end

  test "names the forms that draw rows without an id" do
    assert [{Book, :default, [:lines], Brando.RowsTest.LedgerLine}] = found = FormRowIds.without_id([Book])
    assert %Result{status: :error, items: [item]} = FormRowIds.evaluate(found)
    assert item == "#{inspect(Book)}: form :default, lines, rows of Brando.RowsTest.LedgerLine"
  end

  test "Brando's and the application's Blueprints pass" do
    assert %Result{status: :ok} = FormRowIds.run(Context.new([]))
  end
end

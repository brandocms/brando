defmodule BrandoAdmin.FormRowIdsTest do
  # A form tells the rows of a list apart by their id, and doesn't open when it
  # draws rows that have none (`Brando.Blueprint.Forms.Verifier.rows_without_id/2`).
  use Brando.LiveCase, async: true

  import ExUnit.CaptureIO, only: [capture_io: 2]

  alias Brando.Exception.BlueprintError
  alias Brando.RowsTest.Ledger
  alias Brando.RowsTest.LedgerLine
  alias Brando.Test.Users

  @form "#ledger_form_form"

  # The error a Blueprint gives when it compiles is a warning, printed here
  defp book(fields) do
    name = "Book#{System.unique_integer([:positive])}"

    source = """
    defmodule #{inspect(__MODULE__)}.#{name} do
      use Brando.Blueprint,
        application: "Brando",
        domain: "RowsTest",
        schema: "#{name}",
        singular: "book",
        plural: "books",
        gettext_module: Brando.Gettext

      identifier false
      persist_identifier false

      relations do
        relation :lines, :has_many, module: Brando.RowsTest.LedgerLine, cast: true
        relation :line, :has_one, module: Brando.RowsTest.LedgerLine, cast: true
      end

      forms do
        form :accounts do
          tab "Content" do
            fieldset do
              #{fields}
            end
          end
        end
      end
    end
    """

    warning = capture_io(:stderr, fn -> Code.compile_string(source) end)
    {Module.concat(__MODULE__, name), warning}
  end

  defp open(schema) do
    render_component(BrandoAdmin.Components.Form,
      id: "book_form",
      schema: schema,
      name: :accounts,
      current_user: Users.insert_user(role: :superuser)
    )
  end

  for {what, field, fields} <- [
        {"a list", "lines", "inputs_for :lines do\ncardinality :many\ndefault %{}\ninput :label, :text\nend"},
        {"a one-to-one row", "line", "inputs_for :line do\ndefault %{}\ninput :label, :text\nend"},
        {"picks", "lines", "input :lines, :multi_select, options: [], relation_key: :module_id, relation: :module"}
      ] do
    test "a form with #{what} of rows without an id is refused as it compiles and as it opens" do
      {book, warning} = book(unquote(fields))
      problem = "draws the rows of Brando.RowsTest.LedgerLine, whose primary key is not `:id`"
      assert warning =~ problem

      %{message: message} = assert_raise BlueprintError, fn -> open(book) end
      assert message =~ ~s(#{inspect(book)}: form :accounts, field "#{unquote(field)}" #{problem})
      assert message =~ "take `primary_key false` out of Brando.RowsTest.LedgerLine"
    end
  end

  test "a form that doesn't draw them opens, and its save leaves them", c do
    module = Factory.insert(:module)
    entry = Repo.insert!(%Ledger{title: "Ledger", lines: [%LedgerLine{module_id: module.id, label: "One"}]})
    conn = log_in_user(c.conn, Users.insert_user(role: :superuser))
    {view, _} = live_form(conn, "/admin/ledgers/update/#{entry.id}", "ledger_form")
    view |> with_target(cid_of(view, "#ledger_form-el")) |> render_hook("save_redirect_target", %{})
    params = view |> render() |> form_params(@form) |> put_in(~w(ledger title), "Renamed")
    view |> element(@form) |> render_submit(params)
    settle(view)
    assert %{title: "Renamed", lines: [%{label: "One"}]} = Ledger |> Repo.get!(entry.id) |> Repo.preload(:lines)
  end
end

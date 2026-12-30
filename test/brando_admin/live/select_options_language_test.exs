defmodule BrandoAdmin.SelectOptionsLanguageTest do
  # A select's options can be those of the entry's language. They are read again
  # when the language changes, whoever changes it.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]

  alias Brando.RowsTest.Ledger
  alias Brando.Test.Users

  @form "#ledger_form_form"

  setup do
    entry = Repo.insert!(%Ledger{title: "Ledger", language: "en", account: "sales"})

    [a, b] =
      for _ <- 1..2 do
        conn = log_in_user(Phoenix.ConnTest.build_conn(), Users.insert_user(role: :superuser))
        {view, _} = live_form(conn, "/admin/ledgers/update/#{entry.id}", "ledger_form")
        view
      end

    %{a: a, b: b}
  end

  test "both editors get the options of the language one of them chose", c do
    for view <- [c.a, c.b], do: assert(account(view) == "en sales")

    params = c.a |> render() |> form_params(@form) |> put_in(~w(ledger language), "no")
    c.a |> element(@form) |> render_change(Map.put(params, "_target", ~w(ledger language)))
    for view <- [c.a, c.b], do: await(fn -> account(view) == "no sales" end)
  end

  defp account(view), do: view |> element("[data-select-input='ledger_account'] .select-label") |> render() |> text()
  defp text(html), do: html |> Floki.parse_fragment!() |> Floki.text() |> String.trim()
end

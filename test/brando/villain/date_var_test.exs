defmodule Brando.Villain.DateVarTest do
  # A `date` variable holds an ISO 8601 date. A module template prints it as
  # it is, and the `date` filter formats it as a date.
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Content
  alias Brando.Content.Block
  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Utils
  alias Brando.Villain

  setup do
    {:ok, %{user: Factory.insert(:random_user)}}
  end

  defp render(user, code, value) do
    {:ok, module} = Content.create_module(Factory.params_for(:module, %{code: code}), user)
    var = %Var{key: "day", label: "Day", type: :date, value: value}

    block = %Block{
      type: :module,
      active: true,
      module_id: module.id,
      uid: Utils.generate_uid(),
      vars: [var],
      refs: []
    }

    Villain.parse([%{block: block}], %Page{title: "T", language: :en})
  end

  test "prints the date as stored", %{user: user} do
    assert render(user, "<p>{{ day }}</p>", "2026-12-01") =~ "<p>2026-12-01</p>"
  end

  test "formats the date through the date filter", %{user: user} do
    assert render(user, ~s(<p>{{ day | date: "%d.%m.%Y" }}</p>), "2026-12-01") =~ "<p>01.12.2026</p>"
  end

  test "formats the date through the date filter with a locale", %{user: user} do
    assert render(user, ~s(<p>{{ day | date: "%d.%m.%Y", "no" }}</p>), "2026-12-01") =~ "<p>01.12.2026</p>"
  end

  test "prints nothing for an empty date", %{user: user} do
    assert render(user, ~s(<p>{{ day | date: "%d.%m.%Y" }}</p>), nil) =~ "<p></p>"
  end
end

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
  alias Brando.Villain.Filters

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

  test "abbreviates month and weekday names in the language given", %{user: user} do
    assert render(user, ~s(<p>{{ day | date: "%a %d %b", "no" }}</p>), "2026-12-01") =~ "<p>tir. 01 des.</p>"
    assert render(user, ~s(<p>{{ day | date: "%a %d %b", "en" }}</p>), "2026-12-01") =~ "<p>Tue 01 Dec</p>"
  end

  test "the date filter's language wins over a locale pinned on Brando.Gettext", %{user: user} do
    Gettext.with_locale(Brando.Gettext, "en", fn ->
      assert render(user, ~s(<p>{{ day | date: "%a %d %b %B", "no" }}</p>), "2026-12-01") =~
               "<p>tir. 01 des. desember</p>"
    end)

    Gettext.with_locale(Brando.Gettext, "no", fn ->
      assert render(user, ~s(<p>{{ day | date: "%a %d %b %B", "en" }}</p>), "2026-12-01") =~
               "<p>Tue 01 Dec December</p>"
    end)
  end

  test "prints the date as stored under a format that asks for a time", %{user: user} do
    assert render(user, ~s(<p>{{ day | date: "%d.%m.%Y %H:%M" }}</p>), "2026-12-01") =~ "<p>2026-12-01</p>"
    assert render(user, ~s(<p>{{ day | date: "%d.%m.%Y %H:%M", "no" }}</p>), "2026-12-01") =~ "<p>2026-12-01</p>"
  end

  test "formats a date and time without an offset" do
    assert Filters.date("2026-12-01T10:00:00", "%d.%m.%Y", %{}) == "01.12.2026"
    assert Filters.date("2026-12-01T10:00:00", "%d.%m.%Y", "no", %{}) == "01.12.2026"
  end

  test "formats now and today with a language" do
    assert Filters.date("now", "%Y", "no", %{}) =~ ~r/^\d{4}$/
    assert Filters.date("today", "%Y", "no", %{}) =~ ~r/^\d{4}$/
  end

  test "prints nothing for an empty date", %{user: user} do
    assert render(user, ~s(<p>{{ day | date: "%d.%m.%Y" }}</p>), nil) =~ "<p></p>"
  end
end

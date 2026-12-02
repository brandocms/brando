defmodule Brando.Utils.DatetimeTest do
  # Month and weekday names, full and abbreviated, in the language asked for.
  use ExUnit.Case, async: true

  alias Brando.Utils.Datetime

  # A Tuesday; 10:00 UTC is 11:00 in Oslo, the same day.
  @date ~D[2026-12-01]
  @naive ~N[2026-12-01 10:00:00]
  @datetime ~U[2026-12-01 10:00:00Z]

  test "abbreviates month and weekday names in Norwegian, with a full stop" do
    for value <- [@date, @naive, @datetime] do
      assert Datetime.format_datetime(value, "%a %d %b", "no") == "tir. 01 des."
    end
  end

  test "abbreviates month and weekday names in English, without a full stop" do
    for value <- [@date, @naive, @datetime] do
      assert Datetime.format_datetime(value, "%a %d %b", "en") == "Tue 01 Dec"
    end
  end

  test "writes out a Norwegian name of three letters or fewer" do
    assert Datetime.format_datetime(~D[2026-05-04], "%b", "no") == "mai"

    assert Enum.map(1..12, &Datetime.month_abbreviation(&1, "no")) ==
             ~w(jan. feb. mar. apr. mai jun. jul. aug. sep. okt. nov. des.)

    assert Enum.map(1..7, &Datetime.day_abbreviation(&1, "no")) ==
             ~w(man. tir. ons. tor. fre. lør. søn.)
  end

  test "English abbreviations match Elixir's own" do
    assert Enum.map(1..12, &Datetime.month_abbreviation(&1, "en")) ==
             ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

    assert Enum.map(1..7, &Datetime.day_abbreviation(&1, "en")) ==
             ~w(Mon Tue Wed Thu Fri Sat Sun)
  end

  test "a language without month and day names prints them in English" do
    for value <- [@date, @naive, @datetime] do
      assert Datetime.format_datetime(value, "%a %d %b", "de") == "Tue 01 Dec"
      assert Datetime.format_datetime(value, "%A %-d %B", "de") == "Tuesday 1 December"
    end
  end

  test "full names follow the language" do
    assert Datetime.format_datetime(@date, "%A %-d. %B", "no") == "tirsdag 1. desember"
    assert Datetime.format_datetime(@date, "%A %-d %B", "en") == "Tuesday 1 December"
  end

  # The admin pins the editor's language on `Brando.Gettext` itself, and a
  # locale pinned on the backend wins over the process-wide one.
  test "the language given wins over a locale pinned on Brando.Gettext" do
    Gettext.with_locale(Brando.Gettext, "en", fn ->
      assert Datetime.format_datetime(@date, "%a %d %b %A %B", "no") ==
               "tir. 01 des. tirsdag desember"
    end)

    Gettext.with_locale(Brando.Gettext, "no", fn ->
      assert Datetime.format_datetime(@date, "%a %d %b %A %B", "en") ==
               "Tue 01 Dec Tuesday December"
    end)
  end

  test "without a language, names follow the locale Brando.Gettext uses" do
    Gettext.with_locale("no", fn ->
      assert Datetime.format_datetime(@date, "%a %d %b %A", nil) == "tir. 01 des. tirsdag"

      Gettext.with_locale(Brando.Gettext, "en", fn ->
        assert Datetime.format_datetime(@date, "%a %d %b %A", nil) == "Tue 01 Dec Tuesday"
      end)
    end)

    Gettext.with_locale(Brando.Gettext, "no", fn ->
      assert Datetime.format_datetime(@date, "%a %d %b %A", nil) == "tir. 01 des. tirsdag"
    end)
  end
end

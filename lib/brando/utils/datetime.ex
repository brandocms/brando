defmodule Brando.Utils.Datetime do
  @moduledoc false
  def format_datetime(datetime, format_string \\ "%d/%m/%y", locale \\ nil)

  def format_datetime(nil, _, _), do: ""

  def format_datetime(%Date{} = date, format_string, locale) do
    Calendar.strftime(date, format_string, names(locale))
  end

  def format_datetime(%NaiveDateTime{} = datetime, format_string, locale) do
    datetime
    |> DateTime.from_naive!("Etc/UTC")
    |> format_datetime(format_string, locale)
  end

  def format_datetime(%DateTime{} = datetime, format_string, locale) do
    datetime
    |> DateTime.shift_zone!(Brando.timezone())
    |> Calendar.strftime(format_string, names(locale))
  end

  defp names(locale) do
    locale = locale || Gettext.get_locale(Brando.Gettext)

    [
      month_names: &get_month_name(&1, locale),
      abbreviated_month_names: &month_abbreviation(&1, locale),
      day_of_week_names: &get_day_name(&1, locale),
      abbreviated_day_of_week_names: &day_abbreviation(&1, locale)
    ]
  end

  @doc """
  The month's name in `locale`, or in English for a language Brando has no
  month names for.
  """
  def get_month_name(month, locale), do: name("months", "month_#{month}", locale)

  @doc """
  The weekday's name in `locale` (1 is Monday), or in English for a language
  Brando has no weekday names for.
  """
  def get_day_name(day, locale), do: name("days", "day_#{day}", locale)

  @doc """
  The month's name shortened: `Sep` in English, `sep.` in Norwegian, where a
  name of three letters or fewer is written out (`mai`).
  """
  def month_abbreviation(month, locale), do: abbreviation("months", "month_#{month}", locale)

  @doc "The weekday's name shortened by the rule of `month_abbreviation/2`: `Tue`, `tir.`"
  def day_abbreviation(day, locale), do: abbreviation("days", "day_#{day}", locale)

  defp name(domain, msgid, locale) do
    case translate(domain, msgid, locale) do
      ^msgid -> english(msgid)
      name -> name
    end
  end

  defp abbreviation(domain, msgid, locale) do
    case translate(domain, msgid, locale) do
      ^msgid -> msgid |> english() |> String.slice(0, 3)
      name when locale == "en" -> String.slice(name, 0, 3)
      name -> if String.length(name) <= 3, do: name, else: String.slice(name, 0, 3) <> "."
    end
  end

  # The admin pins the editor's language on the backend, and a backend locale
  # wins over the process-wide one, so the language given is set on the backend.
  defp translate(domain, msgid, locale) do
    Gettext.with_locale(Brando.Gettext, locale, fn ->
      Gettext.dgettext(Brando.Gettext, domain, msgid)
    end)
  end

  # Fixed English names, so the fallback does not depend on the `en` catalogue.
  @months ~w(January February March April May June July August September October November December)
  @days ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)

  defp english("month_" <> month), do: Enum.at(@months, String.to_integer(month) - 1)
  defp english("day_" <> day), do: Enum.at(@days, String.to_integer(day) - 1)
end

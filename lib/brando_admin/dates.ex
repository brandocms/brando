defmodule BrandoAdmin.Dates do
  @moduledoc """
  How the admin shows a date and time: one short and one long form, both in
  `Brando.timezone/0` and the admin's language, with the full timestamp on
  hover.

    * `short/1` — `28.09.26 18:40`, for lists and tight rows; `short_date/1`
      (`28.09.26`) and `short_time/1` (`18:40`) are its two halves, for a
      sentence that words them apart ("saved 28.09.26 kl. 18:40")
    * `clock/1` — `18:40` today, or the short form, for a recent moment
    * `long/1` — `28. sep. 2026 kl. 18:40` (`28 Sep 2026, 18:40`), where
      there is room
    * `full/1` — the whole timestamp, with seconds, for a title attribute
    * `day/1` — `12 Oct` (`12. okt.`), the year added when it is not this
      one, for a date beside other information

  `time/1` renders a `<time>` with the machine-readable value and `full/1` as
  its title. Naive datetimes are taken as UTC, as Ecto stores them.
  """
  use Phoenix.Component
  use Gettext, backend: Brando.Gettext

  alias Brando.Utils.Datetime

  @doc "`28.09.26 18:40`"
  def short(nil), do: ""
  def short(datetime), do: Datetime.format_datetime(datetime, "%d.%m.%y %H:%M", locale())

  @doc "`28.09.26`, the date of `short/1`"
  def short_date(nil), do: ""
  def short_date(datetime), do: datetime |> local() |> Calendar.strftime("%d.%m.%y")

  @doc "`18:40`, the time of `short/1`"
  def short_time(nil), do: ""
  def short_time(datetime), do: datetime |> local() |> Calendar.strftime("%H:%M")

  @doc "`18:40` today, the `short/1` form on another day"
  def clock(nil), do: ""

  def clock(datetime) do
    local = local(datetime)
    today = Brando.timezone() |> DateTime.now!() |> DateTime.to_date()

    if DateTime.to_date(local) == today,
      do: Calendar.strftime(local, "%H:%M"),
      else: short(datetime)
  end

  @doc "`today at 18:40`, `yesterday at 18:40` or `28 Sep at 18:40`, in a sentence"
  def said(datetime) do
    today = Brando.timezone() |> DateTime.now!() |> DateTime.to_date()
    time = short_time(datetime)

    case Date.diff(today, datetime |> local() |> DateTime.to_date()) do
      0 -> gettext("today at %{time}", time: time)
      1 -> gettext("yesterday at %{time}", time: time)
      _ -> gettext("%{day} at %{time}", day: day(datetime), time: time)
    end
  end

  @doc "`28. sep. 2026 kl. 18:40`, or `28 Sep 2026, 18:40` in English"
  def long(nil), do: ""

  def long(datetime) do
    locale = locale()
    local = local(datetime)
    month = Datetime.month_abbreviation(local.month, locale)

    if locale == "en",
      do: "#{local.day} #{month} #{local.year}, #{Calendar.strftime(local, "%H:%M")}",
      else: "#{local.day}. #{month} #{local.year} kl. #{Calendar.strftime(local, "%H:%M")}"
  end

  @doc "The whole timestamp with seconds, e.g. `28. september 2026 kl. 18:40:12`"
  def full(nil), do: ""

  def full(datetime) do
    if locale() == "en",
      do: Datetime.format_datetime(datetime, "%-d %B %Y, %H:%M:%S", "en"),
      else: Datetime.format_datetime(datetime, "%-d. %B %Y kl. %H:%M:%S", locale())
  end

  @doc "`12 Oct` or `12. okt.`, with the year when it is not this one: `12 Oct 2027`"
  def day(nil), do: ""

  def day(datetime) do
    locale = locale()
    local = local(datetime)
    month = Datetime.month_abbreviation(local.month, locale)
    this_year? = local.year == DateTime.now!(Brando.timezone()).year

    case {locale, this_year?} do
      {"en", true} -> "#{local.day} #{month}"
      {"en", false} -> "#{local.day} #{month} #{local.year}"
      {_, true} -> "#{local.day}. #{month}"
      {_, false} -> "#{local.day}. #{month} #{local.year}"
    end
  end

  attr :at, :any, required: true
  attr :format, :atom, default: :short, values: [:short, :long, :day]
  attr :class, :any, default: nil

  @doc "A `<time>` in the `format` given, with the full timestamp on hover."
  def time(assigns) do
    ~H"""
    <time :if={@at} class={@class} datetime={iso(@at)} title={full(@at)}>{format(@at, @format)}</time>
    """
  end

  defp format(datetime, :short), do: short(datetime)
  defp format(datetime, :long), do: long(datetime)
  defp format(datetime, :day), do: day(datetime)

  defp iso(%NaiveDateTime{} = datetime), do: NaiveDateTime.to_iso8601(datetime) <> "Z"
  defp iso(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp iso(%Date{} = date), do: Date.to_iso8601(date)

  defp local(%NaiveDateTime{} = datetime),
    do: datetime |> DateTime.from_naive!("Etc/UTC") |> DateTime.shift_zone!(Brando.timezone())

  defp local(%DateTime{} = datetime), do: DateTime.shift_zone!(datetime, Brando.timezone())

  defp locale, do: Gettext.get_locale(Brando.Gettext)
end

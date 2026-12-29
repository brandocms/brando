defmodule Brando.Type.OpeningHours do
  @moduledoc """
  A week's opening hours, stored as a map by day:

      %{"monday" => %{"opens" => "09:00", "closes" => "17:00", "closed" => "false"}}

  A form submits all seven days. Casting keeps those someone has entered
  something for: a time, or that it is closed.
  """
  use Ecto.Type

  @impl true
  def type, do: :map

  @impl true
  def cast(nil), do: {:ok, %{}}

  def cast(%{} = days) when not is_struct(days) do
    {:ok, for({day, %{} = hours} <- days, hours = entered(hours), into: %{}, do: {to_string(day), hours})}
  end

  def cast(_), do: :error

  @impl true
  def load(value), do: cast(value)

  @impl true
  def dump(value), do: cast(value)

  defp entered(hours) do
    {closed, hours} = hours |> Map.new(fn {name, value} -> {to_string(name), value} end) |> Map.pop("closed")
    closed? = closed in [true, "true"]
    hours = Map.reject(hours, fn {_, value} -> value in [nil, ""] end)
    if closed? or hours != %{}, do: Map.put(hours, "closed", to_string(closed?))
  end
end

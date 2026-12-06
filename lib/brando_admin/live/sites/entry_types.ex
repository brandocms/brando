defmodule BrandoAdmin.Sites.EntryTypes do
  @moduledoc """
  The content types a webhook or a notification route can filter its events
  by, for their forms on the Webhooks and Notifications screens.
  """

  alias Brando.ContentEvents.Event
  alias Brando.Webhooks

  @doc """
  Every content type's name and event value, sorted by name, for labels: a
  type the user may not read still shows by name.
  """
  def labels do
    Webhooks.entry_schemas()
    |> Enum.map(&{Brando.Blueprint.get_plural(&1), Event.entry_type(&1)})
    |> Enum.reject(fn {_label, value} -> is_nil(value) end)
    |> Enum.sort_by(fn {label, _} -> String.downcase(to_string(label)) end)
  end

  @doc """
  The types the filter offers: those the user may read. A type already
  chosen that they may not read is kept by a hidden input.
  """
  def options do
    readable =
      Webhooks.entry_schemas()
      |> Enum.filter(&BrandoAdmin.Authorization.allowed?(:read, &1))
      |> MapSet.new(&Event.entry_type/1)

    Enum.filter(labels(), fn {_label, value} -> value in readable end)
  end
end

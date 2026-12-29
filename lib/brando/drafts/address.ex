defmodule Brando.Drafts.Address do
  @moduledoc """
  Where in an entry an edit is: the path the edit session names it by, a
  list of strings and integers such as `["title", "en"]`. Stored as JSON text.
  """
  use Ecto.Type

  @impl true
  def type, do: :string

  @impl true
  def cast([_ | _] = path),
    do: if(Enum.all?(path, &(is_binary(&1) or is_integer(&1))), do: {:ok, path}, else: :error)

  def cast(_path), do: :error

  @impl true
  def load(json), do: Jason.decode(json)

  @impl true
  def dump(path), do: with({:ok, path} <- cast(path), do: Jason.encode(path))
end

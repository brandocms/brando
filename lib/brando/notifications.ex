defmodule Brando.Notifications do
  @moduledoc """
  Tells the other editors of a change: a toast in the admin, in the words and the language
  of the one who reads it (`BrandoAdmin.Toast.words/1`).
  """
  alias BrandoAdmin.Toast

  @doc "`action` is `\"created\"`, `\"updated\"` or `\"deleted\"`. Any other word is shown as it is."
  def push_mutation(action, identifier, :system) do
    payload = %{
      action: action,
      identifier: identifier,
      user: :system
    }

    Toast.send(payload, %{type: :mutation})
  end

  def push_mutation(action, identifier, user) do
    payload = %{
      action: action,
      identifier: identifier,
      actor_id: Map.get(user, :id),
      # Goes to everyone who may read the entry: what the toast shows, no more.
      user: %{name: Map.get(user, :name)}
    }

    Toast.send(payload, %{type: :mutation})
  end
end

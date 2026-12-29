defmodule Brando.Drafts.Access do
  @moduledoc "Whose private recovery the current process may read and change."
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization
  alias Brando.Repo

  @identity [:scope, :owner_id, :entry_type, :entry_id, :form_name]

  @doc "What a draft or copy says it belongs to, as `Brando.Drafts.identity/4`."
  def identity(draft), do: Map.take(draft, @identity)

  @doc "The rows of `source` that belong to `identity`; none if it is not the current account's."
  def owned(source, identity) do
    allowed? = authorized?(identity)

    Enum.reduce(identity, from(d in source, select: d, where: ^allowed?), fn
      {key, nil}, query -> from d in query, where: is_nil(field(d, ^key))
      {key, value}, query -> from d in query, where: field(d, ^key) == ^value
    end)
  end

  @doc "Whether the current account may edit the entry `identity` names, and owns what belongs to it."
  def authorized?(identity) do
    if Authorization.enabled?(),
      do: authorized_owner?(identity, Authorization.Boundary.current_scope()),
      else: true
  end

  defp authorized_owner?(identity, scope) do
    schema = Authorization.Catalog.schema(identity.entry_type)
    action = if identity.entry_id, do: :update, else: :create

    with %{user_id: user_id} <- scope,
         true <- user_id == identity.owner_id and (scope.prefix || "public") == identity.scope,
         true <- not is_nil(schema),
         subject when not is_nil(subject) <- subject(schema, identity.entry_id),
         :ok <- Authorization.authorize(scope, action, subject) do
      true
    else
      _ -> false
    end
  end

  defp subject(schema, entry_id) do
    if entry_id, do: Repo.get(schema, entry_id), else: schema
  end
end

defmodule Brando.Blueprint.RelationPreloads do
  @moduledoc """
  Builds relation preloads for complete Blueprint entry queries.

  This read concern is separate from relation casting so changeset compilation
  does not inherit nested asset and relation-schema dependencies.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Blueprint.AssetPreloads
  alias Brando.Blueprint.Relations

  @preload_relation_types [:belongs_to, :has_many, :has_one, :many_to_many]
  @gallery Module.concat(["Brando", "Galleries", "Gallery"])

  @doc """
  Returns preloads for persisted relations on `schema`.

  Cast `has_many`, `has_one` and `belongs_to` relations include their direct
  assets and non-recursive relations. Their declared `preload_order` is preserved; sequenced children
  default to ascending sequence when no explicit order is configured.
  """
  @spec for_schema(module()) :: list()
  def for_schema(schema) do
    schema
    |> Relations.__relations__()
    |> Enum.filter(
      &(&1.type in @preload_relation_types and &1.name != :creator and
          &1.opts.module != :blocks)
    )
    |> Enum.map(&preload_relation(&1, schema))
  end

  defp preload_relation(
         %{type: :has_many, name: name, opts: %{cast: true, module: module} = opts},
         parent_schema
       ) do
    sub_preloads = asset_preloads(module) ++ relation_preloads(module, parent_schema)

    case preload_order(module, opts) do
      nil ->
        preload_unsequenced(name, sub_preloads)

      order ->
        preload_query = from entry in module, order_by: ^order, preload: ^sub_preloads
        {name, preload_query}
    end
  end

  # A cast one-to-one relation is a subform too: its image and file inputs
  # read their association from the loaded struct.
  defp preload_relation(%{type: type, name: name, opts: %{cast: cast, module: module}}, parent_schema)
       when type in [:has_one, :belongs_to] and cast not in [nil, false] do
    if Brando.Blueprint.blueprint?(module) do
      preload_unsequenced(name, asset_preloads(module) ++ relation_preloads(module, parent_schema))
    else
      name
    end
  end

  # A gallery is the entry's own, and read with what is in it (`Brando.EntryDocument.content/1`)
  defp preload_relation(%{type: :belongs_to, name: name, opts: %{module: @gallery}}, _parent_schema),
    do: {name, AssetPreloads.gallery()}

  defp preload_relation(%{name: name}, _parent_schema), do: name

  # As an entry's own: a gallery comes with its pictures
  defp asset_preloads(schema), do: schema |> AssetPreloads.for_schema() |> Enum.reverse()

  # An `:entries` relation's join rows come with their identifiers, as the
  # entry's own do (`Brando.Content.Identifier.preloads_for/1`): the
  # entries input names a row from it.
  defp relation_preloads(schema, parent_schema) do
    for relation <- Relations.__relations__(schema),
        relation.opts.module not in [parent_schema, :blocks],
        relation.type not in [:embeds_many, :embeds_one] do
      if relation.type == :entries, do: {relation.name, [:identifier]}, else: relation.name
    end
  end

  defp preload_order(module, opts) do
    Map.get(opts, :preload_order) || sequenced_order(module)
  end

  defp sequenced_order(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :has_trait, 1) and module.has_trait(:sequenced) do
      [asc: :sequence, asc: :id]
    end
  end

  defp preload_unsequenced(name, []), do: name
  defp preload_unsequenced(name, preloads), do: {name, preloads}
end

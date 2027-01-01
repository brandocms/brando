defmodule Brando.Content.IdentifierMetas do
  @moduledoc """
  A block's selection metadata (`identifier_metas`): one JSON map of entry,
  then field, then value, saved whole.

  The block editor keeps what editors changed in it by leaf, so two editors
  who change different values at nearly the same moment both keep theirs
  (`BrandoAdmin.Components.Form.BlockField.Ops`). Its diff holds
  `{:merge, changes}`: a map of the changed entries, under each the changed
  fields with their values. An entry, or a field of one, that left the
  selection is `removed/0` in place of its map or value. An entry that left
  and had values set after (`replaced/1`) is `{:replace, fields}`: it holds
  those values alone, not the stored ones the editor no longer saw.

  The block's cast puts the changes over the stored map (`cast_param/2`),
  so what the cast holds is a whole, plain map again. The marker never
  reaches `Brando.Type.Json`, which cannot dump an entry that is not a map.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Identifier
  alias Brando.Repo

  @removed :removed

  @typedoc "What the block editor's diff holds for the field"
  @type changes ::
          %{optional(String.t()) => %{optional(String.t()) => term()} | :removed | {:replace, map()}} | nil

  @doc "What an entry, or a field of one, that left the selection is in the diff"
  @spec removed() :: :removed
  def removed, do: @removed

  @doc "What the metadata of each of the identifiers `ids` is under: the entry's schema and ID"
  @spec keys([pos_integer() | String.t()]) :: [String.t()]
  def keys([]), do: []

  def keys(ids) do
    entries = from i in Identifier, where: i.id in ^ids, select: {i.schema, i.entry_id}
    for {schema, id} <- Repo.all(entries), do: "#{inspect(schema)}_#{id}"
  end

  @doc "Whether what is under `entry` is the metadata of one of `picks`, a block's `block_identifiers` as params"
  @spec picked?(String.t(), [map()]) :: boolean()
  def picked?(entry, picks), do: entry in keys(for(pick <- picks, do: pick["identifier_id"]))

  @doc "The ID of the identifier that the metadata at `entry` is of, nil when there is none any more"
  @spec identifier_id(String.t()) :: pos_integer() | nil
  def identifier_id(entry) do
    with [schema, id] <- Regex.run(~r/^(.+)_(\d+)$/, entry, capture: :all_but_first),
         identifiers = Repo.all(from i in Identifier, where: i.entry_id == ^id, select: {i.id, i.schema}),
         {id, _schema} <- Enum.find(identifiers, fn {_id, of} -> inspect(of) == schema end),
         do: id
  end

  @doc """
  What an entry is in the diff after it left the selection and had `fields`
  set: those values in place of the stored entry
  """
  @spec replaced(map()) :: {:replace, map()}
  def replaced(fields), do: {:replace, fields}

  @doc """
  `changes` with `value` set at `keys` (an entry, or an entry and a field),
  as one edit after the others. A field set in an entry the changes hold as
  removed makes the entry `replaced/1`.
  """
  @spec put(map(), [String.t()], term()) :: map()
  def put(changes, [entry], value), do: Map.put(changes, entry, value)

  def put(changes, [entry, field], value) do
    entry_change =
      case Map.get(changes, entry) do
        # a field removed from a removed entry leaves it removed
        @removed when value == @removed -> @removed
        @removed -> replaced(%{field => value})
        {:replace, fields} -> replaced(put_fields(fields, %{field => value}))
        %{} = fields when not is_struct(fields) -> Map.put(fields, field, value)
        _ -> %{field => value}
      end

    Map.put(changes, entry, entry_change)
  end

  @doc """
  `changes` put over `stored`: each changed value set, each removed entry or
  field taken out, each replaced entry set to its values alone. Changes that
  are not a map (`nil`) are the field's value, returned as they are.

  ## Examples

      iex> alias Brando.Content.IdentifierMetas
      iex> stored = %{"P_1" => %{"day" => "1", "time" => "9"}, "P_2" => %{"day" => "2"}}
      iex> IdentifierMetas.merge(stored, %{"P_1" => %{"day" => "3"}, "P_2" => IdentifierMetas.removed()})
      %{"P_1" => %{"day" => "3", "time" => "9"}}

  """
  @spec merge(map() | nil, {:merge, changes()} | changes() | value) :: map() | nil | value when value: term()
  def merge(stored, {:merge, changes}), do: merge(stored, changes)

  def merge(stored, %{} = changes) when not is_struct(changes) do
    merged =
      Enum.reduce(changes, if(is_map(stored), do: stored, else: %{}), fn
        {entry, %{} = fields}, acc when not is_struct(fields) ->
          Map.put(acc, entry, put_fields(fields_of(acc, entry), fields))

        {entry, {:replace, fields}}, acc ->
          Map.put(acc, entry, put_fields(%{}, fields))

        # an entry is a map of fields, or it is not there
        {entry, _removed}, acc ->
          Map.delete(acc, entry)
      end)

    if is_nil(stored) and merged == %{}, do: nil, else: merged
  end

  def merge(_stored, changes), do: changes

  # An entry's fields, none where it holds no map
  defp fields_of(metas, entry) do
    case Map.get(metas, entry) do
      %{} = fields when not is_struct(fields) -> fields
      _ -> %{}
    end
  end

  defp put_fields(current, fields) do
    Enum.reduce(fields, current, fn
      {field, @removed}, acc -> Map.delete(acc, field)
      {field, value}, acc -> Map.put(acc, field, value)
    end)
  end

  @doc """
  The block cast's `attrs` with the editor's changes to the field
  (`{:merge, changes}`) put over `stored`. Any other value is the field's.
  """
  @spec cast_param(map(), map() | nil) :: map()
  def cast_param(%{"identifier_metas" => {:merge, changes}} = attrs, stored),
    do: Map.put(attrs, "identifier_metas", merge(stored, changes))

  def cast_param(attrs, _stored), do: attrs
end

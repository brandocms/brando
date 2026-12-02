defmodule Brando.Content.IdentifierMetas do
  @moduledoc """
  A block's selection metadata (`identifier_metas`): one JSON map of entry,
  then field, then value, saved whole.

  The block editor keeps what editors changed in it by leaf, so two editors
  who change different values at nearly the same moment both keep theirs
  (`BrandoAdmin.Components.Form.BlockField.Ops`). Its diff holds
  `{:merge, changes}`: a map of the changed entries, under each the changed
  fields with their values. An entry, or a field of one, that left the
  selection is `removed/0` in place of its map or value.

  The block's cast puts the changes over the stored map (`cast_param/2`),
  so what the cast holds is a whole, plain map again. The marker never
  reaches `Brando.Type.Json`, which cannot dump an entry that is not a map.
  """

  @removed :removed

  @typedoc "What the block editor's diff holds for the field"
  @type changes :: %{optional(String.t()) => %{optional(String.t()) => term()} | :removed} | nil

  @doc "What an entry, or a field of one, that left the selection is in the diff"
  @spec removed() :: :removed
  def removed, do: @removed

  @doc """
  `changes` put over `stored`: each changed value set, each removed entry or
  field taken out. Changes that are not a map (`nil`) are the field's value.

  ## Examples

      iex> alias Brando.Content.IdentifierMetas
      iex> stored = %{"P_1" => %{"day" => "1", "time" => "9"}, "P_2" => %{"day" => "2"}}
      iex> IdentifierMetas.merge(stored, %{"P_1" => %{"day" => "3"}, "P_2" => IdentifierMetas.removed()})
      %{"P_1" => %{"day" => "3", "time" => "9"}}

  """
  @spec merge(map() | nil, changes() | {:merge, changes()}) :: map() | nil
  def merge(stored, {:merge, changes}), do: merge(stored, changes)

  def merge(stored, %{} = changes) when not is_struct(changes) do
    merged =
      Enum.reduce(changes, if(is_map(stored), do: stored, else: %{}), fn
        {entry, %{} = fields}, acc when not is_struct(fields) ->
          Map.put(acc, entry, put_fields(fields_of(acc, entry), fields))

        # an entry is a map of fields, or it is not there
        {entry, _removed}, acc ->
          Map.delete(acc, entry)
      end)

    if is_nil(stored) and merged == %{}, do: nil, else: merged
  end

  def merge(_stored, changes), do: changes

  @doc false
  # An entry's fields, none where it holds no map
  @spec fields_of(map(), String.t()) :: map()
  def fields_of(metas, entry) do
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

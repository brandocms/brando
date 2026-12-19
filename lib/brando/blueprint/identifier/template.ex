defmodule Brando.Blueprint.Identifier.Template do
  @moduledoc """
  Prepares parsed Liquid identifier templates for rendering.

  Blueprint compilation uses its internal DSL verifier for preload extraction; that
  path supports arbitrary nesting and resolves only declared relations.
  `extract_fields/1` retains the older return shape without creating atoms or raising
  on unknown/deep paths.
  """

  @field_pattern ~r/\bentry((?:\.[a-zA-Z0-9_]+)+)/

  @type prepared :: {:entry_only | :full, Liquex.document_t()}

  @doc false
  # Only direct reads are independent of the site. A nested lookup can
  # traverse a Liquex.Drop that reads other variables from the context.
  @spec prepare(Liquex.document_t()) :: prepared()
  def prepare(document) do
    scope = if Enum.all?(document, &entry_only?/1), do: :entry_only, else: :full
    {scope, document}
  end

  defp entry_only?({:text, text}), do: is_binary(text)
  defp entry_only?({{:tag, Liquex.Tag.ObjectTag}, [field: [key: "entry", key: field], filters: []]}), do: is_binary(field)
  defp entry_only?(_), do: false

  @doc """
  Extracts field references from a Liquex template string.

  Parses templates like `"{{ entry.title }} [{{ entry.creator.name }}]"`
  and extracts the referenced fields for preloading.

  ## Examples

      iex> extract_fields("{{ entry.title }}")
      [:title]

      iex> extract_fields("{{ entry.title }} [{{ entry.creator.name }}]")
      [:title, [{:creator, :name}]]

      iex> extract_fields("{{ entry.name }} - {{ entry.category.title }}")
      [:name, [{:category, :title}]]

  """
  @spec extract_fields(String.t()) :: [atom() | [{atom(), atom()}]]
  def extract_fields(template) do
    @field_pattern
    |> Regex.scan(template, capture: :all_but_first)
    |> Enum.flat_map(&extract_reference/1)
    |> Enum.uniq()
  end

  defp extract_reference([path]) do
    path
    |> String.trim_leading(".")
    |> String.split(".")
    |> existing_reference()
  end

  defp existing_reference([field]) do
    case existing_atom(field) do
      nil -> []
      field_atom -> [field_atom]
    end
  end

  defp existing_reference([relation, field]) do
    with relation_atom when not is_nil(relation_atom) <- existing_atom(relation),
         field_atom when not is_nil(field_atom) <- existing_atom(field) do
      [[{relation_atom, field_atom}]]
    else
      _ -> []
    end
  end

  defp existing_reference(_deep_path), do: []

  defp existing_atom(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end
end

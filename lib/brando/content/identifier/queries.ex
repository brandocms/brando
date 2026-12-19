defmodule Brando.Content.Identifier.Queries do
  @moduledoc """
  Query functions for identifiers.

  Provides functions for listing, fetching, and generating identifiers.
  """

  alias Brando.Content
  alias Brando.Content.Identifier

  @doc """
  Lists available entry types for the identifier picker.

  Returns all blueprints plus the Page schema as selectable entry types.

  ## Examples

      iex> list_entry_types()
      {:ok, [{"articles", MyApp.Blog.Article}, {"pages", Brando.Pages.Page}]}
  """
  @spec list_entry_types() :: {:ok, [{String.t(), module()}]}
  def list_entry_types do
    blueprints = Brando.Blueprint.list_blueprints() ++ [Brando.Pages.Page]
    entry_types = Enum.map(blueprints, &{Brando.Blueprint.get_plural(&1), &1})
    {:ok, entry_types}
  end

  @doc """
  Transforms wanted_types into entry type tuples with list options.

  ## Examples

      iex> get_entry_types([{MyApp.Blog.Article, %{limit: 10}}])
      [{"articles", MyApp.Blog.Article, %{limit: 10}}]
  """
  @spec get_entry_types([{module(), map()}]) :: [{String.t(), module(), map()}]
  def get_entry_types(wanted_types) do
    wanted_types
    |> Enum.reduce([], fn {wanted_type, list_opts}, acc ->
      [{Brando.Blueprint.get_plural(wanted_type), wanted_type, list_opts} | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  Lists identifiers for a given schema.

  Accepts either a module atom or a string representation of the module.

  ## Examples

      iex> list_entries_for(MyApp.Blog.Article)
      {:ok, [%Identifier{}, ...]}

      iex> list_entries_for("MyApp.Blog.Article", %{language: "en"})
      {:ok, [%Identifier{}, ...]}
  """
  @spec list_entries_for(module() | String.t(), map()) :: {:ok, [Identifier.t()]}
  def list_entries_for(schema, list_opts \\ %{})

  def list_entries_for(schema_binary, list_opts) when is_binary(schema_binary) do
    case Brando.Authorization.Catalog.schema(schema_binary) do
      nil -> {:ok, []}
      schema -> list_entries_for(schema, list_opts)
    end
  end

  def list_entries_for(schema, list_opts) when is_atom(schema) do
    Brando.Content.list_identifiers(schema, list_opts)
  end

  @doc """
  Retrieves the full entry for an identifier.

  Loads the entry from the database with all preloads required by the schema.

  ## Examples

      iex> get_entry_for_identifier(%Identifier{entry_id: 1, schema: MyApp.Blog.Article})
      {:ok, %MyApp.Blog.Article{...}}

      iex> get_entry_for_identifier(%Identifier{schema: NonExistent})
      {:error, :module_does_not_exist}
  """
  @spec get_entry_for_identifier(Identifier.t()) :: {:ok, map()} | {:error, atom()}
  def get_entry_for_identifier(%Identifier{entry_id: entry_id, schema: schema}) do
    if Code.ensure_loaded?(schema) do
      context = schema.__modules__().context
      singular = schema.__naming__().singular
      preloads = Brando.Blueprint.preloads_for(schema)
      opts = %{matches: %{id: entry_id}, preload: preloads}
      apply(context, :"get_#{singular}", [opts])
    else
      {:error, :module_does_not_exist}
    end
  end

  @doc """
  Generates identifiers in input order. Entries of the same schema and
  prefix share a preload when their identifier and URL associations are
  unloaded. An entry without an identifier gives `nil` in its position.

  ## Examples

      iex> identifiers_for([%Article{}, %Article{}])
      {:ok, [%Identifier{}, %Identifier{}]}
  """
  @spec identifiers_for([map()]) :: {:ok, [Identifier.t() | nil]}
  def identifiers_for(entries) do
    {:ok, identifiers_for!(entries)}
  end

  @doc """
  Generates identifiers for a list of entries (unwrapped).

  ## Examples

      iex> identifiers_for!([%Article{}, %Article{}])
      [%Identifier{}, %Identifier{}]
  """
  @spec identifiers_for!([map()]) :: [Identifier.t() | nil]
  def identifiers_for!([]), do: []
  def identifiers_for!([entry]), do: [identifier_for(entry)]

  def identifiers_for!(entries) do
    indexed = Enum.with_index(entries)

    loaded =
      indexed
      |> Enum.group_by(&batch_key/1)
      |> Map.delete(nil)
      |> Enum.flat_map(&preload_batch/1)
      |> Map.new()

    Enum.map(indexed, fn {entry, position} ->
      case loaded do
        %{^position => %schema{} = preloaded} -> schema.__identifier__(preloaded, [])
        _ -> identifier_for(entry)
      end
    end)
  end

  # The first entry supplies the prefix and, for unscoped reads, the
  # source Brando.Repo checks against the shared tables.
  defp batch_key({%schema{__meta__: %{prefix: prefix, source: source}}, _position}) do
    if function_exported?(schema, :__identifier__, 1), do: {schema, prefix, source}
  end

  defp batch_key(_entry), do: nil

  # Ecto assigns one value per association key across a preload. Keep any
  # in-memory value (including nil) out of that map, even when another
  # entry pointing at the same row still needs to fetch it.
  defp preload_batch({{schema, _prefix, _source}, group}) do
    preloads = schema.__identifier_preloads__() ++ schema.__absolute_url_preloads__()

    {batch, positions} =
      group
      |> Enum.filter(fn {entry, _} -> Enum.all?(preloads, &unloaded?(entry, &1)) end)
      |> Enum.unzip()

    Enum.zip(positions, Content.preload_identifier(schema, batch))
  end

  defp unloaded?(entry, {field, _nested}), do: unloaded?(entry, field)

  defp unloaded?(%schema{} = entry, field) do
    # A through association can have a loaded join even if the field is unloaded.
    not Ecto.assoc_loaded?(Map.fetch!(entry, field)) and
      not match?(%{through: _}, schema.__schema__(:association, field))
  end

  @doc """
  Generates an identifier for a single entry, loading the associations its
  identifier reads where the entry does not have them
  (`Brando.Content.render_identifier/2`).

  Returns `nil` if the schema doesn't support identifiers.

  ## Examples

      iex> identifier_for(%Article{id: 1, title: "Hello"})
      %Identifier{entry_id: 1, title: "Hello", ...}

      iex> identifier_for(%SchemaWithoutIdentifier{})
      nil
  """
  @spec identifier_for(map()) :: Identifier.t() | nil
  def identifier_for(%{__struct__: schema} = entry) do
    if function_exported?(schema, :__identifier__, 1) do
      Brando.Content.render_identifier(schema, entry)
    else
      nil
    end
  end
end

defmodule Brando.Impact.Overrides do
  @moduledoc """
  Process-local substitutions for a single synchronous preview render.
  Shared caches and the entries being compared are never modified.
  """

  def run(overrides, fun) do
    previous = Process.put(__MODULE__, {Brando.Tenant.current_prefix(), overrides})

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  def get(key, original) do
    case Process.get(__MODULE__) do
      {prefix, overrides} when is_map_key(overrides, key) ->
        if prefix == Brando.Tenant.current_prefix(), do: Map.fetch!(overrides, key), else: original

      _ ->
        original
    end
  end

  @doc "Return the render result and the fragment overrides it consulted."
  def with_fragment_reads(overrides, fun) do
    run(Map.put(overrides, :fragment_reads, []), fn ->
      result = fun.()
      {result, get(:fragment_reads, [])}
    end)
  end

  def fragment(%{id: id} = fragment) do
    case get({:fragment, id}, nil) do
      nil ->
        fragment

      replacement ->
        if reads = get(:fragment_reads, nil) do
          {prefix, overrides} = Process.get(__MODULE__)
          Process.put(__MODULE__, {prefix, %{overrides | fragment_reads: [id | reads]}})
        end

        replacement
    end
  end

  # Apply substitutions only after a query has passed its authorization,
  # filtering, pagination and cache write. Never add an entry to its result.
  def query_result(result, schema) do
    case get(:entry, nil) do
      %^schema{} = entry -> replace_result(result, entry)
      _ -> result
    end
  end

  defp replace_result({:ok, %{entries: entries} = page}, entry) when is_list(entries),
    do: {:ok, %{page | entries: Enum.map(entries, &replace(&1, entry))}}

  defp replace_result({:ok, rows}, entry) when is_list(rows), do: {:ok, Enum.map(rows, &replace(&1, entry))}
  defp replace_result({:ok, row}, entry), do: {:ok, replace(row, entry)}
  defp replace_result(other, _entry), do: other

  @doc "Apply the current comparison to a custom query result or its preloaded associations."
  def project(value) do
    case get(:entry, nil) do
      nil -> value
      entry -> walk(value, entry)
    end
  end

  defp walk(%Brando.Content.Identifier{schema: schema, entry_id: id} = original, %schema{id: id}),
    do: get(:identifier, original)

  defp walk(%schema{id: id} = row, %schema{id: id} = entry), do: replace(row, entry)

  defp walk(%schema{__meta__: _} = row, entry) do
    Enum.reduce(schema.__schema__(:associations) ++ schema.__schema__(:embeds), row, fn field, acc ->
      Map.update!(acc, field, &walk(&1, entry))
    end)
  end

  defp walk(rows, entry) when is_list(rows), do: Enum.map(rows, &walk(&1, entry))
  defp walk(other, _entry), do: other

  # A listing may preload associations that the edit form didn't need.
  defp replace(%schema{id: id} = row, %schema{id: id} = entry) do
    Map.merge(row, entry, fn
      _, original, %Ecto.Association.NotLoaded{} -> original
      _, _, value -> value
    end)
  end

  defp replace(other, _), do: other
end

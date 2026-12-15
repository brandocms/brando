defmodule Brando.Media.RenderedPaths do
  @moduledoc false

  import Ecto.Query, only: [from: 2, union_all: 2]

  alias Brando.Repo

  # Only scan when there are actual deletion candidates. Search the stored
  # values once per environment, regardless of the number of old sizes.
  # An image row or an ownership link may already have been removed.
  def unused([], _root, _prefixes), do: {:ok, []}

  def unused(paths, root, prefixes) do
    pattern = paths |> Enum.map(&Path.relative_to(&1, root)) |> :binary.compile_pattern()

    with {:ok, used} <- Repo.transaction(fn -> Enum.reduce(prefixes, MapSet.new(), &scan(&1, &2, pattern)) end) do
      {:ok, Enum.reject(paths, &MapSet.member?(used, Path.relative_to(&1, root)))}
    end
  rescue
    error -> {:error, {:render_scan_failed, error}}
  end

  defp scan(prefix, used, pattern) do
    case columns(prefix) do
      [] ->
        used

      [first | rest] ->
        # One statement sees live HTML and its recovery copy at the same
        # instant, even if a restore moves a URL between them during the scan.
        rest
        |> Enum.reduce(values(first), fn column, query -> union_all(query, ^values(column)) end)
        |> Repo.stream(prefix: prefix, max_rows: 50)
        |> Enum.reduce(used, &matches(&1, &2, pattern))
    end
  end

  defp matches(html, used, pattern) do
    for match <- :binary.matches(html, pattern), into: used do
      :binary.copy(:binary.part(html, match))
    end
  end

  # Include consumer-defined block fields in the actual environment, even
  # for schemas that no longer have a loaded Blueprint.
  defp columns(prefix) do
    Ecto.Adapters.SQL.query!(
      Repo.repo(),
      """
      SELECT table_schema, table_name, column_name FROM information_schema.columns
      WHERE table_schema = coalesce($1::text, current_schema())
        AND ((starts_with(column_name, 'rendered_') AND data_type IN ('text', 'character varying'))
          OR (table_name = 'content_render_states' AND column_name = 'previous'))
      """,
      [prefix]
    ).rows
  end

  defp values([schema, table, column]) do
    from row in table,
      prefix: ^schema,
      where: not is_nil(field(row, ^column)),
      select: fragment("?::text", field(row, ^column))
  end
end

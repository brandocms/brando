defmodule Brando.Media.RenderedPaths do
  @moduledoc false

  import Ecto.Query, only: [from: 2, union_all: 2]

  alias Brando.Repo

  # Only scan when there are actual deletion candidates. Search the stored
  # values once per environment, regardless of the number of old sizes.
  # An image row or an ownership link may already have been removed.
  def unused([], _root, _prefixes), do: {:ok, []}

  def unused(paths, root, prefixes) do
    index = paths |> MapSet.new(&Path.relative_to(&1, root)) |> index()

    with {:ok, used} <- Repo.transaction(fn -> Enum.reduce(prefixes, MapSet.new(), &scan(&1, &2, index)) end) do
      {:ok, Enum.reject(paths, &MapSet.member?(used, Path.relative_to(&1, root)))}
    end
  rescue
    error -> {:error, {:render_scan_failed, error}}
  end

  # Compiling entire filenames builds a large search automaton even when
  # many paths share a prefix. Compile just the top-level directories, then
  # check exact paths by length. This also handles filenames containing
  # spaces, punctuation and files that are prefixes of other filenames.
  defp index(paths) do
    roots = for path <- paths, into: MapSet.new(), do: hd(:binary.split(path, "/")) <> "/"
    lengths = MapSet.new(paths, &byte_size/1)
    {:binary.compile_pattern(MapSet.to_list(roots)), MapSet.to_list(lengths), paths}
  end

  defp scan(prefix, used, index) do
    case columns(prefix) do
      [] ->
        used

      [first | rest] ->
        # One statement sees live HTML and its recovery copy at the same
        # instant, even if a restore moves a URL between them during the scan.
        rest
        |> Enum.reduce(values(first), fn column, query -> union_all(query, ^values(column)) end)
        |> Repo.stream(prefix: prefix, max_rows: 50)
        |> Enum.reduce(used, &matches(&1, &2, index))
    end
  end

  defp matches(html, used, {roots, lengths, paths}) do
    for {start, _} <- :binary.matches(html, roots),
        length <- lengths,
        start + length <= byte_size(html),
        path = binary_part(html, start, length),
        MapSet.member?(paths, path),
        into: used do
      :binary.copy(path)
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

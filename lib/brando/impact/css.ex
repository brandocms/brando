defmodule Brando.Impact.CSS do
  @moduledoc false

  # Both the asset graph and the visual frame must see quoted imports as
  # well as url(). Keep comments and strings outside those references intact.
  @reference ~r"""
  /\*.*?\*/
  | "(?:\\.|[^"\\]++)*" | '(?:\\.|[^'\\]++)*'
  | @import\s*(?:url\(\s*["']?([^"')]+?)["']?\s*\)|["']([^"']+)["'])\s*([^;{}]*)(?:;|\z)
  | url\(\s*["']?([^"')]+?)["']?\s*\)
  """isx

  def urls(text), do: for({_, url, _} <- parts(text), do: url)

  def parts(text) do
    @reference
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.map(fn part ->
      case Regex.run(@reference, part) do
        [_, "", "", "", url] -> {:url, url, nil}
        [_, url, quoted, media] -> {:import, url <> quoted, String.trim(media)}
        _ -> part
      end
    end)
  end
end

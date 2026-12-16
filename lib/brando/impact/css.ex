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

  # @import allows a layer, a supports() condition and a media list, in that
  # order. Preserve each condition when inlining the imported stylesheet.
  def wrap_import(sheet, conditions) do
    case Regex.run(~r/\Alayer\b(?:\(([^()]*)\))?\s*(.*)\z/is, conditions) do
      [_, "", rest] -> ["@layer{", supports(sheet, rest), "}"]
      [_, name, rest] -> ["@layer ", name, "{", supports(sheet, rest), "}"]
      nil -> supports(sheet, conditions)
    end
  end

  # The first capture recurs for nested functions such as selector(:is(...)).
  defp supports(sheet, conditions) do
    case Regex.run(~r/\Asupports(\((?:[^()]++|(?1))*\))\s*(.*)\z/is, conditions) do
      [_, condition, rest] -> ["@supports ", condition, "{", media(sheet, rest), "}"]
      nil -> media(sheet, conditions)
    end
  end

  defp media(sheet, ""), do: sheet
  defp media(sheet, query), do: ["@media ", query, "{", sheet, "}"]

  def parts(text) do
    @reference
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.map(fn part ->
      case Regex.run(@reference, part) do
        [_, "", "", "", url] -> {:url, url, nil}
        [_, url, quoted, conditions] -> {:import, url <> quoted, String.trim(conditions)}
        _ -> part
      end
    end)
  end
end

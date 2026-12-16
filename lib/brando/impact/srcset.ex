defmodule Brando.Impact.Srcset do
  @moduledoc false

  alias Brando.SSG.PreviewRewrite

  @viewports [375, 768, 1440]
  @slot ~r/\A\s*(?:\(\s*(min|max)-width\s*:\s*(\d{1,8}(?:\.\d+)?)(px|em|rem)\s*\)\s*)?(\d{1,8}(?:\.\d+)?)(px|vw|em|rem)\s*\z/

  # Return the selected candidates and whether the browser also needs src.
  def select(srcset, sizes) do
    candidates =
      for {_, url, descriptor} <- PreviewRewrite.srcset_candidates(srcset),
          url != "",
          do: {url, String.trim_trailing(descriptor, ",")}

    widths =
      for {_, descriptor} = candidate <- candidates,
          {width, "w"} <- [Integer.parse(String.trim(descriptor))],
          do: {width, candidate}

    case widths do
      [] -> density(candidates)
      _ -> {by_width(Enum.sort(widths), sizes), false}
    end
  end

  defp density(candidates) do
    case Enum.find(candidates, fn {_, descriptor} -> String.trim(descriptor) =~ ~r/\A(?:1(?:\.0+)?x)?\z/ end) do
      nil -> {Enum.take(candidates, 1), true}
      standard -> {[standard], false}
    end
  end

  # Keep one 1x variant for each review width. Leave complex expressions
  # such as calc() to the browser within the same per-frame media budget.
  defp by_width(sorted, sizes) do
    slots = String.split(String.downcase(sizes || ""), ",", trim: true)
    widths = Enum.map(@viewports, &slot_width(slots, &1))

    if :unknown in widths do
      Enum.map(sorted, &elem(&1, 1))
    else
      for size <- widths, uniq: true, do: candidate_for(sorted, size)
    end
  end

  defp candidate_for(sorted, size) do
    {_, candidate} = Enum.find(sorted, List.last(sorted), fn {width, _} -> width >= size end)
    candidate
  end

  defp slot_width([], viewport), do: viewport

  defp slot_width([slot | rest], viewport) do
    case Regex.run(@slot, slot) do
      [_, bound, breakpoint, unit, size, length_unit] ->
        if matches?(bound, breakpoint, unit, viewport),
          do: pixels(size, length_unit, viewport),
          else: slot_width(rest, viewport)

      nil ->
        :unknown
    end
  end

  defp matches?("", _, _, _), do: true
  defp matches?("min", value, unit, width), do: width >= pixels(value, unit, width)
  defp matches?("max", value, unit, width), do: width <= pixels(value, unit, width)

  defp pixels(value, unit, viewport) do
    {number, ""} = Float.parse(value)

    case unit do
      "px" -> number
      "vw" -> number * viewport / 100
      _ -> number * 16
    end
  end
end

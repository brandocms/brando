defmodule Brando.Impact.Page do
  @moduledoc """
  A static page's comparison layers and the references to check. Keep only
  fingerprints in the report. The full lines for a diff can be read again
  from the two immutable builds when someone opens that row.
  """

  alias Brando.HTML.Tree
  alias Brando.Impact.CSS
  alias Brando.SSG.PreviewRewrite
  alias Brando.Upgrade.Snapshot.Diff

  @headings ~w(h1 h2 h3 h4 h5 h6)
  @resources ~w(stylesheet icon preload modulepreload)

  def analyze(html) do
    document = html |> Tree.parse_document() |> Tree.map(&normalize/1)
    nodes = Tree.find(document, fn _node -> true end)
    refs = Enum.flat_map(nodes, &references/1)
    styles = for {_, attrs, _} <- nodes, style = Tree.attr(attrs, "style"), do: style
    css = for {"style", _, lines} <- nodes, do: IO.iodata_to_binary(lines)
    inline = for style <- styles ++ css, url <- CSS.urls(style), do: {:asset, url}
    refs = Enum.uniq(refs ++ inline)
    text = Diff.text(document)

    layers = %{
      text: text,
      metadata: Enum.sort(Diff.head(document)),
      structure: Diff.structure(document),
      links: for({kind, url} <- refs, kind != :asset, do: url),
      assets: for({:asset, url} <- refs, do: url)
    }

    %{
      layers: layers,
      document: document,
      base: value(nodes, "base", "href"),
      refs: refs,
      checks: checks(nodes, text),
      alternates: alternates(nodes)
    }
  end

  def fingerprint(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term))

  defp normalize({tag, attrs, children}) when is_binary(tag) do
    attrs = List.keydelete(attrs, "nonce", 0)

    attrs =
      case {tag, Tree.attr(attrs, "name")} do
        {"meta", "csrf-token"} -> List.keydelete(attrs, "content", 0)
        {"input", "_csrf_token"} -> List.keydelete(attrs, "value", 0)
        _other -> attrs
      end

    {tag, Enum.sort(attrs), children}
  end

  defp normalize(node), do: node

  defp value(nodes, name, key) do
    Enum.find_value(nodes, fn {tag, attrs, _} -> if tag == name, do: Tree.attr(attrs, key) end)
  end

  defp references({"link", attrs, _}) do
    rel = tokens(attrs, "rel")

    cond do
      "canonical" in rel -> attribute(attrs, "href", :canonical)
      "alternate" in rel && Tree.attr(attrs, "hreflang") -> attribute(attrs, "href", :alternate)
      Enum.any?(rel, &(&1 in @resources)) -> attribute(attrs, "href", :asset)
      true -> []
    end
  end

  defp references({tag, attrs, _}) when tag in ["a", "area"], do: attribute(attrs, "href", :link)

  defp references({tag, attrs, _}) when tag in ~w(img source video audio track script embed input) do
    singles = Enum.flat_map(~w(src data-src poster), &attribute(attrs, &1, :asset))
    singles ++ Enum.flat_map(~w(srcset data-srcset), &candidates(Tree.attr(attrs, &1)))
  end

  defp references({"object", attrs, _}), do: attribute(attrs, "data", :asset)
  defp references({"iframe", attrs, _}), do: attribute(attrs, "src", :link)
  defp references(_node), do: []

  defp candidates(nil), do: []
  defp candidates(srcset), do: for(url <- PreviewRewrite.srcset_urls(srcset), do: {:asset, url})

  defp attribute(attrs, key, kind) do
    case Tree.attr(attrs, key) do
      nil -> []
      value -> [{kind, String.trim(value)}]
    end
  end

  defp tokens(attrs, key), do: (Tree.attr(attrs, key) || "") |> String.downcase() |> String.split(~r/[\s,]+/, trim: true)

  defp alternates(nodes) do
    for {"link", attrs, _} <- nodes,
        "alternate" in tokens(attrs, "rel"),
        language = Tree.attr(attrs, "hreflang"),
        into: MapSet.new(),
        do: String.downcase(language)
  end

  defp checks(nodes, text) do
    canonical = for {"link", attrs, _} <- nodes, "canonical" in tokens(attrs, "rel"), do: Tree.attr(attrs, "href")
    headings = for {tag, _, _} <- nodes, tag in @headings, do: String.to_integer(String.last(tag))

    checks = [
      {:noindex, Enum.any?(nodes, &noindex?/1)},
      {:canonical, not match?([url] when is_binary(url) and url != "", canonical)},
      {:empty, text == []},
      {:headings, invalid_headings?(headings)}
    ]

    missing = for {"img", attrs, _} <- nodes, is_nil(Tree.attr(attrs, "alt")), do: {:alt, Tree.attr(attrs, "src")}
    missing ++ for({kind, true} <- checks, do: {kind, nil})
  end

  defp noindex?({"meta", attrs, _}) do
    "robots" in tokens(attrs, "name") and Enum.any?(tokens(attrs, "content"), &(&1 in ["noindex", "none"]))
  end

  defp noindex?(_node), do: false

  defp invalid_headings?(headings) do
    Enum.count(headings, &(&1 == 1)) > 1 or
      Enum.any?(Enum.chunk_every([0 | headings], 2, 1, :discard), fn [a, b] -> b > a + 1 end)
  end
end

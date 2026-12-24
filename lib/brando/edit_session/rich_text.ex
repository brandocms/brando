defmodule Brando.EditSession.RichText do
  @moduledoc """
  The shared subset of Brando's Tiptap schema. Convert a saved fragment once,
  and project merged XML back into the normal rich-text check on every write.
  Stored HTML is never rewritten on open. A tag, attribute or mark without a
  lossless mapping keeps the original field outside collaboration.
  """

  alias Brando.HTML.Tree
  alias Yex.XmlElement
  alias Yex.XmlElementPrelim, as: Element
  alias Yex.XmlFragment
  alias Yex.XmlText
  alias Yex.XmlTextPrelim, as: Text

  @blocks %{
    "p" => "paragraph",
    "blockquote" => "blockquote",
    "ul" => "bulletList",
    "ol" => "orderedList",
    "li" => "listItem",
    "hr" => "horizontalRule",
    "br" => "hardBreak"
  }
  @marks %{
    "strong" => "bold",
    "em" => "italic",
    "s" => "strike",
    "u" => "underline",
    "code" => "code",
    "sub" => "subscript",
    "sup" => "superscript",
    "a" => "link"
  }
  @tags Map.new(Map.merge(@blocks, @marks), fn {tag, name} -> {name, tag} end)
  @links ~w(href target rel class data-identifier-id)
  @headings ~w(h1 h2 h3 h4 h5 h6)
  @containers ~w(paragraph heading blockquote bulletList orderedList listItem horizontalRule codeBlock)

  def seed(fragment, html) do
    if Brando.RichText.safe_html?(html) do
      nodes = if html == "", do: [{"p", [], []}], else: Tree.parse_fragment(html)
      children = block_children(nodes)
      for child <- children, do: :ok = XmlFragment.push(fragment, child)
      # Refuse an unsupported structure before a ProseMirror binding can
      # repair it by removing nodes from the shared document.
      case read(fragment) do
        {:ok, _} -> :ok
        _ -> :error
      end
    else
      :error
    end
  rescue
    _ -> :error
  end

  defp block_children(nodes) do
    nodes
    |> Enum.reject(&(is_binary(&1) and Regex.match?(~r/^[ \t\n\r\f]*$/, &1)))
    |> children(%{})
  end

  defp children(nodes, marks) do
    nodes
    |> Enum.flat_map(&parse(&1, marks))
    |> Enum.chunk_by(&is_map_key(&1, :insert))
    |> Enum.flat_map(fn
      [%{insert: _} | _] = delta -> [Text.from(delta)]
      elements -> elements
    end)
  end

  defp parse(text, marks) when is_binary(text), do: [%{insert: text, attributes: marks}]

  defp parse({"sup", [{"data-footnote-uid", uid}], ["•"]}, marks) when marks == %{},
    do: [Element.new("footnote", [], %{"uid" => uid})]

  defp parse({"pre", [], [{"code", [], content}]}, marks) when marks == %{},
    do: [Element.new("codeBlock", children(content, marks))]

  defp parse({tag, attrs, content}, marks) when is_map_key(@blocks, tag) or tag in @headings do
    true = marks == %{}
    {type, attrs} = node_attrs(tag, attrs)

    children =
      if tag in ~w(ul ol li blockquote), do: block_children(content), else: children(content, marks)

    [Element.new(type, children, attrs)]
  end

  defp parse({tag, attrs, content}, marks) do
    {name, attrs} = mark_attrs(tag, attrs)
    false = Map.has_key?(marks, name)
    Enum.flat_map(content, &parse(&1, Map.put(marks, name, attrs)))
  end

  defp node_attrs(tag, attrs) when tag in @headings or tag == "p" do
    attrs =
      Map.new(attrs, fn
        {"class", value} ->
          {"class", value}

        {"style", value} ->
          [align] = Regex.run(~r/^text-align:\s*(left|center|right|justify);?$/, value, capture: :all_but_first)
          {"textAlign", align}
      end)

    case tag do
      "p" -> {"paragraph", attrs}
      "h" <> level -> {"heading", Map.put(attrs, "level", String.to_integer(level))}
    end
  end

  defp node_attrs("ol", [{"start", start}]), do: {"orderedList", %{"start" => String.to_integer(start)}}
  defp node_attrs(tag, []), do: {Map.fetch!(@blocks, tag), %{}}

  defp mark_attrs("a", attrs), do: {"link", Map.new(attrs)}
  defp mark_attrs("span", [{"class", class}]), do: {"legacySpanStyle", %{"class" => class}}
  defp mark_attrs("span", [{"data-brando-note", id}]), do: {"noteAnchor", %{"id" => id}}

  defp mark_attrs("span", [{"style", style}]) do
    [color] = Regex.run(~r/^color:\s*([^;]+);?$/, style, capture: :all_but_first)
    {"textStyle", %{"color" => color}}
  end

  defp mark_attrs("span", attrs) do
    %{"id" => id, "data-type" => "jump-anchor"} = map = Map.new(attrs)
    2 = map_size(map)
    {"jumpAnchor", %{"id" => id}}
  end

  defp mark_attrs(tag, []) when tag != "a", do: {Map.fetch!(@marks, tag), %{}}

  def read(fragment) do
    nodes = fragment |> XmlFragment.children() |> render("doc")
    html = nodes |> Tree.to_html() |> IO.iodata_to_binary()
    Brando.RichText.sanitize_html(html)
  rescue
    _ -> :error
  end

  defp render(children, parent) do
    nodes = Enum.to_list(children)
    true = valid_children?(parent, nodes)

    nodes
    |> Enum.chunk_by(&is_struct(&1, XmlText))
    |> Enum.flat_map(fn
      [%XmlText{} | _] = texts -> texts |> Enum.flat_map(&runs/1) |> order_marks() |> marked_html()
      elements -> Enum.map(elements, &node_html/1)
    end)
  end

  defp valid_children?(parent, nodes) when parent in ["paragraph", "heading"],
    do: Enum.all?(nodes, &(is_struct(&1, XmlText) or XmlElement.get_tag(&1) in ["hardBreak", "footnote"]))

  defp valid_children?("codeBlock", nodes), do: Enum.all?(nodes, &is_struct(&1, XmlText))
  defp valid_children?(parent, nodes) when parent in ["hardBreak", "horizontalRule", "footnote"], do: nodes == []

  defp valid_children?(parent, nodes) when parent in ["bulletList", "orderedList"],
    do: nodes != [] and Enum.all?(nodes, &(XmlElement.get_tag(&1) == "listItem"))

  defp valid_children?(parent, [first | _] = nodes) when parent in ["listItem", "doc", "blockquote"] do
    (parent != "listItem" or XmlElement.get_tag(first) == "paragraph") and
      Enum.all?(nodes, &(XmlElement.get_tag(&1) in (@containers -- ["listItem"])))
  end

  defp node_html(%XmlElement{} = el) do
    tag = XmlElement.get_tag(el)
    children = render(XmlElement.children(el), tag)
    element(tag, attrs(XmlElement.get_attributes(el)), children)
  end

  defp runs(%XmlText{} = text) do
    0 = map_size(XmlText.get_attributes(text))

    Enum.map(XmlText.to_delta(text), fn %{insert: value} = op when is_binary(value) ->
      marks =
        op
        |> Map.get(:attributes, %{})
        |> Enum.map(fn {key, attributes} ->
          [name | _] = String.split(key, "--", parts: 2)
          {name, attrs(attributes)}
        end)

      {marks, value}
    end)
  end

  # Yjs has no nesting order. Open a link or anchor spanning more
  # consecutive runs outside a shorter one, even when they begin or end
  # together. Count both directions so the order holds on their last run.
  # A note may continue outside either one under the same note id.
  defp order_marks(runs) do
    ahead = runs |> Enum.reverse() |> mark_lengths() |> Enum.reverse()

    Enum.zip_with([runs, mark_lengths(runs), ahead], fn [{marks, value}, left, right] ->
      sorted =
        Enum.sort_by(marks, fn {name, _} = mark ->
          {mark_priority(name), -left[mark] - right[mark], name}
        end)

      {sorted, value}
    end)
  end

  defp mark_priority(name) when name in ~w(jumpAnchor link), do: 0
  defp mark_priority("noteAnchor"), do: 1
  defp mark_priority(_), do: 2

  defp mark_lengths(runs) do
    Enum.scan(runs, %{}, fn {marks, _}, previous ->
      Map.new(marks, &{&1, Map.get(previous, &1, 0) + 1})
    end)
  end

  # Yjs emits a run for each combination of marks. A button or anchor
  # must wrap all consecutive runs that share it, including nested styles.
  defp marked_html(runs) do
    runs
    |> Enum.chunk_by(fn {marks, _} -> List.first(marks) end)
    |> Enum.map(fn
      [{[], _} | _] = group ->
        Enum.map_join(group, &elem(&1, 1))

      [{[{name, attributes} | _], _} | _] = group ->
        inner = Enum.map(group, fn {[_ | rest], value} -> {rest, value} end)
        mark(name, attributes, marked_html(inner))
    end)
  end

  defp attrs(map) do
    Map.new(Enum.reject(map, fn {_, value} -> is_nil(value) end), fn
      {name, value} when is_binary(value) -> {name, value}
      {name, value} when name in ["start", "level"] and is_number(value) and value == trunc(value) -> {name, trunc(value)}
    end)
  end

  defp element("heading", %{"level" => n} = attrs, children) when n in 1..6,
    do: {"h#{n}", styles(Map.delete(attrs, "level")), children}

  defp element("paragraph", attrs, children), do: {"p", styles(attrs), children}

  defp element("orderedList", %{"start" => n} = attrs, children) when map_size(attrs) == 1,
    do: {"ol", if(n == 1, do: [], else: [{"start", to_string(n)}]), children}

  defp element("footnote", %{"uid" => uid} = attrs, []) when map_size(attrs) == 1,
    do: {"sup", [{"data-footnote-uid", uid}], ["•"]}

  defp element("codeBlock", attrs, children) when attrs == %{}, do: {"pre", [], [{"code", [], children}]}
  defp element(name, attrs, children) when attrs == %{}, do: {Map.fetch!(@tags, name), [], children}

  defp styles(attrs) do
    Enum.map(attrs, fn
      {"class", value} -> {"class", value}
      {"textAlign", align} when align in ~w(left center right justify) -> {"style", "text-align: #{align};"}
    end)
  end

  defp mark("link", %{"href" => href} = attrs, children) do
    true = Brando.RichText.allowed_uri?(href) and Map.take(attrs, @links) == attrs
    {"a", Map.to_list(attrs), children}
  end

  defp mark("jumpAnchor", %{"id" => id} = attrs, children) when map_size(attrs) == 1,
    do: {"span", [{"data-type", "jump-anchor"}, {"id", id}], children}

  defp mark("noteAnchor", %{"id" => id} = attrs, children) when map_size(attrs) == 1,
    do: {"span", [{"data-brando-note", id}], children}

  defp mark("style_" <> code, %{"class" => class} = attrs, children) do
    # The editor names its configured inline styles by their class.
    ^code =
      "span:#{class}" |> String.to_charlist() |> Enum.map_join("_", &(Integer.to_string(&1, 16) |> String.downcase()))

    mark("legacySpanStyle", attrs, children)
  end

  defp mark("legacySpanStyle", %{"class" => class} = attrs, children) when map_size(attrs) == 1,
    do: {"span", [{"class", class}], children}

  defp mark("textStyle", %{"color" => color} = attrs, children) when map_size(attrs) == 1 do
    true = Regex.match?(~r/^[#a-zA-Z0-9.,% ()-]+$/, color)
    {"span", [{"style", "color: #{color};"}], children}
  end

  defp mark(name, attrs, children)
       when attrs == %{} and name in ~w(bold italic strike underline code subscript superscript),
       do: {Map.fetch!(@tags, name), [], children}
end

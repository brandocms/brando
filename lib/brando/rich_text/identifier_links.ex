defmodule Brando.RichText.IdentifierLinks do
  @moduledoc """
  The links to entries in rich text, `<a href="/about" data-identifier-id="34">`,
  as the editor's link picker writes them, read and repointed without parsing
  and serializing the text.

  The text is scanned as browsers tokenize it: comments, other tags'
  attribute values and the content of raw text elements hold no anchors.
  `repoint/2` changes an anchor's `data-identifier-id` and `href` values and
  leaves every other byte of the text as it was.
  """
  alias Brando.Content.Identifier
  alias Brando.RichText

  @raw_text ~w(script style textarea title xmp iframe noembed noframes noscript plaintext)
  @space [?\s, ?\t, ?\n, ?\r, ?\f]

  @doc "The identifier ids the text's anchors link to, each once, in order."
  @spec ids(String.t() | nil) :: [integer()]
  def ids(html) when is_binary(html), do: html |> anchors() |> Enum.map(& &1.id) |> Enum.uniq()
  def ids(_html), do: []

  @doc """
  Points each anchor whose identifier is a key of `targets`
  (`%{id => {new_id, url}}`) at `new_id` and `url`. The `href` is written
  escaped as an attribute value, in the anchor's own quotes; an anchor
  without one gets it after its `data-identifier-id`.
  """
  @spec repoint(String.t(), %{integer() => {integer(), String.t()}}) :: String.t()
  def repoint(html, targets) when is_binary(html) and map_size(targets) == 0, do: html

  def repoint(html, targets) when is_binary(html) do
    edits =
      for %{id: id} = anchor <- anchors(html), Map.has_key?(targets, id) do
        {new_id, url} = targets[id]

        href =
          case anchor.href do
            nil -> {anchor.id_attr_end, 0, ~s( href="#{escape(url)}")}
            {start, length, quote} -> {start, length, quoted(url, quote)}
          end

        [{elem(anchor.id_value, 0), elem(anchor.id_value, 1), quoted_id(new_id, elem(anchor.id_value, 2))}, href]
      end

    edits
    |> List.flatten()
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.reduce(html, fn {start, length, text}, acc ->
      binary_part(acc, 0, start) <> text <> binary_part(acc, start + length, byte_size(acc) - start - length)
    end)
  end

  def repoint(html, _targets), do: html

  @doc """
  What `repoint/2` points a link to `identifier` at: its id and the address
  the link picker writes for it, or nil when it has no address the picker
  accepts.
  """
  @spec target(Identifier.t() | nil) :: {integer(), String.t()} | nil
  def target(%Identifier{id: id} = identifier) do
    case RichText.normalize_url(Identifier.link_url(identifier)) do
      {:ok, url} -> {id, url}
      {:error, _} -> nil
    end
  end

  def target(_identifier), do: nil

  # A value span covers its quotes, so its replacement is written with them.
  # An attribute written without a value gets one.
  defp quoted(url, :bare), do: ~s(="#{escape(url)}")
  defp quoted(url, nil), do: ~s("#{escape(url)}")
  defp quoted(url, quote), do: <<quote>> <> escape(url) <> <<quote>>

  defp quoted_id(id, nil), do: to_string(id)
  defp quoted_id(id, quote), do: <<quote>> <> to_string(id) <> <<quote>>

  defp escape(url), do: Plug.HTML.html_escape(url)

  # --- Scanner ----------------------------------------------------------------

  # Every `<a>` start tag with a `data-identifier-id` of digits: its id, the
  # span of that attribute's value and of its `href` value (quotes included),
  # and where the id attribute ends.
  defp anchors(html), do: html |> scan(0, []) |> Enum.reverse()

  defp scan(html, pos, acc) do
    case :binary.match(html, "<", scope: {pos, byte_size(html) - pos}) do
      :nomatch -> acc
      {at, 1} -> markup(html, at, acc)
    end
  end

  defp markup(html, at, acc) do
    rest = binary_part(html, at, byte_size(html) - at)

    case rest do
      "<!--" <> _ -> scan(html, comment_end(html, at), acc)
      "</" <> <<c, _::binary>> when c in ?a..?z or c in ?A..?Z -> tag(html, at + 2, acc, false)
      <<?<, c, _::binary>> when c in [?!, ?/, ??] -> scan(html, after_match(html, at + 1, ">"), acc)
      <<?<, c, _::binary>> when c in ?a..?z or c in ?A..?Z -> tag(html, at + 1, acc, true)
      _ -> scan(html, at + 1, acc)
    end
  end

  # `<!-->` and `<!--->` are whole comments
  defp comment_end(html, at) do
    case binary_part(html, at, min(6, byte_size(html) - at)) do
      "<!-->" <> _ -> at + 5
      "<!--->" -> at + 6
      _ -> after_match(html, at + 4, "-->")
    end
  end

  defp after_match(html, pos, pattern) do
    case :binary.match(html, pattern, scope: {pos, byte_size(html) - pos}) do
      :nomatch -> byte_size(html)
      {at, length} -> at + length
    end
  end

  defp tag(html, pos, acc, start?) do
    {name, pos} = take_until(html, pos, &(&1 in @space or &1 in [?/, ?>]))
    name = String.downcase(name)

    case attributes(html, pos, []) do
      # A tag the text ends inside is no tag
      :eof ->
        acc

      {attrs, pos} ->
        acc = if start? and name == "a", do: anchor(attrs, acc), else: acc

        if start? and name in @raw_text,
          do: scan(html, raw_text_end(html, pos, name), acc),
          else: scan(html, pos, acc)
    end
  end

  defp raw_text_end(html, _pos, "plaintext"), do: byte_size(html)

  defp raw_text_end(html, pos, name) do
    case Regex.run(~r{</#{name}[\s/>]}i, html, offset: pos, return: :index) do
      [{at, _}] -> at
      nil -> byte_size(html)
    end
  end

  defp attributes(html, pos, _attrs) when pos >= byte_size(html), do: :eof

  defp attributes(html, pos, attrs) do
    case :binary.at(html, pos) do
      c when c in @space or c == ?/ ->
        attributes(html, pos + 1, attrs)

      ?> ->
        {Enum.reverse(attrs), pos + 1}

      _ ->
        {name, after_name} = take_name(html, pos)
        value_at = skip_space(html, after_name)

        if value_at < byte_size(html) and :binary.at(html, value_at) == ?=,
          do: attribute_value(html, String.downcase(name), skip_space(html, value_at + 1), attrs),
          else: attributes(html, after_name, [{String.downcase(name), "", {after_name, 0, :bare}} | attrs])
    end
  end

  defp attribute_value(html, name, pos, attrs) do
    case value(html, pos) do
      :eof -> :eof
      {value, span, value_end} -> attributes(html, value_end, [{name, value, span} | attrs])
    end
  end

  # An attribute name may start with `=`
  defp take_name(html, pos) do
    {_rest, name_end} = take_until(html, pos + 1, &(&1 in @space or &1 in [?/, ?>, ?=]))
    {binary_part(html, pos, name_end - pos), name_end}
  end

  defp value(html, pos) when pos >= byte_size(html), do: :eof

  defp value(html, pos) do
    case :binary.at(html, pos) do
      quote when quote in [?", ?'] ->
        case :binary.match(html, <<quote>>, scope: {pos + 1, byte_size(html) - pos - 1}) do
          :nomatch -> :eof
          {close, 1} -> {binary_part(html, pos + 1, close - pos - 1), {pos, close + 1 - pos, quote}, close + 1}
        end

      ?> ->
        {"", {pos, 0, nil}, pos}

      _ ->
        {value, value_end} = take_until(html, pos, &(&1 in @space or &1 == ?>))
        {value, {pos, value_end - pos, nil}, value_end}
    end
  end

  defp take_until(html, pos, stop?) do
    length = count_until(html, pos, stop?, 0)
    {binary_part(html, pos, length), pos + length}
  end

  defp count_until(html, pos, stop?, count) do
    if pos + count < byte_size(html) and not stop?.(:binary.at(html, pos + count)),
      do: count_until(html, pos, stop?, count + 1),
      else: count
  end

  defp skip_space(html, pos) do
    if pos < byte_size(html) and :binary.at(html, pos) in @space, do: skip_space(html, pos + 1), else: pos
  end

  # The first of a repeated attribute is the one browsers keep. An id is at
  # most 18 digits, which an identifier's key always is and a bigint holds.
  defp anchor(attrs, acc) do
    with {_, value, {start, length, _} = span} <- List.keyfind(attrs, "data-identifier-id", 0),
         true <- value =~ ~r/\A\d{1,18}\z/ do
      href = with {_, _, span} <- List.keyfind(attrs, "href", 0), do: span
      [%{id: String.to_integer(value), id_value: span, id_attr_end: start + length, href: href} | acc]
    else
      _ -> acc
    end
  end
end

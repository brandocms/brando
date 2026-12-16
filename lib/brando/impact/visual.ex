defmodule Brando.Impact.Visual do
  @moduledoc """
  An on-demand, scriptless view of a retained page. Nothing is written to
  either build. The frame has no preview token, admin markup or network
  dependencies. Only URLs in the saved document can name build resources.
  """
  alias Brando.HTML.Tree
  alias Brando.Impact.CSS
  alias Brando.Impact.Links
  alias Brando.Impact.Manifest
  alias Brando.Impact.Sources
  alias Brando.SSG.BuildPath

  @budget 8 * 1024 * 1024
  @max_html 2 * 1024 * 1024
  @media ~w(.png .jpg .jpeg .gif .svg .webp .avif .ico .woff .woff2 .ttf .otf)
  @excluded ~w(base meta script iframe frame frameset object embed portal template noscript)
  @policy "default-src 'none'; base-uri 'none'; form-action 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:"
  @style "*,*::before,*::after{animation:none!important;transition:none!important;scroll-behavior:auto!important}html{scrollbar-width:none}"
  @blank "data:,"
  @omitted "data:,impact-omitted"
  @standard_density ~r/\s1(?:\.0+)?x(?:\s|,|$)/

  def available?(%{before: before, proposed: proposed}), do: html?(before) and html?(proposed)
  defp html?(nil), do: true
  defp html?(file), do: Path.extname(file) in [".html", ".htm"]

  # The caller selects a row from Impact.compare/4, never a client-supplied path.
  def compare(site, baseline, candidate, row, user) do
    with true <- available?(row) and Brando.Impact.reviewable?(site, baseline, candidate),
         {:ok, before} <- frame(site, baseline, row.before, nil),
         {:ok, proposed} <- frame(site, candidate, row.proposed, user) do
      {:ok, %{before: before, proposed: proposed}}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _error in [File.Error, Jason.DecodeError, ArgumentError] -> {:error, :unavailable}
  end

  defp frame(_site, _build, nil, _user), do: {:ok, nil}
  defp frame(_site, nil, _file, _user), do: :error

  defp frame(site, build, file, user) do
    with {:ok, files} <- BuildPath.retained_files(site, build),
         true <- MapSet.member?(files, file),
         path = Manifest.checked_path!(build.build_path, file),
         true <- File.stat!(path).size <= @max_html do
      {index, _rules} = Manifest.index(site, build, files)
      html = File.read!(path)
      document = Tree.parse_document(html)
      url = Manifest.url(file)
      base = document |> Tree.find(&match?({"base", _, _}, &1)) |> List.first() |> Tree.attr("href")
      context = {index, Links.base(index, url, base)}
      {document, sources} = Sources.annotate(document, html, url, site, build, user)
      {nodes, remaining} = render(document, context, %{bytes: @budget, repeats: @budget, media: %{}, limited: false})
      {:ok, %{html: Tree.to_html(nodes), sources: sources, limited: remaining.limited}}
    end
  end

  defp render(nodes, context, budget) do
    Enum.map_reduce(nodes, budget, fn node, left -> element(node, context, left) end)
    |> then(fn {result, left} -> {Enum.reject(result, &is_nil/1), left} end)
  end

  defp element({"head", _, children}, context, left) do
    {children, left} = render(children, context, left)
    policy = {"meta", [{"http-equiv", "Content-Security-Policy"}, {"content", @policy}], []}
    {{"head", [], [policy | children] ++ [{"style", [], [@style]}]}, left}
  end

  defp element({tag, _, _}, _, left) when tag in @excluded, do: {nil, left}

  defp element({"link", attrs, _}, context, left) do
    if Tree.attr(attrs, "rel") == "stylesheet" do
      {text, left} = stylesheet(context, Tree.attr(attrs, "href"), [], left)
      style_tag(text, media(List.keytake(attrs, "media", 0)), left)
    else
      {nil, left}
    end
  end

  defp element({"style", attrs, lines}, context, left),
    do: style(lines, List.keytake(attrs, "media", 0) |> media(), context, left)

  defp element({tag, attrs, children}, context, left) when is_binary(tag) do
    attrs = eager(tag, attrs)

    {attrs, left} =
      attrs
      |> safe_attributes(tag)
      |> Enum.map_reduce(left, fn {name, value}, remaining ->
        {value, remaining} = attribute(name, value, context, remaining)
        {{name, value}, remaining}
      end)

    {children, left} = render(children, context, left)
    {{tag, attrs, children}, left}
  end

  defp element(text, _, left), do: {text, left}

  # A bare "#" would resolve against the admin page hosting the srcdoc.
  defp safe_attributes(attrs, "a") do
    safe = Enum.reject(attrs, &discard?/1)
    if List.keymember?(attrs, "href", 0), do: List.keystore(safe, "href", 0, {"href", "about:srcdoc#"}), else: safe
  end

  defp safe_attributes(attrs, _), do: Enum.reject(attrs, &discard?/1)

  # Brando's lazy loader normally promotes these once in view. Replace the
  # placeholder before resolving URLs so it doesn't consume the asset budget.
  # The frontend stylesheet hides lazy pictures until the loader marks them.
  defp eager("picture", attrs), do: loaded(attrs, ["data-ll-srcset"], "data-ll-srcset-initialized")
  defp eager("source", attrs), do: promote(attrs)

  defp eager("img", attrs) do
    attrs = attrs |> promote() |> loaded(["data-ll-srcset-image", "data-ll-image"], "data-ll-loaded")
    srcset = Tree.attr(attrs, "srcset") || ""
    # Keep src for selectors, but avoid embedding a full-sized fallback
    # the browser ignores with width descriptors or an explicit 1x.
    if Regex.match?(~r/\s\d+w(?:\s|,|$)/, srcset) or Regex.match?(@standard_density, srcset),
      do: List.keyreplace(attrs, "src", 0, {"src", @blank}),
      else: attrs
  end

  defp eager(_, attrs), do: attrs

  defp loaded(attrs, markers, key) do
    if Enum.any?(markers, &List.keymember?(attrs, &1, 0)), do: List.keystore(attrs, key, 0, {key, ""}), else: attrs
  end

  defp promote(attrs) do
    Enum.reduce(["src", "srcset"], attrs, fn name, attrs ->
      case List.keytake(attrs, "data-" <> name, 0) do
        {{_, value}, rest} when value != "" -> List.keystore(rest, name, 0, {name, value})
        _ -> attrs
      end
    end)
  end

  defp discard?({"on" <> _, _}), do: true
  defp discard?({key, "#" <> _}) when key in ~w(href xlink:href), do: false
  defp discard?({key, _}), do: key in ~w(href xlink:href action formaction ping target autofocus autoplay srcdoc loading)

  defp attribute("style", value, context, left), do: css(value, context, left)

  defp attribute("srcset", value, context, left) do
    {parts, left} =
      value
      |> Brando.SSG.PreviewRewrite.srcset_candidates()
      |> variants()
      |> Enum.map_reduce(left, fn {_, ref, descriptor}, remaining ->
        {url, remaining} = resource(ref, context, remaining)
        {[url, String.trim_trailing(descriptor, ",")], remaining}
      end)

    {parts |> Enum.intersperse(", ") |> IO.iodata_to_binary(), left}
  end

  defp attribute(key, value, context, left) when key in ~w(src poster), do: resource(value, context, left)
  defp attribute(_, value, _, left), do: {value, left}

  # Keep the 1x candidate for each review width. Density sets need only
  # their standard resolution. Each picture source keeps its media query.
  defp variants(candidates) do
    widths =
      for {_, _, descriptor} = candidate <- candidates,
          {width, "w"} <- [Integer.parse(String.trim(descriptor))],
          do: {width, candidate}

    if widths == [] do
      standard = Enum.find(candidates, List.first(candidates), &Regex.match?(@standard_density, elem(&1, 2)))
      List.wrap(standard)
    else
      by_width(Enum.sort(widths))
    end
  end

  defp by_width(sorted) do
    largest = List.last(sorted)

    for size <- [375, 768, 1440], uniq: true do
      {_, candidate} = Enum.find(sorted, largest, fn {width, _} -> width >= size end)
      candidate
    end
  end

  defp media(nil), do: []
  defp media({attribute, _}), do: [attribute]

  defp stylesheet({index, base}, ref, stack, left) do
    with true <- is_binary(ref),
         {_, {:file, file}} <- Links.resolve(index, base, ref),
         true <- Path.extname(file) == ".css" and file not in stack and length(stack) < 32,
         {:ok, contents, left} <- read(index, file, left),
         true <- String.valid?(contents) do
      css(contents, {index, Links.base(index, Manifest.url(file), nil)}, left, [file | stack])
    else
      _ -> {"", limited(left)}
    end
  end

  defp style(lines, attrs, context, left) do
    {text, left} = css(IO.iodata_to_binary(lines), context, left)
    style_tag(text, attrs, left)
  end

  defp style_tag(text, attrs, left) do
    # A literal closing style tag from a standalone stylesheet is text.
    {{"style", attrs, [String.replace(text, ~r/<(?=\/style)/i, "\\3c ")]}, left}
  end

  defp css(text, context, left, stack \\ []) do
    {parts, left} =
      Enum.map_reduce(CSS.parts(text), left, fn
        {:url, ref, _}, remaining ->
          {url, remaining} = resource(ref, context, remaining)
          {["url(\"", url, "\")"], remaining}

        {:import, ref, media}, remaining ->
          {sheet, remaining} = stylesheet(context, ref, stack, remaining)
          {if(media == "", do: sheet, else: ["@media ", media, "{", sheet, "}"]), remaining}

        part, remaining ->
          {part, remaining}
      end)

    {IO.iodata_to_binary(parts), left}
  end

  defp resource("data:" <> _ = data, _, left), do: {data, left}
  defp resource("#" <> _ = ref, _, left), do: {ref, left}

  defp resource(ref, {index, base}, left) do
    with {_, {:file, file}} <- Links.resolve(index, base, ref),
         true <- String.downcase(Path.extname(file)) in @media do
      embed(index, file, left)
    else
      {_, reason} when reason in [:missing, :gone, :loop] -> {@blank, limited(left)}
      _ -> {@omitted, limited(left)}
    end
  end

  # Read and encode each file once. Repeated data URLs still take space
  # in srcdoc, so cap their encoded bytes separately from new files.
  defp embed(_index, file, %{media: media, repeats: repeats} = left) when is_map_key(media, file) do
    url = media[file]
    if byte_size(url) <= repeats, do: {url, %{left | repeats: repeats - byte_size(url)}}, else: {@omitted, limited(left)}
  end

  defp embed(index, file, left) do
    case read(index, file, left) do
      {:ok, bytes, remaining} ->
        url = "data:" <> MIME.from_path(file) <> ";base64," <> Base.encode64(bytes)
        {url, %{remaining | media: Map.put(remaining.media, file, url)}}

      :error ->
        {@omitted, limited(left)}
    end
  end

  defp limited(left), do: %{left | limited: true}

  defp read(index, file, left) do
    path = Manifest.checked_path!(index.root, file)
    size = File.stat!(path).size
    if size <= left.bytes, do: {:ok, File.read!(path), %{left | bytes: left.bytes - size}}, else: :error
  end
end

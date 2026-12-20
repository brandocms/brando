defmodule Brando.Impact.Visual do
  @moduledoc """
  An on-demand, scriptless view of a retained page. Nothing is written to
  either build. The frame has no preview token or external dependencies.
  Only URLs in the saved document can name build resources.
  """
  alias Brando.HTML.Tree
  alias Brando.Impact.CSS
  alias Brando.Impact.Links
  alias Brando.Impact.Manifest
  alias Brando.Impact.Photos
  alias Brando.Impact.Resources
  alias Brando.Impact.Sources
  alias Brando.Impact.Srcset
  alias Brando.SSG.BuildPath

  @budget 8 * 1024 * 1024
  @max_html 2 * 1024 * 1024
  @media ~w(.png .jpg .jpeg .gif .svg .webp .avif .ico .woff .woff2 .ttf .otf)
  @excluded ~w(base meta script iframe frame frameset object embed portal template noscript)
  @policy "default-src 'none'; base-uri 'none'; form-action 'none'; style-src 'unsafe-inline'; font-src data:; img-src data:"
  @style "*,*::before,*::after{animation:none!important;transition:none!important;scroll-behavior:auto!important}html{scrollbar-width:none}"
  @blank "data:,"
  @omitted "data:,impact-omitted"

  def available?(%{before: before, proposed: proposed}), do: html?(before) and html?(proposed)
  defp html?(nil), do: true
  defp html?(file), do: Path.extname(file) in [".html", ".htm"]

  # The caller selects a row from Impact.compare/4, never a client-supplied path.
  def compare(site, baseline, candidate, row, user, origin \\ nil) do
    photos = Photos.new(origin, user)

    with true <- available?(row) and Brando.Impact.reviewable?(site, baseline, candidate),
         {:ok, before, photos} <- frame(site, baseline, row.before, nil, photos),
         {:ok, proposed, _} <- frame(site, candidate, row.proposed, user, Photos.next(photos, row)) do
      {:ok, %{before: before, proposed: proposed}}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _error in [File.Error, Jason.DecodeError, ArgumentError] -> {:error, :unavailable}
  end

  defp frame(_site, _build, nil, _user, photos), do: {:ok, nil, photos}
  defp frame(_site, nil, _file, _user, _photos), do: :error

  defp frame(site, build, file, user, photos) do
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
      budget = %{bytes: @budget, repeats: @budget, media: %{}, limited: false, photos: photos, build: build}
      {nodes, remaining} = render(document, context, budget)
      {:ok, %{html: Tree.to_html(nodes), sources: sources, limited: remaining.limited}, remaining.photos}
    end
  end

  @doc "Prepare an in-memory preview with the same restrictions as a retained page."
  def preview(html, url, index, photos) when byte_size(html) <= @max_html do
    document = html |> Tree.parse_document() |> Sources.clear()
    base = document |> Tree.find(&match?({"base", _, _}, &1)) |> List.first() |> Tree.attr("href")
    context = {index, Links.base(index, url, base)}
    budget = %{bytes: @budget, repeats: @budget, media: %{}, limited: false, photos: photos, build: nil}
    {nodes, remaining} = render(document, context, budget)
    {%{html: Tree.to_html(nodes), sources: [], limited: remaining.limited}, remaining.photos}
  end

  defp render(nodes, context, budget) do
    Enum.map_reduce(nodes, budget, fn node, left -> element(node, context, left) end)
    |> then(fn {result, left} -> {Enum.reject(result, &is_nil/1), left} end)
  end

  defp element({"head", _, children}, context, left) do
    {children, left} = render(children, context, left)
    content = if left.photos, do: @policy <> " " <> left.photos.base, else: @policy
    policy = {"meta", [{"http-equiv", "Content-Security-Policy"}, {"content", content}], []}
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
    attrs = tag |> eager(attrs) |> responsive()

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

  defp eager("img", attrs), do: attrs |> promote() |> loaded(["data-ll-srcset-image", "data-ll-image"], "data-ll-loaded")

  defp eager(_, attrs), do: attrs

  defp responsive(attrs) do
    if srcset = Tree.attr(attrs, "srcset") do
      {candidates, fallback?} = Srcset.select(srcset, Tree.attr(attrs, "sizes"))
      attrs = List.keyreplace(attrs, "srcset", 0, {"srcset", candidates})
      # Keep src for selectors without embedding a fallback the browser ignores.
      if fallback?, do: attrs, else: List.keyreplace(attrs, "src", 0, {"src", @blank})
    else
      attrs
    end
  end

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

  defp attribute("srcset", candidates, context, left) do
    {parts, left} =
      Enum.map_reduce(candidates, left, fn {ref, descriptor}, remaining ->
        {url, remaining} = resource(ref, context, remaining)
        {[url, descriptor], remaining}
      end)

    {parts |> Enum.intersperse(", ") |> IO.iodata_to_binary(), left}
  end

  defp attribute(key, value, context, left) when key in ~w(src poster), do: resource(value, context, left)
  defp attribute(_, value, _, left), do: {value, left}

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

        {:import, ref, conditions}, remaining ->
          {sheet, remaining} = stylesheet(context, ref, stack, remaining)
          {CSS.wrap_import(sheet, conditions), remaining}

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
      if left.photos && Photos.raster?(file) do
        {url, photos} = photo(index, left, file)
        {url, %{left | photos: photos}}
      else
        embed(index, file, left)
      end
    else
      {_, reason} when reason in [:missing, :gone, :loop] -> {@blank, limited(left)}
      _ -> {@omitted, limited(left)}
    end
  end

  defp photo(%{dynamic: context}, left, file), do: Resources.url(left.photos, context, file)
  defp photo(_, left, file), do: Photos.url(left.photos, left.build, file)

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
    path = if Map.has_key?(index, :dynamic), do: Resources.path(file), else: Manifest.checked_path!(index.root, file)
    size = File.stat!(path).size
    if size <= left.bytes, do: {:ok, File.read!(path), %{left | bytes: left.bytes - size}}, else: :error
  end
end

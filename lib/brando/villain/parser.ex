defmodule Brando.Villain.Parser do
  @moduledoc """
  Defines callbacks for the Villain.Parser behaviour.
  """

  @doc "Parses a comment"
  @callback comment(data :: map, opts :: map) :: iodata

  @doc "Parses a header"
  @callback header(data :: map, opts :: map) :: iodata

  @doc "Parses text/paragraphs"
  @callback text(data :: map, opts :: map) :: iodata

  @doc "Parses video"
  @callback video(data :: map, opts :: map) :: iodata

  @doc "Parses file"
  @callback file(data :: map, opts :: map) :: iodata

  # Added after the original parser behaviour. Keep direct `@behaviour`
  # implementations source-compatible; modules using this parser get the
  # default through `use Brando.Villain.Parser`.
  @optional_callbacks file: 2

  @doc "Parses media"
  @callback media(data :: map, opts :: map) :: iodata

  @doc "Parses map"
  @callback map(data :: map, opts :: map) :: iodata

  @doc "Parses input (deprecated)"
  @callback input(data :: map, opts :: map) :: iodata

  @doc "Parses gallery"
  @callback gallery(data :: map, opts :: map) :: iodata

  @doc "Parses divider (deprecated)"
  @callback divider(data :: map, opts :: map) :: iodata

  @doc "Parses list (deprecated)"
  @callback list(data :: map, opts :: map) :: iodata

  @doc "Parses blockquote (deprecated)"
  @callback blockquote(data :: map, opts :: map) :: iodata

  @doc "Parses datatables (deprecated)"
  @callback datatable(data :: map, opts :: map) :: iodata

  @doc "Parses table"
  @callback table(data :: map, opts :: map) :: iodata

  @doc "Parses markdown (deprecated)"
  @callback markdown(data :: map, opts :: map) :: iodata

  @callback markdown_source(data :: map, opts :: map) :: iodata
  @optional_callbacks markdown_source: 2

  @doc "Parses html"
  @callback html(data :: map, opts :: map) :: iodata

  @doc "Parses svg"
  @callback svg(data :: map, opts :: map) :: iodata

  @doc "Parses module"
  @callback module(data :: map, opts :: map) :: iodata

  @callback blocks(data :: map, opts :: map) :: iodata
  @optional_callbacks blocks: 2

  @doc "Parses datasource"
  @callback datasource(data :: map, opts :: map) :: iodata

  @doc "Renders caption for picture block"
  @callback render_caption(data :: map) :: iodata

  @doc "Default options passed to <.video> component for :file type"
  @callback video_file_options(data :: map) :: list

  # Every function `__using__` defines. Brando dispatches blocks by their type
  # name, so a site override of any other name is never called.
  @overridable [
    render_caption: 1,
    video_file_options: 1,
    header: 2,
    input: 2,
    module: 2,
    blocks: 2,
    datasource: 2,
    text: 2,
    html: 2,
    svg: 2,
    markdown: 2,
    markdown_source: 2,
    map: 2,
    video: 2,
    file: 2,
    media: 2,
    picture: 2,
    gallery: 2,
    list: 2,
    datatable: 2,
    table: 2,
    divider: 2,
    blockquote: 2,
    comment: 2,
    container: 2,
    timeline: 2,
    fragment: 2
  ]

  @doc false
  def overridable_callbacks, do: @overridable

  defmacro __using__(_) do
    quote location: :keep do
      @behaviour Brando.Villain.Parser

      def render_caption(map), do: Brando.Villain.Parser.render_caption(map)
      defoverridable render_caption: 1

      def video_file_options(data), do: Brando.Villain.Parser.video_file_options(data)
      defoverridable video_file_options: 1

      def header(data, opts), do: Brando.Villain.Parser.header(data, opts)
      defoverridable header: 2

      def input(%{value: value}, _), do: Brando.Villain.Parser.escape_var_value(value)
      defoverridable input: 2

      # A site's own module/2 clauses may read the entire opts.modules list,
      # whether they appear before or after `use Brando.Villain.Parser`.
      Module.register_attribute(__MODULE__, :brando_default_module, persist: true)
      @brando_default_module not Module.defines?(__MODULE__, {:module, 2})
      def module(data, opts), do: Brando.Villain.Parser.module(data, opts)
      defoverridable module: 2
      @on_definition Brando.Villain.Parser

      def blocks(data, opts), do: Brando.Villain.Parser.blocks(data, opts)
      defoverridable blocks: 2

      def datasource(_, _) do
        require Logger

        Logger.error("==> parser: datasource/2 is deprecated. Use module with datasource instead.")

        ""
      end

      defoverridable datasource: 2

      def text(data, opts), do: Brando.Villain.Parser.text(data, opts)
      defoverridable text: 2

      def html(data, opts), do: Brando.Villain.Parser.html(data, opts)
      defoverridable html: 2

      def svg(data, opts), do: Brando.Villain.Parser.svg(data, opts)
      defoverridable svg: 2

      def markdown(data, opts), do: Brando.Villain.Parser.markdown(data, opts)
      defoverridable markdown: 2

      def markdown_source(data, opts), do: Brando.Villain.Parser.markdown_source(data, opts)
      defoverridable markdown_source: 2

      def map(data, opts), do: Brando.Villain.Parser.map(data, opts)
      defoverridable map: 2

      def video(data, opts), do: Brando.Villain.Parser.video(data, opts)
      defoverridable video: 2

      def file(data, opts), do: Brando.Villain.Parser.file(data, opts)
      defoverridable file: 2

      @doc """
      A media block, means that the user did not pick a media type -- so just return empty
      """
      def media(data, opts), do: Brando.Villain.Parser.media(data, opts)
      defoverridable media: 2

      @doc """
      Convert image to html, with caption and credits and optional link
      """
      def picture(data, opts), do: Brando.Villain.Parser.picture(data, opts)
      defoverridable picture: 2

      @doc """
      Gallery.

      3 types:

        - slider
        - slideshow
        - gallery

      """
      def gallery(data, opts), do: Brando.Villain.Parser.gallery(data, opts)
      defoverridable gallery: 2

      @doc """
      List
      """
      def list(data, opts), do: Brando.Villain.Parser.list(data, opts)
      defoverridable list: 2

      @doc """
      Datatable
      """
      def datatable(data, opts), do: Brando.Villain.Parser.datatable(data, opts)
      defoverridable datatable: 2

      @doc """
      Table
      """

      def table(data, opts), do: Brando.Villain.Parser.table(data, opts)
      defoverridable table: 2

      @doc """
      Convert divider/hr to html
      """
      def divider(data, opts), do: Brando.Villain.Parser.divider(data, opts)
      defoverridable divider: 2

      @doc """
      Converts quote to html.
      """
      def blockquote(data, opts), do: Brando.Villain.Parser.blockquote(data, opts)
      defoverridable blockquote: 2

      @doc """
      Strip comments
      """
      def comment(data, opts), do: Brando.Villain.Parser.comment(data, opts)
      defoverridable comment: 2

      @doc """
      Convert container to html. Recursive parsing.
      """
      def container(data, opts), do: Brando.Villain.Parser.container(data, opts)
      defoverridable container: 2

      @doc """
      Timeline
      """
      def timeline(data, opts), do: Brando.Villain.Parser.timeline(data, opts)
      defoverridable timeline: 2

      def fragment(data, opts), do: Brando.Villain.Parser.fragment(data, opts)
      defoverridable fragment: 2
    end
  end

  @doc "Removes the default callback marker when a site defines its own module renderer."
  def __on_definition__(env, :def, :module, _, _, _), do: Module.delete_attribute(env.module, :brando_default_module)
  def __on_definition__(_, _, _, _, _, _), do: :ok

  @doc "Whether the parser uses Brando's default `module/2` callback."
  def default_module_callback?(__MODULE__), do: true
  def default_module_callback?(parser), do: parser.module_info(:attributes)[:brando_default_module] == [true]

  use Phoenix.Component
  import Brando.HTML

  alias Brando.Content
  alias Brando.Content.Block
  alias Brando.Content.BlockSlots
  alias Brando.Content.Palette
  alias Brando.RuntimeConfig
  alias Brando.Utils
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias Brando.Villain.RenderFailures
  alias Brando.Villain.TemplateAdapter
  alias Ecto.Changeset

  # ⚠ Never call one of the callbacks below by bare name from this module.
  #
  # Every callback `__using__` defines is marked `defoverridable`, so the
  # implementations here are only ever the *default*. While they lived inside
  # the `__using__` quote, a bare `render_caption(data)` meant "the using
  # module's version" and a site's override applied. In the module body the
  # same call resolves to Brando's own version, and the override becomes dead
  # code — no warning, no error, just quietly different HTML. Route every
  # internal call through `parser_module(opts)` instead:
  #
  #     parser_module(opts).render_caption(data)
  #     apply(parser_module(opts), block.type, [block, opts])
  #
  # `test/brando/villain/parser/dispatch_test.exs` renders refs, containers and
  # nested modules through a parser whose overrides return sentinel values, and
  # fails if Brando's own implementation answers instead.

  @doc """
  The parser module every overridable callback must be dispatched through.

  Prefers the parser threaded through `opts` (set by `Brando.Villain.parse/3`
  and carried down through modules, containers and refs), and falls back to the
  configured parser so that call sites without opts still resolve correctly.
  """
  def parser_module(opts \\ %{})

  def parser_module(%{parser_module: parser_module}) when is_atom(parser_module) and not is_nil(parser_module),
    do: parser_module

  def parser_module(_opts), do: RuntimeConfig.get(Brando.Villain)[:parser] || __MODULE__

  @doc """
  Returns the template adapter module for a given template type.
  """
  def adapter_for(:liquid), do: TemplateAdapter.Liquex
  def adapter_for(:heex), do: TemplateAdapter.Heex
  def adapter_for(nil), do: TemplateAdapter.Liquex

  @doc """
  Whether `adapter` gets its vars' text HTML-escaped
  (`process_vars/2`'s `escape:`): Liquid prints values as they are, HEEx
  escapes them itself.
  """
  def escapes_vars?(TemplateAdapter.Liquex), do: true
  def escapes_vars?(_adapter), do: false

  # An empty header (a module whose header ref is left blank) renders nothing,
  # not an empty <h2></h2>.
  def header(%{text: text}, _) when text in [nil, ""], do: ""

  def header(%{text: text, level: level, anchor: anchor}, opts) do
    h = parser_module(opts).header(%{text: text, level: level}, opts)
    ~s(<a name="#{escape_attr(anchor)}"></a>#{h})
  end

  def header(%{text: text, level: level} = data, _) do
    classes =
      if class = Map.get(data, :class, nil) do
        ~s( class="#{escape_attr(class)}")
      else
        ""
      end

    id =
      if id = Map.get(data, :id, nil) do
        ~s( id="#{escape_attr(id)}")
      else
        ""
      end

    header_size = "h#{level}"

    # A link with a script or unknown scheme is left out, not the heading.
    if link = safe_url(Map.get(data, :link)) do
      ~s(<a href="#{escape_attr(link)}"><#{header_size}#{classes}#{id}>#{header_text(text)}</#{header_size}></a>)
    else
      ["<", header_size, classes, id, ">", header_text(text), "</", header_size, ">"]
    end
  end

  def header(%{text: text}, _), do: ["<h1>", header_text(text), "</h1>"]

  # A heading is plain text: escaped, its line breaks kept as `<br>`, and
  # inert to the entry's final Liquid pass, as a string var is. A character
  # reference typed into it (`&shy;`, `&nbsp;`) is the character it names.
  defp header_text(text) do
    text
    |> to_string()
    |> HtmlEntities.decode()
    |> escape_var_value()
    |> String.replace(~r/\r?\n/, "<br>")
  end

  def module(%{active: false} = block, opts) do
    # we might want to annotate disabled modules
    maybe_annotate("", block.uid, opts)
  end

  def module(%{multi: true, module_id: id, children: children} = block, opts) do
    modules = opts.modules
    skip_children? = Map.get(opts, :skip_children, false)

    case Content.find_module(modules, id, Map.get(block, :module_origin, :local)) do
      {:ok, module} -> multi_module(block, module, children, skip_children?, opts)
      {:error, {:module, :not_found, module_id}} -> module_not_found(module_id)
    end
  end

  def module(%{module_id: id} = block, opts) do
    modules = opts.modules

    case Content.find_module(modules, id, Map.get(block, :module_origin, :local)) do
      {:ok, module} ->
        adapter = adapter_for(module.type)
        processed_vars = process_vars(block.vars, escape: escapes_vars?(adapter))
        processed_refs = process_refs(block.refs, block, opts)
        opts = Map.put(opts, :parser_module, parser_module(opts))

        adapter.render_module(module, block, processed_vars, processed_refs, opts)
        |> Brando.Villain.Footnotes.attach(block, opts)
        |> maybe_annotate(block.uid, opts)

      {:error, {:module, :not_found, module_id}} ->
        module_not_found(module_id)
    end
  end

  # A missing module has to degrade the same way the single-module clause does.
  # This used to be `{:ok, module} = find_module(...)`, so one soft-deleted or
  # uncached module anywhere in the tree raised MatchError out of `Villain.parse`
  # — which on the live-preview path takes down the whole render, and the preview
  # then looks frozen rather than showing the broken block.
  defp multi_module(%{module_id: id} = block, module, children, skip_children?, opts) do
    adapter = adapter_for(module.type)
    opts = Map.put(opts, :parser_module, parser_module(opts))

    # `=== true`, not a truthy test: `:force_render` also has to reach the real
    # children. It is truthy, so a bare `if` sent a reactivated multi module
    # down the placeholder branch and left `[$ content $]` on screen — the
    # container clauses below have always matched on `true` explicitly.
    content =
      if skip_children? === true do
        "[$ content $]"
        |> annotate_children(block.uid)
      else
        count = Enum.count(children)

        children
        |> Enum.with_index()
        |> Enum.map(fn
          {%{active: false}, _} ->
            ""

          {%{marked_as_deleted: true}, _} ->
            ""

          {child_block, index} ->
            child_block |> render_multi_child(index, count, id, opts) |> Brando.Villain.InertLiquid.close_end()
        end)
        |> Enum.intersperse("\n")
        |> maybe_annotate_children(block.uid, opts)
      end

    escape? = escapes_vars?(adapter)
    base_vars = process_vars(block.vars, escape: escape?)
    base_refs = process_refs(block.refs)

    children =
      case children do
        nil -> []
        %Ecto.Association.NotLoaded{} -> []
        _ -> children
      end

    children =
      Enum.map(children, fn entry ->
        entry
        |> put_in([Access.key(:vars)], process_vars(entry.vars, escape: escape?))
        |> put_in([Access.key(:refs)], process_refs(entry.refs))
        |> entry_table_rows(escape?)
      end)

    adapter.render_multi_module(
      module,
      block,
      base_vars,
      base_refs,
      children,
      IO.iodata_to_binary(content),
      opts
    )
    |> maybe_annotate(block.uid, opts)
  end

  defp render_multi_child(child_block, index, count, parent_module_id, opts) do
    RenderFailures.with_block(child_block, opts, fn ->
      do_render_multi_child(child_block, index, count, parent_module_id, opts)
    end)
  end

  defp do_render_multi_child(child_block, index, count, parent_module_id, opts) do
    case Content.find_module(
           opts.modules,
           child_block.module_id,
           Map.get(child_block, :module_origin, :local)
         ) do
      {:ok, child_module} ->
        child_adapter = adapter_for(child_module.type)
        forloop = %{"index" => index + 1, "index0" => index, "count" => count}

        child_module
        |> child_adapter.render_child_module(
          child_block,
          process_vars(child_block.vars, escape: escapes_vars?(child_adapter)),
          process_refs(child_block.refs),
          forloop,
          parent_module_id,
          opts
        )
        |> maybe_annotate(child_block.uid, opts)

      {:error, {:module, :not_found, module_id}} ->
        module_id
        |> module_not_found()
        |> maybe_annotate(child_block.uid, opts)
    end
  end

  defp module_not_found(module_id) do
    # Keep the diagnostic in previews, but a checked render must reject it.
    RenderFailures.record(:missing_module, "Module #{module_id} is unavailable")

    """
    <div class="module-not-found">
      <p>Module not found: #{module_id}</p>
    </div>
    """
  end

  def blocks(%{rendered_html: html}, _opts), do: html
  def blocks(_data, _opts), do: ""

  @doc "Renders an internal collection without introducing a layout wrapper."
  def render_block_slot(slot, opts) do
    html =
      if opts[:skip_children] === true do
        slot_placeholder(slot.uid)
      else
        slot
        |> BlockSlots.children()
        |> Enum.reject(&(Map.get(&1, :active) == false || Map.get(&1, :marked_as_deleted) == true))
        |> Enum.map(&render_slot_child(&1, opts))
        |> IO.iodata_to_binary()
      end

    if opts[:annotate_blocks], do: html |> annotate_children(slot.uid) |> IO.iodata_to_binary(), else: html
  end

  # A row stored with a uid of another shape stays out of the page, as in its
  # markers (`maybe_annotate/3`).
  defp slot_placeholder(uid) do
    if Block.valid_uid?(uid), do: "[$ slot:#{uid} $]", else: "[$ slot $]"
  end

  defp render_slot_child(child, opts) do
    type = if child.type == :module_entry, do: :module, else: child.type

    RenderFailures.with_block(child, opts, fn ->
      opts |> parser_module() |> apply(type, [child, opts]) |> Brando.Villain.InertLiquid.close_end()
    end)
  end

  def text(%{text: text}, _) when text in [nil, ""], do: ""

  # What an editor wrote is text to the entry's final Liquid pass, as it is
  # everywhere an editor's value reaches the page.
  def text(%{text: text} = params, _) do
    text = Brando.Villain.InertLiquid.encode_all(text)

    case Map.get(params, :type) do
      nil -> text
      "paragraph" -> text
      type -> "<div class=\"#{escape_attr(type)}\">#{text}</div>"
    end
  end

  # The template with its parameters' values in place, each checked against
  # its type and escaped for it (`Brando.Villain.Blocks.HtmlBlock.render/1`).
  # A parser that overrides `html/2` gets the same data and should call it.
  def html(data, _), do: Brando.Villain.Blocks.HtmlBlock.render(data)
  def svg(%{code: html}, _), do: html

  def markdown(%{text: markdown}, _) do
    markdown
    |> Brando.Markdown.to_html!(breaks: true)
    |> Brando.Villain.InertLiquid.encode_all()
  end

  def markdown_source(data, _), do: Brando.MarkdownSources.render(data)

  def map(%{embed_url: embed_url, source: :gmaps}, _) when is_binary(embed_url) do
    case safe_url(embed_url) do
      nil -> ""
      url -> map_embed(url)
    end
  end

  # unconfigured map block (no embed committed yet) renders nothing —
  # without this clause the editor's validate-time render crashes the form LV
  def map(_, _), do: ""

  defp map_embed(embed_url) do
    ~s(<div class="map-wrapper">
         <iframe width="420"
                 height="315"
                 src="#{escape_attr(embed_url)}"
                 frameborder="0"
                 allowfullscreen>
         </iframe>
       </div>)
  end

  # Extract dimension data with defaults
  defp extract_video_dimensions(data, default_width, default_height) do
    width = Map.get(data, :width) || default_width
    height = Map.get(data, :height) || default_height
    orientation = (width > height && "landscape") || "portrait"

    %{width: width, height: height, orientation: orientation}
  end

  # A block's own aspect ratio ("16:9" or "16/9") reshapes an embed, as it
  # does a file video: the shared video record carries one size, and before
  # 0.54 each block rendered its own. The width stays; the height follows.
  defp override_shape(%{width: width} = fields, %{aspect_ratio: ratio}) when is_binary(ratio) and is_integer(width) do
    with [w, h] <- String.split(ratio, ["/", ":"]),
         {w, ""} <- w |> String.trim() |> Integer.parse(),
         {h, ""} <- h |> String.trim() |> Integer.parse(),
         true <- w > 0 and h > 0 do
      height = round(width * h / w)
      Map.merge(fields, %{height: height, orientation: (width > height && "landscape") || "portrait", ratio: h / w})
    else
      _ -> fields
    end
  end

  defp override_shape(fields, _data), do: fields

  defp to_integer(val, _default) when is_integer(val), do: val

  defp to_integer(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {int, _} -> int
      :error -> default
    end
  end

  defp to_integer(_, default), do: default

  # Extract start time (in seconds) from a YouTube URL's `t` parameter.
  # Handles `t=165s`, `t=165`, `t=2m45s` formats. Returns nil if not present.
  defp extract_youtube_start_time(nil), do: nil

  defp extract_youtube_start_time(url) do
    case URI.parse(url) do
      %{query: query} when is_binary(query) ->
        query
        |> URI.decode_query()
        |> Map.get("t")
        |> parse_youtube_time()

      _ ->
        nil
    end
  end

  defp parse_youtube_time(nil), do: nil

  defp parse_youtube_time(t) do
    # e.g. "2m45s"
    if Regex.match?(~r/^\d+m\d+s$/, t) do
      [m, s] = Regex.run(~r/^(\d+)m(\d+)s$/, t, capture: :all_but_first)
      String.to_integer(m) * 60 + String.to_integer(s)
    else
      # e.g. "165s" or "165"
      t |> String.trim_trailing("s") |> String.to_integer()
    end
  rescue
    _ -> nil
  end

  # Calculate aspect ratio with fallback
  defp calculate_aspect_ratio(width, height) do
    if height > 0 && width > 0 do
      height / width
    else
      # Default 16:9 aspect ratio
      0.5625
    end
  end

  # Render iframe video with common wrapper
  defp render_iframe_video(width, height, orientation, aspect_ratio, src, extra_attrs \\ false) do
    # For YouTube
    youtube_template =
      ~s(<div class="video-wrapper video-embed" data-orientation="#{escape_attr(orientation)}" style="--aspect-ratio: #{escape_attr(aspect_ratio)}">
         <iframe width="#{escape_attr(width)}"
                 height="#{escape_attr(height)}"
                 src="#{encode_player_url(src)}"
                 frameborder="0"
                 allowfullscreen>
         </iframe>
       </div>)

    # For Vimeo
    vimeo_template =
      ~s(<div class="video-wrapper video-embed" data-orientation="#{escape_attr(orientation)}" style="--aspect-ratio: #{escape_attr(aspect_ratio)}">
         <iframe src="#{encode_player_url(src)}"
                 width="#{escape_attr(width)}"
                 height="#{escape_attr(height)}"
                 frameborder="0"
                 webkitallowfullscreen
                 mozallowfullscreen
                 allowfullscreen>
         </iframe>
       </div>)

    if extra_attrs, do: vimeo_template, else: youtube_template
  end

  def video(%{remote_id: remote_id, type: :youtube, autoplay: autoplay} = data, _) do
    video_fields = data |> extract_video_dimensions(420, 315) |> override_shape(data)
    aspect_ratio = video_fields[:ratio] || calculate_aspect_ratio(video_fields.width, video_fields.height)
    params = "autoplay=#{(autoplay && 1) || 0}&controls=0&showinfo=0&rel=0"

    params =
      case extract_youtube_start_time(Map.get(data, :url)) do
        nil -> params
        start -> "#{params}&start=#{start}"
      end

    render_iframe_video(
      video_fields.width,
      video_fields.height,
      video_fields.orientation,
      aspect_ratio,
      "//www.youtube.com/embed/#{remote_id}?#{params}"
    )
  end

  def video(%{remote_id: _remote_id, type: :vimeo} = data, _) do
    video_fields = extract_video_dimensions(data, 500, 281)

    # Ensure values are integers
    %{width: width, height: height} =
      video_fields =
      override_shape(
        %{video_fields | width: to_integer(video_fields.width, 500), height: to_integer(video_fields.height, 281)},
        data
      )

    aspect_ratio = video_fields[:ratio] || calculate_aspect_ratio(width, height)

    render_iframe_video(
      width,
      height,
      video_fields.orientation,
      aspect_ratio,
      Brando.Videos.VimeoURL.embed_url(data, dnt: 1),
      # Enable additional fullscreen attributes for Vimeo
      true
    )
  end

  def video(%{source_url: src, type: :external_file} = data, opts) do
    assigns = %{
      video: src,
      opts: parser_module(opts).video_file_options(data),
      cover_image: Map.get(data, :cover_image)
    }

    assigns
    |> Brando.Villain.Parser.video_tag()
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  # Convert file video to html
  def video(%{remote_id: src, type: :upload} = data, opts) do
    assigns = %{
      video: src,
      opts: parser_module(opts).video_file_options(data),
      cover_image: Map.get(data, :cover_image)
    }

    assigns
    |> Brando.Villain.Parser.video_tag()
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  # Any other video record (Bunny, Mux, Cloudflare, a Vimeo account, and
  # whatever provider comes next) renders as `Brando.HTML.video/1` renders it,
  # handed the record and the block's options. A record the provider hasn't
  # finished gets its empty comment there.
  def video(%Brando.Videos.Video{} = video, opts) do
    assigns = %{
      video: video,
      opts: parser_module(opts).video_file_options(video),
      cover_image: Map.get(video, :cover_image)
    }

    assigns
    |> Brando.Villain.Parser.video_tag()
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  def video(_, _), do: ""

  def file(%{file: %Brando.Files.File{} = file} = data, _) do
    assigns = %{
      url: Brando.Utils.file_url(file),
      label: data[:label] || data[:title] || file.title || file.filename,
      description: data[:description],
      class: data[:class],
      target_blank: data[:target_blank],
      download: data[:download]
    }

    ~H"""
    <div class="file-block">
      <a
        href={@url}
        class={@class}
        target={@target_blank && "_blank"}
        rel={@target_blank && "noopener"}
        download={@download}
      >
        {@label}
      </a>
      <p :if={@description not in [nil, ""]}>{@description}</p>
    </div>
    """
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  def file(_, _), do: ""

  def media(_, _), do: ""

  def picture(%{url: ""}, _), do: ""
  def picture(nil, _), do: ""

  def picture(data, opts) do
    # The image's own title/credits/alt are language → text maps; a
    # placement override is already a string. Resolve both to the entry's
    # language before anything reads them as text.
    data = Brando.Images.resolve_texts(data, language(opts))

    # Extract data fields with defaults
    fields = extract_picture_fields(data)

    # Process text fields
    fields = process_picture_text_fields(fields)

    # Determine link attributes
    {rel, target} = get_link_attributes(fields.link)

    # Get caption and determine alt text. The title and credits go in as
    # markup, as a gallery's do: the placement's rich-text caption as it is,
    # the image's own texts and the credits escaped.
    caption =
      parser_module(opts).render_caption(
        Map.merge(data, %{
          title: Brando.Captions.caption_html(fields.title),
          credits: Brando.Captions.library_html(fields.credits)
        })
      )

    alt = get_alt_text(fields.alt, caption)

    # Build assigns for the template
    assigns = build_picture_assigns(data, fields, rel, target, caption, alt)

    # Render picture
    assigns
    |> Brando.Villain.Parser.picture_tag()
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  # Extract raw fields with default values from data
  defp extract_picture_fields(data) do
    %{
      title: Map.get(data, :title, nil),
      credits: Map.get(data, :credits, nil),
      alt: Map.get(data, :alt, nil),
      width: Map.get(data, :width, nil),
      height: Map.get(data, :height, nil),
      lightbox: Map.get(data, :lightbox, nil),
      placeholder: Map.get(data, :placeholder, nil),
      moonwalk: Map.get(data, :moonwalk, false),
      lazyload: Map.get(data, :lazyload, false),
      # A script or unknown scheme leaves the picture unlinked
      link: safe_url(Map.get(data, :link)) || "",
      img_class: Map.get(data, :img_class, ""),
      picture_class: Map.get(data, :picture_class, ""),
      srcset: Map.get(data, :srcset, nil)
    }
  end

  # Process text fields (handle empty strings)
  defp process_picture_text_fields(fields) do
    %{
      fields
      | title: if(fields.title == "", do: nil, else: fields.title),
        credits: if(fields.credits == "", do: nil, else: fields.credits),
        srcset: if(fields.srcset == "", do: nil, else: fields.srcset)
    }
  end

  # Determine link attributes based on link URL
  defp get_link_attributes(link) do
    if String.starts_with?(link, "/") or String.starts_with?(link, "#") do
      {"", ""}
    else
      {"nofollow noopener", "_blank"}
    end
  end

  # A picture without alt text of its own is described by its caption, as
  # before 0.55. Legacy captions hold HTML (`<h3>…</h3>`), which an attribute
  # can't carry, so the alt gets the caption's text.
  defp get_alt_text(alt, _caption) when alt not in [nil, ""], do: alt
  defp get_alt_text(_alt, caption) when caption in [nil, ""], do: ""

  defp get_alt_text(_alt, caption) do
    caption
    |> Brando.HTML.Tree.parse_fragment()
    |> Brando.HTML.Tree.text(sep: " ")
    |> String.split()
    |> Enum.join(" ")
  end

  # Build assigns map for the template
  defp build_picture_assigns(data, fields, rel, target, caption, alt) do
    orientation = (fields.width > fields.height && "landscape") || "portrait"
    default_srcset = Brando.config(Brando.Images)[:default_srcset]

    %{
      src: data,
      link: fields.link,
      rel: rel,
      target: target,
      orientation: orientation,
      opts: [
        caption: caption,
        img_class: fields.img_class,
        picture_class: fields.picture_class,
        media_queries: nil,
        alt: alt,
        moonwalk: fields.moonwalk,
        lazyload: fields.lazyload,
        width: fields.width,
        height: fields.height,
        lightbox: fields.lightbox,
        placeholder: fields.placeholder,
        srcset: fields.srcset || default_srcset,
        sizes: "auto",
        prefix: Brando.Utils.media_url()
      ]
    }
  end

  # A gallery ref carries `%Brando.Galleries.Gallery{}` with `gallery_objects`,
  # each holding an image or a video. The clauses that came before the Gallery
  # domain matched a flat `images` list, which `GalleryBlock.Data` has never
  # had — so every gallery ref fell through to the catch-all and rendered
  # nothing at all. The `images` shape is kept for direct callers.
  def gallery(%{gallery: %Brando.Galleries.Gallery{} = gallery} = data, opts),
    do: render_gallery(gallery_render_media(gallery), data, opts)

  def gallery(%{images: images} = data, opts) when is_list(images),
    do: render_gallery(Enum.map(images, &{:image, &1, %{}}), data, opts)

  # empty gallery
  def gallery(_data, _), do: ""

  @doc """
  Resolves a gallery's media into `{:image, image}` / `{:video, video}` pairs.

  Each record comes back with its gallery object's `config` overrides already
  applied, so a parser that overrides `gallery/2` — the normal way to change a
  project's gallery markup — gets the same per-placement titles, alt texts and
  credits the default renderer does. Reading `gallery_objects` directly skips
  them.
  """
  @spec gallery_media(map()) :: [{:image, Brando.Images.Image.t()} | {:video, Brando.Videos.Video.t()}]
  def gallery_media(%{gallery_objects: gallery_objects}) when is_list(gallery_objects) do
    Enum.flat_map(gallery_objects, fn
      %{image: %Brando.Images.Image{} = image} = object -> [{:image, apply_object_config(image, object)}]
      %{video: %Brando.Videos.Video{} = video} = object -> [{:video, apply_object_config(video, object)}]
      _ -> []
    end)
  end

  def gallery_media(_gallery), do: []

  # `gallery_media/1`, keeping each object's overrides alongside its media: a
  # caption written for the placement is rich text and renders as markup, the
  # record's own title is plain text and is escaped.
  defp gallery_render_media(%{gallery_objects: gallery_objects}) when is_list(gallery_objects) do
    Enum.flat_map(gallery_objects, fn
      %{image: %Brando.Images.Image{} = image} = object ->
        [{:image, apply_object_config(image, object), present_overrides(object)}]

      %{video: %Brando.Videos.Video{} = video} = object ->
        [{:video, apply_object_config(video, object), present_overrides(object)}]

      _ ->
        []
    end)
  end

  defp gallery_render_media(_gallery), do: []

  defp present_overrides(object) do
    object
    |> object_config()
    |> Map.filter(fn {_key, value} -> value not in [nil, ""] end)
  end

  # A gallery object may override the record's own metadata for this one
  # placement — the same image can appear in two galleries, or twice in one, with
  # a different caption each time. The admin writes these under
  # `GalleryObject.config` and omits a key entirely when the field is left empty,
  # so a present key means "overridden" and everything else falls through to the
  # record.
  @image_overrides ~w(title alt credits)
  @video_overrides ~w(title caption autoplay loop muted controls preload quality)

  defp apply_object_config(%Brando.Images.Image{} = image, object),
    do: merge_overrides(image, object_config(object), @image_overrides)

  defp apply_object_config(%Brando.Videos.Video{} = video, object),
    do: apply_video_config(video, object_config(object))

  @doc """
  A gallery object's `config` over `video`, as a gallery renders it: each
  of the video overrides the config has, unless nil or empty. `video` may be
  a map of its settings with the same keys, as `Brando.Videos.Mp4Use` reads
  a gallery.
  """
  @spec apply_video_config(map(), map()) :: map()
  def apply_video_config(video, config), do: merge_overrides(video, config, @video_overrides)

  defp object_config(%{config: config}) when is_map(config), do: config
  defp object_config(_object), do: %{}

  defp merge_overrides(record, config, _keys) when map_size(config) == 0, do: record

  defp merge_overrides(record, config, keys) do
    Enum.reduce(keys, record, &merge_override(&2, config, &1))
  end

  defp merge_override(record, config, key) do
    field = String.to_existing_atom(key)

    case Map.fetch(config, key) do
      # `false` is a real override for the video booleans, so only nil and the
      # empty string fall through to the record.
      {:ok, value} when value not in [nil, ""] ->
        if Map.has_key?(record, field), do: Map.put(record, field, value), else: record

      _ ->
        record
    end
  end

  defp render_gallery(media, %{type: :slider} = data, opts) do
    items = gallery_items(media, data, opts, :panner)

    """
    <div data-panner-container>
      <div class="inner">
        <section class="items" data-panner>
          #{items}
        </section>
      </div>
    </div>
    """
  end

  defp render_gallery(media, %{type: :slideshow} = data, opts) do
    class = Map.get(data, :class, "")
    items = gallery_items(media, data, opts, :plain)

    """
    <div data-slideshow="#{escape_attr(class)}">
      #{items}
    </div>
    """
  end

  defp render_gallery(media, data, opts) do
    class = Map.get(data, :class, "")
    items = gallery_items(media, data, opts, :plain)

    """
    <div data-gallery="#{escape_attr(class)}">
      <div class="inner">
        <section data-gallery-items>
          #{items}
        </section>
      </div>
    </div>
    """
  end

  defp gallery_items(media, data, opts, wrapper) do
    parser = parser_module(opts)
    language = language(opts)

    media
    |> Enum.map(fn
      {:image, img, overrides} ->
        gallery_item(
          {:image, img |> Brando.Images.resolve_texts(language) |> caption_markup(overrides)},
          data,
          parser,
          wrapper
        )

      {:video, video, overrides} ->
        gallery_item({:video, video, video_caption(video, overrides)}, data, parser, wrapper)
    end)
    |> Enum.intersperse("\n")
  end

  @doc """
  The language blocks are being rendered in — the entry's — from the parse
  context, or `nil` outside one.
  """
  def language(%{context: %Liquex.Context{} = context}), do: Liquex.Context.get(context, "language")
  def language(_opts), do: nil

  defp gallery_item({:image, img}, data, parser, wrapper) do
    title = Map.get(img, :title, nil)
    credits = Map.get(img, :credits, nil)
    alt = Map.get(img, :alt, nil)

    orientation = (img.width > img.height && "landscape") || "portrait"
    caption = parser.render_caption(Map.merge(img, %{title: title, credits: credits}))

    assigns = %{
      src: img,
      link: "",
      caption: caption,
      orientation: orientation,
      opts: [
        key: :largest,
        caption: caption,
        alt: alt || "",
        width: true,
        height: true,
        placeholder: gallery_placeholder(data),
        sizes: "auto",
        srcset: Brando.config(Brando.Images)[:default_srcset],
        lazyload: true,
        lightbox: Map.get(data, :lightbox) || false,
        prefix: Utils.media_url()
      ]
    }

    assigns
    |> gallery_image_tag(wrapper)
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  # A gallery video renders through the same `<.video>` component as a video
  # block, but is handed the record rather than a bare URL — so the playback
  # settings the editor put on the video, and any per-object override merged
  # onto it, resolve through `setting/4` as usual.
  defp gallery_item({:video, video, caption}, _data, parser, wrapper) do
    orientation = gallery_video_orientation(video)

    assigns = %{
      video: video,
      opts: video |> parser.video_file_options() |> Keyword.put(:caption, caption || false),
      cover_image: nil,
      orientation: orientation
    }

    assigns
    |> gallery_video_tag(wrapper)
    |> Phoenix.LiveViewTest.rendered_to_string()
  end

  # The caption and credits as markup: what the placement overrode is rich
  # text (credits are plain either way), what comes from the image is escaped.
  defp caption_markup(img, overrides) do
    title = Map.get(img, :title)
    title = if Map.has_key?(overrides, "title"), do: rich_caption(title), else: Brando.Captions.library_html(title)

    img
    |> Map.put(:title, title)
    |> Map.put(:credits, Brando.Captions.library_html(Map.get(img, :credits)))
  end

  # A video's figcaption is its caption for this placement, else its title.
  defp video_caption(video, overrides) do
    if Map.has_key?(overrides, "caption") and Brando.Captions.present?(video.caption),
      do: rich_caption(video.caption),
      else: library_title_caption(video)
  end

  # The record's own title as a figcaption, escaped. A video added by URL is
  # titled with the URL's file name (`file.mp4%20%281080p%29` for a Vimeo
  # file link), which is no caption (`Brando.Videos.placeholder_title?/1`).
  defp library_title_caption(%Brando.Videos.Video{} = video) do
    if Brando.Videos.placeholder_title?(video), do: nil, else: Brando.Captions.library_html(video.title)
  end

  defp library_title_caption(video), do: Brando.Captions.library_html(Map.get(video, :title))

  # A placement caption is stored normalized (`Brando.Captions.normalize/1`)
  # when the editor writes it; one that reached the ref another way is
  # normalized here.
  defp rich_caption(text), do: Brando.Captions.rich_html(text)

  defp gallery_image_tag(assigns, :panner), do: Brando.Villain.Parser.panner_item(assigns)
  defp gallery_image_tag(assigns, :plain), do: Brando.Villain.Parser.picture_tag(assigns)

  defp gallery_video_tag(assigns, :panner), do: Brando.Villain.Parser.panner_video_item(assigns)
  defp gallery_video_tag(assigns, :plain), do: Brando.Villain.Parser.video_tag(assigns)

  defp gallery_video_orientation(%{width: width, height: height})
       when is_integer(width) and is_integer(height) and width > height,
       do: "landscape"

  defp gallery_video_orientation(_video), do: "portrait"

  defp gallery_placeholder(data) do
    case Map.get(data, :placeholder, :svg) do
      placeholder when is_binary(placeholder) -> String.to_existing_atom(placeholder)
      placeholder -> placeholder
    end
  end

  def list(%{rows: rows} = data, _) do
    rows_html =
      rows
      |> Enum.map(fn row ->
        class = (row[:class] && ~s( class="#{escape_attr(row.class)}")) || ""
        value = row.value

        """
        <li#{class}>
          #{value}
        </li>
        """
      end)
      |> Enum.intersperse("\n")

    ul_id = (data.id && ~s( id="#{escape_attr(data.id)}")) || ""
    ul_class = (data.class && ~s( class="#{escape_attr(data.class)}")) || ""

    """
    <ul#{ul_id}#{ul_class}>
      #{rows_html}
    </ul>
    """
  end

  def datatable(%{rows: rows}, _) do
    rows_html =
      rows
      |> Enum.map(fn row ->
        """
        <tr>
          <td class="key">
            #{row.key}
          </td>
          <td class="value">
            #{row.value}
          </td>
        </tr>
        """
      end)
      |> Enum.intersperse("\n")

    """
    <div class="data-table-wrapper">
      <table class="data-table">
        #{rows_html}
      </table>
    </div>
    """
  end

  @doc """
  Datatable (Legacy)
  """
  def datatable(rows, _) when is_list(rows) do
    rows_html =
      rows
      |> Enum.map(fn row ->
        """
        <tr>
          <td class="key">
            #{row.key}
          </td>
          <td class="value">
            #{row.value}
          </td>
        </tr>
        """
      end)
      |> Enum.intersperse("\n")

    """
    <div class="data-table-wrapper">
      <table class="data-table">
        #{rows_html}
      </table>
    </div>
    """
  end

  def table(_, _) do
    # TODO
    ""
  end

  def divider(_, _), do: ~s(<hr>)

  def blockquote(%{text: text, cite: cite}, _)
      when byte_size(cite) > 0 do
    text_html = Brando.Markdown.to_html!(text)

    """
    <blockquote>
      #{text_html}
      <p class="cite">
        — <cite>#{Phoenix.HTML.html_escape(cite) |> Phoenix.HTML.safe_to_string()}</cite>
      </p>
    </blockquote>
    """
  end

  def blockquote(%{text: text}, _) do
    text_html = Brando.Markdown.to_html!(text)

    """
    <blockquote>
      #{text_html}
    </blockquote>
    """
  end

  def comment(_, _), do: ""

  def container(%{active: false, children: children} = block, opts) do
    skip_children? = Map.get(opts, :skip_children, false)

    children_html =
      case skip_children? do
        true ->
          "[$ content $]"
          |> annotate_children(block.uid)

        false ->
          ""

        :force_render ->
          render_children(children, block, opts)
      end

    # we might want to annotate disabled containers
    maybe_annotate(children_html, block.uid, opts)
  end

  def container(
        %{children: children, palette_id: palette_id, anchor: target_id, container_id: nil} =
          block,
        opts
      ) do
    palettes = opts.palettes
    skip_children? = Map.get(opts, :skip_children, false)

    children_html =
      if skip_children? === true do
        "[$ content $]"
        |> annotate_children(block.uid)
      else
        render_children(children, block, opts)
      end

    target_id =
      (target_id && " id=\"#{escape_attr(target_id)}\" data-scrollspy-trigger=\"##{escape_attr(target_id)}\"") || ""

    case Content.find_palette(palettes, palette_id, Map.get(block, :palette_origin, :local)) do
      {:ok, palette} ->
        colors =
          palette.colors
          |> Palette.css_colors()
          |> Enum.map_join(";", &"--#{Palette.css_escape(&1.key)}: #{&1.hex_value}")

        palette_vars = " style=\"#{escape_attr(colors)}\""

        """
        <section b-section="#{escape_attr("#{palette.namespace}-#{palette.key}")}"#{target_id}#{palette_vars}>
          #{children_html}
        </section>
        """
        |> maybe_annotate(block.uid, opts)

      # None, or one in the trash
      {:error, {:palette, :not_found, _id}} ->
        """
        <section b-section#{target_id}>
          #{children_html}
        </section>
        """
        |> maybe_annotate(block.uid, opts)
    end
  end

  def container(
        %{
          children: children,
          palette_id: _palette_id,
          anchor: _target_id,
          container_id: container_id
        } =
          block,
        opts
      ) do
    case Content.find_container(opts.containers, container_id, Map.get(block, :container_origin, :local)) do
      {:ok, container} ->
        children_html =
          if Map.get(opts, :skip_children, false) === true do
            annotate_children("[$ content $]", block.uid)
          else
            render_children(children, block, opts)
          end

        adapter = adapter_for(container.type)
        content = IO.iodata_to_binary(children_html)
        RenderFailures.container_source(children, content, container.code)

        adapter.render_container(container, content, block, opts)
        |> maybe_annotate(block.uid, opts)

      # A deleted container's blocks keep their content, in a section of
      # their own with their palette
      {:error, {:container, :not_found, _id}} ->
        container(%{block | container_id: nil}, opts)
    end
  end

  # Inactive and deleted children are left out of the container's output.
  defp render_children(children, block, opts) do
    (children || [])
    |> Enum.reduce([], fn
      %{active: false}, acc -> acc
      %{marked_as_deleted: true}, acc -> acc
      d, acc -> [render_child(d, opts) | acc]
    end)
    |> Enum.reverse()
    |> maybe_annotate_children(block.uid, opts)
  end

  defp render_child(child, opts) do
    RenderFailures.with_block(child, opts, fn ->
      opts |> parser_module() |> apply(child.type, [child, opts]) |> Brando.Villain.InertLiquid.close_end()
    end)
  end

  def timeline(items, _) do
    timeline_html =
      for item <- items do
        ~s(
            <li class="villain-timeline-item">
              <div class="villain-timeline-item-date">
                <div class="villain-timeline-item-date-inner">
                  #{Map.get(item, :caption)}
                </div>
              </div>
              <div class="villain-timeline-item-content">
                <div class="villain-timeline-item-content-inner">
                  #{Map.get(item, :text)}
                </div>
              </div>
            </li>
            )
      end

    ~s(<ul class="villain-timeline">#{timeline_html}</ul>)
  end

  def fragment(%{active: false} = block, opts), do: maybe_annotate("", block.uid, opts)

  def fragment(%{fragment_id: nil}, _),
    do: "<!-- fragment not embedded. fragment_id = nil -->"

  def fragment(%{fragment_id: id} = block, opts) do
    fragments = opts.fragments
    {:ok, fragment} = Brando.Pages.find_fragment(fragments, id)

    case fragment.status do
      # In frontend edit mode the fragment's blocks carry their own markers,
      # so a click inside the fragment edits it, not the page embedding it.
      # Its HTML has had its Liquid pass, so the page's must not evaluate the
      # text again (synced Markdown in it included).
      :published ->
        if fragment.rendered_blocks == "", do: RenderFailures.empty_source()

        fragment
        |> Brando.FrontendEdit.rendered_html(:blocks)
        |> Brando.Villain.InertLiquid.encode()
        |> maybe_annotate(block.uid, opts)

      _ ->
        "<!-- fragment##{id} not embedded. status != :published -->"
    end
  end

  @doc """
  `value` escaped for a double-quoted attribute. Character references in it
  (a pasted embed code's `&amp;`) are decoded first: stored values were
  once interpolated as they were, and the browser decoded them, so it still
  reads the same value. Its braces are character references too, so the
  entry's final Liquid pass leaves Liquid an editor typed in it as text.
  """
  @spec escape_attr(term()) :: String.t()
  def escape_attr(value) do
    value
    |> to_string()
    |> HtmlEntities.decode()
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
    |> Brando.Villain.InertLiquid.encode()
  end

  @doc """
  `url` trimmed, when it has no scheme or one `Brando.RichText.allowed_uri?/1`
  allows, else `nil`. The scheme is read after the character references
  `HtmlEntities` knows are decoded, leading spaces and control characters
  trimmed, and tabs and newlines dropped. Put the result in an attribute
  with `escape_attr/1`, never as it is: a reference a browser decodes and
  `HtmlEntities` does not could still spell a scheme.
  """
  @spec safe_url(term()) :: String.t() | nil
  def safe_url(url) when is_binary(url) do
    url = String.trim(url)

    read =
      url
      |> HtmlEntities.decode()
      |> String.replace(~r/[\t\n\r]/, "")
      |> String.replace(~r/^[\x00-\x20]+/, "")

    case Regex.run(~r/^([a-z][a-z0-9+.-]*):/i, read, capture: :all_but_first) do
      nil -> if url != "", do: url
      [scheme] -> if Brando.RichText.allowed_uri?(scheme <> ":"), do: url
    end
  end

  def safe_url(_), do: nil

  # A player address starts with Brando's own https host, so only what could
  # end the attribute is encoded; its query keeps its plain `&`.
  defp encode_player_url(url), do: String.replace(to_string(url), ["\"", "'", "<", ">", " "], &("%" <> Base.encode16(&1)))

  def render_caption(%{title: nil, credits: nil}), do: ""
  def render_caption(%{title: "", credits: nil}), do: ""
  def render_caption(%{title: nil, credits: ""}), do: ""
  def render_caption(%{title: "", credits: ""}), do: ""

  def render_caption(%{title: title, credits: nil}),
    do: "#{title}"

  def render_caption(%{title: nil, credits: credits}),
    do: "#{credits}"

  def render_caption(%{title: title, credits: credits}),
    do: "#{title} — #{credits}"

  def video_file_options(data) do
    # Extract config values with consistent access patterns
    has_play_button = Map.get(data, :play_button, false)
    autoplay_setting = Map.get(data, :autoplay)

    # Determine if autoplay should be enabled
    autoplay = autoplay_setting not in [nil, false]

    # Determine play button display
    play_button = get_play_button_setting(has_play_button, autoplay)

    # A block's own aspect ratio reshapes the record's size, as for embeds, so
    # the width/height attributes, orientation and cover agree with its style
    %{width: width, height: height} =
      override_shape(%{width: Map.get(data, :width), height: Map.get(data, :height)}, data)

    [
      width: width,
      height: height,
      cover: Map.get(data, :cover, false),
      autoplay: autoplay,
      poster: Map.get(data, :poster),
      preload: get_preload_setting(data),
      opacity: Map.get(data, :opacity, 0.1),
      controls: Map.get(data, :controls, false),
      caption: caption_option(data),
      play_button: play_button,
      progress: Map.get(data, :progress, false)
    ]
    |> put_unless_nil(data, :loop)
    |> put_unless_nil(data, :muted)
    |> put_unless_nil(data, :aspect_ratio)
  end

  # A video block renders through `<.video video={src} …>` with a plain URL, so
  # `Brando.HTML.Video` has no record to read settings off — everything has to
  # arrive in the options list. But the options list has no way to say "unset":
  # a nil counts as an explicit value there and beats the built-in default. So
  # only pass these when the block (or, via the merge, the video record) has
  # something to say about them.
  defp put_unless_nil(opts, data, key) do
    case Map.get(data, key) do
      nil -> opts
      value -> Keyword.put(opts, key, value)
    end
  end

  # A video block's caption is its title; a video record merged with a ref's
  # settings carries its figcaption, escaped where it is plain text, in
  # `caption` (`merge_video_overrides/2`)
  defp caption_option(%Brando.Videos.Video{caption: caption}), do: caption || false
  defp caption_option(data), do: Map.get(data, :title, false)

  # Helper function for determining play button setting
  defp get_play_button_setting(has_play_button, autoplay) do
    if has_play_button && !autoplay do
      Brando.config(:video_play_button_text) || true
    else
      false
    end
  end

  # Helper function for determining preload setting
  defp get_preload_setting(data) do
    preload = Map.get(data, :preload)
    if is_nil(preload), do: true, else: preload
  end

  def replace_fragments(html) do
    html = IO.iodata_to_binary(html)
    fragments = Regex.scan(~r/{% fragment (\w+) (\w+) (\w+) %}/, html)

    if fragments != [] do
      Enum.reduce(fragments, html, fn [_, parent_key, key, language], updated_html ->
        rendered_fragment =
          parent_key
          |> Brando.Pages.render_embedded_fragment(key, language)
          |> Phoenix.HTML.safe_to_string()

        String.replace(
          updated_html,
          "{% fragment #{parent_key} #{key} #{language} %}",
          rendered_fragment
        )
      end)
    else
      html
    end
  end

  def picture_tag(assigns) do
    ~H"""
    <%= if Map.get(@src, :path) do %>
      <div class="picture-wrapper" data-orientation={@orientation}>
        <%= if @link != "" do %>
          <%!-- A plain anchor: `safe_url/1` checked the address, and `<.link>`
               raises on schemes and spellings it allows (sms:, HTTPS:) --%>
          <a href={@link} rel={@rel} target={@target}>
            <.picture src={@src} opts={@opts} />
          </a>
        <% else %>
          <.picture src={@src} opts={@opts} />
        <% end %>
      </div>
    <% end %>
    """
  end

  def video_tag(%{cover_image: cover_image} = assigns) when not is_nil(cover_image) do
    ~H"""
    <.video video={@video} opts={@opts}>
      <:cover>
        <.picture
          src={@cover_image}
          opts={[
            lazyload: true,
            sizes: "auto",
            srcset: :default,
            placeholder: :dominant_color,
            prefix: Brando.Utils.media_url()
          ]}
        />
      </:cover>
    </.video>
    """
  end

  def video_tag(assigns) do
    ~H"""
    <.video video={@video} opts={@opts} />
    """
  end

  def panner_item(assigns) do
    ~H"""
    <figure data-panner-item data-orientation={@orientation} data-moonwalk="panner">
      <.picture src={@src} opts={@opts} />
    </figure>
    """
  end

  def panner_video_item(assigns) do
    ~H"""
    <figure data-panner-item data-orientation={@orientation} data-moonwalk="panner">
      <.video video={@video} opts={@opts} />
    </figure>
    """
  end

  def add_meta_to_entries([], _block), do: []

  def add_meta_to_entries(entries, %{identifier_metas: metas}) when metas in [nil, false, %{}] do
    Enum.map(entries, &%{entry: &1, meta: nil})
  end

  def add_meta_to_entries(entries, %{identifier_metas: metas}) when is_map(metas) and not is_struct(metas) do
    Enum.map(entries, fn entry ->
      key = "#{inspect(entry.__struct__)}_#{entry.id}"
      %{entry: entry, meta: Map.get(metas, key)}
    end)
  end

  # Stored blocks hold a map. For callers supplying pairs, keep the first match for each key.
  def add_meta_to_entries(entries, %{identifier_metas: pairs}) do
    metas = Enum.reduce(pairs, %{}, fn {key, meta}, acc -> Map.put_new(acc, key, meta) end)
    add_meta_to_entries(entries, %{identifier_metas: metas})
  end

  @doc """
  Turns a block's vars into the `%{key => value}` map templates render from.

  Media, file and link vars resolve to their records, preloading any association
  that is not loaded yet; booleans resolve to `value_boolean`, rich text to its
  sanitized `value` (`Brando.RichText.render_html/1`) and everything else to
  `value`. Used by template adapters and the admin's HEEx preview as well as
  the parser itself. `nil` or an unloaded association gives `%{}`.

  Options:

    * `escape: true` HTML-escapes every text value but `rich_text`, for a template
      that prints values as they are (Liquid). HEEx escapes what it prints.
  """
  def process_vars(vars, opts \\ [])
  def process_vars(nil, _opts), do: %{}
  def process_vars(%Ecto.Association.NotLoaded{}, _opts), do: %{}

  def process_vars(vars, opts) do
    escape? = Keyword.get(opts, :escape, false)
    Map.new(vars, &(&1 |> unload_moved_relations() |> process_var(escape?)))
  end

  # The key says which entry, image or file the var holds; the loaded struct
  # is a cache of it, which a change of the key does not replace (a save cast
  # onto the saved row, a translation relinked). One that no longer matches,
  # or was empty when the key was set, is read again by its key, as a video
  # is (`process_var/1`).
  defp unload_moved_relations(%Brando.Content.Var{} = var) do
    Enum.reduce([identifier: :identifier_id, image: :image_id, file: :file_id], var, fn {name, key}, var ->
      case {Map.get(var, name), Map.get(var, key)} do
        {%{id: id}, id} -> var
        {%{id: _}, nil} -> Map.put(var, name, nil)
        {%{id: _}, _} -> Map.put(var, name, not_loaded(name))
        {nil, id} when not is_nil(id) -> Map.put(var, name, not_loaded(name))
        _ -> var
      end
    end)
  end

  defp unload_moved_relations(var), do: var

  defp not_loaded(name),
    do: %Ecto.Association.NotLoaded{__field__: name, __owner__: Brando.Content.Var, __cardinality__: :one}

  # Sanitized once in a render (`TemplateView.sanitize_rich_text/1`), so a
  # filter such as `markdown` on it reuses that, and text to the entry's final
  # Liquid pass. HEEx has no use for this: what it prints is made inert after
  # it (`Brando.Villain.HeexRenderer`).
  defp process_var(%{key: key, type: type, value: value}, true) when type in [:rich_text, :html],
    do:
      {key, value |> Brando.Villain.TemplateView.sanitize_rich_text() |> Brando.Villain.TemplateView.read_as_rich_text()}

  defp process_var(var, escape?), do: var |> process_var() |> maybe_escape_var(var, escape?)

  # On a link var whose text `escape_link_var/1` escaped
  @escaped_link :brando_escaped_link

  @doc """
  The text of a var as Liquid gets it, whatever its type but `rich_text`: HTML-escaped, so a
  `<` or a quote an editor typed is printed as text, and its braces
  character references (`Brando.Villain.InertLiquid`), so Liquid an editor
  typed is printed as text too rather than run by the entry's final Liquid
  pass.
  """
  # What `escape_var_value/1` writes for each character it changes
  @escaped_characters %{
    "&lt;" => "<",
    "&gt;" => ">",
    "&amp;" => "&",
    "&quot;" => "\"",
    "&#39;" => "'",
    "&#123;" => "{",
    "&#125;" => "}"
  }

  def escape_var_value(value) when is_binary(value),
    do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string() |> Brando.Villain.InertLiquid.encode()

  def escape_var_value(value), do: value

  @doc """
  The text `escape_var_value/1` was given: its exact inverse. Escaped text
  holds a `&` only as one of the references it makes.
  """
  def unescape_var_value(value) when is_binary(value),
    do: String.replace(value, Map.keys(@escaped_characters), &Map.fetch!(@escaped_characters, &1))

  @doc """
  A link var as Liquid gets it: `{{ link.value }}` and `{{ link.link_text }}`
  print like any var's text. The `link_url` and `link_text` filters and
  `{% link %}` read the text as typed (`typed_link_var/1`), which the key put
  here tells apart from a link var that reached the template as stored.
  """
  def escape_link_var(%{type: :link} = link) do
    escaped = link |> Map.take([:value, :link_text]) |> Map.new(fn {key, text} -> {key, escape_var_value(text)} end)
    link |> Map.merge(escaped) |> Map.put(@escaped_link, true)
  end

  @doc "Whether `link` is a link var as Liquid gets it (`escape_link_var/1`)."
  def escaped_link_var?(link), do: Map.get(link, @escaped_link) == true

  @doc """
  A link var with its address and text as typed, for what checks the address
  and escapes once.
  """
  def typed_link_var(%{@escaped_link => true} = link) do
    typed = link |> Map.take([:value, :link_text]) |> Map.new(fn {key, text} -> {key, typed_text(text)} end)
    link |> Map.merge(typed) |> Map.delete(@escaped_link)
  end

  def typed_link_var(link), do: link

  defp typed_text(text) when is_binary(text), do: HtmlEntities.decode(text)
  defp typed_text(text), do: text

  # By exclusion: only sanitized rich text prints as markup, so a type added
  # later, or a value stored before it was checked, is text.
  defp maybe_escape_var({key, value}, %{type: type}, true) when is_binary(value) and type not in [:rich_text, :html],
    do: {key, escape_var_value(value)}

  defp maybe_escape_var({key, %{type: :link} = link}, _var, true), do: {key, escape_link_var(link)}

  defp maybe_escape_var(processed, _var, _escape?), do: processed

  # An entry of a multi module, read as `entry.table_rows` by the parent's
  # template, holds its rows as `block.table_rows` does.
  defp entry_table_rows(%{table_rows: rows} = entry, true),
    do: %{entry | table_rows: TemplateAdapter.table_rows(rows, true)}

  defp entry_table_rows(entry, _escape?), do: entry

  defp process_var(
         %Brando.Content.Var{
           type: :link,
           key: key,
           label: _,
           identifier_id: identifier_id,
           identifier: %Ecto.Association.NotLoaded{}
         } = var
       )
       when not is_nil(identifier_id) do
    preloaded_var = Brando.Repo.preload(var, [:identifier])
    {key, preloaded_var}
  end

  defp process_var(
         %Brando.Content.Var{
           type: :image,
           key: key,
           label: _,
           image: %Ecto.Association.NotLoaded{}
         } = var
       ) do
    %{image: image} = Brando.Repo.preload(var, [:image])
    {key, image}
  end

  defp process_var(%Brando.Content.Var{
         type: :image,
         key: key,
         label: _,
         image: image
       }) do
    {key, image}
  end

  defp process_var(
         %Brando.Content.Var{
           type: :file,
           key: key,
           label: _,
           file: %Ecto.Association.NotLoaded{}
         } = var
       ) do
    %{file: file} = Brando.Repo.preload(var, [:file])
    {key, file}
  end

  defp process_var(%Brando.Content.Var{
         type: :file,
         key: key,
         label: _,
         file: file
       }) do
    {key, file}
  end

  defp process_var(%Brando.Content.Var{type: :video, key: key, video: %Ecto.Association.NotLoaded{}} = var) do
    %{video: video} = Brando.Repo.preload(var, video: [:thumbnail, :file])
    {key, video}
  end

  # `video_id` says which video the var shows. The struct is a cache of it:
  # the one the editor loaded, which a pick in the editor does not replace
  # (as for refs, `resolve_ref_assoc/2`) and the provider may have finished
  # since (`with_provider?/1`). Then the video is read again by id.
  defp process_var(%Brando.Content.Var{type: :video, key: key, video: video, video_id: id}) when is_integer(id) do
    if match?(%{id: ^id}, video) and not with_provider?(video),
      do: {key, video},
      else: {key, fetch_video_assoc(id)}
  end

  defp process_var(%Brando.Content.Var{type: :video, key: key, video: video}), do: {key, video}

  defp process_var(%Brando.Content.Var{type: :gallery, key: key, gallery: %Ecto.Association.NotLoaded{}} = var) do
    %{gallery: gallery} =
      Brando.Repo.preload(var, gallery: [gallery_objects: [:image, video: [:thumbnail, :file]]])

    {key, gallery}
  end

  defp process_var(%Brando.Content.Var{type: :gallery, key: key, gallery: gallery}), do: {key, gallery}

  # The form chosen, by id: in the block editor the loaded `form` can lag a
  # pick that only changed `form_id`. `{% form %}` resolves its language.
  defp process_var(%{type: :form, key: key} = var), do: {key, chosen_form(var)}

  defp process_var(%{key: key, label: _, type: :boolean, value_boolean: value_boolean}),
    do: {key, value_boolean}

  defp process_var(%{key: key, label: _, type: :link} = link),
    do: {key, link}

  # `:html` is its name before 0.55, in structs decoded from older revisions
  defp process_var(%{key: key, type: type, value: value}) when type in [:rich_text, :html],
    do: {key, Brando.RichText.render_html(value)}

  defp process_var(%{key: key, label: _, type: _, value: value}), do: {key, value}

  defp chosen_form(%{form_id: nil}), do: nil
  defp chosen_form(%{form: %Brando.Forms.Form{id: id} = form, form_id: id}), do: form
  defp chosen_form(%{form_id: id}), do: Brando.Repo.get(Brando.Forms.Form, id)

  @doc """
  Turns a block's refs into a `%{name => ref}` map, each ref merged with its
  image, video, gallery or file and its caption overrides. Block-slot refs are
  left unrendered; use `process_refs/3` to render them. `nil` or an unloaded
  association gives `%{}`.
  """
  def process_refs(nil), do: %{}
  def process_refs(%Ecto.Association.NotLoaded{}), do: %{}

  def process_refs(refs), do: Map.new(refs, &process_ref(&1))

  @doc """
  Like `process_refs/1`, but also renders each active block-slot ref of `owner`
  with `opts` into its `rendered_html`.
  """
  def process_refs(refs, owner, opts) do
    refs
    |> process_refs()
    |> Map.new(fn
      {name, %{data: %{type: "blocks"} = block_data} = ref} ->
        slot = BlockSlots.named(owner, name)
        html = if slot && slot.active, do: render_block_slot(slot, opts), else: ""
        data = Map.merge(block_data.data, %{rendered_html: html, slot_uid: slot && slot.uid})
        {name, %{ref | data: %{block_data | data: data}}}

      other ->
        other
    end)
  end

  defp process_ref(%{name: ref_name} = ref_block) do
    # Build the processed ref by combining data with referenced entities
    processed_ref =
      ref_block
      |> merge_ref_associations()
      |> Map.put(:original_ref, ref_block)

    {ref_name, processed_ref}
  end

  defp merge_ref_associations(%{data: %{type: "picture"}} = ref) do
    image_id = normalize_ref_id(Map.get(ref, :image_id))
    image = resolve_ref_assoc(Map.get(ref, :image), image_id)

    merged_data =
      case {image, image_id} do
        {nil, nil} ->
          # No image association and no image_id, return the block data as-is
          ref.data.data

        {nil, image_id} when is_integer(image_id) ->
          # No image association but we have image_id, load the image
          case Brando.Images.get_image(image_id) do
            {:ok, image} ->
              merge_picture_overrides(image, ref)

            _ ->
              ref.data.data
          end

        {image, _} ->
          # We have an image, so we should return the image data with overrides
          # from the block data (like custom title, credits, alt)
          merge_picture_overrides(image, ref)
      end

    # Return the ref structure with merged data, including active status
    %{
      data: %{data: merged_data, type: "picture"},
      name: ref.name,
      description: ref.description,
      active: Map.get(ref, :active, true),
      collapsed: Map.get(ref, :collapsed, false)
    }
  end

  defp merge_ref_associations(%{data: %{type: "video"}} = ref) do
    # video_id may arrive as an integer or as a string (freshly picked, before cast).
    video_id = normalize_ref_id(Map.get(ref, :video_id))
    video = ref |> Map.get(:video) |> resolve_ref_assoc(video_id) |> unless_with_provider()

    merged_data =
      cond do
        # We have a loaded video — render it with the block-data overrides.
        not is_nil(video) ->
          merge_video_overrides(video, ref)

        # No association but a usable id — load it, then merge.
        is_integer(video_id) ->
          case fetch_video_assoc(video_id) do
            nil -> ref.data.data
            loaded -> merge_video_overrides(loaded, ref)
          end

        # No video and no usable id — render the block data as-is.
        true ->
          ref.data.data
      end

    # Return the ref structure with merged data, including active status
    %{
      data: %{data: merged_data, type: "video"},
      name: ref.name,
      description: ref.description,
      active: Map.get(ref, :active, true),
      collapsed: Map.get(ref, :collapsed, false)
    }
  end

  defp merge_ref_associations(%{data: %{type: "file"}} = ref) do
    file = resolve_ref_file(ref)
    data = Map.from_struct(ref.data.data || %Brando.Villain.Blocks.FileBlock.Data{})
    merged_data = merge_file_data(data, file)

    %{
      data: %{data: merged_data, type: "file"},
      file: file,
      name: ref.name,
      description: ref.description,
      active: Map.get(ref, :active, true),
      collapsed: Map.get(ref, :collapsed, false)
    }
  end

  defp merge_ref_associations(%{data: %{type: "gallery"}} = ref) do
    gallery =
      ref
      |> Map.get(:gallery)
      |> resolve_gallery_assoc(normalize_ref_id(Map.get(ref, :gallery_id)))

    {merged_data, merged_gallery} =
      case gallery do
        nil ->
          {ref.data.data, nil}

        %Brando.Galleries.Gallery{} = loaded_gallery ->
          # For galleries, expose the gallery association with override data
          override_data = Map.from_struct(ref.data.data || %{})

          # Apply caption overrides to gallery objects
          # TODO: Consider caching this merge operation for large galleries with many objects
          updated_gallery = apply_gallery_caption_overrides(loaded_gallery, override_data)

          {
            struct(ref.data.data.__struct__, Map.put(override_data, :gallery, updated_gallery)),
            updated_gallery
          }

        _ ->
          {ref.data.data, nil}
      end

    # Return the ref structure with merged data, including active status
    %{
      data: %{data: merged_data, type: "gallery"},
      gallery: merged_gallery,
      name: ref.name,
      description: ref.description,
      active: Map.get(ref, :active, true),
      collapsed: Map.get(ref, :collapsed, false)
    }
  end

  # Handle all other ref types (text, html, svg, etc.)
  defp merge_ref_associations(%{data: %{type: _type} = data} = ref) do
    %{
      data: data,
      name: ref.name,
      description: ref.description,
      active: Map.get(ref, :active, true),
      collapsed: Map.get(ref, :collapsed, false)
    }
  end

  defp merge_ref_associations(ref) do
    # Fallback for refs without proper data structure, including active status
    %{
      data: Map.get(ref, :data, %{}),
      name: Map.get(ref, :name),
      description: Map.get(ref, :description),
      active: Map.get(ref, :active, true),
      collapsed: Map.get(ref, :collapsed, false)
    }
  end

  # Both the caption overrides (title/credits/alt) and the block's own
  # presentation settings. The latter have no column on `Brando.Images.Image` —
  # they are virtual attributes declared there for exactly this merge, so that
  # `picture/2` can keep reading everything it needs off one struct.
  #
  # `media_queries` is deliberately absent: the block declares it as free text,
  # while `Brando.HTML.Images.get_mq/3` needs a list of
  # `{media_query, srcsets}` tuples. There is no value the block can hold that
  # the renderer could use, and `picture/2` has always forced it to nil.
  defp merge_picture_overrides(image, ref) do
    override_attrs =
      ref
      |> ref_override_data()
      |> Map.take([
        :title,
        :credits,
        :alt,
        :picture_class,
        :img_class,
        :link,
        :srcset,
        :lazyload,
        :moonwalk,
        :placeholder,
        :fetchpriority
      ])
      # A caption cleared in the editor is `<p></p>`: no title of its own
      |> Map.update(:title, nil, &if(Brando.Captions.present?(&1), do: &1))

    # Merge into the image struct, nil values = use image default
    Brando.Content.OverrideResolver.merge_overrides(image, override_attrs)
  end

  defp merge_video_overrides(video, ref) do
    override_data = ref_override_data(ref)

    override_attrs =
      Map.take(override_data, [
        :title,
        :poster,
        :autoplay,
        :opacity,
        :preload,
        :play_button,
        :progress,
        :controls,
        :loop,
        :muted,
        :quality,
        :cover,
        :aspect_ratio
      ])
      # A caption cleared in the editor is `<p></p>`: no title of its own
      |> Map.update(:title, nil, &if(Brando.Captions.present?(&1), do: &1))

    # Merge into the video struct, nil values = use video default
    merged = Brando.Content.OverrideResolver.merge_overrides(video, override_attrs)

    # The figcaption, in `caption` (`video_file_options/1`): the block's title
    # is rich text, the record's own title plain text, escaped here. `title`
    # stays as it was, for what reads it as text (Markdown, templates).
    caption = rich_caption(override_attrs[:title]) || library_title_caption(video)

    %{merged | caption: caption, cover_image: cover_image(Map.get(override_data, :cover_image_id))}
  end

  # The cover an editor chose for a video ref; none once the image is deleted
  defp cover_image(nil), do: nil
  defp cover_image(image_id), do: Brando.Images.get_live_image(image_id)

  # A ref with no block data at all has nothing to override with. `|| %{}`
  # would not do: `Map.from_struct/1` has no clause for a plain map.
  defp ref_override_data(%{data: %{data: nil}}), do: %{}
  defp ref_override_data(%{data: %{data: data}}), do: Map.from_struct(data)

  defp fetch_video_assoc(video_id) do
    case Brando.Repo.get(Brando.Videos.Video, video_id) do
      nil -> nil
      video -> Brando.Repo.preload(video, [:thumbnail, :file])
    end
  end

  # A video the provider was still uploading or encoding when it was loaded.
  # The editor's blocks keep the struct they were opened or picked with, and
  # the provider's report refreshes only the card (`ProcessingWatch`), so a
  # render (the live preview's above all) reads it again by id: by now it may
  # be ready to play.
  defp with_provider?(%Brando.Videos.Video{status: status}), do: status in [:uploading, :processing]
  defp with_provider?(_video), do: false

  defp unless_with_provider(video), do: if(with_provider?(video), do: nil, else: video)

  # A ref's `*_id` is the source of truth for which asset the ref points at. The
  # preloaded association is only a cache of that id, and the two can disagree.
  #
  # Live preview materializes a root block by casting the op store's params —
  # which carry the freshly picked `*_id` — onto the block's *persisted* base
  # struct, whose association still holds the previously saved asset. Ecto never
  # refetches an association that is already loaded, so the preview rendered the
  # old asset after a swap and the removed one after a reset, and stayed wrong
  # until the entry was saved and reloaded from the database.
  #
  # Returning nil for a disagreeing (or absent) association sends the caller down
  # its refetch-by-id branch, which is the only branch that can be right.
  defp resolve_ref_assoc(assoc, id)

  # No id means the ref points at nothing — a stale association must not resurrect it.
  defp resolve_ref_assoc(_assoc, nil), do: nil
  defp resolve_ref_assoc(%Ecto.Association.NotLoaded{}, _id), do: nil
  defp resolve_ref_assoc(nil, _id), do: nil
  defp resolve_ref_assoc(%{id: id} = assoc, id), do: assoc
  defp resolve_ref_assoc(_stale_assoc, _id), do: nil

  # A ref's *_id may arrive as an integer or as a string (freshly picked, before the
  # changeset is cast). Coerce to an integer id, or nil if it isn't a usable id.
  defp normalize_ref_id(id) when is_integer(id), do: id

  defp normalize_ref_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp normalize_ref_id(_), do: nil

  defp resolve_gallery_assoc(%Ecto.Association.NotLoaded{}, gallery_id),
    do: fetch_gallery_assoc(gallery_id)

  defp resolve_gallery_assoc(nil, _gallery_id), do: nil

  # The same staleness guard the flat media refs get from `resolve_ref_assoc/2`:
  # a preloaded gallery that disagrees with `gallery_id` is a cache of the
  # previous pick, so refetch by the id instead of rendering it.
  defp resolve_gallery_assoc(%{id: id}, gallery_id) when not is_nil(gallery_id) and id != gallery_id,
    do: fetch_gallery_assoc(gallery_id)

  defp resolve_gallery_assoc(gallery, _gallery_id), do: gallery

  defp fetch_gallery_assoc(nil), do: nil

  defp fetch_gallery_assoc(gallery_id) do
    case Brando.Repo.get(Brando.Galleries.Gallery, gallery_id) do
      nil ->
        nil

      gallery ->
        Brando.Repo.preload(gallery, gallery_objects: [:image, video: [:thumbnail]])
    end
  end

  defp resolve_ref_file(ref) do
    file_id = normalize_ref_id(Map.get(ref, :file_id))

    case resolve_ref_assoc(Map.get(ref, :file), file_id) do
      nil -> if is_integer(file_id), do: Brando.Repo.get(Brando.Files.File, file_id)
      file -> file
    end
  end

  defp merge_file_data(data, file) do
    data
    |> Map.put(:file, file)
    |> Map.put(:title, data.title || (file && file.title))
    |> Map.put(:filename, file && file.filename)
    |> Map.put(:filesize, file && file.filesize)
    |> Map.put(:mime_type, file && file.mime_type)
  end

  defp apply_gallery_caption_overrides(gallery, override_data) do
    overrides_index =
      override_data
      |> Map.get(:gallery_object_overrides, [])
      |> GalleryObjectOverride.index()

    gallery_objects = gallery.gallery_objects || []

    # A gallery may hold one image or video more than once; each placement
    # takes its own override (`GalleryObjectOverride.placements/1`).
    placements =
      gallery_objects
      |> Enum.map(&gallery_object_media_key/1)
      |> GalleryObjectOverride.placements()

    updated_gallery_objects =
      gallery_objects
      |> Enum.zip(placements)
      |> Enum.map(fn {gallery_object, placement_key} ->
        apply_gallery_object_overrides(gallery_object, overrides_index, placement_key)
      end)

    %{gallery | gallery_objects: updated_gallery_objects}
  end

  defp gallery_object_media_key(gallery_object) do
    case gallery_object do
      %{image_id: id} when not is_nil(id) -> {:image, id}
      %{video_id: id} when not is_nil(id) -> {:video, id}
      %{image: %Brando.Images.Image{id: id}} -> {:image, id}
      %{video: %Brando.Videos.Video{id: id}} -> {:video, id}
      _ -> nil
    end
  end

  defp apply_gallery_object_overrides(gallery_object, overrides_index, placement_key) do
    image = get_loaded_assoc(gallery_object, :image)
    video = get_loaded_assoc(gallery_object, :video)
    object_override = gallery_object_override(overrides_index, image, video, placement_key)

    gallery_object =
      gallery_object
      |> maybe_put_loaded_assoc(:image, image)
      |> maybe_put_loaded_assoc(:video, video)

    cond do
      image && object_override ->
        %{gallery_object | image: apply_caption_overrides(image, object_override)}
        |> record_text_overrides(object_override, ~w(title credits alt)a)

      video && object_override ->
        updated_video =
          video
          |> apply_caption_overrides(object_override)
          |> apply_video_caption_override(object_override)
          |> apply_playback_overrides(object_override)

        %{gallery_object | video: updated_video}
        |> record_text_overrides(object_override, ~w(title credits caption)a)

      true ->
        gallery_object
    end
  end

  defp gallery_object_override(overrides_index, image, video, placement_key) do
    placement =
      case placement_key do
        {_type, _id, placement} -> placement
        nil -> nil
      end

    cond do
      image -> GalleryObjectOverride.lookup(overrides_index, :image, image.id, placement)
      video -> GalleryObjectOverride.lookup(overrides_index, :video, video.id, placement)
      true -> nil
    end
  end

  defp get_loaded_assoc(gallery_object, :image) do
    image = Map.get(gallery_object, :image)
    image_id = Map.get(gallery_object, :image_id)

    cond do
      match?(%Brando.Images.Image{}, image) && stale_gallery_image?(image, image_id) ->
        fetch_gallery_image(image_id, image)

      match?(%Brando.Images.Image{}, image) ->
        image

      match?(%Ecto.Association.NotLoaded{}, image) && not is_nil(image_id) ->
        fetch_gallery_image(image_id)

      true ->
        nil
    end
  end

  defp get_loaded_assoc(gallery_object, :video) do
    with %Ecto.Association.NotLoaded{} <- Map.get(gallery_object, :video),
         video_id when not is_nil(video_id) <- Map.get(gallery_object, :video_id),
         {:ok, video} <- Brando.Videos.get_video(video_id) do
      video
    else
      %Brando.Videos.Video{} = video -> video
      _ -> nil
    end
  end

  defp maybe_put_loaded_assoc(gallery_object, _assoc, nil), do: gallery_object

  defp maybe_put_loaded_assoc(gallery_object, assoc, loaded),
    do: Map.put(gallery_object, assoc, loaded)

  defp stale_gallery_image?(%Brando.Images.Image{id: loaded_id, sizes: sizes}, image_id) do
    id_mismatch? = not is_nil(image_id) and to_string(loaded_id) != to_string(image_id)
    empty_sizes? = is_map(sizes) and map_size(sizes) == 0
    id_mismatch? || empty_sizes?
  end

  defp fetch_gallery_image(image_id, fallback \\ nil)
  defp fetch_gallery_image(nil, fallback), do: fallback

  defp fetch_gallery_image(image_id, fallback) do
    case Brando.Images.get_image(image_id) do
      {:ok, image} -> image
      _ -> fallback
    end
  end

  defp apply_caption_overrides(media_object, %Changeset{} = override) do
    media_object
    |> maybe_apply_override(
      :title,
      Changeset.get_field(override, :title),
      Changeset.get_field(override, :use_default_title)
    )
    |> maybe_apply_override(
      :credits,
      Changeset.get_field(override, :credits),
      Changeset.get_field(override, :use_default_credits)
    )
    |> maybe_apply_override(
      :alt,
      Changeset.get_field(override, :alt),
      Changeset.get_field(override, :use_default_alt)
    )
  end

  defp apply_caption_overrides(media_object, override) do
    media_object
    |> maybe_apply_override(:title, override.title, override.use_default_title)
    |> maybe_apply_override(:credits, override.credits, override.use_default_credits)
    |> maybe_apply_override(:alt, override.alt, override.use_default_alt)
  end

  # A video's caption for this placement. Images have no `caption` field: an
  # image's caption is its title.
  defp apply_video_caption_override(video, %Changeset{} = override) do
    maybe_apply_override(
      video,
      :caption,
      Changeset.get_field(override, :caption),
      Changeset.get_field(override, :use_default_caption)
    )
  end

  defp apply_video_caption_override(video, override) do
    maybe_apply_override(video, :caption, Map.get(override, :caption), Map.get(override, :use_default_caption, true))
  end

  # The texts the override replaced are also put in the object's `config`, the
  # way a gallery field stores its own overrides, so the gallery renderer can
  # tell a placement's caption (rich text) from the record's title (plain).
  # In memory only; nothing here is saved.
  defp record_text_overrides(gallery_object, override, fields) do
    overridden =
      for field <- fields,
          {value, use_default} = override_text(override, field),
          override_applies?(value, use_default),
          into: %{},
          do: {to_string(field), value}

    if overridden == %{} do
      gallery_object
    else
      config = Map.get(gallery_object, :config) || %{}
      Map.put(gallery_object, :config, Map.merge(config, overridden))
    end
  end

  defp override_text(%Changeset{} = override, field),
    do: {Changeset.get_field(override, field), Changeset.get_field(override, :"use_default_#{field}")}

  defp override_text(override, field),
    do: {Map.get(override, field), Map.get(override, :"use_default_#{field}", true)}

  defp override_applies?(value, use_default), do: use_default != true and is_binary(value)

  defp maybe_apply_override(media_object, field, value, use_default) do
    cond do
      # Legacy: explicit use_default flag
      use_default == true ->
        media_object

      # New convention: nil use_default + nil value = use default
      is_nil(use_default) and is_nil(value) ->
        media_object

      # Explicit override
      is_binary(value) ->
        Map.put(media_object, field, value)

      # Boolean override (for video playback fields)
      is_boolean(value) ->
        Map.put(media_object, field, value)

      # Fallback
      true ->
        media_object
    end
  end

  defp apply_playback_overrides(video, %Changeset{} = override) do
    ~w(autoplay loop muted controls preload)a
    |> Enum.reduce(video, fn field, acc ->
      value = Changeset.get_field(override, field)
      use_default = Changeset.get_field(override, :"use_default_#{field}")
      maybe_apply_override(acc, field, value, use_default)
    end)
    |> apply_quality_override(Changeset.get_field(override, :quality))
  end

  defp apply_playback_overrides(video, override) do
    ~w(autoplay loop muted controls preload)a
    |> Enum.reduce(video, fn field, acc ->
      value = Map.get(override, field)
      use_default = Map.get(override, :"use_default_#{field}")
      maybe_apply_override(acc, field, value, use_default)
    end)
    |> apply_quality_override(Map.get(override, :quality))
  end

  # The quality has no `use_default_quality` flag: nil inherits the video's.
  # `Map.put/3`: a revision's video from before the field has no such key.
  defp apply_quality_override(video, nil), do: video
  defp apply_quality_override(video, quality), do: Map.put(video, :quality, quality)

  # A row stored with a uid of another shape renders without markers: the uid
  # would otherwise become part of the page.
  def maybe_annotate(code, uid, %{annotate_blocks: true}) do
    if Block.valid_uid?(uid),
      do: ["<!-- [+:B<", uid, ">] -->\n  ", code, "\n<!-- [-:B<", uid, ">] -->\n"],
      else: code
  end

  def maybe_annotate(code, _, _), do: code

  def annotate_children(code, uid) do
    if Block.valid_uid?(uid),
      do: ["<!-- [+:C<", uid, ">] -->\n  ", code, "\n<!-- [-:C<", uid, ">] -->\n"],
      else: code
  end

  defp maybe_annotate_children(code, uid, %{annotate_blocks: true}), do: annotate_children(code, uid)
  defp maybe_annotate_children(code, _uid, _opts), do: code
end

defmodule Brando.Villain do
  @moduledoc """
  Block rendering engine.

  Parses block structures into HTML using Liquex templates.
  All block data management (queries, orchestration, sync, duplication)
  lives in `Brando.Content.Blocks`.
  """
  use Brando.Tracing.Decorator

  alias Brando.Blueprint.URL
  alias Brando.FrontendEdit
  alias Brando.Images
  alias Brando.Media.URL, as: MediaURL
  alias Brando.Pages.FragmentQuery
  alias Brando.RuntimeConfig
  alias Brando.Tracing
  alias Brando.Villain.ContextCache
  alias Brando.Villain.Parser
  alias Brando.Villain.RenderFailure
  alias Brando.Villain.RenderFailures
  alias Brando.Villain.RenderScope
  alias Brando.Villain.RenderSourceQuery
  alias Brando.Villain.TemplateView
  alias Liquex.Context

  @brando_env Application.compile_env(:brando, :env)
  @module_preloads [
    :vars,
    refs: [
      :image,
      :file,
      video: [:thumbnail, :file],
      gallery: [gallery_objects: [:image, video: [:thumbnail, :file]]]
    ]
  ]

  # The lists renders read are cached without expiry, except in test and e2e
  # runs; `config :brando, :villain_query_cache` overrides it, for a test that
  # needs them cached.
  @query_cache_default @brando_env not in [:e2e, :test]
  @block_module Module.concat(["Brando", "Content", "Block"])

  # Data no template wrote: what Liquid reads of it prints as text
  # (`Brando.Villain.TemplateView`).
  @view_keys ~w(entry identity configs navigation request url)

  @modules_override {__MODULE__, :modules}

  @doc """
  Parse blocks

  Delegates to the parser module configured in the otp_app's brando.exs.
  Renders to HTML.

  A block template that fails prints its error in the page (a parse error
  as `!!! Error parsing liquex template !!!`), or raises: what the live
  preview and the editor show. A render that is stored uses
  `parse_checked/3`, which returns the failures instead.

  `modules:` renders with these module definitions instead of the stored
  ones (`with_modules/2` sets them for a whole render).
  """
  def parse(entry_blocks_list, entry \\ nil, opts \\ [])

  def parse(empty, _, opts) when empty in [[], "", nil] do
    check_opts!(opts)
    ""
  end

  @decorate span("brando.villain.parse", schema: [:entry, :__struct__], entry_id: [:entry, :id])
  def parse(entry_blocks_list, entry, opts) do
    check_opts!(opts)
    annotate? = opts[:annotate_blocks] == true

    Tracing.set_attributes(%{
      "brando.block_count": if(is_list(entry_blocks_list), do: length(entry_blocks_list)),
      "brando.annotate_blocks": annotate?,
      "brando.footnotes": opts[:footnotes] != false
    })

    render_scope(annotate?, fn -> do_parse(entry_blocks_list, entry, opts) end)
  end

  @doc """
  Renders as `parse/3` does, and returns `{:ok, html}` when every block
  template rendered, or `{:error, failures}`, a
  `Brando.Villain.RenderFailure` for each block whose template failed to
  parse or raised. Stores nothing, and logs nothing.

  What a stored render uses (`Brando.Content.Blocks.render_fields/3`):
  output with an error in it is never stored.
  """
  @spec parse_checked(term, map | nil, keyword) :: {:ok, String.t()} | {:error, [RenderFailure.t()]}
  def parse_checked(entry_blocks_list, entry \\ nil, opts \\ []) do
    case RenderFailures.collect(fn -> parse(entry_blocks_list, entry, opts) end) do
      {html, []} -> {:ok, html}
      # A block searched for a failure in the last pass renders again
      {_html, failures} -> {:error, Enum.uniq(failures)}
    end
  end

  defp do_parse(entry_blocks_list, entry, opts) do
    start = System.monotonic_time()
    opts_map = Enum.into(opts, %{})
    parser = RuntimeConfig.get(Brando.Villain)[:parser]

    modules = render_modules(opts_map)
    {:ok, containers} = RenderSourceQuery.list_containers(cached(%{preload: [:palette]}))
    {:ok, palettes} = RenderSourceQuery.list_palettes(cached(%{}))
    {:ok, fragments} = FragmentQuery.list_for_rendering(cached(%{}))

    entry = maybe_put_timestamps(entry)

    context =
      entry
      |> Brando.Villain.get_base_context()
      |> add_request_to_context(opts_map)
      |> add_url_to_context(entry)

    opts_map =
      opts_map
      |> Map.put(:context, context)
      |> Map.put(:parser_module, parser)
      |> Map.put(:modules, modules)
      |> Map.put(:containers, containers)
      |> Map.put(:palettes, palettes)
      |> Map.put(:fragments, fragments)

    chunks =
      entry_blocks_list
      |> Enum.reduce([], fn
        nil, acc ->
          acc

        %{block: %{marked_as_deleted: true}}, acc ->
          acc

        %{block: block}, acc ->
          [{block, parser |> parse_node(block, opts_map) |> Brando.Villain.InertLiquid.close_end()} | acc]
      end)
      |> Enum.reverse()

    output = final_pass(chunks, context, opts_map)

    output =
      if opts_map[:footnotes] == false do
        output
      else
        output
        |> Brando.Villain.Footnotes.render(scope: opts_map[:footnote_scope] || "article")
        |> Brando.Villain.Footnotes.to_html()
      end

    :telemetry.execute([:brando, :villain, :parse_and_render], %{
      duration: System.monotonic_time() - start
    })

    output
  end

  def render_block(block, entry, opts \\ [])

  def render_block(%{active: false}, _entry, opts) do
    check_opts!(opts)
    ""
  end

  def render_block(%{marked_as_deleted: true}, _entry, opts) do
    check_opts!(opts)
    ""
  end

  def render_block(%{__struct__: block_module} = block, entry, opts) when block_module == @block_module do
    check_opts!(opts)
    annotate? = opts[:annotate_blocks] == true
    standalone? = not RenderScope.active?()
    render_scope(annotate?, fn -> do_render_block(block, entry, opts, standalone?) end)
  end

  def render_block(%{block: block} = _entry_block, entry, opts) do
    render_block(block, entry, opts)
  end

  # One render, with what nested renders share
  defp render_scope(annotate?, fun) do
    RenderScope.run(fn -> TemplateView.rich_text_scope(fn -> FrontendEdit.annotation_scope(annotate?, fun) end) end)
  end

  # An option Brando no longer reads fails loudly rather than being ignored
  defp check_opts!(opts) do
    if Enum.any?(opts, &match?({:format_html, _}, &1)) do
      raise ArgumentError, """
      the :format_html option of Brando.Villain.parse/3 and render_block/3 was removed in 0.55: \
      the HEEx formatter it ran could turn an editor's text into Liquid, and raised on a lone `{`. \
      Remove the option from the call.\
      """
    end
  end

  defp do_render_block(block, entry, opts, standalone?) do
    opts_map = Enum.into(opts, %{})
    parser = RuntimeConfig.get(Brando.Villain)[:parser]

    entry = maybe_put_timestamps(entry)

    context =
      entry
      |> Brando.Villain.get_base_context()
      |> add_request_to_context(opts_map)
      |> add_url_to_context(entry)

    opts_map =
      opts_map
      |> Map.put(:context, context)
      |> Map.put(:parser_module, parser)
      |> put_render_sources(block, standalone?)

    RenderFailures.with_block(block, opts_map, fn ->
      parser
      |> parse_node(block, opts_map)
      |> parse_and_render(context)
    end)
  end

  # The Liquid left in the blocks' joined output (a container's template). A
  # failure there belongs to no one block: a render that collects failures
  # looks for the blocks whose own output fails, and names them.
  defp final_pass(chunks, context, opts_map) do
    html = Enum.map(chunks, &elem(&1, 1))

    if RenderFailures.collecting?() do
      {output, failures} = RenderFailures.collect(fn -> parse_and_render(html, context) end, merge: false)
      if failures != [], do: RenderFailures.add(trace(failures, chunks, context, opts_map))
      output
    else
      parse_and_render(html, context)
    end
  end

  defp trace(failures, chunks, context, opts_map) do
    case Enum.flat_map(chunks, &failures_of(&1, context, opts_map)) do
      [] -> failures
      traced -> traced
    end
  end

  # A root whose output fails is searched: its own template with its children
  # left out, then each child rendered alone, down to the innermost blocks
  # that fail. Each failing template is named, not only the first.
  defp failures_of({block, html}, context, opts_map) do
    case probe(block, opts_map, fn -> parse_and_render(html, context) end) do
      [] ->
        []

      failures ->
        case descend(block, context, opts_map) do
          [] -> failures
          found -> found
        end
    end
  end

  defp descend(block, context, opts_map) do
    own = probe_alone(block, context, Map.put(opts_map, :skip_children, true))

    own ++ Enum.flat_map(children(block), &failing_child(&1, context, opts_map))
  end

  defp failing_child(child, context, opts_map) do
    case probe_alone(child, context, opts_map) do
      [] -> []
      failures -> with [] <- descend(child, context, opts_map), do: failures
    end
  end

  defp probe_alone(block, context, opts_map) do
    probe(block, opts_map, fn ->
      opts_map.parser_module |> parse_node(block, opts_map) |> parse_and_render(context)
    end)
  end

  defp probe(block, opts_map, fun) do
    {_output, failures} = RenderFailures.collect(fn -> RenderFailures.with_block(block, opts_map, fun) end, merge: false)
    failures
  end

  defp children(%{children: children}) when is_list(children),
    do: Enum.reject(children, &(Map.get(&1, :active) == false or Map.get(&1, :marked_as_deleted) == true))

  defp children(_block), do: []

  @doc """
  Runs `fun` with `modules`, a list of module definitions as
  `Brando.Villain.RenderSourceQuery.list_modules/1` returns them (refs and
  vars preloaded), in place of the stored ones for every render in this
  process: a dry run of definitions that aren't saved, such as a release's
  (`Brando.Content.Definitions.Release.Verify`). A render's own `modules:`
  option comes first.
  """
  @spec with_modules([struct()], (-> result)) :: result when result: term
  def with_modules(modules, fun) when is_list(modules) and is_function(fun, 0) do
    previous = Process.get(@modules_override)
    Process.put(@modules_override, modules)

    try do
      fun.()
    after
      if previous, do: Process.put(@modules_override, previous), else: Process.delete(@modules_override)
    end
  end

  @doc "The module definitions renders read, with the refs and vars they render."
  @spec render_modules(map() | keyword()) :: [struct()]
  def render_modules(opts \\ %{}), do: render_modules(opts, nil)

  defp render_modules(opts, module_id) do
    case opts[:modules] || Process.get(@modules_override) do
      modules when is_list(modules) ->
        modules

      nil ->
        query = cached(%{preload: @module_preloads})
        module = if module_id && query[:cache], do: RenderSourceQuery.get_module(module_id, query)

        if simple_template?(module) do
          [module]
        else
          {:ok, modules} = RenderSourceQuery.list_modules(query)
          modules
        end
    end
  end

  # HEEx, datasources, Liquid tags and filters can call site code that renders
  # another block. Fetch the shared library before any such callback runs.
  defp simple_template?(%{type: :liquid, datasource: false, code: code}) when is_binary(code) do
    not String.contains?(code, ["{%", "|"]) and
      RuntimeConfig.get(Brando.Villain)[:liquex_parser] in [nil, Brando.Villain.LiquexParser]
  end

  defp simple_template?(_module), do: false

  @doc "The preloads a module needs to render: its vars, and its refs' media."
  def module_preloads, do: @module_preloads

  defp cached(opts) do
    if RuntimeConfig.get_or(:villain_query_cache, @query_cache_default),
      do: Map.put(opts, :cache, {:ttl, :infinite}),
      else: opts
  end

  # Cachex gets deep-copy each cached list (modules with full var/ref preloads,
  # fragments with rendered HTML) into the calling process — only copy the
  # lists this block type's parser callbacks actually read. The parser only
  # consumes: modules for module rendering (incl. multi children), containers +
  # palettes for container blocks, fragments for fragment blocks. The
  # `{% fragment %}` liquid tag fetches its own fragment and does not use opts.
  defp put_render_sources(opts_map, %{type: type} = block, standalone?) when type in [:module, :module_entry] do
    module_id = if standalone?, do: leaf_module_id(block, opts_map.parser_module)
    modules = render_modules(opts_map, module_id)

    Map.merge(opts_map, %{modules: modules, containers: [], palettes: [], fragments: []})
  end

  defp put_render_sources(opts_map, %{type: :fragment}, _) do
    {:ok, fragments} = FragmentQuery.list_for_rendering(cached(%{}))

    Map.merge(opts_map, %{modules: [], containers: [], palettes: [], fragments: fragments})
  end

  defp put_render_sources(opts_map, _block, _) do
    modules = render_modules(opts_map)
    {:ok, containers} = RenderSourceQuery.list_containers(cached(%{preload: [:palette]}))
    {:ok, palettes} = RenderSourceQuery.list_palettes(cached(%{}))
    {:ok, fragments} = FragmentQuery.list_for_rendering(cached(%{}))

    Map.merge(opts_map, %{
      modules: modules,
      containers: containers,
      palettes: palettes,
      fragments: fragments
    })
  end

  # A ref callback can start a nested render, and even skip_children: true
  # can render footnotes. Tenant libraries resolve by origin as well as id.
  defp leaf_module_id(%{type: :module, multi: false, module_origin: :local, module_id: id} = block, parser)
       when is_integer(id) and block.children == [] and block.refs == [] do
    if not Brando.Tenant.enabled?() and Parser.default_module_callback?(parser), do: id
  end

  defp leaf_module_id(_block, _parser), do: nil

  defp add_request_to_context(ctx, %{conn: conn}) do
    request = %{
      params: conn.path_params,
      url: conn.request_path
    }

    add_to_context(ctx, "request", request)
  end

  defp add_request_to_context(ctx, _), do: ctx

  defp add_url_to_context(ctx, entry) do
    add_to_context(ctx, "url", URL.resolve(entry))
  end

  defp parse_node(_parser, %{type: :slot} = block, opts_map),
    do: RenderFailures.with_block(block, opts_map, fn -> Parser.render_block_slot(block, opts_map) end)

  defp parse_node(parser, block, opts_map) do
    RenderFailures.with_block(block, opts_map, fn -> do_parse_node(parser, block, opts_map) end)
  end

  defp do_parse_node(parser, block, opts_map) do
    type_atom = if block.type == :module_entry, do: :module, else: block.type

    if not is_atom(type_atom) or is_nil(type_atom) do
      raise """
      Expected type to be an atom, got: #{inspect(type_atom)}

      Data node: #{inspect(block, pretty: true)}
      """
    end

    apply(parser, type_atom, [block, opts_map])
  end

  def get_base_context do
    locale = Gettext.get_locale(RuntimeConfig.web_module(Gettext))

    do_get_base_context(locale)
    |> add_to_context("language", locale)
    |> add_to_context("locale", locale)
  end

  def get_base_context(%{language: entry_language} = entry) do
    language = (entry_language in [nil, ""] && Brando.Languages.default_language()) || entry_language

    do_get_base_context(to_string(language))
    |> add_to_context("language", to_string(language))
    |> add_to_context("locale", to_string(language))
    |> add_to_context("entry", entry)
  end

  def get_base_context(entry) do
    locale = Brando.Languages.default_language()

    do_get_base_context(locale)
    |> add_to_context("language", locale)
    |> add_to_context("locale", locale)
    |> add_to_context("entry", entry)
  end

  defp do_get_base_context(language) do
    identity = ContextCache.identity(language)
    globals = ContextCache.globals(language)
    navigation = ContextCache.navigation()

    %{}
    |> create_context()
    |> add_to_context("identity", identity)
    |> add_to_context("configs", Map.get(identity, :configs) || %{})
    |> add_to_context("links", identity)
    |> add_to_context("globals", globals)
    |> add_to_context("navigation", navigation)
  end

  @doc """
  The base context for a template that makes no HTML, such as an entry's URL or
  its identifier: entry data as it is, not as text for a page.
  """
  def plain_context(entry) do
    context = entry |> get_base_context() |> Brando.Villain.Markdown.put_template_flag(true)

    Enum.reduce(@view_keys, context, fn key, acc ->
      Context.assign(acc, key, raw_context(acc, key))
    end)
  end

  def create_context(vars) do
    Context.new(
      vars,
      filter_module: RuntimeConfig.web_module(Villain.Filters)
    )
  end

  # An identity link's name and address are what an editor typed: escaped,
  # as a string var is, and an address with a script or unknown scheme empty.
  # HEEx escapes what it prints, so it reads them unescaped (`raw_context/2`),
  # with the address checked all the same.
  def add_to_context(context, "links" = key, %{links: links}) do
    raw =
      Map.new(links, fn link ->
        {String.downcase(link.name), %{link | url: Parser.safe_url(link.url) || ""}}
      end)

    escaped =
      Map.new(raw, fn {name, link} ->
        {name, %{link | name: Parser.escape_var_value(link.name), url: Parser.escape_var_value(link.url)}}
      end)

    context |> Context.assign(key, escaped) |> put_raw(key, raw)
  end

  def add_to_context(context, "links" = key, _) do
    Context.assign(context, key, %{})
  end

  # A global prints as its value, as a var does in a Liquid module: rich text
  # sanitized, any other text escaped. HEEx, which escapes what it prints,
  # reads them unescaped (`raw_context/2`), and a link global as its var.
  def add_to_context(context, "globals" = key, global_sets) do
    context
    |> Context.assign(key, TemplateView.wrap(globals(global_sets, true), :processed))
    |> put_raw(key, globals(global_sets, false))
  end

  def add_to_context(context, key, value) when key in @view_keys do
    context |> Context.assign(key, TemplateView.wrap(value)) |> put_raw(key, value)
  end

  def add_to_context(context, key, value) do
    Context.assign(context, key, value)
  end

  @doc """
  The value of `key` in `context` for a template that escapes what it
  prints (HEEx): `globals`, `links` and entry data unescaped, as Liquid does
  not get them, anything else as it is in the context.
  """
  def raw_context(%Context{private: private} = context, key) do
    case Map.fetch(private, {:brando_raw, key}) do
      {:ok, value} -> value
      :error -> Context.get(context, key)
    end
  end

  # In the context's private data, where no template can read or set it
  defp put_raw(%Context{private: private} = context, key, value),
    do: %{context | private: Map.put(private, {:brando_raw, key}, value)}

  defp globals(global_sets, escape?) do
    Map.new(global_sets, fn {set_key, set} -> {set_key, Map.new(set, &global_value(&1, escape?))} end)
  end

  defp global_value({key, global}, escape?), do: {key, global_value(global, escape?)}

  defp global_value(%{type: type, value: value}, true) when type in [:rich_text, :html],
    do:
      value
      |> Brando.RichText.render_html()
      |> Brando.Villain.InertLiquid.encode_all()
      |> TemplateView.read_as_rich_text()

  defp global_value(%{type: type, value: value}, _escape?) when type in [:rich_text, :html],
    do: Brando.RichText.render_html(value)

  defp global_value(%{value: value}, true) when is_binary(value), do: Parser.escape_var_value(value)

  # HEEx gets a link global whole, so `<.entry_link var={...} />` has its text
  # and target, and printing it gives its URL (`Phoenix.HTML.Safe` for `Var`).
  # One with no address to go to is nil, as its empty value was, so `:if` and
  # `||` on it still skip it.
  defp global_value(%Brando.Content.Var{type: :link} = var, false),
    do: if(Brando.Villain.Filters.link_url(var), do: var)

  defp global_value(%{value: value}, _escape?), do: value

  @decorate span("brando.villain.liquid")
  def parse_and_render(html, context) do
    html_string =
      html
      |> ensure_string()
      |> strip_identifier_data_attributes()
      |> Brando.Villain.InertLiquid.keep_space_after_brace()

    liquid? = String.contains?(html_string, ["{{", "{%"])
    Tracing.set_attributes(%{"brando.html_bytes": byte_size(html_string), "brando.liquid": liquid?})

    # A container's template and a HEEx module's own Liquid run in this final
    # pass; what editors write reaches it inert. Ordinary rendered HTML needs
    # only the identifier cleanup, without allocating another parsed document.
    rendered =
      if liquid? do
        liquex_parser = RuntimeConfig.get(Brando.Villain)[:liquex_parser] || Brando.Villain.LiquexParser

        case liquex_parse(html_string, liquex_parser) do
          {:ok, parsed_doc} -> render_parsed_doc(parsed_doc, context)
          error -> parse_error(html, error)
        end
      else
        html_string
      end

    # Editors' note marks (`Brando.Notes`) belong to the admin only: they
    # never reach the site, the live preview or a shared preview.
    Brando.Notes.strip_marks(rendered)
  end

  @liquex_parse_cache :brando_liquex_parse_cache

  @doc false
  def init_parse_cache do
    :ets.new(@liquex_parse_cache, [:named_table, :public, :set, read_concurrency: true])
    :ok
  end

  @doc """
  Like `parse_and_render/2`, but caches the parsed Liquex document in ETS.

  Only for templates that are constant per code version (module/container
  code) — the cache is keyed by a hash of the template string and is never
  evicted, so passing per-render varying strings would grow it unboundedly.
  """
  def parse_and_render_cached(template, context) do
    liquex_parser = RuntimeConfig.get(Brando.Villain)[:liquex_parser] || Brando.Villain.LiquexParser

    html_string =
      template
      |> ensure_string()
      |> strip_identifier_data_attributes()
      |> Brando.Villain.InertLiquid.keep_space_after_brace()

    key = :erlang.phash2({html_string, liquex_parser})

    case fetch_cached_doc(key) do
      {:ok, parsed_doc} ->
        render_parsed_doc(parsed_doc, context)

      :miss ->
        parsed =
          Tracing.span("brando.villain.liquid_parse", %{"brando.html_bytes": byte_size(html_string)}, fn ->
            liquex_parse(html_string, liquex_parser)
          end)

        case parsed do
          {:ok, parsed_doc} ->
            put_cached_doc(key, parsed_doc)
            render_parsed_doc(parsed_doc, context)

          error ->
            parse_error(template, error)
        end
    end
  end

  defp render_parsed_doc(parsed_doc, context) do
    {result, _} = liquex_render(parsed_doc, context)
    Enum.join(result)
  end

  defp parse_error(html, {:error, reason, line}) do
    if RenderFailures.collecting?(),
      do: RenderFailures.record(:parse, to_string(reason), line),
      else: log_parse_error(html, reason, line)

    "!!! Error parsing liquex template !!!"
  end

  defp log_parse_error(html, reason, line) do
    require Logger

    Logger.error("""

    >>> Error parsing liquex template <<<

    #{inspect(html, pretty: true)}

    --> #{reason} (line #{line})

    """)
  end

  # the table is created at application start; fall back to uncached parsing
  # if it is unavailable (e.g. library used without the Brando supervisor)
  defp fetch_cached_doc(key) do
    case :ets.lookup(@liquex_parse_cache, key) do
      [{^key, parsed_doc}] -> {:ok, parsed_doc}
      [] -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp put_cached_doc(key, parsed_doc) do
    :ets.insert(@liquex_parse_cache, {key, parsed_doc})
  rescue
    ArgumentError -> false
  end

  defp ensure_string(html) when is_binary(html), do: html
  defp ensure_string(html) when is_list(html), do: IO.iodata_to_binary(html)

  @doc """
  Update the `href` of all links with `data-identifier-id="ID"` in HTML.

  Used when an identifier's URL changes to update stored HTML
  in block refs and rich text fields.
  """
  def update_identifier_url_in_html(html, identifier_id, new_url)
      when is_binary(html) and is_integer(identifier_id) do
    Brando.RichText.update_identifier_url(html, identifier_id, new_url)
  end

  @doc """
  Strip editor-only `data-identifier-id` attributes from rendered output.
  """
  def strip_identifier_data_attributes(html) when is_binary(html) do
    # Never right after a brace, where it is no attribute: taking it away would
    # make a Liquid delimiter of what a value holds.
    String.replace(html, ~r/(?<!\{) data-identifier-id="\d+"/, "")
  end

  def strip_identifier_data_attributes(html), do: html

  defp liquex_parse(html, liquex_parser) do
    Brando.Villain.EmptyKeywords.parse(html, liquex_parser)
  end

  # A render that collects failures records what the template raised, and
  # carries on to find the other blocks that fail; its output is not used.
  # Any other render raises it.
  defp liquex_render(parsed_doc, context) do
    TemplateView.rich_text_scope(fn ->
      Liquex.Render.render!([], parsed_doc, Brando.Villain.Tags.Output.reset(context))
    end)
  rescue
    error ->
      if RenderFailures.collecting?() and not RenderFailures.transient?(error) do
        RenderFailures.record(:render, Exception.message(error))
        {["<!-- Liquex template error -->"], context}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp maybe_put_timestamps(%{inserted_at: nil} = entry) do
    datetime = DateTime.from_unix!(System.os_time(:second), :second)
    %{entry | updated_at: datetime, inserted_at: datetime}
  end

  defp maybe_put_timestamps(entry), do: entry

  @doc """
  Maps images for a Liquid template, with sizes as URLs and title, credits
  and alt as text in `language` (the default language when `nil`).
  """
  def map_images(images, language \\ nil) do
    Enum.map(images, fn image ->
      sizes = Map.new(image.sizes, fn {key, _} -> {key, Images.URL.url(image, key, prefix: MediaURL.base())} end)

      %{
        src: Images.URL.url(image, :original, prefix: MediaURL.base()),
        thumb: Map.fetch!(sizes, "thumb"),
        sizes: sizes,
        dominant_color: image.dominant_color,
        formats: image.formats,
        alt: Images.text(image, :alt, language),
        title: Images.text(image, :title, language),
        credits: Images.text(image, :credits, language),
        inserted_at: image.inserted_at,
        width: image.width,
        height: image.height
      }
    end)
  end
end

defmodule Brando.Villain.TemplateAdapter.Liquex do
  @moduledoc """
  Liquex (Liquid) template adapter for Villain modules and containers.

  Extracts the Liquex-specific rendering logic from `Brando.Villain.Parser`,
  building a `Liquex.Context` and delegating to `Brando.Villain.parse_and_render/2`.
  """

  @behaviour Brando.Villain.TemplateAdapter

  alias Brando.Villain
  alias Brando.Villain.InertLiquid
  alias Brando.Villain.TemplateAdapter
  alias Brando.Villain.TemplateView
  alias Brando.Villain.Translation
  alias Liquex.Context

  @impl true
  def render_module(module, block, processed_vars, processed_refs, opts) do
    base_context = opts.context

    context =
      base_context
      |> module_context(module, processed_vars)
      |> add_refs_to_context(processed_refs)
      |> add_admin_to_context(opts)
      |> add_parser_to_context(opts)
      |> add_module_id_to_context(block.module_id)
      |> add_datasource_entries_to_context(module, block)
      |> add_block_to_context(module, block)

    module.code
    |> Villain.parse_and_render_cached(context)
  end

  @impl true
  def render_multi_module(module, block, base_vars, base_refs, children, content, opts) do
    base_context = opts.context

    context =
      base_context
      |> module_context(module, base_vars)
      |> add_refs_to_context(base_refs)
      |> add_admin_to_context(opts)
      |> add_parser_to_context(opts)
      |> add_module_id_to_context(block.module_id)
      |> add_block_to_context(module, block)
      |> Context.assign("entries", TemplateView.wrap_children(children, base_context))
      |> Context.assign("content", content)

    module.code
    |> Villain.parse_and_render_cached(context)
  end

  @impl true
  def render_child_module(child_module, child_block, vars, refs, forloop, parent_module_id, opts) do
    base_context = opts.context

    context =
      base_context
      |> module_context(child_module, vars)
      |> add_refs_to_context(refs)
      |> add_admin_to_context(opts)
      |> add_parser_to_context(opts)
      |> add_module_id_to_context(parent_module_id)
      |> add_block_to_context(child_module, child_block)
      |> Context.assign("forloop", forloop)

    Villain.parse_and_render_cached(child_module.code, context)
  end

  @impl true
  def render_container(container, children_html, _block, _opts) do
    # A `{` right before it would join what the children print first
    container.code
    |> String.replace(~r/\{?\{\{ content \}\}/, fn
      "{{{ content }}" -> "{" <> InertLiquid.close_delimiter(children_html)
      _content -> children_html
    end)
    |> Brando.Villain.Parser.replace_fragments()
  end

  # -- Context helpers --

  @doc "Local data the inline editor can read without rendering slots or running a datasource."
  def preview_context(base, module, block) do
    base
    |> module_context(module, Brando.Villain.Parser.process_vars(block.vars, escape: true))
    |> add_refs_to_context(Brando.Villain.Parser.process_refs(block.refs))
    |> add_block_to_context(module, block)
  end

  defp module_context(base, module, vars) do
    base |> add_vars_to_context(vars) |> Translation.assign(module, base)
  end

  # A var's text is processed already (`Brando.Villain.Parser.process_vars/2`);
  # what a media or link var holds is read as any other record.
  defp add_vars_to_context(context, vars) do
    Enum.reduce(vars, context, fn
      {k, v}, acc when is_binary(v) -> Context.assign(acc, k, v)
      {k, v}, acc -> Context.assign(acc, k, TemplateView.wrap_for(v, context))
    end)
  end

  defp add_refs_to_context(context, refs),
    do: Context.assign(context, :refs, TemplateView.wrap(refs, :names))

  defp add_admin_to_context(context, opts) do
    if Map.get(opts, :brando_render_for_admin) do
      Context.assign(context, :brando_render_for_admin, true)
    else
      context
    end
  end

  defp add_parser_to_context(context, opts),
    do: Context.assign(context, :brando_parser_module, opts[:parser_module] || Brando.Villain.Parser)

  defp add_module_id_to_context(context, module_id),
    do: Context.assign(context, :brando_module_id, module_id)

  defp add_block_to_context(context, module, block) do
    # A module's Markdown template prints no HTML: its rows' text as typed
    escape? = not Brando.Villain.Markdown.template_context?(context)
    simple_block = TemplateAdapter.simple_block(module, block, escape: escape?)

    # Processed already; through a view for what its rows' records hold
    Context.assign(context, :block, TemplateView.wrap(simple_block, :processed))
  end

  defp add_datasource_entries_to_context(
         context,
         %{
           datasource: true,
           datasource_type: :list,
           datasource_module: module,
           datasource_query: query
         } = definition,
         %{vars: vars}
       ) do
    language = Context.get(context, "language")
    request = Villain.raw_context(context, "request")

    mapped_vars =
      vars
      |> map_vars()
      |> Map.merge(%{"request" => request})

    {:ok, entries} = Brando.Datasource.list_results(module, query, mapped_vars, language, :list)

    entries = TemplateAdapter.datasource_entries(definition, entries)
    Context.assign(context, :entries, TemplateView.wrap_for(entries, context))
  end

  defp add_datasource_entries_to_context(
         context,
         %{
           datasource: true,
           datasource_type: :selection,
           datasource_module: module,
           datasource_query: query
         } = definition,
         block
       ) do
    identifier_ids = Enum.map(block.block_identifiers, & &1.identifier_id)
    {:ok, entries} = Brando.Datasource.get_selection(module, query, identifier_ids)
    entries_with_meta = Brando.Villain.Parser.add_meta_to_entries(entries, block)
    entries = TemplateAdapter.datasource_entries(definition, entries)

    context
    |> Context.assign(:entries, TemplateView.wrap_for(entries, context))
    |> Context.assign(:entries_with_meta, TemplateView.wrap_for(entries_with_meta || [], context))
  end

  # The one entry chosen for a `:single` block, as `entries`.
  defp add_datasource_entries_to_context(context, %{datasource: true, datasource_type: :single} = module, block) do
    entries = TemplateAdapter.single_entries(module, block)
    Context.assign(context, :entries, TemplateView.wrap_for(entries, context))
  end

  defp add_datasource_entries_to_context(context, _, _),
    do: Context.assign(context, :entries, [])

  defp map_vars(nil), do: %{}
  defp map_vars(%Ecto.Association.NotLoaded{}), do: %{}

  defp map_vars(vars) do
    Map.new(vars, fn var -> {var.key, var.value} end)
  end
end

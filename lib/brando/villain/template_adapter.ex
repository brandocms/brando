defmodule Brando.Villain.TemplateAdapter do
  @moduledoc """
  Behaviour for template adapters used by the Villain parser.

  Template adapters handle the rendering of module and container code
  for different template engines (Liquex, HEEx).
  """

  @type module_def :: map()
  @type container_def :: map()
  @type block :: map()
  @type opts :: map()
  @type vars :: map()
  @type refs :: map()
  @type children :: list()

  @doc """
  Render a single module block.

  Receives the module definition, block data, processed vars and refs, and parser opts.
  Returns rendered HTML string.
  """
  @callback render_module(module_def, block, vars, refs, opts) :: String.t()

  @doc """
  Render a multi module block (parent with children).

  Receives the module definition, block data, processed vars and refs,
  children entries, rendered children HTML content, and parser opts.
  Returns rendered HTML string.
  """
  @callback render_multi_module(module_def, block, vars, refs, children, String.t(), opts) :: String.t()

  @doc """
  Render a single child block within a multi module.

  Receives the child module definition, child block, processed vars and refs,
  forloop data, parent module id, and parser opts.
  Returns rendered HTML string.
  """
  @callback render_child_module(module_def, block, vars, refs, map(), integer(), opts) :: String.t()

  @doc """
  Render a container block.

  Receives the container definition, rendered children HTML, block data, and parser opts.
  Returns rendered HTML string.
  """
  @callback render_container(container_def, String.t(), block, opts) :: String.t()

  @doc """
  List for a datasource template. A successful empty list can explain a
  blank render if the template uses the entries. A nil result still reads
  as an empty list in the template, without authorising a clear.
  """
  def datasource_entries(%{code: code}, []) do
    if is_binary(code) and Regex.match?(~r/\bentries(?:_with_meta)?\b/, code),
      do: Brando.Villain.RenderFailures.empty_source()

    []
  end

  def datasource_entries(_, entries), do: entries || []

  @doc "The single chosen entry. A failed lookup displays nothing but cannot clear stored HTML."
  def single_entries(module, block) do
    ids = block.block_identifiers |> Enum.sort_by(&(&1.sequence || 0)) |> Enum.map(& &1.identifier_id)

    case Brando.Datasource.fetch_single_entries(module.datasource_module, module.datasource_query, ids) do
      {:ok, entries} -> datasource_entries(module, entries)
      _error -> []
    end
  end

  @doc """
  The `block` a module template sees: the block's own fields plus the module's class.

  Each table row also carries its vars by key, so `{{ row.city }}` (or `row.city`
  in HEEx) reads the row's `city` var. Row fields win over a var of the same
  name, so positional access through `row.vars[0].value` keeps working.

  A var's key comes from stored content and never becomes an atom. Liquid reads
  string keys. HEEx reads atoms, so `row_keys: :existing_atom` keeps a key only
  where the atom exists: compile the template first, which makes the ones it
  reads exist.

  A row's `rich_text` vars are sanitized and, with `escape: true` (a Liquid
  template that renders HTML, not a module's Markdown template), its
  other text, a link's address and text included, HTML-escaped, by key and
  in `row.vars` alike
  (`Brando.Villain.Parser.process_vars/2`).
  """
  def simple_block(module, block, opts \\ []) do
    escape? = Keyword.get(opts, :escape, false)
    row_keys = Keyword.get(opts, :row_keys, :string)

    block
    |> Map.take([
      :uid,
      :type,
      :module_id,
      :sequence,
      :active,
      :collapsed,
      :table_rows,
      :anchor,
      :description
    ])
    |> Map.replace_lazy(:table_rows, &table_rows(&1, escape?, row_keys))
    |> escape_texts(escape?)
    |> Map.put(:class, module.class)
  end

  # What an editor typed about the block prints as text, as a var does
  defp escape_texts(block, true) do
    Enum.reduce([:anchor, :description], block, fn key, acc ->
      Map.replace_lazy(acc, key, &Brando.Villain.Parser.escape_var_value/1)
    end)
  end

  defp escape_texts(block, false), do: block

  @doc false
  def table_rows(rows, escape?, row_keys \\ :string)
  def table_rows(rows, escape?, row_keys) when is_list(rows), do: Enum.map(rows, &table_row(&1, escape?, row_keys))
  def table_rows(rows, _escape?, _row_keys), do: rows

  defp table_row(%{vars: vars} = row, escape?, row_keys) do
    row = if is_struct(row), do: Map.from_struct(row), else: row
    row = if is_list(vars), do: %{row | vars: Enum.map(vars, &row_var(&1, escape?))}, else: row

    vars
    |> Brando.Villain.Parser.process_vars(escape: escape?)
    |> row_vars_by_key(row, row_keys)
    |> Map.merge(row)
  end

  defp table_row(row, _escape?, _row_keys), do: row

  # Liquex tries a string key before an atom, so a var named like a row field
  # is left out for the field to win.
  defp row_vars_by_key(vars, row, :string) do
    fields = MapSet.new(Map.keys(row), &to_string/1)

    for {key, value} <- vars, name = to_string(key), name not in fields, into: %{}, do: {name, value}
  end

  defp row_vars_by_key(vars, _row, :existing_atom) do
    for {key, value} <- vars, {:ok, atom} <- [Brando.Utils.existing_atom(key)], into: %{}, do: {atom, value}
  end

  # `row.vars` holds the vars themselves: their values as `process_vars/2`
  # gives them by key
  defp row_var(%{type: type, value: value} = var, true) when type in [:rich_text, :html],
    do: %{var | value: value |> Brando.RichText.render_html() |> Brando.Villain.InertLiquid.encode_all()}

  defp row_var(%{type: type, value: value} = var, _escape?) when type in [:rich_text, :html],
    do: %{var | value: Brando.RichText.render_html(value)}

  defp row_var(%{type: :link} = var, true), do: Brando.Villain.Parser.escape_link_var(var)

  defp row_var(%{value: value} = var, true) when is_binary(value),
    do: %{var | value: Brando.Villain.Parser.escape_var_value(value)}

  defp row_var(var, _escape?), do: var
end

defmodule Brando.Credo.Check.BlueprintSectionOrder do
  @moduledoc false

  use Credo.Check,
    base_priority: :normal,
    category: :readability,
    param_defaults: [
      files: %{included: ["lib/**/*.ex", "test/**/*.ex", "test/**/*.exs", "e2e/lib/**/*.ex", "e2e/test/**/*.ex"]}
    ],
    explanations: [
      check: """
      A Blueprint declares its sections in one order: `attributes`, `assets`,
      `relations`, `listings`, `forms`.

      Every Blueprint reads the same way, so the field a form or listing names
      is declared above it, and a reader finds a section where the others put
      it. Other declarations (`identifier`, `absolute_url`, `translations`,
      `trait`, `data_layer`, ...) may go anywhere.
      """
    ]

  alias Credo.SourceFile

  @order [:attributes, :assets, :relations, :listings, :forms]

  @doc false
  @impl true
  def run(%SourceFile{} = source_file, params) do
    ctx = Context.build(source_file, params, __MODULE__)

    source_file
    |> SourceFile.ast()
    |> blueprint_bodies()
    |> Enum.flat_map(&out_of_order/1)
    |> Enum.map(&issue_for(ctx, &1))
  end

  # The top-level expressions of every module that `use`s Brando.Blueprint
  defp blueprint_bodies(ast) do
    {_ast, bodies} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [_name, [do: body]]} = node, acc ->
          exprs = block_exprs(body)
          if Enum.any?(exprs, &blueprint_use?/1), do: {node, [exprs | acc]}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(bodies)
  end

  defp block_exprs({:__block__, _, exprs}), do: exprs
  defp block_exprs(expr), do: [expr]

  defp blueprint_use?({:use, _, [{:__aliases__, _, [:Brando, :Blueprint]} | _]}), do: true
  defp blueprint_use?(_expr), do: false

  # Sections that come after one ranked later than themselves
  defp out_of_order(exprs) do
    {issues, _latest} =
      exprs
      |> Enum.flat_map(&section/1)
      |> Enum.reduce({[], nil}, fn {name, meta}, {issues, latest} ->
        if latest && rank(name) < rank(elem(latest, 0)),
          do: {[{name, meta, elem(latest, 0)} | issues], latest},
          else: {issues, {name, meta}}
      end)

    Enum.reverse(issues)
  end

  defp section({name, meta, args}) when name in @order and is_list(args) do
    if Enum.any?(args, &do_block?/1), do: [{name, meta}], else: []
  end

  defp section(_expr), do: []

  defp do_block?(args) when is_list(args), do: Keyword.keyword?(args) and Keyword.has_key?(args, :do)
  defp do_block?(_arg), do: false

  defp rank(name), do: Enum.find_index(@order, &(&1 == name))

  defp issue_for(ctx, {name, meta, after_name}) do
    format_issue(
      ctx,
      message:
        "Move `#{name}` above `#{after_name}`: a Blueprint declares attributes, assets, relations, listings, forms, in that order.",
      trigger: Atom.to_string(name),
      line_no: meta[:line],
      column: meta[:column]
    )
  end
end

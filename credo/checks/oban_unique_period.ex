defmodule Brando.Credo.Check.ObanUniquePeriod do
  @moduledoc false

  use Credo.Check,
    base_priority: :high,
    category: :warning,
    param_defaults: [
      files: %{included: ["lib/**/*.ex", "test/**/*.{ex,exs}", "priv/templates/**/*.ex"]}
    ],
    explanations: [
      check: """
      An Oban `unique:` option names its `:period`.

      Without one, Oban keeps a job unique for 60 seconds only, so a second
      insert a minute later runs the job again, which is rarely what a list
      of `keys:` or `states:` meant. Say how long: `period: :infinity` for
      "while one is waiting", or a number of seconds.

          use Oban.Worker, unique: [period: :infinity, keys: [:tenant_prefix]]
          MyWorker.new(args, unique: [period: 300, fields: [:args]])

      Checked in `use Oban.Worker` and in `new/2` calls (a worker's `new`,
      `Oban.Job.new`), including a module attribute the option names.
      `unique: true` passes.
      """
    ]

  alias Credo.SourceFile

  @doc false
  @impl true
  def run(%SourceFile{} = source_file, params) do
    ctx = Context.build(source_file, params, __MODULE__)
    ast = SourceFile.ast(source_file)
    attributes = attributes(ast)

    {_ast, issues} =
      Macro.prewalk(ast, [], fn node, acc ->
        case unique_opts(node) do
          {opts, meta} ->
            if missing_period?(resolve(opts, attributes)), do: {node, [issue_for(ctx, meta) | acc]}, else: {node, acc}

          nil ->
            {node, acc}
        end
      end)

    Enum.reverse(issues)
  end

  # `use Oban.Worker, ..., unique: opts`
  defp unique_opts({:use, meta, [{:__aliases__, _, [:Oban, :Worker]}, opts]}) when is_list(opts),
    do: with_unique(opts, meta)

  # `new(args, unique: opts)`, `Worker.new(args, unique: opts)`, `args |> Worker.new(unique: opts)`
  defp unique_opts({{:., meta, [_mod, :new]}, _, args}) when is_list(args), do: last_opts(args, meta)
  defp unique_opts({:new, meta, args}) when is_list(args) and length(args) in 1..2, do: last_opts(args, meta)
  defp unique_opts(_node), do: nil

  defp last_opts(args, meta) do
    case List.last(args) do
      opts when is_list(opts) -> with_unique(opts, meta)
      _other -> nil
    end
  end

  defp with_unique(opts, meta) do
    if Keyword.keyword?(opts) and Keyword.has_key?(opts, :unique), do: {Keyword.fetch!(opts, :unique), meta}
  end

  defp resolve({:@, _, [{name, _, _}]}, attributes), do: Map.get(attributes, name)
  defp resolve(opts, _attributes), do: opts

  defp missing_period?(opts) when is_list(opts), do: Keyword.keyword?(opts) and not Keyword.has_key?(opts, :period)
  defp missing_period?(_opts), do: false

  defp attributes(ast) do
    {_ast, attributes} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [value]}]} = node, acc when is_atom(name) -> {node, Map.put(acc, name, value)}
        node, acc -> {node, acc}
      end)

    attributes
  end

  defp issue_for(ctx, meta) do
    format_issue(
      ctx,
      message: "Give this Oban `unique:` a `:period` (`:infinity` or seconds): without one it lasts 60 seconds.",
      trigger: "unique",
      line_no: meta[:line],
      column: meta[:column]
    )
  end
end

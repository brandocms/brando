defmodule Brando.Credo.Check.ImportOnly do
  @moduledoc false

  use Credo.Check,
    base_priority: :normal,
    category: :readability,
    param_defaults: [
      files: %{included: ["lib/**/*.ex"]},
      allowed: []
    ],
    explanations: [
      check: """
      An `import` names what it takes: `import Ecto.Query, only: [from: 2]`.

      A bare import brings every public function and macro of the module into
      scope, so a reader cannot tell where a call comes from, and a function
      the module adds later can clash with a local one. Prefer an alias
      (`alias Ecto.Changeset` then `Changeset.cast/3`); import only what the
      module calls unqualified.

      Modules meant to be imported whole, such as DSLs, go under `allowed` in
      `.credo.exs`. Imports inside a `quote` (a `__using__` macro handing its
      API to the caller) are not checked.
      """,
      params: [
        allowed: "Modules (as strings, e.g. \"NimbleParsec\") that may be imported without `only:`."
      ]
    ]

  alias Credo.SourceFile

  @doc false
  @impl true
  def run(%SourceFile{} = source_file, params) do
    ctx = Context.build(source_file, params, __MODULE__)
    allowed = params |> Params.get(:allowed, __MODULE__) |> MapSet.new()

    {_ast, issues} =
      source_file
      |> SourceFile.ast()
      |> Macro.prewalk([], fn
        # Imports a `quote` hands to the caller (`__using__`) are the caller's API
        {:quote, _, _}, acc ->
          {nil, acc}

        {:import, meta, [{:__aliases__, _, parts} | opts]} = node, acc when is_list(parts) ->
          name = Macro.to_string({:__aliases__, [], parts})

          if only?(opts) or name in allowed,
            do: {node, acc},
            else: {node, [issue_for(ctx, name, meta) | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp only?([opts]) when is_list(opts), do: Keyword.keyword?(opts) and Keyword.has_key?(opts, :only)
  defp only?(_opts), do: false

  defp issue_for(ctx, name, meta) do
    format_issue(
      ctx,
      message: "Import only what the module calls (`import #{name}, only: [...]`), or alias it instead.",
      trigger: "import",
      line_no: meta[:line],
      column: meta[:column]
    )
  end
end

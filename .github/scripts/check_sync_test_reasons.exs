# Fails when a test module runs synchronously and does not say why.
#
# Synchronous modules run one at a time, after the async ones, so each one
# lengthens the unit suite. A module is synchronous when its `use` of
# ExUnit.Case or of a case template (a module that uses
# ExUnit.CaseTemplate, found under the same roots) gives no `async:` or
# `async: false`. When a module has several such `use` lines, the last
# `async:` among them decides, as ExUnit merges their options in order.
# Such a module needs a comment directly above one of those `use` lines
# saying what it shares with the rest of the node; the check does not read
# what the comment says. A module comment that ends right above the `use`
# line counts.
#
#   elixir .github/scripts/check_sync_test_reasons.exs [root…]
#                                   default: test e2e/test
#
# It reads the files as text, through Elixir's parser: nothing is compiled.
# Only the statements directly in a module's body count, so a `use` inside a
# `quote`, a function or a nested module (a LiveView the test defines) is
# not that module's.

defmodule CheckSyncTestReasons do
  @moduledoc false

  def main(args) do
    roots = if args == [], do: ["test", "e2e/test"], else: args
    files = Enum.flat_map(roots, &Path.wildcard(Path.join(&1, "**/*.{ex,exs}")))
    parsed = Enum.map(files, &parse/1)

    templates =
      for {_file, modules, _comments} <- parsed,
          {name, uses} <- modules,
          Enum.any?(uses, &(&1.module == "ExUnit.CaseTemplate")),
          into: MapSet.new(),
          do: name

    missing =
      for {file, modules, comments} <- parsed,
          String.ends_with?(file, "_test.exs"),
          {name, uses} <- modules,
          case_uses = Enum.filter(uses, &(&1.module == "ExUnit.Case" or &1.module in templates)),
          case_uses != [],
          not async?(case_uses),
          not Enum.any?(case_uses, &MapSet.member?(comments, &1.line - 1)),
          do: {file, name, hd(case_uses)}

    Enum.each(missing, fn {file, name, use} ->
      IO.puts("#{file}:#{use.line}: #{name} is synchronous and does not say why")
    end)

    if missing != [] do
      IO.puts("""

      #{length(missing)} synchronous test module(s) without a reason. Synchronous modules run
      one at a time, after the async ones, so each one adds to the suite's time. Make the
      module `async: true`, or say in a comment directly above its `use` line what it
      shares with the tests beside it (`# Not async: sets Mix.shell/1`). What counts as
      shared: CONTRIBUTING.md, "Writing tests".\
      """)

      System.halt(1)
    end
  end

  # The last `async:` among the module's case uses decides; none, or one that
  # is not the literal `true`, counts as synchronous.
  defp async?(uses) do
    Enum.reduce(uses, false, fn use, async -> Keyword.get(use.opts, :async, async) end) == true
  end

  # {file, [{module name, [%{module, line, opts}]}], lines that hold a comment}
  defp parse(file) do
    {:ok, ast, comments} =
      file
      |> File.read!()
      |> Code.string_to_quoted_with_comments(file: file, columns: false, emit_warnings: false)

    {file, modules(ast, nil), MapSet.new(comments, & &1.line)}
  end

  defp modules({:defmodule, _, [alias, [do: body]]}, parent) do
    name = qualify(alias, parent)
    statements = statements(body)
    [{name, Enum.flat_map(statements, &use_of/1)} | Enum.flat_map(statements, &modules(&1, name))]
  end

  defp modules({:__block__, _, statements}, parent), do: Enum.flat_map(statements, &modules(&1, parent))
  defp modules(_ast, _parent), do: []

  defp statements({:__block__, _, statements}), do: statements
  defp statements(statement), do: [statement]

  defp use_of({:use, meta, [alias | rest]}) do
    opts =
      case rest do
        [opts] when is_list(opts) -> Enum.filter(opts, &match?({key, _} when is_atom(key), &1))
        _ -> []
      end

    [%{module: name(alias), line: meta[:line], opts: opts}]
  end

  defp use_of(_statement), do: []

  defp qualify(alias, nil), do: name(alias)
  defp qualify(alias, parent), do: parent <> "." <> name(alias)

  defp name({:__aliases__, _, parts}), do: Enum.map_join(parts, ".", &to_string/1)
  defp name(atom) when is_atom(atom), do: inspect(atom)
  defp name(other), do: Macro.to_string(other)
end

CheckSyncTestReasons.main(System.argv())

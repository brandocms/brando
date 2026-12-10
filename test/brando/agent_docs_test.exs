defmodule Brando.AgentDocsTest do
  # The agent-facing docs (AGENTS.md, the review and process docs, the skills
  # and agents in .claude/; the rest of .claude/ is untracked, agent worktrees
  # among it) name files, functions and mix tasks. A rename or a removed file
  # leaves them pointing at nothing, and an agent then follows the doc rather
  # than the code. This test resolves every inline-code reference that has an
  # unambiguous shape:
  #
  #   * a repository path (`lib/…`, `test/…`, `scripts/…`, …), optionally with
  #     `:line`: the file or directory exists, here or in the E2E consumer app
  #     (`e2e/`), which stands in for an application's layout
  #   * `Brando.Mod.fun/N` (or BrandoAdmin, Mix.Tasks.Brando): the module
  #     defines `fun` with arity N (public or private, defaults counted)
  #   * `Mod.fun/N` with a shortened module name: some module of Brando or a
  #     dependency, named `Mod` or ending in `.Mod`, defines it, or `fun/N`
  #     resolves as below (a generator template's module is not loaded)
  #   * `fun/N` alone: some file under lib/ or priv/templates/ defines `fun`
  #     with arity N, or a module of Elixir or a dependency exports it
  #     (`live/2`, `gettext/1`)
  #   * `Brando.Mod` alone: the module exists, or a LiveView hook of that name
  #     is registered in assets/src/hooks.js
  #   * `mix brando.task`: the task exists
  #
  # A failure names the doc and the reference: fix the doc, or the reference
  # if the code moved.
  use ExUnit.Case, async: true

  # Reads and parses lib/ outside the test's 60 s: under load the parse alone
  # took the test past it
  setup_all do
    lib_index()
    :ok
  end

  @root Path.expand("../..", __DIR__)

  @docs ["AGENTS.md", "CODING_STANDARDS.md", "TRANSLATIONS.md", "RELEASE.md", "changelog.d/README.md"]

  @path_prefixes ~w(lib test scripts assets e2e priv config guides docs .github .githooks .claude credo usage-rules changelog.d)

  # Paths in an application that the E2E app does not have, with the reason
  @consumer_paths %{
    "priv/modules" => "an application's module definitions (guides/module_definitions.md); the E2E app keeps none"
  }

  # References with an Elixir shape that name something else, with the reason
  @not_elixir %{
    "intake/1" => "a method of the MediaDrop hook (assets/src/hooks/MediaDrop/index.js)"
  }

  defp hooks do
    ~r/^\s*'(Brando\.[A-Za-z.]+)':/m
    |> Regex.scan(File.read!(Path.join(@root, "assets/src/hooks.js")), capture: :all_but_first)
    |> List.flatten()
  end

  defp docs do
    Enum.map(@docs, &Path.join(@root, &1)) ++ Path.wildcard(Path.join(@root, ".claude/{skills,agents}/**/*.md"))
  end

  defp spans(text) do
    # Inline code outside fenced blocks
    text
    |> String.replace(~r/^```.*?^```/ms, "")
    |> then(&Regex.scan(~r/`([^`\n]+)`/, &1, capture: :all_but_first))
    |> List.flatten()
    |> Enum.map(&String.trim/1)
  end

  defp reference(span) do
    cond do
      Regex.match?(~r/^mix brando(\.[a-z0-9_]+)+$/, span) ->
        {:task, span |> String.trim_leading("mix ")}

      m =
          Regex.run(
            ~r/^((?:Brando|BrandoAdmin|Mix\.Tasks\.Brando)(?:\.[A-Z][A-Za-z0-9_]*)*)\.([a-z_][a-z0-9_]*[?!]?)\/(\d+)$/,
            span
          ) ->
        [_, mod, fun, arity] = m
        {:function, mod, fun, String.to_integer(arity)}

      m = Regex.run(~r/^([A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*)\.([a-z_][a-z0-9_]*[?!]?)\/(\d+)$/, span) ->
        [_, mod, fun, arity] = m
        {:short_function, mod, fun, String.to_integer(arity)}

      m = Regex.run(~r/^([a-z_][a-z0-9_]*[?!]?)\/(\d+)$/, span) ->
        [_, fun, arity] = m
        {:local_function, fun, String.to_integer(arity)}

      Regex.match?(~r/^(Brando|BrandoAdmin)(\.[A-Z][A-Za-z0-9_]*)+$/, span) ->
        {:module, span}

      path_span?(span) ->
        {:path, span |> String.replace(~r/(:\d+(-\d+)?|#L\d+.*)$/, "") |> String.trim_trailing("/")}

      true ->
        nil
    end
  end

  defp path_span?(span) do
    [first | _] = String.split(span, "/")

    first in @path_prefixes and String.contains?(span, "/") and
      not Regex.match?(~r/[\s*{}<>$|?\[\]]|\.\.\./, span)
  end

  defp check({:path, path}),
    do:
      Map.has_key?(@consumer_paths, path) or File.exists?(Path.join(@root, path)) or
        File.exists?(Path.join([@root, "e2e", path]))

  defp check({:task, task}), do: Mix.Task.get(task) != nil
  defp check({:module, mod}), do: Code.ensure_loaded?(Module.concat([mod])) or mod in hooks()

  defp check({:function, mod, fun, arity}) do
    module = Module.concat([mod])

    Code.ensure_loaded?(module) and
      (function_exported?(module, String.to_atom(fun), arity) or
         macro_exported?(module, String.to_atom(fun), arity) or
         arity in source_arities(module, fun))
  end

  defp check({:short_function, mod, fun, arity}) do
    suffix = "." <> mod

    case Enum.filter(
           all_modules(),
           &(Atom.to_string(&1) == "Elixir." <> mod or String.ends_with?(Atom.to_string(&1), suffix))
         ) do
      # A module of a generator template (`Emails` in brando.gen.mail) is not loaded
      [] ->
        check({:local_function, fun, arity})

      modules ->
        Enum.any?(modules, &check({:function, &1 |> Atom.to_string() |> String.trim_leading("Elixir."), fun, arity}))
    end
  end

  defp check({:local_function, fun, arity}) do
    name = String.to_atom(fun)

    arity in Map.get(lib_index(), name, []) or
      Enum.any?(all_modules(), &(function_exported?(&1, name, arity) or macro_exported?(&1, name, arity)))
  end

  # The modules of every loaded application, Elixir's and the dependencies'.
  # Listed once per test: each check walks them. Loaded in one call to the
  # code server, which a compiling test keeps busy: a call per module that
  # cannot load (an optional dependency's) took this test past its 60 s
  defp all_modules do
    case Process.get({__MODULE__, :all_modules}) do
      nil ->
        listed =
          for {app, _, _} <- Application.loaded_applications(),
              {:ok, modules} = :application.get_key(app, :modules),
              module <- modules,
              do: module

        modules =
          case :code.ensure_modules_loaded(listed) do
            :ok -> listed
            {:error, failed} -> listed -- Enum.map(failed, &elem(&1, 0))
          end

        Process.put({__MODULE__, :all_modules}, modules)
        modules

      modules ->
        modules
    end
  end

  # Every def/defp/defmacro/defmacrop name under lib/ and priv/templates/,
  # with its arities
  defp lib_index do
    case :persistent_term.get({__MODULE__, :lib_index}, nil) do
      nil ->
        index =
          ["lib", "priv/templates"]
          |> Brando.Test.SourceFiles.files([".ex"])
          |> Enum.reduce(%{}, &index_file/2)

        :persistent_term.put({__MODULE__, :lib_index}, index)
        index

      index ->
        index
    end
  end

  defp index_file({_file, text}, acc) do
    case Code.string_to_quoted(text) do
      {:ok, ast} -> index_ast(ast, acc)
      # A template with EEx tags does not parse: read its heads by pattern
      {:error, _} -> index_text(text, acc)
    end
  end

  defp index_ast(ast, acc) do
    {_ast, acc} =
      Macro.prewalk(ast, acc, fn
        {kind, _, [head | _]} = node, acc when kind in [:def, :defp, :defmacro, :defmacrop] ->
          {node, add_arities(acc, head_name(head), head)}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp add_arities(acc, nil, _head), do: acc

  defp add_arities(acc, name, head),
    do: Map.update(acc, name, clause_arities(head, name), &(clause_arities(head, name) ++ &1))

  defp index_text(text, acc) do
    ~r/^\s*def(?:p|macro|macrop)?\s+([a-z_][a-z0-9_]*[?!]?)\(([^)]*)\)/m
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.reduce(acc, fn [name, args], acc ->
      arity = if String.trim(args) == "", do: 0, else: length(String.split(args, ","))
      Map.update(acc, String.to_atom(name), [arity], &[arity | &1])
    end)
  end

  defp head_name({:when, _, [head | _]}), do: head_name(head)
  defp head_name({name, _, _}) when is_atom(name), do: name
  defp head_name(_head), do: nil

  # Arities of `def`/`defp`/`defmacro`/`defmacrop` clauses named `fun` in the
  # module's source file, with default arguments expanded
  defp source_arities(module, fun) do
    # Only this repository's sources: a dependency's private functions are not
    # what the docs mean
    with source when is_list(source) <- module.module_info(:compile)[:source],
         path = List.to_string(source),
         true <- String.starts_with?(path, @root) do
      path |> source_index() |> Map.get(String.to_atom(fun), [])
    else
      _ -> []
    end
  end

  # Each file's index once per test: the docs name many functions of one module
  defp source_index(path) do
    case Process.get({__MODULE__, :source_index, path}) do
      nil ->
        index =
          with {:ok, text} <- read_source(path),
               {:ok, ast} <- Code.string_to_quoted(text),
               do: index_ast(ast, %{}),
               else: (_ -> %{})

        Process.put({__MODULE__, :source_index, path}, index)
        index

      index ->
        index
    end
  end

  # lib/ from the read the source scans share; test/support from the disk
  defp read_source(path) do
    case List.keyfind(Brando.Test.SourceFiles.files(["lib"], [".ex"]), Path.relative_to(path, @root), 0) do
      {_path, text} -> {:ok, text}
      nil -> File.read(path)
    end
  end

  defp clause_arities({:when, _, [head | _]}, name), do: clause_arities(head, name)

  defp clause_arities({name, _, args}, name) when is_list(args) do
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    Enum.to_list((length(args) - defaults)..length(args))
  end

  defp clause_arities({name, _, ctx}, name) when is_atom(ctx), do: [0]
  defp clause_arities(_head, _name), do: []

  defp stale_references do
    for doc <- docs(),
        span <- doc |> File.read!() |> spans(),
        not Map.has_key?(@not_elixir, span),
        ref = reference(span),
        ref != nil,
        not check(ref),
        uniq: true,
        do: "#{Path.relative_to(doc, @root)}: `#{span}`"
  end

  test "every file, function, module and mix task the agent docs name exists" do
    stale = stale_references()

    assert stale == [],
           "Agent docs name things that do not exist (fix the doc, or the reference if the code moved):\n" <>
             Enum.join(stale, "\n")
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.Source do
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    @moduledoc false

    alias Igniter.Code.Common
    alias Igniter.Code.Function, as: CodeFunction
    alias Igniter.Code.Keyword, as: CodeKeyword
    alias Igniter.Project.Module, as: ProjectModule

    @doc "`{path, content}` for the `lib/` and `test/` files the igniter holds, by path."
    def project_sources(igniter) do
      igniter.rewrite
      |> Rewrite.sources()
      |> Enum.map(&{Rewrite.Source.get(&1, :path), Rewrite.Source.get(&1, :content)})
      |> Enum.filter(fn {path, _content} -> String.starts_with?(path, ["lib/", "test/"]) end)
      |> Enum.sort()
    end

    @doc "`{path, content}` for the `lib/` files with one of `extensions` the igniter holds, by path."
    def lib_sources(igniter, extensions) do
      igniter.rewrite
      |> Rewrite.sources()
      |> Enum.map(&{Rewrite.Source.get(&1, :path), Rewrite.Source.get(&1, :content)})
      |> Enum.filter(fn {path, _content} -> String.starts_with?(path, "lib/") and Path.extname(path) in extensions end)
      |> Enum.sort()
    end

    def ensure_import(igniter, module, imported, only) do
      ProjectModule.find_and_update_module!(igniter, module, &update_import(&1, imported, only))
    end

    defp update_import(zipper, imported, only) do
      case find_call(zipper, :import, [1, 2], imported) do
        :error ->
          {:ok, Common.add_code(zipper, "import #{inspect(imported)}, only: #{inspect(only)}", placement: :before)}

        {:ok, call} ->
          update_import_options(call, imported, only)
      end
    end

    defp update_import_options(call, imported, only) do
      case CodeFunction.move_to_nth_argument(call, 1) do
        :error ->
          {:ok, call}

        {:ok, options} ->
          case Common.expand_literal(options) do
            {:ok, configured} when is_list(configured) -> merge_imports(options, configured, imported, only)
            _ -> {:error, "Expected literal options for import #{inspect(imported)}."}
          end
      end
    end

    defp merge_imports(options, configured, imported, only) do
      cond do
        Keyword.has_key?(configured, :except) ->
          {:error, "Review import #{inspect(imported)} restrictions; generated queries need #{inspect(only)}."}

        is_list(configured[:only]) ->
          merged = Enum.uniq(configured[:only] ++ only)
          CodeKeyword.set_keyword_key(options, :only, merged, &{:ok, Common.replace_code(&1, inspect(merged))})

        not Keyword.has_key?(configured, :only) ->
          {:ok, options}

        true ->
          {:error, "Expected a literal list of imported #{inspect(imported)} functions."}
      end
    end

    @doc """
    `Igniter.Code.Common.replace_code/2` for quoted code, laid out the same on every igniter.

    From igniter 0.8.6, `replace_code/2` prints quoted code and parses it back,
    then sets each node's line to 0 but leaves the parsed closing-bracket
    lines, so the formatter puts a call's arguments one per line. This parses
    the code here, where igniter leaves it alone, with closing lines at 0 too.
    """
    def replace_code(zipper, quoted) do
      code =
        quoted
        |> Sourceror.to_string()
        |> Sourceror.parse_string!()
        |> Macro.prewalk(fn
          {form, meta, args} when is_list(meta) ->
            {form, Keyword.replace_lazy(meta, :closing, &Keyword.put(&1, :line, 0)), args}

          other ->
            other
        end)

      Common.replace_code(zipper, code)
    end

    def ensure_call(igniter, module, name, arities, first_arg, code, options \\ []) do
      ProjectModule.find_and_update_module!(igniter, module, fn zipper ->
        case find_call(zipper, name, arities, first_arg) do
          {:ok, _} -> {:ok, zipper}
          :error -> insert(zipper, code, options)
        end
      end)
    end

    def find_call(zipper, name, arities, first_arg) do
      CodeFunction.move_to_function_call_in_current_scope(zipper, name, arities, fn call ->
        CodeFunction.argument_matches_predicate?(call, 0, &may_name?(&1.node, first_arg)) and
          CodeFunction.argument_equals?(call, 0, first_arg)
      end)
    end

    # `argument_equals?/3` expands an alias argument through the whole module's
    # environment, which is slow, and an endpoint has many module arguments.
    # Expanding an alias only replaces its first segment, so an alias whose other
    # segments differ from the end of the module cannot name it.
    defp may_name?({:__aliases__, _, [_ | rest]}, module) when rest != [] and is_atom(module) do
      if Enum.all?(rest, &is_atom/1) and String.starts_with?(Atom.to_string(module), "Elixir.") do
        module |> Module.split() |> Enum.take(-length(rest)) == Enum.map(rest, &Atom.to_string/1)
      else
        true
      end
    end

    defp may_name?(_node, _first_arg), do: true

    defp insert(zipper, code, options) do
      case options[:before] do
        nil ->
          {:ok, Common.add_code(zipper, code, placement: options[:placement] || :after)}

        {name, arities, first_arg} ->
          case find_call(zipper, name, arities, first_arg) do
            {:ok, anchor} -> {:ok, Common.add_code(anchor, code, placement: :before)}
            :error -> {:error, "Could not locate #{name} #{inspect(first_arg)} to insert #{code}."}
          end
      end
    end
  end
else
  defmodule Mix.Brando.Igniter.Source do
    @moduledoc false
    # Revisit this source when the optional dependency becomes available.
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end

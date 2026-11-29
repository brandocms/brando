if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.SourceUpgrade.SubformControls do
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    @moduledoc false
    # A many-subform draws its rows' drag handle only when its relation sets
    # `sort_param:`, and their remove button only with `drop_param:`; the
    # form's compile warning names the relations that lack them
    # (`Brando.Blueprint.Forms.Verifier.missing_subform_controls/2`). The
    # task reads each Blueprint's `relation` and `inputs_for` declarations
    # from source, asks that rule which relations lack an option, and adds
    # the missing ones to the relation.
    #
    # A relation whose options are not a literal keyword list, or a subform
    # whose relation the task cannot find, is listed with the line to add. A
    # `has_many` keeps a reorder only in the related schema's `sequence`
    # (`Brando.Trait.Sequenced`, which the subform's drag handle also needs),
    # so a related Blueprint without the trait is listed too.

    alias Brando.Blueprint.Forms
    alias Brando.Blueprint.Forms.Verifier
    alias Brando.Blueprint.Relations.Relation
    alias Igniter.Code.Common
    alias Igniter.Code.Function, as: CodeFunction
    alias Igniter.Project.Module, as: ProjectModule
    alias Mix.Brando.Igniter.SourceUpgrade
    alias Mix.Brando.Igniter.SourceUpgrade.ModuleScope
    alias Rewrite.Source
    alias Sourceror.Zipper

    @scopes [:def, :defp, :defmacro, :defmacrop, :fn]
    @subform_options [:cardinality, :style, :component]

    @doc "Adds the missing options, and lists what it cannot add."
    def add(igniter) do
      {igniter, blueprints} = SourceUpgrade.find_blueprints(igniter)

      findings =
        for module <- Enum.sort(blueprints),
            {:ok, {_igniter, source, zipper}} <- [ProjectModule.find_module(igniter, module)],
            finding <- findings(module, Source.get(source, :path), zipper),
            do: finding

      {added, unreadable} = Enum.split_with(findings, &(&1.kind == :add))

      igniter
      |> insert(added)
      |> notice(added)
      |> warn_unsequenced(added)
      |> warn_unreadable(unreadable)
    end

    ## Reading the Blueprint

    defp findings(module, path, zipper) do
      declarations = relations(zipper)
      subforms = subforms(zipper)
      readable = for %{relation: %Relation{} = relation} <- declarations, do: relation

      added =
        for {relation, missing, _subform} <- Verifier.missing_subform_controls(readable, subforms),
            declaration = Enum.find(declarations, &(&1.relation == relation)) do
          Map.merge(declaration, %{
            kind: :add,
            module: module,
            path: path,
            options: Verifier.subform_control_options(missing, relation.name)
          })
        end

      unreadable =
        for subform <- subforms,
            not Enum.any?(readable, &(&1.name == subform.name)),
            declaration = Enum.find(declarations, %{type: nil}, &(&1.name == subform.name)),
            # Read as strictly as the rule allows: casting, with neither option.
            Verifier.missing_subform_controls([strictest(subform.name, declaration.type)], [subform]) != [] do
          %{
            kind: if(declaration[:line], do: :unreadable, else: :not_found),
            module: module,
            path: path,
            name: subform.name,
            line: declaration[:line],
            options: Verifier.subform_control_options([:sort_param, :drop_param], subform.name)
          }
        end

      added ++ unreadable
    end

    defp strictest(name, nil), do: %Relation{name: name, type: :embeds_many, opts: %{}}
    defp strictest(name, type), do: %Relation{name: name, type: type, opts: %{cast: true}}

    # Each `relation` declaration with a literal name: `relation` is a
    # `%Relation{}` when its options are a literal keyword list (or absent),
    # and nil otherwise.
    defp relations(zipper) do
      for call <- declarations(zipper, :relation, [2, 3]),
          {:relation, meta, [name, type | rest]} = call_node(call),
          is_atom(literal(name)),
          do: declaration(call, meta, literal(name), literal(type), options(rest))
    end

    defp declaration(call, meta, name, type, {:ok, pairs}) do
      %{
        name: name,
        type: type,
        line: meta[:line],
        relation: %Relation{name: name, type: type, opts: Map.new(pairs, &option_value/1)},
        position: position(meta),
        module_zipper: module_value(call, pairs)
      }
    end

    defp declaration(_call, meta, name, type, :error),
      do: %{name: name, type: if(is_atom(type), do: type), line: meta[:line], relation: nil}

    defp option_value({key, value}), do: {literal(key), value(value)}

    defp options([]), do: {:ok, []}

    defp options([list]) do
      case unwrap(list) do
        [_ | _] = pairs -> if Enum.all?(pairs, &pair?/1), do: {:ok, pairs}, else: :error
        _other -> :error
      end
    end

    defp module_value(call, pairs) do
      if Enum.any?(pairs, &(literal(elem(&1, 0)) == :module)) do
        with {:ok, options} <- CodeFunction.move_to_nth_argument(call, 2),
             {:ok, value} <- Igniter.Code.Keyword.get_key(options, :module) do
          value
        else
          _ -> nil
        end
      end
    end

    # A `%Forms.Subform{}` per `inputs_for`, with the options the rule reads,
    # given as keywords or as calls in its block.
    defp subforms(zipper) do
      for call <- declarations(zipper, :inputs_for, [1, 2, 3]),
          {:inputs_for, _meta, [name | rest]} = call_node(call),
          is_atom(literal(name)) do
        options =
          for list <- rest,
              {:ok, pairs} <- [options([list])],
              {key, value} <- pairs,
              option <- subform_options(literal(key), value),
              do: option

        struct(Forms.Subform, [{:name, literal(name)} | options])
      end
    end

    defp subform_options(key, value) when key in @subform_options, do: [{key, value(value)}]

    defp subform_options(:do, body) do
      for {key, _meta, [value]} <- block_statements(body), key in @subform_options, do: {key, value(value)}
    end

    defp subform_options(_key, _value), do: []

    defp block_statements({:__block__, _meta, statements}) when is_list(statements), do: statements
    defp block_statements(statement), do: [statement]

    defp declarations(zipper, name, arities) do
      zipper
      |> ModuleScope.find_all(&(CodeFunction.function_call?(&1, name, arities) and declaration?(&1)))
    end

    # A Blueprint declaration, not a call inside a function.
    defp declaration?(zipper) do
      case Zipper.up(zipper) do
        nil -> true
        parent -> not match?({scope, _, _} when scope in @scopes, Zipper.node(parent)) and declaration?(parent)
      end
    end

    defp call_node(zipper), do: zipper |> Common.maybe_move_to_single_child_block() |> Zipper.node()

    # A literal as the DSL reads it; any other expression stands for itself,
    # which is never `nil`, `true` or `:many`.
    defp value({:__block__, _meta, [{left, right}]}), do: {value(left), value(right)}
    defp value({:__block__, _meta, [value]}) when not is_list(value), do: value
    defp value(node), do: {:expression, node}

    defp literal({:__block__, _meta, [value]}), do: value
    defp literal(value), do: value

    defp unwrap({:__block__, _meta, [value]}) when is_list(value), do: value
    defp unwrap(value), do: value

    defp pair?({{:__block__, _meta, [key]}, _value}) when is_atom(key), do: true
    defp pair?(_node), do: false

    # By line and column: two declarations can share a line.
    defp position(meta), do: {meta[:line], meta[:column]}

    ## Writing

    defp insert(igniter, added) do
      added
      |> Enum.group_by(& &1.module)
      |> Enum.reduce(igniter, fn {module, added}, igniter ->
        ProjectModule.find_and_update_module!(igniter, module, fn zipper ->
          {:ok, Enum.reduce(added, zipper, &add_options/2)}
        end)
      end)
    end

    defp add_options(%{position: position, options: options}, zipper) do
      {:ok, zipper} =
        Common.within(zipper, fn zipper ->
          case Common.move_to(zipper, &relation_at?(Zipper.node(&1), position)) do
            {:ok, call} -> {:ok, Zipper.update(call, &append(&1, options))}
            :error -> {:ok, zipper}
          end
        end)

      zipper
    end

    defp relation_at?({:relation, meta, _args}, position) when is_list(meta), do: position(meta) == position
    defp relation_at?(_node, _position), do: false

    defp append({:relation, meta, [name, type]}, options), do: {:relation, meta, [name, type, pairs(options)]}

    defp append({:relation, meta, [name, type, {:__block__, list_meta, [list]}]}, options),
      do: {:relation, meta, [name, type, {:__block__, list_meta, [list ++ pairs(options)]}]}

    defp append({:relation, meta, [name, type, list]}, options),
      do: {:relation, meta, [name, type, list ++ pairs(options)]}

    defp pairs(options) do
      for {key, value} <- options, do: {{:__block__, [format: :keyword], [key]}, {:__block__, [], [value]}}
    end

    ## Reporting

    defp notice(igniter, []), do: igniter

    defp notice(igniter, added) do
      Igniter.add_notice(igniter, """
      A many-subform draws its rows' drag handle only when its relation sets
      `sort_param:`, and their remove button only with `drop_param:`: without
      them a reorder or a removal is dropped on save. The relations these
      subforms edit now set them:

      #{Enum.map_join(added, "\n", &"  #{&1.path}:#{&1.line}: relation #{inspect(&1.name)}, #{options_text(&1.options)}")}
      """)
    end

    # A `has_many` row's position is saved in `sequence`, which
    # `Brando.Trait.Sequenced` gives the related schema; the subform draws
    # the drag handle only then.
    defp warn_unsequenced(igniter, added) do
      lines =
        for %{type: :has_many, options: options} = relation <- added,
            Keyword.has_key?(options, :sort_param),
            line <- unsequenced(igniter, relation),
            do: line

      if lines == [] do
        igniter
      else
        Igniter.add_warning(igniter, """
        These `has_many` subforms can reorder their rows only when the related
        Blueprint has `trait :sequenced` (`Brando.Trait.Sequenced`), which
        stores the order in its `sequence` column. Without it the subform
        draws no drag handle. Add the trait to the Blueprint, then generate
        its migration with `mix brando.gen.blueprint_migration`:

        #{Enum.join(lines, "\n")}
        """)
      end
    end

    defp unsequenced(igniter, %{module_zipper: module_zipper} = relation) do
      at = "#{relation.path}:#{relation.line}: relation #{inspect(relation.name)}"

      case related_module(module_zipper) do
        nil ->
          ["  #{at}: the task cannot tell which Blueprint it relates to; check that it is Sequenced"]

        related ->
          unsequenced_module(igniter, related, at)
      end
    end

    defp unsequenced_module(igniter, related, at) do
      case ProjectModule.find_module(igniter, related) do
        {:ok, {_igniter, _source, zipper}} ->
          if sequenced?(zipper), do: [], else: ["  #{at}: #{inspect(related)} is not Sequenced"]

        _not_found ->
          ["  #{at}: the task cannot find the source of #{inspect(related)}; check that it is Sequenced"]
      end
    end

    defp related_module(nil), do: nil

    defp related_module(zipper) do
      case zipper |> Common.expand_alias() |> Zipper.node() do
        {:__aliases__, _meta, parts} -> if Enum.all?(parts, &is_atom/1), do: Module.concat(parts)
        _other -> nil
      end
    end

    defp sequenced?(zipper) do
      zipper
      |> declarations(:trait, [1, 2])
      |> Enum.any?(
        &(CodeFunction.argument_equals?(&1, 0, :sequenced) or CodeFunction.argument_equals?(&1, 0, Brando.Trait.Sequenced))
      )
    end

    defp warn_unreadable(igniter, []), do: igniter

    defp warn_unreadable(igniter, unreadable) do
      Igniter.add_warning(igniter, """
      These many-subforms draw their rows' drag handle only when their relation
      sets `sort_param:`, and their remove button only with `drop_param:`. The
      task could not read the relation's options, so it changed nothing. If the
      relation is an `:embeds_many`, or a `:has_many` with `cast: true`, add
      the options it lacks:

      #{Enum.map_join(unreadable, "\n", &unreadable_line/1)}
      """)
    end

    defp unreadable_line(%{kind: :unreadable} = finding),
      do: "  #{finding.path}:#{finding.line}: relation #{inspect(finding.name)}, #{options_text(finding.options)}"

    defp unreadable_line(%{kind: :not_found} = finding),
      do:
        "  #{finding.path}: #{inspect(finding.module)} declares no `relation #{inspect(finding.name)}` the task can read: #{options_text(finding.options)}"

    defp options_text(options), do: Enum.map_join(options, ", ", fn {key, value} -> "#{key}: #{inspect(value)}" end)
  end
else
  defmodule Mix.Brando.Igniter.SourceUpgrade.SubformControls do
    @moduledoc false
    # Revisit this source when the optional dependency becomes available.
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end

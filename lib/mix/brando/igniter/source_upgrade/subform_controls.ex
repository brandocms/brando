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
    # A relation or a subform whose values the rule reads are not literals,
    # or a subform whose relation the task cannot find, is listed with the
    # line to add, and so is an edit the task could not place. A `has_many`
    # keeps a reorder only in the related schema's `sequence`
    # (`Brando.Trait.Sequenced`, which the subform's drag handle also needs),
    # so a related Blueprint without the trait is listed too, and so is a
    # relation whose removed rows would raise for want of an `on_replace:`.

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

      {eligible, unreadable} = Enum.split_with(findings, &(&1.kind == :eligible))
      {igniter, added, unplaced} = insert(igniter, Enum.filter(eligible, &(&1.options != [])))

      igniter
      |> notice(added)
      |> warn_raising(eligible)
      |> warn_unsequenced(eligible)
      |> warn_unreadable(unreadable ++ unplaced)
    end

    ## Reading the Blueprint

    # A finding per relation a many-subform edits: `:eligible` with the
    # options it lacks (none when it has both), or why the task cannot tell.
    defp findings(module, path, zipper) do
      declarations = relations(zipper)
      {subforms, uncertain} = subforms(zipper)
      readable = for %{relation: %Relation{} = relation} <- declarations, do: relation
      at = %{module: module, path: path}

      raising = Verifier.raising_removals(readable, subforms)

      eligible =
        for relation <- Verifier.many_subform_relations(readable, subforms),
            declaration = Enum.find(declarations, &(&1.name == relation.name)) do
          missing =
            case Verifier.missing_subform_controls([relation], subforms) do
              [{_relation, missing, _subform}] -> missing
              [] -> []
            end

          declaration
          |> Map.merge(at)
          |> Map.merge(%{
            kind: :eligible,
            options: Verifier.subform_control_options(missing, relation.name),
            raises?: relation in raising
          })
        end

      # Read as strictly as the rule allows: a many-subform with neither a
      # transformer style nor a component.
      computed =
        for %{subform: subform, line: subform_line} <- uncertain,
            not Enum.any?(eligible, &(&1.name == subform.name)),
            {relation, missing, _subform} <- Verifier.missing_subform_controls(readable, [subform]),
            declaration = Enum.find(declarations, &(&1.name == relation.name)) do
          Map.merge(at, %{
            kind: :computed_subform,
            name: relation.name,
            line: declaration.line,
            subform_line: subform_line,
            options: Verifier.subform_control_options(missing, relation.name)
          })
        end

      unreadable =
        for subform <- Enum.uniq_by(subforms ++ Enum.map(uncertain, & &1.subform), & &1.name),
            not Enum.any?(readable, &(&1.name == subform.name)),
            declaration = Enum.find(declarations, %{type: nil}, &(&1.name == subform.name)),
            # Read as strictly as the rule allows: casting, with neither option.
            Verifier.missing_subform_controls([strictest(subform.name, declaration.type)], [subform]) != [] do
          Map.merge(at, %{
            kind: if(declaration[:line], do: :unreadable, else: :not_found),
            name: subform.name,
            line: declaration[:line],
            options: Verifier.subform_control_options([:sort_param, :drop_param], subform.name)
          })
        end

      eligible ++ computed ++ unreadable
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

    # Readable when the values the rule reads are literals: the type, and `cast:`.
    defp declaration(call, meta, name, type, {:ok, pairs}) do
      opts = Map.new(pairs, &option_value/1)

      if is_atom(type) and not computed?(opts[:cast]) do
        %{
          name: name,
          type: type,
          line: meta[:line],
          relation: %Relation{name: name, type: type, opts: opts},
          position: position(meta),
          module_zipper: module_value(call, pairs)
        }
      else
        declaration(call, meta, name, type, :error)
      end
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
    # given as keywords or as calls in its block; and, for each subform whose
    # options are not literals, its line and the strictest subform it can be.
    defp subforms(zipper) do
      subforms =
        for call <- declarations(zipper, :inputs_for, [1, 2, 3]),
            {:inputs_for, meta, [name | rest]} <- [call_node(call)],
            is_atom(literal(name)),
            do: subform(literal(name), meta, rest)

      Enum.split_with(subforms, &is_struct(&1, Forms.Subform))
    end

    defp subform(name, meta, rest) do
      lists = Enum.map(rest, &options([&1]))

      options =
        for {:ok, pairs} <- lists,
            {key, value} <- pairs,
            option <- subform_options(literal(key), value),
            do: option

      if :error in lists or Enum.any?(options, fn {_key, value} -> computed?(value) end),
        do: %{subform: %Forms.Subform{name: name, cardinality: :many}, line: meta[:line]},
        else: struct(Forms.Subform, [{:name, name} | options])
    end

    # A value that is neither a literal nor a module name.
    defp computed?({:expression, {:__aliases__, _meta, _parts}}), do: false
    defp computed?({:expression, _node}), do: true
    defp computed?(_value), do: false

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

    # One pass per file, from the source the findings were read from: an edit
    # moves the lines of the declarations after it, and Igniter reformats the
    # file after each update.
    defp insert(igniter, findings) do
      findings
      |> Enum.group_by(& &1.path)
      |> Enum.reduce({igniter, [], []}, fn {path, findings}, {igniter, added, unplaced} ->
        zipper = igniter.rewrite |> Rewrite.source!(path) |> Source.get(:quoted) |> Zipper.zip()
        {zipper, placed, missed} = Enum.reduce(findings, {zipper, [], []}, &add_options/2)
        {update(igniter, path, zipper, placed), added ++ Enum.reverse(placed), unplaced ++ Enum.reverse(missed)}
      end)
    end

    defp update(igniter, _path, _zipper, []), do: igniter
    defp update(igniter, path, zipper, _placed), do: Igniter.update_elixir_file(igniter, path, fn _ -> {:ok, zipper} end)

    defp add_options(%{position: position, options: options} = finding, {zipper, placed, missed}) do
      case Common.move_to(zipper, &relation_at?(Zipper.node(&1), position)) do
        {:ok, call} ->
          {call |> Zipper.update(&append(&1, options)) |> Zipper.topmost(), [finding | placed], missed}

        :error ->
          {zipper, placed, [%{finding | kind: :unplaced} | missed]}
      end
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

    defp warn_raising(igniter, eligible) do
      case Enum.filter(eligible, & &1.raises?) do
        [] ->
          igniter

        raising ->
          Igniter.add_warning(igniter, """
          A many-subform's remove button takes the row out of the relation, and
          the relation's `on_replace:` decides what becomes of it. These
          relations set none, which for a `has_many` is Ecto's `:raise`, or set
          `:raise`, so saving the entry after removing a saved row raises. The
          task does not choose that for the site: add an `on_replace:`, usually
          `on_replace: :delete` (or `:delete_if_exists`, or `:nilify` to keep the
          row without its parent):

          #{Enum.map_join(raising, "\n", &"  #{&1.path}:#{&1.line}: relation #{inspect(&1.name)}, #{inspect(&1.type)}")}
          """)
      end
    end

    # A `has_many` row's position is saved in `sequence`, which
    # `Brando.Trait.Sequenced` gives the related schema; the subform draws
    # the drag handle only then.
    defp warn_unsequenced(igniter, eligible) do
      lines =
        for %{type: :has_many} = relation <- eligible,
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
      task could not read or edit what decides that, so it changed nothing
      here. If the relation is an `:embeds_many`, or a `:has_many` with
      `cast: true`, and the subform is a `cardinality :many` with neither a
      transformer `style` nor a `component`, add the options it lacks:

      #{Enum.map_join(unreadable, "\n", &unreadable_line/1)}
      """)
    end

    defp unreadable_line(%{kind: :unreadable} = finding),
      do:
        "  #{finding.path}:#{finding.line}: relation #{inspect(finding.name)}, #{options_text(finding.options)} (its type or options are not literals)"

    defp unreadable_line(%{kind: :computed_subform} = finding),
      do:
        "  #{finding.path}:#{finding.line}: relation #{inspect(finding.name)}, #{options_text(finding.options)} (inputs_for #{inspect(finding.name)} at line #{finding.subform_line} sets its options with values that are not literals)"

    defp unreadable_line(%{kind: :unplaced} = finding),
      do:
        "  #{finding.path}:#{finding.line}: relation #{inspect(finding.name)}, #{options_text(finding.options)} (the task could not edit it)"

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

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.SourceUpgrade.TemplateOutput do
    @moduledoc false
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    alias Brando.Doctor.Checks.RenderedBlockFilters
    alias Brando.Doctor.TemplateFiles
    alias Brando.RichText
    alias Igniter.Code.Common
    alias Igniter.Code.Function, as: CodeFunction
    alias Igniter.Project.Module, as: ProjectModule
    alias Mix.Brando.Igniter.SourceUpgrade
    alias Mix.Brando.Igniter.SourceUpgrade.ModuleScope
    alias Rewrite.Source
    alias Sourceror.Zipper

    @doc "Checks literal form rules and module definitions before the application can compile."
    def warn(igniter) do
      {igniter, modules} = SourceUpgrade.find_blueprints(igniter)

      blueprints =
        for module <- modules,
            {:ok, {_, source, zipper}} <- [ProjectModule.find_module(igniter, module)],
            into: %{} do
          {module, %{path: Source.get(source, :path), relations: relations(zipper, module), rules: rules(zipper)}}
        end

      igniter
      |> warn_subforms(blueprints)
      |> warn_templates(blueprints)
    end

    defp warn_subforms(igniter, blueprints) do
      items =
        for {owner, blueprint} <- blueprints,
            {name, row} <- blueprint.relations,
            owner_rule = blueprint.rules[name],
            row_rule = get_in(blueprints, [row, :rules, nil]),
            field <- row_rule.rich -- (owner_rule.rich ++ owner_rule.unknown),
            do: "#{blueprint.path} (#{inspect(owner)}.#{name}.#{field})"

      warn(
        igniter,
        "These row fields print as escaped text through their owner. Draw each field as :rich_text in the owner's subform to print its markup.",
        items
      )
    end

    defp warn_templates(igniter, blueprints) do
      # Pages and fragments have :blocks even if the application declares none.
      fields =
        for {_, blueprint} <- blueprints,
            {name, :blocks} <- blueprint.relations,
            into: MapSet.new(["rendered_blocks"]),
            do: "rendered_#{name}"

      result = RenderedBlockFilters.evaluate(templates(igniter), fields)
      warn(igniter, result.fix, result.items)
    end

    defp warn(igniter, _message, []), do: igniter

    defp warn(igniter, message, items) do
      Igniter.add_warning(igniter, message <> "\n\n" <> Enum.map_join(Enum.sort(items), "\n", &"  #{&1}"))
    end

    defp templates(%{assigns: %{test_mode?: true, test_files: files}}) do
      paths = Enum.filter(Map.keys(files), &String.starts_with?(&1, "priv/modules/"))
      TemplateFiles.templates(paths, &Map.fetch!(files, &1))
    end

    defp templates(_igniter), do: TemplateFiles.read(File.cwd!(), "priv/modules")

    defp relations(zipper, module) do
      for call <- ModuleScope.declarations(zipper, :relation, [3]),
          {:relation, _, [name, type, _]} <- [quoted(call)],
          is_atom(name) and type in [:belongs_to, :has_one, :has_many, :many_to_many, :embeds_one, :embeds_many],
          {:ok, options} <- [CodeFunction.move_to_nth_argument(call, 2)],
          {:ok, value} <- [Igniter.Code.Keyword.get_key(options, :module)],
          related = related_module(value, module),
          do: {name, related}
    end

    defp related_module(value, module) do
      case value |> Common.expand_alias() |> Zipper.node() do
        {:__block__, _, [:blocks]} -> :blocks
        :blocks -> :blocks
        {:__MODULE__, _, _} -> module
        {:__aliases__, _, [{:__MODULE__, _, _} | parts]} -> Module.concat([module | parts])
        {:__aliases__, _, parts} -> if Enum.all?(parts, &is_atom/1), do: Module.concat(parts)
        _ -> nil
      end
    end

    # Group by relation (nil for the row's own inputs). A missing key means
    # fallback, while an empty list means the owner prints every field escaped.
    defp rules(zipper) do
      groups =
        for call <- ModuleScope.declarations(zipper, :form, [1, 2, 3]),
            {:form, _, args} <- [quoted(call)],
            {name, options} <- [form_args(args)],
            is_atom(name),
            {key, inputs} <- groups(body(options)),
            do: {key, name, inputs}

      groups
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {key, forms} ->
        default = for {_, :default, inputs} <- forms, {name, :rich_text} <- inputs, do: name
        inputs = Enum.flat_map(forms, &elem(&1, 2))
        # A computed type might be :rich_text. Let the compiled check decide.
        unknown = for {name, type} <- inputs, not literal_type?(type), do: name
        {key, %{rich: RichText.printable_fields(default, inputs), unknown: unknown}}
      end)
    end

    defp literal_type?({:&, _, _}), do: true
    defp literal_type?({:live_component, _}), do: true
    defp literal_type?(type), do: is_atom(type)

    defp form_args([name | rest]) when not is_list(name), do: {name, rest}
    defp form_args(rest), do: {:default, rest}

    defp groups(statements) do
      Enum.flat_map(statements, fn
        {container, _, args} when container in [:tab, :fieldset] ->
          groups(body(args))

        {:input, _, [name, type | _]} when is_atom(name) ->
          [{nil, [{name, type}]}]

        {:inputs_for, _, [relation | options]} when is_atom(relation) ->
          rows = body(options)
          inputs = for {:input, _, [name, type | _]} <- rows, is_atom(name), do: {name, type}
          if inputs == [] and component?(options, rows), do: [], else: [{relation, inputs}]

        _ ->
          []
      end)
    end

    defp component?(options, rows) do
      Enum.any?(options, &(Keyword.keyword?(&1) and not is_nil(&1[:component]))) or
        Enum.any?(rows, &match?({:component, _, [value]} when not is_nil(value), &1))
    end

    defp body(args) do
      case List.last(args) do
        [do: {:__block__, _, statements}] -> statements
        [do: statement] -> [statement]
        _ -> []
      end
    end

    defp quoted(zipper), do: zipper |> Zipper.node() |> Sourceror.to_string() |> Code.string_to_quoted!()
  end
else
  defmodule Mix.Brando.Igniter.SourceUpgrade.TemplateOutput do
    @moduledoc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end

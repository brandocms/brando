defmodule Brando.Blueprint.Forms.Verifier do
  @moduledoc false

  use Spark.Dsl.Verifier

  alias Brando.Blueprint.Forms
  alias Brando.Blueprint.Relations
  alias Brando.Blueprint.SecondaryVerifier.FormInputs
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @many_relation_types [:embeds_many, :entries, :has_many, :many_to_many]
  @one_relation_types [:belongs_to, :embeds_one, :has_one]
  @transformer_asset_types [:image, :video]

  @impl true
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)

    context = %{
      module: module,
      relations: Verifier.get_entities(dsl_state, [:relations]),
      schema_fields: schema_fields(module)
    }

    forms = Verifier.get_entities(dsl_state, [:forms])

    with :ok <- validate_entities(forms, &verify_form(context, &1)) do
      warnings =
        Enum.flat_map(forms, &deprecated_ai_warnings/1) ++
          subform_control_warnings(context, forms) ++ locked_embed_warnings(context, forms)

      case warnings do
        [] -> :ok
        warnings -> {:warn, warnings}
      end
    end
  end

  defp verify_form(context, form) do
    inputs = form_inputs(form)

    with :ok <- verify_static_query(context, form),
         :ok <- verify_unique_inputs(context, form, inputs),
         :ok <- validate_entities(inputs, &verify_input(context, form, &1)),
         :ok <- verify_row_ids(context, form, inputs) do
      validate_entities(form.blocks, &verify_blocks(context, form, &1))
    end
  end

  defp verify_static_query(context, %{query: query} = form) when is_map(query) do
    case Map.fetch(query, :matches) do
      :error -> :ok
      {:ok, matches} when is_map(matches) -> :ok
      {:ok, matches} -> error(context, form, [form.name], "static query :matches must be a map, got #{inspect(matches)}")
    end
  end

  defp verify_static_query(_context, _form), do: :ok

  defp verify_unique_inputs(context, form, inputs) do
    case duplicate_name(inputs) do
      nil ->
        :ok

      name ->
        error(context, form, [form.name, name], "declares form field #{inspect(name)} more than once")
    end
  end

  defp verify_input(context, form, %Forms.Subform{} = subform) do
    with {:ok, relation} <- fetch_subform_relation(context, form, subform),
         :ok <- verify_cardinality(context, form, subform, relation),
         {:ok, related_module} <- fetch_related_schema(context, form, subform, relation),
         :ok <- verify_sub_fields(context, form, subform, related_module),
         :ok <- verify_listing(context, form, subform) do
      verify_transformer(context, form, subform, relation, related_module)
    end
  end

  defp verify_input(context, form, %Forms.Input{} = input) do
    with :ok <- verify_schema_field(context, form, input),
         :ok <- verify_hidden_field(context, form, input),
         :ok <- verify_source_fields(context, form, input),
         :ok <- verify_ai_actions(context, form, input) do
      verify_write_with_ai(context, form, input)
    end
  end

  defp verify_row_ids(context, form, inputs) do
    case rows_without_id(context.module, inputs) do
      [] -> :ok
      [{path, related, input} | _] -> error(context, input, [form.name | path], no_row_id_message(related))
    end
  end

  @doc """
  The inputs among `inputs`, a form's of `schema`, that draw the rows of an
  association whose schema doesn't have `:id` as its primary key, as `{path,
  related schema, input}`. `path` is the field's, with the subform it is in.

  An editor's change is stored by the row it is in, and so are what colleagues
  see of it, what comes back after a reconnect and what a save writes. Nothing
  tells these rows apart, so a form doesn't take them (`require_row_ids!/2`).
  Embedded rows are told by their place.
  """
  @spec rows_without_id(module(), [struct()]) :: [{[atom()], module(), struct()}]
  def rows_without_id(schema, inputs) do
    Enum.flat_map(inputs, fn %{name: name} = input ->
      association = schema.__schema__(:association, name)
      related = loaded_schema(association || schema.__schema__(:embed, name))
      rows? = related != nil and match?(%{relationship: :child}, association)
      own = if rows? and related.__schema__(:primary_key) != [:id], do: [{[name], related, input}], else: []
      nested = if related, do: rows_without_id(related, Map.get(input, :sub_fields) || []), else: []
      own ++ for({path, row, sub_field} <- nested, do: {[name | path], row, sub_field})
    end)
  end

  defp loaded_schema(%{related: related}),
    do: if(Code.ensure_loaded?(related) and function_exported?(related, :__schema__, 1), do: related)

  defp loaded_schema(_none), do: nil

  @doc "`form`, one of `schema`'s, for an editor. Raises when it draws `rows_without_id/2`."
  @spec require_row_ids!(module(), struct()) :: struct()
  def require_row_ids!(schema, form) do
    case rows_without_id(schema, form_inputs(form)) do
      [] ->
        form

      [{path, related, _input} | _] ->
        raise Brando.Exception.BlueprintError,
          message:
            "#{inspect(schema)}: form #{inspect(form.name)}, field #{inspect(Enum.join(path, "."))} " <>
              no_row_id_message(related)
    end
  end

  defp no_row_id_message(related) do
    "draws the rows of #{inspect(related)}, whose primary key is not `:id`. A form tells rows apart by their id. " <>
      "Give the table an `id`: take `primary_key false` out of #{inspect(related)}, and `primary_key: true` off its " <>
      "relations, and add the column in a migration " <>
      "(\"Rows without an `id`\" in the guide on migrating from 0.53 or 0.54 has one)."
  end

  # The top-level inputs are checked while the module compiles
  # (`Brando.Blueprint.SecondaryVerifier.FormInputs`); a subform's only now
  # that its schema is compiled.
  defp verify_sub_field_multi_select(context, path, module, %Forms.Input{type: :multi_select, name: name} = input) do
    with %Ecto.Association.Has{cardinality: :many, related: join_schema} <- module.__schema__(:association, name),
         problem when is_binary(problem) <- FormInputs.multi_select_problem(input, join_schema) do
      error(context, input, path, problem)
    else
      _ -> :ok
    end
  end

  defp verify_sub_field_multi_select(_context, _path, _module, _input), do: :ok

  # `write_with_ai: [from: …]` reads fields as an AI action does. Not checked
  # when it comes from a deprecated `ai:`, whose `context:` never was.
  defp verify_write_with_ai(context, form, %{ai: nil, opts: opts} = input) do
    case Keyword.get(opts || [], :write_with_ai) do
      config when is_list(config) ->
        validate_entities(Keyword.get(config, :from, []), &verify_write_with_ai_source(context, form, input, &1))

      _ ->
        :ok
    end
  end

  defp verify_write_with_ai(_context, _form, _input), do: :ok

  defp verify_write_with_ai_source(context, form, input, field) do
    case ai_source_problem(context, field) do
      nil -> :ok
      problem -> error(context, input, [form.name, input.name], "has write_with_ai reading #{problem}")
    end
  end

  # `ai_actions:` read the fields in `from:`: the schema's own values and its
  # block fields. `:blocks` stands for every block field, so it needs one,
  # whatever the relation is called. Associations and embeds are not text to
  # give a model.
  # Actions from the deprecated `ai:` are not checked: `context:` was never
  # checked, and a Blueprint that compiled before must still compile.
  defp verify_ai_actions(context, form, %{actions: actions} = input) do
    actions
    |> Enum.filter(&(&1.origin == :ai_actions))
    |> validate_entities(fn action ->
      validate_entities(action.from, &verify_ai_action_source(context, form, input, action, &1))
    end)
  end

  defp verify_ai_action_source(context, form, input, action, field) do
    case ai_source_problem(context, field) do
      nil ->
        :ok

      problem ->
        error(context, input, [form.name, input.name], "has ai_actions #{inspect(action.name)} reading #{problem}")
    end
  end

  # Why `field` cannot be read as text for a model, or nil when it can.
  defp ai_source_problem(context, field) do
    cond do
      ai_readable_field?(context.module, field) -> nil
      Enum.any?(context.relations, &(block_relation?(&1) and (field == :blocks or &1.name == field))) -> nil
      MapSet.member?(context.schema_fields, field) -> "#{inspect(field)} in :from, which is not a text or block field"
      true -> "unknown field #{inspect(field)} in :from"
    end
  end

  defp ai_readable_field?(module, field) do
    field in (module.__schema__(:fields) ++ module.__schema__(:virtual_fields)) and
      field not in module.__schema__(:embeds)
  end

  defp block_relation?(relation), do: match?(%Relations.Relation{type: :has_many, opts: %{module: :blocks}}, relation)

  defp verify_schema_field(%{schema_fields: schema_fields} = context, form, input) do
    if MapSet.member?(schema_fields, input.name) do
      :ok
    else
      error(context, input, [form.name, input.name], "references unknown schema field #{inspect(input.name)}")
    end
  end

  defp verify_hidden_field(context, form, %{opts: opts} = input) do
    for option <- [:hidden, :show_if],
        {field, _expected} <- [Keyword.get(opts || [], option)],
        reduce: :ok do
      :ok -> verify_referenced_field(context, form, input, option, field)
      error -> error
    end
  end

  defp verify_source_fields(context, form, %{opts: opts} = input) do
    Keyword.get(opts || [], :source)
    |> List.wrap()
    |> validate_entities(&verify_referenced_field(context, form, input, :source, &1))
  end

  defp verify_referenced_field(%{schema_fields: schema_fields} = context, form, input, option, field)
       when is_atom(field) do
    if MapSet.member?(schema_fields, field) do
      :ok
    else
      error(
        context,
        input,
        [form.name, input.name],
        "has #{inspect(option)} referencing unknown schema field #{inspect(field)}"
      )
    end
  end

  defp verify_referenced_field(context, form, input, option, field) do
    error(
      context,
      input,
      [form.name, input.name],
      "has #{inspect(option)} referencing invalid field #{inspect(field)}"
    )
  end

  defp fetch_subform_relation(%{relations: relations} = context, form, subform) do
    case Enum.find(relations, &(&1.name == subform.name)) do
      nil ->
        error(
          context,
          subform,
          [form.name, subform.name],
          "must reference a declared relation; inputs_for cannot target #{inspect(subform.name)}"
        )

      relation ->
        {:ok, relation}
    end
  end

  defp verify_cardinality(_context, _form, %{component: component}, _relation) when not is_nil(component), do: :ok

  defp verify_cardinality(context, form, subform, relation) do
    valid_types = if subform.cardinality == :many, do: @many_relation_types, else: @one_relation_types

    if relation.type in valid_types do
      :ok
    else
      error(
        context,
        subform,
        [form.name, subform.name],
        "uses cardinality #{inspect(subform.cardinality)} for #{inspect(relation.type)} relation #{inspect(relation.name)}"
      )
    end
  end

  defp fetch_related_schema(context, form, subform, relation) do
    related_module = Map.get(relation.opts, :module)

    if is_atom(related_module) and Code.ensure_loaded?(related_module) and
         function_exported?(related_module, :__schema__, 1) do
      {:ok, related_module}
    else
      error(
        context,
        subform,
        [form.name, subform.name],
        "references relation #{inspect(relation.name)} without a loaded Ecto schema module"
      )
    end
  end

  defp verify_sub_fields(context, form, subform, related_module) do
    related_fields = schema_fields(related_module)

    validate_entities(subform.sub_fields, fn input ->
      cond do
        match?(%Forms.Input{}, input) and Enum.any?(input.actions, &(&1.origin == :ai_actions)) ->
          error(
            context,
            input,
            [form.name, subform.name, input.name],
            "ai_actions work only on top-level inputs, not in inputs_for"
          )

        MapSet.member?(related_fields, input.name) ->
          verify_sub_field(context, form, subform, input, related_fields, related_module)

        true ->
          error(
            context,
            input,
            [form.name, subform.name, input.name],
            "references unknown field #{inspect(input.name)} on #{inspect(related_module)}"
          )
      end
    end)
  end

  defp verify_sub_field(context, form, subform, input, related_fields, related_module) do
    path = [form.name, subform.name, input.name]

    with :ok <- verify_sub_field_visibility(context, form, subform, input, related_fields, related_module),
         :ok <- verify_sub_field_multi_select(context, path, related_module, input) do
      verify_sub_field_entries_sources(context, path, input)
    end
  end

  defp verify_sub_field_entries_sources(context, path, %Forms.Input{type: :entries} = input) do
    case FormInputs.entries_sources_problem(input) do
      nil -> :ok
      problem -> error(context, input, path, problem)
    end
  end

  defp verify_sub_field_entries_sources(_context, _path, _input), do: :ok

  # `hidden: {field, _}` / `show_if: {field, _}` in a subform refer to the
  # row's own fields.
  defp verify_sub_field_visibility(context, form, subform, %{opts: opts} = input, related_fields, related_module) do
    for option <- [:hidden, :show_if],
        {field, _expected} <- [Keyword.get(opts || [], option)],
        reduce: :ok do
      :ok ->
        if is_atom(field) and MapSet.member?(related_fields, field),
          do: :ok,
          else:
            error(
              context,
              input,
              [form.name, subform.name, input.name],
              "has #{inspect(option)} referencing unknown field #{inspect(field)} on #{inspect(related_module)}"
            )

      error ->
        error
    end
  end

  defp verify_listing(context, form, %{style: :listing} = subform) do
    cond do
      subform.cardinality != :many ->
        error(context, subform, [form.name, subform.name], "listing style requires cardinality :many")

      not is_nil(subform.component) ->
        error(context, subform, [form.name, subform.name], "cannot combine listing style with a custom component")

      is_nil(subform.listing) ->
        error(context, subform, [form.name, subform.name], "listing style requires a listing function component")

      true ->
        :ok
    end
  end

  defp verify_listing(_context, _form, _subform), do: :ok

  defp verify_transformer(_context, _form, %{style: style}, _relation, _related_module)
       when not is_tuple(style),
       do: :ok

  defp verify_transformer(context, form, subform, relation, related_module) do
    with :ok <- verify_transformer_relation(context, form, subform, relation),
         :ok <- verify_transformer_component(context, form, subform),
         {:ok, fields} <- transformer_fields(context, form, subform) do
      verify_transformer_assets(context, form, subform, related_module, fields)
    end
  end

  defp verify_transformer_relation(context, form, subform, %{type: type})
       when type not in [:embeds_many, :has_many] do
    error(
      context,
      subform,
      [form.name, subform.name],
      "transformers require a has_many or embeds_many relation, got #{inspect(type)}"
    )
  end

  defp verify_transformer_relation(_context, _form, _subform, _relation), do: :ok

  defp verify_transformer_component(context, form, %{component: component} = subform)
       when not is_nil(component) do
    error(
      context,
      subform,
      [form.name, subform.name],
      "cannot combine transformer style with a custom component"
    )
  end

  defp verify_transformer_component(_context, _form, _subform), do: :ok

  defp transformer_fields(context, form, %{style: {:transformer, fields}} = subform) do
    fields = List.wrap(fields)

    cond do
      fields == [] ->
        error(context, subform, [form.name, subform.name], "transformer requires at least one asset field")

      Enum.uniq(fields) != fields ->
        error(context, subform, [form.name, subform.name], "transformer asset fields must be unique")

      true ->
        {:ok, fields}
    end
  end

  defp verify_transformer_assets(context, form, subform, related_module, fields) do
    if Brando.Blueprint.blueprint?(related_module) do
      fields
      |> Enum.map(&{&1, Brando.Blueprint.Assets.__asset__(related_module, &1)})
      |> verify_resolved_transformer_assets(context, form, subform, related_module)
    else
      error(
        context,
        subform,
        [form.name, subform.name],
        "transformer relation module #{inspect(related_module)} must be a Brando Blueprint"
      )
    end
  end

  defp verify_resolved_transformer_assets(assets, context, form, subform, related_module) do
    case Enum.find(assets, fn {_field, asset} -> is_nil(asset) or asset.type not in @transformer_asset_types end) do
      {field, nil} ->
        error(
          context,
          subform,
          [form.name, subform.name],
          "transformer references unknown asset #{inspect(field)} on #{inspect(related_module)}"
        )

      {field, asset} ->
        error(
          context,
          subform,
          [form.name, subform.name],
          "transformer asset #{inspect(field)} must be an image or video, got #{inspect(asset.type)}"
        )

      nil ->
        verify_unique_transformer_asset_types(assets, context, form, subform)
    end
  end

  defp verify_unique_transformer_asset_types(assets, context, form, subform) do
    types = Enum.map(assets, fn {_field, asset} -> asset.type end)

    if Enum.uniq(types) == types do
      :ok
    else
      error(
        context,
        subform,
        [form.name, subform.name],
        "transformer accepts at most one image field and one video field"
      )
    end
  end

  defp verify_blocks(context, form, block_input) do
    relation = Enum.find(context.relations, &(&1.name == block_input.name))

    cond do
      not match?(%Relations.Relation{type: :has_many, opts: %{module: :blocks}}, relation) ->
        error(
          context,
          block_input,
          [form.name, block_input.name],
          "blocks input must reference a has_many relation with `module: :blocks`"
        )

      not context.module.has_trait(Brando.Trait.Blocks) ->
        error(
          context,
          block_input,
          [form.name, block_input.name],
          "blocks input requires the Brando.Trait.Blocks trait"
        )

      true ->
        verify_hidden_field(context, form, block_input)
    end
  end

  # Virtual fields too: a form may carry one (a hidden input the changeset
  # reads back), and Ecto lists those apart from `:fields`.
  defp schema_fields(module) do
    module
    |> then(
      &(&1.__schema__(:fields) ++
          &1.__schema__(:virtual_fields) ++ &1.__schema__(:associations) ++ &1.__schema__(:embeds))
    )
    |> MapSet.new()
  end

  defp subform_control_warnings(%{module: module, relations: relations}, forms) do
    for {relation, missing, subform} <- missing_subform_controls(relations, Enum.flat_map(forms, &form_inputs/1)) do
      {subform_control_message(module, relation, missing), Entity.anno(subform)}
    end
  end

  @doc """
  The many-subforms among `inputs` that cannot reorder or remove their rows,
  as `{relation, missing, subform}`, one per relation: `missing` lists the
  options of `[:sort_param, :drop_param]` the relation has not set.

  A many-subform reorders and removes rows through its relation's
  `sort_param` and `drop_param`; without one the cast drops the change, and
  the subform leaves its control out (`BrandoAdmin.Components.Form.Subform`).
  A transformer subform or one a custom `component` draws has its own
  controls. The form's compile warning, `mix brando.migrate55` and
  `mix brando.doctor` read this rule.
  """
  @spec missing_subform_controls([Relations.Relation.t()], [struct()]) ::
          [{Relations.Relation.t(), [:sort_param | :drop_param], struct()}]
  def missing_subform_controls(relations, inputs) do
    for %Forms.Subform{cardinality: :many, name: name, component: nil} = subform <- inputs,
        not match?({:transformer, _}, subform.style),
        relation = Enum.find(relations, &(&1.name == name)),
        missing = missing_controls(relation),
        missing != [] do
      {relation, missing, subform}
    end
    |> Enum.uniq_by(fn {relation, _missing, _subform} -> relation.name end)
  end

  defp missing_controls(%{type: type, opts: opts}) when type in [:embeds_many, :has_many] do
    if type == :embeds_many or Map.get(opts, :cast) == true,
      do: Enum.reject([:sort_param, :drop_param], &Map.has_key?(opts, &1)),
      else: []
  end

  defp missing_controls(_relation), do: []

  @doc """
  The relations among `relations` that a many-subform among `inputs` reorders
  and removes rows through, whether or not they set `sort_param` and
  `drop_param`: the relations `missing_subform_controls/2` reads.
  """
  @spec many_subform_relations([Relations.Relation.t()], [struct()]) :: [Relations.Relation.t()]
  def many_subform_relations(relations, inputs) do
    for {relation, _missing, _subform} <-
          missing_subform_controls(Enum.map(relations, &without_controls/1), inputs),
        do: Enum.find(relations, &(&1.name == relation.name))
  end

  defp without_controls(relation), do: %{relation | opts: Map.drop(relation.opts, [:sort_param, :drop_param])}

  @doc """
  The `many_subform_relations/2` whose removed rows raise on save: a removed
  row goes through the relation's `on_replace`, which a `has_many` without
  one takes from Ecto, `:raise` (Brando gives an `embeds_many` `:delete`).
  """
  @spec raising_removals([Relations.Relation.t()], [struct()]) :: [Relations.Relation.t()]
  def raising_removals(relations, inputs) do
    relations
    |> many_subform_relations(inputs)
    |> Enum.filter(fn %{type: type, opts: opts} -> Map.get(opts, :on_replace, type == :has_many && :raise) == :raise end)
  end

  @doc """
  The options that give relation `name` the `missing` controls, as Brando
  names their params: `[sort_param: :sort_links_ids, drop_param: :drop_links_ids]`.
  """
  @spec subform_control_options([:sort_param | :drop_param], atom()) :: keyword(atom())
  def subform_control_options(missing, name) do
    for option <- missing do
      case option do
        :sort_param -> {:sort_param, :"sort_#{name}_ids"}
        :drop_param -> {:drop_param, :"drop_#{name}_ids"}
      end
    end
  end

  defp subform_control_message(module, %{name: name, type: type}, missing) do
    options =
      Enum.map_join(subform_control_options(missing, name), ", ", fn {key, value} -> "#{key}: #{inspect(value)}" end)

    lost =
      Enum.map_join(missing, " or ", fn
        :sort_param -> "reorder"
        :drop_param -> "remove"
      end)

    "#{inspect(module)}: inputs_for #{inspect(name)} cannot #{lost} its rows: " <>
      "relation #{inspect(name)}, #{inspect(type)} has no #{Enum.join(missing, " or ")}, so the subform leaves " <>
      "that control out. Add `#{options}` to `relation #{inspect(name)}, #{inspect(type)}`."
  end

  defp locked_embed_warnings(%{module: module, relations: relations}, forms) do
    for {relation, names, subform} <- unmatched_locked_embeds(relations, Enum.flat_map(forms, &form_inputs/1)) do
      {unmatched_locked_message(module, relation, names), Entity.anno(subform)}
    end
  end

  @doc """
  The subforms among `inputs` over an `embeds_many` whose rows have no id
  (`@primary_key false`), with the inputs in them that a form locks for
  someone (`readonly:` or `disabled:`), as `{relation, [input name],
  subform}`, one per relation, with the inputs every subform over it locks.
  A save keeps a locked input in a row as the server gives it by matching
  the row to its stored one by id
  (`BrandoAdmin.Components.Form.LockedFields.lock_rows/4`): these rows have
  none, so their locked inputs are display only. An embedded schema that
  is not loaded is left out: the form's compile warning runs once the
  project's modules are compiled (Spark's `@after_verify`), so it sees one
  that compiles with it. `mix brando.doctor` reads the same rule, also for
  a Blueprint that did not compile again after its embedded schema changed.
  """
  @spec unmatched_locked_embeds([Relations.Relation.t()], [struct()]) ::
          [{Relations.Relation.t(), [atom()], struct()}]
  def unmatched_locked_embeds(relations, inputs) do
    for %Forms.Subform{name: name, sub_fields: sub_fields} = subform <- inputs,
        %{type: :embeds_many, opts: %{module: related}} = relation <- [Enum.find(relations, &(&1.name == name))],
        Code.ensure_loaded?(related) and function_exported?(related, :__schema__, 1),
        related.__schema__(:primary_key) == [],
        names = for(%Forms.Input{name: input, opts: opts} <- sub_fields, locks?(opts), do: input),
        names != [] do
      {relation, names, subform}
    end
    |> Enum.group_by(fn {relation, _names, _subform} -> relation.name end)
    |> Enum.map(fn {_name, [{relation, _names, subform} | _] = found} ->
      {relation, found |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq(), subform}
    end)
  end

  defp locks?(opts) when is_list(opts),
    do: Enum.any?([:readonly, :disabled], &(Keyword.get(opts, &1) in [true, :unless_superuser]))

  defp locks?(_opts), do: false

  defp unmatched_locked_message(module, %{name: name, opts: %{module: related}}, names) do
    "#{inspect(module)}: inputs_for #{inspect(name)} locks #{Enum.map_join(names, ", ", &inspect/1)}, " <>
      "but a save cannot keep a locked value in its rows: #{inspect(related)} has no primary key, " <>
      "so a row cannot be told from another once rows are reordered or removed. Give #{inspect(related)} " <>
      "an id, or leave the input unlocked."
  end

  # `ai:` on an input is deprecated: a warning at the input, with the
  # `ai_actions:` it runs as and should be written as, or why it does nothing.
  defp deprecated_ai_warnings(form) do
    top_level =
      for %Forms.Input{ai: ai} = input <- form_inputs(form), not is_nil(ai), built_in?(input) do
        {deprecated_ai_message(input), Entity.anno(input)}
      end

    nested =
      for %Forms.Subform{sub_fields: sub_fields} <- form_inputs(form),
          %Forms.Input{ai: ai} = input <- sub_fields || [],
          not is_nil(ai),
          built_in?(input) do
        {"input #{inspect(input.name)} in inputs_for has `ai:`, which is deprecated and does nothing there. Remove it.",
         Entity.anno(input)}
      end

    top_level ++ nested
  end

  # A custom component (`{:live_component, module}`, a function) gets `ai:`
  # in its options as before, and may read it: no warning.
  defp built_in?(%Forms.Input{type: type}), do: is_atom(type)

  @subject "has `ai:`, which is deprecated and will be removed"

  defp deprecated_ai_message(%Forms.Input{type: :rich_text, name: name, ai: ai, opts: opts}) do
    converted = Forms.WriteWithAI.from_ai(ai)

    if opts[:write_with_ai] == converted do
      gives = if Keyword.take(converted, [:prompt, :model]) != [], do: ", with its instructions and model", else: ""

      [
        "input #{inspect(name)} #{@subject}. On a rich text input it turns on Write with AI#{gives}, and Write with AI is off unless the input asks for it. Write it as:",
        indent(Forms.WriteWithAI.to_source(converted)),
        dropped_options_note("write_with_ai:", Keyword.take(converted, Forms.AIAction.request_opt_keys()))
      ]
      |> Enum.filter(& &1)
      |> Enum.join("\n\n")
    else
      "input #{inspect(name)} #{@subject}. `write_with_ai:` is set, so it is ignored. Remove it."
    end
  end

  defp deprecated_ai_message(%Forms.Input{name: name, type: type, ai: ai, actions: actions}) do
    subject = "input #{inspect(name)} #{@subject}"

    case Enum.find(actions, &(&1.origin == :ai)) do
      %Forms.AIAction{} = action ->
        [
          "#{subject}. It runs as the AI action \"Generate\", whose result the editor reviews before it reaches the field. Write it as:",
          indent(Forms.AIAction.to_source(action)),
          action.from == [] &&
            "Add `from:` with the fields the prompt reads: `ai_actions:` requires them, and `ai:` named none in `context:`.",
          dropped_options_note("ai_actions:", action.request_opts)
        ]
        |> Enum.filter(& &1)
        |> Enum.join("\n\n")

      nil ->
        "#{subject}. #{ignored_reason(type, name, ai, actions)} Remove it."
    end
  end

  defp ignored_reason(type, name, ai, actions) do
    cond do
      not Forms.AIAction.takes_actions?(type, name) -> "It does nothing on a #{inspect(type)} input."
      Enum.any?(actions, &(&1.name == :generate)) -> "`ai_actions:` already has a :generate action, so it is ignored."
      is_nil(Forms.AIAction.generate(ai, :ai)) -> "It has no prompt, so it does nothing."
      true -> "It does nothing."
    end
  end

  defp dropped_options_note(_option, []), do: nil

  defp dropped_options_note(option, opts) do
    keys = opts |> Keyword.keys() |> Enum.map_join(", ", &"`#{&1}`")

    "`#{option}` takes no #{keys}: set API keys under `providers:` and request options under `default_opts:` in `config :brando, Brando.AI`. Until `ai:` is removed, they are kept."
  end

  defp indent(source), do: source |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))

  @doc "The inputs of `form`, from each fieldset of each tab."
  def form_inputs(form) do
    for tab <- form.tabs,
        fieldset <- tab.fields,
        input <- fieldset.fields,
        do: input
  end

  defp duplicate_name(entities) do
    entities
    |> Enum.map(& &1.name)
    |> Enum.frequencies()
    |> Enum.find_value(fn
      {name, count} when count > 1 -> name
      _ -> nil
    end)
  end

  defp validate_entities(entities, validator) do
    Enum.reduce_while(entities, :ok, fn entity, :ok ->
      case validator.(entity) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp error(%{module: module}, entity, path, message) do
    {:error,
     DslError.exception(
       module: module,
       path: [:forms | path],
       location: Entity.anno(entity),
       message: message
     )}
  end
end

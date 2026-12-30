defmodule BrandoAdmin.Components.Form.Rows.Grants do
  @moduledoc """
  Which lists and which of their inputs a form has, and what its editor may
  do with each (`access/2`).

  An entry's lists are its embeds and the associations its form can write:
  those the Blueprint casts, and those a form draws. A one-to-one relation is
  a list of at most one row, and so is a gallery field, whose row is the
  gallery and has a list of its pictures. The blocks and an entry's alternates
  are not among them. A list is the same on every form of the schema, whatever
  draws it: an inline subform, a transformer, a picker or a component of the
  site's own.
  """

  alias Brando.Blueprint.Forms.Subform
  alias Brando.Blueprint.Relations
  alias Brando.Blueprint.Sensitive
  alias Brando.EditSession.Rows
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.LockedFields
  alias Ecto.Association

  # What Brando sets on a stored row, and its place in a sequenced relation
  @system ~w(creator_id updated_by_id inserted_at updated_at edited_at content_modified_at deleted_at)a

  defstruct lists: %{}, offered: [], superuser?: false

  @doc "What Brando sets on a stored record, some of it with each cast."
  def stamps, do: @system

  @doc "The entry's lists by field, as `blueprint` (a form of `schema`) draws them."
  def lists(schema, blueprint) do
    drawn = inputs(blueprint)
    all = schema |> forms(blueprint) |> Enum.flat_map(&inputs/1)

    for field <- row_fields(schema, Enum.map(all, & &1.name)), into: %{} do
      input = Enum.find(drawn, &(&1.name == field))
      {field, list(schema, field, input, Enum.filter(all, &(&1.name == field)), is_nil(blueprint), {[], []})}
    end
  end

  @doc "Whether `field`, which a form of `schema` draws, is one of those lists: its rows have an id, or are embedded."
  def list?(schema, field), do: field in row_fields(schema, [field])

  @doc "The associations of `schema` that are none of them, as nothing tells their rows apart."
  def unlisted(schema) do
    for field <- schema.__schema__(:associations),
        %{relationship: :child, related: related} <- [schema.__schema__(:association, field)],
        related.__schema__(:primary_key) != [:id],
        do: field
  end

  defp row_fields(schema, drawn) do
    schema.__schema__(:embeds) ++
      Enum.filter(schema.__schema__(:associations), &rows?(schema, &1, drawn)) ++ Rows.galleries(schema)
  end

  # A row is told by its id
  defp rows?(schema, field, drawn) do
    case schema.__schema__(:association, field) do
      %kind{related: related} when kind in [Association.Has, Association.ManyToMany] ->
        related.__schema__(:primary_key) == [:id] and (casts?(schema, field) or field in drawn)

      _ ->
        false
    end
  end

  # Whether the schema's own changeset takes the rows
  defp casts?(schema, field) do
    match?(%{type: :entries}, relation(schema, field)) or match?(%{opts: %{cast: true}}, relation(schema, field)) or
      schema.__schema__(:embed, field) != nil or field in Rows.galleries(schema)
  end

  # A plain Ecto schema has no Blueprint relations
  defp relation(schema, field),
    do: if(function_exported?(schema, :__naming__, 0), do: Relations.__relation__(schema, field))

  # `everywhere` are the inputs of every form that has the list, `above` the
  # schemas of the rows around it, as a tree's rows hold rows of their own kind,
  # and `inputs` the inputs those rows are drawn by
  defp list(schema, field, input, everywhere, any?, {above, inputs_above}) do
    relation = schema.__schema__(:embed, field) || schema.__schema__(:association, field)
    %{related: related, cardinality: cardinality, on_replace: on_replace} = relation
    sub_fields = sub_fields(input)
    declared = Enum.flat_map(everywhere, &sub_fields/1)
    # A component of the site's own draws the rows: any column can be one of its inputs
    any? = any? or (input != nil and (not match?(%Subform{}, input) or input.component != nil))
    stored = stored_columns(relation)
    inputs = Map.new(sub_fields, &{column(related, &1.name), &1})
    around = List.wrap(input) ++ inputs_above

    %{
      schema: related,
      field: field,
      kind: kind(relation),
      casts?: casts?(schema, field),
      cardinality: cardinality,
      on_replace: on_replace,
      marks?: marks?(related),
      offered?: any? or input != nil,
      any?: any?,
      numbered?: SubformHelpers.numbered?(input),
      inputs: inputs,
      conditions: conditions(related, sub_fields),
      declared: MapSet.new(declared, &column(related, &1.name)),
      # What a row's cast takes. `:marked_as_deleted` says that the row goes.
      columns: stored ++ virtual_columns(relation),
      stored: stored,
      pick: pick(schema, field, everywhere),
      around: around,
      nested: nested_lists(relation, inputs, declared, any?, {[schema | above], around}),
      sort: control_param(schema, field, :sort_param),
      drop: control_param(schema, field, :drop_param)
    }
  end

  # Whether a row's own changeset can say that the row goes
  # (`@allow_mark_as_deleted`)
  defp marks?(schema),
    do: function_exported?(schema, :__allow_mark_as_deleted__, 0) and schema.__allow_mark_as_deleted__()

  # A transformer's own media fields are inputs of its cards too
  defp sub_fields(%Subform{style: {:transformer, media}, sub_fields: inputs}) do
    declared = Enum.map(inputs, & &1.name)
    inputs ++ for(name <- List.wrap(media), name not in declared, do: %{name: name, type: :media, opts: []})
  end

  defp sub_fields(%Subform{sub_fields: inputs}), do: inputs
  defp sub_fields(_), do: []

  # The row of a many_to_many is the entry it points to, and has no inputs here
  defp kind(%Association.ManyToMany{}), do: :links
  defp kind(%Association.BelongsTo{}), do: :gallery
  defp kind(%Association.Has{}), do: :assoc
  defp kind(_), do: :embed

  defp stored_columns(%Association.ManyToMany{}), do: []
  defp stored_columns(%Association.BelongsTo{}), do: [:config_target]

  # Whoever put a picture in a gallery is its creator, whoever saves it
  defp stored_columns(%Association.Has{related: GalleryObject}), do: [:image_id, :video_id, :creator_id, :config]

  defp stored_columns(%Association.Has{related: related, related_key: owner}) do
    skipped = [:id, owner | @system] ++ related.__schema__(:embeds) ++ gallery_keys(related)
    skipped = if sequenced?(related), do: [:sequence | skipped], else: skipped
    related.__schema__(:fields) -- skipped
  end

  defp stored_columns(%{related: related}) do
    related.__schema__(:fields) --
      (related.__schema__(:primary_key) ++ related.__schema__(:embeds) ++ gallery_keys(related))
  end

  # A gallery is a list, and its key follows from it
  defp gallery_keys(schema), do: Enum.map(Rows.galleries(schema), &schema.__schema__(:association, &1).owner_key)

  defp virtual_columns(%{related: related}) when related in [Gallery, GalleryObject], do: []
  defp virtual_columns(%Association.ManyToMany{}), do: []
  defp virtual_columns(%{related: related}), do: related.__schema__(:virtual_fields) -- [:marked_as_deleted]

  defp sequenced?(schema),
    do: function_exported?(schema, :has_trait, 1) and schema.has_trait(Brando.Trait.Sequenced)

  # The column that says what a pick points to. Two rows of the list never
  # point to the same.
  defp pick(schema, field, everywhere) do
    if match?(%{type: :entries}, relation(schema, field)),
      do: :identifier_id,
      else: Enum.find_value(everywhere, &picked_by/1)
  end

  defp picked_by(%{type: :multi_select, opts: opts}), do: opts[:relation_key]
  defp picked_by(%{type: :entries}), do: :identifier_id
  defp picked_by(_), do: nil

  # The lists in a row: those its own changeset casts
  defp nested_lists(%Association.ManyToMany{}, _, _, _, _), do: %{}

  defp nested_lists(%{related: related}, inputs, declared, any?, {schemas, _} = above) do
    for field <- row_fields(related, []), into: %{} do
      spec = if related not in schemas, do: nested_list(related, field, inputs, declared, any?, above)
      {field, spec || :tree}
    end
  end

  defp nested_list(schema, field, inputs, declared, any?, above),
    do: list(schema, field, inputs[field], Enum.filter(declared, &(&1.name == field)), any?, above)

  @doc "The list at the address `list`: a nested one is drawn by the input its rows have for it."
  def spec(lists, list) do
    [field | nested] = Rows.shape(list)
    Enum.reduce(nested, lists[field], &spec_in(&2, &1))
  end

  @doc "The list that the rows of `parent` have in `field`."
  def spec_in(nil, _), do: nil

  def spec_in(parent, field) do
    case parent.nested do
      %{^field => :tree} -> nested_list(parent.schema, field, parent.inputs, [], parent.any?, {[], parent.around})
      %{^field => spec} -> spec
      _ -> nil
    end
  end

  @doc "The fields of a row that hold lists."
  def nested(spec), do: Map.keys(spec.nested)

  # The options that can hide a column's inputs, for those that can be hidden.
  # Two inputs that are never shown together can write one column.
  defp conditions(schema, sub_fields) do
    sub_fields
    |> Enum.group_by(&column(schema, &1.name), &(Map.get(&1, :opts) || []))
    |> Map.filter(fn {_, opts} -> Enum.all?(opts, &conditional?/1) end)
  end

  defp conditional?(opts), do: is_tuple(opts[:hidden]) or is_function(opts[:hidden], 1) or is_tuple(opts[:show_if])

  # A media input names its relation, and writes the foreign key. A gallery's
  # names the list.
  defp column(schema, name) do
    case schema.__schema__(:association, name) do
      %Association.BelongsTo{owner_key: key} -> if(name in Rows.galleries(schema), do: name, else: key)
      _ -> name
    end
  end

  @doc "The name of the param of `kind`, `:sort_param` or `:drop_param`, of the relation `field`."
  # Plain schemas have no Blueprint relations, and default names
  def control_param(schema, field, kind) do
    opts =
      case relation(schema, field) do
        %{opts: %{} = opts} -> opts
        _ -> %{}
      end

    opts |> Map.get(kind, "#{String.replace_suffix(to_string(kind), "_param", "")}_#{field}_ids") |> to_string()
  end

  def new(lists, offered, superuser?), do: %__MODULE__{lists: lists, offered: offered, superuser?: superuser?}

  @doc "The fields whose lists `blueprint` lets this editor change."
  def offered(lists, locked, frontend) do
    for {field, %{offered?: true}} <- lists,
        field not in locked,
        is_nil(frontend) or frontend[:input] == field,
        do: field
  end

  @doc """
  What this editor may do with the register `key`:

    * `:write`: the form has the input, open, or may add and move the rows;
    * `:server`: a column no form has an input for, which a component or the
      server writes beside one;
    * `:locked`: the input is locked for this editor;
    * `:foreign`: only another form has the list or the input;
    * `:private`: a value that stays in the form it was typed in;
    * `:unknown`: no such list or column.
  """
  def access(grants, {kind, list, _, name}) do
    spec = spec(grants.lists, list)

    cond do
      is_nil(spec) -> :unknown
      hd(list) not in grants.offered or not spec.offered? -> :foreign
      Enum.any?(spec.around, &LockedFields.locked_input?(&1, grants.superuser?)) -> :locked
      kind != :leaf -> :write
      true -> column_access(grants, spec, Rows.column(name))
    end
  end

  defp column_access(grants, spec, column) do
    input = spec.inputs[column]

    cond do
      column not in spec.columns -> :unknown
      Sensitive.field?(spec.schema, column) or match?(%{type: :password}, input) -> :private
      input -> if(LockedFields.locked_input?(input, grants.superuser?), do: :locked, else: :write)
      spec.any? -> :write
      true -> if(MapSet.member?(spec.declared, column), do: :foreign, else: :server)
    end
  end

  @doc """
  Whether a register another editor's session holds reaches this form. The
  value an added row starts with is the server's: every editor of the row
  has it. An input's lock or absence keeps out what someone typed in it.
  """
  def visible?(grants, key, %{operation: op}) do
    case access(grants, key) do
      access when access in [:write, :server] -> true
      access when access in [:locked, :foreign] -> op.source == :default and hd(elem(key, 1)) in grants.offered
      _ -> false
    end
  end

  @doc """
  The rich text inputs of every form's lists, as the session checks them
  (`Text.rich?/2`). A variable of any type can become one of rich text.
  """
  def rich(schema, blueprint) do
    drawn = schema |> forms(blueprint) |> Enum.flat_map(&inputs/1)

    for %{name: field} = input <- drawn,
        list?(schema, field),
        name <- rich_columns(schema, field, input),
        uniq: true,
        do: {:leaf, [field], name}
  end

  defp rich_columns(schema, field, input) do
    case schema.__schema__(:association, field) do
      %{related: Brando.Content.Var} -> [:value]
      _ -> for(%{type: :rich_text, name: name} <- sub_fields(input), do: name)
    end
  end

  defp forms(schema, blueprint) do
    if function_exported?(schema, :__forms__, 0), do: schema.__forms__(), else: List.wrap(blueprint)
  end

  defp inputs(%{tabs: tabs}) do
    for tab <- tabs,
        fieldset <- tab.fields,
        %{name: name} = input when name != nil <- Map.get(fieldset, :fields, []),
        do: input
  end

  defp inputs(_), do: []
end

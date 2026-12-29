defmodule BrandoAdmin.Components.Form.Rows.Grants do
  @moduledoc """
  Which lists and which of their inputs a form has, and what its editor may
  do with each (`access/2`). An entry's embedded rows are the lists: a
  one-to-one embed is a list of at most one row.

  An embed some form of the schema draws with a transformer is not among
  them, on any form: its component owns the rows.
  """

  alias Brando.Blueprint.Forms.Subform
  alias Brando.Blueprint.Sensitive
  alias Brando.EditSession.Rows
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.PendingRows

  defstruct lists: %{}, offered: [], superuser?: false

  @doc "The entry's lists by field, as `blueprint` (a form of `schema`) draws them."
  def lists(schema, blueprint) do
    forms = forms(schema, blueprint)
    drawn = inputs(blueprint)
    transformed = for form <- forms, {name, _, _} <- form.transformers, do: name

    for field <- schema.__schema__(:embeds), field not in transformed, into: %{} do
      input = Enum.find(drawn, &(&1.name == field))
      declared = for form <- forms, %Subform{name: ^field, sub_fields: inputs} <- inputs(form), input <- inputs, do: input
      {field, list(schema, field, input, declared, is_nil(blueprint))}
    end
  end

  defp list(schema, field, input, declared, any?) do
    %{related: related, cardinality: cardinality, on_replace: on_replace} = schema.__schema__(:embed, field)
    [sort, drop] = PendingRows.control_params(schema, field)
    sub_fields = if match?(%Subform{}, input), do: input.sub_fields, else: []
    stored = related.__schema__(:fields) -- (related.__schema__(:primary_key) ++ related.__schema__(:embeds))

    %{
      schema: related,
      field: field,
      cardinality: cardinality,
      on_replace: on_replace,
      offered?: any? or input != nil,
      # A component of the site's own draws the rows: any column can be one of its inputs
      any?: any? or (input != nil and (not match?(%Subform{}, input) or input.component != nil)),
      inputs: Map.new(sub_fields, &{column(related, &1.name), &1}),
      conditions: conditions(related, sub_fields),
      declared: MapSet.new(declared, &column(related, &1.name)),
      # What a row's cast takes. `:marked_as_deleted` says that the row goes.
      columns: stored ++ (related.__schema__(:virtual_fields) -- [:marked_as_deleted]),
      stored: stored,
      sort: sort,
      drop: drop
    }
  end

  @doc "The list at the address `list`: a nested one is drawn by the input its rows have for it."
  def spec(lists, list) do
    [field | nested] = Rows.shape(list)
    Enum.reduce(nested, lists[field], &nested(&2, &1))
  end

  defp nested(nil, _), do: nil

  defp nested(parent, field) do
    if field in parent.schema.__schema__(:embeds) do
      input = parent.inputs[field]
      spec = list(parent.schema, field, input, [], parent.any?)
      if input, do: spec, else: %{spec | offered?: parent.any?}
    end
  end

  # The options that can hide a column's inputs, for those that can be hidden.
  # Two inputs that are never shown together can write one column.
  defp conditions(schema, sub_fields) do
    sub_fields
    |> Enum.group_by(&column(schema, &1.name), &(Map.get(&1, :opts) || []))
    |> Map.filter(fn {_, opts} -> Enum.all?(opts, &conditional?/1) end)
  end

  defp conditional?(opts), do: is_tuple(opts[:hidden]) or is_function(opts[:hidden], 1) or is_tuple(opts[:show_if])

  # A media input names its relation, and writes the foreign key.
  defp column(schema, name) do
    case schema.__schema__(:association, name) do
      %Ecto.Association.BelongsTo{owner_key: key} -> key
      _ -> name
    end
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

  @doc "The rich text inputs of every form's lists, as the session checks them (`Text.rich?/2`)."
  def rich(schema, blueprint) do
    embeds = schema.__schema__(:embeds)

    for form <- forms(schema, blueprint),
        %Subform{name: field, sub_fields: inputs} when field != nil <- inputs(form),
        field in embeds,
        %{type: :rich_text, name: name} <- inputs,
        uniq: true,
        do: {:leaf, [field], name}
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

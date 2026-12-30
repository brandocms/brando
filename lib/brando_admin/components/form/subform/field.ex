defmodule BrandoAdmin.Components.Form.Subform.Field do
  @moduledoc false
  use BrandoAdmin, :component
  # use Phoenix.HTML

  alias BrandoAdmin.Components.Form.FieldState
  alias BrandoAdmin.Components.Form.Primitives

  # prop inputs, :list
  # prop cells, :list — what `FieldState.inputs/2` gives for them, where the
  #   subform has it already
  # prop input, :map
  # prop sub_form, :form
  # prop current_user, :any
  # prop label, :string
  # prop instructions, :string
  # prop placeholder, :string
  # prop cardinality, :atom
  # prop read_generation, :integer — not read here: the subform passes it so
  #   that a change draws its rows, and their inputs, again (`Subform`)

  # The inputs_for slot marks every prop changed, including the row's
  # path and the user. Put them in the keyed values too, so only a real
  # change to them redraws the other cells.
  def list(assigns) do
    cells = assigns[:cells] || FieldState.inputs(assigns.sub_form, assigns.inputs)
    row = Map.drop(assigns, [:__changed__, :sub_form, :inputs, :cells])
    cells = for {index, input, state} <- cells, do: {index, input, state, row}
    assigns = assigns |> assign(:cells, cells) |> Map.put(:current_form, assigns.sub_form)

    ~H"""
    <.render
      :for={{index, input, state, row} <- @cells}
      :key={index}
      input={input}
      state={state}
      sub_form={@current_form}
      {row}
    />
    """
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:label, fn -> nil end)
      |> assign_new(:placeholder, fn -> nil end)
      |> assign_new(:instructions, fn -> nil end)
      |> assign_new(:subform_id, fn -> nil end)
      |> assign_new(:table, fn -> false end)
      |> assign_new(:state, fn -> FieldState.for_input(assigns.sub_form, assigns.input) end)
      |> assign(:field, assigns.sub_form[assigns.input.name])

    assigns = assign(assigns, :opts, input_opts(assigns.input, assigns.table))

    ~H"""
    <%!-- A table row keeps the cell of a field hidden by `show_if`, so the
          columns after it stay under their headings. --%>
    <div
      :if={@table && @state.hidden?}
      class="brando-input"
      data-component={Primitives.data_component(@input.type)}
      data-hidden
    >
    </div>
    <Primitives.input
      :if={not @state.hidden?}
      id={"#{@sub_form.id}-input-#{@cardinality}-#{@input.name}"}
      field={@field}
      label={@label}
      instructions={@instructions}
      placeholder={@placeholder}
      parent_form_id={@parent_form_id}
      subform_id={@subform_id}
      path={@path}
      opts={@opts}
      type={@input.type}
      current_user={@current_user}
    />
    """
  end

  @media_types [:image, :file, :video]

  # A media field in a table row is one line, with its actions behind a menu
  defp input_opts(%{type: type, opts: opts}, true) when type in @media_types,
    do: Keyword.put_new(opts, :presentation, :line)

  defp input_opts(%{opts: opts}, _table), do: opts
end

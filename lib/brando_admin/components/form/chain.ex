defmodule BrandoAdmin.Components.Form.Chain do
  @moduledoc """
  A list for a function component that draws the first and calls itself with the
  rest, in place of a loop.

  LiveView has the templates of a live component from the one of its kind before
  it, but for those of a loop in it (`:for`, `inputs_for`): they go to the browser
  again with each component. In an entry with a hundred rows or blocks that is a
  good part of what the page is sent.

  It looks into maps for what has changed, not into lists, so the rest is a map in
  the map. Where an edit changes one of many, read `@chain.first` and `@chain.rest`
  in the template itself (`Subform.Field.cells/1`): then only what has changed is
  drawn. What a slot gets from `each/1` or `inputs_for/1` is drawn whole, as it is
  in a loop of LiveView's own `inputs_for`.
  """

  use Phoenix.Component, global_prefixes: []

  alias Phoenix.HTML.Form
  alias Phoenix.HTML.FormField
  alias PolymorphicEmbed.HTML.Helpers

  @persistent_id "_persistent_id"

  def new(list), do: list |> Enum.reverse() |> Enum.reduce(nil, &%{first: &1, rest: &2})

  attr :chain, :map, required: true, doc: "what `new/1` gives: nil for an empty list"
  slot :inner_block, required: true

  def each(assigns), do: next(assigns)

  defp next(assigns) do
    ~H"""
    <%= if @chain do %>
      {render_slot(@inner_block, @chain.first)}
      <.next :if={@chain.rest} chain={@chain.rest} inner_block={@inner_block} />
    <% end %>
    """
  end

  attr :field, FormField, required: true
  slot :inner_block, required: true

  @doc "LiveView's `inputs_for`, without its loop."
  def inputs_for(assigns) do
    assigns = assign(assigns, :chain, assigns.field |> forms() |> new())

    ~H"""
    <.each :let={form} chain={@chain}>
      <.hidden inputs={for {name, value} <- hidden_inputs(form), do: {nil, name, value}} />
      {render_slot(@inner_block, form)}
    </.each>
    """
  end

  attr :field, FormField, required: true
  slot :inner_block, required: true

  @doc "`polymorphic_embed_inputs_for`, without its loop."
  def polymorphic_embed_inputs_for(
        %{field: %{field: field, form: %{source: source, options: options} = parent}} = assigns
      ) do
    forms = Helpers.to_form(source, parent, field, Keyword.take(options, [:multipart]))
    assigns = assign(assigns, :chain, forms |> with_ids(parent, field) |> new())

    ~H"""
    <.each :let={form} chain={@chain}>
      <.hidden inputs={for {name, value} <- form.hidden, do: {Form.input_id(form, name), Form.input_name(form, name), value}} />
      {render_slot(@inner_block, form)}
    </.each>
    """
  end

  # Not in the slot itself, where LiveView sends them again with every edit
  defp hidden(assigns) do
    ~H"""
    <input :for={{id, name, value} <- @inputs} type="hidden" id={id} name={name} value={value} />
    """
  end

  @doc "The forms LiveView's `inputs_for` makes of a field, with its ids and names."
  def forms(%FormField{field: field, form: %{impl: impl, source: source, options: options} = parent}) do
    source
    |> impl.to_form(parent, field, Keyword.take(options, [:multipart]))
    |> Enum.with_index(&%{&1 | index: &2})
    |> with_ids(parent, field)
  end

  # Each has the id LiveView knows it by
  defp with_ids(forms, parent, field) do
    seen = for %{params: %{@persistent_id => id}} <- forms, into: MapSet.new(), do: id

    {forms, _seen} =
      Enum.map_reduce(forms, seen, fn form, seen ->
        id = form.params[@persistent_id] || next_id(MapSet.size(seen), seen)

        form = %{
          form
          | id: "#{parent.id}_#{field}_#{id}",
            params: Map.put(form.params, @persistent_id, id),
            hidden: [{@persistent_id, id} | form.hidden]
        }

        {form, MapSet.put(seen, id)}
      end)

    forms
  end

  defp next_id(number, seen) do
    id = to_string(number)
    if id in seen, do: next_id(number + 1, seen), else: id
  end

  @doc "The `{name, value}` pairs of the hidden inputs `inputs_for` has before its slot."
  def hidden_inputs(%Form{} = form) do
    for {field, values} <- form.hidden, value <- List.wrap(values) do
      name = Form.input_name(form, field)
      {if(is_list(values), do: name <> "[]", else: name), value}
    end
  end
end

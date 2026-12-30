defmodule BrandoAdmin.Components.Form.Rows.Page do
  @moduledoc """
  What the page says of the rows it shows, drawn with them or after them: the
  revision an event from it names (`Form.Rows.stamp/2`). It is different after
  each edit. In a component of its own it is patched alone, and not with all the
  fields it is beside.
  """
  use BrandoAdmin, :live_component

  alias BrandoAdmin.Components.Form.Rows

  # An edit, after the rows it changed (`Fields.send_edit/5`). The answer to a
  # later event can have drawn the form again by the time it comes.
  def update(%{edited: form}, %{assigns: %{drawn: drawn}} = socket),
    do: {:ok, if(form.options[:drawn] == drawn, do: draw(socket, form), else: socket)}

  # With the rows, in one patch
  def update(%{id: id, form: form}, socket), do: {:ok, socket |> assign(:id, id) |> draw(form)}

  defp draw(socket, %{params: params, options: options}),
    do: assign(socket, drawn: options[:drawn], rev: params[Rows.rev_param()])

  def render(assigns) do
    ~H"""
    <div hidden>
      <input :if={@rev} id={"#{@id}-rev"} type="hidden" name={Rows.rev_param()} value={@rev} />
    </div>
    """
  end
end

defmodule BrandoAdmin.Components.Form.Rows.Page do
  @moduledoc """
  What the page says of the rows it shows, drawn with them: the revision an
  event from it names, and which of the rows are its editor's own unsaved work
  (`Form.Rows.stamp/3`). It is different after each edit. In a component of
  its own it is patched alone, and not with all the fields it is beside.
  """
  use BrandoAdmin, :live_component

  alias BrandoAdmin.Components.Form.Rows

  def update(%{id: id, form: %{params: params}}, socket),
    do: {:ok, assign(socket, id: id, rev: params[Rows.rev_param()], own: params[Rows.marker_param()])}

  def render(assigns) do
    ~H"""
    <div hidden>
      <input :if={@rev} id={"#{@id}-rev"} type="hidden" name={Rows.rev_param()} value={@rev} />
      <input :if={@rev} id={"#{@id}-own"} type="hidden" name={Rows.marker_param()} value={@own} />
    </div>
    """
  end
end

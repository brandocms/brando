defmodule BrandoAdmin.Components.Form.Input.Image.FocalPoint do
  @moduledoc false
  use BrandoAdmin, :live_component

  # A click is shown at once, and stays until another point comes from outside:
  # an image form's own is an input like the others, which a colleague can
  # change too. The hidden inputs are read when the form is saved, so an old
  # point in them would be saved over a newer one.
  def update(%{image: %{image: image}, form_id: form_id, form_name: form_name}, socket) do
    %{x: x, y: y} = Brando.Images.Focal.of(image)
    given = {image_identifier(image), x, y}
    socket = assign(socket, form_id: form_id, form_name: form_name, image_identifier: image_identifier(image))

    {:ok, if(socket.assigns[:given] == given, do: socket, else: assign(socket, given: given, x: x, y: y))}
  end

  def render(assigns) do
    ~H"""
    <div
      id={"#{@form_id}-#{@image_identifier}-image-focal-point"}
      class="focus-point"
      phx-hook="Brando.FocalPoint"
      data-x={"#{@x}"}
      data-y={"#{@y}"}
    >
      <input type="hidden" name={"#{@form_name}[focal][x]"} value={@x} />
      <input type="hidden" name={"#{@form_name}[focal][y]"} value={@y} />

      <div phx-update="ignore" id={"#{@form_id}-#{@image_identifier}-image-focal-point-pin"}>
        <div class="focus-point-pin"></div>
      </div>
    </div>
    """
  end

  def handle_event("update_focal_point", %{"x" => x, "y" => y}, socket) do
    {:noreply, assign(socket, x: x, y: y)}
  end

  defp image_identifier(%{id: id}) when not is_nil(id), do: to_string(id)
  defp image_identifier(%{path: path}) when is_binary(path) and path != "", do: path
  defp image_identifier(_), do: "image"
end

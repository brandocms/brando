defmodule BrandoAdmin.Components.Form.BlockField.AssistantHint do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  def update(%{seed: seed, class: class}, socket), do: {:ok, assign(socket, class: class, changed?: seed)}
  def update(%{changed?: changed?}, socket), do: {:ok, assign(socket, :changed?, changed?)}

  def render(assigns) do
    ~H"""
    <span class={@class} hidden={!@changed?}>
      <%= if @changed? do %>
        {gettext("The assistant reads the saved entry, without your unsaved changes")}
      <% end %>
    </span>
    """
  end
end

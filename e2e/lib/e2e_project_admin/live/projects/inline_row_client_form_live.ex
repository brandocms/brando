defmodule E2eProjectAdmin.Projects.InlineRowClientFormLive do
  @moduledoc "The inline row's `:client` form (select-create.spec.js)."
  use BrandoAdmin.LiveView.Form, schema: E2eProject.Projects.InlineRow

  def render(assigns) do
    ~H"""
    <.live_component
      module={BrandoAdmin.Components.Form}
      id="inline_row_form"
      name={:client}
      entry_id={@entry_id}
      current_user={@current_user}
      presences={@presences}
      schema={@schema}
    />
    """
  end
end

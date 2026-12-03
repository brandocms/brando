defmodule E2eProjectAdmin.Projects.CategoryUnsetStatusFormLive do
  use BrandoAdmin.LiveView.Form, schema: E2eProject.Projects.Category

  def render(assigns) do
    ~H"""
    <.live_component
      module={BrandoAdmin.Components.Form}
      id="category_form"
      name={:unset_status}
      entry_id={@entry_id}
      current_user={@current_user}
      presences={@presences}
      schema={@schema}
    />
    """
  end
end

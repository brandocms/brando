defmodule E2eProjectAdmin.Projects.ClientRadioStatusFormLive do
  use BrandoAdmin.LiveView.Form, schema: E2eProject.Projects.Client

  # The status as plain radios, in the form's body
  def render(assigns) do
    ~H"""
    <.live_component
      module={BrandoAdmin.Components.Form}
      id="client_form"
      name={:radio_status}
      layout={:settings}
      entry_id={@entry_id}
      current_user={@current_user}
      presences={@presences}
      schema={@schema}
    />
    """
  end
end

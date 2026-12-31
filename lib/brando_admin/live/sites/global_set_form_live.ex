defmodule BrandoAdmin.Sites.GlobalSetFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.Sites.GlobalSet
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Form

  def render(assigns) do
    ~H"""
    <div class="admin-workspace settings-workspace global-set-workspace">
      <.live_component
        module={Form}
        id="global_set_form"
        entry_id={@entry_id}
        current_user={@current_user}
        initial_params={%{language: @current_user.config.content_language}}
        schema={@schema}
      >
        <:header>
          {gettext("Edit global set")}
        </:header>
      </.live_component>
    </div>
    """
  end
end

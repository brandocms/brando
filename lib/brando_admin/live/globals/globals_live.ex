defmodule BrandoAdmin.Globals.GlobalsLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.Sites.GlobalSet, page_title: &__MODULE__.page_title/0
  use Gettext, backend: Brando.Gettext

  alias Brando.Sites.GlobalSet
  alias BrandoAdmin.Components.GlobalTabs
  alias BrandoAdmin.Components.Workspace

  def mount(_params, _session, socket) do
    if connected?(socket) do
      topic = Brando.Tenant.Topic.scoped("brando:mutations:#{inspect(GlobalSet)}")
      Phoenix.PubSub.subscribe(Brando.pubsub(), topic)
    end

    {:ok, socket}
  end

  # Committed mutations arrive immediately, even with content events
  # disabled or debounced. Read again in this viewer's scope: another
  # save may already have overtaken this one.
  def handle_info({:mutation, GlobalSet, %{id: id}, _action}, socket) do
    send_update(GlobalTabs, id: "global_tabs", refresh: id)
    {:noreply, socket}
  end

  # The open set is in the address (`?set=<key>`), so a fresh mount on it (a
  # reconnect, a reload, a shared link) opens that set, and LiveView can
  # replay its form.
  def handle_params(params, _url, socket), do: {:noreply, assign(socket, :active_set, params["set"])}

  # The values screen is "Globals" in the menu and its heading, not the
  # schema's plural ("Global sets"), which names the setup screen.
  @doc false
  def page_title, do: gettext("Globals")

  def handle_event("focus", _, socket), do: {:noreply, socket}
  def handle_event("blur", _, socket), do: {:noreply, socket}

  def render(assigns) do
    ~H"""
    <div class="admin-workspace settings-workspace globals-workspace">
      <Workspace.header icon={@page_icon} title={gettext("Globals")} />

      <.live_component
        module={GlobalTabs}
        id="global_tabs"
        active_set={@active_set}
        path={@uri.path}
        current_user={@current_user}
      >
      </.live_component>
    </div>
    """
  end
end

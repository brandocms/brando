defmodule Brando.Test.AdminPage do
  @moduledoc """
  The page of an entry's form in the tests, without the views nested in every page
  of the admin: the navigation, the upload manager, the command palette and
  the one with the toasts.

  LiveViewTest works through a whole page for each update of it, and once more for each
  view in it. The four made that five times the work, which is most of
  what a test of a form does.

  A test of what they do beside a form has the tag `admin_views: true`. One
  that asks for them without it is told so.
  """
  use Phoenix.Component

  alias BrandoAdmin.Components.ContentLanguageSwitch
  alias BrandoAdmin.Components.Form.EntrySkeleton
  alias BrandoAdmin.Layouts

  @doc "Puts the admin's live routes declared so far in `router` in this layout."
  def in_layout(router) do
    routes = Module.delete_attribute(router, :phoenix_routes)
    for route <- Enum.reverse(routes), do: Module.put_attribute(router, :phoenix_routes, with_layout(route))
  end

  defp with_layout(%{metadata: %{phoenix_live_view: {view, action, opts, session}}} = route) do
    if session.name == :require_authenticated_user,
      do:
        put_in(
          route.metadata.phoenix_live_view,
          {view, action, opts, put_in(session.extra[:layout], {__MODULE__, :page})}
        ),
      else: route
  end

  defp with_layout(route), do: route

  @doc "The layout the view has by itself, or the form's page alone."
  def page(%{socket: %{view: view}} = assigns) do
    case view.__live__().layout do
      {Layouts, "live"} -> if assigns.current_user && alone?(view), do: form_page(assigns), else: Layouts.live(assigns)
      {layouts, name} -> apply(layouts, String.to_existing_atom(name), [assigns])
      false -> ~H"{@inner_content}"
    end
  end

  @doc "Whether the page of `view` is without the nested views in this test."
  def alone?(view) do
    Brando.config(:form_page_alone) == true and function_exported?(view, :__authorization_resource__, 0) and
      match?({:form, _}, view.__authorization_resource__())
  end

  @doc "Tells a test that asks for the nested views of a page that is without them."
  def check!(%{module: view}) do
    if alone?(view) do
      ExUnit.Assertions.flunk("""
      A form's page is without the navigation, the upload manager, the command palette and the toasts in a test.
      Give the test the tag `admin_views: true` to have them (`Brando.Test.AdminPage`).
      """)
    end
  end

  # `BrandoAdmin.Layouts.live/1` below the views
  defp form_page(assigns) do
    ~H"""
    <div id="admin" phx-hook="Brando.Admin">
      <%= if @socket_connected do %>
        <.live_component
          :if={ContentLanguageSwitch.show?()}
          module={ContentLanguageSwitch}
          id="content-language-switch"
          current_user={@current_user}
          entry={assigns[:content_language_entry]}
        />
        <main
          id="brando-main"
          data-authorization-upload={Brando.Authorization.Media.token(@current_user)}
          data-create-url={assigns[:admin_create_url]}
        >
          <article class={["content", assigns[:admin_workspace?] && "admin-workspace content-workspace"]}>
            {@inner_content}
          </article>
          <BrandoAdmin.Reauth.prompt :if={match?(%{event: _}, assigns[:reauth])} reauth={@reauth} />
        </main>
      <% else %>
        <main :if={assigns[:entry_skeleton]} id="brando-main">
          <article class="content">
            <EntrySkeleton.form id="entry-skeleton" skeleton={@entry_skeleton} site={@current_site && @current_site.key} />
          </article>
        </main>
      <% end %>
    </div>
    """
  end
end

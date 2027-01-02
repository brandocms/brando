defmodule BrandoAdmin.Nav do
  @moduledoc false
  use BrandoAdmin, :child_live_view
  use Gettext, backend: Brando.Gettext

  alias Brando.Activity
  alias Brando.SSG.Build
  alias Brando.SSG.Builds
  alias Brando.SSG.ContentChanges
  alias Brando.SSG.Publishing
  alias Brando.Tenant
  alias Brando.Tenant.Access
  alias BrandoAdmin.Authorization, as: AdminAuthorization
  alias BrandoAdmin.Components.Activity, as: Events
  alias BrandoAdmin.Components.Content

  on_mount {BrandoAdmin.UserAuth, :mount_current_user}
  on_mount {Brando.Tenant.LiveView, :default}
  on_mount {BrandoAdmin.Authorization, :default}

  def mount(_, %{"user_token" => _token, "current_url" => url}, socket) do
    if connected?(socket) do
      socket
      |> assign(:socket_connected, true)
      |> subscribe()
      |> assign(:current_url, url)
      |> put_locale()
      |> assign_tenant_options()
      |> assign_brand()
      |> assign_menu_sections()
      |> assign(publish_topic: nil, publish_panel: nil)
      |> assign_publish()
      |> then(&{:ok, &1})
    else
      # The first render already has the user (`:mount_current_user`), so it
      # renders the menu too, rather than an empty column that fills in a
      # second or two later, once the socket connects, on every page load.
      socket
      |> assign(:socket_connected, false)
      |> assign(:current_url, url)
      |> put_locale()
      |> assign_tenant_options()
      |> assign_brand()
      |> assign_menu_sections()
      |> assign(publish_topic: nil, publish_panel: nil)
      |> assign_publish()
      |> then(&{:ok, &1})
    end
  end

  # The selected site's frontend's `admin_brand/0`, else `client_brand`. Trusted
  # HTML: both are code and config compiled into the release. The site is set
  # for this process by `Brando.Tenant.LiveView`, and switching site reloads
  # the page, which mounts the navigation again.
  defp assign_brand(socket) do
    brand = Brando.Site.Frontend.admin_brand() || Brando.config(:client_brand)
    identity = if brand, do: %{}, else: brand_identity()
    app_name = present_name(Brando.config(:app_name)) || "Brando CMS"

    assign(socket,
      brand: brand,
      brand_logo: identity[:logo],
      brand_name: if(socket.assigns.tenant_mode == :none, do: identity[:name] || app_name, else: app_name)
    )
  end

  defp present_name(name) when is_binary(name), do: if(String.trim(name) != "", do: name)
  defp present_name(_name), do: nil

  defp header_name(:single, %{name: name}, _app), do: name
  defp header_name(:multi, %{name: name}, name), do: "Brando CMS"
  defp header_name(_mode, _site, name), do: name

  defp header_detail(:multi, sites),
    do: ngettext("%{count} site", "%{count} sites", length(sites))

  # A working environment's domain and the admin host can both differ
  # from the address readers visit. Leave the line empty until it is set.
  defp header_detail(:single, [site]),
    do: Enum.find_value(site.environments, fn env -> if env.live, do: env.domain end)

  defp header_detail(:single, []), do: nil
  defp header_detail(:none, _sites), do: Brando.endpoint().host()

  defp assign_menu_sections(%{assigns: %{current_user: user}} = socket) when not is_nil(user) do
    sections = BrandoAdmin.Menu.get_menu(user, socket.assigns[:current_site])
    assign(socket, :menu_sections, with_search_item(sections))
  end

  defp assign_menu_sections(socket), do: assign(socket, :menu_sections, [])

  # Search is a row of the menu, though it opens the command palette rather
  # than a page: after Dashboard when the first section starts with it, at
  # the top of the first section otherwise. With no sections at all it gets
  # one of its own, so the palette can always be opened from the sidebar.
  @search_item %{search: true}

  @doc false
  def with_search_item([%{items: [%{url: "/admin"} = dashboard | rest]} = first | sections]),
    do: [%{first | items: [dashboard, @search_item | rest]} | sections]

  def with_search_item([%{items: items} = first | sections]), do: [%{first | items: [@search_item | items]} | sections]
  def with_search_item([]), do: [%{name: nil, items: [@search_item]}]

  def put_locale(socket) do
    current_user = socket.assigns.current_user

    if current_user do
      current_user.language
      |> to_string()
      |> Gettext.put_locale()
    end

    socket
  end

  def update(assigns, socket) do
    {:ok, assign(socket, assigns)}
  end

  def refresh_authorization(socket) do
    socket
    |> assign_tenant_options()
    |> assign_menu_sections()
    |> assign_publish(reload_panel: true)
  end

  def subscribe(%{assigns: %{current_user: user}} = socket) when not is_nil(user) do
    Phoenix.PubSub.subscribe(Brando.pubsub(), "user:#{user.id}")
    Tenant.Cache.subscribe()
    socket
  end

  def subscribe(socket) do
    socket
  end

  ## Publish

  # The Publish button (`Brando.SSG.Publishing`), under the switcher: for
  # those who may build and deploy the current site when it is static, has a
  # deploy target and publishes from the current environment. Its state is
  # read when the navigation mounts, and again when a build of the site, the
  # environment's content, the user's grants or the site's row change: at
  # most five reads, none for a dynamic site or a user without the grants.
  # The navigation listens to the site's builds also while the button is
  # hidden: a deploy elsewhere can make this the environment it publishes from.
  defp assign_publish(socket, opts \\ []) do
    site = socket.assigns[:current_site]
    environment = socket.assigns[:current_environment]

    if publish_watch?(site, environment) and may_publish?(socket, site) do
      publish = publish_status(site, environment)
      reload? = opts[:reload_panel] || moved?(socket.assigns[:publish], publish)
      socket = socket |> watch_publishing(site) |> assign(:publish, publish)
      if reload?, do: reload_panel(socket), else: socket
    else
      socket |> unwatch_publishing() |> assign(publish: nil, publish_panel: nil)
    end
  end

  # Shown when the site has somewhere to deploy to and publishes from here
  defp publish_status(site, environment) do
    with true <- Builds.deploy_target?(site),
         %{} = status <- Publishing.status(site, environment) do
      status
    else
      _hidden -> nil
    end
  end

  defp publish_watch?(%{status: :active, delivery_mode: :static}, %{}), do: true
  defp publish_watch?(_site, _environment), do: false

  # With groups, from the grants this view already holds
  defp may_publish?(socket, site) do
    if Brando.Authorization.enabled?(),
      do: AdminAuthorization.allowed?(:build, :publishing) and AdminAuthorization.allowed?(:deploy, :publishing),
      else: Builds.can_manage?(socket.assigns.current_user, site)
  end

  defp watch_publishing(socket, site) do
    topic = Builds.topic(site)

    if not connected?(socket) or socket.assigns.publish_topic == topic do
      socket
    else
      socket = unwatch_publishing(socket)
      Phoenix.PubSub.subscribe(Brando.pubsub(), topic)
      assign(socket, :publish_topic, topic)
    end
  end

  defp unwatch_publishing(%{assigns: %{publish_topic: nil}} = socket), do: socket

  defp unwatch_publishing(socket) do
    Phoenix.PubSub.unsubscribe(Brando.pubsub(), socket.assigns.publish_topic)
    assign(socket, :publish_topic, nil)
  end

  defp moved?(%{state: state} = previous, %{state: state} = current),
    do: publish_build_id(previous) != publish_build_id(current)

  defp moved?(_previous, _current), do: true

  defp publish_build_id(%{build: %Build{id: id}}), do: id
  defp publish_build_id(_publish), do: nil

  # A panel once opened is read again when the state moves on; opening it
  # reads it afresh
  defp reload_panel(%{assigns: %{publish_panel: nil}} = socket), do: socket
  defp reload_panel(socket), do: load_panel(socket)

  @panel_events 20

  # Not changes a build puts online (`Brando.SSG.ContentChanges`)
  @not_changes [:tool_called, :note_added, :note_resolved, :note_reopened]

  defp load_panel(%{assigns: %{publish: nil}} = socket), do: assign(socket, :publish_panel, nil)

  defp load_panel(%{assigns: %{publish: publish}} = socket) do
    panel =
      Brando.Authorization.with_snapshots(fn ->
        Map.merge(
          %{configure?: may_configure?(socket), read?: may_read_publishing?()},
          panel(publish, socket)
        )
      end)

    assign(socket, :publish_panel, panel)
  end

  # What will go out: the events of the kinds the user may read since the
  # deployed build started, newest first, counted with the same filters
  defp panel(%{state: :changes, deployed: deployed}, socket) do
    filters =
      Map.merge(Events.readable_filters(), %{
        since: deployed && (deployed.started_at || deployed.inserted_at),
        action_not_in: @not_changes
      })

    events = Activity.list(filters, limit: @panel_events)
    count = if length(events) < @panel_events, do: length(events), else: Activity.count(filters)

    %{
      events: events,
      rest: count - length(events),
      states: Events.states(events),
      preview?: not is_nil(preview_url(%Build{preview_token: ""}, socket))
    }
  end

  defp panel(%{state: :ready, build: build}, socket) do
    %{
      changed?: ContentChanges.changed_since?(%{build | site: socket.assigns.current_site}),
      preview_url: if(DateTime.after?(build.preview_expires_at, DateTime.utc_now()), do: preview_url(build, socket))
    }
  end

  defp panel(_publish, _socket), do: %{}

  # The build's preview, or the one a build of this environment would get.
  # A sticky view is not mounted at the router and has no `host_uri`: the
  # scheme and port are the endpoint's.
  defp preview_url(build, socket) do
    build = %{build | environment: socket.assigns.current_environment}
    Builds.preview_url(build, socket.assigns.current_site, Brando.endpoint().struct_url())
  end

  defp may_configure?(socket) do
    if Brando.Authorization.enabled?(),
      do: AdminAuthorization.allowed?(:configure, :publishing),
      else: Builds.can_configure?(socket.assigns.current_user, socket.assigns.current_site)
  end

  # Without groups, whoever may publish opens the Publishing screen
  defp may_read_publishing? do
    not Brando.Authorization.enabled?() or AdminAuthorization.allowed?(:read, :publishing)
  end

  defp publish_action(socket, fun, review? \\ false) do
    %{current_site: site, current_environment: environment, current_user: user} = socket.assigns
    result = if site && environment, do: fun.(site, environment, user), else: {:error, :not_found}
    socket = assign_publish(socket, reload_panel: true)

    case result do
      {:ok, %Build{id: id}} when review? ->
        {:noreply, push_navigate(socket, to: "/admin/config/publishing/review/#{id}")}

      {:ok, _started} ->
        {:noreply, socket}

      {:error, reason} ->
        BrandoAdmin.Toast.send_to(user, publish_error(reason), %{level: :error, type: :notification})
        {:noreply, socket}
    end
  end

  defp publish_error(:publishing), do: gettext("Publishing has already started.")
  defp publish_error(:forbidden), do: gettext("You may not publish this site.")

  defp publish_error(reason) when reason in [:stale, :not_publishing_environment],
    do: gettext("Nothing was started: publishing changed since the panel opened. It shows what it is now.")

  defp publish_error(_reason), do: gettext("Could not publish the site.")

  defp publish_icon(%{state: :publishing}), do: "loader-circle"
  defp publish_icon(%{state: :failed}), do: "circle-alert"
  defp publish_icon(%{state: :ready}), do: "layers"
  defp publish_icon(%{state: :changes}), do: "cloud-upload"
  defp publish_icon(%{state: :published}), do: "circle-check"

  defp publish_label(%{state: :publishing}), do: gettext("Publishing")
  defp publish_label(%{state: :failed}), do: gettext("Publishing failed")
  defp publish_label(%{state: :ready, build: build}), do: gettext("Build %{version} is ready", version: build.version)
  defp publish_label(%{state: :changes}), do: gettext("Publish changes")
  defp publish_label(%{state: :published}), do: gettext("Published")

  defp publish_detail(%{state: :publishing, step: :waiting}), do: gettext("Waiting for another build")
  defp publish_detail(%{state: :publishing, step: :deploying}), do: gettext("Deploying")

  defp publish_detail(%{state: :publishing, build: %Build{url_count: total, processed_urls: built}}) when total > 0,
    do: gettext("%{built} of %{total} pages built", built: built, total: total)

  defp publish_detail(%{state: :publishing}), do: gettext("Building")
  defp publish_detail(%{state: :failed, failed: :build}), do: gettext("The build failed")
  defp publish_detail(%{state: :failed, failed: :deploy}), do: gettext("The deploy failed")
  defp publish_detail(%{state: :ready, build: build}), do: gettext("Build %{version} ready", version: build.version)
  defp publish_detail(%{state: :changes, deployed: nil}), do: gettext("Not published yet")
  defp publish_detail(%{state: :changes}), do: gettext("Unpublished changes")
  defp publish_detail(%{state: :published}), do: gettext("Published")

  defp publish_action_label(%{state: :changes}), do: gettext("Publish")
  defp publish_action_label(%{state: :ready}), do: gettext("Review")
  defp publish_action_label(%{state: :failed}), do: gettext("Try again")
  defp publish_action_label(%{state: :publishing}), do: gettext("Publishing")
  defp publish_action_label(%{state: :published, deployed: deployed}), do: Events.when_label(deployed.deployed_at)

  defp publishing_path(%Build{id: id}), do: "/admin/config/publishing#ssg-build-#{id}"

  attr :publish, :map, required: true
  attr :panel, :map, default: nil

  defp publish(assigns) do
    ~H"""
    <div
      id="publish"
      class={["publish", "publish--#{@publish.state}"]}
      phx-hook="Brando.FloatingDropdown"
      data-open-event="publish_panel"
    >
      <button
        type="button"
        class="publish__button"
        popovertarget="publish-panel"
        aria-expanded="false"
        data-testid="publish-button"
      >
        <.icon name={publish_icon(@publish)} />
        <span class="publish__detail">{publish_detail(@publish)}</span>
        <span class="publish__action">
          {publish_action_label(@publish)}
          <.icon :if={@publish.state in [:changes, :failed, :ready]} name="arrow-right" />
        </span>
      </button>
      <div
        id="publish-panel"
        class="publish-panel"
        popover="auto"
        role="dialog"
        aria-label={publish_label(@publish)}
      >
        <.publish_panel publish={@publish} panel={@panel} />
      </div>
    </div>
    """
  end

  attr :publish, :map, required: true
  attr :panel, :map, default: nil

  defp publish_panel(%{publish: %{state: :changes}} = assigns) do
    ~H"""
    <h3 class="publish-panel__title">{gettext("What will go out")}</h3>
    <p :if={!@panel} class="publish-panel__note">{gettext("Loading the changes…")}</p>
    <%= if @panel do %>
      <ul :if={@panel.events != []} class="publish-panel__changes">
        <li :for={event <- @panel.events} class="publish-change">
          <span class="publish-change__entry"><Events.entry event={event} states={@panel.states} /></span>
          <small class="publish-change__meta">
            {Enum.join([Events.action_label(event), Events.by_phrase(event)], " ")} · {Events.when_label(event.inserted_at)}
          </small>
        </li>
      </ul>
      <p :if={@panel.events == []} class="publish-panel__note">{gettext("No listed changes.")}</p>
      <p :if={@panel.rest > 0} class="publish-panel__note" data-rest={@panel.rest}>
        {ngettext("And 1 more change", "And %{count} more changes", @panel.rest)}
      </p>
    <% end %>
    <p class="publish-panel__note">{gettext("Changes to media and some settings are not listed.")}</p>
    <div class="publish-panel__actions">
      <button type="button" class="btn btn--primary" phx-click="publish">{gettext("Publish")}</button>
      <button :if={@panel && @panel.read?} type="button" class="btn" data-leaves-form phx-click="publish_review">
        {gettext("Review changes")}
      </button>
      <button :if={@panel && @panel.preview?} type="button" class="btn" phx-click="publish_preview">
        {gettext("Preview first")}
      </button>
    </div>
    """
  end

  defp publish_panel(%{publish: %{state: :ready}} = assigns) do
    ~H"""
    <h3 class="publish-panel__title">{gettext("Build %{version} is ready", version: @publish.build.version)}</h3>
    <p class="publish-panel__note">{gettext("It was built without publishing it. Look at the preview, then publish it.")}</p>
    <div class="publish-panel__actions">
      <a
        :if={@panel && @panel.preview_url}
        class="btn"
        href={@panel.preview_url}
        target="_blank"
        rel="noreferrer"
      ><.icon name="external-link" />{gettext("Open preview")}</a>
      <.link :if={@panel && @panel.read?} class="btn" navigate={"/admin/config/publishing/review/#{@publish.build.id}"}>
        {gettext("Review changes")}
      </.link>
      <button type="button" class="btn btn--primary" phx-click="publish_build" phx-value-id={@publish.build.id}>
        {gettext("Publish this build")}
      </button>
    </div>
    <%= if @panel && @panel.changed? do %>
      <p class="publish-panel__note">{gettext("Changes saved after it was built are not in it.")}</p>
      <div class="publish-panel__actions">
        <button type="button" class="btn" phx-click="publish">{gettext("Publish latest changes instead")}</button>
      </div>
    <% end %>
    """
  end

  defp publish_panel(%{publish: %{state: :publishing}} = assigns) do
    ~H"""
    <h3 class="publish-panel__title">{gettext("Publishing")}</h3>
    <p class="publish-panel__note">{publish_detail(@publish)}</p>
    <p class="publish-panel__note">
      {gettext("The site is built, then deployed. Changes saved meanwhile go out with the next publish.")}
    </p>
    """
  end

  defp publish_panel(%{publish: %{state: :failed}} = assigns) do
    ~H"""
    <h3 class="publish-panel__title">{gettext("Publishing failed")}</h3>
    <p :if={@publish.failed == :build} class="publish-panel__note">
      {gettext("The site could not be built, so nothing was published. The site online is unchanged.")}
    </p>
    <p :if={@publish.failed == :deploy} class="publish-panel__note">
      {gettext("The site was built, but could not be deployed. The site online is unchanged.")}
    </p>
    <div class="publish-panel__actions">
      <button type="button" class="btn btn--primary" phx-click="publish_retry">{gettext("Try again")}</button>
      <.link :if={@panel && @panel.configure?} class="btn" navigate={publishing_path(@publish.build)}>
        {gettext("See the build's log")}
      </.link>
    </div>
    """
  end

  defp publish_panel(%{publish: %{state: :published}} = assigns) do
    ~H"""
    <h3 class="publish-panel__title">{gettext("Published")}</h3>
    <p class="publish-panel__note">
      {gettext("Build %{version}", version: @publish.deployed.version)} · {Events.when_label(@publish.deployed.deployed_at)}
    </p>
    <div :if={@panel && @panel.read?} class="publish-panel__actions">
      <.link class="btn" navigate="/admin/config/publishing">{gettext("Open Publishing")}</.link>
    </div>
    """
  end

  attr :environment, :map, required: true

  # Live in the success tone, a working environment in the attention tone, so
  # the two never read alike in the closed control or the sheet.
  defp environment_badge(%{environment: %{live: true}} = assigns) do
    ~H"""
    <span class="badge badge--success tenant-switcher__state"><span class="badge-dot"></span>{gettext("Live")}</span>
    """
  end

  defp environment_badge(assigns) do
    ~H"""
    <span class="badge badge--attention tenant-switcher__state"><span class="badge-dot"></span>{gettext("Working")}</span>
    """
  end

  defp assign_tenant_options(socket) do
    sites = tenant_sites(socket.assigns[:current_user], socket.assigns[:current_site])

    environments =
      case socket.assigns.current_site do
        nil -> []
        site -> site.environments
      end

    socket
    |> assign(:tenant_sites, sites)
    |> assign(:tenant_environments, environments)
    |> assign(:tenant_mode, Tenant.mode())
  end

  # The current site from the warmed cache, and the switcher's sites read
  # again, as mount reads them: a site activated, created or no longer open
  # to this user shows as it is now. The menu is built again only when the
  # current site changed. In groups mode an access change of a site sends an
  # authorization broadcast as well, and both read the list: one read more
  # per open navigation for a rare write.
  defp refresh_from_registry(%{assigns: %{current_site: %{key: key} = current}} = socket) do
    socket =
      case Tenant.Cache.get_site(key) do
        nil ->
          socket

        ^current ->
          socket

        site ->
          environment = socket.assigns.current_environment
          environment = environment && Enum.find(site.environments, environment, &(&1.id == environment.id))

          socket
          |> assign(current_site: site, current_environment: environment)
          |> assign(:tenant_environments, site.environments)
          |> assign_menu_sections()
      end

    socket
    |> assign(:tenant_sites, tenant_sites(socket.assigns[:current_user], socket.assigns.current_site))
    |> assign_publish()
  end

  defp refresh_from_registry(socket), do: socket

  defp tenant_sites(current_user, current_site) do
    case Tenant.mode() do
      :none -> []
      :single -> if current_site, do: [current_site], else: []
      :multi -> Access.list_sites(current_user)
    end
  end

  def render(assigns) do
    ~H"""
    <div class="sidebar-wrapper">
      <button
        type="button"
        phx-click={
          JS.toggle_class("hidden", to: "#sidebar")
          |> JS.toggle_class("sidebar-hidden", to: "body")
          |> JS.toggle_class("minimized")
        }
        class="fullscreen-toggle"
      >
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 12 12" width="12" height="12">
          <path d="M291.36 414.51h12v12h-12Z" transform="translate(-291.36 -414.51)" style="fill:none" /><path d="M1.5 9h9v1h-9z" /><path
            id="chevron"
            d="m3.3 1.95.7.71-1.59 1.59L4 5.84l-.7.71L1 4.25l2.3-2.3z"
          /><path d="M6 5.5h4.5v1H6zM6 2h4.5v1H6z" />
        </svg>
      </button>
      <%!-- The sidebar, and its Search item, is hidden on narrow screens:
            this opens the command palette there. --%>
      <button
        :if={@current_user}
        type="button"
        id="mobile-search"
        class="mobile-search"
        aria-label={gettext("Search")}
        aria-haspopup="dialog"
        aria-controls="command-palette-dialog"
        phx-click={JS.dispatch("brando:command-palette:open", to: "#command-palette")}
      >
        <.icon name="search" />
      </button>
      <%!-- On narrow screens the sidebar is a drawer, opened from here; the
            Navigation hook closes it on navigation, Escape and widening. --%>
      <button
        type="button"
        id="mobile-nav-toggle"
        class="mobile-nav-toggle"
        aria-label={gettext("Menu")}
        aria-controls="sidebar"
        aria-expanded="false"
        data-close={close_mobile_nav()}
        phx-click={
          JS.toggle_class("mobile-nav-open", to: "body")
          |> JS.toggle_attribute({"aria-expanded", "true", "false"})
        }
      >
        <.icon name="menu" />
      </button>
      <div
        class="mobile-nav-backdrop"
        aria-hidden="true"
        phx-click={close_mobile_nav()}
      >
      </div>
      <div
        class="sidebar"
        id="sidebar"
        data-js-hide={JS.add_class("hidden", to: "#sidebar") |> JS.add_class("sidebar-hidden", to: "body")}
        data-js-show={JS.remove_class("hidden", to: "#sidebar") |> JS.remove_class("sidebar-hidden", to: "body")}
      >
        <section id="navigation">
          <div id="navigation-content">
            <header class={["navigation-header", @brand && "navigation-header--custom"]}>
              <div class="logo">
                <%= cond do %>
                  <% @brand -> %>
                    {Phoenix.HTML.raw(@brand)}
                  <% @brand_logo -> %>
                    <img src={@brand_logo} alt="" class="identity-logo" />
                  <% true -> %>
                    <svg
                      version="1.1"
                      xmlns="http://www.w3.org/2000/svg"
                      x="0"
                      y="0"
                      viewBox="0 0 560 559.4"
                      xml:space="preserve"
                    >
                      <path
                        d="M280 559.4C125.1 559.5-.9 433.5 0 277.7.9 123.9 126.3-1.6 282-.6c153.7 1 279.2 126.4 278 282.3-1.2 153.3-125.8 277.7-280 277.7zm74.6-289.8c1.2-.2 1.6-.3 2.1-.4l1.5-.3c13.6-2.8 25.7-8.7 35.7-18.4 14.3-13.9 20-31.1 18.5-50.8-1.7-22.7-13.2-38.3-34.3-47-12.6-5.2-25.8-7.3-39.3-7.3-40.8-.2-81.6-.1-122.5-.2-2.8 0-3.7.8-4.4 3.5-19.7 79.4-39.5 158.7-59.3 238.1-1.1 4.5-2.2 9-3.3 13.6h2.3c43.8 0 87.6.1 131.5 0 19.3-.1 38.1-2.8 56.3-9.5 14.8-5.5 28.2-13.2 38.6-25.4 13.2-15.4 18-33.5 15.8-53.5-1.5-13.3-7.4-24.4-18.1-32.7-6.1-4.6-13-7.6-21.1-9.7z"
                        fill="#002992"
                      /><path
                        d="M354.6 269.6c8.1 2.1 15 5 21.1 9.8 10.7 8.3 16.7 19.4 18.1 32.7 2.2 19.9-2.6 38-15.8 53.5-10.4 12.2-23.8 19.9-38.6 25.4-18.2 6.7-37.1 9.4-56.3 9.5-43.8.1-87.6 0-131.5 0h-2.3c1.1-4.7 2.2-9.1 3.3-13.6 19.8-79.4 39.6-158.7 59.3-238.1.7-2.7 1.6-3.5 4.4-3.5 40.8.1 81.6 0 122.5.2 13.5.1 26.7 2.2 39.3 7.3 21.1 8.6 32.6 24.3 34.3 47 1.5 19.6-4.2 36.9-18.5 50.8-10 9.7-22.1 15.6-35.7 18.4l-1.5.3c-.5 0-.9.1-2.1.3zm-125.1 75.7c.6 0 .9.1 1.3.1 17.6 0 35.1.1 52.7 0 7.5 0 14.9-.9 22.1-3.4 13.1-4.6 19.9-14.5 19-27.7-.4-5.7-3.1-9.9-8.2-12.6-5.4-2.9-11.2-3.7-17.1-3.7-18.6-.1-37.1 0-55.7 0-.6 0-1.3.1-1.9.1-4.1 15.8-8.1 31.4-12.2 47.2zM266 200c-3.9 15.4-7.8 30.8-11.7 46.4 1 0 1.7.1 2.4.1 15.2 0 30.5 0 45.7-.1 8.5-.1 16.8-1 24.7-4.4 6.2-2.6 10.9-6.7 13.2-13.2 3.3-9.1 1.3-18.3-5.2-23.5-4.6-3.7-10.1-5.2-15.8-5.3-17.7-.1-35.3 0-53.3 0z"
                        fill="#f9eee9"
                      /><path
                        d="M229.5 345.3c4.1-15.8 8.1-31.4 12.1-47.2.7-.1 1.3-.1 1.9-.1 18.6 0 37.1-.1 55.7 0 5.9 0 11.8.8 17.1 3.7 5 2.7 7.7 6.9 8.2 12.6 1 13.2-5.8 23.1-19 27.7-7.2 2.5-14.6 3.4-22.1 3.4-17.6.1-35.1 0-52.7 0-.2 0-.5-.1-1.2-.1z"
                        fill="#012a92"
                      /><path
                        d="M266 200c18 0 35.7-.1 53.3.1 5.7.1 11.2 1.5 15.8 5.3 6.4 5.2 8.4 14.4 5.2 23.5-2.3 6.5-7 10.6-13.2 13.2-7.9 3.4-16.2 4.3-24.7 4.4-15.2.1-30.5.1-45.7.1-.7 0-1.5-.1-2.4-.1 3.9-15.7 7.8-31.1 11.7-46.5z"
                        fill="#012992"
                      />
                    </svg>
                <% end %>
              </div>
              <div :if={!@brand} class="navigation-header__copy">
                <span class="navigation-header__name">{header_name(@tenant_mode, @current_site, @brand_name)}</span>
                <span class="navigation-header__detail">{header_detail(@tenant_mode, @tenant_sites)}</span>
              </div>
            </header>
            <div :if={@current_site && @current_environment} class={["nav-site", !@current_environment.live && "working"]}>
              <details
                id="tenant-switcher"
                phx-hook="Brando.TenantSwitcher"
                phx-mounted={JS.ignore_attributes(["open"])}
                class="tenant-switcher"
              >
                <summary>
                  <span class="tenant-switcher__globe"><.icon name="globe" /></span>
                  <%!-- With several sites, the site being edited is the main line and its
                      environment sits under it; with one, the environment is the main line. --%>
                  <span class="tenant-switcher__copy">
                    <span :if={@tenant_mode != :multi} class="tenant-switcher__label">{gettext("Environment")}</span>
                    <span :if={@tenant_mode == :multi} class="tenant-switcher__current" title={@current_site.name}>
                      {@current_site.name}
                    </span>
                    <span class={["tenant-switcher__environment", @tenant_mode != :multi && "tenant-switcher__current"]}>
                      <span class="tenant-switcher__name" title={@current_environment.name}>
                        {@current_environment.name}
                      </span>
                      <.environment_badge environment={@current_environment} />
                    </span>
                  </span>
                  <.icon name="chevrons-up-down" />
                </summary>

                <div id="tenant-switcher-options" class="tenant-switcher__sheet">
                  <form action="/admin/environment" method="post">
                    <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
                    <input type="hidden" name="return_to" value={@current_url || "/admin"} />
                    <input type="hidden" name="site_key" value={@current_site.key} />

                    <span class="tenant-switcher__heading">{gettext("Environment")}</span>
                    <div class="tenant-switcher__rows">
                      <button
                        :for={environment <- @tenant_environments}
                        type="submit"
                        name="environment_key"
                        value={environment.key}
                        aria-current={environment.id == @current_environment.id && "true"}
                        class="tenant-switcher__option"
                      >
                        <span class="tenant-switcher__name" title={environment.name}>{environment.name}</span>
                        <.environment_badge environment={environment} />
                        <.icon :if={environment.id == @current_environment.id} name="check" />
                      </button>
                    </div>
                  </form>

                  <form :if={@tenant_mode == :multi} action="/admin/environment" method="post">
                    <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
                    <input type="hidden" name="return_to" value={@current_url || "/admin"} />

                    <span class="tenant-switcher__heading">{gettext("Site")}</span>
                    <%!-- No environment_key: the controller falls back to the site's live environment.
                        Many sites scroll inside this list rather than pushing the navigation down. --%>
                    <div class="tenant-switcher__rows tenant-switcher__rows--sites">
                      <button
                        :for={site <- @tenant_sites}
                        type="submit"
                        name="site_key"
                        value={site.key}
                        aria-current={site.id == @current_site.id && "true"}
                        class="tenant-switcher__option"
                      >
                        <span class="tenant-switcher__name" title={site.name}>{site.name}</span>
                        <.icon :if={site.id == @current_site.id} name="check" />
                      </button>
                    </div>
                  </form>
                </div>
              </details>
              <.publish :if={@publish} publish={@publish} panel={@publish_panel} />
            </div>
            <div :if={@current_user} id="current-user" class="current-user" tabindex="0" data-testid="current-user">
              <section class="button">
                <div class="avatar">
                  <Content.user_avatar user={@current_user} />
                </div>
                <div class="info">
                  <div class="name">
                    {@current_user.name}
                  </div>
                  <div class="role">
                    {if Brando.Authorization.enabled?(),
                      do: gettext("Account"),
                      else: Brando.Users.User.role_label(@current_user.role)}
                  </div>
                </div>
                <span class="dropdown-icon" aria-hidden="true"><span class="nav-chevron"></span></span>
              </section>
              <section class="dropdown-content">
                <ul>
                  <li>
                    <.link navigate="/admin/users/security" data-testid="security" tabindex="0">
                      {gettext("Security")}
                    </.link>
                  </li>
                  <li>
                    <%!-- The shortcut sheet (BrandoAdmin.Components.ShortcutSheet),
                          for people who don't know `?` --%>
                    <button
                      type="button"
                      data-testid="keyboard-shortcuts"
                      aria-haspopup="dialog"
                      aria-controls="shortcut-sheet"
                      phx-click={JS.dispatch("brando:shortcuts:open", to: "#shortcut-sheet")}
                    >
                      {gettext("Keyboard shortcuts")}
                    </button>
                  </li>
                  <li>
                    <%!-- A DELETE with the CSRF token: GET /admin/logout only asks --%>
                    <.form for={%{}} id="logout-form" action="/admin/logout" method="delete">
                      <button type="submit" data-testid="logout">{gettext("Log out")}</button>
                    </.form>
                  </li>
                </ul>
              </section>
            </div>

            <nav :if={@menu_sections != []} phx-hook="Brando.Navigation" id="nav">
              <div class="nav-sections" id="nav-sections">
                <section :for={section <- @menu_sections} class="navigation-section">
                  <header :if={section.name}>
                    <h3>{section.name}</h3>
                    <div class="line"></div>
                  </header>
                  <%!-- `data-menu-key`: the "go to" shortcuts find Configuration by it --%>
                  <dl :for={item <- section.items} data-menu-key={item[:key]}>
                    <%!-- Opens the command palette (BrandoAdmin.CommandPaletteLive),
                          for people who don't use the shortcut. Never current. --%>
                    <dt :if={item[:search]}>
                      <button
                        type="button"
                        id="nav-search"
                        class="nav-search-item"
                        aria-haspopup="dialog"
                        aria-controls="command-palette-dialog"
                        phx-click={JS.dispatch("brando:command-palette:open", to: "#command-palette")}
                      >
                        <.icon name="search" class="nav-icon" />
                        <span class="nav-label">{gettext("Search")}</span>
                        <kbd class="nav-shortcut" aria-hidden="true">
                          <span class="shortcut-mac">⌘K</span><span class="shortcut-other">Ctrl K</span>
                        </kbd>
                      </button>
                    </dt>
                    <dt :if={!item[:search]}>
                      <.link :if={item.url} navigate={item.url} class={Brando.HTML.active(@current_url, item.url)}>
                        <.icon name={item[:icon] || "dot"} class="nav-icon" />
                        <span class="nav-label">{item.name}</span>
                      </.link>
                      <span :if={item[:items]} data-nav-expand data-nav-key={item.name}>
                        <.icon name={item[:icon] || "dot"} class="nav-icon" />
                        <span class="nav-label">{item.name}</span>
                        <span class="nav-chevron" aria-hidden="true"></span>
                      </span>
                    </dt>
                    <%!-- A submenu with `groups` (Configuration) lists its items
                          under small headings: each group is labelled by its
                          heading, so screen readers announce it. --%>
                    <dd :if={item[:items]}>
                      <%= for group <- BrandoAdmin.Menu.grouped_items(item) do %>
                        <div
                          :if={group.name}
                          class="nav-group"
                          role="group"
                          aria-labelledby={nav_group_id(item, group)}
                        >
                          <h4 id={nav_group_id(item, group)} class="nav-group-label">{group.name}</h4>
                          <.nav_sub_items items={group.items} />
                        </div>
                        <.nav_sub_items :if={!group.name} items={group.items} />
                      <% end %>
                    </dd>
                  </dl>
                </section>
              </div>
            </nav>
          </div>
        </section>
      </div>
    </div>
    """
  end

  # `mobile-nav-closing` keeps the drawer on screen while it slides out
  # (NavigationMenu.css): the closed state has no transition of its own.
  defp close_mobile_nav do
    JS.remove_class("mobile-nav-open", to: "body", transition: "mobile-nav-closing", time: 300)
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#mobile-nav-toggle")
  end

  attr :items, :list, required: true

  defp nav_sub_items(assigns) do
    ~H"""
    <ul>
      <li :for={sub_item <- @items}>
        <.link navigate={sub_item.url}>
          <.icon name={sub_item[:icon] || "dot"} class="nav-icon" />
          <span class="nav-label">{sub_item.name}</span>
        </.link>
      </li>
    </ul>
    """
  end

  defp nav_group_id(item, group), do: "nav-group-#{item[:key] || Brando.Utils.slugify(item.name)}-#{group.key}"

  # Read the name and optional logo from the same default-language identity.
  defp brand_identity do
    language = to_string(Brando.Languages.default_language())

    case Brando.Cache.Identity.get(language) do
      %{name: name, logo: %Brando.Images.Image{} = logo} ->
        %{name: present_name(name), logo: Brando.Utils.img_url(logo, :small, prefix: Brando.Utils.media_url())}

      identity ->
        %{name: present_name(Map.get(identity, :name))}
    end
  rescue
    _ -> %{}
  end

  def handle_info({:user_update, user}, socket) do
    {:noreply, assign(socket, :current_user, user)}
  end

  # A registry write: the current site's name, delivery (Publishing in the
  # menu) and the switcher's sites as they are now. Warms come in bursts
  # (a language seeded in each environment), so the ones within
  # `@registry_refresh_ms` are shown in one refresh.
  @registry_refresh_ms 150

  def handle_info(:tenant_registry_changed, socket) do
    if socket.assigns[:registry_refresh_pending] do
      {:noreply, socket}
    else
      Process.send_after(self(), :refresh_tenant_registry, @registry_refresh_ms)
      {:noreply, assign(socket, :registry_refresh_pending, true)}
    end
  end

  def handle_info(:refresh_tenant_registry, socket) do
    {:noreply, socket |> assign(:registry_refresh_pending, false) |> refresh_from_registry()}
  end

  # Progress of the build the button shows reads nothing; anything else
  # about the site's builds reads the state again
  def handle_info(
        {:ssg_build_updated, %Build{id: id, status: :building} = build},
        %{assigns: %{publish: %{state: :publishing, build: %Build{id: id}} = publish}} = socket
      ) do
    {:noreply, assign(socket, :publish, %{publish | build: build, step: :building})}
  end

  def handle_info({:ssg_build_updated, %Build{}}, socket), do: {:noreply, assign_publish(socket)}

  # A panel once opened lists what changed, and whether a ready build lacks it
  def handle_info({:ssg_content_changed, id}, %{assigns: %{current_environment: %{id: id}}} = socket),
    do: {:noreply, assign_publish(socket, reload_panel: true)}

  def handle_info(_, socket) do
    {:noreply, socket}
  end

  def handle_event("toggle", _, socket) do
    {:noreply, BrandoAdmin.LiveView.AssetListHelpers.toggle_children_row(socket)}
  end

  def handle_event("toggle_nav", %{"minimized" => status}, socket) do
    {:noreply, assign(socket, :minimized, status)}
  end

  # The panel reads its list when it opens (the hook's `data-open-event`)
  def handle_event("publish_panel", _params, socket), do: {:noreply, load_panel(socket)}

  def handle_event("publish", _params, socket), do: publish_action(socket, &Publishing.publish/3)

  def handle_event("publish_review", _params, socket) do
    if may_read_publishing?(),
      do: publish_action(socket, &Publishing.publish(&1, &2, &3, deploy: false), true),
      else: {:noreply, socket}
  end

  def handle_event("publish_preview", _params, socket),
    do: publish_action(socket, &Publishing.publish(&1, &2, &3, deploy: false))

  def handle_event("publish_retry", _params, socket), do: publish_action(socket, &Publishing.retry/3)

  def handle_event("publish_build", %{"id" => id}, socket) do
    case Integer.parse(to_string(id)) do
      {build_id, ""} -> publish_action(socket, &Publishing.publish_build(&1, &2, build_id, &3))
      _invalid -> publish_action(socket, fn _site, _environment, _user -> {:error, :stale} end)
    end
  end
end

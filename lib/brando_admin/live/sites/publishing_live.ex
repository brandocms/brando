defmodule BrandoAdmin.Sites.PublishingLive do
  @moduledoc false

  use BrandoAdmin, :live_view
  use BrandoAdmin.Toast
  use Gettext, backend: Brando.Gettext

  # Building (which may deploy at once), deploying and rolling back ask for
  # the password, a code or a passkey when the session has not confirmed
  # lately. Where the site deploys to is set up in the delivery setup
  # (`BrandoAdmin.Sites.DeliverySetupLive`).
  on_mount({BrandoAdmin.Reauth, events: ~w(deploy rollback request_build schedule_build)})

  # Builds, deploys and rollbacks report on their rows
  on_mount BrandoAdmin.Work

  # Refusals of a deploy that only someone who may configure publishing can lift
  @set_up_by_configure [:deploy_key_missing, :host_key_not_accepted, :target_not_reviewed]

  alias Brando.Environments.Environment
  alias Brando.Sites.DeployConfig
  alias Brando.Sites.Site
  alias Brando.SSG.Build
  alias Brando.SSG.Builds
  alias Brando.SSG.DeliverySetup
  alias Brando.SSG.TargetReview
  alias Brando.Tenant.Registry
  alias Brando.Worker.SSGBuild
  alias Brando.Worker.SSGDeploy
  alias BrandoAdmin.Components.Work, as: WorkComponent
  alias BrandoAdmin.Work

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    site = socket.assigns[:current_site]

    cond do
      is_nil(site) or site.delivery_mode != :static ->
        {:ok, redirect(socket, to: "/admin")}

      connected?(socket) ->
        Phoenix.PubSub.subscribe(Brando.pubsub(), Builds.topic(site))

        {:ok,
         socket
         |> assign(:socket_connected, true)
         |> assign(:site, site)
         |> assign(:admin_uri, socket.host_uri)
         |> assign(:scheduled?, false)
         |> assign(:build_params, %{})
         |> assign(:default_scheduled_at, nil)
         |> assign_authority()
         |> refresh()}

      true ->
        {:ok, assign(socket, :socket_connected, false)}
    end
  end

  @impl Phoenix.LiveView
  def render(%{socket_connected: false} = assigns) do
    ~H"""
    """
  end

  def render(assigns) do
    ~H"""
    <div class="publishing-screen">
      <header class="publishing-heading">
        <div>
          <span class="publishing-eyebrow">{gettext("Configuration")}</span>
          <h1>{gettext("Publishing")}</h1>
          <p>{gettext("Build the site, preview a build and deploy it.")}</p>
        </div>
        <div class="publishing-heading-actions">
          <.link :if={@can_configure?} class="btn" navigate="/admin/config/publishing/setup">
            {gettext("Delivery setup")}
          </.link>
          <button type="button" class="btn" phx-click="refresh">{gettext("Refresh")}</button>
        </div>
      </header>

      <div
        :if={!@can_manage? && !@can_configure?}
        id="publishing-read-only"
        class="publishing-notice"
        role="status"
      >
        <p>{gettext("Only site administrators and superusers can publish static builds.")}</p>
      </div>

      <.setup_notice :if={@setup.next} setup={@setup} site={@site} can_configure?={@can_configure?} />
      <.unknown_notice :if={@setup.unknown > 0} setup={@setup} can_configure?={@can_configure?} />

      <div class="publishing-top">
        <.live_now live={@live} url={@live && Builds.public_url(@live, @site, @admin_uri)} />

        <section class="publishing-card publishing-card--work" aria-labelledby="publishing-new-build">
          <h2 id="publishing-new-build">{gettext("New build")}</h2>
          <form
            id="build-static-site"
            class="publishing-form"
            phx-change="change_build"
            phx-submit={if @scheduled?, do: "schedule_build", else: "request_build"}
          >
            <fieldset :if={@can_schedule?} class="publishing-field">
              <legend>{gettext("When")}</legend>
              <div class="publishing-radios">
                <label>
                  <input type="radio" name="build[when]" value="now" checked={!@scheduled?} />
                  <span>{gettext("Now")}</span>
                </label>
                <label>
                  <input type="radio" name="build[when]" value="later" checked={@scheduled?} />
                  <span>{gettext("At a set time")}</span>
                </label>
              </div>
            </fieldset>
            <div :if={@scheduled?} class="publishing-field">
              <label for="build-scheduled-at">{gettext("Date and time")}</label>
              <input
                id="build-scheduled-at"
                class="publishing-input"
                type="datetime-local"
                name="build[scheduled_at]"
                value={@build_params["scheduled_at"]}
                required
              />
            </div>
            <div class="publishing-fields">
              <div class="publishing-field">
                <label for="build-environment">{gettext("Content from")}</label>
                <select id="build-environment" class="admin-select" name="build[environment_id]" required>
                  <option
                    :for={environment <- @environments}
                    value={environment.id}
                    selected={"#{environment.id}" == chosen_environment(@build_params, @environments)}
                  >
                    {environment.name}{if environment.live, do: " • live", else: ""}
                  </option>
                </select>
              </div>
              <div class="publishing-field">
                <label for="build-note">{gettext("Note")} <em>{gettext("(optional)")}</em></label>
                <input
                  id="build-note"
                  class="publishing-input"
                  name="build[note]"
                  value={@build_params["note"]}
                  placeholder={gettext("Homepage campaign update")}
                />
              </div>
            </div>
            <label :if={deploy_configured?(@site)} class="publishing-check">
              <%!-- Sent unticked too, so the form keeps the editor's choice --%>
              <input type="hidden" name="build[auto_deploy]" value="false" />
              <input
                type="checkbox"
                name="build[auto_deploy]"
                value="true"
                checked={
                  Map.get(@build_params, "auto_deploy", "#{auto_deploy?(@site)}") == "true" &&
                    BrandoAdmin.Authorization.allowed?(:deploy, :publishing)
                }
                disabled={!BrandoAdmin.Authorization.allowed?(:deploy, :publishing)}
              />
              <span>{gettext("Deploy when the build succeeds")}</span>
            </label>
            <div class="publishing-actions">
              <button
                :if={!@scheduled?}
                type="submit"
                class="btn btn--primary"
                disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:build, :publishing)}
                phx-disable-with={gettext("Queueing…")}
              >
                {gettext("Build now")}
              </button>
              <button
                :if={@scheduled?}
                type="submit"
                class="btn btn--primary"
                disabled={!@can_schedule?}
                phx-disable-with={gettext("Scheduling…")}
              >
                {gettext("Schedule")}
              </button>
            </div>
          </form>
        </section>
      </div>

      <section class="publishing-builds" aria-labelledby="publishing-builds-heading">
        <div class="publishing-section-head">
          <h2 id="publishing-builds-heading">
            {gettext("Builds")} <span class="badge badge--count">{length(@builds)}</span>
          </h2>
          <p>
            {gettext(
              "Preview a build before it goes live. Deploy puts a ready build live; Roll back returns to an earlier one."
            )}
          </p>
        </div>

        <div :if={@builds == []} class="publishing-notice publishing-notice--quiet">
          <p>{gettext("No static builds have been requested yet.")}</p>
        </div>

        <div
          :if={no_preview_host?(@builds, @site, @admin_uri)}
          id="publishing-no-preview-host"
          class="publishing-notice"
          role="status"
        >
          <p>
            {gettext(
              "This site has no host for previews. An environment domain routed to this installation, or the installation's preview_host setting, gives it one."
            )}
          </p>
          <a
            class="btn"
            href="https://hexdocs.pm/brando/tenancy_and_environments.html#preview-hosts"
            target="_blank"
            rel="noopener"
          >
            {gettext("Preview hosts in the guide")} ↗
          </a>
        </div>

        <table :if={@builds != []} class="publishing-list">
          <thead>
            <tr>
              <th scope="col">{gettext("Build")}</th>
              <th scope="col">{gettext("Content from")}</th>
              <th scope="col">{gettext("Pages")}</th>
              <th scope="col">{gettext("State")}</th>
              <th scope="col">{gettext("Created")}</th>
              <th scope="col">{gettext("Actions")}</th>
            </tr>
          </thead>
          <.build_row
            :for={build <- @builds}
            build={build}
            site={@site}
            admin_uri={@admin_uri}
            work={@work[SSGBuild.work_key(build.id)]}
            can_manage?={@can_manage?}
            can_configure?={@can_configure?}
            newest_ready?={build.id == @newest_ready_id}
          />
        </table>
      </section>
    </div>
    """
  end

  attr :live, Build, default: nil
  attr :url, :string, default: nil

  # The build the site's visitors get, wherever it is served from
  defp live_now(assigns) do
    ~H"""
    <section id="publishing-live" class="publishing-card" aria-labelledby="publishing-live-heading">
      <div class="publishing-card-head">
        <h2 id="publishing-live-heading">{gettext("Live now")}</h2>
        <a :if={@url} class="btn" href={@url} target="_blank" rel="noreferrer">{gettext("Open site")}</a>
      </div>
      <p :if={!@live}>{gettext("Nothing is live yet. Build the site, preview the build, then deploy it.")}</p>
      <dl :if={@live} class="publishing-facts">
        <div>
          <dt>{gettext("Build")}</dt>
          <dd><strong>{@live.version}</strong><small :if={@live.note}>{@live.note}</small></dd>
        </div>
        <div>
          <dt>{gettext("Deployed")}</dt>
          <dd><span class="publishing-time">{format_datetime(@live.deployed_at)}</span></dd>
        </div>
        <div>
          <dt>{gettext("Content from")}</dt>
          <dd>{@live.environment_name}</dd>
        </div>
        <div :if={@url}>
          <dt>{gettext("Address")}</dt>
          <dd><a href={@url} target="_blank" rel="noreferrer">{address(@url)}</a></dd>
        </div>
      </dl>
    </section>
    """
  end

  attr :build, Build, required: true
  attr :site, Site, required: true
  attr :admin_uri, URI, required: true
  attr :work, :any, default: nil
  attr :can_manage?, :boolean, required: true
  attr :can_configure?, :boolean, required: true
  attr :newest_ready?, :boolean, required: true

  # A build's row, with its log and failed pages under it, opened from the
  # row's buttons. The id is what notifications and the Publish panel link to.
  defp build_row(assigns) do
    assigns =
      assigns
      |> assign(:id, "ssg-build-#{assigns.build.id}")
      |> assign(
        :preview_url,
        previewable?(assigns.build) && Builds.preview_url(assigns.build, assigns.site, assigns.admin_uri)
      )
      |> assign(:log?, assigns.can_configure? && assigns.build.build_log != "")
      |> assign(:failed_pages?, assigns.build.failed_urls != [])

    ~H"""
    <tbody id={@id}>
      <tr>
        <td class="publishing-build">
          <strong>{@build.version}</strong>
          <span>{@build.note || asset_name(@build)}</span>
        </td>
        <td>{@build.environment_name}</td>
        <td class="publishing-pages">
          <span :if={pages?(@build)}>
            {ngettext("%{done} of %{count} page", "%{done} of %{count} pages", @build.url_count, done: @build.processed_urls)}
          </span>
          <small :if={failed_urls?(@build)} class="publishing-pages-failed">
            {gettext("%{count} failed", count: length(@build.failed_urls))}
          </small>
        </td>
        <td class="publishing-state">
          <span class={["badge", state_tone(@build.status)]}>
            <span :if={@build.status == :deployed} class="badge-dot"></span>
            {state_label(@build.status)}
          </span>
          <small :if={starts_at(@build)}>
            {gettext("Starts %{time}", time: format_datetime(starts_at(@build)))}
          </small>
          <small :if={published?(@build, @site)}>{gettext("served by this installation")}</small>
          <small :if={@build.pruned_at}>{gettext("Files removed")}</small>
          <WorkComponent.status key={SSGBuild.work_key(@build.id)} work={@work} global class="publishing-build-work" />
        </td>
        <td><span class="publishing-time">{format_datetime(@build.inserted_at)}</span></td>
        <td class="publishing-row-actions">
          <a :if={@preview_url} class="btn btn--sm" href={@preview_url} target="_blank" rel="noreferrer">
            {gettext("Preview")}
          </a>
          <.link
            :if={@build.status == :ready && is_nil(@build.pruned_at) && (@can_manage? || Brando.Authorization.enabled?())}
            class="btn btn--sm"
            navigate={"/admin/config/publishing/review/#{@build.id}"}
          >
            {gettext("Review changes")}
          </.link>
          <button
            :if={@build.status == :ready && is_nil(@build.pruned_at)}
            type="button"
            class={["btn btn--sm", @newest_ready? && "btn--primary"]}
            disabled={
              !@can_manage? || !BrandoAdmin.Authorization.allowed?(:deploy, :publishing) ||
                !deploy_configured?(@site)
            }
            phx-click="deploy"
            phx-value-id={@build.id}
            data-confirm={gettext("Deploy %{version}?", version: @build.version)}
            data-confirm-ok={gettext("Deploy")}
          >
            {gettext("Deploy")}
          </button>
          <button
            :if={@build.status == :archived && is_nil(@build.pruned_at)}
            type="button"
            class="btn btn--sm"
            disabled={
              !@can_manage? || !BrandoAdmin.Authorization.allowed?(:deploy, :publishing) ||
                !deploy_configured?(@site)
            }
            phx-click="rollback"
            phx-value-id={@build.id}
            data-confirm={gettext("Roll back to %{version}?", version: @build.version)}
            data-confirm-ok={gettext("Roll back")}
          >
            {gettext("Roll back")}
          </button>
          <.panel_toggle :if={@failed_pages?} panel={"#{@id}-failed"}>{gettext("Failed pages")}</.panel_toggle>
          <%!-- The log names the server and its paths --%>
          <.panel_toggle :if={@log?} panel={"#{@id}-log"}>{gettext("Log")}</.panel_toggle>
        </td>
      </tr>
      <tr :if={@failed_pages? || @log?} class="publishing-build-more">
        <td colspan="6">
          <ul :if={@failed_pages?} id={"#{@id}-failed"} class="publishing-panel" hidden>
            <li :for={failed_url <- @build.failed_urls}>{failed_url}</li>
          </ul>
          <pre :if={@log?} id={"#{@id}-log"} class="publishing-panel" hidden>{@build.build_log}</pre>
        </td>
      </tr>
    </tbody>
    """
  end

  attr :panel, :string, required: true
  slot :inner_block, required: true

  # Opens and closes a panel under the row; the state is the browser's, kept
  # through the screen's updates (JS commands are sticky)
  defp panel_toggle(assigns) do
    ~H"""
    <button
      type="button"
      class="btn btn--sm btn--quiet"
      aria-expanded="false"
      aria-controls={@panel}
      phx-click={
        JS.toggle_attribute({"hidden", "hidden"}, to: "##{@panel}")
        |> JS.toggle_attribute({"aria-expanded", "true", "false"})
      }
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  attr :setup, :map, required: true
  attr :site, Site, required: true
  attr :can_configure?, :boolean, required: true

  # What the delivery setup lacks (`Brando.SSG.DeliverySetup`): the step,
  # with the target's host for those who may configure
  defp setup_notice(assigns) do
    ~H"""
    <div class="publishing-notice" id="publishing-setup-notice" data-next={@setup.next} role="status">
      <p>
        <strong>{gettext("Deploys are not set up.")}</strong>
        {setup_missing(@setup.next, @site, @can_configure?)}
        {gettext("Builds and previews work.")}
        <span :if={!@can_configure?}>{gettext("Ask your developer to finish the setup.")}</span>
      </p>
      <.link :if={@can_configure?} class="btn" navigate="/admin/config/publishing/setup">
        {gettext("Finish setup")}
      </.link>
    </div>
    """
  end

  attr :setup, :map, required: true
  attr :can_configure?, :boolean, required: true

  # What a deploy found on the target that Brando did not put there: a count
  defp unknown_notice(assigns) do
    ~H"""
    <div class="publishing-notice publishing-notice--quiet" id="publishing-unknown-notice" role="status">
      <p>
        {ngettext(
          "The target holds %{count} entry Brando did not put there. Deploys leave it.",
          "The target holds %{count} entries Brando did not put there. Deploys leave them.",
          @setup.unknown
        )}
      </p>
      <.link :if={@can_configure?} class="btn" navigate="/admin/config/publishing/setup?step=review#setup-step-review">
        {gettext("Review files")}
      </.link>
    </div>
    """
  end

  @impl Phoenix.LiveView
  def handle_event("refresh", _params, socket), do: {:noreply, refresh(socket)}

  # "Now" or "At a set time": the form submits as the one or the other, so
  # scheduling is refused by its own permission however the form is sent
  def handle_event("change_build", %{"build" => params}, socket) do
    {:noreply, put_build_params(socket, params)}
  end

  # Sent before the reply to a change of When gave the form its other event:
  # the editor meant the other one, so nothing is queued
  def handle_event("request_build", %{"build" => %{"when" => "later"} = params}, socket),
    do: sent_while_changing(socket, params)

  def handle_event("schedule_build", %{"build" => %{"when" => "now"} = params}, socket),
    do: sent_while_changing(socket, params)

  def handle_event("request_build", %{"build" => params}, socket) do
    queue_build(socket, params, nil)
  end

  def handle_event("schedule_build", %{"build" => params}, socket) do
    case parse_future_datetime(params["scheduled_at"]) do
      {:ok, scheduled_at} -> queue_build(socket, params, scheduled_at)
      {:error, _reason} -> toast_error(socket, gettext("Choose a valid future date and time."))
    end
  end

  # The job reports on the build's row, or as a toast elsewhere (BrandoAdmin.Work)
  def handle_event(action, %{"id" => id}, socket) when action in ["deploy", "rollback"] do
    user = socket.assigns.current_user

    with true <- can_manage?(socket.assigns.current_user, socket.assigns.site),
         {build_id, ""} <- Integer.parse(id),
         %Build{site_id: site_id} = build <- Enum.find(socket.assigns.builds, &(&1.id == build_id)),
         true <- site_id == socket.assigns.site.id,
         :ok <- target_set_up(socket.assigns.site, build),
         {:ok, _job} <-
           %{"build_id" => build_id, "action" => action, "creator_id" => user.id}
           |> SSGDeploy.new(tags: ["ssg-deploy", "site:#{site_id}"])
           # It waits behind any build on the one-at-a-time queue
           |> Work.track(
             user,
             SSGBuild.work_key(build_id),
             [global: true, timeout: to_timeout(hour: 1)] ++ SSGDeploy.work_messages(action, build.version)
           )
           |> Oban.insert() do
      {:noreply, socket}
    else
      {:error, :site_not_found} -> {:noreply, redirect(socket, to: "/admin")}
      {:error, reason} when reason in @set_up_by_configure -> toast_error(socket, set_up_by_configure(reason))
      _error -> toast_error(socket, gettext("Could not queue the publishing action."))
    end
  end

  # An event of the setup this screen had before the delivery setup
  # (`BrandoAdmin.Sites.DeliverySetupLive`) changes nothing here
  def handle_event(_retired, _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info({:ssg_build_updated, _build}, socket), do: {:noreply, refresh(socket)}

  # A grant changed while the screen is open (`BrandoAdmin.Authorization`)
  def refresh_authorization(%{assigns: %{socket_connected: true}} = socket),
    do: socket |> assign_authority() |> refresh()

  def refresh_authorization(socket), do: socket

  defp queue_build(socket, params, scheduled_at) do
    auto_deploy? = params["auto_deploy"] == "true"

    with true <- can_manage?(socket.assigns.current_user, socket.assigns.site),
         %Environment{} = environment <- environment(socket, params["environment_id"]),
         # A build that deploys itself is refused as its deploy would be
         :ok <- if(auto_deploy?, do: target_set_up(socket.assigns.site), else: :ok),
         {:ok, build} <-
           Builds.request_build(socket.assigns.site, environment,
             creator_id: socket.assigns.current_user.id,
             note: blank_to_nil(params["note"]),
             auto_deploy: auto_deploy?,
             scheduled_at: scheduled_at
           ) do
      # An immediate build reports on its row (BrandoAdmin.Work); a scheduled one waits
      if scheduled_at, do: send(self(), {:toast, gettext("Scheduled static build %{version}", version: build.version)})
      {:noreply, socket |> assign(build_params: %{}, scheduled?: false) |> refresh()}
    else
      {:error, :site_not_found} -> {:noreply, redirect(socket, to: "/admin")}
      {:error, reason} when reason in @set_up_by_configure -> toast_error(socket, set_up_by_configure(reason))
      _error -> toast_error(socket, gettext("Could not queue the static build."))
    end
  end

  defp sent_while_changing(socket, params) do
    socket
    |> put_build_params(params)
    |> toast_error(gettext("The build was not queued: the form changed as it was sent. Send it again."))
  end

  # One option is always marked: a select drawn again with none marked shows
  # no environment, and being required it then stops the form
  defp chosen_environment(params, environments) do
    ids = Enum.map(environments, &"#{&1.id}")
    if params["environment_id"] in ids, do: params["environment_id"], else: List.first(ids)
  end

  # What the editor entered, kept for when the form is drawn again (LiveView
  # keeps only the focused field's value). A field the form does not show
  # keeps its value, so the time set is there when At a set time comes back.
  defp put_build_params(socket, params) do
    params = Map.merge(socket.assigns.build_params, params)
    scheduled? = socket.assigns.can_schedule? and params["when"] == "later"

    # The time field opens at ten minutes from now, not from when the screen
    # opened, until the editor sets a time
    {params, default} =
      if scheduled? and not socket.assigns.scheduled? and
           params["scheduled_at"] in [nil, socket.assigns.default_scheduled_at] do
        default = default_scheduled_at()
        {Map.put(params, "scheduled_at", default), default}
      else
        {params, socket.assigns.default_scheduled_at}
      end

    assign(socket, build_params: params, scheduled?: scheduled?, default_scheduled_at: default)
  end

  defp environment(socket, id) when is_binary(id) do
    case Integer.parse(id) do
      {environment_id, ""} -> Enum.find(socket.assigns.environments, &(&1.id == environment_id))
      _invalid -> nil
    end
  end

  defp environment(_socket, _id), do: nil

  # Publishing (build, deploy, schedule) and configuring it are apart
  defp assign_authority(socket) do
    user = socket.assigns.current_user
    site = socket.assigns.site

    can_manage? = can_manage?(user, site)

    can_schedule? =
      can_manage? and BrandoAdmin.Authorization.allowed?(:build, :publishing) and
        BrandoAdmin.Authorization.allowed?(:schedule, :publishing)

    assign(socket,
      can_manage?: can_manage?,
      can_configure?: Builds.can_configure?(user, site),
      can_schedule?: can_schedule?,
      scheduled?: socket.assigns.scheduled? and can_schedule?
    )
  end

  # A site deleted while the screen is open goes where the mount sends it
  defp refresh(socket) do
    case Registry.get_site(socket.assigns.site.id) do
      nil ->
        redirect(socket, to: "/admin")

      site ->
        socket
        |> assign(:site, site)
        |> assign(:environments, site.environments |> Enum.sort_by(&{not &1.live, &1.name}))
        |> assign_builds(Builds.list_builds(site))
        |> assign(:live, Builds.deployed_build(site.id))
        |> assign(:setup, DeliverySetup.status(site))
    end
  end

  defp can_manage?(user, site), do: Builds.can_manage?(user, site)

  # The first step the setup lacks. The host is for those who may configure
  # publishing, as the target names the server.
  defp setup_missing(:strategy, _site, _configure?), do: gettext("No delivery is chosen yet.")

  defp setup_missing(:unavailable, _site, _configure?),
    do: gettext("Deploys refuse the delivery saved for this site on this installation.")

  defp setup_missing(:target, _site, _configure?), do: gettext("No target this site may deploy to is saved.")
  defp setup_missing(:key, _site, _configure?), do: gettext("The site has no SSH key yet.")

  defp setup_missing(:host_key, site, true),
    do: gettext("The host key for %{host} is not accepted yet.", host: DeployConfig.rsync_host(site.deploy_config.target))

  defp setup_missing(:host_key, _site, false), do: gettext("The host key is not accepted yet.")

  defp setup_missing(:connection, site, true),
    do: gettext("The connection to %{host} is not tested yet.", host: DeployConfig.rsync_host(site.deploy_config.target))

  defp setup_missing(:connection, _site, false), do: gettext("The connection to the host is not tested yet.")
  defp setup_missing(:review, _site, _configure?), do: gettext("The files on the target are not reviewed yet.")

  # A deploy the target refuses until someone who may configure publishing
  # sets it up is said at once, not in a log only they may read: a deploy of
  # `build`, or of a build made now. The settings as stored: they may have
  # changed since the screen showed them.
  defp target_set_up(site, build \\ nil) do
    with %Site{} = stored <- Registry.get_site(site.id),
         {:error, reason} when reason in @set_up_by_configure <-
           if(build, do: TargetReview.deployable(stored, build), else: TargetReview.deployable(stored)) do
      {:error, reason}
    else
      nil -> {:error, :site_not_found}
      _deployable -> :ok
    end
  end

  defp set_up_by_configure(:deploy_key_missing),
    do:
      gettext(
        "The site has no SSH key yet. Someone who may configure publishing makes one in the delivery setup and adds it to the host before the first deploy."
      )

  defp set_up_by_configure(:host_key_not_accepted),
    do:
      gettext(
        "No host key is accepted for the target. Someone who may configure publishing accepts the host's key in the delivery setup."
      )

  defp set_up_by_configure(:target_not_reviewed),
    do:
      gettext(
        "The target is not reviewed. Someone who may configure publishing reviews what it holds in the delivery setup before the first deploy."
      )

  defp parse_future_datetime(value) when is_binary(value) do
    with {:ok, naive} <- NaiveDateTime.from_iso8601(value <> ":00"),
         {:ok, scheduled_at} <- DateTime.from_naive(naive, Brando.timezone()),
         :gt <- DateTime.compare(scheduled_at, DateTime.utc_now()) do
      {:ok, scheduled_at}
    else
      _invalid -> {:error, :invalid_scheduled_at}
    end
  end

  defp parse_future_datetime(_value), do: {:error, :invalid_scheduled_at}

  defp default_scheduled_at do
    Brando.timezone()
    |> DateTime.now!()
    |> DateTime.add(10, :minute)
    |> Calendar.strftime("%Y-%m-%dT%H:%M")
  end

  defp toast_error(socket, message) do
    BrandoAdmin.Toast.send_to(socket.assigns.current_user, message, %{
      level: :error,
      type: :notification
    })

    {:noreply, socket}
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp auto_deploy?(site), do: site.deploy_config && site.deploy_config.auto_deploy

  defp deploy_configured?(site), do: Builds.deploy_target?(site)

  # Deploy is the step to take on the newest ready build only
  defp assign_builds(socket, builds) do
    newest_ready = Enum.find(builds, &(&1.status == :ready and is_nil(&1.pruned_at)))
    assign(socket, builds: builds, newest_ready_id: newest_ready && newest_ready.id)
  end

  # The address as a visitor types it
  defp address(url), do: url |> String.replace(~r{^https?://}, "") |> String.trim_trailing("/")

  defp asset_name(%Build{asset_set: nil}), do: gettext("release assets")
  defp asset_name(%Build{asset_set: asset_set}), do: asset_set.name

  defp previewable?(build),
    do: build.status in [:ready, :deployed, :archived] and is_nil(build.pruned_at)

  # A previewable build with no host to open its preview on
  # (`Brando.SSG.Builds.preview_url/3`), said once for the screen. With the
  # preview host pattern set, a build whose environment was deleted has no
  # link whatever the site's hosts are, so it says nothing about them
  defp no_preview_host?(builds, site, admin_uri) do
    pattern? = Brando.SSG.PreviewHost.enabled?()

    Enum.any?(builds, fn build ->
      previewable?(build) and not (pattern? and is_nil(build.environment)) and
        is_nil(Builds.preview_url(build, site, admin_uri))
    end)
  end

  defp published?(build, site), do: Site.local_delivery?(site) and site.published_build == build.version

  defp state_tone(:deployed), do: "badge--success"
  defp state_tone(:failed), do: "badge--error"
  defp state_tone(:archived), do: "badge--outline"
  defp state_tone(_status), do: nil

  # The editor's words for the stored statuses, on this screen only
  defp state_label(:queued), do: gettext("Queued")
  defp state_label(:building), do: gettext("Building")
  defp state_label(:ready), do: gettext("Ready")
  defp state_label(:deployed), do: gettext("Live")
  defp state_label(:failed), do: gettext("Failed")
  defp state_label(:archived), do: gettext("Earlier")

  # A queued build waiting for its set time
  defp starts_at(%Build{status: :queued, scheduled_at: %DateTime{} = at}) do
    if DateTime.after?(at, DateTime.utc_now()), do: at
  end

  defp starts_at(_build), do: nil

  # A queued build has counted no pages yet
  defp pages?(build), do: build.status != :queued

  # A build stopped by an error partway has URLs it never got to, which did not fail
  defp failed_urls?(build), do: build.status == :failed and build.failed_urls != []

  defp format_datetime(nil), do: "—"
  defp format_datetime(datetime), do: BrandoAdmin.Dates.short(datetime)
end

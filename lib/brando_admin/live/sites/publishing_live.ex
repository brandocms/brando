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
  alias BrandoAdmin.Components.Content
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
         |> assign_authority()
         |> assign(:default_scheduled_at, default_scheduled_at())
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
    <div class="environment-screen">
      <Content.header
        title={gettext("Publishing")}
        subtitle={gettext("Build, preview, deploy, and roll back versioned static artifacts")}
      >
        <.link :if={@can_configure?} class="btn" navigate="/admin/config/publishing/setup">
          {gettext("Delivery setup")}
        </.link>
        <button type="button" class="btn" phx-click="refresh">{gettext("Refresh")}</button>
      </Content.header>

      <div class="environment-management-live">
        <div :if={!@can_manage? && !@can_configure?} class="environment-notice warning">
          {gettext("Only site administrators and superusers can publish static builds.")}
        </div>

        <.setup_notice :if={@setup.next} setup={@setup} site={@site} can_configure?={@can_configure?} />
        <.unknown_notice :if={@setup.unknown > 0} setup={@setup} can_configure?={@can_configure?} />

        <section class="environment-panel environment-overview publishing-overview">
          <header>
            <div>
              <h2>{@site.name}</h2>
              <p>{deploy_summary(@site, @can_configure?)}</p>
            </div>
            <span class="badge badge--success"><span class="badge-dot"></span>{gettext("Static delivery")}</span>
          </header>

          <form id="build-static-site" phx-submit="request_build">
            <label>
              <span>{gettext("Content environment")}</span>
              <select name="build[environment_id]" required>
                <option :for={environment <- @environments} value={environment.id}>
                  {environment.name}{if environment.live, do: " • live", else: ""}
                </option>
              </select>
            </label>
            <label>
              <span>{gettext("Note (optional)")}</span>
              <input name="build[note]" placeholder={gettext("Homepage campaign update")} />
            </label>
            <label :if={deploy_configured?(@site)} class="environment-check">
              <input
                type="checkbox"
                name="build[auto_deploy]"
                value="true"
                checked={auto_deploy?(@site) && BrandoAdmin.Authorization.allowed?(:deploy, :publishing)}
                disabled={!BrandoAdmin.Authorization.allowed?(:deploy, :publishing)}
              />
              <span>{gettext("Deploy automatically after a successful build")}</span>
            </label>
            <div class="environment-actions">
              <button
                type="submit"
                class="btn btn--primary"
                disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:build, :publishing)}
                phx-disable-with={gettext("Queueing…")}
              >
                {gettext("Build now")}
              </button>
            </div>
          </form>

          <form id="schedule-static-site" phx-submit="schedule_build">
            <label>
              <span>{gettext("Schedule a build")}</span>
              <input type="datetime-local" name="build[scheduled_at]" value={@default_scheduled_at} required />
            </label>
            <label>
              <span>{gettext("Content environment")}</span>
              <select name="build[environment_id]" required>
                <option :for={environment <- @environments} value={environment.id}>
                  {environment.name}{if environment.live, do: " • live", else: ""}
                </option>
              </select>
            </label>
            <label :if={deploy_configured?(@site)} class="environment-check">
              <input
                type="checkbox"
                name="build[auto_deploy]"
                value="true"
                checked={auto_deploy?(@site) && BrandoAdmin.Authorization.allowed?(:deploy, :publishing)}
                disabled={!BrandoAdmin.Authorization.allowed?(:deploy, :publishing)}
              />
              <span>{gettext("Deploy automatically")}</span>
            </label>
            <button
              type="submit"
              class="btn"
              disabled={
                !@can_manage? || !BrandoAdmin.Authorization.allowed?(:build, :publishing) ||
                  !BrandoAdmin.Authorization.allowed?(:schedule, :publishing)
              }
            >
              {gettext("Schedule")}
            </button>
          </form>
        </section>

        <section class="environment-panel publishing-builds">
          <header>
            <div>
              <h2>{gettext("Build history")}</h2>
              <p>{gettext("Artifacts are stored outside the OTP release and survive blue/green switches.")}</p>
            </div>
            <span class="badge">
              {ngettext("%{count} build", "%{count} builds", length(@builds))}
            </span>
          </header>

          <div :if={@builds == []} class="environment-notice">
            {gettext("No static builds have been requested yet.")}
          </div>

          <div
            :if={no_preview_host?(@builds, @site, @admin_uri)}
            id="publishing-no-preview-host"
            class="environment-notice warning publishing-no-preview-host"
          >
            <div>
              {gettext(
                "This site has no host for previews. An environment domain routed to this installation, or the installation's preview_host setting, gives it one."
              )}
            </div>
            <a
              href="https://hexdocs.pm/brando/tenancy_and_environments.html#preview-hosts"
              target="_blank"
              rel="noopener"
            >
              {gettext("Preview hosts in the guide")} ↗
            </a>
          </div>

          <div :if={@builds != []} class="environment-table-wrap environment-stacking">
            <table>
              <thead>
                <tr>
                  <th>{gettext("Version")}</th>
                  <th>{gettext("Environment")}</th>
                  <th>{gettext("Progress")}</th>
                  <th>{gettext("State")}</th>
                  <th>{gettext("Created")}</th>
                  <th class="environment-actions">{gettext("Actions")}</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={build <- @builds} id={"ssg-build-#{build.id}"}>
                  <td>
                    <strong>{build.version}</strong>
                    <code>{build.note || asset_name(build)}</code>
                  </td>
                  <td>{build.environment_name}</td>
                  <td class="publishing-progress">
                    <span class="publishing-progress__label">{gettext("Progress")}</span>
                    <span :if={!failed_urls?(build)}>{build.processed_urls}/{build.url_count}</span>
                    <span :if={failed_urls?(build)}>
                      {gettext("%{built}/%{total} built", built: build.processed_urls, total: build.url_count)}
                    </span>
                    <span :if={failed_urls?(build)} class="publishing-progress__failed">
                      {gettext("%{count} failed", count: length(build.failed_urls))}
                    </span>
                  </td>
                  <td>
                    <span class={["badge", build_tone(build.status)]}>
                      <span :if={build.status == :deployed} class="badge-dot"></span>
                      {human_status(build.status)}
                    </span>
                    <small :if={published?(build, @site)} class="publishing-served">{gettext("served by this installation")}</small>
                    <small :if={build.pruned_at}>{gettext("artifact pruned")}</small>
                    <WorkComponent.status
                      key={SSGBuild.work_key(build.id)}
                      work={@work[SSGBuild.work_key(build.id)]}
                      global
                      class="publishing-build-work"
                    />
                  </td>
                  <td>{format_datetime(build.scheduled_at || build.inserted_at)}</td>
                  <td class="environment-actions">
                    <a
                      :if={previewable?(build) && Builds.preview_url(build, @site, @admin_uri)}
                      class="btn btn--sm"
                      href={Builds.preview_url(build, @site, @admin_uri)}
                      target="_blank"
                      rel="noreferrer"
                    >
                      {gettext("Preview")}
                    </a>
                    <a
                      :if={build.status == :deployed && Builds.public_url(build, @site, @admin_uri)}
                      class="btn btn--sm"
                      href={Builds.public_url(build, @site, @admin_uri)}
                      target="_blank"
                      rel="noreferrer"
                    >
                      {gettext("Open site")}
                    </a>
                    <button
                      :if={build.status == :ready && is_nil(build.pruned_at)}
                      type="button"
                      class="btn btn--sm btn--primary"
                      disabled={
                        !@can_manage? || !BrandoAdmin.Authorization.allowed?(:deploy, :publishing) ||
                          !deploy_configured?(@site)
                      }
                      phx-click="deploy"
                      phx-value-id={build.id}
                      data-confirm={gettext("Deploy %{version}?", version: build.version)}
                      data-confirm-ok={gettext("Deploy")}
                    >
                      {gettext("Deploy")}
                    </button>
                    <button
                      :if={build.status == :archived && is_nil(build.pruned_at)}
                      type="button"
                      class="btn btn--sm"
                      disabled={
                        !@can_manage? || !BrandoAdmin.Authorization.allowed?(:deploy, :publishing) ||
                          !deploy_configured?(@site)
                      }
                      phx-click="rollback"
                      phx-value-id={build.id}
                      data-confirm={gettext("Roll back to %{version}?", version: build.version)}
                      data-confirm-ok={gettext("Roll back")}
                    >
                      {gettext("Roll back")}
                    </button>
                    <%!-- The log names the server and its paths --%>
                    <details :if={(@can_configure? && build.build_log != "") || build.failed_urls != []}>
                      <summary>{if @can_configure?, do: gettext("Log"), else: gettext("Failed URLs")}</summary>
                      <pre :if={@can_configure?}>{build.build_log}</pre>
                      <ul :if={build.failed_urls != []}>
                        <li :for={failed_url <- build.failed_urls}>{failed_url}</li>
                      </ul>
                    </details>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </div>
    """
  end

  attr :setup, :map, required: true
  attr :site, Site, required: true
  attr :can_configure?, :boolean, required: true

  # What the delivery setup lacks (`Brando.SSG.DeliverySetup`): the step,
  # with the target's host for those who may configure
  defp setup_notice(assigns) do
    ~H"""
    <div class="publishing-setup-notice" id="publishing-setup-notice" data-next={@setup.next} role="status">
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
    <div class="publishing-setup-notice publishing-setup-notice--quiet" id="publishing-unknown-notice" role="status">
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
      {:noreply, refresh(socket)}
    else
      {:error, :site_not_found} -> {:noreply, redirect(socket, to: "/admin")}
      {:error, reason} when reason in @set_up_by_configure -> toast_error(socket, set_up_by_configure(reason))
      _error -> toast_error(socket, gettext("Could not queue the static build."))
    end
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

    assign(socket, can_manage?: can_manage?(user, site), can_configure?: Builds.can_configure?(user, site))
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
        |> assign(:builds, Builds.list_builds(site))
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

  defp deploy_value(%{deploy_config: nil}, _field), do: nil
  defp deploy_value(%{deploy_config: config}, field), do: Map.get(config, field)

  defp deploy_configured?(site), do: Builds.deploy_target?(site)

  # The target is for those who may configure publishing: it names the
  # server and its path
  defp deploy_summary(site, false = _can_configure?) do
    if deploy_configured?(site) and deploy_value(site, :strategy) in [:rsync, :s3],
      do: gettext("Deploys via %{strategy}", strategy: strategy_label(site)),
      else: deploy_summary(site)
  end

  defp deploy_summary(site, true), do: deploy_summary(site)

  defp deploy_summary(%{deploy_config: %{strategy: :local}} = site) do
    case live_domain(site) do
      nil -> gettext("Served by this installation once the live environment has a domain.")
      domain -> gettext("Served by this installation on %{domain}.", domain: domain)
    end
  end

  defp deploy_summary(%{deploy_config: %{strategy: strategy, target: target}})
       when strategy != nil and target not in [nil, ""],
       do: gettext("Deploy via %{strategy} to %{target}", strategy: strategy, target: target)

  defp deploy_summary(_site), do: gettext("No deployment target configured; builds and previews remain available.")

  defp strategy_label(site) do
    case deploy_value(site, :strategy) do
      :local -> gettext("Served by this installation")
      :rsync -> "Rsync"
      :s3 -> "Amazon S3"
      :cloudflare_pages -> "Cloudflare Pages"
      nil -> gettext("Build and preview only")
    end
  end

  defp live_domain(site) do
    case Enum.find(site.environments, & &1.live) do
      %{domain: domain} when is_binary(domain) and domain != "" -> domain
      _none -> nil
    end
  end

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

  defp build_tone(:deployed), do: "badge--success"
  defp build_tone(:failed), do: "badge--error"
  defp build_tone(_status), do: nil

  defp human_status(:queued), do: gettext("Queued")
  defp human_status(:building), do: gettext("Building")
  defp human_status(:ready), do: gettext("Ready")
  defp human_status(:deployed), do: gettext("Deployed")
  defp human_status(:failed), do: gettext("Failed")
  defp human_status(:archived), do: gettext("Archived")

  # A build stopped by an error partway has URLs it never got to, which did not fail
  defp failed_urls?(build), do: build.status == :failed and build.failed_urls != []

  defp format_datetime(nil), do: "—"
  defp format_datetime(datetime), do: BrandoAdmin.Dates.short(datetime)
end

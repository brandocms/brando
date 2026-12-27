defmodule BrandoAdmin.Sites.UtilsLive do
  @moduledoc false
  use BrandoAdmin, :live_view
  use Gettext, backend: Brando.Gettext

  import Ecto.Query, only: [from: 2]
  import Phoenix.Component

  alias Brando.Authorization.{Boundary, Configuration, Engine, Scope}
  alias Brando.Content.RenderState
  alias Brando.Images
  alias Brando.Images.SizeRun
  alias Brando.Search
  alias Brando.Sites.Lockdown
  alias Brando.Worker.ImageDeliveryMaintenance
  alias BrandoAdmin.Components.Activity
  alias BrandoAdmin.Components.AuthorizationTools
  alias BrandoAdmin.Components.RenderRecovery
  alias BrandoAdmin.Components.SystemCheck
  alias BrandoAdmin.Components.Work

  on_mount({BrandoAdmin.LiveView.Form, {:hooks_toast, __MODULE__}})
  on_mount BrandoAdmin.Work

  # How often a page checks whether a run of Image sizes is still going on:
  # its jobs decide, whoever started it and wherever they run
  @image_tasks_poll to_timeout(second: 2)

  # What writes group grants asks for the password, a code or a passkey when the
  # session has not confirmed lately, as the groups screen does. The report,
  # export and review only read.
  on_mount({BrandoAdmin.Reauth, events: ~w(authorization_apply authorization_backfill)})

  def mount(params, %{"user_token" => token}, socket) do
    if connected?(socket) do
      {:ok,
       socket
       |> assign(:socket_connected, true)
       |> BrandoAdmin.Hooks.assign_current_user(token)
       |> assign_sitemap()
       |> BrandoAdmin.Hooks.set_admin_locale()
       |> assign_info()
       |> assign(:loose_blocks, Brando.Content.BlockAudit.count_loose())
       |> assign(:caches_cleared, nil)
       |> assign_search_index()
       |> subscribe_image_tasks()
       |> assign_image_tasks()
       |> assign_authorization_tools(params)
       |> subscribe_lockdown()
       |> assign_lockdown()
       |> assign_delivery()
       |> assign_render_history(0)
       |> assign(:doctor_sandbox, sandbox_owner(socket))
       |> start_system_check()}
    else
      {:ok, assign(socket, :socket_connected, false)}
    end
  end

  defp assign_render_history(socket, page) do
    history = if Boundary.superuser?(socket.assigns.current_user), do: RenderState.list(page)
    assign(socket, :render_history, history)
  end

  defp assign_delivery(socket) do
    report =
      if Boundary.superuser?(socket.assigns.current_user) do
        summary = ImageDeliveryMaintenance.inventory()

        if Images.Delivery.versioned?(%{}) || summary.local + summary.delivered + summary.pending + summary.failed > 0 do
          summary
        end
      end

    if report && report.running && !socket.assigns[:delivery_poll] do
      Process.send_after(self(), :refresh_delivery, @image_tasks_poll)
      assign(socket, delivery: report, delivery_poll: true)
    else
      assign(socket, delivery: report)
    end
  end

  defp assign_sitemap(socket) do
    sitemap_path = Path.join([Brando.Tenant.Storage.current_media_root(), "sitemaps", "sitemap.xml.gz"])

    sitemap_last_updated =
      if File.exists?(sitemap_path) do
        {:ok, stat} = File.stat(sitemap_path, time: :posix)

        stat.mtime
        |> DateTime.from_unix!()
        |> DateTime.shift_zone!(Brando.timezone())
      end

    assign(socket, :sitemap_last_updated, sitemap_last_updated)
  end

  # The search index of this site and environment: how many documents it
  # holds, when it was last rebuilt, and a rebuild's progress, which its job
  # broadcasts.
  defp assign_search_index(socket) do
    if connected?(socket) and !socket.assigns[:search_index],
      do: Phoenix.PubSub.subscribe(Brando.pubsub(), Search.topic())

    state = if Search.rebuild_running?(), do: :queued, else: :idle

    assign(socket, :search_index, %{
      state: state,
      done: 0,
      total: 0,
      count: Search.count(),
      rebuilt_at: Search.rebuilt_at()
    })
  end

  # Recreate changed images reports how many images already matched their
  # settings; the latest walk's count shows under the tool. The run itself
  # reports to its admin as work (`SizeRun`), shown with `Work.status`.
  defp subscribe_image_tasks(socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Brando.pubsub(), Images.Processing.topic())

    socket
    |> assign(:image_run, nil)
    |> assign(:image_sizes_key, SizeRun.work_key())
    |> assign(:image_tasks_poll, false)
    |> assign_image_failures(socket.assigns.work[SizeRun.work_key()])
  end

  defp assign_image_tasks(socket) do
    socket
    |> assign(:image_tasks, %{
      "dominant_colors" => Images.Processing.image_maintenance_running?("dominant_colors")
    })
    |> assign_size_run(SizeRun.status())
    |> assign(:changed_images, Images.Processing.count_changed_images())
    |> assign_unsynced_media()
    |> poll_image_tasks()
  end

  # Either recreate run blocks both buttons, until its last image is
  # processed and the pages that show its images are rendered again: they
  # queue the same jobs. While one goes on, only it is read.
  defp assign_size_run(socket, %{running?: running?, remaining: remaining, pages: pages}) do
    socket
    |> update(:image_tasks, &Map.put(&1, "recreate_sizes", running?))
    |> assign(:image_sizes_remaining, remaining)
    |> assign(:image_sizes_pages, pages)
  end

  defp poll_image_tasks(%{assigns: %{image_tasks: %{"recreate_sizes" => true}, image_tasks_poll: false}} = socket) do
    Process.send_after(self(), :check_image_tasks, @image_tasks_poll)
    assign(socket, :image_tasks_poll, true)
  end

  defp poll_image_tasks(socket), do: socket

  # The images a run could not recreate, named from the work's failed steps.
  # The names are read again only when they change (they stop at a cap); the
  # count always follows.
  defp assign_image_failures(socket, %BrandoAdmin.Work{failed_items: [_ | _] = ids, failed: failed}) do
    named =
      case socket.assigns[:image_failures] do
        %{images: images} -> if Enum.map(images, & &1.id) == ids, do: images, else: name_images(ids)
        _none -> name_images(ids)
      end

    assign(socket, :image_failures, %{count: failed, images: named})
  end

  defp assign_image_failures(socket, _work), do: assign(socket, :image_failures, nil)

  defp name_images(ids) do
    images =
      Brando.Repo.all(from i in Images.Image, where: i.id in ^ids, select: %{id: i.id, path: i.path})
      |> Map.new(&{&1.id, &1})

    Enum.map(ids, &(images[&1] || %{id: &1, path: nil}))
  end

  def handle_work(%BrandoAdmin.Work{key: key} = work, socket) do
    if key == socket.assigns[:image_sizes_key] do
      socket = assign_image_failures(socket, work)
      if BrandoAdmin.Work.running?(work), do: socket, else: assign_image_tasks(socket)
    else
      socket
    end
  end

  # With no image files in the media folder every image looks changed, and
  # recreating needs the originals: say so rather than urge a recreate.
  defp assign_unsynced_media(%{assigns: %{changed_images: 0}} = socket), do: assign(socket, :unsynced_media, nil)

  defp assign_unsynced_media(socket) do
    case Images.Adoption.media_status() do
      {:empty, root} -> assign(socket, :unsynced_media, root)
      :ok -> assign(socket, :unsynced_media, nil)
    end
  end

  defp assign_info(socket) do
    info = %{
      version: Brando.version(),
      timezone: Brando.timezone(),
      locale: Gettext.get_locale(),
      concurrency: System.schedulers_online(),
      concurrent_image_jobs: Brando.config(:concurrent_image_jobs) || 1
    }

    assign(socket, :info, info)
  end

  def render(%{socket_connected: false} = assigns) do
    ~H"""
    """
  end

  def render(assigns) do
    ~H"""
    <div class="utils-workspace">
      <header class="utils-page-heading">
        <div>
          <span class="utils-eyebrow">{gettext("Configuration")}</span>
          <h1>{gettext("Utilities")}</h1>
          <p>{gettext("Administrative tools for this workspace.")}</p>
        </div>
        <span class="utils-version">Brando {@info.version}</span>
      </header>

      <AuthorizationTools.workspace
        :if={@authorization_tools?}
        scope={@configuration_scope}
        scope_label={@configuration_scope_label}
        legacy_mode?={@legacy_mode?}
        report={@migration_report}
        busy={@authorization_busy}
        message={@authorization_message}
        error={@authorization_error}
        backfilled?={@authorization_backfilled?}
        uploads={@uploads}
        preview={@configuration_preview}
        download={@configuration_download}
      />

      <SystemCheck.card results={@system_check} failed={@system_check_failed} socket={@socket} />

      <RenderRecovery.panel :if={@superuser? && @render_history} history={@render_history} />

      <section class="utils-maintenance" aria-labelledby="maintenance-title">
        <div class="utils-section-heading">
          <div>
            <h2 id="maintenance-title">
              {gettext("Maintenance")}
            </h2>
          </div>
        </div>
        <div class="utils-maintenance-list">
          <.lockdown_row :if={@lockdown} settings={@lockdown} />
          <article :if={@superuser? && @delivery} id="utils-image-delivery">
            <div>
              <h3>{gettext("Image CDN")}</h3>
              <p>
                {gettext(
                  "%{local} to sync · %{pending} pending · %{delivered} delivered · %{verified} verified · %{failed} failed",
                  local: @delivery.local,
                  pending: @delivery.pending,
                  delivered: @delivery.delivered,
                  verified: @delivery.verified,
                  failed: @delivery.failed
                )}
              </p>
              <p>
                {gettext(
                  "Sync creates sizes for existing images. Verify checks the original and every public size. Restore downloads a local copy."
                )}
              </p>
              <small :if={@delivery.running} role="status">{gettext("Image jobs are running.")}</small>
              <p :for={{id, reason} <- @delivery.failures}>
                {gettext("Image %{id} · %{reason}", id: id, reason: delivery_error(reason))}
              </p>
            </div>
            <div class="utils-row-actions">
              <button
                :for={
                  {action, label} <- [
                    {"sync", gettext("Sync images")},
                    {"verify", gettext("Verify CDN")},
                    {"repair", gettext("Retry failed images")},
                    {"restore", gettext("Restore local copies")}
                  ]
                }
                type="button"
                class="btn"
                phx-click="image_delivery"
                phx-value-action={action}
                disabled={@delivery.running}
                phx-disable-with={gettext("Queuing…")}
              >{label}</button>
            </div>
          </article>
          <article id="utils-identifiers">
            <div>
              <h3>{gettext("Content identifiers")}</h3><p>
                {gettext("Update the identifiers used to reference content.")}
              </p>
            </div>
            <button type="button" class="btn" phx-click="sync_identifiers" phx-disable-with={gettext("Syncing…")}>{gettext(
              "Sync identifiers"
            )}</button>
          </article>
          <article :if={@superuser?} id="utils-caches">
            <div>
              <h3>{gettext("Caches")}</h3><p>
                {caches_description(Brando.Tenant.mode())}
                {gettext(
                  "Use it after a script or data migration changed content outside the admin. Entries are not rendered again: they keep the HTML stored when they were last rendered. Copied blocks, open previews and frontend assets are kept."
                )}
              </p>
              <small :if={@caches_cleared} id="utils-caches-cleared">
                {caches_cleared(@caches_cleared)}
              </small>
            </div>
            <button
              type="button"
              class="btn"
              phx-click="clear_caches"
              phx-disable-with={gettext("Clearing…")}
            >
              {gettext("Clear caches")}
            </button>
          </article>
          <article id="utils-search-index">
            <div>
              <h3>{gettext("Search index")}</h3><p>
                {gettext(
                  "Index every entry again for the admin search. Saving keeps it up to date; rebuild after upgrading or importing content."
                )}
              </p>
              <%!-- Progress is announced; the other rows' notes are not live regions. --%>
              <span id="utils-search-index-state" aria-live="polite">
                <small :if={@search_index.state == :queued}>{gettext("Waiting to start")}</small>
                <small :if={@search_index.state == :running}>
                  {gettext("Indexing… %{done} of %{total} entries", done: @search_index.done, total: @search_index.total)}
                </small>
                <small :if={@search_index.state == :failed}>{gettext("The rebuild failed. Check the application logs.")}</small>
                <%= if @search_index.state in [:idle, :done] and is_integer(@search_index.count) do %>
                  <small>
                    {ngettext("%{count} entry in the index", "%{count} entries in the index", @search_index.count)}
                  </small>
                  <small :if={@search_index.rebuilt_at} id="utils-search-index-rebuilt">
                    {gettext("Last rebuilt: %{date}", date: BrandoAdmin.Dates.long(@search_index.rebuilt_at))}
                  </small>
                  <small :if={!@search_index.rebuilt_at} id="utils-search-index-rebuilt" class="utils-empty-status">
                    {gettext("Never rebuilt")}
                  </small>
                <% end %>
                <small :if={@search_index.state in [:idle, :done] and is_nil(@search_index.count)} class="utils-empty-status">
                  {gettext("Not set up: the brando_212 migration has not run")}
                </small>
              </span>
            </div>
            <button
              type="button"
              class="btn"
              phx-click="rebuild_search_index"
              disabled={@search_index.state in [:queued, :running] or is_nil(@search_index.count)}
            >
              {gettext("Rebuild search index")}
            </button>
          </article>
          <article id="utils-loose-blocks">
            <div>
              <h3>{gettext("Loose blocks")}</h3><p>
                {gettext("Find blocks no entry uses any more, and remove the ones nothing can bring back.")}
              </p>
            </div>
            <.link
              navigate={Brando.routes().admin_live_path(@socket, BrandoAdmin.Sites.BlockAuditLive)}
              class="btn"
            >
              {gettext("Review loose blocks")}
              <span :if={@loose_blocks > 0} class="badge badge--count badge--attention">{@loose_blocks}</span>
            </.link>
          </article>
          <article id="utils-sitemap">
            <div>
              <h3>{gettext("Sitemap")}</h3><p>
                {gettext("Regenerate the sitemap from published content.")}
              </p>
              <small :if={@sitemap_last_updated}>
                {gettext("Last generated: %{last_updated}",
                  last_updated: BrandoAdmin.Dates.long(@sitemap_last_updated)
                )}
              </small>
              <small :if={!@sitemap_last_updated} class="utils-empty-status">{gettext("Not generated")}</small>
            </div>
            <button type="button" class="btn" phx-click="generate_sitemap" phx-disable-with={gettext("Generating…")}>{gettext(
              "Generate sitemap"
            )}</button>
          </article>
          <article id="utils-image-sizes">
            <div>
              <h3>{gettext("Image sizes")}</h3><p>
                {gettext("Recreate the sizes and formats of images from their originals, using the current image settings.")}
              </p>
              <Work.status key={@image_sizes_key} work={@work[@image_sizes_key]} />
              <small
                :if={@image_tasks["recreate_sizes"] && !BrandoAdmin.Work.running?(@work[@image_sizes_key])}
                id="utils-image-sizes-running"
                data-remaining={@image_sizes_remaining}
                data-pages={@image_sizes_pages}
              >
                <%= cond do %>
                  <% @image_sizes_remaining > 0 -> %>
                    {ngettext(
                      "Recreating image sizes: %{count} image left",
                      "Recreating image sizes: %{count} images left",
                      @image_sizes_remaining
                    )}
                  <% @image_sizes_pages > 0 -> %>
                    {ngettext(
                      "Updating pages: %{count} page left",
                      "Updating pages: %{count} pages left",
                      @image_sizes_pages
                    )}
                  <% true -> %>
                    {gettext("Recreating image sizes")}
                <% end %>
              </small>
              <small :if={@image_failures} id="utils-image-failures" data-count={@image_failures.count}>
                {ngettext(
                  "%{count} image could not be recreated:",
                  "%{count} images could not be recreated:",
                  @image_failures.count
                )}
                <%= for {image, index} <- Enum.with_index(Enum.take(@image_failures.images, 10)) do %>
                  {if index > 0, do: ", "}<.link
                    navigate={"/admin/assets/images/update/#{image.id}"}
                    data-image-id={image.id}
                  >{image_name(image)}</.link>
                <% end %>
                <span :if={@image_failures.count > 10}>
                  {gettext("and %{count} more", count: @image_failures.count - 10)}
                </span>
              </small>
              <small :if={!@image_tasks["recreate_sizes"] && @changed_images > 0}>
                {ngettext(
                  "%{count} image was made with older settings",
                  "%{count} images were made with older settings",
                  @changed_images
                )}
              </small>
              <small :if={!@image_tasks["recreate_sizes"] && @unsynced_media} id="utils-unsynced-media">
                {gettext("No image files found under %{path}. Is the media synced to this server?", path: @unsynced_media)}
              </small>
              <small :if={!@image_tasks["recreate_sizes"] && @changed_images == 0} class="utils-empty-status">
                {gettext("All images match their settings")}
              </small>
              <small :if={@image_run} id="utils-image-run" data-adopted={@image_run.adopted}>
                {ngettext(
                  "%{count} image already matched its settings",
                  "%{count} images already matched their settings",
                  @image_run.adopted
                )}
              </small>
            </div>
            <div class="utils-row-actions">
              <button
                type="button"
                class="btn"
                phx-click="recreate_image_sizes"
                disabled={@image_tasks["recreate_sizes"]}
                data-confirm-title={gettext("Recreate the sizes of every image?")}
                data-confirm={gettext("This runs in the background and can take a long time for a large library.")}
                data-confirm-ok={gettext("Recreate sizes")}
              >
                {gettext("Recreate image sizes")}
              </button>
              <button
                type="button"
                class={["btn", @changed_images > 0 && !@unsynced_media && "btn--primary"]}
                phx-click="recreate_changed_image_sizes"
                disabled={@image_tasks["recreate_sizes"] || @changed_images == 0}
                data-confirm-title={gettext("Recreate the sizes of changed images?")}
                data-confirm={gettext("Only images made with older settings are recreated. This runs in the background.")}
                data-confirm-ok={gettext("Recreate sizes")}
              >
                {gettext("Recreate changed images")}
              </button>
            </div>
          </article>
          <article id="utils-dominant-colors">
            <div>
              <h3>{gettext("Dominant colors")}</h3><p>
                {gettext("Read the dominant color of every image again. It is used as a placeholder while images load.")}
              </p>
              <small :if={@image_tasks["dominant_colors"]}>{gettext("Running in the background")}</small>
            </div>
            <button
              type="button"
              class="btn"
              phx-click="recalculate_dominant_colors"
              disabled={@image_tasks["dominant_colors"]}
              data-confirm-title={gettext("Read the dominant color of every image again?")}
              data-confirm={gettext("This runs in the background.")}
              data-confirm-ok={gettext("Recalculate colors")}
            >
              {gettext("Recalculate colors")}
            </button>
          </article>
        </div>
      </section>
      <footer class="utils-system-info" aria-label={gettext("System information")}>
        <h2>{gettext("System information")}</h2>
        <dl>
          <div>
            <dt>{gettext("Timezone")}</dt><dd>{@info.timezone}</dd>
          </div>
          <div>
            <dt>{gettext("Locale")}</dt><dd>{@info.locale}</dd>
          </div>
          <div>
            <dt>{gettext("Concurrency")}</dt><dd>{@info.concurrency}</dd>
          </div>
          <div>
            <dt>{gettext("Image jobs")}</dt><dd>{@info.concurrent_image_jobs}</dd>
          </div>
        </dl>
      </footer>
    </div>
    """
  end

  defp subscribe_lockdown(socket) do
    Phoenix.PubSub.subscribe(Brando.pubsub(), lockdown_topic(socket.assigns.configuration_scope))
    socket
  end

  defp lockdown_topic(%Scope{kind: kind, site_id: id}), do: "brando:lockdown:#{kind}:#{id}"

  defp assign_lockdown(socket) do
    assign(socket, :lockdown, Lockdown.settings(socket.assigns.configuration_scope))
  end

  defp lockdown_row(assigns) do
    ~H"""
    <article id="utils-lockdown">
      <div>
        <h3 id="lockdown-title">{gettext("Password protection")}</h3>
        <div id="lockdown-description" role="status">
          <p :if={@settings.static?}>
            {gettext("Protect this site at its static host. Brando cannot restrict access to published files.")}
          </p>
          <p :if={!@settings.static? && !@settings.wired?}>
            {gettext("Brando cannot verify password protection. Ask a developer to check the public routes and visitor form.")}
          </p>
          <p :if={!@settings.static? && @settings.wired?}>
            {gettext("Require a visitor password on this site in every environment. The admin stays accessible.")}
          </p>
          <small :if={!@settings.static? && @settings.wired? && !@settings.password?}>
            {if @settings.enabled?,
              do: gettext("The visitor password was removed. The site stays locked until you turn protection off."),
              else: gettext("Configure a visitor password before turning protection on.")}
          </small>
          <small :if={!@settings.static? && @settings.wired? && @settings.configured?}>
            {gettext("Application configuration also locks the site, even with this switch off.")}
          </small>
        </div>
      </div>
      <button
        :if={!@settings.static? && @settings.wired?}
        type="button"
        class="btn btn--pill"
        role="switch"
        aria-checked={to_string(@settings.enabled?)}
        aria-labelledby="lockdown-title"
        aria-describedby="lockdown-description"
        disabled={!@settings.enabled? && !@settings.password?}
        phx-click="set_lockdown"
        phx-value-enabled={to_string(!@settings.enabled?)}
      >
        <span class={["override-toggle-btn", @settings.enabled? && "active"]} aria-hidden="true"></span>
        {if @settings.enabled?, do: gettext("On"), else: gettext("Off")}
      </button>
      <button
        :if={(@settings.static? || !@settings.wired?) && @settings.enabled?}
        type="button"
        class="btn"
        phx-click="set_lockdown"
        phx-value-enabled="false"
      >{gettext("Remove dynamic site lock")}</button>
    </article>
    """
  end

  def handle_params(params, url, socket) do
    uri = URI.parse(url)

    {:noreply,
     socket
     |> assign(:params, params)
     |> assign(:uri, uri)}
  end

  def handle_event("set_lockdown", %{"enabled" => enabled}, socket) when enabled in ["true", "false"] do
    scope = socket.assigns.configuration_scope

    case Lockdown.set_enabled(scope, enabled == "true") do
      :ok ->
        Phoenix.PubSub.broadcast_from(Brando.pubsub(), self(), lockdown_topic(scope), :lockdown_changed)
        {:noreply, assign_lockdown(socket)}

      {:error, :forbidden} ->
        {:noreply, redirect(socket, to: "/admin/access-denied")}

      {:error, _reason} ->
        {:noreply, assign_lockdown(socket)}
    end
  end

  def handle_event("authorization_" <> event, params, socket) do
    if Configuration.allowed?(socket.assigns.configuration_scope) do
      authorization_event(event, params, socket)
    else
      {:noreply, redirect(socket, to: "/admin/access-denied")}
    end
  end

  # Re-runs the system check; "refresh" is a read for authorization
  def handle_event("refresh", _, socket) do
    if socket.assigns.system_check do
      {:noreply, start_system_check(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("sync_identifiers", _, socket) do
    Brando.Blueprint.Identifier.sync()
    send(self(), {:toast, gettext("Identifiers synced.")})

    {:noreply, socket}
  end

  # Superusers only: it empties every site's cached pages on every server
  def handle_event("clear_caches", _, socket) do
    user = socket.assigns.current_user

    if Boundary.superuser?(user) do
      {:ok, summary} = Brando.Cache.clear_all()
      Brando.Activity.caches_cleared(user, summary)
      send(self(), {:toast, gettext("Caches cleared.")})
      {:noreply, assign(socket, :caches_cleared, summary)}
    else
      send(self(), {:toast, gettext("You do not have permission for this action.")})
      {:noreply, socket}
    end
  end

  def handle_event("render_history", params, socket) do
    page =
      case {socket.assigns.render_history, params["direction"]} do
        {%{page: page, more: true}, "next"} -> page + 1
        {%{page: page}, "previous"} -> max(0, page - 1)
        _ -> 0
      end

    {:noreply, assign_render_history(socket, page)}
  end

  def handle_event("render_recovery", params, socket) do
    message =
      case RenderState.act(params["action"], params["token"], socket.assigns.current_user) do
        {:ok, :restored} -> gettext("Previous HTML restored.")
        {:ok, _} -> gettext("Render queued. Refresh the list to check the result.")
        {:error, :forbidden} -> gettext("You do not have permission for this action.")
        {:error, :stale} -> gettext("The entry has changed. Its HTML was left in place.")
        _ -> gettext("This render is no longer available. Refresh the list and try again.")
      end

    send(self(), {:toast, message})
    {:noreply, assign_render_history(socket, 0)}
  end

  def handle_event("image_delivery", %{"action" => action}, socket) do
    case ImageDeliveryMaintenance.start(action, socket.assigns.current_user) do
      {:ok, _} ->
        send(self(), {:toast, gettext("Image CDN task queued.")})
        {:noreply, assign_delivery(socket)}

      {:error, _} ->
        send(self(), {:toast, gettext("Could not start the image CDN task.")})
        {:noreply, socket}
    end
  end

  def handle_event("rebuild_search_index", _, socket) do
    case Search.queue_rebuild(socket.assigns.current_user) do
      {:ok, _job} ->
        {:noreply, update(socket, :search_index, &queued/1)}

      {:error, :already_running} ->
        send(self(), {:toast, gettext("This is already running.")})
        {:noreply, update(socket, :search_index, &queued/1)}

      {:error, _reason} ->
        send(self(), {:toast, gettext("The operation could not be completed. Check the application logs and try again.")})
        {:noreply, socket}
    end
  end

  # The sitemap is the site's, read from its live environment whichever is selected
  def handle_event("generate_sitemap", _, socket) do
    Brando.Sitemap.generate_sitemap()
    send(self(), {:toast, sitemap_generated(Brando.Sitemap.source_environment())})

    {:noreply, assign_sitemap(socket)}
  end

  # The row shows the run's work, so no toast says it started
  def handle_event("recreate_image_sizes", _, socket) do
    socket.assigns.current_user
    |> Images.Processing.recreate_sizes_for_images()
    |> image_task_started(assign(socket, :image_run, nil), nil)
  end

  def handle_event("recreate_changed_image_sizes", _, socket) do
    socket.assigns.current_user
    |> Images.Processing.recreate_sizes_for_changed_images()
    |> image_task_started(assign(socket, :image_run, nil), nil)
  end

  def handle_event("recalculate_dominant_colors", _, socket) do
    socket.assigns.current_user
    |> Images.Processing.set_dominant_color_for_images()
    |> image_task_started(socket, gettext("Recalculating dominant colors in the background."))
  end

  defp image_task_started({:ok, _job}, socket, message) do
    if message, do: send(self(), {:toast, message})
    {:noreply, assign_image_tasks(socket)}
  end

  defp image_task_started({:error, :already_running}, socket, _message) do
    send(self(), {:toast, gettext("This is already running.")})
    {:noreply, assign_image_tasks(socket)}
  end

  defp image_task_started({:error, :forbidden}, socket, _message) do
    send(self(), {:toast, gettext("You do not have permission for this action.")})
    {:noreply, socket}
  end

  defp image_task_started({:error, _reason}, socket, _message) do
    send(self(), {:toast, gettext("The operation could not be completed. Check the application logs and try again.")})
    {:noreply, socket}
  end

  defp delivery_error("edge_unavailable"), do: gettext("Check the CDN hostname and public access to every size.")

  defp delivery_error("source_public"),
    do: gettext("The original is public. Check its permissions and purge the CDN cache.")

  defp delivery_error(reason), do: reason

  defp image_name(%{path: path}) when is_binary(path), do: Path.basename(path)
  defp image_name(%{id: id}), do: gettext("Image #%{id}", id: id)

  defp sitemap_generated(%{key: key, name: name}) do
    if key == Brando.Tenant.environment_key_of(Brando.Tenant.current_prefix()),
      do: gettext("Generated sitemap."),
      else: gettext("Generated the sitemap from %{environment}, the live environment.", environment: name)
  end

  defp sitemap_generated(_no_live_environment), do: gettext("Generated sitemap.")

  # What `Brando.Cache.clear_all/0` covers on this install
  defp caches_description(:none),
    do:
      gettext(
        "Empty the cached pages, fragments and modules on every server, and reload identity, SEO, globals, palettes and menus."
      )

  defp caches_description(:single),
    do:
      gettext(
        "Empty every environment's cached pages, fragments and modules on every server, and reload their identity, SEO, globals, palettes and menus, and the list of sites and environments."
      )

  defp caches_description(:multi),
    do:
      gettext(
        "Empty every site's cached pages, fragments and modules on every server, and reload their identity, SEO, globals, palettes and menus, the list of sites and environments, and each site's access to the shared library."
      )

  defp caches_cleared(summary) do
    count = summary.query_entries
    emptied = ngettext("Emptied %{count} cached entry", "Emptied %{count} cached entries", count, count: count)

    [
      emptied,
      Activity.rebuilt_phrase(summary.site_caches),
      Activity.reloaded_phrase(summary.site_structure),
      Activity.skipped_phrase(summary.skipped)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # In a test, the checks' tasks join the page's SQL sandbox (`Brando.Doctor.run/1`).
  defp sandbox_owner(socket) do
    if Application.get_env(Brando.otp_app(), :sql_sandbox, false), do: get_connect_info(socket, :user_agent)
  end

  # The checks query and read files, so they run beside the page rather than
  # holding up its first render. What a run shows depends on whether the viewer
  # is a superuser, read again for each run; `system_check_superuser?` keeps
  # what the running or shown results were made for.
  defp start_system_check(socket) do
    prefix = Brando.Tenant.current_prefix()
    locale = Gettext.get_locale(Brando.Gettext)
    sandbox = socket.assigns.doctor_sandbox
    superuser? = Boundary.superuser?(socket.assigns.current_user)

    socket
    |> assign(superuser?: superuser?, system_check_superuser?: superuser?)
    |> assign(system_check: nil, system_check_failed: false)
    |> start_async(:system_check, fn ->
      Brando.Doctor.run(mode: :admin, prefix: prefix, locale: locale, sandbox: sandbox, superuser?: superuser?)
    end)
  end

  defp assign_authorization_tools(socket, params) do
    user = socket.assigns.current_user
    scope = if params["scope"] == "installation", do: Scope.installation(user), else: Scope.current(user)
    allowed? = Configuration.allowed?(scope)

    socket
    |> assign(:configuration_scope, scope)
    |> assign(:configuration_scope_label, scope_label(scope, socket.assigns[:current_site]))
    |> assign(:authorization_tools?, allowed?)
    |> assign(:legacy_mode?, !Engine.enabled?())
    |> assign(:migration_report, nil)
    |> assign(:authorization_busy, nil)
    |> assign(:authorization_message, nil)
    |> assign(:authorization_error, nil)
    |> assign(:authorization_backfilled?, false)
    |> assign(:configuration_preview, nil)
    |> assign(:configuration_json, nil)
    |> assign(:configuration_download, nil)
    |> allow_upload(:authorization_config, accept: ~w(.json), max_entries: 1, max_file_size: Configuration.max_bytes())
  end

  defp authorization_event(event, _, socket) when event in ["report", "backfill"] do
    if socket.assigns.authorization_busy do
      {:noreply, socket}
    else
      scope = socket.assigns.configuration_scope

      {:noreply,
       socket
       |> assign(:authorization_busy, event)
       |> assign(:authorization_error, nil)
       |> assign(:authorization_message, nil)
       |> start_async(:authorization_migration, fn ->
         if event == "report", do: Configuration.report(scope), else: Configuration.backfill(scope)
       end)}
    end
  end

  defp authorization_event("export", _, socket) do
    case Configuration.export(socket.assigns.configuration_scope) do
      {:ok, json} ->
        {:noreply,
         socket
         |> assign(:configuration_download, "data:application/json;base64," <> Base.encode64(json))
         |> assign(:authorization_error, nil)}

      {:error, reason} ->
        authorization_error(socket, reason)
    end
  end

  defp authorization_event("validate", _, socket) do
    {:noreply,
     socket
     |> assign(:configuration_preview, nil)
     |> assign(:configuration_json, nil)
     |> assign(:authorization_error, nil)}
  end

  defp authorization_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :authorization_config, ref)}
  end

  defp authorization_event("preview", _, socket) do
    case uploaded_entries(socket, :authorization_config) do
      {[_], []} ->
        [json] =
          consume_uploaded_entries(socket, :authorization_config, fn %{path: path}, _ -> {:ok, File.read!(path)} end)

        case Configuration.preview(socket.assigns.configuration_scope, json) do
          {:ok, preview} ->
            {:noreply,
             socket
             |> assign(:configuration_json, json)
             |> assign(:configuration_preview, preview)
             |> assign(:authorization_error, nil)
             |> assign(:authorization_message, nil)}

          {:error, reason} ->
            authorization_error(socket, reason)
        end

      _ ->
        authorization_error(socket, {:invalid_config, gettext("Choose a JSON file and wait for the upload to finish.")})
    end
  end

  defp authorization_event("cancel_preview", _, socket) do
    {:noreply, socket |> assign(:configuration_preview, nil) |> assign(:configuration_json, nil)}
  end

  defp authorization_event("apply", _, %{assigns: %{configuration_preview: nil}} = socket), do: {:noreply, socket}

  defp authorization_event("apply", _, socket) do
    case Configuration.apply(
           socket.assigns.configuration_scope,
           socket.assigns.configuration_json,
           socket.assigns.configuration_preview.revision
         ) do
      {:ok, result} ->
        {:noreply,
         socket
         |> assign(:configuration_preview, nil)
         |> assign(:configuration_json, nil)
         |> assign(:configuration_download, nil)
         |> assign(:authorization_error, nil)
         |> assign(
           :authorization_message,
           gettext(
             "Configuration imported. %{created} groups created, %{updated} updated, %{unchanged} unchanged. Memberships preserved.",
             created: result.created,
             updated: result.updated,
             unchanged: result.unchanged
           )
         )}

      {:error, :stale} ->
        socket = socket |> assign(:configuration_preview, nil) |> assign(:configuration_json, nil)
        authorization_error(socket, :stale)

      {:error, reason} ->
        authorization_error(socket, reason)
    end
  end

  defp authorization_event(_, _, socket), do: {:noreply, socket}

  # A job that already ran (Oban's inline testing mode) has reported by now
  defp queued(%{state: state} = index) when state in [:idle, :done, :failed], do: %{index | state: :queued}
  defp queued(index), do: index

  # On an authorization change (`BrandoAdmin.Authorization`): what only a
  # superuser sees goes, and a run made for one is made again
  def refresh_authorization(%{assigns: %{system_check_superuser?: true}} = socket) do
    socket = assign_lockdown(socket)

    if Boundary.superuser?(socket.assigns.current_user),
      do: socket,
      else: start_system_check(socket)
  end

  def refresh_authorization(%{assigns: %{socket_connected: true}} = socket) do
    socket
    |> assign_lockdown()
    |> assign(:superuser?, Boundary.superuser?(socket.assigns.current_user))
  end

  def refresh_authorization(socket), do: socket

  def handle_info(:lockdown_changed, socket), do: {:noreply, assign_lockdown(socket)}

  def handle_info({:search_index, %{state: :done, done: count}}, socket) do
    send(
      self(),
      {:toast, ngettext("Search index rebuilt: %{count} entry.", "Search index rebuilt: %{count} entries.", count)}
    )

    {:noreply,
     assign(socket, :search_index, %{
       state: :done,
       done: count,
       total: count,
       count: Search.count(),
       rebuilt_at: Search.rebuilt_at()
     })}
  end

  def handle_info({:search_index, %{state: state, done: done, total: total}}, socket) do
    {:noreply, update(socket, :search_index, &%{&1 | state: state, done: done, total: total})}
  end

  # A run started, by this admin or another: both buttons wait for it
  def handle_info({:image_maintenance, %{state: :started}}, socket) do
    {:noreply, assign_image_tasks(socket)}
  end

  def handle_info({:image_maintenance, %{state: state} = run}, socket) do
    socket = assign(socket, :image_run, run)
    {:noreply, if(state == :done, do: assign_image_tasks(socket), else: socket)}
  end

  # While a run goes on, a check reads only the run; the rest is read again
  # when it ends
  def handle_info(:refresh_delivery, socket) do
    {:noreply, socket |> assign(:delivery_poll, false) |> assign_delivery()}
  end

  def handle_info(:check_image_tasks, socket) do
    socket = assign(socket, :image_tasks_poll, false)

    case SizeRun.status() do
      %{running?: true} = status -> {:noreply, socket |> assign_size_run(status) |> poll_image_tasks()}
      _ended -> {:noreply, assign_image_tasks(socket)}
    end
  end

  # Results made for a superuser are shown only while the viewer still is one
  def handle_async(:system_check, {:ok, results}, socket) do
    if socket.assigns.system_check_superuser? and not Boundary.superuser?(socket.assigns.current_user),
      do: {:noreply, start_system_check(socket)},
      else: {:noreply, assign(socket, system_check: results, system_check_failed: false)}
  end

  def handle_async(:system_check, {:exit, _reason}, socket) do
    {:noreply, assign(socket, system_check: nil, system_check_failed: true)}
  end

  def handle_async(:authorization_migration, result, socket) do
    if Configuration.allowed?(socket.assigns.configuration_scope) do
      backfilled? = socket.assigns.authorization_busy == "backfill"
      socket = assign(socket, :authorization_busy, nil)

      case result do
        {:ok, {:ok, report}} ->
          {:noreply,
           socket
           |> assign(:migration_report, report)
           |> assign(:authorization_backfilled?, socket.assigns.authorization_backfilled? or backfilled?)
           |> assign(:configuration_download, nil)
           |> assign(
             :authorization_message,
             if(backfilled?,
               do:
                 gettext("Groups prepared. Existing permission edits and previously removed memberships were preserved."),
               else: gettext("Report ready. Review application rules before switching to groups.")
             )
           )}

        {:ok, {:error, reason}} ->
          authorization_error(socket, reason)

        {:exit, _} ->
          authorization_error(socket, :failed)
      end
    else
      {:noreply, redirect(socket, to: "/admin/access-denied")}
    end
  end

  defp authorization_error(socket, reason), do: {:noreply, assign(socket, :authorization_error, error_message(reason))}
  defp error_message({:invalid_config, message}), do: message

  defp error_message(:stale),
    do: gettext("Groups or memberships changed after this preview. Choose the file again to review the latest changes.")

  defp error_message(:forbidden), do: gettext("Only an active Superuser can use authorization tools.")

  defp error_message(:site_not_found),
    do: gettext("The configured site was not found. Check the site configuration before preparing groups.")

  defp error_message(_), do: gettext("The operation could not be completed. Check the application logs and try again.")
  defp scope_label(%{kind: :installation}, _), do: gettext("Entire installation")
  defp scope_label(%{kind: :standalone}, _), do: gettext("This workspace")
  defp scope_label(_, %{name: name}), do: name
  defp scope_label(_, _), do: gettext("Selected site")
end

defmodule BrandoAdmin.Sites.ImpactLive do
  @moduledoc false
  use BrandoAdmin, :live_view
  use Gettext, backend: Brando.Gettext

  alias Brando.Impact
  alias Brando.Impact.Sources
  alias Brando.Impact.Visual
  alias Brando.SSG.Build
  alias Brando.SSG.Builds
  alias Brando.SSG.Publishing
  alias Brando.Tenant.Registry
  alias BrandoAdmin.Components.ImpactVisual
  alias BrandoAdmin.Components.TextDiff

  on_mount({BrandoAdmin.Reauth, events: ~w(deploy)})

  @batch 30
  @tabs ~w(introduced existing resolved unverified)a

  @impl Phoenix.LiveView
  def mount(%{"build_id" => id}, _session, socket) do
    with %{delivery_mode: :static, id: site_id} <- socket.assigns[:current_site],
         %{status: :active} = site <- Registry.get_site(site_id),
         {id, ""} when id > 0 and id <= 9_223_372_036_854_775_807 <- Integer.parse(id) do
      if connected?(socket), do: Phoenix.PubSub.subscribe(Brando.pubsub(), Builds.topic(site))

      socket =
        assign(socket,
          socket_connected: connected?(socket),
          can_deploy: false,
          site: site,
          build_id: id,
          state: :waiting,
          candidate: nil,
          baseline: nil,
          report: nil,
          error: nil,
          progress: nil,
          tab: :introduced,
          limit: @batch,
          shown: @batch,
          selected: nil,
          sandbox:
            if(connected?(socket) && Application.get_env(Brando.otp_app(), :sql_sandbox, false),
              do: get_connect_info(socket, :user_agent)
            ),
          page_view: "content",
          usage: nil,
          visual: nil,
          details: nil
        )

      socket =
        socket
        |> attach_hook(:review_access, :handle_event, &guard_review/3)
        |> attach_hook(:review_access, :handle_async, &guard_review/3)

      {:ok, if(connected?(socket), do: load(socket), else: refresh_authorization(socket))}
    else
      _ -> {:ok, redirect(socket, to: "/admin/access-denied")}
    end
  end

  defp load(socket), do: with_access(socket, &load/2)

  defp load(socket, access) do
    site = socket.assigns.site
    id = site.id

    case Builds.get_build(socket.assigns.build_id) do
      %Build{site_id: ^id, status: :ready, pruned_at: nil} = candidate ->
        compare(socket, site, candidate, access)

      %Build{site_id: ^id, status: state} = build when state in [:queued, :building] ->
        assign(socket, candidate: build)

      _other ->
        assign(socket, state: :unavailable)
    end
  end

  # The task needs only the artifacts. Leaving the page stops the scan.
  defp compare(socket, site, candidate, access) do
    baseline = Builds.deployed_build(site.id)
    parent = self()
    progress = fn version, n, total -> send(parent, {:progress, version, n, total}) end

    socket
    |> assign(candidate: candidate, baseline: baseline, state: :checking)
    |> allow_deploy(access)
    |> start_async(:compare, fn -> Impact.compare(site, baseline, candidate, progress) end)
  end

  # A legacy site assignment can change without affecting the global role
  # or the user's standing. Recheck before a read and before returning its result.
  defp guard_review(_name, _payload, socket) do
    socket = with_access(socket, &allow_deploy/2)
    if socket.redirected, do: {:halt, socket}, else: {:cont, socket}
  end

  def refresh_authorization(socket) do
    with_access(socket, fn socket, access ->
      socket |> allow_deploy(access) |> refresh_visual()
    end)
  end

  # The viewer ignores patches. Remove it while rebuilding its sources and
  # give the new task its own ref so a result already in flight cannot win.
  defp refresh_visual(%{assigns: %{state: :ready, visual: visual} = assigns} = socket)
       when visual not in [nil, :unavailable] do
    socket
    |> stop_visual()
    |> start_visual(Enum.at(assigns.report.pages, assigns.selected))
    |> assign(:page_view, assigns.page_view)
  end

  defp refresh_visual(socket), do: socket

  defp with_access(socket, fun) do
    case Publishing.review_access(socket.assigns.site, socket.assigns.current_user) do
      :none -> redirect(socket, to: "/admin/access-denied")
      access -> fun.(socket, access)
    end
  end

  defp allow_deploy(socket, access) do
    %{site: site, candidate: candidate} = socket.assigns

    can_deploy =
      access == :deploy &&
        Builds.deploy_target?(site) && candidate && Builds.deploy_target?(candidate.deploy_config)

    assign(socket, :can_deploy, can_deploy)
  end

  @impl Phoenix.LiveView
  def handle_async(_name, _result, %{assigns: %{state: :stale}} = socket), do: {:noreply, socket}

  def handle_async(:compare, {:ok, {:ok, report}}, %{assigns: %{state: :checking}} = socket) do
    {:noreply, assign(socket, state: :ready, report: report)}
  end

  def handle_async({:visual, n, ref}, result, %{assigns: %{selected: n, visual: {:loading, ref}}} = socket) do
    case result do
      {:ok, {:ok, frames}} -> {:noreply, assign(socket, visual: frames)}
      _ -> {:noreply, assign(socket, visual: :unavailable, page_view: "content")}
    end
  end

  def handle_async({:visual, _, _}, _result, socket), do: {:noreply, socket}

  def handle_async({:details, n}, {:ok, {:ok, details}}, %{assigns: %{selected: n}} = socket),
    do: {:noreply, assign(socket, details: details)}

  def handle_async({:details, n}, _result, %{assigns: %{selected: selected}} = socket) when n != selected,
    do: {:noreply, socket}

  def handle_async(_name, _result, socket), do: {:noreply, assign(socket, state: :unavailable)}

  @impl Phoenix.LiveView
  def handle_info({:progress, version, n, total}, socket) do
    {:noreply,
     assign(socket, progress: gettext("Checking %{version} · %{n} of %{total}", version: version, n: n, total: total))}
  end

  def handle_info({:ssg_build_updated, build}, %{assigns: %{state: :waiting}} = socket) do
    {:noreply, if(build.id == socket.assigns.build_id, do: load(socket), else: socket)}
  end

  def handle_info({:ssg_build_updated, build}, socket) do
    %{build_id: id, baseline: baseline} = socket.assigns

    stale? =
      (build.status == :deployed && build.id != (baseline && baseline.id)) ||
        (build.id == id && (build.status != :ready || build.pruned_at))

    {:noreply, if(stale?, do: assign(stop_visual(socket), state: :stale), else: socket)}
  end

  def handle_info({:ssg_content_changed, id}, %{assigns: %{candidate: %{environment_id: id}, usage: %{}}} = socket) do
    {:noreply, with_access(socket, fn socket, _ -> update_usage(socket, %{}) end)}
  end

  def handle_info({:ssg_content_changed, _id}, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("review_tab", %{"tab" => tab}, socket) do
    key = Enum.find(@tabs, :introduced, &(Atom.to_string(&1) == tab))
    {:noreply, assign(socket, tab: key, shown: @batch)}
  end

  def handle_event("review_more", %{"list" => "pages"}, socket), do: {:noreply, update(socket, :limit, &(&1 + @batch))}
  def handle_event("review_more", _params, socket), do: {:noreply, update(socket, :shown, &(&1 + @batch))}

  def handle_event("review_usage", params, %{assigns: %{state: :ready, visual: %{proposed: %{}}}} = socket) do
    {:noreply, update_usage(socket, params)}
  end

  def handle_event("review_page", %{"view" => view, "index" => index}, socket) do
    %{selected: n, visual: visual, state: state} = socket.assigns

    if state == :ready and visual not in [nil, :unavailable] and index == to_string(n) and view in ~w(visual content) do
      {:noreply, assign(socket, :page_view, view)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("review_page", %{"index" => index} = params, %{assigns: %{state: :ready}} = socket)
      when is_binary(index) do
    %{site: site, candidate: candidate, baseline: baseline, report: report, selected: selected} = socket.assigns

    with {n, ""} when n >= 0 <- Integer.parse(index),
         %{} = row <- Enum.at(report.pages, n) do
      socket = stop_visual(socket)

      if n == selected and not Map.has_key?(params, "open") do
        {:noreply, assign(socket, selected: nil, details: nil)}
      else
        {:noreply,
         socket
         |> focus_page(params, n)
         |> assign(
           selected: n,
           limit: max(n + 1, socket.assigns.limit),
           details: nil,
           before_url: preview_url(baseline, site, socket.host_uri),
           after_url: preview_url(candidate, site, socket.host_uri)
         )
         |> open_comparison(row)
         |> start_async({:details, n}, fn -> Impact.details(site, baseline, candidate, row) end)}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("deploy", _params, %{assigns: %{state: :ready, can_deploy: true}} = socket) do
    %{site: site, baseline: baseline, candidate: candidate, current_user: user} = socket.assigns

    case Publishing.publish_review(site, candidate.id, baseline && baseline.id, user) do
      {:ok, _job} ->
        {:noreply, push_navigate(socket, to: "/admin/config/publishing#ssg-build-#{candidate.id}")}

      {:error, :stale_review} ->
        {:noreply, assign(socket, state: :stale)}

      _ ->
        {:noreply,
         assign(socket, error: gettext("Could not deploy this build. Check the delivery setup and your permissions."))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp update_usage(socket, params) do
    %{report: report, selected: selected, usage: usage, visual: visual} = socket.assigns
    %{site: site, candidate: candidate, current_user: user} = socket.assigns
    sources = visual.proposed.sources
    fetch = &Sources.refresh(sources, &1, site, candidate, user)
    next = ImpactVisual.usage(usage, params, fetch, report.pages, selected)
    uid = params["uid"] || (usage && usage.uid)

    # Losing a known source also invalidates its links in the ignored viewer.
    if is_nil(next) and params["close"] != true and Enum.any?(sources, &(&1.uid == uid)) do
      refresh_visual(socket)
    else
      assign(socket, usage: next)
    end
  end

  defp open_comparison(socket, row) do
    if Visual.available?(row), do: start_visual(socket, row), else: assign(socket, page_view: "content")
  end

  defp start_visual(socket, row) do
    %{site: site, candidate: candidate, baseline: baseline, selected: n, current_user: user} = socket.assigns
    ref = make_ref()
    sandbox = socket.assigns.sandbox
    origin = socket.host_uri
    locale = Gettext.get_locale(Brando.Gettext)

    task =
      Brando.Tenant.capture_context(fn ->
        if sandbox, do: Phoenix.Ecto.SQL.Sandbox.allow(sandbox, Ecto.Adapters.SQL.Sandbox)

        Gettext.with_locale(Brando.Gettext, locale, fn -> Visual.compare(site, baseline, candidate, row, user, origin) end)
      end)

    socket
    |> assign(page_view: "visual", visual: {:loading, ref})
    |> start_async({:visual, n, ref}, task)
  end

  defp focus_page(socket, %{"open" => "true"}, n), do: push_event(socket, "impact:open", %{index: n})
  defp focus_page(socket, _, _), do: socket

  defp stop_visual(%{assigns: %{selected: n, visual: {:loading, ref}}} = socket) do
    socket |> cancel_async({:visual, n, ref}) |> assign(visual: nil, usage: nil)
  end

  defp stop_visual(socket), do: assign(socket, visual: nil, usage: nil)

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="publishing-screen impact-review" id="impact-review">
      <header class="publishing-heading">
        <div>
          <span class="publishing-eyebrow">{@site.name} · {gettext("Publishing")}</span>
          <h1>{gettext("Review changes")}</h1>
          <p :if={@candidate && @state != :waiting}>
            {if @baseline, do: gettext("Deployed %{version}", version: @baseline.version), else: gettext("First publication")} → {@candidate.version} · {@candidate.environment_name}
          </p>
        </div>
        <div class="publishing-heading-actions">
          <.link class="btn" navigate="/admin/config/publishing">{gettext("Back to publishing")}</.link>
          <button
            :if={@state == :ready && @can_deploy}
            type="button"
            class="btn btn--primary"
            phx-click="deploy"
            data-confirm-title={gettext("Deploy %{version}?", version: @candidate.version)}
            data-confirm={gettext("Only the reviewed build will go live. Later edits are excluded.")}
            data-confirm-ok={gettext("Deploy")}
          >{gettext("Deploy %{version}", version: @candidate.version)}</button>
        </div>
      </header>

      <p :if={@error} class="publishing-notice" role="alert">{@error}</p>
      <p :if={@state == :waiting} role="status">{gettext("Waiting for the build…")}</p>
      <p :if={@state == :checking} role="status">{@progress || gettext("Checking pages…")}</p>
      <p :if={@state == :unavailable} class="publishing-notice" role="alert">
        {gettext("Could not read both builds. Check the build history and try again.")}
      </p>
      <div :if={@state == :stale} class="publishing-notice" role="alert">
        <p>{gettext("The builds changed during this review. Compare them again before deploying.")}</p>
        <a class="btn" href={"/admin/config/publishing/review/#{@build_id}"}>{gettext("Compare again")}</a>
      </div>

      <%= if @state == :ready do %>
        <section class="publishing-card">
          <div class="publishing-card-head">
            <h2>{gettext("Publishing checks")}</h2>
            <span class="dim">{ngettext("%{count} page checked", "%{count} pages checked", @report.checked)}</span>
          </div>
          <nav class="pill-tabs" aria-label={gettext("Publishing checks")}>
            <button
              :for={tab <- [:introduced, :existing, :resolved, :unverified]}
              type="button"
              phx-click="review_tab"
              phx-value-tab={tab}
              aria-pressed={to_string(@tab == tab)}
            >
              {label(tab)} <span class="pill-tabs-count">{length(@report.findings[tab])}</span>
            </button>
          </nav>
          <p :if={@report.findings[@tab] == []}>{empty(@tab)}</p>
          <div :if={@report.findings[@tab] != []} class="impact-list">
            <details
              :for={{item, index} <- Enum.with_index(Enum.take(@report.findings[@tab], @shown))}
              id={"impact-#{@tab}-#{index}"}
            >
              <summary>
                <span>{finding(item.kind)} <code :if={item.target}>{item.target}</code></span>
                <span class={["badge", @tab == :introduced && "badge--error", @tab == :resolved && "badge--success"]}>{ngettext(
                  "%{count} page",
                  "%{count} pages",
                  length(item.paths)
                )}</span>
              </summary>
              <ul>
                <li :for={path <- item.paths}><code>{path}</code></li>
              </ul>
            </details>
          </div>
          <button :if={length(@report.findings[@tab]) > @shown} class="btn" phx-click="review_more" phx-value-list="issues">{gettext(
            "Show more"
          )}</button>
          <p>{gettext("Checks use the saved build files. External URLs and browser behavior are outside this review.")}</p>
        </section>

        <ImpactVisual.dependencies groups={@report.shared} />
        <section class="publishing-card" id="impact-pages" phx-hook="Brando.ImpactPages">
          <div class="publishing-card-head">
            <h2>{gettext("Page changes")}</h2>
            <div class="impact-counts">
              <span :for={kind <- [:added, :modified, :removed]} class="badge">
                {label(kind)} {Map.get(@report.counts, kind, 0)}
              </span>
            </div>
          </div>
          <p :if={@report.pages == []}>{gettext("No page changes.")}</p>
          <div :if={@report.pages != []} class="impact-list">
            <div :for={{row, index} <- Enum.with_index(Enum.take(@report.pages, @limit))} id={"impact-page-#{index}"}>
              <button
                type="button"
                class="impact-row"
                phx-click="review_page"
                phx-value-index={index}
                aria-expanded={to_string(@selected == index)}
              >
                <.icon name="chevron-right" />
                <code>{row.path}</code>
                <small :if={row.state == :modified}>{Enum.map_join(row.layers, " · ", &label/1)}</small>
                <span class={["badge", tone(row.state)]}>{label(row.state)}</span>
              </button>
              <div :if={@selected == index} class="impact-details">
                <div class="impact-previews">
                  <nav :if={@visual not in [nil, :unavailable]} class="pill-tabs" aria-label={gettext("Page comparison")}>
                    <button
                      :for={{view, name} <- [{"visual", gettext("Visual")}, {"content", gettext("Content")}]}
                      type="button"
                      phx-click="review_page"
                      phx-value-index={index}
                      phx-value-view={view}
                      aria-pressed={to_string(@page_view == view)}
                    >
                      {name}
                    </button>
                  </nav>
                  <span :if={(@before_url && row.before) || (@after_url && row.proposed)}>{gettext("Preview")}</span>
                  <a :if={@before_url && row.before} href={preview(@before_url, row.path)} target="_blank" rel="noreferrer">
                    {gettext("Before")} · {@baseline.version} <.icon name="external-link" />
                  </a>
                  <a :if={@after_url && row.proposed} href={preview(@after_url, row.path)} target="_blank" rel="noreferrer">
                    {gettext("After")} · {@candidate.version} <.icon name="external-link" />
                  </a>
                </div>
                <div :if={@visual} hidden={@page_view == "content" && @visual != :unavailable}>
                  <ImpactVisual.viewer
                    visual={@visual}
                    id={"impact-visual-#{index}"}
                    path={row.path}
                    versions={%{before: @baseline && @baseline.version, proposed: @candidate.version}}
                    pages={@report.pages}
                  />
                </div>
                <%= if @page_view == "content" do %>
                  <p :if={is_nil(@details)} role="status">{gettext("Loading the changes…")}</p>
                  <p :if={row.layers == [:markup]}>{gettext("Other HTML attributes or markup changed.")}</p>
                  <p :for={path <- row.replaced}>{gettext("File contents changed")} <code>{path}</code></p>
                  <TextDiff.diff
                    :for={{layer, old, new} <- @details || []}
                    id={"impact-#{index}-#{layer}"}
                    label={label(layer)}
                    monospace={layer in [:markup, :metadata, :structure]}
                    before={old}
                    after={new}
                    context={2}
                  />
                <% end %>
              </div>
            </div>
          </div>
          <button :if={length(@report.pages) > @limit} class="btn" phx-click="review_more" phx-value-list="pages">{gettext(
            "Show more"
          )}</button>
        </section>
        <ImpactVisual.usage_drawer :if={is_map(@visual) && @visual.proposed} usage={@usage} />
        <TextDiff.diff
          :if={@report.redirects}
          id="impact-redirects"
          label={gettext("Redirects")}
          before={Enum.join(elem(@report.redirects, 0), "\n")}
          after={Enum.join(elem(@report.redirects, 1), "\n")}
          context={2}
        />
      <% end %>
    </div>
    """
  end

  defp preview_url(%Build{preview_expires_at: %DateTime{} = expires} = build, site, uri) do
    if DateTime.after?(expires, DateTime.utc_now()), do: Builds.preview_url(build, site, uri)
  end

  defp preview_url(_build, _site, _uri), do: nil

  defp preview(root, "/" <> relative), do: root <> relative

  defp tone(:added), do: "badge--success"
  defp tone(:removed), do: "badge--error"
  defp tone(:modified), do: nil

  defp label(:introduced), do: gettext("Introduced")
  defp label(:existing), do: gettext("Existing")
  defp label(:resolved), do: gettext("Resolved")
  defp label(:unverified), do: gettext("Unverified")
  defp label(:added), do: gettext("Added")
  defp label(:modified), do: gettext("Modified")
  defp label(:removed), do: gettext("Removed")
  defp label(:text), do: gettext("Text")
  defp label(:metadata), do: gettext("Metadata")
  defp label(:structure), do: gettext("Structure")
  defp label(:links), do: gettext("Links")
  defp label(:assets), do: gettext("Assets")
  defp label(:markup), do: gettext("HTML")

  defp empty(:introduced), do: gettext("No new issues found.")
  defp empty(:existing), do: gettext("No existing issues.")
  defp empty(:resolved), do: gettext("No issues resolved.")
  defp empty(:unverified), do: gettext("No unchecked internal destinations.")

  defp finding(:asset), do: gettext("Missing local file")
  defp finding(:alt), do: gettext("Image missing an alt attribute")
  defp finding(:alternate), do: gettext("Broken language alternative")
  defp finding(:language), do: gettext("Language alternative removed")
  defp finding(:link), do: gettext("Broken internal link")
  defp finding(:canonical), do: gettext("Missing, invalid or broken canonical link")
  defp finding(:empty), do: gettext("Empty page body")
  defp finding(:headings), do: gettext("Repeated main heading or skipped heading level")
  defp finding(:noindex), do: gettext("Page marked noindex")
  defp finding(:unverified), do: gettext("Could not verify destination")
  defp finding(:redirect), do: gettext("Broken redirect")
  defp finding(:loop), do: gettext("Redirect loop")
  defp finding(:removed), do: gettext("Page removed without a redirect")
end

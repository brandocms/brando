defmodule BrandoAdmin.Sites.EnvironmentLive do
  @moduledoc false

  use BrandoAdmin, :live_view
  use BrandoAdmin.Toast
  use Gettext, backend: Brando.Gettext

  # Deleting an environment or its archives, copying into one, setting one live,
  # creating or restoring one, cancelling a scheduled operation and giving one a
  # domain, which decides what a public host serves as surely as setting one live
  # does, ask for the password, a code or a passkey when the session has not
  # confirmed lately.
  on_mount(
    {BrandoAdmin.Reauth,
     events:
       ~w(delete_environment set_reviewed_live queue_set_live schedule_set_live prune_archives queue_copy schedule_copy update_domain create_environment rollback cancel_operation)}
  )

  import Ecto.Query, only: [from: 2]

  alias Brando.Environments
  alias Brando.Environments.Environment
  alias Brando.Impact.Environments, as: Impact
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Tenant.Access
  alias Brando.Tenant.Registry
  alias Brando.Tenant.ServedHosts
  alias Brando.Worker.EnvironmentCopy
  alias Brando.Worker.EnvironmentSetLive
  alias BrandoAdmin.Components.Content

  @manager_roles [:admin, :superuser]
  @host_fields [{"domain", :domain}, {"redirect_hosts", :redirect_hosts}]
  # The hosts form's `focused_field` values, and the id suffixes of their controls
  @focusable_controls %{"domain" => "domain", "redirect_hosts" => "redirect-hosts", "save" => "save"}

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      can_manage? = can_manage?(socket.assigns.current_user, socket.assigns[:current_site])

      socket =
        socket
        |> assign(:socket_connected, true)
        |> assign(:can_manage?, can_manage?)
        |> assign(:can_bind_hosts?, Brando.Authorization.Boundary.superuser?(socket.assigns.current_user))
        |> assign(:tenancy_enabled?, Tenant.enabled?())
        |> assign(:default_scheduled_at, default_scheduled_at())
        |> assign(:restoring, nil)
        |> assign(:environment_review, nil)
        |> assign(:host_drafts, %{})
        |> assign(:hosts_changed_elsewhere, MapSet.new())
        |> assign_served_hosts()
        |> refresh_data()

      subscribe_to_environments(socket.assigns.site)

      {:ok, socket}
    else
      {:ok, assign(socket, :socket_connected, false)}
    end
  end

  # After an authorization change (`BrandoAdmin.Authorization`): who may bind
  # hosts also decides who sees the served hosts file's error in detail
  def refresh_authorization(%{assigns: %{socket_connected: true}} = socket) do
    socket
    |> invalidate_review()
    |> assign(:can_manage?, can_manage?(socket.assigns.current_user, socket.assigns[:current_site]))
    |> assign(:can_bind_hosts?, Brando.Authorization.Boundary.superuser?(socket.assigns.current_user))
  end

  def refresh_authorization(socket), do: socket

  defp can_manage?(current_user, current_site) do
    if Brando.Authorization.enabled?() do
      scope = Brando.Authorization.Scope.current(current_user)
      Enum.any?([:create, :update, :delete, :promote], &Brando.Authorization.can?(scope, &1, :environments))
    else
      case Tenant.mode() do
        :multi -> not is_nil(current_site) and Access.can_manage?(current_user, current_site)
        _other -> current_user.role in @manager_roles
      end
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
        title={gettext("Environments")}
        subtitle={gettext("Create, copy, promote, schedule, and recover isolated content environments")}
      >
        <button type="button" class="btn" phx-click="refresh">
          {gettext("Refresh")}
        </button>
      </Content.header>

      <BrandoAdmin.Components.EnvironmentReview.dialog :if={@environment_review} review={@environment_review} />
      <div class="environment-management-live">
        <div :if={!@tenancy_enabled?} class="environment-notice warning">
          {gettext("Tenancy is disabled. Set tenancy_mode to single or multi before managing environments.")}
        </div>

        <div :if={@tenancy_enabled? && is_nil(@site)} class="environment-notice warning">
          {gettext("No site and live environment could be resolved for this admin session.")}
        </div>

        <div :if={@site && !@can_manage?} class="environment-notice warning">
          {gettext("Only administrators and superusers can change environment lifecycle state.")}
        </div>

        <%= if @site do %>
          <section class="environment-panel environment-overview">
            <header>
              <div>
                <h2>{@site.name}</h2>
                <p>{gettext("Schema prefix: tenant_%{site}_<environment>", site: @site.key)}</p>
              </div>
              <span class="badge">
                {ngettext("%{count} environment", "%{count} environments", length(@environments))}
              </span>
            </header>

            <div :if={@can_manage? && !@can_bind_hosts?} class="alert environment-hint">
              <.icon name="info" />
              <span>{gettext("Only a superuser can change the host an environment answers on.")}</span>
            </div>

            <div
              :if={@served_hosts_enabled? && @served_hosts.error}
              class="alert danger environment-served-hosts-error"
              role="alert"
            >
              <.icon name="triangle-alert" />
              <%!-- The error names a server path or a raw exception: superusers only --%>
              <span :if={@can_bind_hosts?}>
                {gettext(
                  "The served hosts file could not be updated, so the reverse proxy may not have heard of new hosts: %{error}",
                  error: @served_hosts.error
                )}
              </span>
              <span :if={!@can_bind_hosts?}>
                {gettext("The served hosts file could not be written. The reverse proxy may not have heard of new hosts.")}
              </span>
            </div>

            <%!-- A table where it fits; narrower, each environment is a block of
          its own (the container query in Environments.css) --%>
            <div class="environment-table-wrap environment-list">
              <table>
                <thead>
                  <tr>
                    <th>{gettext("Environment")}</th>
                    <th>{gettext("State")}</th>
                    <th>{gettext("Hosts")}</th>
                    <th class="environment-actions">{gettext("Actions")}</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={environment <- @environments} id={"environment-#{environment.id}"}>
                    <td class="environment-identity">
                      <strong id={environment_name_id(environment)}>{environment.name}</strong>
                      <code>{environment.key}</code>
                    </td>
                    <td class="environment-state-cell">
                      <span class={["badge", environment.live && "badge--success"]}>
                        <span :if={environment.live} class="badge-dot"></span>
                        {if environment.live, do: gettext("Live"), else: gettext("Working")}
                      </span>
                    </td>
                    <td class="environment-hosts-cell">
                      <%!-- The form and its fields are keyed on the hosts shown: when a live switch
                    or another superuser moves them, they are replaced, and a half-typed edit, a
                    focused field's too, goes with the hosts it was typed against --%>
                      <div
                        :if={MapSet.member?(@hosts_changed_elsewhere, environment.id)}
                        class="alert warning environment-hosts-notice"
                        role="alert"
                      >
                        <.icon name="triangle-alert" />
                        <span>{gettext("These hosts were changed elsewhere, so what you typed here was not saved.")}</span>
                      </div>
                      <form
                        :if={can_edit_hosts?(@can_bind_hosts?, @can_manage?)}
                        id={"environment-domain-#{environment.id}-#{hosts_key(environment)}"}
                        phx-change="draft_hosts"
                        phx-submit="update_domain"
                        class="environment-hosts-form"
                      >
                        <input type="hidden" name="environment_id" value={environment.id} />
                        <input type="hidden" name="shown_domain" value={environment.domain || ""} />
                        <input
                          type="hidden"
                          name="shown_redirect_hosts"
                          value={Enum.join(environment.redirect_hosts || [], ",")}
                        />
                        <%!-- Which control had the focus last, so a save that replaces them gives it back --%>
                        <input type="hidden" id={host_field_id(environment, "focused")} name="focused_field" value="" />
                        <div class="environment-host-field">
                          <label id={host_field_id(environment, "domain-label")} for={host_field_id(environment, "domain")}>
                            {gettext("Domain")}
                          </label>
                          <input
                            id={host_field_id(environment, "domain")}
                            type="text"
                            name="domain"
                            value={host_draft(@host_drafts, environment).domain}
                            placeholder="www.example.com"
                            autocomplete="off"
                            spellcheck="false"
                            aria-labelledby={host_field_labelled_by(environment, "domain-label")}
                            {focus_tracking(environment, "domain")}
                            aria-describedby={@served_hosts_enabled? && environment.domain && domain_status_id(environment)}
                          />
                          <%!-- The field shows the domain; the line names it only when the
                          one-line field clips it, or shows an unsaved draft instead --%>
                          <.served_host
                            :if={@served_hosts_enabled? && environment.domain}
                            id={domain_status_id(environment)}
                            host={environment.domain}
                            named={
                              clipped_in_field?(environment.domain) or
                                host_draft(@host_drafts, environment).domain != environment.domain
                            }
                            state={served_host_state(@served_hosts.hosts, @bound_hosts, environment.domain)}
                            addresses={@served_hosts.addresses}
                          />
                        </div>
                        <div class="environment-host-field">
                          <label
                            id={host_field_id(environment, "redirect-hosts-label")}
                            for={host_field_id(environment, "redirect-hosts")}
                          >
                            {gettext("Redirect hosts")}
                          </label>
                          <textarea
                            id={host_field_id(environment, "redirect-hosts")}
                            name="redirect_hosts"
                            rows={host_rows(environment)}
                            autocomplete="off"
                            spellcheck="false"
                            aria-labelledby={host_field_labelled_by(environment, "redirect-hosts-label")}
                            {focus_tracking(environment, "redirect_hosts")}
                            aria-describedby={redirect_hosts_described_by(environment, @served_hosts_enabled?)}
                          >{host_draft(@host_drafts, environment).redirect_hosts}</textarea>
                          <span id={redirect_hosts_help_id(environment)} class="environment-host-help">
                            {gettext("One per line. Each one redirects to the domain.")}
                          </span>
                          <.redirect_host_statuses
                            :if={@served_hosts_enabled?}
                            environment={environment}
                            served_hosts={@served_hosts}
                            bound_hosts={@bound_hosts}
                          />
                        </div>
                        <div class="environment-hosts-form__actions">
                          <button
                            id={host_field_id(environment, "save")}
                            type="submit"
                            class="btn btn--sm"
                            {focus_tracking(environment, "save")}
                          >
                            {gettext("Save hosts")}
                          </button>
                        </div>
                      </form>

                      <%!-- Who may not change the hosts reads them --%>
                      <dl :if={!can_edit_hosts?(@can_bind_hosts?, @can_manage?)} class="environment-hosts">
                        <div>
                          <dt>{gettext("Domain")}</dt>
                          <dd :if={is_nil(environment.domain)} class="environment-hosts__none">{gettext("No domain")}</dd>
                          <dd :if={environment.domain}>
                            <.served_host
                              :if={@served_hosts_enabled?}
                              id={domain_status_id(environment)}
                              host={environment.domain}
                              state={served_host_state(@served_hosts.hosts, @bound_hosts, environment.domain)}
                              addresses={@served_hosts.addresses}
                            />
                            <span :if={!@served_hosts_enabled?} class="environment-host-name">{environment.domain}</span>
                          </dd>
                        </div>
                        <div :if={environment.redirect_hosts not in [nil, []]}>
                          <dt>{gettext("Redirect hosts")}</dt>
                          <dd>
                            <.redirect_host_statuses
                              :if={@served_hosts_enabled?}
                              environment={environment}
                              served_hosts={@served_hosts}
                              bound_hosts={@bound_hosts}
                            />
                            <ul :if={!@served_hosts_enabled?} class="environment-redirect-host-statuses">
                              <li :for={host <- environment.redirect_hosts} class="environment-host-name">{host}</li>
                            </ul>
                          </dd>
                        </div>
                      </dl>
                    </td>
                    <td class={["environment-actions", environment.live && "environment-actions--none"]}>
                      <button
                        :if={
                          !environment.live && @site.status == :active && @site.delivery_mode == :dynamic &&
                            Enum.any?(@environments, & &1.live)
                        }
                        type="button"
                        class="btn btn--sm"
                        disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments)}
                        phx-click="review_environment"
                        phx-value-id={environment.id}
                      >{gettext("Review changes")}</button>
                      <button
                        :if={!environment.live}
                        type="button"
                        class="btn btn--sm"
                        disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments)}
                        phx-click="queue_set_live"
                        phx-value-id={environment.id}
                        data-confirm={
                          gettext("Archive the current live environment and promote %{name}?", name: environment.name)
                        }
                        data-confirm-ok={gettext("Set live")}
                      >
                        {gettext("Set live")}
                      </button>
                      <button
                        :if={!environment.live}
                        type="button"
                        class="btn btn--sm btn--danger"
                        disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:delete, :environments)}
                        phx-click="delete_environment"
                        phx-value-id={environment.id}
                        data-confirm-title={gettext("Delete %{name}?", name: environment.name)}
                        data-confirm={
                          gettext(
                            "Its complete PostgreSQL schema, form submissions and drafts are deleted with it. This cannot be undone."
                          )
                        }
                        data-confirm-ok={gettext("Delete environment")}
                        data-confirm-destructive
                      >
                        {gettext("Delete")}
                      </button>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>

          <div class="environment-grid">
            <section class="environment-panel">
              <span class="environment-eyebrow">{gettext("Provision")}</span>
              <h2>{gettext("Create environment")}</h2>
              <div class="alert environment-hint">
                <.icon name="info" />
                <span>{gettext("Creates an empty schema and runs all application tenant migrations.")}</span>
              </div>
              <form id="create-environment-form" phx-submit="create_environment">
                <label>
                  <span>{gettext("Name")}</span>
                  <input name="environment[name]" required placeholder={gettext("Spring redesign")} />
                </label>
                <label>
                  <span>{gettext("Key")}</span>
                  <input name="environment[key]" required pattern="[a-z0-9]+(?:-[a-z0-9]+)*" placeholder="spring-redesign" />
                </label>
                <label :if={@can_bind_hosts?}>
                  <span>{gettext("Domain (optional)")}</span>
                  <input name="environment[domain]" placeholder="spring.example.com" />
                </label>
                <button
                  type="submit"
                  class="btn btn--primary"
                  disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:create, :environments)}
                  phx-disable-with={gettext("Creating…")}
                >
                  {gettext("Create environment")}
                </button>
              </form>
            </section>

            <section class="environment-panel">
              <span class="environment-eyebrow">{gettext("Replace content")}</span>
              <h2>{gettext("Copy now")}</h2>
              <div class="alert environment-hint">
                <.icon name="info" />
                <span>{gettext("Archives the target, then replaces all of its database content from the source.")}</span>
              </div>
              <form id="copy-environment-form" phx-submit="queue_copy">
                <.environment_pair_fields environments={@environments} />
                <label>
                  <span>{gettext("Note (optional)")}</span>
                  <input name="operation[note]" />
                </label>
                <button
                  type="submit"
                  class="btn btn--primary"
                  disabled={
                    !@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments) || length(@environments) < 2
                  }
                >
                  {gettext("Queue copy now")}
                </button>
              </form>
            </section>

            <section class="environment-panel">
              <span class="environment-eyebrow">{gettext("Scheduled")}</span>
              <h2>{gettext("Schedule copy")}</h2>
              <form id="schedule-environment-copy-form" phx-submit="schedule_copy">
                <.environment_pair_fields environments={@environments} />
                <.schedule_fields default_scheduled_at={@default_scheduled_at} />
                <button
                  type="submit"
                  class="btn btn--primary"
                  disabled={
                    !@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments) || length(@environments) < 2
                  }
                >
                  {gettext("Schedule copy")}
                </button>
              </form>
            </section>

            <section class="environment-panel">
              <span class="environment-eyebrow">{gettext("Scheduled")}</span>
              <h2>{gettext("Schedule live switch")}</h2>
              <form id="schedule-live-switch-form" phx-submit="schedule_set_live">
                <label>
                  <span>{gettext("Environment")}</span>
                  <select name="operation[environment_id]" required>
                    <option :for={environment <- @environments} :if={!environment.live} value={environment.id}>
                      {environment.name}
                    </option>
                  </select>
                </label>
                <.schedule_fields default_scheduled_at={@default_scheduled_at} />
                <button
                  type="submit"
                  class="btn btn--primary"
                  disabled={
                    !@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments) ||
                      Enum.all?(@environments, & &1.live)
                  }
                >
                  {gettext("Schedule live switch")}
                </button>
              </form>
            </section>
          </div>

          <section class="environment-panel">
            <span class="environment-eyebrow">{gettext("Queue")}</span>
            <h2>{gettext("Pending operations")}</h2>
            <div :if={@jobs == []} class="environment-empty">
              <span class="environment-empty__icon"><.icon name="clock" /></span>
              <p>{gettext("No copy or live-switch operations are pending.")}</p>
            </div>
            <div :if={@jobs != []} class="environment-table-wrap environment-stacking">
              <table class="environment-jobs">
                <thead>
                  <tr>
                    <th>{gettext("Operation")}</th>
                    <th>{gettext("Scheduled")}</th>
                    <th>{gettext("State")}</th>
                    <th class="environment-actions">{gettext("Actions")}</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={job <- @jobs} id={"environment-job-#{job.id}"}>
                    <td>{job_description(job, @environments)}</td>
                    <td>{format_scheduled_at(job.scheduled_at)}</td>
                    <td><span class="badge">{job_state_label(job.state)}</span></td>
                    <td class="environment-actions">
                      <button
                        type="button"
                        class="btn btn--sm btn--danger"
                        disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments)}
                        phx-click="cancel_operation"
                        phx-value-id={job.id}
                        data-confirm={gettext("Cancel this pending environment operation?")}
                        data-confirm-ok={gettext("Cancel operation")}
                        data-confirm-cancel={gettext("Keep operation")}
                        data-confirm-destructive
                      >
                        {gettext("Cancel")}
                      </button>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>

          <section class="environment-panel">
            <span class="environment-eyebrow">{gettext("History")}</span>
            <h2>{gettext("Operation log")}</h2>
            <div class="alert environment-hint">
              <.icon name="info" />
              <span>
                {gettext("Immutable record of every lifecycle operation. Notes added when scheduling are recorded here.")}
              </span>
            </div>

            <div :if={@operation_logs == []} class="environment-empty">
              <span class="environment-empty__icon"><.icon name="list" /></span>
              <p>{gettext("No operations have been recorded for this site.")}</p>
            </div>

            <div :if={@operation_logs != []} class="environment-table-wrap environment-stacking">
              <table class="environment-log">
                <thead>
                  <tr>
                    <th>{gettext("Operation")}</th>
                    <th>{gettext("Environment")}</th>
                    <th>{gettext("Note")}</th>
                    <th>{gettext("By")}</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={log <- @operation_logs} id={"environment-log-#{log.id}"}>
                    <td>
                      <%!-- Scheduled, then cancelled when it was due instead of run --%>
                      <span class="environment-log__heading">
                        <span class="environment-log__operation">{operation_label(log.operation)}</span>
                        <span :if={log.cancelled_reason} class="badge badge--error">{gettext("Cancelled")}</span>
                      </span>
                      <span :if={log.cancelled_reason} class="environment-log__reason">{cancel_reason(log)}</span>
                    </td>
                    <td>
                      <code :if={log.target_environment}>{log.target_environment.key}</code>
                      <span :if={is_nil(log.target_environment)}>—</span>
                    </td>
                    <td class={["environment-log__note", is_nil(log.note) && "environment-log__note--empty"]}>
                      {log.note || "—"}
                    </td>
                    <td>
                      <%!-- Same item-meta shape listings use for their creator column.
                          `creator/1` itself assumes a listing grid cell and an
                          `updated_at`, which the log has neither of. --%>
                      <article :if={log.creator} class="item-meta">
                        <section :if={log.creator.avatar} class="avatar-wrapper">
                          <div class="avatar">
                            <Content.image image={log.creator.avatar} size={:thumb} />
                          </div>
                        </section>
                        <section class="content">
                          <div class="info">
                            <div class="name">{log.creator.name}</div>
                            <div class="time">{format_log_time(log.inserted_at)}</div>
                          </div>
                        </section>
                      </article>
                      <span :if={is_nil(log.creator)}>—</span>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>

          <section class="environment-panel">
            <header>
              <div>
                <h2>{gettext("Recovery archives")}</h2>
                <div class="alert environment-hint">
                  <.icon name="info" />
                  <span>{gettext("Archives live in the same database and do not replace external backups.")}</span>
                </div>
              </div>
              <div class="environment-actions">
                <button
                  type="button"
                  class="btn"
                  disabled={
                    !@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments) || @archives == [] ||
                      !!@restoring
                  }
                  phx-click="rollback"
                  data-confirm={gettext("Restore the newest archive as a new non-live environment?")}
                  data-confirm-ok={gettext("Restore newest")}
                >
                  {gettext("Restore newest")}
                </button>
                <button
                  type="button"
                  class="btn btn--danger"
                  disabled={
                    !@can_manage? || !BrandoAdmin.Authorization.allowed?(:delete, :environments) || length(@archives) <= 3
                  }
                  phx-click="prune_archives"
                  phx-value-keep="3"
                  data-confirm={gettext("Permanently drop all but the three newest archives?")}
                  data-confirm-ok={gettext("Prune to three")}
                  data-confirm-destructive
                >
                  {gettext("Prune to three")}
                </button>
              </div>
            </header>
            <div :if={@archives == []} class="environment-empty">
              <span class="environment-empty__icon"><.icon name="archive" /></span>
              <p>{gettext("No recovery archives exist for this site.")}</p>
            </div>
            <ul :if={@archives != []} class="environment-archives">
              <li :for={archive <- @archives} id={"environment-archive-#{archive.schema}"}>
                <div class="environment-archive__identity">
                  <code>{archive.schema}</code>
                  <span :if={archive.note} class="environment-archive__note">{archive.note}</span>
                </div>
                <div class="environment-archive__meta">
                  <span>{archive_label(archive.operation)}</span>
                  <button
                    type="button"
                    class="btn btn--sm"
                    disabled={!@can_manage? || !BrandoAdmin.Authorization.allowed?(:promote, :environments) || !!@restoring}
                    phx-click="rollback"
                    phx-value-schema={archive.schema}
                    data-confirm-title={gettext("Restore %{archive}?", archive: archive.schema)}
                    data-confirm={gettext("It is restored as a new environment that is not live.")}
                    data-confirm-ok={gettext("Restore")}
                  >
                    {gettext("Restore")}
                  </button>
                </div>
              </li>
            </ul>
          </section>
        <% end %>
      </div>
    </div>
    """
  end

  attr :environments, :list, required: true

  defp environment_pair_fields(assigns) do
    source = Enum.find(assigns.environments, & &1.live) || List.first(assigns.environments)
    target = source && Enum.find(assigns.environments, &(&1.id != source.id))

    assigns =
      assigns
      |> assign(:source_id, source && source.id)
      |> assign(:target_id, target && target.id)

    ~H"""
    <div class="environment-pair">
      <label>
        <span>{gettext("Source")}</span>
        <select name="operation[source_id]" required>
          <option :for={environment <- @environments} value={environment.id} selected={environment.id == @source_id}>
            {environment.name}{if environment.live, do: " • live", else: ""}
          </option>
        </select>
      </label>
      <span class="environment-arrow">→</span>
      <label>
        <span>{gettext("Target")}</span>
        <select name="operation[target_id]" required>
          <option :for={environment <- @environments} value={environment.id} selected={environment.id == @target_id}>
            {environment.name}{if environment.live, do: " • live", else: ""}
          </option>
        </select>
      </label>
    </div>
    <label class="environment-replace-live">
      <input type="checkbox" name="operation[replace_live]" value="true" />
      <span>{gettext("Replace the live content, if the target is the live environment")}</span>
    </label>
    """
  end

  attr :default_scheduled_at, :string, required: true

  defp schedule_fields(assigns) do
    ~H"""
    <label>
      <span>{gettext("Run at")}</span>
      <input type="datetime-local" name="operation[scheduled_at]" value={@default_scheduled_at} required />
    </label>
    <label>
      <span>{gettext("Note (optional)")}</span>
      <input name="operation[note]" />
    </label>
    """
  end

  attr :environment, :any, required: true
  attr :served_hosts, :map, required: true
  attr :bound_hosts, :any, required: true

  # One line per redirect host, each led by its name; only a domain's redirect
  # hosts are bound
  defp redirect_host_statuses(assigns) do
    ~H"""
    <ul
      :if={redirect_host_statuses?(@environment)}
      id={redirect_host_statuses_id(@environment)}
      class="environment-redirect-host-statuses"
      aria-label={gettext("Redirect hosts")}
    >
      <li :for={host <- @environment.redirect_hosts}>
        <.served_host
          id={redirect_host_status_id(@environment, host)}
          host={host}
          state={served_host_state(@served_hosts.hosts, @bound_hosts, host)}
          addresses={@served_hosts.addresses}
        />
      </li>
    </ul>
    """
  end

  defp redirect_host_statuses?(environment), do: !!environment.domain and environment.redirect_hosts not in [nil, []]

  defp redirect_host_statuses_id(environment), do: "environment-redirect-host-statuses-#{environment.id}"

  defp environment_name_id(environment), do: "environment-name-#{environment.id}"

  # Each row has the same two fields: their names say whose they are
  defp host_field_labelled_by(environment, label),
    do: "#{host_field_id(environment, label)} #{environment_name_id(environment)}"

  defp domain_status_id(environment), do: "environment-host-status-#{environment.id}"

  defp redirect_hosts_help_id(environment), do: host_field_id(environment, "redirect-hosts-help")

  # The help line, and the hosts' states when they are shown
  defp redirect_hosts_described_by(environment, served_hosts_enabled?) do
    if served_hosts_enabled? and redirect_host_statuses?(environment),
      do: "#{redirect_hosts_help_id(environment)} #{redirect_host_statuses_id(environment)}",
      else: redirect_hosts_help_id(environment)
  end

  # The domain field (Environments.css) holds about 36 characters of its mono
  # text, at its desktop width and at a phone's: a longer domain is clipped,
  # so its state line names it
  @domain_field_chars 32
  defp clipped_in_field?(domain), do: String.length(domain) > @domain_field_chars

  # Where the browser has no `field-sizing` (Environments.css): every saved
  # host and a spare line, up to nine; a drag makes it taller
  defp host_rows(environment), do: (environment.redirect_hosts || []) |> length() |> Kernel.+(1) |> max(2) |> min(9)

  attr :id, :string, required: true
  attr :state, :any, required: true
  attr :addresses, :list, required: true
  attr :host, :string, required: true, doc: "the host's name, shown before its state"
  attr :named, :boolean, default: true, doc: "whether the line shows the host's name"

  # Where a bound host stands with the reverse proxy (`Brando.Tenant.ServedHosts`)
  defp served_host(assigns) do
    ~H"""
    <div id={@id} class="environment-host-status">
      <span :if={@named} class="environment-host-status__host">{@host}</span>
      <%= case @state do %>
        <% :served -> %>
          <span class="badge badge--success">{gettext("Served")}</span>
        <% :not_written -> %>
          <span class="badge badge--error">{gettext("Not in the file yet")}</span>
        <% :invalid -> %>
          <span class="badge badge--error">{gettext("Not a full host name")}</span>
          <span class="environment-host-status__detail">
            {gettext(
              "Brando answers on it, but the reverse proxy is only told about full host names such as www.example.com, not single names or addresses."
            )}
          </span>
        <% {:waiting, resolved} -> %>
          <span class="badge badge--attention">{gettext("Waiting for DNS")}</span>
          <span class="environment-host-status__detail">
            {gettext("Resolves to %{resolved}; this server is %{addresses}.",
              resolved: Enum.join(resolved, ", "),
              addresses: server_addresses(@addresses)
            )}
          </span>
        <% :unresolved -> %>
          <span class="badge badge--attention">{gettext("Does not resolve")}</span>
          <span :if={@addresses != []} class="environment-host-status__detail">
            {gettext("Point it at %{addresses}.", addresses: server_addresses(@addresses))}
          </span>
        <% {:lookup_failed, failures} -> %>
          <span class="badge badge--attention">{gettext("Could not look it up")}</span>
          <span class="environment-host-status__detail">
            {Enum.join(lookup_failure_sentences(failures) ++ [gettext("It will be tried again.")], " ")}
          </span>
        <% :excluded -> %>
          <span class="badge">{gettext("Not served")}</span>
          <span class="environment-host-status__detail">
            {gettext(
              "The reverse proxy is not told about it: it is one of the installation's own hosts, or stored in a form no request matches."
            )}
          </span>
        <% nil -> %>
          <span class="badge">{gettext("Checking")}</span>
      <% end %>
    </div>
    """
  end

  # A domain the registry does not count as bound (`Cache.bound_hosts/0`, read
  # with the status) is never checked, so it would read as "Checking" for good.
  # A bound host whose first lookup runs reads as one with no state yet.
  defp served_host_state(hosts, bound_hosts, domain) do
    host = Environment.normalize_host(domain)

    case Map.fetch(hosts, host) do
      {:ok, :checking} -> nil
      {:ok, state} -> state
      :error -> if MapSet.member?(bound_hosts, host), do: nil, else: :excluded
    end
  end

  # Unique per environment and host, whatever characters a stored host holds
  defp redirect_host_status_id(environment, host),
    do: "environment-host-status-#{environment.id}-#{Base.url_encode64(host, padding: false)}"

  # One sentence for both families when they failed alike, else one per family
  defp lookup_failure_sentences(%{inet: reason, inet6: reason}), do: [both_families_failed(reason)]

  defp lookup_failure_sentences(failures) do
    for {family, name} <- [inet: "IPv4", inet6: "IPv6"],
        Map.has_key?(failures, family),
        do: family_failed(failures[family], name)
  end

  defp family_failed(:timeout, family), do: gettext("The %{family} lookup timed out.", family: family)

  defp family_failed(:server_failure, family),
    do: gettext("The %{family} lookup failed: the name server reported a failure.", family: family)

  defp family_failed(:refused, family),
    do: gettext("The %{family} lookup failed: the name server refused it.", family: family)

  defp family_failed(:truncated, family),
    do: gettext("The %{family} lookup failed: the answer was cut short.", family: family)

  defp family_failed(:no_name_servers, family),
    do: gettext("The %{family} lookup failed: no name server is configured.", family: family)

  defp family_failed(_other, family), do: gettext("The %{family} lookup failed.", family: family)

  defp both_families_failed(:timeout), do: gettext("The IPv4 and IPv6 lookups timed out.")

  defp both_families_failed(:server_failure),
    do: gettext("The IPv4 and IPv6 lookups failed: the name server reported a failure.")

  defp both_families_failed(:refused), do: gettext("The IPv4 and IPv6 lookups failed: the name server refused them.")
  defp both_families_failed(:truncated), do: gettext("The IPv4 and IPv6 lookups failed: the answers were cut short.")

  defp both_families_failed(:no_name_servers),
    do: gettext("The IPv4 and IPv6 lookups failed: no name server is configured.")

  defp both_families_failed(_other), do: gettext("The IPv4 and IPv6 lookups failed.")

  defp server_addresses([]), do: gettext("unknown")
  defp server_addresses(addresses), do: Enum.join(addresses, ", ")

  @impl Phoenix.LiveView
  def handle_info({:served_hosts, status}, socket) do
    {:noreply, assign_served_hosts_status(socket, status)}
  end

  def handle_info({:environments_updated, _site_id}, socket) do
    {:noreply, socket |> invalidate_review() |> refresh_data()}
  end

  def handle_info({ref, result}, %{assigns: %{restoring: ref}} = socket) do
    Process.demonitor(ref, [:flush])
    socket = assign(socket, :restoring, nil)

    case result do
      {:ok, restored} ->
        {:noreply,
         socket
         |> notify(gettext("Archive restored as %{name}.", name: restored.name))
         |> refresh_data()}

      {:error, reason} ->
        {:noreply, socket |> notify_error(operation_error(reason)) |> refresh_data()}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{assigns: %{restoring: ref}} = socket) do
    {:noreply,
     socket
     |> assign(:restoring, nil)
     |> notify_error(operation_error({:archive_restore_failed, reason}))
     |> refresh_data()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("refresh", _params, socket), do: {:noreply, refresh_data(socket)}

  # What was typed in the domain and redirect hosts, kept for the hosts the
  # form was rendered with: a change event re-renders the row, and a field
  # that is not focused takes the rendered value. LiveView also sends this
  # event when it recovers the form on rejoin, touched or not: only the fields
  # the event carries are kept (a disabled field is not sent), nothing from a
  # form the user may not edit, and nothing from a form rendered with hosts
  # the row no longer has
  def handle_event("draft_hosts", %{"environment_id" => id} = params, socket) do
    with true <- can_edit_hosts?(socket.assigns.can_bind_hosts?, socket.assigns.can_manage?),
         {:ok, environment} <- environment_for_site(socket, id),
         true <- shown_hosts?(environment, params["shown_domain"], params["shown_redirect_hosts"]) do
      draft = for {param, field} <- @host_fields, is_binary(params[param]), into: %{}, do: {field, params[param]}

      {:noreply,
       socket
       |> update(:host_drafts, &Map.update(&1, draft_key(environment), draft, fn typed -> Map.merge(typed, draft) end))
       |> update(:hosts_changed_elsewhere, &MapSet.delete(&1, environment.id))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("update_domain", %{"environment_id" => id} = params, socket) do
    domain = params |> Map.get("domain", "") |> String.trim()
    domain = if domain == "", do: nil, else: domain

    attrs =
      case params do
        %{"redirect_hosts" => hosts} -> %{domain: domain, redirect_hosts: Environment.parse_hosts(hosts)}
        _ -> %{domain: domain}
      end

    with :ok <- authorize(socket),
         {:ok, listed} <- environment_for_site(socket, id),
         {:ok, _updated} <- update_shown_hosts(socket, listed, params, attrs) do
      {:noreply,
       socket
       |> update(
         :host_drafts,
         &Map.reject(&1, fn {{environment_id, _domain, _hosts}, _draft} -> environment_id == listed.id end)
       )
       |> update(:hosts_changed_elsewhere, &MapSet.delete(&1, listed.id))
       |> notify(gettext("Domain updated."))
       |> refresh_data()
       |> focus_saved_control(listed.id, params["focused_field"])}
    else
      {:error, :domain_moved} ->
        {:noreply,
         socket
         |> notify_error(gettext("That did not work. Reload the page and try again."))
         |> refresh_data()}

      {:error, reason} ->
        {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("create_environment", %{"environment" => attrs}, socket) do
    with :ok <- authorize(socket),
         {:ok, environment} <-
           Environments.create_environment(socket.assigns.site, attrs, creator: socket.assigns.current_user) do
      {:noreply,
       socket
       |> notify(gettext("Environment %{name} created.", name: environment.name))
       |> refresh_data()}
    else
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("queue_copy", %{"operation" => params}, socket) do
    with :ok <- authorize(socket),
         {:ok, source} <- environment_for_site(socket, params["source_id"]),
         {:ok, target} <- environment_for_site(socket, params["target_id"]),
         :ok <- check_live_target(target, params),
         {:ok, _job} <-
           Environments.schedule_copy(source, target, DateTime.utc_now(),
             creator: socket.assigns.current_user,
             note: blank_to_nil(params["note"])
           ) do
      {:noreply,
       socket
       |> notify(gettext("Environment copy queued."))
       |> refresh_data()}
    else
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("schedule_copy", %{"operation" => params}, socket) do
    with :ok <- authorize(socket),
         {:ok, source} <- environment_for_site(socket, params["source_id"]),
         {:ok, target} <- environment_for_site(socket, params["target_id"]),
         :ok <- check_live_target(target, params),
         {:ok, scheduled_at} <- parse_future_datetime(params["scheduled_at"]),
         {:ok, _job} <-
           Environments.schedule_copy(source, target, scheduled_at,
             creator: socket.assigns.current_user,
             note: blank_to_nil(params["note"])
           ) do
      {:noreply,
       socket
       |> notify(gettext("Environment copy scheduled."))
       |> refresh_data()}
    else
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("review_environment", %{"id" => id}, socket) do
    with :ok <- authorize(socket),
         {:ok, env} <- environment_for_site(socket, id) do
      user = socket.assigns.current_user

      review = %{
        token: Ecto.UUID.generate(),
        state: :loading,
        path: nil,
        visual: nil,
        report: nil,
        query: "",
        limit: 40,
        serial: 0
      }

      {:noreply, load_review(socket, review, fn -> Impact.review(env.site_id, env.id, user) end)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_environment_review", _, socket) do
    {:noreply, socket |> cancel_async(:environment_review) |> assign(:environment_review, nil)}
  end

  def handle_event(
        "filter_environment_pages",
        params,
        %{assigns: %{environment_review: %{state: :ready} = review}} = socket
      ) do
    next =
      case params do
        %{"query" => query} when is_binary(query) -> %{review | query: String.slice(query, 0, 200), limit: 40}
        %{"more" => "true"} -> %{review | limit: review.limit + 40}
        _ -> review
      end

    {:noreply, assign(socket, :environment_review, next)}
  end

  def handle_event(
        "review_environment_page",
        params,
        %{assigns: %{environment_review: %{state: :ready} = review}} = socket
      ) do
    user = socket.assigns.current_user
    origin = socket.host_uri
    report = review.report

    case params do
      %{"path" => path} when is_binary(path) ->
        next = %{review | path: path, visual: :loading, serial: review.serial + 1}
        {:noreply, load_review(socket, next, fn -> Impact.compare(report, path, user, origin) end)}

      _ ->
        {:noreply,
         socket |> cancel_async(:environment_review) |> assign(:environment_review, %{review | path: nil, visual: nil})}
    end
  end

  def handle_event(
        "set_reviewed_live",
        %{"review" => token},
        %{assigns: %{environment_review: %{state: :ready, token: token, report: report}}} = socket
      ) do
    user = socket.assigns.current_user

    with :ok <- authorize(socket),
         {:ok, env} <- environment_for_site(socket, report.proposed.id),
         :ok <- Impact.check(env, user.id, report.fingerprint),
         {:ok, _} <- Environments.schedule_set_live(env, DateTime.utc_now(), creator: user, review: report.fingerprint) do
      {:noreply, socket |> assign(:environment_review, nil) |> notify(gettext("Live switch queued.")) |> refresh_data()}
    else
      _ -> {:noreply, assign(socket, :environment_review, %{state: :stale, visual: nil})}
    end
  end

  def handle_event(event, _, socket) when event in ~w(review_environment_page set_reviewed_live filter_environment_pages),
    do: {:noreply, socket}

  def handle_event("queue_set_live", %{"id" => id}, socket) do
    with :ok <- authorize(socket),
         {:ok, environment} <- environment_for_site(socket, id),
         {:ok, _job} <-
           Environments.schedule_set_live(environment, DateTime.utc_now(), creator: socket.assigns.current_user) do
      {:noreply,
       socket
       |> notify(gettext("Live switch queued."))
       |> refresh_data()}
    else
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("schedule_set_live", %{"operation" => params}, socket) do
    with :ok <- authorize(socket),
         {:ok, environment} <- environment_for_site(socket, params["environment_id"]),
         {:ok, scheduled_at} <- parse_future_datetime(params["scheduled_at"]),
         {:ok, _job} <-
           Environments.schedule_set_live(environment, scheduled_at,
             creator: socket.assigns.current_user,
             note: blank_to_nil(params["note"])
           ) do
      {:noreply,
       socket
       |> notify(gettext("Live switch scheduled."))
       |> refresh_data()}
    else
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("delete_environment", %{"id" => id}, socket) do
    with :ok <- authorize(socket),
         {:ok, environment} <- environment_for_site(socket, id),
         {:ok, _deleted} <-
           Environments.delete_environment(environment, creator: socket.assigns.current_user) do
      {:noreply,
       socket
       |> notify(gettext("Environment deleted."))
       |> refresh_data()}
    else
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("cancel_operation", %{"id" => id}, socket) do
    with :ok <- authorize(socket),
         {job_id, ""} <- Integer.parse(to_string(id)),
         :ok <- Environments.cancel_scheduled_operation(socket.assigns.site, job_id) do
      {:noreply,
       socket
       |> notify(gettext("Scheduled operation cancelled."))
       |> refresh_data()}
    else
      :error -> {:noreply, notify_error(socket, gettext("Invalid job identifier."))}
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  # Restoring copies a whole environment and may migrate it, so it runs
  # outside this process: closing the page does not stop it halfway.
  def handle_event("rollback", _params, %{assigns: %{restoring: ref}} = socket) when is_reference(ref),
    do: {:noreply, socket}

  def handle_event("rollback", params, socket) do
    case authorize(socket) do
      :ok ->
        site = socket.assigns.site
        opts = [creator: socket.assigns.current_user, archive_schema: params["schema"]]

        %Task{ref: ref} =
          Task.Supervisor.async_nolink(Brando.Environments.TaskSupervisor, fn -> Environments.rollback(site, opts) end)

        {:noreply,
         socket
         |> assign(:restoring, ref)
         |> notify(gettext("Restoring the archive. This can take a while."))}

      {:error, reason} ->
        {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  def handle_event("prune_archives", %{"keep" => keep}, socket) do
    with :ok <- authorize(socket),
         {keep, ""} <- Integer.parse(to_string(keep)),
         {:ok, dropped} <- Environments.prune_archives(socket.assigns.site, keep) do
      {:noreply,
       socket
       |> notify(ngettext("Dropped %{count} archive.", "Dropped %{count} archives.", length(dropped)))
       |> refresh_data()}
    else
      :error -> {:noreply, notify_error(socket, gettext("Invalid archive retention count."))}
      {:error, reason} -> {:noreply, notify_error(socket, operation_error(reason))}
    end
  end

  # The process that keeps the file says when a host's state changes; the
  # screen never looks a host up itself
  defp assign_served_hosts(socket) do
    enabled? = Tenant.mode() == :multi and ServedHosts.enabled?()
    if enabled?, do: Phoenix.PubSub.subscribe(Brando.pubsub(), ServedHosts.topic())

    socket
    |> assign(:served_hosts_enabled?, enabled?)
    |> assign_served_hosts_status(ServedHosts.status())
  end

  defp assign_served_hosts_status(socket, status) do
    socket
    |> assign(:served_hosts, status)
    |> assign(:bound_hosts, MapSet.new(Brando.Tenant.Cache.bound_hosts()))
  end

  defp invalidate_review(%{assigns: %{environment_review: nil}} = socket), do: socket

  defp invalidate_review(socket) do
    socket |> cancel_async(:environment_review) |> assign(:environment_review, %{state: :stale, visual: nil})
  end

  defp load_review(socket, review, fun) do
    locale = Gettext.get_locale(Brando.Gettext)
    task = fn -> Gettext.with_locale(Brando.Gettext, locale, fun) end
    socket = socket |> cancel_async(:environment_review) |> assign(:environment_review, review)

    if Application.get_env(Brando.config(:otp_app), :sql_sandbox) do
      review_result(socket, task.())
    else
      start_async(socket, :environment_review, task)
    end
  end

  @impl true
  def handle_async(:environment_review, {:ok, result}, socket), do: {:noreply, review_result(socket, result)}
  def handle_async(:environment_review, {:exit, _}, socket), do: {:noreply, review_result(socket, :error)}

  defp review_result(socket, result) do
    review = socket.assigns.environment_review

    next =
      case {review, result} do
        {nil, _} -> nil
        {%{state: state, visual: visual}, _} when :loading not in [state, visual] -> review
        {_, {:error, :ambiguous_path}} -> %{state: :ambiguous, visual: nil}
        {_, {:error, :stale_review}} -> %{state: :stale, visual: nil}
        {%{state: :loading}, {:ok, report}} -> %{review | state: :ready, report: report}
        {%{visual: :loading}, {:ok, visual}} -> %{review | visual: visual}
        {%{visual: :loading}, _} -> %{review | visual: :error}
        _ -> %{state: :error, visual: nil}
      end

    assign(socket, :environment_review, next)
  end

  # Copies and live switches complete in Oban workers.
  defp subscribe_to_environments(%{id: site_id}) do
    Phoenix.PubSub.subscribe(Brando.pubsub(), Environments.topic(site_id))
  end

  defp subscribe_to_environments(_site), do: :ok

  defp refresh_data(socket) do
    site = current_site(socket)

    # The live environment first, then the others by name, as listed
    environments = site |> for_site(&Registry.list_environments/1) |> Enum.sort_by(&(!&1.live))
    shown = MapSet.new(environments, &draft_key/1)
    listed = MapSet.new(environments, & &1.id)

    {drafts, replaced} =
      Map.split_with(socket.assigns[:host_drafts] || %{}, fn {key, _draft} -> key in shown end)

    lost = for {{id, _domain, _hosts} = key, draft} <- replaced, typed?(draft, key), into: MapSet.new(), do: id

    changed_elsewhere =
      (socket.assigns[:hosts_changed_elsewhere] || MapSet.new())
      |> MapSet.union(lost)
      |> MapSet.filter(&(&1 in listed))

    socket
    |> assign(:site, site)
    |> assign(:environments, environments)
    |> assign(:host_drafts, drafts)
    |> assign(:hosts_changed_elsewhere, changed_elsewhere)
    |> assign(:archives, for_site(site, &Environments.list_archives/1))
    |> assign(:jobs, for_site(site, &Environments.list_scheduled_operations/1))
    |> assign(:operation_logs, for_site(site, &Environments.list_operation_logs/1))
  end

  defp current_site(socket) do
    case socket.assigns[:current_site] do
      %{id: site_id} -> Registry.get_site(site_id)
      _no_site -> nil
    end
  end

  defp for_site(nil, _fun), do: []
  defp for_site(site, fun), do: fun.(site)

  # Asked again for each action: a site's role may have been lowered since mount.
  defp authorize(socket) do
    if can_manage?(socket.assigns.current_user, socket.assigns[:current_site]),
      do: :ok,
      else: {:error, :not_authorized}
  end

  defp environment_for_site(socket, id) do
    with {environment_id, ""} <- Integer.parse(to_string(id)),
         %Environment{} = environment <-
           Enum.find(socket.assigns.environments, &(&1.id == environment_id)) do
      {:ok, environment}
    else
      _ -> {:error, :environment_not_found}
    end
  end

  # A live switch moves hosts without a superuser, and another superuser may
  # have changed them, so the hosts the form showed may be gone from the row;
  # a change made against them would overwrite or clear hosts the screen never
  # showed. The form submits the domain and redirect hosts it was rendered
  # with, since a broadcast may already have refreshed this screen's assigns,
  # and only the form posts this event, so a submission without them is
  # refused too. The row is locked from the check to the write, as a live
  # switch locks it to swap hosts (`Brando.Environments`), so no swap lands in
  # between. A row lock, not the site lock: a switch holds that while it
  # archives the live schema, which can take minutes.
  defp update_shown_hosts(socket, %Environment{id: id, site_id: site_id}, params, attrs) do
    shown_domain = params["shown_domain"]
    shown_hosts = params["shown_redirect_hosts"]

    if is_binary(shown_domain) and (is_binary(shown_hosts) or not Map.has_key?(attrs, :redirect_hosts)),
      do: Repo.transaction(fn -> update_locked(socket, id, site_id, {shown_domain, shown_hosts}, attrs) end),
      else: {:error, :domain_moved}
  end

  defp update_locked(socket, id, site_id, {shown_domain, shown_hosts}, attrs) do
    with {:ok, environment} <- locked_shown(id, site_id, shown_domain, shown_hosts),
         {:ok, updated} <- Registry.update_environment(environment, attrs, actor: socket.assigns.current_user) do
      updated
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp locked_shown(id, site_id, shown_domain, shown_hosts) do
    case Repo.one(from(e in Environment, where: e.id == ^id, lock: "FOR UPDATE"), prefix: "public") do
      %Environment{site_id: ^site_id} = environment ->
        if shown_hosts?(environment, shown_domain, shown_hosts),
          do: {:ok, environment},
          else: {:error, :domain_moved}

      _ ->
        {:error, :environment_not_found}
    end
  end

  # The redirect hosts are compared when the form carried them; a submission
  # without them does not write them
  defp shown_hosts?(%Environment{} = environment, shown_domain, shown_hosts) do
    shown_domain == (environment.domain || "") and
      (is_nil(shown_hosts) or Environment.parse_hosts(shown_hosts) == (environment.redirect_hosts || []))
  end

  defp draft_key(%Environment{} = environment),
    do: {environment.id, environment.domain || "", environment.redirect_hosts || []}

  # The hosts form and its fields are keyed on the saved hosts they show. A
  # field keeping its id would be moved into the replacement form, and a
  # focused one keeps its value through a patch, so it would go on showing,
  # and saving, the hosts the old form showed
  defp hosts_key(environment), do: :erlang.phash2(draft_key(environment))

  defp host_field_id(environment, field), do: "environment-#{environment.id}-#{hosts_key(environment)}-#{field}"

  # A draft holding only the hosts it was rendered with (a form recovered on
  # rejoin sends its values untouched) lost nothing when it was replaced
  defp typed?(draft, {_id, domain, hosts}) do
    String.trim(Map.get(draft, :domain, domain)) != domain or
      (Map.has_key?(draft, :redirect_hosts) and Environment.parse_hosts(draft.redirect_hosts) != hosts)
  end

  # Each control records itself in the form's `focused_field` when it takes
  # the focus, client side only. Not cleared on blur: a click on the save
  # button does not focus it in Safari, and the field typed in last is the
  # one saved from
  defp focus_tracking(environment, control) do
    %{
      "phx-focus" => JS.set_attribute({"value", control}, to: "#" <> host_field_id(environment, "focused")),
      "data-focus" => JS.focus()
    }
  end

  # A save that changes the hosts replaces the form and its controls, the
  # focused one included: focus its replacement
  defp focus_saved_control(socket, environment_id, focused) do
    with {:ok, control} <- Map.fetch(@focusable_controls, focused),
         %Environment{} = environment <- Enum.find(socket.assigns.environments, &(&1.id == environment_id)) do
      push_event(socket, "js-exec", %{to: "#" <> host_field_id(environment, control), attr: "data-focus"})
    else
      _ -> socket
    end
  end

  defp can_edit_hosts?(can_bind_hosts?, can_manage?),
    do: can_bind_hosts? and can_manage? and BrandoAdmin.Authorization.allowed?(:update, :environments)

  # What the hosts form shows: what was typed since the last save against the
  # hosts shown, else the environment's own hosts
  defp host_draft(drafts, environment) do
    Map.merge(
      %{domain: environment.domain || "", redirect_hosts: Enum.join(environment.redirect_hosts || [], "\n")},
      Map.get(drafts, draft_key(environment), %{})
    )
  end

  defp parse_future_datetime(value) when is_binary(value) do
    value = if String.length(value) == 16, do: value <> ":00", else: value

    with {:ok, naive} <- NaiveDateTime.from_iso8601(value),
         {:ok, scheduled_at} <- DateTime.from_naive(naive, Brando.timezone()),
         :gt <- DateTime.compare(scheduled_at, DateTime.utc_now()) do
      {:ok, scheduled_at}
    else
      _ -> {:error, :invalid_scheduled_at}
    end
  end

  defp parse_future_datetime(_value), do: {:error, :invalid_scheduled_at}

  defp default_scheduled_at do
    DateTime.utc_now()
    |> DateTime.add(3_600, :second)
    |> DateTime.shift_zone!(Brando.timezone())
    |> Calendar.strftime("%Y-%m-%dT%H:%M")
  end

  defp format_log_time(datetime), do: BrandoAdmin.Dates.short(datetime)

  # `Brando.Environments.OperationLog.operations/0`, as the log names them
  defp operation_label(:copy), do: pgettext("environment operation", "Copied")
  defp operation_label(:set_live), do: pgettext("environment operation", "Set live")
  defp operation_label(:rollback), do: pgettext("environment operation", "Restored")
  defp operation_label(:create), do: pgettext("environment operation", "Created")
  defp operation_label(:delete), do: pgettext("environment operation", "Deleted")
  defp operation_label(operation), do: to_string(operation)

  # An archive is the environment as it was before the operation replaced it
  defp archive_label(:copy), do: pgettext("environment archive", "Saved before a copy")
  defp archive_label(:set_live), do: pgettext("environment archive", "Saved before a live switch")
  defp archive_label(nil), do: gettext("Recovered archive")
  defp archive_label(operation), do: operation_label(operation)

  # The Oban states `Brando.Environments.list_scheduled_operations/1` lists
  defp job_state_label("scheduled"), do: pgettext("environment job", "Scheduled")
  defp job_state_label("available"), do: pgettext("environment job", "Queued")
  defp job_state_label("executing"), do: pgettext("environment job", "Running")
  defp job_state_label("retryable"), do: pgettext("environment job", "Retrying")
  defp job_state_label(state), do: state

  defp format_scheduled_at(scheduled_at), do: BrandoAdmin.Dates.long(scheduled_at)

  defp job_description(job, environments) do
    cond do
      job.worker == Oban.Worker.to_string(EnvironmentCopy) ->
        source = environment_name(environments, job.args["source_environment_id"])
        target = environment_name(environments, job.args["target_environment_id"])
        gettext("Copy %{source} → %{target}", source: source, target: target)

      job.worker == Oban.Worker.to_string(EnvironmentSetLive) ->
        environment = environment_name(environments, EnvironmentSetLive.target_id(job))
        gettext("Set %{environment} live", environment: environment)

      true ->
        job.worker
    end
  end

  defp cancel_reason(%{cancelled_reason: :stale_review}), do: gettext("An environment changed after review.")

  defp cancel_reason(%{cancelled_reason: :review_busy}),
    do: gettext("Another operation blocked the live switch. Review the changes and try again.")

  defp cancel_reason(%{cancelled_reason: :scheduler_not_authorized, creator: %{name: name}}),
    do:
      gettext("Not run: %{name}, who scheduled it, may no longer copy or switch this site's environments.",
        name: name
      )

  defp cancel_reason(%{cancelled_reason: :scheduler_not_authorized}),
    do: gettext("Not run: the account that scheduled it may no longer copy or switch this site's environments.")

  defp environment_name(environments, id) do
    case Enum.find(environments, &(to_string(&1.id) == to_string(id))) do
      nil -> gettext("Unknown environment")
      environment -> environment.name
    end
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp blank_to_nil(_value), do: nil

  defp notify(socket, message) do
    send(self(), {:toast, message})
    socket
  end

  defp notify_error(socket, message) do
    BrandoAdmin.Toast.send_to(socket.assigns.current_user, message, %{
      level: :error,
      type: :notification
    })

    socket
  end

  # A copy into the live environment replaces what visitors see, as setting
  # another environment live does: it must be ticked explicitly.
  defp check_live_target(%{live: true}, %{"replace_live" => "true"}), do: :ok
  defp check_live_target(%{live: true}, _params), do: {:error, :live_target}
  defp check_live_target(_target, _params), do: :ok

  defp operation_error(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, translated ->
        String.replace(translated, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.flat_map(fn
      # The hosts' messages are sentences of their own
      {field, messages} when field in [:domain, :redirect_hosts] -> messages
      {field, messages} -> Enum.map(messages, &"#{field} #{&1}")
    end)
    |> Enum.join(", ")
  end

  defp operation_error(:live_target),
    do:
      gettext(
        "The target is the live environment: copying replaces what visitors see. Tick “Replace the live content” to go ahead."
      )

  defp operation_error(:not_authorized), do: gettext("You are not allowed to manage environments.")
  defp operation_error(:same_environment), do: gettext("Source and target must be different environments.")
  defp operation_error(:invalid_environment_pair), do: operation_error(:same_environment)
  defp operation_error(:invalid_scheduled_at), do: gettext("Choose a valid future date and time.")
  defp operation_error(:live_environment), do: gettext("The live environment cannot be deleted.")
  defp operation_error(:environment_not_found), do: gettext("The environment no longer exists.")
  defp operation_error(:job_not_found), do: gettext("The scheduled operation no longer exists.")
  defp operation_error(:no_archives), do: gettext("No recovery archive exists for this site.")

  defp operation_error({:archive_behind, {:migrations, names}}),
    do:
      gettext(
        "This archive is older than migrations Brando cannot run in it again: %{names}. Nothing was restored.",
        names: Enum.join(names, ", ")
      )

  defp operation_error({:archive_behind, {:structure, missing}}),
    do:
      gettext(
        "This archive could not be brought up to date with the live environment. It lacks %{missing}. Nothing was restored.",
        missing: Enum.join(missing, ", ")
      )

  defp operation_error({:archive_behind, :unknown_age}),
    do: gettext("Brando cannot tell when this archive was taken, so it cannot bring it up to date. Nothing was restored.")

  defp operation_error({:archive_behind, {:migrations_path, path}}),
    do:
      gettext(
        "Brando cannot find the migrations directory %{path}, so it cannot tell whether this archive is up to date. Nothing was restored.",
        path: path
      )

  defp operation_error({:archive_restore_failed, reason}),
    do: gettext("Restoring the archive failed: %{reason}. Nothing was restored.", reason: inspect(reason))

  defp operation_error({:archive_upgrade_failed, {name, _reason}}),
    do: gettext("Bringing this archive up to date failed in %{name}. Nothing was restored.", name: name)

  defp operation_error(reason), do: gettext("Environment operation failed: %{reason}", reason: inspect(reason))
end

defmodule BrandoAdmin.Components.Form.RevisionsDrawer do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias Brando.Blueprint.ErrorTranslator
  alias Brando.EntryDocument
  alias Brando.Revisions
  alias BrandoAdmin.Authorization
  alias BrandoAdmin.Components.Activity, as: Events
  alias BrandoAdmin.Components.Activity.Comparison
  alias BrandoAdmin.Components.Button
  alias BrandoAdmin.Components.CircleDropdown
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.Drafts
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.WorkingCopy
  alias Phoenix.LiveView.AsyncResult

  @page_size 50
  @activity_page_size 30

  def update(%{action: action}, socket) when action in [:fetch_revisions, :refresh_revisions] do
    {:ok, socket |> load_revisions() |> load_activity()}
  end

  def update(assigns, socket) do
    socket = assign(socket, assigns)

    {:ok,
     socket
     |> assign_new(:entry_type, fn -> socket.assigns.form.source.data.__struct__ end)
     |> assign_new(:schema_version, fn ->
       entry_type = socket.assigns.form.source.data.__struct__
       Brando.Blueprint.Snapshot.get_current_version(entry_type)
     end)
     |> assign_new(:tab, fn -> :activity end)
     |> assign_new(:activity, fn -> nil end)
     |> assign_new(:comparison, fn -> nil end)
     |> assign_new(:show_publish_at, fn -> nil end)
     |> assign_new(:revision_data, fn -> AsyncResult.loading() end)}
  end

  def render(assigns) do
    ~H"""
    <div>
      <Content.drawer id={@id} title={gettext("Entry history")} close={@close} icon="clock" workspace editor>
        <:info>
          <div class="history-toolbar">
            <div class="pill-tabs pill-tabs--small activity-tabs" role="tablist" aria-label={gettext("Entry history")}>
              <button
                type="button"
                role="tab"
                id={"#{@id}-tab-activity"}
                aria-selected={to_string(@tab == :activity)}
                phx-click={JS.push("tab", value: %{tab: "activity"}, target: @myself)}
              >
                {gettext("Activity")}
              </button>
              <button
                type="button"
                role="tab"
                id={"#{@id}-tab-revisions"}
                aria-selected={to_string(@tab == :revisions)}
                phx-click={JS.push("tab", value: %{tab: "revisions"}, target: @myself)}
              >
                {gettext("Revisions")}
                <span :if={revision_count(@revision_data)} class="pill-tabs-count">{revision_count(@revision_data)}</span>
              </button>
            </div>
            <button
              :if={@tab == :revisions}
              type="button"
              class="btn btn--primary"
              data-collect-entry="revision"
              phx-click={JS.push("store_revision", target: @form_cid)}
            >
              <.icon name="bookmark-plus" /> {gettext("Store current editor state")}
            </button>
          </div>
          <p :if={@tab == :activity}>
            {gettext(
              "Everything that happened to this entry, including publishing, trash and restores. Open a revision to see or reuse its content."
            )}
          </p>
          <p :if={@tab == :revisions}>
            {gettext(
              "Compare revisions without changing your work. Select a revision number to open it as a working copy, beside the entry."
            )}
          </p>
        </:info>

        <.activity
          :if={@status == :open and @tab == :activity}
          id={"#{@id}-activity"}
          activity={@activity}
          comparison={@comparison}
          schema_version={@schema_version}
          form_id={@form_id}
          myself={@myself}
        />

        <%= if @status == :open and @tab == :revisions do %>
          <.async_result :let={data} assign={@revision_data}>
            <:loading>
              <div class="revisions-loading" role="status">
                <svg class="spinner" viewBox="0 0 24 24" width="24" height="24" aria-hidden="true">
                  <circle cx="12" cy="12" r="10" stroke="currentColor" stroke-width="2" fill="none" opacity="0.3" />
                  <path
                    d="M12 2 A10 10 0 0 1 22 12"
                    stroke="currentColor"
                    stroke-width="2"
                    fill="none"
                    stroke-linecap="round"
                  />
                </svg>
                <span>{gettext("Loading revisions...")}</span>
              </div>
            </:loading>
            <:failed :let={_failure}>
              <div class="revisions-error" role="alert">
                <span>{gettext("Failed to load revisions.")}</span>
                <button type="button" class="btn" phx-click="fetch_revisions" phx-target={@myself}>
                  {gettext("Try again")}
                </button>
              </div>
            </:failed>

            <div :if={data.revisions == []} class="revisions-empty">
              {gettext("No revisions have been stored yet.")}
            </div>

            <table :if={data.revisions != []} class="revisions-table">
              <colgroup>
                <col class="revision-column" />
                <col class="status-column" />
                <col class="created-column" />
                <col class="author-column" />
                <col class="actions-column" />
              </colgroup>
              <thead>
                <tr>
                  <th scope="col">{gettext("Revision")}</th>
                  <th scope="col">{gettext("Status")}</th>
                  <th scope="col">{gettext("Created")}</th>
                  <th scope="col">{gettext("Author")}</th>
                  <th scope="col"><span class="sr-only">{gettext("Actions")}</span></th>
                </tr>
              </thead>
              <tbody>
                <%= for revision <- data.revisions do %>
                  <tr
                    id={"revision-line-#{revision.revision}"}
                    class={[
                      "revisions-line",
                      revision.active && "active",
                      revision.schema_version != @schema_version && "outdated"
                    ]}
                  >
                    <td class="revision-number">
                      <button
                        type="button"
                        id={"preview-revision-#{revision.revision}"}
                        class="revision-preview-button"
                        data-collect-entry="revision"
                        phx-hook="Brando.ConfirmClick"
                        {preview_confirmation(revision, @schema_version, @form_id)}
                        phx-confirm-click={
                          JS.push("select_revision",
                            value: %{revision: revision.revision},
                            target: @myself
                          )
                        }
                      >
                        {gettext("Revision #%{number}", number: revision.revision)}
                      </button>
                      <span
                        :if={revision.schema_version && revision.schema_version != @schema_version}
                        class="revision-schema"
                      >{gettext("Schema")} v{revision.schema_version}</span>
                    </td>
                    <td class="status">
                      <div class="revision-statuses">
                        <span class={["badge revision-status", revision.active && "is-active badge--success"]}>
                          <span class="badge-dot"></span>
                          {if revision.active, do: gettext("Active"), else: gettext("Inactive")}
                        </span>
                        <span :if={revision.scheduled} class="badge badge--attention revision-status is-scheduled">
                          <.icon name="calendar-days" />{gettext("Scheduled")}
                        </span>
                        <span :if={revision.protected} class="revision-protection">
                          <.icon name="lock" />{gettext("Protected")}
                        </span>
                      </div>
                    </td>
                    <td class="date">
                      <time
                        datetime={revision_datetime(revision.inserted_at)}
                        title={BrandoAdmin.Dates.full(revision.inserted_at)}
                      >
                        {Brando.Utils.Datetime.format_datetime(revision.inserted_at, "%d.%m.%y")}
                        <span class="revision-time">{Brando.Utils.Datetime.format_datetime(revision.inserted_at, "%H:%M")}</span>
                      </time>
                    </td>
                    <td class="user">
                      <Content.modal_person
                        :if={revision.creator}
                        user={%{revision.creator | name: creator_name(revision)}}
                        compact
                      />
                      <span :if={!revision.creator} class="modal-person modal-person--compact">
                        <span class="modal-person-avatar"><.icon name="settings" /></span>
                        <span class="person-copy"><strong>{gettext("System")}</strong></span>
                      </span>
                    </td>
                    <td class="activate">
                      <div class="revision-actions">
                        <button
                          type="button"
                          class="btn btn--quiet revision-compare"
                          data-collect-entry="review"
                          aria-describedby={"preview-revision-#{revision.revision}"}
                          phx-click={JS.push("review_entry", value: %{revision: revision.revision}, target: @form_cid)}
                        >
                          <.icon name="columns-2" /> {gettext("Compare")}
                        </button>
                        <CircleDropdown.render id={"revision-dropdown-#{revision.revision}"}>
                          <Button.dropdown
                            :if={!revision.active}
                            confirm={activation_confirmation(revision, @schema_version, @copy_changed?)}
                            value={revision.revision}
                            event={
                              JS.push("activate_revision",
                                target: @myself,
                                value: %{value: revision.revision}
                              )
                            }
                          >
                            {gettext("Activate revision")}
                          </Button.dropdown>

                          <Button.dropdown
                            :if={revision.protected}
                            event={
                              JS.push("unprotect_revision",
                                target: @myself,
                                value: %{value: revision.revision}
                              )
                            }
                            value={revision.revision}
                          >
                            {gettext("Unprotect revision")}
                          </Button.dropdown>
                          <Button.dropdown
                            :if={!revision.protected}
                            event={
                              JS.push("protect_revision",
                                target: @myself,
                                value: %{value: revision.revision}
                              )
                            }
                            value={revision.revision}
                          >
                            {gettext("Protect revision")}
                          </Button.dropdown>

                          <Button.dropdown
                            :if={!revision.active && !revision.scheduled}
                            event={
                              JS.push("show_publish_at",
                                target: @myself,
                                value: %{value: revision.revision}
                              )
                            }
                            value={revision.revision}
                          >
                            {gettext("Schedule revision")}
                          </Button.dropdown>
                          <Button.dropdown
                            :if={revision.scheduled}
                            confirm={gettext("Cancel scheduled publishing for this revision?")}
                            event={
                              JS.push("cancel_scheduled_revision",
                                target: @myself,
                                value: %{value: revision.revision}
                              )
                            }
                            value={revision.revision}
                          >
                            {gettext("Cancel schedule")}
                          </Button.dropdown>

                          <Button.dropdown
                            :if={!revision.protected && !revision.active && !revision.scheduled}
                            confirm={gettext("Delete this revision permanently?")}
                            danger
                            event={
                              JS.push("delete_revision",
                                target: @myself,
                                value: %{value: revision.revision}
                              )
                            }
                            value={revision.revision}
                          >
                            {gettext("Delete revision")}
                          </Button.dropdown>
                        </CircleDropdown.render>
                      </div>
                    </td>
                  </tr>

                  <tr :if={@show_publish_at == revision.revision} class="revisions-line revision-schedule-row">
                    <td colspan="5" class="revision-publish_at">
                      <div class="field-wrapper">
                        <label>{gettext("Publish at")}</label>
                        <div class="datepicker-and-button">
                          <div
                            id={"revision-#{revision.revision}-datetimepicker"}
                            class="datetime-wrapper"
                            phx-hook="Brando.Scheduler"
                            data-locale={Gettext.get_locale()}
                            data-revision={revision.revision}
                          >
                            <div id={"revision-#{revision.revision}-datetimepicker-flatpickr"} phx-update="ignore">
                              <input type="hidden" class="flatpickr" />
                            </div>
                          </div>
                          <button type="button" class="btn">{gettext("Schedule")}</button>
                        </div>
                      </div>
                    </td>
                  </tr>

                  <tr :if={revision.description} class="revisions-line revision-description-row">
                    <td colspan="5" class="revision-description">{revision.description}</td>
                  </tr>
                <% end %>
              </tbody>
            </table>

            <button
              :if={data.has_more}
              type="button"
              class="btn revisions-load-more"
              phx-click="load_more"
              phx-target={@myself}
            >
              {gettext("Load more revisions")}
            </button>
            <div class="revisions-footer">
              <div class="current-schema-version">
                {gettext("Current schema version")}: <span class="version">v{@schema_version}</span>
              </div>

              <button
                type="button"
                class="btn btn--quiet btn--danger"
                id="revisions-drawer-confirm-purge"
                phx-hook="Brando.ConfirmClick"
                phx-confirm-click-message={
                  gettext("Purge every inactive revision that is not protected or scheduled? This cannot be undone.")
                }
                phx-confirm-click={JS.push("purge_inactive_revisions", target: @myself)}
              >
                <.icon name="trash" /> {gettext("Purge inactive versions")}
              </button>
            </div>
          </.async_result>
        <% end %>
      </Content.drawer>
    </div>
    """
  end

  def handle_event("tab", %{"tab" => tab}, socket) when tab in ["activity", "revisions"] do
    {:noreply, socket |> assign(:tab, String.to_existing_atom(tab)) |> assign(:comparison, nil)}
  end

  def handle_event("activity_more", _, socket) do
    {:noreply, load_activity(socket, length(socket.assigns.activity.events) + @activity_page_size)}
  end

  def handle_event("compare", %{"id" => id}, socket) do
    with %{events: events} <- socket.assigns.activity,
         event when not is_nil(event) <- Enum.find(events, &(to_string(&1.id) == id)),
         {from, to} <- Comparison.revisions(event) do
      result = Comparison.build(entry_schema(socket), socket.assigns.entry_id, from, to, socket.assigns.current_user)
      {:noreply, assign(socket, :comparison, %{event: event, result: result})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_compare", _, socket), do: {:noreply, assign(socket, :comparison, nil)}

  def handle_event("fetch_revisions", _, socket) do
    {:noreply, load_revisions(socket)}
  end

  def handle_event("load_more", _, socket) do
    case socket.assigns.revision_data do
      %AsyncResult{ok?: true, result: %{revisions: revisions}} ->
        {:noreply, load_revisions(socket, revisions)}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("purge_inactive_revisions", _, socket) do
    {count, _} =
      Revisions.purge_revisions(entry_schema(socket), socket.assigns.entry_id, socket.assigns.current_user)

    send(self(), {:toast, gettext("Purged %{count} revisions", %{count: count})})
    {:noreply, load_revisions(socket)}
  end

  def handle_event("delete_revision", %{"value" => revision}, socket) do
    case Revisions.delete_revision(
           entry_schema(socket),
           socket.assigns.entry_id,
           revision,
           socket.assigns.current_user
         ) do
      {1, _} ->
        send(self(), {:toast, gettext("Revision deleted")})
        {:noreply, load_revisions(socket)}

      {0, _} ->
        {:noreply, alert_error(socket, gettext("Active, protected, or scheduled revisions cannot be deleted."))}
    end
  end

  def handle_event("protect_revision", %{"value" => revision}, socket) do
    update_protection(socket, revision, true)
  end

  def handle_event("unprotect_revision", %{"value" => revision}, socket) do
    update_protection(socket, revision, false)
  end

  def handle_event("show_publish_at", %{"value" => revision}, socket) do
    {:noreply, assign(socket, :show_publish_at, revision)}
  end

  def handle_event(
        "schedule",
        %{"revision" => revision, "publish_at" => publish_at},
        socket
      ) do
    case Brando.Publisher.schedule_revision(
           entry_schema(socket),
           socket.assigns.entry_id,
           revision,
           publish_at,
           socket.assigns.current_user
         ) do
      {:ok, _job} ->
        send(self(), {:toast, gettext("Scheduled revision for publishing")})

        {:noreply,
         socket
         |> assign(:show_publish_at, nil)
         |> load_revisions()}

      {:error, reason} ->
        {:noreply, alert_error(socket, schedule_error(reason))}
    end
  end

  def handle_event("cancel_scheduled_revision", %{"value" => revision}, socket) do
    case Brando.Publisher.cancel_scheduled_revision(
           entry_schema(socket),
           socket.assigns.entry_id,
           revision,
           socket.assigns.current_user
         ) do
      :ok ->
        send(self(), {:toast, gettext("Scheduled publishing cancelled")})
        {:noreply, load_revisions(socket)}

      {:error, reason} ->
        {:noreply, alert_error(socket, schedule_error(reason))}
    end
  end

  def handle_event("select_revision", %{"revision" => revision_number}, socket) do
    case Revisions.get_revision(
           socket.assigns.entry_type,
           socket.assigns.entry_id,
           revision_number
         ) do
      {:ok, {%{revision: number}, {_revision_id, document}}} ->
        {document, _cleared} = Brando.Color.clear_invalid(document)
        %{form_id: form, form: %{source: %{data: entry}}, current_user: user, form_blueprint: blueprint} = socket.assigns
        params = Revisions.restore_params(document, entry, user, blueprint)
        copy = %{id: Ecto.UUID.generate(), revision: number}
        # What it replaces of the unsaved work in the entry is what there is as it opens
        note = fn -> SharedText.note_copy(form, copy.id, document, params) end
        send_update(BrandoAdmin.Components.Form, id: form, event: "open_copy", copy: copy, note: note)
        {:noreply, socket}

      {:error, {:revision, reason}} ->
        {:noreply, alert_error(socket, Revisions.unreadable_message(reason))}

      :error ->
        {:noreply, alert_error(socket, gettext("This revision no longer exists."))}
    end
  end

  def handle_event("activate_revision", %{"value" => revision_number}, socket) do
    # `set_entry_to_revision/5` restores these colours empty, and what is
    # locked for the user not at all
    left_out = left_out(socket, document(socket, revision_number))

    case restore(socket, revision_number) do
      {:ok, new_entry} ->
        send(self(), {:toast, gettext("Revision activated")})
        socket = tell_left_out(socket, entry_schema(socket), left_out)
        {:noreply, socket |> show_activated(new_entry) |> load_revisions() |> load_activity()}

      {:error, :copy_over} ->
        send_update(BrandoAdmin.Components.Form, id: socket.assigns.form_id, event: "copy_over")
        {:noreply, socket}

      {:error, reason} ->
        {:noreply, alert_error(socket, activation_error(socket, reason))}
    end
  end

  # The copy it was activated from is over, and its page goes to the entry. What was
  # typed there is discarded, as its editor was told.
  defp show_activated(%{assigns: %{copy: %{}, form_id: form}} = socket, _entry) do
    SharedText.copy_over(form)
    push_navigate(socket, to: WorkingCopy.path())
  end

  defp show_activated(%{assigns: %{form_id: form}} = socket, entry) do
    send_update(BrandoAdmin.Components.Form, id: form, action: :update_entry_hard_reset, updated_entry: entry)
    socket
  end

  @doc "The form's fields the entry got after the revision `document` was stored, in words. Nil when it has them all."
  def older_than(%schema{} = document, blueprint) do
    unsaid = document |> EntryDocument.unsaid() |> MapSet.new(&to_string/1)
    fields = for name <- Drafts.input_names(blueprint), key <- [name, name <> "_id"], key in unsaid, uniq: true, do: name
    blocks = for %{name: name} <- blueprint.blocks, "entry_#{name}" in unsaid, do: to_string(name)
    Events.names_phrase(schema, fields ++ blocks)
  end

  # Postgres cancelled the restore to break a wait on the same rows (an
  # editor's save, a release apply moving values in the entry's blocks). The
  # restore is one transaction: nothing was written
  defp restore(socket, revision_number) do
    Revisions.set_entry_to_revision(
      entry_schema(socket),
      socket.assigns.entry_id,
      revision_number,
      socket.assigns.current_user,
      form: socket.assigns.form_blueprint,
      copy: SharedText.shown_copy(socket)
    )
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] in [:deadlock_detected, :serialization_failure],
        do: {:error, :try_again},
        else: reraise(error, __STACKTRACE__)
  end

  # A revision that no longer validates, such as a fragment key that no
  # longer fits its format or a nested record missing a field it now
  # requires: which fields, and why
  defp activation_error(socket, %Ecto.Changeset{valid?: false} = changeset) do
    case ErrorTranslator.describe(changeset, socket.assigns.form_blueprint, &Primitives.translate_error/1) do
      [] ->
        gettext("The revision could not be activated.")

      described ->
        reasons = Enum.map_join(described, "; ", fn {label, message} -> "#{label}: #{message}" end)

        if locked_error?(socket, changeset),
          do:
            gettext(
              "The revision could not be activated. %{reasons}. This is locked for you: a superuser can activate the revision.",
              reasons: reasons
            ),
          else:
            gettext("The revision could not be activated. %{reasons}. Load it, correct this and save it.",
              reasons: reasons
            )
    end
  end

  defp activation_error(_socket, :try_again),
    do:
      gettext(
        "Another change to the same content was saved at the same moment, and the revision was not activated. Activate it again."
      )

  defp activation_error(_socket, :content_replaced),
    do:
      gettext(
        "This environment's content was replaced while you were editing, and the revision was not activated. Open the entry again: your changes are on offer there."
      )

  defp activation_error(_socket, {:module_in_trash, refusal}),
    do: Brando.Content.module_in_trash_message(refusal, :revision)

  defp activation_error(_socket, {:revision, {:missing_block, _id}}),
    do:
      gettext(
        "The revision could not be activated: a block it holds is gone, or belongs to another entry by now. Nothing was changed."
      )

  defp activation_error(_socket, {:revision, reason}) when reason != :not_found,
    do: Revisions.unreadable_message(reason)

  defp activation_error(_socket, _reason), do: gettext("The revision could not be activated.")

  # A row that is a new one again has nothing in an input only a superuser fills in
  defp locked_error?(%{assigns: %{current_user: user, form_blueprint: form}} = socket, changeset),
    do: not Authorization.superuser?(user) and LockedFields.refuses_held?(changeset, entry_schema(socket), form)

  defp load_revisions(socket, loaded_revisions \\ []) do
    entry_id = socket.assigns.entry_id
    entry_type = socket.assigns.entry_type
    offset = length(loaded_revisions)

    {:ok, revisions} =
      Revisions.list_revision_metadata(entry_type, entry_id,
        limit: @page_size + 1,
        offset: offset
      )

    revision_data = %{
      revisions: loaded_revisions ++ Enum.take(revisions, @page_size),
      has_more: length(revisions) > @page_size
    }

    assign(socket, :revision_data, AsyncResult.ok(revision_data))
  rescue
    reason ->
      failed_result =
        AsyncResult.loading()
        |> AsyncResult.failed(reason)

      assign(socket, :revision_data, failed_result)
  end

  defp load_activity(socket, limit \\ @activity_page_size) do
    events = Brando.Activity.for_entry(entry_schema(socket), socket.assigns.entry_id, limit: limit + 1)
    shown = Enum.take(events, limit)

    assign(socket, :activity, %{
      events: shown,
      states: Events.states(shown),
      viewer: Events.viewer(socket.assigns.current_user),
      has_more: length(events) > limit
    })
  rescue
    _ -> assign(socket, :activity, %{events: [], states: %{}, viewer: Events.viewer(nil), has_more: false})
  end

  defp revision_count(%AsyncResult{ok?: true, result: %{revisions: revisions, has_more: true}}),
    do: "#{length(revisions)}+"

  defp revision_count(%AsyncResult{ok?: true, result: %{revisions: revisions}}), do: length(revisions)
  defp revision_count(_), do: nil

  attr :id, :string, required: true
  attr :activity, :any, required: true
  attr :comparison, :any, required: true
  attr :schema_version, :any, required: true
  attr :form_id, :string, required: true
  attr :myself, :any, required: true

  defp activity(%{comparison: %{event: event}} = assigns) do
    {from, to} = Comparison.revisions(event)
    assigns = assign(assigns, from: from, to: to)

    ~H"""
    <div class="activity-drawer-compare">
      <button type="button" class="btn" phx-click="close_compare" phx-target={@myself}>
        ← {gettext("All activity")}
      </button>
      <h3>{gettext("Revision #%{from} → revision #%{to}", from: @from, to: @to)}</h3>
      <Events.comparison id={"#{@id}-comparison"} comparison={@comparison.result} />
    </div>
    """
  end

  defp activity(%{activity: nil} = assigns) do
    ~H"""
    <div class="revisions-loading" role="status"><span>{gettext("Loading activity...")}</span></div>
    """
  end

  defp activity(assigns) do
    ~H"""
    <p :if={@activity.events == []} class="revisions-empty">
      {gettext("Nothing has been recorded for this entry yet.")}
    </p>
    <ol :if={@activity.events != []} id={@id} class="activity-timeline">
      <li :for={event <- @activity.events} id={"#{@id}-#{event.id}"}>
        <Events.marker event={event} />
        <div>
          <p><Events.action event={event} /> {Events.by_phrase(event)} <Events.kind_badge event={event} /></p>
          <Events.details event={event} states={@activity.states} />
          <p class="activity-meta">
            <time datetime={DateTime.to_iso8601(event.inserted_at)}>{Events.when_label(event.inserted_at)}</time>
            <span :if={Events.approver_label(event)} class="activity-approver">{Events.approver_label(event)}</span>
            <button
              :if={event.revision && event.action != :deleted}
              type="button"
              id={"#{@id}-#{event.id}-revision"}
              class="activity-revision"
              data-collect-entry="revision"
              phx-hook="Brando.ConfirmClick"
              {preview_confirmation(%{revision: event.revision}, @schema_version, @form_id)}
              phx-confirm-click={JS.push("select_revision", value: %{revision: event.revision}, target: @myself)}
            >
              {gettext("Revision #%{revision}", revision: event.revision)}
            </button>
            <button
              :if={Comparison.revisions(event)}
              type="button"
              class="activity-compare-link"
              phx-click="compare"
              phx-value-id={event.id}
              phx-target={@myself}
            >
              {gettext("Compare with #%{revision}", revision: elem(Comparison.revisions(event), 0))}
            </button>
            <.link
              :if={Events.proposal_path(event, @activity[:viewer])}
              navigate={Events.proposal_path(event, @activity[:viewer])}
              class="activity-compare-link"
            >
              {gettext("Open proposal")}
            </.link>
          </p>
        </div>
      </li>
    </ol>
    <button
      :if={@activity.has_more}
      type="button"
      class="btn activity-drawer-more"
      phx-click="activity_more"
      phx-target={@myself}
    >
      {gettext("Show older activity")}
    </button>
    """
  end

  defp update_protection(socket, revision, protect?) do
    case Revisions.protect_revision(
           entry_schema(socket),
           socket.assigns.entry_id,
           revision,
           protect?,
           socket.assigns.current_user
         ) do
      {1, _} -> {:noreply, load_revisions(socket)}
      {0, _} -> {:noreply, alert_error(socket, gettext("This revision no longer exists."))}
    end
  end

  defp entry_schema(socket), do: socket.assigns.form.source.data.__struct__

  defp revision_datetime(%NaiveDateTime{} = datetime), do: NaiveDateTime.to_iso8601(datetime) <> "Z"
  defp revision_datetime(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)

  defp creator_name(%{creator: %{name: nil}}), do: gettext("Unknown user")
  defp creator_name(%{creator: %{name: name}}), do: name

  # Asked where there is something to know: what becomes of unsaved work, which the page
  # knows of (`ConfirmClick`), or what the revision may lack
  defp preview_confirmation(%{revision: number} = revision, current_schema_version, form_id) do
    outdated? = Map.get(revision, :schema_version, current_schema_version) != current_schema_version

    %{
      "phx-confirm-click-when":
        if(!outdated?, do: "##{form_id}-el .draft-save-state:is([data-state=dirty], [data-state=error])"),
      "phx-confirm-click-title": gettext("Open revision %{revision} as a working copy?", revision: number),
      "phx-confirm-click-message":
        sentences([
          gettext(
            "Your unsaved changes stay in the entry while you work on the copy. Where the copy has something else, it replaces them when you save it."
          ),
          outdated? &&
            gettext("Its schema version differs from the current schema, so some fields may not load correctly.")
        ]),
      "phx-confirm-click-confirm": gettext("Open working copy")
    }
  end

  defp activation_confirmation(revision, current_schema_version, copy_changed?) do
    %{
      "phx-confirm-click-title": gettext("Activate revision %{revision}?", revision: revision.revision),
      "phx-confirm-click-message":
        sentences([
          gettext("This immediately replaces the saved entry."),
          copy_changed? && gettext("What you have changed in this working copy is discarded."),
          revision.schema_version != current_schema_version &&
            gettext("Its schema version differs from the current schema, so some fields may not restore correctly.")
        ]),
      "phx-confirm-click-confirm": gettext("Activate revision"),
      "phx-confirm-click-destructive": copy_changed?
    }
  end

  defp sentences(sentences), do: sentences |> Enum.filter(& &1) |> Enum.join(" ")

  defp schedule_error(:invalid_publish_at), do: gettext("Choose a valid publishing date and time.")

  defp schedule_error(:publish_at_must_be_in_the_future),
    do: gettext("The publishing date must be in the future.")

  defp schedule_error(:revision_already_active),
    do: gettext("The active revision cannot be scheduled.")

  defp schedule_error(:revision_not_found), do: gettext("This revision no longer exists.")
  defp schedule_error({:revision, reason}), do: Revisions.unreadable_message(reason)
  defp schedule_error(_reason), do: gettext("Scheduled publishing could not be updated.")

  defp document(socket, revision_number) do
    case Revisions.get_document(socket.assigns.entry_type, socket.assigns.entry_id, revision_number) do
      {:ok, {_revision, document}} -> document
      _ -> nil
    end
  end

  defp left_out(_socket, nil), do: {[], []}

  defp left_out(socket, document) do
    {document, cleared} = Brando.Color.clear_invalid(document)
    {cleared, not_restored(socket, document)}
  end

  defp not_restored(%{assigns: %{current_user: user, form_blueprint: form}}, document),
    do: Revisions.not_restored(document, user, form)

  @doc "Tells the editor what a revision has that isn't shown, or restored: colours that are none, and what is locked for them."
  def tell_left_out(socket, schema, {cleared, locked}),
    do: socket |> warn_cleared_colors(cleared) |> warn_not_restored(schema, locked)

  defp warn_cleared_colors(socket, []), do: socket

  defp warn_cleared_colors(socket, cleared) do
    push_event(socket, "b:alert", %{
      title: gettext("Colours left empty"),
      message:
        ngettext(
          "This revision has a colour that is not a valid colour. It was left empty: pick the colour again.",
          "This revision has %{count} colours that are not valid colours. They were left empty: pick the colours again.",
          length(cleared)
        ),
      type: "warning"
    })
  end

  defp warn_not_restored(socket, _schema, []), do: socket

  defp warn_not_restored(socket, schema, fields) do
    push_event(socket, "b:alert", %{
      title: gettext("Not everything was restored"),
      message:
        gettext("Only a superuser can restore what is locked for you: %{fields}.",
          fields: Events.names_phrase(schema, fields)
        ),
      type: "warning"
    })
  end

  defp alert_error(socket, message) do
    push_event(socket, "b:alert", %{
      title: gettext("Revision error"),
      message: message,
      type: "error"
    })
  end
end

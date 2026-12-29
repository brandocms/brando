defmodule BrandoAdmin.Components.EntryReview do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias Brando.Authorization.{Boundary, Scope}
  alias Brando.Impact.{Dependencies, Dynamic}
  alias Brando.LivePreview
  alias BrandoAdmin.Components.{Activity, Content, ImpactVisual}
  alias BrandoAdmin.Components.Form.{DraftPreview, Drafts}
  alias BrandoAdmin.Components.Form.DraftPreview.References
  alias Phoenix.LiveView.JS

  def update(%{request: %{id: id}} = assigns, %{assigns: %{request: %{id: id}}} = socket) do
    {:ok, assign(socket, assigns)}
  end

  def update(assigns, socket) do
    %{request: request} = assigns
    %schema{id: id} = request.entry

    revisions =
      if id && request.revisioned? do
        rows = Brando.Revisions.comparison_options(schema, id)
        Enum.map(rows, fn row -> {to_string(row.revision), revision_label(row)} end)
      else
        []
      end

    targets = LivePreview.get_targets(schema)

    versions =
      [{"saved", if(id, do: gettext("Saved entry"), else: gettext("New entry"))}, {"working", gettext("Unsaved changes")}] ++
        revisions

    target = if targets != [], do: LivePreview.get_target_config(schema, request.target).name
    to = if is_nil(request.revision), do: "working", else: to_string(request.revision)

    {:ok,
     socket
     |> assign(assigns)
     |> assign(
       versions: versions,
       targets: targets,
       view: "visual",
       consumers: nil,
       query: "",
       limit: 40,
       page: nil,
       baseline: :new
     )
     |> compare("saved", to, target)}
  end

  defp revision_label(row) do
    label = gettext("Revision #%{number}", number: row.revision)
    if row.scheduled, do: label <> " · " <> gettext("Scheduled"), else: label
  end

  def handle_event("compare_entries", %{"from" => from, "to" => to} = params, socket) do
    %{versions: versions, targets: targets} = socket.assigns

    target =
      if socket.assigns.page,
        do: %{name: socket.assigns.target},
        else: Enum.find(targets, &(to_string(&1.name) == params["target"]))

    if List.keymember?(versions, from, 0) && List.keymember?(versions, to, 0) && (targets == [] || target) do
      {:noreply, compare(socket, from, to, target && target.name)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("review_view", %{"view" => view}, socket) when view in ["visual", "content"],
    do: {:noreply, assign(socket, :view, view)}

  def handle_event(
        "accept_review",
        %{"mode" => mode},
        %{assigns: %{from: "saved", to: "working", result: %{baseline: baseline, checks: checks}} = assigns} = socket
      )
      when mode in ["push_submit", "store_revision"] do
    if assigns[:form_id] && (mode == "push_submit" or (assigns.request.revisioned? && assigns.request.entry.id != nil)) do
      send_update(BrandoAdmin.Components.Form,
        id: assigns.form_id,
        action: :accept_review,
        request_id: assigns.request.id,
        mode: mode,
        baseline: {baseline, checks}
      )
    end

    {:noreply, socket}
  end

  def handle_event("filter_consumers", params, socket) do
    case params do
      %{"query" => query} when is_binary(query) ->
        {:noreply, assign(socket, query: String.slice(query, 0, 200), limit: 40)}

      %{"more" => "true"} ->
        {:noreply, assign(socket, limit: socket.assigns.limit + 40)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("review_consumers", params, %{assigns: assigns} = socket) do
    socket =
      case params["page"] do
        nil -> assign(socket, consumers: [], page: nil)
        "" -> assign(socket, page: nil)
        path -> assign(socket, page: Enum.find(assigns.consumers || [], &(&1.path == path)))
      end

    {:noreply, socket |> assign(view: "visual") |> compare(assigns.from, assigns.to, assigns.target)}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp compare(socket, from, to, target) do
    %{request: request, user: user, versions: versions, origin: origin} = socket.assigns

    request =
      Map.merge(request, %{
        lookup: socket.assigns.consumers != nil,
        page: socket.assigns.page,
        baseline: socket.assigns.baseline
      })

    labels = Map.new(versions)
    locale = Gettext.get_locale(Brando.Gettext)

    fun =
      Brando.Tenant.capture_context(fn ->
        Gettext.with_locale(Brando.Gettext, locale, fn ->
          scoped_prepare(request, user, {from, to}, target, origin)
        end)
      end)

    serial = System.unique_integer([:positive])

    socket =
      socket
      |> cancel_async(:review)
      |> assign(
        from: from,
        to: to,
        target: target,
        labels: %{before: labels[from], proposed: labels[to]},
        result: :loading,
        serial: serial
      )

    if Application.get_env(Brando.config(:otp_app), :sql_sandbox) do
      ready(socket, fun.())
    else
      start_async(socket, :review, fun)
    end
  end

  def handle_async(:review, {:ok, result}, socket), do: {:noreply, ready(socket, result)}
  def handle_async(:review, {:exit, _}, socket), do: {:noreply, ready(socket, :error)}

  defp ready(socket, %{baseline: baseline} = result) do
    assign(socket,
      result: result,
      baseline: baseline,
      consumers: result.consumers,
      page: result.page,
      view: if(result.visual, do: socket.assigns.view, else: "content")
    )
  end

  defp ready(socket, {:error, reason}), do: assign(socket, result: {:error, reason}, consumers: nil, page: nil)
  defp ready(socket, _), do: assign(socket, result: :error, consumers: nil, page: nil)

  defp scoped_prepare(request, user, versions, target, origin) do
    Boundary.with_scope(Scope.current(user), fn -> prepare(request, user, versions, target, origin) end)
  end

  defp prepare(request, user, {from, to}, target, origin) do
    with {:ok, pair} <- Dynamic.versions(request, from, to, user),
         true <- request.baseline in [:new, pair.baseline] do
      schema = request.entry.__struct__
      blueprint = request.blueprint
      payload = fn entry -> review_payload(entry || struct(schema), blueprint, user) end

      before = payload.(pair.before)
      proposed = payload.(pair.proposed)
      {references, stamp} = References.review([before, proposed], schema)

      sections =
        DraftPreview.comparisons(before, proposed,
          schema: schema,
          blueprint: blueprint,
          references: references,
          review: true
        )

      consumers = if request.lookup, do: Dependencies.list(request.entry)
      page = if request.page in (consumers || []), do: request.page
      target = if page, do: {:consumer, page}, else: target

      visual = visual(pair, target, user, origin)
      consumer = if page && visual, do: {page, visual.fingerprint}

      %{
        visual: visual,
        sections: sections,
        baseline: pair.baseline,
        checks: %{consumer: consumer, references: stamp},
        consumers: consumers,
        page: page
      }
    else
      {:error, reason} -> {:error, reason}
      _ -> :error
    end
  end

  defp review_payload(%schema{} = entry, blueprint, user) do
    payload = Drafts.saved_payload(schema, blueprint, entry, user)

    %{
      payload
      | "main" => Dynamic.include_subforms(payload["main"], entry, Drafts.input_names(blueprint)),
        "transformers" => Dynamic.include_subforms(payload["transformers"], entry, [])
    }
  end

  defp visual(%{before: nil, proposed: nil}, _, _, _), do: nil
  defp visual(_, nil, _, _), do: nil

  defp visual(pair, target, user, origin) do
    case target do
      {:consumer, page} -> Dependencies.compare(pair, page.key, user, origin, page.target)
      _ -> Dynamic.compare(pair, target, user, origin)
    end
  rescue
    _ -> nil
  end

  # The existing submit path collects the editor again. Compare its authored
  # values, then check the saved side under the mutation's row lock.
  def guard(changeset, request, baseline, user, mode) do
    %schema{id: id} = request.entry
    payload = fn entry -> review_payload(entry, request.blueprint, user) end
    submitted = Dynamic.working(changeset, %{})

    cond do
      request.scope != Brando.Impact.Resources.scope() ->
        stale(changeset)

      payload.(request.entry) != payload.(submitted) ->
        stale(changeset)

      not current_consumer?(request, baseline, user) ->
        stale(changeset)

      is_nil(id) ->
        check_current(changeset, request, baseline, user)

      mode == :store ->
        # Revisions checks the saved side under the insert's lock.
        changeset

      true ->
        Ecto.Changeset.prepare_changes(changeset, fn cs ->
          import Ecto.Query, only: [from: 2]
          Brando.Repo.one(from e in schema, where: e.id == ^id, lock: "FOR UPDATE", select: e.id)
          check_current(cs, request, baseline, user)
        end)
    end
  end

  # Re-render only the selected consumer, before taking the write lock.
  # This catches changes to projected query results and shared layout content
  # without running application templates inside a database transaction.
  defp current_consumer?(_, {_, %{consumer: nil}}, _), do: true

  defp current_consumer?(request, {_, %{consumer: {page, fingerprint}}}, user) do
    with {:ok, pair} <- Dynamic.versions(request, "saved", "working", user),
         %{fingerprint: ^fingerprint} <- visual(pair, {:consumer, page}, user, request.origin) do
      true
    else
      _ -> false
    end
  end

  defp check_current(changeset, request, baseline, user) do
    if current?({request, baseline}, user), do: changeset, else: stale(changeset)
  end

  def current?({%{entry: %{id: nil}}, {nil, checks}}, _user), do: References.current?(checks.references)

  def current?({%{entry: %schema{id: id}}, {baseline, checks}}, user) do
    with {:ok, saved} <- Dynamic.load(schema, id, user),
         ^baseline <- Dynamic.fingerprint(saved) do
      References.current?(checks.references)
    else
      _ -> false
    end
  end

  defp stale(cs),
    do:
      Ecto.Changeset.add_error(cs, :base, gettext("The entry changed during review. Review the changes again."),
        validation: :stale_review
      )

  defp pages(assigns) do
    filtered =
      Enum.filter(
        assigns.consumers,
        &String.contains?(String.downcase(URI.decode(&1.path)), String.downcase(assigns.query))
      )

    rows = Enum.take(filtered, assigns.limit)
    rows = if assigns.page && assigns.page not in rows, do: [assigns.page | rows], else: rows
    assigns = assign(assigns, rows: rows, more: length(filtered) > assigns.limit)

    ~H"""
    <div class={["review-pages", length(@consumers) > 40 && "is-searchable"]}>
      <ImpactVisual.path_search
        :if={length(@consumers) > 40}
        id={"#{@id}-search"}
        target={@myself}
        event="filter_consumers"
        query={@query}
      />
      <form id={"#{@id}-consumer"} phx-change="review_consumers" phx-target={@myself}>
        <label for={"#{@id}-page"}>
          {gettext("Pages to check")} <span class="badge badge--count">{length(@consumers)}</span>
        </label>
        <div class="review-path">
          <.icon name="file-text" />
          <select
            id={"#{@id}-page"}
            name="page"
            class="admin-select"
            aria-describedby={"#{@id}-page-hint"}
            title={@page && @page.path}
          >
            <option value="" selected={is_nil(@page)}>{gettext("This entry")}</option>
            <option :for={row <- @rows} value={row.path} selected={@page == row}>{row.path}</option>
          </select>
        </div>
      </form>
      <button :if={@more} type="button" class="btn" phx-click="filter_consumers" phx-target={@myself} phx-value-more="true">{gettext(
        "Show more"
      )}</button>
      <p id={"#{@id}-page-hint"} class={if @show_hint, do: "dim", else: "sr-only"}>
        {gettext("These pages may use this content. Choose a page to check its layout.")}
      </p>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div id={@id} class="impact-review">
      <Content.modal
        id={"#{@id}-dialog"}
        title={gettext("Review changes")}
        wide
        show
        icon="columns-2"
        close={JS.push("close_entry_review", target: @form_cid)}
      >
        <div class="entry-review">
          <form id={"#{@id}-options"} class="review-options" phx-change="compare_entries" phx-target={@myself}>
            <%= for {name, label, selected} <- [{"from", gettext("Before"), @from}, {"to", gettext("After"), @to}] do %>
              <.icon :if={name == "to"} name="arrow-right" />
              <label>
                {label}
                <select name={name} class="admin-select">
                  <option :for={{value, title} <- @versions} value={value} selected={selected == value}>{title}</option>
                </select>
              </label>
            <% end %>
            <label :if={@targets != [] and is_nil(@page)}>
              {gettext("Preview as")}
              <select name="target" class="admin-select">
                <option :for={option <- @targets} value={option.name} selected={@target == option.name}>
                  {option.label || to_string(option.name)}
                </option>
              </select>
            </label>
          </form>
          <p :if={@result == :loading} role="status">{gettext("Preparing the visual comparison…")}</p>
          <p :if={@result == :error} role="alert">{gettext("This version is no longer available. Reopen the comparison.")}</p>
          <p :if={match?({:error, _}, @result)} role="alert">
            {Brando.Revisions.unreadable_message(elem(@result, 1))}
          </p>
          <%= if is_map(@result) do %>
            <div class="review-toolbar">
              <nav :if={@result.visual} class="pill-tabs pill-tabs--small" aria-label={gettext("Comparison view")}>
                <button
                  :for={{key, label} <- [{"visual", gettext("Visual")}, {"content", gettext("Content")}]}
                  type="button"
                  aria-pressed={to_string(@view == key)}
                  phx-target={@myself}
                  phx-click="review_view"
                  phx-value-view={key}
                >{label}</button>
              </nav>
              <p :if={!@result.visual && (@page || @consumers in [nil, []])} class="dim">
                {gettext("No visual preview is available for this comparison.")}
              </p>
              <button
                :if={@request.entry.id && is_nil(@consumers)}
                type="button"
                class="btn"
                phx-click="review_consumers"
                phx-target={@myself}
              >
                <.icon name="files" /> {gettext("Find affected pages")}
              </button>
              <span :if={@consumers == []} class="dim">{gettext("No other previewable pages found.")}</span>
              <.pages
                :if={@consumers && @consumers != []}
                id={@id}
                consumers={@consumers}
                page={@page}
                show_hint={!@result.visual && is_nil(@page)}
                query={@query}
                limit={@limit}
                myself={@myself}
              />
            </div>
            <div :if={@result.visual} hidden={@view != "visual"}>
              <ImpactVisual.viewer
                id={"#{@id}-#{@serial}"}
                visual={@result.visual}
                path="/"
                pages={[]}
                versions={@labels}
                dynamic
              />
            </div>
            <div :if={@view == "content"}>
              <Activity.comparison
                id={"#{@id}-content"}
                comparison={
                  {:ok,
                   %{
                     sections: @result.sections,
                     description: @labels.before <> " → " <> @labels.proposed,
                     empty: gettext("No content changes.")
                   }}
                }
              />
            </div>
          <% end %>
        </div>
        <:footer>
          <button type="button" class="btn" phx-click="close_entry_review" phx-target={@form_cid}>{gettext("Continue editing")}</button>
          <%= if @form_id && @from == "saved" && @to == "working" && is_map(@result) do %>
            <button
              :if={@request.revisioned? && @request.entry.id}
              type="button"
              class="btn"
              data-collect-entry="revision"
              phx-click="accept_review"
              phx-target={@myself}
              phx-value-mode="store_revision"
            >{gettext("Store as revision")}</button>
            <button
              type="button"
              class="btn btn--primary"
              phx-click="accept_review"
              phx-target={@myself}
              phx-value-mode="push_submit"
            >{gettext("Save changes")}</button>
          <% end %>
        </:footer>
      </Content.modal>
    </div>
    """
  end
end

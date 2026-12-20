defmodule BrandoAdmin.Components.EnvironmentReview do
  @moduledoc false
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.{Content, ImpactVisual, TextDiff}
  alias Phoenix.LiveView.JS

  attr :review, :map, required: true

  def dialog(assigns) do
    ~H"""
    <div class="impact-review">
      <Content.modal
        id="environment-review"
        title={gettext("Review changes")}
        wide
        show
        icon="copy"
        close={JS.push("close_environment_review")}
      >
        <div class="entry-review">
          <p :if={@review.state == :loading} role="status">{gettext("Preparing the comparison…")}</p>
          <p :if={@review.state == :stale} role="alert">
            {gettext("An environment or your access changed. Close this review and start again.")}
          </p>
          <p :if={@review.state == :ambiguous} role="alert">
            {gettext("Several published entries share a page address. Resolve the duplicate addresses and review again.")}
          </p>
          <p :if={@review.state == :error} role="alert">{gettext("Could not compare these environments.")}</p>
          <%= if @review.state == :ready do %>
            <h3>{@review.report.before.name} → {@review.report.proposed.name}</h3>
            <p>{scope_notice()}</p>
            <p :if={@review.report.assets_changed} class="badge">{gettext("Different frontend or assets")}</p>
            <.inventory :if={is_nil(@review.path)} review={@review} />
            <div :if={@review.path} class="review-options">
              <button type="button" class="btn" phx-click="review_environment_page">{gettext("All pages")}</button>
              <code>{@review.path}</code>
            </div>
            <p :if={@review.visual == :loading} role="status">{gettext("Preparing the visual comparison…")}</p>
            <p :if={@review.visual == :error} role="alert">{gettext("This page could not be previewed.")}</p>
            <.detail :if={is_map(@review.visual)} review={@review} />
          <% end %>
        </div>
        <:footer>
          <button type="button" class="btn" phx-click="close_environment_review">{gettext("Close")}</button>
          <button
            :if={@review.state == :ready}
            type="button"
            class="btn btn--primary"
            phx-click="set_reviewed_live"
            phx-value-review={@review.token}
            data-confirm-title={
              gettext("Archive the current live environment and promote %{name}?", name: @review.report.proposed.name)
            }
            data-confirm={scope_notice()}
            data-confirm-ok={gettext("Set live")}
          >
            {gettext("Set live")}
          </button>
        </:footer>
      </Content.modal>
    </div>
    """
  end

  defp scope_notice do
    gettext("Setting live promotes the entire environment, including entries outside this review.")
  end

  defp inventory(assigns) do
    %{report: report, query: query, limit: limit} = assigns.review
    filtered = Enum.filter(report.rows, &String.contains?(String.downcase(URI.decode(&1.path)), String.downcase(query)))

    assigns =
      assign(assigns,
        rows: Enum.take(filtered, limit),
        more: length(filtered) > limit,
        counts: Enum.frequencies_by(report.rows, & &1.state)
      )

    ~H"""
    <p>
      {gettext(
        "Published entries with a page address you can read. A shared layout or menu can also change pages whose entries are unchanged."
      )}
    </p>
    <div class="review-options">
      <span :for={key <- [:added, :changed, :removed, :unchanged]} class="badge">{label(key)} · {Map.get(@counts, key, 0)}</span>
      <form id="environment-filter" phx-change="filter_environment_pages" phx-submit="filter_environment_pages">
        <input
          type="search"
          name="query"
          value={@review.query}
          placeholder={gettext("Search paths")}
          aria-label={gettext("Search paths")}
          phx-debounce="200"
        />
      </form>
    </div>
    <div class="impact-list">
      <button
        :for={row <- @rows}
        class="impact-row"
        type="button"
        phx-click="review_environment_page"
        phx-value-path={row.path}
      >
        <.icon name="chevron-right" /><code>{row.path}</code><small>{label(row.state)}</small>
      </button>
      <p :if={@rows == []}>{gettext("No pages found.")}</p>
    </div>
    <button :if={@more} type="button" class="btn" phx-click="filter_environment_pages" phx-value-more="true">{gettext(
      "Show more"
    )}</button>
    """
  end

  defp label(:added), do: gettext("Added")
  defp label(:removed), do: gettext("Removed")
  defp label(:changed), do: gettext("Changed")
  defp label(:unchanged), do: gettext("Unchanged")

  defp detail(assigns) do
    %{visual: visual, report: report} = assigns.review

    assigns =
      assign(assigns,
        labels: %{before: report.before.name, proposed: report.proposed.name},
        diffs: diffs(visual)
      )

    ~H"""
    <ImpactVisual.viewer
      id={"environment-visual-#{@review.serial}"}
      visual={@review.visual}
      path={@review.path}
      pages={[]}
      versions={@labels}
      dynamic
    />
    <details :if={@diffs != []}>
      <summary>{gettext("Content")}</summary>
      <TextDiff.diff :for={{key, label, old, new} <- @diffs} id={"env-#{key}"} label={label} before={old} after={new} />
    </details>
    """
  end

  defp diffs(visual) do
    for {key, label} <- [
          text: gettext("Text"),
          metadata: gettext("Metadata"),
          links: gettext("Links"),
          assets: gettext("Assets")
        ],
        old = get_in(visual, [:before, :layers, key]) || [],
        new = get_in(visual, [:proposed, :layers, key]) || [],
        old != new,
        do: {key, label, Enum.join(old, "\n"), Enum.join(new, "\n")}
  end
end

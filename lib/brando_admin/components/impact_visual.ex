defmodule BrandoAdmin.Components.ImpactVisual do
  @moduledoc false
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Content
  alias Phoenix.LiveView.JS

  @usage_limit 8
  @page_size 20

  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :target, :any, default: nil
  attr :query, :string, required: true

  def path_search(assigns) do
    ~H"""
    <form id={@id} class="review-search" phx-change={@event} phx-submit={@event} phx-target={@target}>
      <.icon name="search" />
      <input
        type="search"
        name="query"
        value={@query}
        placeholder={gettext("Search paths")}
        aria-label={gettext("Search paths")}
        phx-debounce="200"
      />
    </form>
    """
  end

  attr :groups, :list, required: true

  def dependencies(assigns) do
    ~H"""
    <section :if={@groups != []} class="publishing-card impact-shared">
      <div class="publishing-card-head">
        <h2>{gettext("Shared changes")}</h2>
      </div>
      <p class="dim">{gettext("These files changed on more than one page. Select a path to inspect it.")}</p>
      <div class="impact-list">
        <details :for={{file, pages} <- @groups}>
          <summary>
            <.icon name="chevron-right" />
            <code>{file}</code>
            <span class="badge">{ngettext("%{count} page", "%{count} pages", length(pages))}</span>
          </summary>
          <div class="impact-affected">
            <button
              :for={{path, index} <- pages}
              type="button"
              class="btn btn--sm"
              phx-click="review_page"
              phx-value-index={index}
              phx-value-open="true"
            >
              {path}
            </button>
          </div>
        </details>
      </div>
    </section>
    """
  end

  attr :visual, :any, required: true
  attr :id, :string, required: true
  attr :path, :string, required: true
  attr :versions, :map, required: true
  attr :dynamic, :boolean, default: false
  attr :pages, :list, required: true

  def viewer(%{visual: {:loading, _}} = assigns) do
    ~H"""
    <p role="status">{gettext("Preparing the visual comparison…")}</p>
    """
  end

  def viewer(%{visual: :unavailable} = assigns) do
    ~H"""
    <p role="alert">
      {gettext("The visual comparison is unavailable for this page. You can still review the text and files.")}
    </p>
    """
  end

  def viewer(assigns) do
    indexes = page_indexes(assigns.pages)
    proposed = assigns.visual.proposed
    sources = if proposed, do: summarize_usage(proposed.sources, indexes, assigns.path), else: []
    assigns = assign(assigns, indexes: indexes, sources: sources, before: assigns.visual.before, proposed: proposed)

    ~H"""
    <section
      id={@id}
      aria-label={gettext("Visual comparison")}
      class="impact-visual"
      phx-hook="Brando.ImpactVisual"
      phx-update="ignore"
      data-mode={
        cond do
          is_nil(@before) -> "after"
          is_nil(@proposed) -> "before"
          true -> "split"
        end
      }
      data-overflow={gettext("Overflows the viewport")}
      data-clipped={gettext("Clipped text")}
      data-broken={gettext("Image unavailable")}
      data-hidden-label={gettext("No longer visible")}
      data-overlap={gettext("Possible overlap")}
      data-empty={gettext("No new layout issues detected at this width.")}
      data-failed={gettext("Unable to measure this page.")}
      data-changes={gettext("Changes")}
      data-text={gettext("Text")}
      data-layout={gettext("Layout")}
      data-assets={gettext("Assets")}
      data-added={gettext("Added")}
    >
      <div class="visual-controls">
        <nav :if={@before && @proposed} class="pill-tabs pill-tabs--small" aria-label={gettext("Comparison mode")}>
          <button type="button" data-mode="before" aria-pressed="false">{gettext("Before")}</button>
          <button type="button" data-mode="split" aria-pressed="true">{gettext("Split")}</button>
          <button type="button" data-mode="pair" aria-pressed="false">{gettext("Side by side")}</button>
          <button type="button" data-mode="after" aria-pressed="false">{gettext("After")}</button>
        </nav>
        <strong :if={!@before || !@proposed}>{if @before, do: gettext("Removed page"), else: gettext("Added page")}</strong>
        <nav class="pill-tabs pill-tabs--small" aria-label={gettext("Preview size")}>
          <button type="button" data-device="desktop" aria-pressed="true"><.icon name="monitor" />{gettext("Desktop")}</button>
          <button type="button" data-device="tablet" aria-pressed="false"><.icon name="tablet" />{gettext("Tablet")}</button>
          <button type="button" data-device="mobile" aria-pressed="false"><.icon name="smartphone" />{gettext("Mobile")}</button>
        </nav>
      </div>
      <div class="visual-surface">
        <div class="visual-canvas">
          <div class="visual-stage">
            <div class="visual-key" aria-hidden="true">
              <span :if={@before} data-version="before">
                <strong>{gettext("Before")}</strong>
                <span>{@versions.before}</span>
              </span>
              <span :if={@proposed} data-version="after">
                <strong>{gettext("After")}</strong>
                <span>{@versions.proposed}</span>
              </span>
            </div>
            <div :if={@before} class="visual-window" data-side="before">
              <iframe
                title={if @dynamic, do: @versions.before, else: gettext("Before publishing")}
                sandbox="allow-same-origin"
                referrerpolicy="no-referrer"
                srcdoc={@before.html}
              ></iframe>
            </div>
            <div :if={@proposed} class="visual-window" data-side="after">
              <iframe
                title={if @dynamic, do: @versions.proposed, else: gettext("After publishing")}
                sandbox="allow-same-origin"
                referrerpolicy="no-referrer"
                srcdoc={@proposed.html}
              ></iframe>
            </div>
            <div :if={@before && @proposed} class="visual-handle">
              <input type="range" min="0" max="100" value="50" aria-label={gettext("Comparison divider")} />
            </div>
          </div>
        </div>
      </div>
      <div class="visual-tools">
        <span class="visual-size"></span>
        <label><input type="checkbox" checked data-highlights />{gettext("Highlight changes")}</label>
        <div class="visual-steps">
          <button type="button" class="btn btn--sm" disabled data-step="-1">{gettext("Previous change")}</button>
          <span role="status" data-position></span>
          <button type="button" class="btn btn--sm" disabled data-step="1">{gettext("Next change")}</button>
        </div>
      </div>
      <div class="visual-report">
        <h3>{gettext("Layout checks")}</h3>
        <p role="status" data-summary>{gettext("Measuring the layout…")}</p>
        <div class="visual-issues"></div>
        <div :if={@sources != []} class="visual-blocks">
          <h3>{gettext("Blocks on this page")}</h3>
          <div :for={source <- @sources} class="visual-block" data-source={source.uid}>
            <button type="button" class="btn btn--sm" data-locate>{source.label || gettext("Block")}</button>
            <span data-kinds></span>
            <span :if={source.shared} class="badge">{gettext("Shared fragment")}</span>
            <details :if={source.paths != []}>
              <summary>
                {if source.shared, do: gettext("Pages using this fragment"), else: gettext("Pages using this module")} ({source.total})
              </summary>
              <ul>
                <li :for={path <- source.paths}>
                  <button
                    :if={@indexes[path]}
                    type="button"
                    class="btn btn--sm"
                    phx-click="review_page"
                    phx-value-index={@indexes[path]}
                    phx-value-open="true"
                  >{path}</button>
                  <code :if={is_nil(@indexes[path])}>{path}</code>
                </li>
              </ul>
              <button
                :if={source.more?}
                type="button"
                class="btn btn--sm"
                aria-haspopup="dialog"
                aria-controls="impact-usage"
                phx-click={JS.push("review_usage", value: %{uid: source.uid}) |> toggle_drawer("#impact-usage")}
              >
                {ngettext("View all %{count} page", "View all %{count} pages", source.total)}
              </button>
            </details>
            <a :if={source.edit} href={source.edit} class="btn btn--sm" target="_blank" rel="noreferrer">{gettext(
              "Edit block"
            )}</a>
          </div>
        </div>
        <p class="dim">
          {if @dynamic,
            do: gettext("Both previews use current templates. Scripts, embedded pages and external resources are excluded."),
            else:
              gettext("This view uses saved HTML and styles. Scripts, embedded pages and external resources are excluded.")}
        </p>
        <p :if={(@before && @before.limited) || (@proposed && @proposed.limited)} class="dim">
          {gettext("Some media or styles were unavailable or exceeded the size limit. Check the preview before publishing.")}
        </p>
      </div>
    </section>
    """
  end

  # A page may use the same module in many blocks. Show the total once,
  # with a short list of other pages, changed destinations first.
  defp summarize_usage(sources, indexes, current) do
    {rows, _} =
      Enum.map_reduce(sources, MapSet.new(), fn source, seen ->
        if source.dependency in seen do
          {%{source | paths: []}, seen}
        else
          {changed, other} = Enum.split_with(source.paths -- [current], &Map.has_key?(indexes, &1))
          sample = Enum.take(changed ++ other, @usage_limit)

          row =
            Map.merge(source, %{
              paths: sample,
              total: length(source.paths),
              more?: length(changed) + length(other) > @usage_limit
            })

          {row, MapSet.put(seen, source.dependency)}
        end
      end)

    rows
  end

  defp page_indexes(pages), do: pages |> Enum.with_index() |> Map.new(fn {row, index} -> {row.path, index} end)

  # The drawer lives outside the ignored viewer. Every page and search
  # reads the current paths without replacing the two frames.
  def usage(_, %{"close" => true}, _, _, _), do: nil

  def usage(state, params, fetch, pages, selected) do
    with uid when is_binary(uid) <- params["uid"] || (state && state.uid),
         %{} = source <- fetch.(uid) do
      {query, page} = position(state, params)
      term = query |> String.trim() |> display_path() |> String.downcase()
      paths = Enum.filter(source.paths, &String.contains?(String.downcase(display_path(&1)), term))
      indexes = page_indexes(pages)
      {changed, rest} = Enum.split_with(paths, &Map.has_key?(indexes, &1))
      count = length(paths)
      last = max(1, ceil(count / @page_size))

      %{
        uid: uid,
        selected: selected,
        label: source.label,
        shared: source.shared,
        query: query,
        page: min(max(1, page), last),
        last: last,
        count: count,
        results: Enum.map(changed ++ rest, &{&1, indexes[&1]})
      }
    else
      _ -> nil
    end
  end

  defp position(_, %{"uid" => _}), do: {"", 1}
  defp position(_, %{"query" => query}) when is_binary(query), do: {String.slice(query, 0, 200), 1}
  defp position(state, %{"step" => "next"}), do: {state.query, state.page + 1}
  defp position(state, %{"step" => "prev"}), do: {state.query, state.page - 1}
  defp position(state, _), do: {state.query, state.page}

  defp display_path(path) do
    decoded = URI.decode(path)
    if String.valid?(decoded), do: decoded, else: path
  end

  defp current_page(usage), do: Enum.slice(usage.results, (usage.page - 1) * @page_size, @page_size)

  attr :usage, :map, default: nil

  def usage_drawer(assigns) do
    ~H"""
    <Content.drawer
      id="impact-usage"
      class="impact-usage"
      title={if @usage && @usage.shared, do: gettext("Pages using this fragment"), else: gettext("Pages using this module")}
      subtitle={@usage && @usage.label}
      icon="files"
      narrow
      workspace
      close={JS.push("review_usage", value: %{close: true}) |> toggle_drawer("#impact-usage")}
    >
      <:info>
        <form id="impact-usage-search" phx-change="review_usage" phx-submit="review_usage">
          <.icon name="search" />
          <input
            type="search"
            name="query"
            aria-label={gettext("Search paths")}
            placeholder={gettext("Search paths")}
            phx-debounce="150"
            maxlength="200"
            value={@usage && @usage.query}
            autocomplete="off"
          />
        </form>
      </:info>
      <%= if @usage do %>
        <p :if={@usage.count == 0} role="status">{gettext("No matching pages")}</p>
        <ul id={"impact-usage-results-#{@usage.page}"}>
          <li :for={{path, index} <- current_page(@usage)}>
            <code>{display_path(path)}</code>
            <span :if={index == @usage.selected} class="badge">{gettext("Current page")}</span>
            <button
              :if={index && index != @usage.selected}
              type="button"
              class="btn btn--sm"
              phx-click="review_page"
              phx-value-index={index}
              phx-value-open="true"
            >
              {gettext("Review changes")}
            </button>
          </li>
        </ul>
      <% end %>
      <:footer :if={@usage}>
        <span role="status">{ngettext("%{count} page", "%{count} pages", @usage.count)}</span>
        <nav :if={@usage.last > 1} aria-label={gettext("Pages")}>
          <button class="btn btn--sm" type="button" phx-click="review_usage" phx-value-step="prev" disabled={@usage.page == 1}>{gettext(
            "Previous"
          )}</button>
          <span>{gettext("%{page} of %{total}", page: @usage.page, total: @usage.last)}</span>
          <button
            class="btn btn--sm"
            type="button"
            phx-click="review_usage"
            phx-value-step="next"
            disabled={@usage.page == @usage.last}
          >{gettext("Next")}</button>
        </nav>
      </:footer>
    </Content.drawer>
    """
  end
end

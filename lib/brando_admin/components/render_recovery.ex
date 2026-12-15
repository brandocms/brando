defmodule BrandoAdmin.Components.RenderRecovery do
  @moduledoc false
  use Phoenix.Component
  use Gettext, backend: Brando.Gettext

  attr :history, :map, required: true

  def panel(assigns) do
    ~H"""
    <section id="utils-render-recovery" class="utils-maintenance" aria-labelledby="render-recovery-title">
      <div class="utils-section-heading">
        <h2 id="render-recovery-title">{gettext("Render recovery")}</h2>
      </div>
      <div class="utils-maintenance-list">
        <article>
          <div>
            <h3>{gettext("Background renders")}</h3>
            <p :if={@history.rows == []}>{gettext("No rejected renders or previous HTML to show.")}</p>
            <p :if={@history.rows != []}>
              {gettext(
                "Rejected renders keep the current HTML. Fix the cause before retrying. One previous version is kept for each entry that changed."
              )}
            </p>
          </div>
          <button type="button" class="btn" phx-click="render_history" phx-disable-with={gettext("Refreshing…")}>
            {gettext("Refresh list")}
          </button>
        </article>
        <article :for={row <- @history.rows} id={"render-#{row.token}"}>
          <div>
            <h3>{String.replace_prefix(row.schema, "Elixir.", "")} #{row.id}</h3>
            <p :if={row.failure}>{explanation(row.failure)}</p>
            <small>
              {BrandoAdmin.Dates.long(row.updated_at)}
              <span :if={row.failure}> · {row.failure["field"]}</span>
              <span :if={row.failure && row.failure["block_id"]}> · {gettext("Block #%{id}", id: row.failure["block_id"])}</span>
              <span :if={row.failure && row.failure["line"]}> · {gettext("Line %{line}", line: row.failure["line"])}</span>
            </small>
          </div>
          <div class="utils-row-actions">
            <button
              :if={row.failure}
              type="button"
              class="btn"
              phx-click="render_recovery"
              phx-value-action="retry"
              phx-value-token={row.token}
              phx-disable-with={gettext("Queuing…")}
            >{gettext("Retry render")}</button>
            <button
              :if={row.backup}
              type="button"
              class="btn"
              phx-click="render_recovery"
              phx-value-action="restore"
              phx-value-token={row.token}
              data-confirm-title={gettext("Restore previous HTML?")}
              data-confirm={
                gettext(
                  "This immediately changes what visitors see. Saved blocks and publication status stay as they are. The next successful render can replace this HTML."
                )
              }
              data-confirm-ok={gettext("Restore HTML")}
              data-confirm-destructive
              phx-disable-with={gettext("Restoring…")}
            >{gettext("Restore previous HTML")}</button>
          </div>
        </article>
      </div>
      <div :if={@history.page > 0 || @history.more} class="utils-actions">
        <button
          type="button"
          class="btn"
          phx-click="render_history"
          phx-value-direction="previous"
          disabled={@history.page == 0}
        >
          {gettext("Previous")}
        </button>
        <button type="button" class="btn" phx-click="render_history" phx-value-direction="next" disabled={!@history.more}>
          {gettext("Next")}
        </button>
      </div>
    </section>
    """
  end

  defp explanation(%{"kind" => "missing_module", "module_id" => id}),
    do: gettext("Module #%{id} is missing. Restore the module or replace the block.", id: id)

  defp explanation(%{"kind" => "empty"}),
    do:
      gettext(
        "A populated field became empty. Check the template and its data. Save the entry to clear the field intentionally."
      )

  defp explanation(_),
    do: gettext("The block template failed. Check the application log for this entry and correct the template.")
end

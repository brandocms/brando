defmodule BrandoAdmin.Components.Form.LooseRows do
  @moduledoc false
  # What this editor typed in rows that are gone (`UnsavedRows.loose/1`):
  # someone removed the row, or a colleague's unsaved row did not survive.
  # The form cannot save it anywhere, so it is kept here until its author has
  # copied what they need. The element around it is always there: the notice
  # comes while its author types, and one inserted then makes LiveView draw
  # the form after it again.
  use Phoenix.Component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Form.DraftPreview

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :target, :any, required: true

  def notice(assigns) do
    ~H"""
    <div id={@id} role="status">
      <section :if={@rows != []} class="loose-rows" aria-labelledby={"#{@id}-title"} data-testid="loose-rows">
        <h2 id={"#{@id}-title"}>{gettext("The row you typed in is gone")}</h2>
        <p>{gettext("Your text is not part of the entry any more. Copy what you need into another row.")}</p>
        <ul>
          <li :for={row <- @rows} id={"#{@id}-#{row.id}"}>
            <div class="loose-row">
              <h3>{DraftPreview.loose_title(row)}</h3>
              <div class="loose-row-value">
                <p :for={line <- row.value}>
                  <img :if={line[:preview][:thumbnail]} src={line.preview.thumbnail} alt="" loading="lazy" />
                  <span>{line.text}</span>
                </p>
              </div>
            </div>
            <button type="button" class="btn" phx-click="dismiss_loose_row" phx-value-id={row.id} phx-target={@target}>
              {gettext("Discard")}
            </button>
          </li>
        </ul>
      </section>
    </div>
    """
  end
end

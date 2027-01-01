defmodule BrandoAdmin.Components.Form.LooseRows do
  @moduledoc false
  # What this editor typed in rows that are gone (`UnsavedRows.loose/1`):
  # someone removed the row, or a colleague's unsaved row did not survive. And what
  # they typed where a colleague's change stays, when no recovery copy of it can be
  # stored (`Drafts.keep_late/2`): `late`, in lines.
  # The form cannot save it anywhere, so it is kept here until its author has
  # copied what they need. The element around it is always there: the notice
  # comes while its author types, and one inserted then makes LiveView draw
  # the form after it again.
  use Phoenix.Component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Form.DraftPreview

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :late, :list, required: true
  attr :target, :any, required: true

  def notice(assigns) do
    ~H"""
    <div id={@id} class="loose-rows-over" role="status">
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
      <section :if={@late != []} class="loose-rows" aria-labelledby={"#{@id}-late"} data-testid="late-text">
        <h2 id={"#{@id}-late"}>{gettext("A colleague changed this while you were away")}</h2>
        <p>{gettext("Their change is in the entry now. Yours can't be kept here, so copy what you need.")}</p>
        <ul>
          <li :for={[title | lines] <- by_title(@late)}>
            <div class="loose-row">
              <h3>{title.text}</h3>
              <div class="loose-row-value">
                <p :for={line <- lines}><span>{line.text}</span></p>
              </div>
            </div>
          </li>
        </ul>
        <button type="button" class="btn" phx-click="dismiss_late_text" phx-target={@target}>{gettext("Discard")}</button>
      </section>
    </div>
    """
  end

  defp by_title(lines) do
    Enum.chunk_while(
      lines,
      [],
      fn
        %{type: :heading} = line, [_ | _] = before -> {:cont, Enum.reverse(before), [line]}
        line, before -> {:cont, [line | before]}
      end,
      &{:cont, Enum.reverse(&1), []}
    )
  end
end

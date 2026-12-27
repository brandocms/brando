defmodule BrandoAdmin.Components.Form.PreviewChooser do
  @moduledoc """
  Owns only the open menu so toggling it patches the chooser without
  walking the form's block editor. The form owns the preview itself.
  """
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  def mount(socket), do: {:ok, assign(socket, :open?, false)}

  def handle_event("toggle_preview_targets", _, socket) do
    %{blocks_ready?: ready?, active?: active?, open?: open?} = socket.assigns
    {:noreply, assign(socket, :open?, !open? and (ready? or active?))}
  end

  def handle_event("close_preview_targets", _, socket), do: {:noreply, assign(socket, :open?, false)}

  def render(assigns) do
    ~H"""
    <div
      class="preview-chooser form-tool-preview"
      phx-click-away={if @open?, do: "close_preview_targets"}
      phx-target={@myself}
    >
      <button
        id={"#{@id}-preview-trigger"}
        type="button"
        class={["live-preview-toggle preview-chooser-trigger", @active? && "active"]}
        disabled={!@blocks_ready? && !@active?}
        data-toggle-preview={JS.push("open_live_preview", target: @form_cid)}
        phx-click="toggle_preview_targets"
        phx-target={@myself}
        aria-label={gettext("Live preview")}
        aria-expanded={to_string(@open?)}
        aria-controls={"#{@id}-preview-choices"}
        data-tooltip={gettext("Choose preview")}
      >
        <.icon name="eye" class="s" />
        <.icon name="chevron-down" class="preview-chooser-chevron dropdown-chevron" />
      </button>
      <div
        :if={@open?}
        id={"#{@id}-preview-choices"}
        class="preview-choices"
        phx-hook="Brando.PreviewChoices"
        data-dropdown-close={JS.push("close_preview_targets", target: @myself)}
        role="group"
        aria-labelledby={"#{@id}-preview-heading"}
        phx-target={@myself}
        phx-window-keydown={JS.push("close_preview_targets", target: @myself) |> JS.focus(to: "##{@id}-preview-trigger")}
        phx-key="Escape"
      >
        <div id={"#{@id}-preview-heading"} class="preview-choices-heading">{gettext("Preview as")}</div>
        <%!-- Another target renders the blocks: not before they load --%>
        <button
          :for={preview <- @targets}
          type="button"
          class="preview-choice"
          data-collect-entry="preview"
          disabled={!@blocks_ready?}
          phx-click={
            JS.push("select_preview_target", target: @form_cid, value: %{name: preview.name})
            |> JS.focus(to: "##{@id}-preview-trigger")
          }
          aria-pressed={to_string(@active? && preview.name == @selected)}
        >
          <span class="preview-choice-copy">
            <span class="preview-choice-label">{preview.label}</span>
            <span :if={preview.description} class="preview-choice-description">{preview.description}</span>
          </span>
          <.icon name="check" class="preview-choice-check" />
        </button>
        <button
          :if={@active?}
          type="button"
          class="preview-choice-close"
          phx-click={JS.push("open_live_preview", target: @form_cid) |> JS.focus(to: "##{@id}-preview-trigger")}
        >
          <.icon name="x" class="s" />
          {gettext("Close preview")}
        </button>
      </div>
    </div>
    """
  end
end

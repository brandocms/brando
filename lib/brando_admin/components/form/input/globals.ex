defmodule BrandoAdmin.Components.Form.Input.Globals do
  @moduledoc false
  use BrandoAdmin, :live_component
  # use Phoenix.HTML
  use Gettext, backend: Brando.Gettext

  import BrandoAdmin.Components.Form.Input.Blocks.Utils, only: [inputs_for_poly: 2]

  alias BrandoAdmin.Components.Form.Input.RenderVar
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Primitives

  # prop form, :form
  # prop subform, :form
  # prop field, :atom
  # prop label, :string
  # prop placeholder, :string
  # prop instructions, :string
  # prop opts, :list, default: []
  # prop current_user, :map
  # prop uploads, :map

  def mount(socket) do
    {:ok, socket}
  end

  def update(assigns, socket) do
    empty_subform = Enum.empty?(inputs_for_poly(assigns.field.form[assigns.subform.name], []))

    {:ok,
     socket
     |> assign(assigns)
     |> assign(:empty_subform, empty_subform)
     |> assign(:row_keys, SubformHelpers.row_keys(assigns.field.form.source, assigns.subform.name))
     |> assign(:row_names, SubformHelpers.row_names(assigns.field.form.source, assigns.subform.name))}
  end

  def render(assigns) do
    ~H"""
    <fieldset>
      <Primitives.field_base field={@field} label={@label} instructions={@instructions} class="subform">
        <div id={"#{@field.id}-sortable"} phx-hook="Brando.SubFormSortable">
          <%= if Enum.empty?(inputs_for_poly(@field, [])) do %>
            <input type="hidden" name={@field.name} value="" />
            <div class="subform-empty">&rarr; {gettext("No associated entries")}</div>
          <% else %>
            <Primitives.inputs_for_poly :let={var} field={@field}>
              <div
                id={"#{@field.id}-entry-#{Enum.at(@row_names, var.index)}"}
                class="subform-entry flex-row"
                data-id={Enum.at(@row_keys, var.index)}
                data-row-key={Enum.at(@row_keys, var.index)}
                data-row-name={Enum.at(@row_names, var.index)}
              >
                <input
                  :if={SubformHelpers.new_key?(Enum.at(@row_keys, var.index))}
                  type="hidden"
                  name={var[:_key].name}
                  value={Enum.at(@row_keys, var.index)}
                />
                <div class="subform-tools">
                  <button type="button" class="subform-handle">
                    <.icon name="move" />
                  </button>
                  <button
                    phx-click={JS.push("remove_subentry", target: @myself)}
                    phx-value-key={Enum.at(@row_keys, var.index)}
                    type="button"
                    class="subform-delete"
                  >
                    <.icon name="trash" />
                  </button>
                </div>

                <.live_component
                  module={RenderVar}
                  id={"#{@field.id}-render-var-#{Enum.at(@row_names, var.index)}"}
                  var={var}
                  render={:all}
                  form_id={@form_id}
                  edit
                  publish
                />
              </div>
            </Primitives.inputs_for_poly>
          <% end %>
        </div>
        <button
          id={"#{@field.id}-add-entry"}
          type="button"
          class="btn add-entry-button"
          phx-click={JS.push("add_subentry", target: @myself)}
        >
          <.icon name="list-plus" />
          {gettext("Add entry")}
        </button>
      </Primitives.field_base>
    </fieldset>
    """
  end

  def handle_event("add_subentry", _, socket) do
    default = %Brando.Content.Var{
      type: :boolean,
      label: "Label",
      key: "key",
      value: true
    }

    # Appended to the form's latest list, pending input kept, so two quick
    # adds both land (`SubformHelpers.send_op/3`).
    SubformHelpers.append_subentries(socket, default)
  end

  def handle_event("remove_subentry", %{"key" => key}, socket) do
    SubformHelpers.remove_subentry(socket, key)
  end

  def handle_event("force_validate", _, socket) do
    event_id = "#{socket.assigns.field.id}-add-entry"
    {:noreply, push_event(socket, "b:validate:#{event_id}", %{})}
  end

  def handle_event("sequenced_subform", %{"ids" => order_indices}, socket) do
    SubformHelpers.sequenced_subform(socket, order_indices)
  end
end

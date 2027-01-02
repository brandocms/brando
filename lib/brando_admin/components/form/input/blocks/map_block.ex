defmodule BrandoAdmin.Components.Form.Input.Blocks.MapBlock do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.Chain
  alias BrandoAdmin.Components.Form.Input

  # prop base_form, :any
  # prop data_field, :atom
  # prop block, :any
  # prop block_count, :integer
  # prop index, :any
  # prop is_ref?, :boolean, default: false
  # prop belongs_to, :string

  # prop insert_module, :event, required: true
  # prop duplicate_block, :event, required: true

  # data block_data, :any
  # data uid, :string

  def update(assigns, socket) do
    socket
    |> assign(assigns)
    |> assign(:uid, assigns.ref_form[:uid].value)
    |> then(&{:ok, &1})
  end

  def render(assigns) do
    ~H"""
    <div id={"block-#{@uid}-wrapper"} data-block-uid={@uid}>
      <Chain.inputs_for :let={block_data} field={@block[:data]}>
        <Block.block
          id={"block-#{@uid}-base"}
          block={@block}
          is_ref?={true}
          multi={false}
          target={@target}
          ref_form={@ref_form}
          config_open={@config_open}
          carried_config={[block_data[:embed_url], block_data[:source]]}
        >
          <:description>{block_data[:source].value}</:description>
          <:config>
            <Input.input type={:hidden} field={block_data[:embed_url]} />
            <Input.input type={:hidden} field={block_data[:source]} />

            <div id={"block-#{@uid}-mapUrl"} phx-hook="Brando.MapURLParser" phx-update="ignore" data-target={@myself}>
              <small>
                {gettext("To embed a map in your content, please follow these steps:")}<br /><br />
                <strong><%= gettext "Enter the Embed URL" %></strong>: {gettext(
                  "Input the full URL of the map you want to embed. This could be from services like Google Maps or any other map provider that supports embedding."
                )}<br />
                <strong><%= gettext "Get Map Info" %></strong>: {gettext(
                  "Click the 'Get map info' button to fetch the map details and render it within your block."
                )}<br /><br />
                {gettext(
                  "Ensure the URL is correct and fully formatted. This will enable a seamless integration and accurate display of the map in your content."
                )}<br /><br />
              </small>
              <textarea id={"block-#{@uid}-url"} type="text" class="text monospace" rows="3"></textarea>
              <button id={"block-#{@uid}-button"} type="button" class="btn btn--sm">
                {gettext("Get map info")}
              </button>
            </div>
          </:config>
          <div class="map-block">
            <%= if Brando.Villain.Parser.safe_url(block_data[:embed_url].value) do %>
              <%= case block_data[:source].value do %>
                <% :gmaps -> %>
                  <div class="map-content">
                    <iframe
                      src={block_data[:embed_url].value}
                      width="600"
                      height="450"
                      frameborder="0"
                      style="border:0"
                      allowfullscreen
                    ></iframe>
                  </div>
              <% end %>
            <% else %>
              <div class="empty">
                <figure>
                  <.icon name="map-pin" />
                </figure>
                <div class="instructions">
                  <button
                    type="button"
                    class="btn btn--sm"
                    phx-click="open_block_config"
                    phx-value-uid={@uid}
                    phx-target={@target}
                  >
                    {gettext("Configure map block")}
                  </button>
                </div>
              </div>
            <% end %>
          </div>
        </Block.block>
      </Chain.inputs_for>
    </div>
    """
  end

  # The address is what the editor pasted: one with a script or unknown
  # scheme is refused, and the map already there stays
  def handle_event("url", %{"source" => source, "embedUrl" => embed_url}, socket) do
    case Brando.Villain.Parser.safe_url(embed_url) do
      nil ->
        send(self(), {:toast, gettext("This map address can't be embedded.")})
        {:noreply, socket}

      embed_url ->
        ref_data =
          Block.current_block_data_map(socket.assigns.block, nil, %{
            embed_url: embed_url,
            source: String.to_existing_atom(source)
          })

        socket
        |> Block.commit_ref_data(ref_data: ref_data)
        |> then(&{:noreply, &1})
    end
  end
end

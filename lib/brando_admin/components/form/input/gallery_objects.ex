defmodule BrandoAdmin.Components.Form.Input.GalleryObjects do
  @moduledoc """
  The pictures in the form of a gallery itself: the rows of its
  `gallery_objects`, which the form has (`Form.EntryRows`). See
  `Input.Gallery` for a gallery field.
  """
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Assets.MediaField
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.Gallery.Media
  alias BrandoAdmin.Components.Form.Input.Gallery.Thumb
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.VideoPicker
  alias BrandoAdmin.LiveView.Form.ProcessingWatch

  def update(%{event: "upload_complete", asset: asset} = delivery, socket),
    do: {:ok, edit(socket, [{:upload, delivery[:ref], Media.picture(asset, socket.assigns.current_user)}])}

  # An image or a video in the gallery finished processing (`ProcessingWatch`)
  def update(%{event: event} = params, socket) when event in ["image_processed", "video_processed"] do
    send_update(Form, id: form_id(socket), event: "gallery_media_processed", media: params[:image] || params[:video])
    {:ok, socket}
  end

  def update(%{event: "video_created_from_url", video_data: %{id: id}}, socket), do: {:ok, add(socket, :video, id)}

  # A video uploaded in the picker. Added, never toggled: it is new.
  def update(%{event: "select_video", id: id}, socket), do: {:ok, add(socket, :video, id)}

  def update(assigns, socket) do
    gallery = assigns.field.form.source
    config_target = Brando.Assets.ConfigTarget.serialize(Ecto.Changeset.get_field(gallery, :config_target) || "default")
    {video_config, _} = Brando.Uploads.resolve_video_config(config_target)
    placements = Media.placements(gallery)
    socket = assign(socket, assigns)

    {:ok,
     socket
     |> Media.tell_pickers(placements)
     |> assign(:config_target, config_target)
     |> assign(:video_upload_enabled?, Brando.Uploads.video_upload_available?(video_config))
     |> assign(:placements, placements)
     |> ProcessingWatch.watch(__MODULE__, :image, Enum.map(placements, & &1.object.image))
     |> ProcessingWatch.watch(__MODULE__, :video, Enum.map(placements, & &1.object.video))}
  end

  def render(assigns) do
    assigns = assign(assigns, :by_key, Map.new(assigns.placements, &{&1.key, &1}))

    ~H"""
    <fieldset>
      <Primitives.field_base field={@field} label={@label} instructions={@instructions} class="subform">
        <div
          id={"#{@id}-upload"}
          class="gallery-input media-gallery"
          phx-hook="Brando.UploadTrigger"
          data-kind="resource_gallery"
          data-component-id={@id}
          data-asset-type="image"
          data-config-target={@config_target}
          data-video-config-target={@config_target}
          data-folder-browser="true"
          data-click-mode="trigger"
          data-upload-label={@label || gettext("Gallery")}
          data-allowed-types={if @video_upload_enabled?, do: "image,video", else: "image"}
          data-accept={if @video_upload_enabled?, do: "image/*,video/*", else: "image/*"}
        >
          <input type="file" class="file-input" multiple />
          <div id={"#{@id}-progress"} class="media-field-progress" phx-update="ignore" role="status" aria-live="polite"></div>
          <div class="media-field-drop" aria-hidden="true">{gettext("Drop to add to this gallery")}</div>
          <div class="gallery-toolbar">
            <span :if={@placements != []} class="gallery-count">
              {ngettext("1 object", "%{count} objects", length(@placements))}
            </span>
            <div class="actions segmented-buttons">
              <button type="button" class="media-button primary upload-trigger">
                <.icon name="upload" />{gettext("Upload")}
              </button>
              <MediaField.icon_button
                icon="images"
                label={gettext("Select images")}
                phx-click={JS.push("set_target", target: @myself) |> toggle_drawer("#image-picker")}
              />
              <MediaField.icon_button
                icon="film"
                label={gettext("Select videos")}
                phx-click={JS.push("open_video_picker", target: @myself) |> toggle_drawer("#video-picker")}
              />
            </div>
          </div>

          <%= if @placements == [] do %>
            <div class="media-gallery-empty">
              {if @video_upload_enabled?, do: gettext("Drop images or videos to add"), else: gettext("Drop images to add")}
            </div>
          <% else %>
            <div
              id="sortable-gallery-objects-edit"
              phx-hook="Brando.SortableAssocs"
              data-target={@myself}
              data-sortable-id="sortable-gallery-edit"
              data-sortable-handle=".sort-handle"
              data-sortable-selector=".gallery-object"
              data-sortable-push-event="true"
              data-sortable-order-key="key"
              class="gallery-objects gallery-objects--tiles"
            >
              <.inputs_for :let={row} field={@field}>
                <figure
                  :for={%{key: key, name: name, object: object} <- List.wrap(@by_key[SubformHelpers.row_key(row)])}
                  id={"#{@id}-picture-#{name}"}
                  class="gallery-object sort-handle draggable"
                  data-key={key}
                  data-id={Media.media_id(object)}
                >
                  <Thumb.thumb object={object} remove={JS.push("remove_object", target: @myself, value: %{key: key})} />
                </figure>
                <Input.input type={:hidden} field={row[:image_id]} />
                <Input.input type={:hidden} field={row[:video_id]} />
                <input
                  :for={key <- List.wrap(SubformHelpers.new_row_key(row))}
                  type="hidden"
                  name={"#{row.name}[_key]"}
                  value={key}
                />
              </.inputs_for>
            </div>
          <% end %>
        </div>
      </Primitives.field_base>
    </fieldset>
    """
  end

  # The pictures named, in their new order
  def handle_event("reposition", %{"order" => keys}, socket) when is_list(keys),
    do: {:noreply, edit(socket, [{:reorder, keys}])}

  def handle_event("reposition", _, socket), do: {:noreply, socket}
  def handle_event("remove_object", %{"key" => key}, socket), do: {:noreply, edit(socket, [{:remove, key}])}

  def handle_event("set_target", _, socket) do
    send_update(ImagePicker,
      id: "image-picker",
      config_target: socket.assigns.config_target,
      event_target: socket.assigns.myself,
      multi: true,
      selected_images: Media.selected_ids(socket.assigns.placements, :image_id)
    )

    {:noreply, socket}
  end

  def handle_event("select_image", %{"id" => id} = params, socket), do: {:noreply, click(socket, :image, id, params)}

  def handle_event("open_video_picker", _, socket) do
    send_update(VideoPicker,
      id: "video-picker",
      config_target: socket.assigns.config_target,
      event_target: socket.assigns.myself,
      multi: true,
      selected_videos: Media.selected_ids(socket.assigns.placements, :video_id)
    )

    {:noreply, socket}
  end

  def handle_event("select_video", %{"id" => id} = params, socket), do: {:noreply, click(socket, :video, id, params)}
  def handle_event("edit_image", %{"id" => _id}, socket), do: {:noreply, socket}

  defp add(socket, type, id), do: with_row(socket, type, id, &{:insert, &1, :last})
  defp click(socket, type, id, params), do: with_row(socket, type, id, &{:click, &1, params})

  defp with_row(socket, type, id, op) do
    case Media.row(type, id, socket.assigns.current_user) do
      {:ok, row} -> edit(socket, [op.(row)])
      _ -> socket
    end
  end

  # What was done to the pictures, for the form that has them
  # (`Form.EntryRows.edit/3`)
  defp edit(socket, ops) do
    send_update(Form, id: form_id(socket), action: :edit_rows, field: socket.assigns.field.field, ops: ops)
    socket
  end

  defp form_id(%{assigns: %{field: %{form: form}}}), do: "#{form.name |> String.split("[", parts: 2) |> hd()}_form"
end

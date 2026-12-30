defmodule BrandoAdmin.Components.Form.Input.Gallery.Thumb do
  @moduledoc """
  A picture in the gallery's own form (`Input.GalleryObjects`).
  """
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  import Brando.Utils, only: [loaded_assoc?: 2]

  alias Brando.Utils

  attr :object, :any, required: true, doc: "The `Brando.Galleries.GalleryObject`, with its image or video"
  attr :remove, :any, required: true, doc: "A server event that takes the picture out"

  def thumb(assigns) do
    object = assigns.object
    thumb_url = if loaded_assoc?(object, :video), do: Brando.Videos.Helpers.thumbnail_url(object.video)
    assigns = assign(assigns, :thumb_url, thumb_url)

    ~H"""
    <div>
      <%= if @object.image_id && loaded_assoc?(@object, :image) do %>
        <%= if @object.image.status == :processed do %>
          <img
            width="25"
            height="25"
            src={"#{Utils.img_url(@object.image, :thumb, prefix: Utils.media_url())}"}
          />
        <% else %>
          <div class="img-placeholder">
            <svg class="spin" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">
              <path fill="none" d="M0 0h24v24H0z" /><path d="M5.463 4.433A9.961 9.961 0 0 1 12 2c5.523 0 10 4.477 10 10 0 2.136-.67 4.116-1.81 5.74L17 12h3A8 8 0 0 0 6.46 6.228l-.997-1.795zm13.074 15.134A9.961 9.961 0 0 1 12 22C6.477 22 2 17.523 2 12c0-2.136.67-4.116 1.81-5.74L7 12H4a8 8 0 0 0 13.54 5.772l.997 1.795z" />
            </svg>
          </div>
        <% end %>
      <% else %>
        <%= if @thumb_url do %>
          <img width="25" height="25" src={@thumb_url} />
        <% else %>
          <div class="img-placeholder">
            <.icon name="video" />
          </div>
        <% end %>
      <% end %>
      <button type="button" class="delete-object" data-sortable-filter phx-click={@remove}>
        <.icon name="x" />
      </button>
    </div>
    """
  end
end

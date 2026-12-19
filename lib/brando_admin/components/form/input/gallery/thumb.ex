defmodule BrandoAdmin.Components.Form.Input.Gallery.Thumb do
  @moduledoc """
  The gallery editor's thumbnail and the media lookup shared by both gallery editors.
  """
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  import Brando.Utils, only: [loaded_assoc?: 2]

  alias Brando.Utils
  alias Phoenix.LiveView.JS

  attr :media_index, :map, required: true
  attr :gallery_object_field, :any, required: true
  attr :form_name, :string, required: true

  attr :remove, :any,
    default: nil,
    doc: "A server event that removes the object. Without it the button submits the gallery's drop param."

  def thumb(assigns) do
    object = find(assigns.media_index, assigns.gallery_object_field)
    thumb_url = if object && loaded_assoc?(object, :video), do: Brando.Videos.Helpers.thumbnail_url(object.video)
    assigns = assign(assigns, gallery_object: object, thumb_url: thumb_url)

    ~H"""
    <div :if={@gallery_object}>
      <%= if Map.get(@gallery_object, :image_id) && loaded_assoc?(@gallery_object, :image) do %>
        <%= if @gallery_object.image.status == :processed do %>
          <img
            width="25"
            height="25"
            src={"#{Utils.img_url(@gallery_object.image, :thumb, prefix: Utils.media_url())}"}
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
      <button :if={@remove} type="button" class="delete-object" data-sortable-filter phx-click={@remove}>
        <.icon name="x" />
      </button>
      <button
        :if={!@remove}
        type="button"
        class="delete-object"
        name={"#{@form_name}[drop_gallery_object_ids][]"}
        value={@gallery_object_field.index}
        data-sortable-filter
        phx-click={JS.dispatch("change")}
      >
        <.icon name="x" />
      </button>
    </div>
    """
  end

  @doc """
  Index loaded media once per gallery. Keep the first match in list order,
  including when a row carries both ids. The form can carry ids as strings.
  """
  def index(objects) do
    for {object, position} <- Enum.with_index(objects),
        key <- [:image_id, :video_id],
        id = Map.get(object, key),
        id != "",
        reduce: %{} do
      index -> Map.put_new(index, {key, to_string(id)}, {position, object})
    end
  end

  def find(index, field) do
    matches =
      for key <- [:image_id, :video_id],
          match = index[{key, to_string(field[key].value)}],
          do: match

    case Enum.min(matches, fn -> nil end) do
      nil -> nil
      {_position, object} -> object
    end
  end

  def media_id(field) do
    case field[:image_id].value do
      value when value in [nil, ""] -> field[:video_id].value
      value -> value
    end
  end
end

defmodule BrandoAdmin.Components.Form.Input.Gallery.Media do
  @moduledoc """
  The pictures of a gallery, images and videos, as the two gallery inputs draw
  and change them: `Input.Gallery` (a gallery field) and `Input.GalleryObjects`
  (the gallery's own form).
  """
  import Phoenix.LiveView, only: [send_update: 2]

  alias Brando.Galleries.GalleryObject
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.VideoPicker
  alias Ecto.Changeset

  @doc """
  The pictures `gallery`, a changeset of one, shows, in order:

    * `:key`: what an edit names it by;
    * `:name`: the same from the picture is put in until it goes, also through
      its first save, which its element in the page goes by;
    * `:object`: the `Brando.Galleries.GalleryObject`, with its image or video.
  """
  def placements(%Changeset{changes: changes, data: %{id: id, gallery_objects: %Ecto.Association.NotLoaded{}}})
      when not is_nil(id) and not is_map_key(changes, :gallery_objects),
      do: []

  def placements(%Changeset{} = gallery) do
    rows = gallery |> SubformHelpers.current_entries(:gallery_objects) |> List.wrap()

    rows
    |> Enum.map(&Changeset.apply_changes/1)
    |> load_missing()
    |> Enum.zip_with(rows, &%{key: SubformHelpers.row_key(&2), name: SubformHelpers.row_name(&2), object: &1})
  end

  def placements(_), do: []

  # An entry read by a query of the site's own can come without them
  defp load_missing(objects), do: Brando.Repo.preload(objects, [:image, video: :thumbnail])

  @doc "`media`, an image or a video, as a picture of `user`'s."
  def picture(%Brando.Images.Image{id: id} = image, user),
    do: %GalleryObject{image_id: id, image: image, creator_id: user.id}

  def picture(%Brando.Videos.Video{id: id} = video, user),
    do: %GalleryObject{video_id: id, video: video, creator_id: user.id}

  defp fetch(:image, id), do: Brando.Images.get_image(id)
  defp fetch(:video, id), do: Brando.Videos.get_video(%{matches: %{id: id}, preload: [:thumbnail]})

  @doc "The images (`:image_id`) or videos (`:video_id`) in use. One used twice is in it once."
  def selected_ids(placements, field), do: for(%{object: %{^field => id}} <- placements, id, uniq: true, do: id)

  @doc "The image's id, or the video's."
  def media_id(object), do: object.image_id || object.video_id

  @doc """
  Puts in the video `id`, uploaded in the picker. The browser can say more than
  once that it is done: it is in once, and stays out when it was taken out.
  """
  def put_uploaded(socket, id) do
    case fetch(:video, id) do
      {:ok, video} -> edit(socket, [{:upload, "video-#{id}", picture(video, socket.assigns.current_user)}])
      _ -> socket
    end
  end

  @doc "Tells the form that `media`, one of the pictures, has been processed."
  def processed(socket, media) do
    send_update(Form, id: form_id(socket), event: "gallery_media_processed", media: media)
    socket
  end

  @doc "A click on the image or video `id` in the picker, which sent `params`."
  def click(socket, type, id, params) do
    case fetch(type, id) do
      {:ok, media} ->
        row = media |> picture(socket.assigns.current_user) |> SubformHelpers.new_row()
        edit(socket, [{:click, row, params}])

      _ ->
        socket
    end
  end

  @doc """
  What was done to the pictures, for the form that has them
  (`Form.EntryRows.edit/3`). `:owner` is the row the gallery is in, if any, and `typed`
  what the page says of a text that was typed.
  """
  def edit(%{assigns: %{field: %{field: field}} = assigns} = socket, ops, typed \\ nil) do
    gallery = with {fields, key} <- assigns[:owner], do: {fields, key, field}
    send_update(Form, id: form_id(socket), action: :edit_rows, field: gallery || field, ops: ops, typed: typed)
    socket
  end

  @doc """
  The entry's form. A gallery drawn by a component of the site's own can come
  without it: the root of the form's name ("page[items][0]") is the entry's.
  """
  def form_id(%{assigns: %{form_id: form_id}}) when is_binary(form_id), do: form_id
  def form_id(%{assigns: %{parent_form_id: form_id}}) when is_binary(form_id), do: form_id
  def form_id(%{assigns: %{field: %{form: form}}}), do: "#{form.name |> String.split("[", parts: 2) |> hd()}_form"

  @doc """
  A picker opened from this input shows what the gallery holds now, a
  colleague's changes too, not what is saved. `placements` are the new ones.
  """
  def tell_pickers(%{assigns: %{placements: before, myself: myself}} = socket, placements) do
    for {picker, id, selection, field} <- [
          {ImagePicker, "image-picker", :selected_images, :image_id},
          {VideoPicker, "video-picker", :selected_videos, :video_id}
        ],
        selected = selected_ids(placements, field),
        selected != selected_ids(before, field),
        do: send_update(picker, [{:id, id}, {:opened_by, myself}, {selection, selected}])

    socket
  end

  def tell_pickers(socket, _), do: socket
end

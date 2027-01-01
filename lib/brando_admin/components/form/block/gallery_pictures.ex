defmodule BrandoAdmin.Components.Form.Block.GalleryPictures do
  @moduledoc """
  The pictures of a gallery in a block's form, and their captions, as its page posts them.

  A page says which pictures it shows, in which order, and which it takes out. What each
  of them is, and who put it in, is the form's to say. So is which caption is for which
  use of an image that the gallery has more than once: that follows from the order.
  """

  alias Brando.Captions
  alias Brando.Galleries.GalleryObject
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Form.Block.PostedList
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  @captions "gallery_object_overrides"

  @doc """
  `params`, a ref's, and the `target` input its event names, as if the page had seen the
  pictures that `ref`, the one the form has, has now (`PostedList`). A caption goes with its
  picture, and the input of one is `"removed"` when its picture is gone.

  A page has inputs for the caption of every picture, by its name. There is a caption once
  somebody writes something in one of them.
  """
  @spec settle(map(), [String.t()] | nil, struct()) :: {map(), [String.t()] | nil}
  def settle(%{"gallery" => %{} = posted} = params, target, %{gallery: gallery} = ref)
      when is_nil(gallery) or is_list(gallery.gallery_objects) do
    held = if gallery, do: gallery.gallery_objects, else: []
    pictures = held |> Enum.map(&picture_params/1) |> named(held)
    {indexes, shown} = posted |> PostedList.rows("gallery_objects") |> Enum.unzip()
    shown = named(shown, shown)

    order =
      indexes
      |> Enum.zip(names(shown))
      |> PostedList.order({posted, "sort_gallery_object_ids", "drop_gallery_object_ids"}, target, names(pictures))

    pictures_by_name = Map.new(pictures)
    left = for name <- order, do: {name, pictures_by_name[name]}
    objects = for {{_name, picture}, index} <- Enum.with_index(left), into: %{}, do: {to_string(index), picture}
    posted = Map.drop(posted, ~w(sort_gallery_object_ids drop_gallery_object_ids))

    gallery = if gallery, do: Map.put(posted, "gallery_objects", objects)
    params = Map.put(params, "gallery", gallery)

    case params["data"]["data"] do
      %{} = data -> settle_captions(params, target, PostedList.rows(data, @captions), {ref, shown, pictures, left})
      _ -> {params, target}
    end
  end

  # One whose last picture was taken out is none. The page has no input that says so, and the
  # cast would find the saved one.
  def settle(params, target, %{gallery: nil, data: %{} = data}) do
    type = data |> Changeset.change() |> Changeset.get_field(:type)
    {if(type == "gallery", do: Map.put(params, "gallery", nil), else: params), target}
  end

  def settle(params, target, _ref), do: {params, target}

  defp settle_captions(params, target, [], _pictures), do: {params, target}

  # Which is which goes by the picture: what one that isn't stored is called depends on the
  # others.
  defp settle_captions(params, target, posted, {ref, shown, pictures, left}) do
    [drawn, here] = for pictures <- [shown, pictures], do: by_key(pictures)
    posted = for {index, caption} <- posted, do: {index, drawn[key(caption)], caption}
    as_posted = for {_index, name, caption} <- posted, into: %{}, do: {name, caption}

    {stored, made} = captions(ref, pictures)
    written = written(target, posted)
    first = Enum.filter(made, &(here[key(&1)] == written))

    captions =
      for caption <- stored ++ first,
          name = here[key(caption)],
          do: {name, Map.merge(as_posted[name] || caption, GalleryObjectOverride.of(caption))}

    [before, after_it] =
      for pictures <- [pictures, left], do: Enum.map(pictures, fn {name, picture} -> {name, media(picture)} end)

    settled = captions |> Enum.map(&elem(&1, 1)) |> GalleryObjectOverride.follow_objects(before, after_it)
    target = put_target(target, posted, {captions, settled}, names(pictures))
    {put_in(params, ["data", "data", @captions], settled), target}
  end

  # The captions of the form, as params, and the empty ones of the pictures that have none
  defp captions(%{gallery: %{gallery_objects: objects}, data: data}, pictures) do
    %{data: data} = data |> Changeset.change() |> Changeset.apply_changes()
    {stored, made} = GalleryObjectOverride.for_objects(data.gallery_object_overrides, objects, placements(pictures))
    {Enum.map(stored, &Ops.row_params/1), Enum.map(made, &Ops.row_params/1)}
  end

  defp captions(_ref, _pictures), do: {[], []}

  # The picture whose caption the event puts something in
  defp written(["data", "data", @captions, index, field], posted) do
    with {_index, name, caption} <- List.keyfind(posted, index, 0),
         do: if(Captions.present?(caption[field]) and not is_map_key(GalleryObjectOverride.of(caption), field), do: name)
  end

  defp written(_target, _posted), do: nil

  # The names of `pictures`, by what says in a caption which of them it is for
  defp by_key(pictures), do: pictures |> placements() |> Enum.zip(names(pictures)) |> Map.new()

  defp key(caption) do
    with {type, id} <- GalleryObjectOverride.media_key(caption),
         do: {type, id, GalleryObjectOverride.placement(caption)}
  end

  defp placements(pictures),
    do: pictures |> Enum.map(fn {_name, picture} -> media(picture) end) |> GalleryObjectOverride.placements()

  defp media(picture), do: GalleryObjectOverride.object_key(picture)
  defp names(pictures), do: Enum.map(pictures, &elem(&1, 0))

  # The input the event names, by the index its caption has now. There is none when it is
  # empty and its picture has no caption.
  defp put_target(["data", "data", @captions, index | rest], posted, {captions, settled}, pictures) do
    {_index, name, _caption} = List.keyfind(posted, index, 0, {index, nil, nil})
    {_name, caption} = List.keyfind(captions, name, 0, {name, nil})
    now = caption && Enum.find_index(settled, &(&1["uid"] == caption["uid"]))

    if now || caption || name not in pictures,
      do: ["data", "data", @captions, if(now, do: to_string(now), else: "removed") | rest]
  end

  defp put_target(target, _posted, _captions, _pictures), do: target

  # Each picture with its name. One without a name of its own (`GalleryObject.name/1`) goes
  # by its place.
  defp named(pictures, objects) do
    names = Enum.map(objects, &GalleryObject.name/1)
    alike = names -- Enum.uniq(names)

    for {{name, index}, picture} <- names |> Enum.with_index() |> Enum.zip(pictures),
        do: {if(name in [nil | alike], do: "#{index}", else: name), picture}
  end

  defp picture_params(picture) do
    for field <- ~w(id uid gallery_id image_id video_id creator_id config)a,
        into: %{},
        do: {to_string(field), Map.get(picture, field)}
  end
end

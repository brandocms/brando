defmodule BrandoAdmin.Components.Form.Block.GalleryPictures do
  @moduledoc """
  The pictures of a gallery in a block's form, and their captions, as its page posts them.

  A page says which pictures it shows, in which order, and which it takes out. What each
  of them is, and who put it in, is the form's to say. So is which caption is for which
  use of an image that the gallery has more than once: that follows from the order.
  """

  alias Brando.Galleries.GalleryObject
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Form.Block.PostedList
  alias BrandoAdmin.Components.Form.BlockField.Ops

  @captions "gallery_object_overrides"

  @doc """
  `params`, a ref's, and the `target` input its event names, as if the page had seen the
  pictures that `ref`, the one the form has, has now (`PostedList`). A caption goes with its
  picture.
  """
  @spec settle(map(), [String.t()] | nil, struct()) :: {map(), [String.t()] | nil}
  def settle(%{"gallery" => %{} = posted} = params, target, %{gallery: %{gallery_objects: held}} = ref)
      when is_list(held) do
    pictures = held |> names() |> Enum.zip(Enum.map(held, &picture_params/1))
    now = Enum.map(pictures, &elem(&1, 0))
    {indexes, shown} = posted |> PostedList.rows("gallery_objects") |> Enum.unzip()
    shown = Enum.zip(indexes, names(shown))
    order = PostedList.order(shown, posted["sort_gallery_object_ids"], posted["drop_gallery_object_ids"], now)

    pictures = Map.new(pictures)
    objects = for {name, index} <- Enum.with_index(order), into: %{}, do: {to_string(index), pictures[name]}
    posted = Map.drop(posted, ~w(sort_gallery_object_ids drop_gallery_object_ids))
    params = Map.put(params, "gallery", Map.put(posted, "gallery_objects", objects))

    case params["data"]["data"] do
      %{} = data -> settle_captions(params, target, PostedList.rows(data, @captions), {ref, now, order, pictures})
      _ -> {params, target}
    end
  end

  def settle(params, target, _ref), do: {params, target}

  defp settle_captions(params, target, [], _pictures), do: {params, target}

  defp settle_captions(params, target, posted, {ref, now, order, pictures}) do
    media = for {name, picture} <- pictures, into: %{}, do: {name, GalleryObjectOverride.param_media_key(picture)}
    [before, after_it] = for names <- [now, order], do: Enum.map(names, &{&1, media[&1]})
    shown = Map.new(posted, fn {_index, caption} -> {caption["uid"], caption} end)

    captions =
      for caption <- Ops.row_params(ref)["data"]["data"][@captions] || [],
          Enum.any?(media, fn {_name, key} ->
            key && GalleryObjectOverride.for_media?(caption, elem(key, 0), elem(key, 1))
          end),
          # Each as the page has it
          do: if(one = shown[caption["uid"]], do: Map.put(one, "placement", caption["placement"]), else: caption)

    captions = GalleryObjectOverride.follow_objects(captions, before, after_it)
    {put_in(params, ["data", "data", @captions], captions), put_target(target, posted, captions)}
  end

  # The input the event names, by the index its caption has now
  defp put_target(["data", "data", @captions, index | rest], posted, captions) do
    uid = with {_index, caption} <- List.keyfind(posted, index, 0), do: caption["uid"]
    now = Enum.find_index(captions, &(&1["uid"] == uid))
    ["data", "data", @captions, if(now, do: to_string(now), else: "removed") | rest]
  end

  defp put_target(target, _posted, _captions), do: target

  # A picture without a name of its own (`GalleryObject.name/1`) goes by its place
  defp names(pictures) do
    names = Enum.map(pictures, &GalleryObject.name/1)
    alike = names -- Enum.uniq(names)
    for {name, index} <- Enum.with_index(names), do: if(name in [nil | alike], do: "#{index}", else: name)
  end

  defp picture_params(picture) do
    for field <- ~w(id uid gallery_id image_id video_id creator_id config)a,
        into: %{},
        do: {to_string(field), Map.get(picture, field)}
  end
end

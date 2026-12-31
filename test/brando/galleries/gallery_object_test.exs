defmodule Brando.Galleries.GalleryObjectTest do
  use Brando.ConnCase, async: true

  alias Brando.Content.Ref
  alias Brando.Factory
  alias Brando.Galleries.GalleryObject
  alias Brando.Villain.Blocks.GalleryObjectOverride

  test "a picture goes by its uid, or its ID, and has no name before it has either" do
    for {fields, name} <- [
          {[id: 5, uid: "one", image_id: 1], "one"},
          {[id: 5, image_id: 1], "g5"},
          {[image_id: 1], nil}
        ] do
      picture = struct!(GalleryObject, fields)
      assert GalleryObject.name(picture) == name
      assert GalleryObject.name(%{"id" => picture.id, "uid" => picture.uid || ""}) == name
      assert GalleryObject.named(picture).uid == name
    end

    # Its caption has to have one
    assert GalleryObjectOverride.unique_uid(%GalleryObject{image_id: 1}, MapSet.new(["image-1"])) == "image-1-2"
  end

  # A site's own code can give a picture any name, that of one beside it too
  test "of two pictures with one name in a block's gallery, the new one goes by its ID" do
    user = Factory.insert(:random_user)
    images = for _ <- 1..3, do: Factory.insert(:image, creator_id: user.id).id
    [one, two, three] = for image <- images, do: %{"image_id" => image}

    save = fn ref, pictures ->
      gallery = %{"config_target" => "default", "gallery_objects" => pictures}
      gallery = if match?(%{gallery: %{id: _}}, ref), do: Map.put(gallery, "id", ref.gallery.id), else: gallery
      data = %{"type" => "gallery", "data" => %{}}
      params = %{"uid" => "pictures", "name" => "it", "data" => data, "gallery" => gallery}
      ref |> Brando.Content.Block.ref_changeset(params, user) |> Repo.insert_or_update!()
    end

    ref = save.(%Ref{}, [one])
    [%{id: id}] = ref.gallery.gallery_objects
    pictures = [Map.put(two, "uid", "g#{id}"), %{"id" => id}, Map.put(three, "uid", "b"), Map.put(two, "uid", "b")]

    objects = save.(ref, pictures).gallery.gallery_objects
    assert Enum.map(objects, & &1.uid) == [nil, nil, "b", nil]
    assert Enum.at(objects, 1).id == id
    names = Enum.map(objects, &GalleryObject.name/1)
    assert names == Enum.uniq(names)
  end
end

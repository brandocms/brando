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
  describe "of two pictures with one name in a gallery, the new one goes by its ID" do
    setup do
      user = Factory.insert(:random_user)
      {:ok, user: user, pictures: for(_ <- 1..3, do: %{"image_id" => Factory.insert(:image, creator_id: user.id).id})}
    end

    defp save(ref, pictures, user) do
      gallery = %{"config_target" => "default", "gallery_objects" => pictures}
      gallery = if match?(%{gallery: %{id: _}}, ref), do: Map.put(gallery, "id", ref.gallery.id), else: gallery
      data = %{"type" => "gallery", "data" => %{}}
      params = %{"uid" => "pictures", "name" => "it", "data" => data, "gallery" => gallery}
      ref |> Brando.Content.Block.ref_changeset(params, user) |> Repo.insert_or_update!()
    end

    defp named_once?(objects) do
      names = Enum.map(objects, &GalleryObject.name/1)
      names == Enum.uniq(names)
    end

    test "beside a saved one without a name", %{user: user, pictures: [one, two, three]} do
      ref = save(%Ref{}, [one], user)
      [%{id: id}] = ref.gallery.gallery_objects
      pictures = [Map.put(two, "uid", "g#{id}"), %{"id" => id}, Map.put(three, "uid", "b"), Map.put(two, "uid", "b")]

      objects = save(ref, pictures, user).gallery.gallery_objects
      assert Enum.map(objects, & &1.uid) == [nil, nil, "b", nil]
      assert Enum.at(objects, 1).id == id
      assert named_once?(objects)
    end

    # The name it goes by is stored with it once it is saved from the editor
    test "before a saved one with that name", %{user: user, pictures: [one, two, three]} do
      ref = save(%Ref{}, [Map.put(one, "uid", "x"), two], user)
      [%{id: named}, %{id: id}] = ref.gallery.gallery_objects
      ref = save(ref, [%{"id" => named}, %{"id" => id, "uid" => "g#{id}"}], user)
      copies = [Map.put(three, "uid", "g#{id}"), Map.put(one, "uid", "x")]

      objects = save(ref, copies ++ [%{"id" => named}, %{"id" => id}], user).gallery.gallery_objects
      assert Enum.map(objects, & &1.uid) == [nil, nil, "x", "g#{id}"]
      assert named_once?(objects)
    end

    test "in a gallery made by itself", %{user: user, pictures: [one, two, three]} do
      pictures = [Map.put(one, "uid", "x"), Map.put(two, "uid", "x")]
      {:ok, gallery} = Brando.Galleries.create_gallery(%{config_target: "default", gallery_objects: pictures}, user)
      assert Enum.map(gallery.gallery_objects, & &1.uid) == ["x", nil]

      [%{id: named}, %{id: id}] = gallery.gallery_objects
      copies = [Map.put(three, "uid", "g#{id}"), Map.put(three, "uid", "x"), %{"id" => named}, %{"id" => id}]
      {:ok, gallery} = Brando.Galleries.save_gallery(gallery, %{gallery_objects: copies}, user)
      assert Enum.map(gallery.gallery_objects, & &1.uid) == [nil, nil, "x", nil]
      assert named_once?(gallery.gallery_objects)
    end
  end
end

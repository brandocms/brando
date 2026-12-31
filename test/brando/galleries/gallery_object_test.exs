defmodule Brando.Galleries.GalleryObjectTest do
  use ExUnit.Case, async: true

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
end

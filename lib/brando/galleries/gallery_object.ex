defmodule Brando.Galleries.GalleryObject do
  @moduledoc """
  Gallery <-> Image/Video join table
  """
  use Brando.Blueprint,
    application: "Brando",
    domain: "Galleries",
    schema: "GalleryObject",
    singular: "gallery_object",
    plural: "gallery_objects",
    gettext_module: Brando.Gettext

  alias Brando.Galleries.Gallery
  alias Brando.Images.Image
  alias Brando.Videos.Video

  trait :creator
  trait :sequenced
  trait :timestamped

  identifier false
  persist_identifier false

  attributes do
    attribute :config, :map, default: %{}
    # The picture's name in the gallery of a block (`name/1`)
    attribute :uid, :string
  end

  relations do
    relation :gallery, :belongs_to, module: Gallery
    relation :image, :belongs_to, module: Image
    relation :video, :belongs_to, module: Video
  end

  @doc """
  What names a picture in its gallery for as long as it is there: its `uid`, or `g`
  and its ID when it has none. A picture that is not stored yet and was not given a
  uid is named by its image or video, which only holds while the gallery has that
  once. Given as a struct, a map or params; `nil` for one with neither.

  A picture keeps its name when it is stored as another row: in a block that moves
  to another parent, a copy, a translation or a restored revision, and when its image
  is replaced (`named/1`).
  """
  @spec name(struct() | map()) :: String.t() | nil
  def name(object) do
    with nil <- value(object, :uid),
         nil <- prefixed("g", value(object, :id)),
         nil <- prefixed("image-", value(object, :image_id)),
         do: prefixed("video-", value(object, :video_id))
  end

  @doc "`object`, a struct or a map with atom keys, with its `name/1` as its uid."
  @spec named(object) :: object when object: struct() | map()
  def named(object), do: Map.put(object, :uid, name(object))

  defp value(object, key) do
    value = Map.get(object, key) || Map.get(object, to_string(key))
    if value != "", do: value
  end

  defp prefixed(_prefix, nil), do: nil
  defp prefixed(prefix, value), do: "#{prefix}#{value}"
end

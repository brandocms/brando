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
  and its ID when it has none. Given as a struct, a map or params. A picture that is
  not stored yet and was not given a uid has no name: `nil`.

  A picture keeps its name when it is stored as another row: in a block that moves
  to another parent, a copy, a translation or a restored revision, and when its image
  is replaced (`named/1`).
  """
  @spec name(struct() | map()) :: String.t() | nil
  def name(object) do
    with nil <- value(object, :uid), id when id != nil <- value(object, :id), do: "g#{id}"
  end

  @doc "`object`, a struct or a map with atom keys, with its `name/1` as its uid."
  @spec named(object) :: object when object: struct() | map()
  def named(object), do: Map.put(object, :uid, name(object))

  @doc """
  `changeset`, a gallery's, in which a name is of one picture. A new one with the name
  of another, as a site's own code can give it, has none until it is saved, and goes by
  its ID then. The ones that are saved keep theirs, wherever they are in the list.
  """
  @spec own_names(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def own_names(%{changes: %{gallery_objects: objects}} = changeset) do
    saved = for %{data: %{id: id} = object} = row when id != nil <- objects, kept?(row), do: object
    # The first of a name has it, but for one that goes by its ID, which has no other
    taken = saved |> Enum.reverse() |> Enum.sort_by(&(&1.uid == nil)) |> Map.new(&{name(&1), &1.id})
    {objects, _taken} = Enum.map_reduce(objects, taken, &own_name/2)
    put_in(changeset.changes.gallery_objects, objects)
  end

  def own_names(changeset), do: changeset

  defp own_name(%{data: %{id: id}} = object, taken) do
    uid = Ecto.Changeset.get_field(object, :uid)

    cond do
      uid == nil or not kept?(object) -> {object, taken}
      is_map_key(taken, uid) and taken[uid] != id -> {Ecto.Changeset.force_change(object, :uid, nil), taken}
      true -> {object, Map.put(taken, uid, id || :new)}
    end
  end

  defp kept?(row), do: row.action not in [:replace, :delete]

  defp value(object, key) do
    value = Map.get(object, key) || Map.get(object, to_string(key))
    if value != "", do: value
  end
end

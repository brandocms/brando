defmodule Brando.Villain.Blocks.GalleryObjectOverride do
  @moduledoc false
  use Brando.Blueprint,
    application: "Brando",
    domain: "Villain",
    schema: "GalleryObjectOverride",
    singular: "gallery_object_override",
    plural: "gallery_object_overrides",
    gettext_module: Brando.Gettext

  alias Brando.Galleries.GalleryObject

  @primary_key false
  data_layer :embedded
  identifier false
  persist_identifier false

  attributes do
    # Names the override in the edit session (`BlockField.Ops`), so two
    # editors' changes to it meet however the gallery was reordered meanwhile;
    # see `unique_uid/2`. Not a key: the media and `placement` are.
    attribute :uid, :string
    attribute :object_id, :string, required: true
    attribute :object_type, :enum, values: [:image, :video], required: true
    # Which placement of the media the override is for, when the gallery
    # holds it more than once: 0 for the first in gallery order. nil (one
    # placement, and every override stored before placements) applies to
    # each placement without one of its own.
    attribute :placement, :integer
    attribute :title, :string
    attribute :credits, :string
    attribute :alt, :string
    # A video's caption for this placement (rich text). An image's caption is
    # its `title`; a video's `title` stays plain, it names the player.
    attribute :caption, :string
    attribute :use_default_title, :boolean, default: true
    attribute :use_default_credits, :boolean, default: true
    attribute :use_default_alt, :boolean, default: true
    attribute :use_default_caption, :boolean, default: true

    # Video playback config overrides
    attribute :autoplay, :boolean
    attribute :loop, :boolean
    attribute :muted, :boolean
    attribute :controls, :boolean
    attribute :preload, :boolean
    # `Brando.Videos.Playback.qualities/0`; nil = use the video's
    attribute :quality, :enum,
      values: [:auto, :hls, :mp4_270, :mp4_360, :mp4_480, :mp4_540, :mp4_720, :mp4_1080, :mp4_1440, :mp4_2160]

    attribute :use_default_autoplay, :boolean, default: true
    attribute :use_default_loop, :boolean, default: true
    attribute :use_default_muted, :boolean, default: true
    attribute :use_default_controls, :boolean, default: true
    attribute :use_default_preload, :boolean, default: true
  end

  # `object_id` is the id of the image or video, and images and videos are
  # numbered by separate sequences — image 45 and video 45 can sit in the same
  # gallery. An override therefore only identifies its media together with
  # `object_type`. An override stored without a type matches on the id alone.
  #
  # A gallery may hold one image or video more than once. Each placement is its
  # own gallery object with its own override, told apart by `placement`: the
  # placement's position among that media's placements in gallery order. The
  # media key and the order carry over to copies of the gallery, which a gallery
  # object's id does not. An override without a placement applies to every
  # placement of its media that has none of its own: that is how galleries
  # stored before placements existed keep their captions.

  @text_fields ~w(title credits alt caption)
  @playback_fields ~w(autoplay loop muted controls preload)

  # Posted by the override form's Default / On / Off playback controls. A
  # form rendered before them had an on/off switch for each, which posted an
  # untouched one as Off; replayed by form recovery after an upgrade, those
  # values are not choices.
  @playback_marker "playback_flags"

  @doc """
  Casts an override from editor params.

  The editor submits the texts and the playback settings, not the flags. An
  empty text inherits the media's own, and so does a playback setting left at
  Default (blank). Each `use_default_*` flag is derived from its value when the
  params carry the value but not the flag, so the flag the renderer reads
  always agrees with what the editor shows. Params that set a flag explicitly
  keep it.

  Playback values without their flags count only from the form's Default /
  On / Off controls, which post `"playback_flags"` with them; without it
  they are left out and the setting follows the video.
  """
  def cast_override(override, params) do
    params = drop_unmarked_playback(params)

    override
    |> changeset(params)
    |> derive_use_default(params)
  end

  defp drop_unmarked_playback(params) when is_map(params) do
    if Map.has_key?(params, @playback_marker) do
      params
    else
      @playback_fields
      |> Enum.reject(&param?(params, "use_default_" <> &1))
      |> Enum.reduce(params, &Map.drop(&2, [&1, String.to_existing_atom(&1)]))
    end
  end

  defp drop_unmarked_playback(params), do: params

  defp derive_use_default(changeset, params) when is_map(params) do
    changeset =
      derive_flags(changeset, params, @text_fields, fn field ->
        not Brando.Captions.present?(param(params, field))
      end)

    derive_flags(changeset, params, @playback_fields, fn field ->
      is_nil(Ecto.Changeset.get_field(changeset, String.to_existing_atom(field)))
    end)
  end

  defp derive_use_default(changeset, _params), do: changeset

  defp derive_flags(changeset, params, fields, use_default?) do
    Enum.reduce(fields, changeset, fn field, acc ->
      flag = "use_default_" <> field

      if param?(params, field) and not param?(params, flag) do
        Ecto.Changeset.put_change(acc, String.to_existing_atom(flag), use_default?.(field))
      else
        acc
      end
    end)
  end

  defp param?(params, key), do: Map.has_key?(params, key) or Map.has_key?(params, String.to_existing_atom(key))
  defp param(params, key), do: Map.get(params, key, Map.get(params, String.to_existing_atom(key)))

  @doc """
  Returns `{object_type, object_id}` for an override given as a struct, a plain
  map (atom or string keys) or a changeset. `object_type` is `nil` when the
  override has none.
  """
  def media_key(%Ecto.Changeset{} = override) do
    media_key(%{
      object_id: Ecto.Changeset.get_field(override, :object_id),
      object_type: Ecto.Changeset.get_field(override, :object_type)
    })
  end

  def media_key(%{object_id: id} = override) when not is_nil(id) and id != "",
    do: {media_type(Map.get(override, :object_type)), to_string(id)}

  def media_key(%{"object_id" => id} = override) when not is_nil(id) and id != "",
    do: {media_type(Map.get(override, "object_type")), to_string(id)}

  def media_key(_), do: nil

  @doc """
  Whether `override` applies to the `type` media (`:image` or `:video`) with `id`.
  """
  def for_media?(override, type, id) do
    case media_key(override) do
      {nil, override_id} -> override_id == to_string(id)
      {override_type, override_id} -> override_type == type && override_id == to_string(id)
      nil -> false
    end
  end

  @doc """
  The `uid` for a new override of the gallery's `object`: the picture's name
  (`GalleryObject.name/1`), so that two editors opening a gallery stored without
  uids name its overrides alike. One of a picture without a name goes by the image or
  video. It is made unique among `taken`, a set of uids, by a numbered suffix.

  The uid stays with its override when the object moves, is copied or has its
  media replaced. It only has to be unique within the gallery's overrides.
  """
  def unique_uid(object, taken) do
    case GalleryObject.name(object) || media_name(object) do
      nil ->
        nil

      base ->
        [base]
        |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{base}-#{&1}"))
        |> Enum.find(&(not MapSet.member?(taken, &1)))
    end
  end

  defp media_name(object) do
    Enum.find_value([image: :image_id, video: :video_id], fn {type, key} ->
      id = Map.get(object, key) || Map.get(object, to_string(key))
      if id not in [nil, ""], do: "#{type}-#{id}"
    end)
  end

  @doc """
  Returns the override's `uid`, given as a struct, a plain map or a changeset.
  """
  def uid(%Ecto.Changeset{} = override), do: Ecto.Changeset.get_field(override, :uid)
  def uid(%{uid: uid}), do: uid
  def uid(%{"uid" => uid}), do: uid
  def uid(_), do: nil

  @doc "What an override, given as params, says of which picture it is for."
  def of(override), do: Map.take(override, ~w(uid object_id object_type placement))

  @doc """
  One override for each of the gallery's `objects`, under the object's key in `placements`
  (`placements/1`): those out of the `stored` ones, and the empty ones of the other
  objects. The gallery's form has inputs for both, and one is stored once somebody writes
  something in it.

  A media the gallery holds more than once gets an override for each of its
  placements; one stored for every placement (as before placements existed)
  is copied into each, so each placement keeps its caption and can change it
  alone. Saving the block stores them that way.

  Each override has a `uid` of its own, which names it in the edit session:
  one stored without (or a copy of one shared by the placements) gets its
  picture's name (`GalleryObject.name/1`).
  """
  @spec for_objects([map()] | nil, [map()], [tuple() | nil]) :: {[map()], [map()]}
  def for_objects(stored, objects, placements) do
    stored = stored || []
    existing_overrides = index(stored)
    # As with a first-match search, identical stored overrides take the first position.
    positions = stored |> Enum.with_index() |> Enum.reverse() |> Map.new()
    placed = objects |> Enum.zip(placements) |> Enum.with_index()

    # The object each uid names, when one object gives it (`settle/1` moves
    # an override to the placement of the object its uid names)
    object_uids =
      placed
      |> Enum.map(fn {{obj, _key}, index} -> {GalleryObject.name(obj), index} end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    found =
      for {{obj, {object_type, object_id_str, placement}}, index} <- placed do
        found = lookup(existing_overrides, object_type, object_id_str, placement)
        {obj, index, found, placed_override(found, object_type, object_id_str, placement)}
      end

    # Uids kept: the override's own, unless an earlier object kept it or it
    # names another object
    {kept, _claimed} =
      Enum.map_reduce(found, MapSet.new(), fn {_obj, index, _found, override}, claimed ->
        uid = uid(override)

        if uid in [nil, ""] or MapSet.member?(claimed, uid) or Map.get(object_uids, uid, [index]) != [index],
          do: {nil, claimed},
          else: {uid, MapSet.put(claimed, uid)}
      end)

    # Only the kept uids are taken: an override no object kept is dropped
    taken = kept |> Enum.reject(&is_nil/1) |> MapSet.new()

    found
    |> Enum.zip(kept)
    |> Enum.map_reduce(taken, fn {{obj, _index, found, override}, uid}, taken ->
      uid = uid || unique_uid(obj, taken)
      {{put_uid(override, uid), Map.get(positions, found)}, MapSet.put(taken, uid)}
    end)
    |> elem(0)
    |> in_stored_order()
  end

  # The stored ones in the block's order (each where the one it was made from
  # is), and the new ones. A reorder renumbers placements and leaves the list as
  # it is; sent in the objects' order, the list would look reordered to the
  # edit session (`Ops.field_op/5`), which then sends whole overrides instead
  # of the fields that changed.
  defp in_stored_order(overrides) do
    {stored, made} = Enum.split_with(overrides, &elem(&1, 1))
    stored = Enum.sort_by(stored, &elem(&1, 1))
    {Enum.map(stored, &elem(&1, 0)), Enum.map(made, &elem(&1, 0))}
  end

  defp put_uid(%Ecto.Changeset{} = override, uid), do: Ecto.Changeset.put_change(override, :uid, uid)
  defp put_uid(override, uid), do: Map.put(override, :uid, uid)

  # An override stored without a type takes the type of the media it is found
  # for, so image N and video N never end up sharing one override entry.
  defp placed_override(nil, object_type, object_id_str, placement),
    do: struct(__MODULE__, object_id: object_id_str, object_type: object_type, placement: placement)

  defp placed_override(%Ecto.Changeset{} = override, object_type, _object_id_str, placement) do
    override
    |> Ecto.Changeset.put_change(:object_type, object_type)
    |> Ecto.Changeset.put_change(:placement, placement)
  end

  defp placed_override(override, object_type, _object_id_str, placement),
    do: Map.merge(override, %{object_type: object_type, placement: placement})

  @doc """
  The params of a gallery ref, with a uid for each of its overrides. One that was
  stored before they had any has its picture's name, as the gallery's
  form gives it, and one stored for every placement of a media is there for each.
  """
  @spec name_overrides(map()) :: map()
  def name_overrides(%{"data" => %{"data" => %{"gallery_object_overrides" => [_ | _] = overrides}}} = ref) do
    if Enum.all?(overrides, &named?/1),
      do: ref,
      else: put_in(ref, ["data", "data", "gallery_object_overrides"], named(overrides, gallery_objects(ref)))
  end

  def name_overrides(ref), do: ref

  defp named?(override), do: uid(override) not in [nil, ""]

  defp gallery_objects(%{"gallery" => %{"gallery_objects" => objects}}) when is_list(objects), do: objects
  defp gallery_objects(_ref), do: []

  defp named(overrides, objects) do
    placed = objects |> Enum.zip(objects |> Enum.map(&param_media_key/1) |> placements())
    taken = overrides |> Enum.filter(&named?/1) |> MapSet.new(&uid/1)

    {overrides, _taken} =
      Enum.flat_map_reduce(overrides, taken, fn override, taken ->
        if named?(override),
          do: {[override], taken},
          else: override |> placed_at(placed) |> Enum.map_reduce(taken, &put_object_uid/2)
      end)

    overrides
  end

  # The override at each object it is for, or for its media when that isn't there.
  # A media held once has the one for its first placement (`lookup/4`).
  defp placed_at(override, placed) do
    objects =
      for {object, {type, id, placement}} <- placed,
          for_media?(override, type, id) and placement(override) in [nil, placement || 0],
          do: {override |> of_type(type) |> Map.put("placement", placement), object}

    case objects do
      [] -> [{of_type(override, :image), override |> media_key() |> media_object()}]
      [{placed, object}] -> [{%{placed | "placement" => override["placement"]}, object}]
      _ -> objects
    end
  end

  # One from before a gallery had videos doesn't say what it is for. With a uid it
  # must: only the fields of one that somebody has removed lack it (`partial?/1`).
  defp of_type(override, type),
    do: if(override["object_type"] in [nil, ""], do: Map.put(override, "object_type", type), else: override)

  defp media_object({:video, id}), do: %{"video_id" => id}
  defp media_object({_type, id}), do: %{"image_id" => id}
  defp media_object(nil), do: %{}

  defp put_object_uid({override, object}, taken) do
    uid = unique_uid(object, taken)
    {Map.put(override, "uid", uid), MapSet.put(taken, uid)}
  end

  @doc """
  Returns the override's `placement`, given as a struct, a plain map (atom or
  string keys) or a changeset: an integer, or `nil` when it has none.
  """
  def placement(%Ecto.Changeset{} = override), do: override |> Ecto.Changeset.get_field(:placement) |> to_placement()
  def placement(%{placement: placement}), do: to_placement(placement)
  def placement(%{"placement" => placement}), do: to_placement(placement)
  def placement(_), do: nil

  @doc """
  Casts a placement from params or stored data: a non-negative integer, or `nil`.
  """
  def to_placement(placement) when is_integer(placement) and placement >= 0, do: placement

  def to_placement(placement) when is_binary(placement) do
    case Integer.parse(placement) do
      {number, ""} when number >= 0 -> number
      _ -> nil
    end
  end

  def to_placement(_), do: nil

  @doc """
  Whether `override` is the one stored for the `type` media with `id` at
  `placement` (`nil` for an override that applies to every placement).
  """
  def for_placement?(override, type, id, placement),
    do: for_media?(override, type, id) && placement(override) == placement

  @doc """
  Numbers the placements of a gallery's media. Takes the gallery's objects in
  order as `{type, id}` (or `nil` for an object without media) and returns
  `{type, id, placement}` for each, where `placement` is the object's position
  among the placements of its media, or `nil` when the gallery holds that media
  once. Overrides are stored under the same key.
  """
  def placements(media_keys) do
    media_keys = Enum.map(media_keys, &normalize_media_key/1)
    counts = media_keys |> Enum.reject(&is_nil/1) |> Enum.frequencies()

    {keys, _seen} =
      Enum.map_reduce(media_keys, %{}, fn
        nil, seen ->
          {nil, seen}

        {type, id} = key, seen ->
          position = Map.get(seen, key, 0)
          placement = if counts[key] > 1, do: position
          {{type, id, placement}, Map.put(seen, key, position + 1)}
      end)

    keys
  end

  defp normalize_media_key({type, id}) when not is_nil(id) and id != "", do: {type, to_string(id)}
  defp normalize_media_key(_), do: nil

  @doc """
  Indexes overrides by media and placement for `lookup/4`. A later override
  for the same media and placement replaces an earlier one.
  """
  def index(overrides) do
    Enum.reduce(overrides || [], %{}, fn override, acc ->
      case media_key(override) do
        nil -> acc
        {type, id} -> Map.put(acc, {type, id, placement(override)}, override)
      end
    end)
  end

  @doc """
  Finds the override for the `type` media with `id` at `placement` in an
  `index/1` map: the placement's own, else the one for every placement of the
  media. A typed override is preferred over one stored without a type. A
  media held once (`placement` nil) also takes an override stored for its
  first placement.
  """
  def lookup(index, type, id, placement \\ nil) do
    id = to_string(id)
    placements = if is_nil(placement), do: [nil, 0], else: [placement, nil]

    Enum.find_value(placements, fn placement ->
      Map.get(index, {type, id, placement}) || Map.get(index, {nil, id, placement})
    end)
  end

  @doc """
  Moves overrides with their gallery objects in a gallery ref's form params.

  The gallery block's form names gallery objects and overrides by their index
  in the form as it was rendered, and orders the objects by the gallery's
  `sort_gallery_object_ids` and `drop_gallery_object_ids` params. An override
  names a placement by its position among its media's placements, so when the
  order changes the repeats' positions, each override takes its object's new
  placement, and a media left in the gallery once gets an override without a
  placement. A removed object's override goes with it.
  """
  def follow_order(
        %{
          "gallery" => %{"gallery_objects" => %{} = objects} = gallery,
          "data" => %{"data" => %{"gallery_object_overrides" => overrides}}
        } = params
      )
      when is_map(overrides) or is_list(overrides) do
    case form_indexes(objects) do
      {:ok, indexes} ->
        order = form_order(indexes, gallery["sort_gallery_object_ids"], gallery["drop_gallery_object_ids"])
        before = Enum.map(indexes, &{&1, param_media_key(objects[&1])})
        after_order = Enum.map(order, &{&1 || make_ref(), &1 && param_media_key(objects[&1])})
        put_in(params, ["data", "data", "gallery_object_overrides"], follow_objects(overrides, before, after_order))

      :error ->
        params
    end
  end

  def follow_order(params), do: params

  @doc """
  Settles a gallery ref's overrides in its params before they are saved.

  Two editors' changes to one gallery meet in the edit session, which merges
  each override's fields by its `uid`. A change to an override another editor
  removed meanwhile arrives without the rest of it: an override without media
  is dropped. And when one editor reorders a repeated image's copies while
  another removes one, an override can be left with a placement its copy no
  longer has. An override whose uid names one of the gallery's objects
  (`GalleryObject.name/1`) takes that object's placement. The others close the gap the removed copy
  left, when there is one for each copy still there.
  """
  def settle(%{"data" => %{"data" => %{"gallery_object_overrides" => overrides}}} = params)
      when is_map(overrides) or is_list(overrides) do
    overrides = reject_overrides(overrides, &partial?/1)

    overrides =
      case final_objects(params["gallery"]) do
        {:ok, objects} -> overrides |> place_by_uid(objects) |> close_gaps(objects)
        :error -> overrides
      end

    put_in(params, ["data", "data", "gallery_object_overrides"], overrides)
  end

  def settle(params), do: params

  # No media, or a uid (given by the editor, which also gives the type)
  # without a type: the fields one editor changed, merged after another
  # removed the override. An override stored without a type and a uid is
  # from before types, and keeps matching its media by id.
  defp partial?(override) do
    case media_key(override) do
      nil -> true
      {nil, _id} -> uid(override) not in [nil, ""]
      _key -> false
    end
  end

  defp reject_overrides(overrides, fun) when is_list(overrides), do: Enum.reject(overrides, fun)

  defp reject_overrides(overrides, fun),
    do: overrides |> Enum.reject(fn {_index, override} -> fun.(override) end) |> Map.new()

  defp final_objects(%{"gallery_objects" => objects}) when is_list(objects), do: {:ok, objects}

  defp final_objects(%{"gallery_objects" => %{} = objects} = gallery) do
    with {:ok, indexes} <- form_indexes(objects) do
      order = form_order(indexes, gallery["sort_gallery_object_ids"], gallery["drop_gallery_object_ids"])
      {:ok, Enum.map(order, &(&1 && objects[&1]))}
    end
  end

  defp final_objects(_gallery), do: :error

  defp place_by_uid(overrides, objects) do
    keys = objects |> Enum.map(&param_media_key/1) |> placements()

    # A uid two objects give names neither
    by_uid =
      objects
      |> Enum.zip(keys)
      |> Enum.flat_map(fn
        {object, {_type, _id, _placement} = key} -> object |> GalleryObject.name() |> List.wrap() |> Enum.map(&{&1, key})
        _ -> []
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.flat_map(fn
        {uid, [key]} -> [{uid, key}]
        _ -> []
      end)
      |> Map.new()

    place = fn override ->
      with uid when is_binary(uid) <- uid(override),
           {type, id, placement} <- Map.get(by_uid, uid),
           true <- for_media?(override, type, id) do
        put_param(override, "placement", placement)
      else
        _ -> override
      end
    end

    if is_list(overrides),
      do: Enum.map(overrides, place),
      else: Map.new(overrides, fn {index, override} -> {index, place.(override)} end)
  end

  defp close_gaps(overrides, objects) do
    copies = objects |> Enum.map(&param_media_key/1) |> Enum.frequencies()
    rows = if is_list(overrides), do: overrides, else: Map.values(overrides)

    moves =
      for {{type, id} = key, held} <- Enum.group_by(rows, &media_key/1, &placement/1),
          count = length(held),
          count == copies[key] and Enum.all?(held) and Enum.max(held) >= count,
          {old, new} <- held |> Enum.sort() |> Enum.with_index(),
          into: %{},
          do: {{type, id, old}, if(count > 1, do: new)}

    if moves == %{}, do: overrides, else: move_overrides(overrides, moves)
  end

  @doc """
  Moves overrides with a gallery object whose media is replaced by another
  (an image editor's new copy). `media_keys` lists the gallery's objects in
  order as `{type, id}` before the replacement, and `index` is the replaced
  object's position. Its override (its placement's own, or a copy of the one
  for every placement) takes `new_key`'s media and the placement the object
  has after; the media's other placements are renumbered and keep theirs.
  `overrides` are structs or atom-keyed maps, as a block's applied data holds
  them.
  """
  def replace_media(overrides, media_keys, index, new_key) do
    case media_keys |> placements() |> Enum.at(index) do
      {_type, _id, _placement} = old -> replace_placement(overrides || [], media_keys, index, old, new_key)
      nil -> overrides || []
    end
  end

  defp replace_placement(overrides, media_keys, index, {type, id, placement} = old, {new_type, new_id} = new_key) do
    identities = media_keys |> Enum.with_index() |> Enum.map(fn {key, i} -> {i, key} end)
    after_objects = List.replace_at(identities, index, {make_ref(), new_key})
    {_type, _id, new_placement} = after_objects |> Enum.map(&elem(&1, 1)) |> placements() |> Enum.at(index)
    moves = identities |> placement_moves(after_objects) |> Map.delete(old)
    retarget = &put_media(&1, new_type, to_string(new_id), new_placement)
    own? = own_override?(type, id, placement)

    moved =
      Enum.flat_map(overrides, fn override ->
        if own?.(override), do: [retarget.(override)], else: move_override(override, moves)
      end)

    # The override for every placement stays with the others; the object
    # takes a copy of it
    case placement && !Enum.any?(overrides, own?) && lookup(index(overrides), type, id, placement) do
      shared when shared not in [nil, false] -> moved ++ [retarget.(shared)]
      _ -> moved
    end
  end

  # A media held once: each override for it is the object's
  defp own_override?(type, id, nil), do: &for_media?(&1, type, id)
  defp own_override?(type, id, placement), do: &for_placement?(&1, type, id, placement)

  defp put_media(%{} = override, type, id, placement),
    do: Map.merge(override, %{object_id: id, object_type: type, placement: placement})

  @doc """
  Moves overrides from one order of a gallery's objects to another, as
  `follow_order/1` does for form params. `before` and `after_objects` list
  the objects as `{identity, {type, id}}`, where `identity` names the same
  object in both (an object only in `after_objects` needs one of its own).
  """
  def follow_objects(overrides, before, after_objects) do
    moves = placement_moves(before, after_objects)
    if moves == %{}, do: overrides, else: move_overrides(overrides || [], moves)
  end

  defp form_indexes(objects) do
    indexes = Enum.map(Map.keys(objects), &form_index/1)
    if Enum.all?(indexes), do: {:ok, indexes |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))}, else: :error
  end

  defp form_index(key) when is_binary(key) do
    case Integer.parse(key) do
      {number, ""} -> {number, key}
      _ -> nil
    end
  end

  defp form_index(_key), do: nil

  # The order `Ecto.Changeset.cast_assoc/3` gives the objects: those the sort
  # param names first, then the rest by index, without the dropped ones. An
  # index the sort param names without a row becomes a new, empty object.
  defp form_order(indexes, sort, drop) do
    drop = if is_list(drop), do: Enum.map(drop, &to_string/1), else: []
    sort = if is_list(sort), do: Enum.map(sort, &to_string/1), else: []

    {sorted, pending} =
      Enum.map_reduce(sort -- drop, indexes, fn index, pending ->
        if index in pending, do: {index, List.delete(pending, index)}, else: {nil, pending}
      end)

    sorted ++ Enum.reject(pending, &(&1 in drop))
  end

  # `{type, id, old_placement}` => the placement in the new order, or `:removed`. A media
  # held once has the override for every placement, or for its first.
  defp placement_moves(before, after_objects) do
    after_keys = Enum.map(after_objects, &elem(&1, 1))
    new = after_objects |> Enum.map(&elem(&1, 0)) |> Enum.zip(placements(after_keys)) |> Map.new()
    held = MapSet.new(after_keys, &normalize_media_key/1)

    for {{identity, _key}, {type, id, placement}} <- Enum.zip(before, placements(Enum.map(before, &elem(&1, 1)))),
        move <- placement_move({type, id, placement}, new[identity], {type, id} in held),
        into: %{},
        do: move
  end

  defp placement_move({type, id, nil}, nil, false), do: [{{type, id, nil}, :removed}, {{type, id, 0}, :removed}]
  defp placement_move({_type, _id, nil}, _new, _held?), do: []
  defp placement_move(old, nil, _held?), do: [{old, :removed}]
  defp placement_move(old, {_type, _id, placement}, _held?), do: [{old, placement}]

  defp move_overrides(overrides, moves) when is_list(overrides),
    do: Enum.flat_map(overrides, &move_override(&1, moves))

  defp move_overrides(overrides, moves) do
    Enum.reduce(overrides, %{}, fn {index, override}, acc ->
      case move_override(override, moves) do
        [moved] -> Map.put(acc, index, moved)
        [] -> acc
      end
    end)
  end

  defp move_override(%{} = override, moves) do
    key =
      case media_key(override) do
        {type, id} when not is_nil(type) -> {type, id, placement(override)}
        _ -> nil
      end

    case Map.fetch(moves, key) do
      {:ok, :removed} -> []
      {:ok, placement} -> [put_param(override, "placement", placement && to_string(placement))]
      :error -> [override]
    end
  end

  defp move_override(override, _moves), do: [override]

  defp put_param(%{placement: _} = override, _key, value), do: %{override | placement: to_placement(value)}
  defp put_param(override, key, value), do: Map.put(override, key, value)

  @doc "What a gallery object is of, `{type, id}`, given as params; nil without media."
  def param_media_key(%{} = object) do
    cond do
      present_id?(object["image_id"]) -> {:image, to_string(object["image_id"])}
      present_id?(object["video_id"]) -> {:video, to_string(object["video_id"])}
      true -> nil
    end
  end

  def param_media_key(_object), do: nil

  defp present_id?(id), do: not is_nil(id) and id != ""

  defp media_type(type) when type in [:image, :video], do: type
  defp media_type("image"), do: :image
  defp media_type("video"), do: :video
  defp media_type(_), do: nil
end

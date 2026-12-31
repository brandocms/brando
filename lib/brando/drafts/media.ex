defmodule Brando.Drafts.Media do
  @moduledoc """
  Checks the media selected in unsaved work before it is applied: what was
  trashed or deleted since is left out. In a whole copy (`filter/3`) the parent
  params, each row's changeset and the snapshot sent to the edit session then all
  name the same media.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentity
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Repo
  alias Brando.Villain.Blocks.GalleryObjectOverride

  @media [Brando.Images.Image, Brando.Files.File, Brando.Videos.Video]

  def filter(entry, params, transformers \\ []) do
    mixed = for {field, [_, _] = pair, _} <- transformers, into: %{}, do: {field, pair}
    entry |> selections(params, [], %{}) |> without_missing(params, mixed)
  end

  @doc """
  The same for one block: `params` is what an editor changed in `saved`, or the
  whole of a new one, whose `saved` is nil. The locations are from the block
  down.
  """
  def filter_block(saved, params) do
    saved = saved || %Block{}
    selections = selections(saved, params, [{:block, nil, params}], %{saved.uid => saved})
    {%{"block" => params}, missing} = without_missing(selections, %{"block" => params}, %{})
    {params, missing}
  end

  defp without_missing(selections, params, mixed) do
    available = available(selections)

    # Visit later objects first, so removing one never shifts an earlier
    # object's position. Positions address the copy only, never saved rows.
    selections
    |> Enum.reject(&MapSet.member?(available, {&1.type, &1.id}))
    |> Enum.reverse()
    |> Enum.reduce({params, []}, fn selection, {params, missing} ->
      location = Enum.map(selection.path, fn {field, index, row} -> {field, row["__copy_position__"] || index, row} end)
      {keep_saved(params, selection, mixed), [{location, selection.field} | missing]}
    end)
  end

  # One read per kind, through the current tenant's repo.
  defp available(selections) do
    selections
    |> Enum.group_by(& &1.type, & &1.id)
    |> Enum.flat_map(fn {schema, ids} ->
      ids = Enum.uniq(ids)

      from(asset in schema, where: asset.id in ^ids and is_nil(asset.deleted_at), select: asset.id)
      |> available_objects(schema, ids)
      |> Repo.all()
      |> Enum.map(&{schema, &1})
    end)
    |> MapSet.new()
  end

  # A gallery selected by id brings its own objects, so a missing asset
  # rules out the selection as a whole.
  defp available_objects(query, Gallery, ids) do
    unavailable =
      from object in GalleryObject,
        left_join: image in assoc(object, :image),
        left_join: video in assoc(object, :video),
        where: object.gallery_id in ^ids and (not is_nil(image.deleted_at) or not is_nil(video.deleted_at)),
        select: object.gallery_id

    from gallery in query, where: gallery.id not in subquery(unavailable)
  end

  defp available_objects(query, _, _), do: query

  defp selections(%schema{} = saved, params, path, blocks) do
    fields = schema.__schema__(:associations) ++ schema.__schema__(:embeds)

    related =
      Enum.flat_map(fields, fn field ->
        relation = schema.__schema__(:association, field) || schema.__schema__(:embed, field)
        selections(relation, saved, params, path, blocks)
      end)

    video_cover(saved, params, path) ++ related
  end

  # A video's custom cover lives in the ref's settings, outside its media associations.
  defp video_cover(%Ref{} = saved, %{"data" => %{"type" => "video", "data" => data}}, path)
       when is_map(data) do
    current = get_in(saved, [Access.key(:data), Access.key(:data), Access.key(:cover_image_id)])

    selection(data["cover_image_id"], %{
      type: Brando.Images.Image,
      current: current,
      field: :cover_image,
      path: path,
      keys: ~w(data data cover_image_id)
    })
  end

  defp video_cover(_, _, _), do: []

  # A ref carries its own gallery edits as nested objects. After a move
  # an unchanged gallery travels by id alone, like a gallery variable.
  defp selections(%{related: Gallery} = relation, %Ref{} = ref, %{"gallery" => %{} = gallery}, path, blocks),
    do: children(gallery, ref.gallery, relation, path, blocks)

  # The form handles the entry's own media after applying its locked fields.
  defp selections(%Ecto.Association.BelongsTo{related: type, owner_key: key, field: field}, saved, params, path, _blocks)
       when path != [] and (type in @media or (type == Gallery and saved.__struct__ in [Var, Ref])) do
    selection(params[to_string(key)], %{
      type: type,
      current: Map.get(saved, key),
      field: field,
      path: path,
      keys: [to_string(key)],
      saved: saved
    })
  end

  # A many-to-many selection links existing entries. An invalid selection
  # comes through as the browser's list of ids.
  defp selections(%Ecto.Association.ManyToMany{}, _, _, _, _), do: []

  defp selections(%{related: _, field: field} = relation, saved, params, path, blocks) do
    children(params[to_string(field)], Map.get(saved, field), relation, path, blocks)
  end

  defp selections(_, _, _, _, _), do: []

  defp selection(value, selection) do
    case Ecto.Type.cast(:id, value) do
      {:ok, id} when is_integer(id) and id != selection.current -> [Map.put(selection, :id, id)]
      _ -> []
    end
  end

  defp children(rows, saved, %{related: related, field: field}, path, blocks) when is_list(rows) do
    saved = List.wrap(saved)

    blocks =
      if path == [] and match?(%{related: Block}, related.__schema__(:association, :block)),
        do: BlockIdentity.index(saved),
        else: blocks

    by_id = for row <- saved, id = Map.get(row, :id), into: %{}, do: {to_string(id), row}
    {key, index} = row_index(related, saved, blocks)

    rows
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {row, position} ->
      base = by_id[to_string(row["id"])] || index[row[key]] || struct(related)
      selections(base, row, path ++ [{field, position, row}], blocks)
    end)
  end

  defp children(row, saved, %{related: related, field: field}, path, blocks) when is_map(row) do
    base = if is_struct(saved, related), do: saved, else: struct(related)
    selections(base, row, path ++ [{field, nil, row}], blocks)
  end

  defp children(_, _, _, _, _), do: []

  # Reparenting a child drops the database ids of its entire subtree.
  # Match it across this block field, then use each row's identity within
  # that block, as the editor does (BlockField.Ops.moved_params/2).
  defp row_index(Block, _, blocks) when map_size(blocks) > 0, do: {"uid", blocks}

  defp row_index(Ref, saved, blocks) when map_size(blocks) > 0, do: by_name(saved, "uid", & &1.uid)
  defp row_index(Var, saved, blocks) when map_size(blocks) > 0, do: by_name(saved, "key", & &1.key)
  defp row_index(TableRow, saved, blocks) when map_size(blocks) > 0, do: by_name(saved, "sync_uid", &TableRow.name/1)
  defp row_index(GalleryObject, saved, _blocks), do: by_name(saved, "uid", &GalleryObject.name/1)
  defp row_index(_, _, _), do: {"id", %{}}

  defp by_name(rows, key, name), do: {key, for(%{id: _} = row <- rows, into: %{}, do: {name.(row), row})}

  # Dropping a video on a mixed transformer's image clears the image key
  # and vice versa. If the replacement disappeared, undo both changes.
  defp keep_saved(params, %{path: [{field, _, _}], saved: %schema{} = saved} = selection, mixed)
       when is_map_key(mixed, field) do
    pair = mixed[field]

    if selection.field in pair do
      keys =
        for name <- pair,
            key = schema.__schema__(:association, name).owner_key,
            into: %{},
            do: {to_string(key), Map.get(saved, key)}

      update_in(params, access(selection.path), &Map.merge(&1, keys))
    else
      keep_saved(params, selection)
    end
  end

  defp keep_saved(params, selection, _mixed), do: keep_saved(params, selection)

  # An object can switch between an image and a video. Keep both saved
  # keys together. A deleted image may have taken its object with it.
  defp keep_saved(params, %{saved: %GalleryObject{} = saved, path: path, keys: [key]} = selection) do
    {_, params} = get_and_update_in(params, access(path), &keep_object(&1, saved, key))
    drop_unused_overrides(params, selection)
  end

  defp keep_saved(params, selection), do: put_in(params, access(selection.path) ++ selection.keys, selection.current)

  defp keep_object(row, %{id: nil}, key) do
    row = Map.put(row, key, nil)
    if row["image_id"] in [nil, ""] and row["video_id"] in [nil, ""], do: :pop, else: {nil, row}
  end

  defp keep_object(row, saved, _key),
    do: {nil, Map.merge(row, %{"image_id" => saved.image_id, "video_id" => saved.video_id})}

  # A gallery ref stores captions and playback settings alongside the
  # gallery, keyed by media id. An unchanged placement can still use them.
  defp drop_unused_overrides(params, %{path: path} = selection) do
    owner = Enum.drop(path, -2)

    case List.last(owner) do
      {:refs, _, _} -> update_in(params, access(owner), &drop_overrides(&1, selection))
      _ -> params
    end
  end

  defp drop_overrides(ref, %{keys: [key], field: field, id: id}) do
    overrides = ~w(data data gallery_object_overrides)
    objects = ref["gallery"]["gallery_objects"]

    if is_list(get_in(ref, overrides)) and not Enum.any?(objects, &(to_string(&1[key]) == to_string(id))) do
      update_in(
        ref,
        overrides,
        &Enum.reject(&1, fn override -> GalleryObjectOverride.for_media?(override, field, id) end)
      )
    else
      ref
    end
  end

  defp access(path) do
    Enum.flat_map(path, fn
      {field, nil, _} -> [to_string(field)]
      {field, index, _} -> [to_string(field), Access.at(index - 1)]
    end)
  end
end

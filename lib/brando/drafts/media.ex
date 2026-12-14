defmodule Brando.Drafts.Media do
  @moduledoc """
  Checks media selections inside a recovery copy before casting. The parent
  params, each row's changeset and the snapshot sent to the edit session
  then all name the same media.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Galleries.GalleryObject
  alias Brando.Repo
  alias Brando.Villain.Blocks.GalleryObjectOverride

  @media [Brando.Images.Image, Brando.Files.File, Brando.Videos.Video]

  def filter(entry, params) do
    selections = selections(entry, params, [])
    available = available(selections)

    # Visit later objects first, so removing one never shifts an earlier
    # object's position. Positions address the copy only, never saved rows.
    selections
    |> Enum.reject(&MapSet.member?(available, {&1.type, &1.id}))
    |> Enum.reverse()
    |> Enum.reduce({params, []}, fn selection, {params, missing} ->
      {keep_saved(params, selection), [{selection.path, selection.field} | missing]}
    end)
  end

  # One read per kind, through the current tenant's repo.
  defp available(selections) do
    selections
    |> Enum.group_by(& &1.type, & &1.id)
    |> Enum.flat_map(fn {schema, ids} ->
      from(asset in schema, where: asset.id in ^Enum.uniq(ids) and is_nil(asset.deleted_at), select: asset.id)
      |> Repo.all()
      |> Enum.map(&{schema, &1})
    end)
    |> MapSet.new()
  end

  defp selections(%schema{} = saved, params, path) do
    fields = schema.__schema__(:associations) ++ schema.__schema__(:embeds)

    related =
      Enum.flat_map(fields, fn field ->
        relation = schema.__schema__(:association, field) || schema.__schema__(:embed, field)
        selections(relation, saved, params, path)
      end)

    video_cover(saved, params, path) ++ related
  end

  # A video's custom cover lives in the ref's settings, outside its media associations.
  defp video_cover(%Brando.Content.Ref{} = saved, %{"data" => %{"type" => "video", "data" => data}}, path)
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

  # The form handles the entry's own media after applying its locked fields.
  defp selections(%Ecto.Association.BelongsTo{related: type, owner_key: key, field: field}, saved, params, path)
       when type in @media and path != [] do
    selection(params[to_string(key)], %{
      type: type,
      current: Map.get(saved, key),
      field: field,
      path: path,
      keys: [to_string(key)],
      saved: saved
    })
  end

  defp selections(%{related: related, field: field}, saved, params, path) do
    children(params[to_string(field)], Map.get(saved, field), related, field, path)
  end

  defp selections(_, _, _, _), do: []

  defp selection(value, selection) do
    case Ecto.Type.cast(:id, value) do
      {:ok, id} when is_integer(id) and id != selection.current -> [Map.put(selection, :id, id)]
      _ -> []
    end
  end

  defp children(rows, saved, related, field, path) when is_list(rows) do
    by_id = for row <- List.wrap(saved), id = Map.get(row, :id), into: %{}, do: {to_string(id), row}

    rows
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {row, index} ->
      base = by_id[to_string(row["id"])] || struct(related)
      selections(base, row, path ++ [{field, index, row}])
    end)
  end

  defp children(row, saved, related, field, path) when is_map(row) do
    base = if is_struct(saved, related), do: saved, else: struct(related)
    selections(base, row, path ++ [{field, nil, row}])
  end

  defp children(_, _, _, _, _), do: []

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

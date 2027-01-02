defmodule BrandoAdmin.Components.Form.BlockField.PageInput do
  @moduledoc """
  What a page that is back has typed in a block (`Form.TypedInput`), by the names it has
  for the rows: where it goes in the block as it is now, and as an edit of a draft
  (`BlockField.Recovery`) when it can't go there.
  """

  alias Brando.Content.IdentifierMetas
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias BrandoAdmin.Components.Form.TypedInput

  @captions "gallery_object_overrides"

  # What a page can name, but nobody types: a block's identity, its kind and
  # whose it is
  @not_typed ~w(type module_id module_origin module_version container_id palette_id fragment_id parent_id
                multi creator_id source slot_kind slot_name block_module)

  @doc """
  Where the input of a page is in a block: `path` from its name, whose indexes
  are told by `rows`, every name the page has for each row it is in. `params`
  is the block as it is now. Returns its address and the path of an op (`change/4`).
  """
  @spec input_path([String.t()], [map()], Ops.params()) :: {:ok, [Authors.step()], Ops.field_path()} | :error
  def input_path(path, rows, params) do
    with [first | _] = path when first not in @not_typed <- block_path(path),
         false <- first in Ops.not_input(),
         address when address != :error <- named(path, List.wrap(rows), with_empty_captions(params), []),
         true <- picked?(address, params),
         {:ok, op_path} <- address |> in_caption(params) |> Settlement.path(params) do
      {:ok, address, op_path}
    else
      _ -> :error
    end
  end

  # A note is in no row, but of an entry that the block has
  defp picked?(["identifier_metas", entry | _], params),
    do: IdentifierMetas.picked?(entry, List.wrap(params["block_identifiers"]))

  defp picked?(_address, _params), do: true

  @doc "`value` at the address and path of `input_path/3`, as a change of an op."
  @spec change([Authors.step()], Ops.field_path(), term(), Ops.params()) :: {Ops.field_path(), term()}
  def change(address, path, value, params) do
    if List.last(path) == @captions do
      {row, [field]} = Enum.split(address, 4)
      {:ok, empty} = params |> with_empty_captions() |> Ops.fetch_part(row)
      captions = rows_at(params, in_caption(address, params))
      {path, {:list, captions, captions ++ [empty |> GalleryObjectOverride.of() |> Map.put(field, value)]}}
    else
      {path, value}
    end
  end

  @doc """
  Where `op` has the input of a page, and its value there: `{uid, address, value}`. An event
  can change more with it, such as the flag beside a picture's text, or make the row it is in.
  """
  @spec in_op(Ops.op(), map()) :: {Ops.uid(), [Authors.step()], term()} | nil
  def in_op({:set_field, uid, path, value, _rev}, input), do: in_op({:set_fields, uid, [{path, value}], nil}, input)
  def in_op({:update, uid, params}, input), do: in_op({:set_fields, uid, [{[], params}], nil}, input)

  def in_op({:set_fields, uid, changes, _rev}, %{path: path, value: typed}) do
    named =
      for {above, value} <- changes, {at, _} = leaf <- leaves(Authors.address(above), value), named?(at, path), do: leaf

    typed = TypedInput.displayed(typed)

    with {address, value} <- Enum.find(named, List.first(named), &(TypedInput.displayed(elem(&1, 1)) == typed)),
         do: {uid, address, value}
  end

  def in_op(_op, _input), do: nil

  defp leaves(address, {:list, before, rows}), do: leaves(address, rows -- before)
  defp leaves(address, {tag, map}) when tag in [:merge, :replace], do: leaves(address, map)

  defp leaves(address, [%{} | _] = rows) do
    {above, [key]} = Enum.split(address, -1)
    Enum.flat_map(rows, &leaves(above ++ [{key, Ops.row_key(&1, key)}], &1))
  end

  defp leaves(address, %{} = map) when not is_struct(map),
    do: Enum.flat_map(map, fn {key, value} -> leaves(address ++ [key], value) end)

  defp leaves(address, value), do: [{address, value}]

  # A name has each row's index, or what it is called, after its list
  defp named?(address, path) do
    keys = Enum.map(address, &if(is_tuple(&1), do: elem(&1, 0), else: &1))
    rows = Enum.count(address, &is_tuple/1)
    List.last(keys) == List.last(path) and keys -- path == [] and length(keys) + rows == length(path)
  end

  # The page has inputs for the caption of a picture without one (`Block.GalleryPictures`)
  defp with_empty_captions(params) do
    refs =
      for ref <- List.wrap(params["refs"]) do
        with %{"gallery" => %{"gallery_objects" => [_ | _] = pictures}, "data" => %{"data" => %{} = data}} <- ref do
          places = pictures |> Enum.map(&GalleryObjectOverride.object_key/1) |> GalleryObjectOverride.placements()
          {_stored, made} = GalleryObjectOverride.for_objects(data[@captions], pictures, places)
          put_in(ref, ["data", "data", @captions], List.wrap(data[@captions]) ++ Enum.map(made, &Ops.row_params/1))
        end
      end

    Map.put(params, "refs", refs)
  end

  # What is typed in one is a new row of the list
  defp in_caption([ref, "data", "data", {@captions, _name}, _field] = address, params) do
    if Ops.fetch_part(params, Enum.take(address, 4)) == :error,
      do: [ref, "data", "data", @captions],
      else: address
  end

  defp in_caption(address, _params), do: address

  defp named([], [], _params, address), do: Enum.reverse(address)

  # A caption's input has the caption's name for an index, and no row that says what it is
  defp named([@captions = key, name | rest], [], params, address) do
    case Enum.find(List.wrap(params[key]), &(BrandoAdmin.Utils.id_part(&1["uid"]) == name)) do
      nil -> :error
      caption -> named(rest, [], caption, [{key, Ops.row_key(caption, key)} | address])
    end
  end

  defp named([key, index | rest], [names | rows], params, address) do
    if match?({_, ""}, Integer.parse(index)) do
      case params[key] |> List.wrap() |> Ops.named_by_page(names) do
        nil -> :error
        row -> named(rest, rows, row, [{key, Ops.row_key(row, key)} | address])
      end
    else
      named([index | rest], [names | rows], step(params, key), [key | address])
    end
  end

  defp named([key | rest], rows, params, address), do: named(rest, rows, step(params, key), [key | address])
  defp named([], _rows, _params, _address), do: :error

  defp step(%{} = params, key) when not is_struct(params), do: params[key]
  defp step(_params, _key), do: nil

  @doc """
  Where the list is that a page has changed the rows of: a block's table or selection, or
  the gallery of one of its refs. As `input_path/3`.
  """
  @spec list_path(map(), Ops.params()) :: {:ok, [Authors.step()], Ops.field_path()} | :error
  def list_path(%{path: path, rows: rows, list: {list, _drawn}}, params) do
    with above when above != :error <- path |> block_path() |> Enum.drop(-1) |> named(List.wrap(rows), params, []),
         {:ok, op_path} <- Settlement.path(above ++ [list], params),
         do: {:ok, above ++ [list], op_path},
         else: (_ -> :error)
  end

  # What a page did to the rows of a list, as an edit of a draft (`TypedInput.rows_left/1`):
  # it took some out, or put them in another order
  defp rows_left(input, address, params) do
    {list, left, drawn} = TypedInput.rows_left(input)
    names = Map.new(drawn, &{&1, row_name(&1, rows_at(params, address), list)})
    [left, drawn] = for keys <- [left, drawn], do: Enum.map(keys, &names[&1])
    %{"at" => Recovery.dump_address(address), "value" => left, "was" => drawn, "base" => nil}
  end

  defp rows_at(params, address) do
    case Ops.fetch_part(params, address) do
      {:ok, rows} -> List.wrap(rows)
      :error -> []
    end
  end

  @doc """
  The same as the changes of an op, on the rows the block has now: what others did to them
  stays. The captions of a gallery go with its pictures.
  """
  @spec rows_changes(map(), Ops.params()) :: [{Ops.field_path(), {:list, [map()], [map()]}}]
  def rows_changes(%{list: {list, _drawn}} = input, params) do
    {:ok, address, path} = list_path(input, params)
    %{"value" => left, "was" => drawn} = rows_left(input, address, params)
    there = rows_at(params, address)
    now = Enum.map(there, &Ops.identity_only(&1, list))

    rows =
      case drawn -- left do
        [] -> Ops.merge_list(drawn, left, now, list)
        taken -> Enum.reject(now, fn row -> Enum.any?(taken, &Ops.same_row?(&1, row, list)) end)
      end

    [{path, {:list, now, rows}} | metas(address, path, now -- rows, params) ++ captions(address, there, rows, params)]
  end

  # An entry's go with it
  defp metas(["block_identifiers"], path, taken, %{"identifier_metas" => %{} = metas}) do
    for entry <- IdentifierMetas.keys(for(row <- taken, do: row["identifier_id"])),
        is_map_key(metas, entry),
        do: {List.replace_at(path, -1, {:merge, "identifier_metas"}) ++ [entry], IdentifierMetas.removed()}
  end

  defp metas(_address, _path, _taken, _params), do: []

  defp captions([{"refs", _name} = ref, "gallery", list], there, rows, params) do
    address = [ref, "data", "data", @captions]
    named = &Ops.row_key(&1, list)
    media = Map.new(there, &{named.(&1), GalleryObjectOverride.object_key(&1)})
    [before, after_it] = for rows <- [there, rows], do: Enum.map(rows, &{named.(&1), media[named.(&1)]})
    captions = rows_at(params, address)
    moved = GalleryObjectOverride.follow_objects(captions, before, after_it)

    with true <- moved != captions, {:ok, path} <- Settlement.path(address, params) do
      [{path, {:list, captions, moved}}]
    else
      _ -> []
    end
  end

  defp captions(_address, _there, _rows, _params), do: []

  # A row's key in the page (for a table's `TableRows.keys/1`), and its names if it is
  # still there
  defp row_name(key, rows, list) do
    {name, value} =
      case {list, key} do
        {"block_identifiers", entry} -> {"identifier_id", entry}
        {"gallery_objects", uid} -> {"uid", uid}
        {_list, "id-" <> id} -> {"id", id}
        {_list, "row-" <> uid} -> {"sync_uid", uid}
        {_list, uid} -> {"sync_uid", uid}
      end

    row = Enum.find(rows, &Ops.same_item?(&1, {name, value}))
    if row, do: Ops.identity_only(row, list), else: %{name => value}
  end

  @doc "The same input as an edit of a draft, for what can't go into the live block: `{address, value, streams}`."
  def apart(field, uid, address, %{list: {_list, _drawn}} = input, params) do
    {_typed, module} = Recovery.typed_field(address, nil, params)
    value = %{"fields" => [rows_left(input, address, params)], "module" => module}
    {["blocks", to_string(field), uid], value, %{Recovery.stream(input.stamp.stream, address) => input.stamp.sequence}}
  end

  def apart(field, uid, address, input, params) do
    {typed, module} = Recovery.typed_field(address, input.value, params)
    value = %{"fields" => [typed], "module" => module}
    {["blocks", to_string(field), uid], value, %{Recovery.stream(input.stamp.stream, address) => input.stamp.sequence}}
  end

  @doc "The same for an input of a block that isn't there, by the names the page has for its rows."
  def apart(field, uid, %{list: {list, _drawn}} = input) do
    address = (input.path |> block_path() |> Enum.drop(-1) |> page_address(List.wrap(input.rows))) ++ [list]
    value = %{"fields" => [rows_left(input, address, %{})], "module" => %{}}
    {["blocks", to_string(field), uid], value, %{Recovery.stream(input.stamp.stream, address) => input.stamp.sequence}}
  end

  def apart(field, uid, input) do
    apart(field, uid, page_address(block_path(input.path), List.wrap(input.rows)), input, %{})
  end

  @doc "What `apart` gave for one input and for a later one in the same block, as one value."
  @spec join(map(), map()) :: map()
  def join(%{"fields" => earlier, "module" => module} = held, %{"fields" => later} = value) do
    typed = Enum.map(later, & &1["at"])
    fields = Enum.reject(earlier, &(&1["at"] in typed)) ++ later
    %{held | "fields" => fields, "module" => if(module == %{}, do: value["module"], else: module)}
  end

  def join(_held, value), do: value

  # A root's inputs are in its entry block's
  defp block_path(["block" | [_ | _] = path]), do: path
  defp block_path(path), do: path

  defp page_address([key, index | rest], [%{} = names | rows]) do
    with {_, ""} <- Integer.parse(index),
         [name | _] <- Ops.page_names(names) do
      [{key, name} | page_address(rest, rows)]
    else
      _ -> [key | page_address([index | rest], [names | rows])]
    end
  end

  defp page_address([@captions, uid | rest], []), do: [{@captions, {"uid", uid}} | rest]
  defp page_address([key | rest], rows), do: [key | page_address(rest, rows)]
  defp page_address([], _rows), do: []
end

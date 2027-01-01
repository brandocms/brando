defmodule BrandoAdmin.Components.Form.BlockField.PageInput do
  @moduledoc """
  What a page that is back has typed in a block (`Form.TypedInput`), by the names it has
  for the rows: where it goes in the block as it is now, and as an edit of a draft
  (`BlockField.Recovery`) when it can't go there.
  """

  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias BrandoAdmin.Components.Form.TypedInput

  # What a page can name, but nobody types: a block's identity, its kind and
  # whose it is
  @not_typed ~w(type module_id module_origin module_version container_id palette_id fragment_id parent_id
                multi creator_id source slot_kind slot_name block_module)

  @doc """
  Where the input of a page is in a block: `path` from its name, whose indexes
  are told by `rows`, every name the page has for each row it is in. `params`
  is the block as it is now. Returns its address and the path of an op.
  """
  @spec input_path([String.t()], [map()], Ops.params()) :: {:ok, [Authors.step()], Ops.field_path()} | :error
  def input_path(path, rows, params) do
    with [first | _] = path when first not in @not_typed <- block_path(path),
         false <- first in Ops.not_input(),
         address when address != :error <- named(path, List.wrap(rows), params, []),
         {:ok, op_path} <- Settlement.path(address, params) do
      {:ok, address, op_path}
    else
      _ -> :error
    end
  end

  defp named([], [], _params, address), do: Enum.reverse(address)

  defp named([key, index | rest], [names | rows], params, address) do
    if match?({_, ""}, Integer.parse(index)) do
      list = List.wrap(params[key])

      case Enum.find_value(names_of(names), &one_row(list, &1)) do
        nil -> :error
        row -> named(rest, rows, row, [{key, Ops.row_key(row, key)} | address])
      end
    else
      named([index | rest], [names | rows], step(params, key), [key | address])
    end
  end

  defp named([key | rest], rows, params, address), do: named(rest, rows, step(params, key), [key | address])
  defp named([], _rows, _params, _address), do: :error

  defp one_row(list, name) do
    case Ops.named(list, name) do
      [row] -> row
      _none_or_more -> nil
    end
  end

  # What a page has for a row, the names that are never another's first
  defp names_of(names), do: for(name <- ~w(uid sync_uid id key), value = names[name], do: {name, value})

  defp step(%{} = params, key) when not is_struct(params), do: params[key]
  defp step(_params, _key), do: nil

  @doc """
  What a page did to the rows of a block's table, as an edit of a draft
  (`TypedInput.rows_left/1`): it took some out, or put them in another order.
  `params` is the block as it is now.
  """
  @spec rows_left({String.t(), [String.t()], [String.t()]}, Ops.params()) :: map()
  def rows_left({list, left, drawn}, params) do
    names = Map.new(drawn, &{&1, row_name(&1, List.wrap(params[list]), list)})
    %{"at" => [list], "value" => Enum.map(left, &names[&1]), "was" => Enum.map(drawn, &names[&1]), "base" => nil}
  end

  @doc "The same as the value of an op, on the rows the block has now: what others did to them stays."
  @spec rows_change(map(), Ops.params()) :: {:list, [map()], [map()]}
  def rows_change(%{"at" => [list], "value" => left, "was" => drawn}, params) do
    now = for row <- List.wrap(params[list]), do: Ops.identity_only(row, list)

    case drawn -- left do
      [] -> {:list, now, Ops.merge_list(drawn, left, now, list)}
      taken -> {:list, now, Enum.reject(now, fn row -> Enum.any?(taken, &Ops.same_row?(&1, row, list)) end)}
    end
  end

  # A row's key (`TableRows.keys/1`), and its names if it is still there
  defp row_name(key, rows, list) do
    {name, value} =
      case key do
        "id-" <> id -> {"id", id}
        "row-" <> uid -> {"sync_uid", uid}
        _ -> {"sync_uid", key}
      end

    row = Enum.find(rows, &Ops.same_item?(&1, {name, value}))
    if row, do: Ops.identity_only(row, list), else: %{name => value}
  end

  @doc "The same input as an edit of a draft, for what can't go into the live block: `{address, value, streams}`."
  def apart(field, uid, address, %{list: {list, _drawn}} = input, params) do
    {_typed, module} = Recovery.typed_field(address, nil, params)
    value = %{"fields" => [input |> TypedInput.rows_left() |> rows_left(params)], "module" => module}
    {["blocks", to_string(field), uid], value, %{Recovery.stream(input.stamp.stream, [list]) => input.stamp.sequence}}
  end

  def apart(field, uid, address, input, params) do
    {typed, module} = Recovery.typed_field(address, input.value, params)
    value = %{"fields" => [typed], "module" => module}
    {["blocks", to_string(field), uid], value, %{Recovery.stream(input.stamp.stream, address) => input.stamp.sequence}}
  end

  @doc "The same for an input of a block that isn't there, by the names the page has for its rows."
  def apart(field, uid, %{list: {list, _drawn}} = input) do
    value = %{"fields" => [input |> TypedInput.rows_left() |> rows_left(%{})], "module" => %{}}
    {["blocks", to_string(field), uid], value, %{Recovery.stream(input.stamp.stream, [list]) => input.stamp.sequence}}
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
         [name | _] <- names_of(names) do
      [{key, name} | page_address(rest, rows)]
    else
      _ -> [key | page_address([index | rest], [names | rows])]
    end
  end

  defp page_address(path, _rows), do: path
end

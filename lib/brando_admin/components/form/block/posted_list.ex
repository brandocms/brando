defmodule BrandoAdmin.Components.Form.Block.PostedList do
  @moduledoc """
  A list of rows in a block, as its page posts it: a table's, a gallery's pictures, the
  entries of a selection.

  A page posts every row it shows by its index, the indexes in their order (the sort
  param) and the ones that are taken out (the drop param). That may have crossed a change
  to them. So what its editor did is told from the order the server numbered the rows in,
  and is done to the rows the block's form has now (`Ops.merge_list/4`).

  A row goes by a name, a string that is the same in the page and in the form.
  """

  alias Brando.Content.TableRow
  alias Brando.EditSession.Rows
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops

  @doc "The rows of `params[list]`, each with its index, in the order the server drew them."
  @spec rows(map(), String.t()) :: [{String.t(), map()}]
  def rows(params, list) do
    rows = if is_map(params[list]), do: params[list], else: %{}
    for {index, %{} = row} <- Enum.sort_by(rows, &(&1 |> elem(0) |> Integer.parse())), do: {index, row}
  end

  @doc """
  The names of the rows there are after an event, in their order. `posted` has the index
  and the name of each the page shows, `{params, sort, drop}` are its params and the inputs
  for an order and for a removal among them, and `now` has the names of the ones in the
  form. One that the form doesn't have is gone, unless it is among the `new`.

  A page posts both inputs with everything else. They say what its editor does when the
  event names them (`target`), and else what the page was drawn with, or an earlier drag
  that it hasn't been answered yet.
  """
  @spec order([{String.t(), String.t()}], {map(), String.t(), String.t()}, [String.t()] | nil, [String.t()], [String.t()]) ::
          [String.t()]
  def order(posted, {params, sort, drop}, target, now, new \\ []) do
    [sort, drop] = for input <- [sort, drop], do: if(input in List.wrap(target), do: List.wrap(params[input]), else: [])
    names = Map.new(posted)
    indexes = Enum.map(posted, &elem(&1, 0))
    # One the page has no place for is where it was drawn
    sorted = sort |> Enum.filter(&is_map_key(names, &1)) |> Rows.merge(indexes)
    left = for index <- sorted -- drop, do: names[index]
    drawn = Enum.map(posted, &elem(&1, 1)) -- new
    {drawn, left} = if sort == [], do: {drawn, left}, else: put_in_order(drawn, left, now, new)

    [drawn, left, now] = for names <- [drawn, left, now], do: Enum.map(names, &%{"uid" => &1})
    for %{"uid" => name} <- Ops.merge_list(drawn, left, now), do: name
  end

  # A drag back to where the page had drawn a row is one too: what the editor has moved is
  # told from how the rows are now
  defp put_in_order(drawn, left, now, new),
    do: {Enum.filter(now, &(&1 in drawn)), Enum.filter(left, &(&1 in now or &1 in new))}

  @doc "The input for the order of the list in `params`, a block's, that isn't in the one the server drew it in."
  @spec dragged(map()) :: [String.t()] | nil
  def dragged(params) do
    galleries =
      for {ref, %{"gallery" => %{}}} <- params["refs"] || %{}, do: ["refs", ref, "gallery", "sort_gallery_object_ids"]

    Enum.find([["sort_table_row_ids"], ["sort_block_identifier_ids"] | galleries], fn order ->
      indexes = params |> get_in(order) |> List.wrap()
      indexes != Enum.sort_by(indexes, &Integer.parse/1)
    end)
  end

  @doc """
  Where the input at `steps` is in `params`, by the names of its rows, as a draft has it
  (`Authors.address/1`): for what is typed in a row that the form doesn't have any more.
  A page doesn't post every name of a row, and `saved`, the same as it is stored, can have it.
  """
  @spec address(map(), [String.t()], map()) :: [Authors.step()]
  def address(params, steps, saved)
  def address(_params, [], _saved), do: []

  def address(params, [key | below], saved) do
    with [index | in_row] <- below,
         %{^index => %{} = row} <- params[key],
         posted = names(row, key),
         row_there = Enum.find(List.wrap(saved[key]), posted, &Ops.same_row?(posted, &1, key)),
         {_field, _name} = name <- Ops.row_key(row_there, key) do
      [{key, name} | address(row, in_row, row_there)]
    else
      _ -> [key | address(params[key], below, %{})]
    end
  end

  defp names(row, list) do
    names = row |> Map.take(~w(id uid key)) |> Map.reject(fn {_field, name} -> name == "" end)
    if list == "table_rows", do: Map.put(names, "sync_uid", TableRow.name(row)), else: names
  end
end

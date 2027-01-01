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
  and the name of each the page shows, `sort` and `drop` are its params, and `now` has the
  names of the ones in the form. One that the form doesn't have is gone, unless it is
  among the `new`.
  """
  @spec order([{String.t(), String.t()}], term(), term(), [String.t()], [String.t()]) :: [String.t()]
  def order(posted, sort, drop, now, new \\ []) do
    names = Map.new(posted)
    indexes = Enum.map(posted, &elem(&1, 0))
    # One the page has no place for is where it was drawn
    sorted = sort |> List.wrap() |> Enum.filter(&is_map_key(names, &1)) |> Rows.merge(indexes)
    left = for index <- sorted -- List.wrap(drop), do: names[index]
    drawn = Enum.map(posted, &elem(&1, 1)) -- new

    [drawn, left, now] = for names <- [drawn, left, now], do: Enum.map(names, &%{"uid" => &1})
    for %{"uid" => name} <- Ops.merge_list(drawn, left, now), do: name
  end

  @doc """
  Where the input at `steps` is in `params`, by the names its rows are posted with, as a
  draft has it (`Authors.address/1`): for what is typed in a row that the form doesn't
  have any more.
  """
  @spec address(map(), [String.t()]) :: [Authors.step()]
  def address(params, steps)
  def address(_params, []), do: []

  def address(params, [key | below]) do
    with [index | in_row] <- below,
         %{^index => %{} = row} <- params[key],
         {_field, _name} = name <- row |> names(key) |> Ops.row_key(key) do
      [{key, name} | address(row, in_row)]
    else
      _ -> [key | address(params[key], below)]
    end
  end

  defp names(row, list) do
    names = row |> Map.take(~w(id uid key)) |> Map.reject(fn {_field, name} -> name == "" end)
    if list == "table_rows", do: Map.put(names, "sync_uid", TableRow.name(row)), else: names
  end
end

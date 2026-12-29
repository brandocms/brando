defmodule BrandoAdmin.Components.Form.Block.TableRows do
  @moduledoc """
  The rows of a table in a block's form.

  A row is named by its `sync_uid`. It has one from the moment it is added
  (`add_table_row`), and keeps it through every cast, a save that gives it an
  id, a move and a rejoin, in every editor's form. So whatever is started in
  a row, an upload or a pick, finds it by its key (`keys/1`) wherever it is by
  then, and goes nowhere once it is removed.
  """

  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias Ecto.Changeset

  @doc "The changesets of the rows the block's form shows, in order."
  @spec entries(Changeset.t()) :: [Changeset.t()]
  def entries(%Changeset{} = block),
    do: block |> SubformHelpers.current_entries(:table_rows) |> Enum.map(&Changeset.change/1)

  @doc """
  The key of each of `rows`: `row-<sync uid>`. A saved row without a sync uid
  of its own (stored before rows had one, or copied with another's) is
  `id-<id>` until a save gives it one.
  """
  @spec keys([Changeset.t()]) :: [String.t()]
  def keys(rows) do
    uses = Enum.frequencies_by(rows, &sync_uid/1)

    Enum.map(rows, fn row ->
      uid = sync_uid(row)
      if (is_binary(uid) and uses[uid] == 1) or is_nil(row.data.id), do: "row-#{uid}", else: "id-#{row.data.id}"
    end)
  end

  @doc "The row in `rows` with `key`, with the key it has now; nil when it is gone."
  @spec find([Changeset.t()], String.t()) :: {non_neg_integer(), String.t()} | nil
  def find(rows, key) do
    keys = keys(rows)
    index = Enum.find_index(keys, &(&1 == key)) || Enum.find_index(rows, &(key == "id-#{&1.data.id}"))
    index && {index, Enum.at(keys, index)}
  end

  # A saved row stored without one gets one when it is cast, its own once saved
  defp sync_uid(%Changeset{data: %{id: nil}} = row), do: Changeset.get_field(row, :sync_uid)
  defp sync_uid(%Changeset{data: data}), do: Map.get(data, :sync_uid)

  @doc "The key of the row in `rows` that `params`, a row as the browser posts it, is; nil for none."
  @spec posted_key(map(), [Changeset.t()]) :: String.t() | nil
  def posted_key(params, rows) do
    index = Enum.find_index(rows, &same_row?(&1, params))
    index && Enum.at(keys(rows), index)
  end

  defp same_row?(%{data: %{id: id}} = row, params) do
    case params["id"] do
      posted when posted in [nil, ""] -> params["sync_uid"] not in [nil, ""] and params["sync_uid"] == sync_uid(row)
      posted -> not is_nil(id) and posted == to_string(id)
    end
  end

  @doc """
  A block form's `params` as if the browser had seen `rows`, the ones the
  form has now. It posts every row it shows, and what it posted may have
  crossed a change to them:

    * a row saved since is posted without the ids it and its cells got;
    * a row added since is not posted, as no row the editor removed is: the
      remove button posts its row, with its index in the drop param.
  """
  @spec settle(map(), [Changeset.t()]) :: map()
  def settle(params, []), do: params

  def settle(params, rows) do
    posted = params["table_rows"]

    cond do
      is_map(posted) -> params |> Map.put("table_rows", Map.new(posted, &put_saved_ids(&1, rows))) |> put_unseen(rows)
      # no table on the page yet: a cast leaves the saved rows alone, not the new
      is_nil(posted) and Enum.any?(rows, &is_nil(&1.data.id)) -> put_unseen(params, rows)
      true -> params
    end
  end

  defp put_saved_ids({index, params}, rows) do
    case params["id"] in [nil, ""] and Enum.find(rows, &same_row?(&1, params)) do
      %{data: %{id: id, vars: cells}} when not is_nil(id) and is_list(cells) ->
        ids = for {key, [%{id: id}]} <- Enum.group_by(cells, & &1.key), into: %{}, do: {key, to_string(id)}
        {index, params |> Map.put("id", to_string(id)) |> Map.update("vars", %{}, &put_cell_ids(&1, ids))}

      _ ->
        {index, params}
    end
  end

  defp put_cell_ids(%{} = cells, ids) do
    Map.new(cells, fn
      {index, %{"key" => key} = cell} when is_map_key(ids, key) -> {index, Map.put(cell, "id", ids[key])}
      cell -> cell
    end)
  end

  defp put_cell_ids(cells, _ids), do: cells

  # Each after the row before it, where the browser has that one
  defp put_unseen(params, rows) do
    posted = params["table_rows"] || %{}
    order = params["sort_table_row_ids"] || Enum.sort_by(Map.keys(posted), &Integer.parse/1)

    {posted, order, _before} = Enum.reduce(rows, {posted, order, nil}, &put_row/2)
    Map.merge(params, %{"table_rows" => posted, "sort_table_row_ids" => order})
  end

  defp put_row(row, {posted, order, before}) do
    case Enum.find(posted, fn {_index, params} -> same_row?(row, params) end) do
      {index, _params} ->
        {posted, order, index}

      nil ->
        index = "unseen-#{map_size(posted)}"
        at = if before, do: Enum.find_index(order, &(&1 == before)) || length(order), else: -1
        {Map.put(posted, index, Ops.snapshot_params(row)), List.insert_at(order, at + 1, index), index}
    end
  end
end

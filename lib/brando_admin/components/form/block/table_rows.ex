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
    index = place(params, places(rows))
    index && Enum.at(keys(rows), index)
  end

  # A row by its id, or by its sync uid when no row has the id: a save gave
  # it one, or a revision brought it back as another database row.
  defp place(params, places), do: places[{:id, to_string(params["id"])}] || places[{:sync_uid, params["sync_uid"]}]

  defp places(rows) do
    uses = Enum.frequencies_by(rows, &sync_uid/1)

    for {row, index} <- Enum.with_index(rows),
        name <- [id: row.data.id && to_string(row.data.id), sync_uid: uses[sync_uid(row)] == 1 && sync_uid(row)],
        elem(name, 1) not in [nil, false, ""],
        into: %{},
        do: {name, index}
  end

  @doc """
  What a table's form posts for `settle/4` to tell a row its editor removed
  from one they never saw: the rows it knows, by id in the order they are
  saved, the ones removed since included, and the new ones by sync uid.
  """
  @spec known(Changeset.t()) :: String.t()
  def known(%Changeset{data: data} = block) do
    saved = for row <- saved(data), do: "id-#{row.id}"
    new = for %{data: %{id: nil}} = row <- entries(block), do: "row-#{sync_uid(row)}"
    Enum.join(saved ++ new, " ")
  end

  @doc "The rows of a loaded block that are saved."
  @spec saved(map()) :: [struct()]
  def saved(%{table_rows: rows}) when is_list(rows), do: Enum.filter(rows, & &1.id)
  def saved(_block), do: []

  @doc """
  The id of the edit session the forms of the form `form_id` show. They post
  it back: a form that comes back after a restart, or past the session's
  grace, is one that session knows nothing of (`settle/4`).
  """
  @spec session(term()) :: String.t() | nil
  def session(form_id), do: Process.get({__MODULE__, form_id})

  @doc "Notes the edit session a form's block fields joined, for `session/1`."
  @spec put_session(term(), String.t()) :: String.t() | nil
  def put_session(form_id, session), do: Process.put({__MODULE__, form_id}, session)

  @doc """
  A block form's `params`, and the `target` input its event names, as if the
  browser had seen `rows`, the ones the form has now. It posts every row it
  shows, and what it posted may have crossed a change to them:

    * a row saved since is posted without the ids it and its cells got;
    * a row added since is not posted, and stays;
    * a row deleted and saved since is posted with the id it had, and goes,
      or stays as it is when a revision has brought it back with a new one;
    * rows moved since are posted in the old order, and stay where they are.

  The remove button posts its row, with its index in the drop param, and a
  drag posts the indexes in another order, so an editor's own change is told
  from what the browser had not seen. `session` is the edit session now. A
  form that shows another one holds removals and a move this one never heard
  of: then a row the form knew (`known/1`) and does not post is removed, and
  its order stands if it is not the saved one.

  The rows are numbered anew, in the order they get.
  """
  @spec settle(map(), [String.t()] | nil, [Changeset.t()], String.t() | nil) :: {map(), [String.t()] | nil}
  def settle(params, target, rows, session) do
    cond do
      # a browser posts rows by index: a list is not a form's
      is_list(params["table_rows"]) ->
        {params, target}

      Enum.any?(~w(table_rows drop_table_row_ids known_table_rows), &is_map_key(params, &1)) ->
        settle_rows(params, target, rows, session)

      # no table on the page yet: a cast leaves the saved rows alone, not the new
      Enum.any?(rows, &is_nil(&1.data.id)) ->
        settle_rows(params, target, rows, session)

      true ->
        {params, target}
    end
  end

  # A row goes by its place in `rows`, or `{:new, index}` when it is not there
  defp settle_rows(params, target, rows, session) do
    places = places(rows)
    posted = for {index, row} <- posted(params), do: {index, row, place(row, places) || {:new, index}}
    dropped = List.wrap(params["drop_table_row_ids"])
    shown = for {index, row, at} <- posted, index not in dropped, not gone?(row, at), do: {at, posted_row(row, at, rows)}
    known = known_elsewhere(params, session)

    here = places_here(rows, posted, shown, known)
    shown_places = Enum.map(shown, &elem(&1, 0))
    moved? = dragged?(posted) or moved?(posted, known)
    order = if moved?, do: weave(shown_places, here), else: weave(here, shown_places)

    {put_rows(params, order, Map.new(shown), rows), put_target(target, posted, order)}
  end

  defp put_rows(params, order, shown, rows) do
    table_rows =
      for {at, index} <- Enum.with_index(order),
          into: %{},
          do: {to_string(index), shown[at] || Ops.snapshot_params(Enum.at(rows, at))}

    indexes = Enum.map(0..(length(order) - 1)//1, &to_string/1)

    params
    |> Map.delete("drop_table_row_ids")
    |> Map.merge(%{"table_rows" => table_rows, "sort_table_row_ids" => indexes})
  end

  # A row with an id that no row has was saved, and is deleted
  defp gone?(row, {:new, _index}), do: row["id"] not in [nil, ""]
  defp gone?(_row, _at), do: false

  # What the form knew, when it shows another edit session than `session`
  defp known_elsewhere(params, session) do
    if params["table_rows_session"] == to_string(session), do: [], else: String.split(params["known_table_rows"] || "")
  end

  # The rows that stay: the ones the browser shows, and the ones it left out
  # without having removed them
  defp places_here(rows, posted, shown, known) do
    kept = MapSet.new(shown, &elem(&1, 0))
    seen = MapSet.new(posted, &elem(&1, 2))
    for {row, at} <- Enum.with_index(rows), at in kept or not (at in seen or known?(row, known)), do: at
  end

  # The rows the browser posted by index, in the order it has them
  defp posted(params) do
    rows = if is_map(params["table_rows"]), do: params["table_rows"], else: %{}
    indexes = Enum.sort_by(Map.keys(rows), &Integer.parse/1)
    order = params["sort_table_row_ids"] || indexes
    for index <- Enum.uniq(order ++ indexes), row = rows[index], do: {index, row}
  end

  # The server numbers the rows it renders in their order
  defp dragged?(posted) do
    indexes = Enum.map(posted, &(&1 |> elem(0) |> Integer.parse()))
    indexes != Enum.sort(indexes)
  end

  # Whether the form shows its saved rows in another order than they had
  defp moved?(posted, known) do
    shown = for {_index, %{"id" => id}, _at} <- posted, "id-#{id}" in known, do: "id-#{id}"
    shown != Enum.filter(known, &(&1 in shown))
  end

  defp known?(%{data: %{id: id}} = row, known), do: "id-#{id}" in known or "row-#{sync_uid(row)}" in known

  # `rows` in their order, each that only `others` has after the one it follows there
  defp weave(rows, others) do
    {order, _before} =
      Enum.reduce(others, {rows, nil}, fn row, {order, before} ->
        at = if before, do: Enum.find_index(order, &(&1 == before)) + 1, else: 0
        {if(row in rows, do: order, else: List.insert_at(order, at, row)), row}
      end)

    order
  end

  # The input the event names, by the index its row has now
  defp put_target(target, posted, order) when is_list(target) do
    with {path, ["table_rows", index | rest]} <- Enum.split_while(target, &(&1 != "table_rows")),
         {_index, _row, at} <- List.keyfind(posted, index, 0) do
      now = Enum.find_index(order, &(&1 == at))
      path ++ ["table_rows", if(now, do: to_string(now), else: "removed") | rest]
    else
      _ -> target
    end
  end

  defp put_target(target, _posted, _order), do: target

  # What the browser has of a row: nothing when it has another database row,
  # whose cells it posts by ids that are gone
  defp posted_row(params, {:new, _index}, _rows), do: params

  defp posted_row(params, at, rows) do
    %{data: %{id: id} = data} = Enum.at(rows, at)

    cond do
      to_string(params["id"]) == to_string(id) -> params
      params["id"] in [nil, ""] -> put_saved_ids(params, data)
      true -> nil
    end
  end

  defp put_saved_ids(params, %{id: id, vars: cells}) when is_list(cells) do
    ids = for {key, [%{id: id}]} <- Enum.group_by(cells, & &1.key), into: %{}, do: {key, to_string(id)}
    params |> Map.put("id", to_string(id)) |> Map.update("vars", %{}, &put_cell_ids(&1, ids))
  end

  defp put_saved_ids(params, _row), do: params

  defp put_cell_ids(%{} = cells, ids) do
    Map.new(cells, fn
      {index, %{"key" => key} = cell} when is_map_key(ids, key) -> {index, Map.put(cell, "id", ids[key])}
      cell -> cell
    end)
  end

  defp put_cell_ids(cells, _ids), do: cells
end

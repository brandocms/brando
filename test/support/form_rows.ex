defmodule Brando.Test.FormRows do
  @moduledoc """
  What an entry form's browser sends of the rows in its lists. `params` are
  those of the whole form (`Brando.LiveCase.form_params/2`), and a path starts
  with the form's name. A row in it is told by its place on the page
  (`["tour", "stops", "1", "label"]`), whatever its inputs are named by: a
  subform's rows go by their number, which they keep when they are moved.
  """

  alias Brando.EditSession.Rows
  alias BrandoAdmin.Components.Form.Input.SubformHelpers

  @doc "The rows of the list `field` of `owner`, the entry's params or a row's, as the page shows them."
  def rows(owner, field), do: for(index <- indexes(owner, field), do: owner[field][index])

  @doc "`path` as the names of the inputs have it."
  def input_path(params, [root | path]), do: [root | indexed(params[root] || %{}, path)]

  @doc "What the input at `path` holds."
  def value(params, path), do: get_in(params, input_path(params, path))

  @doc """
  The event of a change to the input at `path`. Of the rows it has those the
  input is in (`assets/src/hooks/Form/oneInput.js`).
  """
  def change(params, path, value) do
    path = input_path(params, path)
    # A one-to-one row that has been cleared has no inputs until it is started again
    params |> put_in(Enum.map(path, &Access.key(&1, %{})), value) |> one_input(path) |> Map.put("_target", path)
  end

  @doc "The event of the remove button in the row at `place` of the list at `path`."
  def remove(params, [root, field], place) do
    [_, _, index] = row = input_path(params, [root, field, to_string(place)])
    target = [root, control(params[root], "drop", field)]
    params |> put_in(target, [index, ""]) |> one_input(row) |> Map.put("_target", target)
  end

  @doc """
  The event of a drag in the list at `path`. `order` has the places the rows had, and
  `dragged` the place of each that was dragged, which that says unless one was dragged
  back. The page says both, by the rows' keys (`assets/src/hooks/shared/sorted.js`).
  """
  def reorder(params, [root, field], order, dragged \\ nil) do
    indexes = indexes(params[root], field)
    sort = control(params[root], "sort", field)
    target = [root, sort]
    drawn = for index <- indexes, do: SubformHelpers.param_key(params[root][field][index])
    dragged = dragged || for {place, _after} <- Rows.moves(Enum.sort(order), order), do: place
    said = %{order: drawn, moved: for(place <- dragged, do: Enum.at(drawn, place))}

    params
    |> put_in(target, Enum.map(order, &Enum.at(indexes, &1)))
    |> put_in([root, "_drawn_#{sort}"], Jason.encode!(said))
    |> Map.update!(root, &without_values/1)
    |> Map.put("_target", target)
  end

  @doc """
  `params` with the one row of each list that the input at `path`, as the inputs are
  named, is in. A control beside the rows, as a component of the site's own can have it,
  sends them all.
  """
  def one_input(params, [root | path]) do
    if String.starts_with?(List.last(path), ["sort_", "drop_"]),
      do: params,
      else: Map.update!(params, root, &rows_around(&1, path))
  end

  defp rows_around(owner, path) do
    owner
    |> Enum.reject(fn {name, _} -> String.starts_with?(name, "sort_") end)
    |> Enum.flat_map(fn {name, value} ->
      case {rows?(value), path} do
        {true, [^name, index | path]} -> [{name, Map.new(Map.take(value, [index]), &around(&1, path))}]
        {true, _} -> []
        {false, _} -> [{name, value}]
      end
    end)
    |> Map.new()
  end

  defp around({index, row}, path), do: {index, rows_around(row, path)}

  # Which rows there are
  defp without_values(owner) do
    Map.new(owner, fn {name, value} ->
      if rows?(value),
        do: {name, Map.new(value, fn {index, row} -> {index, Map.take(row, ~w(id _key _persistent_id))} end)},
        else: {name, value}
    end)
  end

  # A row says which it is, by its id or its key
  defp rows?(%{} = value), do: value != %{} and Enum.all?(value, fn {_, row} -> is_map(row) and named?(row) end)
  defp rows?(_), do: false
  defp named?(row), do: row["id"] not in [nil, ""] or is_map_key(row, "_key")

  defp indexed(owner, [field, place | path] = whole) when is_map_key(owner, field) do
    with {place, ""} <- Integer.parse(place),
         index when index != nil <- owner |> indexes(field) |> Enum.at(place) do
      [field, index | indexed(owner[field][index], path)]
    else
      _ -> whole
    end
  end

  defp indexed(_, path), do: path

  # What the inputs of a list's rows are named by, in the order of its sort param
  defp indexes(owner, field) do
    rows = if is_map(owner[field]), do: for({index, %{}} <- owner[field], index =~ ~r/^\d+$/, do: index), else: []
    order = List.wrap(owner[control(owner, "sort", field)])
    Enum.filter(order, &(&1 in rows)) ++ Enum.sort_by(rows -- order, &String.to_integer/1)
  end

  # A list's params are called after it: `sort_stop_ids`, `sort_sections_ids`
  defp control(owner, kind, field) do
    singular = field |> String.replace_suffix("ies", "y") |> String.replace_suffix("s", "")
    Enum.find(Map.keys(owner), &(&1 in ["#{kind}_#{field}_ids", "#{kind}_#{singular}_ids"]))
  end
end

defmodule Brando.Test.FormRows do
  @moduledoc """
  What an entry form's browser sends of the rows in its lists. `params` are
  those of the whole form (`Brando.LiveCase.form_params/2`), and a path starts
  with the form's name: `["tour", "stops", "1", "label"]`.
  """

  @doc """
  `params` as the browser sends them when the input at `path` changes: of the
  rows, those it is in (`assets/src/hooks/Form/oneInput.js`). A remove button
  is in the row it takes out. A sort or drop param that isn't, as a component
  of the site's own can have it, sends them all.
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

  @doc "`params` as the browser sends them when a row has moved: which rows there are, without their values."
  def new_order(params, root) do
    Map.update!(params, root, fn owner ->
      Map.new(owner, fn {name, value} ->
        if rows?(value), do: {name, Map.new(value, &identity/1)}, else: {name, value}
      end)
    end)
  end

  defp identity({index, row}), do: {index, Map.take(row, ~w(id _key _persistent_id))}

  # A row says which it is, by its id or its key
  defp rows?(%{} = value), do: value != %{} and Enum.all?(value, fn {_, row} -> is_map(row) and named?(row) end)
  defp rows?(_), do: false
  defp named?(row), do: row["id"] not in [nil, ""] or is_map_key(row, "_key")
end

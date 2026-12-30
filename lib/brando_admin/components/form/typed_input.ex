defmodule BrandoAdmin.Components.Form.TypedInput do
  @moduledoc """
  An input of a page that has it from its editor and hasn't heard that it is
  stored, as `assets/src/Presence/unstored.js` sends it when the page is back:

    * `:form` — `:main`, or the uid of a block, with its block field in `:field`;
    * `:path` — its name without the form's: `["quotes", "0", "text"]`;
    * `:rows` — the rows it is in, from the outside in: their keys in the
      entry's form, and in a block every name the page has for each;
    * `:value` — as the form would send it;
    * `:list` — for a list's order or the rows taken out of it, whose value is
      positions: `{field, keys}`, the rows as the page had drawn them;
    * `:follows` — the slugs beside it that the page made from it, by their
      field: they have no typing of their own, and go with their source;
    * `:stamp` — which input of the page it is, so that one that did arrive is
      not taken twice;
    * `:key` — what the page calls it;
    * `:sent` — all of it as the page sent it, which is how it gets it back.
  """

  alias Brando.EditSession.Rows, as: Registers
  alias BrandoAdmin.Components.Form.Drafts
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.SharedText

  @doc """
  One input as the page sent it, in a list: empty when it is none. `singular`
  is the name of the entry's form. One with another name is not the entry's.
  """
  def read(%{"form" => form, "name" => name, "value" => value, "key" => key} = input, singular)
      when is_binary(form) and is_binary(name) and is_binary(key) and (is_binary(value) or is_list(value)) do
    with %{stream: _, sequence: _} = stamp <- SharedText.identity(%{"__entry_operation" => input["stamp"]}),
         [root | [_ | _] = path] <- Drafts.name_path(name),
         true <- root in if(form == "main", do: [singular], else: ["entry_block", "child_block"]) do
      form = if form == "main", do: :main, else: form
      stamp = Map.put(stamp, :again, true)
      typed = %{form: form, field: input["field"], path: path, rows: input["rows"], value: value, stamp: stamp, key: key}
      [Map.merge(typed, %{follows: follows(input["follows"]), list: list(input), sent: input})]
    else
      _ -> []
    end
  end

  def read(_input, _singular), do: []

  defp list(%{"list" => field, "drawn" => keys}) when is_binary(field) and is_list(keys), do: {field, keys}
  defp list(_input), do: nil

  defp follows(%{} = slugs) do
    for {name, value} <- slugs,
        is_binary(name),
        is_binary(value),
        [_form, _ | _] = path <- [Drafts.name_path(name)],
        into: %{},
        do: {List.last(path), value}
  end

  defp follows(_none), do: %{}

  @doc "The event the page would have sent for it, in the form `singular`: this input alone, in its rows."
  def event(%{path: path, value: value, stamp: stamp} = input, singular) do
    rows = if is_list(input.rows), do: input.rows, else: []
    target = [singular | path]

    %{
      "_target" => target,
      "__entry_operation" => "#{stamp.stream}:#{stamp.sequence}",
      singular =>
        path
        |> params(rows, value)
        |> put_slugs(Enum.drop(path, -1), input.follows)
        |> put_list(Enum.drop(path, -1), input.list)
    }
  end

  defp put_list(params, _above, nil), do: params

  defp put_list(params, above, {field, keys}) do
    rows = for {key, index} <- Enum.with_index(keys), into: %{}, do: {to_string(index), %{Rows.key_param() => key}}
    put_in(params, above ++ [field], rows)
  end

  defp put_slugs(params, above, slugs),
    do: Enum.reduce(slugs, params, fn {name, value}, params -> put_in(params, above ++ [name], value) end)

  # An index names the row whose key comes along
  defp params([], _rows, value), do: value

  defp params([step | rest], [key | rows] = keys, value) do
    if index?(step) do
      row = params(rest, rows, value)
      %{step => if(is_map(row) and is_binary(key), do: Map.put(row, Rows.key_param(), key), else: row)}
    else
      %{step => params(rest, keys, value)}
    end
  end

  defp params([step | rest], [], value), do: %{step => params(rest, [], value)}

  defp index?(step), do: match?({_, ""}, Integer.parse(step))

  @doc "Its address in the entry (`Brando.EditSession.Recovery`), nil for one in a row without a key."
  def address(%{list: {field, _keys}, path: path, rows: rows}) when is_list(rows),
    do: ["rows", "order" | in_rows(Enum.drop(path, -1), rows)] ++ [field]

  def address(%{path: path, rows: rows}) do
    cond do
      not Enum.any?(path, &index?/1) -> path
      is_list(rows) and length(rows) == Enum.count(path, &index?/1) -> ["rows", "leaf" | in_rows(path, rows)]
      true -> nil
    end
  end

  defp in_rows([], _rows), do: []

  defp in_rows([step | rest], [key | keys] = rows),
    do: if(index?(step), do: [key | in_rows(rest, keys)], else: [step | in_rows(rest, rows)])

  defp in_rows(path, []), do: path

  @doc "What it did, `{address, value}` each, as a draft keeps it. Empty for one that has no address."
  def edits(%{list: {_field, keys}, value: positions} = input) do
    ["rows", "order" | list] = order = address(input)

    case list_change(keys, positions, input) do
      {:order, rows} -> [{order, %{"moves" => for({row, anchor} <- Registers.moves(keys, rows), do: [row, anchor])}}]
      {:without, rows} -> for(row <- rows, do: {["rows", "member" | list] ++ [row], %{"op" => "remove"}})
    end
  end

  def edits(input) do
    case address(input) do
      [_ | _] = address -> [{address, stored_value(input)}]
      nil -> []
    end
  end

  @doc "The rows a change of a list leaves, by their keys: `{list, the rows it leaves, the rows it was drawn with}`."
  @spec rows_left(map()) :: {String.t(), [String.t()], [String.t()]}
  def rows_left(%{list: {field, keys}, value: positions} = input) do
    case list_change(keys, positions, input) do
      {:order, rows} -> {field, rows, keys}
      {:without, rows} -> {field, keys -- rows, keys}
    end
  end

  defp list_change(keys, positions, input) do
    chosen = for position <- List.wrap(positions), key = position(keys, position), do: key
    {if(String.starts_with?(List.last(input.path), "sort_"), do: :order, else: :without), chosen}
  end

  defp position(keys, position) do
    case Integer.parse(to_string(position)) do
      {index, ""} -> Enum.at(keys, index)
      _ -> nil
    end
  end

  defp stored_value(%{path: path, value: value}) do
    case path |> Enum.reverse() |> Enum.take_while(&(not index?(&1))) |> Enum.reverse() do
      [column] -> %{column => value}
      [column, language | _] -> %{column => %{language => value}}
    end
  end
end

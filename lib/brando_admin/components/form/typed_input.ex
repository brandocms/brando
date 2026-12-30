defmodule BrandoAdmin.Components.Form.TypedInput do
  @moduledoc """
  An input of a page that has it from its editor and hasn't heard that it is
  stored, as `assets/src/Presence/unstored.js` sends it when the page is back:

    * `:form` — `:main`, or the uid of a block, with its block field in `:field`;
    * `:path` — its name without the form's: `["quotes", "0", "text"]`;
    * `:rows` — the rows it is in, from the outside in: their keys in the
      entry's form, and in a block every name the page has for each;
    * `:value` — as the form would send it;
    * `:list` — for a list's order or the rows taken out of it. In the entry's
      form `{field, moves}`, each row that was moved with the one it is after now
      (`[row, after]`), or `{field, row}`, the one that is taken out. In a block
      `{field, keys}`, the rows as the page had drawn them, and the value is
      positions among those;
    * `:follows` — the slugs beside it that the page made from it, by their
      field: they have no typing of their own, and go with their source;
    * `:stamp` — which input of the page it is, so that one that did arrive is
      not taken twice;
    * `:key` — what the page calls it;
    * `:of` — what it was typed in, when that isn't what the form shows
      (`Drafts.keep_apart/2`). The page sends the ID of the `entry` it was in when
      its form went on to another;
    * `:sent` — all of it as the page sent it, which is how it gets it back.
  """

  alias Brando.Drafts.Params
  alias Brando.EditSession.Rows, as: Registers
  alias Brando.Forms.Field
  alias BrandoAdmin.Components.Form.Drafts
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Grants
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
      [Map.merge(typed, %{follows: follows(input["follows"]), list: list(input), of: nil, sent: input})]
    else
      _ -> []
    end
  end

  def read(_input, _singular), do: []

  defp list(%{"list" => field, "drawn" => keys}) when is_binary(field) and is_list(keys), do: {field, keys}
  defp list(%{"list" => field, "taken" => row}) when is_binary(field), do: {field, row}

  # The other rows are where they are by now: only what was dragged is moved
  defp list(%{"list" => field, "order" => order, "moved" => moved})
       when is_binary(field) and is_list(order) and is_list(moved) do
    {field, for([above, row] <- Enum.chunk_every([nil | order], 2, 1, :discard), row in moved, do: [row, above])}
  end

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
    }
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

  @doc """
  Inputs in the order they were typed in. An option is told by the value it had, so
  what was typed in one after its value goes by the new one.
  """
  def in_order(inputs) do
    inputs |> Enum.sort_by(& &1.stamp.sequence) |> Enum.map_reduce(%{}, &by_new_value/2) |> elem(0)
  end

  # `values` has what each option's value was typed to, by the rows it is in
  defp by_new_value(%{path: path, rows: [_ | _] = rows} = input, values) do
    renamed? = match?(["option_rows", _, "value"], Enum.take(path, -3))
    now = if value = values[rows], do: Enum.drop(rows, -1) ++ [value], else: rows
    {%{input | rows: now}, if(renamed?, do: Map.put(values, rows, input.value), else: values)}
  end

  defp by_new_value(input, values), do: {input, values}

  # What a row is called that the page has no key for: no row has this name
  @nameless "nameless-"

  @doc """
  `input`, one of the entry's form, where it is in the entry now: `source` is the
  form's changeset, and `ctx` reads its rows (`EntryRows.context/2`). It has:

    * `:address` — as a draft has it (`Brando.EditSession.Recovery`);
    * `:named?` — whether the page has the key of every row it is in. Rows are
      drawn by position, so where the others are can't be told. Such an input is
      addressed to a row that isn't there, as text whose row is gone. An item of a
      list that is one value has its place alone, and is kept in that;
    * `:column?` — whether the entry can be asked for its value. A list of picked
      entries is no column, nor an input that a row's own changeset makes fields of.

  A one-to-one field has one row, whose key the page needn't have. One of the
  inputs that make up a value, such as each day's hours, is that value: as it is
  now, with this input changed.

  An option of a form builder's field has no key. The page tells it by the value it
  had, and it is `:named?` when the field still has one with that value.
  """
  def place(%{path: path, rows: rows} = input, ctx, source) do
    keys = if is_list(rows) and length(rows) == Enum.count(path, &index?/1), do: rows, else: []
    {above, fields, path} = through(ctx, [], Map.keys(ctx.grants.lists), path, keys)
    known = %{named?: not Enum.any?(above, &nameless?/1), column?: is_nil(known(fields, hd(path)))}
    input |> Map.merge(known) |> put_address({ctx, source}, above, path)
  end

  # The rows a path runs through, as a list's address has them, the lists in the
  # last one, and the rest of the path
  defp through(ctx, above, fields, [name | rest] = path, keys) do
    field = known(fields, name)
    list = above ++ [field]
    spec = field && Rows.spec(ctx, list)

    case {spec, rest} do
      {%{cardinality: :one}, [_ | _]} ->
        through(ctx, list ++ [only_row(ctx, list)], Grants.nested(spec), rest, keys)

      {%{cardinality: :many}, [index, _ | _]} ->
        {key, keys} = List.pop_at(keys, 0)
        key = if is_binary(key), do: key, else: @nameless <> index
        through(ctx, list ++ [key], Grants.nested(spec), tl(rest), keys)

      _ ->
        {above, fields, path}
    end
  end

  defp only_row(ctx, list) do
    case Rows.rows(ctx, list) do
      [{key, _stored} | _] -> key
      [] -> Rows.implicit_key(ctx, list)
    end
  end

  defp nameless?(step), do: is_binary(step) and String.starts_with?(step, @nameless)
  defp known(names, name), do: Enum.find(names, &(Atom.to_string(&1) == name))

  defp put_address(%{list: {field, _keys}} = input, _now, above, _path),
    do: Map.put(input, :address, ["rows", "order" | names(above)] ++ [field])

  defp put_address(input, {_ctx, %{data: %schema{}} = source}, [], [name | part] = path) do
    field = known(schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields), name)

    if part == [] or is_nil(field) or Registers.keyed?(schema, field),
      do: Map.put(input, :address, path),
      else: whole(input, [name], source |> Ecto.Changeset.get_field(field) |> Params.snapshot(), part)
  end

  defp put_address(input, {ctx, _source}, above, [name | part]) do
    {list, [row]} = Enum.split(above, -1)
    spec = Rows.spec(ctx, list)
    column = known(spec.columns, name)
    address = ["rows", "leaf" | names(above)] ++ [name]
    held = List.keyfind(Rows.rows(ctx, list), Registers.canonical_row(list, row, ctx.names), 0) || {row, nil}

    cond do
      spec.schema == Field and name == "option_rows" and input.named? ->
        option(input, &Rows.value(ctx, list, held, &1), ["rows", "leaf" | names(above)], part)

      is_nil(column) ->
        Map.merge(input, %{address: address, column?: false})

      part == [] ->
        Map.put(input, :address, address)

      Registers.keyed?(spec.schema, column) ->
        Map.put(input, :address, address ++ Enum.take(part, 1))

      true ->
        whole(input, address, Rows.value(ctx, list, held, column), part)
    end
  end

  defp whole(input, address, value, part) do
    typed = input.value
    path = Enum.drop(input.path, -length(part))
    # An index in a value says nothing more of an item than its place either
    named? = input.named? and not Enum.any?(part, &index?/1)

    put_change(%{input | path: path, named?: named?}, [{address, value}], fn [value] -> [put_part(value, part, typed)] end)
  end

  # The field's changeset makes two columns of its options (`Brando.Forms.Field.Normalize`),
  # and takes them all as rows. One that is gone comes last.
  defp option(input, column, row, [_index, name]) do
    was = List.last(input.rows)
    typed = input.value
    values = column.(:option_values) || []

    change = fn [values, labels] ->
      options =
        for value <- Enum.uniq(values ++ [was]),
            {value, _label} = option <- [typed_option({value, (labels || %{})[value] || ""}, was, name, typed)],
            value != "",
            do: option

      [Enum.map(options, &elem(&1, 0)), Map.new(options)]
    end

    columns = [{row ++ ["option_values"], values}, {row ++ ["option_labels"], column.(:option_labels)}]
    %{changed: [{_, left}, {_, labels}]} = input = put_change(input, columns, change)

    rows =
      for {value, index} <- Enum.with_index(left), do: {to_string(index), %{"value" => value, "label" => labels[value]}}

    Map.merge(input, %{
      address: row ++ ["option_" <> name <> "s"],
      path: Enum.drop(input.path, -2),
      value: Map.new(rows),
      follows: Map.put(input.follows, "option_rows_present", "1"),
      named?: was in values,
      column?: false
    })
  end

  defp typed_option({was, label}, was, "value", typed), do: {typed, label}
  defp typed_option({was, _label}, was, _name, typed), do: {was, typed}
  defp typed_option(option, _was, _name, _typed), do: option

  # `held` is what each address has, and `change` what the input makes of that
  defp put_change(input, held, change) do
    changed = Enum.zip(Enum.map(held, &elem(&1, 0)), change.(Enum.map(held, &elem(&1, 1))))
    [{address, value} | _] = changed
    Map.merge(input, %{address: address, value: value, held: held, change: change, changed: changed})
  end

  @doc """
  An input that is a part of a value, when earlier ones have made `earlier` of what
  its addresses have, `%{address => value}`: it changes that. `:changed` has the
  values then.
  """
  def on(%{change: change, held: held} = input, earlier) do
    now = for {address, value} <- held, do: Map.get(earlier, address, value)
    %{input | changed: Enum.zip(Enum.map(held, &elem(&1, 0)), change.(now))}
  end

  defp put_part(_whole, [], value), do: value

  defp put_part(whole, [step | rest], value) do
    if index?(step) and (is_list(whole) or is_nil(whole)) do
      {before, items} = Enum.split(whole || [], String.to_integer(step))
      before ++ [put_part(List.first(items), rest, value) | Enum.drop(items, 1)]
    else
      whole = if is_map(whole), do: whole, else: %{}
      Map.put(whole, step, put_part(whole[step], rest, value))
    end
  end

  defp names(steps), do: Enum.map(steps, &to_string/1)

  @doc "What an input that has its place (`place/3`) did, `{address, value}` each, as a draft keeps it."
  def edits(%{list: {_field, moves}, address: order}) when is_list(moves), do: [{order, %{"moves" => moves}}]

  def edits(%{list: {_field, row}, address: ["rows", "order" | list]}) when is_binary(row),
    do: [{["rows", "member" | list] ++ [row], %{"op" => "remove"}}]

  def edits(%{list: {_field, _nothing}}), do: []
  def edits(%{changed: [value]}), do: [edit(value)]
  def edits(%{changed: changed, held: held}), do: Enum.map(changed -- held, &edit/1)
  def edits(%{address: address, value: value}), do: [edit({address, value})]

  defp edit({["rows", "leaf" | path] = address, value}) do
    {_row, column} = Enum.split(path, if(rem(length(path), 2) == 1, do: -1, else: -2))
    {address, stored_value(column, value)}
  end

  defp edit({address, value}), do: {address, stored_value(address, value)}

  defp stored_value([column], value), do: %{column => value}
  defp stored_value([column, language | _], value), do: %{column => %{language => value}}

  @doc """
  The rows a change of a list in a block leaves, by their keys: `{list, the rows it
  leaves, the rows it was drawn with}`.
  """
  @spec rows_left(map()) :: {String.t(), [String.t()], [String.t()]}
  def rows_left(%{list: {field, keys}, value: positions} = input) do
    chosen = for position <- List.wrap(positions), key = position(keys, position), do: key
    sorts? = String.starts_with?(List.last(input.path), "sort_")
    {field, if(sorts?, do: chosen, else: keys -- chosen), keys}
  end

  defp position(keys, position) do
    case Integer.parse(to_string(position)) do
      {index, ""} -> Enum.at(keys, index)
      _ -> nil
    end
  end
end

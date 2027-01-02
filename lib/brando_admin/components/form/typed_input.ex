defmodule BrandoAdmin.Components.Form.TypedInput do
  @moduledoc """
  An input of a page that has it from its editor and hasn't heard that it is
  stored, as `assets/src/Presence/unstored.js` sends it when the page is back:

    * `:form` — `:main`, or the uid of a block, with its block field in `:field`;
    * `:path` — its name without the form's: `["quotes", "0", "text"]`;
    * `:rows` — the rows it is in, from the outside in: their keys in the
      entry's form, and in a block every name the page has for each;
    * `:value` — as the form would send it;
    * `:was` — what the page showed there before that (`shows?/2`), or nil when it
      doesn't say, as for the hidden input of a picker;
    * `:pushed` — what the page has sent from it since without an answer,
      `{stamp, value}` each, oldest first (`shown/2`);
    * `:list` — for a list's order or the rows taken out of it. In the entry's
      form `{field, moves}`, each row that was moved with the one it is after now
      (`[row, after]`), or `{field, row}`, the one that is taken out. In a block
      `{field, keys}`, the rows as the page had drawn them, and the value is
      positions among those;
    * `:holds` — for a row that is taken out, what each input in it had shown, as
      inputs of their own: a colleague can have typed in one since;
    * `:follows` — the slugs beside it that the page made from it, by their
      field: they have no typing of their own, and go with their source;
    * `:stamp` — which input of the page it is, so that one that did arrive is
      not taken twice;
    * `:key` — what the page calls it;
    * `:of` — what it was typed in, when that isn't what the form shows
      (`Drafts.keep_apart/2`). The page sends the ID of the `entry` it was in when
      its form went on to another;
    * `:page` — what its page called its draft then, which says whether it showed
      the entry or a working copy (`Drafts.shows?/2`);
    * `:over` — for one that a colleague's change stays in the place of, what its page
      shows there from now on (`over/2`);
    * `:here` — typed while the page was there, and not without a connection;
    * `:sent` — all of it as the page sent it, which is how it gets it back: a list,
      with the value and the label of a form builder's option when both were typed.
  """

  import Bitwise, only: [bxor: 2]

  alias Brando.Drafts.Params
  alias Brando.EditSession.Rows, as: Registers
  alias Brando.Forms.Field
  alias BrandoAdmin.Components.Form.Drafts
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.SharedText

  @doc """
  One input as the page sent it, in a list: empty when it is none. `singular`
  is the name of the entry's form. One with another name is not the entry's. An input
  says what its page called its draft (`"draft"`), or it is `page`.
  """
  def read(%{"form" => form, "name" => name, "value" => value, "key" => key} = input, singular, page)
      when is_binary(form) and is_binary(name) and is_binary(key) and (is_binary(value) or is_list(value)) do
    with %{stream: _, sequence: _} = stamp <- SharedText.identity(%{"__entry_operation" => input["stamp"]}),
         [root | [_ | _] = path] <- Drafts.name_path(name),
         true <- root in if(form == "main", do: [singular], else: ["entry_block", "child_block"]) do
      form = if form == "main", do: :main, else: form
      stamp = Map.put(stamp, :again, true)
      typed = %{form: form, field: input["field"], path: path, rows: input["rows"], value: value, stamp: stamp, key: key}

      typed =
        Map.merge(typed, %{
          follows: follows(input["follows"]),
          list: list(input),
          of: nil,
          here: input["here"] == true,
          page: page(input, page),
          was: was(input["was"]),
          pushed: pushed(input["pushed"]),
          sent: [input]
        })

      [Map.put(typed, :holds, holds(input["holds"], typed))]
    else
      _ -> []
    end
  end

  def read(_input, _singular, _page), do: []

  @doc """
  What an event says of the texts that were typed in it (`says` in
  `assets/src/Presence/unstored.js`), as a page that is back would send them
  (`"unstored"`), or nil when it says nothing. The event of a form has the value itself.
  """
  def unstored(%{"typed" => [_ | _] = inputs} = params) do
    inputs = for input <- inputs, do: Map.put(input, "here", true)
    %{"inputs" => inputs, "push" => SharedText.push_number(params), "part" => true}
  end

  def unstored(%{"__entry_typed" => %{"name" => name} = typed} = params) when is_binary(name) do
    value = name |> Drafts.name_path() |> Enum.reduce(params, &if(is_map(&2), do: &2[&1]))
    unstored(%{"typed" => [Map.put(typed, "value", value)], "__entry_push" => params["__entry_push"]})
  end

  # A rich text's own push has it in the form
  def unstored(%{"__entry_typed" => typed} = params) when is_binary(typed) do
    case Jason.decode(typed) do
      {:ok, %{} = typed} -> unstored(%{params | "__entry_typed" => typed})
      _ -> nil
    end
  end

  def unstored(_params), do: nil

  defp holds(inputs, typed) when is_list(inputs) do
    for %{"name" => name} = input when is_binary(name) <- inputs, [_root | [_ | _] = path] <- [Drafts.name_path(name)] do
      said = %{was: was(input["was"]), pushed: pushed(input["pushed"])}
      Map.merge(typed, Map.merge(said, %{path: path, rows: input["rows"], list: nil, follows: %{}}))
    end
  end

  defp holds(_none, _typed), do: []

  defp was(%{"size" => size, "sum" => sum}) when is_integer(size) and is_integer(sum), do: %{size: size, sum: sum}
  defp was(value) when is_binary(value) or is_list(value), do: value
  defp was(_none), do: nil

  defp pushed(sent) when is_list(sent) do
    for [stamp, value] <- sent,
        %{stream: _, sequence: _} = stamp <- [SharedText.identity(%{"__entry_operation" => stamp})],
        do: {stamp, was(value)}
  end

  defp pushed(_none), do: []

  @doc """
  What the page has shown where `input` is, for `SharedText.changed_since/3`: the last of
  what it sent (`:pushed`) that was taken, which its editor had before them without the
  page hearing of it, or else what the server had drawn (`:was`). `had` gives the number
  of the last input that was taken of a page. And the last it sent: no draft may say
  that it was taken, as when there is none, or when the session died before it was stored.
  """
  @spec shown(map(), (String.t() -> non_neg_integer()) | nil) :: [term()]
  def shown(%{was: was, pushed: pushed}, had) do
    taken = for {%{stream: page, sequence: number}, value} <- pushed, had && number <= had.(page), do: value
    [List.last(taken, was) | for({_stamp, value} <- Enum.take(pushed, -1), do: value)]
  end

  @doc """
  Whether an input that has `value` shows what the page says it did (`:was`): a long
  text by its size and checksum (`print` in `assets/src/Presence/unstored.js`).
  """
  @spec shows?(term(), String.t() | list() | %{size: integer(), sum: integer()}) :: boolean()
  def shows?(value, %{size: size, sum: sum}) do
    text = displayed(value)
    is_binary(text) and byte_size(text) == size and checksum(text) == sum
  end

  def shows?(value, was), do: displayed(value) == displayed(was) or (value in [nil, false] and was == "false")

  @doc "`input` where a colleague's change stays, as `SharedText.changed_since/3` and the like have it."
  def over(input, {:by, _author, value}) do
    shown = displayed(value)
    # One that is a part of the value isn't told by all of that, and two aren't by one
    one? = not is_map_key(input, :change) or (is_map_key(input, :part) and match?([_], input.sent))
    Map.put(input, :over, if(is_binary(shown) and one?, do: shown))
  end

  @doc """
  What the page is told of the inputs it sent, once they have been taken: the key and stamp of
  each, and whether it has gone in as it was sent (`in?`). When it hasn't, somebody else's is
  there, and the page shows what it has been drawn with. It hears of its own when `apart` is
  in a draft.

  In the same answer as the change itself: a colleague's that comes after is drawn after it.
  """
  def answers(inputs, apart, in?) do
    apart = for {input, _edits} <- apart, %{"key" => key} <- input.sent, do: key

    for %{sent: sent, list: list} = input <- inputs,
        %{"key" => key, "stamp" => stamp} <- sent,
        key not in apart,
        do: [key, stamp, list != nil or in?.(input)]
  end

  @doc "A value as an input shows it, which is the same typed and stored."
  def displayed(nil), do: ""
  def displayed(value) when is_binary(value), do: String.replace(value, "\r\n", "\n")
  def displayed(value) when is_atom(value) or is_number(value), do: to_string(value)
  def displayed(values) when is_list(values), do: Enum.map(values, &displayed/1)

  def displayed(%{} = values) when not is_struct(values),
    do: Map.new(values, fn {key, value} -> {to_string(key), displayed(value)} end)

  def displayed(value), do: value

  # FNV-1a, of 32 bits
  defp checksum(text),
    do: for(<<byte <- text>>, reduce: 0x811C9DC5, do: (sum -> rem(bxor(sum, byte) * 0x01000193, 0x100000000)))

  defp page(%{"draft" => page}, _page), do: page
  defp page(_input, page), do: page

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
  Inputs in the order they were typed in. An option of a form builder's field has
  nothing to tell it by but its value, so what was typed in one goes as one input.
  `lists` are the entry's (`EntryRows.lists/1`).
  """
  def in_order(inputs, lists) do
    builders = for {name, %{schema: Field}} <- lists, do: Atom.to_string(name)
    {options, others} = inputs |> Enum.sort_by(& &1.stamp.sequence) |> Enum.split_with(&in_option?(&1, builders))

    options =
      for {_option, same} <- Enum.group_by(options, &{&1.of, &1.rows}),
          do: %{List.last(same) | sent: Enum.flat_map(same, & &1.sent)}

    Enum.sort_by(others ++ options, & &1.stamp.sequence)
  end

  defp in_option?(%{path: [list, _, "option_rows", _, _], rows: [_, _]}, builders), do: list in builders
  defp in_option?(_input, _builders), do: false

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
      entries is no column, nor an input that a row's own changeset makes fields of;
    * `:part` — of such a one, the address of the column that has what it shows, what is
      there now, and what the page had shown.

  A one-to-one field has one row, whose key the page needn't have. One of the
  inputs that make up a value, such as each day's hours, is that value: as it is
  now, with this input changed.

  An option of a form builder's field has no key. The page tells it by the value it
  had, and it is `:named?` when the field still has one with that value, and its new
  one is no other option's and not empty.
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
        option(input, &Rows.value(ctx, list, held, &1), ["rows", "leaf" | names(above)])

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

    # The value as the page had it, when only this part of it is another now
    had = &if is_binary(&1) or is_list(&1), do: put_part(value, part, &1)
    said = %{was: had.(input.was), pushed: for({stamp, value} <- input.pushed, do: {stamp, had.(value)})}

    put_change(Map.merge(input, Map.merge(said, %{path: path, named?: named?})), [{address, value}], fn [value] ->
      [{address, put_part(value, part, typed)}]
    end)
  end

  # The field's changeset makes two columns of its options (`Brando.Forms.Field.Normalize`),
  # and takes them all as rows
  defp option(input, column, row) do
    was = List.last(input.rows)
    typed = Map.new(input.sent, &{&1["name"] |> Drafts.name_path() |> List.last(), &1["value"]})
    values = column.(:option_values) || []
    named? = was in values and new_value(typed, was) not in ["" | values -- [was]]
    labels = column.(:option_labels) || %{}
    held = [{row ++ ["option_labels"], labels}, {row ++ ["option_values"], values}]
    input = if named?, do: put_label(input, row ++ ["option_labels"], labels[was]), else: input
    input = put_change(%{input | was: nil, pushed: []}, held, &options(&1, row, was, typed))

    rows =
      for [{_, labels}, {_, values}] <- [input.changed],
          {value, index} <- Enum.with_index(values),
          do: {to_string(index), %{"value" => value, "label" => labels[value]}}

    Map.merge(input, %{
      # An earlier change of it is in the row, but not while it is as it was
      address: if(was in values and not named?, do: beside(row, was), else: row) ++ ["option_labels"],
      path: Enum.drop(input.path, -2),
      value: Map.new(rows),
      follows: Map.put(input.follows, "option_rows_present", "1"),
      named?: named?,
      column?: false
    })
  end

  # Its value is as it was while there is one that has it. Its label can be another.
  defp put_label(input, address, label) do
    case Enum.find(input.sent, &(is_map_key(&1, "was") and label?(&1))) do
      nil -> input
      %{"was" => was} = sent -> Map.put(input, :part, {address, label, %{was: was(was), pushed: pushed(sent["pushed"])}})
    end
  end

  defp label?(%{"name" => name}), do: name |> Drafts.name_path() |> List.last() == "label"
  defp new_value(typed, was), do: String.trim(typed["value"] || was)
  defp beside(row, was), do: List.update_at(row, -1, &"#{@nameless}#{&1}-#{was}")

  # The options with what was typed in the one that was `was`, last when it is
  # gone. Its text can't be among them when its value is another option's, or none
  # beside a label: then it is by itself, in a row that isn't there.
  defp options([labels, values], row, was, typed) do
    new = new_value(typed, was)

    if new in (values -- [was]) or (new == "" and typed["label"] not in [nil, ""]) do
      by_itself(beside(row, was), if(new == "", do: was, else: new), typed)
    else
      among([labels, values], row, was, {new, typed["label"] || labels[was] || ""})
    end
  end

  defp by_itself(row, value, typed) do
    label = for %{"label" => label} <- [typed], do: {row ++ ["option_labels"], %{value => label}}
    label ++ [{row ++ ["option_values"], [value]}]
  end

  defp among([labels, values], row, was, option) do
    options =
      for value <- Enum.uniq(values ++ [was]),
          {value, _label} = option <- [if(value == was, do: option, else: {value, labels[value] || ""})],
          value != "",
          do: option

    [{row ++ ["option_labels"], Map.new(options)}, {row ++ ["option_values"], Enum.map(options, &elem(&1, 0))}]
  end

  # `held` is what each address has, and `change` what the input makes of that
  defp put_change(input, held, change) do
    [{address, value} | _] = changed = change.(Enum.map(held, &elem(&1, 1)))
    Map.merge(input, %{address: address, value: value, held: held, change: change, changed: changed})
  end

  @doc """
  An input that is a part of a value, when earlier ones have made `earlier` of what
  its addresses have, `%{address => value}`: it changes that. `:changed` has the
  values then.
  """
  def on(%{change: change, held: held} = input, earlier) do
    now = for {address, value} <- held, do: Map.get(earlier, address, value)
    %{input | changed: change.(now)}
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

  # What is typed again as it is has an edit too. A cleared option that is gone has none.
  def edits(%{changed: changed, held: held} = input),
    do: Enum.map(if(changed == held and not blank?(input), do: changed, else: changed -- held), &edit/1)

  def edits(%{address: address, value: value}), do: [edit({address, value})]

  defp edit({["rows", "leaf" | path] = address, value}) do
    {_row, column} = Enum.split(path, if(rem(length(path), 2) == 1, do: -1, else: -2))
    {address, stored_value(column, value)}
  end

  defp edit({address, value}), do: {address, stored_value(address, value)}

  defp stored_value([column], value), do: %{column => value}
  defp stored_value([column, language | _], value), do: %{column => %{language => value}}

  @doc "Whether nothing is in the input as the page has it. Any other has to have an edit (`edits/1`) to be stored."
  def blank?(%{sent: sent}), do: Enum.all?(sent, &(&1["value"] in ["", []]))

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

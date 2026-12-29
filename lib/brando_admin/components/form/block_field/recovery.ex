defmodule BrandoAdmin.Components.Form.BlockField.Recovery do
  @moduledoc """
  An account's own unsaved work in a block field, as the edit session has it
  stored (`Brando.EditSession.Recovery`) and as it is applied again.

  A block somebody has worked in is one edit at `["blocks", field, uid]`. Its
  value has what of the block is that account's (`Authors`):

    * `"inserted"` — the block, when it is theirs and not saved: whole, without
      the fields somebody else changed last. With `"parent"`, `"after"` and
      `"at"`, its place;
    * `"removed"` — they took a saved block out;
    * `"place"` — they moved it: `"parent"`, `"after"` and `"at"`;
    * `"fields"` — what they changed in it: each with its address (`"at"`),
      the `"value"`, the checksum of the saved value they changed (`"base"`)
      and, for a list, the names of the rows it had (`"was"`). Rows are named by
      identity, never by index;
    * `"module"` — whose definition the block follows.

  Text the session merged is in the work of everyone who has typed in it.

  The session has no rows, only their structure. What was saved is read by the
  editor who makes the change (`saved_parts/2`), and by whoever writes the rows
  next.

  Pure: the callers read the rows.
  """

  alias Brando.Content.IdentifierMetas
  alias Brando.Drafts.Params
  alias Brando.EditSession.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.OwnWork
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias BrandoAdmin.Components.Form.TypedInput

  @type saved :: %{optional(Ops.uid()) => %{module: map(), parts: %{optional([Authors.step()]) => map()}}}

  ## What is saved

  @doc """
  What the saved blocks in `rows` have where somebody has changed them, for the
  blocks and parts in `authors` (`Ops.authors/0`).
  """
  @spec saved_parts([struct()], Ops.authors()) :: saved()
  def saved_parts(_rows, authors) when authors == %{}, do: %{}

  def saved_parts(rows, authors) do
    for {uid, block} <- saved_blocks(rows, Map.keys(authors)), into: %{} do
      params = Ops.block_params(block)

      parts =
        for {[_ | _] = address, _operations} <- Authors.from_block(authors[uid]), into: %{} do
          value = saved_part(params, address)
          {address, %{base: checksum(address, value), was: row_names(value, address)}}
        end

      {uid, %{module: module(params), parts: parts}}
    end
  end

  defp saved_blocks(rows, uids) do
    uids = MapSet.new(uids)
    for entry_block <- rows, block <- tree(entry_block.block), MapSet.member?(uids, block.uid), do: {block.uid, block}
  end

  defp tree(%{children: [_ | _] = children} = block), do: [block | Enum.flat_map(children, &tree/1)]
  defp tree(block), do: [block]

  defp saved_part(params, address) do
    case Ops.fetch_part(params, address) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  # A list is told by its rows and their order; what is in them has addresses
  # of its own
  defp checksum(address, value) do
    case row_names(value, address) do
      nil -> Recovery.checksum(value)
      names -> Recovery.checksum(names)
    end
  end

  defp row_names([_ | _] = rows, address) do
    key = List.last(address)
    names = if is_binary(key), do: Enum.map(rows, &Ops.row_key(&1, key)), else: [:none]
    unless :none in names, do: Enum.map(rows, &Ops.identity_only(&1, key))
  end

  defp row_names(_value, _address), do: nil

  @doc "Whose definition the unsaved block `uid` follows."
  @spec module(Ops.t(), Ops.uid()) :: map()
  def module(%Ops{} = state, uid), do: state |> diff(uid) |> module()

  defp module(params), do: params |> Map.take(["module_id", "module_origin"]) |> Params.snapshot()

  ## What is stored of it

  @doc """
  The unsaved work in `state`, the session's of the block field `field`, for
  `Brando.EditSession.Recovery.plan/4`. `saved` is what `saved_parts/2` gave
  for its rows, `streams` the last input taken from each page in a block, by
  account and `stream/2`.
  """
  @spec work(atom() | String.t(), Ops.t(), saved(), (Ops.uid() -> map())) :: Recovery.work()
  def work(field, %Ops{authors: authors} = state, saved, streams \\ fn _uid -> %{} end) do
    for {uid, marks} <- authors, {author, _form} = account <- accounts(marks), reduce: %{} do
      work ->
        edit = edit(state, uid, marks, account, Map.get(saved, uid, %{module: nil, parts: %{}}))
        edit = %{edit | streams: for({{^author, stream}, sequence} <- streams.(uid), into: %{}, do: {stream, sequence})}
        address = ["blocks", to_string(field), uid]
        Map.update(work, account, %{address => edit}, &Map.put(&1, address, edit))
    end
  end

  @doc "The fields `op` sets: `{uid, address}`, named from the block."
  @spec changed(Ops.op()) :: [{Ops.uid(), [Authors.step()]}]
  def changed({:set_field, uid, path, _value, _rev}), do: [{uid, block_address(path)}]
  def changed({:set_fields, uid, changes, _rev}), do: for({path, _value} <- changes, do: {uid, block_address(path)})
  def changed(_op), do: []

  defp block_address(path) do
    case Authors.address(path) do
      ["block" | [_ | _] = address] -> address
      address -> address
    end
  end

  @doc "What a page's `stream` is called for the field at `address`, in the store too."
  @spec stream(String.t(), [Authors.step()]) :: String.t()
  def stream(stream, address), do: "#{stream} #{Jason.encode!(dump_address(address))}"

  defp accounts(marks) do
    for {_part, operations} <- marks, %{author_id: id} = operation when not is_nil(id) <- operations, uniq: true do
      {id, to_string(operation.form || :default)}
    end
  end

  defp edit(state, uid, marks, account, saved) do
    mine = Map.filter(marks, fn {_part, operations} -> by?(operations, account) end)
    whole? = is_map_key(mine, :inserted)
    placed = if whole? or is_map_key(mine, :place), do: place(state, uid)
    named = if whole?, do: marks, else: mine
    parts = for {part, operations} <- named, do: {part, Enum.map(operations, & &1.id)}

    %{
      mark: {parts, placed, Map.take(saved.parts, Map.keys(Authors.from_block(mine)))},
      streams: %{},
      read: fn -> {value(state, uid, marks, mine, placed, account, saved), nil, nil} end
    }
  end

  defp by?(operations, {author_id, form}),
    do: Enum.any?(operations, &(&1.author_id == author_id and to_string(&1.form || :default) == form))

  # The nearest block before it that will be there: saved, or as new as it is
  defp place(state, uid) do
    parent = state.parents[uid]
    siblings = if parent, do: Map.get(state.child_order, parent, []), else: state.order
    before = Enum.take_while(siblings, &(&1 != uid))
    account = state |> Ops.marks(uid) |> Map.get(:inserted, []) |> Enum.map(& &1.author_id)

    lasting? = fn other ->
      operations = state |> Ops.marks(other) |> Map.get(:inserted, [])
      operations == [] or Enum.any?(operations, &(&1.author_id in account))
    end

    %{"parent" => parent, "after" => before |> Enum.reverse() |> Enum.find(lasting?), "at" => length(before)}
  end

  defp value(state, uid, marks, mine, placed, account, saved) do
    diff = diff(state, uid)
    removed = if is_map_key(mine, :removed), do: %{"removed" => true}, else: %{}

    content =
      cond do
        is_map_key(mine, :inserted) and Ops.known?(state, uid) ->
          Map.put(placed, "inserted", whole(diff, uid, marks, account))

        Ops.known?(state, uid) ->
          place = if placed, do: %{"place" => placed}, else: %{}
          Map.put(place, "fields", fields({diff, uid, marks}, mine, account, saved.parts))

        true ->
          %{}
      end

    module = saved.module || module(diff)
    removed |> Map.merge(content) |> Map.put("module", module)
  end

  defp diff(state, uid) do
    diff = Map.get(state.diffs, uid, %{})
    if uid in state.order, do: diff["block"] || %{}, else: diff
  end

  # Without what somebody else has changed in it since. The blocks in it have
  # edits of their own.
  defp whole(diff, uid, marks, {author_id, _form}) do
    left = [{{:insert, uid, :end, %{"block" => diff |> Map.put("uid", uid) |> Map.delete("children")}}, %{uid => marks}}]
    [{{:insert, ^uid, _at, %{"block" => own}}, _mine}] = OwnWork.of(left, [], author_id)

    own
    |> Map.drop(["children", "rendered_html", "rendered_at"])
    |> Map.replace_lazy("identifier_metas", &plain_metas/1)
    |> Params.snapshot()
  end

  defp plain_metas({:merge, _changes} = metas), do: IdentifierMetas.merge(nil, metas)
  defp plain_metas(metas), do: metas

  defp fields({diff, uid, marks}, mine, account, saved) do
    mine = for {[_ | _] = address, _} <- Authors.from_block(mine), do: address
    added = Enum.filter(mine, &is_tuple(List.last(&1)))

    for address <- Enum.sort(mine),
        not Enum.any?(added, &Authors.under?(address, &1)),
        {:ok, value} <- [Ops.fetch_part(diff, address)],
        part = Map.get(saved, address, %{base: nil, was: nil}),
        own <- own({uid, address}, value, part.was, marks, account) do
      field = %{"at" => dump_address(address), "value" => dump(address, own), "base" => part.base}
      if part.was, do: Map.put(field, "was", part.was), else: field
    end
  end

  # A list is told by its rows. One that will be there only if its author's work
  # is applied too is left out. A row that was added is in a list of its own.
  defp own({uid, address}, value, was, marks, {author_id, _form}) do
    {last, above} = List.pop_at(address, -1)

    {last, value} =
      cond do
        is_tuple(last) -> {elem(last, 0), {:list, [], [value]}}
        row_names(value, address) != nil -> {last, {:list, was || [], value}}
        true -> {last, value}
      end

    left = [{{:set_field, uid, above |> Enum.map(&step_to/1) |> Kernel.++([last]), value, nil}, %{uid => marks}}]

    for {{:set_field, _uid, _path, own, _rev}, _mine} <- OwnWork.of(left, [], author_id),
        own = if(is_tuple(List.last(address)), do: added(own), else: own),
        own != nil,
        do: own
  end

  defp step_to({key, identity}), do: {:at, key, identity, []}
  defp step_to(key), do: key

  defp added({:list, _was, rows}), do: List.first(rows)

  defp dump(address, {:list, _was, rows}), do: Enum.map(rows, &Ops.identity_only(&1, List.last(address)))
  defp dump(["identifier_metas" | _], value), do: dump_metas(value)
  defp dump(_address, value), do: Params.snapshot(value)

  # What an editor took out of a selection's metas is no value of theirs
  defp dump_metas({kind, fields}) when kind in [:merge, :replace], do: %{to_string(kind) => dump_metas(fields)}
  defp dump_metas(%{} = fields), do: %{"set" => Map.new(fields, fn {key, value} -> {key, dump_metas(value)} end)}
  defp dump_metas(value), do: if(value == IdentifierMetas.removed(), do: %{"removed" => true}, else: %{"value" => value})

  defp load_metas(%{"merge" => fields}), do: {:merge, load_metas(fields)}
  defp load_metas(%{"replace" => fields}), do: IdentifierMetas.replaced(load_metas(fields))
  defp load_metas(%{"set" => fields}), do: Map.new(fields, fn {key, value} -> {key, load_metas(value)} end)
  defp load_metas(%{"removed" => true}), do: IdentifierMetas.removed()
  defp load_metas(%{"value" => value}), do: value

  defp dump_address(address) do
    Enum.map(address, fn
      {key, {name, value}} -> [key, name, value]
      key -> key
    end)
  end

  defp load_address(address) do
    Enum.map(address, fn
      [key, name, value] -> {key, {name, value}}
      key -> key
    end)
  end

  ## Typed in a page that is back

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
      row =
        for {name, value} <- names,
            row <- List.wrap(params[key]),
            Ops.same_item?(row, {name, value}),
            do: {{name, value}, row}

      case row do
        [{identity, row} | _] -> named(rest, rows, row, [{key, identity} | address])
        [] -> :error
      end
    else
      named([index | rest], [names | rows], step(params, key), [key | address])
    end
  end

  defp named([key | rest], rows, params, address), do: named(rest, rows, step(params, key), [key | address])
  defp named([], _rows, _params, _address), do: :error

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
      taken -> {:list, now, Enum.reject(now, fn row -> Enum.any?(taken, &Ops.same_row?(&1, row)) end)}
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

  @doc "The same input as an edit of a draft, for a value that can't go into the live block: `{address, value, streams}`."
  def apart(field, uid, address, input, params) do
    part = %{
      "at" => dump_address(address),
      "value" => input.value,
      "base" => checksum(address, saved_part(params, address))
    }

    value = %{"fields" => [part], "module" => module(params)}
    {["blocks", to_string(field), uid], value, %{stream(input.stamp.stream, address) => input.stamp.sequence}}
  end

  @doc "The same for an input of a block that isn't there, by the names the page has for its rows."
  def apart(field, uid, %{list: {list, _drawn}} = input) do
    value = %{"fields" => [input |> TypedInput.rows_left() |> rows_left(%{})], "module" => %{}}
    {["blocks", to_string(field), uid], value, %{stream(input.stamp.stream, [list]) => input.stamp.sequence}}
  end

  def apart(field, uid, input) do
    apart(field, uid, page_address(block_path(input.path), List.wrap(input.rows)), input, %{})
  end

  # A root's inputs are in its entry block's
  defp block_path(["block" | [_ | _] = path]), do: path
  defp block_path(path), do: path

  defp page_address([key, index | rest], [%{} = names | rows]) do
    with {_, ""} <- Integer.parse(index),
         name when name != nil <- Enum.find(~w(uid key sync_uid id image_id video_id), &is_map_key(names, &1)) do
      [{key, {name, names[name]}} | page_address(rest, rows)]
    else
      _ -> [key | page_address([index | rest], [names | rows])]
    end
  end

  defp page_address(path, _rows), do: path

  ## Applied again

  @doc """
  `values`, the work by block uid, without the media that is gone since: the
  block keeps what it has saved. `filter` is `Brando.Drafts.Media.filter_block/2`.
  Returns where it was in each block too.
  """
  @spec without_missing_media(%{optional(Ops.uid()) => map()}, [struct()], (struct() | nil, map() -> {map(), list()})) ::
          {%{optional(Ops.uid()) => map()}, [{Ops.uid(), {list(), atom()}}]}
  def without_missing_media(values, rows, filter) do
    saved = Map.new(saved_blocks(rows, Map.keys(values)))

    Enum.reduce(values, {values, []}, fn {uid, value}, {values, missing} ->
      {value, gone} = in_block(value, saved[uid], filter)
      {Map.put(values, uid, value), missing ++ Enum.map(gone, &{uid, &1})}
    end)
  end

  defp in_block(%{"inserted" => %{} = params} = value, _saved, filter) do
    {params, missing} = filter.(nil, params)
    {%{value | "inserted" => params}, missing}
  end

  defp in_block(%{"fields" => [_ | _] = fields} = value, %{} = saved, filter) do
    {_all, diff} = Enum.map_reduce(fields, %{}, &{&1, put_part(&2, load_address(&1["at"]), load(&1))})
    {filtered, missing} = filter.(saved, diff)
    stored = Ops.block_params(saved)
    fields = if missing == [], do: fields, else: Enum.flat_map(fields, &left(&1, diff, filtered, stored))
    {%{value | "fields" => fields}, missing}
  end

  defp in_block(value, _saved, _filter), do: {value, []}

  defp left(field, before, now, stored) do
    address = load_address(field["at"])

    case {Ops.fetch_part(before, address), Ops.fetch_part(now, address)} do
      {same, same} ->
        [field]

      {_, :error} ->
        []

      {_, {:ok, value}} ->
        if saved_part(stored, address) == value, do: [], else: [%{field | "value" => named(value, field)}]
    end
  end

  # The order of a list is the names of its rows
  defp named(rows, %{"was" => _, "at" => at}), do: Enum.map(rows, &Ops.identity_only(&1, List.last(at)))
  defp named(value, _field), do: value

  @doc """
  The ops that make the work in `values`, by block uid, again on `now`, what the
  field holds, given its saved `rows`: `{uid, op}` in the order they apply, and
  the blocks some of whose work has no place any more. That stays with its
  author to look at: a block that is gone is not made again, nor put anywhere
  else.

  `:moved` gives what a child goes to another parent as
  (`BlockField.moved_child/4`). With `unasked: true`, for an editor who hasn't been asked, what somebody has
  changed or saved since is left as it is too.
  """
  @spec restore(%{optional(Ops.uid()) => map()}, [struct()], Ops.t(), keyword()) ::
          {[{Ops.uid(), Ops.op()}], [Ops.uid()]}
  def restore(values, rows, %Ops{} = now, opts \\ []) do
    ctx = %{
      saved: Map.new(saved_blocks(rows, Map.keys(values))),
      moved: opts[:moved],
      account: opts[:account],
      unasked?: opts[:unasked] == true
    }

    values
    |> Enum.sort_by(fn {uid, value} -> {rank(value), depth(values, value), value["at"], uid} end)
    |> Enum.reduce({[], [], now}, &restore_block(&1, &2, ctx))
    |> then(fn {ops, refused, _now} -> {ops, Enum.reverse(refused)} end)
  end

  defp restore_block({uid, value}, {ops, refused, now}, ctx) do
    case ops(value, uid, now, ctx) do
      {:ok, more, complete?} ->
        {now, applied} = apply_ops(now, more, ctx.saved[uid])
        refused = if complete? and length(applied) == length(more), do: refused, else: [uid | refused]
        {ops ++ Enum.map(applied, &{uid, &1}), refused, now}

      :refused ->
        {ops, [uid | refused], now}
    end
  end

  defp apply_ops(now, ops, saved) do
    {applied, now} =
      Enum.flat_map_reduce(ops, now, fn op, now ->
        # In a block that has just moved the rows are new ones
        op = Ops.name_moved_rows(now, op, fn -> saved end)

        case Ops.apply_op(now, op) do
          {:ok, next} -> {[op], next}
          {:error, _} -> {[], now}
        end
      end)

    {now, applied}
  end

  defp rank(%{"inserted" => _}), do: 0
  defp rank(%{"removed" => _}), do: 2
  defp rank(_value), do: 1

  defp depth(values, value) do
    case values[value["parent"]] do
      %{"inserted" => _} = parent -> 1 + depth(values, parent)
      _ -> 0
    end
  end

  # A block that moved to another parent is taken out and added there
  defp ops(%{"inserted" => %{} = params} = value, uid, now, _ctx) do
    parent = value["parent"]

    cond do
      not (is_nil(parent) or Ops.known?(now, parent)) -> :refused
      not Ops.known?(now, uid) -> {:ok, [insertion(uid, parent, position(now, value), params)], true}
      now.parents[uid] == parent -> {:ok, [], true}
      value["removed"] -> {:ok, [{:delete, uid}, insertion(uid, parent, position(now, value), params)], true}
      true -> :refused
    end
  end

  # Gone already is as good
  defp ops(%{"removed" => true}, uid, now, _ctx),
    do: {:ok, if(Ops.known?(now, uid), do: [{:delete, uid}], else: []), true}

  defp ops(value, uid, now, ctx) do
    if Ops.known?(now, uid) do
      {placed, placed?} = placement(value["place"], uid, now, ctx)
      ctx = Map.put(ctx, :moved?, placed != [] and value["place"]["parent"] != now.parents[uid])
      {fields, fields?} = field_ops(value["fields"] || [], uid, now, ctx)
      {:ok, placed ++ fields, placed? and fields?}
    else
      :refused
    end
  end

  defp insertion(uid, nil, at, params), do: {:insert, uid, at, %{"block" => params}}
  defp insertion(uid, parent, at, params), do: {:insert_child, parent, uid, at, params}

  # After the one it was put after. When that is gone, where it was
  defp position(now, %{"parent" => parent} = place) do
    siblings = if parent, do: Map.get(now.child_order, parent, []), else: now.order

    cond do
      is_nil(place["after"]) -> 0
      index = Enum.find_index(siblings, &(&1 == place["after"])) -> index + 1
      true -> min(place["at"] || length(siblings), length(siblings))
    end
  end

  defp placement(nil, _uid, _now, _ctx), do: {[], true}

  defp placement(%{"parent" => parent} = place, uid, current, ctx) do
    now = without(current, uid)

    cond do
      parent && not Ops.known?(now, parent) -> {[], false}
      parent != now.parents[uid] and is_nil(parent) -> {[], false}
      parent != now.parents[uid] -> {move(current, uid, parent, position(now, place), ctx), true}
      parent -> {[{:reorder_children, parent, List.insert_at(now.child_order[parent], position(now, place), uid)}], true}
      true -> {[{:move, uid, position(now, place)}], true}
    end
  end

  # Under another parent it is a new row, with all it holds
  defp move(now, uid, parent, at, ctx) do
    {:ok, _changeset, params, authors} = ctx.moved.(now, uid)
    [{:insert_child, parent, uid, at, params, authors}]
  end

  defp without(now, uid) do
    parent = now.parents[uid]
    now = %{now | order: List.delete(now.order, uid)}
    if parent, do: %{now | child_order: Map.update(now.child_order, parent, [], &List.delete(&1, uid))}, else: now
  end

  defp field_ops([], _uid, _now, _ctx), do: {[], true}

  defp field_ops(fields, uid, now, ctx) do
    root? = uid in now.order
    # A colleague's block that isn't saved is told by what the session has
    stored = if block = ctx.saved[uid], do: Ops.block_params(block), else: diff(now, uid)
    fields = Enum.map(fields, &Map.update!(&1, "at", fn address -> load_address(address) end))
    fields = if ctx.moved?, do: Enum.flat_map(fields, &in_saved_row(&1, stored)), else: fields
    marks = now |> Ops.marks(uid) |> Authors.from_block()
    {kept, left} = Enum.split_with(fields, &(there?(&1["at"], stored) and not overtaken?(&1, stored, marks, ctx)))
    diff = Enum.reduce(kept, %{}, &put_part(&2, &1["at"], load(&1)))
    was = for %{"was" => was, "at" => at} <- kept, into: %{}, do: {at, was}
    parts = Map.new(kept, &{&1["at"], []})

    ops =
      for {path, value, _authors} <- Settlement.changes(parts, diff, &Map.get(was, &1, []), stored) do
        {:set_field, uid, if(root?, do: ["block" | path], else: path), value, nil}
      end

    {ops, left == []}
  end

  # Under another parent a block's rows are new ones, also those that are saved
  # where it was: what differs from them is what was changed
  defp in_saved_row(%{"at" => address, "value" => row} = field, stored) do
    with true <- is_tuple(List.last(address)),
         {:ok, saved} <- Ops.fetch_part(stored, address) do
      saved = Params.snapshot(saved)

      for {key, value} <- Map.drop(row, Ops.not_input()),
          value != saved[key],
          field <- in_saved_column(address ++ [key], value, saved[key], stored),
          do: field
    else
      _ -> [field]
    end
  end

  defp in_saved_column(address, value, saved, stored) do
    in_row = %{"at" => address, "value" => value, "base" => checksum(address, saved)}

    case row_names(value, address) do
      nil ->
        [in_row]

      names ->
        order = Map.merge(in_row, %{"value" => names, "was" => row_names(saved, address) || []})
        [order | rows_in(in_row, names, stored)]
    end
  end

  defp rows_in(%{"at" => address, "value" => rows}, names, stored) do
    {key, above} = List.pop_at(address, -1)

    for {row, _name} <- Enum.zip(rows, names),
        field <- in_saved_row(%{"at" => above ++ [{key, Ops.row_key(row, key)}], "value" => row, "base" => nil}, stored),
        do: field
  end

  # The rows it is in are there, and one that was added isn't yet: a row with
  # its name has been saved since, or is somebody else's
  defp there?(address, stored) do
    {last, above} = List.pop_at(address, -1)
    within = above |> Enum.reverse() |> Enum.drop_while(&is_binary/1) |> Enum.reverse()
    Ops.fetch_part(stored, within) != :error and (is_binary(last) or Ops.fetch_part(stored, address) == :error)
  end

  defp overtaken?(_field, _stored, _marks, %{unasked?: false}), do: false

  defp overtaken?(%{"at" => address} = field, stored, marks, %{account: account}) do
    changed? = not is_tuple(List.last(address)) and field["base"] != checksum(address, saved_part(stored, address))
    operations = marks[address]
    changed? or (operations != nil and not by?(operations, account))
  end

  defp load(%{"at" => ["identifier_metas" | _], "value" => value}), do: load_metas(value)
  defp load(%{"value" => value}), do: value

  # A diff with the parts of the work alone, and rows by the names they have
  defp put_part(diff, [{key, name}], %{} = row), do: put_row(diff, key, name, fn _ -> row end)

  defp put_part(diff, [{key, name} | below], value),
    do: put_row(diff, key, name, &put_part(&1, below, value))

  # The rows a list has. One that was added comes with its own part
  defp put_part(diff, [key], [%{} | _] = names) do
    rows = List.wrap(diff[key])
    Map.put(diff, key, Enum.map(names, fn name -> Enum.find(rows, name, &Ops.same_row?(name, &1)) end))
  end

  defp put_part(diff, [key], value), do: Map.put(diff, key, value)
  defp put_part(diff, [key | below], value), do: Map.put(diff, key, put_part(Map.get(diff, key, %{}), below, value))

  defp put_row(diff, key, {field, value} = name, fun) do
    rows = List.wrap(diff[key])

    rows =
      case Enum.find_index(rows, &Ops.same_item?(&1, name)) do
        nil -> rows ++ [fun.(%{field => value})]
        index -> List.update_at(rows, index, fun)
      end

    Map.put(diff, key, rows)
  end
end

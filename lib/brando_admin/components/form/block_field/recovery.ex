defmodule BrandoAdmin.Components.Form.BlockField.Recovery do
  @moduledoc """
  An account's own unsaved work in a block field, as the edit session has it
  stored (`Brando.EditSession.Recovery`) and as it is applied again.

  A block somebody has worked in is one edit at `["blocks", field, uid]`. Its
  value has what of the block is that account's (`Authors`):

    * `"inserted"` — the block, when it is theirs and not saved: whole, without
      the fields somebody else changed last. With `"parent"`, `"after"` and
      `"at"`, its place, and in `"theirs"` the rows others have in it;
    * `"removed"` — they took a saved block out. What was in it and is somewhere
      else now, by whoever moved it, is not gone: `"left"` has its place, by uid;
    * `"place"` — they moved it: `"parent"`, `"after"` and `"at"`;
    * `"fields"` — what they changed in it: each with its address (`"at"`),
      the `"value"`, the checksum of the saved value they changed (`"base"`),
      for a list the names of the rows it had (`"was"`), and in a ref's data its
      type (`"kind"`): as any other the value would be lost. `"taken"` when it was
      in a row somebody else took out (`Ops.rows_out/1`). For a ref that was
      added, what was changed in it since (`"typed"`). One that somebody else had
      added and has taken out has that alone (`"part"`). Another row that was
      added has the ones before it (`"after"`). A part of a picture that isn't
      saved has the id of the saved one with the same image (`"beside"`), which it
      is not about. Rows are named by
      identity, never by index: a saved one by its id, and beside it
      (`"names"`) by what it keeps when the block is moved and saved as new
      rows. A name two rows of a list have names neither;
    * `"module"` — whose definition the block follows.

  Text the session merged is in the work of everyone who has typed in it. A
  block somebody took out goes on holding what others had in it (`:gone?` in
  their edits): that it isn't there says nothing of theirs. So does a block
  somebody took a row out of.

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
      params = Settlement.block_params(block)

      parts =
        for {[_ | _] = address, _operations} <- Authors.from_block(authors[uid]),
            into: %{},
            do: {address, before_change(params, address)}

      {uid, %{module: module(params), parts: parts}}
    end
  end

  defp before_change(params, address) do
    beside = beside(params, address)
    value = if beside == [], do: saved_part(params, address)
    names = lasting(params, address)
    %{base: checksum(address, value), was: row_names(value, address), names: names, beside: beside}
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

  # The saved pictures that show the same as the one a part is in, or is, which has
  # no other name as long as it isn't saved
  defp beside(params, address) do
    case Enum.split_while(address, &(not match?({"gallery_objects", {field, _id}} when field != "id", &1))) do
      {above, [{key, name} | _]} ->
        rows = params |> saved_part(above) |> step(key) |> List.wrap()
        for %{"id" => id} when id not in [nil, ""] <- Ops.named(rows, name), do: to_string(id)

      _ ->
        []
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

  # Rows that can't be told apart, two cells with one key, are one value
  defp row_names([_ | _] = rows, address) do
    key = List.last(address)
    names = if is_binary(key), do: Enum.map(rows, &Ops.row_key(&1, key)), else: [:none]
    unless :none in names or names != Enum.uniq(names), do: Enum.map(rows, &Ops.identity_only(&1, key))
  end

  defp row_names(_value, _address), do: nil

  # The address with what names its rows whatever ids they get, when that is
  # another one
  defp lasting(params, address) do
    {names, _row} =
      Enum.map_reduce(address, params, fn
        {key, name}, params ->
          rows = List.wrap(params[key])
          row = Enum.find(rows, &Ops.same_item?(&1, name)) || %{}
          lasting = for field <- ~w(uid sync_uid key), value = row[field], once?(rows, {field, value}), do: {field, value}
          {{key, List.first(lasting, name)}, row}

        key, params ->
          {key, step(params, key)}
      end)

    if names != address, do: names
  end

  defp once?(rows, name), do: match?([_], Ops.named(rows, name))

  @doc "Whose definition the unsaved block `uid` follows."
  @spec module(Ops.t(), Ops.uid()) :: map()
  def module(%Ops{} = state, uid), do: state |> diff(uid) |> module()

  defp module(params), do: params |> Map.take(["module_id", "module_origin"]) |> Params.snapshot()

  ## What is stored of it

  @doc """
  The unsaved work in `state`, the session's of the block field `field`, for
  `Brando.EditSession.Recovery.plan/4`. `base` is the field as it is saved,
  its structure without its rows, `saved` is what `saved_parts/2` gave
  for its rows, `streams` the last input taken from each page in a block, by
  account and `stream/2`.
  """
  @spec work(atom() | String.t(), Ops.t(), Ops.t(), saved(), (Ops.uid() -> map())) :: Recovery.work()
  def work(field, %Ops{authors: authors} = state, %Ops{} = base, saved, streams \\ fn _uid -> %{} end) do
    gone =
      for {state, authors, remover} <- Ops.taken_out(state),
          do: {state, authors, &(elem(&1, 0) != remover), &Map.put(&1, :gone?, true)}

    rows =
      for {state, authors, remover, %{account: account, written?: written?}} <- Ops.rows_out(state),
          elem(account, 0) != remover,
          do: {state, authors, &(&1 == account), &row_out(&1, written?, diff(state, hd(state.order)))}

    for {state, authors, whose?, as_gone} <- [{state, authors, fn _account -> true end, & &1} | gone ++ rows],
        {uid, marks} <- authors,
        {author, _form} = account <- accounts(marks),
        whose?.(account),
        reduce: %{} do
      work ->
        edit = edit({state, base}, uid, marks, account, Map.get(saved, uid, %{module: nil, parts: %{}}))
        streams = for {{^author, stream}, sequence} <- streams.(uid), into: %{}, do: {stream, sequence}
        edit = edit |> Map.put(:streams, streams) |> as_gone.()
        address = ["blocks", to_string(field), uid]
        Map.update(work, account, %{address => edit}, &Map.update(&1, address, edit, fn first -> both(first, edit) end))
    end
  end

  # What was in a row that somebody took out. `block` has the row, and not the ones
  # it was among
  defp row_out(edit, written?, block) do
    read = fn ->
      {%{"fields" => fields} = value, nil, nil} = edit.read.()
      fields = for field <- in_ref_out(fields, block), do: field |> Map.delete("after") |> Map.put("taken", true)
      {%{value | "fields" => fields}, nil, nil}
    end

    Map.merge(edit, %{mark: {edit.mark, written?}, read: read, gone?: true, left?: written?})
  end

  # With what the account has in the block beside it. Last of its fields, it puts
  # the row back also when the list without it is the account's.
  defp both(first, row) do
    read = fn ->
      {{value, nil, nil}, {%{"fields" => taken}, nil, nil}} = {first.read.(), row.read.()}
      fields = List.wrap(value["fields"])
      typed = Enum.map(fields, & &1["at"])
      taken = for field <- taken, field["at"] not in typed, do: without_newer(field, value)
      {Map.put(value, "fields", Enum.reduce(taken, fields, &add_taken/2)), nil, nil}
    end

    [gone?, left?] = for flag <- [:gone?, :left?], do: Map.get(first, flag, false) and row[flag]
    Map.merge(first, %{mark: {first.mark, row.mark}, read: read, gone?: gone?, left?: left?})
  end

  # What was typed in a ref that was taken out goes in the one the block has of its
  # name, unless its author has typed there since. The name and the type of a ref
  # are in a draft whoever gave it them.
  defp without_newer(%{"typed" => typed, "value" => %{"name" => name}} = field, %{
         "inserted" => %{"refs" => [_ | _] = refs}
       }) do
    now = Enum.find(refs, %{}, &(&1["name"] == name))
    since? = &(&1 not in [["data", "type"], ["data", "data"]] and Ops.fetch_part(now, load_address(&1)) != :error)
    %{field | "typed" => Enum.reject(typed, since?)}
  end

  defp without_newer(field, _value), do: field

  # What was typed in a ref that somebody else had put there finds the one the
  # block has by its name too. Without what is in lists of the ref's.
  defp in_ref_out(fields, block) do
    typed? = fn %{"at" => at} -> match?([["refs", "uid", _], _ | _], at) and Enum.all?(tl(at), &is_binary/1) end
    {typed, rest} = Enum.split_with(fields, typed?)

    with [%{"at" => [step | _]} | _] <- typed,
         {:ok, %{"name" => name} = ref} when is_binary(name) <- Ops.fetch_part(block, load_address([step])) do
      ref = ref |> Map.take(["uid", "name"]) |> Map.put("data", %{"type" => type(ref), "data" => %{}})
      value = Enum.reduce(typed, ref, &put_part(&2, tl(&1["at"]), &1["value"]))
      typed = Enum.map(typed, &tl(&1["at"]))
      [%{"at" => [step], "value" => value, "base" => nil, "typed" => typed, "part" => true} | rest]
    else
      _ -> fields
    end
  end

  # Of the refs of one name that were taken out, all that is the account's. What
  # was typed twice is in the last alone (`Ops.rows_out/1`).
  defp add_taken(%{"value" => %{"name" => name}, "typed" => _} = field, fields) do
    case Enum.split_with(fields, &(&1["taken"] == true and match?(%{"value" => %{"name" => ^name}, "typed" => _}, &1))) do
      {[other], rest} -> rest ++ one_ref(other, field)
      _ -> fields ++ [field]
    end
  end

  defp add_taken(field, fields), do: fields ++ [field]

  defp one_ref(%{"part" => true} = part, field), do: [put_typed(field, part)]
  defp one_ref(field, %{"part" => true} = part), do: [put_typed(field, part)]
  defp one_ref(field, other), do: [field, other]

  defp put_typed(field, %{"value" => value, "typed" => typed}) do
    for part <- typed, {:ok, typed} <- [Ops.fetch_part(value, part)], reduce: field do
      field -> %{field | "value" => put_part(field["value"], part, typed), "typed" => Enum.uniq([part | field["typed"]])}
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

  defp edit({state, base}, uid, marks, account, saved) do
    mine = Map.filter(marks, fn {_part, operations} -> by?(operations, account) end)
    whole? = is_map_key(mine, :inserted)
    placed = if whole? or is_map_key(mine, :place), do: place(state, uid, account)
    named = if whole?, do: marks, else: mine
    parts = for {part, operations} <- named, do: {part, Enum.map(operations, & &1.id)}

    removed =
      if is_map_key(mine, :removed), do: %{"removed" => true, "left" => left_in({state, base}, uid, account)}, else: %{}

    module = saved.module || module(state, uid)

    %{
      mark: {parts, placed, removed, Map.take(saved.parts, Map.keys(Authors.from_block(mine)))},
      streams: %{},
      module: module,
      read: fn ->
        value = whole!(fn -> value(state, uid, marks, mine, placed, account, saved) end)
        {removed |> Map.merge(value) |> Map.put("module", module), nil, nil}
      end
    }
  end

  defp by?(operations, {author_id, form}),
    do: Enum.any?(operations, &(&1.author_id == author_id and to_string(&1.form || :default) == form))

  # After which blocks: the one before it, and as long as it will only be there
  # if a colleague's work is, the one before that. `nil` is the top
  defp place(state, uid, account) do
    parent = state.parents[uid]
    siblings = if parent, do: Map.get(state.child_order, parent, []), else: state.order
    before = Enum.take_while(siblings, &(&1 != uid))

    lasting? = fn other ->
      operations = state |> Ops.marks(other) |> Map.get(:inserted, [])
      operations == [] or by?(operations, account)
    end

    {colleagues, rest} = before |> Enum.reverse() |> Enum.split_while(&(not lasting?.(&1)))
    %{"parent" => parent, "after" => colleagues ++ [List.first(rest)], "at" => length(before)}
  end

  # An edit that lacks some of the work is none: the one that is stored stays,
  # and the editor hears of it (`Brando.EditSession.Recovery.unread/1`)
  defp whole!(fun) do
    case Settlement.complete(fun) do
      {value, true} -> value
      {_value, false} -> raise "some of the work in a block could not be copied"
    end
  end

  # The places of the saved blocks that were in `uid` and are elsewhere now
  defp left_in({state, base}, uid, account) do
    for below <- Ops.descendants(base, uid),
        Ops.known?(state, below) and not Ops.known?(state, base.parents[below]),
        into: %{},
        do: {below, place(state, below, account)}
  end

  defp value(state, uid, marks, mine, placed, account, saved) do
    diff = diff(state, uid)

    cond do
      is_map_key(mine, :inserted) and Ops.known?(state, uid) ->
        own = whole(diff, uid, marks, account)
        theirs = for {address, _new?} <- Ops.taken_rows(diff, own), do: dump_address(address)
        placed |> Map.put("inserted", own) |> Map.merge(if(theirs == [], do: %{}, else: %{"theirs" => theirs}))

      Ops.known?(state, uid) ->
        place = if placed, do: %{"place" => placed}, else: %{}
        Map.put(place, "fields", fields({diff, uid, marks}, mine, account, saved.parts))

      true ->
        %{}
    end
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

  # Where the block is, is its place's to say
  defp fields({diff, uid, marks}, mine, account, saved) do
    mine = for {[_ | _] = address, _} <- Authors.from_block(mine), address != ["sequence"], do: address
    added = Enum.filter(mine, &is_tuple(List.last(&1)))
    alike = Enum.filter(mine, &alike?(Ops.fetch_part(diff, &1), &1))

    for address <- Enum.sort(mine),
        not Enum.any?(added, &Authors.under?(address, &1)),
        not Enum.any?(alike, &in_list?(address, &1)),
        {:ok, value} <- [Ops.fetch_part(diff, address)],
        part = saved[address] || %{base: nil, was: came_with(value, address, Authors.from_block(marks)), names: nil},
        own <- own({uid, address}, value, part.was, marks, account) do
      %{"at" => dump_address(address), "value" => dump(address, own, part.was, added), "base" => part.base}
      |> put_known("was", part.was || if(match?({:list, _was, _rows}, own), do: []))
      |> put_known("names", part.names && dump_address(part.names))
      |> put_known("kind", kind(diff, address))
      |> put_known("typed", typed(address, mine))
      |> put_known("after", rows_before(address, diff))
      |> put_known("beside", if(part[:beside] != [], do: part[:beside]))
    end
  end

  # The rows before one that was added, the nearest first. Its list can be the
  # work of somebody else, who has changed it last. Refs are drawn where their
  # module has them.
  defp rows_before(address, diff) do
    with {{key, name}, above} when key != "refs" <- List.pop_at(address, -1),
         {:ok, rows} <- Ops.fetch_part(diff, above ++ [key]),
         [_ | _] <- row_names(rows, above ++ [key]) do
      rows |> Enum.take(Ops.item_index(rows, name) || 0) |> Enum.reverse() |> Enum.map(&Ops.identity_only(&1, key))
    else
      _ -> nil
    end
  end

  # Which parts of a ref that was added have been changed since. The rest is as its
  # module has it, and nothing to put in another ref of its name (`in_refs/2`).
  defp typed([{"refs", _id}] = address, mine),
    do: for(part <- mine, Authors.under?(part, address), do: part |> tl() |> dump_address())

  defp typed(_address, _mine), do: nil

  # The rows a list in something new has that nobody has added to it by themselves:
  # they are there when that is, whoever's it is.
  defp came_with(value, address, marks) do
    if row_names(value, address) do
      {key, above} = List.pop_at(address, -1)

      for row <- value,
          not is_map_key(marks, above ++ [{key, Ops.row_key(row, key)}]),
          do: Ops.identity_only(row, key)
    end
  end

  # A list whose rows can't be told apart, which is a value with all they hold
  defp alike?({:ok, [%{} | _] = rows}, address), do: row_names(rows, address) == nil
  defp alike?(_value, _address), do: false

  defp in_list?(address, list) do
    {key, above} = List.pop_at(list, -1)
    match?({^above, [{^key, _name} | _]}, Enum.split(address, length(above)))
  end

  defp put_known(field, _key, nil), do: field
  defp put_known(field, key, value), do: Map.put(field, key, value)

  # The type of the ref's data an address is in, from the block's params
  defp kind(params, address) do
    with [_ | _] = at <- kind_address(address),
         {:ok, kind} <- Ops.fetch_part(params, at),
         do: kind,
         else: (_ -> nil)
  end

  defp kind_address(address) do
    index = Enum.find_index(address, &(&1 == "data"))
    if index && index + 1 < length(address), do: Enum.take(address, index + 1) ++ ["type"]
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
        own <- if(is_tuple(List.last(address)), do: added(own), else: [own]),
        do: own
  end

  defp step_to({key, identity}), do: {:at, key, identity, []}
  defp step_to(key), do: key

  defp added({:list, _was, rows}), do: Enum.take(rows, 1)

  # A list is the names of its rows: what is saved, and what was added with a
  # part of its own, is told elsewhere. In a block that was moved a saved row
  # has no name the list has, and comes whole.
  defp dump(address, {:list, _was, rows}, was, added) do
    {key, above} = List.pop_at(address, -1)
    added = for address <- added, {^above, [{^key, name}]} <- [Enum.split(address, length(above))], do: name
    known = added ++ Enum.map(was || [], &Ops.row_key(&1, key))
    for row <- rows, do: if(Ops.row_key(row, key) in known, do: Ops.identity_only(row, key), else: Params.snapshot(row))
  end

  defp dump(["identifier_metas" | _], value, _was, _added), do: dump_metas(value)
  defp dump(_address, value, _was, _added), do: Params.snapshot(value)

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
      list = List.wrap(params[key])

      case Enum.find(names_of(names), &once?(list, &1)) do
        nil -> :error
        name -> named(rest, rows, Enum.find(list, &Ops.same_item?(&1, name)), [{key, name} | address])
      end
    else
      named([index | rest], [names | rows], step(params, key), [key | address])
    end
  end

  defp named([key | rest], rows, params, address), do: named(rest, rows, step(params, key), [key | address])
  defp named([], _rows, _params, _address), do: :error

  # What a page has for a row, the names that are never another's first
  defp names_of(names), do: for(name <- ~w(id uid sync_uid key image_id video_id), value = names[name], do: {name, value})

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
    part =
      put_known(
        %{
          "at" => dump_address(address),
          "value" => input.value,
          "base" => checksum(address, saved_part(params, address))
        },
        "kind",
        kind(params, address)
      )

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

  @doc "What `apart` gave for one input and for a later one in the same block, as one value."
  @spec join(map(), map()) :: map()
  def join(%{"fields" => earlier, "module" => module} = held, %{"fields" => later} = value) do
    typed = Enum.map(later, & &1["at"])
    fields = Enum.reject(earlier, &(&1["at"] in typed)) ++ later
    %{held | "fields" => fields, "module" => if(module == %{}, do: value["module"], else: module)}
  end

  def join(_held, value), do: value

  # A root's inputs are in its entry block's
  defp block_path(["block" | [_ | _] = path]), do: path
  defp block_path(path), do: path

  defp page_address([key, index | rest], [%{} = names | rows]) do
    with {_, ""} <- Integer.parse(index),
         [name | _] <- names_of(names) do
      [{key, name} | page_address(rest, rows)]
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

  defp in_block(%{"inserted" => %{} = params} = value, saved, filter) do
    {params, missing} = filter.(nil, params)
    {value, in_fields} = in_fields(%{value | "inserted" => params}, saved, filter)
    {value, missing ++ in_fields}
  end

  defp in_block(value, saved, filter), do: in_fields(value, saved, filter)

  defp in_fields(%{"fields" => [_ | _] = fields} = value, saved, filter) do
    stored = if saved, do: Settlement.block_params(saved), else: %{}
    diff = Enum.reduce(fields, %{}, &put_part(&2, address(&1, stored), load(&1)))
    {filtered, missing} = filter.(saved, diff)
    fields = if missing == [], do: fields, else: Enum.flat_map(fields, &left(&1, diff, filtered, stored))
    {%{value | "fields" => fields}, missing}
  end

  defp in_fields(value, _saved, _filter), do: {value, []}

  defp address(field, params), do: with(nil <- place(field, params), do: {nil, load_address(field["at"])}) |> elem(1)

  defp left(field, before, now, stored) do
    address = address(field, stored)

    case {Ops.fetch_part(before, address), Ops.fetch_part(now, address)} do
      {same, same} -> [field]
      {_, :error} -> []
      {_, {:ok, value}} -> if saved_part(stored, address) == value, do: [], else: [with_value(field, value)]
    end
  end

  # The order of a list is the names of its rows
  defp with_value(%{"was" => _, "at" => at} = field, rows),
    do: %{field | "value" => Enum.map(rows, &Ops.identity_only(&1, List.last(at)))}

  defp with_value(field, value), do: %{field | "value" => value}

  @doc """
  The ops that make the work in `values`, by block uid, again on `now`, what the
  field holds, given its saved `rows`: `{uid, op}` in the order they apply, and
  the blocks some of whose work isn't there then. That stays with its author to
  look at: a block that is gone is not made again, nor put anywhere else.

  A new block that is there already, saved since as a rule, is not made again.
  What was changed in it after that is set in it, as fields.

  With `unasked: true`, for an editor who hasn't been asked, what somebody has
  changed or saved since is left as it is too, and a new row that somebody took
  out stays out.
  """
  @spec restore(%{optional(Ops.uid()) => map()}, [struct()], Ops.t(), keyword()) ::
          {[{Ops.uid(), Ops.op()}], [Ops.uid()]}
  def restore(values, rows, %Ops{} = now, opts \\ []) do
    {ops, left} = restore_parts(values, rows, now, opts)
    {ops, Map.keys(left)}
  end

  @doc """
  As `restore/4`, with what is left of the work in each of those blocks. The rest
  of it is their author's work in the session now, who goes on with it: were it
  still in the draft, it would replace that when what is left is restored.

  What is left is told by looking for all of `values` in the field as it is once
  the ops are made. Nothing that makes them says whether it did.
  """
  @spec restore_parts(%{optional(Ops.uid()) => map()}, [struct()], Ops.t(), keyword()) ::
          {[{Ops.uid(), Ops.op()}], %{optional(Ops.uid()) => map()}}
  def restore_parts(values, rows, %Ops{} = now, opts \\ []) do
    ctx = %{
      saved:
        Map.new(saved_blocks(rows, Enum.flat_map(values, fn {uid, value} -> [uid | Map.keys(value["left"] || %{})] end))),
      account: opts[:account],
      unasked?: opts[:unasked] == true
    }

    # What is taken out can hold something this work puts elsewhere
    {removed, there} = values |> Enum.sort() |> Enum.split_with(&removal?/1)

    steps =
      for({uid, value} <- in_order(values), do: {uid, &place_ops(value, uid, &1, ctx)}) ++
        for({uid, %{"fields" => fields}} <- there, do: {uid, &field_ops(fields, uid, &1, ctx)}) ++
        for {uid, value} <- removed, do: {uid, &removal_ops(value, uid, &1, ctx)}

    {ops, now} = Enum.flat_map_reduce(steps, now, &make/2)
    left = for {uid, value} <- values, left = missing(value, uid, now, ctx), left != %{}, into: %{}, do: {uid, left}
    {ops, Map.new(left, fn {uid, left} -> {uid, values[uid] |> Map.take(["module"]) |> Map.merge(left)} end)}
  end

  @doc "The addresses of what `restore_parts/4` made of `values`, for `Brando.EditSession.restored/3`."
  @spec made_again(String.t(), %{optional(Ops.uid()) => map()}, %{optional(Ops.uid()) => map()}) :: [Recovery.moved()]
  def made_again(field, values, left) do
    for {uid, value} <- values, left[uid] != value do
      address = ["blocks", field, uid]
      if rest = left[uid], do: {address, rest}, else: address
    end
  end

  defp removal?({_uid, value}), do: value["removed"] == true and not is_map_key(value, "inserted")

  # Each after the block it is in and the one it comes after
  defp in_order(values) do
    places = for {uid, %{} = value} <- values, place = place_of(value), into: %{}, do: {uid, place}

    places
    |> Map.keys()
    |> Enum.sort_by(&{places[&1]["at"], &1})
    |> Enum.reduce({[], MapSet.new()}, &visit(&1, &2, places))
    |> then(fn {uids, _seen} -> for uid <- Enum.reverse(uids), do: {uid, values[uid]} end)
  end

  defp place_of(%{"inserted" => _} = value), do: Map.take(value, ["parent", "after", "at"])
  defp place_of(value), do: value["place"]

  defp visit(uid, {uids, seen}, places) do
    if is_map_key(places, uid) and not MapSet.member?(seen, uid) do
      before = [places[uid]["parent"] | places[uid]["after"]]
      {uids, seen} = Enum.reduce(before, {uids, MapSet.put(seen, uid)}, &visit(&1, &2, places))
      {[uid | uids], seen}
    else
      {uids, seen}
    end
  end

  defp make({uid, ops}, now) do
    Enum.flat_map_reduce(ops.(now), now, fn op, now ->
      case Ops.apply_op(now, op) do
        {:ok, next} -> {[{uid, op}], next}
        {:error, _} -> {[], now}
      end
    end)
  end

  ## Blocks

  defp place_ops(%{"inserted" => %{} = params} = value, uid, now, ctx) do
    parent = value["parent"]
    insertion = fn -> insertion(uid, parent, position(now, value), params) end

    cond do
      not (is_nil(parent) or Ops.known?(now, parent)) -> []
      not Ops.known?(now, uid) -> [insertion.()]
      now.parents[uid] == parent -> content_ops(value, uid, now, ctx)
      # taken out, and brought back somewhere else as a new one
      value["removed"] -> [{:delete, uid}, insertion.()]
      true -> []
    end
  end

  defp place_ops(value, uid, now, ctx),
    do: if(Ops.known?(now, uid), do: placement(value["place"], uid, now, ctx), else: [])

  # Gone already is as good. What is elsewhere in this work goes there first
  defp removal_ops(value, uid, now, ctx) do
    below = Ops.descendants(now, uid)
    moves = for {left, place} <- value["left"] || %{}, left in below, do: placement(place, left, now, ctx)
    if Ops.known?(now, uid) and [] not in moves, do: Enum.concat(moves) ++ [{:delete, uid}], else: []
  end

  defp insertion(uid, nil, at, params), do: {:insert, uid, at, %{"block" => params}}
  defp insertion(uid, parent, at, params), do: {:insert_child, parent, uid, at, params}

  # After the one it was put after. When that is gone, where it was
  defp position(now, %{"parent" => parent, "after" => before, "at" => at}) do
    siblings = siblings(now, parent)
    after_one(siblings, before, min(at, length(siblings)), &==/2)
  end

  defp siblings(now, nil), do: now.order
  defp siblings(now, parent), do: Map.get(now.child_order, parent, [])

  # The place in `there` after the nearest of `before` that is there. `nil` is the top
  defp after_one(there, before, otherwise, one?) do
    Enum.find_value(before, otherwise, fn
      nil -> 0
      other -> with at when at != nil <- Enum.find_index(there, &one?.(&1, other)), do: at + 1
    end)
  end

  # None when it can't go there
  defp placement(%{"parent" => parent} = place, uid, current, ctx) do
    now = without(current, uid)

    cond do
      parent && not Ops.known?(now, parent) -> []
      parent != now.parents[uid] and is_nil(parent) -> []
      parent != now.parents[uid] -> move(uid, parent, position(now, place), ctx)
      parent -> [{:reorder_children, parent, List.insert_at(now.child_order[parent], position(now, place), uid)}]
      true -> [{:move, uid, position(now, place)}]
    end
  end

  # What it holds goes along. A block that isn't saved has no names to bring.
  defp move(uid, parent, at, ctx) do
    names = if block = ctx.saved[uid], do: Ops.saved_names(block), else: %{rel_ids: %{}, row_order: %{}}
    [{:move_to_parent, uid, parent, at, names}]
  end

  defp without(now, uid) do
    parent = now.parents[uid]
    now = %{now | order: List.delete(now.order, uid)}
    if parent, do: %{now | child_order: Map.update(now.child_order, parent, [], &List.delete(&1, uid))}, else: now
  end

  # Who changed it, the draft or what is there, is not for us to say unasked
  defp content_ops(_value, _uid, _now, %{unasked?: true}), do: []

  defp content_ops(%{"inserted" => params} = value, uid, now, ctx) do
    {_saved, _stored, shown} = there(uid, now, ctx)
    parts = for {at, other} <- differences(params, shown, []), other not in [:only_there, :no_place], do: part(at, other)
    if(in_place?(value, uid, now), do: [], else: placement(value, uid, now, ctx)) ++ set(parts, uid, now, shown)
  end

  # The block as it is saved, as what there is of it tells, and as it is shown
  defp there(uid, now, ctx) do
    saved = if block = ctx.saved[uid], do: Settlement.block_params(block), else: %{}
    # A colleague's block that isn't saved is told by what the session has
    stored = if saved == %{}, do: diff(now, uid), else: saved
    {saved, stored, with_changes(stored, diff(now, uid))}
  end

  # The block with what is changed in it, whose rows can be somebody else's
  defp with_changes(stored, {:merge, metas}), do: IdentifierMetas.merge(stored, metas)

  defp with_changes(%{} = stored, %{} = diff) when not is_struct(stored) and not is_struct(diff),
    do: Map.merge(stored, diff, fn _key, was, now -> with_changes(was, now) end)

  defp with_changes([%{} | _] = was, [%{} | _] = rows) do
    for row <- rows, saved = Enum.find(was, %{}, &Ops.same_row?(row, &1)), do: with_changes(saved, row)
  end

  defp with_changes(_was, now), do: now

  ## Fields

  defp field_ops(fields, uid, now, ctx) do
    if Ops.known?(now, uid) do
      {saved, stored, shown} = there(uid, now, ctx)
      marks = now |> Ops.marks(uid) |> Authors.from_block()
      # A new row that somebody took out isn't put back unasked
      out? = &(ctx.unasked? and &1["taken"] == true and is_list(List.last(&1["at"])))

      parts =
        for {_field, parts} <- fields |> Enum.reject(out?) |> placed(shown),
            part <- parts || [],
            part <- pieces(part, saved, shown),
            not overtaken?(part, stored, marks, ctx),
            do: part

      set(parts, uid, now, shown)
    else
      []
    end
  end

  defp part(at, {:order, was, rows}), do: %{"at" => at, "value" => rows, "was" => was}
  defp part(at, value), do: %{"at" => at, "value" => value}

  # The ops that set `parts`. A list goes before what is in its rows, which are
  # there then also when the list, whoever's it is, doesn't have them.
  defp set(parts, uid, now, shown) do
    {lists, rest} = Enum.split_with(parts, &is_map_key(&1, "was"))
    diff = Enum.reduce(lists ++ rest, %{}, &(&2 |> put_part(&1["at"], load(&1)) |> put_kind(&1)))
    places = places(parts, shown, diff)
    diff = Enum.reduce(places, diff, &put_part(&2, &1["at"], &1["value"]))
    parts = parts ++ places
    was = for %{"was" => was, "at" => at} <- parts, into: %{}, do: {at, was}

    # A row that is added without its list says nothing of the others there
    for {path, value, _authors} <-
          Settlement.changes(Map.new(parts, &{&1["at"], []}), diff, &Map.get(was, &1, []), shown) do
      {:set_field, uid, if(uid in now.order, do: ["block" | path], else: path), value, nil}
    end
  end

  # The lists of `diff` with rows that are added to them, each after the one it was
  # put after, whoever has changed the list
  defp places(parts, shown, diff) do
    lists = for %{"was" => was, "at" => at} <- parts, into: %{}, do: {at, was}
    added = for %{"at" => at, "after" => before} <- parts, {step, above} = List.pop_at(at, -1), do: {above, step, before}

    for {{above, key}, added} <- Enum.group_by(added, fn {above, {key, _name}, _before} -> {above, key} end),
        list = above ++ [key],
        there = shown |> saved_part(list) |> List.wrap(),
        # Among rows that can't be told apart there is no place to tell
        there == [] or row_names(there, list) != nil do
      names = for {_above, {_key, name}, _before} <- added, do: name
      others = for row <- saved_part(diff, list), Ops.row_key(row, key) not in names, do: Ops.identity_only(row, key)
      there = Enum.map(there, &Ops.identity_only(&1, key))
      rows = Ops.merge_list(lists[list] || [], others, there, key)
      %{"at" => list, "was" => there, "value" => Enum.reduce(added, rows, &put_after/2)}
    end
  end

  # With none of the ones before it there, all that is there came after it
  defp put_after({_above, {key, {field, value}}, before}, rows),
    do: List.insert_at(rows, after_one(rows, before, 0, &Ops.same_row?(&1, &2, key)), %{field => value})

  defp put_kind(diff, %{"kind" => kind, "at" => address}), do: put_part(diff, kind_address(address), kind)
  defp put_kind(diff, _part), do: diff

  # Each field with where its parts go in the block `shown`, by the names the rows
  # have there, or `nil` when it has no place. What was typed first comes first: in
  # a ref that was saved, in one somebody else took out since, and then the rest.
  defp placed(fields, shown) do
    # A block has a ref of a name once, unless the draft takes that out
    out = for %{"at" => ["refs"], "was" => was, "value" => value} <- fields, ref <- was -- List.wrap(value), do: ref
    refs = for ref <- List.wrap(shown["refs"]), not Enum.any?(out, &Ops.same_row?(&1, ref)), do: ref

    twins =
      for %{"at" => [["refs", field, id]], "value" => %{"name" => name}} when is_binary(name) <- fields,
          twin = Enum.find(refs, &(&1["name"] == name)),
          into: %{},
          do: {{field, id}, twin}

    fields
    |> Enum.sort_by(&{&1["taken"] != true, not match?([["refs", "id", _id], _ | _], &1["at"])})
    |> Enum.map(&{&1, &1 |> as_listed() |> parts(shown, twins)})
  end

  defp parts(field, shown, twins) do
    case place(field, shown) do
      {:new, [{"refs", id}]} when is_map_key(twins, id) -> in_twin(field, twins[id])
      {:new, at} -> if field["part"] != true, do: [Map.merge(field, %{"at" => at, "new" => true})]
      {:there, at} -> [as_named(%{field | "at" => at}, List.wrap(saved_part(shown, at)), twins)]
      nil -> nil
    end
  end

  # The rows of a list by the names they have there
  defp as_named(%{"was" => _, "at" => at, "value" => rows} = part, there, twins) do
    key = List.last(at)
    one = fn row -> twins[Ops.row_key(row, key)] || Enum.find(there, &Ops.same_row?(&1, row, key)) || row end
    named = for row <- List.wrap(rows), uniq: true, do: Map.merge(row, row |> one.() |> Ops.identity_only(key))
    %{part | "value" => named}
  end

  defp as_named(part, _there, _twins), do: part

  # Rows that can't be told apart are one value
  defp as_listed(%{"at" => at, "value" => rows} = field),
    do: if(rows in [nil, []] or row_names(rows, at) != nil, do: field, else: Map.delete(field, "was"))

  # What was typed in a ref that was added goes in the one the block has by then, as
  # it does while both are open (`Ops`)
  defp in_twin(%{"value" => value, "typed" => typed}, twin) do
    if fits?(value, typed, twin) do
      for part <- typed,
          part = load_address(part),
          {:ok, value} <- [Ops.fetch_part(value, part)],
          do: %{"at" => [{"refs", Ops.row_key(twin, "refs")} | part], "value" => value, "base" => nil}
    end
  end

  # But for a gallery, that is another one, and for one of another type, where it is
  # lost. A setting beside the data is one of every type.
  defp fits?(ref, typed, twin) do
    gallery? = &(&1["gallery"] != nil or &1["gallery_id"] != nil)
    data? = typed == nil or Enum.any?(typed, &(hd(&1) == "data"))
    not gallery?.(ref) and not gallery?.(twin) and (not data? or type(ref) == type(twin))
  end

  defp type(ref), do: with(%{"type" => type} <- ref["data"], do: to_string(type))

  # Where a field is in `params`, whose rows can have been saved as new ones
  defp place(field, params) do
    places =
      for at <- [field["at"], field["names"]], at != nil, do: at |> load_address() |> find(params, field["beside"] || [])

    Enum.find(places, &match?({:there, _at}, &1)) || Enum.find(places, & &1)
  end

  # An address by the names the rows have in `params`: one that was added is `:new`
  # when it isn't there. `nil` for what is in a row that is gone, or that can't be
  # told from another.
  defp find([], _params, _beside), do: {:there, []}

  defp find([{key, {field, _value} = name} | below], params, beside) do
    case {params |> step(key) |> List.wrap() |> Ops.named(name, beside), below} do
      {[row], _below} ->
        with {there, below} <- find(below, row, beside), do: {there, [{key, Ops.row_key(row, key)} | below]}

      {[], []} when field != "id" ->
        {:new, [{key, name}]}

      _ ->
        nil
    end
  end

  defp find([key | below], params, beside),
    do: with({there, below} <- find(below, step(params, key), beside), do: {there, [key | below]})

  # A row that was added can be there: somebody else has changed something in it,
  # and that is back before it, or it took the place of a saved one with its name,
  # as the ones of a revision do. So can a gallery that isn't saved. What it holds
  # is put in that then.
  defp pieces(%{"new" => true} = part, _saved, _shown), do: [part]

  defp pieces(%{"at" => at, "value" => %{} = value} = part, saved, shown) do
    there = saved_part(shown, at)
    unsaved? = List.last(at) == "gallery" and value["id"] == nil and there["id"] == nil

    if is_map(there) and (unsaved? or is_tuple(List.last(at))) do
      others =
        for {at, other} <- differences(value, there, at), other not in [:only_there, :no_place], do: part(at, other)

      for piece <- others, do: part |> Map.take(["kind", "beside"]) |> Map.merge(piece) |> put_base(part, saved)
    else
      [part]
    end
  end

  defp pieces(part, _saved, _shown), do: [part]

  # What is in a row that hasn't changed hasn't either
  defp put_base(%{"at" => at} = piece, %{"at" => row, "base" => base}, saved) do
    was = saved_part(saved, row)
    same? = was != nil and checksum(row, was) == base
    Map.put(piece, "base", if(same?, do: checksum(at, saved_part(saved, at)), else: base))
  end

  defp overtaken?(_part, _stored, _marks, %{unasked?: false}), do: false

  defp overtaken?(%{"at" => at} = part, stored, marks, %{account: account}) do
    found = find(at, stored, part["beside"] || [])
    saved = if match?({:there, _at}, found), do: saved_part(stored, elem(found, 1))
    changed? = not is_tuple(List.last(at)) and part["base"] != checksum(at, saved)
    operations = marks[at]
    changed? or (operations != nil and not by?(operations, account))
  end

  defp load(%{"at" => ["identifier_metas" | _], "value" => value}), do: load_metas(value)
  defp load(%{"value" => value}), do: value

  ## What isn't there

  # What of the work in a block the field lacks: some fields, and the rest as one
  defp missing(value, uid, now, ctx) do
    {fields, block} = value |> Map.delete("module") |> Map.pop("fields", [])
    {_saved, _stored, shown} = there(uid, now, ctx)
    placed = placed(fields, shown)
    fields = if Ops.known?(now, uid), do: Enum.filter(fields, &(&1 in missing_fields(placed, shown))), else: fields
    block = if block == %{} or block_there?(block, uid, now, shown, set_at(placed)), do: %{}, else: block
    if fields == [], do: block, else: Map.put(block, "fields", fields)
  end

  defp set_at(placed), do: for({_field, parts} <- placed, part <- parts || [], do: part["at"])

  # Whether a row that only what is there has was taken out by the draft's author, or
  # added by somebody since, we can't ever say. Unless they have something in it.
  defp block_there?(%{"inserted" => params} = value, uid, now, shown, set) do
    theirs = for at <- value["theirs"] || [], {:there, at} <- [at |> load_address() |> find(shown, [])], do: at
    known? = fn row -> Enum.any?(theirs ++ set, &List.starts_with?(&1, row)) end

    in_place?(value, uid, now) and
      Enum.all?(differences(params, shown, []), fn {at, other} -> other == :only_there and known?.(at) end)
  end

  defp block_there?(%{"removed" => true}, uid, now, _shown, _set), do: not Ops.known?(now, uid)
  defp block_there?(%{"place" => place}, uid, now, _shown, _set), do: in_place?(place, uid, now)

  # Its place is told as long as something it was put after is there
  defp in_place?(%{"parent" => parent, "after" => before} = place, uid, now) do
    siblings = siblings(now, parent)

    Ops.known?(now, uid) and now.parents[uid] == parent and
      (not Enum.any?(before, &(is_nil(&1) or &1 in siblings)) or
         position(without(now, uid), place) == Enum.find_index(siblings, &(&1 == uid)))
  end

  # What was typed again since is there instead
  defp missing_fields(placed, shown) do
    set = set_at(placed)

    {missing, _since} =
      placed
      |> Enum.reverse()
      |> Enum.reduce({[], []}, fn {field, parts}, {missing, since} ->
        there? = parts != nil and Enum.all?(parts, &(&1["at"] in since or part_there?(&1, shown, since, set)))
        {if(there?, do: missing, else: [field | missing]), set_at([{field, parts}]) ++ since}
      end)

    missing
  end

  defp part_there?(%{"new" => true}, _shown, _since, _touched), do: false

  defp part_there?(%{"at" => ["identifier_metas" | path]} = part, shown, _since, _touched) do
    changes = if path == [], do: load(part), else: {:merge, IdentifierMetas.put(%{}, path, load(part))}
    IdentifierMetas.merge(shown["identifier_metas"], changes) == shown["identifier_metas"]
  end

  # The rows somebody took out are gone, unless there is something of theirs in one,
  # the ones they added are there, and an order they changed is as they left it
  defp part_there?(%{"at" => at, "value" => rows, "was" => was}, shown, _since, touched) do
    {key, above} = List.pop_at(at, -1)
    there = shown |> saved_part(at) |> List.wrap()
    in? = fn row, rows -> Enum.any?(rows, &Ops.same_row?(&1, row, key)) end
    {had, added} = rows |> List.wrap() |> Enum.split_with(&in?.(&1, was))
    touched = for at <- touched, {^above, [{^key, name} | _]} <- [Enum.split(at, length(above))], do: Map.new([name])
    in_order_of = fn rows -> for row <- rows, one = Enum.find(had, &Ops.same_row?(&1, row, key)), do: one end

    not Enum.any?(was, &(in?.(&1, there) and not in?.(&1, had) and not in?.(&1, touched))) and
      (key == "refs" or Enum.all?(added, &in?.(&1, there))) and
      (in_order_of.(was) == had or in_order_of.(there) == Enum.filter(had, &in?.(&1, there)))
  end

  defp part_there?(%{"at" => at, "value" => value} = part, shown, since, _touched) do
    others = for {at, other} <- differences(value, saved_part(shown, at), at), other != :only_there, do: at
    kind = part["kind"]

    # What was emptied isn't what has no value yet, and can have a default one
    emptied? = value != nil or Ops.fetch_part(shown, at) != :error

    others -- since == [] and emptied? and placed_after?(part, shown) and
      (kind == nil or to_string(saved_part(shown, kind_address(at))) == to_string(kind))
  end

  defp placed_after?(%{"at" => at, "after" => before}, shown) do
    {{key, name}, above} = List.pop_at(at, -1)
    rows = saved_part(shown, above ++ [key])
    index = Ops.item_index(rows, name)

    row_names(rows, above ++ [key]) == nil or
      after_one(List.delete_at(rows, index), before, 0, &Ops.same_row?(&1, &2, key)) == index
  end

  defp placed_after?(_part, _shown), do: true

  # What is otherwise in `there` than in the draft's `value`, at `at`: `{address, value}`,
  # by the names the rows have there. A row that isn't there comes whole, and a list
  # as `{:order, was, now}` when its rows are others, or in another order.
  # `:only_there` is a row the draft doesn't have, and `:no_place` what can't be put
  # in for certain.
  defp differences(value, there, at),
    do: for({at, other} <- other(value, there, Enum.reverse(at)), do: {Enum.reverse(at), other})

  defp other([%{} | _] = rows, there, [key | _above] = address) do
    names = Enum.map(rows, &Ops.lasting_name(&1, key))
    there = List.wrap(there)

    cond do
      :none not in names and names == Enum.uniq(names) ->
        other_rows(rows, there, address)

      length(rows) == length(there) and Enum.all?(Enum.zip(rows, there), fn {row, one} -> other(row, one, []) == [] end) ->
        []

      # Rows without a name are set whole
      :none in names ->
        [{address, rows}]

      true ->
        [{address, :no_place}]
    end
  end

  defp other(none, [%{} | _] = there, address) when none in [nil, []], do: other_rows([], there, address)

  defp other(%{} = value, %{} = there, address) when not is_struct(value) do
    for {key, value} <- inputs(value, address), other <- other(value, step(there, key), [key | address]), do: other
  end

  defp other(value, there, address) do
    cond do
      Recovery.checksum(value) == Recovery.checksum(there) -> []
      # A ref without data is stored so, or with none
      value in [nil, %{}] and there in [nil, %{}] -> []
      List.last(address) == "identifier_metas" -> [{address, dump_metas(value)}]
      true -> [{address, value}]
    end
  end

  defp other_rows(rows, there, [key | above] = address) do
    step = fn row -> [{key, with(:none <- Ops.row_key(row, key), do: Ops.lasting_name(row, key))} | above] end
    found = Enum.map(rows, &one_there(&1, there, key))
    was = Enum.filter(there, &(&1 in found))
    now = for {row, one} <- Enum.zip(rows, found), one != :no_place, do: Ops.identity_only(one || row, key)

    others =
      Enum.flat_map(Enum.zip(rows, found), fn
        {row, nil} -> [{step.(row), row}]
        {row, :no_place} -> [{step.(row), :no_place}]
        {row, one} -> other(row, one, step.(one))
      end)

    # Refs are drawn in the order of their module
    order = {address, {:order, Enum.map(was, &Ops.identity_only(&1, key)), now}}
    others = if key == "refs" or was == found, do: others, else: others ++ [order]
    others ++ for(row <- there, row not in found, do: {step.(row), :only_there})
  end

  defp one_there(row, there, key) do
    twin = if key == "refs", do: Enum.find(there, &(&1["name"] == row["name"]))

    case Ops.named(there, Ops.lasting_name(row, key)) do
      [one | _] -> one
      [] when twin == nil -> nil
      [] -> if fits?(row, nil, twin), do: twin, else: :no_place
    end
  end

  # A header has an id of its own, and a map its source
  defp inputs(params, ["data" | _above]), do: params
  defp inputs(params, _above), do: Map.drop(params, Ops.not_input())

  # A diff with the parts of the work alone, and rows by the names they have
  defp put_part(diff, [{key, name}], %{} = row), do: put_row(diff, key, name, fn _ -> row end)

  defp put_part(diff, [{key, name} | below], value),
    do: put_row(diff, key, name, &put_part(&1, below, value))

  # The rows a list has. One that was added comes with its own part
  defp put_part(diff, [key], [%{} | _] = names) do
    rows = List.wrap(diff[key])
    Map.put(diff, key, Enum.map(names, &(Ops.find_item(rows, Ops.row_key(&1, key)) || &1)))
  end

  defp put_part(diff, [key], value), do: Map.put(diff, key, value)
  defp put_part(diff, [key | below], value), do: Map.put(diff, key, put_part(Map.get(diff, key, %{}), below, value))

  defp put_row(diff, key, {field, value} = name, fun) do
    rows = List.wrap(diff[key])

    rows =
      case Ops.item_index(rows, name) do
        nil -> rows ++ [fun.(%{field => value})]
        index -> List.update_at(rows, index, fun)
      end

    Map.put(diff, key, rows)
  end
end

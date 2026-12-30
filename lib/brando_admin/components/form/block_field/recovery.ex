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
      params = Ops.block_params(block)

      parts =
        for {[_ | _] = address, _operations} <- Authors.from_block(authors[uid]),
            into: %{},
            do: {address, before_change(params, address)}

      {uid, %{module: module(params), parts: parts}}
    end
  end

  defp before_change(params, address) do
    beside = beside(params, address)
    value = if beside == nil, do: saved_part(params, address)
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

  # The saved picture that shows the same as the one a part is in, which is named
  # by that as long as it isn't saved
  defp beside(params, address) do
    with {picture, [_ | _]} <- until_picture(address),
         {:ok, %{"id" => id}} when id not in [nil, ""] <- Ops.fetch_part(params, picture),
         do: to_string(id),
         else: (_ -> nil)
  end

  defp until_picture(address) do
    index = Enum.find_index(address, &match?({"gallery_objects", {field, _id}} when field != "id", &1))
    if index, do: Enum.split(address, index + 1)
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

  defp once?(rows, name) do
    named = Enum.filter(rows, &Ops.same_item?(&1, name))
    # Of pictures that show the same, the one without an id
    length(named) == 1 or Enum.count(named, &(&1["id"] in [nil, ""])) == 1
  end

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
      |> put_known("was", part.was)
      |> put_known("names", part.names && dump_address(part.names))
      |> put_known("kind", kind(diff, address))
      |> put_known("typed", typed(address, mine))
      |> put_known("after", rows_before(address, diff))
      |> put_known("beside", part[:beside])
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
    stored = if saved, do: Ops.block_params(saved), else: %{}
    diff = Enum.reduce(fields, %{}, &put_part(&2, address(&1, stored), load(&1)))
    {filtered, missing} = filter.(saved, diff)
    fields = if missing == [], do: fields, else: Enum.flat_map(fields, &left(&1, diff, filtered, stored))
    {%{value | "fields" => fields}, missing}
  end

  defp in_fields(value, _saved, _filter), do: {value, []}

  defp left(field, before, now, stored) do
    address = address(field, stored)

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
      for({uid, value} <- in_order(values), do: {uid, Map.delete(value, "fields"), &place_ops(value, uid, &1, ctx)}) ++
        for({uid, %{"fields" => fields}} <- there, do: {uid, %{"fields" => fields}, &field_ops(fields, uid, &1, ctx)}) ++
        for {uid, value} <- removed, do: {uid, value, &removal_ops(value, uid, &1, ctx)}

    {ops, {left, now}} = Enum.flat_map_reduce(steps, {%{}, now}, &make/2)
    # A block somebody else had taken out can be in one its author took out later
    lost = for {uid, value} <- there, not Ops.known?(now, uid), into: %{}, do: {uid, value}
    left = Map.new(left, fn {uid, left} -> {uid, values[uid] |> Map.take(["module"]) |> Map.merge(left)} end)
    {ops, Map.merge(left, lost)}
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

  # Ops that all apply, or a refusal of `part` of the work in a block, which there
  # is no place for. Of its fields it can be some.
  defp make({uid, part, ops}, {left, now}) do
    {ops, made} = ops.(now)
    {applied, next} = Enum.flat_map_reduce(ops, now, &apply_op/2)

    rest =
      cond do
        made == false or length(applied) < length(ops) -> part
        made in [true, []] -> %{}
        true -> %{"fields" => made}
      end

    left = if rest == %{}, do: left, else: Map.update(left, uid, rest, &Map.merge(&1, rest))
    {Enum.map(applied, &{uid, &1}), {left, next}}
  end

  defp apply_op(op, now) do
    case Ops.apply_op(now, op) do
      {:ok, next} -> {[op], next}
      {:error, _} -> {[], now}
    end
  end

  defp place_ops(%{"inserted" => %{} = params} = value, uid, now, ctx) do
    parent = value["parent"]
    insertion = fn -> insertion(uid, parent, position(now, value), params) end

    cond do
      not (is_nil(parent) or Ops.known?(now, parent)) -> {[], false}
      not Ops.known?(now, uid) -> {[insertion.()], true}
      now.parents[uid] == parent -> content_ops(value, uid, now, ctx)
      # taken out, and brought back somewhere else as a new one
      value["removed"] -> {[{:delete, uid}, insertion.()], true}
      true -> {[], false}
    end
  end

  defp place_ops(value, uid, now, ctx),
    do: if(Ops.known?(now, uid), do: placement(value["place"], uid, now, ctx), else: {[], false})

  # Gone already is as good. What is elsewhere in this work goes there first
  defp removal_ops(value, uid, now, ctx) do
    below = Ops.descendants(now, uid)
    moves = for {left, place} <- value["left"] || %{}, left in below, do: placement(place, left, now, ctx)

    cond do
      not Ops.known?(now, uid) -> {[], true}
      Enum.all?(moves, &elem(&1, 1)) -> {Enum.flat_map(moves, &elem(&1, 0)) ++ [{:delete, uid}], true}
      true -> {[], false}
    end
  end

  defp insertion(uid, nil, at, params), do: {:insert, uid, at, %{"block" => params}}
  defp insertion(uid, parent, at, params), do: {:insert_child, parent, uid, at, params}

  # After the one it was put after. When that is gone, where it was
  defp position(now, %{"parent" => parent, "after" => before, "at" => at}) do
    siblings = if parent, do: Map.get(now.child_order, parent, []), else: now.order

    Enum.find_value(before, min(at, length(siblings)), fn
      nil -> 0
      uid -> with index when index != nil <- Enum.find_index(siblings, &(&1 == uid)), do: index + 1
    end)
  end

  defp placement(%{"parent" => parent} = place, uid, current, ctx) do
    now = without(current, uid)

    cond do
      parent && not Ops.known?(now, parent) -> {[], false}
      parent != now.parents[uid] and is_nil(parent) -> {[], false}
      parent != now.parents[uid] -> {move(uid, parent, position(now, place), ctx), true}
      parent -> {[{:reorder_children, parent, List.insert_at(now.child_order[parent], position(now, place), uid)}], true}
      true -> {[{:move, uid, position(now, place)}], true}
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

  # Who changed it, the draft or what is there, is not for us to say unasked. Nor
  # can we ever say whether a row that only what is there has was taken out by the
  # draft's author, or added by somebody since.
  defp content_ops(value, uid, now, ctx) do
    {fields, complete?} = differences(value, uid, now, ctx)
    {moves, placed?} = if moved?(value, uid, now), do: placement(value, uid, now, ctx), else: {[], true}

    cond do
      fields == [] and moves == [] ->
        {[], complete? and placed?}

      ctx.unasked? ->
        {[], false}

      true ->
        with {ops, left} <- set_fields(fields, uid, now, ctx), do: {moves ++ ops, left == [] and complete? and placed?}
    end
  end

  # As fields, and whether that is all of it
  defp differences(%{"inserted" => params} = value, uid, now, ctx) do
    {_saved, stored, shown} = there(uid, now, ctx)
    theirs = Enum.map(value["theirs"] || [], &load_address/1)
    others = for {address, other} <- others(params, shown, []), do: {Enum.reverse(address), other}
    {left, changed} = Enum.split_with(others, &match?({_address, :only_there}, &1))
    fields = for {address, other} <- changed, do: changed_field(address, other, params, stored)
    {fields, Enum.all?(left, fn {address, _} -> address in theirs end)}
  end

  defp changed_field(address, {:order, was, rows}, _params, stored),
    do: %{"at" => with_ids(address, stored), "value" => rows, "was" => was, "base" => nil}

  defp changed_field(address, value, params, stored),
    do: put_known(%{"at" => with_ids(address, stored), "value" => value, "base" => nil}, "kind", kind(params, address))

  # As long as something it was put after is there
  defp moved?(%{"parent" => parent, "after" => before} = place, uid, now) do
    siblings = if parent, do: now.child_order[parent], else: now.order

    Enum.any?(before, &(is_nil(&1) or &1 in siblings)) and
      position(without(now, uid), place) != Enum.find_index(siblings, &(&1 == uid))
  end

  # The values of a block or a row that are others there, the rows that aren't
  # there, that only what is there has, or that are in another order. Rows of one
  # name are told by their place, and what is another value in one finds none: it
  # can't be told for certain
  defp others(%{} = params, there, above) do
    for {key, value} <- inputs(params, above),
        other <- other(value, step(there, key), [key | above]),
        do: other
  end

  defp other([%{} | _] = rows, there, [key | above] = address) do
    names = Enum.map(rows, &Ops.lasting_name(&1, key))
    there = List.wrap(there)

    if :none not in names and names == Enum.uniq(names),
      do:
        Enum.flat_map(rows, &other_row(&1, there, key, above)) ++
          other_list(names, without_twins(there, rows, key), address),
      else: by_place(Enum.zip(names, rows), there, key, above)
  end

  defp other(none, [%{} | _] = there, address) when none in [nil, []], do: other_list([], there, address)

  defp other(%{} = value, %{} = there, address), do: others(value, there, address)
  defp other(value, there, address), do: differing(value, there, address)

  defp by_place(rows, there, key, above) do
    others = for {{name, row}, at} <- Enum.with_index(rows), do: {name, others(row, Enum.at(there, at), [])}
    fewer = if length(rows) < length(there), do: [{[key | above], :only_there}], else: []

    cond do
      length(rows) == length(there) and Enum.all?(others, &match?({_name, []}, &1)) -> []
      Enum.any?(rows, &match?({:none, _row}, &1)) -> [{[key | above], Enum.map(rows, &elem(&1, 1))}]
      true -> for({name, others} <- others, {at, value} <- others, do: {at ++ [{key, name} | above], value}) ++ fewer
    end
  end

  # The ref there is of a name is the one a draft has of it (`in_refs/2`)
  defp without_twins(there, rows, "refs"),
    do: Enum.reject(there, fn ref -> Enum.any?(rows, &(&1["name"] == ref["name"])) end)

  defp without_twins(there, _rows, _key), do: there

  # Refs are drawn in the order of their module
  defp other_list(names, there, [key | above] = address) do
    named = Enum.map(there, &{Ops.lasting_name(&1, key), Ops.identity_only(&1, key)})
    was = for {name, row} <- named, name in names, do: row
    now = for name <- names, do: with({^name, row} <- List.keyfind(named, name, 0, {name, Map.new([name])}), do: row)
    only = for {name, _row} <- named, name not in names, do: {[{key, name} | above], :only_there}
    if was == now or key == "refs", do: only, else: [{address, {:order, was, now}} | only]
  end

  defp other_row(row, there, key, above) do
    name = Ops.lasting_name(row, key)
    address = [{key, name} | above]

    case Enum.find(there, &Ops.same_item?(&1, name)) do
      nil -> [{address, row}]
      found -> others(row, found, address)
    end
  end

  defp differing(value, there, address) do
    cond do
      Recovery.checksum(value) == Recovery.checksum(there) -> []
      # A ref without data is stored so, or with none
      value in [nil, %{}] and there in [nil, %{}] -> []
      List.last(address) == "identifier_metas" -> [{address, dump_metas(value)}]
      true -> [{address, value}]
    end
  end

  # The block as it is saved, as it is told by what there is of it, and as it is
  # shown
  defp there(uid, now, ctx) do
    saved = if block = ctx.saved[uid], do: Ops.block_params(block), else: %{}
    # A colleague's block that isn't saved is told by what the session has
    stored = if saved == %{}, do: diff(now, uid), else: saved
    {saved, stored, with_changes(stored, diff(now, uid))}
  end

  # With the fields that are left. A new row that somebody took out isn't put back
  # unasked
  defp field_ops([], _uid, _now, _ctx), do: {[], []}

  defp field_ops(fields, uid, now, ctx),
    do: if(Ops.known?(now, uid), do: field_ops_of(fields, uid, now, ctx), else: {[], fields})

  defp field_ops_of(fields, uid, now, ctx) do
    {_saved, stored, _shown} = there(uid, now, ctx)
    {taken, rest} = Enum.split_with(fields, &(ctx.unasked? and &1["taken"] == true and is_list(List.last(&1["at"]))))
    rest = for field <- rest, do: Map.merge(field, %{"at" => address(field, stored), "of" => field})
    {ops, left} = set_fields(rest, uid, now, ctx)
    left = taken ++ Enum.map(left, & &1["of"])
    {ops, Enum.filter(fields, &(&1 in left))}
  end

  # A field that is in several parts, each `"of"` it, is left whole
  defp set_fields(fields, uid, now, ctx) do
    root? = uid in now.order
    {saved, stored, shown} = there(uid, now, ctx)
    marks = now |> Ops.marks(uid) |> Authors.from_block()
    {fields, others} = in_refs(fields, shown)
    was = known_rows(fields)
    fields = Enum.flat_map(fields, &in_row(&1, saved, shown, was))
    there? = &(there?(&1["at"], shown, was) and not beside?(&1, shown))
    {kept, left} = Enum.split_with(fields, &(there?.(&1) and not overtaken?(&1, stored, marks, ctx)))
    diff = Enum.reduce(kept, %{}, &(&2 |> put_part(&1["at"], load(&1)) |> put_kind(&1)))
    places = places(kept, shown, diff)
    diff = Enum.reduce(places, diff, &put_part(&2, &1["at"], &1["value"]))
    kept = kept ++ places
    parts = Map.new(kept, &{&1["at"], []})
    # A row that is added without its list says nothing of the others there
    was = known_rows(kept)

    ops =
      for {path, value, _authors} <- Settlement.changes(parts, diff, &Map.get(was, &1, []), shown) do
        {:set_field, uid, if(root?, do: ["block" | path], else: path), value, nil}
      end

    # A table takes no row back that somebody has removed from it
    {ops, others ++ if(Enum.any?(ops, &Ops.removed_rows?(now, &1)), do: fields, else: left)}
  end

  # The lists of `diff` with rows that are added to them, each after the one it was
  # put after, whoever has changed the list
  defp places(fields, shown, diff) do
    lists = Map.new(fields, &{&1["at"], &1["was"] || []})

    added =
      for %{"at" => at, "after" => before} <- fields,
          {{key, name}, above} = List.pop_at(at, -1),
          do: {above ++ [key], {name, before}}

    for {list, added} <- Enum.group_by(added, &elem(&1, 0), &elem(&1, 1)) do
      key = List.last(list)
      there = row_names(saved_part(shown, list), list) || []
      others = for row <- saved_part(diff, list), not List.keymember?(added, Ops.row_key(row, key), 0), do: row
      others = Enum.map(others, &Ops.identity_only(&1, key))
      rows = if was = lists[list], do: Ops.merge_list(was, others, there, key), else: there
      %{"at" => list, "was" => there, "value" => Enum.reduce(added, rows, &put_after(&1, &2, key))}
    end
  end

  defp put_after({{field, value}, before}, rows, key) do
    one? = fn row, other -> Ops.same_row?(row, other) or Ops.row_key(row, key) == Ops.row_key(other, key) end
    at = Enum.find_value(before, fn row -> Enum.find_index(rows, &one?.(&1, row)) end)
    # With none of them there, all that is there came after it
    List.insert_at(rows, if(at, do: at + 1, else: 0), %{field => value})
  end

  defp known_rows(fields), do: for(%{"was" => was, "at" => at} <- fields, into: %{}, do: {at, was})

  # A block has a ref of a name once. What was typed in one that was added goes in
  # the one the block has by then, as it does while both are open (`Ops`), unless
  # the draft takes that out. What the draft has of that itself is newer. But for a
  # gallery, that is another one, and for one of another type, where it is lost.
  defp in_refs(fields, shown) do
    out = for %{"at" => ["refs"], "was" => was, "value" => value} <- fields, ref <- was -- List.wrap(value), do: ref
    there = for ref <- List.wrap(shown["refs"]), not Enum.any?(out, &Ops.same_row?(&1, ref)), do: ref

    added =
      for %{"at" => [{"refs", id} = step], "value" => %{"name" => name} = value} = field when is_binary(name) <- fields,
          Ops.fetch_part(shown, [step]) == :error,
          ref <- [Enum.find(there, &(&1["name"] == name))],
          ref != nil or field["part"] == true,
          do: {id, ref, is_nil(ref) or gallery?(ref) or gallery?(value) or another_type?(field, ref)}

    twins = Map.new(added, fn {id, ref, _another?} -> {id, ref} end)
    left = for {id, _ref, true} <- added, do: [{"refs", id}]
    {refs, rest} = Enum.split_with(fields, &match?(%{"at" => [{"refs", id}]} when is_map_key(twins, id), &1))
    # What was typed in one that somebody took out is older
    refs = Enum.sort_by(refs, &(&1["taken"] != true))
    {left, fields} = Enum.split_with(refs ++ rest, &(&1["at"] in left))
    {Enum.flat_map(fields, &in_ref(&1, twins)), left}
  end

  defp gallery?(ref), do: ref["gallery"] != nil or ref["gallery_id"] != nil
  defp type(ref), do: with(%{"type" => type} <- ref["data"], do: type)

  # A setting beside the data is one of every type
  defp another_type?(%{"typed" => typed, "value" => value}, ref),
    do: Enum.any?(typed, &(hd(&1) == "data")) and type(ref) != type(value)

  defp another_type?(%{"value" => value}, ref), do: type(ref) != type(value)

  defp in_ref(%{"at" => [{"refs", id}], "value" => value} = field, twins) when is_map_key(twins, id) do
    at = {"refs", Ops.row_key(twins[id], "refs")}

    changed =
      if typed = field["typed"],
        do:
          for(part <- typed, part = load_address(part), {:ok, value} <- [Ops.fetch_part(value, part)], do: {part, value}),
        else: leaves(value, twins[id])

    for {below, value} <- changed, do: %{"at" => [at | below], "value" => value, "base" => nil, "of" => field["of"]}
  end

  defp in_ref(%{"at" => ["refs"], "value" => [_ | _] = refs} = field, twins) do
    named = fn ref -> if twin = twins[Ops.row_key(ref, "refs")], do: Ops.identity_only(twin, "refs"), else: ref end
    [%{field | "value" => refs |> Enum.map(named) |> Enum.uniq()}]
  end

  defp in_ref(field, _twins), do: [field]

  defp put_kind(diff, %{"kind" => kind, "at" => address}), do: put_part(diff, kind_address(address), kind)
  defp put_kind(diff, _field), do: diff

  # The block with what is changed in it, whose rows can be somebody else's
  defp with_changes(%{} = stored, %{} = diff) when not is_struct(stored) and not is_struct(diff),
    do: Map.merge(stored, diff, fn _key, was, now -> with_changes(was, now) end)

  defp with_changes([%{} | _] = was, [%{} | _] = rows) do
    for row <- rows, saved = Enum.find(was, %{}, &Ops.same_row?(row, &1)), do: with_changes(saved, row)
  end

  defp with_changes(_was, now), do: now

  # A gallery that isn't saved can be there too, from a colleague's draft, with
  # what they typed in its pictures. Each picture is put in by itself then.
  defp in_row(%{"at" => [_, "gallery"] = at, "value" => %{} = value} = field, saved, shown, known) do
    there = saved_part(shown, at)
    {pictures, gallery} = Map.pop(value, "gallery_objects")
    names = row_names(pictures, at ++ ["gallery_objects"])

    if is_map(there) and there["id"] == nil and value["id"] == nil and names != nil do
      rows =
        for picture <- pictures, step = {"gallery_objects", Ops.row_key(picture, "gallery_objects")} do
          %{field | "at" => at ++ [step], "value" => picture}
        end

      list = Map.merge(field, %{"at" => at ++ ["gallery_objects"], "value" => names, "was" => []})
      in_parts(field, leaves(gallery, there), saved) ++ [list | Enum.flat_map(rows, &in_row(&1, saved, shown, known))]
    else
      [field]
    end
  end

  # A row that was added can be there: somebody else has changed something in
  # it, and that is back before it, or it took the place of a saved one with its
  # name, as the ones of a revision do. What it holds is put in that then.
  defp in_row(%{"at" => address, "value" => value} = field, saved, shown, known) do
    with true <- is_tuple(List.last(address)),
         {:ok, %{} = row} <- Ops.fetch_part(shown, address),
         was = saved_part(saved, address),
         true <- was == nil or replaced?(address, known) do
      in_parts(field, leaves(value, row), saved)
    else
      _ -> [field]
    end
  end

  # What it goes in is there, and so is its place (`"after"`)
  defp in_parts(%{"at" => address} = field, parts, saved) do
    was = saved_part(saved, address)
    field = Map.delete(field, "after")

    for {at, value} <- parts,
        at = address ++ at,
        do: %{field | "at" => at, "value" => value, "base" => base_in(field, was, at, saved)}
  end

  # What is in a row that hasn't changed hasn't either
  defp base_in(%{"at" => address, "base" => base}, was, at, saved),
    do: if(was != nil and checksum(address, was) == base, do: checksum(at, saved_part(saved, at)), else: base)

  defp replaced?(address, known) do
    {{key, name}, above} = List.pop_at(address, -1)
    known |> Map.get(above ++ [key], []) |> Enum.any?(&Ops.same_item?(&1, name))
  end

  defp leaves(value, row, above \\ [])
  defp leaves(same, same, _above), do: []

  defp leaves(%{} = value, %{} = row, above) do
    for {key, value} <- value |> Map.delete("key") |> inputs(above), {at, value} <- leaves(value, row[key], [key]) do
      {[key | at], value}
    end
  end

  defp leaves(value, _row, _above), do: [{[], value}]

  # A header has an id of its own, and a map its source
  defp inputs(params, ["data" | _above]), do: params
  defp inputs(params, _above), do: Map.drop(params, Ops.not_input())

  # Where it is in the block now, whose rows can have been saved as new ones
  defp address(%{"at" => at, "names" => names}, stored) do
    at = load_address(at)
    if named_once?(rows_of(at), stored), do: at, else: names |> load_address() |> with_ids(stored)
  end

  defp address(%{"at" => at}, _stored), do: load_address(at)

  defp with_ids([{key, name} | below], stored) do
    rows = List.wrap(step(stored, key))
    row = if once?(rows, name), do: Ops.find_item(rows, name)
    [{key, if(row, do: Ops.row_key(row, key), else: name)} | with_ids(below, row)]
  end

  defp with_ids([key | below], stored), do: [key | with_ids(below, step(stored, key))]
  defp with_ids([], _stored), do: []

  # The rows it is in are there, and one that was added isn't yet: a row with
  # its name has been saved since, or is somebody else's. Not so one its list
  # had already (`was`, by list): that shows the same picture, which was picked
  # once more.
  defp there?(address, stored, was) do
    {last, above} = List.pop_at(address, -1)

    named_once?(rows_of(above), stored) and
      (is_binary(last) or another?(Ops.fetch_part(stored, address), above, last, was))
  end

  defp another?(:error, _above, _row, _was), do: true
  defp another?({:ok, row}, above, {key, _}, was), do: Enum.any?(was[above ++ [key]] || [], &Ops.same_row?(&1, row))

  defp rows_of(address), do: address |> Enum.reverse() |> Enum.drop_while(&is_binary/1) |> Enum.reverse()

  defp named_once?([], _params), do: true

  defp named_once?([{key, name} | below], params) do
    rows = List.wrap(step(params, key))
    once?(rows, name) and named_once?(below, Ops.find_item(rows, name))
  end

  defp named_once?([key | below], params), do: named_once?(below, step(params, key))

  # Whether all there is under a picture's name is the saved one it is not
  defp beside?(%{"beside" => id, "at" => address}, params), do: id == beside(params, address)
  defp beside?(_field, _params), do: false

  defp overtaken?(_field, _stored, _marks, %{unasked?: false}), do: false

  defp overtaken?(%{"at" => address} = field, stored, marks, %{account: account}) do
    saved = if not beside?(field, stored), do: saved_part(stored, address)
    changed? = not is_tuple(List.last(address)) and field["base"] != checksum(address, saved)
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

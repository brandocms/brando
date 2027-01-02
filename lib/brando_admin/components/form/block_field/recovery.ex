defmodule BrandoAdmin.Components.Form.BlockField.Recovery do
  @moduledoc """
  An account's own unsaved work in a block field, as the edit session has it
  stored (`Brando.EditSession.Recovery`) and as it is applied again.

  A block somebody has worked in is one edit at `["blocks", field, uid]`. Its
  value has what of the block is that account's (`Authors`):

    * `"inserted"` — the block, when it is theirs and not saved: whole, without
      the fields somebody else changed last. With `"parent"`, `"after"` and
      `"at"`, its place, and in `"theirs"` the rows others have in it;
    * `"removed"` — they took a saved block out, or the one it was `"in"`. What was
      in it and is somewhere else now, by whoever moved it, is not gone: `"left"`
      has its place, by uid;
    * `"place"` — they moved it: `"parent"`, `"after"` and `"at"`, and the parent it
      had as it is saved (`"from"`);
    * `"fields"` — what they changed in it: each with its address (`"at"`),
      the `"value"`, the checksum of the saved value they changed (`"base"`),
      for a list the names of the rows it had (`"was"`), and in a ref's data its
      type (`"kind"`): as any other the value would be lost. `"taken"` when it was
      in a row somebody else took out (`Ops.rows_out/1`). For a ref that was
      added, what was changed in it since (`"typed"`). One that somebody else had
      added and has taken out has that alone (`"part"`). Another row that was
      added has the ones before it (`"after"`). Rows are named by the name they
      have for good, never by index (`Ops.identity/2`). A saved variable, or one in a
      table row, has its id beside it (`"id"`), for when its definition has given it
      another key;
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

  alias Brando.Content.BlockIdentity
  alias Brando.Content.IdentifierMetas
  alias Brando.Drafts.Params
  alias Brando.EditSession.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.GoneWork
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
    for {uid, block} <- rows |> BlockIdentity.index() |> Map.take(Map.keys(authors)), into: %{} do
      params = Ops.block_params(block)

      parts =
        for {[_ | _] = address, _operations} <- Authors.from_block(authors[uid]),
            into: %{},
            do: {address, before_change(params, address)}

      {uid, %{module: module(params), parts: parts}}
    end
  end

  defp before_change(params, address) do
    value = saved_part(params, address)
    %{base: checksum(address, value), was: row_names(value, address), id: variable_id(params, address)}
  end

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
      names -> names |> Enum.map(&Map.delete(&1, "id")) |> Recovery.checksum()
    end
  end

  # Rows that can't be told apart are one value
  defp row_names([_ | _] = rows, address) do
    key = List.last(address)
    names = if is_binary(key), do: Enum.map(rows, &Ops.row_key(&1, key)), else: [:none]
    unless :none in names or names != Enum.uniq(names), do: Enum.map(rows, &Ops.identity_only(&1, key))
  end

  defp row_names(_value, _address), do: nil

  # The saved variable, or the cell, that an address goes through
  defp variable_id(params, address) do
    with at when at != nil <- Enum.find_index(address, &match?({"vars", _name}, &1)),
         {:ok, %{"id" => id}} <- Ops.fetch_part(params, Enum.take(address, at + 1)),
         do: id,
         else: (_ -> nil)
  end

  defp step(%{} = params, key) when not is_struct(params), do: params[key]
  defp step(_params, _key), do: nil

  @doc "Whose definition the unsaved block `uid` follows."
  @spec module(Ops.t(), Ops.uid()) :: map()
  def module(%Ops{} = state, uid), do: state |> diff(uid) |> module()

  defp module(params), do: params |> Map.take(["module_id", "module_origin"]) |> Params.snapshot()

  ## What is stored of it

  @doc """
  The unsaved work in `state`, the session's of the block field `field`, for
  `Brando.EditSession.Recovery.plan/4`. `base` is the field as it is saved,
  its structure without its rows, `saved` is what `saved_parts/2` gave
  for its rows. The options are `:streams`, the last input taken from each page in a
  block, by account and `stream/2`, `:set_back`, for what somebody has set back to
  what is saved (that is nothing to store, and is work where something else is there), and
  `:gone`, what there is in blocks that are gone (`GoneWork`), the latest first. What of that is
  lacking in a block that is there again is newer than what its author has in that.
  """
  @spec work(atom() | String.t(), Ops.t(), Ops.t(), saved(), keyword()) :: Recovery.work()
  def work(field, %Ops{authors: authors} = state, %Ops{} = base, saved, opts \\ []) do
    streams = opts[:streams] || fn _uid -> %{} end
    {in_gone, opts} = Keyword.pop(opts, :gone, [])

    gone =
      for {state, authors, remover} <- Ops.taken_out(state),
          do: {state, authors, &(elem(&1, 0) != remover), &Map.put(&1, :gone?, true)}

    rows =
      for {state, authors, remover, %{account: account} = row} <- Ops.rows_out(state),
          elem(account, 0) != remover,
          do: {state, authors, &(&1 == account), &row_out(&1, row, diff(state, hd(state.order)))}

    in_place = for {uid, %{place: _}} <- authors, back?(uid, state, base), do: uid

    for {state, authors, whose?, as_gone} <- [{state, authors, fn _account -> true end, & &1} | gone ++ rows],
        {uid, marks} <- authors,
        {author, _form} = account <- accounts(marks),
        whose?.(account),
        saved = Map.get(saved, uid, %{module: nil, parts: %{}}),
        work? = &(opts[:set_back] || not set_back?(&1, diff(state, uid), saved.parts, uid in in_place)),
        mine = Map.filter(marks, fn {part, operations} -> by?(operations, account) and work?.(part) end),
        mine != %{},
        reduce: in_gone(in_gone, field, state, opts) do
      work ->
        edit = edit({state, base}, uid, {marks, mine}, account, saved)
        streams = for {{^author, stream}, sequence} <- streams.(uid), into: %{}, do: {stream, sequence}
        edit = edit |> Map.put(:streams, streams) |> as_gone.()
        with_edit(work, account, ["blocks", to_string(field), uid], edit)
    end
  end

  defp with_edit(work, account, address, edit),
    do: Map.update(work, account, %{address => edit}, &Map.update(&1, address, edit, fn first -> both(first, edit) end))

  defp in_gone(all, field, state, opts) do
    for gone <- all,
        {account, edits} <- GoneWork.work(gone, field, opts),
        {[_, _, uid] = address, edit} <- edits,
        reduce: %{} do
      work ->
        gone = %{mark: {edit.mark, :gone}, gone?: not Ops.known?(state, uid), left?: true}
        with_edit(work, account, address, Map.merge(edit, gone))
    end
  end

  # What was in a row that somebody took out. `block` has the row, and not the ones
  # it was among (`before`)
  defp row_out(edit, %{written?: written?, after: before}, block) do
    read = fn ->
      {%{"fields" => fields} = value, nil, nil} = edit.read.()

      fields =
        for field <- in_ref_out(fields, block),
            do: field |> Map.replace("after", before) |> Map.put("taken", true)

      {%{value | "fields" => fields}, nil, nil}
    end

    Map.merge(edit, %{mark: {edit.mark, written?}, read: read, gone?: true, left?: written?})
  end

  # With what the account has in the block beside it. Last of its fields, it puts
  # the row back also when the list without it is the account's.
  defp both(first, row) do
    read = fn ->
      {{value, nil, nil}, {%{} = beside, nil, nil}} = {first.read.(), row.read.()}
      taken = List.wrap(beside["fields"])
      fields = List.wrap(value["fields"])
      typed = Enum.map(fields, & &1["at"])
      taken = for field <- taken, out_of_pick(field["at"]) not in typed, do: without_newer(field, value)
      {beside |> Map.merge(value) |> Map.put("fields", Enum.reduce(taken, fields, &add_taken/2)), nil, nil}
    end

    [gone?, left?] = for flag <- [:gone?, :left?], do: Map.get(first, flag, false) and Map.get(row, flag, false)
    streams = Map.merge(first.streams, row.streams)
    Map.merge(first, %{mark: {first.mark, row.mark}, streams: streams, read: read, gone?: gone?, left?: left?})
  end

  # The metas of an entry that is picked again are no longer in the row that was taken out
  defp out_of_pick([["block_identifiers" | _], "identifier_metas" | _] = at), do: tl(at)
  defp out_of_pick(at), do: at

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
         {:ok, %{"name" => name} = ref} when is_binary(name) <- Ops.fetch_part(block, load_address([step])),
         true <- ref["id"] in [nil, ""] do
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

  @doc "Whether `account` was the last to change something in the block `uid`, to what it is saved as too."
  @spec changed_by?(Ops.t(), Ops.uid(), Recovery.account()) :: boolean()
  def changed_by?(%Ops{} = state, uid, account),
    do: state |> Ops.marks(uid) |> Enum.any?(fn {_part, operations} -> by?(operations, account) end)

  @doc "The fields `op` sets: `{uid, address}`, named from the block."
  @spec changed(Ops.op()) :: [{Ops.uid(), [Authors.step()]}]
  def changed({:set_field, uid, path, _value, _rev}), do: [{uid, block_address(path)}]
  def changed({:set_fields, uid, changes, _rev}), do: for({path, _value} <- changes, do: {uid, block_address(path)})
  def changed(_op), do: []

  defp block_address(path), do: path |> Authors.address() |> Authors.in_block()

  @doc "What a page's `stream` is called for the field at `address`, in the store too."
  @spec stream(String.t(), [Authors.step()]) :: String.t()
  def stream(stream, address), do: "#{stream} #{Jason.encode!(dump_address(address))}"

  defp accounts(marks) do
    for {_part, operations} <- marks, %{author_id: id} = operation when not is_nil(id) <- operations, uniq: true do
      {id, to_string(operation.form || :default)}
    end
  end

  # Whether it is between the two blocks it is saved between, and those of the list that
  # are saved in it stand as they are saved: they can have moved along with it
  defp back?(uid, state, base) do
    [now, was] = for blocks <- [state, base], do: siblings(blocks, state.parents[uid])
    uid in was and Ops.neighbours(now, uid) == Ops.neighbours(was, uid) and now -- (now -- was) == was -- (was -- now)
  end

  @doc "Whether the field `part` of the block `uid` is what was `saved` there (`saved_parts/2`)."
  @spec as_saved?(Ops.t(), Ops.uid(), term(), map() | nil) :: boolean()
  def as_saved?(state, uid, [_ | _] = part, %{parts: parts}), do: set_back?(part, diff(state, uid), parts, false)
  def as_saved?(_state, _uid, _part, _saved), do: false

  defp set_back?(:place, _diff, _saved, in_place?), do: in_place?

  defp set_back?([_ | _] = part, diff, saved, _in_place?) do
    [{address, _}] = Map.to_list(Authors.from_block(%{part => []}))

    case {saved[address], Ops.fetch_part(diff, address)} do
      {%{was: [_ | _] = was}, {:ok, rows}} -> row_keys(rows, address) == row_keys(was, address)
      # The metas of an entry that was picked, and is no more
      {%{base: base}, {:ok, value}} -> checksum(address, if(value != IdentifierMetas.removed(), do: value)) == base
      _ -> false
    end
  rescue
    # One that can't be read is told where it is (`edit/5`)
    _ -> false
  end

  defp set_back?(_part, _diff, _saved, _in_place?), do: false

  defp row_keys(rows, address), do: Enum.map(rows, &Ops.row_key(&1, List.last(address)))

  defp edit({state, base}, uid, {marks, mine}, account, saved) do
    whole? = is_map_key(mine, :inserted)
    placed = if whole? or is_map_key(mine, :place), do: place(state, uid, account)
    placed = if whole? or placed == nil, do: placed, else: Map.put(placed, "from", base.parents[uid])
    named = if whole?, do: marks, else: mine
    parts = for {part, operations} <- named, do: {part, Enum.map(operations, & &1.id)}

    removed = if is_map_key(mine, :removed), do: removed({state, base}, uid, account), else: %{}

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
    case Settlement.complete(fn -> Settlement.attempt("one's own work", nil, fun) end) do
      {value, true} -> value
      {_value, false} -> raise "some of the work in a block could not be copied"
    end
  end

  # With the places of the saved blocks that were in it and are elsewhere now
  defp removed({state, base}, uid, account) do
    left =
      for below <- Ops.descendants(base, uid),
          Ops.known?(state, below) and not Ops.known?(state, base.parents[below]),
          into: %{},
          do: {below, place(state, below, account)}

    parent = base.parents[uid]
    put_known(%{"removed" => true, "left" => left}, "in", if(parent && not Ops.known?(state, parent), do: parent))
  end

  defp value(state, uid, marks, mine, placed, account, saved) do
    diff = diff(state, uid)

    cond do
      is_map_key(mine, :inserted) and Ops.known?(state, uid) ->
        own = diff |> put_known("sync_uid", state.sources[uid]) |> whole(uid, Authors.from_block(marks), account)
        theirs = for {address, _new?} <- Ops.taken_rows(diff, own), do: dump_address(address)
        placed |> Map.put("inserted", own) |> Map.merge(if(theirs == [], do: %{}, else: %{"theirs" => theirs}))

      Ops.known?(state, uid) ->
        place = if placed, do: %{"place" => placed}, else: %{}
        Map.put(place, "fields", fields(diff, Authors.from_block(marks), mine, account, saved.parts))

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
    diff
    |> Map.put("uid", uid)
    |> OwnWork.block(marks, author_id)
    |> Map.drop(["children", "rendered_html", "rendered_at"])
    |> Map.replace_lazy("identifier_metas", &plain_metas/1)
    |> Params.snapshot()
  end

  defp plain_metas({:merge, _changes} = metas), do: IdentifierMetas.merge(nil, metas)
  defp plain_metas(metas), do: metas

  # Where the block is, is its place's to say
  defp fields(diff, marks, mine, account, saved) do
    mine = for {[_ | _] = address, _} <- Authors.from_block(mine), address != ["sequence"], do: address
    added = Enum.filter(mine, &is_tuple(List.last(&1)))
    alike = Enum.filter(mine, &alike?(Ops.fetch_part(diff, &1), &1))

    for address <- Enum.sort(mine),
        not Enum.any?(added, &Authors.under?(address, &1)),
        not Enum.any?(alike, &in_list?(address, &1)),
        {:ok, value} <- [Ops.fetch_part(diff, address)],
        part = saved[address] || %{base: nil, was: came_with(value, address, marks), id: nil},
        own <- own(address, value, part.was, marks, account) do
      %{"at" => dump_address(address), "value" => dump(address, own, part.was, added), "base" => part.base}
      |> put_known("was", part.was || if(match?({:list, _was, _rows}, own), do: []))
      |> put_known("id", variable_id(diff, address) || part.id)
      |> put_known("kind", kind(diff, address))
      |> put_known("typed", typed(address, mine))
      |> put_known("after", rows_before(address, diff))
    end
  end

  # The rows before one that was added, the nearest first. Its list can be the
  # work of somebody else, who has changed it last. Refs are drawn where their
  # module has them.
  defp rows_before(address, diff) do
    with {{key, _name}, above} when key != "refs" <- List.pop_at(address, -1),
         {:ok, rows} <- Ops.fetch_part(diff, above ++ [key]),
         [_ | _] <- row_names(rows, above ++ [key]) do
      Ops.rows_before(diff, address)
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
  defp own(address, value, was, marks, {author_id, _form}) do
    {last, above} = List.pop_at(address, -1)

    {key, value} =
      cond do
        is_tuple(last) -> {elem(last, 0), {:list, [], [value]}}
        row_names(value, address) != nil -> {last, {:list, was || [], value}}
        true -> {last, value}
      end

    case OwnWork.value(value, above ++ [key], marks, author_id) do
      {:ok, {:list, _was, rows}} when is_tuple(last) -> Enum.take(rows, 1)
      {:ok, own} -> [own]
      :error -> []
    end
  end

  # A list is the names of its rows: what is saved, and what was added with a
  # part of its own, is told elsewhere.
  defp dump(address, {:list, _was, rows}, was, added) do
    {key, above} = List.pop_at(address, -1)
    added = for address <- added, {^above, [{^key, name}]} <- [Enum.split(address, length(above))], do: name
    known = added ++ Enum.map(was || [], &Ops.row_key(&1, key))
    for row <- rows, do: if(Ops.row_key(row, key) in known, do: Ops.identity_only(row, key), else: Params.snapshot(row))
  end

  defp dump(["identifier_metas" | _], value, _was, _added), do: dump_metas(value)
  defp dump([{"block_identifiers", _}, "identifier_metas" | _], value, _was, _added), do: dump_metas(value)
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

  @doc "An address (`Authors.address/1`) as a draft has it."
  @spec dump_address([Authors.step()]) :: [String.t() | [term()]]
  def dump_address(address) do
    Enum.map(address, fn
      {key, {name, value}} -> [key, name, value]
      key -> key
    end)
  end

  @doc "The address that a draft has so (`dump_address/1`)."
  @spec load_address([String.t() | [term()]]) :: [Authors.step()]
  def load_address(address) do
    Enum.map(address, fn
      [key, name, value] -> {key, {name, value}}
      key -> key
    end)
  end

  @doc """
  What was typed at `address` in the block `params` as a field of a draft, and the module the
  block follows. What has no place has no params: the metas of an entry then go by its row,
  which says whether they have one when the draft is looked at.
  """
  @spec typed_field([Authors.step()], term(), Ops.params()) :: {map(), map()}
  def typed_field(["identifier_metas", entry | _] = address, value, params) when params == %{},
    do: address |> Ops.in_row_of(IdentifierMetas.identifier_id(entry)) |> typed_field(value, params)

  def typed_field(address, value, params) do
    base = checksum(address, saved_part(params, address))
    field = %{"at" => dump_address(address), "value" => dump(address, value, nil, []), "base" => base}
    field = field |> put_known("id", variable_id(params, address)) |> put_known("kind", kind(params, address))
    {field, module(params)}
  end

  ## Applied again

  @doc """
  `values`, the work by block uid, without the media that is gone since: the
  block keeps what it has saved. `filter` is `Brando.Drafts.Media.filter_block/2`.
  Returns where it was in each block too.
  """
  @spec without_missing_media(%{optional(Ops.uid()) => map()}, [struct()], (struct() | nil, map() -> {map(), list()})) ::
          {%{optional(Ops.uid()) => map()}, [{Ops.uid(), {list(), atom()}}]}
  def without_missing_media(values, rows, filter) do
    saved = BlockIdentity.index(rows)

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
    {ops, left, _now} = make_again(values, rows, now, opts)
    {ops, left}
  end

  # With the field as it is once the ops are made
  defp make_again(values, rows, now, opts) do
    ctx = %{
      saved: BlockIdentity.index(rows),
      account: opts[:account],
      unasked?: opts[:unasked] == true,
      removed: for({uid, _value} = edit <- values, removal?(edit), do: uid)
    }

    # What is taken out can hold something this work puts elsewhere
    {removed, there} = values |> Enum.sort() |> Enum.split_with(&removal?/1)

    steps =
      for({uid, value} <- in_order(values), do: {uid, &place_ops(value, uid, &1, ctx)}) ++
        for({uid, %{"fields" => fields}} <- there, do: {uid, &field_ops(fields, uid, &1, ctx)}) ++
        for {uid, value} <- removed, do: {uid, &removal_ops(value, uid, &1, ctx)}

    by = with {id, form} <- ctx.account, do: Authors.operation(id, form, :restored)
    {ops, now} = Enum.flat_map_reduce(steps, now, &make(&1, &2, by))
    {ops, left_of(values, now, ctx), now}
  end

  @doc """
  What of `values`, the work of `account` by block uid, `now` lacks, the field on its
  saved `rows`. What somebody else has done to the same is theirs until it is saved.
  """
  @spec left_of(%{optional(Ops.uid()) => map()}, [struct()], Ops.t(), Recovery.account()) :: %{
          optional(Ops.uid()) => map()
        }
  def left_of(values, rows, %Ops{} = now, account),
    do: left_of(values, now, %{account: account, saved: BlockIdentity.index(rows)})

  defp left_of(values, now, ctx) do
    for {uid, value} <- values, left = missing(value, uid, now, ctx), left != %{}, into: %{} do
      {uid, value |> Map.take(["module"]) |> Map.merge(left)}
    end
  end

  @doc "The blocks `uids` as `now` has them, on its saved `rows`: their params."
  @spec shown(Ops.t(), [struct()], [Ops.uid()]) :: %{optional(Ops.uid()) => Ops.params()}
  def shown(%Ops{} = now, rows, uids) do
    ctx = %{saved: BlockIdentity.index(rows)}
    for uid <- uids, Ops.known?(now, uid), into: %{}, do: {uid, uid |> there(now, ctx) |> elem(2)}
  end

  @doc "Those of `values`, by uid, that make nothing else of the blocks in `rows` than they are."
  @spec saved(%{optional(Ops.uid()) => map()}, [struct()]) :: [Ops.uid()]
  def saved(values, rows) do
    was = Ops.from_entry_blocks(rows)
    {_ops, left, now} = make_again(values, rows, was, [])
    uids = Map.keys(values) -- Map.keys(left)
    [before, after_it] = for state <- [was, now], do: shown(state, rows, uids)

    for uid <- uids,
        shown_alike?(before[uid], after_it[uid]),
        not is_map_key(values[uid], "place") or back?(uid, now, was),
        do: uid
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

  defp make({uid, ops}, now, by) do
    Enum.flat_map_reduce(ops.(now), now, fn op, now ->
      case Ops.apply_op(now, op, by) do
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

  defp place_ops(%{"place" => place}, uid, now, ctx) do
    moved? = is_map_key(place, "from") and now.parents[uid] not in [place["from"], place["parent"]]
    others? = ctx.unasked? and (moved? or others_in?(Map.take(Ops.marks(now, uid), [:place]), ctx))
    # Somebody had taken it out of the one it was put in before that went
    gone? = not Ops.known?(now, uid) or place["parent"] in ctx.removed
    if others? or gone?, do: [], else: placement(place, uid, now)
  end

  defp place_ops(_value, _uid, _now, _ctx), do: []

  # Gone already is as good. What is elsewhere in this work goes there first
  defp removal_ops(value, uid, now, ctx) do
    below = Ops.descendants(now, uid)
    moves = for {left, place} <- value["left"] || %{}, left in below, do: placement(place, left, now)
    others? = ctx.unasked? and others_under?(uid, now, ctx)
    if removed?(value, uid, now) or [] in moves or others?, do: [], else: Enum.concat(moves) ++ [{:delete, uid}]
  end

  # Whether somebody has done something in what goes: all of what was taken out as one
  defp others_under?(uid, now, ctx) do
    out = uid |> Stream.iterate(&now.parents[&1]) |> Enum.take_while(&(&1 in ctx.removed))
    top = List.last(out) || uid
    Enum.any?([top | Ops.descendants(now, top)], &others_in?(Ops.marks(now, &1), ctx))
  end

  # One that went with the block it was in has not gone with that when it is elsewhere
  defp removed?(value, uid, now),
    do: not Ops.known?(now, uid) or (value["in"] != nil and now.parents[uid] != value["in"])

  defp others_in?(_marks, %{account: nil}), do: false
  defp others_in?(marks, ctx), do: Enum.any?(marks, fn {_part, operations} -> not by?(operations, ctx.account) end)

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
  defp placement(%{"parent" => parent} = place, uid, current) do
    now = without(current, uid)

    cond do
      parent && not Ops.known?(now, parent) -> []
      parent != now.parents[uid] and is_nil(parent) -> []
      parent != now.parents[uid] -> [{:move_to_parent, uid, parent, position(now, place)}]
      parent -> [{:reorder_children, parent, List.insert_at(now.child_order[parent], position(now, place), uid)}]
      true -> [{:move, uid, position(now, place)}]
    end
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
    if(in_place?(value, uid, now), do: [], else: placement(value, uid, now)) ++ set(parts, uid, now, shown)
  end

  # The block as it is saved, as what there is of it tells, and as it is shown
  defp there(uid, now, ctx) do
    saved = if block = ctx.saved[uid], do: Ops.block_params(block), else: %{}
    # A colleague's block that isn't saved is told by what the session has
    stored = if saved == %{}, do: diff(now, uid), else: saved
    {saved, stored, with_changes(stored, diff(now, uid))}
  end

  # The block with what is changed in it, whose rows can be somebody else's
  defp with_changes(stored, {:merge, metas}), do: IdentifierMetas.merge(stored, metas)

  defp with_changes(%{} = stored, %{} = diff) when not is_struct(stored) and not is_struct(diff),
    do: Map.merge(stored, diff, fn key, was, now -> with_changes(was, now, key) end)

  defp with_changes(_was, now), do: now

  defp with_changes([%{} | _] = was, [%{} | _] = rows, key) do
    for row <- rows, saved = Enum.find(was, %{}, &Ops.same_row?(row, &1, key)), do: with_changes(saved, row)
  end

  defp with_changes(was, now, _key), do: with_changes(was, now)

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
            not overtaken?(part, {stored, shown}, marks, ctx),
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
  # put after, whoever has changed the list. One that somebody took out was next to it
  # before those that are after it now.
  defp places(parts, shown, diff) do
    lists = for %{"was" => was, "at" => at} <- parts, into: %{}, do: {at, was}
    {out, rest} = Enum.split_with(parts, & &1["taken"])

    added =
      for %{"at" => at, "after" => before} <- rest ++ out, {step, above} = List.pop_at(at, -1), do: {above, step, before}

    for {{above, key}, added} <- Enum.group_by(added, fn {above, {key, _name}, _before} -> {above, key} end),
        list = above ++ [key],
        there = shown |> saved_part(list) |> List.wrap(),
        # Among rows that can't be told apart there is no place to tell
        there == [] or row_names(there, list) != nil do
      names = for {_above, {_key, name}, _before} <- added, do: name
      others = for row <- saved_part(diff, list), Ops.row_key(row, key) not in names, do: Ops.identity_only(row, key)
      there = Enum.map(there, &Ops.identity_only(&1, key))
      # Without the list, the rows the draft has something in say nothing of their order
      rows = if was = lists[list], do: Ops.merge_list(was, others, there, key), else: there
      rows = Enum.reject(rows, &(Ops.row_key(&1, key) in names))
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
  # a ref that was saved, in one somebody else took out since, and then the rest. What
  # is in another field, a picture in a gallery that was begun, comes after that.
  defp placed(fields, shown) do
    # A block has a ref of a name once, unless the draft takes that out
    out = for %{"at" => ["refs"], "was" => was, "value" => value} <- fields, ref <- was -- List.wrap(value), do: ref
    refs = for ref <- List.wrap(shown["refs"]), not Enum.any?(out, &Ops.same_row?(&1, ref, "refs")), do: ref

    twins =
      for %{"at" => [["refs", field, id]], "value" => %{"name" => name}} when is_binary(name) <- fields,
          twin = Enum.find(refs, &(&1["name"] == name)),
          into: %{},
          do: {{field, id}, twin}

    in_another? = fn at -> Enum.any?(fields, &(&1["at"] != at and List.starts_with?(at, &1["at"]))) end
    first? = &(&1["taken"] == true and not in_another?.(&1["at"]))

    fields
    |> Enum.sort_by(&{not first?.(&1), not match?([["refs", _by, _name], _ | _], &1["at"])})
    |> Enum.map(&{&1, &1 |> as_listed() |> parts(with_picks(shown, &1, fields), twins)})
  end

  # What is in the metas of an entry that the draft picks again has its place by then
  defp with_picks(shown, %{"at" => [["block_identifiers" | _], "identifier_metas" | _]}, fields) do
    picks = for %{"at" => [["block_identifiers", by, id]]} <- fields, do: %{by => id}
    Map.update(shown, "block_identifiers", picks, &(List.wrap(&1) ++ picks))
  end

  defp with_picks(shown, _field, _fields), do: shown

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

  # Where a field is in `params`. A definition can have given a variable another key, and
  # another variable its key
  defp place(field, params) do
    at = load_address(field["at"])
    by_id = if id = field["id"], do: Enum.map(at, &with({"vars", _name} <- &1, do: {"vars", {"id", id}}))
    (by_id && find(by_id, params)) || find(at, params)
  end

  # An address by the names the rows have in `params`: one that was added is `:new`
  # when it isn't there. `nil` for what is in a row that is gone, or that can't be
  # told from another.
  defp find([], _params), do: {:there, []}

  # The metas of a picked entry are the block's, and have a place while it is picked
  defp find([{"block_identifiers", name}, "identifier_metas" = key | below], params),
    do: if(Ops.named(params["block_identifiers"] || [], name) != [], do: {:there, [key | below]})

  defp find([{key, {field, _value} = name} | below], params) do
    case {params |> step(key) |> List.wrap() |> Ops.named(name), below} do
      {[row], _below} ->
        with {there, below} <- find(below, row), do: {there, [{key, Ops.row_key(row, key)} | below]}

      {[], []} when field != "id" ->
        {:new, [{key, name}]}

      _ ->
        nil
    end
  end

  defp find([key | below], params),
    do: with({there, below} <- find(below, step(params, key)), do: {there, [key | below]})

  # A row that was added can be there: somebody else has changed something in it,
  # and that is back before it, or it took the place of a saved one with its name,
  # as the ones of a revision do. So can a gallery that isn't saved, and the data of
  # what an empty slot was given. What it holds is put in that then.
  defp pieces(%{"new" => true} = part, _saved, _shown), do: [part]

  defp pieces(%{"at" => at, "value" => %{} = value} = part, saved, shown) do
    there = saved_part(shown, at)

    if is_map(there) and (is_tuple(List.last(at)) or same?(List.last(at), part, there, shown)) do
      others =
        for {at, other} <- differences(value, there, at), other not in [:only_there, :no_place], do: part(at, other)

      others = for piece <- others, do: part |> Map.take(["kind"]) |> Map.merge(piece) |> put_base(part, saved)
      if placed_after?(part, shown), do: others, else: [%{part | "value" => Map.new([elem(List.last(at), 1)])} | others]
    else
      [part]
    end
  end

  defp pieces(part, _saved, _shown), do: [part]

  defp same?("gallery", %{"value" => value}, there, _shown), do: value["id"] == nil and there["id"] == nil
  defp same?("data", %{"at" => at, "kind" => kind}, _there, shown), do: kind != nil and kind == kind(shown, at)
  defp same?(_last, _part, _there, _shown), do: false

  # What is in a row that hasn't changed hasn't either
  defp put_base(%{"at" => at} = piece, %{"at" => row, "base" => base}, saved) do
    was = saved_part(saved, row)
    same? = was != nil and checksum(row, was) == base
    Map.put(piece, "base", if(same?, do: checksum(at, saved_part(saved, at)), else: base))
  end

  defp overtaken?(_part, _stored, _marks, %{unasked?: false}), do: false

  # Rows that were put in or taken out meanwhile are merged with these (`Ops.merge_list/4`).
  # What can be another's too is the order, and what is in a row that goes.
  defp overtaken?(%{"at" => at, "was" => was, "value" => rows} = part, {_stored, shown}, marks, ctx) do
    key = List.last(at)
    there = shown |> saved_part(at) |> List.wrap()

    (Ops.moved?(was, rows, key) and Ops.moved?(was, there, key)) or
      others_in?(Map.filter(marks, fn {address, _} -> in_taken_out?(address, part) end), ctx)
  end

  defp overtaken?(%{"at" => at} = part, {stored, _shown}, marks, ctx) do
    found = find(at, stored)
    saved = if match?({:there, _at}, found), do: saved_part(stored, elem(found, 1))
    # A row that is there isn't moved, and one that isn't has nothing saved
    changed? = if is_tuple(List.last(at)), do: part["new"] != true, else: part["base"] != checksum(at, saved)
    changed? or others_in?(Map.take(marks, [at]), ctx)
  end

  # What somebody has in a row the list is without
  defp in_taken_out?([_ | _] = address, %{"at" => list, "was" => was, "value" => rows}) do
    {key, above} = List.pop_at(list, -1)

    case Enum.split(address, length(above)) do
      {^above, [{^key, name} | _]} ->
        Ops.find_item(List.wrap(was), name) != nil and Ops.find_item(List.wrap(rows), name) == nil

      _ ->
        false
    end
  end

  defp in_taken_out?(_address, _part), do: false

  defp load(%{"at" => ["identifier_metas" | _], "value" => value}), do: load_metas(value)
  defp load(%{"value" => value}), do: value

  ## What isn't there

  # What of the work in a block the field lacks: some fields, and the rest as one
  defp missing(value, uid, now, ctx) do
    {fields, block} = value |> Map.delete("module") |> Map.pop("fields", [])
    {_saved, _stored, shown} = there(uid, now, ctx)
    placed = placed(fields, shown)
    marks = now |> Ops.marks(uid) |> Authors.from_block()
    missing = if Ops.known?(now, uid), do: missing_fields(placed, shown, &others_same?(&1, marks, ctx)), else: fields
    fields = Enum.filter(fields, &(&1 in missing))
    others? = others_in?(Map.take(marks, if(block["place"], do: [:place], else: [:removed])), ctx)

    block =
      if block == %{} or (block_there?(block, uid, now, shown, set_at(placed)) and not others?), do: %{}, else: block

    if fields == [], do: block, else: Map.put(block, "fields", fields)
  end

  # Whether what a part has is there by somebody else, who can take it back. Which refs
  # there are is their module's to say.
  defp others_same?(%{"at" => ["refs"]}, _marks, _ctx), do: false

  defp others_same?(%{"at" => at, "value" => value}, marks, ctx) do
    others_in?(
      Map.filter(marks, fn {address, _operations} ->
        address == at or (Authors.under?(address, at) and Ops.fetch_part(value, Enum.drop(address, length(at))) != :error)
      end),
      ctx
    )
  end

  defp set_at(placed), do: for({_field, parts} <- placed, part <- parts || [], do: part["at"])

  # Whether a row that only what is there has was taken out by the draft's author, or
  # added by somebody since, we can't ever say. Unless they have something in it.
  defp block_there?(%{"inserted" => params} = value, uid, now, shown, set) do
    theirs = for at <- value["theirs"] || [], {:there, at} <- [at |> load_address() |> find(shown)], do: at
    known? = fn row -> Enum.any?(theirs ++ set, &List.starts_with?(&1, row)) end

    in_place?(value, uid, now) and
      Enum.all?(differences(params, shown, []), fn {at, other} -> other == :only_there and known?.(at) end)
  end

  defp block_there?(%{"removed" => true} = value, uid, now, _shown, _set), do: removed?(value, uid, now)
  defp block_there?(%{"place" => place}, uid, now, _shown, _set), do: in_place?(place, uid, now)

  # Its place is told as long as something it was put after is there
  defp in_place?(%{"parent" => parent, "after" => before} = place, uid, now) do
    siblings = siblings(now, parent)

    Ops.known?(now, uid) and now.parents[uid] == parent and
      (not Enum.any?(before, &(is_nil(&1) or &1 in siblings)) or
         position(without(now, uid), place) == Enum.find_index(siblings, &(&1 == uid)))
  end

  # What was typed again since is there instead
  defp missing_fields(placed, shown, others_same?) do
    set = set_at(placed)

    {missing, _since} =
      placed
      |> Enum.reverse()
      |> Enum.reduce({[], []}, fn {field, parts}, {missing, since} ->
        there? = &(&1["at"] in since or (part_there?(&1, shown, since, set) and not others_same?.(&1)))
        there? = parts != nil and Enum.all?(parts, there?)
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
    emptied? = value not in [nil, ""] or Ops.fetch_part(shown, at) != :error

    others -- since == [] and emptied? and placed_after?(part, shown) and
      (kind == nil or to_string(saved_part(shown, kind_address(at))) == to_string(kind))
  end

  # Others can have put theirs between
  defp placed_after?(%{"at" => at, "after" => before}, shown) do
    {{key, name}, above} = List.pop_at(at, -1)
    rows = saved_part(shown, above ++ [key])

    row_names(rows, above ++ [key]) == nil or
      after_one(rows, before, 0, &Ops.same_row?(&1, &2, key)) <= Ops.item_index(rows, name)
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
    names = Enum.map(rows, &Ops.row_key(&1, key))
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
      shown_alike?(value, there) -> []
      # A ref without data is stored so, or with none
      value in [nil, %{}] and there in [nil, %{}] -> []
      List.last(address) == "identifier_metas" -> [{address, dump_metas(value)}]
      true -> [{address, value}]
    end
  end

  # What a page typed is as its input had it, which wasn't cast
  defp shown_alike?(one, other),
    do:
      Recovery.checksum(one) == Recovery.checksum(other) or
        TypedInput.displayed(one) == TypedInput.displayed(other)

  defp other_rows(rows, there, [key | above] = address) do
    step = fn row -> [{key, Ops.row_key(row, key)} | above] end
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

    case Ops.named(there, Ops.row_key(row, key)) do
      [one | _] -> one
      [] when twin == nil -> nil
      [] -> if fits?(row, nil, twin), do: twin, else: :no_place
    end
  end

  # A header has an id of its own, and a map its source. The gallery of a picture is the
  # one it is in.
  defp inputs(params, ["data" | _above]), do: params
  defp inputs(params, [{"gallery_objects", _name} | _above]), do: Map.drop(params, ["gallery_id" | Ops.not_input()])
  defp inputs(params, _above), do: Map.drop(params, Ops.not_input())

  # A diff with the parts of the work alone, and rows by the names they have. The metas of an
  # entry that was taken out and picked again are its own, and so is what was typed in them.
  defp put_part({:replace, fields}, below, value), do: IdentifierMetas.replaced(put_part(fields, below, value))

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

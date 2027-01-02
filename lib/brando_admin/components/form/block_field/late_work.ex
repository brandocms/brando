defmodule BrandoAdmin.Components.Form.BlockField.LateWork do
  @moduledoc """
  The unsaved work an editor brings to an edit session that went on without
  them (`Brando.EditSession.join/4`, `:late`).

  A change that was made without having seen what it would replace doesn't replace it:

    * one that no session had confirmed goes in as any that was under way, but where
      somebody has done something since that this editor hasn't seen;
    * one this session has had is earlier than whatever is there instead;
    * any other is later than what the session began with, when this editor had
      seen that too, and earlier than what was done in it, or saved.

  It is told part by part (`BlockField.Authors`): a field, a variable, a row, a
  list, a block's place, a block. What comes in is put there as a draft is
  (`BlockField.Recovery.restore_parts/4`), but for what only an op can do, which is made
  again: a block comes back from the bin, or fills a slot. What doesn't is given back in the same
  form, for its author to look at. But for what isn't lost: a save has gone
  through with it, its author has changed it again, or the session keeps it with
  the row or the block somebody took out (`Ops.rows_out/1`, `Ops.taken_out/1`).

  Pure: `BlockField` makes the ops, and the form stores what is left.
  """

  alias Brando.EditSession.Recovery, as: Stored
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Replica
  alias BrandoAdmin.Components.Form.BlockField.Settlement

  @typedoc """
  Who comes, and with what: `:account`, `:held`, the state their field has, on the
  entry blocks `:loaded`, the state of it that a session had `:confirmed`, the ops
  none has (`:pending`), and the revisions it has `:seen` (`Replica.seen/1`).
  `:apart`, the blocks whose work is asked about by itself (`apart/3`). `:aside?`, nothing is to go in: the session never stood still for as long as it takes to compare.
  """
  @type joiner :: %{
          account: Stored.account(),
          held: Ops.t(),
          loaded: [struct()],
          confirmed: Ops.t(),
          pending: [Ops.op()],
          seen: [Replica.view()],
          apart: [Ops.uid()],
          aside?: boolean()
        }

  @typedoc """
  What the session shows (`:state`), on the entry blocks `:rows` as they are
  stored. It has `:seen` the revisions its work is from, and began with the
  operations `:known` at the last of `:began`.
  """
  @type session :: %{
          state: Ops.t(),
          rows: [struct()],
          seen: [Replica.view()],
          began: %{seen: [Replica.view()], known: [term()]}
        }

  @doc """
  The ops that make what comes in, in their order, and what is left of the work, by
  block, as a draft has it.
  """
  @spec bring(joiner(), session()) :: {[Ops.op()], %{optional(Ops.uid()) => map()}}
  def bring(%{account: {author, form} = account} = joiner, %{state: now, rows: rows} = session) do
    ctx = context(joiner, session)
    by = Authors.operation(author, form, :late)
    aside? = joiner.aside?
    again = if aside?, do: [], else: by_op(joiner, ctx)
    ctx = %{ctx | again: Enum.flat_map(again, &elem(&1, 1))}

    sorted =
      for {uid, marks} <- ctx.authors, into: %{} do
        parts = sort(uid, Authors.from_block(marks), ctx)
        {uid, if(aside?, do: Map.new(parts, fn {part, where} -> {part, where && :late} end), else: parts)}
      end

    {ops, left} = ctx |> work(sorted, :in) |> Recovery.restore_parts(rows, now, account: account)
    ops = Enum.map(ops, &elem(&1, 1))
    now = Enum.reduce(ops, now, &elem(make(&1, &2, by), 1))
    {made, now} = Enum.flat_map_reduce(again, now, fn {op, _did}, now -> again(op, now, ctx, by) end)

    # An op that has no place there leaves what it did
    unmade = for {op, did} <- again, op not in made, part <- did, do: part
    late = fn uid, {part, where} -> {part, if(where == :late or {uid, part} in unmade, do: :late)} end
    sorted = Map.new(sorted, fn {uid, parts} -> {uid, Map.new(parts, &late.(uid, &1))} end)
    late = ctx |> work(sorted, :late) |> together(out_before(joiner, ctx))
    {ops ++ made, late |> Recovery.left_of(rows, now, account) |> together(left)}
  end

  @doc """
  The blocks of `held` that are gone as `author` comes, with `now` there. What was in them is kept,
  and they are asked about it by itself (`BlockField.GoneWork`). One that is new and theirs isn't
  gone: it comes with them.
  """
  @spec apart(Ops.t(), Ops.t(), author_id :: term()) :: [Ops.uid()]
  def apart(%Ops{} = held, %Ops{} = now, author) do
    for [uid | _] = uids <- Ops.gone_blocks(held, now),
        not Enum.any?(Ops.marks(held, uid)[:inserted] || [], &(&1.author_id == author)),
        uid <- uids,
        do: uid
  end

  defp context(%{account: {author, form}} = joiner, %{state: now, rows: rows} = session) do
    [then, stored] = for rows <- [joiner.loaded, rows], do: Ops.from_entry_blocks(rows)
    held = %{joiner.held | bins: %{}, row_bins: %{}} |> in_form(author, form)
    authors = Map.drop(held.authors, joiner.apart)
    # with what is in the blocks and rows that were out already
    everything =
      joiner.held |> out() |> Enum.reduce(authors, &Map.merge(&1, &2, fn _uid, out, here -> Map.merge(out, here) end))

    had? = Replica.covers?(session.seen, joiner.seen)
    later? = not had? and Replica.covers?(joiner.seen, session.began.seen)
    confirmed = MapSet.new(Ops.operation_ids(joiner.confirmed))
    gone = for {uid, _status} <- joiner.confirmed.statuses, not Ops.known?(joiner.held, uid), do: uid

    uids =
      Enum.uniq(Map.keys(authors) ++ joiner.held.deleted ++ gone ++ Enum.flat_map(gone, &Ops.descendants(stored, &1)))

    had = Recovery.shown(joiner.confirmed, joiner.loaded, uids)

    %{
      author: author,
      account: joiner.account,
      held: held,
      authors: authors,
      then: then,
      stored: stored,
      loaded: Recovery.shown(then, joiner.loaded, Map.keys(authors)),
      now: now,
      shown: Recovery.shown(now, rows, Map.keys(authors)),
      # what this editor had seen, and what is saved
      drawn: joiner.confirmed,
      had: had,
      mine: if(joiner.pending == [], do: %{}, else: Recovery.shown(joiner.held, joiner.loaded, uids)),
      saved_as: {Recovery.shown(then, joiner.loaded, uids), Recovery.shown(stored, rows, uids)},
      saved: joiner.loaded |> Recovery.saved_parts(everything) |> with_added(everything, had),
      saved_now: Recovery.saved_parts(rows, authors),
      confirmed: confirmed,
      had?: had?,
      kept:
        for(marks <- out(now), {_uid, marks} <- marks, {_part, by} <- marks, one <- by, into: MapSet.new(), do: one.id),
      older: if(later?, do: Enum.into(session.began.known, confirmed), else: confirmed),
      # what an op does again (`by_op/2`)
      again: []
    }
  end

  # What an editor takes out of a list is told by the rows it had: the saved ones, and
  # those that were added since
  defp with_added(saved, authors, had) do
    Map.new(authors, fn {uid, marks} ->
      %{parts: parts} = block = Map.get(saved, uid, %{module: nil, parts: %{}})

      lists =
        for {[_ | _] = list, _by} <- Authors.from_block(marks),
            part = parts[list] || %{base: nil, was: nil, id: nil},
            [_ | _] = added <- [had[uid] |> rows_of(list) |> without(part.was || [], List.last(list))],
            told_apart?(added, list),
            added = Enum.map(added, &Ops.identity_only(&1, List.last(list))),
            into: %{},
            do: {list, %{part | was: (part.was || []) ++ added}}

      {uid, %{block | parts: Map.merge(parts, lists)}}
    end)
  end

  # Whose the work is that is kept of what somebody took out
  defp out(state),
    do: Enum.map(Ops.taken_out(state), &elem(&1, 1)) ++ Enum.map(Ops.rows_out(state), &elem(&1, 1))

  # The ops that are made again, with the parts each one changed
  defp by_op(%{pending: pending, confirmed: confirmed}, ctx) do
    {again, _state} =
      Enum.flat_map_reduce(pending, confirmed, fn op, before ->
        {_made, state} = make(op, before, Authors.operation(ctx.author, nil, make_ref()))
        {if(again?(op, ctx), do: [{op, did(before, state)}], else: []), state}
      end)

    again
  end

  defp again?({:restore, _bin}, _ctx), do: true
  defp again?({:remap_slot, uid, _destination, _params}, ctx), do: not unseen?({uid, :place}, ctx)
  defp again?(_op, _ctx), do: false

  defp did(before, state) do
    for {uid, marks} <- state.authors, {part, by} <- marks, by != (before.authors[uid] || %{})[part] do
      {uid, if(is_list(part), do: from_block(part), else: part)}
    end
  end

  # What somebody had taken out before is kept by a session that has had it
  defp out_before(_joiner, %{had?: true}), do: %{}
  defp out_before(joiner, ctx), do: values(%{joiner.held | authors: %{}}, ctx)

  defp make(op, now, by) do
    case Ops.apply_op(now, op, by) do
      {:ok, now} -> {[op], now}
      {:error, _reason} -> {[], now}
    end
  end

  # A block that was taken out, and is saved so, has nothing to come back with
  defp again({:restore, %{statuses: statuses}} = op, now, ctx, by) do
    gone? = Enum.any?(statuses, fn {uid, status} -> status == :persisted and not Ops.known?(ctx.stored, uid) end)
    if gone?, do: {[], now}, else: make(op, now, by)
  end

  defp again(op, now, _ctx, by), do: make(op, now, by)

  # Where a part is in the block as it is now. A ref that was taken from its module again
  # is another one of its name. `nil` when it has no place there.
  defp here(part, _uid, _ctx) when is_atom(part), do: part

  defp here(part, uid, ctx) do
    if shown = ctx.shown[uid] do
      {had, refs} = refs(uid, ctx)
      Enum.find([part, of_name(part, had, refs)], &(&1 != nil and rows_there?(&1, shown) and fits?(part, had, &1, refs)))
    end
  end

  # As this editor had them, and as they are
  defp refs(uid, ctx) do
    {List.wrap(diff(ctx.held, uid)["refs"]) ++ List.wrap((ctx.loaded[uid] || %{})["refs"]),
     List.wrap(ctx.shown[uid]["refs"])}
  end

  defp of_name([{"refs", ref} | below], had, refs) do
    name = in_ref(had, ref, ["name"])
    twin = name && Enum.find(refs, &(&1["name"] == name))
    if twin, do: [{"refs", Ops.row_key(twin, "refs")} | below]
  end

  defp of_name(_part, _had, _refs), do: nil

  # What is in a ref's data is of its type, and lost in one of another
  defp fits?([{"refs", ref}, "data", "data" | _], had, [{"refs", there} | _], refs) do
    [one, other] = for {refs, name} <- [{had, ref}, {refs, there}], do: in_ref(refs, name, ["data", "type"])
    one == nil or to_string(one) == to_string(other)
  end

  defp fits?(_part, _had, _there, _refs), do: true

  # A diff can have the ref without it
  defp in_ref(refs, name, path) do
    Enum.find_value(refs, fn ref ->
      with true <- Ops.same_item?(ref, name), {:ok, value} <- Ops.fetch_part(ref, path), do: value, else: (_ -> nil)
    end)
  end

  defp rows_there?(part, params) do
    Enum.all?(1..length(part), fn n ->
      row = Enum.take(part, n)
      is_binary(List.last(row)) or Ops.fetch_part(params, row) != :error
    end)
  end

  defp together(one, other), do: Map.merge(one, other, fn _uid, one, other -> Map.merge(one, other, &both/3) end)

  defp both("fields", one, other), do: one ++ other
  defp both(_key, one, _other), do: one

  # An account's work in another form of the entry comes in this one
  defp in_form(state, author, form) do
    named = fn operation -> if operation.author_id == author, do: %{operation | form: form}, else: operation end

    authors =
      Map.new(state.authors, fn {uid, marks} ->
        {uid, Map.new(marks, fn {part, operations} -> {part, Enum.map(operations, named)} end)}
      end)

    %{state | authors: authors}
  end

  # The work that was sorted `where`, by block, as a draft has it
  defp work(%{held: held} = ctx, sorted, where) do
    authors =
      for {uid, parts} <- sorted, into: %{} do
        named = if uid in held.order, do: &from_block/1, else: & &1

        {uid, Map.reject(held.authors[uid], fn {part, by} -> own(by, ctx) != nil and parts[named.(part)] != where end)}
      end

    values(%{held | authors: authors}, ctx)
  end

  # The rest comes when some of it can't be copied
  defp values(state, ctx) do
    work = Recovery.work("", state, ctx.then, ctx.saved, set_back: true)

    for {["blocks", _field, uid], edit} <- work[ctx.account] || %{},
        value = Settlement.attempt("a late block", nil, fn -> elem(edit.read.(), 0) end),
        into: %{},
        do: {uid, value}
  end

  defp from_block(part), do: %{part => []} |> Authors.from_block() |> Map.keys() |> hd()

  ## Which stays

  # Where each part of a block goes that the author has changed: `:in` the field, or
  # `:late`. Nowhere is `nil`. What is new takes along all it holds.
  defp sort(uid, marks, ctx) do
    mine = for {part, operations} <- marks, operation = own(operations, ctx), into: %{}, do: {part, operation}
    new = for {part, _operation} <- mine, new?(part), into: %{}, do: {part, new(uid, part, mine[part], ctx)}

    sorted =
      Map.new(mine, fn {part, operation} ->
        along = Enum.find_value(new, fn {it, where} -> (it in [:inserted, part] or Authors.under?(part, it)) && where end)
        {part, if(new?(part) or along, do: along, else: stays({uid, part}, operation, ctx))}
      end)

    Map.new(sorted, fn {part, where} ->
      {part, if(where == :in and of_another_kind?(uid, part, sorted, ctx), do: :late, else: where)}
    end)
  end

  # What is in a ref's data brings its kind along, which is for who picked it to do
  defp of_another_kind?(uid, [{"refs", _name} = ref, "data", "data" | _] = part, sorted, ctx) do
    kind = [ref, "data", "type"]
    there = if sorted[kind] != :in, do: here(kind, uid, ctx)
    {had, refs} = refs(uid, ctx)
    there != nil and not fits?(part, had, there, refs)
  end

  # A variable that is reset has another type and other options, and a value of those
  defp of_another_kind?(uid, [{"vars", _name} = var, of | _], _sorted, ctx)
       when of in ~w(type options value) or elem(of, 0) == "options" do
    value_unseen?({uid, [var, if(of == "value", do: "type", else: "value")]}, ctx)
  end

  defp of_another_kind?(_uid, _part, _sorted, _ctx), do: false

  defp own(operations, ctx), do: Enum.find(operations, &(&1.author_id == ctx.author))
  defp new?(part), do: part == :inserted or (is_list(part) and is_tuple(List.last(part)))
  defp pending?(operation, ctx), do: operation.id not in ctx.confirmed

  defp new(uid, part, operation, ctx) do
    cond do
      there?(uid, part, ctx) -> nil
      pending?(operation, ctx) -> pending({uid, part}, reset_since?(uid, part, ctx), ctx)
      # The session has it with what somebody took out, or in the ref that took its place
      ctx.had? -> if typed_over?(uid, part, ctx), do: :late
      reset_since?(uid, part, ctx) -> :late
      true -> :in
    end
  end

  defp stays({uid, part} = at, operation, ctx) do
    there = uid |> marks(ctx) |> at(part, uid, ctx)

    cond do
      pending?(operation, ctx) -> pending(at, unseen?(at, ctx), ctx)
      own(there, ctx) != nil -> nil
      ctx.had? -> if saved_since?(at, ctx) or operation.id in ctx.kept, do: nil, else: :late
      overtaken?(at, ctx) -> :late
      true -> :in
    end
  end

  defp overtaken?({uid, part} = at, ctx) do
    had = if is_list(part), do: rows_of(ctx.loaded[uid], part), else: []

    if told_apart?(had, part),
      do: list_unseen?(at, had, rows_of(diff(ctx.held, uid), part), ctx),
      else: others?(there(at, ctx) ++ along(part, uid, ctx), ctx) or saved_since?(at, ctx)
  end

  # Nowhere what its op does again
  defp pending(at, unseen?, ctx) do
    cond do
      unseen? -> :late
      at in ctx.again -> nil
      true -> :in
    end
  end

  # Whether somebody has changed a part since this editor saw it, or saved it
  defp unseen?({uid, part} = at, ctx) do
    had = if is_list(part), do: rows_of(ctx.had[uid], part), else: []

    if told_apart?(had, part),
      do: list_unseen?(at, had, rows_of(ctx.mine[uid], part), ctx),
      else: value_unseen?(at, ctx)
  end

  defp value_unseen?({uid, part} = at, ctx) do
    in_new_ref?(at, ctx) or others?(there(at, ctx) ++ along(part, uid, ctx), ctx) or saved_unseen?(at, ctx)
  end

  # Rows that can't be are one value
  defp told_apart?([], _list), do: false

  defp told_apart?(rows, list) do
    names = Enum.map(rows, &Ops.row_key(&1, List.last(list)))
    :none not in names and names == Enum.uniq(names)
  end

  # Who has changed a part, wherever it is now
  defp there({uid, part}, ctx) do
    marks = marks(uid, ctx)
    Enum.flat_map(Enum.uniq([part, here(part, uid, ctx) || part]), &(at(marks, &1, uid, ctx) ++ below(marks, &1)))
  end

  # A ref that took the place of the one it was in, and that this editor hasn't seen
  defp in_new_ref?({uid, [{"refs", _name} = had | _] = part}, ctx) do
    case here(part, uid, ctx) do
      [{"refs", name} = ref | _] when ref != had ->
        refs = for blocks <- [ctx.had, ctx.loaded], do: rows_of(blocks[uid], ["refs"])
        Enum.all?(refs, &(Ops.find_item(&1, name) == nil)) and own(marks(uid, ctx)[[ref]] || [], ctx) == nil

      _ ->
        false
    end
  end

  defp in_new_ref?(_at, _ctx), do: false

  # Who has something in what is set as one
  defp below(marks, [_ | _] = part) do
    for {[_ | _] = address, by} <- marks, Authors.under?(address, whole(part)), one <- by, do: one
  end

  defp below(_marks, _part), do: []

  # The kind of a ref's data goes with all of that
  defp whole(part), do: if(match?(["type", "data" | _], Enum.reverse(part)), do: Enum.drop(part, -1), else: part)

  # Rows go in and out of a list as it is now. What can be another's too is its order,
  # the one ref of its name, and what is saved in a row that goes. So goes every saved
  # one that it is without, also when a colleague had taken that out.
  defp list_unseen?({uid, part}, had, mine, %{saved_as: {_was, saved}} = ctx) do
    key = List.last(part)
    [shown, saved, loaded] = for blocks <- [ctx.shown, saved, ctx.loaded], do: rows_of(blocks[uid], part)
    gone = without(had ++ without(loaded, had, key), mine, key)

    (Ops.moved?(had, shown, key) and Ops.moved?(had, mine, key)) or
      same_ref?(without(shown, had, key), without(mine, had, key), key) or
      Enum.any?(gone, &saved_as_another?(&1, saved, loaded, key)) or
      others?(in_rows(part, gone, uid, ctx), ctx)
  end

  # Those of one list that aren't in the other
  defp without(rows, others, key) do
    names = Enum.map(others, &Ops.row_key(&1, key))
    Enum.reject(rows, &(Ops.row_key(&1, key) in names))
  end

  defp same_ref?(there, added, "refs"), do: Enum.any?(there, &(&1["name"] in for(%{"name" => name} <- added, do: name)))
  defp same_ref?(_there, _added, _key), do: false

  defp saved_as_another?(row, saved, loaded, key) do
    [now, then] = for rows <- [saved, loaded], do: Enum.find(rows, &Ops.same_row?(&1, row, key))
    now != nil and content(now) not in [content(row), content(then)]
  end

  # A header has an id of its own
  defp content(value, key \\ nil)

  defp content(%{} = params, key) when not is_struct(params) do
    params = if key == "data", do: params, else: Map.drop(params, Ops.not_input())
    Map.new(params, fn {key, value} -> {key, content(value, key)} end)
  end

  defp content(rows, _key) when is_list(rows), do: Enum.map(rows, &content/1)
  defp content(value, _key), do: value

  # What is saved now can have been there unsaved
  defp saved_unseen?({uid, :place} = at, ctx) do
    (saved_since?(at, ctx) and not Settlement.same_place?(ctx.drawn, ctx.stored, uid)) or
      (put_back?(at, ctx) and not Settlement.same_place?(ctx.drawn, ctx.now, uid))
  end

  defp saved_unseen?({uid, :removed} = at, %{saved_as: {_was, now}} = ctx),
    do:
      (saved_since?(at, ctx) and Enum.any?(all_in(uid, [ctx.drawn, ctx.stored]), &(ctx.had[&1] != now[&1]))) or
        Enum.any?(all_in(uid, [ctx.stored]), &(Ops.known?(ctx.stored, &1) and saved_unseen?({&1, :place}, ctx)))

  defp saved_unseen?({uid, part} = at, %{saved_as: {_was, saved}} = ctx) do
    # Or in the ref of its name
    parts = [part, here(part, uid, ctx) || part]

    [saved, shown, had, loaded] =
      for blocks <- [saved, ctx.shown, ctx.had, ctx.loaded], do: value(blocks[uid] || %{}, parts)

    saved not in [:error, had, loaded] or (shown == loaded and shown != had and put_back?(at, ctx))
  end

  # What a session that has had the editor's work has as it was before, somebody has
  # put back, and saved so when it is nobody's by now
  defp put_back?(at, ctx), do: ctx.had? and own(there(at, ctx), ctx) == nil

  defp value(block, parts) do
    Enum.find_value(parts, :error, fn part ->
      case Ops.fetch_part(block, whole(part)) do
        {:ok, value} -> Stored.checksum(content(value))
        _none -> nil
      end
    end)
  end

  defp all_in(uid, states), do: Enum.uniq([uid | Enum.flat_map(states, &Ops.descendants(&1, uid))])

  # A pending version's changes are nobody's
  defp others?(operations, ctx),
    do: Enum.any?(operations, &(&1.author_id not in [nil, ctx.author] and &1.id not in ctx.older))

  defp marks(uid, ctx), do: ctx.now |> Ops.marks(uid) |> Authors.from_block()

  # Who has changed a part there, by itself or with the value it is in
  defp at(marks, part, _uid, _ctx) when is_atom(part), do: marks[part] || []

  defp at(marks, part, uid, ctx) do
    list? = &match?({:ok, rows} when is_list(rows), Ops.fetch_part(ctx.shown[uid], &1))
    whole? = &(is_binary(List.last(&1)) and not list?.(&1))
    above = for n <- (length(part) - 1)..1//-1, above = Enum.take(part, n), whole?.(above), do: above
    Enum.find_value([part | above], [], &marks[&1])
  end

  # What somebody has done that goes with what is taken out: a block with all there is
  # in it, and with the one it was in, or the rows a list is without. Rows that can't be
  # told apart are one value, and go for others.
  defp along(:removed, uid, ctx) do
    out = uid |> Stream.iterate(&ctx.then.parents[&1]) |> Enum.take_while(&(&1 != nil and not Ops.known?(ctx.held, &1)))

    for top <- Enum.take(out, -1),
        uid <- [top | Ops.descendants(ctx.now, top)],
        {_part, by} <- marks(uid, ctx),
        one <- by,
        do: one
  end

  defp along(part, uid, ctx) when is_list(part) do
    case Ops.fetch_part(diff(ctx.held, uid), part) do
      {:ok, _rows} ->
        rows = rows_of(diff(ctx.held, uid), part)
        kept = if told_apart?(rows, part), do: rows, else: []
        had = Enum.flat_map([ctx.loaded, ctx.had], &rows_of(&1[uid], part))
        in_rows(part, Enum.reject(had, fn row -> Enum.any?(kept, &Ops.same_row?(&1, row, List.last(part))) end), uid, ctx)

      :error ->
        []
    end
  end

  defp along(_part, _uid, _ctx), do: []

  # Who has something in `rows` of a list
  defp in_rows(_part, [], _uid, _ctx), do: []

  defp in_rows(part, rows, uid, ctx) do
    {key, above} = List.pop_at(part, -1)

    for {[_ | _] = address, by} <- marks(uid, ctx),
        {^above, [{^key, name} | _]} <- [Enum.split(address, length(above))],
        Ops.find_item(rows, name) != nil,
        one <- by,
        do: one
  end

  defp rows_of(block, list) do
    case Ops.fetch_part(block || %{}, list) do
      {:ok, [%{} | _] = rows} -> rows
      _ -> []
    end
  end

  # The block that `uid` was taken out with
  defp top_out(uid, ctx) do
    uid
    |> Stream.iterate(&ctx.then.parents[&1])
    |> Enum.take_while(&(&1 != nil and not Ops.known?(ctx.held, &1)))
    |> List.last(uid)
  end

  defp diff(state, uid), do: if(uid in state.order, do: state.diffs[uid]["block"], else: state.diffs[uid])

  # A ref that is taken from its module again is another one of its name. The one that
  # is there now can be from after that, or have something in the place of what was typed.
  defp reset_since?(uid, part, ctx) do
    in_new_ref?({uid, part}, ctx) or typed_over?(uid, part, ctx) or
      Enum.any?(typed_in(uid, part, ctx), &saved_unseen?({uid, &1}, ctx))
  end

  defp typed_over?(uid, [{"refs", _name}] = part, ctx) do
    now = twin(uid, part, ctx.shown[uid], ctx)
    there = now && {"refs", Ops.row_key(now, "refs")}

    now != nil and
      Enum.any?(typed_in(uid, part, ctx), &(uid |> marks(ctx) |> at([there | tl(&1)], uid, ctx) |> others?(ctx)))
  end

  defp typed_over?(_uid, _part, _ctx), do: false

  defp typed_in(uid, [{"refs", _name}] = part, ctx),
    do: for({below, by} <- Authors.from_block(ctx.authors[uid]), Authors.under?(below, part), own(by, ctx), do: below)

  defp typed_in(_uid, _part, _ctx), do: []

  # The ref of its name in a block
  defp twin(uid, part, block, ctx) do
    {:ok, %{"name" => name}} = Ops.fetch_part(diff(ctx.held, uid), part)
    Enum.find(List.wrap(block["refs"]), &(&1["name"] == name))
  end

  # Whether the block is there, and every row the part is in
  defp there?(uid, part, ctx),
    do: Ops.known?(ctx.now, uid) and (is_atom(part) or rows_there?(part, ctx.shown[uid]))

  defp saved_since?({uid, :place}, ctx), do: not Settlement.same_place?(ctx.then, ctx.stored, uid)

  # Something in what they took out is saved otherwise: it was there again
  defp saved_since?({uid, :removed}, %{then: then, saved_as: {was, now}} = ctx) do
    top = top_out(uid, ctx)
    Enum.any?(all_in(top, [then, ctx.stored]), &(was[&1] != now[&1]))
  end

  defp saved_since?({_uid, part}, _ctx) when is_atom(part), do: false

  defp saved_since?({uid, part}, %{saved: then, saved_now: now}) do
    base = [uid, :parts, part, :base]
    get_in(then, base) != get_in(now, base)
  end
end

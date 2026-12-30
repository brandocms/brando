defmodule BrandoAdmin.Components.Form.BlockField.LateWork do
  @moduledoc """
  The unsaved work an editor brings to an edit session that went on without
  them (`Brando.EditSession.join/4`, `:late`).

  Of two changes to one part the later stays, by the sessions' order:

    * one that no session had confirmed comes now, and is later than all there is:
      its op is made again, as any that was under way;
    * one this session has had is earlier than whatever is there instead;
    * any other is later than what the session began with, when this editor had
      seen that too, and earlier than what was done in it, or saved.

  It is told part by part (`BlockField.Authors`): a field, a variable, a row, a
  list, a block's place, a block. What comes in is put there as a draft is
  (`BlockField.Recovery.restore_parts/4`). What doesn't is given back in the same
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
  entry blocks `:loaded`, the ids of the operations in it that a session has
  `:confirmed`, the ops none has (`:pending`), and the revisions it has `:seen`
  (`Replica.seen/1`). `:apart`, the blocks that come back in copies of their own.
  """
  @type joiner :: %{
          account: Stored.account(),
          held: Ops.t(),
          loaded: [struct()],
          confirmed: [term()],
          pending: [Ops.op()],
          seen: [Replica.view()],
          apart: [Ops.uid()]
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
    sorted = for {uid, marks} <- ctx.authors, into: %{}, do: {uid, sort(uid, Authors.from_block(marks), ctx)}

    {ops, left} = ctx |> work(sorted, :in) |> Recovery.restore_parts(rows, now, account: account)
    ops = Enum.map(ops, &elem(&1, 1))
    now = Enum.reduce(ops, now, &elem(make(&1, &2, by), 1))
    {again, now} = Enum.flat_map_reduce(joiner.pending, now, &again(&1, &2, {rows, ctx, by}))

    late = ctx |> work(unmade(sorted, shows(ctx, now, rows)), :late) |> together(out_before(joiner, ctx))
    {ops ++ again, late |> Recovery.left_of(rows, now, account) |> together(left)}
  end

  defp context(%{account: {author, form}} = joiner, %{state: now, rows: rows} = session) do
    [then, stored] = for rows <- [joiner.loaded, rows], do: Ops.from_entry_blocks(rows)
    held = %{joiner.held | bins: %{}, row_bins: %{}} |> Ops.with_lasting_names(then) |> in_form(author, form)
    authors = Map.drop(held.authors, joiner.apart)
    # with what is in the blocks and rows that were out already
    everything =
      joiner.held |> out() |> Enum.reduce(authors, &Map.merge(&1, &2, fn _uid, out, here -> Map.merge(out, here) end))

    had? = Replica.covers?(session.seen, joiner.seen)
    later? = not had? and Replica.covers?(joiner.seen, session.began.seen)

    shows(
      %{
        author: author,
        account: joiner.account,
        held: held,
        authors: authors,
        then: then,
        stored: stored,
        loaded: Recovery.shown(then, joiner.loaded, Map.keys(authors)),
        saved_as:
          {Recovery.shown(then, joiner.loaded, joiner.held.deleted), Recovery.shown(stored, rows, joiner.held.deleted)},
        saved: Recovery.saved_parts(joiner.loaded, everything),
        saved_now: Recovery.saved_parts(rows, authors),
        confirmed: MapSet.new(joiner.confirmed),
        had?: had?,
        kept:
          for(marks <- out(now), {_uid, marks} <- marks, {_part, by} <- marks, one <- by, into: MapSet.new(), do: one.id),
        older: if(later?, do: MapSet.new(session.began.known), else: MapSet.new())
      },
      now,
      rows
    )
  end

  # Whose the work is that is kept of what somebody took out
  defp out(state),
    do: Enum.map(Ops.taken_out(state), &elem(&1, 1)) ++ Enum.map(Ops.rows_out(state), &elem(&1, 1))

  defp shows(ctx, now, rows) do
    shown = Recovery.shown(now, rows, Map.keys(ctx.authors))
    Map.merge(ctx, %{now: Ops.with_lasting_names(now, ctx.stored), shown: shown})
  end

  # An op that has no place there leaves what it did
  defp unmade(sorted, ctx) do
    Map.new(sorted, fn {uid, parts} ->
      {uid,
       Map.new(parts, fn
         {part, :pending} -> {part, if(!made?(part, uid, ctx), do: :late)}
         sorted -> sorted
       end)}
    end)
  end

  defp made?(part, uid, ctx) do
    here = here(part, uid, ctx)
    named = if is_list(here), do: [here, lasting(here, ctx.shown[uid])], else: [here]
    Enum.any?(named, &(&1 != nil and uid |> marks(ctx) |> at(&1, uid, ctx) |> own(ctx) != nil))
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

  # A change to a field says what it is in as its editor had it: the rows as they were
  # saved then, and the revision of the session before
  defp again({:set_field, uid, path, value, _rev}, now, {rows, ctx, by}) do
    ctx = %{ctx | shown: Recovery.shown(now, rows, [uid])}
    for({path, value} <- on_rows([{path, value}], uid, ctx), do: {:set_field, uid, path, value, nil}) |> make_all(now, by)
  end

  defp again({:set_fields, uid, changes, rev}, now, {rows, ctx, by}) do
    ctx = %{ctx | shown: Recovery.shown(now, rows, [uid])}
    changes = on_rows(changes, uid, ctx)
    make_all(if(changes == [], do: [], else: [{:set_fields, uid, changes, if(rev == :validate, do: rev)}]), now, by)
  end

  defp again(op, now, {_rows, _ctx, by}), do: make(op, now, by)

  defp make_all(ops, now, by), do: Enum.flat_map_reduce(ops, now, &make(&1, &2, by))

  defp on_rows(changes, uid, ctx) do
    for {path, value} <- changes,
        address = path |> Authors.address() |> from_block() |> here(uid, ctx),
        {:ok, found} <- [if(address, do: Settlement.path(address, ctx.shown[uid]), else: :error)] do
      {root, path} = if length(path) > 1, do: Enum.split_while(path, &(&1 == "block")), else: {[], path}
      {root ++ new_in(found, path), on_list(value, uid, found, address, ctx)}
    end
  end

  # A change to a list has whole rows, as its editor had them
  defp on_list({:list, _was, _rows} = list, uid, path, address, ctx) do
    case Ops.fetch_part(ctx.shown[uid], address) do
      {:ok, [%{} | _] = now} -> Ops.list_now(list, ctx.stored, uid, path, now)
      _ -> list
    end
  end

  defp on_list(value, _uid, _path, _address, _ctx), do: value

  # A gallery that the change starts is there with it
  defp new_in(found, path) do
    Enum.zip_with(found, path, fn
      _found, {:map, _key, %{"id" => nil}} = new -> new
      key, {:map, key, new} -> {:map, key, new}
      found, _step -> found
    end)
  end

  # Where a part is in the block as it is now. Rows can have the names alone that they
  # keep when their block moves, and is saved with new ones, and a ref that was taken from
  # its module again is another one of its name. `nil` when it has no place there.
  defp here(part, _uid, _ctx) when is_atom(part), do: part

  defp here(part, uid, ctx) do
    if shown = ctx.shown[uid] do
      had = List.wrap(diff(ctx.held, uid)["refs"]) ++ List.wrap((ctx.loaded[uid] || %{})["refs"])
      refs = List.wrap(shown["refs"])
      parts = [part, lasting(part, ctx.loaded[uid]), of_name(part, had, refs)]
      Enum.find(parts, &(&1 != nil and rows_there?(&1, shown) and fits?(part, had, &1, refs)))
    end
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

  defp lasting(part, saved) do
    {part, _row} =
      Enum.map_reduce(part, saved, fn
        {key, name}, params ->
          rows = if is_map(params), do: List.wrap(params[key]), else: []
          row = Ops.find_item(rows, name)
          lasting = if row, do: Ops.lasting_name(row, key), else: name
          {{key, if(match?([_], Ops.named(rows, lasting)), do: lasting, else: name)}, row}

        key, params ->
          {key, if(is_map(params) and not is_struct(params), do: params[key])}
      end)

    part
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
    work = Recovery.work("", state, ctx.then, ctx.saved)

    for {["blocks", _field, uid], edit} <- work[ctx.account] || %{},
        value = Settlement.attempt("a late block", nil, fn -> elem(edit.read.(), 0) end),
        into: %{},
        do: {uid, value}
  end

  defp from_block(part), do: %{part => []} |> Authors.from_block() |> Map.keys() |> hd()

  ## Which stays

  # Where each part of a block goes that the author has changed: `:in` the field with
  # what no session has confirmed (`:pending`), or `:late`. Nowhere is `nil`. What is new
  # takes along all it holds.
  defp sort(uid, marks, ctx) do
    mine = for {part, operations} <- marks, operation = own(operations, ctx), into: %{}, do: {part, operation}
    new = for {part, _operation} <- mine, new?(part), into: %{}, do: {part, new(uid, part, mine[part], ctx)}

    Map.new(mine, fn {part, operation} ->
      along = Enum.find_value(new, fn {it, where} -> (it in [:inserted, part] or Authors.under?(part, it)) && where end)
      {part, if(new?(part) or along, do: along, else: stays({uid, part}, operation, ctx))}
    end)
  end

  defp own(operations, ctx), do: Enum.find(operations, &(&1.author_id == ctx.author))
  defp new?(part), do: part == :inserted or (is_list(part) and is_tuple(List.last(part)))
  defp pending?(operation, ctx), do: operation.id not in ctx.confirmed

  defp new(uid, part, operation, ctx) do
    cond do
      there?(uid, part, ctx) -> nil
      pending?(operation, ctx) -> :pending
      # The session has it with what somebody took out, or in the ref that took its place
      ctx.had? -> if typed_over?(uid, part, ctx), do: :late
      reset_since?(uid, part, ctx) -> :late
      true -> :in
    end
  end

  defp stays({uid, part} = at, operation, ctx) do
    there = uid |> marks(ctx) |> at(part, uid, ctx) |> Enum.reject(&(&1.id in ctx.older))

    cond do
      pending?(operation, ctx) -> :pending
      own(there, ctx) != nil -> nil
      ctx.had? -> if saved_since?(at, ctx) or operation.id in ctx.kept, do: nil, else: :late
      others?(there ++ along(part, uid, ctx), ctx) or saved_since?(at, ctx) -> :late
      true -> :in
    end
  end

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
  # in it, and with the one it was in, or the rows a list is without
  defp along(:removed, uid, ctx) do
    out = uid |> Stream.iterate(&ctx.then.parents[&1]) |> Enum.take_while(&(&1 != nil and not Ops.known?(ctx.held, &1)))

    for top <- Enum.take(out, -1),
        uid <- [top | Ops.descendants(ctx.now, top)],
        {_part, by} <- marks(uid, ctx),
        one <- by,
        do: one
  end

  defp along(part, uid, ctx) when is_list(part) do
    with {:ok, [_ | _] = had} <- Ops.fetch_part(ctx.loaded[uid], part),
         {:ok, rows} <- Ops.fetch_part(diff(ctx.held, uid), part),
         {key, above} when is_binary(key) <- List.pop_at(part, -1) do
      for {[_ | _] = address, by} <- marks(uid, ctx),
          {^above, [{^key, name} | _]} <- [Enum.split(address, length(above))],
          Ops.find_item(had, name) != nil and Ops.find_item(List.wrap(rows), name) == nil,
          one <- by,
          do: one
    else
      _ -> []
    end
  end

  defp along(_part, _uid, _ctx), do: []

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
  defp reset_since?(uid, [{"refs", _name}] = part, ctx) do
    [now, then] = for block <- [ctx.shown[uid], ctx.loaded[uid]], do: twin(uid, part, block, ctx)
    another? = now != nil and then != nil and not Ops.same_row?(now, then)

    (another? and others?(marks(uid, ctx)[[{"refs", Ops.lasting_name(now, "refs")}]] || [], ctx)) or
      typed_over?(uid, part, ctx)
  end

  defp reset_since?(_uid, _part, _ctx), do: false

  defp typed_over?(uid, [{"refs", _name}] = part, ctx) do
    now = twin(uid, part, ctx.shown[uid], ctx)
    there = now && {"refs", Ops.lasting_name(now, "refs")}
    typed = for {below, by} <- Authors.from_block(ctx.authors[uid]), Authors.under?(below, part), own(by, ctx), do: below
    now != nil and Enum.any?(typed, &(uid |> marks(ctx) |> at([there | tl(&1)], uid, ctx) |> others?(ctx)))
  end

  defp typed_over?(_uid, _part, _ctx), do: false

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
    Enum.any?([top | Ops.descendants(then, top)], &(was[&1] != now[&1]))
  end

  defp saved_since?({_uid, part}, _ctx) when is_atom(part), do: false

  defp saved_since?({uid, part}, %{saved: then, saved_now: now}) do
    base = fn saved -> with %{parts: %{^part => %{base: base}}} <- saved[uid], do: base end
    base.(then) != base.(now)
  end
end

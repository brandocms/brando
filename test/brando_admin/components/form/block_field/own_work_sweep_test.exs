defmodule BrandoAdmin.Components.Form.BlockField.OwnWorkSweepTest do
  # The drafts of an edit session over every kind of content a block can hold and
  # every change an editor can make to it, by up to three accounts in any order, in
  # saved blocks and in new ones. A draft is private to its account, and the only
  # record there is of what a save left out, so for every state:
  #
  #   * making one never raises, and it can be read, shown and restored;
  #   * it holds nothing somebody else did, whatever kind of value it is, except
  #     what says which row or block something is in and what kind that is;
  #   * the drafts together have everything, whoever puts theirs back first. What
  #     was in a block, or in a row of one, when somebody took it out is in the
  #     others' drafts, as if it were there, and comes back with it or is refused;
  #   * a new block that was saved since is made as its draft has it, or refused;
  #   * what a save leaves is all of it, less what was stored, also when that is
  #     some of the blocks, or a working copy with changes of its own;
  #   * what somebody has in a row or a block is theirs still when another write stores
  #     the same one with something else in it;
  #   * what an editor brings to a session that went on without them goes in where
  #     nobody has done anything since, and the rest is on offer (`LateWork`).
  #
  # Who changed what last is kept here apart from `Ops`: by comparing the whole
  # field before and after each change. The changes are drawn by a fixed seed;
  # `SWEEP=1..50` draws more, and `SWEEP=17..17` one of them.
  use Brando.ConnCase, async: true

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.BlockIdentity
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Content.VarGuard
  alias Brando.EditSession
  alias Brando.Factory
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.Test.EditorSequences
  alias Brando.Villain.Blocks
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ground
  alias BrandoAdmin.Components.Form.BlockField.LateWork
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias Ecto.Changeset

  @kinds ~w(text header html markdown svg map comment input picture video file media gallery twice old_captions
            text_var select_var boolean_var link_var image_var file_var video_var gallery_var same_key old_vars
            table same_cells same_rows entries region footnote fragment multi container)a

  # Galleries and slots for media hold the most that two can do together
  @runs 8
  @more_runs [gallery: 5, media: 3]
  @changes 9

  # What a row of a list is known by however it is written
  @names %{
    "refs" => ["uid"],
    "vars" => ["key"],
    "table_rows" => ["sync_uid"],
    "block_identifiers" => ["identifier_id"],
    "gallery_objects" => ["uid"],
    "gallery_object_overrides" => ["uid"]
  }

  # Refs are read in the order of their module, whatever order they are in,
  # and a caption by the picture it is for
  @read_sorted ["refs", "gallery_object_overrides"]

  setup c do
    Process.put(:uids, {c.kind, 0})
    user = Factory.insert(:random_user, role: :superuser)
    page = Factory.insert(:page, creator: user, uri: "sweep-#{System.unique_integer([:positive])}")
    images = for _ <- 1..4, do: Factory.insert(:image, creator_id: user.id, status: :processed).id
    c = Map.merge(c, %{user: user, page: page, images: images})
    c = Map.merge(c, %{videos: for(_ <- 1..3, do: video()), files: for(_ <- 1..3, do: file(c))})
    c = Map.put(c, :plain, Fixtures.module!(user, "Plain", "{% ref refs.body %}", refs: [ref("body", "text")]))
    c = Map.put(c, :identifiers, if(c.kind in [:entries, :link_var], do: for(_ <- 1..3, do: identifier(c)), else: []))
    c = Map.put(c, :content, content(c.kind, c))

    insert_root!(c, 0, c.content.())
    insert_root!(c, 1, container([c.content.(), text_block(c, "saved")]))
    insert_root!(c, 2, container([text_block(c, "saved")]))
    # As they are stored since before they had names
    Repo.update_all(GalleryObject, set: [uid: nil])
    # As they were before their module was changed, in a save that didn't reach the blocks
    in_blocks = from(v in Var, where: not is_nil(v.block_id))
    if c.kind == :old_vars, do: Repo.update_all(in_blocks, set: [type: :string, options: []])
    if c.kind == :same_cells, do: Repo.update_all(TableRow, set: [sync_uid: nil])
    # As a write past the changeset can store them
    if c.kind == :same_key, do: Repo.update_all(in_blocks, set: [key: "it"])
    if c.kind == :same_cells, do: Repo.update_all(from(v in Var, where: not is_nil(v.table_row_id)), set: [key: "name"])
    if c.kind == :same_rows, do: Repo.update_all(from(r in TableRow, where: r.sequence < 2), set: [sync_uid: "same"])
    %{blocks: rows} = EditSession.saved_rows(Page, page.id)
    {:ok, Map.merge(c, %{rows: rows, first_rows: rows, galleries: galleries(rows)})}
  end

  for kind <- @kinds do
    @tag kind: kind, runs: EditorSequences.runs(1..(@runs * Keyword.get(@more_runs, kind, 1)))
    test "#{kind}: each account's draft has its own work, all of it and nothing else", c do
      problems =
        for run <- c.runs do
          :rand.seed(:exsss, {:erlang.phash2(c.kind), run, 4})
          # A run is the same whatever came before it
          Process.put(:uids, {c.kind, run * 1000})
          for problem <- List.flatten([problems(c, run(c, accounts(run)), run)]), do: {run, problem}
        end

      assert List.flatten(problems) == []
    end
  end

  defp accounts(run) when rem(run, 6) == 0, do: [:ann]
  defp accounts(run) when rem(run, 4) == 1, do: [:ann, :bob, :cat]
  defp accounts(_run), do: [:ann, :bob]

  ## The changes

  # `was` has every value of the field, `owners` who changed each last, `last`
  # with which change, and `moves` where a root went from and to
  defp run(c, accounts) do
    start = start(c, accounts)

    Enum.reduce(1..@changes, start, fn n, state ->
      state = change(c, n, state)
      if n == div(@changes, 2), do: %{state | half: state.ops}, else: state
    end)
  end

  defp start(c, accounts) do
    base = Ops.from_entry_blocks(c.rows)
    was = leaves(c, base)

    # As the session has it (`Ops.keep_rows/2`)
    ops = Ops.keep_rows(base)

    %{
      ops: ops,
      base: base,
      was: was,
      saved: was,
      owners: %{},
      last: %{},
      moves: [],
      binned: %{},
      rows_lost: [],
      half: ops,
      log: [],
      accounts: accounts
    }
  end

  defp change(c, n, state) do
    who = Enum.random(state.accounts)
    op = draw(c, state, :rand.uniform(20), "#{who}! #{n}")
    both? = match?({:set_field, _uid, _path, <<_::binary>>, _rev}, op) and :rand.uniform(4) == 1
    by = Authors.operation(who, :default, "#{who}:#{n}")

    with true <- op != nil, {:ok, ops} <- Ops.apply_op(state.ops, op, if(both?, do: {:merged, by}, else: by)) do
      lost = rows_lost(c, state, ops, who, n)

      state
      |> Map.merge(%{log: [{who, op} | state.log], moves: moved(op, state.ops, ops) ++ state.moves})
      |> Map.put(:rows_lost, lost ++ state.rows_lost)
      |> changed(leaves(c, ops), ops, {who, n}, op, both?)
    else
      _ -> state
    end
  end

  # What the others had in the rows `who` took out, and don't have any more
  defp rows_lost(c, state, ops, who, n) do
    [before, now] = for ops <- [state.ops, ops], do: work(c, state, ops)

    for other <- state.accounts -- [who],
        [was, is] = for(work <- [before, now], do: stored(work, other)),
        has = was |> Map.reject(fn {uid, value} -> is[uid] == value end) |> draft_leaves(),
        left = is |> draft_leaves() |> by_ref_name(ops),
        there = Map.reject(has, fn {part, _value} -> part in taken_parts(before, other) end),
        newest = by_ref_name(there, state.ops),
        {{uid, address} = part, value} <- has,
        Ops.known?(ops, uid),
        part in taken_parts(before, other) or row_gone?(address, block_diff(state.ops, uid), block_diff(ops, uid)),
        [named] <- [Map.keys(by_ref_name(%{part => value}, state.ops))],
        # What was typed in a ref is let go when more is typed in the next one of its name
        value == Map.get(newest, named, value),
        Map.fetch(left, named) != {:ok, value} and not no_data?(address, value) and not name?(address),
        do: "#{who}'s change #{n} takes #{inspect(part)} from #{other}: #{inspect(value)}, not #{inspect(left[named])}"
  end

  # A ref is another one each time it is reset, and is told by its name
  defp by_ref_name(leaves, ops) do
    names =
      for diff <- Map.values(ops.diffs) ++ for({_uid, bins} <- ops.row_bins, {_key, bin} <- bins, do: bin.diff),
          %{"name" => name} = ref <- List.wrap((diff["block"] || diff)["refs"]),
          name != nil,
          into: %{},
          do: {Ops.row_key(ref, "refs"), name}

    Map.new(leaves, fn
      {{uid, [{"refs", ref} | below]}, value} when is_map_key(names, ref) ->
        {{uid, [{"refs", names[ref]} | below]}, value}

      leaf ->
        leaf
    end)
  end

  # A ref without data has none, or says that it is empty
  defp no_data?(address, value), do: value == nil and match?([{"refs", _ref}, "data", "data"], address)

  # What a picture shows names it for whoever has changed something else in it
  defp name?(address), do: match?([{_list, {field, _value}}, field], Enum.take(address, -2))

  # What is kept of rows that were taken out, which nothing others do changes
  defp taken_parts(work, who) do
    for {uid, value} <- stored(work, who),
        field <- value["fields"] || [],
        field["taken"],
        {part, _value} <- draft_leaves(%{uid => %{"fields" => [field]}}),
        do: part
  end

  defp row_gone?(address, was, now) do
    Enum.any?(rows_of(address), &(Ops.fetch_part(was, &1) != :error and Ops.fetch_part(now, &1) == :error))
  end

  defp block_diff(ops, uid), do: if(uid in ops.order, do: ops.diffs[uid]["block"] || %{}, else: ops.diffs[uid] || %{})

  # The values of a draft by address. The order of a list is not one
  defp draft_leaves(values) do
    for {uid, value} <- values,
        new = if(value["inserted"], do: [{[], value["inserted"]}], else: []),
        fields = Enum.reject(value["fields"] || [], &is_map_key(&1, "was")),
        {at, value} <- new ++ Enum.map(fields, &{loaded(&1["at"]), &1["value"]}),
        {address, value} <- if(is_map(value), do: leaves_in(value, at, nil), else: [{at, value}]),
        not match?([%{} | _], value) and is_binary(List.last(address)),
        # Without a row of theirs in it, a list in a new block says nothing, nor does the
        # config of a picture that was put in without one
        value not in [nil, []] or (address not in [["refs"], ["vars"], ["table_rows"]] and List.last(address) != "config"),
        {address, value} = meta(address, value),
        into: %{},
        do: {{uid, Enum.map(address, &named/1)}, plain(value)}
  end

  # How a draft says what became of a selection's metas is not where they are
  defp meta(["identifier_metas" | rest], value) do
    value = if List.last(rest) != "removed", do: value
    {["identifier_metas" | rest -- ~w(set merge replace value removed)], value}
  end

  defp meta(address, value), do: {address, value}

  defp named({key, {name, value}}), do: {key, {name, to_string(value)}}
  defp named(key), do: key

  defp in_strings({uid, address}) when is_list(address), do: {uid, Enum.map(address, &named/1)}
  defp in_strings(part), do: part

  defp plain(value) when value in ["", [], %{}], do: nil
  defp plain(value) when is_atom(value) and not is_boolean(value) and value != nil, do: to_string(value)
  defp plain(value), do: value

  defp loaded(at), do: Enum.map(at, &with([key, name, value] <- &1, do: {key, {name, value}}))

  defp moved(op, was, now) when elem(op, 0) == :move,
    do: [{elem(op, 1), Ops.neighbours(was.order, elem(op, 1)), Ops.neighbours(now.order, elem(op, 1))}]

  defp moved(_op, _was, _now), do: []

  defp changed(state, now, ops, {who, n}, op, both?) do
    parts = changed_parts(state, now, op)
    owners = owners(state, parts, who, both?)
    whole = set_whole(op, Enum.uniq(Map.keys(now) ++ Map.keys(state.owners)))
    owners = for part <- whole, into: owners, do: {part, MapSet.new([who])}
    # What a block that is gone held is changed no more, nor when it comes back
    parts = if elem(op, 0) in [:delete, :restore], do: [], else: parts ++ whole
    last = for part <- parts, into: state.last, do: {part, n}

    # A place is the work of whoever gave it last, among the siblings too
    owners =
      for {uid, %{place: [%{author_id: author_id} | _]}} <- ops.authors, reduce: owners do
        owners -> Map.put(owners, {uid, :parent}, MapSet.new([author_id]))
      end

    {owners, binned} = binned(op, state, owners)
    %{state | ops: ops, was: now, owners: owners, last: last, binned: binned}
  end

  defp owners(state, parts, who, both?) do
    Enum.reduce(parts, state.owners, fn part, owners ->
      before = if both? and state.was[part] != nil, do: Map.get(owners, part, MapSet.new()), else: MapSet.new()
      Map.put(owners, part, MapSet.put(before, who))
    end)
  end

  defp changed_parts(state, now, op) do
    for {part, _} <- Map.merge(state.was, now), state.was[part] != now[part], not hidden?(op, part), do: part
  end

  # A block that comes back has the authors it had
  defp binned({:delete, uid}, state, owners) do
    uids = [uid | Ops.descendants(state.ops, uid)]
    {owners, Map.put(state.binned, uid, Map.filter(state.owners, fn {part, _} -> elem(part, 0) in uids end))}
  end

  defp binned({:restore, %{uids: [uid | _] = uids}}, state, owners),
    do: {owners |> Map.reject(fn {part, _} -> elem(part, 0) in uids end) |> Map.merge(state.binned[uid]), state.binned}

  defp binned(_op, state, owners), do: {owners, state.binned}

  # The entry of a link is not shown while the link is one to an address
  defp hidden?(op, {_uid, address}) do
    is_list(address) and List.last(address) == "identifier_id" and
      Enum.any?(values_set(op), fn {_uid, path, _value} -> List.last(path) == "link_type" end)
  end

  # What is set as one: variables without ids that share a key, and the data of
  # another kind a slot is given
  defp set_whole(op, parts) do
    for {uid, path, value} <- values_set(op),
        address = path |> Authors.address() |> List.delete("block"),
        address = if(match?([{"refs", _}, "data", "type"], address), do: Enum.drop(address, -1), else: address),
        List.last(address) == "data" or (List.last(address) == "vars" and match?([%{} | _], value)),
        {^uid, [_ | _] = part} <- parts,
        in_value?(part, address),
        do: {uid, part}
  end

  defp values_set({:set_field, uid, path, value, _rev}), do: [{uid, path, value}]
  defp values_set({:set_fields, uid, changes, _rev}), do: for({path, value} <- changes, do: {uid, path, value})
  defp values_set(_op), do: []

  defp in_value?(part, address) do
    length(part) >= length(address) and address |> Enum.zip(part) |> Enum.all?(&same_step?/1)
  end

  # An op names the list a row is in by its key alone
  defp same_step?({key, {key, _name}}), do: true
  defp same_step?({step, step}), do: true
  defp same_step?(_steps), do: false

  # What an editor does next, by the number `n` out of 20
  defp draw(c, state, n, tag) when n <= 9, do: edit(c, state, some_block(state), tag)
  defp draw(c, state, n, tag) when n <= 12, do: rows_edit(c, state, some_block(state), tag)
  defp draw(c, state, 13, _tag), do: insert(c, state, nil)
  defp draw(c, state, 14, _tag), do: insert(c, state, random(containers(c, state)))

  defp draw(_c, %{ops: ops, moves: moves}, 15, _tag) do
    # An undo of a move, or of its undo, holds while its neighbours are the same
    case :rand.uniform(4) do
      n when n in [1, 2] and moves != [] -> with({uid, from, to} <- random(moves), do: {:move, uid, from, to})
      3 -> {:reorder, group_moved(ops.order)}
      _ -> {:move, random(ops.order), position(ops.order)}
    end
  end

  defp draw(c, state, n, _tag) when n in [16, 17], do: move(c, state)
  defp draw(_c, state, 18, _tag), do: {:delete, some_block(state)}

  defp draw(c, state, 19, _tag) do
    with uid when uid != nil <- random(containers(c, state)) do
      children = Map.get(state.ops.child_order, uid, [])
      {:reorder_children, uid, if(:rand.uniform(2) == 1, do: group_moved(children), else: Enum.shuffle(children))}
    end
  end

  defp draw(_c, state, 20, _tag),
    do: with({_uid, snapshot} <- random(Map.to_list(state.ops.bins)), do: {:restore, snapshot})

  # Often the one that was changed last: that is where two accounts meet
  defp some_block(%{ops: ops, log: log}) do
    last = with [{_who, op} | _] <- log, do: List.last(Ops.op_uids(op))
    if Ops.known?(ops, last) and :rand.uniform(2) == 1, do: last, else: random(Map.keys(ops.statuses))
  end

  defp random([]), do: nil
  defp random(list), do: Enum.random(list)

  # Some beside each other are put somewhere else, and stay beside each other
  defp group_moved(order) do
    group = Enum.slice(order, position(order), 2)
    rest = order -- group
    List.flatten(List.insert_at(rest, position(rest), group))
  end

  defp containers(c, state), do: for({uid, %{type: :container}} <- blocks(c, state.ops), do: uid)

  # A change to one value, as the form's `validate` gives it
  defp edit(c, state, uid, tag), do: with({was, now} <- value_edited(c, state, uid, tag), do: sent(c, state, was, now))

  defp rows_edit(c, state, uid, tag),
    do: with({was, now} <- rows_edited(c, state, uid, tag), do: sent(c, state, was, now))

  # The block as its form shows it, before and after
  defp value_edited(c, state, uid, tag) do
    with %Block{} = block <- blocks(c, state.ops)[uid],
         values = values(block),
         path when path != nil <- random(Enum.filter(values, &(length(&1) > :rand.uniform(4)))) || random(values),
         do: {block, update(block, path, &another(&1, &2, &3, tag, c))}
  end

  defp rows_edited(c, state, uid, tag) do
    with %Block{} = block <- blocks(c, state.ops)[uid],
         {path, change} <- random(lists(c, block, tag)),
         do: {block, update(block, path, change)}
  end

  # The rows of one that has moved are new ones in its form
  defp sent(c, %{ops: ops, base: base}, %{uid: uid} = before, now) do
    wrap = if uid in ops.order, do: &%Page.Blocks{block: &1}, else: & &1
    saved = BlockIdentity.index(c.rows)[uid]
    moved? = saved != nil and Enum.any?([uid | ancestors(ops, uid)], &(ops.parents[&1] != base.parents[&1]))

    case Ops.field_op(Changeset.change(wrap.(before)), Changeset.change(wrap.(now)), uid) do
      {:ok, op} -> if moved? and op != nil, do: Ops.with_ids_of(op, saved), else: op
      :error -> flunk("could not compare #{inspect(before)} and #{inspect(now)}")
    end
  end

  defp ancestors(ops, uid), do: uid |> Stream.iterate(&ops.parents[&1]) |> Stream.drop(1) |> Enum.take_while(&(&1 != nil))

  defp insert(c, state, parent) do
    params = block_params(c, c.content.())
    uid = params["uid"]

    cond do
      parent == nil and :rand.uniform(2) == 1 ->
        inner = block_params(c, container([text_block(c, "new")]))
        {:insert, inner["uid"], position(state.ops.order), %{"block" => inner}}

      parent == nil ->
        {:insert, uid, position(state.ops.order), %{"block" => params}}

      true ->
        {:insert_child, parent, uid, position(Map.get(state.ops.child_order, parent, [])), params}
    end
  end

  defp position(list), do: :rand.uniform(length(list) + 1) - 1

  # A block dragged from one container to another, as `BlockField` sends it. It is written
  # anew there, with variables that are what its module's are.
  defp move(%{kind: :old_vars}, _state), do: nil

  defp move(c, state) do
    containers = containers(c, state)
    ops = state.ops

    with uid when uid != nil <- random(for({uid, parent} <- ops.parents, parent in containers, do: uid)),
         to when to != nil <- random(containers -- [ops.parents[uid], uid | Ops.descendants(ops, uid)]) do
      {:move_to_parent, uid, to, position(Map.get(ops.child_order, to, []))}
    end
  end

  ## What of a block can be changed

  # The paths of its values, with `{list, index}` for a row
  defp values(block) do
    [[:description], [:anchor], [:active]] ++
      each(block, :refs, &ref_values/1) ++
      each(block, :vars, &var_values/1) ++
      each(block, :table_rows, fn row -> each(row, :vars, &var_values/1) end) ++
      for({entry, fields} <- block.identifier_metas || %{}, {field, _} <- fields, do: [:identifier_metas, entry, field])
  end

  defp each(parent, key, fun) do
    for {row, index} <- parent |> rows(key) |> Enum.with_index(), path <- fun.(row), do: [{key, index} | path]
  end

  defp rows(parent, key), do: with(rows when not is_list(rows) <- Map.get(parent, key), do: [])

  defp ref_values(%{data: %{type: type, data: data}} = ref) do
    media =
      for {of, key} <- [{"picture", :image_id}, {"video", :video_id}, {"file", :file_id}], of == type, do: [key]

    objects =
      if match?(%Gallery{}, ref.gallery), do: each(ref.gallery, :gallery_objects, fn _ -> [[:config]] end), else: []

    [[:description], [:active]] ++
      media ++
      for(path <- objects, do: [:gallery | path]) ++
      for(path <- data_values(type, data, ref.gallery), do: [:data, :data | path])
  end

  # What a region takes is its module's to say
  defp data_values(type, data, _gallery) when data == nil or type == "blocks", do: []

  defp data_values(type, %schema{} = data, gallery) do
    fields = schema.__schema__(:fields) -- (schema.__schema__(:embeds) ++ [:gallery])
    fields = if type == "html", do: fields -- [:values], else: fields

    for(field <- fields, do: [field]) ++
      if type == "gallery",
        do: each(data, :gallery_object_overrides, &if(pictured?(&1, gallery), do: [[:title], [:alt]], else: [])),
        else: []
  end

  # The form has a caption with its picture
  defp pictured?(%{object_id: id}, %Gallery{gallery_objects: objects}),
    do: Enum.any?(objects, &(to_string(&1.image_id) == id))

  defp pictured?(_caption, _none), do: false

  defp var_values(%{type: :link, link_type: :identifier}), do: [[:identifier_id], [:link_text], [:link_type]]

  defp var_values(%{type: type}) do
    case type do
      type when type in [:string, :text, :rich_text, :select] -> [[:value]]
      :boolean -> [[:value_boolean]]
      :link -> [[:value], [:link_text], [:link_type]]
      type when type in [:image, :video, :file] -> [[:"#{type}_id"]]
      _ -> []
    end
  end

  defp update(value, [], change), do: change.(value)

  # An empty caption is the picture's own, which the editor's form says with it
  defp update(%GalleryObjectOverride{} = caption, [last], change) when last in [:title, :alt] do
    text = change.(caption, last, Map.get(caption, last))
    Map.merge(caption, %{last => text, :"use_default_#{last}" => is_nil(text)})
  end

  defp update(%{} = map, [last], change) when is_function(change, 3),
    do: Map.put(map, last, change.(map, last, Map.get(map, last)))

  defp update(%{} = map, [{key, index} | rest], change),
    do: Map.update!(map, key, &List.update_at(&1, index, fn row -> update(row, rest, change) end))

  defp update(%{} = map, [key | rest], change), do: Map.update!(map, key, &update(&1, rest, change))

  # Another value of the field's type, with its author's name in a text
  defp another(%Block{}, :active, value, _tag, _c), do: not value
  defp another(%Var{type: :select}, :value, value, _tag, _c), do: random(~w(one two three) -- [value])
  defp another(_struct, field, value, _tag, c) when field in [:image_id, :cover_image_id], do: random(c.images -- [value])

  defp another(_struct, :video_id, value, _tag, c), do: random(c.videos -- [value])
  defp another(_struct, :identifier_id, value, _tag, c), do: random(c.identifiers -- [value])
  defp another(_struct, :file_id, value, _tag, c), do: random(c.files -- [value])

  defp another(%schema{}, field, value, tag, _c),
    do: of_type(schema.__schema__(:type, field), {schema, field}, value, tag)

  # An entry's own data, and the metas of an entry
  defp another(%{}, _field, _value, tag, _c), do: tag

  defp of_type(:boolean, _field, value, _tag), do: not (value || false)
  defp of_type(type, _field, _value, _tag) when type in [:integer, :id], do: :rand.uniform(1000) + 1000
  defp of_type(:map, _field, _value, tag), do: %{"alt" => tag}
  defp of_type({:array, :string}, _field, _value, tag), do: [tag]
  defp of_type({:array, _}, {schema, field}, _value, _tag), do: schema |> Ecto.Enum.values(field) |> Enum.take_random(2)

  defp of_type({:parameterized, {Ecto.Enum, _}}, {schema, field}, value, _tag),
    do: random(Ecto.Enum.values(schema, field) -- [value])

  # What has a default isn't empty
  defp of_type(_text, {schema, field}, _value, tag),
    do: if(:rand.uniform(6) == 1 and Map.get(struct(schema), field) == nil, do: nil, else: tag)

  # The lists of a block, each with something to do to its rows
  defp lists(c, block, tag) do
    List.flatten([
      variables(block),
      if(c.kind == :old_vars and rows(block, :vars) != [], do: {[:vars], &reset_vars/1}, else: []),
      table_rows(block, tag),
      identifiers(c, block),
      metas(block, tag),
      refs(c, block, tag)
    ])
  end

  # An editor can delete one from a block, and fetch it from the module again. Of
  # two with one key the other would have its name here.
  defp variables(%{vars: [_ | _] = vars}),
    do: if(vars == Enum.uniq_by(vars, & &1.key), do: [{[:vars], &List.delete_at(&1, 0)}], else: [])

  defp variables(_block), do: []

  # As their definitions say. One of them had the default before.
  defp reset_vars(vars) do
    options = for value <- ~w(one two three), do: %Var.Option{value: value, label: %{"en" => value}}
    for var <- vars, do: %{var | id: nil, type: :select, value: "one", options: options}
  end

  defp table_rows(%{table_rows: [row | _]}, tag) do
    cells = for var <- row.vars, do: %{var | id: nil, value: tag, table_row_id: nil}
    [reordered([:table_rows], fn -> %TableRow{sync_uid: uid(), vars: cells} end)]
  end

  defp table_rows(_block, _tag), do: []

  # The picker has an entry once
  defp identifiers(c, %{block_identifiers: [_ | _] = picked}) do
    case c.identifiers -- Enum.map(picked, & &1.identifier_id) do
      [] -> [{[:block_identifiers], &Enum.reverse/1}, {[:block_identifiers], &tl/1}]
      left -> [reordered([:block_identifiers], fn -> %BlockIdentifier{identifier_id: Enum.random(left)} end)]
    end
  end

  defp identifiers(_c, _block), do: []

  defp metas(%{identifier_metas: %{} = metas}, tag) when metas != %{} do
    entry = random(["other" | Map.keys(metas)])
    [{[:identifier_metas], &Map.put(&1, entry, %{"note" => tag})}, {[:identifier_metas], &Map.delete(&1, entry)}]
  end

  defp metas(_block, _tag), do: []

  defp refs(c, block, tag) do
    for {%{data: %{type: type}} = ref, index} <- Enum.with_index(rows(block, :refs)) do
      at = {:refs, index}

      [
        if(match?(%Gallery{}, ref.gallery), do: pictures(c, at), else: []),
        if(type == "gallery" and ref.data.data != nil, do: captions(c, at, ref, tag), else: []),
        if(c.kind == :media and ref.name == "it", do: media(at, type), else: []),
        {[:refs], &reset/1}
      ]
    end
  end

  defp pictures(c, at) do
    [
      reordered([at, :gallery, :gallery_objects], fn -> picture(Enum.random(c.images)) end),
      {[at], &without_gallery/1}
    ]
  end

  # A picture that is taken out has its caption go with it
  defp without_gallery(%{data: %{type: "gallery", data: %{} = data}} = ref),
    do: %{ref | gallery: nil, gallery_id: nil, data: %{ref.data | data: %{data | gallery_object_overrides: []}}}

  defp without_gallery(ref), do: %{ref | gallery: nil, gallery_id: nil}

  defp captions(c, at, ref, tag) do
    [
      with(
        {path, change} <- reordered([at, :data, :data, :gallery_object_overrides], fn -> caption(c, tag) end),
        do: {path, &with_unnamed(change.(&1), &1)}
      ),
      if(match?(%Gallery{}, ref.gallery), do: [], else: {[at], &%{&1 | gallery: gallery(c)}})
    ]
  end

  # One goes with its picture. An op can't say which of those without a name did
  defp with_unnamed(captions, was),
    do: captions ++ for(caption <- was || [], caption.uid == nil, caption not in captions, do: caption)

  # In the picker of a slot that takes any media
  defp media(at, type) do
    for new <- ~w(picture video gallery svg file media) -- [type] do
      schema = Keyword.fetch!(Blocks.list_blocks(), String.to_existing_atom(new))
      # Empty when the slot has no template for it
      block = struct(schema, data: Enum.random([nil, struct(Module.concat(schema, Data))]))
      {[at], &%{&1 | data: block, image_id: nil, video_id: nil, file_id: nil}}
    end
  end

  # The module's refs, in a list of their own order
  defp reset(refs),
    do: refs |> Enum.map(&%{&1 | id: nil, uid: uid(), block_id: nil, gallery_id: nil, gallery: nil}) |> Enum.reverse()

  defp reordered(path, new) do
    row = new.()

    change =
      Enum.random([
        &List.insert_at(&1 || [], :rand.uniform(length(&1 || []) + 1) - 1, row),
        &List.delete_at(&1 || [], :rand.uniform(max(length(&1 || []), 1)) - 1),
        &Enum.reverse(&1 || [])
      ])

    {path, change}
  end

  defp gallery(c), do: %Gallery{config_target: "default", gallery_objects: [picture(hd(c.images))]}
  defp picture(id), do: %GalleryObject{uid: uid(), image_id: id, config: %{}}

  defp caption(c, tag) do
    id = to_string(Enum.random(c.images))
    %GalleryObjectOverride{uid: uid(), object_id: id, object_type: :image, title: tag, use_default_title: false}
  end

  ## What has to hold

  # What says which row or block something is in, where that is, and of what kind
  @shape ~w(type name label key module_id container_id fragment_id multi slot_kind slot_name slot_module_set
            object_id object_type placement)

  defp made_again(rows, left, was), do: rows |> Ops.from_entry_blocks() |> Settlement.make_again(left, was) |> elem(0)

  # Every way `state` is wrong, with the changes that led to it
  defp problems(c, state, run) do
    left = Settlement.unsaved(state.ops, [], state.base, Ground.stored(c.rows))
    again = made_again(c.rows, left, state.ops)

    found = [
      differ("the session's work made again", leaves(c, again), state.was),
      for(who <- state.accounts, do: alone_problems(c, state, who)),
      draft_problems(c, state),
      taken_out_problems(c, state),
      state.rows_lost,
      rows_again_problems(c, state),
      rows_out_problems(c, state),
      two_added_problems(c, state),
      if(rem(run, 4) == 0, do: save_problems(c, state), else: []),
      if(rem(run, 4) == 2, do: replaced_problems(c, state), else: []),
      if(rem(run, 4) == 3, do: saved_since_problems(c, state), else: []),
      if(length(state.accounts) == 1, do: saved_early_problems(c, state), else: []),
      if(rem(run, 2) == 0, do: written_elsewhere_problems(c, state), else: []),
      if(rem(run, 2) == 1, do: stored_by_another_problems(c, state), else: []),
      rejoin_problems(c, state.accounts, run),
      copy_problems(c, state)
    ]

    changes = state.log |> Enum.reverse() |> Enum.map(&inspect(&1, limit: 12, printable_limit: 200))
    for problem <- List.flatten(found), problem != nil, do: {problem, changes}
  end

  # What is in the blocks as a revision, opened over the entry: the store has them
  # whole (`BlockField.restore_draft/4`). After each change of its editor, it has what
  # their form shows.
  defp copy_problems(c, %{ops: ops, base: base} = state) do
    there? = fn {uid, _diff} -> ops.statuses[uid] == :persisted and base.statuses[uid] == :persisted end
    copy = %{base | diffs: Map.filter(ops.diffs, there?)}

    opened =
      Enum.reduce(copy.order, base, fn uid, opened ->
        {:ok, opened} = Ops.apply_op(opened, {:update, uid, c |> root_changeset(copy, uid) |> Ops.snapshot()})
        opened
      end)

    {problems, _state} =
      Enum.flat_map_reduce(1..5, %{state | ops: opened, log: []}, fn n, state ->
        edited = Enum.random([&value_edited/4, &rows_edited/4])

        with {was, now} <- edited.(c, state, some_block(state), "copy #{n}"),
             op when op != nil <- sent(c, state, was, now),
             {:ok, ops} <- Ops.apply_op(state.ops, op) do
          {not_held(now, blocks(c, ops)[now.uid]), %{state | ops: ops, log: [{:ann, op} | state.log]}}
        else
          _ -> {[], state}
        end
      end)

    problems
  end

  defp not_held(now, there) do
    [shown, held] = for block <- [now, there], do: shown_leaves(block)

    for {{_uid, address} = part, _value} <- Map.merge(shown, held),
        shown[part] != held[part],
        not slot?(held, part) and not entry_of_url?(Ops.block_params(there), address, %{}),
        do:
          "in a copy, #{inspect(part)} is #{inspect(held[part])} after a change, and the form has #{inspect(shown[part])}"
  end

  defp shown_leaves(block) do
    for {address, value} <- block |> Ops.block_params() |> leaves_in([], %{}),
        value = plain(value),
        value != nil,
        into: %{},
        do: {{block.uid, address}, value}
  end

  # What is in a slot that is empty again is the module's to say
  defp slot?(leaves, {uid, [{"refs", _} = ref, "data", "data" | _]}), do: leaves[{uid, [ref, "data", "type"]}] == "media"
  defp slot?(_leaves, _part), do: false

  # A link to an address has no entry. Whoever picked one, for a link somebody
  # else has just made one to an entry, has it as it was.
  defp entry_of_url?({uid, address}, copy) when is_list(address) do
    {field, above} = List.pop_at(address, -1)
    field == "identifier_id" and copy[{uid, above ++ ["link_type"]}] in [:url, "url"]
  end

  defp entry_of_url?(_part, _copy), do: false

  # In an account's draft, put back by itself, what is not its own is as it is saved or, in
  # a block or a row that isn't, as it is when nobody has given it a value. What was in
  # something that is taken out is as if it were there (`taken_out_problems/2`).
  defp alone_problems(c, state, who) do
    own? = fn part -> who in Map.get(state.owners, part, []) end
    here = c |> work(state, %{state.ops | row_bins: %{}}) |> stored(who, &(not Map.get(&1, :gone?, false)))
    {alone, _refused, _lost} = put_back(c, [{who, here}], c.rows, state.base)
    [copy, saved, bare] = for ops <- [alone, Ops.from_entry_blocks(c.rows), bare(alone)], do: leaves(c, ops)

    leaked =
      for {part, value} <- copy,
          not own?.(part) and not own?.(told_by(part)) and not shape?(part),
          value not in [saved[part], bare[part]],
          do: "#{who} gets #{inspect(part)}: #{inspect(value)}"

    # A copy of a block that isn't what its module is, is asked about first
    restored =
      if c.kind == :old_vars, do: copy, else: restored(c, Settlement.snapshot(alone, c.rows, Page.Blocks, :system))

    # The module's own refs and variables are added where a copy has none
    lost = for {part, value} <- copy, restored[part] != value, not listed?(part), do: {part, value, restored[part]}
    leaked ++ Enum.map(lost, &"#{who}'s draft is restored without #{inspect(&1)}")
  end

  # Whether a picture has its own title, or its default one, is told by the title
  defp told_by({uid, address} = part) when is_list(address) do
    case List.pop_at(address, -1) do
      {"use_default_" <> field, above} -> {uid, above ++ [field]}
      _ -> part
    end
  end

  defp told_by(part), do: part

  defp bare(%Ops{diffs: diffs} = ops), do: %{ops | diffs: Map.new(diffs, fn {uid, diff} -> {uid, bare(diff, nil)} end)}

  defp bare(%{} = params, list) do
    shown = if list == "gallery_objects", do: ~w(image_id video_id), else: []

    Enum.reduce(params, %{}, fn {key, value}, bare ->
      cond do
        key in ~w(id uid sync_uid) or key in @shape or key in shown -> Map.put(bare, key, value)
        match?([%{} | _], value) -> Map.put(bare, key, Enum.map(value, &bare(&1, key)))
        is_map(value) and not is_struct(value) -> Map.put(bare, key, bare(value, key))
        true -> bare
      end
    end)
  end

  # What each account has stored, put back on the saved rows by one after the
  # other. What waits for a colleague's block is put back when that is there.
  # One editor's blocks stand where they stood. Two who moved blocks about can
  # have them in another order.
  defp draft_problems(c, state) do
    in_slot? = fn {part, _value} -> slot?(state.was, part) and List.last(elem(part, 1)) != "type" end
    work = work(c, state, %{state.ops | row_bins: %{}})
    drafts = for who <- state.accounts, do: {who, stored(work, who, &(not Map.get(&1, :gone?, false)))}

    for drafts <- Enum.uniq([drafts, Enum.reverse(drafts)]) do
      what = "the drafts of #{Enum.map_join(drafts, ", then ", &elem(&1, 0))}"
      # As when their pages are back, and then what is left when they ask for it
      {back, refused, lost} = put_back(c, drafts, c.rows, state.base, unasked: true)
      moved? = length(drafts) == 1 and places(back) != places(state.ops)

      [
        differ(what, Map.reject(leaves(c, back), in_slot?), Map.reject(state.was, in_slot?)),
        for(uid <- refused, do: "#{what} have no place for #{inspect(uid)}"),
        for(lost <- lost, do: "of #{what}, #{lost}"),
        if(moved?, do: "#{what} give #{inspect(places(back))}", else: [])
      ]
    end
  end

  # Each block that was taken out, against the same with that undone
  defp taken_out_problems(c, state) do
    gone = work(c, state, state.ops)

    for {_uid, %{by: by, uids: uids} = bin} <- state.ops.bins,
        {:ok, undone} <- [Ops.apply_op(state.ops, {:restore, bin})],
        there = work(c, state, undone),
        who <- state.accounts -- [by],
        {uid, value} <- stored(there, who),
        uid in uids,
        without_place(value) != without_place(stored(gone, who)[uid]),
        do: "what #{who} had in #{uid}, which #{by} took out, is not all in their draft"
  end

  # Somebody takes out a picture or a variable, picks or fetches it again under the
  # name it had, and takes that out too: the others' drafts have what they had
  defp rows_again_problems(c, %{ops: ops} = state) do
    for {uid, _marks} <- ops.authors,
        Ops.known?(ops, uid),
        {path, [%{} = row | left] = rows} <- lists_of(block_diff(ops, uid)),
        rows == Enum.uniq_by(rows, &Ops.row_key(&1, List.last(path))),
        who <- state.accounts do
      again = left ++ [Map.drop(row, ["value", "value_boolean", "config" | if(row["key"], do: ["id"], else: [])])]
      path = if uid in ops.order, do: ["block" | path], else: path

      [{:list, rows, left}, {:list, left, again}, {:list, again, left}]
      |> Enum.with_index()
      |> Enum.flat_map_reduce(state, fn {list, n}, state ->
        {:ok, now} = Ops.apply_op(state.ops, {:set_field, uid, path, list, nil}, by(who, "again#{n}"))
        {rows_lost(c, state, now, who, "again #{n}"), %{state | ops: now}}
      end)
      |> elem(0)
    end
  end

  defp lists_of(params) do
    galleries =
      for %{"gallery" => %{"gallery_objects" => objects}} = ref <- List.wrap(params["refs"]),
          do: {[{:at, "refs", Ops.row_key(ref, "refs"), []}, "gallery", "gallery_objects"], objects}

    [{["vars"], params["vars"]} | galleries]
  end

  defp by(who, n), do: Authors.operation(who, :default, "#{who}:#{n}")

  # Each draft put back by itself, with what was in rows somebody took out
  defp rows_out_problems(c, %{ops: ops} = state) do
    work = work(c, state, ops)

    for who <- state.accounts,
        ops.row_bins != %{},
        {_back, _refused, lost} = put_back(c, [{who, stored(work, who)}], c.rows, state.base),
        lost <- lost,
        do: "alone, #{lost}"
  end

  # Somebody types in some of the rows of a list and puts two more among them, and
  # somebody else takes one out, whose list it is then. A variable is the module's, and
  # there is one of each (BlockField.RecoveryTest)
  defp two_added_problems(c, %{ops: ops} = state) do
    lists =
      for {uid, block} <- shown_blocks(c, ops),
          {path, [_ | _] = rows, new, text} <- lists_of(c, block),
          do: {uid, path, rows, new, text}

    with {uid, path, rows, new, text} <- random(lists) do
      author = random(state.accounts)
      remover = random([:dan | state.accounts] -- [author])
      [one, two] = for n <- 1..2, do: new.(n)
      added = rows |> List.insert_at(position(rows), one) |> List.insert_at(position(rows), two)
      path = if uid in ops.order, do: ["block" | path], else: path
      {list, above} = List.pop_at(path, -1)

      typed =
        for row <- rows,
            name = Ops.identity(row, list),
            name != :none,
            :rand.uniform(2) == 1,
            {below, value} <- text.(row) do
          {{:set_field, uid, above ++ [{:at, list, name, Enum.map(rows, &Ops.identity_only(&1, list))} | below], value,
            nil}, author}
        end

      set = &{:set_field, uid, path, {:list, &1, &2}, nil}

      (typed ++ [{set.(rows, added), author}, {set.(added, added -- [one]), remover}])
      |> Enum.with_index()
      |> Enum.reduce(ops, fn {{op, who}, n}, ops -> ops |> Ops.apply_op(op, by(who, "added#{n}")) |> elem(1) end)
      |> then(&rows_out_problems(c, %{state | ops: &1}))
    end
  end

  # The lists of a block, with what a new row has, and a text in one
  defp lists_of(c, block) do
    copy = fn row, n, new ->
      row |> Map.merge(%{"id" => nil}) |> Map.merge(Map.new(new, fn {key, name} -> {key, "#{name}-#{n}"} end))
    end

    refs = block["refs"] || []

    in_gallery =
      for %{"data" => %{"type" => "gallery", "data" => %{}}, "gallery" => %{"gallery_objects" => pictures}} = ref <- refs do
        at = {:at, "refs", Ops.row_key(ref, "refs"), []}
        captions = ref["data"]["data"]["gallery_object_overrides"]

        [
          {[at, {:map, "gallery", ref["gallery"]}, "gallery_objects"], pictures,
           &%{"uid" => "new-#{&1}", "video_id" => hd(c.videos), "config" => %{"alt" => "new"}},
           fn _picture -> [{["config"], %{"alt" => "typed"}}] end},
          {[at, {:map, "data", ref["data"]}, "data", "gallery_object_overrides"], captions,
           &copy.(hd(captions), &1, %{"uid" => "new", "title" => "new"}), fn _caption -> [{["title"], "typed"}] end}
        ]
      end

    rows = block["table_rows"] || []

    cells =
      for row <- Enum.take(rows, 1),
          var <- row["vars"],
          do: Map.merge(var, %{"id" => nil, "table_row_id" => nil, "value" => "new"})

    in_cell = fn %{"vars" => cells} ->
      for cell <- cells, cell["type"] in [:string, "string"], c.kind != :same_cells, name = Ops.identity(cell, "vars") do
        {[{:at, "vars", name, Enum.map(cells, &Ops.identity_only(&1, "vars"))}, "value"], "typed"}
      end
    end

    [
      {["table_rows"], rows, &copy.(%{"vars" => cells}, &1, %{"sync_uid" => "new"}), in_cell},
      {["refs"], refs, &copy.(Map.drop(hd(refs), ["gallery", "gallery_id"]), &1, %{"uid" => "new", "name" => "new"}),
       fn _ref -> [{["description"], "typed"}] end}
      | List.flatten(in_gallery)
    ]
  end

  # After a restore, all of a draft is in the field or still on offer (`left`)
  defp vanished(c, who, values, left, back) do
    names = lasting_names(c)
    there = {shown_blocks(c, back), names, back}
    by_lasting = fn {uid, address} -> {uid, Enum.map(address, &(&1 |> lasting(names) |> named()))} end

    # What is there by somebody else goes when they take it back
    others_only =
      for {uid, value} <- values,
          mine = not_theirs(value, uid, who, c, there),
          field <- (value["fields"] || []) -- (mine["fields"] || []),
          field["at"] != ["refs"] and
            not Enum.any?((left[uid] || %{})["fields"] || [], &same_place?(&1, field, by_lasting, uid)),
          # Nor is it hers when she has typed there again since, in the ref that is there now
          not typed_since?(loaded(field["at"]), value, elem(there, 0)[uid]),
          do: "#{who}'s #{inspect({uid, field["at"]})} is there by somebody else alone, and is not on offer"

    not_there(c, who, values, left, there) ++ others_only
  end

  defp not_there(c, who, values, left, {blocks, names, back}) do
    by_lasting = fn {uid, address} -> {uid, Enum.map(address, &(&1 |> lasting(names) |> named()))} end
    offered = MapSet.new(emptied(left) ++ Map.keys(draft_leaves(left)), by_lasting)

    values_lost =
      for {{uid, address} = part, value} <- draft_leaves(values),
          by_lasting.(part) not in offered and not typed_since?(address, values[uid], blocks[uid]),
          address = in_shown(address, values[uid], blocks[uid]),
          there = value_at(blocks[uid], address, names),
          there != {:ok, value} and {there, value} != {:error, nil} and not no_data?(address, value),
          # Of an entry's metas that others have changed all, a new block says that they are there
          {value, Enum.take(address, 1), length(address)} != {nil, ["identifier_metas"], 2},
          not cell_of_two?(c, uid, address, back) and not gallery_there?(blocks[uid], address),
          not in_slot?(blocks[uid], address),
          # Which gallery a picture is in is nobody's work
          not match?([{"gallery_objects", _}, "gallery_id"], Enum.take(address, -2)),
          not entry_of_url?(blocks[uid], address, names),
          do: "#{who}'s #{inspect(part)} is #{inspect(there)}, and #{inspect(value)} is not on offer"

    structure_lost =
      for {uid, value} <- values,
          left[uid] == nil or Map.drop(left[uid], ["module", "fields"]) == %{},
          lost <- structure_lost(value, uid, back),
          do: "#{who}'s #{uid} #{lost}, and that is not on offer"

    values_lost ++ structure_lost ++ lists_lost(who, values, left, {blocks, names})
  end

  # The lists that are emptied in a draft that names what its author took out (`list?/1`)
  defp emptied(values) do
    for {uid, value} <- values,
        %{"was" => _, "at" => at, "value" => []} <- value["fields"] || [],
        do: {uid, Enum.map(loaded(at), &named/1)}
  end

  # What a slot for media has beside its kind is the module's to say
  defp in_slot?(block, [{"refs", _} = ref, "data", "data" | _]),
    do: Ops.fetch_part(block || %{}, [ref, "data", "type"]) in [{:ok, :media}, {:ok, "media"}]

  defp in_slot?(_block, _address), do: false

  # Nor is the entry there of what is a link to an address by now
  defp entry_of_url?(block, address, names) do
    {field, above} = List.pop_at(address, -1)
    field == "identifier_id" and value_at(block, above ++ ["link_type"], names) == {:ok, "url"}
  end

  defp same_place?(one, other, by_lasting, uid),
    do: by_lasting.({uid, loaded(one["at"])}) == by_lasting.({uid, loaded(other["at"])})

  # The rows somebody took out of a list, and the order they gave it
  defp lists_lost(who, values, left, {blocks, names}) do
    by_lasting = fn at -> at |> loaded() |> Enum.map(&(&1 |> lasting(names) |> named())) end

    for {uid, %{"fields" => fields}} <- values,
        block = blocks[uid],
        %{"at" => at, "was" => [_ | _] = was, "value" => rows} <- fields,
        not Enum.any?(
          (left[uid] || %{})["fields"] || [],
          &(is_map_key(&1, "was") and by_lasting.(&1["at"]) == by_lasting.(at))
        ),
        address = in_shown(loaded(at), values[uid], block),
        {:ok, [%{} | _] = there} <- [raw_at(block, address, names)],
        key = List.last(address),
        # The ref that took the place of another is that one, with what was typed in it
        key != "refs" or not Enum.any?(there, &added_ref?(&1, fields)),
        [was, rows, there] = for(rows <- [was, rows, there], do: Enum.map(List.wrap(rows), &all_names(&1, key, names))),
        # Rows with one name are a value
        distinct?(was) and distinct?(rows),
        lost <- list_lost(was, rows, there, key, &in_row_of?(fields, address, key, &1, names)),
        do: "#{who}'s list #{inspect(address)} of #{uid} #{lost}, and that is not on offer"
  end

  defp added_ref?(%{"name" => name}, fields),
    do: name != nil and Enum.any?(fields, &match?(%{"at" => [["refs", _, _]], "value" => %{"name" => ^name}}, &1))

  defp list_lost(was, rows, there, key, touched?) do
    one? = &one_row?/2
    in? = fn row, rows -> Enum.any?(rows, &one?.(&1, row)) end

    out =
      for row <- was, not in?.(row, rows), in?.(row, there), not touched?.(row), do: "has #{inspect(Enum.to_list(row))}"

    kept = Enum.filter(rows, &in?.(&1, was))
    in_order = fn list -> for row <- list, one = Enum.find(kept, &one?.(&1, row)), do: one end
    now = in_order.(there)

    moved? =
      in_order.(was) != kept and now != Enum.filter(kept, &(&1 in now)) and
        key not in ["refs", "gallery_object_overrides"]

    if moved?, do: ["is not in the order they gave it" | out], else: out
  end

  # Everything that tells which row it is
  defp all_names(row, key, names) do
    fields =
      ~w(id twin_id uid sync_uid key) ++
        Map.get(@names, key, [])

    own = for field <- fields, value = row[field], value not in [nil, ""], do: {field, to_string(value)}
    lasting = for name <- own, {_key, {field, value}} <- List.wrap(names[{key, name}]), do: {field, to_string(value)}
    # Of two variables with one key, each goes by its id
    twin = for {"twin_id", id} <- own, do: {"id", id}
    MapSet.new(own ++ twin ++ lasting)
  end

  defp distinct?(rows), do: Enum.all?(rows, fn row -> Enum.count(rows, &(not MapSet.disjoint?(&1, row))) == 1 end)

  # Two pictures can show the same, and two variables have one key
  defp one_row?(one, other) do
    ids = for row <- [one, other], do: Enum.find(row, &(elem(&1, 0) == "id"))
    if nil in ids, do: not MapSet.disjoint?(one, other), else: hd(ids) == List.last(ids)
  end

  defp in_row_of?(fields, list, key, row, names) do
    above = Enum.drop(list, -1)

    Enum.any?(fields, fn %{"at" => at} ->
      case Enum.split(loaded(at), length(above)) do
        {^above, [{^key, {field, value}} | _]} -> one_row?(all_names(%{field => value}, key, names), row)
        _ -> false
      end
    end)
  end

  # What a restore did to anything that isn't the draft's: the others' rows, what they
  # hold and their order
  defp disturbed(c, who, values, before, back, more \\ %{whole: [], placed: [], pending: []}) do
    [was, now] =
      for ops <- [before, back], do: c |> leaves(ops) |> Map.new(fn {part, value} -> {in_strings(part), value} end)

    names = lasting_names(c)

    blocks = for ops <- [before, back], do: shown_blocks(c, ops)

    changed =
      for {{uid, address} = part, _value} <- Map.merge(was, now),
          was[part] != now[part] and uid not in more.whole and not followed?(part, more.pending),
          address != :parent or {uid, :place, nil} not in more.pending,
          not of_draft?(part, values, {was, now}, blocks, names),
          do: "#{who}'s draft makes #{inspect(part)} #{inspect(now[part])}, and it was #{inspect(was[part])}"

    placed = for {uid, value} <- values, uid <- [uid | Map.keys(value["left"] || %{})], do: uid
    changed ++ others_moved(who, before, back, more.whole ++ more.placed ++ placed)
  end

  defp others_moved(who, before, back, placed) do
    orders =
      for ops <- [before, back], do: [ops.order | Map.values(ops.child_order)] |> Enum.concat() |> Kernel.--(placed)

    [before, back] = [
      Enum.filter(hd(orders), &Ops.known?(back, &1)),
      Enum.filter(List.last(orders), &Ops.known?(before, &1))
    ]

    if before == back, do: [], else: ["#{who}'s draft puts the others' blocks in the order #{inspect(back)}"]
  end

  defp of_draft?({uid, address}, values, {was, now} = leaves, blocks, names) do
    value = values[uid] || %{}

    cond do
      not there?(was, uid) ->
        is_map_key(value, "inserted")

      not there?(now, uid) ->
        uid |> above(was) |> Enum.any?(&(values[&1]["removed"] == true))

      is_map_key(value, "inserted") ->
        true

      address == :parent ->
        is_map_key(value, "place") or Enum.any?(values, fn {_uid, value} -> is_map_key(value["left"] || %{}, uid) end)

      true ->
        in_fields?(value, {uid, address}, leaves, {Enum.map(blocks, & &1[uid]), names})
    end
  end

  defp in_fields?(value, part, leaves, {shown, names}) do
    Enum.any?(value["fields"] || [], fn field ->
      field |> places_of(value, shown) |> Enum.any?(&in_field?(field, lasting_address(&1, names), part, leaves))
    end)
  end

  # The block, and the ones it is in
  defp above(uid, leaves, moved \\ %{}),
    do: uid |> Stream.iterate(&Map.get(moved, &1, leaves[{&1, :parent}])) |> Enum.take_while(&is_binary/1)

  # Where a field is in the blocks: a ref that isn't there is another of its name
  defp places_of(%{"at" => at} = field, value, shown) do
    typed = for part <- field["typed"] || [], do: loaded(at) ++ loaded(part)
    twins = for block <- shown, at <- [loaded(at) | typed], twin = in_shown(at, value, block), do: twin
    [loaded(at) | twins]
  end

  # Whether a change at `address` can be what the field at `at` makes
  defp in_field?(field, at, {_uid, address} = part, leaves) do
    {last, above} = List.pop_at(at, -1)

    cond do
      in_value?(field, at, address) -> true
      is_tuple(last) -> in_list_of?(last, above, part, leaves)
      list?(field) -> address in lists_at(above, last) or in_changed_row?(part, above, last, leaves)
      true -> along_with?(last, above, at, part, leaves)
    end
  end

  defp in_value?(field, at, address) do
    {last, above} = List.pop_at(at, -1)
    in_list? = match?({^above, [{^last, _name} | _]}, Enum.split(address, length(above)))

    List.starts_with?(address, at) or (in_list? and not list?(field))
  end

  # A row that is added changes the names of its list
  defp in_list_of?({key, _name}, above, {uid, address}, {was, now}) do
    [was, now] = for leaves <- [was, now], do: listed(leaves, uid, above, key)
    address in lists_at(above, key) and only_added?(was, now)
  end

  # A gallery that is another one, the entry that shows with the kind of its link, and
  # data of another kind
  defp along_with?("gallery_id", above, _at, {_uid, address}, _leaves),
    do: List.starts_with?(address, above ++ ["gallery"])

  defp along_with?("link_type", above, _at, {_uid, address}, _leaves), do: address == above ++ ["identifier_id"]

  defp along_with?(_last, _above, at, {uid, address}, {was, now}) do
    index = Enum.find_index(at, &(&1 == "data"))
    kind = Enum.take(at, (index || -1) + 1) ++ ["type"]

    if index && List.starts_with?(address, Enum.drop(kind, -1)),
      do: address == kind or was[{uid, kind}] != now[{uid, kind}],
      else: hd(at) == "identifier_metas" and hd(address) == "identifier_metas"
  end

  # Of rows that can be told apart. Others are set as one value
  defp list?(%{"was" => _, "at" => at, "value" => rows}) do
    names = for row <- List.wrap(rows), do: Ops.row_key(row, List.last(at))
    :none not in names and names == Enum.uniq(names)
  end

  defp list?(_field), do: false

  defp lists_at(above, key), do: [above ++ [key], above ++ [key, :rows]]

  defp listed(leaves, uid, above, key) do
    [rows, names] = for address <- lists_at(above, key), do: leaves[{uid, address}]
    names || rows || []
  end

  # With each of the rows there were, in the order they had
  defp only_added?([], _now), do: true
  defp only_added?(_was, []), do: false
  defp only_added?([row | was], [row | now]), do: only_added?(was, now)
  defp only_added?(was, [_added | now]), do: only_added?(was, now)

  defp in_changed_row?({uid, address}, above, key, {was, now}) do
    case Enum.split(address, length(above) + 1) do
      {row, _below} ->
        match?({^key, _name}, List.last(row)) and Enum.drop(row, -1) == above and
          is_map_key(was, {uid, row}) != is_map_key(now, {uid, row})
    end
  end

  # What stays on offer though it is asked for, and nothing keeps it out
  defp for_ever(c, {who, left}, back) do
    blocks = shown_blocks(c, back)
    names = lasting_names(c)

    for {uid, value} <- left, what <- kept_out(value, uid, blocks[uid], {c, back, names}) do
      "#{who}'s #{uid} stays on offer for ever: #{what}"
    end
  end

  defp kept_out(value, _uid, nil, {_c, back, _names}) do
    parent = value["parent"]
    if value["inserted"] && (parent == nil or Ops.known?(back, parent)), do: ["the new block"], else: []
  end

  defp kept_out(value, uid, block, {c, back, names}) do
    # A place in a block that a colleague had moved out of this one needs that move
    there? = fn %{"parent" => parent} ->
      parent == nil or (Ops.known?(back, parent) and parent not in Ops.descendants(back, uid))
    end

    fields =
      for field <- value["fields"] || [],
          not kept_out?(field, uid, block, {c, back, names}),
          do: "the field #{inspect(field["at"])}"

    # What was in it can have no place to go to
    removed? = value["removed"] == true and value |> Map.get("left", %{}) |> Map.values() |> Enum.all?(there?)
    placed? = is_map_key(value, "place") and there?.(value["place"])
    for({true, what} <- [{removed?, "the removal"}, {placed?, "the place"}], do: what) ++ fields
  end

  # In a row that is gone, or in a ref of another kind by now
  defp kept_out?(%{"at" => at} = field, uid, block, {c, back, names}) do
    at = loaded(at)

    rows =
      if is_tuple(List.last(at)) and field["part"] != true, do: rows_of(Enum.drop(at, -1) ++ ["-"]), else: rows_of(at)

    twin? = match?([{"refs", _}], at) and Enum.any?(block["refs"] || [], &(&1["name"] == field["value"]["name"]))

    Enum.any?(rows, &(raw_at(block, &1, names) == :error)) or twin? or
      cell_of_two?(c, uid, at, back)
  end

  defp structure_lost(%{"inserted" => _} = value, uid, back), do: moved_from(value, uid, back)
  # Unless somebody has moved it out of the one it went with
  defp structure_lost(%{"removed" => true} = value, uid, back),
    do: if(Ops.known?(back, uid) and value["in"] in [nil, back.parents[uid]], do: ["is there"], else: [])

  defp structure_lost(%{"place" => place}, uid, back), do: moved_from(place, uid, back)
  defp structure_lost(_value, _uid, _back), do: []

  defp moved_from(%{"parent" => parent}, uid, back) do
    there? = Ops.known?(back, uid) and back.parents[uid] == parent
    if there?, do: [], else: ["is not in #{inspect(parent)}"]
  end

  defp shown_blocks(c, ops) do
    for block <- ops |> Settlement.snapshot(c.rows, Page.Blocks, :system) |> Enum.map(&Ops.snapshot(&1["block"])),
        block <- shown_tree(block),
        into: %{},
        do: {block["uid"], Map.replace_lazy(block, "refs", &Enum.map(&1 || [], fn ref -> named_captions(c, ref) end))}
  end

  # A block that has moved has the id of its gallery alone
  defp named_captions(c, ref) do
    gallery = Map.get_lazy(ref, "gallery", fn -> galleries(c.rows)[ref["gallery_id"]] end)
    GalleryObjectOverride.name_overrides(if(gallery, do: Map.put(ref, "gallery", gallery), else: ref))
  end

  defp shown_tree(block), do: [block | Enum.flat_map(block["children"] || [], &shown_tree/1)]

  # Of two with one key it is not known which is which once their block has moved
  defp cell_of_two?(c, uid, address, back) do
    [first, saved] = for rows <- [c.first_rows, c.rows], do: Ops.from_entry_blocks(rows)

    c.kind in [:same_cells, :same_key] and Enum.any?(address, &match?({"vars", {"twin_id", _}}, &1)) and
      (back.parents[uid] != first.parents[uid] or uid in Ops.rewritten(first, saved))
  end

  # The id of a gallery that is there itself says nothing
  defp gallery_there?(block, address) do
    {field, ref} = List.pop_at(address, -1)
    field == "gallery_id" and match?({:ok, %{}}, value_at(block, ref ++ ["gallery"], %{}))
  end

  # What was typed in a saved ref, and again in one that took its place
  defp typed_since?([{"refs", ref} | below] = address, %{"fields" => fields}, %{} = block) do
    Enum.any?(fields, fn %{"at" => at} = field ->
      match?([{"refs", other}] when other != ref, loaded(at)) and
        Enum.any?(field["typed"] || [], &(loaded(&1) == below)) and
        in_shown(loaded(at) ++ below, %{"fields" => [field]}, block) == address
    end)
  end

  defp typed_since?(_address, _value, _block), do: false

  defp value_at(block, address, names), do: with({:ok, value} <- raw_at(block, address, names), do: {:ok, plain(value)})

  # In a block that has moved a row is there without its id
  defp raw_at(nil, _address, _names), do: :error

  defp raw_at(block, address, names) do
    Enum.find_value([address, Enum.map(address, &lasting(&1, names))], :error, fn address ->
      part = Ops.fetch_part(block, address)
      if part != :error, do: part
    end)
  end

  # Two variables with one key are told apart by their place in the leaves
  defp lasting(step, names), do: Map.get(names, step, step)

  # Of the rows the drafts were made on, and of those there are now
  defp lasting_names(c), do: Map.merge(saved_names(c.first_rows), saved_names(c.rows))

  defp saved_names(rows) do
    for {_uid, block} <- BlockIdentity.index(rows),
        row <- [block | rows(block, :table_rows)],
        vars = rows(row, :vars),
        {var, name} <- Enum.zip(vars, numbered(for var <- vars, do: {"key", var.key})),
        into: %{},
        do: {{"vars", {"twin_id", to_string(var.id)}}, {"vars", name}}
  end

  # A ref that isn't there while another of its name is: what was typed in it is in
  # that, and the rest as the module has it
  defp in_shown([{"refs", _id} = ref | below] = address, value, %{"refs" => _refs} = block) do
    {own, typed?} = own_ref(value, ref)
    twin = own && Enum.find(block["refs"] || [], &(&1["name"] == own["name"]))

    cond do
      Ops.fetch_part(block, [ref]) != :error or twin == nil -> address
      typed?.(below) -> [{"refs", Ops.row_key(twin, "refs")} | below]
      true -> nil
    end
  end

  defp in_shown(address, _value, _block), do: address

  # The ref as the draft has it, and what was typed in it: all, when the block is new
  defp own_ref(value, {_key, name} = ref) do
    case Enum.find(value["fields"] || [], &(loaded(&1["at"]) == [ref])) do
      nil -> {Ops.find_item(List.wrap(value["inserted"]["refs"]), name), fn _below -> true end}
      field -> {field["value"], fn below -> Enum.any?(field["typed"], &List.starts_with?(below, loaded(&1))) end}
    end
  end

  defp without_place(value), do: with(%{} <- value, do: Map.drop(value, ~w(after at place)))

  defp work(c, state, ops, opts \\ []) do
    authors =
      for {_state, gone, _by} <- Ops.taken_out(ops) ++ Enum.map(Ops.rows_out(ops), &Tuple.delete_at(&1, 3)),
          reduce: ops.authors,
          do: (all -> Map.merge(gone, all, fn _uid, a, b -> Map.merge(a, b) end))

    Recovery.work(:blocks, ops, state.base, Recovery.saved_parts(c.rows, authors), opts)
  end

  defp places(ops), do: {ops.order, Map.reject(ops.child_order, fn {_uid, children} -> children == [] end)}

  defp stored(work, who, which? \\ fn _edit -> true end) do
    for {["blocks", "blocks", uid], %{read: read} = edit} <- Map.get(work, {who, "default"}, %{}),
        which?.(edit),
        into: %{} do
      {value, nil, nil} = read.()
      {uid, value |> Jason.encode!() |> Jason.decode!()}
    end
  end

  defp put_back(c, drafts, rows, ops, opts \\ []) do
    {left, {ops, lost}} =
      Enum.map_reduce(drafts, {ops, []}, fn {who, values}, {before, lost} ->
        ops = before
        {made, left} = Recovery.restore_parts(values, rows, ops, [account: {who, "default"}] ++ opts)
        by = Authors.operation(who, :default, "#{who}:again")
        ops = Enum.reduce(made, ops, fn {_uid, op}, ops -> elem(Ops.apply_op(ops, op, by), 1) end)
        there = Map.put(c, :rows, rows)
        found = vanished(there, who, values, left, ops) ++ disturbed(there, who, values, before, ops)
        {{who, left}, {ops, lost ++ found}}
      end)

    # What somebody else has unsaved that is the same is theirs to take back, and stays
    # on offer until it is saved
    here = Map.put(c, :rows, rows)
    there = {shown_blocks(here, ops), lasting_names(here), ops}

    left =
      for {who, values} <- left do
        values = Map.new(values, fn {uid, value} -> {uid, not_theirs(value, uid, who, here, there)} end)
        {who, Map.reject(values, fn {_uid, value} -> Map.delete(value, "module") == %{} end)}
      end

    refused = for {who, values} <- left, uid <- Map.keys(values), do: {who, uid}

    if refused == [] or (left == drafts and opts == []) do
      {ops, refused, lost ++ Enum.flat_map(left, &for_ever(Map.put(c, :rows, rows), &1, ops))}
    else
      with {ops, refused, more} <- put_back(c, left, rows, ops), do: {ops, refused, lost ++ more}
    end
  end

  # Ann's page is back late, with everybody's work from when it went away and what she
  # did that no session has heard of. The others went on from there in a session of
  # their own, or have saved there, or have left after that. Or somebody else has begun
  # one, who has opened the entry since.
  defp rejoin_problems(c, accounts, run) do
    others = if accounts == [:ann], do: [:bob], else: accounts -- [:ann]
    changes = fn state, accounts, ns -> Enum.reduce(ns, %{state | accounts: accounts, log: []}, &change(c, &1, &2)) end
    all = changes.(start(c, accounts), accounts, 1..5)
    how = Enum.at(~w(typed saved left fresh)a, rem(run, 4))
    begun = if how == :fresh, do: start(c, others), else: all

    {mine, unconfirmed} =
      Enum.reduce(6..7, {all, []}, fn n, {state, unconfirmed} ->
        now = changes.(state, [:ann], [n])
        {now, unconfirmed ++ for({_who, op} <- now.log, do: {"ann:#{n}", op})}
      end)

    mine = Map.merge(mine, %{unconfirmed: unconfirmed, confirmed: Ops.operation_ids(all.ops), had: all.ops})
    theirs = changes.(begun, others, 8..11)

    {:ok, page} = Agent.start_link(fn -> nil end)
    # A number could be a page of another test's, whose session would be ended here
    ref = EditSession.ref(Page, "new-#{Ecto.UUID.generate()}")
    seen = if how == :fresh, do: [], else: [{1, 5}]
    there = in_session(c, {page, ref}, begun.ops, theirs.log, {how, seen})

    # Hers as it goes in, and as it is on offer when the session never stands still for it
    found =
      with %{} <- there,
           do: Enum.flat_map(late(there, ref, mine), &rejoin_problems(there.c, {mine, theirs, how}, there, &1))

    if session = EditSession.whereis(ref), do: Process.exit(session, :kill)
    Agent.stop(page)
    for problem <- List.wrap(found), problem != :invalid, do: "back late (#{how}): #{problem}"
  end

  defp in_session(c, {page, ref}, begun, log, {how, seen}) do
    in_page = &Agent.get(page, fn _ -> &1.() end)
    base = Ops.from_entry_blocks(c.rows)
    opts = [user_id: :bob, form: :default] ++ if(seen != [], do: [seen: seen], else: [])
    {:ok, %{session: session, by: by}} = in_page.(fn -> EditSession.join(ref, :blocks, {base, begun}, opts) end)
    ops = for {{_who, op}, n} <- log |> Enum.reverse() |> Enum.with_index(1), do: {op, n}
    # The last of it comes as Ann's page has compared hers with what there was
    {ops, last} = if how in [:typed, :fresh] and length(ops) > 1, do: Enum.split(ops, -1), else: {ops, []}
    submit = fn ops -> in_page.(fn -> submit_all(session, ops) end) end
    submit.(ops)

    {:ok, %{state: state}} = in_page.(fn -> EditSession.fetch(session, :blocks, purpose: :save) end)

    if how in [:typed, :fresh] do
      state = Enum.reduce(last, state, fn {op, n}, state -> op_applied(state, op, EditSession.operation(by, n)) end)
      %{c: c, state: state, unsaved: state, last: fn -> submit.(last) end}
    else
      saved_in(c, state, store(c, state), {how, session, in_page})
    end
  end

  defp submit_all(session, ops), do: for({op, n} <- ops, do: EditSession.submit(session, :blocks, op, n))

  defp op_applied(state, op, operation) do
    case Ops.apply_op(state, op, operation) do
      {:ok, state} -> state
      _ -> state
    end
  end

  defp saved_in(c, unsaved, [_ | _] = rows, {how, session, in_page}) do
    saved = Ops.from_entry_blocks(rows)
    {:ok, _info} = in_page.(fn -> EditSession.rebase(session, :blocks, saved, :own_save) end)
    {:ok, %{state: state}} = EditSession.fetch(session, :blocks)
    c = %{c | rows: rows}

    if how == :left do
      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}
      %{c: c, state: saved, unsaved: unsaved}
    else
      %{c: c, state: state, unsaved: unsaved}
    end
  end

  defp saved_in(_c, _unsaved, not_stored, _how), do: not_stored

  # As `BlockField` comes back
  defp late(%{c: c} = there, ref, mine) do
    seen = [{1, 5}]

    opts = [
      user_id: :ann,
      form: :default,
      rebase: true,
      held_base: mine.base,
      seen: seen,
      confirmed: mine.confirmed,
      late: %{base: mine.base, saved?: c.rows != c.first_rows}
    ]

    {:ok, info} = EditSession.join(ref, :blocks, {Ops.from_entry_blocks(c.rows), mine.ops}, opts)
    copied = Enum.flat_map(info.rescues, & &1.uids)

    case info do
      %{late: %{seen: has, began: began}} ->
        joiner = %{
          account: {:ann, "default"},
          held: mine.ops,
          loaded: c.first_rows,
          confirmed: mine.had,
          pending: Enum.map(mine.unconfirmed, &elem(&1, 1)),
          seen: seen,
          apart: copied,
          aside?: false
        }

        now = %{state: info.state, rows: c.rows, seen: has, began: began}
        {[], aside} = LateWork.bring(%{joiner | aside?: true}, %{now | state: there.state})
        {left, at_once?} = write_late(info.session, {info.epoch, info.rev}, joiner, now, there[:last])
        {:ok, %{state: ops}} = EditSession.fetch(info.session, :blocks)
        # What came as hers went in is a change like any other while she is there
        since = if at_once?, do: Ops.changed(info.state, there.state), else: []

        [
          %{state: ops, left: left, elsewhere: copied, since: since, how: ""},
          %{state: there.state, left: aside, elsewhere: copied, since: [], how: "put aside, "}
        ]

      # Nobody has begun: everybody's comes with her
      _ ->
        [%{whole: info.state}]
    end
  end

  defp write_late(session, at, joiner, now, last) do
    {made, left} = LateWork.bring(joiner, now)
    if last, do: last.()
    ops = Enum.with_index(made, 1)

    case EditSession.submit_late(session, :blocks, at, ops) do
      :ok ->
        {left, last != nil}

      {:stale, %{epoch: epoch, rev: rev, state: state}} ->
        write_late(session, {epoch, rev}, joiner, %{now | state: state}, nil)
    end
  end

  defp rejoin_problems(c, {mine, _theirs, _how}, _there, %{whole: ops}),
    do: differ("everybody's", leaves(c, ops), mine.was)

  defp rejoin_problems(c, {mine, theirs, how}, %{state: before, unsaved: unsaved}, late) do
    pending = unconfirmed_parts(mine)
    deleted = for {_id, {:delete, uid}} <- mine.unconfirmed, do: uid

    values =
      %{c | rows: c.first_rows}
      |> work(mine, by_itself(c, mine, {before, how in [:typed, :saved]}), set_back: true)
      |> stored(:ann)
      |> Map.drop(late.elsewhere)
      |> beside_theirs(late.since)
      |> not_saved_since(c, pending)
      |> not_back_since(c, deleted)
      |> not_placed_since(unsaved, {how, pending})
      |> with_taken_out(pending)

    left = Map.merge(late.left, kept(c, theirs, unsaved, how), fn _uid, one, other -> Map.merge(one, other, &both/3) end)

    # A block she has put back holds what everybody had in it, and one of her own that
    # she took out with another is there when that is
    back = for {_id, {:restore, %{uids: uids}}} <- mine.unconfirmed, uid <- uids, do: uid
    new = for {_id, op} <- mine.unconfirmed, uid <- inserted(op), uid <- [uid | Ops.descendants(late.state, uid)], do: uid
    # and so does one of her own that she takes out
    out = for uid <- deleted, uid <- [uid | Ops.descendants(before, uid)], do: uid
    refs = {shown_blocks(%{c | rows: c.first_rows}, mine.ops), shown_blocks(c, late.state), lasting_names(c)}
    [followed, left] = for values <- [values, with_typed(left)], do: in_new_refs(values, refs)
    # What an op does is not always in a draft: an order is of blocks others have moved there
    done = with_fields(values, for({uid, at, value} <- pending, is_list(at), do: {uid, as_field(at, value)}))
    siblings = for {_id, op} <- mine.unconfirmed, uid <- siblings_of(op, before), do: uid

    found =
      over_unseen(c, {mine, theirs, how}, [before, late.state]) ++
        vanished(c, :ann, followed, left, late.state) ++
        disturbed(c, :ann, done, before, late.state, %{whole: back ++ new ++ out, placed: siblings, pending: pending})

    Enum.map(found, &"#{late.how}#{&1}")
  end

  # Without what a colleague has changed `since` she compared hers: what is in a block,
  # or where it is (`Ops.changed/2`)
  defp beside_theirs(values, since) do
    for {uid, value} <- values,
        value = if(uid in since, do: Map.take(value, ["place"]), else: value),
        value = if({:place, uid} in since, do: Map.delete(value, "place"), else: value),
        value != %{},
        into: %{},
        do: {uid, value}
  end

  defp inserted(op) when elem(op, 0) == :insert, do: [elem(op, 1)]
  defp inserted(op) when elem(op, 0) == :insert_child, do: [elem(op, 2)]
  defp inserted(_op), do: []

  # What the session has had of hers it keeps itself, also what a save was without
  defp kept(c, theirs, unsaved, how) when how in [:typed, :saved],
    do: %{c | rows: c.first_rows} |> work(theirs, unsaved) |> stored(:ann)

  defp kept(_c, _theirs, _unsaved, _how), do: %{}

  # An order has the blocks that were in it already too
  defp unconfirmed_parts(%{unconfirmed: unconfirmed, ops: ops}) do
    for {id, op} <- unconfirmed,
        {uid, part, _value} = change <-
          for({uid, path, value} <- values_set(op), do: {uid, within(path), value}) ++ placed_by(op),
        # and one that she takes out after it hasn't its place in the draft
        part != :place or not Ops.known?(ops, uid) or Enum.any?(Ops.marks(ops, uid)[:place] || [], &(&1.id == id)),
        do: change
  end

  # What the others have done since her page went away, which it hasn't shown her
  defp over_unseen(c, {mine, theirs, how}, there) do
    hers = for ops <- [mine.had, mine.ops], do: leaves(%{c | rows: c.first_rows}, ops)
    [seen, hers, was, now] = leaves = hers ++ for(ops <- there, do: leaves(c, ops))
    # Of two with one key she can have changed the other
    one_value = not_told_apart(%{c | rows: c.first_rows}, c.rows, was)

    for {{_uid, _address} = part, n} <- theirs.last,
        n >= 8,
        part not in one_value,
        was[part] not in [seen[part], now[part]],
        not merged?(part, [mine.saved | leaves]) and not alike?(was[part]),
        # With the session gone nothing says of a value that is stored as ever that
        # somebody has put it back
        how != :left or was[part] != mine.saved[part],
        do:
          "#{inspect(part)} is #{inspect(now[part])}, and #{inspect(was[part])} was there unseen, " <>
            "where she had #{inspect(seen[part])} and made #{inspect(hers[part])}"
  end

  # Rows that can't be told apart here are one value, and she can have changed another
  defp alike?(value), do: match?([%{} | _], value)

  # A list has what both did to it, as the doc of `Ops.merge_list/4` says. All of hers is
  # done again in a session that began without it.
  defp merged?({_uid, address} = part, leaves) do
    [saved, seen, hers, was, now] = for leaves <- leaves, do: List.wrap(leaves[part])
    merged = for from <- [seen, saved], do: merged(from, hers, was)
    listed?(part) and now in if(Enum.at(address, -2) in @read_sorted, do: Enum.map(merged, &Enum.sort/1), else: merged)
  end

  # Without what either took out, in the order she gave the rows there were, or that they
  # have by now when she moved none. Theirs go in first, and hers then.
  defp merged(seen, hers, was) do
    both = for row <- seen, row in hers, row in was, do: row
    in_order = fn rows -> Enum.filter(rows, &(&1 in both)) end
    rows = if in_order.(hers) == both, do: in_order.(was), else: in_order.(hers)
    Enum.reduce([was, hers], rows, fn list, rows -> beside_neighbours(list -- (seen -- both), rows) end)
  end

  # After the nearest row before it that is still there, or before the nearest after it, or last
  defp beside_neighbours(list, rows) do
    for {row, n} <- Enum.with_index(list), row not in rows, reduce: rows do
      rows ->
        {before, [_row | after_it]} = Enum.split(list, n)
        place = &Enum.find_index(rows, fn there -> there == &1 end)
        above = before |> Enum.reverse() |> Enum.find_value(place)
        below = Enum.find_value(after_it, place)
        List.insert_at(rows, if(above, do: above + 1, else: below || length(rows)), row)
    end
  end

  defp siblings_of({:reorder, _uids}, ops), do: ops.order
  defp siblings_of({:reorder_children, parent, _uids}, ops), do: Map.get(ops.child_order, parent, [])
  defp siblings_of(_op, _ops), do: []

  defp as_field(at, value) do
    at = Enum.map(at, &with({key, {name, value}} <- &1, do: [key, name, value]))

    if match?({:list, _was, _rows}, value),
      do: %{"at" => at, "was" => elem(value, 1), "value" => elem(value, 2)},
      else: %{"at" => at}
  end

  defp with_fields(values, fields) do
    for {uid, field} <- fields, reduce: values do
      values ->
        Map.update(values, uid, %{"fields" => [field]}, fn value ->
          Map.update(value, "fields", [field], &[field | &1])
        end)
    end
  end

  # With what was typed in an added ref by itself
  defp with_typed(values) do
    typed =
      for {uid, %{"fields" => fields}} <- values,
          %{"at" => at, "typed" => typed, "value" => value} <- fields,
          part <- typed,
          {:ok, value} <- [Ops.fetch_part(value, loaded(part))],
          do: {uid, %{"at" => at ++ part, "value" => value}}

    with_fields(values, typed)
  end

  # What was typed in a ref that somebody else had put there is in the one of its name
  defp in_new_refs(values, {had, blocks, names}) do
    Map.new(values, fn {uid, value} ->
      [had, refs] = for blocks <- [had, blocks], do: List.wrap((blocks[uid] || %{})["refs"])
      fields = Enum.map(value["fields"] || [], &in_new_ref(&1, had, refs, names))
      {uid, if(fields == [], do: value, else: Map.put(value, "fields", fields))}
    end)
  end

  defp in_new_ref(%{"at" => [["refs", field, name] | below]} = typed, had, refs, names) do
    # In a block she has moved they have no ids
    {"refs", lasting} = lasting({"refs", {field, name}}, names)
    name_of = &(Ops.find_item(had, &1) || %{})["name"]
    ref = name_of.({field, name}) || name_of.(lasting)
    twin = if ref && Ops.find_item(refs, {field, name}) == nil, do: Enum.find(refs, &(&1["name"] == ref))

    if twin != nil and (below != [] or typed["part"] == true) do
      {field, name} = Ops.row_key(twin, "refs")
      %{typed | "at" => [["refs", field, name] | below]}
    else
      typed
    end
  end

  defp in_new_ref(typed, _had, _refs, _names), do: typed

  defp placed_by(op) when elem(op, 0) in [:move, :move_to_parent], do: [{elem(op, 1), :place, nil}]
  defp placed_by({:reorder_children, _parent, uids}), do: for(uid <- uids, do: {uid, :place, nil})
  defp placed_by(_op), do: []

  defp within(path), do: path |> Authors.address() |> then(&if(match?(["block", _ | _], &1), do: tl(&1), else: &1))

  # A list a page has changed itself says which rows it has taken out, saved or not
  defp with_taken_out(values, pending) do
    for {uid, address, {:list, was, rows}} <- pending, values[uid]["fields"], reduce: values do
      values ->
        key = List.last(address)
        # One that isn't saved has nothing in a draft to say that it was taken out
        out =
          for %{"id" => id} = row <- was,
              id,
              not Enum.any?(rows, &Ops.same_row?(&1, row, key)),
              do: Ops.identity_only(row, key)

        update_in(values[uid]["fields"], &Enum.map(&1, fn field -> without(field, key, out) end))
    end
  end

  defp without(%{"was" => was, "at" => at} = field, key, out),
    do: if(List.last(at) == key, do: %{field | "was" => was ++ out}, else: field)

  defp without(field, _key, _out), do: field

  # What is typed in a ref that somebody has taken from its module again goes in the new one
  defp followed?({uid, [{"refs", _ref} | below]}, pending) do
    lists =
      for n <- 1..length(below)//1, {above, [{key, _name}]} <- [Enum.split(Enum.take(below, n), -1)], do: above ++ [key]

    Enum.any?(pending, fn {in_uid, part, _value} ->
      in_uid == uid and match?([{"refs", _other} | _], part) and
        (List.starts_with?(below, tl(part)) or tl(part) in lists)
    end)
  end

  defp followed?(_part, _pending), do: false

  defp both("fields", one, other), do: one ++ other
  defp both(_key, one, _other), do: one

  # What came with a new block or an added row that the session has had is there, or kept
  # with that. What she has typed in it by itself is hers.
  defp by_itself(c, %{ops: ops, confirmed: confirmed}, {there, had?}) do
    blocks = shown_blocks(c, there)

    authors =
      Map.new(ops.authors, fn {uid, marks} ->
        there? = fn
          :inserted -> is_map_key(blocks, uid)
          part -> Ops.fetch_part(blocks[uid], List.delete(part, "block")) != :error
        end

        new? = &(&1 == :inserted or (is_list(&1) and is_tuple(List.last(&1))))
        had? = fn by -> had? and Enum.any?(by, &(&1.author_id == :ann and &1.id in confirmed)) end
        {uid, Map.reject(marks, fn {part, by} -> new?.(part) and (there?.(part) or had?.(by)) end)}
      end)

    %{ops | authors: authors}
  end

  # A place somebody has given a block after her is saved
  defp not_placed_since(values, unsaved, {:saved, pending}) do
    Map.new(values, fn {uid, value} ->
      by = Map.get(Ops.marks(unsaved, uid), :place, [])
      others? = {uid, :place, nil} not in pending and Enum.any?(by, &(&1.author_id != :ann))
      {uid, if(others?, do: Map.delete(value, "place"), else: value)}
    end)
  end

  defp not_placed_since(values, _unsaved, _how), do: values

  # A save has gone through with it, or somebody has saved something else over it, but
  # for what no session had heard of
  defp not_saved_since(values, c, pending) do
    names = lasting_names(c)
    by_lasting = &if(is_list(&1), do: lasting_address(&1, names), else: &1)
    pending = for {uid, address, _value} <- pending ++ typed_in_lists(pending), do: {uid, by_lasting.(address)}
    saved = saved_otherwise(c)

    Map.new(values, fn {uid, value} ->
      hers? = fn %{"at" => at} ->
        at = by_lasting.(loaded(at))
        {uid, at} in pending or {uid, list_of(at)} in pending or not saved.(uid, at)
      end

      moved? = saved.(uid, :parent) and {uid, :place} not in pending
      value = if moved?, do: Map.delete(value, "place"), else: value
      {uid, if(value["fields"], do: Map.update!(value, "fields", &Enum.filter(&1, hers?)), else: value)}
    end)
  end

  # Whether what is at an address is saved with something else than her page was opened on
  defp saved_otherwise(c) do
    [was, now] = for rows <- [c.first_rows, c.rows], do: leaves(%{c | rows: rows}, Ops.from_entry_blocks(rows))
    since = for {part, _} <- Map.merge(was, now), was[part] != now[part], do: in_strings(part)

    fn
      uid, :parent ->
        {uid, :parent} in since

      uid, at ->
        there?(now, uid) != there?(was, uid) or
          Enum.any?(since, fn {in_uid, address} ->
            in_uid == uid and is_list(address) and List.starts_with?(address, at)
          end)
    end
  end

  defp list_of(at) do
    case List.pop_at(at, -1) do
      {{key, _name}, above} -> above ++ [key]
      _ -> nil
    end
  end

  # A list has the texts that were typed in its rows
  defp typed_in_lists(pending) do
    for {uid, address, {:list, had, rows}} <- pending,
        {key, above} = List.pop_at(address, -1),
        row <- rows,
        was = Enum.find(had, &Ops.same_row?(&1, row, key)),
        {field, value} <- row,
        was[field] != value,
        do: {uid, above ++ [{key, Ops.row_key(row, key)}, field], value}
  end

  # What she took out, and somebody has put back and saved with something else in it
  defp not_back_since(values, c, deleted) do
    base = Ops.from_entry_blocks(c.first_rows)

    [was, now] =
      for rows <- [c.first_rows, c.rows],
          do: Map.new(BlockIdentity.index(rows), fn {uid, b} -> {uid, Ops.block_params(b)} end)

    Map.new(values, fn {uid, value} ->
      out = uid |> Stream.iterate(&base.parents[&1]) |> Enum.take_while(&(&1 && values[&1]["removed"]))
      tree = for top <- Enum.take(out, -1), uid <- [top | Ops.descendants(base, top)], do: uid
      back? = not Enum.any?(out, &(&1 in deleted)) and Enum.any?(tree, &(now[&1] != nil and was[&1] != now[&1]))
      {uid, if(back?, do: Map.drop(value, ~w(removed in left)), else: value)}
    end)
  end

  # Without what is there as it is in the draft, by somebody else's unsaved work
  defp not_theirs(value, uid, who, c, {_blocks, names, ops} = there) do
    marks = ops |> Ops.marks(uid) |> Authors.from_block()
    others? = fn part -> marks[part] != nil and Enum.all?(marks[part], &(&1.author_id != who)) end
    there? = &(not_there(c, who, %{uid => &1}, %{}, there) == [])
    theirs = for {[_ | _] = address, _operations} <- marks, others?.(address), do: lasting_address(address, names)

    fields = Enum.reject(value["fields"] || [], &(their_field?(&1, theirs, names) and there?.(%{"fields" => [&1]})))
    value = if fields == [], do: Map.delete(value, "fields"), else: Map.put(value, "fields", fields)
    value = if others?.(:place) and there?.(Map.take(value, ["place"])), do: Map.delete(value, "place"), else: value
    if others?.(:removed), do: Map.drop(value, ~w(removed left in)), else: value
  end

  # What they have beside it is not of it
  defp their_field?(%{"at" => at} = field, theirs, names) do
    at = at |> loaded() |> lasting_address(names)
    in_value? = &(&1 == [] or raw_at(%{"value" => field["value"]}, ["value" | &1], names) != :error)
    Enum.any?(theirs, &(List.starts_with?(&1, at) and in_value?.(Enum.drop(&1, length(at)))))
  end

  defp lasting_address(address, names), do: Enum.map(address, &(&1 |> lasting(names) |> named()))

  # What a state has otherwise than the saved rows, by address
  # A save that stores all of it leaves nothing, and one whose context stores
  # nothing, or some of the blocks, leaves the rest.
  defp save_problems(c, state) do
    asked = changesets(c, state.ops)

    for {what, ops} <- [all: state.ops, nothing: state.base, some: some_of(state.ops)],
        stored = store(c, ops),
        stored != :invalid do
      left =
        Settlement.after_save(state.ops, %{before: c.rows, changesets: asked, returned: stored}, Ground.stored(stored))

      again = leaves(%{c | rows: stored}, made_again(stored, left, state.ops))
      [again, was] = for leaves <- [again, state.was], do: Map.drop(leaves, not_told_apart(c, stored, leaves))
      left = if what == :all, do: Enum.reject(left, &one_of_two?/1), else: []
      left = Enum.map(left, &"left when all is stored: #{inspect(&1, limit: 20)}")

      left ++
        differ("what is left when #{what} is stored", again, was) ++
        if(what == :all, do: more(c, state, stored), else: [])
    end
  end

  # Two with one key are one value in a block that has moved. It is stored, and by the name one
  # of them had nobody can tell: its editor gets it as what was in a row that is gone.
  defp one_of_two?({{:rows_out, _uid, rows}, _authors}),
    do: Enum.all?(rows, &match?({"vars", {"twin_id", _id}}, List.last(&1)))

  defp one_of_two?(_work), do: false

  # A draft that is offered after all of it was saved gives nothing more, but for
  # what was in rows that were taken out
  defp more(c, state, stored) do
    work = work(c, state, %{state.ops | row_bins: %{}})

    for who <- state.accounts,
        {uid, %{"inserted" => _} = value} <- stored(work, who, &(not Map.get(&1, :gone?, false))),
        {ops, refused} = Recovery.restore(%{uid => value}, stored, Ops.from_entry_blocks(stored)),
        ops = Enum.reject(ops, &lets_go_of_entry?(&1, stored)),
        {ops, refused} != {[], []},
        do: "saved, #{who}'s new #{uid} still gives #{inspect({ops, refused}, limit: 30)}"
  end

  # A save lets go of the entry of a link to an address
  defp lets_go_of_entry?({uid, {:set_field, uid, path, _value, _rev}}, rows) when is_list(path) do
    [{:at, "vars", name, _} | _] = Enum.filter(path, &match?({:at, "vars", _, _}, &1)) ++ [{:at, "vars", nil, []}]

    var =
      rows
      |> BlockIdentity.index()
      |> Map.fetch!(uid)
      |> rows(:vars)
      |> Enum.find(&(name && Ops.same_item?(%{"key" => &1.key}, name)))

    List.last(path) == "identifier_id" and var != nil and var.link_type == :url
  end

  defp lets_go_of_entry?(_op, _rows), do: false

  # Somebody has written the entry as it was after half of the changes, with new rows
  # for the blocks that were moved, and the drafts are put back on that
  defp saved_since_problems(c, state) do
    work = work(c, state, %{state.ops | row_bins: %{}})
    drafts = for who <- state.accounts, do: {who, stored(work, who, &(not Map.get(&1, :gone?, false)))}

    for [_ | _] = rows <- [store(c, state.half)],
        {_back, _refused, lost} = put_back(c, drafts, rows, Ops.from_entry_blocks(rows), unasked: true),
        lost <- lost,
        do: "on rows written since, #{lost}"
  end

  # A revision that is activated, or a definition, has written one of the blocks without
  # some of its rows, or a ref anew, or given a variable another key. Somebody had moved it,
  # and typed in it then. That is in the block, or its author's to have back, and the entry
  # can be saved.
  defp written_elsewhere_problems(c, state) do
    blocks = BlockIdentity.index(c.rows)
    move = move(c, state)
    uid = if move && blocks[elem(move, 1)], do: elem(move, 1), else: random(Map.keys(state.ops.diffs)) || "none"
    %{ops: ops} = state = moved_and_typed_in(c, state, uid, move)
    block = blocks[uid] || random(Map.values(blocks))

    {:error, problems} =
      Repo.transaction(fn ->
        for row <- rows(block, :table_rows) ++ rows(block, :refs) ++ rows(block, :vars),
            :rand.uniform(2) == 1,
            do: rewrite(row)

        there = %{c | rows: EditSession.saved_rows(Page, c.page.id).blocks}
        base = Ops.from_entry_blocks(there.rows)
        {carried, gone} = Settlement.again(ops, state.base, Ground.stored(there.rows))
        before = work(c, state, ops)
        after_it = work(there, %{state | base: base}, carried)

        entry = Map.put(Repo.get!(Page, c.page.id), :entry_blocks, there.rows)
        changeset = entry |> Changeset.change() |> Changeset.put_assoc(:entry_blocks, changesets(there, carried))
        if changeset.valid?, do: Repo.update!(changeset)

        Repo.rollback(for who <- state.accounts, lost <- lost_elsewhere(before, after_it, who, gone), do: lost)
      end)

    problems
  end

  # Somebody else has stored the same blocks and rows, as another working copy of a revision
  # does that brings them back, with some of it changed. What is in them by the same name is
  # the other side of a merge: what an editor has in them is theirs still. And it is theirs
  # to have back when the entry loses them again.
  defp stored_by_another_problems(c, state) do
    edit = fn n, ops ->
      op = draw(c, %{state | ops: ops}, :rand.uniform(12), "another #{n}")
      made = op && Ops.apply_op(ops, op, by(:dan, "another#{n}"))
      if match?({:ok, _}, made), do: elem(made, 1), else: ops
    end

    case store(c, Enum.reduce(1..40, state.ops, edit)) do
      [_ | _] = rows -> in_stored_rows_problems(c, %{c | rows: rows}, state)
      _ -> []
    end
  end

  defp in_stored_rows_problems(c, there, state) do
    base = Ops.from_entry_blocks(there.rows)
    {again, _gone} = Settlement.again(state.ops, state.base, Ground.stored(there.rows))
    {lost, gone} = Settlement.again(again, base, Ground.stored(c.rows))
    [stored, now, since] = [leaves(there, base), leaves(there, again), leaves(c, lost)]
    kept = work(c, state, lost)
    drafts = for who <- state.accounts, leaf <- kept |> stored(who) |> draft_leaves(), do: leaf
    not_told_apart = not_told_apart(c, there.rows, state.was)

    for {part, _who} <- state.owners,
        part not in not_told_apart and Enum.all?([state.was, stored], &has_rows?(&1, part)),
        was = state.was[part],
        # What the other write has stored of it was saved, and is nobody's since. A block that
        # is gone is brought back whole.
        {what, is} <- [
          {"is", now[part]},
          {"is, once gone again,",
           if(elem(part, 0) in gone or stored[part] == was or {part, was} in drafts, do: was, else: since[part])}
        ],
        is != was and not entry_of_url?(part, now),
        do: "stored by another, #{inspect(part)} #{what} #{inspect(is)}, not #{inspect(was)}"
  end

  defp moved_and_typed_in(c, state, uid, move) do
    who = random(state.accounts)

    for n <- 0..3, reduce: state do
      state ->
        op = if n == 0, do: move, else: Ops.known?(state.ops, uid) && edit(c, state, uid, "elsewhere #{n}")
        made = op && Ops.apply_op(state.ops, op, Authors.operation(who, :default, "elsewhere:#{n}"))
        if match?({:ok, _}, made), do: %{state | ops: elem(made, 1)}, else: state
    end
  end

  defp lost_elsewhere(before, after_it, who, gone) do
    has = after_it |> stored(who) |> draft_leaves()

    for {{uid, address} = part, value} <- before |> stored(who) |> draft_leaves(),
        uid not in gone,
        has[part] != value and not no_data?(address, value),
        do: "written elsewhere, #{who}'s #{inspect(part)} is #{inspect(has[part])}, not #{inspect(value)}"
  end

  defp rewrite(%Brando.Content.Ref{} = ref) do
    Repo.delete!(ref)
    Repo.insert!(struct!(Brando.Content.Ref, ref |> Map.take(~w(name data block_id sequence)a) |> Map.put(:uid, uid())))
  end

  defp rewrite(%Var{} = var), do: var |> Changeset.change(key: "renamed-#{var.id}") |> Repo.update!()
  defp rewrite(%TableRow{} = row), do: Repo.delete!(row)

  # A new block that was saved after half of the changes, by a save nobody heard
  # of, is made as it was left, or its draft is refused
  defp saved_early_problems(c, %{accounts: [who]} = state) do
    rows = with(:invalid <- store(c, state.half), do: [])
    there = Ops.from_entry_blocks(rows)

    for {uid, %{"inserted" => _} = value} <- stored(work(c, state, state.ops), who),
        Ops.known?(there, uid),
        {back, [], _lost} <- [put_back(c, [{who, %{uid => value}}], rows, there)],
        leaves = leaves(%{c | rows: rows}, back),
        [again, was] = for(leaves <- [leaves, state.was], do: leaves |> of_block(uid) |> refs_by_name()),
        do: differ("saved early, the new #{uid} is made again", again, was)
  end

  # A ref that was taken from the module again is in the one there was of its name
  defp refs_by_name(leaves) do
    for {{uid, address}, value} <- leaves, address != ["refs", :rows], into: %{} do
      case address do
        [{"refs", {_field, _id}} = ref | below] -> {{uid, [{"refs", leaves[{uid, [ref, "name"]}]} | below]}, value}
        _ -> {{uid, address}, value}
      end
    end
  end

  defp of_block(leaves, uid), do: Map.filter(leaves, fn {{at, address}, _value} -> at == uid and address != :parent end)

  defp some_of(ops) do
    for({uid, diff} <- ops.diffs, diff != %{}, :rand.uniform(2) == 1, do: uid)
    |> Enum.reduce(ops, fn uid, ops ->
      if ops.statuses[uid] == :inserted,
        do: ops |> Ops.apply_op({:delete, uid}) |> elem(1),
        else: %{ops | diffs: Map.delete(ops.diffs, uid)}
    end)
  end

  # A working copy, opened after half of the changes, has stored something else.
  # What was changed since is on what it stored, and the rest is as it stored it.
  defp replaced_problems(c, state) do
    case store(c, run(c, [:cat]).ops) do
      :invalid -> []
      rows -> replaced_problems(c, state, rows, div(@changes, 2))
    end
  end

  defp replaced_problems(c, state, rows, opened) do
    replaced = for who <- state.accounts, n <- 1..opened, do: "#{who}:#{n}"
    left = Settlement.unsaved(state.ops, replaced, state.base, Ground.stored(rows))
    there = %{c | rows: rows}

    [stored, now] =
      for ops <- [Ops.from_entry_blocks(rows), made_again(rows, left, state.ops)], do: leaves(there, ops)

    parts = [state.was, stored, state.last] |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    for part <- parts -- not_told_apart(c, rows, Map.merge(state.last, state.was)),
        comparable?(c, state, stored, part),
        expected <- [if(Map.get(state.last, part, 0) > opened, do: state.was[part], else: stored[part])],
        now[part] != expected and not entry_of_url?(part, now) and not started_since?(state, opened, part, now[part]),
        do: "on a copy's rows: #{inspect(part)} is #{inspect(now[part])}, not #{inspect(expected)}"
  end

  # A variable that was reset since can't have a text the copy stored in it
  defp started_since?(state, opened, {uid, [{"vars", _name} = var, "value"]}, "one"),
    do: Map.get(state.last, {uid, [var, "type"]}, 0) > opened

  # A gallery that was started since came with what it is for, which is as it was
  defp started_since?(state, opened, {uid, address} = part, value) when is_list(address) do
    {field, above} = List.pop_at(address, -1)

    field == "config_target" and value == state.was[part] and value == state.saved[part] and
      Map.get(state.last, {uid, above ++ ["gallery_objects", :rows]}, 0) > opened
  end

  defp started_since?(_state, _opened, _part, _value), do: false

  # A value of a block and rows that are there in all three. In a slot, a change
  # brings along the kind of data it was made in. A block that was put in one the
  # copy took out is a conflict of the session, and one the copy put in a block that
  # somebody has taken out since goes with that, as it does while both are open.
  defp comparable?(c, state, stored, {uid, address} = part) do
    parent = state.was[{uid, :parent}]

    Enum.all?([state.saved, state.was, stored], &has_rows?(&1, part)) and
      (c.kind != :media or "data" not in address) and (parent == :root or there?(stored, parent)) and
      Enum.all?(above(uid, stored), &there?(state.was, &1))
  end

  # A stored move gives a block new rows, and a change to one of two cells with
  # one key gives their row new cells. Which of two with one key was changed is
  # not known in them, and the change is not made again.
  defp not_told_apart(%{kind: kind} = c, rows, leaves) when kind in [:same_key, :same_cells] do
    moved = Ops.rewritten(Ops.from_entry_blocks(c.rows), Ops.from_entry_blocks(rows))
    kept = cells(rows)
    new = for {row, cells} <- cells(c.rows), Map.get(kept, row, cells) != cells, do: row

    for {{uid, address} = part, _value} <- leaves,
        uid in moved or cell_of?(new, uid, address),
        do: part
  end

  defp not_told_apart(_c, _rows, _leaves), do: []

  defp cell_of?(rows, uid, [{"table_rows", row} | _]), do: {uid, row} in rows
  defp cell_of?(_rows, _uid, _address), do: false

  defp cells(rows) do
    for {uid, block} <- BlockIdentity.index(rows), row <- rows(block, :table_rows), into: %{} do
      {{uid, {"sync_uid", row.sync_uid}}, Enum.map(row.vars, & &1.id)}
    end
  end

  # Whether the block and the rows a value is in are among `leaves`
  defp has_rows?(leaves, {uid, address} = part) when is_list(address) do
    there?(leaves, uid) and not listed?(part) and Enum.all?(rows_of(address), &is_map_key(leaves, {uid, &1}))
  end

  defp has_rows?(_leaves, _part), do: false

  defp rows_of(address), do: for(n <- 1..length(address), is_tuple(Enum.at(address, n - 1)), do: Enum.take(address, n))

  defp changesets(c, ops) do
    identities = BlockIdentity.index(c.rows)
    for uid <- ops.order, do: c |> root_changeset(ops, uid) |> BlockIdentity.keep_entry_block(identities)
  end

  defp root_changeset(c, ops, uid) do
    {:ok, params} = Ops.materialize_root(ops, uid)
    row = Enum.find(c.rows, %Page.Blocks{block: empty_block()}, &(&1.block.uid == uid))
    Page.Blocks.changeset(row, BlockField.fill_moved(params, c.rows, :system), :system, true)
  end

  # The rows as they are when a save has written `ops`
  defp store(c, ops) do
    entry = Map.put(Repo.get!(Page, c.page.id), :entry_blocks, c.rows)
    changeset = entry |> Changeset.change() |> Changeset.put_assoc(:entry_blocks, changesets(c, ops))

    if changeset.valid? do
      {:error, stored} =
        Repo.transaction(fn ->
          Repo.update!(changeset)
          Repo.rollback(EditSession.saved_rows(Page, c.page.id).blocks)
        end)

      stored
    else
      :invalid
    end
  end

  # What is in a block that is gone went with it, and what is in a row that is
  # gone is told by the list. Where a new block is comes with the block. One that
  # was put in a block that used to be in it has no place without the work of the
  # colleague who took that out of it.
  defp differ(what, one, other) do
    started? = started?(other)

    for {part, _} <- Map.merge(one, other), one[part] != other[part], not started?.(part) do
      "#{what}: #{inspect(part)} is #{inspect(one[part])}, not #{inspect(other[part])}"
    end
  end

  # Whether a part is what media of a kind starts with, in a slot it was picked for
  # without anything: that has no data, or this
  defp started?(leaves) do
    {kind, _count} = Process.get(:uids)
    leaves = if kind == :media, do: leaves, else: %{}
    data = for {{uid, [ref, "data", "data" | _]}, _value} <- leaves, uniq: true, do: {uid, ref}
    typed = for {{uid, [ref, "data", "type"]}, _value} <- leaves, do: {uid, ref}
    empty = typed -- data

    fn
      {uid, [ref, "data", "data" | _]} -> {uid, ref} in empty
      _part -> false
    end
  end

  defp listed?({_uid, address}), do: is_list(address) and List.last(address) == :rows
  defp there?(leaves, uid), do: is_map_key(leaves, {uid, :parent})

  defp shape?({_uid, :parent}), do: true
  defp shape?({_uid, address} = part), do: listed?(part) or Enum.any?(address, &(&1 in @shape))

  ## The field as values by address: `{uid, address}`, a row by its lasting name

  defp leaves(c, %Ops{} = state), do: state |> Settlement.snapshot(c.rows, Page.Blocks, :system) |> leaves_of(c)

  defp leaves_of(entry_blocks, c) do
    galleries = Map.merge(c.galleries, galleries(c.rows))
    # The one that is saved of two rows with one sync uid has that for itself
    left = for {uid, block} <- BlockIdentity.index(c.rows), [row] <- [same(rows(block, :table_rows))], do: {uid, row.id}
    left = Map.new(left)

    for %{"block" => block} <- entry_blocks,
        leaf <- block |> named_by_id(left) |> block_leaves(:root, galleries),
        into: %{},
        do: leaf
  end

  defp same(rows), do: Enum.filter(rows, &(&1.sync_uid == "same"))

  defp named_by_id(block, left) do
    named = &if(&1["sync_uid"] == "same", do: Map.put(&1, "id", &1["id"] || left[block["uid"]]), else: &1)

    block
    |> Map.replace_lazy("table_rows", &Enum.map(&1 || [], named))
    |> Map.replace_lazy("children", fn blocks -> Enum.map(blocks || [], &named_by_id(&1, left)) end)
  end

  defp block_leaves(%{"uid" => uid} = block, parent, galleries) do
    own = for {address, value} <- leaves_in(block, [], galleries), do: {{uid, address}, value}
    [{{uid, :parent}, parent} | own] ++ Enum.flat_map(block["children"] || [], &block_leaves(&1, uid, galleries))
  end

  # Which of two of one picture a caption is for follows from the gallery
  @not_values Ops.not_input() ++ ~w(rendered_html deleted_at placement)

  defp leaves_in(params, above, galleries) do
    params = if galleries, do: params |> with_gallery(galleries) |> GalleryObjectOverride.name_overrides(), else: params

    # A header has an id of its own, and a map its source
    params
    |> Map.drop(if(List.last(above) == "data", do: [], else: @not_values))
    |> Enum.flat_map(fn
      # In changes (without `galleries`) an empty value is one
      {key, value} when value in [nil, "", [], %{}] -> if galleries, do: [], else: [{above ++ [key], nil}]
      {key, [%{} | _] = rows} -> rows_in(rows, above ++ [key], key, galleries)
      {key, {tag, %{} = map}} when tag in [:merge, :replace] -> leaves_in(map, above ++ [key], galleries)
      {key, %{} = map} -> leaves_in(map, above ++ [key], galleries)
      # It is the variable's name
      {"key", _name} when is_map(galleries) -> []
      {key, value} -> [{above ++ [key], value}]
    end)
  end

  # Rows that can't be told apart are one value
  defp rows_in(rows, address, key, galleries) do
    names = names(rows, key, galleries)

    if nil in names or names != Enum.uniq(names) do
      [{address, Enum.map(rows, &(&1 |> leaves_in([], galleries) |> Map.new()))}]
    else
      above = Enum.drop(address, -1)
      in_rows = Enum.zip_with(rows, names, &[{[{key, &2}], true} | leaves_in(&1, [{key, &2}], galleries)])
      listed = if key in @read_sorted, do: Enum.sort(names), else: names
      [{address ++ [:rows], listed} | for({below, value} <- Enum.concat(in_rows), do: {above ++ below, value})]
    end
  end

  # A copy has a picture that was stored without a name as it is stored
  defp names(rows, "gallery_objects", %{}), do: Enum.map(rows, &{"uid", GalleryObject.name(&1)})
  # Two with one sync uid are each named by their ID
  defp names(rows, "table_rows", %{}) do
    for row <- rows,
        do: {"sync_uid", if(row["sync_uid"] == "same" and row["id"], do: "r#{row["id"]}", else: TableRow.name(row))}
  end

  defp names(rows, key, galleries) do
    fields = Map.get(@names, key, [])
    fields = if galleries, do: fields, else: ["id" | fields]
    names = for row <- rows, do: Enum.find_value(fields, &(row[&1] && {&1, row[&1]}))
    if galleries && key == "vars", do: numbered(names), else: names
  end

  # Two variables with one key are told apart by the names a save gives them
  defp numbered(names), do: VarGuard.own_keys(names, &elem(&1, 1), &put_elem(&1, 1, &2))

  # A gallery in a moved block is there by its id alone. One that was taken out
  # is there as none, beside the id it had.
  defp with_gallery(%{"gallery" => _} = params, _galleries), do: Map.delete(params, "gallery_id")

  defp with_gallery(%{"gallery_id" => id} = params, galleries)
       when is_map_key(galleries, id) and (is_map_key(params, "data") or is_map_key(params, "key")),
       do: params |> Map.delete("gallery_id") |> Map.put("gallery", galleries[id])

  defp with_gallery(%{"config" => _} = object, _galleries), do: Map.delete(object, "gallery_id")
  defp with_gallery(params, _galleries), do: params

  defp galleries(rows) do
    for %{block: block} <- rows,
        block <- tree(block),
        %{gallery: %Gallery{id: id} = gallery} <- rows(block, :refs) ++ rows(block, :vars),
        into: %{} do
      {id, Ops.snapshot(gallery)}
    end
  end

  # As the form gets the copy when its author asks for it back
  defp restored(c, blocks) do
    entry = Map.put(Repo.get!(Page, c.page.id), :entry_blocks, c.rows)

    draft = %{
      format_version: 1,
      schema_version: Brando.Blueprint.Snapshot.get_current_version(Page),
      base_fingerprint: Brando.Drafts.fingerprint(entry),
      payload: %{
        "main" => %{},
        "blocks" => %{"blocks" => blocks},
        "modules" => Brando.Drafts.Modules.manifest(%{"blocks" => blocks})
      }
    }

    {:ok, changeset, [], missing} = Brando.Drafts.Restore.prepare_copy(draft, entry, Page, c.user, [])
    assert missing == []

    changeset |> Changeset.get_assoc(:entry_blocks) |> Brando.Drafts.Params.snapshot() |> leaves_of(c)
  end

  ## The blocks of a state as the editor has them, by uid

  defp blocks(c, ops) do
    galleries =
      for {_uid, block} <- BlockIdentity.index(c.rows),
          %{gallery: %Gallery{id: id} = gallery} <- rows(block, :refs),
          into: %{},
          do: {id, gallery}

    for uid <- ops.order,
        block <- tree(Changeset.apply_changes(root_changeset(c, ops, uid)).block),
        into: %{},
        do: {block.uid, %{block | refs: Enum.map(rows(block, :refs), &with_gallery_shown(&1, galleries))}}
  end

  # A moved block has its gallery by the id alone, and its form what that holds
  # (`BlockField.show_galleries/2`)
  defp with_gallery_shown(%{id: nil, gallery: %Ecto.Association.NotLoaded{}, gallery_id: id} = ref, galleries)
       when is_map_key(galleries, id) do
    {:ok, gallery} = Brando.Galleries.unsaved_copy(galleries[id], id)
    %{ref | gallery: gallery}
  end

  defp with_gallery_shown(ref, _galleries), do: ref

  defp tree(block), do: [block | Enum.flat_map(rows(block, :children), &tree/1)]
  defp empty_block, do: %Block{vars: [], refs: [], table_rows: [], children: [], block_identifiers: []}

  # A new block's, as the picker makes it
  defp block_params(c, params),
    do: empty_block() |> Block.recursive_block_changeset(row_params(params, c, 0), :system) |> Ops.block_diff_params()

  ## Kinds of content: gives a block that holds it

  defp content(kind, c) when kind in ~w(text header html markdown svg map comment input)a do
    data =
      case kind do
        :html ->
          %{
            "text" => "saved {{ size }}",
            "params" => [%{"key" => "size", "label" => "Size", "type" => "text"}],
            "values" => %{"size" => "saved"}
          }

        :svg ->
          %{"code" => "<svg></svg>"}

        :map ->
          %{"embed_url" => "https://a.example", "source" => "gmaps"}

        :input ->
          %{"value" => "saved"}

        _ ->
          %{"text" => "saved"}
      end

    ref_block(c, to_string(kind), data)
  end

  defp content(:picture, c), do: ref_block(c, "picture", %{"title" => "saved"}, %{"image_id" => hd(c.images)})
  defp content(:video, c), do: ref_block(c, "video", %{"title" => "saved"}, %{"video_id" => hd(c.videos)})
  defp content(:file, c), do: ref_block(c, "file", %{"title" => "saved"}, %{"file_id" => hd(c.files)})

  defp content(:media, c) do
    data = %{available_blocks: ~w(picture video gallery svg file), template_picture: %{}, template_gallery: %{}}
    module = Fixtures.module!(c.user, "Media", "{% ref refs.it %}", refs: [ref("it", "media", data)])
    fn -> block(module, refs: [ref_params("it", "media", data)]) end
  end

  # One with a gallery and one that has none yet
  defp content(:gallery, c) do
    refs = [ref("it", "gallery"), ref("empty", "gallery")]
    module = Fixtures.module!(c.user, "Galleries", "{% ref refs.it %}{% ref refs.empty %}", refs: refs)
    fn -> block(module, refs: [album(Enum.take(c.images, 2)), ref_params("empty", "gallery", %{})]) end
  end

  # One image two times: its objects are not told apart by what they show
  defp content(:twice, c) do
    module = Fixtures.module!(c.user, "Twice", "{% ref refs.it %}", refs: [ref("it", "gallery")])
    fn -> block(module, refs: [album([hd(c.images) | Enum.take(c.images, 2)])]) end
  end

  # Texts from before they had names
  defp content(:old_captions, c) do
    module = Fixtures.module!(c.user, "Old", "{% ref refs.it %}", refs: [ref("it", "gallery")])
    without = fn rows -> Enum.map(rows, &Map.delete(&1, "uid")) end

    fn ->
      block(module,
        refs: [c.images |> Enum.take(2) |> album() |> update_in(~w(data data gallery_object_overrides), without)]
      )
    end
  end

  defp content(:text_var, c), do: var_block(c, "string", %{"value" => "saved"})
  defp content(:boolean_var, c), do: var_block(c, "boolean", %{"value_boolean" => true})
  defp content(:image_var, c), do: var_block(c, "image", %{"image_id" => hd(c.images)})
  defp content(:file_var, c), do: var_block(c, "file", %{"file_id" => hd(c.files)})
  defp content(:video_var, c), do: var_block(c, "video", %{"video_id" => hd(c.videos)})

  defp content(:select_var, c) do
    options = for value <- ~w(one two three), do: %{"label" => value, "value" => value}
    var_block(c, "select", %{"value" => "one", "options" => options})
  end

  defp content(:old_vars, c) do
    options = for value <- ~w(one two three), do: %{"label" => value, "value" => value}

    vars =
      for {key, value} <- [{"it", "one"}, {"other", "two"}],
          do: var(key, "select", %{"value" => value, "options" => options})

    module = Fixtures.module!(c.user, "Changed", "{{ it }}", vars: Enum.map(vars, &%{&1 | "value" => "one"}))
    fn -> block(module, vars: vars) end
  end

  defp content(:link_var, c),
    do: var_block(c, "link", %{"link_type" => "url", "value" => "https://a.example", "link_text" => "saved"})

  defp content(:gallery_var, c) do
    params = %{"config_target" => "default", "gallery_objects" => [%{"image_id" => hd(c.images)}]}
    {:ok, gallery} = Brando.Galleries.create_gallery(params, c.user)
    var_block(c, "gallery", %{"gallery_id" => gallery.id})
  end

  defp content(:same_key, c) do
    vars = for {key, text} <- [{"it__2", "one"}, {"it", "two"}], do: var(key, "string", %{"value" => "saved #{text}"})
    module = Fixtures.module!(c.user, "Two", "{{ it }}", vars: Enum.map(vars, &Map.delete(&1, "value")))
    fn -> block(module, vars: vars) end
  end

  defp content(:same_cells, c) do
    vars = for {key, text} <- [{"name__2", "one"}, {"name", "two"}], do: var(key, "string", %{"value" => "saved #{text}"})
    table(c, [string: "name__2", string: "name"], vars)
  end

  defp content(kind, c) when kind in [:table, :same_rows] do
    vars = [var("name", "string", %{"value" => "saved"}), var("photo", "image", %{"image_id" => hd(c.images)})]
    table(c, [string: "name", image: "photo"], vars)
  end

  defp content(:entries, c) do
    module = Fixtures.module!(c.user, "Entries", "{% for e in entries %}{{ e.title }}{% endfor %}", [])
    metas = %{"one" => %{"note" => "saved", "day" => "saved"}, "two" => %{"note" => "saved"}}
    fn -> block(module, block_identifiers: [%{"identifier_id" => hd(c.identifiers)}], identifier_metas: metas) end
  end

  defp content(:region, c) do
    module = Fixtures.module!(c.user, "Aside", "{% ref refs.it %}", refs: [ref("it", "blocks", %{module_set: "all"})])

    fn ->
      module
      |> block(refs: [ref_params("it", "blocks", %{"module_set" => "all"})])
      |> Map.put("children", [slot(c, uid(), "region")])
    end
  end

  defp content(:footnote, c) do
    notes = %{"footnotes" => true, "footnote_module_set" => "all"}
    module = Fixtures.module!(c.user, "Notes", "{% ref refs.it %}", refs: [ref("it", "text", notes)])

    fn ->
      note = uid()
      text = ~s(<p>saved<sup data-footnote-uid="#{note}">1</sup></p>)

      module
      |> block(refs: [ref_params("it", "text", Map.put(notes, "text", text))])
      |> Map.put("children", [slot(c, note, "footnote")])
    end
  end

  defp content(:fragment, c) do
    fragment = Factory.insert(:fragment, creator: c.user, title: "Embedded", rendered_blocks: "<p>Embedded</p>")
    fn -> %{"uid" => uid(), "type" => "fragment", "fragment_id" => fragment.id} end
  end

  defp content(:multi, c) do
    team = Fixtures.module!(c.user, "Team", "<section>{{ content }}</section>", multi: true)
    name = var("name", "string", %{})
    member = Fixtures.module!(c.user, "Member", "{{ name }}", parent_id: team.id, vars: [name])

    fn ->
      entries =
        for _ <- 1..2, do: member |> block(vars: [Map.put(name, "value", "saved")]) |> Map.put("type", "module_entry")

      team |> block(multi: true) |> Map.put("children", entries)
    end
  end

  defp content(:container, c), do: fn -> container([text_block(c, "saved"), container([text_block(c, "saved")])]) end

  # Three rows of `cells`, in a table of these columns
  defp table(c, columns, cells) do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: uid(), name: "People"})

    for {{type, key}, n} <- Enum.with_index(columns) do
      Repo.insert!(%Var{
        type: type,
        key: key,
        label: %{"en" => key},
        table_template_id: template.id,
        sequence: n
      })
    end

    module = Fixtures.module!(c.user, "People", "<table></table>", table_template_id: template.id)
    fn -> block(module, table_rows: for(_ <- 1..3, do: %{"sync_uid" => uid(), "vars" => in_sequence(cells)})) end
  end

  # The same in every run, for the same changes to be drawn
  defp uid do
    {kind, n} = Process.get(:uids)
    Process.put(:uids, {kind, n + 1})
    "#{kind}-#{n}"
  end

  defp ref(name, type, data \\ %{}), do: Fixtures.ref(name, %{type: type, data: data})
  defp ref_params(name, type, data), do: %{"uid" => uid(), "name" => name, "data" => %{"type" => type, "data" => data}}
  defp var(key, type, fields), do: Map.merge(%{"key" => key, "label" => key, "type" => type}, fields)
  defp in_sequence(rows), do: Enum.with_index(rows, &Map.put(&1, "sequence", &2))
  defp video, do: Factory.insert(:video, config_target: "default").id

  defp identifier(c) do
    page = Factory.insert(:page, creator: c.user, uri: "entry-#{System.unique_integer([:positive])}")
    {:ok, identifier} = Brando.Content.create_identifier(Page, page)
    identifier.id
  end

  defp file(c),
    do:
      Repo.insert!(%Brando.Files.File{filename: "cv.pdf", filesize: 1, config_target: "default", creator_id: c.user.id}).id

  defp block(module, fields) do
    fields =
      Map.new(fields, fn {key, value} -> {to_string(key), if(is_list(value), do: in_sequence(value), else: value)} end)

    Map.merge(%{"uid" => uid(), "type" => "module", "module_id" => module.id}, fields)
  end

  defp container(children), do: %{"uid" => uid(), "type" => "container", "children" => children}
  defp text_block(c, text), do: block(c.plain, refs: [ref_params("body", "text", %{"text" => text})])

  defp slot(c, uid, kind) do
    fields = %{"uid" => uid, "type" => "slot", "slot_kind" => kind, "slot_name" => "it", "slot_module_set" => "all"}
    Map.put(fields, "children", [text_block(c, "saved")])
  end

  defp ref_block(c, type, data, fields \\ %{}) do
    module = Fixtures.module!(c.user, type, "{% ref refs.it %}", refs: [ref("it", type)])
    fn -> block(module, refs: ["it" |> ref_params(type, data) |> Map.merge(fields)]) end
  end

  defp var_block(c, type, fields) do
    module = Fixtures.module!(c.user, type, "{{ it }}", vars: [var("it", type, Map.take(fields, ~w(link_type options)))])
    fn -> block(module, vars: [var("it", type, fields)]) end
  end

  defp album(images) do
    objects = in_sequence(for id <- images, do: %{"uid" => uid(), "image_id" => id})

    texts =
      for {id, n} <- Enum.with_index(images) do
        repeated? = Enum.count(images, &(&1 == id)) > 1

        %{
          "uid" => "image-#{id}-#{n}",
          "object_id" => to_string(id),
          "object_type" => "image",
          "placement" => if(repeated?, do: n),
          "title" => "saved"
        }
      end

    "it"
    |> ref_params("gallery", %{"gallery_object_overrides" => texts})
    |> Map.put("gallery", %{"config_target" => "default", "gallery_objects" => objects})
  end

  defp insert_root!(c, sequence, params) do
    block = %Block{} |> Block.recursive_block_changeset(row_params(params, c, sequence), c.user) |> Repo.insert!()
    Repo.insert!(%Page.Blocks{entry_id: c.page.id, block_id: block.id, sequence: sequence})
  end

  defp row_params(params, c, sequence) do
    children = params |> Map.get("children", []) |> Enum.with_index(&row_params(&1, c, &2))
    row = %{"creator_id" => c.user.id, "source" => to_string(Page.Blocks), "sequence" => sequence}
    row |> Map.merge(params) |> Map.put("children", children)
  end
end

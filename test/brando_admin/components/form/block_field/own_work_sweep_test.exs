defmodule BrandoAdmin.Components.Form.BlockField.OwnWorkSweepTest do
  # `OwnWork.of/3` over every kind of content a block can hold and every change
  # an editor can make to it, by up to three accounts in any order, in saved
  # blocks and in new ones. Each copy it gives is private to its account, and the
  # only record there is of what a save left out, so for every state:
  #
  #   * it never raises, and the copy can be read, shown and restored;
  #   * it holds every value the account was the last to change, every block it
  #     added, removed or moved, and every row it added. A row it removed is out
  #     of the copy when the account was the last to change which rows the list
  #     has: after another change to that, the list is as it is saved;
  #   * it holds nothing somebody else did, whatever kind of value it is, except
  #     what says which row or block something is in and what kind that is;
  #   * the copies together have everything, and so have the drafts the session
  #     stores of them, whoever puts theirs back first. What was in a block, or
  #     in a row of one, when somebody took it out is in the others' drafts, as if
  #     it were there, and comes back with it or is refused;
  #   * a new block that was saved since is made as its draft has it, or refused;
  #   * what a save leaves is all of it, less what was stored, also when that is
  #     some of the blocks, or a working copy with changes of its own.
  #
  # Who changed what last is kept here apart from `Ops`: by comparing the whole
  # field before and after each change. The changes are drawn by a fixed seed;
  # `SWEEP=50` draws more.
  use Brando.ConnCase, async: true

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.BlockIdentity
  alias Brando.Content.TableRow
  alias Brando.EditSession
  alias Brando.Factory
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.Villain.Blocks
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.OwnWork
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias Ecto.Changeset

  @kinds ~w(text header html markdown svg map comment input picture video file media gallery twice old_captions
            text_var select_var boolean_var link_var image_var file_var video_var gallery_var same_key
            table same_cells entries region footnote fragment multi container)a

  # Galleries and slots for media hold the most that two can do together
  @runs String.to_integer(System.get_env("SWEEP", "8"))
  @more_runs [gallery: 5, media: 3]
  @changes 9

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
    %{blocks: rows} = EditSession.saved_rows(Page, page.id)
    {:ok, Map.merge(c, %{rows: rows, galleries: galleries(rows)})}
  end

  for kind <- @kinds do
    @tag kind: kind
    test "#{kind}: each account's copy has its own work, all of it and nothing else", c do
      problems =
        for run <- 1..(@runs * Keyword.get(@more_runs, c.kind, 1)) do
          :rand.seed(:exsss, {:erlang.phash2(c.kind), run, 4})
          problems(c, run(c, accounts(run)), run)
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
    base = Ops.from_entry_blocks(c.rows)
    was = leaves(c, base)

    start = %{
      ops: base,
      base: base,
      was: was,
      saved: was,
      owners: %{},
      touched: %{},
      last: %{},
      moves: [],
      binned: %{},
      rows_lost: [],
      twice: %{},
      half: base,
      log: [],
      accounts: accounts
    }

    Enum.reduce(1..@changes, start, fn n, state ->
      state = change(c, n, state)
      if n == div(@changes, 2), do: %{state | half: state.ops}, else: state
    end)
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
        has = before |> stored(other) |> draft_leaves(),
        left = now |> stored(other) |> draft_leaves() |> by_ref_name(ops),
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
        # Without a row of theirs in it, a list in a new block says nothing
        value not in [nil, []] or address not in [["refs"], ["vars"], ["table_rows"]],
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

  defp plain(value) when value in ["", [], %{}], do: nil
  defp plain(value) when is_atom(value) and not is_boolean(value) and value != nil, do: to_string(value)
  defp plain(value), do: value

  defp loaded(at), do: Enum.map(at, &with([key, name, value] <- &1, do: {key, {name, value}}))

  defp moved(op, was, now) when elem(op, 0) == :move,
    do: [{elem(op, 1), Ops.neighbours(was.order, elem(op, 1)), Ops.neighbours(now.order, elem(op, 1))}]

  defp moved(_op, _was, _now), do: []

  defp changed(state, now, ops, {who, n}, op, both?) do
    parts = changed_parts(state, now, op)
    owners = state |> owners(parts, who, both?) |> Map.merge(came_apart(state, now))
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
    touched = for part <- parts, into: state.touched, do: {part, MapSet.put(state.touched[part] || MapSet.new(), who)}
    twice = for {{_uid, address} = part, rows} <- now, pictures?(address), into: state.twice, do: {part, used_twice(rows)}
    %{state | ops: ops, was: now, owners: owners, touched: touched, last: last, binned: binned, twice: twice}
  end

  defp owners(state, parts, who, both?) do
    Enum.reduce(parts, state.owners, fn part, owners ->
      before = if both? and state.was[part] != nil, do: Map.get(owners, part, MapSet.new()), else: MapSet.new()
      Map.put(owners, part, MapSet.put(before, who))
    end)
  end

  defp changed_parts(state, now, op) do
    for {part, _} <- Map.merge(state.was, now),
        state.was[part] != now[part],
        not hidden?(op, part),
        # What is in the pictures is as it was when only the list has another shape
        not other_shape?(part, state.was, now) or List.last(elem(part, 1)) in [:rows, "gallery_objects"],
        part <- [part | same_list(part)],
        uniq: true,
        do: part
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

  # The pictures that were one value are whose that was once they are rows
  defp came_apart(state, now) do
    for {{uid, [_ | _] = address} = part, _} <- now,
        other_shape?(part, state.was, now),
        {above, [{"gallery_objects", _} | _]} <- [Enum.split_while(address, &(not match?({"gallery_objects", _}, &1)))],
        owners = state.owners[{uid, above ++ ["gallery_objects"]}],
        into: %{},
        do: {part, owners}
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

  # An op names a saved row by its id, and the list a row is in by its key alone
  defp same_step?({{key, {"id", _}}, {key, _name}}), do: true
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
    if moves != [] and :rand.uniform(2) == 1,
      do: with({uid, from, to} <- random(moves), do: {:move, uid, from, to}),
      else: {:move, random(ops.order), position(ops.order)}
  end

  defp draw(c, state, n, _tag) when n in [16, 17], do: move(c, state)
  defp draw(_c, state, 18, _tag), do: {:delete, some_block(state)}

  defp draw(c, state, 19, _tag),
    do: with(uid when uid != nil <- random(containers(c, state)), do: {:reorder_children, uid, shuffled(state, uid)})

  defp draw(_c, state, 20, _tag),
    do: with({_uid, snapshot} <- random(Map.to_list(state.ops.bins)), do: {:restore, snapshot})

  # Often the one that was changed last: that is where two accounts meet
  defp some_block(%{ops: ops, log: log}) do
    last = with [{_who, op} | _] <- log, do: List.last(Ops.op_uids(op))
    if Ops.known?(ops, last) and :rand.uniform(2) == 1, do: last, else: random(Map.keys(ops.statuses))
  end

  defp random([]), do: nil
  defp random(list), do: Enum.random(list)
  defp shuffled(state, uid), do: state.ops.child_order |> Map.get(uid, []) |> Enum.shuffle()

  defp containers(c, state), do: for({uid, %{type: :container}} <- blocks(c, state.ops), do: uid)

  # A change to one value, as the form's `validate` gives it
  defp edit(c, state, uid, tag) do
    with %Block{} = block <- blocks(c, state.ops)[uid],
         values = values(block),
         path when path != nil <- random(Enum.filter(values, &(length(&1) > :rand.uniform(4)))) || random(values),
         do: sent(state, block, update(block, path, &another(&1, &2, &3, tag, c)))
  end

  defp rows_edit(c, state, uid, tag) do
    with %Block{} = block <- blocks(c, state.ops)[uid],
         {path, change} <- random(lists(c, block, tag)),
         do: sent(state, block, update(block, path, change))
  end

  defp sent(%{ops: ops}, %{uid: uid} = before, now) do
    wrap = if uid in ops.order, do: &%Page.Blocks{block: &1}, else: & &1
    now = with_named_captions(now, before)

    case Ops.field_op(Changeset.change(wrap.(before)), Changeset.change(wrap.(now)), uid) do
      {:ok, op} -> op
      :error -> flunk("could not compare #{inspect(before)} and #{inspect(now)}")
    end
  end

  # The form names captions that were stored without a name by their pictures, when
  # one of them changes
  defp with_named_captions(%{refs: [_ | _] = refs} = now, before) do
    name = fn caption, gallery ->
      picture = Enum.find(rows(gallery || %{}, :gallery_objects), &(to_string(&1.image_id) == caption.object_id))
      %{caption | uid: caption.uid || GalleryObjectOverride.object_uid(picture || %{image_id: caption.object_id})}
    end

    refs =
      for ref <- refs do
        case ref do
          %{data: %{type: "gallery", data: %{gallery_object_overrides: [_ | _] = captions}}} ->
            same? = Enum.any?(before.refs, &match?(%{data: %{data: %{gallery_object_overrides: ^captions}}}, &1))

            if same?,
              do: ref,
              else: put_in(ref.data.data.gallery_object_overrides, Enum.map(captions, &name.(&1, ref.gallery)))

          _ ->
            ref
        end
      end

    %{now | refs: refs}
  end

  defp with_named_captions(now, _before), do: now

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

  # A block dragged from one container to another, as `BlockField` sends it
  defp move(c, state) do
    containers = containers(c, state)
    ops = state.ops

    with uid when uid != nil <- random(for({uid, parent} <- ops.parents, parent in containers, do: uid)),
         to when to != nil <- random(containers -- [ops.parents[uid], uid | Ops.descendants(ops, uid)]) do
      block = Map.get(BlockIdentity.index(c.rows), uid, empty_block())
      {:move_to_parent, uid, to, position(Map.get(ops.child_order, to, [])), Ops.saved_names(block)}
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
      for(path <- data_values(type, data), do: [:data, :data | path])
  end

  # What a region takes is its module's to say
  defp data_values(type, data) when data == nil or type == "blocks", do: []

  defp data_values(type, %schema{} = data) do
    fields = schema.__schema__(:fields) -- (schema.__schema__(:embeds) ++ [:gallery])
    fields = if type == "html", do: fields -- [:values], else: fields

    for(field <- fields, do: [field]) ++
      if type == "gallery",
        do: each(data, :gallery_object_overrides, fn _ -> [[:title], [:alt]] end),
        else: []
  end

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
  defp another(%Brando.Content.Var{type: :select}, :value, value, _tag, _c), do: random(~w(one two three) -- [value])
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

  defp of_type(_text, _field, _value, tag), do: if(:rand.uniform(6) == 1, do: nil, else: tag)

  # The lists of a block, each with something to do to its rows
  defp lists(c, block, tag) do
    List.flatten([
      variables(block),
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
      reordered([at, :gallery, :gallery_objects], fn -> %GalleryObject{image_id: Enum.random(c.images), config: %{}} end),
      {[at], &%{&1 | gallery: nil, gallery_id: nil}}
    ]
  end

  defp captions(c, at, ref, tag) do
    [
      reordered([at, :data, :data, :gallery_object_overrides], fn -> caption(c, tag) end),
      if(match?(%Gallery{}, ref.gallery), do: [], else: {[at], &%{&1 | gallery: gallery(c)}})
    ]
  end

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

  defp gallery(c),
    do: %Gallery{config_target: "default", gallery_objects: [%GalleryObject{image_id: hd(c.images), config: %{}}]}

  defp caption(c, tag) do
    id = to_string(Enum.random(c.images))
    %GalleryObjectOverride{uid: uid(), object_id: id, object_type: :image, title: tag, use_default_title: false}
  end

  ## What has to hold

  # What says which row or block something is in, where that is, and of what kind
  @shape ~w(type name label key module_id container_id fragment_id multi slot_kind slot_name slot_module_set
            object_id object_type placement)

  # Every way `state` is wrong, with the changes that led to it
  defp problems(c, state, run) do
    left = Settlement.after_copy(state.ops, [], state.base, c.rows)
    again = Settlement.state(c.rows, left)
    copies = for who <- state.accounts, do: {who, Settlement.state(c.rows, OwnWork.of(left, c.rows, who))}

    found = [
      differ("the session's work made again", leaves(c, again), state.was),
      for({who, copy} <- copies, do: copy_problems(c, state, who, copy)),
      together_problems(c, state, again, Enum.map(copies, &elem(&1, 1))),
      draft_problems(c, state),
      taken_out_problems(c, state),
      state.rows_lost,
      rows_again_problems(c, state),
      rows_out_problems(c, state),
      two_added_problems(c, state),
      if(rem(run, 4) == 0, do: save_problems(c, state), else: []),
      if(rem(run, 4) == 2, do: replaced_problems(c, state), else: []),
      if(length(state.accounts) == 1, do: saved_early_problems(c, state), else: [])
    ]

    changes = state.log |> Enum.reverse() |> Enum.map(&inspect(&1, limit: 12, printable_limit: 200))
    for problem <- List.flatten(found), problem != nil, do: {problem, changes}
  end

  defp copy_problems(c, state, who, copied) do
    copy = leaves(c, copied)
    own? = fn part -> who in Map.get(state.owners, part, []) end

    lacks =
      for {part, _owners} <- state.owners,
          own?.(part),
          not shared_pictures?(state, part) and not other_shape?(part, copy, state.was),
          not slot?(state.was, part),
          expected?(part, state, own?),
          [now, there] =
            for(rows <- [expected(part, state.was[part], state, own?), copy[part]], do: told_apart(state, part, rows)),
          there != now and not entry_of_url?(part, copy),
          do: "#{who} changed #{inspect(part)} to #{inspect(now)}, not #{inspect(there)}"

    gone =
      for {{uid, :parent}, _} <- state.saved, there?(state.was, uid), not there?(copy, uid), do: "#{who} loses #{uid}"

    alone = if state.accounts == [who], do: differ("#{who} is the only editor", copy, state.was), else: []
    restored = restored(c, Settlement.snapshot(copied, c.rows, Page.Blocks, :system))
    # The module's own refs and variables are added where a copy has none
    lost = for {part, value} <- copy, restored[part] != value, not listed?(part), do: {part, value, restored[part]}
    lost = Enum.map(lost, &"#{who}'s copy is restored without #{inspect(&1)}")
    [lacks, leaks(c, state, who, copied), gone, alone, lost]
  end

  # A gallery with an image twice is one value here, and more than one account has
  # changed it. Saved, its pictures have ids, and each copy has the texts its own
  # account gave them (BlockField.OwnWorkTest).
  defp shared_pictures?(state, {_uid, address} = part), do: pictures?(address) and touched_by(state, part) > 1

  # When one of two that showed the same is gone again, nothing here says which: the
  # names of the pictures without that image
  defp told_apart(state, {uid, address} = part, names) do
    alike = if listed?(part), do: state.twice[{uid, Enum.drop(address, -1)}]
    if alike && names, do: filled(names -- alike), else: names
  end

  defp used_twice(rows) do
    names = pictures(rows)
    Enum.uniq(names -- Enum.uniq(names))
  end

  defp touched_by(state, {uid, address}) do
    above = Enum.drop(address, -1)
    by = for {{^uid, part}, by} <- state.touched, part == address or in_pictures?(part, above), who <- by, do: who
    by |> Enum.uniq() |> length()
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

  # What is not the account's own is as it is saved or, in a block or a row that
  # isn't, as it is when nobody has given it a value
  defp leaks(c, state, who, copied, came_along? \\ fn _part, _value -> false end) do
    own? = fn part -> who in Map.get(state.owners, part, []) end
    [copy, saved, bare] = for ops <- [copied, Ops.from_entry_blocks(c.rows), bare(copied)], do: leaves(c, ops)

    leaked =
      for {part, value} <- copy,
          not own?.(part) and not own?.(told_by(part)) and not shape?(part),
          not shared_pictures?(state, part) and not other_shape?(part, copy, state.was),
          value not in [saved[part], bare[part]] and not came_along?.(part, value),
          do: "#{who} gets #{inspect(part)}: #{inspect(value)}"

    # In a gallery that is one value, a text says who typed it
    texts =
      for {part, [%{} | _] = rows} <- copy,
          shared_pictures?(state, part),
          text <- Enum.flat_map(rows, &Map.values/1),
          other <- state.accounts -- [who],
          is_binary(text) and String.starts_with?(text, "#{other}! "),
          do: "#{who} gets #{inspect(part)}: #{inspect(text)}"

    leaked ++ texts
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

  # Both copies on the saved rows, whichever comes first: neither has another
  # value for what the other changed
  defp together_problems(c, state, again, copies) do
    whole = changes(c, again)

    for copies <- [copies, Enum.reverse(copies)],
        both = Enum.reduce(copies, %{}, &Map.merge(&2, changes(c, &1))),
        {{uid, address} = part, value} <- whole,
        there?(state.was, uid) and not listed?(part) and not pictures?(address) and both[part] != value,
        do: "together: #{inspect(part)} is #{inspect(both[part])}, not #{inspect(value)}"
  end

  # What each account has stored, put back on the saved rows by one after the
  # other. What waits for a colleague's block is put back when that is there.
  # One editor's blocks stand where they stood. Two who moved blocks about can
  # have them in another order.
  defp draft_problems(c, state) do
    work = work(c, state, %{state.ops | row_bins: %{}})
    drafts = for who <- state.accounts, do: {who, stored(work, who, &(not Map.get(&1, :gone?, false)))}

    for drafts <- Enum.uniq([drafts, Enum.reverse(drafts)]) do
      what = "the drafts of #{Enum.map_join(drafts, ", then ", &elem(&1, 0))}"
      # As when their pages are back, and then what is left when they ask for it
      {back, refused, lost} = put_back(c, drafts, c.rows, state.base, unasked: true)
      moved? = length(drafts) == 1 and places(back) != places(state.ops)

      [
        differ(what, leaves(c, back), state.was),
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
        rows == Enum.uniq_by(rows, &Ops.lasting_name(&1, List.last(path))),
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

  # Somebody puts two rows in a list, and somebody else takes one out, whose list it
  # is then. A variable is the module's, and there is one of each
  # (BlockField.RecoveryTest)
  defp two_added_problems(c, %{ops: ops} = state) do
    lists =
      for {uid, block} <- shown_blocks(c, ops),
          {path, [_ | _] = rows, new} <- lists_of(c, block),
          do: {uid, path, rows, new}

    with {uid, path, rows, new} <- random(lists) do
      author = random(state.accounts)
      remover = random([:dan | state.accounts] -- [author])
      [one, two] = for n <- 1..2, do: new.(n)
      path = if uid in ops.order, do: ["block" | path], else: path
      set = &{:set_field, uid, path, {:list, &1, &2}, nil}
      {:ok, ops} = Ops.apply_op(ops, set.(rows, rows ++ [one, two]), by(author, "added"))
      {:ok, ops} = Ops.apply_op(ops, set.(rows ++ [one, two], rows ++ [two]), by(remover, "taken"))
      rows_out_problems(c, %{state | ops: ops})
    end
  end

  defp lists_of(c, block) do
    copy = fn row, n, new ->
      row |> Map.merge(%{"id" => nil}) |> Map.merge(Map.new(new, fn {key, name} -> {key, "#{name}-#{n}"} end))
    end

    refs = block["refs"] || []

    in_gallery =
      for %{"data" => %{"type" => "gallery", "data" => %{}}, "gallery" => %{"gallery_objects" => pictures}} = ref <- refs do
        at = {:at, "refs", Ops.row_key(ref, "refs"), []}
        images = c.images -- Enum.map(pictures, & &1["image_id"])
        captions = ref["data"]["data"]["gallery_object_overrides"]

        [
          if(length(images) > 1,
            do:
              {[at, {:map, "gallery", ref["gallery"]}, "gallery_objects"], pictures,
               &%{"image_id" => Enum.at(images, &1 - 1), "config" => %{"alt" => "new"}}}
          ),
          {[at, {:map, "data", ref["data"]}, "data", "gallery_object_overrides"], captions,
           &copy.(hd(captions), &1, %{"uid" => "new", "title" => "new"})}
        ]
      end

    rows = block["table_rows"] || []

    cells =
      for row <- Enum.take(rows, 1),
          var <- row["vars"],
          do: Map.merge(var, %{"id" => nil, "table_row_id" => nil, "value" => "new"})

    [
      {["table_rows"], rows, &copy.(%{"vars" => cells}, &1, %{"sync_uid" => "new"})},
      {["refs"], refs, &copy.(Map.drop(hd(refs), ["gallery", "gallery_id"]), &1, %{"uid" => "new", "name" => "new"})}
      | in_gallery |> List.flatten() |> Enum.reject(&is_nil/1)
    ]
  end

  # After a restore, all of a draft is in the field or still on offer (`left`)
  defp vanished(c, who, values, left, back) do
    blocks = shown_blocks(c, back)
    offered = draft_leaves(left)
    names = saved_names(c.rows)

    values_lost =
      for {{uid, address} = part, value} <- draft_leaves(values),
          not is_map_key(offered, part) and not typed_since?(address, values[uid], blocks[uid]),
          address = in_shown(address, values[uid], blocks[uid]),
          there = value_at(blocks[uid], address, names),
          there != {:ok, value} and {there, value} != {:error, nil} and not no_data?(address, value),
          not cell_of_two?(c, there, address) and not gallery_there?(blocks[uid], address),
          do: "#{who}'s #{inspect(part)} is #{inspect(there)}, and #{inspect(value)} is not on offer"

    structure_lost =
      for {uid, value} <- values,
          left[uid] == nil or Map.drop(left[uid], ["module", "fields"]) == %{},
          lost <- structure_lost(value, uid, back),
          do: "#{who}'s #{uid} #{lost}, and that is not on offer"

    values_lost ++ structure_lost
  end

  defp structure_lost(%{"inserted" => _} = value, uid, back), do: moved_from(value, uid, back)
  defp structure_lost(%{"removed" => true}, uid, back), do: if(Ops.known?(back, uid), do: ["is there"], else: [])
  defp structure_lost(%{"place" => place}, uid, back), do: moved_from(place, uid, back)
  defp structure_lost(_value, _uid, _back), do: []

  defp moved_from(%{"parent" => parent}, uid, back) do
    there? = Ops.known?(back, uid) and back.parents[uid] == parent
    if there?, do: [], else: ["is not in #{inspect(parent)}"]
  end

  defp shown_blocks(c, ops) do
    for block <- ops |> Settlement.snapshot(c.rows, Page.Blocks, :system) |> Enum.map(& &1["block"]),
        block <- shown_tree(block),
        into: %{},
        do: {block["uid"], Map.replace_lazy(block, "refs", &Enum.map(&1 || [], fn ref -> named_captions(ref) end))}
  end

  defp named_captions(%{"data" => %{"data" => %{"gallery_object_overrides" => [_ | _] = captions}}} = ref) do
    objects = (ref["gallery"] || %{})["gallery_objects"] || []
    put_in(ref["data"]["data"]["gallery_object_overrides"], GalleryObjectOverride.with_uids(captions, objects))
  end

  defp named_captions(ref), do: ref

  defp shown_tree(block), do: [block | Enum.flat_map(block["children"] || [], &shown_tree/1)]

  # Of two with one key it is not known which is which once their block has moved
  defp cell_of_two?(c, there, address),
    do: c.kind in [:same_cells, :same_key] and there != :error and Enum.any?(address, &match?({"vars", {"id", _}}, &1))

  # The id of a gallery that is there itself says nothing
  defp gallery_there?(block, address) do
    {field, ref} = List.pop_at(address, -1)
    field == "gallery_id" and match?({:ok, %{}}, value_at(block, ref ++ ["gallery"], %{}))
  end

  # What was typed in a saved ref, and again in one that took its place
  defp typed_since?([{"refs", {"id", _}} | below] = address, %{"fields" => fields}, %{} = block) do
    Enum.any?(fields, fn %{"at" => at} = field ->
      match?([{"refs", {"uid", _}}], loaded(at)) and Enum.any?(field["typed"], &(loaded(&1) == below)) and
        in_shown(loaded(at) ++ below, %{"fields" => [field]}, block) == address
    end)
  end

  defp typed_since?(_address, _value, _block), do: false

  # In a block that has moved a row is there without its id
  defp value_at(nil, _address, _names), do: :error

  defp value_at(block, address, names) do
    addresses = [address, Enum.map(address, &Map.get(names, &1, &1))]

    # A caption is named by its uid, or by its image as in the leaves (`names/3`)
    by_image = &{"uid", with([{"uid", name}] <- names([&1], "gallery_object_overrides", nil), do: name)}

    Enum.find_value(addresses, :error, fn address ->
      with [{"gallery_object_overrides", name}] <- for({"gallery_object_overrides", _} = step <- address, do: step),
           {above, [_ | below]} = Enum.split_while(address, &(not match?({"gallery_object_overrides", _}, &1))),
           {:ok, captions} when is_list(captions) <- Ops.fetch_part(block, above ++ ["gallery_object_overrides"]),
           %{} = caption <- Enum.find(captions, &({"uid", &1["uid"]} == name or by_image.(&1) == name)),
           {:ok, value} <- Ops.fetch_part(caption, below) do
        {:ok, plain(value)}
      else
        [] -> with({:ok, value} <- Ops.fetch_part(block, address), do: {:ok, plain(value)}, else: (_ -> nil))
        _ -> nil
      end
    end)
  end

  defp saved_names(rows) do
    for {_uid, block} <- BlockIdentity.index(rows),
        {key, field, list} <- [
          {"refs", :uid, rows(block, :refs)},
          {"vars", :key, rows(block, :vars) ++ Enum.flat_map(rows(block, :table_rows), & &1.vars)},
          {"table_rows", :sync_uid, rows(block, :table_rows)},
          {"gallery_objects", :image_id,
           for(%{gallery: %Gallery{} = gallery} <- rows(block, :refs), do: gallery.gallery_objects)}
        ],
        row <- List.flatten(list),
        into: %{},
        do: {{key, {"id", to_string(row.id)}}, {key, {to_string(field), Map.get(row, field)}}}
  end

  # A ref that isn't there while another of its name is: what was typed in it is in
  # that, and the rest as the module has it
  defp in_shown([{"refs", _id} = ref | below] = address, value, %{"refs" => refs} = block) do
    field = Enum.find(value["fields"] || [], &(loaded(&1["at"]) == [ref]))
    twin = field && Enum.find(refs || [], &(&1["name"] == field["value"]["name"]))

    cond do
      Ops.fetch_part(block, [ref]) != :error or twin == nil -> address
      Enum.any?(field["typed"], &List.starts_with?(below, loaded(&1))) -> [{"refs", Ops.row_key(twin, "refs")} | below]
      true -> nil
    end
  end

  defp in_shown(address, _value, _block), do: address

  defp without_place(value), do: with(%{} <- value, do: Map.drop(value, ~w(after at place)))

  defp work(c, state, ops) do
    authors =
      for {_state, gone, _by} <- Ops.taken_out(ops) ++ Enum.map(Ops.rows_out(ops), &Tuple.delete_at(&1, 3)),
          reduce: ops.authors,
          do: (all -> Map.merge(gone, all, fn _uid, a, b -> Map.merge(a, b) end))

    Recovery.work(:blocks, ops, state.base, Recovery.saved_parts(c.rows, authors))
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
      Enum.map_reduce(drafts, {ops, []}, fn {who, values}, {ops, lost} ->
        {made, left} = Recovery.restore_parts(values, rows, ops, [account: {who, "default"}] ++ opts)
        by = Authors.operation(who, :default, "#{who}:again")
        ops = Enum.reduce(made, ops, fn {_uid, op}, ops -> elem(Ops.apply_op(ops, op, by), 1) end)
        {{who, left}, {ops, lost ++ vanished(%{c | rows: rows}, who, values, left, ops)}}
      end)

    refused = for {who, values} <- left, uid <- Map.keys(values), do: {who, uid}

    if refused == [] or (left == drafts and opts == []) do
      {ops, refused, lost}
    else
      with {ops, refused, more} <- put_back(c, left, rows, ops), do: {ops, refused, lost ++ more}
    end
  end

  # What a state has otherwise than the saved rows, by address
  defp changes(c, ops) do
    saved =
      for {uid, block} <- BlockIdentity.index(c.rows), leaf <- raw(uid, Ops.block_params(block)), into: %{}, do: leaf

    for {uid, diff} <- Ops.with_lasting_names(ops, Ops.from_entry_blocks(c.rows)).diffs,
        diff = if(uid in ops.order, do: diff["block"] || %{}, else: diff),
        {part, value} <- raw(uid, diff),
        Map.fetch(saved, part) != {:ok, value},
        into: %{},
        do: {part, value}
  end

  defp raw(uid, params), do: for({address, value} <- leaves_in(params, [], nil), do: {{uid, address}, value})

  # A save that stores all of it leaves nothing, and one whose context stores
  # nothing, or some of the blocks, leaves the rest.
  defp save_problems(c, state) do
    asked = changesets(c, state.ops)

    for {what, ops} <- [all: state.ops, nothing: state.base, some: some_of(state.ops)],
        stored = store(c, ops),
        stored != :invalid do
      left = Settlement.after_save(state.ops, %{before: c.rows, changesets: asked, returned: stored}, stored)
      again = leaves(%{c | rows: stored}, Settlement.state(stored, left))
      [again, was] = for leaves <- [again, state.was], do: Map.drop(leaves, not_told_apart(c, stored, leaves))
      left = if what == :all, do: Enum.map(left, &"left when all is stored: #{inspect(&1, limit: 20)}"), else: []

      left ++
        differ("what is left when #{what} is stored", again, was) ++
        if(what == :all, do: more(c, state, stored), else: [])
    end
  end

  # A draft that is offered after all of it was saved gives nothing more, but for
  # what was in rows that were taken out
  defp more(c, state, stored) do
    work = work(c, state, %{state.ops | row_bins: %{}})

    for who <- state.accounts,
        {uid, %{"inserted" => _} = value} <- stored(work, who, &(not Map.get(&1, :gone?, false))),
        {ops, refused} = Recovery.restore(%{uid => value}, stored, Ops.from_entry_blocks(stored)),
        {ops, refused} != {[], []},
        do: "saved, #{who}'s new #{uid} still gives #{inspect({ops, refused}, limit: 30)}"
  end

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
        do: Settlement.put({:delete, uid}, ops),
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
    left = Settlement.after_copy(state.ops, replaced, state.base, rows)
    there = %{c | rows: rows}
    [stored, now] = for ops <- [Ops.from_entry_blocks(rows), Settlement.state(rows, left)], do: leaves(there, ops)
    parts = [state.was, stored, state.last] |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    changes =
      for part <- parts -- not_told_apart(c, rows, Map.merge(state.last, state.was)),
          comparable?(c, state, stored, part),
          expected <- [if(Map.get(state.last, part, 0) > opened, do: state.was[part], else: stored[part])],
          now[part] != expected and not entry_of_url?(part, now) and not started_since?(state, opened, part, now[part]),
          do: "on a copy's rows: #{inspect(part)} is #{inspect(now[part])}, not #{inspect(expected)}"

    came_along? = &(started_since?(state, opened, &1, &2) or came_back?(state, stored, &1, &2))
    changes ++ Enum.flat_map(state.accounts, &replaced_leaks(there, state, left, &1, came_along?))
  end

  defp replaced_leaks(there, state, left, who, came_along?) do
    copied = Settlement.state(there.rows, OwnWork.of(left, there.rows, who))
    for leak <- leaks(there, state, who, copied, came_along?), do: "on a copy's rows: #{leak}"
  end

  # A gallery that was started since came with what it is for, which is as it was
  defp started_since?(state, opened, {uid, address} = part, value) when is_list(address) do
    {field, above} = List.pop_at(address, -1)

    field == "config_target" and value == state.was[part] and value == state.saved[part] and
      Map.get(state.last, {uid, above ++ ["gallery_objects", :rows]}, 0) > opened
  end

  defp started_since?(_state, _opened, _part, _value), do: false

  # The list of a gallery that somebody has changed since is as they had it, with
  # a caption that the copy took out (`Settlement.known_rows/3`)
  defp came_back?(state, stored, {uid, address} = part, value) when is_list(address) do
    out? = &(is_map_key(state.saved, {uid, &1}) and not is_map_key(stored, {uid, &1}))
    value == state.saved[part] and Enum.any?(rows_of(address), out?)
  end

  defp came_back?(_state, _stored, _part, _value), do: false

  # A value of a block and rows that are there in all three. In a slot, a change
  # brings along the kind of data it was made in. A block that was put in one the
  # copy took out is a conflict of the session.
  defp comparable?(c, state, stored, {uid, address} = part) do
    parent = state.was[{uid, :parent}]

    Enum.all?([state.saved, state.was, stored], &has_rows?(&1, part)) and
      (c.kind != :media or "data" not in address) and (parent == :root or there?(stored, parent))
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
  defp expected?({uid, :parent}, state, own?) do
    out = uids_to(state.saved, state.was[{uid, :parent}], uid)
    (there?(state.saved, uid) or own?.({uid, ["type"]})) and (out == [] or Enum.any?(out, &own?.({&1, :parent})))
  end

  defp expected?({uid, address}, state, _own?) do
    there?(state.was, uid) and Enum.all?(rows_of(address), &is_map_key(state.was, {uid, &1}))
  end

  # The blocks from `from` up to the one it is in, `uid`, or none
  defp uids_to(leaves, from, uid) do
    up = from |> Stream.iterate(&leaves[{&1, :parent}]) |> Enum.take_while(&(&1 not in [nil, :root, uid]))
    if up != [] and leaves[{List.last(up), :parent}] == uid, do: up, else: []
  end

  # A list has the rows somebody else added left out
  defp expected({uid, address} = part, [{_, _} | _] = names, state, own?) when is_list(address) do
    if listed?(part) do
      {key, above} = address |> Enum.drop(-1) |> List.pop_at(-1)
      saved = Map.get(state.saved, part, []) ++ pictures(state.saved[{uid, above ++ [key]}])
      own? = &in_row?(state, {uid, above ++ [{key, &1}]}, own?)
      names |> Enum.filter(&(&1 in saved or own?.(&1))) |> filled()
    else
      names
    end
  end

  defp expected(_part, now, _state, _own?), do: now

  # The names of pictures that are one value
  defp pictures([%{} | _] = rows), do: for(%{["image_id"] => id} <- rows, do: {"image_id", id})
  defp pictures(_value), do: []

  defp in_row?(state, {uid, row}, own?) do
    Enum.any?(state.owners, fn {{at, address} = part, _} ->
      at == uid and is_list(address) and List.starts_with?(address, row) and own?.(part)
    end)
  end

  defp filled(names), do: if(names != [], do: names)

  defp differ(what, one, other) do
    twice = for {{uid, address}, _} <- Map.merge(one, other), pictures?(address), do: {uid, address}
    one? = &is_map_key(&1, &2)
    twice = Enum.filter(twice, &(one?.(one, &1) != one?.(other, &1)))
    [one, other] = for leaves <- [one, other], do: twice |> Enum.reduce(leaves, &as_one(&2, &1)) |> without_places()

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

  # A gallery is one value while it has an image twice, and rows when it hasn't
  defp pictures?(address), do: is_list(address) and List.last(address) == "gallery_objects"

  defp as_one(leaves, {uid, address} = part) do
    above = Enum.drop(address, -1)

    rows =
      for {_field, _id} = name <- leaves[{uid, address ++ [:rows]}] || [] do
        row = above ++ [{"gallery_objects", name}]

        for {{^uid, at}, value} <- leaves,
            at != row and in_row_at?(at, row),
            into: %{},
            do: {Enum.drop(at, length(row)), value}
      end

    in_list? = fn {at, below} -> at == uid and (below == address ++ [:rows] or in_pictures?(below, above)) end
    if rows == [], do: leaves, else: leaves |> Map.reject(&in_list?.(elem(&1, 0))) |> Map.put(part, rows)
  end

  # Nothing says which of two uses of an image another picture was put after
  defp without_places(leaves) do
    Map.new(leaves, fn
      {{uid, address}, [%{} | _] = rows} -> {{uid, address}, if(pictures?(address), do: Enum.sort(rows), else: rows)}
      leaf -> leaf
    end)
  end

  defp in_row_at?(address, row), do: is_list(address) and List.starts_with?(address, row)

  defp in_pictures?(address, above),
    do:
      is_list(address) and List.starts_with?(address, above) and
        match?([{"gallery_objects", _} | _], Enum.drop(address, length(above)))

  # A list of pictures as the other of the two
  defp same_list({uid, address}) do
    cond do
      pictures?(address) -> [{uid, address ++ [:rows]}]
      is_list(address) and Enum.take(address, -2) == ["gallery_objects", :rows] -> [{uid, Enum.drop(address, -1)}]
      true -> []
    end
  end

  # Whether one of them has the pictures a part is about as rows, and the other as one
  defp other_shape?({uid, address}, one, other) when is_list(address) do
    index = Enum.find_index(address, &(&1 == "gallery_objects" or match?({"gallery_objects", _}, &1)))
    part = index && {uid, Enum.take(address, index) ++ ["gallery_objects"]}
    part != nil and is_map_key(one, part) != is_map_key(other, part)
  end

  defp other_shape?(_part, _one, _other), do: false

  defp listed?({_uid, address}), do: is_list(address) and List.last(address) == :rows
  defp there?(leaves, uid), do: is_map_key(leaves, {uid, :parent})

  defp shape?({_uid, :parent}), do: true
  defp shape?({_uid, address} = part), do: listed?(part) or Enum.any?(address, &(&1 in @shape))

  ## The field as values by address: `{uid, address}`, a row by its lasting name

  defp leaves(c, %Ops{} = state), do: state |> Settlement.snapshot(c.rows, Page.Blocks, :system) |> leaves_of(c)

  defp leaves_of(entry_blocks, c) do
    galleries = Map.merge(c.galleries, galleries(c.rows))
    for %{"block" => block} <- entry_blocks, leaf <- block_leaves(block, :root, galleries), into: %{}, do: leaf
  end

  defp block_leaves(%{"uid" => uid} = block, parent, galleries) do
    own = for {address, value} <- leaves_in(block, [], galleries), do: {{uid, address}, value}
    [{{uid, :parent}, parent} | own] ++ Enum.flat_map(block["children"] || [], &block_leaves(&1, uid, galleries))
  end

  @not_values Ops.not_input() ++ ~w(rendered_html deleted_at)

  defp leaves_in(params, above, galleries) do
    params = if galleries, do: with_gallery(params, galleries), else: params

    # A header has an id of its own, and a map its source
    params
    |> Map.drop(if(List.last(above) == "data", do: [], else: @not_values))
    |> Enum.flat_map(fn
      # In changes (without `galleries`) an empty value is one
      {key, value} when value in [nil, "", [], %{}] -> if galleries, do: [], else: [{above ++ [key], nil}]
      {key, [%{} | _] = rows} -> rows_in(rows, above ++ [key], key, galleries)
      {key, {tag, %{} = map}} when tag in [:merge, :replace] -> leaves_in(map, above ++ [key], galleries)
      {key, %{} = map} -> leaves_in(map, above ++ [key], galleries)
      {key, value} -> [{above ++ [key], value}]
    end)
  end

  @names %{
    "refs" => ["uid"],
    "vars" => ["key"],
    "table_rows" => ["sync_uid"],
    "gallery_objects" => ["image_id", "video_id"],
    "gallery_object_overrides" => ["uid"]
  }

  # Rows that can't be told apart are one value
  defp rows_in(rows, address, key, galleries) do
    names = names(rows, key, galleries)

    if nil in names or names != Enum.uniq(names) do
      [{address, Enum.map(rows, &(&1 |> leaves_in([], galleries) |> Map.new()))}]
    else
      above = Enum.drop(address, -1)
      in_rows = Enum.zip_with(rows, names, &[{[{key, &2}], true} | leaves_in(&1, [{key, &2}], galleries)])
      # Refs are read in the order of their module, whatever order they are in,
      # and a caption by the picture it is for
      listed = if key in ["refs", "gallery_object_overrides"], do: Enum.sort(names), else: names
      [{address ++ [:rows], listed} | for({below, value} <- Enum.concat(in_rows), do: {above ++ below, value})]
    end
  end

  # The form names a caption that was stored without a name by its picture, which has
  # an id where it is saved. Here it is the image in both.
  defp names(rows, "gallery_object_overrides", _galleries) do
    for row <- rows do
      unnamed? = row["uid"] == nil or (row["object_id"] != nil and row["uid"] =~ ~r/^g\d+$/)
      {"uid", if(unnamed?, do: "image-#{row["object_id"]}", else: row["uid"])}
    end
  end

  defp names(rows, key, galleries) do
    fields = Map.get(@names, key, [])
    fields = if galleries, do: fields, else: ["id" | fields]
    names = for row <- rows, do: Enum.find_value(fields, &(row[&1] && {&1, row[&1]}))
    if galleries && key == "vars", do: numbered(names), else: names
  end

  # Two variables with one key are told apart by their places
  defp numbered(names) do
    for {{field, name}, n} <- Enum.with_index(names, 1) do
      if Enum.count(names, &(&1 == {field, name})) > 1, do: {field, "#{name} #{n}"}, else: {field, name}
    end
  end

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
      {id, Brando.Drafts.Params.snapshot(gallery)}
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
    for uid <- ops.order,
        block <- tree(Changeset.apply_changes(root_changeset(c, ops, uid)).block),
        into: %{},
        do: {block.uid, block}
  end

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

  defp content(:link_var, c),
    do: var_block(c, "link", %{"link_type" => "url", "value" => "https://a.example", "link_text" => "saved"})

  defp content(:gallery_var, c) do
    params = %{"config_target" => "default", "gallery_objects" => [%{"image_id" => hd(c.images)}]}
    {:ok, gallery} = Brando.Galleries.create_gallery(params, c.user)
    var_block(c, "gallery", %{"gallery_id" => gallery.id})
  end

  defp content(:same_key, c) do
    vars = for text <- ~w(one two), do: var("it", "string", %{"value" => "saved #{text}"})
    module = Fixtures.module!(c.user, "Two", "{{ it }}", vars: Enum.map(vars, &Map.delete(&1, "value")))
    fn -> block(module, vars: vars) end
  end

  defp content(:same_cells, c) do
    vars = for text <- ~w(one two), do: var("name", "string", %{"value" => "saved #{text}"})
    table(c, [string: "name", string: "name"], vars)
  end

  defp content(:table, c) do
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
      Repo.insert!(%Brando.Content.Var{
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
    objects = in_sequence(for id <- images, do: %{"image_id" => id})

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

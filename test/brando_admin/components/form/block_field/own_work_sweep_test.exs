defmodule BrandoAdmin.Components.Form.BlockField.OwnWorkSweepTest do
  # `OwnWork.of/3` over every kind of content a block can hold and every change
  # an editor can make to it, by two accounts in any order, in saved blocks and
  # in new ones. Each copy it gives is private to its account, and the only
  # record there is of what a save left out, so for every state:
  #
  #   * it never raises, and the copy can be read, shown and restored;
  #   * it holds every value the account was the last to change, every row and
  #     block it added, removed or moved, and nothing somebody else did, except
  #     what says which row or block something is in and what kind that is;
  #   * the two copies together have everything, and so have the drafts the
  #     session stores of them, whoever puts theirs back first.
  #
  # Who changed what last is kept here apart from `Ops`: by comparing the
  # whole field before and after each change. Every text an account writes has
  # its name in it. The changes are drawn by a fixed seed; `SWEEP=50` draws more.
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
            text_var select_var boolean_var link_var image_var file_var video_var gallery_var
            table entries region footnote fragment multi container)a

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
    c = Map.put(c, :identifiers, if(c.kind == :entries, do: for(_ <- 1..3, do: identifier(c)), else: []))
    c = Map.put(c, :content, content(c.kind, c))

    insert_root!(c, 0, c.content.())
    insert_root!(c, 1, container([c.content.(), text_block(c, "saved")]))
    insert_root!(c, 2, container([text_block(c, "saved")]))
    %{blocks: rows} = EditSession.saved_rows(Page, page.id)
    {:ok, Map.put(c, :rows, rows)}
  end

  for kind <- @kinds do
    @tag kind: kind
    test "#{kind}: each account's copy has its own work, all of it and nothing else", c do
      problems =
        for run <- 1..(@runs * Keyword.get(@more_runs, c.kind, 1)) do
          :rand.seed(:exsss, {:erlang.phash2(c.kind), run, 4})
          state = run(c, if(rem(run, 6) == 0, do: [:ann], else: [:ann, :bob]))
          problems(c, state, run)
        end

      assert List.flatten(problems) == []
    end
  end

  ## The changes

  # `was` has every value of the field, `owners` who changed each last
  defp run(c, accounts) do
    base = Ops.from_entry_blocks(c.rows)
    was = leaves(c, base)
    start = %{ops: base, base: base, was: was, saved: was, owners: %{}, binned: %{}, log: [], accounts: accounts}
    Enum.reduce(1..@changes, start, &change(c, &1, &2))
  end

  defp change(c, n, state) do
    who = Enum.random(state.accounts)
    op = draw(c, state, :rand.uniform(20), "#{who}! #{n}")
    both? = match?({:set_field, _uid, _path, <<_::binary>>, _rev}, op) and :rand.uniform(4) == 1
    by = Authors.operation(who, :default, "#{who}:#{n}")

    with true <- op != nil, {:ok, ops} <- Ops.apply_op(state.ops, op, if(both?, do: {:merged, by}, else: by)) do
      state |> Map.update!(:log, &[{who, op} | &1]) |> changed(leaves(c, ops), ops, who, op, both?)
    else
      _ -> state
    end
  end

  defp changed(state, now, ops, who, op, both?) do
    parts = for {part, _} <- Map.merge(state.was, now), state.was[part] != now[part], do: part

    owners =
      Enum.reduce(parts, state.owners, fn part, owners ->
        before = if both? and state.was[part] != nil, do: Map.get(owners, part, MapSet.new()), else: MapSet.new()
        Map.put(owners, part, MapSet.put(before, who))
      end)

    # A place is the work of whoever gave it last, among the siblings too
    owners =
      for {uid, %{place: [%{author_id: author_id} | _]}} <- ops.authors, reduce: owners do
        owners -> Map.put(owners, {uid, :parent}, MapSet.new([author_id]))
      end

    # A block that comes back has the authors it had
    {owners, binned} =
      case op do
        {:delete, uid} ->
          uids = [uid | Ops.descendants(state.ops, uid)]
          {owners, Map.put(state.binned, uid, Map.filter(state.owners, fn {part, _} -> elem(part, 0) in uids end))}

        {:restore, %{uids: [uid | _] = uids}} ->
          {owners |> Map.reject(fn {part, _} -> elem(part, 0) in uids end) |> Map.merge(state.binned[uid]), state.binned}

        _ ->
          {owners, state.binned}
      end

    %{state | ops: ops, was: now, owners: owners, binned: binned}
  end

  # What an editor does next, by the number `n` out of 20
  defp draw(c, state, n, tag) when n <= 9, do: edit(c, state, some_block(state), tag)
  defp draw(c, state, n, tag) when n <= 12, do: rows_edit(c, state, some_block(state), tag)
  defp draw(c, state, 13, _tag), do: insert(c, state, nil)
  defp draw(c, state, 14, _tag), do: insert(c, state, random(containers(c, state)))
  defp draw(_c, %{ops: ops}, 15, _tag), do: {:move, random(ops.order), position(ops.order)}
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

    case Ops.field_op(Changeset.change(wrap.(before)), Changeset.change(wrap.(now)), uid) do
      {:ok, op} -> op
      :error -> flunk("could not compare #{inspect(before)} and #{inspect(now)}")
    end
  end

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
        do: each(data, :gallery_object_overrides, fn _ -> [[:title], [:alt], [:use_default_title]] end),
        else: []
  end

  defp var_values(%{type: type}) do
    case type do
      type when type in [:string, :text, :rich_text, :select] -> [[:value]]
      :boolean -> [[:value_boolean]]
      :link -> [[:value], [:link_text], [:identifier_id], [:link_type]]
      type when type in [:image, :video, :file] -> [[:"#{type}_id"]]
      _ -> []
    end
  end

  defp update(value, [], change), do: change.(value)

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
    List.flatten([table_rows(block, tag), identifiers(c, block), metas(block, tag), refs(c, block, tag)])
  end

  defp table_rows(%{table_rows: [row | _]}, tag) do
    cells = for var <- row.vars, do: %{var | id: nil, value: tag, table_row_id: nil}
    [reordered([:table_rows], fn -> %TableRow{sync_uid: uid(), vars: cells} end)]
  end

  defp table_rows(_block, _tag), do: []

  defp identifiers(c, %{block_identifiers: [_ | _]}),
    do: [reordered([:block_identifiers], fn -> %BlockIdentifier{identifier_id: Enum.random(c.identifiers)} end)]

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
        if(type == "gallery", do: captions(c, at, ref, tag), else: []),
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
        &List.delete_at(&1 || [], 0),
        &Enum.reverse(&1 || [])
      ])

    {path, change}
  end

  defp gallery(c),
    do: %Gallery{config_target: "default", gallery_objects: [%GalleryObject{image_id: hd(c.images), config: %{}}]}

  defp caption(c, tag) do
    id = to_string(Enum.random(c.images))
    uid = if c.kind != :old_captions, do: uid()
    %GalleryObjectOverride{uid: uid, object_id: id, object_type: :image, title: tag, use_default_title: false}
  end

  ## What has to hold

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
      if(rem(run, 4) == 0, do: save_problems(c, state), else: [])
    ]

    changes = state.log |> Enum.reverse() |> Enum.map(&inspect(&1, limit: 12, printable_limit: 200))
    for problem <- List.flatten(found), do: {problem, changes}
  end

  defp copy_problems(c, state, who, copied) do
    copy = leaves(c, copied)
    own? = fn part -> who in Map.get(state.owners, part, []) end

    lacks =
      for {part, _owners} <- state.owners,
          own?.(part),
          expected?(part, state, own?),
          now <- [expected(part, state.was[part], state, own?)],
          copy[part] != now,
          do: "#{who} changed #{inspect(part)} to #{inspect(now)}, not #{inspect(copy[part])}"

    leaks =
      for {{uid, _address} = part, value} <- copy,
          not own?.(part) and not shape?(part),
          was <- [state.saved[part]],
          value != was,
          # what a colleague wrote, or their change to something saved
          named?(value, others(who)) or (was != nil and value == state.was[part]),
          do: "#{who} gets #{inspect(part)}: #{inspect(value)}, in #{uid}"

    gone =
      for {{uid, :parent}, _} <- state.saved, there?(state.was, uid), not there?(copy, uid), do: "#{who} loses #{uid}"

    alone = if state.accounts == [who], do: differ("#{who} is the only editor", copy, state.was), else: []
    restored = restored(c, Settlement.snapshot(copied, c.rows, Page.Blocks, :system))
    # The module's own refs and variables are added where a copy has none
    lost = for {part, value} <- copy, restored[part] != value, not listed?(part), do: {part, value, restored[part]}
    lost = Enum.map(lost, &"#{who}'s copy is restored without #{inspect(&1)}")
    [lacks, leaks, gone, alone, lost]
  end

  # Both copies on the saved rows, whichever comes first: neither has another
  # value for what the other changed
  defp together_problems(c, state, again, copies) do
    whole = changes(c, again)

    for copies <- [copies, Enum.reverse(copies)],
        both = Enum.reduce(copies, %{}, &Map.merge(&2, changes(c, &1))),
        {{uid, _address} = part, value} <- whole,
        there?(state.was, uid) and not listed?(part) and both[part] != value,
        do: "together: #{inspect(part)} is #{inspect(both[part])}, not #{inspect(value)}"
  end

  # What each account has stored, put back on the saved rows by one after the
  # other. What waits for a colleague's block is put back when that is there.
  # One editor's blocks stand where they stood. Two who moved blocks about can
  # have them in another order.
  defp draft_problems(c, state) do
    work = Recovery.work(:blocks, state.ops, state.base, Recovery.saved_parts(c.rows, state.ops.authors))
    drafts = for who <- state.accounts, do: {who, stored(work, who)}

    for drafts <- Enum.uniq([drafts, Enum.reverse(drafts)]) do
      what = "the drafts of #{Enum.map_join(drafts, ", then ", &elem(&1, 0))}"

      case put_back(drafts, c.rows, state.base) do
        {back, []} ->
          moved =
            if length(drafts) == 1 and places(back) != places(state.ops),
              do: ["#{what}: #{inspect(places(back))}"],
              else: []

          differ(what, leaves(c, back), state.was) ++ moved

        {_back, refused} ->
          "#{what} have no place for #{inspect(refused)}"
      end
    end
  end

  defp places(ops), do: {ops.order, Map.reject(ops.child_order, fn {_uid, children} -> children == [] end)}

  defp stored(work, who) do
    for {["blocks", "blocks", uid], %{read: read}} <- Map.get(work, {who, "default"}, %{}), into: %{} do
      {value, nil, nil} = read.()
      {uid, value |> Jason.encode!() |> Jason.decode!()}
    end
  end

  defp put_back(drafts, rows, ops) do
    {left, ops} =
      Enum.map_reduce(drafts, ops, fn {who, values}, ops ->
        {made, refused} = Recovery.restore(values, rows, ops, account: {who, "default"})
        by = Authors.operation(who, :default, "#{who}:again")
        ops = Enum.reduce(made, ops, fn {_uid, op}, ops -> elem(Ops.apply_op(ops, op, by), 1) end)
        {{who, Map.take(values, refused)}, ops}
      end)

    refused = for {who, values} <- left, uid <- Map.keys(values), do: {who, uid}
    if refused == [] or left == drafts, do: {ops, refused}, else: put_back(left, rows, ops)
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
  # nothing leaves all of it.
  defp save_problems(c, state) do
    asked = changesets(c, state.ops)

    for {what, ops} <- [all: state.ops, nothing: state.base], stored = store(c, ops), stored != :invalid do
      left = Settlement.after_save(state.ops, %{before: c.rows, changesets: asked, returned: stored}, stored)
      again = leaves(%{c | rows: stored}, Settlement.state(stored, left))
      left = if what == :all, do: Enum.map(left, &"left when all is stored: #{inspect(&1, limit: 20)}"), else: []
      left ++ differ("what is left when #{what} is stored", again, state.was)
    end
  end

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
  # gone is told by the list. Where a new block is comes with the block.
  defp expected?({uid, :parent}, state, own?), do: there?(state.saved, uid) or own?.({uid, ["type"]})

  defp expected?({uid, address}, state, _own?) do
    rows = for n <- 1..length(address), is_tuple(Enum.at(address, n - 1)), do: Enum.take(address, n)
    there?(state.was, uid) and Enum.all?(rows, &is_map_key(state.was, {uid, &1}))
  end

  # A list has the rows somebody else added left out
  defp expected({uid, address} = part, [{_, _} | _] = names, state, own?) when is_list(address) do
    if listed?(part) do
      {key, above} = address |> Enum.drop(-1) |> List.pop_at(-1)
      saved = Map.get(state.saved, part, [])
      names |> Enum.filter(&(&1 in saved or in_row?(state, {uid, above ++ [{key, &1}]}, own?))) |> filled()
    else
      names
    end
  end

  defp expected(_part, now, _state, _own?), do: now

  defp in_row?(state, {uid, row}, own?) do
    Enum.any?(state.owners, fn {{at, address} = part, _} ->
      at == uid and is_list(address) and List.starts_with?(address, row) and own?.(part)
    end)
  end

  defp filled(names), do: if(names != [], do: names)

  defp differ(what, one, other) do
    for {part, _} <- Map.merge(one, other), one[part] != other[part] do
      "#{what}: #{inspect(part)} is #{inspect(one[part])}, not #{inspect(other[part])}"
    end
  end

  defp listed?({_uid, address}), do: is_list(address) and List.last(address) == :rows
  defp others(who), do: Enum.map([:ann, :bob] -- [who], &"#{&1}!")
  defp named?(value, names), do: String.contains?(inspect(value, limit: :infinity, printable_limit: :infinity), names)
  defp there?(leaves, uid), do: is_map_key(leaves, {uid, :parent})

  # What says which row or block something is in, where that is, and of what kind
  @shape ~w(type name label key module_id container_id fragment_id multi slot_kind slot_name slot_module_set
            object_id object_type placement)
  defp shape?({_uid, :parent}), do: true
  defp shape?({_uid, address} = part), do: listed?(part) or List.last(address) in @shape

  ## The field as values by address: `{uid, address}`, a row by its lasting name

  defp leaves(c, %Ops{} = state), do: state |> Settlement.snapshot(c.rows, Page.Blocks, :system) |> leaves_of(c)

  defp leaves_of(entry_blocks, c) do
    for %{"block" => block} <- entry_blocks, leaf <- block_leaves(block, :root, galleries(c.rows)), into: %{}, do: leaf
  end

  defp block_leaves(%{"uid" => uid} = block, parent, galleries) do
    own = for {address, value} <- leaves_in(block, [], galleries), do: {{uid, address}, value}
    [{{uid, :parent}, parent} | own] ++ Enum.flat_map(block["children"] || [], &block_leaves(&1, uid, galleries))
  end

  @not_values Ops.not_input() ++ ~w(rendered_html deleted_at)

  defp leaves_in(params, above, galleries) do
    params = if galleries, do: with_gallery(params, galleries), else: params

    params
    |> Map.drop(@not_values)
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
      # Refs are read in the order of their module, whatever order they are in
      listed = if key == "refs", do: Enum.sort(names), else: names
      [{address ++ [:rows], listed} | for({below, value} <- Enum.concat(in_rows), do: {above ++ below, value})]
    end
  end

  defp names(rows, key, galleries) do
    fields = Map.get(@names, key, [])
    fields = if galleries, do: fields, else: ["id" | fields]
    for row <- rows, do: Enum.find_value(fields, &(row[&1] && {&1, row[&1]}))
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

  defp content(:table, c) do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: uid(), name: "People"})

    for {{type, key}, n} <- Enum.with_index(string: "name", image: "photo") do
      Repo.insert!(%Brando.Content.Var{
        type: type,
        key: key,
        label: %{"en" => key},
        table_template_id: template.id,
        sequence: n
      })
    end

    module = Fixtures.module!(c.user, "People", "<table></table>", table_template_id: template.id)

    row = fn ->
      cells = [var("name", "string", %{"value" => "saved"}), var("photo", "image", %{"image_id" => hd(c.images)})]
      %{"sync_uid" => uid(), "vars" => in_sequence(cells)}
    end

    fn -> block(module, table_rows: [row.(), row.(), row.()]) end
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

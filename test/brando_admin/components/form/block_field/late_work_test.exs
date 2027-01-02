defmodule BrandoAdmin.Components.Form.BlockField.LateWorkTest do
  # Which of two changes to one part stays when an editor comes back to a session
  # that went on without them, and what is left for them to look at. Every kind of
  # content is in `OwnWorkSweepTest`, and the pages are in `BrandoAdmin.LateRejoinTest`.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Villain.Blocks.MediaBlock
  alias Brando.Villain.Blocks.PictureBlock
  alias Brando.Villain.Blocks.TextBlock
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.LateWork
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery

  @seen [{1, 9}]

  defp entry_block(uid, id, opts \\ []) do
    block = %Block{uid: uid, id: id * 10, type: :module, module_id: 5, children: [], refs: [], vars: [], table_rows: []}
    %{id: id, block: struct(%{block | block_identifiers: []}, opts)}
  end

  defp by(who, n), do: Authors.operation(who, :default, "#{who}:#{n}")

  defp state(%Ops{} = state, ops) do
    Enum.reduce(ops, state, fn {op, by}, state ->
      {:ok, state} = Ops.apply_op(state, op, by)
      state
    end)
  end

  defp state(rows, ops), do: rows |> Ops.from_entry_blocks() |> state(ops)

  defp described(uid, text), do: {:set_field, uid, ["block", "description"], text, nil}
  defp in_var(uid, key, text), do: {:set_field, uid, ["block", {:at, "vars", {"key", key}, []}, "value"], text, nil}

  # Ann comes back to `now` with `held`, all of it confirmed, and with the ops nobody has
  # heard of. The session has seen as much as she had, unless it began otherwise
  defp late(held, now, rows, opts \\ []) do
    pending = opts[:pending] || []
    by_id = pending |> Enum.with_index() |> Enum.map(fn {op, n} -> {op, by(:ann, "pending#{n}")} end)

    joiner = %{
      account: {:ann, "default"},
      held: state(held, by_id),
      loaded: opts[:loaded] || rows,
      confirmed: held,
      pending: pending,
      seen: @seen,
      apart: [],
      aside?: opts[:aside?] == true
    }

    began = %{seen: opts[:began] || @seen, known: opts[:known] || []}
    {ops, left} = LateWork.bring(joiner, %{state: now, rows: rows, seen: [{2, 3} | began.seen], began: began})
    {state(now, for({op, n} <- Enum.with_index(ops), do: {op, by(:ann, "again#{n}")})), left}
  end

  defp shown(state, uid) do
    case state.diffs[uid] do
      %{"block" => block} -> block
      diff -> diff || %{}
    end
  end

  defp values(left), do: for({uid, %{"fields" => fields}} <- left, field <- fields, into: %{}, do: {uid, field["value"]})

  describe "in a session that has had the editor's work" do
    test "what somebody has changed since stays, and the editor's is left" do
      rows = [entry_block("a", 1), entry_block("b", 2)]
      held = state(rows, [{described("a", "Ann"), by(:ann, 1)}, {described("b", "Ann"), by(:ann, 2)}])
      now = state(held, [{described("a", "Bob"), by(:bob, 1)}])

      {after_it, left} = late(held, now, rows)
      assert {shown(after_it, "a")["description"], shown(after_it, "b")["description"]} == {"Bob", "Ann"}
      assert after_it == now
      assert values(left) == %{"a" => "Ann"}
    end

    test "nothing is left of what is saved, of what they have changed again, or of text they typed in together" do
      rows = [entry_block("a", 1), entry_block("b", 2), entry_block("c", 3)]
      held = state(rows, for({uid, n} <- [{"a", 1}, {"b", 2}, {"c", 3}], do: {described(uid, "Ann"), by(:ann, n)}))
      saved = [entry_block("a", 1, description: "Bob, saved"), entry_block("b", 2), entry_block("c", 3)]

      now =
        state(saved, [
          {described("b", "Ann, elsewhere"), by(:ann, "other")},
          {described("c", "Ann"), by(:ann, 3)},
          {described("c", "Ann and Bob"), {:merged, by(:bob, 3)}}
        ])

      assert late(held, now, saved, loaded: rows) == {now, %{}}
    end

    test "a block or a row somebody has taken out since stays out, and the session keeps what was in it" do
      rows = [entry_block("a", 1, vars: [%Var{id: 1, key: "title", type: :string}]), entry_block("b", 2)]
      held = state(rows, [{in_var("a", "title", "Ann"), by(:ann, 1)}, {described("b", "Ann"), by(:ann, 2)}])
      out = {:set_field, "a", ["block", "vars"], {:list, [%{"id" => 1, "key" => "title"}], []}, nil}
      now = state(held, [{out, by(:bob, 1)}, {{:delete, "b"}, by(:bob, 2)}])

      assert late(held, now, rows) == {now, %{}}
      assert [_] = Ops.rows_out(now)
      assert [_] = Ops.taken_out(now)
    end

    test "what somebody typed over in the ref that took the place of the editor's is left" do
      rows = [entry_block("a", 1, refs: [%Ref{id: 1, uid: "r", name: "body", data: text(:paragraph)}])]
      reset = &{:set_field, "a", ["block", "refs"], {:list, [&1], [new_ref(&2, &3)]}, nil}
      in_ref = &["block", {:at, "refs", {"uid", &1}, []}, {:map, "data", %{}}, "data", "text"]
      held = state(rows, [{reset.(%{"id" => 1, "uid" => "r"}, "one", "Ann"), by(:ann, 1)}])
      held = state(held, [{{:set_field, "a", in_ref.("one"), "Ann, typed", nil}, by(:ann, 2)}])

      now = state(held, [{reset.(%{"uid" => "one"}, "two", "Ann, typed"), by(:bob, 1)}])
      assert {^now, _left} = late(held, now, rows)
      now = state(now, [{{:set_field, "a", in_ref.("two"), "Bob", nil}, by(:bob, 2)}])
      assert {^now, %{"a" => %{"fields" => [%{"value" => %{"data" => %{"data" => data}}} | _]}}} = late(held, now, rows)
      assert data == %{"text" => "Ann, typed"}
    end

    test "a place somebody has given a block since stays" do
      rows = for {uid, n} <- [{"a", 1}, {"b", 2}, {"c", 3}], do: entry_block(uid, n)
      held = state(rows, [{{:move, "a", 2}, by(:ann, 1)}])
      now = state(held, [{{:move, "a", 1}, by(:bob, 1)}])

      {after_it, left} = late(held, now, rows)
      assert after_it.order == ["b", "a", "c"]

      assert %{"a" => %{"place" => %{"after" => ["c" | _]}}} = left
    end
  end

  describe "what no session had confirmed" do
    test "stays out where somebody has changed the same since, and leaves what is beside it" do
      rows = &[entry_block("a", 1, refs: [%Ref{id: 1, uid: "r", name: "body", data: text(&1)}])]
      loaded = rows.(:paragraph)
      held = Ops.from_entry_blocks(loaded)

      # An op has the data of the ref as the form had it
      %{"refs" => [%{"data" => data}]} = Ops.block_params(hd(loaded).block)
      in_ref = &["block", {:at, "refs", {"uid", "r"}, [%{"id" => 1, "uid" => "r"}]}, {:map, "data", data}, "data", &1]
      set = &{:set_field, "a", in_ref.(&1), &2, 7}
      now = state(held, [{set.("type", :lede), by(:bob, 1)}])

      for {now, rows} <- [{now, loaded}, {Ops.from_entry_blocks(rows.(:lede)), rows.(:lede)}] do
        {after_it, %{}} = late(held, now, rows, pending: [set.("text", "Ann")], loaded: loaded)
        assert [%{"data" => %{"data" => %{"text" => "Ann", "type" => :lede}}}] = shown(after_it, "a")["refs"]
      end

      # One op can have both
      both = {:set_fields, "a", [{in_ref.("text"), "Ann"}, {in_ref.("class"), "wide"}], 7}
      now = state(now, [{set.("text", "Bob"), by(:bob, 2)}])
      {after_it, left} = late(held, now, loaded, pending: [both])

      assert [%{"data" => %{"data" => %{"text" => "Bob", "type" => :lede, "class" => "wide"}}}] =
               shown(after_it, "a")["refs"]

      assert values(left) == %{"a" => "Ann"}
    end

    test "goes over what its editor had seen, unsaved or saved since" do
      rows = [entry_block("a", 1), entry_block("b", 2), entry_block("c", 3)]
      held = state(rows, for({uid, n} <- [{"a", 1}, {"b", 2}], do: {described(uid, "Bob"), by(:bob, n)}))
      saved = [entry_block("a", 1, description: "Bob"), entry_block("b", 2, description: "Bob, again"), List.last(rows)]
      pending = [described("a", "Ann"), described("b", "Ann")]

      {after_it, %{}} = late(held, held, rows, pending: pending)
      assert for(uid <- ~w(a b), do: shown(after_it, uid)["description"]) == ["Ann", "Ann"]

      {after_it, left} = late(held, Ops.from_entry_blocks(saved), saved, pending: pending, loaded: rows)
      assert shown(after_it, "a")["description"] == "Ann"
      assert values(left) == %{"b" => "Ann"}
    end

    # What a component made of all of a block, or a copy that was put back
    test "stays out part by part when it is of all of a block, or of the field" do
      rows = [entry_block("a", 1), entry_block("b", 2)]
      held = Ops.from_entry_blocks(rows)
      now = state(held, [{described("a", "Bob"), by(:bob, 1)}])
      update = {:update, "a", %{"block" => %{"description" => "Ann", "anchor" => "ann"}}}
      copy = state(held, [{update, by(:ann, "copy")}, {described("b", "Ann"), by(:ann, "copy")}])

      for {op, b} <- [{update, nil}, {{:carry, copy, held}, "Ann"}, {{:replace_state, copy}, "Ann"}] do
        {after_it, left} = late(held, now, rows, pending: [op])
        assert %{"description" => "Bob", "anchor" => "ann"} = shown(after_it, "a")
        assert shown(after_it, "b")["description"] == b
        assert values(left) == %{"a" => "Ann"}
      end
    end

    test "is left as a whole when the session never stands still" do
      rows = [entry_block("a", 1), entry_block("b", 2)]
      held = state(rows, [{described("a", "Ann"), by(:ann, 1)}])
      pending = [described("b", "Ann"), {:insert, "n", 0, %{"block" => %{"uid" => "n", "description" => "New"}}}]

      # The session has had what is confirmed
      {^held, left} = late(held, held, rows, pending: pending, aside?: true)
      assert Map.keys(left) == ["b", "n"]
      assert values(left) == %{"b" => "Ann"}
      assert %{"inserted" => %{"description" => "New"}} = left["n"]

      now = Ops.from_entry_blocks(rows)
      assert {^now, %{"a" => _, "b" => _, "n" => _}} = late(held, now, rows, pending: pending, aside?: true, began: [])
    end

    test "leaves a block somebody has worked in, and the order they gave the others" do
      rows = for {uid, n} <- [{"a", 1}, {"b", 2}, {"c", 3}, {"d", 4}], do: entry_block(uid, n)
      held = Ops.from_entry_blocks(rows)
      pending = [{:reorder, ["b", "a", "c", "d"]}, {:delete, "c"}]

      assert {%{order: ["b", "a", "d"]}, %{}} = late(held, held, rows, pending: pending)

      now = state(held, [{described("c", "Bob"), by(:bob, 1)}, {{:move, "d", 0}, by(:bob, 2)}])
      {after_it, left} = late(held, now, rows, pending: pending)
      assert after_it.order -- ["a", "b"] == ["d", "c"]
      assert %{"c" => %{"removed" => true}} = left
    end

    test "leaves one that its editor had put in a block they took out, and a ref somebody has reset in one" do
      ref = %Ref{id: 1, uid: "r", name: "body", data: text(:paragraph)}
      rows = [entry_block("a", 1, refs: [ref]), entry_block("box", 2, type: :container)]
      held = Ops.from_entry_blocks(rows)
      move = {:move_to_parent, "a", "box", 0}
      reset = &{:set_field, "a", ["block", "refs"], {:list, [%{"id" => 1, "uid" => "r"}], [new_ref(&1, &1)]}, nil}

      now = state(held, [{described("a", "Bob"), by(:bob, 1)}])
      {after_it, left} = late(held, now, rows, pending: [move, {:delete, "box"}])
      assert {after_it.order, shown(after_it, "a")["description"]} == {["a"], "Bob"}
      assert %{"a" => %{"removed" => true}} = left

      saved = [entry_block("a", 1, refs: [%{ref | id: 9, uid: "bobs"}]), List.last(rows)]
      pending = [reset.("anns"), {:delete, "a"}]
      {after_it, left} = late(held, Ops.from_entry_blocks(saved), saved, pending: pending, loaded: rows)
      assert {after_it.order, shown(after_it, "a")} == {["a", "box"], %{}}
      assert %{"a" => %{"removed" => true}} = left
    end

    test "leaves a block that a save has put another in, and what was typed in a ref that one has reset" do
      ref = %Ref{id: 1, uid: "r", name: "body", data: text(:paragraph)}
      rows = [entry_block("a", 1, refs: [ref]), entry_block("box", 2, type: :container)]
      held = Ops.from_entry_blocks(rows)

      saved = [entry_block("box", 2, type: :container, children: [hd(rows).block])]
      {after_it, left} = late(held, Ops.from_entry_blocks(saved), saved, pending: [{:delete, "box"}], loaded: rows)
      assert {after_it.order, after_it.child_order["box"]} == {["box"], ["a"]}
      assert %{"box" => %{"removed" => true}} = left

      # The one she had seen it take the place of was empty
      reset = &{:set_field, "a", ["block", "refs"], {:list, [&1], [new_ref(&2, "")]}, nil}
      held = state(held, [{reset.(%{"id" => 1, "uid" => "r"}, "bobs"), by(:bob, 1)}])
      bobs = put_in(text(:paragraph).data.text, "Bob, saved")
      saved = [entry_block("a", 1, refs: [%{ref | id: 9, uid: "bobs", data: bobs}]), List.last(rows)]
      in_ref = ["block", {:at, "refs", {"uid", "anns"}, []}, {:map, "data", %{}}, "data", "text"]
      pending = [reset.(%{"uid" => "bobs"}, "anns"), {:set_field, "a", in_ref, "Ann", nil}]
      {after_it, left} = late(held, Ops.from_entry_blocks(saved), saved, pending: pending, loaded: rows)
      assert shown(after_it, "a") == %{}
      assert %{"a" => %{"fields" => [text, %{"at" => ["refs"], "value" => [%{"uid" => "anns"}]}]}} = left
      assert %{"value" => %{"data" => %{"data" => %{"text" => "Ann"}}}} = text
    end

    defp text(type), do: %TextBlock{type: "text", data: %TextBlock.Data{text: "Saved", type: type}}

    defp new_ref(uid, text),
      do: %{"uid" => uid, "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => text}}}

    # As a slot for media is until somebody picks what goes in it
    test "is left when somebody has another kind of data there, unless its editor picked that" do
      slot = &%Ref{id: 1, uid: "r", name: "slot", data: &1}
      media = %MediaBlock{type: "media", data: %MediaBlock.Data{}}
      picture = %PictureBlock{type: "picture", data: %PictureBlock.Data{title: "Bob"}}
      [loaded, saved] = for data <- [media, picture], do: [entry_block("a", 1, refs: [slot.(data)])]
      held = Ops.from_entry_blocks(loaded)
      in_data = ["block", {:at, "refs", {"uid", "r"}, []}, {:map, "data", %{}}]
      kind = &{:set_field, "a", in_data ++ ["type"], &1, nil}
      blocks = {:set_field, "a", in_data ++ ["data", "available_blocks"], ["picture"], nil}
      title = {:set_field, "a", in_data ++ ["data", "title"], "Ann", nil}

      for {now, rows} <- [{state(held, [{kind.("picture"), by(:bob, 1)}]), loaded}, {Ops.from_entry_blocks(saved), saved}] do
        {after_it, left} = late(held, now, rows, pending: [blocks], loaded: loaded)
        assert after_it == now
        assert values(left) == %{"a" => ["picture"]}
      end

      {after_it, left} = late(held, held, loaded, pending: [kind.("picture"), title])
      assert left == %{}
      assert [%{"data" => %{"type" => "picture", "data" => %{"title" => "Ann"}}}] = shown(after_it, "a")["refs"]
    end

    test "is left when what it was in is gone, or somebody has another ref of its name there" do
      rows = [
        entry_block("a", 1, refs: [%Ref{id: 1, uid: "r", name: "body", data: text(:paragraph)}]),
        entry_block("b", 2)
      ]

      held = Ops.from_entry_blocks(rows)

      text =
        {:set_field, "a", ["block", {:at, "refs", {"uid", "r"}, []}, {:map, "data", %{}}, "data", "text"], "Ann", nil}

      reset = {:set_field, "a", ["block", "refs"], {:list, [%{"id" => 1, "uid" => "r"}], [new_ref("new", "New")]}, nil}
      now = state(held, [{reset, by(:bob, 1)}, {{:delete, "b"}, by(:bob, 2)}])

      {after_it, left} = late(held, now, rows, pending: [text, described("b", "Ann")])
      assert [%{"uid" => "new", "data" => %{"data" => %{"text" => "New"}}}] = shown(after_it, "a")["refs"]
      assert values(left) == %{"a" => "Ann", "b" => "Ann"}
    end

    test "puts back a block its editor had taken out, unless a save has gone through without it" do
      rows = [entry_block("a", 1, type: :container), entry_block("b", 2)]
      held = state(rows, [{{:delete, "a"}, by(:ann, 1)}])
      restore = {:restore, held.bins["a"]}
      {after_it, %{}} = late(held, held, rows, pending: [restore])
      assert after_it.order == ["a", "b"]

      saved = [List.last(rows)]
      into = {:move_to_parent, "b", "a", 0}
      {after_it, left} = late(held, Ops.from_entry_blocks(saved), saved, pending: [restore, into], loaded: rows)
      assert after_it.order == ["b"]
      assert %{"b" => %{"place" => %{"parent" => "a"}}} = left
    end
  end

  describe "the rows of a table" do
    setup do
      cells =
        &[%Var{id: &1 * 10, key: "name", type: :string, value: &2}, %Var{id: &1 * 10 + 1, key: "portrait", type: :image}]

      rows =
        for {id, name} <- [{1, "Alice"}, {2, "Bob"}], do: %TableRow{id: id, sync_uid: "r#{id}", vars: cells.(id, name)}

      rows = [entry_block("a", 1, table_rows: rows)]
      %{"table_rows" => saved} = Ops.block_params(hd(rows).block)
      carol = %{"sync_uid" => "new", "vars" => [%{"key" => "name", "value" => "Carol"}, %{"key" => "portrait"}]}
      list = &{:set_field, "a", ["block", "table_rows"], {:list, &1, &2}, nil}
      both = state(rows, [{list.(saved, saved ++ [carol]), by(:bob, 1)}])

      cell = fn key, field, value ->
        row = {:at, "table_rows", {"sync_uid", "new"}, []}
        {:set_field, "a", ["block", row, {:at, "vars", {"key", key}, []}, field], value, nil}
      end

      {:ok, rows: rows, saved: saved, carol: carol, both: both, list: list, cell: cell}
    end

    defp names(state), do: for(row <- shown(state, "a")["table_rows"], do: row["id"] || row["sync_uid"])

    test "keep what two editors did in one, and a move, whoever is first", c do
      name = {c.cell.("name", "value", "Carla"), by(:bob, 2)}
      move = {c.list.(c.saved ++ [c.carol], Enum.reverse(c.saved) ++ [c.carol]), by(:bob, 3)}
      portrait = c.cell.("portrait", "image_id", 5)

      {after_it, %{}} = late(c.both, state(c.both, [name, move]), c.rows, pending: [portrait])
      assert names(after_it) == [2, 1, "new"]
      assert %{"vars" => [%{"value" => "Carla"}, %{"image_id" => 5}]} = List.last(shown(after_it, "a")["table_rows"])
    end

    test "are without a new one that its editor had taken out, but not when a colleague has typed in it", c do
      typed = {c.cell.("name", "value", "Carla"), by(:bob, 2)}
      out = c.list.(c.saved ++ [c.carol], c.saved)
      {after_it, %{}} = late(c.both, c.both, c.rows, pending: [out])
      assert names(after_it) == [1, 2]
      {after_it, left} = late(c.both, state(c.both, [typed]), c.rows, pending: [out])
      assert names(after_it) == [1, 2, "new"]
      assert %{"a" => %{"fields" => [%{"at" => ["table_rows"], "was" => _}]}} = left

      # The other way round, what was typed is for who typed it to look at
      {after_it, left} = late(c.both, state(c.both, [{out, by(:bob, 2)}]), c.rows, pending: [elem(typed, 0)])
      assert names(after_it) == [1, 2]
      assert values(left) == %{"a" => "Carla"}
    end

    test "are without a saved one that its editor had taken out before the session was lost", c do
      held = state(c.rows, [{c.list.(c.saved, tl(c.saved)), by(:ann, 1)}])
      {after_it, left} = late(held, Ops.from_entry_blocks(c.rows), c.rows, began: [])
      assert {names(after_it), left} == {[2], %{}}

      typed =
        {:set_field, "a",
         ["block", {:at, "table_rows", {"sync_uid", "r1"}, []}, {:at, "vars", {"key", "name"}, []}, "value"], "Al", nil}

      {after_it, left} = late(held, state(c.rows, [{typed, by(:bob, 1)}]), c.rows, began: [])
      assert names(after_it) == [1, 2]
      assert %{"a" => %{"fields" => [%{"at" => ["table_rows"], "value" => [%{"id" => 2}]}]}} = left
    end

    # A list is told by the saved rows it is without, whoever took them out
    test "keep one that a colleague had taken out, and has typed in since the session was lost", c do
      [alice, bob] = c.saved
      held = state(c.rows, [{c.list.([alice, bob], [bob]), by(:bob, 1)}])

      typed =
        {:set_field, "a",
         ["block", {:at, "table_rows", {"sync_uid", "r1"}, []}, {:at, "vars", {"key", "name"}, []}, "value"], "Al", nil}

      for {now, expected} <- [{[], []}, {[{typed, by(:bob, 2)}], [1, 2]}] do
        {after_it, left} = late(held, state(c.rows, now), c.rows, pending: [c.list.([bob], [])], began: [])
        assert names(after_it) == expected
        assert Map.keys(left) == if(now == [], do: [], else: ["a"])
      end
    end

    test "are without one whose text was saved as its editor had seen it, and have one that has another", c do
      [alice, bob] = c.saved
      names = fn rows, key -> Enum.map(rows, &Ops.identity_only(&1, key)) end
      row = {:at, "table_rows", {"sync_uid", "r1"}, names.(c.saved, "table_rows")}
      cell = [row, {:at, "vars", {"key", "name"}, names.(alice["vars"], "vars")}, "value"]
      held = state(c.rows, [{{:set_field, "a", ["block" | cell], "Al", nil}, by(:bob, 1)}])
      [%{vars: [name | cells]} = row | rows] = hd(c.rows).block.table_rows

      for {saved, expected} <- [{"Al", [2]}, {"Alan", [1, 2]}] do
        rows = [entry_block("a", 1, table_rows: [%{row | vars: [%{name | value: saved} | cells]} | rows])]
        {after_it, left} = late(held, state(rows, []), rows, pending: [c.list.([alice, bob], [bob])], loaded: c.rows)
        assert Enum.map(Recovery.shown(after_it, rows, ["a"])["a"]["table_rows"], & &1["id"]) == expected
        assert Map.keys(left) == if(saved == "Al", do: [], else: ["a"])
      end
    end

    test "are without the ones their editor has taken out of a new block that a save has stored", c do
      cells = [%Var{id: 30, key: "name", type: :string, value: "Carol"}]
      rows = c.rows ++ [entry_block("n", 2, table_rows: [%TableRow{id: 3, sync_uid: "new", vars: cells}])]
      %{"table_rows" => [%{"vars" => [cell]} = row]} = Ops.block_params(List.last(rows).block)
      row = %{row | "id" => nil, "vars" => [%{cell | "id" => nil}]}
      insert = {:insert, "n", :end, %{"block" => %{"uid" => "n", "module_id" => 5, "table_rows" => [row]}}}
      held = state(c.rows, [{insert, by(:ann, 1)}])
      now = Ops.from_entry_blocks(rows)

      for change <- [[], {:list, [row], []}], out = {:set_field, "n", ["block", "table_rows"], change, nil} do
        {after_it, left} = late(held, now, rows, pending: [out], loaded: c.rows)
        assert {shown(after_it, "n"), left} == {%{"table_rows" => []}, %{}}
      end
    end

    test "have the cell somebody has changed when an editor's change is to all of them", c do
      in_row = &["block", {:at, "table_rows", {"sync_uid", "r1"}, []} | &1]
      cell = &{:set_field, "a", in_row.([{:at, "vars", &1, []}, &2]), &3, nil}
      all = &{:set_field, "a", in_row.(["vars"]), &1, nil}
      cells = [%{"key" => "name", "value" => "Ann"}, %{"key" => "portrait"}]
      now = state(c.both, [{cell.({"key", "portrait"}, "image_id", 5), by(:bob, 2)}])

      {after_it, %{}} = late(c.both, now, c.rows, pending: [all.(cells)])
      assert [%{"vars" => [%{"value" => "Ann"}, %{"image_id" => 5}]} | _] = shown(after_it, "a")["table_rows"]

      # Two of one key are one value
      vars = for {id, name} <- [{10, "Alice"}, {11, "Alicia"}], do: %Var{id: id, key: "name", type: :string, value: name}
      rows = [entry_block("a", 1, table_rows: [%TableRow{id: 1, sync_uid: "r1", vars: vars}])]
      now = state(rows, [{cell.({"twin_id", "11"}, "value", "Bob"), by(:bob, 1)}])
      pending = [all.(for name <- ["Ann", "Alicia"], do: %{"key" => "name", "value" => name})]

      # Confirmed or not
      for {held, opts} <- [
            {Ops.from_entry_blocks(rows), [pending: pending]},
            {state(rows, for(op <- pending, do: {op, by(:ann, 1)})), [began: []]}
          ] do
        {after_it, left} = late(held, now, rows, opts)
        assert after_it == now
        assert %{"a" => %{"fields" => [_ | _]}} = left
      end
    end

    test "that a save wrote meanwhile stay, whatever is changed in the ones before", c do
      carol = %TableRow{id: 3, sync_uid: "r3", vars: [%Var{id: 30, key: "name", type: :string, value: "Carol"}]}
      rows = [entry_block("a", 1, table_rows: hd(c.rows).block.table_rows ++ [carol])]
      [alice, bob] = c.saved

      path = [
        "block",
        {:at, "table_rows", {"sync_uid", "r1"}, [%{"id" => 1, "sync_uid" => "r1"}, %{"id" => 2, "sync_uid" => "r2"}]},
        {:at, "vars", {"key", "name"}, []},
        "value"
      ]

      for {op, expected} <- [
            {{:set_field, "a", path, "Alicia", 1}, [1, 2, 3]},
            {c.list.([alice, bob], [bob, alice]), [2, 3, 1]},
            {c.list.([alice, bob], [bob]), [2, 3]},
            # after the one it was put after
            {c.list.([alice, bob], [alice, bob, c.carol]), [1, 2, "new", 3]}
          ] do
        now = Ops.from_entry_blocks(rows)
        {after_it, %{}} = late(Ops.from_entry_blocks(c.rows), now, rows, pending: [op], loaded: c.rows)
        assert names(after_it) == expected
      end
    end

    # A row that wasn't saved is in a change to the list as its editor had it
    test "have what a save wrote in them meanwhile, when their list is changed", c do
      [%{vars: [name | cells]} = alice, bob] = hd(c.rows).block.table_rows
      rows = [entry_block("a", 1, table_rows: [%{alice | vars: [%{name | value: "Alicia"} | cells]}, bob])]
      new = &Map.merge(&1, %{"id" => nil, "vars" => Enum.map(&1["vars"], fn var -> %{var | "id" => nil} end)})
      [was, other] = had = Enum.map(c.saved, new)
      loaded = [entry_block("a", 1)]
      held = state(loaded, [{c.list.([], had), by(:ann, 1)}])

      for {changed, expected} <- [{[other, was], [2, 1]}, {[was], [1]}] do
        # A new session has the ids of the rows by their names for work that it holds alone
        now = rows |> Ops.from_entry_blocks() |> Ops.keep_rows()
        {after_it, %{}} = late(held, now, rows, pending: [c.list.(had, changed)], loaded: loaded)
        table_rows = Recovery.shown(after_it, rows, ["a"])["a"]["table_rows"]
        assert Enum.map(table_rows, & &1["id"]) == expected
        assert %{"vars" => [%{"value" => "Alicia"} | _]} = Enum.find(table_rows, &(&1["id"] == 1))
      end
    end
  end

  # One that was closed for a while was the first back, or somebody who has just opened the entry
  describe "in a session that began without the editor's work" do
    test "it is later than what the session began with, when they had seen that, and earlier than what was done there" do
      rows = for {uid, n} <- [{"a", 1}, {"b", 2}, {"c", 3}], do: entry_block(uid, n)
      bobs = state(rows, for({uid, n} <- [{"a", 1}, {"b", 2}], do: {described(uid, "Bob, first"), by(:bob, n)}))
      held = state(bobs, for({uid, n} <- [{"a", 1}, {"b", 2}, {"c", 3}], do: {described(uid, "Ann"), by(:ann, n)}))
      now = state(bobs, [{described("b", "Bob, again"), by(:bob, 9)}])

      {after_it, left} = late(held, now, rows, began: [{1, 5}], known: Ops.operation_ids(bobs))
      assert for(uid <- ~w(a b c), do: shown(after_it, uid)["description"]) == ["Ann", "Bob, again", "Ann"]
      assert values(left) == %{"b" => "Ann"}
    end

    test "a new block comes, and one that would take a colleague's later work along isn't taken out" do
      container = entry_block("c", 1, type: :container, children: [entry_block("k", 3).block])
      rows = [container, entry_block("b", 2)]

      held =
        state(rows, [
          {{:insert, "n", 2, %{"block" => %{"uid" => "n", "description" => "Ann"}}}, by(:ann, 1)},
          {{:delete, "c"}, by(:ann, 2)}
        ])

      now = state(rows, [{{:set_field, "k", ["description"], "Bob", nil}, by(:bob, 1)}])

      {after_it, left} = late(held, now, rows, began: [])
      assert after_it.order == ["c", "b", "n"]
      assert after_it.child_order["c"] == ["k"]
      assert %{"c" => %{"removed" => true}, "k" => %{"removed" => true, "in" => "c"}} = left
    end

    test "what somebody had saved over isn't brought back, and is left" do
      rows = [entry_block("a", 1, description: "Old")]
      saved = [entry_block("a", 1, description: "Bob, saved")]
      held = state(rows, [{described("a", "Ann"), by(:ann, 1)}])

      {after_it, left} = late(held, Ops.from_entry_blocks(saved), saved, loaded: rows, began: [])
      assert shown(after_it, "a") == %{}
      assert values(left) == %{"a" => "Ann"}
    end

    test "a pending version is nobody's, and earlier than an editor's work on it" do
      rows = [entry_block("a", 1)]
      version = [{described("a", "Loaded"), by(nil, 1)}]
      held = rows |> state(version) |> state([{described("a", "Ann"), by(:ann, 1)}])
      {after_it, %{}} = late(held, state(rows, version), rows, began: [])
      assert shown(after_it, "a")["description"] == "Ann"
    end
  end
end

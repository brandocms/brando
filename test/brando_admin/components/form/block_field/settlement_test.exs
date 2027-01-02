defmodule BrandoAdmin.Components.Form.BlockField.SettlementTest do
  # What a save leaves pending in lists, places and new blocks, from the rows
  # before it, the ones it asked for, the ones the context returned and the ones
  # that are stored. test/brando_admin/live/block_settlement_test.exs has the
  # same through real forms.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.EditSession.Data
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.Villain.Blocks.GalleryBlock
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias Brando.Villain.Blocks.TextBlock
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ground
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias Ecto.Changeset

  defp entry_block(uid, id, opts \\ []), do: %{id: id, block: block(uid, id * 10, opts)}

  defp block(uid, id, opts) do
    struct(
      %Block{uid: uid, id: id, type: :module, children: [], refs: [], vars: [], table_rows: [], block_identifiers: []},
      opts
    )
  end

  # A table row by its id and sync uid, with one cell
  defp row({id, sync_uid, value}) do
    var = %Var{id: id && id * 100, key: "name", type: :string, value: value}
    %TableRow{id: id, sync_uid: sync_uid, vars: [var]}
  end

  defp table(rows), do: [entry_block("a", 1, table_rows: Enum.map(rows, &row/1))]

  defp by(who, n \\ 1), do: Authors.operation(who, :default, "#{who}:#{n}")

  defp apply_all(state, ops) do
    Enum.reduce(ops, state, fn {op, by}, state ->
      {:ok, state} = Ops.apply_op(state, op, by)
      state
    end)
  end

  # The session after a save that asked for `asked`, was given `returned` back
  # and finds `stored`
  defp after_save(ops, before, asked, returned, stored) do
    collected = before |> Ops.from_entry_blocks() |> apply_all(ops)
    save = %{before: before, changesets: Enum.map(asked, &%Changeset{data: &1, action: :update}), returned: returned}
    ground = Ground.stored(stored)
    left = Settlement.after_save(collected, save, ground)
    {left, ground.ops |> Settlement.make_again(left, collected) |> elem(0)}
  end

  defp who(state, uid), do: state |> Ops.marks(uid) |> Authors.accounts() |> Enum.sort()

  # The rows the next save writes: names and cells
  defp rows(state) do
    {:ok, params} = Ops.materialize_root(state, "a")

    for row <- get_in(params, ["block", "table_rows"]) || [],
        do: {row["id"] || row["sync_uid"], row["vars"] && hd(row["vars"])["value"]}
  end

  defp params(rows), do: Ops.block_params(block("a", 10, table_rows: Enum.map(rows, &row/1)))["table_rows"]
  defp list(before, now), do: {:set_field, "a", ["block", "table_rows"], {:list, params(before), params(now)}, nil}

  defp cell(name, value) do
    path = ["block", {:at, "table_rows", name, []}, {:at, "vars", {"key", "name"}, [%{"key" => "name"}]}, "value"]
    {:set_field, "a", path, value, nil}
  end

  @ann {1, "r1", "Ann"}
  @bob {2, "r2", "Bob"}
  @new {nil, "new", "New"}

  describe "the rows of a list" do
    test "an added one the context leaves out is added again, beside one another write added" do
      {left, state} =
        after_save(
          [{list([@ann], [@ann, @new]), by(:ann)}],
          table([@ann]),
          table([@ann, @new]),
          table([@ann]),
          table([@ann, @bob])
        )

      assert [_] = left
      assert [{1, _}, {"new", "New"}, {2, _}] = rows(state)
      assert who(state, "a") == [:ann]
    end

    test "a removed one the context keeps is removed again" do
      {_left, state} =
        after_save(
          [{list([@ann, @bob], [@bob]), by(:ann)}],
          table([@ann, @bob]),
          table([@bob]),
          table([@ann, @bob]),
          table([@ann, @bob])
        )

      assert [{2, _}] = rows(state)
      assert who(state, "a") == [:ann]
    end

    test "each cell is told by itself" do
      ops = [{cell({"sync_uid", "r1"}, "By Ann"), by(:ann)}, {cell({"sync_uid", "r2"}, "By Bob"), by(:bob)}]
      stored = table([{1, "r1", "By Ann"}, @bob])
      asked = table([{1, "r1", "By Ann"}, {2, "r2", "By Bob"}])
      {left, state} = after_save(ops, table([@ann, @bob]), asked, stored, stored)

      assert [_] = left
      assert List.last(rows(state)) == {2, "By Bob"}
      assert who(state, "a") == [:bob]
    end

    test "an added one keeps what somebody else put in it" do
      ops = [{list([@ann], [@ann, @new]), by(:ann)}, {cell({"sync_uid", "new"}, "By Bob"), by(:bob)}]

      {_left, state} =
        after_save(ops, table([@ann]), table([@ann, {nil, "new", "By Bob"}]), table([@ann]), table([@ann]))

      assert List.last(rows(state)) == {"new", "By Bob"}
      assert who(state, "a") == [:ann, :bob]
    end

    test "one that is stored without its cell has that left alone" do
      stored = table([@ann, {3, "new", nil}])

      {_left, state} =
        after_save([{list([@ann], [@ann, @new]), by(:ann)}], table([@ann]), table([@ann, @new]), stored, stored)

      assert List.last(rows(state)) == {3, "New"}
      assert who(state, "a") == [:ann]
    end

    test "all of it stored leaves nothing" do
      stored = table([@bob, @ann, {3, "new", "New"}])
      ops = [{list([@ann, @bob], [@bob, @ann, @new]), by(:ann)}]
      assert {[], _state} = after_save(ops, table([@ann, @bob]), table([@bob, @ann, @new]), stored, stored)
    end
  end

  describe "where a block is" do
    defp tree(children), do: [entry_block("a", 1, children: Enum.map(children, &block(&1, 50, [])))]

    test "is still to be saved when the order is the one from before" do
      {left, state} =
        after_save(
          [{{:reorder_children, "a", ~w(y z x)}, by(:ann)}],
          tree(~w(x y z)),
          tree(~w(y z x)),
          tree(~w(x y z)),
          tree(~w(x y z))
        )

      assert [_] = left
      assert state.child_order["a"] == ~w(y z x)
      assert who(state, "x") == [:ann]
    end

    test "is the context's to decide when it puts them in an order of its own" do
      stored = tree(~w(z y x))

      assert {[], _state} =
               after_save(
                 [{{:reorder_children, "a", ~w(y z x)}, by(:ann)}],
                 tree(~w(x y z)),
                 tree(~w(y z x)),
                 stored,
                 stored
               )
    end

    test "under another parent goes back there, with its author" do
      before = two(~w(x y), [])
      asked = two(~w(y), ~w(x))
      {left, state} = after_save([{{:move_to_parent, "x", "b", :end}, by(:bob)}], before, asked, before, before)

      assert [{{:move_to_parent, "x", "b", :end}, _}] = left
      assert {state.parents["x"], state.child_order["a"]} == {"b", ["y"]}
      assert who(state, "x") == [:bob]
    end

    test "is what the context gave back, not what a callback made of it since" do
      root = &Enum.map(&1, fn uid -> entry_block(uid, String.to_charlist(uid) |> hd()) end)
      returned = root.(~w(c a b))
      stored = root.(~w(b a c))
      {left, state} = after_save([{{:move, "c", 0}, by(:ann)}], root.(~w(a b c)), returned, returned, stored)
      assert [{{:reorder, ~w(c b a)}, _}] = left
      assert {state.order, who(state, "c")} == {~w(c b a), [:ann]}
      # stored as it was given back, it is settled
      assert {[], _state} = after_save([{{:move, "c", 0}, by(:ann)}], root.(~w(a b c)), returned, returned, returned)

      before = two(~w(x y), []) ++ [entry_block("c", 3)]
      asked = two(~w(y), ~w(x)) ++ [entry_block("c", 3)]
      stored = two(~w(y), []) ++ [entry_block("c", 3, children: [block("x", 50, [])])]
      {_left, state} = after_save([{{:move_to_parent, "x", "b", :end}, by(:ann)}], before, asked, asked, stored)
      assert state.parents["x"] == "b"
    end

    test "is not proven by the blocks others added beside it" do
      root = &Enum.map(&1, fn uid -> entry_block(uid, String.to_charlist(uid) |> hd()) end)
      ops = [{{:move, "b", 0}, by(:ann)}, {{:insert, "n", :end, %{"block" => %{"uid" => "n"}}}, by(:bob)}]
      stored = root.(~w(a b n))
      {_left, state} = after_save(ops, root.(~w(a b)), root.(~w(b a n)), stored, stored)
      assert {state.order, who(state, "b")} == {~w(b a n), [:ann]}
    end

    # A context gives back the entry it wrote with its blocks in the order they
    # were sent in
    test "is where the context's own sequence puts it" do
      in_places = &[entry_block("a", 1, children: for({uid, n} <- &1, do: block(to_string(uid), 50, sequence: n)))]
      returned = in_places.(y: 1, x: 0)
      ops = [{{:reorder_children, "a", ~w(y x)}, by(:ann)}]
      before = in_places.(x: 0, y: 1)
      assert {[_], _} = after_save(ops, before, in_places.(y: 0, x: 1), returned, before)
      # its own order, when it is another one than before
      three = in_places.(x: 0, y: 1, z: 2)
      own = in_places.(y: 1, z: 0, x: 2)
      stored = in_places.(z: 0, y: 1, x: 2)
      ops = [{{:reorder_children, "a", ~w(y z x)}, by(:ann)}]
      assert {[], _} = after_save(ops, three, in_places.(y: 0, z: 1, x: 2), own, stored)
    end
  end

  # The blocks `a` and `b` with these under them
  defp two(a, b) do
    for {uid, id, children} <- [{"a", 1, a}, {"b", 2, b}],
        do: entry_block(uid, id, children: Enum.map(children, &block(&1, 50, [])))
  end

  describe "a block dragged to another parent" do
    defp full(uid, id, text) do
      data = %TextBlock{type: "text", data: %TextBlock.Data{text: text}}
      block(uid, id, refs: [%Ref{id: id, uid: uid <> "-ref", name: "body", data: data}])
    end

    defp text(state, uid) do
      {:ok, params} = Ops.materialize_child(state, uid)
      get_in(params, ["refs", Access.at(0), "data", "data", "text"])
    end

    defp set_text(uid, name, value),
      do: {:set_field, uid, [{:at, "refs", name, [Map.new([name])]}, "data", "data", "text"], value, nil}

    setup do
      child = full("child", 60, "Under x")
      x = %{full("x", 50, "Stored") | children: [child]}
      rows = [entry_block("a", 1, children: [x]), entry_block("b", 2)]
      %{rows: rows, drag: {:move_to_parent, "x", "b", :end}}
    end

    # What it holds is not in the move: whoever writes it has that from its row
    test "has what was changed in it, whoever did, and not what the copy replaced", %{rows: rows, drag: drag} do
      ops = [
        {set_text("x", {"uid", "x-ref"}, "Replaced"), by(:ann, 1)},
        {drag, by(:bob, 1)},
        {set_text("child", {"uid", "child-ref"}, "By Bob"), by(:bob, 2)},
        {{:set_field, "x", ["anchor"], "by-cat", nil}, by(:cat, 1)}
      ]

      state = after_copy(ops, ["ann:1"], rows, rows)
      assert {state.child_order["b"], state.child_order["x"]} == {["x"], ["child"]}
      assert {text(state, "x"), text(state, "child"), state.diffs["x"]["anchor"]} == {nil, "By Bob", "by-cat"}
      assert {who(state, "x"), who(state, "child")} == {[:bob, :cat], [:bob]}
    end

    test "keeps the pictures somebody chose for a gallery in it" do
      object = &%GalleryObject{id: &1, image_id: &1 * 10, sequence: &2}
      gallery = %Gallery{id: 9, gallery_objects: [object.(1, 0), object.(2, 1)]}
      ref = %Ref{id: 50, uid: "x-ref", name: "gallery", gallery_id: 9, gallery: gallery}
      rows = [entry_block("a", 1, children: [block("x", 50, refs: [ref])]), entry_block("b", 2)]

      path = [
        {:at, "refs", {"uid", "x-ref"}, [%{"id" => 50, "uid" => "x-ref"}]},
        {:map, "gallery", %{"id" => 9}},
        "gallery_objects"
      ]

      [one, two] = for {id, image} <- [{1, 10}, {2, 20}], do: %{"id" => id, "image_id" => image}
      change = {:set_field, "x", path, {:list, [one, two], [two, %{"image_id" => 30}]}, nil}

      state = after_copy([{{:move_to_parent, "x", "b", :end}, by(:bob)}, {change, by(:ann)}], [], rows, rows)
      {:ok, %{"refs" => [%{"gallery" => %{"gallery_objects" => objects}}]}} = Ops.materialize_child(state, "x")
      assert Enum.map(objects, &(&1["id"] || &1["image_id"])) == [2, 30]
    end

    # Its rows are new ones there, with the names they had
    test "has what a context left out of it, when the move itself is stored", %{rows: rows, drag: drag} do
      ops = [
        {set_text("x", {"uid", "x-ref"}, "By Ann"), by(:ann)},
        {drag, by(:bob)},
        {{:set_field, "x", ["anchor"], "by-cat", nil}, by(:cat)}
      ]

      there = fn text, anchor, id ->
        [entry_block("a", 1), entry_block("b", 2, children: [%{full("x", id, text) | anchor: anchor, children: []}])]
      end

      stored = there.("Stored", "by-cat", 70)
      {left, state} = after_save(ops, rows, there.("By Ann", "by-cat", nil), stored, stored)
      assert [{{:set_field, "x", [{:at, "refs", {"uid", "x-ref"}, [%{"id" => 70}]} | _], "By Ann", nil}, authors}] = left
      assert {text(state, "x"), who(state, "x")} == {"By Ann", [:ann]}

      # nobody has replaced it since
      session = rows |> Ops.from_entry_blocks() |> apply_all(ops)
      assert Ops.pending?(session, authors)
      # and nothing is left when it is stored
      stored = there.("By Ann", "by-cat", 70)
      assert {[], _state} = after_save(ops, rows, there.("By Ann", "by-cat", nil), stored, stored)
    end

    test "has what a context left out of a variable, and of a gallery's pictures" do
      vars = for {id, key} <- [{1, "cover"}, {2, "photo"}], do: %Var{id: id, key: key, type: :image}
      gallery = %Gallery{id: 9, gallery_objects: for(id <- [1, 2], do: %GalleryObject{id: id, image_id: id * 10})}
      ref = %Ref{id: 5, uid: "x-ref", name: "gallery", gallery_id: 9, gallery: gallery}
      rows = [entry_block("a", 1, children: [block("x", 50, vars: vars, refs: [ref])]), entry_block("b", 2)]

      object = [
        {:map, "gallery", %{"id" => 9}},
        {:at, "gallery_objects", {"uid", "g2"}, [%{"id" => 1, "uid" => "g1"}, %{"id" => 2, "uid" => "g2"}]},
        "config"
      ]

      ops = [
        {{:set_field, "x",
          [{:at, "vars", {"key", "photo"}, [%{"id" => 1, "key" => "cover"}, %{"id" => 2, "key" => "photo"}]}, "image_id"],
          7, nil}, by(:ann, 1)},
        {{:set_field, "x", [{:at, "refs", {"uid", "x-ref"}, [%{"id" => 5, "uid" => "x-ref"}]} | object],
          %{"alt" => "Ann"}, nil}, by(:ann, 2)},
        {{:move_to_parent, "x", "b", :end}, by(:bob)}
      ]

      picked = [%Var{key: "cover", type: :image}, %Var{key: "photo", type: :image, image_id: 7}]
      objects = [%GalleryObject{image_id: 10}, %GalleryObject{image_id: 20, config: %{"alt" => "Ann"}}]
      changed = %{ref | id: nil, gallery_id: nil, gallery: %Gallery{gallery_objects: objects}}
      asked = [entry_block("a", 1), entry_block("b", 2, children: [block("x", nil, vars: picked, refs: [changed])])]

      {_left, state} = after_save(ops, rows, asked, rows, rows)
      assert %{"vars" => vars, "refs" => [%{"gallery" => %{"gallery_objects" => objects}}]} = state.diffs["x"]
      assert for(var <- vars, do: {var["id"], var["image_id"]}) == [{1, nil}, {2, 7}]
      assert for(object <- objects, do: {object["id"], object["config"]}) == [{1, %{}}, {2, %{"alt" => "Ann"}}]
      assert {state.parents["x"], who(state, "x")} == {"b", [:ann, :bob]}
    end

    test "is not removed with the block it was dragged out of", %{rows: rows, drag: drag} do
      state = after_copy([{drag, by(:bob, 1)}, {{:delete, "a"}, by(:bob, 2)}], [], rows, rows)
      assert {state.order, state.deleted, state.child_order["b"]} == {["b"], ["a"], ["x"]}
      # nor when the copy replaced the drag, and the removal is all that is left
      state = after_copy([{drag, by(:bob, 1)}, {{:delete, "a"}, by(:bob, 2)}], ["bob:1"], rows, rows)
      assert {state.order, state.deleted, state.child_order["b"]} == {["b"], ["a"], ["x"]}
    end

    test "goes into a new block with the block", %{rows: rows} do
      ops = [
        {{:insert, "n", :end, %{"block" => %{"uid" => "n"}}}, by(:bob, 1)},
        {{:move_to_parent, "x", "n", :end}, by(:bob, 2)},
        {set_text("x", {"uid", "x-ref"}, "By Ann"), by(:ann)}
      ]

      state = after_copy(ops, [], rows, rows)
      assert {state.child_order["n"], state.child_order["a"], text(state, "x")} == {["x"], [], "By Ann"}
      # the context left out the new block, and with it the one that was moved
      # there: that is a new one too now, with all it held
      stored = [entry_block("a", 1), entry_block("b", 2)]
      {_left, state} = after_save(ops, rows, stored, stored, stored)
      assert {state.child_order["n"], text(state, "x"), text(state, "child")} == {["x"], "By Ann", "Under x"}
      assert {who(state, "x"), who(state, "child"), state.statuses["x"]} == {[:ann, :bob], [], :inserted}
    end
  end

  # Work whose block, or the one it was put in, the rows do not have: the
  # session answers with the blocks it could not make it again for, which their
  # editors bring back (`Brando.EditSession`)
  describe "in the session, work with no place in the rows" do
    defp rebased(ops, replaced, base, rows) do
      base = Ops.from_entry_blocks(base)
      {:seeded, data} = Data.join(Data.new(1), :blocks, base, base)

      data =
        Enum.reduce(ops, data, fn {op, by}, data ->
          {:ok, data} = Data.apply_op(data, :blocks, op, nil, by)
          data
        end)

      left = data |> Data.state(:blocks) |> Settlement.unsaved(replaced, base, Ground.stored(rows))
      data = Data.mark_save(data, :blocks, :saver, 0)
      {:ok, data, conflicts} = Data.rebase(data, :blocks, Ops.from_entry_blocks(rows), {:client, :saver}, 0, left)
      {Data.state(data, :blocks), Enum.sort(conflicts)}
    end

    test "is named: a change in a root" do
      rows = [entry_block("a", 1), entry_block("b", 2)]
      change = {:set_field, "a", ["block", "description"], "By Bob", nil}
      assert {_state, ["a"]} = rebased([{change, by(:bob)}], [], rows, tl(rows))
      # not one the copy replaced
      assert {_state, []} = rebased([{change, by(:bob)}], ["bob:1"], rows, tl(rows))
    end

    # Nobody but the rows it was saved in has another name for its ref than the id
    test "is named: a text in a saved block" do
      rows = [%{id: 1, block: full("a", 10, "Stored")}, entry_block("b", 2)]
      {:set_field, "a", path, text, nil} = set_text("a", {"id", 10}, "By Bob")
      change = {:set_field, "a", ["block" | path], text, nil}
      assert {_state, ["a"]} = rebased([{change, by(:bob)}], [], rows, tl(rows))
    end

    test "is named: a new block in one that is gone" do
      rows = [entry_block("a", 1), entry_block("b", 2)]

      ops = [
        {{:insert, "n", :end, %{"block" => %{"uid" => "n"}}}, by(:bob, 1)},
        {{:insert_child, "n", "in-n", :end, %{"uid" => "in-n"}}, by(:bob, 2)},
        {{:insert_child, "a", "in-a", :end, %{"uid" => "in-a"}}, by(:bob, 3)}
      ]

      assert {state, ["in-n"]} = rebased(ops, ["bob:1"], rows, rows)
      assert state.child_order["a"] == ["in-a"]
      assert {_state, ["in-a", "in-n"]} = rebased(ops, ["bob:1"], rows, tl(rows))
    end

    test "is named: a block moved into one that is gone, or that is gone itself" do
      rows = two(~w(x), []) ++ [entry_block("c", 3)]
      ops = [{{:move_to_parent, "x", "b", :end}, by(:bob)}]
      assert {%{parents: %{"x" => "a"}}, ["x"]} = rebased(ops, [], rows, two(~w(x), []) |> List.delete_at(1))
      assert {_state, ["x"]} = rebased(ops, [], rows, two([], []))
    end

    test "is named: a block that is gone, moved into a new one" do
      rows = two(~w(x), [])

      ops = [
        {{:insert, "n", :end, %{"block" => %{"uid" => "n"}}}, by(:bob, 1)},
        {{:move_to_parent, "x", "n", :end}, by(:bob, 2)}
      ]

      assert {%{order: ~w(a b n), parents: parents}, ["x"]} = rebased(ops, [], rows, two([], []))
      assert parents == %{}
    end
  end

  describe "a context that gives the entry back without its blocks" do
    @described {:set_field, "a", ["block", "description"], "Y", nil}

    test "proves what is stored as it was asked for" do
      before = [entry_block("a", 1, description: "X"), entry_block("b", 2)]
      asked = [entry_block("a", 1, description: "Y"), entry_block("b", 2)]

      for returned <- [%Ecto.Association.NotLoaded{}, Enum.map(asked, &%{&1 | block: %Ecto.Association.NotLoaded{}})] do
        assert {[], _state} = after_save([{@described, by(:ann)}], before, asked, returned, asked)
        # a callback's own value is no answer to hers
        stored = [entry_block("a", 1, description: "Z"), entry_block("b", 2)]
        {_left, state} = after_save([{@described, by(:ann)}], before, asked, returned, stored)
        assert {state.diffs["a"]["block"]["description"], who(state, "a")} == {"Y", [:ann]}
      end
    end

    test "nor with some of what is in them" do
      ref = &%Ref{id: 5, uid: "r", name: "body", data: %TextBlock{type: "text", data: %TextBlock.Data{text: &1}}}
      rows = &[entry_block("a", 1, refs: [ref.(&1)])]
      path = ["block", {:at, "refs", {"uid", "r"}, [%{"id" => 5, "uid" => "r"}]}, "data", "data", "text"]
      returned = [entry_block("a", 1, refs: %Ecto.Association.NotLoaded{})]
      change = {:set_field, "a", path, "Y", nil}
      assert {[], _state} = after_save([{change, by(:ann)}], rows.("X"), rows.("Y"), returned, rows.("Y"))
    end

    test "proves the place of a block too" do
      before = tree(~w(x y z))
      asked = tree(~w(y z x))
      ops = [{{:reorder_children, "a", ~w(y z x)}, by(:ann)}]
      assert {[], _state} = after_save(ops, before, asked, nil, asked)
      assert {[_], _state} = after_save(ops, before, asked, nil, tree(~w(z y x)))
    end
  end

  test "a region under its new name is settled, though what allowed it is never stored" do
    slot = &block("s", 50, type: :slot, slot_kind: :region, slot_name: &1, slot_remap: &2)
    before = [entry_block("a", 1, children: [slot.("old", nil)])]
    asked = [entry_block("a", 1, children: [slot.("new", "token")])]
    stored = [entry_block("a", 1, children: [slot.("new", nil)])]
    ops = [{{:remap_slot, "s", nil, %{"slot_name" => "new", "slot_remap" => "token"}}, by(:ann)}]
    assert {[], _state} = after_save(ops, before, asked, asked, stored)

    # left out by the context, it needs it again
    {_left, state} = after_save(ops, before, asked, before, before)
    assert state.diffs["s"] == %{"slot_name" => "new", "slot_remap" => "token"}
  end

  test "a block's refs are the same in any order" do
    refs = &[entry_block("a", 1, refs: for({id, uid} <- &1, do: %Ref{id: id, uid: uid, name: uid}))]
    new = [%{"uid" => "s2", "name" => "s2"}, %{"uid" => "s1", "name" => "s1"}]
    reset = {:set_field, "a", ["block", "refs"], {:list, [%{"id" => 1, "uid" => "r1"}], new}, nil}
    asked = refs.([{nil, "s2"}, {nil, "s1"}])
    stored = refs.([{2, "s1"}, {3, "s2"}])
    assert {[], _state} = after_save([{reset, by(:ann)}], refs.([{1, "r1"}]), asked, asked, stored)
  end

  test "a removed entry of a selection is removed again after a working copy's save" do
    rows = [entry_block("a", 1, block_identifiers: for(id <- [1, 2], do: %BlockIdentifier{id: id, identifier_id: id}))]
    [one, two] = for id <- [1, 2], do: %{"id" => id, "identifier_id" => id}

    for {now, left} <- [{[two], [2]}, {[], []}] do
      state =
        after_copy(
          [{{:set_field, "a", ["block", "block_identifiers"], {:list, [one, two], now}, nil}, by(:ann)}],
          [],
          rows,
          rows
        )

      assert Enum.map(state.diffs["a"]["block"]["block_identifiers"], & &1["id"]) == left
    end
  end

  describe "a selection in a block that moved, which is written with new rows" do
    setup do
      block = fn id, picks ->
        block("x", id, block_identifiers: for(n <- picks, do: %BlockIdentifier{id: id + n, identifier_id: n}))
      end

      before = [entry_block("a", 1, children: [block.(50, [1, 3])]), entry_block("b", 2)]
      moved = {{:move_to_parent, "x", "b", :end}, by(:bob)}
      saved = &[entry_block("a", 1), entry_block("b", 2, children: [block.(70, &1)])]

      left = fn {value, asked} ->
        pick = {:set_field, "x", ["block_identifiers"], value, nil}
        after_save([moved, {pick, by(:ann)}], before, saved.(asked), saved.([1, 3]), saved.([1, 3]))
      end

      {:ok, left: left}
    end

    # A form sends the entries whole
    test "has an entry again that the context left out", %{left: left} do
      {left, state} = left.({for(n <- [2, 1, 3], do: %{"identifier_id" => n}), [2, 1, 3]})
      assert [_] = left
      assert Enum.map(state.diffs["x"]["block_identifiers"], & &1["identifier_id"]) == [2, 1, 3]
      assert who(state, "x") == [:ann]
    end

    test "has one taken out again that the context kept", %{left: left} do
      [one, three] = for n <- [1, 3], do: %{"id" => 50 + n, "identifier_id" => n}
      {left, state} = left.({{:list, [one, three], [three]}, [3]})
      assert [_] = left
      assert Enum.map(state.diffs["x"]["block_identifiers"], & &1["id"]) == [73]
      assert who(state, "x") == [:ann]
    end
  end

  test "a gallery with a picture added twice has what was changed in the others" do
    gallery = %Gallery{id: 9, gallery_objects: [%GalleryObject{id: 1, image_id: 10}]}
    rows = [entry_block("a", 1, refs: [%Ref{id: 5, uid: "r", name: "album", gallery_id: 9, gallery: gallery}])]

    path = [
      "block",
      {:at, "refs", {"uid", "r"}, [%{"id" => 5, "uid" => "r"}]},
      {:map, "gallery", %{"id" => 9}},
      "gallery_objects"
    ]

    twice = [%{"id" => 1, "image_id" => 10, "config" => %{"alt" => "Alt"}}, %{"image_id" => 20}, %{"image_id" => 20}]
    state = after_copy([{{:set_field, "a", path, twice, nil}, by(:ann)}], [], rows, rows)
    assert [%{"gallery" => %{"gallery_objects" => ^twice}}] = state.diffs["a"]["block"]["refs"]
  end

  test "a picture goes back in a gallery alone, beside the ones that are saved, when others have added one twice" do
    gallery = %Gallery{id: 9, gallery_objects: [%GalleryObject{id: 1, image_id: 10}]}
    rows = [entry_block("a", 1, refs: [%Ref{id: 5, uid: "r", name: "album", gallery_id: 9, gallery: gallery}])]

    path = [
      "block",
      {:at, "refs", {"uid", "r"}, [%{"id" => 5, "uid" => "r"}]},
      {:map, "gallery", %{"id" => 9}},
      "gallery_objects"
    ]

    one = %{"id" => 1, "uid" => "g1", "image_id" => 10}
    anns = %{"uid" => "anns", "image_id" => 20}
    bobs = for uid <- ~w(one two), do: %{"uid" => uid, "image_id" => 30}

    ops = [
      {{:set_field, "a", path, {:list, [one], [one, anns]}, nil}, by(:ann)},
      {{:set_field, "a", path, {:list, [one, anns], [one, anns | bobs]}, nil}, by(:bob)}
    ]

    state = after_copy(ops, ["bob:1"], rows, rows)
    assert [%{"gallery" => %{"gallery_objects" => objects}}] = state.diffs["a"]["block"]["refs"]
    assert Enum.map(objects, &(&1["id"] || &1["image_id"])) == [1, 20]
  end

  test "a row a working copy's save replaced is gone, and one somebody else added beside it stays" do
    rows = [
      entry_block("a", 1,
        vars: [%Var{id: 5, key: "title", type: :string, label: %{"en" => "Title"}}],
        table_rows: [%TableRow{id: 7, sync_uid: "one", vars: []}]
      )
    ]

    for {list, name, saved} <- [
          {"vars", "key", %{"id" => 5, "key" => "title"}},
          {"table_rows", "sync_uid", %{"id" => 7, "sync_uid" => "one"}}
        ] do
      [anns, bobs] = for who <- ~w(anns bobs), do: %{name => who}
      path = ["block", list]

      ops = [
        {{:set_field, "a", path, {:list, [saved], [saved, anns]}, nil}, by(:ann)},
        {{:set_field, "a", path, {:list, [saved, anns], [saved, anns, bobs]}, nil}, by(:bob)}
      ]

      left = fn replaced ->
        ops |> after_copy(replaced, rows, rows) |> get_in([Access.key(:diffs), "a", "block", list])
      end

      assert Enum.map(left.(["bob:1"]), &(&1["id"] || &1[name])) == [saved["id"], "anns"]
      assert Enum.map(left.(["ann:1"]), &(&1["id"] || &1[name])) == [saved["id"], "bobs"]
      assert Enum.map(left.([]), &(&1["id"] || &1[name])) == [saved["id"], "anns", "bobs"]
    end
  end

  test "a picture taken out of a gallery and added again is another one" do
    gallery = %Gallery{id: 9, gallery_objects: [%GalleryObject{id: 1, image_id: 10}, %GalleryObject{id: 2, image_id: 20}]}
    rows = [entry_block("a", 1, refs: [%Ref{id: 5, uid: "r", name: "album", gallery_id: 9, gallery: gallery}])]

    path = [
      "block",
      {:at, "refs", {"uid", "r"}, [%{"id" => 5, "uid" => "r"}]},
      {:map, "gallery", %{"id" => 9}},
      "gallery_objects"
    ]

    [one, two] = for {id, image} <- [{1, 10}, {2, 20}], do: %{"id" => id, "uid" => "g#{id}", "image_id" => image}

    ops = [
      {{:set_field, "a", path, {:list, [one, two], [two]}, nil}, by(:ann, 1)},
      {{:set_field, "a", path, {:list, [two], [two, %{"uid" => "again", "image_id" => 10}]}, nil}, by(:bob, 1)}
    ]

    state = after_copy(ops, [], rows, rows)
    assert [%{"gallery" => %{"gallery_objects" => objects}}] = state.diffs["a"]["block"]["refs"]
    assert Enum.map(objects, &{&1["id"], &1["image_id"] || 20}) == [{2, 20}, {nil, 10}]
    assert who(state, "a") == [:bob]
  end

  # A gallery's texts had no names once
  test "texts that are stored without names are set whole, by everybody who changed one" do
    text = &%GalleryObjectOverride{uid: &1, object_id: &2, object_type: :image, title: &3}
    data = &%GalleryBlock{type: "gallery", data: %GalleryBlock.Data{gallery_object_overrides: &1}}
    rows = &[entry_block("a", 1, refs: [%Ref{id: 5, uid: "r", name: "album", data: data.(&1)}])]
    before = rows.([text.(nil, "1", "One"), text.(nil, "2", "Two")])

    path = ["block", {:at, "refs", {"uid", "r"}, [%{"id" => 5, "uid" => "r"}]}, {:map, "data", %{}}, "data"]

    named =
      for {uid, id, title} <- [{"g1", "1", "By Ann"}, {"g2", "2", "Two"}],
          do: %{"uid" => uid, "object_id" => id, "title" => title}

    title = path ++ [{:at, "gallery_object_overrides", {"uid", "g2"}, []}, "title"]

    ops = [
      {{:set_field, "a", path ++ ["gallery_object_overrides"], named, nil}, by(:ann)},
      {{:set_field, "a", title, "By Bob", nil}, by(:bob)}
    ]

    asked = rows.([text.("g1", "1", "By Ann"), text.("g2", "2", "By Bob")])
    {_left, state} = after_save(ops, before, asked, before, before)
    [ref] = state.diffs["a"]["block"]["refs"]
    assert for(row <- ref["data"]["data"]["gallery_object_overrides"], do: row["title"]) == ["By Ann", "By Bob"]
    assert who(state, "a") == [:ann, :bob]
  end

  test "a selection's metas set whole are set whole again" do
    metas = &[entry_block("a", 1, identifier_metas: &1)]
    asked = %{"1" => %{"label" => "By Ann"}}
    ops = [{{:update, "a", %{"block" => %{"identifier_metas" => asked}}}, by(:ann)}]
    {left, state} = after_save(ops, metas.(nil), metas.(asked), metas.(nil), metas.(nil))
    assert [{{:set_field, "a", ["block", "identifier_metas"], ^asked, nil}, _}] = left
    assert {state.diffs["a"]["block"]["identifier_metas"], who(state, "a")} == {asked, [:ann]}
  end

  describe "a block that is gone" do
    @change {:set_field, "a", ["block", "description"], "By Ann", nil}

    test "because the context took it out is settled with the changes to it" do
      asked = [entry_block("a", 1, description: "By Ann"), entry_block("b", 2)]
      stored = [entry_block("b", 2)]
      before = [entry_block("a", 1), entry_block("b", 2)]
      assert {[], _state} = after_save([{@change, by(:ann)}], before, asked, stored, stored)
    end

    # the session has it brought back, as when another editor's save removes it
    test "since the context returned it is named with the work that is lost" do
      asked = [entry_block("a", 1, description: "By Ann")]

      assert {[{{:set_fields, "a", [], nil}, authors}], _} =
               after_save([{@change, by(:ann)}], [entry_block("a", 1)], asked, asked, [])

      assert authors == %{"a" => %{["block", "description"] => [by(:ann)]}}
    end
  end

  describe "after the save of a working copy" do
    defp after_copy(ops, replaced, base, rows) do
      [base, ground] = [Ops.from_entry_blocks(base), Ground.stored(rows)]
      state = apply_all(base, ops)
      ground.ops |> Settlement.make_again(Settlement.unsaved(state, replaced, base, ground), state) |> elem(0)
    end

    defp anchor(uid, value), do: {:set_field, uid, ["block", "anchor"], value, nil}

    test "leaves what was done after the copy was opened, on the rows it wrote" do
      base = [entry_block("a", 1), entry_block("b", 2), entry_block("c", 3)]

      ops = [
        {anchor("a", "before"), by(:ann, 1)},
        {{:delete, "b"}, by(:ann, 2)},
        {anchor("c", "after"), by(:bob, 1)},
        {{:reorder, ~w(c a)}, by(:bob, 2)},
        {{:insert, "new", :end, %{"block" => %{"uid" => "new"}}}, by(:bob, 3)}
      ]

      rows = [entry_block("a", 1, anchor: "copy"), entry_block("b", 2), entry_block("c", 3)]
      state = after_copy(ops, ["ann:1", "ann:2"], base, rows)

      assert {state.order, state.deleted} == {~w(c a b new), []}
      assert state.diffs["a"] in [nil, %{}]
      assert state.diffs["c"] == %{"block" => %{"anchor" => "after"}}
      assert {who(state, "a"), who(state, "c"), who(state, "new")} == {[], [:bob], [:bob]}
    end

    test "leaves nothing of what the copy replaced" do
      base = [entry_block("a", 1), entry_block("b", 2)]
      ops = [{anchor("a", "before"), by(:ann, 1)}, {{:insert, "new", :end, %{"block" => %{}}}, by(:bob)}]
      state = after_copy(ops, ["ann:1", "bob:1"], base, base)
      assert {state.order, state.authors, state.diffs} == {~w(a b), %{}, %{}}
    end
  end

  # What nobody has done is a pending version's. It is made from the version that is
  # current, and whatever an earlier one had is gone.
  describe "on a pending version" do
    # The stored `rows` with what the version has: `shown`, by these `ops`
    defp ground(rows, shown, ops) do
      stored = Ground.stored(rows)
      %{stored | version: 7, ops: apply_all(stored.ops, for(op <- ops, do: {op, by(nil)})), changesets: shown}
    end

    defp again(ops, loaded, ground) do
      base = Ops.from_entry_blocks(loaded)
      base |> apply_all(ops) |> Settlement.again(base, ground) |> elem(0)
    end

    defp described(uid, value), do: {:set_field, uid, ["block", "description"], value, nil}
    defp shown_description(state, uid), do: get_in(state.diffs, [uid, "block", "description"])

    test "what somebody has changed is over the version's, and of the earlier version there is nothing" do
      rows = [entry_block("a", 1), entry_block("b", 2), entry_block("c", 3)]

      ops = [
        {described("a", "First"), by(nil)},
        {described("a", "Ann"), by(:ann)},
        {described("b", "First"), by(nil)},
        {described("c", "Bob"), by(:bob)}
      ]

      shown = [
        entry_block("a", 1, description: "Second"),
        entry_block("b", 2),
        entry_block("c", 3, description: "Second")
      ]

      now = ground(rows, shown, [described("a", "Second"), described("c", "Second")])
      state = again(ops, rows, now)

      assert {shown_description(state, "a"), shown_description(state, "b"), shown_description(state, "c")} ==
               {"Ann", nil, "Bob"}

      assert {who(state, "a"), who(state, "b"), who(state, "c")} == {[:ann], [], [:bob]}
      assert again([], rows, now) == now.ops
    end

    test "a block the version adds has what somebody has typed in it, as long as the version has it, or it is stored" do
      rows = [entry_block("a", 1)]
      added = {:insert, "new", :end, %{"block" => %{"uid" => "new", "description" => "Source"}}}
      ops = [{added, by(nil)}, {described("new", "Ann"), by(:ann)}]
      new = entry_block("new", 2, description: "Source")

      state = again(ops, rows, ground(rows, rows ++ [new], [added]))
      assert {state.order, state.statuses["new"], shown_description(state, "new")} == {~w(a new), :inserted, "Ann"}

      stored = rows ++ [new]
      state = again(ops, rows, ground(stored, stored, []))
      assert {state.order, state.statuses["new"], shown_description(state, "new")} == {~w(a new), :persisted, "Ann"}

      assert again(ops, rows, ground(rows, rows, [])).order == ["a"]
      base = Ops.from_entry_blocks(rows)

      assert [{{:set_fields, "new", [], nil}, _}] =
               base |> apply_all(ops) |> Settlement.unsaved([], base, ground(rows, rows, []))
    end

    test "a row the version adds has what somebody has typed in it" do
      added = list([@ann], [@ann, @new])

      ops = [
        {added, by(nil)},
        {cell({"sync_uid", "new"}, "By Ann"), by(:ann)},
        {cell({"sync_uid", "r1"}, "By Bob"), by(:bob)}
      ]

      now = ground(table([@ann]), table([@ann, {nil, "new", nil}]), [added])
      assert rows(again(ops, table([@ann]), now)) == [{1, "By Bob"}, {"new", "By Ann"}]
    end
  end

  # By the same name it is the other side of a merge, and not what somebody has unsaved
  describe "what another write has stored too" do
    test "is theirs who have added it, a block as well as a row" do
      base = [entry_block("a", 1)]
      new = %{"uid" => "new", "type" => "module", "description" => "By Ann", "anchor" => "Ann's"}

      ops = [
        {list([], [@new]), by(:ann)},
        {{:insert, "new", 1, %{"block" => new}}, by(:ann)},
        {{:set_field, "new", ["block", "anchor"], "Bob's", nil}, by(:bob)}
      ]

      stored = [
        entry_block("a", 1, table_rows: [row({7, "new", "Stored"})]),
        entry_block("new", 2, description: "Stored")
      ]

      {state, []} =
        base
        |> Ops.from_entry_blocks()
        |> apply_all(ops)
        |> Settlement.again(Ops.from_entry_blocks(base), Ground.stored(stored))

      assert [%{"id" => 7, "vars" => [%{"value" => "New"}]}] = state.diffs["a"]["block"]["table_rows"]
      assert %{"description" => "By Ann", "anchor" => "Bob's"} = state.diffs["new"]["block"]
      assert state.statuses["new"] == :persisted

      # And it is theirs to have back when that is taken out again
      {state, ["new"]} = Settlement.again(state, Ops.from_entry_blocks(stored), Ground.stored(base))
      assert [{:ann, "New", _marks}] = rows_out(state)
    end

    test "is merged field by field in a caption" do
      data = &%GalleryBlock{type: "gallery", data: %GalleryBlock.Data{gallery_object_overrides: &1}}
      rows = &[entry_block("a", 1, refs: [%Ref{id: 1, uid: "r", name: "photos", data: data.(&1)}])]
      captions = [{:at, "refs", {"uid", "r"}, [%{"uid" => "r"}]}, "data", "data", "gallery_object_overrides"]
      mine = %{"uid" => "p", "object_type" => "image", "object_id" => "1", "title" => "By Ann"}
      base = rows.([])
      ops = [{{:set_field, "a", ["block" | captions], {:list, [], [mine]}, nil}, by(:ann)}]
      stored = rows.([%GalleryObjectOverride{uid: "p", object_type: "image", object_id: "1", alt: "Stored"}])

      {state, []} =
        base
        |> Ops.from_entry_blocks()
        |> apply_all(ops)
        |> Settlement.again(Ops.from_entry_blocks(base), Ground.stored(stored))

      assert [%{"data" => %{"data" => %{"gallery_object_overrides" => [caption]}}}] = state.diffs["a"]["block"]["refs"]
      assert %{"title" => "By Ann", "alt" => "Stored"} = caption
    end
  end

  # A revision of a translation has the block under another uid. It takes the stored one's place,
  # with the blocks in that which it hasn't, but for the ones the revision is without
  test "a block that a revision lacks stays out of the one that takes its parent's place" do
    child = &block(&1, &2, [])
    stored = &[entry_block("box", 1, type: :container, children: &1)]
    rows = stored.([child.("a", 11), child.("b", 12)])
    base = %{Ops.from_entry_blocks(rows) | synced?: true}
    kept = %{"uid" => "a-kept", "sync_uid" => "a"}
    box = %{"uid" => "box-kept", "sync_uid" => "box", "type" => "container", "children" => [kept]}
    state = apply_all(base, [{{:delete, "box"}, by(:ann)}, {{:insert, "box-kept", 0, %{"block" => box}}, by(:ann)}])

    for {children, now} <- [
          {rows, ["a-kept"]},
          {stored.([child.("a", 11), child.("b", 12), child.("c", 13)]), ["a-kept", "c"]}
        ] do
      {state, []} = Settlement.again(state, base, Ground.stored(children))
      assert {state.order, state.child_order["box-kept"]} == {["box-kept"], now}
    end
  end

  # It is kept as what is in a row that a colleague takes out
  describe "a row that is gone" do
    defp rows_out(state) do
      for {block, marks, _by, %{account: {who, _form}, written?: true}} <- Ops.rows_out(state) do
        %{"table_rows" => [%{"vars" => [%{"value" => value}]}]} = block.diffs["a"]["block"]
        {who, value, Map.keys(marks)}
      end
    end

    test "keeps what somebody has changed in it" do
      ops = [
        {cell({"sync_uid", "r2"}, "By Ann"), by(:ann)},
        {cell({"sync_uid", "r1"}, "By Bob"), by(:bob)}
      ]

      base = table([@ann, @bob])
      state = base |> Ops.from_entry_blocks() |> apply_all(ops)
      {made, []} = Settlement.again(state, Ops.from_entry_blocks(base), Ground.stored(table([@ann])))
      assert {rows(made), rows_out(made)} == {[{1, "By Bob"}], [{:ann, "By Ann", ["a"]}]}
    end

    # As a page that is there when the edit session begins again
    test "is kept also where nothing else is unsaved" do
      base = Ops.from_entry_blocks(table([@ann, @bob]))
      ground = Ground.stored(table([@ann]))
      {made, []} = base |> apply_all([{cell({"sync_uid", "r2"}, "By Ann"), by(:ann)}]) |> Settlement.again(base, ground)
      assert {made.authors, rows_out(made)} == {%{}, [{:ann, "By Ann", ["a"]}]}
      assert {again, []} = Settlement.again(made, ground.base, ground)
      assert rows_out(again) == rows_out(made)
    end

    test "keeps it beside a row that was added to the list" do
      ops = [
        {cell({"sync_uid", "r2"}, "By Ann"), by(:ann, 1)},
        {list([@ann, @bob], [@ann, @bob, @new]), by(:ann, 2)}
      ]

      base = Ops.from_entry_blocks(table([@ann, @bob]))
      {made, []} = base |> apply_all(ops) |> Settlement.again(base, Ground.stored(table([@ann])))
      assert {rows(made), rows_out(made)} == {[{1, nil}, {"new", "New"}], [{:ann, "By Ann", ["a"]}]}
    end

    # The row of the table stays, and the other variable in it
    test "keeps what was in a row that is in another one" do
      cells = fn names -> [%TableRow{id: 2, sync_uid: "r2", vars: for(name <- names, do: cell_var(name))}] end
      base = [entry_block("a", 1, table_rows: cells.(~w(name other)))]

      path = [
        "block",
        {:at, "table_rows", {"sync_uid", "r2"}, []},
        {:at, "vars", {"key", "other"}, [%{"key" => "other"}]}
      ]

      state =
        base |> Ops.from_entry_blocks() |> apply_all([{{:set_field, "a", path ++ ["value"], "By Ann", nil}, by(:ann)}])

      ground = Ground.stored([entry_block("a", 1, table_rows: cells.(~w(name)))])
      {made, []} = Settlement.again(state, Ops.from_entry_blocks(base), ground)
      assert [{block, %{"a" => marks}, _by, _row}] = Ops.rows_out(made)
      assert [[{"table_rows", _}, {"vars", _}, "value"]] = Map.keys(marks)
      assert inspect(block.diffs) =~ "By Ann"
    end

    # Each has a caption of its own, by its place
    test "keeps the caption of a picture that a gallery has twice" do
      album = fn placements ->
        overrides =
          for n <- placements, do: %GalleryObjectOverride{object_id: "10", object_type: "image", uid: n, title: n}

        data = %GalleryBlock{data: %GalleryBlock.Data{gallery_object_overrides: overrides}}
        objects = for n <- placements, do: %GalleryObject{id: String.length(n), uid: n, image_id: 10}

        [
          %Ref{
            id: 5,
            uid: "r",
            name: "album",
            data: data,
            gallery_id: 9,
            gallery: %Gallery{id: 9, gallery_objects: objects}
          }
        ]
      end

      base = [entry_block("a", 1, refs: album.(~w(one three)))]
      [%{"data" => data}] = Ops.block_params(hd(base).block)["refs"]
      overrides = data["data"]["gallery_object_overrides"]
      name = Ops.identity(List.last(overrides), "gallery_object_overrides")

      path = [
        "block",
        {:at, "refs", {"uid", "r"}, [%{"id" => 5, "uid" => "r"}]},
        {:map, "data", data},
        "data",
        {:at, "gallery_object_overrides", name, Enum.map(overrides, &Ops.identity_only(&1, "gallery_object_overrides"))},
        "title"
      ]

      state = base |> Ops.from_entry_blocks() |> apply_all([{{:set_field, "a", path, "By Ann", nil}, by(:ann)}])
      ground = Ground.stored([entry_block("a", 1, refs: album.(~w(one)))])
      {made, []} = Settlement.again(state, Ops.from_entry_blocks(base), ground)
      assert [{block, %{"a" => _marks}, _by, _row}] = Ops.rows_out(made)
      assert inspect(block.diffs) =~ "By Ann"
    end

    defp cell_var(name), do: %Var{id: 200 + String.length(name), key: name, type: :string, value: name}

    test "keeps the work of several operations in it" do
      two = fn name, value ->
        %Var{id: value && 200 + String.length(name), key: name, type: :string, value: value}
      end

      base = [
        entry_block("a", 1, table_rows: [%TableRow{id: 2, sync_uid: "r2", vars: [two.("name", "x"), two.("other", "y")]}])
      ]

      at = fn key ->
        ["block", {:at, "table_rows", {"sync_uid", "r2"}, []}, {:at, "vars", {"key", key}, [%{"key" => key}]}, "value"]
      end

      ops = for {key, n} <- [{"name", 1}, {"other", 2}], do: {{:set_field, "a", at.(key), "Ann #{n}", nil}, by(:ann, n)}

      state = base |> Ops.from_entry_blocks() |> apply_all(ops)
      {made, []} = Settlement.again(state, Ops.from_entry_blocks(base), Ground.stored([entry_block("a", 1)]))
      assert [{block, %{"a" => marks}, _by, _row}] = Ops.rows_out(made)
      assert marks |> Map.values() |> Enum.map(fn [%{id: id}] -> id end) |> Enum.sort() == ["ann:1", "ann:2"]
      assert inspect(block.diffs) =~ "Ann 1" and inspect(block.diffs) =~ "Ann 2"
    end
  end

  describe "an operation that is refused" do
    defp refused(op) do
      state = Ops.from_entry_blocks([entry_block("a", 1), entry_block("b", 2)])
      {^state, gone} = Settlement.make_again(state, [{op, %{"a" => %{["block", "description"] => [by(:ann)]}}}], state)
      gone
    end

    @tag :capture_log
    test "gives its blocks back, whatever it is refused for" do
      assert refused({:set_field, "gone", ["block", "description"], "By Ann", nil}) == ["a"]
      assert refused({:set_field, "a", :no_path, "By Ann", nil}) == ["a"]
      assert refused({:remap_slot, "a", "gone", %{}}) == ["a"]
    end

    test "says nothing where the rows have it as it was meant, or there is nothing but a place" do
      assert refused({:insert, "a", :end, %{}}) == []
      assert refused({:delete, "gone"}) == []
      assert refused({:move_to_parent, "a", "a", :end}) == []
    end
  end

  # None is known to be left. What one would cost is told here.
  describe "a block that can't be copied" do
    import ExUnit.CaptureLog

    # `a` while it has a description, and `b` whatever it has
    defmodule Unwritable do
      @moduledoc false
      def changeset(%{block: %{uid: "a"}}, %{"block" => %{"description" => text}}, _user, _recursive?), do: raise(text)
      def changeset(%{block: %{uid: "b"}}, _params, _user, _recursive?), do: raise("no copy")
      def changeset(row, params, user, recursive?), do: Page.Blocks.changeset(row, params, user, recursive?)
    end

    defp copied(ops, module) do
      rows =
        for {uid, id, opts} <- [{"a", 1, [children: [block("x", 40, [])]]}, {"b", 2, []}, {"c", 3, []}],
            do: %Page.Blocks{id: id, block: block(uid, id * 10, opts)}

      state = rows |> Ops.from_entry_blocks() |> apply_all(for {uid, path, value} <- ops, do: set(uid, path, value))
      Settlement.complete(fn -> Settlement.snapshot(state, rows, module, :system) end)
    end

    defp set(uid, path, value), do: {{:set_field, uid, path, value, nil}, by(:ann)}
    defp anchors(copied), do: for(%{"block" => block} <- copied, do: {block["uid"], block["anchor"]})

    test "is there as it is saved, without its value in the log" do
      ops = [{"a", ["block", "description"], "SECRET"}, {"x", ["anchor"], "ann"}, {"c", ["block", "anchor"], "ann"}]

      log =
        capture_log(fn ->
          assert {[%{"block" => a} | _] = copied, false} = copied(ops, Unwritable)
          assert anchors(copied) == [{"a", nil}, {"b", nil}, {"c", "ann"}]
          assert a["description"] == nil
          # the one below it has its own work
          assert %{"uid" => "x", "anchor" => "ann"} = hd(a["children"])
        end)

      assert log =~ "could not be copied"
      refute log =~ "SECRET"
    end

    # Left out, a restored copy would take the block out of the entry
    @tag :capture_log
    test "is there as it is saved when it can't be written without the work either" do
      ops = for uid <- ~w(b c), do: {uid, ["block", "anchor"], "ann"}
      assert {copied, true} = copied(ops, Page.Blocks)
      assert anchors(copied) == [{"a", nil}, {"b", "ann"}, {"c", "ann"}]
      assert {copied, false} = copied(ops, Unwritable)
      assert anchors(copied) == [{"a", nil}, {"b", nil}, {"c", "ann"}]
    end

    # What an editor brings back is copied block by block, each of them asked about too
    @tag :capture_log
    test "is told of around what was copied in between" do
      fails = fn -> Settlement.attempt("a block", nil, fn -> raise "no copy" end) end

      assert Settlement.complete(fn -> Settlement.complete(fn -> 1 end) end) == {{1, true}, true}
      assert Settlement.complete(fn -> Settlement.complete(fails) end) == {{nil, false}, false}
      assert Settlement.complete(fn -> {fails.(), Settlement.complete(fn -> 1 end)} end) == {{nil, {1, true}}, false}
    end
  end
end

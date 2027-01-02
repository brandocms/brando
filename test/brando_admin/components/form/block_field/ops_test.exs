defmodule BrandoAdmin.Components.Form.BlockField.OpsTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Villain.Blocks
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  doctest Ops

  defp apply!(state, op) do
    assert {:ok, state} = Ops.apply_op(state, op)
    state
  end

  describe "new/1" do
    test "builds persisted state from uid order" do
      state = Ops.new(["a", "b", "c"])

      assert state.order == ["a", "b", "c"]
      assert state.statuses == %{"a" => :persisted, "b" => :persisted, "c" => :persisted}
      assert state.diffs == %{}
      assert state.deleted == []
    end
  end

  describe "insert" do
    test "inserts at position with params and :inserted status" do
      state = apply!(Ops.new(["a", "b"]), {:insert, "x", 1, %{"block" => %{"uid" => "x"}}})

      assert state.order == ["a", "x", "b"]
      assert state.statuses["x"] == :inserted
      assert state.diffs["x"] == %{"block" => %{"uid" => "x"}}
    end

    test ":end and beyond-length positions append" do
      state = apply!(Ops.new(["a"]), {:insert, "x", :end, %{}})
      assert state.order == ["a", "x"]

      state = apply!(Ops.new(["a"]), {:insert, "y", 99, %{}})
      assert state.order == ["a", "y"]
    end

    test "duplicate uid is rejected" do
      assert {:error, {:duplicate_uid, "a"}} = Ops.apply_op(Ops.new(["a"]), {:insert, "a", 0, %{}})
    end

    test "negative position is rejected" do
      assert {:error, {:bad_position, -1}} = Ops.apply_op(Ops.new([]), {:insert, "a", -1, %{}})
    end
  end

  describe "update" do
    # Roots rebase on `changeset.data`, so each diff is already cumulative vs.
    # the DB — replacing is correct. Merging them would resurrect a value the
    # user had edited and then reverted.
    test "replaces a ROOT diff wholesale" do
      state =
        Ops.new(["a"])
        |> apply!({:update, "a", %{"block" => %{"refs" => [%{"name" => "p"}]}}})
        |> apply!({:update, "a", %{"block" => %{"uid" => "a"}}})

      assert state.diffs["a"] == %{"block" => %{"uid" => "a"}}
    end

    # Children rebase on `apply_changes/1`, so each diff is only the delta since
    # the last validate — they must accumulate or earlier edits are lost.
    test "merges a CHILD diff onto the stored one" do
      state =
        Ops.new(["p"])
        |> apply!({:insert_child, "p", "c", 0, %{"uid" => "c"}})
        |> apply!({:update, "c", %{"description" => "abc"}})
        |> apply!({:update, "c", %{"anchor" => "z"}})

      assert state.diffs["c"] == %{"uid" => "c", "description" => "abc", "anchor" => "z"}
    end

    test "a later CHILD edit still overwrites the same key" do
      state =
        Ops.new(["p"])
        |> apply!({:insert_child, "p", "c", 0, %{"uid" => "c"}})
        |> apply!({:update, "c", %{"description" => "abc"}})
        |> apply!({:update, "c", %{"description" => "xyz"}})

      assert state.diffs["c"]["description"] == "xyz"
    end

    # `changes_to_params/1` emits nested relations as LISTS, not index-keyed maps.
    # An earlier version of this test hand-wrote `%{"refs" => %{"0" => ...}}` — a
    # shape the real code never produces — and so passed against a merge that
    # actually replaced ref lists wholesale. Use the real emitter.
    test "CHILD merge is deep — a diff touching one ref keeps the other" do
      round1 = %{"refs" => [%{"id" => "11", "image_id" => 1}, %{"id" => "22"}]}
      round2 = %{"refs" => [%{"id" => "11"}, %{"id" => "22", "image_id" => 2}]}

      state =
        Ops.new(["p"])
        |> apply!({:insert_child, "p", "c", 0, %{"uid" => "c"}})
        |> apply!({:update, "c", round1})
        |> apply!({:update, "c", round2})

      assert [%{"id" => "11", "image_id" => 1}, %{"id" => "22", "image_id" => 2}] =
               state.diffs["c"]["refs"]
    end

    test "CHILD merge correlates unsaved relation rows by uid" do
      state =
        Ops.new(["p"])
        |> apply!({:insert_child, "p", "c", 0, %{"uid" => "c"}})
        |> apply!({:update, "c", %{"vars" => [%{"uid" => "v1", "value" => "a"}]}})
        |> apply!({:update, "c", %{"vars" => [%{"uid" => "v1", "label" => "L"}]}})

      assert [%{"uid" => "v1", "value" => "a", "label" => "L"}] = state.diffs["c"]["vars"]
    end

    # The NEW list defines membership. `change_value/1` drops :replace/:delete
    # changesets, so a row missing from the newer diff was DELETED — carrying it
    # over from the stored diff would resurrect it, which is this bug's mirror.
    test "CHILD merge does not resurrect a relation row the newer diff dropped" do
      state =
        Ops.new(["p"])
        |> apply!({:insert_child, "p", "c", 0, %{"uid" => "c"}})
        |> apply!({:update, "c", %{"refs" => [%{"id" => "11", "image_id" => 1}, %{"id" => "22"}]}})
        |> apply!({:update, "c", %{"refs" => [%{"id" => "22", "image_id" => 2}]}})

      refs = state.diffs["c"]["refs"]
      assert [%{"id" => "22", "image_id" => 2}] = refs
      refute Enum.any?(refs, &(&1["id"] == "11"))
    end

    test "CHILD merge takes identity-less rows from the newer list as-is" do
      state =
        Ops.new(["p"])
        |> apply!({:insert_child, "p", "c", 0, %{"uid" => "c"}})
        |> apply!({:update, "c", %{"table_rows" => [%{"a" => 1}]}})
        |> apply!({:update, "c", %{"table_rows" => [%{"b" => 2}]}})

      assert state.diffs["c"]["table_rows"] == [%{"b" => 2}]
    end

    test "does not change status" do
      state = apply!(Ops.new(["a"]), {:update, "a", %{}})
      assert state.statuses["a"] == :persisted
    end

    test "unknown uid is rejected" do
      assert {:error, {:unknown_uid, "nope"}} = Ops.apply_op(Ops.new(["a"]), {:update, "nope", %{}})
    end
  end

  describe "move" do
    test "moves a uid to a new position" do
      state = apply!(Ops.new(["a", "b", "c"]), {:move, "c", 0})
      assert state.order == ["c", "a", "b"]
    end

    test "beyond-length target appends" do
      state = apply!(Ops.new(["a", "b"]), {:move, "a", 99})
      assert state.order == ["b", "a"]
    end

    test "unknown uid and bad position are rejected" do
      assert {:error, {:unknown_uid, "x"}} = Ops.apply_op(Ops.new(["a"]), {:move, "x", 0})
      assert {:error, {:bad_position, -2}} = Ops.apply_op(Ops.new(["a"]), {:move, "a", -2})
    end
  end

  # Undo and redo: a move that holds only while the blocks around it stand
  describe "move between neighbours" do
    test "goes between `to` while it sits between `from`" do
      state = apply!(Ops.new(["b", "a", "c"]), {:move, "a", {nil, "b"}, {"b", "c"}})
      assert state.order == ["a", "b", "c"]

      state = apply!(Ops.new(["a", "b"]), {:move, "a", {"b", nil}, {nil, "b"}})
      assert state.order == ["b", "a"]
    end

    test "blocks added, removed or moved elsewhere do not matter" do
      state = apply!(Ops.new(["x", "b", "a", "c", "y"]), {:move, "a", {"x", "b"}, {"b", "c"}})
      assert state.order == ["x", "a", "b", "c", "y"]
    end

    test "is refused when it no longer sits between `from`" do
      assert {:error, :conflict} = Ops.apply_op(Ops.new(["a", "b", "c"]), {:move, "a", {"b", "c"}, {"b", "c"}})
    end

    test "is refused when the blocks of `to` are no longer side by side" do
      # another block went in between, or one of them is gone
      assert {:error, :conflict} = Ops.apply_op(Ops.new(["b", "a", "x", "c"]), {:move, "a", {"b", "c"}, {"b", "x"}})
      assert {:error, :conflict} = Ops.apply_op(Ops.new(["b", "a"]), {:move, "a", {"b", "c"}, {"b", nil}})
      assert {:error, :conflict} = Ops.apply_op(Ops.new(["x", "b", "a"]), {:move, "a", {nil, "b"}, {"b", nil}})
    end

    test "is refused for a block not in the root order" do
      assert {:error, :conflict} = Ops.apply_op(Ops.new(["b"]), {:move, "a", {nil, "b"}, {"b", nil}})
    end
  end

  describe "reorder" do
    test "applies a full new order" do
      state = apply!(Ops.new(["a", "b", "c"]), {:reorder, ["c", "a", "b"]})
      assert state.order == ["c", "a", "b"]
    end

    test "never loses blocks: forgotten uids keep relative order at the end" do
      state = apply!(Ops.new(["a", "b", "c", "d"]), {:reorder, ["d", "b"]})
      assert state.order == ["d", "b", "a", "c"]
    end

    test "unknown and duplicate uids in the new order are dropped" do
      state = apply!(Ops.new(["a", "b"]), {:reorder, ["b", "ghost", "b", "a"]})
      assert state.order == ["b", "a"]
    end
  end

  describe "delete" do
    test "persisted block is tracked in deleted" do
      state = apply!(Ops.new(["a", "b"]), {:delete, "a"})

      assert state.order == ["b"]
      assert state.deleted == ["a"]
      refute Map.has_key?(state.statuses, "a")
    end

    test "inserted block vanishes without a deletion record" do
      state =
        Ops.new([])
        |> apply!({:insert, "x", 0, %{"block" => %{}}})
        |> apply!({:delete, "x"})

      assert state.order == []
      assert state.deleted == []
      assert state.diffs == %{}
    end

    test "unknown uid is rejected" do
      assert {:error, {:unknown_uid, "x"}} = Ops.apply_op(Ops.new([]), {:delete, "x"})
    end
  end

  describe "tree: from_entry_blocks/1" do
    defp entry_block(uid, entry_block_id, block_id, children \\ []) do
      %{id: entry_block_id, block: %{uid: uid, id: block_id, children: children}}
    end

    defp child(uid, block_id, children \\ []), do: %{uid: uid, id: block_id, children: children}

    test "registers roots, nesting, statuses and db ids" do
      state =
        Ops.from_entry_blocks([
          entry_block("a", 1, 10, [child("a1", 11), child("a2", 12, [child("a2x", 13)])]),
          entry_block("b", 2, 20)
        ])

      assert state.order == ["a", "b"]
      assert state.parents == %{"a1" => "a", "a2" => "a", "a2x" => "a2"}
      assert state.child_order == %{"a" => ["a1", "a2"], "a2" => ["a2x"]}
      assert state.statuses["a2x"] == :persisted
      assert state.db_ids["a"] == {1, 10}
      assert state.db_ids["a1"] == {nil, 11}
    end

    test "tolerates not-loaded children" do
      state = Ops.from_entry_blocks([%{id: 1, block: %{uid: "a", id: 10, children: %Ecto.Association.NotLoaded{}}}])
      assert state.order == ["a"]
      assert state.child_order == %{}
    end
  end

  describe "tree: child ops" do
    defp tree_state do
      Ops.from_entry_blocks([
        entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)]),
        entry_block("b", 2, 20)
      ])
    end

    test "insert_child attaches under parent with :inserted status" do
      state = apply!(tree_state(), {:insert_child, "a", "x", 1, %{"uid" => "x"}})

      assert state.child_order["a"] == ["a1", "x", "a2"]
      assert state.parents["x"] == "a"
      assert state.statuses["x"] == :inserted
      assert state.diffs["x"]["uid"] == "x"
    end

    test "insert_child with a known uid is refused" do
      assert {:error, {:duplicate_uid, "a1"}} =
               Ops.apply_op(tree_state(), {:insert_child, "b", "a1", 0, %{"uid" => "a1"}})
    end

    test "a move to another parent changes the place and nothing in the block" do
      state =
        tree_state()
        |> apply!({:update, "a1", %{"description" => "Theirs"}})
        |> apply!({:move_to_parent, "a1", "b", 0})

      assert state.child_order["a"] == ["a2"]
      assert state.child_order["b"] == ["a1"]
      assert state.parents["a1"] == "b"
      assert state.statuses["a1"] == :persisted
      assert state.diffs["a1"] == %{"description" => "Theirs"}
    end

    test "insert_child under unknown parent is rejected" do
      assert {:error, {:unknown_uid, "ghost"}} = Ops.apply_op(tree_state(), {:insert_child, "ghost", "x", 0, %{}})
    end

    test "reorder_children with the children it expects holds only while they are that" do
      state = apply!(tree_state(), {:reorder_children, "a", ["a2", "a1"], ["a1", "a2"]})
      assert state.child_order["a"] == ["a2", "a1"]

      assert {:error, :conflict} = Ops.apply_op(state, {:reorder_children, "a", ["a2", "a1"], ["a1", "a2"]})

      assert {:error, {:unknown_uid, "ghost"}} =
               Ops.apply_op(tree_state(), {:reorder_children, "ghost", [], []})
    end

    test "reorder_children sanitizes against the parent's children" do
      state = apply!(tree_state(), {:reorder_children, "a", ["a2", "ghost", "a1"]})
      assert state.child_order["a"] == ["a2", "a1"]
    end

    test "move_to_parent refuses cycles" do
      state = apply!(tree_state(), {:insert_child, "a1", "deep", 0, %{}})
      assert {:error, {:cyclic_move, "a"}} = Ops.apply_op(state, {:move_to_parent, "a", "deep", 0})
    end

    test "update accepts child uids" do
      state = apply!(tree_state(), {:update, "a1", %{"type" => "module"}})
      assert state.diffs["a1"] == %{"type" => "module"}
    end

    test "deleting a parent cascades to descendants" do
      state =
        tree_state()
        |> apply!({:insert_child, "a2", "a2x", 0, %{}})
        |> apply!({:delete, "a"})

      assert state.order == ["b"]
      assert state.parents == %{}
      assert state.child_order == %{}
      # a2x was :inserted — only persisted blocks are tracked for deletion
      assert Enum.sort(state.deleted) == ["a", "a1", "a2"]
      refute Map.has_key?(state.statuses, "a2x")
    end

    test "insert params carrying a children subtree register per-uid diffs" do
      params = %{
        "entry_id" => 1,
        "block" => %{
          "uid" => "dup",
          "children" => [
            %{"uid" => "dup1", "type" => "module"},
            %{"uid" => "dup2", "children" => [%{"uid" => "dup2x"}]}
          ]
        }
      }

      state = apply!(Ops.new([]), {:insert, "dup", 0, params})

      assert state.order == ["dup"]
      assert state.child_order == %{"dup" => ["dup1", "dup2"], "dup2" => ["dup2x"]}
      assert state.statuses["dup2x"] == :inserted
      assert state.diffs["dup1"] == %{"uid" => "dup1", "type" => "module"}
      # the stored root diff no longer carries the children subtree
      refute Map.has_key?(state.diffs["dup"]["block"], "children")
    end
  end

  describe "session helpers" do
    defp sync_state do
      Ops.from_entry_blocks([
        entry_block("a", 1, 10, [child("a1", 11), child("a2", 12, [child("a2x", 13)])]),
        entry_block("b", 2, 20)
      ])
    end

    test "root_of/2 walks to the root" do
      state = sync_state()
      assert Ops.root_of(state, "a2x") == "a"
      assert Ops.root_of(state, "b") == "b"
    end

    test "{:restore, snapshot} undoes a delete like restore_snapshot/2" do
      state = sync_state()
      snapshot = Ops.bin_snapshot(state, "a2")
      deleted = apply!(state, {:delete, "a2"})

      assert apply!(deleted, {:restore, snapshot}) == state
    end

    test "{:replace_state, state} replaces everything" do
      replacement = apply!(Ops.new(["x"]), {:update, "x", %{"block" => %{"description" => "d"}}})
      assert apply!(sync_state(), {:replace_state, replacement}) == replacement
    end

    test "signature/1 compares rows, not edits" do
      edited = apply!(sync_state(), {:update, "a1", %{"description" => "edited"}})
      assert Ops.signature(edited) == Ops.signature(sync_state())

      other_rows = Ops.from_entry_blocks([entry_block("a", 1, 10), entry_block("b", 2, 20)])
      refute Ops.signature(other_rows) == Ops.signature(sync_state())
    end

    test "pristine?/2 is false once anything changed" do
      base = sync_state()
      assert Ops.pristine?(base, base)
      refute Ops.pristine?(apply!(base, {:update, "b", %{"block" => %{"anchor" => "x"}}}), base)
      refute Ops.pristine?(apply!(base, {:reorder, ["b", "a"]}), base)
      refute Ops.pristine?(apply!(base, {:delete, "a1"}), base)
      refute Ops.pristine?(apply!(base, {:insert, "n", :end, %{}}), base)
      # an empty diff is no change
      assert Ops.pristine?(apply!(base, {:update, "a1", %{}}), base)
    end

    test "changed_roots/3 names the roots whose subtree changed" do
      before = sync_state()
      after_state = apply!(before, {:update, "a2x", %{"description" => "deep"}})

      assert Ops.changed_roots(before, after_state) == ["a"]
      assert Ops.changed_roots(before, after_state, ["a2x"]) == ["a"]
      assert Ops.changed_roots(before, after_state, ["b"]) == []

      # appearing and disappearing roots are the caller's to handle
      inserted = apply!(before, {:insert, "n", 0, %{}})
      assert Ops.changed_roots(before, inserted) == []

      child_deleted = apply!(before, {:delete, "a1"})
      assert Ops.changed_roots(before, child_deleted) == ["a"]
    end
  end

  # Only the work in a child, and what it is in, comes back
  describe "a block that is brought back" do
    defp stored(children \\ ~w(a1 a2 a3)) do
      blocks = %{"a1" => child("a1", 11), "a2" => child("a2", 12, [child("a2x", 13)]), "a3" => child("a3", 14)}
      blocks = Map.merge(blocks, %{"n" => child("n", 15), "b" => child("b", 20)})
      a = entry_block("a", 1, 10, Enum.map(children, &blocks[&1]))
      Ops.from_entry_blocks(if("b" in children, do: [a], else: [a, entry_block("b", 2, 20)]))
    end

    defp again(state) do
      child = %{"uid" => "a2-kept", "sync_uid" => "a2"}
      params = %{"block" => %{"uid" => "a-kept", "sync_uid" => "a", "children" => [child]}}
      apply!(state, {:insert, "a-kept", 0, params})
    end

    test "takes the place of the stored one in a copy of a translation, and gets what it hasn't" do
      base = %{stored() | synced?: true}
      children = %{"a-kept" => ["a1", "a2-kept", "a3"], "a2-kept" => ["a2x"]}
      assert %{order: ["a-kept", "b"], child_order: ^children} = state = again(base)

      # Also when the entry is written, and when a page joins
      assert {%{order: ["a-kept", "b"], child_order: ^children, synced?: true}, []} = Ops.carry(state, base, stored())
      assert {%{order: ["a-kept", "b"], synced?: true}, []} = Ops.carry(stored(), stored(), state)
    end

    test "has what it got from the stored one as that is written next" do
      base = %{stored() | synced?: true}
      state = again(base)

      for children <- [~w(a1 a2), ~w(a1 a2 a3 n), ~w(a1 n a2 a3), ~w(n a1 a2 a3), ~w(a3 a1 a2)] do
        order = Enum.map(children, &if(&1 == "a2", do: "a2-kept", else: &1))
        assert {%{child_order: %{"a-kept" => ^order}} = now, []} = Ops.carry(state, base, stored(children))
        assert now.order == ["a-kept", "b"]
        assert Ops.known?(now, "a3") == "a3" in children
      end
    end

    test "stays in a block that the stored one has in it by now" do
      base = %{stored() | synced?: true}
      state = apply!(base, {:insert_child, "b", "a-kept", 0, %{"uid" => "a-kept", "sync_uid" => "a"}})
      assert {now, []} = Ops.carry(state, base, stored(~w(a1 b)))
      assert {now.order, now.child_order["a"], now.child_order["b"]} == {["a"], ["a1", "b"], ["a-kept"]}
    end

    test "is no reason to leave out that a block somebody dragged is gone" do
      by = Authors.operation(1, nil, "op")
      {:ok, state} = Ops.apply_op(stored(), {:insert, "new", 0, %{"block" => %{"uid" => "new"}}}, by)
      {:ok, state} = Ops.apply_op(state, {:move_to_parent, "a3", "new", 0}, by)
      assert {_state, ["a3"]} = Ops.carry(state, stored(), stored(~w(a1 a2)))
    end

    test "stays beside the stored one in any other entry" do
      assert %{order: ["a-kept", "a", "b"], child_order: %{"a" => ["a1", "a2", "a3"]}} = again(stored())
    end
  end

  describe "carry/3 (writes from outside the session)" do
    defp base_rows do
      Ops.from_entry_blocks([
        entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)]),
        entry_block("b", 2, 20),
        entry_block("c", 3, 30)
      ])
    end

    test "unsaved field changes, inserts and deletes are carried onto the new rows" do
      old_base = base_rows()

      state =
        old_base
        |> apply!({:update, "b", %{"block" => %{"description" => "editor"}}})
        |> apply!({:update, "a1", %{"description" => "child edit"}})
        |> apply!({:insert, "n", 1, %{"block" => %{"uid" => "n", "type" => "module"}}})
        |> apply!({:insert_child, "a", "nc", 0, %{"uid" => "nc"}})
        |> apply!({:delete, "c"})

      # The assistant appended a block "z" after "c" and gave "b" a new row id.
      new_base =
        Ops.from_entry_blocks([
          entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)]),
          entry_block("b", 4, 21),
          entry_block("c", 3, 30),
          entry_block("z", 5, 50)
        ])

      assert {carried, []} = Ops.carry(state, old_base, new_base)

      assert carried.order == ["a", "n", "b", "z"]
      assert carried.child_order["a"] == ["nc", "a1", "a2"]
      assert carried.diffs["b"] == %{"block" => %{"description" => "editor"}}
      assert carried.diffs["a1"] == %{"description" => "child edit"}
      assert carried.statuses["n"] == :inserted
      assert carried.statuses["nc"] == :inserted
      assert carried.db_ids["b"] == {4, 21}
      assert "c" in carried.deleted
      refute Ops.known?(carried, "c")
    end

    test "a block that was moved out of one that was then deleted stays" do
      old_base = base_rows()

      state =
        old_base
        |> apply!({:move_to_parent, "a1", "b", 0})
        |> apply!({:insert, "n", 0, %{"block" => %{"uid" => "n", "type" => "container"}}})
        |> apply!({:move_to_parent, "a2", "n", 0})
        |> apply!({:delete, "a"})

      assert {carried, []} = Ops.carry(state, old_base, base_rows())
      assert {carried.order, carried.child_order["b"], carried.child_order["n"]} == {["n", "b", "c"], ["a1"], ["a2"]}
      assert carried.deleted == ["a"]
    end

    test "the other writer's order wins unless the editors moved blocks" do
      old_base = base_rows()
      new_base = Ops.from_entry_blocks([entry_block("c", 3, 30), entry_block("a", 1, 10), entry_block("b", 2, 20)])

      {kept, []} = Ops.carry(old_base, old_base, new_base)
      assert kept.order == ["c", "a", "b"]

      moved = apply!(old_base, {:move, "a", 2})
      {carried, []} = Ops.carry(moved, old_base, new_base)
      assert carried.order == ["b", "c", "a"]
    end

    test "work on a block the other writer deleted is reported, not replayed" do
      old_base = base_rows()
      state = apply!(old_base, {:update, "c", %{"block" => %{"description" => "lost?"}}})

      new_base =
        Ops.from_entry_blocks([entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)]), entry_block("b", 2, 20)])

      assert {carried, ["c"]} = Ops.carry(state, old_base, new_base)
      assert carried.order == ["a", "b"]
    end

    # A change alone would be stored as a new ref without a name
    test "a ref the other writer took goes with the change in it, one it added stays" do
      rows = fn ids ->
        refs = for id <- ids, do: %{id: id, uid: "r#{id}"}
        Ops.from_entry_blocks([put_in(entry_block("a", 1, 10), [:block, :refs], refs)])
      end

      {old_base, new_base} = {rows.([7, 8]), rows.([8, 9])}
      ref = &%{"id" => &1, "uid" => "r#{&1}"}
      names = [ref.(7), ref.(8)]
      change = &{:set_field, "a", ["block", {:at, "refs", {"uid", "r#{&1}"}, names}, "description"], "editor", nil}
      refs = &(&1 |> Ops.materialize_root("a") |> elem(1) |> get_in(["block", "refs"]))
      expected = [Map.put(ref.(8), "description", "editor"), ref.(9)]

      {carried, []} = old_base |> apply!(change.(7)) |> apply!(change.(8)) |> Ops.carry(old_base, new_base)
      assert refs.(carried) == expected

      # and when the changes arrive after the write
      assert new_base |> apply!(change.(7)) |> apply!(change.(8)) |> refs.() == expected
    end

    # `{:carry, state, base}` (a rejoin, a recovery copy) lands on live
    # session state, where a root can hold another editor's changes: an
    # `:update` replaced the root's whole diff, so those changes went without
    # a conflict.
    test "state carried onto live state keeps others' changes to its roots' other fields" do
      base = base_rows()

      live =
        base
        |> apply!({:set_field, "b", ["block", "description"], "other editor", 0})
        |> apply!({:set_field, "b", ["block", "anchor"], "other editor", 0})
        |> apply!({:update, "a1", %{"description" => "other editor"}})

      held =
        base
        |> apply!({:update, "b", %{"block" => %{"anchor" => "carried"}}})
        |> apply!({:update, "a1", %{"anchor" => "carried"}})

      carried = apply!(live, {:carry, held, base})

      assert carried.diffs["b"] == %{"block" => %{"description" => "other editor", "anchor" => "carried"}}
      assert carried.diffs["a1"] == %{"description" => "other editor", "anchor" => "carried"}
    end

    # A rejoin (`carry/4` with `lists: :merge`) merges the lists of a root
    # both sides changed by row.
    defp rejoin(live, held, base) do
      {state, _conflicts} = Ops.carry(held, base, live, lists: :merge)
      state
    end

    # The rows with block "b" holding table rows `ids`.
    defp table_base(ids) do
      rows = Enum.map(ids, &%{id: &1, sync_uid: "r#{&1}"})

      Ops.from_entry_blocks([
        entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)]),
        %{id: 2, block: %{uid: "b", id: 20, children: [], table_rows: rows}},
        entry_block("c", 3, 30)
      ])
    end

    # One of those, as an op has it
    defp row(id, changes \\ %{}), do: Map.merge(%{"id" => id, "sync_uid" => "r#{id}"}, changes)

    test "a rejoin merges rows: each side's additions, removals and row changes stay" do
      base = table_base([5, 7, 9])
      rows_then = [row(5), row(7), row(9)]

      # The session: a cell of row 5 changed, row 9 removed.
      live =
        base
        |> apply!({:set_field, "b", ["block", {:at, "table_rows", {"sync_uid", "r5"}, rows_then}, "cols"], "live", 0})
        |> apply!({:set_field, "b", ["block", "table_rows"], {:list, rows_then, [row(5), row(7)]}, 0})

      # Carried: another cell of row 5 changed, row 7 removed, a row added.
      added = %{"sync_uid" => "new", "cols" => "carried row"}

      held =
        apply!(
          base,
          {:update, "b", %{"block" => %{"table_rows" => [row(5, %{"label" => "carried"}), row(9), added]}}}
        )

      assert rejoin(live, held, base).diffs["b"]["block"]["table_rows"] == [
               row(5, %{"cols" => "live", "label" => "carried"}),
               added
             ]
    end

    # A list op leaves every row as a full copy, so a saved row the rejoiner
    # removed can look changed in the session; it must not come back.
    test "a rejoin's removal of a saved row holds against rows a list op left as they were" do
      base = table_base([5, 7])
      rows_then = [row(5, %{"cols" => "saved 5"}), row(7, %{"cols" => "saved 7"})]
      added = %{"sync_uid" => "new", "cols" => "A's row"}
      live = apply!(base, {:set_field, "b", ["block", "table_rows"], {:list, rows_then, rows_then ++ [added]}, 0})

      held = apply!(base, {:update, "b", %{"block" => %{"table_rows" => [row(5)]}}})
      assert rejoin(live, held, base).diffs["b"]["block"]["table_rows"] == [row(5), added]
    end

    # A gallery's objects sit under a map in a ref, so a diff holds them
    # whole, and a reorder gives every one a new sequence: the session's
    # reorder must not undo a removal the rejoiner made.
    test "a rejoin's removal of a gallery object holds against the session's reorder of the gallery" do
      base = base_rows()
      object = fn id, seq -> %{"id" => id, "image_id" => id + 10, "sequence" => seq, "alt" => "saved #{id}"} end
      objects = [object.(1, 0), object.(2, 1), object.(3, 2)]
      gallery = %{"id" => 30, "gallery_objects" => objects}

      at_objects = [
        "block",
        {:at, "refs", {"uid", "r"}, [%{"id" => 3, "uid" => "r"}]},
        {:map, "gallery", gallery},
        "gallery_objects"
      ]

      reordered = [object.(3, 0), object.(1, 1), object.(2, 2)]
      live = apply!(base, {:set_field, "b", at_objects, {:list, objects, reordered}, 0})
      held = apply!(base, {:set_field, "b", at_objects, {:list, objects, [object.(1, 0), object.(3, 2)]}, 0})

      assert [%{"gallery" => %{"gallery_objects" => merged}}] = rejoin(live, held, base).diffs["b"]["block"]["refs"]
      assert merged |> Enum.map(& &1["id"]) |> Enum.sort() == [1, 3]
    end

    test "a rejoin merges lists inside a row by row" do
      base = base_rows()
      vars = [one, two] = [%{"id" => 51, "key" => "one"}, %{"id" => 52, "key" => "two"}]
      at_vars = ["block", {:at, "table_rows", {"sync_uid", "r5"}, [row(5)]}, "vars"]

      live = apply!(base, {:set_field, "b", at_vars, {:list, vars, [one]}, 0})

      held =
        apply!(
          base,
          {:update, "b", %{"block" => %{"table_rows" => [row(5, %{"vars" => [Map.put(one, "value", "B"), two]})]}}}
        )

      assert [%{"id" => 5, "vars" => [%{"id" => 51, "value" => "B"}]}] =
               rejoin(live, held, base).diffs["b"]["block"]["table_rows"]
    end

    # It can't be told whether it is one of the other side's: such a list is
    # the carried side's, never both.
    test "a rejoin takes a list inside a row whole when an item has no name" do
      base = base_rows()
      gallery = %{"id" => 30, "gallery_objects" => []}

      at_objects = [
        "block",
        {:at, "refs", {"uid", "r"}, [%{"id" => 3, "uid" => "r"}]},
        {:map, "gallery", gallery},
        "gallery_objects"
      ]

      live = apply!(base, {:set_field, "b", at_objects, {:list, [], [%{"id" => 44, "image_id" => 9, "alt" => "A"}]}, 0})
      held = apply!(base, {:set_field, "b", at_objects, {:list, [], [%{"image_id" => 9, "alt" => "B"}]}, 0})

      assert [%{"id" => 3, "gallery" => %{"gallery_objects" => [%{"image_id" => 9, "alt" => "B"}]}}] =
               rejoin(live, held, base).diffs["b"]["block"]["refs"]
    end

    # A row another editor added and saved while the rejoiner was away is
    # not one the rejoiner removed.
    test "a rejoin keeps a saved row the rejoiner's rows never had" do
      table = fn rows -> %{id: 2, block: %{uid: "b", id: 20, children: [], table_rows: rows}} end
      held_base = Ops.from_entry_blocks([table.([%{id: 5, sync_uid: "r5"}])])
      rows_now = Ops.from_entry_blocks([table.([%{id: 5, sync_uid: "r5"}, %{id: 8, sync_uid: "r8"}])])

      live =
        apply!(rows_now, {:update, "b", %{"block" => %{"table_rows" => [row(5), row(8, %{"cols" => "A"})]}}})

      held = apply!(held_base, {:update, "b", %{"block" => %{"table_rows" => [row(5, %{"cols" => "B"})]}}})

      assert rejoin(live, held, held_base).diffs["b"]["block"]["table_rows"] == [
               row(5, %{"cols" => "B"}),
               row(8, %{"cols" => "A"})
             ]
    end

    # Rows the session has no change to keep their saved order, not id order.
    test "a rejoin takes the saved rows in their order when the session has no change to them" do
      table = fn ids ->
        Ops.from_entry_blocks([
          %{id: 2, block: %{uid: "b", id: 20, children: [], table_rows: Enum.map(ids, &%{id: &1, sync_uid: "r#{&1}"})}}
        ])
      end

      held_base = table.([5])
      rows_now = table.([9, 5, 8])
      live = apply!(rows_now, {:update, "b", %{"block" => %{"anchor" => "A"}}})
      held = apply!(held_base, {:update, "b", %{"block" => %{"table_rows" => [row(5, %{"cols" => "B"})]}}})

      {state, _} = Ops.carry(held, held_base, live, lists: :merge, rows: rows_now)
      assert state.diffs["b"]["block"]["table_rows"] |> Enum.map(& &1["id"]) == [9, 5, 8]
    end

    # Without the saved rows, a row one side changed cannot be told from
    # one it left, so a saved row either side removed is removed, as a list
    # op's removal is (`merge_list/4`).
    test "a saved row either side removed stays removed on a rejoin" do
      base = table_base([5, 7, 9])
      live = apply!(base, {:update, "b", %{"block" => %{"table_rows" => [row(5, %{"cols" => "A"}), row(7)]}}})
      held = apply!(base, {:update, "b", %{"block" => %{"table_rows" => [row(5), row(9, %{"cols" => "B"})]}}})

      assert rejoin(live, held, base).diffs["b"]["block"]["table_rows"] == [row(5, %{"cols" => "A"})]
    end

    # A save has given the rejoiner's new row an id since: one row.
    test "a row that is new on one side and saved on the other is one row" do
      old_base = base_rows()

      saved =
        Ops.from_entry_blocks([
          entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)]),
          %{id: 2, block: %{uid: "b", id: 20, children: [], table_rows: [%{id: 8, sync_uid: "new"}]}},
          entry_block("c", 3, 30)
        ])

      live =
        apply!(saved, {:update, "b", %{"block" => %{"table_rows" => [%{"id" => 8, "sync_uid" => "new", "cols" => "A"}]}}})

      held = apply!(old_base, {:update, "b", %{"block" => %{"table_rows" => [%{"sync_uid" => "new", "cols" => "B"}]}}})

      assert [%{"id" => 8, "cols" => "B"}] = rejoin(live, held, old_base).diffs["b"]["block"]["table_rows"]
    end

    # One gallery, whose pictures `a` and `b` are saved
    for {name, mine, theirs, merged} <- [
          {"each adds a picture", ~w(a b c), ~w(a b d), ~w(a b c d)},
          {"one is taken out too", ~w(b c), ~w(a b d), ~w(b c d)},
          {"the colleague takes one out", ~w(a b c), ~w(b d), ~w(b c d)}
        ] do
      @tag lists: [mine, theirs, merged]
      test "a rejoin keeps the pictures of both, and their captions, when #{name}", %{lists: [mine, theirs, merged]} do
        gallery = fn names ->
          pictures = for name <- names, do: %{"id" => %{"a" => 1, "b" => 2}[name], "uid" => name, "image_id" => 5}
          captions = for name <- names -- ~w(a b), do: %{"uid" => name, "title" => name}
          data = %{"type" => "gallery", "data" => %{"gallery_object_overrides" => captions}}
          ref = %{"id" => 1, "uid" => "r", "data" => data, "gallery" => %{"id" => 9, "gallery_objects" => pictures}}
          {:update, "b", %{"block" => %{"refs" => [ref]}}}
        end

        [live, held] = for names <- [theirs, mine], do: apply!(base_rows(), gallery.(names))
        assert %{"block" => %{"refs" => [ref]}} = rejoin(live, held, base_rows()).diffs["b"]
        assert Enum.map(ref["gallery"]["gallery_objects"], & &1["uid"]) == merged
        assert ref["data"]["data"]["gallery_object_overrides"] |> Enum.map(& &1["title"]) |> Enum.sort() == ~w(c d)
      end
    end

    # A recovery copy is cast again, which gives its new table rows fresh
    # sync uids; merged by row, the session's new row and the copy's would
    # be two rows.
    test "a recovery copy's lists are the copy's" do
      base = base_rows()

      live =
        apply!(
          base,
          {:update, "b", %{"block" => %{"table_rows" => [%{"id" => 5}, %{"sync_uid" => "s9", "cols" => "x"}]}}}
        )

      copy_rows = [%{"id" => 5}, %{"sync_uid" => "s9-recast", "cols" => "x"}]
      copy = apply!(base, {:update, "b", %{"block" => %{"table_rows" => copy_rows}}})

      assert apply!(live, {:carry, copy, base}).diffs["b"]["block"]["table_rows"] == copy_rows
    end

    # All of one image. A picture has no id before a save, nor in a block that moved, and
    # the id it has is the one it has in the list as it is.
    for {name, before, now, current, merged} <- [
          {"the current list has the ids", ~w(a b c), ~w(b c), [{1, "a"}, {2, "b"}, "c"], [{2, "b"}, "c"]},
          {"the editor has the ids", [{1, "a"}, {2, "b"}], [{2, "b"}], ~w(a b c), ~w(b c)},
          {"the editor reorders and adds", ~w(a b), ~w(b a c), [{1, "a"}, {2, "b"}], [{2, "b"}, {1, "a"}, "c"]},
          {"another editor removed one", ~w(a b), ~w(a b c), [{2, "b"}], [{2, "b"}, "c"]},
          {"both have the ids", [{1, "a"}, {2, "b"}], [{2, "b"}, {1, "a"}], [{1, "a"}, {2, "b"}], [{2, "b"}, {1, "a"}]}
        ] do
      @tag lists: [before, now, current, merged]
      test "merge_list knows a picture by its name, with and without its id: #{name}", %{lists: lists} do
        [before, now, current, merged] =
          for list <- lists do
            for object <- list do
              {id, name} = if is_binary(object), do: {nil, object}, else: object
              %{"id" => id, "uid" => name, "image_id" => 5}
            end
          end

        names = fn list -> Enum.map(list, &{&1["id"], &1["uid"]}) end
        assert names.(Ops.merge_list(before, now, current, "gallery_objects")) == names.(merged)
      end
    end

    # The cast numbers a gallery's objects by their place
    for {name, now, current, merged} <- [
          {"the editor removes one before it", [2, 3], [1, 2], [2]},
          {"the editor drags one before it", [3, 1, 2], [1, 3], [3, 1]},
          {"the editor drags it", [3, 1, 2], [1, 2], [1, 2]}
        ] do
      @tag lists: [[1, 2, 3], now, current, merged]
      test "merge_list leaves out an image another editor removed when #{name}", %{lists: lists} do
        [before, now, current, merged] =
          for list <- lists,
              do: Enum.with_index(list, &%{"id" => &1, "uid" => "g#{&1}", "image_id" => &1 + 100, "sequence" => &2})

        ids = fn list -> Enum.map(list, & &1["id"]) end
        assert ids.(Ops.merge_list(before, now, current, "gallery_objects")) == ids.(merged)
      end
    end

    # From before a gallery had videos. A working copy is compared with what is saved, as JSON
    test "a snapshot of a caption that was stored without a name has text alone" do
      objects = [%GalleryObject{id: 1, image_id: 5}]

      data = %Blocks.GalleryBlock.Data{
        gallery_object_overrides: [%Blocks.GalleryObjectOverride{object_id: 5, title: "Old"}]
      }

      ref = %Ref{
        id: 1,
        uid: "r",
        data: %Blocks.GalleryBlock{data: data},
        gallery: %Gallery{id: 9, gallery_objects: objects}
      }

      %{"data" => %{"data" => %{"gallery_object_overrides" => [caption]}}} = Ops.snapshot(ref)
      assert %{"uid" => "g1", "title" => "Old", "object_type" => "image"} = caption
    end

    # As the gallery's form names them (`GalleryBlock`), whichever editor reads them
    test "block_params names the captions that were stored without a name by their pictures" do
      names = fn captions, images ->
        overrides =
          for {uid, image, placement} <- captions,
              do: %Blocks.GalleryObjectOverride{
                uid: uid,
                object_id: "#{image}",
                object_type: :image,
                placement: placement,
                title: "Of #{image}"
              }

        objects = for {id, image} <- images, do: %GalleryObject{id: id, image_id: image}
        data = %Blocks.GalleryBlock{type: "gallery", data: %Blocks.GalleryBlock.Data{gallery_object_overrides: overrides}}

        gallery = %Gallery{id: 9, gallery_objects: objects}
        ref = %Ref{uid: "r", data: data, gallery_id: 9, gallery: gallery}

        %{"refs" => [%{"data" => %{"data" => data}}]} = Ops.block_params(%Block{uid: "a", refs: [ref]})

        for caption <- data["gallery_object_overrides"],
            do: {caption["uid"], caption["object_id"], caption["placement"], caption["title"]}
      end

      assert names.([{"kept", 1, nil}, {nil, 2, nil}], [{11, 1}, {12, 2}]) ==
               [{"kept", "1", nil, "Of 1"}, {"g12", "2", nil, "Of 2"}]

      # One stored for every placement of an image is each one's
      assert names.([{nil, 1, nil}], [{11, 1}, {12, 2}, {13, 1}]) == [{"g11", "1", 0, "Of 1"}, {"g13", "1", 1, "Of 1"}]
      assert names.([{nil, 1, 1}, {nil, 1, 0}], [{11, 1}, {13, 1}]) == [{"g13", "1", 1, "Of 1"}, {"g11", "1", 0, "Of 1"}]
      # A name another has is taken, and one of a picture that isn't there or isn't saved is its image's
      assert names.([{"g12", 1, nil}, {nil, 2, nil}], [{11, 1}, {12, 2}]) ==
               [{"g12", "1", nil, "Of 1"}, {"g12-2", "2", nil, "Of 2"}]

      assert names.([{nil, 1, nil}, {nil, 2, nil}], [{nil, 2}]) == [
               {"image-1", "1", nil, "Of 1"},
               {"image-2", "2", nil, "Of 2"}
             ]
    end

    test "merge_list keeps items named alike in the list as it is, in order" do
      x1 = %{"value" => "x", "label" => "1"}
      x2 = %{"value" => "x", "label" => "2"}
      y = %{"value" => "y"}
      task = Task.async(fn -> Ops.merge_list([], [y], [x1, x2], "options") end)
      assert Task.await(task) == [x1, x2, y]
    end

    # Refs two editors took from the module at once: each made rows of its own
    test "the last to arrive stays of the refs two editors added with one name" do
      ref = &%{"uid" => &1, "name" => &2}
      [body, more] = [ref.("body", "body"), ref.("more", "more")]
      set = &{:set_field, "b", ["block", "refs"], {:list, [body, more], &1}, nil}

      merged = fn mine, theirs ->
        state = base_rows() |> apply!(set.(theirs)) |> apply!(set.(mine))
        Enum.map(state.diffs["b"]["block"]["refs"], & &1["uid"])
      end

      # Both reset them all, or one of them only its own
      theirs = [ref.("body-1", "body"), ref.("more-1", "more")]
      assert merged.([ref.("body-2", "body"), ref.("more-2", "more")], theirs) == ["body-2", "more-2"]
      assert Enum.sort(merged.([ref.("body-2", "body"), more], theirs)) == ["body-2", "more-1"]
      assert merged.([body, ref.("more-2", "more")], [ref.("body-1", "body"), more]) == ["body-1", "more-2"]

      # A name the module has twice, and one a stored ref has
      twice = fn n -> [body, more | for(i <- 1..2, do: ref.("extra-#{n}-#{i}", "extra"))] end
      assert merged.(twice.(2), twice.(1)) == ["body", "more", "extra-2-1", "extra-2-2"]
      assert merged.([body, more, ref.("body-2", "body")], [body, more]) == ["body", "more", "body-2"]
    end

    test "a change in a new ref that another's took the place of goes into the one of its name" do
      typed = fn identity ->
        names = [Map.new([identity]) |> Map.put("name", "body"), %{"id" => 6, "name" => "more"}]
        {:set_field, "b", ["block", {:at, "refs", identity, names}, "description"], "typed", nil}
      end

      reset = {:list, [%{"id" => 5}, %{"id" => 6}], [%{"uid" => "body-2", "name" => "body"}]}
      state = apply!(base_rows(), {:set_field, "b", ["block", "refs"], reset, nil})

      assert apply!(state, typed.({"uid", "body-1"})).diffs["b"]["block"]["refs"] ==
               [%{"uid" => "body-2", "name" => "body", "description" => "typed"}]

      # What a saved one held is what the reset discards
      assert apply!(state, typed.({"id", 5})) == state

      # The names are not a change of their own
      assert apply!(base_rows(), typed.({"id", 5})).diffs["b"]["block"]["refs"] ==
               [%{"id" => 5, "description" => "typed"}, %{"id" => 6}]
    end

    test "a rejoin merges a 200-row table quickly" do
      base = table_base(1..200)
      rows = for id <- 1..200, do: %{"id" => id, "cols" => "saved #{id}"}

      live_rows =
        Enum.map(rows, fn %{"id" => id} = row -> if rem(id, 2) == 0, do: %{row | "cols" => "A"}, else: %{"id" => id} end)

      held_rows =
        Enum.map(rows, fn %{"id" => id} = row -> if rem(id, 3) == 0, do: %{row | "cols" => "B"}, else: %{"id" => id} end)

      live = apply!(base, {:update, "b", %{"block" => %{"table_rows" => live_rows ++ [%{"sync_uid" => "a"}]}}})
      held = apply!(base, {:update, "b", %{"block" => %{"table_rows" => held_rows ++ [%{"sync_uid" => "b"}]}}})

      # about 1 ms; the bound only catches a return to quadratic work
      {micros, state} = :timer.tc(fn -> rejoin(live, held, base) end)
      merged = state.diffs["b"]["block"]["table_rows"]
      assert length(merged) == 202
      assert Enum.at(merged, 5) == %{"id" => 6, "cols" => "B"}
      assert Enum.at(merged, 3) == %{"id" => 4, "cols" => "A"}
      assert micros < 2_000_000
    end

    # A row named by its id alone (a field op's skeleton names the rows it
    # did not change so) whose row a write has since removed would otherwise
    # be cast as a new, blank row.
    test "a row named by an id the block no longer has is not saved as a new row" do
      block = %Block{
        id: 20,
        uid: "b",
        table_rows: [%TableRow{id: 5, sync_uid: "r5", vars: []}],
        vars: [],
        refs: [%Ref{id: 3, uid: "r3", name: "gallery", gallery: %Gallery{id: 30, gallery_objects: []}}],
        block_identifiers: [],
        children: []
      }

      params = %{
        "uid" => "b",
        "table_rows" => [%{"id" => 5}, %{"id" => 7}, %{"id" => 8, "sync_uid" => "r8"}],
        "vars" => [%{"id" => 51}],
        "refs" => [%{"id" => 3, "gallery" => %{"id" => 30, "gallery_objects" => [%{"id" => 44}]}}, %{"id" => 4}]
      }

      changeset = Block.block_changeset(block, params, 1)
      inserted = fn key -> changeset |> Changeset.get_change(key, []) |> Enum.filter(&(&1.action == :insert)) end
      assert inserted.(:table_rows) == []
      assert inserted.(:vars) == []
      assert inserted.(:refs) == []

      for ref <- Changeset.get_change(changeset, :refs, []), gallery = Changeset.get_change(ref, :gallery) do
        assert gallery |> Changeset.get_change(:gallery_objects, []) |> Enum.all?(&(&1.action != :insert))
      end

      # form-shaped params: rows by index, with their order
      indexed = %{
        "uid" => "b",
        "table_rows" => %{"0" => %{"id" => "5"}, "1" => %{"id" => "7"}},
        "sort_table_row_ids" => ["0", "1"]
      }

      indexed_changeset = Block.block_changeset(block, indexed, 1)
      assert indexed_changeset |> Changeset.get_change(:table_rows, []) |> Enum.filter(&(&1.action == :insert)) == []

      # the gallery object alone, as a ref's own change
      ref = %Ref{id: 3, uid: "r3", name: "gallery", gallery: %Gallery{id: 30, gallery_objects: []}}
      ref_changeset = Block.ref_changeset(ref, %{"gallery" => %{"id" => 30, "gallery_objects" => [%{"id" => 44}]}}, 1)
      gallery = Changeset.get_change(ref_changeset, :gallery)
      assert gallery == nil or Changeset.get_change(gallery, :gallery_objects, []) == []
    end

    test "rows written outside the session take the editors' root diffs as they are" do
      old_base = base_rows()
      state = apply!(old_base, {:update, "b", %{"block" => %{"anchor" => "editor"}}})
      {carried, []} = Ops.carry(state, old_base, base_rows())
      assert carried.diffs["b"] == %{"block" => %{"anchor" => "editor"}}
    end
  end

  describe "restorable bin snapshots" do
    defp bin_state do
      Ops.from_entry_blocks([
        entry_block("a", 1, 10, [child("a1", 11), child("a2", 12, [child("a2x", 13)])]),
        entry_block("b", 2, 20)
      ])
    end

    test "bin_snapshot/2 records location, statuses and db ids for the subtree" do
      snapshot = Ops.bin_snapshot(bin_state(), "a2")

      assert snapshot.location == {:child, "a", 1}
      assert snapshot.uids == ["a2", "a2x"]
      assert snapshot.statuses == %{"a2" => :persisted, "a2x" => :persisted}
      assert snapshot.db_ids == %{"a2" => {nil, 12}, "a2x" => {nil, 13}}
    end

    test "root delete → restore round-trips the entire state" do
      state = apply!(bin_state(), {:update, "a1", %{"type" => "module"}})
      snapshot = Ops.bin_snapshot(state, "a")

      deleted_state = apply!(state, {:delete, "a"})
      assert Enum.sort(deleted_state.deleted) == ["a", "a1", "a2", "a2x"]

      assert {:ok, restored} = Ops.restore_snapshot(deleted_state, snapshot)
      assert restored == state
    end

    test "restored roots materialize identically to before the delete" do
      state = apply!(bin_state(), {:update, "a", %{"block" => %{"description" => "Edited"}}})
      assert {:ok, before_params} = Ops.materialize_root(state, "a")

      snapshot = Ops.bin_snapshot(state, "a")

      {:ok, restored} =
        state
        |> apply!({:delete, "a"})
        |> Ops.restore_snapshot(snapshot)

      assert {:ok, after_params} = Ops.materialize_root(restored, "a")
      assert after_params == before_params
    end

    test "child delete → restore reattaches under the parent at position" do
      state = bin_state()
      snapshot = Ops.bin_snapshot(state, "a1")

      {:ok, restored} =
        state
        |> apply!({:delete, "a1"})
        |> Ops.restore_snapshot(snapshot)

      assert restored == state
    end

    test "restore positions clamp when the tree shrank in the meantime" do
      state = Ops.new(["a", "b", "c"])
      snapshot = Ops.bin_snapshot(state, "c")

      {:ok, restored} =
        state
        |> apply!({:delete, "c"})
        |> apply!({:delete, "a"})
        |> Ops.restore_snapshot(snapshot)

      assert restored.order == ["b", "c"]
    end

    test "restoring an already-known uid is rejected" do
      state = bin_state()
      snapshot = Ops.bin_snapshot(state, "b")
      assert {:error, {:duplicate_uid, "b"}} = Ops.restore_snapshot(state, snapshot)
    end

    test "restoring a child whose parent is gone is rejected" do
      state = bin_state()
      snapshot = Ops.bin_snapshot(state, "a1")

      deleted_state =
        state
        |> apply!({:delete, "a1"})
        |> apply!({:delete, "a"})

      assert {:error, {:unknown_parent, "a"}} = Ops.restore_snapshot(deleted_state, snapshot)
    end

    test "newest-first restore brings back a child deleted before its parent" do
      state = bin_state()
      child_snapshot = Ops.bin_snapshot(state, "a1")
      state = apply!(state, {:delete, "a1"})
      parent_snapshot = Ops.bin_snapshot(state, "a")
      state = apply!(state, {:delete, "a"})

      {:ok, state} = Ops.restore_snapshot(state, parent_snapshot)
      assert {:ok, restored} = Ops.restore_snapshot(state, child_snapshot)

      assert restored == bin_state()
    end

    test "restoring an inserted (never persisted) block keeps :inserted status without ids" do
      state = apply!(Ops.new([]), {:insert, "x", 0, %{"block" => %{"uid" => "x"}}})
      snapshot = Ops.bin_snapshot(state, "x")

      {:ok, restored} =
        state
        |> apply!({:delete, "x"})
        |> Ops.restore_snapshot(snapshot)

      assert restored.statuses["x"] == :inserted
      assert restored.deleted == []
      assert restored.diffs["x"] == %{"block" => %{"uid" => "x"}}
    end
  end

  describe "materialize_root/2" do
    test "unknown root is rejected" do
      assert {:error, {:unknown_uid, "x"}} = Ops.materialize_root(Ops.new([]), "x")
    end

    test "untouched persisted blocks materialize as id+sequence-only params" do
      state = Ops.from_entry_blocks([entry_block("a", 1, 10), entry_block("b", 2, 20)])

      assert {:ok, params} = Ops.materialize_root(state, "b")

      # "children" is ALWAYS present — dropping it when empty silently kept
      # rows alive (last-child deletes / cross-parent moves never persisted)
      assert params == %{
               "id" => 2,
               "sequence" => 1,
               "block" => %{"id" => 20, "uid" => "b", "sequence" => 1, "children" => []}
             }
    end

    test "diffs merge with tree-derived children, sequence and db ids" do
      state =
        [entry_block("a", 1, 10, [child("a1", 11), child("a2", 12)])]
        |> Ops.from_entry_blocks()
        |> apply!({:update, "a", %{"block" => %{"description" => "Edited"}}})
        |> apply!({:update, "a1", %{"type" => "module"}})
        |> apply!({:reorder_children, "a", ["a2", "a1"]})

      assert {:ok, params} = Ops.materialize_root(state, "a")

      assert params["id"] == 1
      assert params["sequence"] == 0
      assert params["block"]["id"] == 10
      assert params["block"]["description"] == "Edited"

      assert [a2, a1] = params["block"]["children"]
      assert %{"uid" => "a2", "id" => 12, "sequence" => 0} = a2
      assert %{"uid" => "a1", "id" => 11, "sequence" => 1, "type" => "module"} = a1
    end

    test "render artifacts and stale sequence/children keys in diffs are discarded" do
      state =
        [entry_block("a", 1, 10, [child("a1", 11)])]
        |> Ops.from_entry_blocks()
        |> apply!(
          {:update, "a",
           %{"block" => %{"rendered_html" => "<h1>", "rendered_at" => "now", "sequence" => 99, "children" => []}}}
        )

      assert {:ok, params} = Ops.materialize_root(state, "a")

      refute Map.has_key?(params["block"], "rendered_html")
      refute Map.has_key?(params["block"], "rendered_at")
      # the stale sequence 99 is replaced by the tree-derived index
      assert params["block"]["sequence"] == 0
      # the tree still knows a1 even though the stale diff said children: []
      assert [%{"uid" => "a1"}] = params["block"]["children"]
    end

    test "inserted blocks materialize without ids" do
      state = apply!(Ops.new([]), {:insert, "x", 0, %{"entry_id" => 7, "block" => %{"uid" => "x", "type" => "module"}}})

      assert {:ok, params} = Ops.materialize_root(state, "x")
      refute Map.has_key?(params, "id")
      assert params["entry_id"] == 7
      assert params["sequence"] == 0
      assert params["block"]["type"] == "module"
    end
  end

  describe "op sequences" do
    test "insert → update → move → delete round trip" do
      state =
        Ops.new(["a", "b"])
        |> apply!({:insert, "x", 1, %{"entry_id" => 1}})
        |> apply!({:update, "x", %{"entry_id" => 1, "block" => %{"uid" => "x"}}})
        |> apply!({:move, "x", 2})
        |> apply!({:update, "a", %{"block" => %{"uid" => "a"}}})
        |> apply!({:delete, "b"})

      assert state.order == ["a", "x"]
      assert state.statuses == %{"a" => :persisted, "x" => :inserted}
      assert state.deleted == ["b"]
      assert Map.keys(state.diffs) |> Enum.sort() == ["a", "x"]
    end

    test "unknown op shape is rejected" do
      assert {:error, {:unknown_op, _}} = Ops.apply_op(Ops.new([]), {:frobnicate, "a"})
    end
  end

  describe "the rows of a moved block" do
    setup do
      cell = %Var{id: 9, key: "k", value: "Old"}
      row = %TableRow{id: 5, sync_uid: "s", vars: [cell]}
      ref = %Ref{id: 7, uid: "r", name: "body"}
      child = %Block{id: 3, uid: "c", refs: [ref], vars: [], table_rows: [row], children: []}
      from = %Block{id: 1, uid: "a", refs: [], vars: [], table_rows: [], children: [child]}
      to = %Block{id: 2, uid: "b", refs: [], vars: [], table_rows: [], children: []}

      base = Ops.from_entry_blocks([%{id: 1, block: from}, %{id: 2, block: to}])
      {:ok, base: base, child: child, from: from, to: to, move: {:move_to_parent, "c", "b", 0}}
    end

    # The form that shows the block in its new place has no ids for them
    test "are the ones they were, whether an edit was made before the move or after it", c do
      cell_path = [
        {:at, "table_rows", {"sync_uid", "s"}, [%{"sync_uid" => "s"}]},
        {:at, "vars", {"key", "k"}, []},
        "value"
      ]

      ref = &{:at, "refs", {"uid", "r"}, [Map.merge(%{"uid" => "r"}, &1)]}

      state =
        c.base
        |> apply!({:set_field, "c", [ref.(%{"id" => 7}), "description"], "Before", nil})
        |> apply!(c.move)
        |> apply!({:set_fields, "c", [{cell_path, "New"}, {[ref.(%{}), "image_id"], 1}], nil})

      {:ok, params} = Ops.materialize_child(state, "c")
      params = Ops.with_saved_ids(params, c.child)
      assert [%{"id" => 7, "description" => "Before", "image_id" => 1}] = params["refs"]
      assert [%{"id" => 5, "vars" => [%{"id" => 9, "value" => "New"}]}] = params["table_rows"]

      # Without it the session lets go of a text that is being typed in
      assert Ops.text_value(state, "c", [{"table_rows", "s"}, {"vars", "k"}, "value"]) == {:ok, "New"}
    end

    # The form of a block that has moved has no IDs for them. A revision that is activated,
    # or a definition, takes the ref and gives the variable another key.
    test "are gone with what was typed in them when they are written elsewhere, which is its author's", c do
      ref = {:at, "refs", {"uid", "r"}, [%{"uid" => "r", "name" => "body"}]}
      var = {:at, "vars", {"key", "title"}, [%{"key" => "title"}, %{"key" => "lead"}]}
      ann = Authors.operation(1, :default, "ann:1")
      child = %{c.child | vars: [%Var{id: 1, key: "title"}, %Var{id: 2, key: "lead"}]}

      rows = fn child ->
        Ops.from_entry_blocks([%{id: 1, block: %{c.from | children: [child]}}, %{id: 2, block: c.to}])
      end

      since = %{
        child
        | refs: [%Ref{id: 8, uid: "other", name: "body"}],
          vars: [%Var{id: 1, key: "heading"}, %Var{id: 2, key: "lead"}]
      }

      state =
        for op <- [c.move, {:set_fields, "c", [{[ref, "description"], "Ann"}, {[var, "value"], "Ann"}], nil}],
            reduce: Ops.keep_rows(rows.(child)) do
          state -> state |> Ops.apply_op(op, ann) |> elem(1)
        end

      {carried, []} = Ops.carry(state, rows.(child), rows.(since))
      assert Enum.map(carried.diffs["c"]["refs"], & &1["uid"]) == ["other"]
      assert Enum.map(carried.diffs["c"]["vars"], & &1["key"]) == ["heading", "lead"]

      assert for(
               {state, _authors, nil, _at} <- Ops.rows_out(carried),
               {list, [row]} <- state.diffs["c"]["block"],
               into: %{},
               do: {list, row}
             ) ==
               %{"refs" => %{"uid" => "r", "description" => "Ann"}, "vars" => %{"key" => "title", "value" => "Ann"}}
    end

    test "have the IDs they are saved under in what its form sends", c do
      cell = [{:at, "table_rows", {"sync_uid", "s"}, [%{"sync_uid" => "s"}, %{"sync_uid" => "new"}]}, "sequence"]
      added = %{"uid" => "new", "name" => "new"}
      op = {:set_fields, "c", [{cell, 1}, {["refs"], {:list, [%{"uid" => "r"}], [added, %{"uid" => "r"}]}}], nil}
      assert {:set_fields, "c", [{[{:at, _, _, names}, _], 1}, {["refs"], refs}], nil} = Ops.with_ids_of(op, c.child)
      assert names == [%{"sync_uid" => "s", "id" => 5}, %{"sync_uid" => "new"}]
      assert refs == {:list, [%{"uid" => "r", "id" => 7}], [added, %{"uid" => "r", "id" => 7}]}

      # One that is written elsewhere without the ref has nowhere for what was typed in it
      # since, by whom has heard of that or hasn't
      since = Ops.from_entry_blocks([%{id: 2, block: %{c.to | children: [%{c.child | refs: []}]}}])
      late = {:set_field, "c", [{:at, "refs", {"uid", "r"}, [%{"uid" => "r"}]}, "description"], "Late", nil}
      for op <- [Ops.with_ids_of(late, c.child), late], do: assert(apply!(since, op).diffs == %{"c" => %{}})
    end

    test "are the other editors' too when the block was moved into a new one and is carried", c do
      theirs = apply!(c.base, {:update, "c", %{"anchor" => "theirs"}})

      mine =
        c.base
        |> apply!({:insert, "new", :end, %{"block" => %{"uid" => "new", "type" => "container"}}})
        |> apply!({:update, "c", %{"description" => "Mine"}})
        |> apply!(put_elem(c.move, 2, "new"))

      assert {state, []} = Ops.carry(mine, c.base, theirs, lists: :merge)
      assert state.child_order["new"] == ["c"]
      assert %{"anchor" => "theirs", "description" => "Mine"} = state.diffs["c"]
    end
  end

  test "text_field/3: a page's input is in the row that it has the names of, whatever its number is now" do
    vars = for key <- ~w(intro lead), do: %Var{key: key, type: :text, value: "The #{key}"}

    body = %Ref{
      id: 7,
      uid: "body",
      name: "body",
      data: %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: "<p>A</p>"}}
    }

    block = Changeset.change(%Block{vars: vars, refs: [body], table_rows: []})

    # There was one before them when the page was drawn
    assert {:ok, [{"vars", "lead"}, "value"], :plain, "The lead", _path} =
             Ops.text_field(block, ~w(vars 2 value), [%{"key" => "lead"}])

    assert {:ok, [{"refs", "body"}, "text"], :rich, "<p>A</p>", _path} =
             Ops.text_field(block, ~w(refs 1 data data text), [%{"id" => "7"}])

    assert Ops.text_field(block, ~w(vars 0 value), [%{"key" => "title"}]) == :error
    assert {:ok, [{"vars", "intro"}, "value"], :plain, "The intro", _path} = Ops.text_field(block, ~w(vars 0 value))
  end

  test "named_by_page/2: a row that an ID or a lasting name tells from it is another" do
    find = fn rows, names -> if row = Ops.named_by_page(rows, names), do: row["value"] end
    one = %{"id" => 5, "sync_uid" => "same", "value" => "one"}
    other = %{"id" => 6, "sync_uid" => "same", "value" => "other"}
    names = %{"id" => "5", "sync_uid" => "same"}

    assert find.([one, other], names) == "one"
    assert find.([other], names) == nil
    # Two alike are each named by their ID, until the other one is gone (`mark_twins/2`)
    assert find.([%{one | "sync_uid" => "r5"}, %{other | "sync_uid" => "r6"}], names) == "one"
    # One that was saved since has an ID that the page hasn't heard of, and the other way
    assert find.([other], %{"sync_uid" => "same"}) == "other"
    assert find.([Map.delete(other, "id")], names) == "other"
    assert find.([%{"id" => 1, "key" => "photo", "value" => "photo"}], %{"id" => "2", "key" => "photo"}) == nil
    assert find.([%{"uid" => "a", "name" => "body", "value" => "a"}], %{"uid" => "b"}) == nil
  end

  test "named_by_page/2: a name is a text or a number" do
    rows = [%{"id" => 5, "key" => "lead"}]
    assert Ops.named_by_page(rows, %{"id" => 5}) == hd(rows)
    assert Ops.named_by_page(rows, %{"id" => %{"5" => "5"}, "key" => "lead"}) == hd(rows)

    for none <- [%{"key" => ["lead"]}, %{"id" => nil, "key" => ""}, %{}, "lead", nil],
        do: refute(Ops.named_by_page(rows, none))
  end

  describe "with_saved_ids/2" do
    test "gives rows the ids of the saved ones of their names, and leaves out one that is gone" do
      vars = for {id, key} <- [{1, "one"}, {2, "two"}, {3, "two"}], do: %Var{id: id, key: key}
      block = %Block{id: 1, refs: [%Ref{id: 7, uid: "r"}], vars: vars, table_rows: [%TableRow{id: 5, vars: []}]}

      params = %{
        "refs" => [%{"uid" => "gone"}, %{"uid" => "r", "id" => 6}, %{"uid" => "new", "name" => "new"}],
        # Two with one key go by their ids
        "vars" => [%{"key" => "two", "twin_id" => "3"}, %{"key" => "one", "value" => "x"}],
        # A row that was stored without a name has one of its id
        "table_rows" => [%{"sync_uid" => "r5"}]
      }

      params = Ops.with_saved_ids(params, block)
      assert params["refs"] == [%{"uid" => "r", "id" => 7}, %{"uid" => "new", "name" => "new"}]
      assert Enum.map(params["vars"], & &1["id"]) == [3, 1]
      assert params["table_rows"] == [%{"sync_uid" => "r5", "id" => 5}]
    end

    test "goes by the ID a row has before its name, and gives no saved row to two" do
      ids = fn rows, vars ->
        vars = for {id, key} <- vars, do: %Var{id: id, key: key}
        Enum.map(Ops.with_saved_ids(%{"vars" => rows}, %Block{id: 1, vars: vars})["vars"], & &1["id"])
      end

      # The other one of its key was taken out
      rows = [%{"id" => 1, "key" => "one"}, %{"id" => 3, "key" => "two"}, %{"id" => 4, "key" => "gone"}]
      assert ids.(rows, [{1, "renamed"}, {2, "two"}, {3, "two"}]) == [1, 3]

      # The definition has given the first one another key, and has a new one of the first's
      renamed = [{1, "renamed"}, {2, "one"}]
      assert ids.([%{"key" => "one", "value" => "a"}, %{"id" => 1, "key" => "renamed"}], renamed) == [2, 1]
      assert ids.([%{"id" => 1, "key" => "one", "value" => "a"}], renamed) == [1]
      assert ids.([%{"id" => 1, "key" => "one"}, %{"key" => "one", "value" => "a"}], [{1, "one"}]) == [1, nil]
    end

    # Copied by a site's own code, or by an import
    test "tells two saved table rows with one sync uid apart" do
      row = &%TableRow{id: &1, sync_uid: "same", vars: [%Var{id: &1 * 10, key: "name", value: &2}]}
      block = %Block{id: 1, uid: "a", refs: [], vars: [], table_rows: [row.(1, "One"), row.(2, "Two")], children: []}
      state = Ops.from_entry_blocks([%{id: 1, block: block}])
      rows = Ops.block_params(block)["table_rows"]

      write = fn change ->
        {:ok, %{"block" => params}} =
          state |> apply!({:set_field, "a", ["block", "table_rows"], change, nil}) |> Ops.materialize_root("a")

        for %{"id" => id} = row <- Ops.with_saved_ids(params, block)["table_rows"],
            do: {id, for(cell <- row["vars"] || [], do: {cell["id"], cell["value"]})}
      end

      assert write.({:list, rows, [hd(rows)]}) == [{1, []}]
      assert write.({:list, rows, tl(rows)}) == [{2, []}]
      typed = put_in(rows, [Access.at(0), "vars", Access.at(0), "value"], "Ann")

      {:ok, op} =
        Ops.field_op(
          Changeset.change(block),
          Changeset.change(%{block | table_rows: [row.(1, "Ann"), row.(2, "Two")]}),
          "a"
        )

      assert {:set_field, "a", [{:at, "table_rows", {"sync_uid", "r1"}, _} | _], "Ann", nil} = op
      assert write.(typed) == [{1, [{10, "Ann"}]}, {2, [{20, "Two"}]}]
    end
  end

  describe "changes_to_params/1" do
    test "flat changes become string-keyed params" do
      cs = Changeset.change(%Block{}, %{uid: "abc", active: false})
      assert Ops.changes_to_params(cs) == %{"uid" => "abc", "active" => false}
    end

    test "empty changeset produces empty params" do
      assert Ops.changes_to_params(Changeset.change(%Block{})) == %{}
    end

    test "nested assoc changesets become nested maps and lists" do
      var_cs = Changeset.change(%Var{}, %{key: "heading", value: "Hello"})

      cs =
        %Block{}
        |> Changeset.change(%{uid: "abc"})
        |> Changeset.put_assoc(:vars, [var_cs])

      params = Ops.changes_to_params(cs)

      assert params["uid"] == "abc"
      assert [var_params] = params["vars"]
      assert var_params["key"] == "heading"
      assert var_params["value"] == "Hello"
    end

    test "persisted children carry their primary key from data" do
      var_cs = Changeset.change(%Var{id: 42}, %{value: "Updated"})

      cs =
        %Block{}
        |> Changeset.change()
        |> Changeset.put_assoc(:vars, [var_cs])

      assert [%{"id" => 42, "value" => "Updated"}] = Ops.changes_to_params(cs)["vars"]
    end

    test "an explicit id change wins over the data primary key" do
      var_cs = Changeset.change(%Var{id: 42}, %{id: 43})

      cs =
        %Block{}
        |> Changeset.change()
        |> Changeset.put_assoc(:vars, [var_cs])

      assert [%{"id" => 43}] = Ops.changes_to_params(cs)["vars"]
    end

    test "children marked :replace or :delete are dropped from the list" do
      keep = Changeset.change(%Var{id: 1}, %{value: "keep"})
      replaced = %{Changeset.change(%Var{id: 2}) | action: :replace}
      deleted = %{Changeset.change(%Var{id: 3}) | action: :delete}

      cs =
        %Block{}
        |> Changeset.change()
        |> Changeset.put_assoc(:vars, [keep])

      # put_assoc computes :replace internally; splice explicit action-tagged
      # changesets into the change to pin the dropping behaviour
      cs = %{cs | changes: %{cs.changes | vars: [keep, replaced, deleted]}}

      assert [%{"id" => 1, "value" => "keep"}] = Ops.changes_to_params(cs)["vars"]
    end

    test "a :replace changeset in a single-assoc change is dropped entirely" do
      replaced = %{Changeset.change(%Var{id: 2}) | action: :replace}
      cs = %{Changeset.change(%Block{}) | changes: %{creator: replaced}}

      assert Ops.changes_to_params(cs) == %{}
    end

    test "non-changeset values pass through untouched" do
      now = DateTime.utc_now()
      cs = Changeset.change(%Block{}, %{rendered_at: now})
      assert Ops.changes_to_params(cs)["rendered_at"] == now
    end
  end
end

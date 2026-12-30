defmodule BrandoAdmin.Components.Form.BlockField.AuthorsTest do
  # Whose work a block holds, through everything that can happen to it before
  # it is saved.
  use ExUnit.Case, async: true

  alias Brando.EditSession.Data
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops

  @field :blocks
  @anchor ["block", "anchor"]
  @description ["block", "description"]

  defp entry_block(uid, id, opts \\ []) do
    %{
      id: id,
      block: %{
        uid: uid,
        id: id * 10,
        children: Keyword.get(opts, :children, []),
        refs: Keyword.get(opts, :refs, []),
        vars: [],
        table_rows: Keyword.get(opts, :table_rows, [])
      }
    }
  end

  defp child(uid, id), do: %{uid: uid, id: id, children: [], refs: [%{id: id + 1, uid: "#{uid}-ref"}], vars: []}

  defp rows,
    do: Ops.from_entry_blocks([entry_block("a", 1, children: [child("a1", 11), child("a2", 15)]), entry_block("b", 2)])

  defp by(who, n \\ 1), do: Authors.operation(who, :default, "#{who}:#{n}")

  defp apply_all(state, ops) do
    Enum.reduce(ops, state, fn {op, by}, state ->
      {:ok, state} = Ops.apply_op(state, op, by)
      state
    end)
  end

  defp set(uid, path, value), do: {:set_field, uid, path, value, 0}

  # Who, newest first
  defp who(state, uid, part), do: for(%{author_id: id} <- Ops.marks(state, uid)[part] || [], do: id)

  describe "a field" do
    test "belongs to whoever set it last, and the other fields to theirs" do
      state =
        apply_all(rows(), [
          {set("a", @anchor, "by ann"), by(:ann)},
          {set("a", @description, "by ann"), by(:ann, 2)},
          {set("a", @anchor, "by bob"), by(:bob)}
        ])

      assert Ops.marks(state, "a") == %{@anchor => [by(:bob)], @description => [by(:ann, 2)]}
    end

    test "that is set with another of the same data belongs to whoever set both" do
      caption = &%{"data" => %{"overrides" => [%{"uid" => "o", "alt" => &1, "use_default_alt" => &2}]}}
      ref = {:at, "refs", {"uid", "r"}, [%{"uid" => "r"}]}
      at = [ref, {:map, "data", caption.("Ann's", false)}, "data", {:at, "overrides", {"uid", "o"}, [%{"uid" => "o"}]}]
      op = {:set_fields, "a1", [{at ++ ["alt"], "Ann's"}, {at ++ ["use_default_alt"], false}], nil}
      marks = rows() |> apply_all([{op, by(:ann)}]) |> Ops.marks("a1")
      assert marks |> Map.keys() |> Enum.map(&List.last/1) |> Enum.sort() == ["alt", "use_default_alt"]
    end

    test "of merged text belongs to everyone who has typed in it" do
      merged = &{:merged, by(&1, &2)}

      state =
        apply_all(rows(), [
          {set("a", @anchor, "A"), merged.(:ann, 1)},
          {set("a", @anchor, "AB"), merged.(:bob, 1)},
          {set("a", @anchor, "AAB"), merged.(:ann, 2)}
        ])

      assert Ops.marks(state, "a") == %{@anchor => [by(:ann, 2), by(:bob)]}
      # and to one alone once the text is replaced
      assert state |> apply_all([{set("a", @anchor, "C"), by(:cat)}]) |> who("a", @anchor) == [:cat]

      # to whoever set the value it is in, too: what a slot was filled with
      ref = ["block", {:at, "refs", {"uid", "r"}, [%{"uid" => "r"}]}]
      picked = %{"type" => "picture", "data" => %{"alt" => "A"}}
      alt = ref ++ ["data", "data", "alt"]

      state =
        apply_all(rows(), [{set("a", ref ++ ["data"], picked), by(:ann)}, {set("a", alt, "AB"), merged.(:bob, 1)}])

      assert who(state, "a", Authors.address(alt)) == [:bob, :ann]
    end

    test "an op leaves as it is keeps its author" do
      state = apply_all(rows(), [{set("a", @anchor, "same"), by(:ann)}, {set("a", @anchor, "same"), by(:bob)}])
      assert who(state, "a", @anchor) == [:ann]
    end

    test "of a block sent whole changes hands only where its value does" do
      whole = fn anchor, description ->
        {:update, "a", %{"block" => %{"anchor" => anchor, "description" => description}}}
      end

      state = apply_all(rows(), [{whole.("ann", "ann"), by(:ann)}, {whole.("ann", "bob"), by(:bob)}])
      assert who(state, "a", @anchor) == [:ann]
      assert who(state, "a", @description) == [:bob]

      # set back to what is saved, it is nobody's
      state = apply_all(state, [{{:update, "a", %{"block" => %{"description" => "bob"}}}, by(:bob, 2)}])
      assert Map.keys(Ops.marks(state, "a")) == [@description]
    end

    test "in a row is named by the row, by its id once a save gave it one" do
      row = {:at, "refs", {"uid", "r"}, [%{"uid" => "r"}]}
      state = apply_all(rows(), [{set("a", ["block", row, "name"], "body"), by(:ann)}])
      assert who(state, "a", ["block", {"refs", {"uid", "r"}}, "name"]) == [:ann]

      saved = Ops.from_entry_blocks([entry_block("a", 1, refs: [%{id: 7, uid: "r"}]), entry_block("b", 2)])
      {state, []} = Ops.carry(state, rows(), saved)
      assert who(state, "a", ["block", {"refs", {"id", "7"}}, "name"]) == [:ann]
    end
  end

  describe "a list of rows" do
    @rows ["block", "table_rows"]
    defp row(uid, extra \\ %{}), do: Map.merge(%{"sync_uid" => uid}, extra)
    defp named(uid), do: ["block", {"table_rows", {"sync_uid", uid}}]

    test "says who added which row, who changed one, and who set the order" do
      one = [row("r1", %{"vars" => [%{"key" => "cell", "value" => "one"}]})]
      two = one ++ [row("r2")]
      changed = [row("r2"), row("r1", %{"vars" => [%{"key" => "cell", "value" => "changed"}]})]

      state =
        apply_all(rows(), [
          {set("a", @rows, {:list, [], one}), by(:ann)},
          {set("a", @rows, {:list, one, two}), by(:bob)},
          {set("a", @rows, {:list, two, changed}), by(:cat)}
        ])

      assert who(state, "a", named("r1")) == [:ann]
      assert who(state, "a", named("r2")) == [:bob]
      assert who(state, "a", @rows) == [:cat]
      assert who(state, "a", named("r1") ++ [{"vars", {"key", "cell"}}, "value"]) == [:cat]

      # a row that goes takes what was changed in it along
      state = apply_all(state, [{set("a", @rows, {:list, changed, [row("r2")]}), by(:dan)}])
      assert Map.keys(Ops.marks(state, "a")) |> Enum.sort() == Enum.sort([@rows, named("r2")])
    end

    test "gives a change to a row somebody else removed to nobody" do
      rows = [row("r1"), row("r2")]
      cell = ["block", {:at, "table_rows", {"sync_uid", "r1"}, [%{"sync_uid" => "r1"}]}, "height"]

      state =
        apply_all(rows(), [
          {set("a", @rows, {:list, [], rows}), by(:ann)},
          {set("a", @rows, {:list, rows, [row("r2")]}), by(:bob)},
          {set("a", cell, 3), by(:cat)}
        ])

      refute state |> Ops.marks("a") |> Authors.accounts() |> MapSet.member?(:cat)
    end
  end

  describe "a block" do
    test "someone added, moved or removed says who, whatever others do in it" do
      state =
        apply_all(rows(), [
          {{:insert, "n", :end, %{"block" => %{"anchor" => "ann"}}}, by(:ann)},
          {set("n", @anchor, "bob"), by(:bob)},
          {{:move, "n", 0}, by(:cat)},
          {{:delete, "b"}, by(:dan)}
        ])

      assert Ops.marks(state, "n") == %{:inserted => [by(:ann)], @anchor => [by(:bob)], :place => [by(:cat)]}
      assert Ops.marks(state, "b") == %{removed: [by(:dan)]}
      assert Authors.operations(Ops.marks(state, "n"), @description) == [by(:ann)]
    end

    test "is placed by whoever moved it, not by those it passed" do
      five = Ops.new(~w(a b c d e))
      placed = fn state -> for({uid, %{place: _}} <- state.authors, do: uid) end

      assert five |> apply_all([{{:reorder, ~w(e a b c d)}, by(:ann)}]) |> placed.() == ["e"]
      assert five |> apply_all([{{:reorder, ~w(b c d a e)}, by(:ann)}]) |> placed.() == ["a"]
      assert five |> apply_all([{{:reorder, ~w(a b c d e)}, by(:ann)}]) |> placed.() == []

      state = apply_all(rows(), [{{:reorder_children, "a", ["a2", "a1"]}, by(:ann)}])
      assert [_one] = placed.(state)
    end

    test "removed and brought back holds everybody's work again" do
      state = apply_all(rows(), [{set("a", @anchor, "ann"), by(:ann)}, {set("a1", ["anchor"], "bob"), by(:bob)}])
      snapshot = Ops.bin_snapshot(state, "a")
      gone = apply_all(state, [{{:delete, "a"}, by(:cat)}])
      assert who(gone, "a", :removed) == [:cat]
      assert Ops.marks(gone, "a1") == %{removed: [by(:cat)]}

      assert apply_all(gone, [{{:restore, snapshot}, by(:cat, 2)}]).authors == state.authors
    end

    # The bin of the editor who removed it was filled before the others' ops
    # reached them, and before a save gave the block its rows.
    test "comes back as it was when its removal arrived" do
      {:ok, state} = Ops.apply_op(rows(), {:insert, "n", :end, %{"block" => %{}}}, by(:ann))
      snapshot = Ops.bin_snapshot(state, "n")
      saved = Ops.from_entry_blocks([entry_block("a", 1), entry_block("b", 2), entry_block("n", 3)])

      state =
        apply_all(saved, [
          {set("n", @anchor, "bob"), by(:bob)},
          {{:delete, "n"}, by(:ann, 2)},
          {{:restore, snapshot}, by(:ann, 3)}
        ])

      assert state.statuses["n"] == :persisted
      assert state.db_ids["n"] == {3, 30}
      assert who(state, "n", @anchor) == [:bob]
      assert state.deleted == []
    end

    test "moved to another parent keeps its authors, and its place is the one's who moved it last" do
      ref = {:at, "refs", {"id", 12}, [%{"id" => 12}]}

      state =
        apply_all(rows(), [
          {set("a1", [ref, "name"], "ann"), by(:ann)},
          {set("a1", ["anchor"], "bob"), by(:bob)},
          {{:insert_child, "a1", "in-a1", :end, %{}}, by(:ann, 2)},
          {{:insert_child, "a1", "other", 0, %{}}, by(:ann, 3)},
          {{:reorder_children, "a1", ["in-a1", "other"]}, by(:ann, 4)},
          {move("a1", "b"), by(:bob, 2)}
        ])

      moved = apply_all(state, [{move("a1", "a2"), by(:cat)}])

      assert Ops.marks(moved, "a1") == %{
               [{"refs", {"id", "12"}}, "name"] => [by(:ann)],
               ["anchor"] => [by(:bob)],
               :place => [by(:cat)]
             }

      for uid <- ["in-a1", "other"], do: assert(Ops.marks(moved, uid) == Ops.marks(state, uid))
    end

    defp move(uid, parent), do: {:move_to_parent, uid, parent, :end, %{rel_ids: %{}, row_order: %{}}}

    test "that comes back as a copy is the work of those who worked in it, by the names its rows have there" do
      ref = {:at, "refs", {"id", 12}, [%{"id" => 12}]}

      state =
        apply_all(rows(), [{set("a1", [ref, "name"], "ann"), by(:ann)}, {set("a2", ["anchor"], "bob"), by(:bob)}])

      ref = %{"uid" => "a1-ref", "name" => "ann"}
      params = %{"uid" => "a", "children" => [%{"uid" => "a1", "refs" => [ref]}, %{"uid" => "a2", "anchor" => "bob"}]}
      saved = %{"a1" => %{uid: "a1", refs: [%{id: 12, uid: "a1-ref"}]}}
      authors = Ops.copied_authors(state, "a", params, &saved[&1])

      assert authors["a1"] == %{:inserted => [by(:ann)], [{"refs", {"uid", "a1-ref"}}, "name"] => [by(:ann)]}
      assert MapSet.new(authors["a"].inserted) == MapSet.new([by(:ann), by(:bob)])
    end
  end

  describe "in the session" do
    defp seeded(base, held \\ nil) do
      {:seeded, data} = Data.join(Data.new(1), @field, base, held || base)
      data
    end

    test "what is typed while a save runs keeps its author, and what the save wrote has none" do
      data = seeded(rows())
      {:ok, data} = Data.apply_op(data, @field, set("a", @anchor, "ann"), nil, by(:ann))
      data = Data.mark_save(data, @field, :saver, 0)
      {:ok, data} = Data.apply_op(data, @field, set("b", @anchor, "bob"), nil, by(:bob))
      {:ok, data, []} = Data.rebase(data, @field, rows(), {:client, :saver})

      assert Data.state(data, @field).authors == %{"b" => %{@anchor => [by(:bob)]}}
    end

    test "an outside write leaves everybody's work theirs" do
      ops = [
        {set("a", @anchor, "ann"), by(:ann)},
        {{:insert, "n", :end, %{"block" => %{}}}, by(:bob)},
        {{:move, "b", 0}, by(:cat)},
        {{:delete, "a2"}, by(:dan)}
      ]

      state = apply_all(rows(), ops)
      {carried, []} = Ops.carry(state, rows(), rows())
      assert carried.authors == state.authors
    end

    test "an editor back after a crash brings whose work it held along" do
      {:ok, held} = Ops.apply_op(rows(), set("a", @anchor, "ann"), by(:ann))
      held = apply_all(held, [{set("a", @description, "bob"), by(:bob)}])
      assert Data.state(seeded(rows(), held), @field).authors == held.authors

      # onto a session somebody else started
      {:ok, data} = Data.apply_op(seeded(rows()), @field, set("a", @description, "cat"), nil, by(:cat))
      {{:merged, []}, data} = Data.join(data, @field, rows(), held)
      state = Data.state(data, @field)
      assert state.diffs["a"]["block"] == %{"anchor" => "ann", "description" => "bob"}
      assert state.authors == held.authors
    end

    test "a copy of the whole field is the work of who restores it where it differs from what is saved" do
      whole = %{"block" => %{"uid" => "a", "anchor" => "restored", "description" => "Saved"}}
      saved = %{"a" => %{"uid" => "a", "anchor" => "Saved", "description" => "Saved"}}
      {:ok, copy} = Ops.apply_op(rows(), {:update, "a", whole}, by(:ann))
      copy = Ops.mark_changes(copy, saved, by(:ann))
      assert copy.authors == %{"a" => %{@anchor => [by(:ann)]}}

      state = apply_all(rows(), [{set("b", @anchor, "bob"), by(:bob)}, {{:carry, copy, rows()}, by(:ann, 2)}])
      assert state.authors == %{"a" => %{@anchor => [by(:ann)]}, "b" => %{@anchor => [by(:bob)]}}
    end
  end
end

defmodule BrandoAdmin.Components.Form.BlockField.OwnWorkTest do
  # What of the unsaved work in a block field is one account's. Whatever comes out
  # of `OwnWork.of/3` is shown to that account alone, so nothing that somebody
  # else wrote may be in it.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Villain.Blocks.TextBlock
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.OwnWork
  alias BrandoAdmin.Components.Form.BlockField.Settlement

  defp block(uid, id, opts \\ []) do
    loaded = [children: [], refs: [], vars: [], table_rows: [], block_identifiers: []]
    struct(%Block{uid: uid, id: id, type: :module, module_id: 7}, Keyword.merge(loaded, opts))
  end

  defp text_ref(id, uid, text),
    do: %Ref{id: id, uid: uid, name: "body", data: %TextBlock{type: "text", data: %TextBlock.Data{text: text}}}

  defp table_row(id), do: %TableRow{id: id, sync_uid: "r#{id}", vars: [%Var{id: id * 10, key: "cell", value: "saved"}]}

  # Two roots, `a` with the children `x` and `y`, and `b`
  defp rows do
    a = [
      children: [block("x", 11), block("y", 12)],
      refs: [text_ref(5, "a-ref", "saved")],
      table_rows: [table_row(1), table_row(2)]
    ]

    [%{id: 1, block: block("a", 1, a)}, %{id: 2, block: block("b", 2)}, %{id: 3, block: block("c", 3)}]
  end

  # The unsaved work after `ops`, `{account, op}`, none of it stored
  defp left(ops) do
    base = Ops.from_entry_blocks(rows())

    ops
    |> Enum.with_index()
    |> Enum.reduce(base, fn {{who, op}, n}, state ->
      by = if match?({:both, _}, who), do: {:merged, by(elem(who, 1), n)}, else: by(who, n)
      {:ok, state} = Ops.apply_op(state, op, by)
      state
    end)
    |> Settlement.after_copy([], base, rows())
  end

  defp by(who, n), do: Authors.operation(who, :default, "#{who}:#{n}")

  defp own(ops, who) do
    own = ops |> left() |> OwnWork.of(rows(), who)
    # what is anybody else's is not in it, nor whose it is
    for {_op, authors} <- own, {_uid, marks} <- authors, {_part, operations} <- marks do
      assert Enum.any?(operations, &(&1.author_id == who))
    end

    Settlement.state(rows(), own)
  end

  defp root(state, uid) do
    {:ok, %{"block" => block}} = Ops.materialize_root(state, uid)
    Map.delete(block, "sequence")
  end

  defp new_block(uid, extra \\ %{}) do
    ref = %{"uid" => uid <> "-ref", "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => "by ann"}}}
    var = %{"key" => "size", "type" => "string", "label" => "Size", "value" => "by ann"}

    Map.merge(
      %{
        "uid" => uid,
        "type" => :module,
        "module_id" => 9,
        "anchor" => "by-ann",
        "description" => "by ann",
        "refs" => [ref],
        "vars" => [var]
      },
      extra
    )
  end

  defp insert(uid), do: {:insert, uid, :end, %{"block" => new_block(uid)}}
  defp ref_text(uid), do: ["block", {:at, "refs", {"uid", uid <> "-ref"}, []}, "data", "data", "text"]
  defp set(uid, path, value), do: {:set_field, uid, path, value, nil}

  describe "a new block" do
    test "is whole for the one who added it, without what others changed last in it" do
      ops = [
        {:ann, insert("n")},
        {:bob, set("n", ref_text("n"), "SECRET")},
        {:bob, set("n", ["block", "description"], "SECRET")},
        {:bob, set("n", ["block", "anchor"], "bob")},
        {:ann, set("n", ["block", "anchor"], "ann-again")}
      ]

      state = own(ops, :ann)
      refute inspect(state) =~ "SECRET"
      block = root(state, "n")
      assert %{"module_id" => 9, "anchor" => "ann-again", "vars" => [%{"value" => "by ann"}]} = block
      refute is_map_key(block, "description")
      # the ref is hers, and empty
      assert [%{"uid" => "n-ref", "name" => "body", "data" => %{"type" => "text", "data" => none}}] = block["refs"]
      assert none == %{}
    end

    test "that somebody else added gives back the account's own leaves alone" do
      ops = [
        {:ann, insert("n")},
        {:bob, set("n", ref_text("n"), "by bob")},
        {:bob, set("n", ["block", {:at, "vars", {"key", "size"}, []}, "value"], "bob's size")}
      ]

      state = own(ops, :bob)
      refute inspect(state) =~ "by ann"

      assert root(state, "n") == %{
               "uid" => "n",
               "type" => :module,
               "module_id" => 9,
               "refs" => [
                 %{"uid" => "n-ref", "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => "by bob"}}}
               ],
               "vars" => [%{"key" => "size", "type" => "string", "label" => "Size", "value" => "bob's size"}],
               "children" => []
             }
    end

    test "is not in the work of an account that has done nothing in it" do
      assert own([{:ann, insert("n")}, {:bob, {:move, "b", 0}}], :bob).order == ~w(b a c)
      refute Ops.known?(own([{:ann, insert("n")}, {:ann, insert("m")}], :bob), "n")
    end

    test "has the blocks under it by whoever added them" do
      ops = [
        {:ann, insert("n")},
        {:bob, {:insert_child, "n", "bobs", :end, new_block("bobs", %{"description" => "SECRET"})}},
        {:ann, {:insert_child, "bobs", "anns", :end, new_block("anns", %{"description" => "deep"})}},
        {:cat, {:insert_child, "n", "cats", :end, new_block("cats", %{"description" => "SECRET"})}}
      ]

      state = own(ops, :ann)
      refute inspect(state) =~ "SECRET"

      assert %{"children" => [%{"uid" => "bobs", "children" => [%{"uid" => "anns", "description" => "deep"}]} = bobs]} =
               root(state, "n")

      # it only holds what is hers
      assert Map.keys(bobs) |> Enum.sort() == ~w(children module_id sequence type uid)

      assert %{"children" => [%{"uid" => "bobs", "description" => "SECRET", "children" => []}]} =
               root(own(ops, :bob), "n")
    end

    test "text two typed in together is each one's" do
      ops = [
        {:cat, insert("n")},
        {{:both, :ann}, set("n", ref_text("n"), "a")},
        {{:both, :bob}, set("n", ref_text("n"), "ab")}
      ]

      for who <- [:ann, :bob], do: assert(inspect(own(ops, who)) =~ ~s("text" => "ab"))
    end

    test "nobody has the ones no editor made" do
      ops = [{nil, insert("n")}, {:ann, set("n", ["block", "anchor"], "ann")}]
      assert %{"anchor" => "ann"} = block = root(own(ops, :ann), "n")
      refute is_map_key(block, "description")
    end

    test "holds a saved block that was dragged into it, for the one who dragged it" do
      dragged = %{"uid" => "x", "type" => :module, "module_id" => 7, "description" => "saved"}

      ops = [
        {:ann, insert("n")},
        {:bob, {:insert_child, "n", "x", :end, dragged}},
        {:ann, set("x", ["anchor"], "SECRET")}
      ]

      # the save took it along when it left out the new block
      base = Ops.from_entry_blocks(rows())
      stored = Enum.map(rows(), &%{&1 | block: %{&1.block | children: []}})

      state =
        for {{who, op}, n} <- Enum.with_index(ops), reduce: base do
          state -> state |> Ops.apply_op(op, by(who, n)) |> elem(1)
        end

      left = Settlement.after_copy(state, [], base, stored)
      own = &Settlement.state(stored, OwnWork.of(left, stored, &1))
      assert [%{"uid" => "x", "description" => "saved"} = x] = root(own.(:bob), "n")["children"]
      refute is_map_key(x, "anchor")
      assert [%{"uid" => "x", "anchor" => "SECRET"} = x] = root(own.(:ann), "n")["children"]
      refute is_map_key(x, "description")
    end
  end

  describe "in a saved block" do
    test "each field is its last editor's" do
      ops = [
        {:ann, set("a", ["block", "anchor"], "ann")},
        {:bob, set("a", ["block", "description"], "SECRET")},
        {:ann, set("x", ["anchor"], "ann")},
        {:bob, set("x", ["anchor"], "SECRET")}
      ]

      state = own(ops, :ann)
      refute inspect(state) =~ "SECRET"
      assert state.diffs["a"] == %{"block" => %{"anchor" => "ann"}}
      assert state.diffs["x"] in [nil, %{}]
      assert own(ops, :cat) == Ops.from_entry_blocks(rows())
    end

    test "an embed set whole is without what somebody has changed in it since" do
      path = ["block", {:at, "refs", {"id", 5}, [%{"id" => 5}]}, "data"]

      ops = [
        {:ann, set("a", path, %{"type" => "text", "data" => %{"text" => "ann", "type" => "ann"}})},
        {:bob, set("a", path ++ ["data", "text"], "SECRET")}
      ]

      state = own(ops, :ann)
      refute inspect(state) =~ "SECRET"
      assert [%{"data" => %{"type" => "text", "data" => %{"type" => "ann"}}}] = root(state, "a")["refs"]
      assert [%{"data" => %{"data" => %{"text" => "SECRET"}}}] = root(own(ops, :bob), "a")["refs"]
      refute inspect(own(ops, :bob)) =~ ~s("ann")
    end

    @table ["block", "table_rows"]
    @was [%{"id" => 1, "sync_uid" => "r1"}, %{"id" => 2, "sync_uid" => "r2"}]
    defp added(uid, value), do: %{"sync_uid" => uid, "vars" => [%{"key" => "cell", "type" => "string", "value" => value}]}

    defp cell(uid, value),
      do:
        set(
          "a",
          ["block", {:at, "table_rows", {"sync_uid", uid}, []}, {:at, "vars", {"key", "cell"}, []}, "value"],
          value
        )

    defp cells(state) do
      for row <- root(state, "a")["table_rows"] || [],
          do: {row["id"] || row["sync_uid"], get_in(row, ["vars", Access.at(0), "value"])}
    end

    test "the rows somebody added are theirs, and the list is the last one's" do
      [one, two] = @was
      anns = [one, two, added("new", "ann")]
      bobs = [two, added("new", "ann"), added("bobs", "SECRET")]

      ops = [
        {:ann, set("a", @table, {:list, @was, anns})},
        {:bob, set("a", @table, {:list, anns, bobs})},
        {:bob, cell("new", "SECRET")}
      ]

      state = own(ops, :ann)
      refute inspect(state) =~ "SECRET"
      # the row Bob took out is there, and the one she added is empty
      assert cells(state) == [{1, nil}, {2, nil}, {"new", nil}]
      assert cells(own(ops, :bob)) == [{2, nil}, {"new", "SECRET"}, {"bobs", "SECRET"}]

      # a cell in somebody else's new row brings the row, by its name
      assert cells(own(ops ++ [{:cat, cell("bobs", "cat")}], :cat)) == [{1, nil}, {2, nil}, {"bobs", "cat"}]
    end
  end

  describe "where blocks are" do
    test "each has the moves and the removals they made" do
      dragged = %{"uid" => "x", "type" => :module, "module_id" => 7}

      ops = [
        {:ann, {:move, "c", 0}},
        {:bob, {:move, "b", 0}},
        {:ann, {:insert_child, "b", "x", :end, dragged}},
        {:bob, {:delete, "y"}}
      ]

      ann = own(ops, :ann)
      assert {ann.order, ann.child_order["a"], ann.child_order["b"], ann.deleted} == {~w(c a b), ["y"], ["x"], []}
      bob = own(ops, :bob)
      assert {bob.order, bob.child_order["a"], bob.deleted} == {~w(b a c), ["x"], ["y"]}
      assert bob.child_order["b"] in [nil, []]
    end

    test "what somebody removed before somebody else removed the block it was in is still removed" do
      ops = [{:ann, {:delete, "x"}}, {:bob, {:delete, "a"}}]
      assert {%{order: ~w(a b c)} = ann, bob} = {own(ops, :ann), own(ops, :bob)}
      assert {ann.child_order["a"], ann.deleted} == {["y"], ["x"]}
      assert bob.order == ~w(b c)
    end
  end
end

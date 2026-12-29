defmodule BrandoAdmin.Components.Form.BlockField.SettlementTest do
  # What a save leaves pending in lists, places and new blocks, from the rows
  # before it, the ones it asked for, the ones the context returned and the ones
  # that are stored. test/brando_admin/live/block_settlement_test.exs has the
  # same through real forms.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias BrandoAdmin.Components.Form.BlockField.Authors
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
    left = Settlement.after_save(collected, save, stored)
    {left, Settlement.state(stored, left)}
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
      assert [{1, _}, {2, _}, {"new", "New"}] = rows(state)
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
      ops = [{cell({"id", 1}, "By Ann"), by(:ann)}, {cell({"id", 2}, "By Bob"), by(:bob)}]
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
      before = tree(~w(x y)) ++ [entry_block("b", 2)]
      asked = tree(~w(y)) ++ [entry_block("b", 2, children: [block("x", 50, [])])]
      {left, state} = after_save([{{:move_to_parent, "x", "b", :end}, by(:bob)}], before, asked, before, before)

      assert [{{:move_to_parent, "x", "b", :end}, _}] = left
      assert {state.parents["x"], state.child_order["a"]} == {"b", ["y"]}
      assert who(state, "x") == [:bob]
    end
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

      assert authors == %{"a" => %{["description"] => [by(:ann)]}}
    end
  end

  describe "after_copy/4" do
    defp after_copy(ops, replaced, base, rows) do
      base = Ops.from_entry_blocks(base)
      left = base |> apply_all(ops) |> Settlement.after_copy(replaced, base, rows)
      Settlement.state(rows, left)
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
end

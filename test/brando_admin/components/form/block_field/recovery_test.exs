defmodule BrandoAdmin.Components.Form.BlockField.RecoveryTest do
  # What a block field's session has stored of each account's work, and what
  # comes of it on the rows there are when it is applied again. The stored
  # value goes through JSON here, as it does in the database.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.IdentifierMetas
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery

  @ann {1, "default"}
  @bob {2, "default"}

  defp entry_block(uid, id, opts \\ []), do: %{id: id, block: block(uid, id * 10, opts)}

  defp block(uid, id, opts) do
    struct(
      %Block{
        uid: uid,
        id: id,
        type: :module,
        module_id: 5,
        children: [],
        refs: [],
        vars: [],
        table_rows: [],
        block_identifiers: []
      },
      opts
    )
  end

  defp vars(values),
    do: for({{key, value}, id} <- Enum.with_index(values, 1), do: %Var{id: id, key: key, type: :string, value: value})

  defp row({id, sync_uid, value}),
    do: %TableRow{id: id, sync_uid: sync_uid, vars: [%Var{id: id && id * 100, key: "name", type: :string, value: value}]}

  defp params(rows), do: Ops.block_params(block("a", 10, table_rows: Enum.map(rows, &row/1)))["table_rows"]

  defp by({id, form}, n \\ 1), do: Authors.operation(id, String.to_atom(form), "#{id}:#{n}")

  defp apply_all(state, ops) do
    Enum.reduce(ops, state, fn {op, by}, state ->
      {:ok, state} = Ops.apply_op(state, op, by)
      state
    end)
  end

  defp state(rows, ops), do: rows |> Ops.from_entry_blocks() |> apply_all(ops)

  # What is stored of the work of `account`, by uid
  defp stored(rows, state, account) do
    work = Recovery.work(:blocks, state, Recovery.saved_parts(rows, state.authors))

    for {["blocks", "blocks", uid], %{read: read}} <- Map.get(work, account, %{}), into: %{} do
      {value, nil, nil} = read.()
      {uid, value |> Jason.encode!() |> Jason.decode!()}
    end
  end

  # The work of `account` applied again on `rows`, on what others have there
  defp again(values, rows, ops \\ [], opts \\ [account: @ann]) do
    now = state(rows, ops)
    {made, refused} = Recovery.restore(values, rows, now, opts)
    {Enum.reduce(made, now, fn {_uid, op}, now -> elem(Ops.apply_op(now, op, by(@ann, 99)), 1) end), refused}
  end

  defp set_var(uid, key, value), do: {:set_field, uid, ["block", {:at, "vars", {"key", key}, []}, "value"], value, nil}

  defp named(state, uid, id) do
    {:ok, params} = Ops.materialize_root(state, uid)
    Enum.find_value(params["block"]["vars"] || [], &(to_string(&1["id"]) == to_string(id) && &1["value"]))
  end

  defp list(before, now), do: {:set_field, "a", ["block", "table_rows"], {:list, params(before), params(now)}, nil}

  defp cells(state) do
    {:ok, params} = Ops.materialize_root(state, "a")

    for row <- params["block"]["table_rows"] || [],
        do: {row["id"] || row["sync_uid"], row["vars"] && hd(row["vars"])["value"]}
  end

  @one {1, "r1", "One"}
  @two {2, "r2", "Two"}
  @new {nil, "new", "New"}

  describe "fields of a saved block" do
    test "each account's own, with the value they changed" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old lead"}]))]
      state = state(rows, [{set_var("a", "title", "Ann"), by(@ann)}, {set_var("a", "lead", "Bob"), by(@bob)}])

      assert %{"a" => %{"fields" => [%{"value" => "Ann", "base" => base}], "module" => %{"module_id" => 5}}} =
               stored(rows, state, @ann)

      assert base == Brando.EditSession.Recovery.checksum("Old")
      {state, []} = rows |> stored(state, @ann) |> again(rows)
      assert named(state, "a", 1) == "Ann"
      assert named(state, "a", 2) == nil
    end

    test "text the session merged is in both, an overwritten value in the last one's alone" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}]))]
      merged = state(rows, [{set_var("a", "title", "A"), by(@ann)}, {set_var("a", "title", "AB"), {:merged, by(@bob)}}])

      for account <- [@ann, @bob],
          do: assert(%{"a" => %{"fields" => [%{"value" => "AB"}]}} = stored(rows, merged, account))

      replaced = state(rows, [{set_var("a", "title", "A"), by(@ann)}, {set_var("a", "title", "B"), by(@bob)}])
      assert stored(rows, replaced, @ann) == %{}
    end

    test "unasked, what somebody saved or changed since is left as it is, and the rest is made again" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old"}, {"note", "Old"}]))]
      ops = for key <- ~w(title lead note), do: {set_var("a", key, "Ann"), by(@ann)}
      values = stored(rows, state(rows, ops), @ann)

      now = [entry_block("a", 1, vars: vars([{"title", "Saved since"}, {"lead", "Old"}, {"note", "Old"}]))]
      bobs = [{set_var("a", "note", "Bob"), by(@bob)}]

      {state, refused} = again(values, now, bobs, account: @ann, unasked: true)
      assert {named(state, "a", 1), named(state, "a", 2), named(state, "a", 3)} == {nil, "Ann", "Bob"}
      assert refused == ["a"]

      {state, []} = again(values, now, bobs)
      assert {named(state, "a", 1), named(state, "a", 2), named(state, "a", 3)} == {"Ann", "Ann", "Ann"}
    end

    test "a block or a variable that is gone is not made again" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}])), entry_block("b", 2)]
      state = state(rows, [{set_var("a", "title", "Ann"), by(@ann)}])
      values = stored(rows, state, @ann)

      assert {gone, ["a"]} = again(values, tl(rows))
      refute Ops.known?(gone, "a")

      assert {state, ["a"]} = again(values, [entry_block("a", 1)])
      assert state.diffs == %{}
    end

    test "a selection's metas, a removal among them" do
      rows = [entry_block("a", 1, identifier_metas: %{"P_1" => %{"day" => "1"}, "P_2" => %{"day" => "2"}})]
      set = &{:set_field, "a", ["block", {:merge, "identifier_metas"} | &1], &2, nil}

      state =
        state(rows, [{set.(["P_1", "day"], "3"), by(@ann)}, {set.(["P_2"], IdentifierMetas.removed()), by(@ann, 2)}])

      {again, []} = rows |> stored(state, @ann) |> again(rows)
      assert again.diffs["a"] == state.diffs["a"]
    end
  end

  describe "the rows of a list" do
    test "an added one comes back beside one that was added since, a removed one goes again" do
      rows = [entry_block("a", 1, table_rows: [row(@one), row(@two)])]
      state = state(rows, [{list([@one, @two], [@two, @new]), by(@ann)}])

      now = [entry_block("a", 1, table_rows: [row(@one), row(@two), row({3, "r3", "Three"})])]
      {state, []} = rows |> stored(state, @ann) |> again(now)
      assert Enum.sort(cells(state)) == Enum.sort([{2, nil}, {3, nil}, {"new", "New"}])
    end

    test "an unsaved one of a colleague's is not in it, nor what they typed in mine" do
      rows = [entry_block("a", 1, table_rows: [row(@one)])]
      cell = ["block", {:at, "table_rows", {"sync_uid", "new"}, []}, {:at, "vars", {"key", "name"}, []}, "value"]

      state =
        state(rows, [
          {list([@one], [@one, @new]), by(@ann)},
          {list([@one, @new], [@one, @new, {nil, "bobs", "Bob's"}]), by(@bob)},
          {{:set_field, "a", cell, "Bob in Ann's", nil}, by(@bob, 2)}
        ])

      {again, []} = rows |> stored(state, @ann) |> again(rows)
      assert Enum.map(cells(again), &elem(&1, 0)) |> Enum.sort() == [1, "new"]
      refute inspect(stored(rows, state, @ann)) =~ "Bob"
    end

    test "text in a colleague's unsaved row is its author's alone, and doesn't bring the row back" do
      rows = [entry_block("a", 1, table_rows: [row(@one)])]
      cell = ["block", {:at, "table_rows", {"sync_uid", "new"}, []}, {:at, "vars", {"key", "name"}, []}, "value"]
      state = state(rows, [{list([@one], [@one, @new]), by(@bob)}, {{:set_field, "a", cell, "Ann", nil}, by(@ann)}])

      values = stored(rows, state, @ann)
      assert [%{"value" => "Ann"}] = values["a"]["fields"]
      assert {again, ["a"]} = again(values, rows)
      assert again.diffs == %{}
    end

    test "one that has been saved since is not added a second time" do
      rows = [entry_block("a", 1, table_rows: [row(@one)])]
      state = state(rows, [{list([@one], [@one, @new]), by(@ann)}])
      now = [entry_block("a", 1, table_rows: [row(@one), row({2, "new", "New"})])]
      {again, _} = rows |> stored(state, @ann) |> again(now)
      refute Enum.any?(cells(again), &(elem(&1, 0) == "new"))
    end
  end

  describe "new, moved and removed blocks" do
    test "a new container and the blocks in it come back in their places, once" do
      rows = [entry_block("a", 1), entry_block("z", 2)]
      child = %{"uid" => "c1", "type" => "module", "module_id" => 7}
      new = %{"block" => %{"uid" => "c", "type" => "container", "children" => [child, %{child | "uid" => "c2"}]}}
      state = state(rows, [{{:insert, "c", 1, new}, by(@ann)}])

      values = stored(rows, state, @ann)
      assert Map.keys(values) == ["c", "c1", "c2"]
      {state, []} = again(values, rows)
      assert state.order == ["a", "c", "z"]
      assert state.child_order["c"] == ["c1", "c2"]

      now = Recovery.restore(values, rows, state, account: @ann)
      assert now == {[], []}
    end

    test "it goes after the block it was put after, wherever that is now" do
      rows = [entry_block("a", 1), entry_block("z", 2)]
      state = state(rows, [{{:insert, "n", 1, %{"block" => %{"uid" => "n"}}}, by(@ann)}])
      {state, []} = rows |> stored(state, @ann) |> again([entry_block("z", 2), entry_block("x", 3), entry_block("a", 1)])
      assert state.order == ["z", "x", "a", "n"]
    end

    test "its place is never told by a colleague's unsaved block" do
      rows = [entry_block("a", 1)]

      state =
        state(rows, [
          {{:insert, "bobs", 1, %{"block" => %{"uid" => "bobs"}}}, by(@bob)},
          {{:insert, "n", 2, %{"block" => %{"uid" => "n"}}}, by(@ann)}
        ])

      assert %{"n" => %{"after" => "a"}} = stored(rows, state, @ann)
    end

    test "a new block in a colleague's unsaved one is for its author to look at" do
      rows = [entry_block("a", 1)]

      state =
        state(rows, [
          {{:insert, "bobs", 1, %{"block" => %{"uid" => "bobs", "type" => "container"}}}, by(@bob)},
          {{:insert_child, "bobs", "n", 0, %{"uid" => "n"}}, by(@ann)}
        ])

      values = stored(rows, state, @ann)
      assert Map.keys(values) == ["n"]
      assert {again, ["n"]} = again(values, rows)
      assert again.order == ["a"]
    end

    test "a new block lacks what a colleague put in it, and the colleague has that alone" do
      rows = []

      new = %{
        "block" => %{
          "uid" => "n",
          "vars" => [%{"key" => "title", "value" => "Ann"}, %{"key" => "lead", "value" => "Ann"}]
        }
      }

      state = state(rows, [{{:insert, "n", 0, new}, by(@ann)}, {set_var("n", "lead", "Bob"), by(@bob)}])

      assert %{"n" => %{"inserted" => %{"vars" => [%{"value" => "Ann"}, lead]}}} = stored(rows, state, @ann)
      assert lead == %{"key" => "lead"}
      assert %{"n" => %{"fields" => [%{"value" => "Bob"}]} = bobs} = stored(rows, state, @bob)
      refute Map.has_key?(bobs, "inserted")
    end

    test "a move and a removal are made again, and a removal of what is gone is done" do
      rows = [entry_block("a", 1), entry_block("b", 2), entry_block("c", 3)]
      state = state(rows, [{{:move, "a", 2}, by(@ann)}, {{:delete, "b"}, by(@ann, 2)}])
      values = stored(rows, state, @ann)

      {state, []} = again(values, rows)
      assert state.order == ["c", "a"]
      {state, []} = again(values, [entry_block("a", 1), entry_block("c", 3)])
      assert state.order == ["c", "a"]
    end

    test "a child that was moved to another parent is moved again" do
      child = block("k", 30, [])
      rows = [entry_block("p", 1, type: :container, children: [child]), entry_block("q", 2, type: :container)]

      state =
        state(rows, [
          {{:delete, "k"}, by(@ann)},
          {{:insert_child, "q", "k", 0, %{"uid" => "k", "type" => "module"}}, by(@ann, 2)}
        ])

      {state, []} = rows |> stored(state, @ann) |> again(rows)
      assert state.child_order["q"] == ["k"]
      assert Map.get(state.child_order, "p", []) == []
    end

    test "a block that somebody brought back in another place is not moved" do
      rows = [entry_block("p", 1, type: :container)]
      state = state(rows, [{{:insert_child, "p", "n", 0, %{"uid" => "n"}}, by(@ann)}])
      values = stored(rows, state, @ann)

      assert {again, ["n"]} = again(values, rows, [{{:insert, "n", 1, %{"block" => %{"uid" => "n"}}}, by(@bob)}])
      assert again.order == ["p", "n"]
    end
  end

  test "the work changes its mark only when it, its place or what is saved has changed" do
    rows = [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old"}]))]

    mark = fn rows, state ->
      Recovery.work(:blocks, state, Recovery.saved_parts(rows, state.authors))[@ann][["blocks", "blocks", "a"]].mark
    end

    ops = [{set_var("a", "title", "A"), by(@ann)}]
    state = state(rows, ops)
    assert mark.(rows, state) == mark.(rows, state(rows, ops ++ [{set_var("a", "lead", "Bob"), by(@bob)}]))
    assert mark.(rows, state) != mark.(rows, state(rows, ops ++ [{set_var("a", "title", "AB"), by(@ann, 2)}]))
    assert mark.(rows, state) != mark.([entry_block("a", 1, vars: vars([{"title", "Saved"}, {"lead", "Old"}]))], state)
  end
end

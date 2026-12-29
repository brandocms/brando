defmodule BrandoAdmin.Components.Form.BlockField.TableRowsTest do
  # A block's table rows in the op store and in the edit session: a row is
  # one row from the moment it is added, named by its sync uid until a save
  # gives it an id, and once it is removed nothing brings it back.
  use ExUnit.Case, async: true

  alias Brando.EditSession.Data
  alias BrandoAdmin.Components.Form.BlockField.Ops

  @field :entry_blocks

  # The block "a" as it is loaded: each row `{id, sync uid, var id}`
  defp loaded(rows) do
    rows =
      for {id, sync_uid, var_id} <- rows,
          do: %{id: id, sync_uid: sync_uid, vars: [%{id: var_id, key: "name"}]}

    Ops.from_entry_blocks([%{id: 1, block: %{uid: "a", id: 10, children: [], table_rows: rows}}])
  end

  # A row as a form's snapshot holds it
  defp row(names, value, sequence \\ 0),
    do: Map.merge(%{"sequence" => sequence, "vars" => [%{"key" => "name", "value" => value}]}, names)

  defp rows_op(before, after_list), do: {:set_field, "a", ["block", "table_rows"], {:list, before, after_list}, nil}

  defp cell_op(name, rows, value) do
    path = ["block", {:at, "table_rows", name, rows}, {:at, "vars", {"key", "name"}, [%{"key" => "name"}]}, "value"]
    {:set_field, "a", path, value, nil}
  end

  defp apply!(state, op) do
    {:ok, state} = Ops.apply_op(state, op)
    state
  end

  defp submit!(data, op) do
    {:ok, data} = Data.apply_op(data, @field, op)
    data
  end

  defp session(base) do
    {:seeded, data} = Data.join(Data.new(1), @field, base, base)
    data
  end

  defp saved(data, rows) do
    {:ok, data, []} = Data.rebase(data, @field, loaded(rows), {:client, :a}, 0)
    data
  end

  # What a save writes: each row's names and its first cell
  defp rows(%Data{} = data), do: data |> Data.state(@field) |> rows()

  defp rows(%Ops{} = state) do
    {:ok, params} = Ops.materialize_root(state, "a")
    params["block"]["table_rows"]
  end

  defp names(state), do: Enum.map(rows(state), &(&1["id"] || &1["sync_uid"]))
  defp values(state), do: Enum.map(rows(state), &(&1["vars"] |> hd() |> Map.get("value")))

  @alice %{"id" => 1, "sync_uid" => "r1"}
  @carol %{"sync_uid" => "new"}

  describe "a removed row" do
    test "stays removed when an edit of one of its cells arrives late" do
      before = [row(@alice, "Alice"), row(@carol, "Carol", 1)]
      removal = rows_op(before, [row(@alice, "Alice")])
      late = cell_op({"sync_uid", "new"}, [%{"id" => 1}, @carol], "Carla")

      state = [{1, "r1", 11}] |> loaded() |> apply!(rows_op([row(@alice, "Alice")], before))

      for ops <- [[removal, late], [late, removal]] do
        assert ops |> Enum.reduce(state, &apply!(&2, &1)) |> names() == [1]
      end
    end

    test "that was saved stays removed, before and after the save that deletes it" do
      base = loaded([{1, "r1", 11}, {2, "r2", 12}])
      before = [row(@alice, "Alice"), row(%{"id" => 2, "sync_uid" => "r2"}, "Bob", 1)]
      late = cell_op({"id", 2}, [%{"id" => 1}, %{"id" => 2}], "Bobby")

      data = base |> session() |> submit!(rows_op(before, [hd(before)]))
      assert data |> submit!(late) |> names() == [1]

      data = data |> Data.mark_save(@field, :a, 0) |> submit!(late) |> saved([{1, "r1", 11}])
      assert rows(data) == nil
      assert data |> submit!(late) |> rows() == nil
    end

    test "that was never saved stays removed after a save" do
      base = loaded([{1, "r1", 11}])
      with_carol = [row(@alice, "Alice"), row(@carol, "Carol", 1)]
      late = cell_op({"sync_uid", "new"}, [%{"id" => 1}, @carol], "Carla")

      data =
        base
        |> session()
        |> submit!(rows_op([row(@alice, "Alice")], with_carol))
        |> submit!(rows_op(with_carol, [row(@alice, "Alice")]))
        |> Data.mark_save(@field, :a, 0)
        |> submit!(late)
        |> saved([{1, "r1", 11}])

      assert rows(data) == nil
      assert data |> submit!(late) |> rows() == nil
    end

    test "is not brought back by another editor moving or adding rows meanwhile" do
      bob = %{"id" => 2, "sync_uid" => "r2"}
      base = loaded([{1, "r1", 11}, {2, "r2", 12}])
      before = [row(@alice, "Alice"), row(bob, "Bob", 1)]
      removal = rows_op(before, [row(bob, "Bob")])
      # every row's sequence follows its place, so moving one changes them all
      added = rows_op(before, [row(@carol, "Carol"), row(@alice, "Alice", 1), row(bob, "Bob", 2)])

      for ops <- [[removal, added], [added, removal]] do
        assert ops |> Enum.reduce(base, &apply!(&2, &1)) |> names() == ["new", 2]
      end
    end

    test "is not brought back by a browser that still showed it" do
      with_carol = [row(@alice, "Alice"), row(@carol, "Carol", 1)]

      state =
        [{1, "r1", 11}]
        |> loaded()
        |> apply!(rows_op([row(@alice, "Alice")], with_carol))
        |> apply!(rows_op(with_carol, [row(@alice, "Alice")]))

      stale = rows_op([row(@alice, "Alice")], [row(@alice, "Alice"), row(@carol, "Carla", 1)])
      assert Ops.removed_rows?(state, stale)
      assert state |> apply!(stale) |> names() == [1]
    end

    test "stays removed when its editors come back to a new session, whoever is first" do
      base = loaded([{1, "r1", 11}])
      with_carol = [row(@alice, "Alice"), row(@carol, "Carol", 1)]
      shared = apply!(base, rows_op([row(@alice, "Alice")], with_carol))
      removed = apply!(shared, rows_op(with_carol, [row(@alice, "Alice")]))
      edited = apply!(shared, cell_op({"sync_uid", "new"}, [%{"id" => 1}, @carol], "Carla"))

      for [first, second] <- [[removed, edited], [edited, removed]] do
        {:seeded, data} = Data.join(Data.new(1), @field, base, first)
        {{:merged, []}, data} = Data.join(data, @field, base, second)
        assert data |> names() == [1]
      end
    end

    test "by a write outside the editor takes the unsaved edits in it along" do
      base = loaded([{1, "r1", 11}, {2, "r2", 12}])
      late = cell_op({"id", 2}, [%{"id" => 1}, %{"id" => 2}], "Bobby")

      data = base |> session() |> submit!(late)
      {:ok, data, []} = Data.rebase(data, @field, loaded([{1, "r1", 11}]), :carry, 0)
      assert data |> names() == [1]
      assert data |> submit!(late) |> names() == [1]
    end

    test "does not take the rows another write put in its place along" do
      base = loaded([{1, "r1", 11}, {2, "r2", 12}])
      late = cell_op({"id", 2}, [%{"id" => 1}, %{"id" => 2}], "Bobby")

      for {rows, ids} <- [
            {[{1, "r1", 11}, {2, "r2", 12}, {3, "r3", 13}], [1, 2, 3]},
            {[{8, "r1", 81}, {9, "r2", 91}], [8, 9]}
          ] do
        data = base |> session() |> submit!(late)
        {:ok, data, []} = Data.rebase(data, @field, loaded(rows), :carry, 0)
        assert names(data) == ids
      end
    end

    test "comes back with a recovery copy that holds it" do
      base = loaded([{1, "r1", 11}])
      with_carol = [row(@alice, "Alice"), row(@carol, "Carol", 1)]

      state =
        base
        |> apply!(rows_op([row(@alice, "Alice")], with_carol))
        |> apply!(rows_op(with_carol, [row(@alice, "Alice")]))

      copy = apply!(base, {:update, "a", %{"block" => %{"table_rows" => with_carol}}})
      state = apply!(state, {:carry, copy, base})
      assert values(state) == ["Alice", "Carol"]

      assert state |> apply!(cell_op({"sync_uid", "new"}, [%{"id" => 1}, @carol], "Carla")) |> values() == [
               "Alice",
               "Carla"
             ]
    end
  end

  describe "a new row" do
    test "and its cells keep their ids when the first save replays what was typed meanwhile" do
      # two new rows holding the same values
      one = %{"sync_uid" => "one"}
      two = %{"sync_uid" => "two"}

      data =
        []
        |> loaded()
        |> session()
        |> submit!(rows_op([], [row(one, "Same")]))
        |> submit!(rows_op([row(one, "Same")], [row(one, "Same"), row(two, "Same", 1)]))
        |> Data.mark_save(@field, :a, 0)
        |> submit!(cell_op({"sync_uid", "two"}, [one, two], "Changed"))
        |> saved([{5, "one", 51}, {6, "two", 61}])

      assert [%{"id" => 5} = first, %{"id" => 6, "vars" => [%{"id" => 61, "value" => "Changed"}]}] = rows(data)
      refute Map.has_key?(first, "vars")

      # an editor who has not seen the save yet
      data = submit!(data, cell_op({"sync_uid", "one"}, [one, two], "Also"))
      assert [%{"id" => 5, "vars" => [%{"id" => 51, "value" => "Also"}]}, %{"id" => 6}] = rows(data)
    end

    test "and its cells keep their ids when it is moved during the first save" do
      one = %{"sync_uid" => "one"}
      two = %{"sync_uid" => "two"}

      data =
        []
        |> loaded()
        |> session()
        |> submit!(rows_op([], [row(one, "A"), row(two, "B", 1)]))
        |> Data.mark_save(@field, :a, 0)
        |> submit!(rows_op([row(one, "A"), row(two, "B", 1)], [row(two, "B"), row(one, "Ada", 1)]))
        |> saved([{5, "one", 51}, {6, "two", 61}])

      assert [%{"id" => 6}, %{"id" => 5, "vars" => [%{"id" => 51, "value" => "Ada"}]}] = rows(data)
    end

    # The page was new, so no session ran: its author joins with what the save
    # wrote, or a colleague has opened the page already
    test "and its cells keep their ids when an edit made before the page's first save arrives after it" do
      base = loaded([{1, "r1", 11}, {2, "r2", 12}])
      late = cell_op({"sync_uid", "r1"}, [%{"sync_uid" => "r1"}, %{"sync_uid" => "r2"}], "Alicia")

      for data <- [Data.new(1), session(base)] do
        {_how, data} = Data.join(data, @field, base, base, nil, wrote: ["a"])
        data = submit!(data, late)
        assert [%{"id" => 1, "vars" => [%{"id" => 11, "value" => "Alicia"}]}, %{"id" => 2}] = rows(data)
      end
    end

    test "added by a save stays when an edit made before it arrives" do
      base = loaded([{1, "r1", 11}])

      data =
        base
        |> session()
        |> submit!(rows_op([row(@alice, "Alice")], [row(@alice, "Alice"), row(@carol, "Carol", 1)]))
        |> Data.mark_save(@field, :a, 0)
        |> saved([{1, "r1", 11}, {2, "new", 21}])
        |> submit!(cell_op({"id", 1}, [%{"id" => 1}], "Alicia"))

      assert data |> names() == [1, 2]
    end
  end

  # The session died before it had confirmed a change of each editor
  describe "two editors coming back to a new session" do
    @bob %{"id" => 2, "sync_uid" => "r2"}

    setup do
      base = loaded([{1, "r1", 11}, {2, "r2", 12}])
      cells = [%{"key" => "name", "value" => "Carol"}, %{"key" => "portrait", "image_id" => nil}]
      carol = Map.merge(@carol, %{"sequence" => 2, "vars" => cells})
      saved = [row(@alice, "Alice"), row(@bob, "Bob", 1)]
      %{base: base, saved: saved, rows: saved ++ [carol], confirmed: apply!(base, rows_op(saved, saved ++ [carol]))}
    end

    defp carols(key, field, value) do
      names = [%{"key" => "name"}, %{"key" => "portrait"}]
      row = {:at, "table_rows", {"sync_uid", "new"}, [%{"id" => 1}, %{"id" => 2}, @carol]}
      {:set_field, "a", ["block", row, {:at, "vars", {"key", key}, names}, field], value, nil}
    end

    defp join!(data, base, confirmed, op) do
      {how, data} = Data.join(data, @field, base, apply!(confirmed, op), nil, unconfirmed: {confirmed, [op]})
      assert how in [:seeded, {:merged, []}]
      data
    end

    test "both keep what they did in one new row, whoever is first", c do
      ops = [carols("name", "value", "Carla"), carols("portrait", "image_id", 5)]

      for ops <- [ops, Enum.reverse(ops)] do
        data = Enum.reduce(ops, Data.new(1), &join!(&2, c.base, c.confirmed, &1))
        assert names(data) == [1, 2, "new"]
        assert %{"vars" => [%{"value" => "Carla"}, %{"image_id" => 5}]} = List.last(rows(data))
      end
    end

    test "both keep a move and a change in a row, whoever is first", c do
      [alice, bob] = c.saved
      typed = cell_op({"id", 1}, [%{"id" => 1}, %{"id" => 2}], "Alicia")

      for {confirmed, [_, _ | added] = rows} <- [{c.base, c.saved}, {c.confirmed, c.rows}],
          moved = rows_op(rows, [bob, alice | added]),
          ops <- [[moved, typed], [typed, moved]] do
        data = Enum.reduce(ops, Data.new(1), &join!(&2, c.base, confirmed, &1))
        assert [%{"id" => 2}, %{"id" => 1, "vars" => [%{"value" => "Alicia"}]} | rest] = rows(data)
        assert length(rest) == length(added)
      end
    end

    test "keep both over a save that was running when the second came back", c do
      data = Data.new(1) |> join!(c.base, c.confirmed, carols("name", "value", "Carla")) |> Data.mark_save(@field, :a, 0)
      data = join!(data, c.base, c.confirmed, carols("portrait", "image_id", 5))

      # the save wrote the name; the portrait is the change it did not read
      cells = [%{id: 31, key: "name"}, %{id: 32, key: "portrait"}]

      rows =
        for {id, uid, var} <- [{1, "r1", 11}, {2, "r2", 12}],
            do: %{id: id, sync_uid: uid, vars: [%{id: var, key: "name"}]}

      block = %{uid: "a", id: 10, children: [], table_rows: rows ++ [%{id: 3, sync_uid: "new", vars: cells}]}
      {:ok, data, []} = Data.rebase(data, @field, Ops.from_entry_blocks([%{id: 1, block: block}]), {:client, :a}, 0)

      assert names(data) == [1, 2, 3]
      assert %{"vars" => [%{"id" => 31} = name, %{"id" => 32, "image_id" => 5}]} = List.last(rows(data))
      refute Map.has_key?(name, "value")
    end

    # A save wrote a row the second had not seen when it made its change, or
    # not even loaded. The first came back with the saved rows and no work of
    # its own, so the session has no change here.
    test "keep the row a save wrote meanwhile, over a change made to the rows before it", c do
      [alice, bob] = c.saved
      typed = cell_op({"id", 1}, [%{"id" => 1}, %{"id" => 2}], "Alicia")
      base = loaded([{1, "r1", 11}, {2, "r2", 12}, {3, "r3", 13}])

      for mine <- [c.base, base],
          {op, expected} <- [
            {typed, [1, 2, 3]},
            # it stays after the row it follows
            {rows_op(c.saved, [bob, alice]), [2, 3, 1]},
            {rows_op(c.saved, [bob]), [2, 3]},
            {rows_op(c.saved, c.rows), [1, 2, 3, "new"]}
          ] do
        held = apply!(mine, op)
        {{:merged, []}, data} = Data.join(session(base), @field, base, held, mine, unconfirmed: {mine, [op]})
        assert names(data) == expected
      end
    end

    test "bring what they had confirmed to one a fresh editor started", c do
      {:seeded, data} = Data.join(Data.new(1), @field, c.base, c.base)
      data = join!(data, c.base, c.confirmed, carols("portrait", "image_id", 5))
      assert names(data) == [1, 2, "new"]
      assert %{"vars" => [%{"value" => "Carol"}, %{"image_id" => 5}]} = List.last(rows(data))
    end
  end

  # An editor comes back with the rows from before a save, while another save
  # runs. What they typed before they read the rows again names the old ones.
  test "typing that names the rows from before a save keeps a new one through the next save too" do
    stale = loaded([{1, "r1", 11}, {2, "r2", 12}])
    all = [{1, "r1", 11}, {2, "r2", 12}, {3, "r3", 13}]
    data = all |> loaded() |> session() |> Data.mark_save(@field, :a, 0)

    {{:merged, []}, data} = Data.join(data, @field, loaded(all), stale, stale)
    late = cell_op({"id", 1}, [%{"id" => 1}, %{"id" => 2}], "Alicia")
    assert data |> saved(all) |> submit!(late) |> names() == [1, 2, 3]
  end

  test "rows two editors add at once are both there, each once" do
    base = loaded([{1, "r1", 11}])
    before = [row(@alice, "Alice")]
    mine = rows_op(before, before ++ [row(@carol, "Same", 1)])
    theirs = rows_op(before, before ++ [row(%{"sync_uid" => "other"}, "Same", 1)])

    for ops <- [[mine, theirs], [theirs, mine]] do
      assert ops |> Enum.reduce(base, &apply!(&2, &1)) |> names() |> Enum.sort() == [1, "new", "other"]
    end
  end

  test "moving a row keeps what another editor changed in it and the rows around it" do
    bob = %{"id" => 2, "sync_uid" => "r2"}
    base = loaded([{1, "r1", 11}, {2, "r2", 12}])
    before = [row(@alice, "Alice"), row(bob, "Bob", 1)]
    names = [%{"id" => 1}, %{"id" => 2}]

    state =
      base
      |> apply!(cell_op({"id", 1}, names, "Alicia"))
      |> apply!(cell_op({"id", 2}, names, "Bobby"))
      |> apply!(rows_op(before, [row(bob, "Bob"), row(@alice, "Alice", 1)]))

    assert values(state) == ["Bobby", "Alicia"]
  end
end

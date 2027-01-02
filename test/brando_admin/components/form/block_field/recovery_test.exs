defmodule BrandoAdmin.Components.Form.BlockField.RecoveryTest do
  # What a block field's session has stored of each account's work, and what
  # comes of it on the rows there are when it is applied again. The stored
  # value goes through JSON here, as it does in the database.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.IdentifierMetas
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.Villain.Blocks
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.PageInput
  alias BrandoAdmin.Components.Form.BlockField.Recovery

  @ann {1, "default"}
  @bob {2, "default"}

  defp entry_block(uid, id, opts \\ []), do: %{id: id, block: block(uid, id && id * 10, opts)}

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
    authors =
      for {_state, gone, _by} <- Ops.taken_out(state) ++ Enum.map(Ops.rows_out(state), &Tuple.delete_at(&1, 3)),
          reduce: state.authors,
          do: (all -> Map.merge(gone, all, fn _uid, a, b -> Map.merge(a, b) end))

    work = Recovery.work(:blocks, state, Ops.from_entry_blocks(rows), Recovery.saved_parts(rows, authors))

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

  # A colleague has it back too (`Ops`), and there is nothing to save
  describe "what is set back to what is saved" do
    test "is nothing to store: a value, the order of a list and a block's place" do
      rows = [entry_block("a", 1, description: "Old", table_rows: [row(@one), row(@two)]), entry_block("b", 2)]
      description = &{:set_field, "a", ["block", "description"], &1, nil}

      there_and_back = [
        {description.("New"), description.("Old")},
        {list([@one, @two], [@two, @one]), list([@two, @one], [@one, @two])},
        {{:move, "a", 1}, {:move, "a", 0}}
      ]

      for {there, back} <- there_and_back, by <- [@ann, @bob] do
        away = state(rows, [{there, by(@ann)}])
        assert %{"a" => _} = stored(rows, away, @ann)
        state = apply_all(away, [{back, by(by, 2)}])
        assert {stored(rows, state, @ann), stored(rows, state, @bob)} == {%{}, %{}}
      end
    end

    test "leaves what else is changed in the block" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old lead"}]))]

      typed =
        for {{key, value}, n} <- Enum.with_index([{"title", "New"}, {"lead", "New"}, {"title", "Old"}]),
            do: {set_var("a", key, value), by(@ann, n)}

      assert %{"a" => %{"fields" => [%{"at" => at, "value" => "New"}]}} = stored(rows, state(rows, typed), @ann)
      assert [["vars", _, _], "value"] = at
    end

    # Where it was, with a colleague's new block before it, is a place among those
    test "is a place still, beside a new block" do
      rows = [entry_block("a", 1), entry_block("b", 2)]
      new = {{:insert, "n", 1, %{"block" => %{"uid" => "n"}}}, by(@bob)}
      state = state(rows, [new, {{:move, "b", 0}, by(@ann)}, {{:move, "b", 2}, by(@ann, 2)}])
      assert state.order == ~w(a n b)
      assert %{"b" => %{"place" => %{"after" => ["n", "a"]}}} = stored(rows, state, @ann)
    end

    # One that is dragged along with those beside it is between them anywhere
    test "is a block's place only when those beside it are back too, at the top and in a container" do
      names = ~w(a b c d e)
      inside = [entry_block("box", 1, type: :container, children: for(uid <- names, do: block(uid, nil, [])))]
      :rand.seed(:exsss, {1, 2, 3})

      for {rows, in_box?} <- [{for(uid <- names, do: entry_block(uid, nil)), false}, {inside, true}], _run <- 1..40 do
        order = &if in_box?, do: &1.child_order["box"], else: &1.order

        Enum.reduce(1..4, state(rows, []), fn _drag, state ->
          drags = drags(order.(state))

          ops =
            for {uid, order} <- drags,
                do:
                  if(in_box?,
                    do: {:reorder_children, "box", order},
                    else: {:move, uid, Enum.find_index(order, &(&1 == uid))}
                  )

          state = apply_all(state, for(op <- ops, do: {op, by(@ann)}))
          values = stored(rows, state, @ann)
          {back, []} = again(values, rows)
          assert {order.(state), order.(back)} == {elem(List.last(drags), 1), order.(state)}
          assert values == %{} == (order.(state) == names)
          assert Recovery.saved(values, rows) == []
          state
        end)
      end
    end

    # A draft with both goes on with the move alone, whatever else is saved in that list
    test "is told of each block by what its own work is" do
      rows = [entry_block("a", 1, active: true), entry_block("b", 2), entry_block("c", 3)]
      hidden = {{:set_field, "a", ["block", "active"], false, nil}, by(@ann)}
      values = stored(rows, state(rows, [hidden, {{:move, "c", 1}, by(@ann, 2)}]), @ann)
      assert Map.keys(values) == ["a", "c"]
      assert Recovery.saved(values, [entry_block("a", 1, active: false) | tl(rows)]) == ["a"]
    end

    # What a page typed is kept as its input had it
    test "is told of a value as an input shows it" do
      rows = [entry_block("a", 1, description: nil, active: false, vars: [%Var{id: 1, key: "n", value: nil}])]

      fields =
        for {at, value} <- [{["description"], ""}, {["active"], "false"}, {[["vars", "id", "1"], "value"], ""}],
            do: %{"at" => at, "value" => value, "base" => nil}

      values = %{"a" => %{"fields" => fields}}
      assert Recovery.saved(values, rows) == ["a"]
      assert Recovery.left_of(values, rows, state(rows, []), nil) == %{}

      other = [entry_block("a", 1, description: "Now", active: true, vars: [%Var{id: 1, key: "n", value: "Now"}])]
      assert Recovery.saved(values, other) == []
      assert %{"a" => %{"fields" => ^fields}} = Recovery.left_of(values, other, state(other, []), nil)
    end

    # A group of blocks beside each other dragged after another one, or to the top, one at
    # a time: each with the order that gives
    defp drags(order) do
      group = Enum.slice(order, :rand.uniform(5) - 1, :rand.uniform(4))
      after_one = Enum.random([nil | order -- group])

      for {uid, n} <- Enum.with_index(group, 1) do
        {above, below} = (order -- Enum.take(group, n)) |> then(&Enum.split(&1, place_after(&1, after_one)))
        {uid, above ++ Enum.take(group, n) ++ below}
      end
    end

    defp place_after(_order, nil), do: 0
    defp place_after(order, uid), do: Enum.find_index(order, &(&1 == uid)) + 1
  end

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

    test "one that was emptied or turned off is" do
      rows = [entry_block("a", 1, active: true, description: "Old")]
      off = {:set_field, "a", ["block", "active"], false, nil}
      emptied = {:set_field, "a", ["block", "description"], nil, nil}
      {state, []} = rows |> stored(state(rows, [{off, by(@ann)}, {emptied, by(@ann, 2)}]), @ann) |> again(rows)
      assert %{"block" => %{"active" => false, "description" => nil}} = state.diffs["a"]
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

      # What is made again is hers to go on with. It isn't in what is left for her
      {_, left} = Recovery.restore_parts(values, now, state(now, bobs), account: @ann, unasked: true)
      ops = [{set_var("a", "lead", "Ann, on"), by(@ann, 3)} | bobs]
      {state, []} = again(left, now, ops)
      assert {named(state, "a", 1), named(state, "a", 2), named(state, "a", 3)} == {"Ann", "Ann, on", "Ann"}
      assert Recovery.made_again("blocks", values, left) == [{["blocks", "blocks", "a"], left["a"]}]
      assert Recovery.made_again("blocks", values, values) == []
      assert Recovery.made_again("blocks", values, %{}) == [["blocks", "blocks", "a"]]

      {state, []} = again(values, now, bobs)
      assert {named(state, "a", 1), named(state, "a", 2), named(state, "a", 3)} == {"Ann", "Ann", "Ann"}
    end

    test "what a colleague has changed to the same is on offer until it is saved" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}]))]
      values = stored(rows, state(rows, [{set_var("a", "title", "Same"), by(@ann)}]), @ann)
      bobs = [{set_var("a", "title", "Same"), by(@bob)}]

      # A value that is set to what it is stays Bob's, who can take it back
      for unasked <- [true, false], do: assert({_now, ["a"]} = again(values, rows, bobs, account: @ann, unasked: unasked))

      saved = [entry_block("a", 1, vars: vars([{"title", "Same"}]))]
      assert {_now, []} = again(values, saved, [], account: @ann, unasked: true)
    end

    test "what an empty slot was given leaves what a colleague has set in it since" do
      slot = %Ref{id: 3, uid: "r", name: "it", data: %Blocks.MediaBlock{type: "media"}}
      rows = [entry_block("a", 1, refs: [slot])]
      set = fn changes -> {:set_fields, "a", for({path, value} <- changes, do: {in_slot(path), value}), nil} end

      ops = [
        {set.([{["data"], %{"fetchpriority" => "auto"}}, {["type"], "picture"}]), by(@ann)},
        {set.([{["data", "img_class"], "Bob's"}]), by(@bob)}
      ]

      bobs = [{set.([{["type"], "picture"}, {["data", "img_class"], "Bob's"}]), by(@bob)}]

      for unasked <- [true, false] do
        # The kind that both gave it is on offer until it is saved
        {back, ["a"]} =
          rows |> stored(state(rows, ops), @ann) |> again(rows, bobs, account: @ann, unasked: unasked)

        assert [%{"data" => data}] = back.diffs["a"]["block"]["refs"]
        assert data == %{"type" => "picture", "data" => %{"fetchpriority" => "auto", "img_class" => "Bob's"}}
      end
    end

    defp in_slot(path),
      do: ["block", {:at, "refs", {"uid", "r"}, [%{"id" => 3, "uid" => "r"}]}, {:map, "data", %{}} | path]

    test "a block or a variable that is gone is not made again" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}])), entry_block("b", 2)]
      state = state(rows, [{set_var("a", "title", "Ann"), by(@ann)}])
      values = stored(rows, state, @ann)

      assert {gone, ["a"]} = again(values, tl(rows))
      refute Ops.known?(gone, "a")

      assert {state, ["a"]} = again(values, [entry_block("a", 1)])
      assert state.diffs == %{}
    end

    # An ID is another one when the block has been moved, and saved as new rows
    test "a variable whose block has been saved as new rows since has it, unless another has its key too" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old"}]))]
      values = rows |> state([{set_var("a", "lead", "Ann"), by(@ann)}]) |> then(&stored(rows, &1, @ann))

      moved = fn vars -> [entry_block("a", 1, vars: Enum.map(vars, &%{&1 | id: &1.id + 10}))] end
      {state, []} = again(values, moved.(vars([{"title", "Old"}, {"lead", "Old"}])))
      assert {named(state, "a", 11), named(state, "a", 12)} == {nil, "Ann"}

      assert {state, ["a"]} = again(values, moved.(vars([{"lead", "One"}, {"lead", "Two"}])))
      assert state.diffs == %{}
    end

    # What renames it keeps the row
    test "a variable whose definition has given it another key since has it" do
      rows = &[entry_block("a", 1, vars: vars([{"title", "Old"}, {&1, "Old"}]))]
      names = [%{"id" => 1, "key" => "title"}, %{"id" => 2, "key" => "lead"}]
      typed = {:set_field, "a", ["block", {:at, "vars", {"key", "lead"}, names}, "value"], "Ann", nil}
      state = state(rows.("lead"), [{typed, by(@ann)}])
      {back, []} = rows.("lead") |> stored(state, @ann) |> again(rows.("intro"))
      assert {named(back, "a", 1), named(back, "a", 2)} == {nil, "Ann"}

      # While its editor had the block open too
      [then, now] = for key <- ["lead", "intro"], do: Ops.from_entry_blocks(rows.(key))
      {state, []} = Ops.carry(state, then, now)
      {back, []} = rows.("intro") |> stored(state, @ann) |> again(rows.("intro"))
      assert named(back, "a", 2) == "Ann"
    end

    # What renames a key keeps the row, and a new variable can have the key since
    test "a variable whose key another one has by now is the one it was" do
      rows = &[entry_block("a", 1, vars: for({id, key} <- &1, do: %Var{id: id, key: key, type: :string}))]
      names = [%{"id" => 1, "key" => "title"}]
      typed = {:set_field, "a", ["block", {:at, "vars", {"key", "title"}, names}, "value"], "Ann", nil}
      values = stored(rows.([{1, "title"}]), state(rows.([{1, "title"}]), [{typed, by(@ann)}]), @ann)

      for unasked <- [true, false] do
        {back, []} = again(values, rows.([{1, "heading"}, {2, "title"}]), [], account: @ann, unasked: unasked)
        assert {named(back, "a", 1), named(back, "a", 2)} == {"Ann", nil}
      end
    end

    # The op was made before the save that gave the row and its cell their IDs
    test "a cell that was new to its editor has it, when its definition has given it another key since" do
      cell = &%Var{id: 7, key: &1, type: :string}
      rows = &[entry_block("a", 1, table_rows: [%TableRow{id: 1, sync_uid: "r1", vars: [cell.(&1)]}])]
      at = [{:at, "table_rows", {"sync_uid", "r1"}, [%{"sync_uid" => "r1"}]}, {:at, "vars", {"key", "title"}, []}]
      typed = {:set_field, "a", ["block" | at] ++ ["value"], "Ann", nil}
      values = stored(rows.("title"), state(rows.("title"), [{typed, by(@ann)}]), @ann)
      {back, []} = again(values, rows.("heading"))
      assert [{1, "Ann"}] = cells(back)
      assert [%{"vars" => [%{"key" => "heading"}]}] = back.diffs["a"]["block"]["table_rows"]
    end

    test "two variables with one key are told apart by their ids" do
      rows = [entry_block("a", 1, vars: vars([{"photo", "One"}, {"photo", "Two"}]))]
      set = {:set_field, "a", ["block", {:at, "vars", {"twin_id", "2"}, []}, "value"], "Ann", nil}
      {state, []} = rows |> stored(state(rows, [{set, by(@ann)}]), @ann) |> again(rows)
      assert {named(state, "a", 1), named(state, "a", 2)} == {nil, "Ann"}
    end

    # One of two has its name for itself once the other is gone
    for {name, left} <- [{"a third is taken out", [1, 2]}, {"the first is taken out", [2, 3]}, {"the second is", [1, 3]}] do
      @tag left: left
      test "two variables with one key are there once in a restored draft when #{name}", %{left: left} do
        loaded = &Ecto.put_meta(&1, state: :loaded)
        vars = [{"it", "one"}, {"it", "two"}, {"other", "three"}] |> vars() |> Enum.map(loaded)
        block = loaded.(block("a", 10, vars: vars))
        rows = [loaded.(%Page.Blocks{id: 1, block: block})]

        form = fn vars ->
          block = block |> Ecto.Changeset.change(anchor: "x") |> Ecto.Changeset.put_assoc(:vars, vars)
          rows |> hd() |> Ecto.Changeset.change() |> Ecto.Changeset.put_assoc(:block, block)
        end

        {:ok, op} = Ops.field_op(form.(vars), form.(Enum.filter(vars, &(&1.id in left))), "a")
        state = state(rows, [{op, by(@ann)}])
        {back, []} = rows |> stored(state, @ann) |> again(rows)

        for state <- [state, back] do
          {:ok, params} = Ops.materialize_root(state, "a")
          cast = Ops.with_saved_ids(params["block"], block)["vars"]
          assert Enum.map(cast, & &1["id"]) == left
        end
      end
    end

    test "typing in one of two variables with one key is never put in the other" do
      params = Ops.snapshot(%{"vars" => [%{"id" => 1, "key" => "photo"}, %{"id" => 2, "key" => "photo"}]})
      path = ~w(block vars 1 value)
      assert {:ok, [{"vars", {"twin_id", "2"}}, "value"], _path} = PageInput.input_path(path, [%{"id" => "2"}], params)

      # Neither has an ID in a block that isn't saved
      unsaved = %{"vars" => [%{"key" => "photo"}, %{"key" => "photo"}]}
      assert PageInput.input_path(path, [%{"key" => "photo"}], unsaved) == :error
      # nor one of them, where it is the saved one that would be found
      one_saved = %{"vars" => [%{"id" => 1, "key" => "photo"}, %{"key" => "photo"}]}
      assert PageInput.input_path(path, [%{"key" => "photo"}], one_saved) == :error
      input = %{path: path, rows: [%{"key" => "photo"}], value: "Ann", stamp: %{stream: "s", sequence: 1}}
      assert {["blocks", "blocks", "a"], value, _streams} = PageInput.apart("blocks", "a", input)
      rows = [entry_block("a", 1, vars: vars([{"photo", "One"}, {"photo", "Two"}]))]
      assert {_state, ["a"]} = again(%{"a" => value}, rows)
    end

    # One from a page of an older version by the row it was in
    test "a caption goes by the name that its input has" do
      captions = for uid <- ~w(g1 g2), do: %{"uid" => uid, "title" => uid}
      data = %{"data" => %{"gallery_object_overrides" => captions}}
      params = %{"refs" => [%{"uid" => "r", "data" => data}]}
      at = [{"refs", {"uid", "r"}}, "data", "data", {"gallery_object_overrides", {"uid", "g2"}}, "title"]

      for {name, rows} <- [{"g2", []}, {"1", [%{"uid" => "g2"}]}] do
        path = ~w(refs 0 data data gallery_object_overrides) ++ [name, "title"]
        rows = [%{"uid" => "r"} | rows]
        assert {:ok, ^at, _path} = PageInput.input_path(path, rows, params)
        assert PageInput.input_path(path, rows, %{"refs" => [%{"uid" => "r", "data" => %{"data" => %{}}}]}) == :error
        input = %{path: path, rows: rows, value: "Typed", stamp: %{stream: "s", sequence: 1}}
        assert {_address, %{"fields" => [%{"at" => offered}]}, _streams} = PageInput.apart("blocks", "a", input)
        assert Recovery.load_address(offered) == at
      end
    end

    # As the session judges what was typed. A whole block is sent when its forms can't be compared.
    test "the input of a page is found in an op that changes more" do
      captions = for {uid, title} <- [{"g1", "Ann"}, {"g2", "Bob"}], do: %{"uid" => uid, "title" => title, "on" => false}
      list = ["block", {:at, "refs", {"uid", "r"}, []}, "data", "gallery_object_overrides"]
      data = %{"gallery_object_overrides" => captions}
      whole = %{"block" => %{"description" => "Bob", "refs" => [%{"uid" => "r", "data" => data}]}}
      input = %{path: ~w(block refs 0 data gallery_object_overrides g2 title), value: "Bob"}
      at = ["block", {"refs", {"uid", "r"}}, "data", {"gallery_object_overrides", {"uid", "g2"}}, "title"]

      for op <- [
            {:set_fields, "a", [{["block", "description"], "Bob"}, {list, {:list, [hd(captions)], captions}}], nil},
            {:update, "a", whole}
          ],
          do: assert(PageInput.in_op(op, input) == {"a", at, "Bob"})

      assert PageInput.in_op({:set_field, "a", ["block", "description"], "Bob", nil}, input) == nil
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

    test "an added one takes none out when it comes back unasked beside one that was added since" do
      rows = [entry_block("a", 1, table_rows: [row(@one), row(@two)])]
      values = stored(rows, state(rows, [{list([@one, @two], [@one, @new, @two]), by(@ann)}]), @ann)
      now = [entry_block("a", 1, table_rows: [row(@one), row(@two), row({3, "r3", "Three"})])]
      {state, []} = again(values, now, [], account: @ann, unasked: true)
      assert cells(state) == [{1, nil}, {"new", "New"}, {2, nil}, {3, nil}]
    end

    test "one that was added goes where it was put when a colleague has changed the list since" do
      three = {3, "r3", "Three"}
      rows = [entry_block("a", 1, table_rows: Enum.map([@one, @two, three], &row/1))]
      [anns, bobs, first] = for name <- ~w(anns bobs first), do: {nil, name, name}

      for {bobs, now, order} <- [
            {[[@one, bobs, @two, three], [first, @one, bobs, @two, three]], [first, @one, bobs, @two, anns, three],
             ["first", 1, "bobs", 2, "anns", 3]},
            # The one before Bob's is hers, and is not there when his comes back first
            {[[bobs, @one, @two, three]], [anns, bobs, @one, @two, three], ["anns", "bobs", 1, 2, 3]}
          ] do
        lists = [[@one, @two, three] | bobs]

        bobs =
          for {[was, now], n} <- lists |> Enum.chunk_every(2, 1, :discard) |> Enum.with_index(),
              do: {list(was, now), by(@bob, n)}

        state = state(rows, bobs ++ [{list(List.last(lists), now), by(@ann)}])
        drafts = for who <- [@ann, @bob], do: {who, stored(rows, state, who)}

        for drafts <- [drafts, Enum.reverse(drafts)], unasked <- [false, true] do
          back =
            Enum.reduce(drafts, state(rows, []), fn {who, values}, now ->
              {made, _refused} = Recovery.restore(values, rows, now, account: who, unasked: unasked)
              apply_all(now, for({_uid, op} <- made, do: {op, by(who, 9)}))
            end)

          assert Enum.map(cells(back), &elem(&1, 0)) == order
        end
      end
    end

    # A draft has the fields by their addresses, the tenth row before the ninth
    test "one that was added leaves the others in their order, whichever of them its author typed in" do
      saved = [nine, ten, eleven] = for id <- 9..11, do: {id, "r#{id}", "Saved"}
      rows = [entry_block("a", 1, table_rows: Enum.map(saved, &row/1))]
      cell = &["block", {:at, "table_rows", {"sync_uid", "r#{&1}"}, []}, {:at, "vars", {"key", "name"}, []}, "value"]
      added = [nine, ten, @new, eleven]

      for typed <- [[9, 10], [9, 11], [10, 11]], unasked <- [true, false] do
        ops =
          for(id <- typed, do: {{:set_field, "a", cell.(id), "Ann's", nil}, by(@ann, id)}) ++
            [{list(saved, added), by(@ann)}, {list(added, added ++ [{nil, "bobs", "Bob's"}]), by(@bob)}]

        {back, []} = rows |> stored(state(rows, ops), @ann) |> again(rows, [], account: @ann, unasked: unasked)
        assert Enum.map(cells(back), &elem(&1, 0)) == [9, 10, "new", 11]
        assert for({id, "Ann's"} <- cells(back), do: id) == typed
      end
    end

    test "one that was added and is there in another place goes where it was put, when its author asks" do
      rows = &[entry_block("a", 1, table_rows: Enum.map(&1, fn row -> row(row) end))]
      bobs = {nil, "bobs", "Bob's"}

      ops = [
        {list([@one, @two], [@one, @new, @two]), by(@ann)},
        {list([@one, @new, @two], [@one, @new, @two, bobs]), by(@bob)}
      ]

      values = stored(rows.([@one, @two]), state(rows.([@one, @two]), ops), @ann)
      new = {9, "new", "New"}
      since = rows.([new, @one, @two])

      {left, ["a"]} = again(values, since, [], account: @ann, unasked: true)
      assert left.diffs["a"] in [nil, %{}]
      {back, []} = again(values, since)
      assert Enum.map(cells(back), &elem(&1, 0)) == [1, 9, 2]

      # Others can be between it and the one it was put after
      for unasked <- [true, false] do
        {back, []} = again(values, rows.([@one, @two, new]), [], account: @ann, unasked: unasked)
        assert back.diffs["a"] in [nil, %{}]
      end
    end

    # A block that has moved is saved with new rows
    test "a removed entry goes again when the entries have other ids by now" do
      picked = &for({id, entry} <- &1, do: %BlockIdentifier{id: id, identifier_id: entry})
      rows = [entry_block("a", 1, block_identifiers: picked.([{1, 7}, {2, 8}]))]

      [was, now] =
        for entries <- [[{1, 7}, {2, 8}], [{2, 8}]],
            do: Ops.block_params(block("a", 10, block_identifiers: picked.(entries)))

      op =
        {:set_field, "a", ["block", "block_identifiers"], {:list, was["block_identifiers"], now["block_identifiers"]},
         nil}

      values = stored(rows, state(rows, [{op, by(@ann)}]), @ann)

      {back, []} = again(values, [entry_block("a", 1, block_identifiers: picked.([{11, 7}, {12, 8}]))])
      assert [%{"id" => 12}] = back.diffs["a"]["block"]["block_identifiers"]
    end

    test "one that was added and that a colleague has removed since is refused where that is known" do
      rows = [entry_block("a", 1, table_rows: [row(@one)])]
      added = {list([@one], [@one, @new]), by(@ann)}
      removed = {list([@one, @new], [@one]), by(@bob)}
      values = stored(rows, state(rows, [added]), @ann)
      assert {_, ["a"]} = Recovery.restore(values, rows, state(rows, [added, removed]), account: @ann)
      assert {[_], []} = Recovery.restore(values, rows, state(rows, []), account: @ann)
    end

    test "one that was added to a colleague's new block goes where it was put" do
      rows = [entry_block("a", 1)]
      table = &params(for {id, name} <- &1, do: {id, name, name})
      new = %{"uid" => "n", "type" => "module", "table_rows" => table.([{nil, "r1"}, {nil, "r2"}])}
      list = {:list, new["table_rows"], table.([{nil, "r1"}, {nil, "mine"}, {nil, "r2"}])}
      add = {:set_field, "n", ["block", "table_rows"], list, nil}
      state = state(rows, [{{:insert, "n", 1, %{"block" => new}}, by(@bob)}, {add, by(@ann)}])
      values = stored(rows, state, @ann)
      assert {_, ["n"]} = again(values, rows)
      refute inspect(values) =~ ~s("value" => "r1")

      {again, []} = again(values, rows, [{{:insert, "n", 1, %{"block" => new}}, by(@bob)}])
      assert Enum.map(again.diffs["n"]["block"]["table_rows"], & &1["sync_uid"]) == ~w(r1 mine r2)
    end

    test "one that was added to a colleague's new block takes none of theirs out when it comes back unasked" do
      rows = [entry_block("a", 1)]
      table = &params(for name <- &1, do: {nil, name, name})
      new = %{"uid" => "n", "type" => "module", "table_rows" => table.(~w(r1 r2))}
      insert = {{:insert, "n", 1, %{"block" => new}}, by(@bob)}
      list = {:list, new["table_rows"], table.(~w(r1 mine r2))}
      state = state(rows, [insert, {{:set_field, "n", ["block", "table_rows"], list, nil}, by(@ann)}])
      {back, _left} = rows |> stored(state, @ann) |> again(rows, [insert], account: @ann, unasked: true)
      assert Enum.map(back.diffs["n"]["block"]["table_rows"], & &1["sync_uid"]) == ~w(r1 mine r2)
    end

    test "unasked, one that a colleague has typed in since is not taken out" do
      rows = [entry_block("a", 1, table_rows: [row(@one), row(@two)])]
      cell = ["block", {:at, "table_rows", {"sync_uid", "r1"}, []}, {:at, "vars", {"key", "name"}, []}, "value"]
      values = stored(rows, state(rows, [{list([@one, @two], [@two]), by(@ann)}]), @ann)
      bobs = [{{:set_field, "a", cell, "Bob's", nil}, by(@bob)}]

      {back, ["a"]} = again(values, rows, bobs, account: @ann, unasked: true)
      assert [{1, "Bob's"}, {2, _}] = cells(back)
      {back, []} = again(values, rows, bobs)
      assert [{2, _}] = cells(back)
    end

    test "one that a colleague took out is back with what was typed in it, beside one that was added since" do
      rows = [entry_block("a", 1, table_rows: [row(@one), row(@two)])]
      cell = ["block", {:at, "table_rows", {"sync_uid", "r1"}, []}, {:at, "vars", {"key", "name"}, []}, "value"]

      ops = [
        {{:set_field, "a", cell, "Ann", nil}, by(@ann)},
        {list([@one, @two], [@two]), by(@bob)},
        {list([@two], [@two, @new]), by(@ann, 2)}
      ]

      {back, []} = rows |> stored(state(rows, ops), @ann) |> again(rows)
      assert [{1, "Ann"}, {2, _}, {"new", "New"}] = back |> cells() |> Enum.sort()
    end

    test "one that a colleague took out is back beside one that was added with it, in every list" do
      gallery = %Gallery{id: 9, gallery_objects: [object(3, 20, nil)]}
      ref = %Ref{id: 1, uid: "it", name: "it", gallery_id: 9, gallery: gallery}
      rows = [entry_block("a", 1, refs: [ref], vars: vars([{"title", "Saved"}]), table_rows: [row(@one)])]
      saved = Ops.block_params(hd(rows).block)

      in_gallery = [
        {:at, "refs", {"uid", "it"}, [%{"id" => 1, "uid" => "it"}]},
        {:map, "gallery", %{"id" => 9}},
        "gallery_objects"
      ]

      for {path, there, name, fields} <- [
            {in_gallery, hd(saved["refs"])["gallery"]["gallery_objects"], "uid", %{"config" => %{"alt" => "Ann's"}}},
            {["table_rows"], saved["table_rows"], "sync_uid", %{"vars" => [%{"key" => "name", "value" => "Ann's"}]}},
            {["vars"], saved["vars"], "key", %{"type" => "string", "value" => "Ann's"}},
            {["refs"], saved["refs"], "uid", %{"data" => %{"type" => "text", "data" => %{"text" => "Ann's"}}}}
          ] do
        [p, q] =
          for n <- [50, 60],
              do:
                %{name => n, "name" => "name-#{n}"}
                |> Map.merge(fields)
                |> Map.reject(&(name != "uid" and elem(&1, 0) == "name"))

        change = fn was, now -> {:set_field, "a", ["block" | path], {:list, was, now}, nil} end

        ops = [
          {change.(there, there ++ [p]), by(@ann)},
          {change.(there ++ [p], there ++ [p, q]), by(@ann, 2)},
          {change.(there ++ [p, q], there ++ [q]), by(@bob)}
        ]

        values = stored(rows, state(rows, ops), @ann)
        {back, []} = again(values, rows)
        {:ok, list} = Ops.fetch_part(back.diffs["a"]["block"], Authors.address(path))

        assert for(row <- list, row[name] in [50, 60], do: {row[name], Map.take(row, Map.keys(fields))}) ==
                 [{50, fields}, {60, fields}]
      end
    end

    test "one that was added to a colleague's new block goes in the one that is there with what they typed in it" do
      rows = [entry_block("a", 1)]
      table = &params(for name <- &1, do: {nil, name, name})
      new = %{"uid" => "n", "type" => "module", "table_rows" => table.(~w(r1 r2))}
      cell = ["block", {:at, "table_rows", {"sync_uid", "mine"}, []}, {:at, "vars", {"key", "name"}, []}, "value"]

      state =
        state(rows, [
          {{:insert, "n", 1, %{"block" => new}}, by(@bob)},
          {{:set_field, "n", ["block", "table_rows"], {:list, table.(~w(r1 r2)), table.(~w(r1 mine r2))}, nil}, by(@ann)},
          {{:set_field, "n", cell, "Bob in Ann's", nil}, by(@bob, 2)}
        ])

      {bobs, []} = rows |> stored(state, @bob) |> again(rows, [], account: @bob, unasked: true)
      {made, []} = Recovery.restore(stored(rows, state, @ann), rows, bobs, account: @ann)

      {:ok, %{"block" => %{"table_rows" => table}}} =
        Ops.materialize_root(apply_all(bobs, for({_, op} <- made, do: {op, by(@ann, 9)})), "n")

      assert [["r1", "r1"], ["mine", "Bob in Ann's"], ["r2", "r2"]] =
               for(row <- table, do: [row["sync_uid"], hd(row["vars"])["value"]])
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

    test "one that took the place of a saved one with its name has what it held" do
      rows = [entry_block("a", 1, table_rows: [row(@one), row(@two)])]
      state = state(rows, [{list([@one, @two], [{nil, "r1", "From before"}, @two]), by(@ann)}])
      {state, []} = rows |> stored(state, @ann) |> again(rows)
      assert cells(state) == [{1, "From before"}, {2, nil}]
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

    test "it goes after a colleague's unsaved block when that is there, and else after the one before that" do
      rows = [entry_block("a", 1), entry_block("z", 2)]
      bobs = {{:insert, "bobs", 1, %{"block" => %{"uid" => "bobs"}}}, by(@bob)}

      values =
        rows
        |> state([bobs, {{:insert, "n", 2, %{"block" => %{"uid" => "n"}}}, by(@ann)}])
        |> then(&stored(rows, &1, @ann))

      assert {%{order: ["a", "n", "z"]}, []} = again(values, rows)
      assert {%{order: ["a", "bobs", "n", "z"]}, []} = again(values, rows, [bobs])
    end

    test "several stand in the order they were left in, moved ones among them" do
      rows = [entry_block("a", 1), entry_block("b", 2), entry_block("c", 3)]
      new = &{:insert, &1, &2, %{"block" => %{"uid" => &1}}}
      state = state(rows, for(op <- [new.("m", 0), {:move, "b", 1}, new.("n", 1)], do: {op, by(@ann)}))
      assert state.order == ~w(m n b a c)
      assert {%{order: ~w(m n b a c)}, []} = rows |> stored(state, @ann) |> again(rows)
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

    test "a removal leaves what somebody moved out of the block before, whoever's work is made again first" do
      rows = [
        entry_block("p", 1, type: :container, children: [block("k", 30, []), block("l", 31, [])]),
        entry_block("q", 2, type: :container)
      ]

      move = {:move_to_parent, "k", "q", 0}
      state = state(rows, [{move, by(@bob)}, {{:delete, "p"}, by(@ann)}])
      [anns, bobs] = for account <- [@ann, @bob], do: stored(rows, state, account)

      {alone, []} = again(anns, rows)
      assert {alone.order, alone.child_order["q"], Ops.known?(alone, "l")} == {["q"], ["k"], false}

      for {first, second} <- [{anns, bobs}, {bobs, anns}] do
        now = state(rows, [])
        {made, []} = Recovery.restore(first, rows, now)
        now = Enum.reduce(made, now, fn {_uid, op}, now -> elem(Ops.apply_op(now, op, by(@ann)), 1) end)
        {made, []} = Recovery.restore(second, rows, now)
        now = Enum.reduce(made, now, fn {_uid, op}, now -> elem(Ops.apply_op(now, op, by(@bob)), 1) end)
        assert {now.order, now.child_order["q"]} == {["q"], ["k"]}
      end
    end

    test "a removal leaves what somebody has moved out of the block since" do
      child = block("k", 30, [])
      rows = [entry_block("p", 1, type: :container, children: [child]), entry_block("q", 2, type: :container)]
      values = stored(rows, state(rows, [{{:delete, "p"}, by(@ann)}]), @ann)
      move = {:move_to_parent, "k", "q", 0}

      saved = [
        entry_block("p", 1, type: :container),
        entry_block("q", 2, type: :container, children: [block("k", 31, [])])
      ]

      for {rows, ops} <- [{rows, [{move, by(@bob)}]}, {saved, []}], unasked <- [false, true] do
        {back, []} = again(values, rows, ops, account: @ann, unasked: unasked)
        assert {back.order, back.child_order["q"]} == {["q"], ["k"]}
      end
    end

    test "unasked, a block stays where a colleague has put it since, and one they have worked in is there" do
      rows = for {uid, id} <- [{"a", 1}, {"b", 2}, {"c", 3}], do: entry_block(uid, id)
      values = stored(rows, state(rows, [{{:move, "a", 2}, by(@ann)}, {{:delete, "b"}, by(@ann, 2)}]), @ann)
      bobs = [{{:move, "a", 1}, by(@bob)}, {{:set_field, "b", ["block", "description"], "Bob's", nil}, by(@bob, 2)}]

      {back, left} = again(values, rows, bobs, account: @ann, unasked: true)
      assert back.order == ["b", "a", "c"]
      assert Enum.sort(left) == ["a", "b"]
      {back, []} = again(values, rows, bobs)
      assert back.order == ["c", "a"]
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

  describe "a new block that has been saved since" do
    setup do
      body = %{"uid" => "r", "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => "Early"}}}
      block = %{"uid" => "n", "type" => "module", "module_id" => 5, "description" => "Early", "refs" => [body]}
      new = Map.put(block, "vars", [%{"key" => "title", "type" => "string", "value" => "Early"}])
      inserted = {{:insert, "n", 1, %{"block" => new}}, by(@ann)}
      rows = [entry_block("a", 1)]

      data = %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: "Early"}}
      ref = %Ref{id: 7, uid: "r", name: "body", data: data}
      stored = entry_block("n", 2, description: "Early", refs: [ref], vars: vars([{"title", "Early"}]))
      %{rows: rows, inserted: inserted, saved: rows ++ [stored]}
    end

    test "has nothing more to give when nothing was typed in it", c do
      values = stored(c.rows, state(c.rows, [c.inserted]), @ann)

      for unasked <- [false, true],
          do: assert({[], []} = Recovery.restore(values, c.saved, state(c.saved, []), unasked: unasked))
    end

    test "has nothing more to give for a slot somebody else picked an empty kind of media for", c do
      slot = %{"uid" => "r", "name" => "it", "data" => %{"type" => "media", "data" => %{}}}
      inserted = {:insert, "n", 1, %{"block" => %{"uid" => "n", "type" => "module", "refs" => [slot]}}}
      at = ["block", {:at, "refs", {"uid", "r"}, []}, {:map, "data", %{"type" => "file"}}]
      picked = {:set_fields, "n", [{at ++ ["data"], nil}, {at ++ ["type"], "file"}], nil}
      values = stored(c.rows, state(c.rows, [{inserted, by(@ann)}, {picked, by(@bob)}]), @ann)

      ref = %Ref{id: 7, uid: "r", name: "it", data: %Blocks.FileBlock{type: "file", data: nil}}
      saved = c.rows ++ [entry_block("n", 2, refs: [ref])]
      assert {[], []} = Recovery.restore(values, saved, state(saved, []), account: @ann)
    end

    test "has what was typed in it after that, which nobody is given unasked", c do
      ref = {:at, "refs", {"uid", "r"}, []}

      typed =
        for {path, value} <- [
              {["block", "description"], "Later"},
              {["block", ref, "data", "data", "text"], "Later"},
              {["block", {:at, "vars", {"key", "title"}, []}, "value"], "Later"}
            ],
            do: {{:set_field, "n", path, value, nil}, by(@ann, 2)}

      row = {:set_field, "n", ["block", "table_rows"], {:list, [], params([@new])}, nil}
      values = stored(c.rows, state(c.rows, [c.inserted] ++ typed ++ [{row, by(@ann, 3)}]), @ann)
      assert {[], ["n"]} = Recovery.restore(values, c.saved, state(c.saved, []), account: @ann, unasked: true)

      {state, []} = again(values, c.saved)
      assert %{"block" => %{"description" => "Later"}} = state.diffs["n"]
      assert named(state, "n", 1) == "Later"
      {:ok, %{"block" => block}} = Ops.materialize_root(state, "n")
      assert [%{"id" => 7, "data" => %{"type" => "text", "data" => %{"text" => "Later"}}}] = block["refs"]
      assert [%{"sync_uid" => "new"}] = block["table_rows"]
    end

    # Its table, which was saved with both rows, and what was done to it after that
    defp with_table(c, ops) do
      set = &{:set_field, "n", ["block", "table_rows"], {:list, params(&1), params(&2)}, nil}
      unsaved = for {_id, sync_uid, value} <- [@one, @two], do: {nil, sync_uid, value}
      made = [c.inserted, {set.([], unsaved), by(@ann, 2)} | ops.(set, unsaved)]
      saved = List.update_at(c.saved, 1, &put_in(&1.block.table_rows, Enum.map([@one, @two], fn row -> row(row) end)))
      {stored(c.rows, state(c.rows, made), @ann), saved}
    end

    test "is refused while it has a row that was taken out after that", c do
      {values, saved} = with_table(c, fn set, [one, two] -> [{set.([one, two], [one]), by(@ann, 3)}] end)
      assert {[], ["n"]} = Recovery.restore(values, saved, state(saved, []), account: @ann, unasked: true)
      assert {[], ["n"]} = Recovery.restore(values, saved, state(saved, []), account: @ann)

      # All of them
      {values, saved} = with_table(c, fn set, rows -> [{set.(rows, []), by(@ann, 3)}] end)
      assert {[], ["n"]} = Recovery.restore(values, saved, state(saved, []), account: @ann)
    end

    test "has its rows in the order they were given after that", c do
      {values, saved} = with_table(c, fn set, rows -> [{set.(rows, Enum.reverse(rows)), by(@ann, 3)}] end)
      assert {[], ["n"]} = Recovery.restore(values, saved, state(saved, []), account: @ann, unasked: true)
      {state, []} = again(values, saved)
      {:ok, %{"block" => %{"table_rows" => rows}}} = Ops.materialize_root(state, "n")
      assert Enum.map(rows, & &1["id"]) == [2, 1]
    end

    test "has a row where it was put between the others after that", c do
      {values, saved} = with_table(c, fn set, [one, two] = rows -> [{set.(rows, [one, @new, two]), by(@ann, 3)}] end)
      {state, []} = again(values, saved)
      {:ok, %{"block" => %{"table_rows" => rows}}} = Ops.materialize_root(state, "n")
      assert Enum.map(rows, &(&1["id"] || &1["sync_uid"])) == [1, "new", 2]
    end

    # Names that say nothing of a row are inputs of a ref's data
    test "has the id that was given a header after that, and the source a map", c do
      for {module, type, field} <- [{Blocks.HeaderBlock, "header", "id"}, {Blocks.MapBlock, "map", "source"}] do
        slot = %{"uid" => "r", "name" => "it", "data" => %{"type" => type, "data" => %{field => "gmaps"}}}
        inserted = {:insert, "n", 1, %{"block" => %{"uid" => "n", "type" => "module", "refs" => [slot]}}}
        at = ["block", {:at, "refs", {"uid", "r"}, []}, "data", "data", field]
        typed = {:set_field, "n", at, "Later", nil}
        values = stored(c.rows, state(c.rows, [{inserted, by(@ann)}, {typed, by(@ann, 2)}]), @ann)

        data =
          struct(module,
            type: type,
            data: struct(Module.concat(module, Data), %{String.to_existing_atom(field) => "gmaps"})
          )

        saved = c.rows ++ [entry_block("n", 2, refs: [%Ref{id: 7, uid: "r", name: "it", data: data}])]
        {state, []} = again(values, saved)

        assert {:ok, %{"block" => %{"refs" => [%{"data" => %{"data" => %{^field => "Later"}}}]}}} =
                 Ops.materialize_root(state, "n")
      end
    end

    test "goes where it was moved after that", c do
      values = stored(c.rows, state(c.rows, [c.inserted, {{:move, "n", 0}, by(@ann, 2)}]), @ann)
      assert {[], ["n"]} = Recovery.restore(values, c.saved, state(c.saved, []), account: @ann, unasked: true)
      {state, []} = again(values, c.saved)
      assert state.order == ["n", "a"]
      assert {[], []} = Recovery.restore(values, Enum.reverse(c.saved), state(Enum.reverse(c.saved), []), account: @ann)
    end

    test "is not refused for a row a colleague had in it", c do
      {values, saved} =
        with_table(c, fn set, [one, two] = rows -> [{set.(rows, [one, {nil, "bobs", "Bob"}, two]), by(@bob)}] end)

      saved =
        List.update_at(
          saved,
          1,
          &put_in(&1.block.table_rows, Enum.map([@one, {3, "bobs", "Bob"}, @two], fn row -> row(row) end))
        )

      for unasked <- [false, true],
          do: assert({[], []} = Recovery.restore(values, saved, state(saved, []), account: @ann, unasked: unasked))
    end
  end

  describe "the pictures of a gallery" do
    setup do
      objects = for {id, image, text} <- [{3, 20, "Saved"}, {4, 30, nil}], do: object(id, image, text)
      data = %Blocks.GalleryBlock{type: "gallery", data: %Blocks.GalleryBlock.Data{}}
      ref = %Ref{id: 1, uid: "ref", name: "it", data: data, gallery_id: 9}
      gallery = %Gallery{id: 9, config_target: "default", gallery_objects: objects}
      {:ok, rows: [entry_block("a", 1, refs: [%{ref | gallery: gallery}])], gallery: gallery}
    end

    # One that isn't saved has a name from when it was picked
    defp object(id, image, text, uid \\ nil) do
      uid = uid || if(is_nil(id), do: "picked-#{image}")
      %GalleryObject{id: id, uid: uid, image_id: image, config: text && %{"alt" => text}}
    end

    # What an editor's form sends when it shows `now` in the ref where it had `was`
    defp pictures(rows, was, now) do
      [before, after_it] =
        for gallery <- [was, now] do
          %{block: block} = hd(rows)
          ref = %{hd(block.refs) | gallery: gallery, gallery_id: gallery && gallery.id}
          Ecto.Changeset.change(%Page.Blocks{block_id: block.id, block: %{block | refs: [ref]}})
        end

      {:ok, op} = Ops.field_op(before, after_it, "a")
      op
    end

    # A save can have stored a picture and ended before anything could say so
    test "one that has been saved since is there once, and is nothing the block lacks", c do
      [first, second] = c.gallery.gallery_objects
      new = object(nil, 50, "New")
      now = %{c.gallery | gallery_objects: [new, first, second]}
      state = state(c.rows, [{pictures(c.rows, c.gallery, now), by(@ann)}])
      values = stored(c.rows, state, @ann)

      saved = [
        %{
          hd(c.rows).block
          | refs: [%{hd(hd(c.rows).block.refs) | gallery: %{now | gallery_objects: [%{new | id: 7}, first, second]}}]
        }
      ]

      saved = for block <- saved, do: %{hd(c.rows) | block: block}
      assert Recovery.saved(values, c.rows) == []
      assert Recovery.saved(values, saved) == ["a"]
      {again, []} = again(values, saved)
      {:ok, params} = Ops.materialize_root(again, "a")
      refs = params["block"]["refs"] || [%{}]
      assert for(object <- hd(refs)["gallery"]["gallery_objects"] || [], do: to_string(object["id"])) in [[], ~w(7 3 4)]
    end

    defp shown(state) do
      %{"gallery" => %{"gallery_objects" => objects}} = hd(state.diffs["a"]["block"]["refs"])
      for object <- objects, do: {object["id"], to_string(object["image_id"]), object["config"]["alt"]}
    end

    test "one that was added comes back whole", %{rows: rows, gallery: %{gallery_objects: saved} = gallery} do
      op = pictures(rows, gallery, %{gallery | gallery_objects: [object(nil, 40, "Ann's") | saved]})
      {state, []} = rows |> stored(state(rows, [{op, by(@ann)}]), @ann) |> again(rows)
      assert [{nil, "40", "Ann's"}, {3, _, _}, {4, _, _}] = shown(state)
    end

    # The draft has the gallery it began too, without a picture in it
    test "the first one of a gallery comes back when a colleague has taken it out", %{rows: rows} do
      rows = List.update_at(rows, 0, &update_in(&1.block.refs, fn [ref] -> [%{ref | gallery: nil, gallery_id: nil}] end))
      begun = %Gallery{config_target: "default", gallery_objects: [object(nil, 40, "Ann's")]}
      ops = [{pictures(rows, nil, begun), by(@ann)}, {pictures(rows, begun, %{begun | gallery_objects: []}), by(@bob)}]
      {state, []} = rows |> stored(state(rows, ops), @ann) |> again(rows)
      assert [{nil, "40", "Ann's"}] = shown(state)
    end

    test "one that is taken out and picked again is the new one, whole", %{
      rows: rows,
      gallery: %{gallery_objects: saved} = gallery
    } do
      for text <- ["Ann's", "Saved", nil] do
        left = %{gallery | gallery_objects: tl(saved)}
        picked = %{left | gallery_objects: [object(nil, 20, text) | tl(saved)]}
        ops = [{pictures(rows, gallery, left), by(@ann)}, {pictures(rows, left, picked), by(@ann, 2)}]
        {state, []} = rows |> stored(state(rows, ops), @ann) |> again(rows)
        assert [{nil, "20", ^text}, {4, _, _}] = shown(state)
      end
    end

    test "one that is picked a second time comes back whole beside the first", %{rows: rows, gallery: gallery} do
      op = pictures(rows, gallery, %{gallery | gallery_objects: [object(nil, 20, "Ann's") | gallery.gallery_objects]})
      {state, []} = rows |> stored(state(rows, [{op, by(@ann)}]), @ann) |> again(rows)
      assert [{nil, "20", "Ann's"}, {3, _, _}, {4, _, _}] = shown(state)
    end

    test "one that is picked a second time has a place in a ref with the id of the first", %{gallery: gallery} do
      data = %Blocks.GalleryBlock{type: "gallery", data: %Blocks.GalleryBlock.Data{}}

      rows = [
        entry_block("a", 1, refs: [%Ref{id: 3, uid: "ref", name: "it", data: data, gallery_id: 9, gallery: gallery}])
      ]

      op = pictures(rows, gallery, %{gallery | gallery_objects: gallery.gallery_objects ++ [object(nil, 20, "Ann's")]})
      {state, []} = rows |> stored(state(rows, [{op, by(@ann)}]), @ann) |> again(rows)
      assert [{3, _, _}, {4, _, _}, {nil, "20", "Ann's"}] = shown(state)
    end

    test "one that is picked again after the saved one of its image leaves that as it is", %{rows: rows, gallery: gallery} do
      saved = gallery.gallery_objects
      texts = &%{gallery | gallery_objects: saved ++ [object(nil, 20, &1)]}

      ops = [
        {pictures(rows, gallery, texts.(nil)), by(@ann)},
        {pictures(rows, texts.(nil), texts.("Ann's")), by(@ann, 2)}
      ]

      state = state(rows, ops)
      assert [{3, _, saved_text}, {4, _, _}, {nil, "20", "Ann's"}] = shown(state)
      assert saved_text in [nil, "Saved"]
      {back, []} = rows |> stored(state, @ann) |> again(rows)
      assert [{3, _, ^saved_text}, {4, _, _}, {nil, "20", "Ann's"}] = shown(back)
    end

    test "one of a colleague's is waited for, where a saved one has its image", %{rows: rows, gallery: gallery} do
      again = &%{gallery | gallery_objects: gallery.gallery_objects ++ [object(nil, 20, &1)]}
      ops = [{pictures(rows, gallery, again.(nil)), by(@ann)}, {pictures(rows, again.(nil), again.("Bob's")), by(@bob)}]
      state = state(rows, ops)
      values = stored(rows, state, @bob)

      for unasked <- [true, false],
          do: assert({[], ["a"]} = Recovery.restore(values, rows, state(rows, []), account: @bob, unasked: unasked))

      {back, []} = rows |> stored(state, @ann) |> again(rows)
      {made, []} = Recovery.restore(values, rows, back, account: @bob, unasked: true)
      back = apply_all(back, for({_uid, op} <- made, do: {op, by(@bob, 9)}))
      assert [{3, _, saved}, {4, _, _}, {nil, "20", "Bob's"}] = shown(back)
      assert saved in [nil, "Saved"]
    end

    test "one of a colleague's that is saved by now has the text, beside a saved one of its image", %{
      rows: rows,
      gallery: gallery
    } do
      again = &%{gallery | gallery_objects: gallery.gallery_objects ++ [object(nil, 20, &1)]}
      ops = [{pictures(rows, gallery, again.(nil)), by(@ann)}, {pictures(rows, again.(nil), again.("Bob's")), by(@bob)}]
      values = stored(rows, state(rows, ops), @bob)

      saved = %{gallery | gallery_objects: gallery.gallery_objects ++ [object(9, 20, nil, "picked-20")]}
      now = List.update_at(rows, 0, &update_in(&1.block.refs, fn [ref] -> [%{ref | gallery: saved}] end))
      {back, []} = again(values, now, [], account: @bob, unasked: true)
      assert for({id, _image, "Bob's"} <- shown(back), do: id) == [9]
    end

    test "one its author took out stays out where a colleague has an image twice", %{rows: rows, gallery: gallery} do
      [_one, two] = saved = gallery.gallery_objects
      with_pictures = &%{gallery | gallery_objects: &1}
      anns = pictures(rows, gallery, with_pictures.([two, object(nil, 50, nil)]))
      twice = pictures(rows, gallery, with_pictures.(saved ++ [object(nil, 60, nil), object(nil, 60, nil, "again")]))
      values = stored(rows, state(rows, [{anns, by(@ann)}]), @ann)
      {back, []} = again(values, rows, [{twice, by(@bob)}])
      assert Enum.sort(for({id, image, _text} <- shown(back), do: id || image)) == [4, "50", "60", "60"]
    end

    # A block that has moved is written as new rows, whose pictures have the names they had
    test "one that is saved has what was typed in it, in a block that has moved or is written anew", %{
      rows: rows,
      gallery: %{gallery_objects: saved} = gallery
    } do
      [%{block: %{refs: [ref]}}] = rows

      path =
        &[
          "block",
          {:at, "refs", {"uid", ref.uid}, []},
          {:map, "gallery", %{"id" => 9}},
          {:at, "gallery_objects", &1, []},
          "config"
        ]

      set = &{:set_field, "a", path.(&1), %{"alt" => "Ann's"}, nil}
      listed = pictures(rows, gallery, %{gallery | gallery_objects: [object(nil, 40, nil) | saved]})
      written = &[entry_block("a", 1, refs: [%{ref | id: 2, gallery: %{gallery | gallery_objects: &1}}])]
      anew = for object <- saved, do: %{GalleryObject.named(object) | id: object.id + 10}

      for ops <- [[{set.({"uid", "g4"}), by(@ann)}], [{listed, by(@bob)}, {set.({"uid", "g4"}), by(@ann)}]] do
        values = stored(rows, state(rows, ops), @ann)
        assert {state, []} = again(values, rows, [], account: @ann, unasked: true)
        assert [{3, _, "Saved"}, {4, _, "Ann's"}] = shown(state)

        assert {state, []} = again(values, written.(anew))
        assert [{13, _, "Saved"}, {14, _, "Ann's"}] = shown(state)

        # Of two with one image too
        assert {state, []} = again(values, written.([object(15, 30, nil) | anew]))
        assert [{15, _, nil}, {13, _, "Saved"}, {14, _, "Ann's"}] = shown(state)
      end
    end

    test "an added caption leaves the saved ones that have no names" do
      caption = &%Blocks.GalleryObjectOverride{uid: &1, object_id: &2, object_type: :image, title: &3}

      gallery = %Gallery{
        id: 9,
        gallery_objects: for({id, image} <- [{3, 20}, {4, 30}, {5, 40}], do: object(id, image, nil))
      }

      block = fn captions ->
        data = %Blocks.GalleryBlock{type: "gallery", data: %Blocks.GalleryBlock.Data{gallery_object_overrides: captions}}
        block("a", 10, refs: [%Ref{id: 1, uid: "ref", name: "it", gallery_id: 9, gallery: gallery, data: data}])
      end

      change = fn was, now ->
        [was, now] =
          for captions <- [was, now], do: Ecto.Changeset.change(%Page.Blocks{block_id: 10, block: block.(captions)})

        {:ok, op} = Ops.field_op(was, now, "a")
        op
      end

      saved = [caption.(nil, "20", "One"), caption.(nil, "30", "Two")]
      named = [caption.("g3", "20", "One"), caption.("g4", "30", "Two")]
      [anns, bobs] = [caption.("g5", "40", "Ann's"), caption.("image-50", "50", "Bob's")]
      rows = [%{id: 1, block: block.(saved)}]
      ops = [{change.(saved, named ++ [anns]), by(@ann)}, {change.(named ++ [anns], named ++ [anns, bobs]), by(@bob)}]
      state = state(rows, ops)

      titles = fn state ->
        [%{"data" => %{"data" => %{"gallery_object_overrides" => captions}}}] = state.diffs["a"]["block"]["refs"]
        Enum.sort(for(caption <- captions, do: caption["title"]))
      end

      {back, []} = rows |> stored(state, @ann) |> again(rows, [], account: @ann, unasked: true)
      assert titles.(back) == ["Ann's", "One", "Two"]
      {made, []} = Recovery.restore(stored(rows, state, @bob), rows, back, account: @bob)
      assert titles.(apply_all(back, for({_uid, op} <- made, do: {op, by(@bob, 9)}))) == ["Ann's", "Bob's", "One", "Two"]
    end

    test "keep what a colleague typed in one when the gallery comes back after it", %{rows: rows} do
      slot = %{"uid" => "r", "name" => "it", "gallery" => nil}
      insert = {{:insert, "n", 1, %{"block" => %{"uid" => "n", "refs" => [slot]}}}, by(@bob)}
      gallery = %{"id" => nil, "config_target" => "default", "gallery_objects" => []}
      at = ["block", {:at, "refs", {"uid", "r"}, []}, {:map, "gallery", gallery}]
      picture = %{"uid" => "picked", "image_id" => 10}
      picked = {{:set_field, "n", at ++ ["gallery_objects"], {:list, [], [picture]}, nil}, by(@ann)}
      config = [{:at, "gallery_objects", {"uid", "picked"}, [picture]}, {:map, "config", %{}}, "alt"]
      typed = {{:set_field, "n", at ++ config, "Bob's", nil}, by(@bob, 2)}
      state = state(rows, [insert, picked, typed])

      # Hers is on offer when his block is back, and she asks for it
      back =
        for {who, unasked} <- [{@bob, true}, {@ann, true}, {@ann, false}], reduce: state(rows, []) do
          now ->
            {made, left} = Recovery.restore(stored(rows, state, who), rows, now, account: who, unasked: unasked)
            if not unasked, do: assert(left == [])
            apply_all(now, for({_uid, op} <- made, do: {op, by(who, 9)}))
        end

      assert [%{"gallery" => %{"gallery_objects" => [%{"image_id" => 10, "config" => %{"alt" => "Bob's"}}]}}] =
               back.diffs["n"]["block"]["refs"]
    end

    # As a site's own code can put them in
    test "that have no names are one value with what they hold", %{rows: rows} do
      # In Ann's new block, where hers comes back without the pictures
      twice =
        for text <- [nil, nil, "Saved"], do: %{"image_id" => if(text, do: 30, else: 20), "config" => %{"alt" => text}}

      gallery = %{"config_target" => "default", "gallery_objects" => twice}
      ref = %{"uid" => "r", "name" => "it", "data" => %{"type" => "gallery", "data" => %{}}, "gallery" => gallery}
      insert = {:insert, "n", 1, %{"block" => %{"uid" => "n", "type" => "module", "refs" => [ref]}}}
      path = ["block", {:at, "refs", {"uid", "r"}, []}, {:map, "gallery", gallery}, "gallery_objects"]
      set = &{:set_field, "n", path, List.replace_at(twice, 2, %{"image_id" => 30, "config" => %{"alt" => &1}}), nil}
      state = state(rows, [{insert, by(@ann)}, {set.("Bob"), by(@bob)}, {set.("Bob's"), by(@bob, 2)}])
      {anns, []} = rows |> stored(state, @ann) |> again(rows)

      {made, []} = rows |> stored(state, @bob) |> Recovery.restore(rows, anns, account: @bob)
      {:ok, both} = Enum.reduce(made, {:ok, anns}, fn {_uid, op}, {:ok, now} -> Ops.apply_op(now, op, by(@bob, 3)) end)
      %{"gallery" => %{"gallery_objects" => objects}} = hd(both.diffs["n"]["block"]["refs"])
      assert Enum.map(objects, & &1["config"]["alt"]) == [nil, nil, "Bob's"]
    end

    test "one that was added to a colleague's new gallery goes where it was put", %{rows: rows} do
      gallery =
        &%{
          "gallery_objects" =>
            for(id <- &1, do: %{"uid" => "p#{id}", "image_id" => id, "config" => %{"alt" => "Picture #{id}"}})
        }

      ref = %{
        "uid" => "r",
        "name" => "it",
        "data" => %{"type" => "gallery", "data" => %{}},
        "gallery" => gallery.([20, 30])
      }

      insert = {{:insert, "n", 1, %{"block" => %{"uid" => "n", "type" => "module", "refs" => [ref]}}}, by(@bob)}
      path = ["block", {:at, "refs", {"uid", "r"}, []}, {:map, "gallery", ref["gallery"]}, "gallery_objects"]

      for now <- [[20, 40, 30], [40, 20, 30], [20, 30, 40]] do
        list = {:list, ref["gallery"]["gallery_objects"], gallery.(now)["gallery_objects"]}
        state = state(rows, [insert, {{:set_field, "n", path, list, nil}, by(@ann)}])
        values = stored(rows, state, @ann)
        refute inspect(values) =~ "Picture 20"
        {back, []} = again(values, rows, [insert])
        %{"gallery" => %{"gallery_objects" => objects}} = hd(back.diffs["n"]["block"]["refs"])
        assert Enum.map(objects, & &1["image_id"]) == now
        assert Enum.map(objects, & &1["config"]["alt"]) == Enum.map(now, &"Picture #{&1}")
      end
    end

    test "one that somebody takes out, picks again and takes out is still its author's", %{rows: rows, gallery: gallery} do
      saved = gallery.gallery_objects

      [anns, bobs] =
        for {text, uid} <- [{"Ann's", "anns"}, {nil, "bobs"}],
            do: %{gallery | gallery_objects: saved ++ [object(nil, 40, text, uid)]}

      ops =
        [{pictures(rows, gallery, anns), by(@ann)}, {pictures(rows, anns, gallery), by(@bob)}] ++
          [{pictures(rows, gallery, bobs), by(@bob, 2)}, {pictures(rows, bobs, gallery), by(@bob, 3)}]

      for n <- 2..4, state = state(rows, Enum.take(ops, n)) do
        {back, []} = rows |> stored(state, @ann) |> again(rows)
        assert {nil, "40", "Ann's"} in shown(back)
        refute inspect(stored(rows, state, @bob)) =~ "Ann's"
      end
    end

    test "in a gallery that is made new are the ones it has", %{rows: rows, gallery: gallery} do
      new = %Gallery{config_target: "default", gallery_objects: [object(nil, 20, "Ann's")]}
      ops = [{pictures(rows, gallery, nil), by(@ann)}, {pictures(rows, nil, new), by(@ann, 2)}]
      {state, []} = rows |> stored(state(rows, ops), @ann) |> again(rows)
      assert [{nil, "20", "Ann's"}] = shown(state)
    end
  end

  describe "rows somebody has taken out of a block" do
    setup do
      text = &%Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: &1}}

      refs =
        for {name, id} <- [{"body", 1}, {"aside", 2}], do: %Ref{id: id, uid: "ref-#{name}", name: name, data: text.(name)}

      table = for {id, uid, value} <- [@one, @two], do: row({id, uid, value})
      {:ok, rows: [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old"}]), refs: refs, table_rows: table)]}
    end

    @cell [{:at, "vars", {"key", "name"}, []}, "value"]

    # What Ann typed in a row of each list, and the list without the row
    defp typed_and_taken(rows) do
      block = Ops.block_params(hd(rows).block)

      text = [
        "block",
        {:at, "refs", {"uid", "ref-aside"}, []},
        {:map, "data", %{"type" => "text", "data" => %{}}},
        "data",
        "text"
      ]

      for {list, path} <- [
            {"vars", ["block", {:at, "vars", {"key", "lead"}, []}, "value"]},
            {"refs", text},
            {"table_rows", ["block", {:at, "table_rows", {"sync_uid", "r2"}, []} | @cell]}
          ] do
        now = block[list]
        {{:set_field, "a", path, "Ann", nil}, {:set_field, "a", ["block", list], {:list, now, [hd(now)]}, nil}, list}
      end
    end

    test "leave their author what they typed in one", %{rows: rows} do
      for {{:set_field, "a", path, _, nil} = typed, taken, list} <- typed_and_taken(rows) do
        before = state(rows, [{typed, by(@ann)}])
        state = apply_all(before, [{taken, by(@bob)}])
        assert %{"a" => %{"fields" => [%{"value" => "Ann"}]}} = values = stored(rows, state, @ann)
        was = put_in(stored(rows, before, @ann), ["a", "fields", Access.all(), "taken"], true)
        assert values == was
        refute inspect(stored(rows, state, @bob)) =~ "Ann"

        # Bob leaves without saving, and she has it back
        assert {again, []} = again(values, rows)
        assert Ops.fetch_part(again.diffs["a"], Authors.address(path)) == {:ok, "Ann"}
        assert length(again.diffs["a"]["block"][list]) == 2
        # Bob saves: it has no place any more, and is hers to look at
        gone =
          List.update_at(
            rows,
            0,
            &update_in(&1.block, fn b -> Map.update!(b, String.to_atom(list), fn l -> [hd(l)] end) end)
          )

        assert {_, ["a"]} = again(values, gone)
      end
    end

    test "leave their author what they typed in one when the entry is written without it elsewhere", %{rows: rows} do
      for {typed, _taken, list} <- typed_and_taken(rows) do
        before = state(rows, [{typed, by(@ann)}])

        written =
          List.update_at(
            rows,
            0,
            &update_in(&1.block, fn b -> Map.update!(b, String.to_atom(list), fn l -> [hd(l)] end) end)
          )

        {state, []} = Ops.carry(before, Ops.from_entry_blocks(rows), Ops.from_entry_blocks(written))
        assert %{"a" => %{"fields" => [%{"value" => "Ann", "taken" => true}]}} = stored(written, state, @ann)
        {state, []} = Ops.carry(before, Ops.from_entry_blocks(rows), Ops.from_entry_blocks(rows))
        assert state.row_bins == %{}
      end
    end

    test "leave their author what they typed when one of the name is added and taken out again", %{rows: rows} do
      {typed, taken, "vars"} = hd(typed_and_taken(rows))
      {:set_field, "a", path, {:list, before, left}, nil} = taken
      # Fetched from the module by its key, without what was typed
      fetched = {:set_field, "a", path, {:list, left, left ++ [%{"key" => "lead", "value" => "Default"}]}, nil}
      state = apply_all(Ops.from_entry_blocks(rows), [{typed, by(@ann)}, {taken, by(@bob)}, {fetched, by(@bob, 2)}])
      assert [%{"value" => "Ann"}] = stored(rows, state, @ann)["a"]["fields"]
      state = apply_all(state, [{put_elem(taken, 3, {:list, before, left}), by(@bob, 3)}])
      assert [%{"value" => "Ann"}] = stored(rows, state, @ann)["a"]["fields"]
    end

    test "leave a row's author nothing of what others typed in it", %{rows: rows} do
      saved = Ops.block_params(hd(rows).block)["vars"]
      list = &{:set_field, "a", ["block", "vars"], {:list, &1, &2}, nil}
      new = saved ++ [%{"key" => "new", "type" => "string", "value" => "Ann's"}]
      bobs = {set_var("a", "new", "Bob's"), by(@bob)}
      state = state(rows, [{list.(saved, new), by(@ann)}, bobs])
      refute inspect(stored(rows, state, @ann)) =~ "Bob's"

      for remover <- [@bob, {3, "default"}] do
        state = apply_all(state, [{list.(new, saved), by(remover, 2)}])
        assert %{"a" => %{"fields" => [%{"value" => %{"key" => "new"}}]}} = stored(rows, state, @ann)
        refute inspect(stored(rows, state, @ann)) =~ "Bob's"
      end
    end

    test "leave their author what they had in one, and what they typed in the next one of the name", %{rows: rows} do
      saved = Ops.block_params(hd(rows).block)["vars"]
      list = &{:set_field, "a", ["block", "vars"], {:list, &1, &2}, nil}
      [anns, bobs] = for text <- ["Ann's", "Bob's"], do: saved ++ [%{"key" => "new", "type" => "string", "value" => text}]
      ops = [{list.(saved, anns), by(@ann)}, {list.(anns, saved), by(@bob)}, {list.(saved, bobs), by(@bob, 2)}]
      typed = {:set_field, "a", ["block", {:at, "vars", {"key", "new"}, []}, "label"], "Later", nil}
      state = state(rows, ops ++ [{typed, by(@ann, 2)}, {list.(bobs, saved), by(@bob, 3)}])
      assert %{"a" => %{"fields" => fields}} = stored(rows, state, @ann)
      assert ["Later", %{"value" => "Ann's"}] = fields |> Enum.map(& &1["value"]) |> Enum.sort_by(&is_map/1)

      # She lets go of all of it when she takes one of the name out herself
      state = apply_all(state, [{list.(saved, bobs), by(@bob, 4)}, {list.(bobs, saved), by(@ann, 3)}])
      refute inspect(stored(rows, state, @ann)) =~ ~r/Later|Ann's/
    end

    test "leave a ref's author their text, which goes in the one the block has by its name", c do
      ref = &%{"uid" => &1, "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => &2}}}
      new = %{"uid" => "n", "type" => "module", "module_id" => 5, "refs" => [ref.("r1", "Default")]}
      text = ["block", {:at, "refs", {"uid", "r1"}, []}, "data", "data", "text"]
      reset = {:list, [ref.("r1", "Ann's")], [ref.("r2", "Default")]}

      state =
        state(c.rows, [
          {{:insert, "n", 1, %{"block" => new}}, by(@ann)},
          {{:set_field, "n", text, "Ann's", nil}, by(@ann, 2)},
          {{:set_field, "n", ["block", "refs"], reset, nil}, by(@bob)}
        ])

      data = %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: "Default"}}
      saved = c.rows ++ [entry_block("n", 2, refs: [%Ref{id: 7, uid: "r2", name: "body", data: data}])]
      values = stored(c.rows, state, @ann)
      assert {[], ["n"]} = Recovery.restore(values, saved, state(saved, []), account: @ann, unasked: true)

      # Where the block is as Bob saved it, and where it is made again
      for rows <- [saved, c.rows], {back, []} = again(values, rows) do
        {:ok, %{"block" => %{"refs" => refs}}} = Ops.materialize_root(back, "n")
        assert [%{"data" => %{"data" => %{"text" => "Ann's"}}}] = refs
      end
    end

    test "never make a second ref of one name", c do
      ref = &%{"uid" => &1, "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => &2}}}

      stored_ref =
        &%Ref{
          id: &1,
          uid: &2,
          name: "body",
          data: %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: &3}}
        }

      set = &{:set_field, &1, ["block", "refs"], {:list, &2, &3}, nil}

      names = fn state, uid ->
        state
        |> Ops.materialize_root(uid)
        |> elem(1)
        |> get_in(["block", "refs"])
        |> Enum.map(&{&1["uid"], &1["data"]["data"]["text"]})
      end

      # Both reset the refs of a saved block, and Bob's are saved
      rows = c.rows ++ [entry_block("b", 3, refs: [stored_ref.(8, "old", "Old")])]
      saved = c.rows ++ [entry_block("b", 3, refs: [stored_ref.(9, "bobs", "Bob's")])]
      old = Ops.block_params(List.last(rows).block)["refs"]
      reset = {set.("b", old, [ref.("anns", "Default")]), by(@ann)}
      text = ["block", {:at, "refs", {"uid", "anns"}, []}, "data", "data", "text"]
      values = stored(rows, state(rows, [reset, {{:set_field, "b", text, "Ann's", nil}, by(@ann, 2)}]), @ann)
      {back, []} = again(values, saved)
      assert [{_, "Ann's"}] = names.(back, "b")
      # Hers take the place of the one she reset
      {back, []} = again(values, rows)
      assert names.(back, "b") == [{"anns", "Ann's"}]
      # Without a word of hers in it there is nothing to put in his
      {back, []} = rows |> stored(state(rows, [reset]), @ann) |> again(saved)
      assert [{_, nil}] = names.(back, "b")

      # A new block that was saved before she reset it
      new = %{"uid" => "n", "type" => "module", "module_id" => 5, "refs" => [ref.("r1", "Default")]}
      inserted = {{:insert, "n", 2, %{"block" => new}}, by(@ann)}
      reset = {set.("n", new["refs"], [ref.("r2", "Ann's")]), by(@ann, 2)}
      saved = rows ++ [entry_block("n", 4, refs: [stored_ref.(10, "r1", "Default")])]
      {back, []} = rows |> stored(state(rows, [inserted, reset]), @ann) |> again(saved)
      assert [{_, "Ann's"}] = names.(back, "n")

      # A gallery of its own is no part of another: the ref is for her to look at
      picture = Map.put(ref.("r2", "Ann's"), "gallery", %{"gallery_objects" => [%{"image_id" => 1}]})
      reset = {set.("n", new["refs"], [picture]), by(@ann, 2)}
      assert {back, ["n"]} = rows |> stored(state(rows, [inserted, reset]), @ann) |> again(saved)
      assert [_] = List.wrap(back.diffs["n"]["block"]["refs"] || [:saved])
    end

    # As the ones of a revision that was open as a working copy
    test "go in the saved ones they have the names of", c do
      data = %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: "Since"}}
      rows = c.rows ++ [entry_block("b", 3, refs: [%Ref{id: 8, uid: "body-1", name: "body", data: data}])]

      ref = %{
        "id" => nil,
        "uid" => "body-1",
        "name" => "body",
        "data" => %{"type" => "text", "data" => %{"text" => "Before"}}
      }

      fields = [
        %{"at" => [["refs", "uid", "body-1"]], "value" => ref, "base" => nil, "typed" => []},
        %{
          "at" => ["refs"],
          "value" => [Map.take(ref, ~w(id uid))],
          "was" => [%{"id" => 8, "uid" => "body-1"}],
          "base" => nil
        }
      ]

      {back, []} = again(%{"b" => %{"fields" => fields}}, rows)
      assert [%{"id" => 8, "data" => %{"data" => %{"text" => "Before"}}}] = back.diffs["b"]["block"]["refs"]
    end

    test "leave their author what they typed last in the refs of one name", c do
      ref = &%{"uid" => &1, "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => &2}}}

      insert =
        {{:insert, "n", 1, %{"block" => %{"uid" => "n", "type" => "module", "refs" => [ref.("r1", "")]}}}, by(@ann)}

      typed =
        &{{:set_field, "n", ["block", {:at, "refs", {"uid", &1}, []}, "data", "data", "text"], &2, nil}, by(@ann, &3)}

      reset = &{{:set_field, "n", ["block", "refs"], {:list, [ref.(&1, "")], [ref.(&2, "Default")]}, nil}, by(@bob, &3)}
      ops = [insert, typed.("r1", "First", 2), reset.("r1", "r2", 1), typed.("r2", "Second", 3), reset.("r2", "r3", 2)]

      for {n, text} <- [{2, "First"}, {3, "First"}, {4, "Second"}, {5, "Second"}] do
        values = stored(c.rows, state(c.rows, Enum.take(ops, n)), @ann)
        assert {back, []} = again(values, c.rows)
        assert [%{"name" => "body", "data" => %{"data" => %{"text" => ^text}}}] = back.diffs["n"]["block"]["refs"]
      end

      # In a saved block, both refs she typed in were Bob's
      data = %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: "Old"}}
      rows = c.rows ++ [entry_block("n", 2, refs: [%Ref{id: 7, uid: "r0", name: "body", data: data}])]
      old = Ops.block_params(List.last(rows).block)["refs"]
      first = {{:set_field, "n", ["block", "refs"], {:list, old, [ref.("r1", "")]}, nil}, by(@bob)}
      again = reset.("r1", "r2", 2)
      ops = [first, typed.("r1", "First", 2), again, typed.("r2", "Second", 3), reset.("r2", "r3", 3)]

      for {n, text} <- [{3, "First"}, {5, "Second"}] do
        values = stored(rows, state(rows, Enum.take(ops, n)), @ann)
        refute inspect(values) =~ if(n == 5, do: "First", else: "Second")
        assert {back, []} = again(values, rows)
        assert {:ok, ^text} = Ops.fetch_part(back.diffs["n"]["block"], [{"refs", {"uid", "r0"}}, "data", "data", "text"])
        # And where there is no such ref by now, it is for her to look at
        gone = c.rows ++ [entry_block("n", 2)]
        assert {_, ["n"]} = again(values, gone)
      end
    end

    test "leave their author what they typed in a ref whose type is another by now", c do
      ref = &%{"uid" => &1, "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => &2}}}
      saved = &%Ref{id: &1, uid: &2, name: "body", data: &3}
      text = %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: "Old"}}
      header = %Blocks.HeaderBlock{type: "header", data: %Blocks.HeaderBlock.Data{text: "Default"}}
      rows = c.rows ++ [entry_block("b", 3, refs: [saved.(8, "old", text)])]

      # Ann resets the refs, and Bob does once the module's is a header, and saves
      now = c.rows ++ [entry_block("b", 3, refs: [saved.(9, "bobs", header)])]
      old = Ops.block_params(List.last(rows).block)["refs"]
      reset = {{:set_field, "b", ["block", "refs"], {:list, old, [ref.("anns", "Default")]}, nil}, by(@ann)}
      path = ["block", {:at, "refs", {"uid", "anns"}, []}, "data", "data", "text"]
      typed = {{:set_field, "b", path, "Ann's", nil}, by(@ann, 2)}

      assert {back, ["b"]} = rows |> stored(state(rows, [reset, typed]), @ann) |> again(now)
      refute inspect(back.diffs) =~ "Ann's"
      # Without a word of hers in it there is nothing to leave
      assert {_, []} = rows |> stored(state(rows, [reset]), @ann) |> again(now)
    end

    test "come back without media that is gone since, in a new block too" do
      picture = %{"at" => [["refs", "uid", "r"], "image_id"], "value" => 40, "base" => nil, "taken" => true}
      new = %{"uid" => "n", "refs" => []}

      filter = fn nil, params ->
        if(params["refs"] in [nil, []], do: {params, []}, else: {%{params | "refs" => []}, [:gone]})
      end

      for value <- [%{"inserted" => new, "fields" => [picture]}, %{"fields" => [picture]}] do
        assert {%{"n" => %{"fields" => []} = left}, [{"n", :gone}]} =
                 Recovery.without_missing_media(%{"n" => value}, [], filter)

        assert left["inserted"] == value["inserted"]
      end
    end

    test "are gone from their author's work when they took them out themselves", %{rows: rows} do
      for {typed, taken, _list} <- typed_and_taken(rows) do
        state = state(rows, [{typed, by(@ann)}, {taken, by(@ann, 2)}])
        refute inspect(stored(rows, state, @ann)) =~ ~s("Ann")
      end
    end

    test "are their author's again when they are back as they were, and nobody's once that is saved", %{rows: rows} do
      for {typed, {:set_field, "a", path, {:list, _, left}, nil} = taken, list} <- typed_and_taken(rows) do
        before = state(rows, [{typed, by(@ann)}])
        with_text = before.diffs["a"]["block"][list]
        state = apply_all(before, [{taken, by(@bob)}])
        # A table never takes a row back that somebody has removed
        back = {:set_field, "a", path, {:list, left, with_text}, nil}
        state = apply_all(state, [{back, by(@bob, 2)}, {back, by(@bob, 3)}])
        assert %{"a" => %{"fields" => fields}} = stored(rows, state, @ann)
        assert [%{"value" => "Ann"}] = Enum.filter(fields, &(&1["value"] == "Ann"))
        assert state.row_bins == if(list == "table_rows", do: state.row_bins, else: %{})
      end
    end

    test "leave a new row and a new block of a colleague's whole", %{rows: rows} do
      new = %{"key" => "new", "type" => "string", "value" => "Ann's"}
      saved = Ops.block_params(hd(rows).block)["vars"]
      list = &{:set_field, &1, ["block", "vars"], {:list, &2, &3}, nil}
      state = state(rows, [{list.("a", saved, saved ++ [new]), by(@ann)}, {list.("a", saved ++ [new], saved), by(@bob)}])
      assert {state, []} = rows |> stored(state, @ann) |> again(rows)
      assert "Ann's" in Enum.map(state.diffs["a"]["block"]["vars"], & &1["value"])

      vars = [%{"key" => "one", "value" => "1"}, %{"key" => "two", "value" => "2"}]
      insert = {:insert, "n", 1, %{"block" => %{"uid" => "n", "type" => "module", "vars" => vars}}}
      state = state(rows, [{insert, by(@ann)}, {list.("n", vars, tl(vars)), by(@bob)}])
      assert {state, []} = rows |> stored(state, @ann) |> again(rows)
      assert Enum.sort(Enum.map(state.diffs["n"]["block"]["vars"], & &1["value"])) == ["1", "2"]

      # Unasked it comes back without the row, which is all that is left for her to ask for
      values = stored(rows, state, @ann)
      {ops, left} = Recovery.restore_parts(values, rows, state(rows, []), account: @ann, unasked: true)
      state = Enum.reduce(ops, state(rows, []), fn {_uid, op}, now -> elem(Ops.apply_op(now, op, by(@ann, 9)), 1) end)
      state = apply_all(state, [{set_var("n", "two", "2, on"), by(@ann, 10)}])
      {ops, []} = Recovery.restore(left, rows, state, account: @ann)
      state = Enum.reduce(ops, state, fn {_uid, op}, now -> elem(Ops.apply_op(now, op, by(@ann, 11)), 1) end)
      assert Enum.sort(Enum.map(state.diffs["n"]["block"]["vars"], & &1["value"])) == ["1", "2, on"]
    end
  end

  describe "blocks somebody has taken out" do
    test "go on holding what others had done in them, and not what the one who took them out had" do
      rows = [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old lead"}])), entry_block("b", 2)]
      typed = [{set_var("a", "title", "Ann"), by(@ann)}, {set_var("a", "lead", "Bob"), by(@bob)}]
      before = state(rows, typed)
      state = apply_all(before, [{{:delete, "a"}, by(@bob, 2)}])

      assert stored(rows, state, @ann) == stored(rows, before, @ann)
      assert %{"a" => %{"removed" => true}} = stored(rows, state, @bob)
      assert stored(rows, state, @bob)["a"]["fields"] == nil

      # The block is saved without it: its author looks at what they had
      assert {_, ["a"]} = rows |> stored(state, @ann) |> again(tl(rows))
      {state, []} = rows |> stored(state, @ann) |> again(rows)
      assert named(state, "a", 1) == "Ann"
    end

    test "go on holding a new block of a colleague's, in its place, also when what it is in goes after it" do
      rows = [entry_block("a", 1), entry_block("b", 2)]
      new = %{"uid" => "n", "type" => "module", "vars" => [%{"key" => "title", "value" => "Ann"}]}
      before = state(rows, [{{:insert_child, "a", "n", 0, new}, by(@ann)}])

      for removals <- [["a"], ["n"], ["n", "a"]] do
        state = apply_all(before, for({uid, n} <- Enum.with_index(removals, 1), do: {{:delete, uid}, by(@bob, n)}))
        assert %{"n" => %{"inserted" => %{"uid" => "n"}, "parent" => "a"}} = stored(rows, state, @ann)
        {state, []} = rows |> stored(state, @ann) |> again(rows)
        assert state.child_order["a"] == ["n"]
      end

      state = apply_all(before, [{{:delete, "n"}, by(@ann, 2)}])
      assert stored(rows, state, @ann) == %{}
    end

    test "are for their author to look at when they are in one that the author took out after that" do
      rows = [entry_block("p", 1, type: :container, children: [block("k", 30, [])]), entry_block("q", 2)]
      typed = {{:set_field, "k", ["description"], "Ann", nil}, by(@ann)}
      new = {{:insert_child, "p", "n", 0, %{"uid" => "n", "type" => "module"}}, by(@ann)}

      for {work, uid} <- [{typed, "k"}, {new, "n"}] do
        state = state(rows, [work, {{:delete, uid}, by(@bob)}, {{:delete, "p"}, by(@ann, 2)}])
        assert {%{order: ["q"]}, [^uid]} = rows |> stored(state, @ann) |> again(rows)
      end
    end
  end

  @tag :capture_log
  test "an edit that lacks some of the work is not given: the one that is stored stays" do
    rows = [entry_block("a", 1, table_rows: [row(@one)])]
    state = state(rows, [{list([@one], [@one, @new]), by(@ann)}])
    assert %{"a" => %{"fields" => [_row, _list]}} = stored(rows, state, @ann)

    broken = fn rows -> List.update_at(rows, 1, &%{&1 | "vars" => [%{"key" => "name"} | "private text"]}) end
    state = %{state | diffs: update_in(state.diffs, ["a", "block", "table_rows"], broken)}
    assert_raise RuntimeError, "some of the work in a block could not be copied", fn -> stored(rows, state, @ann) end
  end

  test "the work changes its mark only when it, its place or what is saved has changed" do
    rows = [entry_block("a", 1, vars: vars([{"title", "Old"}, {"lead", "Old"}]))]

    mark = fn rows, state ->
      Recovery.work(:blocks, state, Ops.from_entry_blocks(rows), Recovery.saved_parts(rows, state.authors))[@ann][
        ["blocks", "blocks", "a"]
      ].mark
    end

    ops = [{set_var("a", "title", "A"), by(@ann)}]
    state = state(rows, ops)
    assert mark.(rows, state) == mark.(rows, state(rows, ops ++ [{set_var("a", "lead", "Bob"), by(@bob)}]))
    assert mark.(rows, state) != mark.(rows, state(rows, ops ++ [{set_var("a", "title", "AB"), by(@ann, 2)}]))
    assert mark.(rows, state) != mark.([entry_block("a", 1, vars: vars([{"title", "Saved"}, {"lead", "Old"}]))], state)
  end
end

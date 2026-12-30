defmodule BrandoAdmin.Components.Form.BlockField.OwnWorkTest do
  # What of the unsaved work in a block field is one account's. Whatever comes out
  # of `OwnWork.of/3` is shown to that account alone, so nothing that somebody
  # else wrote may be in it.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentity
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Pages.Page
  alias Brando.Villain.Blocks.GalleryBlock
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias Brando.Villain.Blocks.MediaBlock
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
  defp left(ops, rows \\ rows()),
    do: ops |> state(rows) |> Settlement.after_copy([], Ops.from_entry_blocks(rows), rows)

  defp state(ops, rows) do
    for {{who, op}, n} <- Enum.with_index(ops), reduce: Ops.from_entry_blocks(rows) do
      state ->
        by = if match?({:both, _}, who), do: {:merged, by(elem(who, 1), n)}, else: by(who, n)
        {:ok, state} = Ops.apply_op(state, op, by)
        state
    end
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

  defp drag(uid, parent), do: {:move_to_parent, uid, parent, :end, Ops.saved_names(BlockIdentity.index(rows())[uid])}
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
      ops = [{:ann, insert("n")}, {:bob, drag("x", "n")}, {:ann, set("x", ["anchor"], "SECRET")}]
      x = block("x", 11, description: "saved")
      saved = [%{id: 1, block: block("a", 1, children: [x])}]
      # the save took it along when it left out the new block
      stored = [%{id: 1, block: block("a", 1)}]
      save = %{before: saved, changesets: [], returned: stored}
      left = ops |> state(saved) |> Settlement.after_save(save, stored)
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

  # The block `m`, with a slot for media and a gallery whose picture has a text
  describe "in a ref's data" do
    @data ["block", {:at, "refs", {"id", 8}, [%{"id" => 8}, %{"id" => 9}]}, {:map, "data", %{}}]
    @overrides ["block", {:at, "refs", {"id", 9}, [%{"id" => 8}, %{"id" => 9}]}, {:map, "data", %{}}, "data"] ++
                 ["gallery_object_overrides"]

    defp media_rows do
      text = &%GalleryObjectOverride{uid: &1, object_id: &2, object_type: :image, title: "saved"}
      data = %GalleryBlock.Data{gallery_object_overrides: [text.("one", "1")]}

      refs = [
        %Ref{id: 8, uid: "slot", name: "slot", data: %MediaBlock{type: "media", data: %MediaBlock.Data{}}},
        %Ref{id: 9, uid: "album", name: "album", data: %GalleryBlock{type: "gallery", data: data}}
      ]

      [%{id: 4, block: block("m", 4, refs: refs)}]
    end

    defp refs(ops, who) do
      own = Settlement.state(media_rows(), OwnWork.of(left(ops, media_rows()), media_rows(), who))
      for ref <- root(own, "m")["refs"] || [], into: %{}, do: {ref["id"], ref["data"]}
    end

    test "a list of plain values is one value" do
      types = set("m", @data ++ ["data", "allowed_types"], [:image, :video])
      formats = set("m", @data ++ ["data", "formats"], [:jpg])

      assert %{8 => %{"data" => %{"allowed_types" => [:image, :video]} = data}} =
               refs([{:ann, types}, {:bob, formats}], :ann)

      refute is_map_key(data, "formats")
    end

    test "what one writes is of the kind the other picked" do
      ops = [{:bob, set("m", @data ++ ["type"], "picture")}, {:ann, set("m", @data ++ ["data", "alt"], "ann")}]

      for ops <- [ops, Enum.reverse(ops)] do
        assert %{8 => %{"type" => "picture", "data" => %{"alt" => "ann"}}} = refs(ops, :ann)
        assert %{8 => %{"type" => "picture", "data" => data}} = refs(ops, :bob)
        refute is_map_key(data, "alt")
      end
    end

    test "of a new block, too" do
      media = %{"uid" => "n-ref", "name" => "slot", "data" => %{"type" => "media", "data" => %{}}}
      data = ["block", {:at, "refs", {"uid", "n-ref"}, []}, {:map, "data", %{}}]
      insert = {:insert, "n", :end, %{"block" => new_block("n", %{"refs" => [media]})}}

      ops = [
        {:ann, insert},
        {:bob, set("n", data ++ ["type"], "picture")},
        {:bob, set("n", data ++ ["data", "alt"], "bob")}
      ]

      assert [%{"name" => "slot", "data" => anns}] = root(own(ops, :ann), "n")["refs"]
      assert anns == %{"type" => "picture", "data" => %{}}
      assert [%{"name" => "slot", "data" => bobs}] = root(own(ops, :bob), "n")["refs"]
      assert bobs == %{"type" => "picture", "data" => %{"alt" => "bob"}}
      # what somebody wrote beside it, in the ref itself
      described = {:cat, set("n", ["block", {:at, "refs", {"uid", "n-ref"}, []}, "description"], "cat")}
      assert [%{"description" => "cat", "data" => ^anns}] = root(own(ops ++ [described], :cat), "n")["refs"]
    end

    test "a text for a colleague's new picture says which one it is for" do
      added = %{"uid" => "two", "object_id" => "2", "object_type" => :image, "placement" => 1, "title" => "bob"}
      was = [%{"uid" => "one", "object_id" => "1"}]

      title =
        @overrides |> List.replace_at(-1, {:at, "gallery_object_overrides", {"uid", "two"}, []}) |> Kernel.++(["alt"])

      ops = [{:bob, set("m", @overrides, {:list, was, was ++ [added]})}, {:ann, set("m", title, "ann")}]
      assert %{9 => %{"data" => %{"gallery_object_overrides" => [_saved, anns]}}} = refs(ops, :ann)
      assert anns == added |> Map.delete("title") |> Map.put("alt", "ann")
      assert %{9 => %{"data" => %{"gallery_object_overrides" => [_saved, ^added]}}} = refs(ops, :bob)
    end

    test "a row nobody has changed since a list was set whole is theirs who set it" do
      rows = [%{"uid" => "one", "object_id" => "1"}, %{"uid" => "two", "object_id" => "2", "title" => "ann"}]

      copied = refs([{:ann, set("m", @overrides, rows)}], :ann)
      assert %{9 => %{"data" => %{"gallery_object_overrides" => [_saved, %{"title" => "ann"}]}}} = copied

      # of a gallery picked whole, the pictures in it are, whoever adds one
      gallery = ["block", {:at, "refs", {"id", 9}, [%{"id" => 8}, %{"id" => 9}]}, "gallery"]
      picked = %{"gallery_objects" => [%{"image_id" => 1}]}
      two = [%{"image_id" => 1}, %{"image_id" => 2}]

      ops = [
        {:ann, set("m", gallery, picked)},
        {:bob, set("m", gallery ++ ["gallery_objects"], {:list, picked["gallery_objects"], two})}
      ]

      images = fn who ->
        own = Settlement.state(media_rows(), OwnWork.of(left(ops, media_rows()), media_rows(), who))

        for %{"id" => 9} = ref <- root(own, "m")["refs"],
            object <- ref["gallery"]["gallery_objects"],
            do: object["image_id"]
      end

      assert {images.(:ann), images.(:bob)} == {[1], [2]}
    end

    # Pictures there are two of have no names, so the one who takes one out sets
    # the list. The rest have names then.
    test "a list somebody set whole in a colleague's new block is theirs with its rows" do
      pictures = &for(image <- &1, do: %{"image_id" => image})
      gallery = %{"config_target" => "default", "gallery_objects" => pictures.([1, 1, 2])}
      ref = %{"uid" => "n-ref", "name" => "album", "gallery" => gallery, "data" => %{"type" => "gallery", "data" => %{}}}
      path = ["block", {:at, "refs", {"uid", "n-ref"}, []}, {:map, "gallery", %{}}, "gallery_objects"]
      insert = {:insert, "n", :end, %{"block" => new_block("n", %{"refs" => [ref]})}}
      ops = [{:ann, insert}, {:bob, set("n", path, pictures.([1, 2]))}]

      [anns, bobs] = for who <- [:ann, :bob], [ref] = root(own(ops, who), "n")["refs"], do: ref["gallery"]
      assert anns == %{"config_target" => "default"}
      assert bobs == %{"gallery_objects" => pictures.([1, 2])}

      # one Ann adds then is hers, and the rest still his
      added = pictures.([1, 2, 3])
      ops = ops ++ [{:ann, set("n", path, {:list, pictures.([1, 2]), added})}]

      [anns, bobs] =
        for who <- [:ann, :bob], [ref] = root(own(ops, who), "n")["refs"], do: ref["gallery"]["gallery_objects"]

      assert {anns, bobs} == {pictures.([3]), pictures.([1, 2])}
    end
  end

  describe "where blocks are" do
    test "each has the moves and the removals they made" do
      ops = [
        {:ann, {:move, "c", 0}},
        {:bob, {:move, "b", 0}},
        {:ann, drag("x", "b")},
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

    test "a block that is elsewhere now is not removed with the one it was in" do
      ops = [{:bob, drag("x", "b")}, {:ann, {:delete, "a"}}]
      ann = own(ops, :ann)
      assert {ann.order, ann.child_order["b"], Enum.sort(ann.deleted)} == {~w(b c), ["x"], ~w(a y)}
      bob = own(ops, :bob)
      assert {bob.order, bob.child_order["a"], bob.child_order["b"], bob.deleted} == {~w(a b c), ["y"], ["x"], []}
    end

    # In a new block of somebody else's, which comes along as no more than that
    test "a block that went into a colleague's new one is there, with or without the one it was in" do
      box = %{"uid" => "n", "type" => :container, "description" => "SECRET"}

      ops = [
        {:ann, {:insert, "n", :end, %{"block" => box}}},
        {:bob, drag("x", "n")}
      ]

      for {ops, order} <- [{ops, ~w(a b c n)}, {ops ++ [{:bob, {:delete, "a"}}], ~w(b c n)}] do
        state = own(ops, :bob)
        refute inspect(state) =~ "SECRET"
        assert {state.order, state.child_order["n"]} == {order, ["x"]}
        assert %{"type" => :container, "children" => [%{"uid" => "x"}]} = root(state, "n")
        refute "x" in state.deleted
      end

      # and for whoever removed the one it was in
      state = own(ops ++ [{:cat, {:delete, "a"}}], :cat)
      refute inspect(state) =~ "SECRET"
      assert {state.order, state.child_order["n"], Enum.sort(state.deleted)} == {~w(b c n), ["x"], ~w(a y)}
    end
  end

  # None is known to be left. What one would cost is told here.
  describe "a block that can't be copied" do
    import ExUnit.CaptureLog

    # A ref whose data is of a kind there is not can't be cast
    @broken {:set_field, "a", ["block", {:at, "refs", {"id", 5}, [%{"id" => 5}]}, "data"], %{"type" => "SECRET"}, nil}

    defp copied(ops) do
      rows = for %{id: id, block: block} <- rows(), do: %Page.Blocks{id: id, block: block}
      state = state(ops, rows)
      for %{"block" => block} <- Settlement.snapshot(state, rows, Page.Blocks, :system), do: block
    end

    test "is there as it is saved, without the others' work or its value in the log" do
      ops = [{:ann, @broken}, {:ann, set("x", ["anchor"], "ann")}, {:ann, set("b", ["block", "anchor"], "ann")}]

      log =
        capture_log(fn ->
          assert [%{"uid" => "a", "refs" => [ref]} = a, %{"uid" => "b", "anchor" => "ann"}, %{"uid" => "c"}] = copied(ops)
          assert %{"type" => "text", "data" => %{"text" => "saved"}} = ref["data"]
          # the one below it has its own work
          assert %{"uid" => "x", "anchor" => "ann"} = hd(a["children"])
        end)

      assert log =~ "could not be copied"
      refute log =~ "SECRET"
    end

    defmodule Unwritable do
      @moduledoc false
      def changeset(%{block: %{uid: "b"}}, _params, _user, _recursive?), do: raise("no copy")
      def changeset(row, params, user, recursive?), do: Page.Blocks.changeset(row, params, user, recursive?)
    end

    # Left out, a restored copy would take the block out of the entry
    @tag :capture_log
    test "is there as it is saved when it can't be written without the work either" do
      rows = for %{id: id, block: block} <- rows(), do: %Page.Blocks{id: id, block: block}
      state = state([{:ann, set("b", ["block", "anchor"], "ann")}, {:ann, set("c", ["block", "anchor"], "ann")}], rows)
      copy = fn module -> Settlement.complete(fn -> Settlement.snapshot(state, rows, module, :system) end) end
      anchors = &for(%{"block" => block} <- &1, do: {block["uid"], block["id"], block["anchor"]})

      assert {copied, true} = copy.(Page.Blocks)
      assert anchors.(copied) == [{"a", 1, nil}, {"b", 2, "ann"}, {"c", 3, "ann"}]
      assert {copied, false} = copy.(Unwritable)
      assert anchors.(copied) == [{"a", 1, nil}, {"b", 2, nil}, {"c", 3, "ann"}]
    end

    test "does not cost the parts of an op that can be" do
      log =
        capture_log(fn ->
          left = [{{:set_field, "a", :no_path, "SECRET", nil}, %{"a" => %{["block", "anchor"] => [by(:ann, 1)]}}}]
          left = left ++ left([{:ann, set("b", ["block", "anchor"], "ann")}])
          own = fn -> Settlement.state(rows(), OwnWork.of(left, rows(), :ann)) end
          assert {%{diffs: %{"b" => _}}, false} = Settlement.complete(own)
        end)

      assert log =~ "could not be copied"
      refute log =~ "SECRET"
    end
  end
end

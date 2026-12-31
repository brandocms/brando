defmodule BrandoAdmin.Components.Form.BlockField.OwnWorkTest do
  # What of an added block, and of a value several have changed, is one account's.
  # Whatever comes out of `OwnWork` is shown to that account alone, so nothing that
  # somebody else wrote may be in it.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.OwnWork

  # The new block `n` after `ops`, `{account, op}`, with who has changed what in it
  defp changed(ops) do
    state =
      for {{who, op}, n} <- Enum.with_index(ops), reduce: Ops.from_entry_blocks([%{id: 1, block: saved()}]) do
        state ->
          by = if match?({:both, _}, who), do: {:merged, by(elem(who, 1), n)}, else: by(who, n)
          {:ok, state} = Ops.apply_op(state, op, by)
          state
      end

    {:ok, %{"block" => block}} = Ops.materialize_root(state, "n")
    {Map.drop(block, ~w(children sequence)), state |> Ops.marks("n") |> Authors.from_block()}
  end

  defp saved, do: %Block{uid: "a", id: 1, type: :module, children: [], refs: [], vars: [], table_rows: []}
  defp by(who, n), do: Authors.operation(who, :default, "#{who}:#{n}")

  # The block for who added it
  defp whole(ops, who) do
    {block, marks} = changed(ops)
    OwnWork.block(block, marks, who)
  end

  # What is at `address` for anybody else, a list with the rows it had
  defp part(ops, address, who, was \\ nil) do
    {block, marks} = changed(ops)
    {:ok, value} = Ops.fetch_part(block, address)
    OwnWork.value(if(was, do: {:list, was, value}, else: value), address, marks, who)
  end

  defp new_block(extra) do
    ref = %{"uid" => "n-ref", "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => "by ann"}}}
    var = %{"key" => "size", "type" => "string", "label" => "Size", "value" => "by ann"}

    Map.merge(
      %{
        "uid" => "n",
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

  @ref {"refs", {"uid", "n-ref"}}
  @in_ref ["block", {:at, "refs", {"uid", "n-ref"}, []}]
  defp insert(extra \\ %{}), do: {:insert, "n", :end, %{"block" => new_block(extra)}}
  defp set(path, value), do: {:set_field, "n", path, value, nil}
  defp ref_text, do: @in_ref ++ ["data", "data", "text"]

  describe "a new block" do
    test "is whole for the one who added it, without what others changed last in it" do
      ops = [
        {:ann, insert()},
        {:bob, set(ref_text(), "SECRET")},
        {:bob, set(["block", "description"], "SECRET")},
        {:bob, set(["block", "anchor"], "bob")},
        {:ann, set(["block", "anchor"], "ann-again")}
      ]

      block = whole(ops, :ann)
      refute inspect(block) =~ "SECRET"
      assert %{"uid" => "n", "module_id" => 9, "anchor" => "ann-again", "vars" => [%{"value" => "by ann"}]} = block
      refute is_map_key(block, "description")
      # the ref is hers, and empty
      assert [%{"uid" => "n-ref", "name" => "body", "data" => %{"type" => "text", "data" => none}}] = block["refs"]
      assert none == %{}
    end

    test "text two typed in together is each one's" do
      ops = [{:cat, insert()}, {{:both, :ann}, set(ref_text(), "a")}, {{:both, :bob}, set(ref_text(), "ab")}]
      for who <- [:ann, :bob], do: assert(part(ops, [@ref, "data", "data", "text"], who) == {:ok, "ab"})
    end

    test "what somebody else picked in it is of the kind it has" do
      media = %{"uid" => "n-ref", "name" => "slot", "data" => %{"type" => "media", "data" => %{}}}
      data = @in_ref ++ [{:map, "data", %{}}]

      ops = [
        {:ann, insert(%{"refs" => [media]})},
        {:bob, set(data ++ ["type"], "picture")},
        {:bob, set(data ++ ["data", "alt"], "bob")}
      ]

      assert [%{"name" => "slot", "data" => data}] = whole(ops, :ann)["refs"]
      assert data == %{"type" => "picture", "data" => %{}}
    end
  end

  describe "a value" do
    test "is its last editor's" do
      ops = [
        {:cat, insert()},
        {:ann, set(["block", "anchor"], "ann")},
        {:bob, set(["block", "anchor"], "SECRET")},
        {:ann, set(["block", "description"], "ann")}
      ]

      assert part(ops, ["description"], :ann) == {:ok, "ann"}
      assert part(ops, ["anchor"], :ann) == :error
      assert part(ops, ["anchor"], :bob) == {:ok, "SECRET"}
    end

    test "that is set whole is without what somebody has changed in it since" do
      ops = [
        {:cat, insert()},
        {:ann, set(@in_ref ++ ["data"], %{"type" => "text", "data" => %{"text" => "ann", "type" => "ann"}})},
        {:bob, set(ref_text(), "SECRET")}
      ]

      assert part(ops, [@ref, "data"], :ann) == {:ok, %{"type" => "text", "data" => %{"type" => "ann"}}}
      assert part(ops, [@ref, "data"], :bob) == {:ok, %{"type" => "text", "data" => %{"text" => "SECRET"}}}
    end

    test "a list of plain values is one" do
      types = set(@in_ref ++ [{:map, "data", %{}}, "data", "allowed_types"], [:image, :video])
      ops = [{:cat, insert()}, {:ann, types}]
      assert part(ops, [@ref, "data", "data", "allowed_types"], :ann) == {:ok, [:image, :video]}
      assert part(ops, [@ref, "data", "data", "allowed_types"], :cat) == :error
    end
  end

  describe "a list" do
    @table ["block", "table_rows"]
    defp row(uid, value), do: %{"sync_uid" => uid, "vars" => [%{"key" => "cell", "type" => "string", "value" => value}]}

    defp cell(uid, value) do
      path = ["block", {:at, "table_rows", {"sync_uid", uid}, []}, {:at, "vars", {"key", "cell"}, []}, "value"]
      set(path, value)
    end

    test "has the rows somebody added, and is the last one's" do
      was = [row("one", "cat"), row("two", "cat")]
      anns = was ++ [row("anns", "ann")]
      bobs = tl(anns) ++ [row("bobs", "SECRET")]

      ops = [
        {:cat, insert(%{"table_rows" => was})},
        {:ann, set(@table, {:list, was, anns})},
        {:bob, set(@table, {:list, anns, bobs})},
        {:bob, cell("anns", "SECRET")}
      ]

      # the one she added is empty
      assert {:ok, {:list, [], [anns]}} = part_row(ops, "anns", :ann)
      assert anns == %{"sync_uid" => "anns", "vars" => [%{"key" => "cell", "type" => "string"}]}
      assert part(ops, ["table_rows"], :ann, was) == {:ok, {:list, was, [row("two", "cat"), anns]}}

      assert {:ok, {:list, ^was, rows}} = part(ops, ["table_rows"], :bob, was)
      assert Enum.map(rows, & &1["sync_uid"]) == ~w(two anns bobs)
      assert inspect(List.last(rows)) =~ "SECRET"
      assert part(ops, ["table_rows"], :dan, was) == :error
    end

    # By itself, as a row somebody added is copied
    defp part_row(ops, uid, who) do
      {%{"table_rows" => rows}, marks} = changed(ops)
      row = Enum.find(rows, &(&1["sync_uid"] == uid))
      OwnWork.value({:list, [], [row]}, ["table_rows"], marks, who)
    end

    test "set whole is theirs with the rows nobody has changed since" do
      overrides = ["data", "data", "gallery_object_overrides"]
      rows = [%{"uid" => "one", "object_id" => "1"}, %{"uid" => "two", "object_id" => "2", "title" => "ann"}]
      ops = [{:cat, insert()}, {:ann, set(@in_ref ++ overrides, rows)}]
      assert part(ops, [@ref | overrides], :ann) == {:ok, rows}
    end

    test "in something picked whole has its rows, whoever adds one" do
      gallery = @in_ref ++ ["gallery"]
      pictures = &for(image <- &1, do: %{"uid" => "p#{image}", "image_id" => image})

      ops = [
        {:cat, insert()},
        {:ann, set(gallery, %{"gallery_objects" => pictures.([1])})},
        {:bob, set(gallery ++ ["gallery_objects"], {:list, pictures.([1]), pictures.([1, 2])})}
      ]

      assert {:ok, %{"gallery_objects" => [%{"image_id" => 1}]}} = part(ops, [@ref, "gallery"], :ann)
      assert {:ok, %{"gallery_objects" => [%{"image_id" => 2}]}} = part(ops, [@ref, "gallery"], :bob)
    end

    # Pictures a site's own code put there have no names, so the one who takes one out
    # sets the list
    test "somebody set whole in a colleague's new block is theirs with its rows" do
      pictures = &for(image <- &1, do: %{"uid" => "p#{image}", "image_id" => image})
      gallery = %{"config_target" => "default", "gallery_objects" => for(_ <- 1..3, do: %{"image_id" => 1})}
      ref = %{"uid" => "n-ref", "name" => "album", "gallery" => gallery, "data" => %{"type" => "gallery", "data" => %{}}}
      path = @in_ref ++ [{:map, "gallery", %{}}, "gallery_objects"]
      ops = [{:ann, insert(%{"refs" => [ref]})}, {:bob, set(path, pictures.([1, 2]))}]

      assert [%{"gallery" => %{"config_target" => "default"} = anns}] = whole(ops, :ann)["refs"]
      refute is_map_key(anns, "gallery_objects")
      assert part(ops, [@ref, "gallery"], :bob) == {:ok, %{"gallery_objects" => pictures.([1, 2])}}

      # one Ann adds then is hers, and the rest still his
      ops = ops ++ [{:ann, set(path, {:list, pictures.([1, 2]), pictures.([1, 2, 3])})}]
      assert [%{"gallery" => %{"gallery_objects" => [%{"image_id" => 3}]}}] = whole(ops, :ann)["refs"]
      assert part(ops, [@ref, "gallery"], :bob) == {:ok, %{"gallery_objects" => pictures.([1, 2])}}
    end
  end
end

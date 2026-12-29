defmodule BrandoAdmin.Components.Form.BlockField.WindowTest do
  use ExUnit.Case, async: true

  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Window

  # `[{"root", [{"child", []}]}]` as the store holds it
  defp ops(tree) do
    Enum.reduce(tree, Ops.new([]), fn {uid, children}, ops ->
      ops |> apply!({:insert, uid, :end, %{}}) |> add_children(uid, children)
    end)
  end

  defp add_children(ops, parent, children) do
    Enum.reduce(children, ops, fn {uid, children}, ops ->
      ops |> apply!({:insert_child, parent, uid, :end, %{}}) |> add_children(uid, children)
    end)
  end

  defp apply!(ops, op) do
    {:ok, ops} = Ops.apply_op(ops, op)
    ops
  end

  defp leaves(prefix, count), do: for(n <- 1..count//1, do: {"#{prefix}#{n}", []})
  defp uids(prefix, range), do: Enum.map(range, &"#{prefix}#{&1}")
  defp shown(set), do: Enum.sort(set)

  describe "the blocks an entry opens with" do
    test "are the first ones in document order, blocks in blocks counted too" do
      ops = ops([{"a", leaves("a", 3)}, {"b", [{"c", leaves("c", 2)}]}, {"d", []}])

      assert shown(Window.first(ops, 6)) == ~w(a a1 a2 a3 b c)
      assert shown(Window.first(ops, 8)) == ~w(a a1 a2 a3 b c c1 c2)
      assert Window.first(ops, 0) == MapSet.new()
    end

    test "are all of them when there are few enough" do
      ops = ops([{"a", leaves("a", 9)}, {"b", leaves("b", 9)}])
      assert MapSet.size(Window.first(ops, Window.limit())) == 20
      assert Window.first(ops, 100) == Window.first(ops, 20)
    end

    test "are the first of a container's when it holds the whole page" do
      ops = ops([{"page", leaves("c", 60)}, {"after", []}])
      assert shown(Window.first(ops, 20)) == Enum.sort(["page" | uids("c", 1..19)])
    end

    test "follow the order the store has now" do
      ops = [{"a", []}, {"b", []}, {"c", []}] |> ops() |> apply!({:move, "c", 0}) |> apply!({:delete, "a"})
      assert shown(Window.first(ops, 1)) == ["c"]
    end
  end

  describe "the blocks near an editor" do
    test "come with what they are in, and with the blocks in them" do
      ops = ops([{"a", [{"b", [{"c", leaves("c", 3)}, {"d", []}]}]}, {"e", []}])

      assert shown(Window.near(ops, ["c"], 20)) == ~w(a b c c1 c2 c3)
      assert shown(Window.near(ops, ["c2"], 20)) == ~w(a b c c2)
    end

    test "are at most the limit, the nearest first, whatever they are in" do
      ops = ops([{"page", leaves("c", 60)}])

      near = Window.near(ops, uids("c", 40..60), 20)
      assert shown(near) == Enum.sort(["page" | uids("c", 40..59)])

      assert shown(Window.near(ops, ["page"], 20)) == Enum.sort(["page" | uids("c", 1..19)])
    end

    test "leave out one that is gone or was never there" do
      ops = [{"a", []}, {"b", []}] |> ops() |> apply!({:delete, "a"})
      assert shown(Window.near(ops, ["a", "x", "b"], 20)) == ["b"]
      assert Window.near(ops, ["x"], 20) == MapSet.new()
    end
  end

  describe "the block fields of an entry" do
    test "share the limit in the order they are shown" do
      assert Window.shares([{:body, 15, :shown}, {:aside, 100, :shown}]) == %{body: 15, aside: 5}
      assert Window.shares([{:body, 30, :shown}, {:aside, 100, :shown}]) == %{body: 20, aside: 0}
    end

    test "leave what is left to the notes of rich text, and nothing to a hidden field" do
      fields = [{:notes, 40, :notes}, {:hidden, 5, :hidden}, {:body, 12, :shown}]
      assert Window.shares(fields) == %{notes: 8, hidden: 0, body: 12}
    end

    test "show everything of an entry that opens with every block" do
      fields = [{:notes, 4, :notes}, {:hidden, 5, :hidden}, {:body, 11, :shown}]
      # Whatever the edit session adds
      assert Window.shares(fields) == %{notes: 20, hidden: 20, body: 20}
    end
  end
end

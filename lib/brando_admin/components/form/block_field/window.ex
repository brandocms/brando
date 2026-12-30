defmodule BrandoAdmin.Components.Form.BlockField.Window do
  @moduledoc """
  Which blocks of an entry are on the page.

  An entry opens with its first `limit/0` blocks, those inside other blocks
  counted, and the browser asks for the others as the editor gets near them
  (`BlockField`, "show_blocks"). Until then a placeholder stands in for each
  (`BlockField.Placeholder`). A block that has come to the page stays there.

  This module only picks, from the store (`Ops`), a block before the blocks in
  it. What is on the page has one record: a list draws the blocks it holds a
  form for (`seed_forms` in `BlockField`, `children_forms` in `Block`), and a
  placeholder for the rest. What was picked goes along with a form (`mounts`),
  for the block to choose among the blocks in it when it is drawn.

  A region or a footnote is drawn with the block it belongs to, picked or not:
  its drawer is opened through that block. The blocks in it are like any other.

  A page that comes back from a lost connection names the blocks it wants at
  once (`connect/1`): the one its editor is in and those on the screen, before
  the others with typing that isn't stored. They are in the first render then,
  and the page keeps its place and its focus. What was typed doesn't depend on
  it: the page sends it for blocks that aren't drawn too (`Form.TypedInput`).
  """

  alias BrandoAdmin.Components.Form.BlockField.Ops

  @typedoc "The blocks that may be drawn with a form, nil for every one."
  @type mounts :: MapSet.t(Ops.uid()) | nil

  @limit 20
  # The most a returning page gets back at once
  @most_back 40
  @back {__MODULE__, :back}

  @doc """
  The most blocks an entry opens with, and the most one request adds. An entry
  with no more than these opens with every block, in one step
  (`Form.open_entry/1`, which has the measurements).
  """
  def limit, do: @limit

  @doc """
  How many blocks each of an entry's block fields, `{name, count, kind}`, opens
  with: the fields on the page first, in their order, then the notes of rich
  text. A field the form hides opens with none, and asks when it shows. An entry
  that opens with every block does so in hidden fields too.
  """
  @spec shares([{atom(), non_neg_integer(), :shown | :notes | :hidden}], non_neg_integer()) :: %{
          atom() => non_neg_integer()
        }
  def shares(fields, limit \\ @limit) do
    if fields |> Enum.map(&elem(&1, 1)) |> Enum.sum() <= limit do
      # Unsaved blocks in the edit session are not in the counts
      Map.new(fields, fn {name, _count, _kind} -> {name, limit} end)
    else
      {shares, _left} =
        fields
        |> Enum.sort_by(fn {_name, _count, kind} -> Enum.find_index([:shown, :notes, :hidden], &(&1 == kind)) end)
        |> Enum.map_reduce(limit, fn
          {name, _count, :hidden}, left -> {{name, 0}, left}
          {name, count, _kind}, left -> {{name, min(count, left)}, left - min(count, left)}
        end)

      Map.new(shares)
    end
  end

  @doc "The first `limit` blocks."
  @spec first(Ops.t(), non_neg_integer()) :: MapSet.t(Ops.uid())
  def first(%Ops{order: order} = ops, limit \\ @limit), do: ops |> pick(order, limit) |> elem(0)

  @doc """
  What a block field opens with: its first `limit` blocks. A page that comes
  back has those it named instead, unless the field fits as it is.
  """
  @spec opening(Ops.t(), non_neg_integer()) :: MapSet.t(Ops.uid())
  def opening(%Ops{} = ops, limit) do
    case back() do
      [_ | _] = uids when map_size(ops.statuses) > limit ->
        for uid <- uids, Ops.known?(ops, uid), uid <- [uid | Ops.ancestors(ops, uid)], into: MapSet.new(), do: uid

      _ ->
        first(ops, limit)
    end
  end

  @doc """
  Reads the blocks a page wants back, from what it sent on connecting
  (`hooks/BlockWindow/inUse.js`). Only in mount: LiveView drops connect params
  after it.
  """
  @spec connect(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def connect(socket) do
    case Phoenix.LiveView.get_connect_params(socket) do
      %{"brando_blocks" => uids} when is_list(uids) ->
        Process.put(@back, uids |> Enum.filter(&is_binary/1) |> Enum.take(@most_back))

      _ ->
        :ok
    end

    socket
  end

  @doc "The blocks a page that came back wants at once, or nil for one that has just been opened."
  @spec back() :: [Ops.uid()] | nil
  def back, do: Process.get(@back)

  @doc """
  The blocks `uids`, the nearest first, each with the blocks in it, until they
  are `limit`, and the blocks those are in, which are not counted. Leaves out a
  block the store does not have.
  """
  @spec near(Ops.t(), [Ops.uid()], non_neg_integer()) :: MapSet.t(Ops.uid())
  def near(%Ops{} = ops, uids, limit \\ @limit) do
    {picked, _left} = pick(ops, Enum.filter(uids, &Ops.known?(ops, &1)), limit)
    Enum.reduce(uids, picked, fn uid, all -> if uid in picked, do: Enum.into(Ops.ancestors(ops, uid), all), else: all end)
  end

  @doc "Whether `uid` is one of `mounts`."
  @spec mounts?(mounts(), Ops.uid()) :: boolean()
  def mounts?(nil, _uid), do: true
  def mounts?(mounts, uid), do: MapSet.member?(mounts, uid)

  @doc "Whether `blocks`, with those in them, are few enough to draw at once."
  @spec fits?([struct()]) :: boolean()
  def fits?(blocks), do: count(blocks) <= @limit

  @doc "How many blocks there are in `blocks`, those inside others counted."
  @spec count([struct()] | term()) :: non_neg_integer()
  def count(blocks) when is_list(blocks), do: Enum.reduce(blocks, 0, &(&2 + 1 + count(&1.children)))
  def count(_not_loaded), do: 0

  defp pick(ops, uids, limit), do: Enum.reduce(uids, {MapSet.new(), limit}, &pick_tree(ops, &1, &2))

  defp pick_tree(_ops, _uid, {picked, 0}), do: {picked, 0}

  defp pick_tree(ops, uid, {picked, left}) do
    if uid in picked,
      do: {picked, left},
      else: Enum.reduce(Map.get(ops.child_order, uid, []), {MapSet.put(picked, uid), left - 1}, &pick_tree(ops, &1, &2))
  end
end

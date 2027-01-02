defmodule BrandoAdmin.Components.Form.BlockField.Ground do
  @moduledoc """
  What the unsaved work in a block field stands on: the entry blocks as they are
  stored (`rows`), and for a synchronized translation what its pending version changes
  in them.

  The version's changes are operations by nobody (`Authors`). They are made from the
  version each time, and never carried from what was there before. So a block field
  holds the rows that are stored, the version that is current, and what somebody has
  unsaved (`Settlement.unsaved/5`), in that order. Whenever one of the three changes,
  the field is made again from them.

  `version` is the pending version's id, `nil` for a translation without one, and
  `:unset` for what has none to show: any other entry, a working copy, and an editor on
  the website, who sees the entry as it is saved. So it is for a translation that
  follows its source no more: what the last version had is an unsaved change there.
  """
  alias Brando.Drafts.Restore
  alias Brando.EditSession
  alias Brando.Translations
  alias Brando.Translations.PendingVersion
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  @enforce_keys [:rows, :base, :ops]
  defstruct [:rows, :base, :ops, :changesets, version: :unset]

  @type version :: :unset | nil | integer()
  @type t :: %__MODULE__{
          rows: [struct()],
          base: Ops.t(),
          ops: Ops.t(),
          changesets: [Changeset.t()] | nil,
          version: version()
        }

  @doc "What the edit session gets along with the rows: the version, and the rows with its changes."
  @spec over(t()) :: EditSession.Data.over()
  def over(%__MODULE__{version: :unset}), do: nil
  def over(%__MODULE__{version: version, ops: ops}), do: {version, ops}

  @doc "The entry blocks as they are with the version's changes."
  @spec blocks(t()) :: [struct() | Changeset.t()]
  def blocks(%__MODULE__{rows: rows, changesets: changesets}), do: changesets || rows

  @doc "The stored entry blocks `rows` and nothing else."
  @spec stored([struct()]) :: t()
  def stored(rows) do
    base = Ops.from_entry_blocks(rows)
    %__MODULE__{rows: rows, base: base, ops: base}
  end

  @doc """
  The block `fields` of an entry as they are stored now. With `version?`, also what the
  pending version changes in them, computed again when the translation has been written
  since.
  """
  @spec read(module(), term(), [atom()] | :all, boolean()) :: %{optional(atom()) => t()}
  def read(schema, id, fields, version?) do
    # Before the rows: it can wait for a save that writes them
    version = if version?, do: pending(schema, id), else: :unset
    rows = EditSession.saved_rows(schema, id, fields)
    entry = if version != :unset and rows != %{}, do: Brando.Repo.get(schema, id)

    if entry,
      do: on_entry(entry, rows, version),
      else: Map.new(rows, fn {field, rows} -> {field, stored(rows)} end)
  end

  defp pending(schema, id) do
    case Translations.editor_state(schema, id) do
      %{member: %{role: :target, synchronized: true}, pending: %PendingVersion{} = pending} -> pending
      %{member: %{role: :target, synchronized: true}} -> nil
      _ -> :unset
    end
  end

  @doc "`rows`, by block field of `entry`, with what the pending version changes in them (`nil` for none)."
  @spec on_entry(struct(), %{atom() => [struct()]}, struct() | nil) :: %{atom() => t()}
  def on_entry(_entry, rows, nil), do: Map.new(rows, fn {field, rows} -> {field, %{stored(rows) | version: nil}} end)

  def on_entry(entry, rows, %PendingVersion{id: id} = pending) do
    entry = Enum.reduce(rows, entry, fn {field, rows}, entry -> Map.put(entry, :"entry_#{field}", rows) end)
    changesets = Restore.version_blocks(Translations.pending_content(pending, entry), entry, Map.keys(rows))

    Map.new(rows, fn {field, rows} ->
      ground = %{stored(rows) | version: id}
      {field, if(changesets[field], do: changed(ground, changesets[field]), else: ground)}
    end)
  end

  defp changed(%{rows: rows} = ground, changesets) do
    # A row the version leaves out is a `:replace`
    held = Enum.reject(changesets, &(&1.action == :replace))

    %{
      ground
      | ops: replace(rows, held, Authors.operation(nil, nil, Ecto.UUID.generate()), :system, whole: true),
        changesets: held
    }
  end

  @doc """
  The field as `changesets` have it, over the saved `rows`, as the work of `by`: a
  complete replacement, replayed through the reducer. This retains owned IDs and
  deletion tombstones for the next save.

  `whole: true` is for a revision or a pending version, which is the whole field: the
  blocks in a block are where it has them, and the ones it lacks are gone. In a saved
  block only what it has otherwise is a change. The rest is the entry's, also when
  somebody saves that with another value.
  """
  @spec replace([struct()], [Changeset.t()], Authors.by(), term(), keyword()) :: Ops.t()
  def replace(rows, changesets, by, user_id, opts \\ []) do
    ops = Ops.from_entry_blocks(rows)

    copied =
      Enum.map(changesets, fn cs ->
        uid = cs |> Changeset.get_assoc(:block) |> Changeset.get_field(:uid)
        {uid, cs |> without_gone_ids() |> Ops.snapshot()}
      end)

    wanted = Enum.map(copied, &elem(&1, 0))

    ops =
      Enum.reduce(ops.order -- wanted, ops, fn uid, acc -> next!(acc, {:delete, uid}, by) end)

    saved = Map.new(rows, &{&1.block.uid, saved_params(&1, user_id)})

    ops =
      Enum.reduce(copied, ops, fn {uid, params}, acc ->
        cond do
          # A block the copy holds as it is saved is no change: in a shared
          # session it must not overwrite what others did to it.
          saved[uid] == params -> acc
          Ops.known?(acc, uid) -> next!(acc, {:update, uid, params}, by)
          true -> next!(acc, {:insert, uid, :end, params}, by)
        end
      end)

    ops = next!(ops, {:reorder, wanted}, by)
    ops = if opts[:whole], do: place(ops, copied, by), else: ops
    saved = saved |> Map.values() |> Enum.reduce(%{}, &params_by_uid(&2, &1["block"]))
    ops = Ops.mark_changes(ops, saved, by)
    if opts[:whole], do: only_changes(ops, saved), else: ops
  end

  defp params_by_uid(blocks, %{"uid" => uid} = block),
    do: Enum.reduce(block["children"] || [], Map.put(blocks, uid, block), &params_by_uid(&2, &1))

  @doc "A saved entry block as params."
  @spec saved_params(struct(), term()) :: Ops.params()
  def saved_params(%block_module{} = row, user_id), do: row |> block_module.changeset(%{}, user_id) |> Ops.snapshot()

  @doc "`ops` after `op`, which has to fit."
  @spec next!(Ops.t(), Ops.op(), Authors.by()) :: Ops.t()
  def next!(ops, op, by) do
    {:ok, next} = Ops.apply_op(ops, op, by)
    next
  end

  # A row a copy holds and the entry no longer has is cast as a new one. Its
  # params still say the id it had, and a form with it posts a saved row's
  # inputs: the next event would leave a variable with its value alone.
  defp without_gone_ids(changeset) do
    BlockField.map_changesets(changeset, fn
      %{data: %{id: nil}, params: %{"id" => _}} = new -> %{new | params: Map.delete(new.params, "id")}
      changeset -> changeset
    end)
  end

  # The copy's children where the copy has them. Its params name every
  # child, but registering them leaves a child the field knows where it is
  # now (`Ops.apply_op/2`): one moved to another parent since stayed there,
  # one added since stayed too. So the children are put in the copy's
  # parents and order, top down, and the ones it does not have go.
  defp place(ops, copied, by) do
    roots = Enum.map(copied, &elem(&1, 0))
    tree = Enum.reduce(copied, %{}, fn {uid, params}, acc -> copied_children(acc, uid, params["block"]) end)
    ops = Enum.reduce(roots, ops, &place_children(&2, &1, tree, by))
    in_copy = tree |> Map.values() |> List.flatten() |> MapSet.new()

    leftover =
      for uid <- roots,
          Ops.known?(ops, uid),
          child <- Ops.descendants(ops, uid),
          not MapSet.member?(in_copy, child),
          do: child

    # a leftover's descendants go with it
    Enum.reduce(leftover, ops, fn uid, acc -> if Ops.known?(acc, uid), do: next!(acc, {:delete, uid}, by), else: acc end)
  end

  # Each parent's children in the copy, by uid, in order.
  defp copied_children(tree, parent, %{"children" => children}) when is_list(children) do
    children = Enum.filter(children, &is_binary(&1["uid"]))
    tree = Map.put(tree, parent, Enum.map(children, & &1["uid"]))
    Enum.reduce(children, tree, &copied_children(&2, &1["uid"], &1))
  end

  defp copied_children(tree, parent, _block), do: Map.put(tree, parent, [])

  defp place_children(ops, parent, tree, by) do
    uids = Enum.filter(Map.get(tree, parent, []), &Ops.known?(ops, &1))

    ops =
      uids
      |> Enum.with_index()
      |> Enum.reduce(ops, fn {uid, at}, acc ->
        if acc.parents[uid] == parent, do: acc, else: next!(acc, {:move_to_parent, uid, parent, at}, by)
      end)

    ops = next!(ops, {:reorder_children, parent, uids}, by)
    Enum.reduce(uids, ops, &place_children(&2, &1, tree, by))
  end

  defp only_changes(%Ops{} = ops, saved) do
    diffs =
      Enum.flat_map(ops.diffs, fn {uid, diff} ->
        if saved[uid] != nil and ops.statuses[uid] == :persisted,
          do: changes_in(uid, diff, saved[uid], uid in ops.order),
          else: [{uid, diff}]
      end)

    %{ops | diffs: Map.new(diffs)}
  end

  # Of a root, `diff` is its row's
  defp changes_in(uid, diff, was, root?) do
    changed = differing(if(root?, do: diff["block"] || %{}, else: diff), was)

    cond do
      Map.drop(changed, Ops.not_input()) == %{} -> []
      root? -> [{uid, Map.put(diff, "block", changed)}]
      true -> [{uid, changed}]
    end
  end

  defp differing(%{} = now, %{} = was) do
    for {key, value} <- now, key in Ops.not_input() or Map.fetch(was, key) != {:ok, value}, into: %{} do
      {key, differing_rows(key, value, was[key])}
    end
  end

  # A list says which rows there are, and of one that is as it was, only which it is
  defp differing_rows(key, [%{"id" => _} | _] = rows, [_ | _] = was) when key != "children" do
    Enum.map(rows, fn row ->
      case Enum.find(was, &Ops.same_row?(&1, row, key)) do
        nil -> row
        # A ref goes by its name too, when its module's refs are made anew
        known -> row |> Ops.identity_only(key) |> Map.merge(Map.take(row, ["name"])) |> Map.merge(differing(row, known))
      end
    end)
  end

  defp differing_rows(_key, value, _was), do: value
end

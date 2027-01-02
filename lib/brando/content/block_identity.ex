defmodule Brando.Content.BlockIdentity do
  @moduledoc """
  What a save keeps of the blocks it writes over rows the entry has, or
  had in a revision being restored: their `sync_uid` (translations match
  blocks by it) and their `module_version`.

  Neither is castable, so a block inserted under a uid the entry already
  has (a child moved to another parent is a new row there) gets a fresh
  sync uid and no module version. Both come from rows read on the server,
  never from params:

    * `loaded`, the rows the save writes over: a block inserted under one
      of their uids keeps its sync uid, and that row is deleted just before
      the insert, in the save's transaction. Parents are saved in order, so
      a block moved into an earlier one would otherwise be inserted while
      its old row still holds the uid.
    * `restored`, the blocks of a revision being restored (History, or a
      working copy of a revision). A block whose refs, vars or table rows
      the restore sets back to the revision's takes the revision's module
      version, so a block from before a module change shows as needing an
      upgrade. A block the entry no longer has comes back with the
      revision's sync uid, and so does one that the editor brings back under
      another uid, as another write took it out (`sources` in the block
      field's `Ops`). A revision stored before blocks had either holds
      no identity for them: the blocks keep their own.

  A table row's sync uid comes with its params instead: the row is named by
  it before it is ever saved (`Brando.Content.Block.table_row_changeset/5`).

  Build both with `index/1`.
  """

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Ecto.Changeset

  @typedoc "Blocks by uid, the whole tree under each (`index/1`)."
  @type index :: %{optional(String.t()) => Block.t()}

  # the changes that make a block's content another one than its module
  # version speaks for: where it sits, whether it is collapsed or active
  # and its other settings do not
  @content [:refs, :vars, :table_rows, :module_id]

  @doc """
  Index blocks, or entry blocks, by uid: the blocks and every child under
  them.
  """
  @spec index(list() | nil) :: index()
  def index(blocks), do: blocks |> List.wrap() |> Enum.map(&block/1) |> index_by_uid(%{})

  defp block(%{block: %Block{} = block}), do: block
  defp block(block), do: block

  defp index_by_uid(blocks, acc) do
    Enum.reduce(blocks, acc, fn
      %{uid: uid} = block, acc when is_binary(uid) ->
        children = if is_list(Map.get(block, :children)), do: block.children, else: []
        index_by_uid(children, Map.put(acc, uid, block))

      _, acc ->
        acc
    end)
  end

  @doc """
  Apply `loaded` and `restored` to an entry block's changeset and the
  block tree under it.
  """
  @spec keep_entry_block(Changeset.t(), index(), index()) :: Changeset.t()
  def keep_entry_block(%Changeset{} = entry_block, loaded, restored \\ %{}) do
    if loaded == %{} and restored == %{},
      do: entry_block,
      else: map_change(entry_block, :block, &keep(&1, loaded, restored))
  end

  @doc """
  Apply `loaded` and `restored` to a block's changeset and the blocks
  under it.
  """
  @spec keep(Changeset.t(), index(), index()) :: Changeset.t()
  def keep(changeset, loaded, restored \\ %{})

  def keep(%Changeset{action: :insert} = changeset, loaded, restored) do
    uid = Changeset.get_field(changeset, :uid)
    row = loaded[uid]
    revision = restored[uid]

    changeset =
      case {row, revision} do
        {nil, nil} ->
          changeset

        _ ->
          sync_uid = identity(row, :sync_uid) || identity(revision, :sync_uid)
          version = identity(revision, :module_version) || identity(row, :module_version)

          changeset
          |> force_present(:sync_uid, sync_uid)
          |> force_present(:module_version, version)
          |> delete_row_first(row)
      end

    keep_children(changeset, loaded, restored)
  end

  def keep(%Changeset{} = changeset, loaded, restored) do
    revision = restored[Changeset.get_field(changeset, :uid)]

    changeset |> restored_version(revision) |> keep_children(loaded, restored)
  end

  def keep(other, _loaded, _restored), do: other

  defp keep_children(changeset, loaded, restored),
    do: map_change(changeset, :children, fn children -> Enum.map(children, &keep(&1, loaded, restored)) end)

  # A block a restore writes the revision's content to is at the revision's
  # module version. One it leaves as it is keeps its own, and so does one
  # the revision has no version for: nothing says it is behind.
  defp restored_version(%Changeset{changes: changes, data: data} = changeset, revision) do
    version = identity(revision, :module_version)

    if version && version != data.module_version && changes |> Map.take(@content) |> map_size() > 0,
      do: Changeset.force_change(changeset, :module_version, version),
      else: changeset
  end

  @doc """
  The entry's changeset `entry`, which is refused at its write when another save has stored a
  block by the name of a new one in it since its blocks were read (`name_taken?/1`). Two working
  copies can bring the same block back. To a translation's source they are one: its next version
  would leave the other out, with what somebody has typed in it.
  """
  @spec guard_names(Changeset.t()) :: Changeset.t()
  def guard_names(%Changeset{data: %{id: id}, changes: changes} = entry) do
    names =
      for {_name, [%Changeset{data: %{block: _}} | _] = rows} <- changes,
          row <- rows,
          name <- names(row.changes[:block]),
          do: name

    if id == nil or names == [], do: entry, else: Changeset.prepare_changes(entry, &refuse_taken(&1, names))
  end

  # The names new blocks have that aren't their own uid
  defp names(%Changeset{action: action, changes: changes}) do
    below = changes |> Map.get(:children, []) |> Enum.flat_map(&names/1)
    if action == :insert and changes[:sync_uid] not in [nil, changes[:uid]], do: [changes.sync_uid | below], else: below
  end

  defp names(_unchanged), do: []

  defp refuse_taken(%Changeset{data: %schema{id: id} = read} = entry, names) do
    taken? =
      Enum.any?(Brando.EditSession.saved_rows(schema, id), fn {field, rows} ->
        known = index(Map.get(read, :"entry_#{field}"))
        Enum.any?(index(rows), fn {uid, block} -> block.sync_uid in names and not is_map_key(known, uid) end)
      end)

    if taken?,
      do: Changeset.add_error(entry, :id, "has a block that was stored since", validation: :name_taken),
      else: entry
  end

  @doc "Whether a save was refused because a block it brings back has been stored since (`guard_names/1`)."
  @spec name_taken?(Changeset.t()) :: boolean()
  def name_taken?(%Changeset{errors: errors}), do: match?({_message, [validation: :name_taken]}, errors[:id])

  # A revision stored before blocks had a module version or a sync uid
  # holds structs without the key: no identity, not nil.
  defp identity(nil, _key), do: nil
  defp identity(block, key), do: Map.get(block, key)

  # The changesets a cast made, edited in place: `put_change/3` would cast
  # the relation again, which Ecto refuses for related changesets.
  defp map_change(%Changeset{changes: changes} = changeset, key, fun) when is_map_key(changes, key),
    do: %{changeset | changes: Map.update!(changes, key, fun)}

  defp map_change(changeset, _key, _fun), do: changeset

  # Its old parent deletes the row it leaves (`:delete_if_exists`, so it
  # then finds it gone), its refs, rows and children with it.
  defp delete_row_first(changeset, %{id: id} = row) when not is_nil(id) do
    Changeset.prepare_changes(changeset, fn %Changeset{repo: repo} = changeset ->
      opts = if prefix = row.__meta__.prefix, do: [prefix: prefix], else: []
      repo.delete_all(from(b in Block, where: b.id == ^id), opts)
      changeset
    end)
  end

  defp delete_row_first(changeset, _row), do: changeset

  defp force_present(changeset, _field, nil), do: changeset
  defp force_present(changeset, field, value), do: Changeset.force_change(changeset, field, value)
end

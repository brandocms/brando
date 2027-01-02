defmodule BrandoAdmin.Components.Form.BlockField.Ops do
  @moduledoc """
  Pure operation reducer for a block field's block-tree state.

  Rather than passing changesets between components, the block editor applies
  small named operations through one owner (BlockField).
  This module is that owner's state + reducer: root order, parent/child
  structure, a uid-keyed param-diff store and per-uid statuses, mutated
  exclusively through `apply_op/2`. Being pure, every structural/content
  mutation the LiveView layer performs becomes unit-testable here.

  The store is the ONLY structural state: BlockField renders root shells
  straight from `order` (via its `root_order` projection) and parent blocks
  render children from their `block_list` (mirrored here via child ops);
  seed forms are uid-keyed mount-time snapshots, never an order source.
  `materialize_root/2` builds save-ready params from the store for save,
  preview, share, restore and the outline alike.

  ## Semantics

  * `order` (roots) and `child_order` (per parent) are the source of truth
    for sequence and nesting. Diffs may carry stale `"sequence"`/`"children"`
    keys (children restamp forms after reorders; roots stamp `children: []`);
    both are ignored at materialization — the tree wins.
  * `diffs` hold a block's *changes vs. its persisted data* as params (see
    `changes_to_params/1`) — `Ecto.Changeset.cast/4` skips absent keys, so
    untouched fields never travel. Root diffs are entry-block shaped
    (`%{"block" => ...}`), child diffs are block shaped.
  * `{:update, ...}` stores roots and children differently, because the two
    `validate_block` clauses produce differently-scoped diffs. A ROOT rebases
    on `changeset.data`, so its diff is cumulative vs. the DB and REPLACES the
    stored one. A CHILD rebases on `apply_changes/1`, so its diff is only the
    delta since the previous validate and is deep-MERGED onto the stored one.
    Getting this backwards loses data either way: replacing child diffs drops
    every edit but the newest, and merging root diffs resurrects values the
    user has since reverted.
  * `carry/3` is the exception for roots. It carries one state's diffs onto
    another's, and when that is live session state (a rejoin, a recovery
    copy) the target's root diff holds other editors' work, not an earlier
    diff of the same editor. So a carried root diff is merged into it field
    by field, the carried fields winning, as for children, and its row
    lists by row (`carry/4`). A field the carried diff lacks keeps the
    target's value, including one its editor set back to the saved value
    with a whole-form `{:update, ...}`, which sends no key for it. A
    recovery copy holds each root it changed whole (`restore_draft`), so it
    still sets every field of such a root.
  * Inserted params may carry a nested children tree (duplicate/paste/
    recovery); `apply_op/2` splits it into per-uid diffs and registers the
    structure, keeping the one-diff-per-uid invariant.
  * A block's table row exists from the op that added it to the op that
    removed it. A row an editor removed is noted in `removed_rows`, by its
    name, so an op made by someone who still had it changes nothing, whatever
    order they arrive in, after a save and after a rejoin too
    (`put_table_rows/4`).
  * `sources` says by the sync uid which block one is, where that isn't its own uid: the
    source's, in a translation, and the one it was, for a block that is brought back under
    another uid. A working copy of a synchronized translation (`synced?`) has each of the
    source's blocks once, and each of them: a new one takes the place of the stored one,
    whichever comes first, and gets what that has in it and it has not.
  * Deleting a `:persisted` block records it (and its persisted descendants)
    in `deleted`; `:inserted` blocks just drop. The state keeps what the delete
    took in `bins`, so `{:restore, snapshot}` undoes one, subtree and all, as
    the block was when the delete arrived. The snapshot the op carries
    (`bin_snapshot/2`) is its editor's, which can predate a save or another
    editor's change; it is only used where the state has none.
  * `row_bins` has the same for a row somebody took out of a block's list with
    something of others in it: for each of them the row and whose what is in it
    was, by the row's address in the block (`rows_out/1`). It isn't in the block any more, and no save has
    it, so a rebase leaves it here. One that is back as it was is theirs again.
  * `authors` says who last changed each part of a block, and with which
    operation (`BlockField.Authors`). `apply_op/3` takes the operation; an op
    applied without one changes nothing there. A part nobody has changed since
    the last save has no entry, and a part that has none is not pending.

  ## One reducer, several copies

  The same reducer runs in the entry's `Brando.EditSession` (the authority,
  which orders every op and gives it a revision) and in every editor's
  BlockField (a replica that applies the session's broadcast ops). Because
  `apply_op/2` is pure, applying the same ops in the same order gives the
  same state everywhere. Ops therefore never depend on anything outside the
  state: no process, no database, no clock.
  """

  alias Brando.Content.IdentifierMetas
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Content.VarGuard
  alias Brando.Drafts.Params
  alias Brando.EditSession.Rows
  alias Brando.Galleries.GalleryObject
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Behind
  alias BrandoAdmin.Components.Form.BlockField.FractionalKey
  alias Ecto.Changeset

  defstruct order: [],
            parents: %{},
            child_order: %{},
            diffs: %{},
            statuses: %{},
            db_ids: %{},
            sources: %{},
            synced?: false,
            row_order: %{},
            removed_rows: %{},
            keys: %{},
            deleted: [],
            bins: %{},
            row_bins: %{},
            authors: %{}

  @type uid :: String.t()
  @type params :: %{optional(String.t()) => term()}
  @type status :: :persisted | :inserted

  @type t :: %__MODULE__{
          order: [uid()],
          parents: %{optional(uid()) => uid()},
          child_order: %{optional(uid()) => [uid()]},
          diffs: %{optional(uid()) => params()},
          statuses: %{optional(uid()) => status()},
          db_ids: %{optional(uid()) => {entry_block_id :: term() | nil, block_id :: term() | nil}},
          sources: %{optional(uid()) => sync_uid :: String.t()},
          synced?: boolean(),
          row_order: %{optional(uid()) => %{optional(String.t()) => [params()]}},
          removed_rows: %{optional(uid()) => MapSet.t({String.t(), String.t()})},
          keys: %{optional(uid()) => FractionalKey.t()},
          deleted: [uid()],
          bins: %{optional(uid()) => map()},
          row_bins: %{optional(uid()) => %{optional({[Authors.step()], account(), id :: term()}) => map()}},
          authors: %{optional(uid()) => Authors.marks()}
        }

  @typedoc """
  Where a block goes among its siblings: an index, the end, or a fractional
  key (`FractionalKey`). Editors send keys, so an insert lands between the
  neighbours it was put between whatever else moved in the meantime.
  """
  @type position :: non_neg_integer() | :end | {:key, FractionalKey.t()}

  @typedoc """
  Where one field sits in a block's diff: map keys, list items by identity
  (`{:at, key, identity, skeleton}`, the skeleton being the whole list's
  identities in case the diff has no list yet, a ref's with its name), `{:map, key, default}`
  for a map the diff may lack (an embed, whose default is its full value)
  and `{:merge, key}` for a selection's metas, whose entry and field follow
  it (`Brando.Content.IdentifierMetas`).
  """
  @type field_path :: [
          String.t() | {:at, String.t(), term(), [map()]} | {:map, String.t(), map()} | {:merge, String.t()}
        ]

  @typedoc "The blocks before and after a place in the root order, `nil` at either end."
  @type neighbours :: {uid() | nil, uid() | nil}

  @typedoc "An account and the name of its form, as `Brando.EditSession.Recovery` has them."
  @type account :: {author_id :: term(), form_name :: String.t()}

  @typedoc """
  Whose work an inserted block and the ones under it hold, for a block that
  comes back as a copy or moves: its content is not the inserting editor's.
  """
  @type authors :: %{optional(uid()) => Authors.marks()}

  @type op ::
          {:insert, uid(), position(), params()}
          | {:insert, uid(), position(), params(), authors()}
          | {:insert_child, parent :: uid(), uid(), position(), params()}
          | {:insert_child, parent :: uid(), uid(), position(), params(), authors()}
          | {:update, uid(), params()}
          | {:set_field, uid(), field_path(), term(), rev :: non_neg_integer() | :validate | nil}
          | {:set_fields, uid(), [{field_path(), term()}], rev :: non_neg_integer() | :validate | nil}
          | {:move, uid(), position()}
          | {:move, uid(), to :: neighbours(), from :: neighbours()}
          | {:reorder, [uid()]}
          | {:reorder_children, parent :: uid(), [uid()]}
          | {:reorder_children, parent :: uid(), [uid()], expected :: [uid()]}
          | {:move_to_parent, uid(), new_parent :: uid(), position()}
          | {:remap_slot, uid(), uid() | nil, params()}
          | {:delete, uid()}
          | {:restore, map()}
          | {:replace_state, t()}
          | {:carry, t(), t()}

  @doc """
  Build a fresh state from root-block uids (no nesting, no db ids).

  Used in tests and for empty fields; `from_entry_blocks/1` is the loaded
  variant.

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> Ops.new(["a", "b"]).order
      ["a", "b"]
      iex> Ops.new(["a"]).statuses
      %{"a" => :persisted}

  """
  @spec new([uid()]) :: t()
  def new(uids) do
    put_spread_keys(%__MODULE__{order: uids, statuses: Map.new(uids, &{&1, :persisted})})
  end

  @doc """
  Build a fresh state from preloaded entry blocks (mount / post-save reload).

  Walks each entry block's children tree recursively, registering structure,
  `:persisted` statuses and db ids. Diffs start empty.
  """
  @spec from_entry_blocks([struct()]) :: t()
  def from_entry_blocks(entry_blocks) do
    Enum.reduce(entry_blocks, %__MODULE__{}, fn entry_block, state ->
      uid = entry_block.block.uid

      state = %{
        state
        | order: state.order ++ [uid],
          statuses: Map.put(state.statuses, uid, :persisted),
          db_ids: Map.put(state.db_ids, uid, {entry_block.id, entry_block.block.id}),
          sources: put_source(state.sources, entry_block.block),
          row_order: put_row_order(state.row_order, entry_block.block)
      }

      register_persisted_children(state, entry_block.block)
    end)
    |> put_spread_keys()
  end

  # Evenly spread keys for every sibling list, roots included.
  defp put_spread_keys(state) do
    keys =
      [state.order | Map.values(state.child_order)]
      |> Enum.flat_map(fn uids -> Enum.zip(uids, FractionalKey.spread(length(uids))) end)
      |> Map.new()

    %{state | keys: keys}
  end

  defp register_persisted_children(state, %{uid: parent_uid, children: children}) when is_list(children) do
    Enum.reduce(children, state, fn child, state ->
      state = %{
        state
        | parents: Map.put(state.parents, child.uid, parent_uid),
          child_order: Map.update(state.child_order, parent_uid, [child.uid], &(&1 ++ [child.uid])),
          statuses: Map.put(state.statuses, child.uid, :persisted),
          db_ids: Map.put(state.db_ids, child.uid, {nil, child.id}),
          sources: put_source(state.sources, child),
          row_order: put_row_order(state.row_order, child)
      }

      register_persisted_children(state, child)
    end)
  end

  defp register_persisted_children(state, _block_without_loaded_children), do: state

  defp put_source(sources, %{uid: uid, sync_uid: name}) when name not in [nil, uid], do: Map.put(sources, uid, name)
  defp put_source(sources, _block), do: sources

  # Which ones a new block, `uid`, and those in it are. Typing makes the block's own of the
  # sync uid it came with, so that is kept beside it.
  defp put_sources(state, uid) do
    new = [uid | descendants(state, uid)]
    named = for block <- new, name = own_diff(state, block)["sync_uid"], name != block, into: %{}, do: {block, name}
    state = %{state | sources: Map.merge(named, state.sources)}
    name = &Map.get(state.sources, &1, &1)
    own = if state.synced?, do: Map.new(new, &{name.(&1), &1}), else: %{}

    # Not one that the new one is in by now: it would go with that
    taken =
      for {stored, :persisted} <- state.statuses,
          new = own[name.(stored)],
          new not in descendants(state, stored),
          into: %{},
          do: {stored, new}

    state = Enum.reduce(taken, state, &put_children(&2, &1, taken))
    Enum.reduce(taken, state, fn {stored, _new}, state -> carry_apply(state, {:delete, stored}) end)
  end

  # What is in the stored block and not in the new one goes in that, where it stood
  defp put_children(state, {stored, new}, taken) do
    {state, _after} =
      for child <- Map.get(state.child_order, stored, []), reduce: {state, 0} do
        {state, at} ->
          state = if taken[child], do: state, else: carry_apply(state, {:move_to_parent, child, new, at})
          here = Enum.find_index(Map.get(state.child_order, new, []), &(&1 == Map.get(taken, child, child)))
          {state, if(here, do: here + 1, else: at)}
      end

    state
  end

  @doc "Whether a block that is stored has the `name` (`sources`)."
  @spec stored?(t(), String.t()) :: boolean()
  def stored?(%__MODULE__{sources: sources, statuses: statuses}, name),
    do: Enum.any?(statuses, fn {uid, status} -> status == :persisted and Map.get(sources, uid, uid) == name end)

  # A block's lists of rows, and the field that names one. A row has its name from
  # when it is made, whatever ID it gets.
  @row_lists [{"refs", :uid}, {"vars", :key}, {"table_rows", :sync_uid}, {"block_identifiers", :identifier_id}]

  # Lists whose items are merged field by field (`merge_list/4`)
  @merged_by_field ~w(table_rows gallery_object_overrides)

  # What names a list item, in order (`identity/2`).
  @row_identities ~w(id uid key sync_uid)
  # What names a row, saved or not: a ref has its uid, a variable or a cell its key,
  # or its ID when another one there has that key too (`mark_twins/2`), a table row its
  # sync uid (`TableRow.name/1`), a picture a name of its own (`GalleryObject.name/1`),
  # and a link is of the entry it is to, which a block has once.
  @names %{
    "refs" => ~w(uid),
    "vars" => ~w(twin_id key),
    "table_rows" => ~w(sync_uid),
    "block_identifiers" => ~w(identifier_id),
    "gallery_objects" => ~w(uid)
  }
  @content_identities %{"options" => ~w(value)}

  # What names a block's rows, in their order, by relation: the rows as
  # they are saved, for a rejoin whose session has no change to them
  # (`carry/4`).
  defp put_row_order(row_order, %{uid: uid} = block) do
    names =
      for {key, _field} <- @row_lists,
          rows = Map.get(block, String.to_existing_atom(key)),
          is_list(rows),
          into: %{},
          do: {key, saved_names(rows, key)}

    Map.put(row_order, uid, names)
  end

  # What names the saved `rows` of the list `key`, with their IDs
  defp saved_names(rows, key), do: rows |> stored_names(key) |> mark_twins(key)

  defp stored_names(rows, key),
    do: for(%{id: id} = row when not is_nil(id) <- rows, do: Map.put(saved_name(row, key), "id", id))

  # With the pictures in its gallery, and what each is
  defp saved_name(%{uid: uid, gallery: %{id: id, gallery_objects: objects}}, "refs") when is_list(objects) do
    media = for object <- objects, do: Map.new(~w(image_id video_id)a, &{to_string(&1), Map.get(object, &1)})
    names = Enum.zip_with(stored_names(objects, "gallery_objects"), media, &Map.merge/2)
    %{"uid" => uid, "gallery" => %{"id" => id, "gallery_objects" => names}}
  end

  defp saved_name(%{uid: uid}, "refs"), do: %{"uid" => uid}
  defp saved_name(%{key: name}, "vars"), do: %{"key" => name}
  defp saved_name(row, "table_rows"), do: %{"sync_uid" => TableRow.name(row)}
  defp saved_name(%{identifier_id: name}, "block_identifiers"), do: %{"identifier_id" => name}
  defp saved_name(object, "gallery_objects"), do: %{"uid" => GalleryObject.name(object)}

  # Two saved variables of a block, or cells of a row, can have one key, and two saved
  # rows of a table one sync uid. Each of those rows is named as one stored without is.
  defp mark_twins(rows, key), do: mark_twins(rows, key, twins(rows, key))

  defp mark_twins(rows, _key, []), do: rows

  defp mark_twins(rows, key, twins),
    do: for(row <- rows, do: if(saved_row?(row) and row["id"] in twins, do: put_twin(row, key), else: row))

  defp twins(rows, key) when key in ~w(vars table_rows) do
    saved = for row <- rows, saved_row?(row), do: {row[List.last(@names[key])], row["id"]}
    names = Enum.map(saved, &elem(&1, 0))
    alike = names -- Enum.uniq(names)
    for {name, id} <- saved, name in alike, do: id
  end

  defp twins(_rows, _key), do: []

  defp put_twin(%{"id" => id} = var, "vars"), do: Map.put(var, "twin_id", to_string(id))
  defp put_twin(%{"id" => id} = row, "table_rows"), do: Map.put(row, "sync_uid", TableRow.name(%{id: id}))
  defp put_twin(_row, _key), do: nil

  @doc """
  Keep what names the saved rows (`row_order`) of `uids` only.

  Only a block whose rows another write has changed needs them: an op from an editor
  who hasn't seen that names the rows there were. The edit session keeps the rest out of
  its state, as for a long entry they are most of its size. It has them all in its base,
  which a rejoin merges lists against (`carry/4`).
  """
  @spec keep_rows(t(), Enumerable.t()) :: t()
  def keep_rows(%__MODULE__{} = state, uids \\ []),
    do: %{state | row_order: Map.take(state.row_order, Enum.to_list(uids))}

  @doc "`state` with what names the saved rows that `rows` has for `uids`."
  @spec take_rows(t(), t(), [uid()]) :: t()
  def take_rows(%__MODULE__{} = state, %__MODULE__{} = rows, uids),
    do: %{state | row_order: Map.merge(state.row_order, Map.take(rows.row_order, uids))}

  @doc "The blocks of `state` with unsaved work: inserted, or with a diff."
  @spec edited(t()) :: [uid()]
  def edited(%__MODULE__{} = state) do
    inserted = for {uid, :inserted} <- state.statuses, do: uid
    diffed = for {uid, diff} <- state.diffs, diff != %{}, do: uid
    inserted ++ diffed
  end

  @doc "The blocks of `old` that have other rows, or in another order, in `new`."
  @spec rewritten(t(), t()) :: [uid()]
  def rewritten(%__MODULE__{} = old, %__MODULE__{} = new) do
    for {uid, rows} <- new.row_order, is_map_key(old.row_order, uid), old.row_order[uid] != rows, do: uid
  end

  @doc """
  Apply a named operation, returning `{:ok, state}` or `{:error, reason}`.
  `by` is who made it (`Authors.operation/3`), and what it changes is theirs.

  Invalid ops (unknown uid, duplicate insert, bad position) return an error
  instead of raising — the caller decides whether to log or crash.

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> {:ok, state} = Ops.apply_op(Ops.new([]), {:insert, "a", 0, %{}})
      iex> state.order
      ["a"]

  """
  @spec apply_op(t(), op(), Authors.by()) :: {:ok, t()} | {:error, term()}
  def apply_op(state, op, by \\ nil)

  def apply_op(%__MODULE__{} = state, {:insert, uid, at, params, authors}, by),
    do: with({:ok, state} <- apply_op(state, {:insert, uid, at, params}, by), do: {:ok, put_authors(state, authors)})

  def apply_op(%__MODULE__{} = state, {:insert_child, parent_uid, uid, at, params, authors}, by) do
    with {:ok, state} <- apply_op(state, {:insert_child, parent_uid, uid, at, params}, by),
         do: {:ok, put_authors(state, authors)}
  end

  def apply_op(%__MODULE__{} = state, {:insert, uid, at, params}, by) when is_map(params) do
    cond do
      known?(state, uid) ->
        {:error, {:duplicate_uid, uid}}

      not valid_position?(at) ->
        {:error, {:bad_position, at}}

      true ->
        {order, keys} = place(state.order, state.keys, uid, at)
        state = %{state | order: order, keys: keys, statuses: Map.put(state.statuses, uid, :inserted)}

        {:ok, state |> mark(uid, :inserted, by) |> register_params(uid, params, :entry_block, by) |> put_sources(uid)}
    end
  end

  def apply_op(%__MODULE__{} = state, {:insert_child, parent_uid, uid, at, params}, by) when is_map(params) do
    cond do
      not known?(state, parent_uid) ->
        {:error, {:unknown_uid, parent_uid}}

      not valid_position?(at) ->
        {:error, {:bad_position, at}}

      known?(state, uid) ->
        {:error, {:duplicate_uid, uid}}

      true ->
        {:ok, state |> attach_child(parent_uid, uid, at, params, by) |> put_sources(uid)}
    end
  end

  # Roots and children carry different diff semantics, so `:update` stores them
  # differently — see `register_params/6`.
  def apply_op(%__MODULE__{} = state, {:update, uid, params}, by) when is_map(params) do
    cond do
      not known?(state, uid) -> {:error, {:unknown_uid, uid}}
      uid in state.order -> {:ok, register_params(state, uid, params, :entry_block, by)}
      true -> {:ok, register_params(state, uid, params, :block, by, merge?: true)}
    end
  end

  # One field of one block, last arrival wins. The rest of the block's diff
  # is left alone, so two editors in different fields of one block both keep
  # their changes.
  def apply_op(%__MODULE__{} = state, {:set_field, uid, path, value, _rev}, by) when is_list(path) and path != [],
    do: set_fields(state, uid, [{path, value}], by)

  # The fields one event changed together (a widget that sets a value beside
  # its own, rows moved by dragging), each set on its own.
  def apply_op(%__MODULE__{} = state, {:set_fields, uid, changes, _rev}, by) when is_list(changes),
    do: set_fields(state, uid, changes, by)

  def apply_op(%__MODULE__{} = state, {:move, uid, to}, by) do
    cond do
      uid not in state.order ->
        {:error, {:unknown_uid, uid}}

      not valid_position?(to) or to == :end ->
        {:error, {:bad_position, to}}

      true ->
        {order, keys} = place(List.delete(state.order, uid), state.keys, uid, to)
        {:ok, mark(%{state | order: order, keys: keys}, uid, :place, by)}
    end
  end

  # A root move that holds only while the blocks it depends on stand as it
  # left them: `uid` still between `from`, and the blocks of `to` side by side
  # without it, so it goes between them. Undo and redo send it, and the
  # session applies or refuses it in one step (`:conflict`), whatever reached
  # it first. Other blocks added, removed or moved elsewhere do not matter.
  def apply_op(%__MODULE__{} = state, {:move, uid, {_, _} = to, {_, _} = from}, by) do
    rest = List.delete(state.order, uid)

    with true <- uid in state.order and neighbours(state.order, uid) == from,
         index when is_integer(index) <- gap_index(rest, to) do
      {order, keys} = place(rest, state.keys, uid, index)
      {:ok, mark(%{state | order: order, keys: keys}, uid, :place, by)}
    else
      _ -> {:error, :conflict}
    end
  end

  def apply_op(%__MODULE__{} = state, {:reorder, uids}, by) when is_list(uids) do
    order = sanitize_order(uids, state.order)
    moved = moved(state.order, order)
    {:ok, mark(%{state | order: order, keys: FractionalKey.rekey(order, state.keys)}, moved, :place, by)}
  end

  def apply_op(%__MODULE__{} = state, {:reorder_children, parent_uid, uids}, by) when is_list(uids) do
    if known?(state, parent_uid) do
      before = Map.get(state.child_order, parent_uid, [])
      order = sanitize_order(uids, before)

      state = %{
        state
        | child_order: Map.put(state.child_order, parent_uid, order),
          keys: FractionalKey.rekey(order, state.keys)
      }

      {:ok, mark(state, moved(before, order), :place, by)}
    else
      {:error, {:unknown_uid, parent_uid}}
    end
  end

  # A reorder that holds only while the children are still `expected`, in
  # one step in the session as the root move above.
  def apply_op(%__MODULE__{} = state, {:reorder_children, parent_uid, uids, expected}, by) when is_list(uids) do
    cond do
      not known?(state, parent_uid) -> {:error, {:unknown_uid, parent_uid}}
      Map.get(state.child_order, parent_uid, []) != expected -> {:error, :conflict}
      true -> apply_op(state, {:reorder_children, parent_uid, uids}, by)
    end
  end

  def apply_op(%__MODULE__{} = state, {:move_to_parent, uid, new_parent_uid, at}, by) do
    cond do
      not known?(state, uid) ->
        {:error, {:unknown_uid, uid}}

      not known?(state, new_parent_uid) ->
        {:error, {:unknown_uid, new_parent_uid}}

      uid == new_parent_uid or new_parent_uid in descendants(state, uid) ->
        {:error, {:cyclic_move, uid}}

      not valid_position?(at) ->
        {:error, {:bad_position, at}}

      true ->
        state = detach(state, uid)
        {siblings, keys} = place(Map.get(state.child_order, new_parent_uid, []), state.keys, uid, at)

        state = %{
          state
          | parents: Map.put(state.parents, uid, new_parent_uid),
            child_order: Map.put(state.child_order, new_parent_uid, siblings),
            keys: keys
        }

        {:ok, mark(state, uid, :place, by)}
    end
  end

  # One operation replaces an empty destination and updates the retained slot.
  # Its children never move, keeping their IDs, edits and snapshot ownership.
  def apply_op(%__MODULE__{} = state, {:remap_slot, uid, destination_uid, params}, by) do
    valid_destination? =
      is_nil(destination_uid) ||
        (destination_uid != uid && known?(state, destination_uid) &&
           state.parents[uid] == state.parents[destination_uid] &&
           Map.get(state.child_order, destination_uid, []) == [])

    if known?(state, uid) && Map.has_key?(state.parents, uid) && valid_destination? do
      {:ok, state} = apply_op(state, {:update, uid, params}, by)
      if destination_uid, do: apply_op(state, {:delete, destination_uid}, by), else: {:ok, state}
    else
      {:error, :invalid_slot_remap}
    end
  end

  def apply_op(%__MODULE__{} = state, {:delete, uid}, by) do
    if known?(state, uid) do
      doomed = [uid | descendants(state, uid)]
      newly_deleted = Enum.filter(doomed, &(state.statuses[&1] == :persisted))
      bin = state |> bin_snapshot(uid) |> Map.put(:by, with(%{author_id: author_id} <- by, do: author_id))

      state = detach(state, uid)

      state = %{
        state
        | parents: Map.drop(state.parents, doomed),
          child_order: Map.drop(state.child_order, doomed),
          diffs: Map.drop(state.diffs, doomed),
          statuses: Map.drop(state.statuses, doomed),
          db_ids: Map.drop(state.db_ids, doomed),
          keys: Map.drop(state.keys, doomed),
          deleted: state.deleted ++ newly_deleted,
          bins: Map.put(state.bins, uid, bin),
          authors: Map.drop(state.authors, doomed)
      }

      {:ok, mark(state, newly_deleted, :removed, by)}
    else
      {:error, {:unknown_uid, uid}}
    end
  end

  # Delete undo: a `bin_snapshot/2` taken before the delete. An op rather than
  # a direct call so it reaches the session and every other editor in order.
  def apply_op(%__MODULE__{} = state, {:restore, %{uids: [uid | _], location: _} = snapshot}, _by),
    do: restore_snapshot(state, Map.get(state.bins, uid, snapshot))

  # Applying a recovery copy replaces the field's whole state in one step.
  def apply_op(%__MODULE__{}, {:replace_state, %__MODULE__{} = state}, _by), do: {:ok, state}

  # A recovery copy (or any state built on `base`) applied to a field others
  # share: its changes are carried onto what the field holds now, so their
  # unsaved work stays (`carry/3`). Like a replaced state, it says itself whose
  # its changes are.
  def apply_op(%__MODULE__{} = state, {:carry, %__MODULE__{} = carried, %__MODULE__{} = base}, _by) do
    {state, _conflicts} = carry(carried, base, state, lists: :whole)
    {:ok, state}
  end

  def apply_op(%__MODULE__{}, op, _by), do: {:error, {:unknown_op, op}}

  @doc """
  The blocks either side of `uid` in `list`, `nil` at an end, or `nil` when
  `uid` is not in it.

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> Ops.neighbours(["a", "b", "c"], "a")
      {nil, "b"}
      iex> Ops.neighbours(["a", "b", "c"], "b")
      {"a", "c"}

  """
  @spec neighbours([uid()], uid()) :: neighbours() | nil
  def neighbours(list, uid) do
    case Enum.find_index(list, &(&1 == uid)) do
      nil -> nil
      0 -> {nil, Enum.at(list, 1)}
      index -> {Enum.at(list, index - 1), Enum.at(list, index + 1)}
    end
  end

  # Where a block goes between `prev` and `next`, while they are side by side
  defp gap_index(list, {nil, next}), do: if(List.first(list) == next, do: 0)

  defp gap_index(list, {prev, next}) do
    case Enum.find_index(list, &(&1 == prev)) do
      nil -> nil
      index -> if Enum.at(list, index + 1) == next, do: index + 1
    end
  end

  @doc """
  All known uids under `uid`, depth first.
  """
  @spec descendants(t(), uid()) :: [uid()]
  def descendants(%__MODULE__{} = state, uid) do
    children = Map.get(state.child_order, uid, [])
    Enum.flat_map(children, &[&1 | descendants(state, &1)])
  end

  @doc """
  The blocks an op names as changed.
  """
  @spec op_uids(op()) :: [uid()]
  def op_uids({kind, uid, _}) when kind in [:update, :move], do: [uid]
  def op_uids({:insert, uid, _at, _params}), do: [uid]
  def op_uids({:insert, uid, _at, _params, _authors}), do: [uid]
  def op_uids({:set_field, uid, _path, _value, _rev}), do: [uid]
  def op_uids({:set_fields, uid, _changes, _rev}), do: [uid]
  def op_uids({:insert_child, parent, uid, _at, _params}), do: [parent, uid]
  def op_uids({:insert_child, parent, uid, _at, _params, _authors}), do: [parent, uid]
  def op_uids({:move_to_parent, uid, parent, _at}), do: [uid, parent]
  def op_uids({:remap_slot, uid, _destination, _params}), do: [uid]
  def op_uids({:reorder_children, parent, _uids}), do: [parent]
  def op_uids({:move, uid, _to, _from}), do: [uid]
  def op_uids({:reorder_children, parent, _uids, _expected}), do: [parent]
  def op_uids(_op), do: []

  @doc """
  What is something else in `now` than in `before`: a block by its uid, for what is in it
  and whether it is there, and `{:place, uid}` for which block it is in and which one it
  comes after.
  """
  @spec changed(t(), t()) :: [uid() | {:place, uid()}]
  def changed(%__MODULE__{} = before, %__MODULE__{} = now) do
    placed? = before.order != now.order or before.child_order != now.child_order
    [was, is] = if placed?, do: [places(before), places(now)], else: [%{}, %{}]

    Enum.flat_map(Map.keys(Map.merge(before.statuses, now.statuses)), fn uid ->
      in_it? = before.diffs[uid] != now.diffs[uid] or before.statuses[uid] != now.statuses[uid]
      if(in_it?, do: [uid], else: []) ++ if(was[uid] != is[uid], do: [{:place, uid}], else: [])
    end)
  end

  defp places(state) do
    for {parent, uids} <- [{nil, state.order} | Map.to_list(state.child_order)],
        {uid, above} <- Enum.zip(uids, [nil | uids]),
        into: %{},
        do: {uid, {parent, above}}
  end

  @doc """
  Whether `uid` is a block the state knows about (any nesting level).
  """
  @spec known?(t(), uid()) :: boolean()
  def known?(%__MODULE__{} = state, uid), do: Map.has_key?(state.statuses, uid)

  @doc """
  The root uid of the tree `uid` belongs to (`uid` itself for roots).
  """
  @spec root_of(t(), uid()) :: uid()
  def root_of(%__MODULE__{} = state, uid) do
    case Map.get(state.parents, uid) do
      nil -> uid
      parent_uid -> root_of(state, parent_uid)
    end
  end

  # Content + structure of `uid`'s subtree: param diffs (never changesets or
  # forms), parent links and per-parent child order, plus the DFS uid order so
  # a restore can apply parents before children.
  defp subtree_snapshot(%__MODULE__{} = state, uid) do
    uids = [uid | descendants(state, uid)]

    %{
      uids: uids,
      diffs: Map.take(state.diffs, uids),
      parents: Map.take(state.parents, uids),
      child_order: Map.take(state.child_order, uids)
    }
  end

  @doc """
  A restorable-bin snapshot of `uid`'s subtree — capture BEFORE applying
  `{:delete, uid}`, restore with `restore_snapshot/2`.

  Carries the subtree's diffs and structure plus everything a delete
  destroys: whose work it holds, per-uid statuses and db ids (so a
  restored persisted block keeps matching its rows at save instead of
  re-inserting them) and the block's location — `{:root, index}` or
  `{:child, parent_uid, index}` — so the restore can reattach it where
  it was.

  Snapshots don't survive a save: the save deletes the underlying rows,
  so the captured db ids go stale (drop the bin when the store re-seeds).
  """
  @spec bin_snapshot(t(), uid()) :: map()
  def bin_snapshot(%__MODULE__{} = state, uid) do
    uids = [uid | descendants(state, uid)]

    location =
      case Map.get(state.parents, uid) do
        nil ->
          {:root, Enum.find_index(state.order, &(&1 == uid)) || length(state.order)}

        parent_uid ->
          siblings = Map.get(state.child_order, parent_uid, [])
          {:child, parent_uid, Enum.find_index(siblings, &(&1 == uid)) || length(siblings)}
      end

    state
    |> subtree_snapshot(uid)
    |> Map.merge(%{
      location: location,
      statuses: Map.take(state.statuses, uids),
      db_ids: Map.take(state.db_ids, uids),
      keys: Map.take(state.keys, uids),
      authors: Map.take(state.authors, uids)
    })
  end

  @doc """
  Undo a delete by re-applying a `bin_snapshot/2`.

  The whole subtree comes back exactly as captured — structure, diffs,
  statuses, db ids — reattached at its original (clamped) position, and its
  persisted uids leave the `deleted` list. Errors if any snapshot uid is
  already known (already restored, or resurrected by another editor) or if
  a child snapshot's parent is gone — restore newest-first and parents
  reappear before their children's snapshots apply.

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> state = Ops.new(["a", "b"])
      iex> snapshot = Ops.bin_snapshot(state, "a")
      iex> {:ok, state} = Ops.apply_op(state, {:delete, "a"})
      iex> state.deleted
      ["a"]
      iex> {:ok, restored} = Ops.apply_op(state, {:restore, snapshot})
      iex> {restored.order, restored.deleted}
      {["a", "b"], []}

  """
  @spec restore_snapshot(t(), map()) :: {:ok, t()} | {:error, term()}
  def restore_snapshot(%__MODULE__{} = state, %{uids: [uid | _] = uids, location: location} = snapshot) do
    cond do
      Enum.any?(uids, &known?(state, &1)) ->
        {:error, {:duplicate_uid, uid}}

      not location_known?(state, location) ->
        {:child, parent_uid, _} = location
        {:error, {:unknown_parent, parent_uid}}

      true ->
        state = %{
          state
          | parents: Map.merge(state.parents, snapshot.parents),
            child_order: Map.merge(state.child_order, snapshot.child_order),
            diffs: Map.merge(state.diffs, snapshot.diffs),
            statuses: Map.merge(state.statuses, snapshot.statuses),
            db_ids: Map.merge(state.db_ids, snapshot.db_ids),
            keys: Map.merge(state.keys, Map.get(snapshot, :keys, %{})),
            deleted: Enum.reject(state.deleted, &(&1 in uids)),
            bins: Map.delete(state.bins, uid),
            authors: state.authors |> Map.drop(uids) |> Map.merge(Map.get(snapshot, :authors, %{}))
        }

        {:ok, reattach(state, uid, restore_position(snapshot, uid, location))}
    end
  end

  @doc """
  The blocks somebody took out that aren't there again, for the work others had
  in them: each time one was taken out, `state` with what went put back where it
  was, whose work that held, and the account that took it out. What it was in
  can be gone too.
  """
  @spec taken_out(t()) :: [{t(), authors(), author_id :: term()}]
  def taken_out(%__MODULE__{} = state) do
    for {uid, %{authors: authors} = bin} <- state.bins, authors != %{}, not known?(state, uid) do
      {put_back(state, bin), Map.reject(authors, fn {uid, _marks} -> known?(state, uid) end), bin[:by]}
    end
  end

  defp put_back(state, %{uids: [uid | _], location: location} = bin) do
    state = %{
      state
      | parents: Map.merge(bin.parents, state.parents),
        child_order: Map.merge(bin.child_order, state.child_order),
        diffs: Map.merge(bin.diffs, state.diffs),
        statuses: Map.merge(bin.statuses, state.statuses)
    }

    case location do
      {:root, at} -> %{state | order: List.insert_at(state.order, at, uid)}
      {:child, parent, at} -> update_in(state.child_order[parent], &List.insert_at(List.wrap(&1), at, uid))
    end
  end

  defp location_known?(_state, {:root, _at}), do: true
  defp location_known?(state, {:child, parent_uid, _at}), do: known?(state, parent_uid)

  # Back between the neighbours it had (its old key), or at its old index
  # when the snapshot has no key.
  defp restore_position(snapshot, uid, location) do
    case {Map.get(snapshot, :keys, %{}), location} do
      {%{^uid => key}, {:root, _at}} -> {:root, {:key, key}}
      {%{^uid => key}, {:child, parent_uid, _at}} -> {:child, parent_uid, {:key, key}}
      _ -> location
    end
  end

  defp reattach(state, uid, {:root, at}) do
    {order, keys} = place(state.order, Map.delete(state.keys, uid), uid, at)
    %{state | order: order, keys: keys}
  end

  defp reattach(state, uid, {:child, parent_uid, at}) do
    {siblings, keys} = place(Map.get(state.child_order, parent_uid, []), Map.delete(state.keys, uid), uid, at)

    %{
      state
      | parents: Map.put(state.parents, uid, parent_uid),
        child_order: Map.put(state.child_order, parent_uid, siblings),
        keys: keys
    }
  end

  @doc """
  Materialize save-ready entry-block params for one root uid.

  The tree is authoritative: `"sequence"` comes from list position,
  `"block" -> "children"` is rebuilt recursively from `child_order` (any
  `"children"`/`"sequence"` keys inside stored diffs are discarded), db ids
  are re-attached so `cast_assoc` matches existing rows. Untouched persisted
  blocks materialize as id+sequence-only params — empty updates, no SQL. So
  does one moved from another parent, whose row the cast does not find:
  `BlockField.fill_moved/3` makes it whole.

  Returns `{:error, {:unknown_uid, uid}}` for uids outside `order`.
  """
  @spec materialize_root(t(), uid()) :: {:ok, params()} | {:error, term()}
  def materialize_root(%__MODULE__{} = state, uid) do
    if uid in state.order do
      diff = Map.get(state.diffs, uid, %{})
      {entry_block_id, block_id} = Map.get(state.db_ids, uid, {nil, nil})
      index = Enum.find_index(state.order, &(&1 == uid))

      block_params =
        diff
        |> Map.get("block", %{})
        |> materialize_block(state, uid, block_id)
        # root block rows carry the same sequence stamp as their join row
        |> Map.put("sequence", index)

      params =
        diff
        |> Map.put("sequence", index)
        |> Map.put("block", block_params)
        |> put_new_id(entry_block_id)

      {:ok, params}
    else
      {:error, {:unknown_uid, uid}}
    end
  end

  @doc """
  Materialize block-shaped params for one CHILD uid, subtree included.

  The child equivalent of `materialize_root/2`. Used by a move to another
  parent, which has to show the child there: the store is the only place that
  holds the child's *current* content, since the source parent only ever keeps
  a mount-time seed form (`@children_forms`) and the child's own
  live_component is destroyed by the move (its id embeds the parent's id, so a
  new parent means a new CID).

  Returns `{:error, {:unknown_uid, uid}}` for uids the store doesn't know,
  and for roots — those go through `materialize_root/2`.
  """
  @spec materialize_child(t(), uid()) :: {:ok, params()} | {:error, term()}
  def materialize_child(%__MODULE__{} = state, uid) do
    if known?(state, uid) and uid not in state.order do
      {_entry_block_id, block_id} = Map.get(state.db_ids, uid, {nil, nil})

      params =
        state.diffs
        |> Map.get(uid, %{})
        |> materialize_block(state, uid, block_id)

      {:ok, params}
    else
      {:error, {:unknown_uid, uid}}
    end
  end

  defp materialize_block(block_diff, state, uid, block_id) do
    children =
      state.child_order
      |> Map.get(uid, [])
      |> Enum.with_index()
      |> Enum.map(fn {child_uid, idx} ->
        {_, child_block_id} = Map.get(state.db_ids, child_uid, {nil, nil})

        state.diffs
        |> Map.get(child_uid, %{})
        |> materialize_block(state, child_uid, child_block_id)
        |> Map.put("sequence", idx)
        |> Map.put("uid", child_uid)
      end)

    block_diff
    |> Map.put("uid", uid)
    # editor-stamped render artifacts must not dirty block rows at save
    |> Map.drop(["sequence", "rendered_html", "rendered_at"])
    |> put_children(children)
    |> put_new_id(block_id)
  end

  @doc """
  `params` of a block, as they are cast over the row `block`, with the ids its rows
  are saved under. A row goes by its name (`identity/2`), and the ones of a block that
  was written anew have other ids by then.
  """
  @spec with_saved_ids(params(), struct() | nil) :: params()
  def with_saved_ids(params, nil), do: params

  def with_saved_ids(params, block) do
    Enum.reduce(@row_lists, params, fn {key, _field}, params ->
      with [_ | _] = rows <- params[key],
           [_ | _] = saved <- Map.get(block, String.to_existing_atom(key)),
           do: %{params | key => rows |> Enum.zip(saved_rows(rows, saved, key)) |> Enum.flat_map(&saved_under(&1, key))},
           else: (_ -> params)
    end)
  end

  @doc """
  `op`, made in the form of a block that has moved, with the IDs its rows are saved under in
  `block`: they are new ones in that form, and an ID in an op says that a row is saved.
  """
  @spec with_ids_of(op(), struct()) :: op()
  def with_ids_of({:set_field, uid, path, value, rev}, block) do
    {path, value} = ids_of({path, value}, block)
    {:set_field, uid, path, value, rev}
  end

  def with_ids_of({:set_fields, uid, changes, rev}, block),
    do: {:set_fields, uid, Enum.map(changes, &ids_of(&1, block)), rev}

  def with_ids_of(op, _block), do: op

  defp ids_of({[{:at, key, identity, names} | rest], value}, block) when key in ~w(refs vars table_rows),
    do: {[{:at, key, identity, put_ids(names, block, key)} | rest], value}

  defp ids_of({[key], {:list, before, after_list}}, block) when key in ~w(refs vars table_rows),
    do: {[key], {:list, put_ids(before, block, key), put_ids(after_list, block, key)}}

  defp ids_of(change, _block), do: change

  defp put_ids(rows, block, key) do
    for {row, saved} <- Enum.zip(rows, saved_rows(rows, Map.get(block, String.to_existing_atom(key)), key)),
        do: if(saved, do: row |> Map.put("id", saved.id) |> with_saved_ids(saved), else: row)
  end

  @doc """
  Which of `saved` each of `rows`, the params of the list `key`, is, or nil: the one with
  its ID, else the one of its name. One that is some row's isn't another's too.
  """
  @spec saved_rows([params()], [struct()], String.t()) :: [struct() | nil]
  def saved_rows(rows, saved, key) do
    saved = Enum.filter(saved, & &1.id)
    by_id = Map.new(saved, &{to_string(&1.id), &1})
    by_name = Map.new(Enum.zip(for(name <- saved_names(saved, key), do: row_key(name, key)), saved))
    found = for row <- rows, do: by_id[to_string(row["id"] || row["twin_id"])]

    {found, _taken} =
      Enum.map_reduce(Enum.zip(rows, found), MapSet.new(found), fn {row, one}, taken ->
        named = one || by_name[row_key(row, key)]
        if one || named not in taken, do: {named, MapSet.put(taken, named)}, else: {nil, taken}
      end)

    found
  end

  # One that says nothing but which it is, and isn't there, is gone
  defp saved_under({row, nil}, key), do: if(Map.keys(row) -- Map.keys(identity_only(row, key)) == [], do: [], else: [row])

  defp saved_under({row, saved}, key) do
    row = row |> Map.put("id", saved.id) |> with_saved_ids(saved)
    [if(key == "vars" and VarGuard.redefined?(row, saved), do: Map.put(row, "reset", true), else: row)]
  end

  # ALWAYS emit "children" — the tree is authoritative, including emptiness
  # (`from_entry_blocks`/insert registration know every child). Dropping the
  # key when empty would silently keep rows alive: deleting a parent's last
  # child would never persist, and a child moved to another parent would stay
  # (duplicated) under the old one. An empty list over loaded-empty data is a no-op cast.
  defp put_children(params, children), do: Map.put(params, "children", children)

  # A diff can carry `"id" => nil` (the snapshot of a block that was new when
  # it was taken, replayed after a save gave it a row): the row's id wins.
  defp put_new_id(params, nil), do: params

  defp put_new_id(params, id) do
    case params do
      %{"id" => existing} when existing not in [nil, ""] -> params
      _ -> Map.put(params, "id", id)
    end
  end

  @doc """
  Convert a changeset's changes into a string-keyed params map, recursively.

  This is the diff format stored per uid: only changed fields appear
  (`cast/4` skips absent keys, so re-casting the diff over persisted data
  reproduces the changeset cheaply). Nested assoc/embed changesets become
  nested maps/lists; children marked `:replace`/`:delete` are dropped —
  re-casting the remaining list expresses the removal. Each nested child
  carries its primary key (taken from `data` when set), so `cast_assoc`
  matches existing rows instead of replace+insert.

  Non-changeset values (scalars, but also structs placed with `put_change`)
  pass through untouched — materialization decides how to apply them.

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> cs = Ecto.Changeset.change(%Brando.Content.Block{}, %{uid: "abc"})
      iex> Ops.changes_to_params(cs)
      %{"uid" => "abc"}

  """
  @spec changes_to_params(Changeset.t()) :: params()
  def changes_to_params(%Changeset{} = changeset) do
    Enum.reduce(changeset.changes, %{}, fn {field, value}, acc ->
      case change_value(value) do
        :drop -> acc
        converted -> Map.put(acc, to_string(field), converted)
      end
    end)
    |> name_twins(changeset.data)
    |> Params.preserve_invalid(changeset)
  end

  @doc """
  The right diff for a block form's changeset: persisted records diff by
  changes (`changes_to_params/1`), NEW records snapshot their full applied
  state (`snapshot_params/1`).

  New-record changesets get their content from pre-populated `data`
  (`build_block/5` and friends), so a changes-only diff would silently drop
  `module_id`, vars, refs — everything the builder set as data.
  """
  @spec block_diff_params(Changeset.t()) :: params()
  def block_diff_params(%Changeset{data: %{id: nil}} = changeset), do: snapshot_params(changeset)
  def block_diff_params(%Changeset{} = changeset), do: changes_to_params(changeset)

  @doc """
  Params for a saved child block moved to another parent, from its full
  snapshot (`snapshot_params/1`).

  Under its new parent the block is a new row (`cast_assoc` does not take a
  child's id), so it has to carry everything it holds, not only what
  changed, and none of the old rows' ids: its refs, vars, table rows,
  identifiers and children come along as new rows. A ref's gallery stays
  the same gallery (`gallery_id`): the old ref goes with the old row. A
  gallery with unsaved changes (its ref's uid in `changed_galleries`) can
  only bring them as a new gallery; the saved one is left unused.
  """
  @spec moved_params(params(), MapSet.t()) :: params()
  def moved_params(%{} = block, changed_galleries \\ MapSet.new()) do
    block
    |> Map.drop(["id", "parent_id"])
    |> update_rows("refs", &(&1 |> keep_gallery(changed_galleries) |> Map.drop(["id", "block_id"])))
    |> update_rows("vars", &moved_var/1)
    |> update_rows("table_rows", fn row ->
      row
      |> Map.drop(["id", "block_id"])
      |> update_rows("vars", &moved_var/1)
    end)
    |> update_rows("block_identifiers", &Map.drop(&1, ["id", "block_id"]))
    |> update_rows("children", &moved_params(&1, changed_galleries))
  end

  defp moved_var(var), do: Map.drop(var, ["id", "block_id", "table_row_id"])

  defp update_rows(params, key, fun) do
    case params do
      %{^key => rows} when is_list(rows) -> Map.put(params, key, Enum.map(rows, &if(is_map(&1), do: fun.(&1), else: &1)))
      _ -> params
    end
  end

  defp keep_gallery(%{"gallery" => %{"id" => id} = gallery} = ref, changed) when id not in [nil, ""] do
    if MapSet.member?(changed, ref["uid"]) do
      gallery = gallery |> Map.delete("id") |> update_rows("gallery_objects", &Map.drop(&1, ["id", "gallery_id"]))
      Map.put(ref, "gallery", gallery)
    else
      ref |> Map.delete("gallery") |> Map.put("gallery_id", id)
    end
  end

  # Taken away since it was saved: the ref's id for it goes with it
  defp keep_gallery(%{"gallery_id" => id} = ref, changed) when id not in [nil, ""],
    do: if(MapSet.member?(changed, ref["uid"]), do: %{ref | "gallery_id" => nil}, else: ref)

  defp keep_gallery(ref, _changed), do: ref

  @doc """
  Full castable params snapshot of a changeset's applied state.
  """
  @spec snapshot_params(Changeset.t()) :: params()
  def snapshot_params(%Changeset{} = changeset) do
    params = changeset |> Changeset.apply_changes() |> struct_to_params() |> name_twins(changeset.data)
    Params.preserve_invalid_tree(params, changeset)
  end

  @doc """
  What `source`, a block as a changeset, a struct or params, holds, as the store
  has it: with a name for each row, picture and caption that was stored without
  one, as the changes to them have (`identity/2`). A snapshot leaves those out
  (`Params.snapshot/1`).
  """
  @spec snapshot(Changeset.t() | map()) :: params()
  def snapshot(source) do
    # What a caption is for is given with its name, as an atom
    source |> Params.snapshot() |> with_names() |> Params.snapshot()
  end

  defp with_names(%{} = params) when not is_struct(params) do
    params = Map.new(params, fn {key, value} -> {key, with_names(value)} end)

    case params do
      %{"gallery_objects" => [_ | _] = objects} ->
        %{params | "gallery_objects" => Enum.map(objects, &put_name(&1, "uid", GalleryObject.name(&1)))}

      %{"table_rows" => [_ | _] = rows} ->
        name_twins(%{params | "table_rows" => Enum.map(rows, &put_name(&1, "sync_uid", TableRow.name(&1)))})

      _ ->
        params |> name_twins() |> GalleryObjectOverride.name_overrides()
    end
  end

  defp with_names(rows) when is_list(rows), do: Enum.map(rows, &with_names/1)
  defp with_names(value), do: value

  defp put_name(row, _field, nil), do: row
  defp put_name(row, field, name), do: Map.put(row, field, name)

  defp name_twins(params) do
    for key <- ~w(vars table_rows), [_ | _] = rows <- [params[key]], reduce: params do
      params -> %{params | key => mark_twins(rows, key)}
    end
  end

  # The one that is left goes on as it was named when `data`, a block's, has both. So do
  # those in the blocks in it.
  defp name_twins(%{"block" => %{} = block} = params, %{block: %{} = data}),
    do: %{params | "block" => name_twins(block, data)}

  defp name_twins(params, data) do
    for key <- ~w(vars table_rows children),
        [_ | _] = rows <- [params[key]],
        [_ | _] = saved <- [Map.get(data, String.to_existing_atom(key))],
        reduce: params,
        do: (params -> %{params | key => name_twins(rows, saved, key)})
  end

  defp name_twins(blocks, saved, "children") do
    saved = Map.new(saved, &{&1.uid, &1})
    for block <- blocks, do: if(one = saved[block["uid"]], do: name_twins(block, one), else: block)
  end

  defp name_twins(rows, saved, key), do: mark_twins(rows, key, saved |> stored_names(key) |> twins(key))

  @doc "The params of `block` alone, saved or applied, without the blocks under it."
  @spec block_params(struct()) :: params()
  def block_params(%Brando.Content.Block{} = block), do: block |> data_without_children() |> struct_to_params()

  # Schema fields (embeds included) + the owned assoc trees. Media belongs_to
  # associations stay out — `image_id`/`video_id`/`file_id` cover them, because
  # those rows exist in the library before a ref ever points at one.
  #
  # `:gallery` is the exception, and it has to be here. A gallery has no
  # independent existence: `Ref.ref_changeset/3` `cast_assoc`s it, so a gallery
  # picked or uploaded into a ref is *created by the save*. Leaving it out of
  # the snapshot meant a new (never-saved) block lost its gallery entirely —
  # its `gallery_id` is still nil at that point, so the FK covered nothing.
  # A persisted block was unaffected: `changes_to_params/1` ships changes, and
  # `:gallery` is one. `:gallery_objects` rides along for the same reason —
  # without it the gallery would save as an empty one.
  #
  # A variable's gallery is written when it is picked, and the variable's cast
  # takes its id alone (`Brando.Content.Block.var_changeset/4`).
  @snapshot_assocs [
    :block,
    :children,
    :vars,
    :refs,
    :table_rows,
    :block_identifiers,
    :gallery,
    :gallery_objects
  ]

  @doc "A row of a block (a ref, a variable, a table row) as params, as `block_params/1` has it."
  @spec row_params(struct()) :: params()
  def row_params(row), do: struct_to_params(row)

  @doc "The caption of a picture, as it is before anybody writes in it."
  @spec empty_caption(params()) :: params()
  def empty_caption(caption),
    do: %GalleryObjectOverride{} |> row_params() |> Map.merge(GalleryObjectOverride.of(caption))

  # A gallery's captions have been stored without a name, which every change to one has
  defp struct_to_params(%Ref{} = ref),
    do: ref |> fields_to_params() |> GalleryObjectOverride.name_overrides()

  # Nor has a picture that was stored before pictures had names
  defp struct_to_params(%GalleryObject{} = object), do: object |> GalleryObject.named() |> fields_to_params()
  defp struct_to_params(%TableRow{} = row), do: fields_to_params(%{row | sync_uid: TableRow.name(row)})
  defp struct_to_params(struct), do: fields_to_params(struct)

  defp fields_to_params(%mod{} = struct) do
    field_params =
      Map.new(mod.__schema__(:fields), fn field ->
        {to_string(field), struct |> Map.get(field) |> change_value()}
      end)

    field_params =
      if mod == Brando.Content.Block && struct.slot_remap,
        do: Map.put(field_params, "slot_remap", struct.slot_remap),
        else: field_params

    mod.__schema__(:associations)
    |> Enum.filter(&(&1 in @snapshot_assocs and not (mod == Var and &1 == :gallery)))
    |> Enum.reduce(field_params, fn assoc, acc ->
      case Map.get(struct, assoc) do
        %Ecto.Association.NotLoaded{} ->
          acc

        # A cleared association is expressed by its FK going nil, which the
        # field params already carry — emitting the assoc as nil as well would
        # take the FK's place below and say nothing.
        nil ->
          acc

        value ->
          put_assoc_param(acc, struct, mod, assoc, value)
      end
    end)
    |> name_twins()
  end

  defp put_assoc_param(params, struct, mod, assoc, value) do
    if stale_owner?(struct, mod, assoc, value),
      do: params,
      else: params |> drop_owner_key(mod, assoc) |> Map.put(to_string(assoc), change_value(value))
  end

  # A belongs_to still loaded from the row while its FK was changed (another
  # gallery picked for a saved ref): the FK says what it is now.
  defp stale_owner?(struct, mod, assoc, %{id: id}) when not is_nil(id) do
    case mod.__schema__(:association, assoc) do
      %Ecto.Association.BelongsTo{owner_key: owner_key} -> Map.get(struct, owner_key) != id
      _ -> false
    end
  end

  defp stale_owner?(_struct, _mod, _assoc, _value), do: false

  # `cast_assoc` writes the foreign key itself, and Ecto refuses to accept both
  # at once — "cannot change belongs_to association `gallery` because there is
  # already a change setting its foreign key `gallery_id`". So an emitted
  # belongs_to takes its FK's place in the params rather than sitting beside it.
  defp drop_owner_key(params, mod, assoc) do
    case mod.__schema__(:association, assoc) do
      %Ecto.Association.BelongsTo{owner_key: owner_key} -> Map.delete(params, to_string(owner_key))
      _ -> params
    end
  end

  ## Sessions and replicas

  @doc """
  What a base state says about the database rows it was loaded from: the
  structure and the db ids, nothing else.

  Two editors that loaded the same rows get equal signatures, so the edit
  session uses this to tell whether a joining editor's rows are the ones its
  own state was built on.
  """
  @spec signature(t()) :: term()
  def signature(%__MODULE__{} = state), do: {state.order, state.parents, state.child_order, state.db_ids}

  @doc """
  Whether `state` holds nothing that differs from `base`: no diffs, no
  inserted or deleted blocks and the same structure.
  """
  @spec pristine?(t(), t()) :: boolean()
  def pristine?(%__MODULE__{} = state, %__MODULE__{} = base) do
    state.deleted == [] and Enum.all?(state.diffs, fn {_uid, diff} -> diff == %{} end) and
      signature(state) == signature(base) and state.statuses == base.statuses
  end

  @doc """
  The roots whose mounted forms no longer show `after` correctly, given that
  they showed `before`: roots present in both whose subtree's diffs,
  structure, statuses or db ids changed. Roots that appeared or disappeared
  are not included; the caller handles them from `order`.

  `uids` narrows the comparison to the blocks an op names, when known.
  """
  @spec changed_roots(t(), t(), [uid()] | :all) :: [uid()]
  def changed_roots(%__MODULE__{} = before, %__MODULE__{} = after_state, uids \\ :all) do
    candidates =
      case uids do
        :all -> after_state.order
        uids -> uids |> Enum.filter(&known?(after_state, &1)) |> Enum.map(&root_of(after_state, &1)) |> Enum.uniq()
      end

    Enum.filter(candidates, fn root ->
      root in before.order and subtree_view(before, root) != subtree_view(after_state, root)
    end)
  end

  defp subtree_view(state, root) do
    uids = [root | descendants(state, root)]

    {uids, Map.take(state.diffs, uids), Map.take(state.child_order, uids), Map.take(state.statuses, uids),
     Map.take(state.db_ids, uids)}
  end

  @doc """
  Carry the unsaved work in `state` onto `new_base`, the rows as someone
  else just saved them (an Assistant proposal, an activated revision, a save
  made outside the session).

  `state` was built on `old_base`. What the editors did since is expressed
  again as ordinary ops against the new rows: their deletes, their new
  blocks (with whole subtrees), their field changes and, if they moved
  blocks, their order. Blocks the other writer added keep their place
  among their neighbours. Field changes merge as diffs do: an editor's
  changed fields win, fields they did not touch take the new values.

  When `new_base` is live state rather than rows, a block's diff merges
  with the one held there: the target's other fields stay. Its lists of rows,
  and those below them, merge by row, keeping each side's additions, removals
  and changes (`carry_list/4`). With `lists: :merge` (a rejoin,
  `Brando.EditSession.Data`) the table rows that one side removed go from the
  other's lists first. With `lists: :whole` the carried side's lists are the ones
  there are (a recovery copy).

  Returns `{state, conflicts}`. A conflict is unsaved work on a block the
  other writer deleted; it cannot be replayed onto rows that no longer
  exist, so it is reported (the editor's recovery copy keeps it). Unsaved
  work in a row the other writer removed goes to `row_bins`.
  """
  @spec carry(t(), t(), t(), keyword()) :: {t(), [uid()]}
  def carry(%__MODULE__{} = state, %__MODULE__{} = old_base, %__MODULE__{} = new_base, opts \\ []) do
    lists = Keyword.get(opts, :lists, :carried)
    rows = Keyword.get(opts, :rows, new_base)
    # Table rows one side removed go from the other's lists. A recovery copy
    # brings back the ones it holds.
    {removed_here, removed_there} = if lists == :merge, do: {state.removed_rows, new_base.removed_rows}, else: {%{}, %{}}
    new_base = drop_table_rows(new_base, removed_here)
    held = state
    state = state |> drop_table_rows(removed_there) |> drop_table_rows(rows_gone(old_base, rows))
    acc = {adopt_keys(new_base, state), []}
    acc = state |> inserted_tops() |> Enum.reduce(acc, &carry_insert(&1, &2, state))

    acc =
      state.diffs
      |> Enum.filter(fn {uid, diff} -> diff != %{} and state.statuses[uid] == :persisted end)
      |> Enum.sort_by(fn {uid, _} -> depth(state, uid) end)
      |> Enum.reduce(acc, &carry_update(&1, &2, lists, old_base, rows))

    acc = state |> moved_children(old_base) |> Enum.reduce(acc, &carry_move(&1, &2, state))
    # A deletion takes what is in a block with it, and not what was moved out before
    acc = state.deleted |> Enum.reject(&nobodys?(state, &1, :removed)) |> Enum.reduce(acc, &carry_delete/2)

    {carried, conflicts} = acc
    carried = carry_order(carried, state, old_base, new_base)

    %{removed_rows: removed_rows} = keep_removed_rows(%{carried | row_order: rows.row_order}, state, old_base)

    carried = carry_authors(keep_bins(%{carried | removed_rows: removed_rows}, state), state, new_base)
    {carry_row_bins(carried, held, lists), Enum.reverse(conflicts)}
  end

  @doc """
  `state` with what `was` has of the blocks that somebody took out, for whoever brings them
  back, and for the ones who had work in them (`taken_out/1`).
  """
  @spec keep_bins(t(), t()) :: t()
  def keep_bins(%__MODULE__{} = state, %__MODULE__{bins: bins}),
    do: %{state | bins: Map.merge(state.bins, Map.reject(bins, fn {uid, _} -> known?(state, uid) end))}

  # Rows somebody else has written are without the ones that are gone from them
  defp carry_row_bins(carried, held, :carried) do
    for({uid, diff} <- held.diffs, known?(carried, uid), reduce: %{carried | row_bins: held.row_bins}) do
      carried -> bin_rows(carried, uid, diff, marks(held, uid), %{author_id: nil})
    end
    |> then(&rows_written(%{&1 | row_bins: %{}}, &1))
  end

  defp carry_row_bins(carried, held, _lists),
    do: %{
      carried
      | row_bins: Map.merge(held.row_bins, carried.row_bins, fn _uid, one, other -> Map.merge(one, other) end)
    }

  # That a new block took the place of a stored one (`put_sources/2`) is done again with the
  # block, on the rows there are then
  defp nobodys?(state, uid, part), do: state.synced? and not is_map_key(marks(state, uid), part)

  # Persisted blocks the editors moved to another parent.
  defp moved_children(state, old_base) do
    state.parents
    |> Enum.filter(fn {uid, parent} ->
      state.statuses[uid] == :persisted and Map.has_key?(old_base.statuses, uid) and old_base.parents[uid] != parent and
        not nobodys?(state, uid, :place)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort_by(&depth(state, &1))
  end

  defp carry_move(uid, {acc, conflicts}, state) do
    parent = state.parents[uid]

    case known?(acc, uid) and known?(acc, parent) and apply_op(acc, {:move_to_parent, uid, parent, :end}) do
      {:ok, acc} -> {acc, conflicts}
      _ -> {acc, [uid | conflicts]}
    end
  end

  defp carry_delete(uid, {acc, conflicts}) do
    if known?(acc, uid), do: {carry_apply(acc, {:delete, uid}), conflicts}, else: {acc, conflicts}
  end

  defp carry_apply(acc, op) do
    case apply_op(acc, op) do
      {:ok, acc} -> acc
      {:error, _reason} -> acc
    end
  end

  @doc """
  The top of every subtree an editor added: an inserted block whose parent
  (if any) is not itself inserted. Its descendants travel inside it.
  """
  @spec inserted_tops(t()) :: [uid()]
  def inserted_tops(state) do
    roots = Enum.filter(state.order, &(state.statuses[&1] == :inserted))

    children =
      state.parents
      |> Enum.filter(fn {uid, parent} -> state.statuses[uid] == :inserted and state.statuses[parent] != :inserted end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort_by(&depth(state, &1))

    roots ++ children
  end

  defp carry_insert(uid, {acc, conflicts}, state) do
    cond do
      known?(acc, uid) ->
        {acc, conflicts}

      uid in state.order ->
        {:ok, params} = materialize_root(state, uid)
        params = params |> Map.delete("sequence") |> Map.update!("block", &without_moved(&1, state))
        {carry_apply(acc, {:insert, uid, :end, params}), conflicts}

      known?(acc, state.parents[uid]) ->
        {:ok, params} = materialize_child(state, uid)
        params = without_moved(params, state)
        at = state.child_order |> Map.get(state.parents[uid], []) |> Enum.find_index(&(&1 == uid))
        {carry_apply(acc, {:insert_child, state.parents[uid], uid, at || :end, params}), conflicts}

      true ->
        {acc, [uid | conflicts]}
    end
  end

  # A saved block moved into a new one is there already: its changes are
  # carried as any saved block's, and then its move (`carry_move/3`).
  defp without_moved(params, state) do
    Map.update(params, "children", [], fn children ->
      children |> Enum.reject(&(state.statuses[&1["uid"]] == :persisted)) |> Enum.map(&without_moved(&1, state))
    end)
  end

  defp carry_update({uid, diff}, {acc, conflicts}, lists, old_base, rows) do
    if known?(acc, uid) do
      # Rows just loaded hold no diff, but live session state can (a
      # rejoin, a recovery copy), so the diff is merged with the one held
      # there. An `:update` replaces a root's diff and merges a child's onto
      # its own, which the merged diff already holds.
      now = Map.get(acc.diffs, uid, %{})
      saved = for rows <- [old_base, rows], do: saved_row_lists(rows, uid)
      saved = if uid in acc.order, do: Enum.map(saved, &%{"block" => &1}), else: saved
      diff = if lists == :whole, do: deep_merge_params(now, diff), else: carry_merge(now, diff, List.to_tuple(saved))
      {carry_apply(acc, {:update, uid, diff}), conflicts}
    else
      {acc, [uid | conflicts]}
    end
  end

  # Whose work the carried state holds: the author of a value goes with it. The
  # carried side's values win, also those its editor didn't change, so what the
  # target's editors changed there is gone with its author.
  defp carry_authors(carried, state, new_base) do
    [state.authors, carried.authors]
    |> Enum.flat_map(&Map.keys/1)
    |> Enum.uniq()
    |> Enum.reduce(%{carried | authors: %{}}, fn uid, acc ->
      put_marks(acc, uid, carried_marks(carried, uid, state, new_base))
    end)
  end

  defp carried_marks(carried, uid, state, new_base) do
    {theirs, here} = {marks(state, uid), marks(carried, uid)}

    cond do
      not known?(carried, uid) ->
        removal_marks(carried, uid, Map.merge(here, theirs))

      state.statuses[uid] != :inserted ->
        diff = Map.get(state.diffs, uid, %{})
        here |> carried_changes(theirs, &(fetch_part(diff, &1) != :error)) |> only_held(Map.get(carried.diffs, uid, %{}))

      # a new block both have is the target's (`carry_insert/3`)
      known?(new_base, uid) ->
        here

      true ->
        theirs
    end
  end

  # `sets?`: whether the carried block's diff has a part
  defp carried_changes(here, theirs, sets?) do
    here
    |> Map.reject(fn {part, _} -> is_list(part) and not is_map_key(theirs, part) and sets?.(part) end)
    |> Map.merge(theirs)
    |> Map.delete(:removed)
  end

  defp removal_marks(state, uid, marks), do: if(uid in state.deleted, do: Map.take(marks, [:removed]), else: %{})

  # A rejoiner's diff onto the diff the session holds for the block. The
  # fields the rejoiner's diff has win; the session's other fields stay.
  # The block's lists of rows (refs, vars, table rows) merge by row
  # (`carry_list/4`), because a diff holds a whole list as its editor had
  # it: a cell edit names its row in the list as it was then.
  #
  # Both sides were built on the same rows, which hold no diff, so a field
  # the rejoiner's diff lacks is one its editor did not change: the
  # session's value stays. (An editor who set a field back to its saved
  # value with a whole-form `:update` sends no key for it, which reads the
  # same.)
  #
  # `saved` is what names the rows that are saved there (`saved_row_lists/2`), or nil:
  # the ones the rejoiner's were, and the ones there are. A list the rejoiner's diff has
  # and the session's lacks is the latter, in their order: rows saved while the rejoiner
  # was away are among them, and its list would drop them.
  defp carry_merge(now, value, saved)
       when is_map(now) and is_map(value) and not is_struct(now) and not is_struct(value) do
    Enum.reduce(value, now, fn {key, value}, now ->
      {_was, is} = saved = saved_in(saved, &as_map(&1)[key])

      case now do
        %{^key => there} -> Map.put(now, key, carry_value(key, there, value, saved))
        _ when is_list(is) -> Map.put(now, key, carry_value(key, Enum.map(is, &identity_only(&1, key)), value, saved))
        _ when is_map(is) -> Map.put(now, key, carry_value(key, %{}, value, saved))
        _ -> Map.put(now, key, value)
      end
    end)
  end

  defp carry_merge(_now, value, _saved), do: value

  defp carry_value(_key, now, {:merge, _} = value, _saved), do: combine_metas(now, value)
  defp carry_value(key, now, value, saved) when is_list(now) and is_list(value), do: carry_list(key, now, value, saved)
  defp carry_value(_key, now, value, saved), do: carry_merge(now, value, saved)

  defp saved_in({was, is}, fun), do: {fun.(was), fun.(is)}

  # What names the block's saved rows, by relation, when the state has them
  # (`keep_rows/2`).
  defp saved_row_lists(%__MODULE__{} = rows, uid), do: Map.get(rows.row_order, uid, %{})

  # `current` is the session's list, `carried` the rejoiner's. Both were
  # built on the same rows, and every saved row has an id. Neither holds
  # the saved rows, so a row one side changed cannot be told from one it
  # left as it was (a list op leaves every row whole, a reorder gives each
  # a new sequence): a saved row stays when both lists have it, and a
  # saved row either side removed is removed, as a list op's removal is
  # (`merge_list/4`). A row with no id is new: each side's stay. A row both
  # have merges field by field, the rejoiner's fields winning. Items that
  # cannot be named are set whole, as the rejoiner has them.
  #
  # A saved row the rejoiner's own rows did not have (`was`) was saved while it was
  # away: it stays.
  defp carry_list(key, current, carried, {was, is}) do
    # One of two alike goes on by its ID where the other one is gone. One that has another
    # key since does not: whose work is in it is told by its name.
    by_id = for row <- current ++ carried, saved_row?(row), put_twin(row, key) == row, do: row["id"]
    [current, carried, was] = for rows <- [current, carried, was], do: rows && mark_twins(rows, key, by_id)
    [named, carried_named] = for rows <- [current, carried], do: Enum.map(rows, &row_key(&1, key))

    if :none in named or :none in carried_named or repeated?(named) or repeated?(carried_named),
      do: carried,
      else: merge_rows(key, Enum.zip(named, current), Enum.zip(carried_named, carried), {was, is})
  end

  defp merge_rows(key, current, carried, {was, _is} = saved) do
    current_by = Map.new(current)
    rows = Map.new(carried ++ current)
    known = known_names(was, carried ++ current, key)
    before = for name <- known, row = rows[name], do: identity_only(row, key)
    gone? = &(not is_map_key(current_by, &1) and (&1 in known or saved_row?(rows[&1])))

    # The rejoiner's saved rows the session no longer has are left out; the
    # session's saved rows the rejoiner lacks are in `before`, so they stay
    # out too; the new rows of both come through.
    after_list = for {name, row} <- carried, not gone?.(name), do: row
    current = Enum.map(current, &elem(&1, 1))
    saved_by = saved_in(saved, &first_by_key(&1 || [], key))

    for item <- merge_list(before, after_list, one_ref_per_name(before, after_list, current, key), key) do
      name = row_key(item, key)
      carry_row(key, current_by[name], item, saved_in(saved_by, & &1[name]))
    end
  end

  # In the order the rejoiner found them in, if that is known. In the form of a block that
  # has moved a saved row has no ID.
  defp known_names(nil, rows, _key), do: for({name, row} <- rows, saved_row?(row), uniq: true, do: name)
  defp known_names(was, _rows, key), do: Enum.map(was, &row_key(&1, key))

  defp carry_row(_key, nil, item, _saved), do: item
  defp carry_row("refs", now, item, saved), do: now |> carry_merge(item, saved) |> follow_gallery(item, saved)
  defp carry_row(_key, now, item, saved), do: carry_merge(now, item, saved)

  # The captions in `ref`, which has become `merged`, go with the pictures that another
  # write has taken out of the gallery or moved in it
  defp follow_gallery(
         %{"data" => %{"data" => %{"gallery_object_overrides" => [_ | _] = captions}}} = merged,
         ref,
         {%{"gallery" => %{"gallery_objects" => was}}, %{"gallery" => %{"gallery_objects" => is}}}
       ) do
    media = for picture <- was ++ is, into: %{}, do: {picture["uid"], GalleryObjectOverride.object_key(picture)}
    pictures = &(get_in(&1, ["gallery", "gallery_objects"]) || &2)

    [before, there] =
      for pictures <- [pictures.(ref, was), pictures.(merged, is)] do
        for %{"uid" => uid} = one <- pictures, do: {uid, media[uid] || GalleryObjectOverride.object_key(one)}
      end

    captions = GalleryObjectOverride.follow_objects(captions, before, there)
    put_in(merged, ["data", "data", "gallery_object_overrides"], captions)
  end

  defp follow_gallery(merged, _ref, _saved), do: merged

  @doc """
  What `Brando.EditSession.Data` logs of a rejoin (`carried`) to replay
  onto rows a save in flight writes, given the session's state before the
  rejoin (`now`) and what the rejoin made of it (`merged`).

  Replayed as it was, a list in `carried` would leave out rows the merge
  kept; the save writes them, and the next save would delete them. So each
  list holds the merged rows in the merged order: the rejoiner's rows as
  it had them, the others by their identity alone, which carries no change.
  A table row the session had as well holds what the merge changed in it:
  the save read the rest.
  """
  @spec rejoin_log(t(), t(), t()) :: t()
  def rejoin_log(%__MODULE__{} = carried, %__MODULE__{} = now, %__MODULE__{} = merged) do
    diffs =
      Map.new(carried.diffs, fn {uid, diff} ->
        merged_diff = Map.get(merged.diffs, uid, %{})
        root? = uid in carried.order
        now_diff = Map.get(now.diffs, uid, %{})

        logged =
          if root?,
            do: Map.update(diff, "block", %{}, &log_lists(&1, Map.get(merged_diff, "block", %{}))),
            else: log_lists(diff, merged_diff)

        {uid, log_changed_rows(logged, table_rows(now_diff, root?), table_rows(merged_diff, root?), root?)}
      end)

    %{carried | diffs: diffs}
  end

  defp log_lists(%{} = diff, %{} = merged) when not is_struct(diff) and not is_struct(merged) do
    Map.new(diff, fn
      {key, list} when is_list(list) -> {key, log_list(key, list, merged[key])}
      {key, %{} = map} -> {key, log_lists(map, Map.get(merged, key))}
      pair -> pair
    end)
  end

  defp log_lists(diff, _merged), do: diff

  # The merged rows in the merged order: the rejoiner's own as it had them
  # (with the lists inside them built the same way), the others by their
  # identity alone.
  defp log_list(key, carried, merged) when is_list(merged) do
    own = carried |> Enum.reject(&(row_key(&1, key) == :none)) |> Map.new(&{row_key(&1, key), &1})

    if Enum.any?(merged, &(row_key(&1, key) == :none)) or repeated_keys?(carried, key) or repeated_keys?(merged, key),
      do: carried,
      else: Enum.map(merged, &log_row(Map.fetch(own, row_key(&1, key)), &1, key))
  end

  defp log_list(_key, carried, _merged), do: carried

  defp log_row({:ok, mine}, row, _key), do: log_lists(mine, row)
  defp log_row(:error, row, key), do: identity_only(row, key)

  defp log_changed_rows(logged, now, merged, root?) when is_list(now) and is_list(merged) do
    [now, merged] = Enum.map([now, merged], &first_by_key(&1, "table_rows"))

    case table_rows(logged, root?) do
      nil -> logged
      rows -> put_rows(logged, root?, Enum.map(rows, &log_changed_row(&1, now, merged)))
    end
  end

  defp log_changed_rows(logged, _now, _merged, _root?), do: logged

  defp log_changed_row(row, now, merged) do
    case {lookup(now, row_key(row, "table_rows")), lookup(merged, row_key(row, "table_rows"))} do
      {%{} = now, %{} = merged} -> row |> identity_only("table_rows") |> changed_row(now, merged)
      _ -> row
    end
  end

  @doc "What identifies a row of the list `key`, without the rest of it."
  @spec identity_only(params(), String.t()) :: params()
  def identity_only(row, key) do
    {name, _value} = identity(row, key)
    for name <- [name | @row_identities], value = row[name], into: %{}, do: {name, value}
  end

  defp saved_row?(%{"id" => id}) when id not in [nil, ""], do: true
  defp saved_row?(_item), do: false

  defp depth(state, uid) do
    case state.parents[uid] do
      nil -> 0
      parent -> 1 + depth(state, parent)
    end
  end

  defp carry_order(carried, state, old_base, new_base) do
    order = merged_order(carried.order, state.order, old_base.order, new_base.order)
    {:ok, carried} = apply_op(carried, {:reorder, order})

    carried.child_order
    |> Map.keys()
    # In one in a stored one's place they are as that has them (`put_children/3`)
    |> Enum.reject(&(carried.synced? and carried.statuses[&1] == :inserted))
    |> Enum.reduce(carried, fn parent, acc ->
      current = Map.get(acc.child_order, parent, [])

      merged =
        merged_order(
          current,
          Map.get(state.child_order, parent, []),
          Map.get(old_base.child_order, parent, []),
          Map.get(new_base.child_order, parent, [])
        )

      {:ok, acc} = apply_op(acc, {:reorder_children, parent, merged})
      acc
    end)
  end

  # One list of siblings, three opinions. If the editors kept the old relative
  # order of the blocks both sides know, the other writer's order wins and the
  # editors' new blocks follow the neighbour they were put after. If the
  # editors moved blocks themselves, their order wins and the other writer's
  # new blocks follow their neighbour in the new rows.
  defp merged_order(present, editor, old, new) do
    present_set = MapSet.new(present)
    shared = Enum.filter(old, &(&1 in editor and &1 in new))
    editors_moved? = Enum.filter(editor, &(&1 in shared)) != shared

    {primary, secondary} = if editors_moved?, do: {editor, new}, else: {new, editor}

    base = Enum.filter(primary, &MapSet.member?(present_set, &1))

    secondary
    |> Enum.with_index()
    |> Enum.reject(fn {uid, _} -> uid in base or not MapSet.member?(present_set, uid) end)
    |> Enum.reduce(base, fn {uid, index}, acc ->
      anchor = secondary |> Enum.take(index) |> Enum.reverse() |> Enum.find(&(&1 in acc))

      case anchor do
        nil -> [uid | acc]
        anchor -> List.insert_at(acc, Enum.find_index(acc, &(&1 == anchor)) + 1, uid)
      end
    end)
    |> then(&(&1 ++ Enum.reject(present, fn uid -> uid in &1 end)))
  end

  ## Fields

  @render_artifacts ~w(rendered_html rendered_at)
  # The levels of a snapshot that hold the block's own fields: a child's
  # top, and the block below a root's entry block. Render artifacts are
  # left out there only; a map below may have a key of that name.
  @own_levels [:top, :block]

  # What `Brando.Trait.Creator` stamps on each row a changeset edits: the
  # second the changeset was cast in. Two forms an event apart differ there
  # for every row they edit (a gallery object without a creator is edited
  # whenever its block's form is cast). The save stamps them again, and as
  # a change one would keep a row another editor removed (`merge_list/4`).
  # Only a saved row (one with an id) is stamped: a map below it, such as a
  # datasource's metas, may have a field of that name.
  @edit_stamps ~w(edited_at updated_by_id)

  @doc """
  The op for what one event changed in a block's form: `{:set_field, ...}`
  for one field, `{:set_fields, ...}` for several, `nil` for nothing, or
  `:error` when the forms cannot be compared (the caller sends the whole
  block).

  `previous` is the block's changeset before the event and `changeset` the
  one after; every leaf that differs is a field. List items are named by
  identity (`identity/2`) rather than index, and a list
  whose items have none, or whose items were added, removed or reordered,
  is one field, set whole. `"children"` is left out: the tree is the
  store's. Render artifacts and the editor's stamps (`edited_at`,
  `updated_by_id`) are not fields.

  `target` is the input the event names (LiveView's `_target`): its field
  is always a change.

  `behind` is what the page can still show of values that were changed since
  (`Behind`). An input that has one of those, and isn't the one the event
  names, is no change. When there are any it is `{:behind, op, now}`: the form that
  was cast has them too, and the block is `now`. That is `previous` for the next event.

  A list that gained, lost or reordered items is sent as `{:list, before,
  after}` when its items have identities, so other editors' additions and
  removals made meanwhile are kept (`merge_list/3`).

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> before = Ecto.Changeset.change(%Brando.Content.Block{id: 1, uid: "b"})
      iex> cs = Ecto.Changeset.change(before, %{description: "New"})
      iex> Ops.field_op(before, cs, "b")
      {:ok, {:set_field, "b", ["description"], "New", nil}}

  """
  @spec field_op(Changeset.t() | params(), Changeset.t(), uid(), Behind.t() | nil, [String.t()] | nil) ::
          {:ok, op() | nil} | {:behind, op() | nil, params()} | :error
  def field_op(previous, %Changeset{} = changeset, uid, behind \\ nil, target \\ nil) do
    before = if is_struct(previous, Changeset), do: fields_snapshot(previous), else: previous
    posted = fields_snapshot(changeset)
    target = target_path(target)
    now = Behind.catch_up(posted, before, behind, target)

    op =
      case before |> leaf_changes(now, [], [], :top) |> reject_unset_metas(before, target) do
        [] -> nil
        [{_raw, path, value}] -> {:set_field, uid, path, value, nil}
        changes -> {:set_fields, uid, Enum.map(changes, fn {_raw, path, value} -> {path, value} end), nil}
      end

    if now == posted, do: {:ok, op}, else: {:behind, op, now}
  rescue
    _ -> :error
  end

  @doc "`params`, what a block has (`field_op/5`), with what `op` sets in it."
  @spec put_fields(params(), op() | nil) :: params()
  def put_fields(params, nil), do: params
  def put_fields(params, {:set_field, _uid, path, value, _rev}), do: put_path(params, path, value)

  def put_fields(params, {:set_fields, _uid, changes, _rev}),
    do: Enum.reduce(changes, params, fn {path, value}, params -> put_path(params, path, value) end)

  @doc "`behind` for a block whose form was `previous` and is now `changeset`, without its page having posted that."
  @spec note_behind(Behind.t() | nil, Changeset.t(), Changeset.t()) :: Behind.t() | nil
  def note_behind(behind, %Changeset{} = previous, %Changeset{} = changeset),
    do: Behind.note(behind, fields_snapshot(previous), fields_snapshot(changeset))

  # A selection's meta inputs post a value whether or not the editor touched
  # them: blank for a text input, "false" for an unchecked toggle (the hidden
  # input of `Input.checkbox`). Where the form holds no value for the field,
  # such a value is the form's, not the editor's, unless the event names its
  # input.
  defp reject_unset_metas(changes, form, target) do
    Enum.reject(changes, fn {raw, path, value} ->
      value in [nil, "", "false"] and Enum.any?(path, &match?({:merge, _}, &1)) and not targets?(target, raw) and
        blank_meta?(dom_get(form, raw))
    end)
  end

  # The input the event names (`_target`, without the form's name)
  defp target_path([_form_name | path]) when path != [], do: path
  defp target_path(_target), do: nil

  defp targets?(nil, _raw), do: false
  defp targets?(target, raw), do: List.starts_with?(target, raw)

  # The block's own fields. Its children are left out before the snapshot
  # (they are other blocks, with their own forms): on a block with many
  # children the snapshot is otherwise most of a keystroke's cost.
  defp fields_snapshot(changeset),
    do: changeset |> without_children() |> snapshot_params() |> drop_unedited(:top)

  @doc """
  Resolve a text input on the server's form to its field op and its stable
  name. The name survives a save giving new rows database ids and a move
  changing all their indices.

  `rows` has the names the page has for each row the input is in
  (`page_names/1`), by which the row is found: others can have moved it since
  the page was drawn. Without them it is the one at the index.
  """
  def text_field(changeset, raw, rows \\ []) do
    snapshot = fields_snapshot(changeset)
    text_path(snapshot, by_names(raw, List.wrap(rows)), [], [])
  end

  # Each index as the names of its row
  defp by_names([key, _index | rest], [%{} = names | rows]) when key in ~w(refs vars table_rows),
    do: [key, names | by_names(rest, rows)]

  defp by_names([step | rest], rows), do: [step | by_names(rest, rows)]
  defp by_names([], _rows), do: []

  defp text_path(%{"block" => block}, ["block" | rest], [], []) do
    text_path(block, rest, ["block"], [])
  end

  defp text_path(%{} = block, [key], path, []) when key in ["anchor", "description"] do
    {:ok, [key], :plain, block[key], path ++ [key]}
  end

  defp text_path(map, [key, at | rest], path, stable) when key in ~w(refs vars table_rows) do
    with rows when is_list(rows) <- map[key],
         %{} = row <- row_at(rows, at),
         false <- row["placement"] in [:hidden, "hidden"],
         {_, field} <- List.keyfind(@row_lists, key, 0),
         name when name not in [nil, ""] <- row[to_string(field)],
         1 <- Enum.count(rows, &(&1[to_string(field)] == name)),
         true <- Enum.all?(rows, &(identity(&1, key) != :none)) do
      step = {:at, key, identity(row, key), skeleton(rows, key)}
      text_path(row, rest, path ++ [step], stable ++ [{key, name}])
    else
      _ -> :error
    end
  end

  defp text_path(%{"type" => type, "value" => value}, ["value"], path, stable)
       when type in [:rich_text, "rich_text"] do
    {:ok, stable ++ ["value"], :rich, value, path ++ ["value"]}
  end

  defp text_path(%{"type" => type, "value" => value}, ["value"], path, stable)
       when type in [:string, :text, "string", "text"] do
    {:ok, stable ++ ["value"], :plain, value, path ++ ["value"]}
  end

  defp text_path(%{"data" => %{"type" => type, "data" => %{} = data} = ref}, ["data", "data", field], path, stable) do
    with kind when kind in [:plain, :rich] <- ref_input(type, field) do
      {:ok, stable ++ [field], kind, data[field], path ++ [{:map, "data", ref}, "data", field]}
    end
  end

  defp text_path(_, _, _, _), do: :error

  defp row_at(rows, %{} = names), do: named_by_page(rows, names)
  defp row_at(rows, index), do: with({i, ""} when i >= 0 <- Integer.parse(index), do: Enum.at(rows, i))

  # Only rendered, editable leaves. In particular, HTML templates and
  # Markdown are code fields, even though the stored attribute is :text.
  defp ref_input(type, field) when type in [:header, "header"] and field in ~w(text id link), do: :plain
  defp ref_input(type, "text") when type in [:comment, "comment"], do: :plain
  defp ref_input(type, "text") when type in [:text, "text"], do: :rich
  defp ref_input(type, "title") when type in [:picture, "picture", :video, "video"], do: :rich
  defp ref_input(type, field) when type in [:picture, "picture"] and field in ~w(alt credits link), do: :plain
  defp ref_input(type, field) when type in [:file, "file"] and field in ~w(title label description class), do: :plain
  defp ref_input(_, _), do: :error

  # A validation may have been assembled before a later text op reached
  # the session. Mark it so the session can distinguish it from a deliberate
  # reset, which goes through the same field reducer.
  def validation({:set_field, uid, path, value, _}), do: {:set_fields, uid, [{path, value}], :validate}
  def validation({:set_fields, uid, changes, _}), do: {:set_fields, uid, changes, :validate}
  def validation(op), do: op

  # No list skeletons or ref defaults in binding state.
  def text_target(path) do
    Enum.map(path, fn
      {:at, key, identity, _} -> {key, identity}
      {:map, key, _} -> key
      step -> step
    end)
  end

  # A list op carries entire rows. Even a sequence change can make the
  # reducer take a stale cell along with the move. Protect both sides of
  # the comparison so this alone never makes an unchanged row look edited.
  def protect_text(change, targets) when targets == %{}, do: change

  def protect_text({path, {:list, before, after_list}}, targets) do
    prefix = text_target(path)
    {path, {:list, protect_rows(before, prefix, targets), protect_rows(after_list, prefix, targets)}}
  end

  # A list with two items named alike is set whole, including the ones that
  # can be told apart and are already bound.
  def protect_text({path, rows} = change, targets) when is_list(rows) do
    if List.last(path) in ~w(table_rows vars refs),
      do: {path, protect_rows(rows, text_target(path), targets)},
      else: change
  end

  def protect_text({path, value}, targets), do: {path, Map.get(targets, text_target(path), value)}

  defp protect_rows(rows, path, targets) do
    {key, parent} = List.pop_at(path, -1)

    Enum.map(rows, fn row ->
      case identity(row, key) do
        :none -> row
        id -> protect_row(row, parent ++ [{key, id}], targets)
      end
    end)
  end

  defp protect_row(row, path, targets) do
    Map.new(row, fn
      {"vars", vars} when is_list(vars) -> {"vars", protect_rows(vars, path ++ ["vars"], targets)}
      {"data", data} when is_map(data) -> {"data", protect_row(data, path ++ ["data"], targets)}
      {key, value} -> {key, Map.get(targets, path ++ [key], value)}
    end)
  end

  @doc """
  What `state` has at `stable` (`text_field/3`) in the block `uid`: `{:ok, value}`, or
  `:error` when it has no change to it.

  `:removed` is for a text whose row isn't there. The diff says which rows there are, and
  where it has nothing of the list, as after a save, the rows as they are stored do: `base`
  has their names for every block (`keep_rows/2`). When neither says anything it is `:error`.
  """
  @spec text_value(t(), uid(), [term()], t()) :: {:ok, term()} | :error | :removed
  def text_value(state, uid, stable, base \\ %__MODULE__{}) do
    if known?(state, uid) do
      diff = Map.get(state.diffs, uid, %{})
      stored = Map.merge(saved_row_lists(base, uid), saved_row_lists(state, uid))
      read_leaf(Map.get(diff, "block", diff), stable, stored)
    else
      :removed
    end
  end

  defp read_leaf(map, [{key, name} | rest], _stored) when is_map_key(map, key) do
    case find_named(List.wrap(map[key]), key, name) do
      nil -> :removed
      # The names are of the block's own lists, and not of the cells in a row
      row -> read_leaf(row, rest, %{})
    end
  end

  defp read_leaf(_map, [{key, name} | _], stored) when is_map_key(stored, key),
    do: if(find_named(stored[key], key, name), do: :error, else: :removed)

  defp read_leaf(%{"data" => %{"data" => data}}, [key], _stored), do: Map.fetch(data, key)
  defp read_leaf(map, [key], _stored), do: Map.fetch(map, key)
  defp read_leaf(_, _, _stored), do: :error

  defp find_named(rows, key, name) do
    {_, field} = List.keyfind(@row_lists, key, 0)
    Enum.find(rows, &(&1[to_string(field)] == name))
  end

  @doc "Keep a delayed whole-block validate from writing an older text value over a merged edit."
  def overlay_text(params, edits, source \\ nil) do
    snapshot = if source, do: fields_snapshot(source), else: %{}

    Enum.reduce(edits, params, fn {path, value}, acc ->
      overlay_leaf(acc, snapshot, path, value)
    end)
  end

  defp overlay_leaf(%{"block" => block} = map, snapshot, path, value),
    do: %{map | "block" => overlay_leaf(block, snapshot["block"] || %{}, path, value)}

  defp overlay_leaf(%{} = map, snapshot, [{key, name} | rest], value) when is_map_key(map, key) do
    {_, field} = List.keyfind(@row_lists, key, 0)
    field = to_string(field)
    trusted = Enum.find(snapshot[key] || [], %{}, &(&1[field] == name))

    update = fn row ->
      if same_text_row?(row, trusted, field, name), do: overlay_leaf(row, trusted, rest, value), else: row
    end

    Map.update!(map, key, fn
      %{} = rows -> Map.new(rows, fn {index, row} -> {index, update.(row)} end)
      rows when is_list(rows) -> Enum.map(rows, update)
      other -> other
    end)
  end

  defp overlay_leaf(%{"data" => %{"data" => %{} = data}} = map, _, [key], value) when is_map_key(data, key),
    do: put_in(map, ["data", "data", key], value)

  defp overlay_leaf(%{} = map, _, [key], value) when is_map_key(map, key), do: Map.put(map, key, value)
  defp overlay_leaf(map, _, _, _), do: map

  defp same_text_row?(%{"id" => id}, trusted, _, _) when id not in [nil, ""],
    do: to_string(id) == to_string(trusted["id"])

  defp same_text_row?(row, _, field, name), do: is_map(row) and row[field] == name

  defp without_children(%Changeset{changes: changes, data: data} = changeset) do
    changes =
      case Map.delete(changes, :children) do
        %{block: %Changeset{} = block} = changes -> %{changes | block: without_children(block)}
        changes -> changes
      end

    %{changeset | changes: changes, data: data_without_children(data)}
  end

  defp data_without_children(%{children: _} = data),
    do: %{
      data
      | children: %Ecto.Association.NotLoaded{__field__: :children, __owner__: data.__struct__, __cardinality__: :many}
    }

  defp data_without_children(%{block: %{} = block} = data) when not is_struct(block, Ecto.Association.NotLoaded),
    do: %{data | block: data_without_children(block)}

  defp data_without_children(data), do: data

  # {path as the form names it (keys and indexes), field path, value} for
  # every leaf that differs.
  defp leaf_changes(%{} = before, %{} = now, raw, acc, level) do
    (Map.keys(now) ++ Map.keys(before))
    |> Enum.uniq()
    |> Enum.reject(&((&1 in @render_artifacts and level in @own_levels) or &1 == "children" or not_of_var?(&1, acc)))
    |> Enum.flat_map(&key_changes(&1, Map.get(before, &1), Map.get(now, &1), raw, acc, level))
  end

  # One that is reset is a new one in the form
  defp not_of_var?(key, [{:at, "vars", _identity, _skeleton} | _]), do: key in ~w(id inserted_at updated_at)
  defp not_of_var?(_key, _acc), do: false

  defp key_changes(_key, same, same, _raw, _acc, _level), do: []

  # The selection's metas: each changed value, and each entry or field the
  # editor's map lost, by leaf (`Brando.Content.IdentifierMetas`). The save
  # puts them over the stored map.
  defp key_changes("identifier_metas" = key, old, %{} = new, raw, acc, level)
       when level in @own_levels and (is_nil(old) or (is_map(old) and not is_struct(old))) and not is_struct(new),
       do: metas_changes(old || %{}, new, raw ++ [key], [{:merge, key} | acc])

  # The block of a root's entry-block diff is partial by nature (its rows
  # are matched by id); a map below a list item is an embed and needs its
  # whole value if the stored diff has none.
  defp key_changes(key, %{} = old, %{} = new, raw, acc, level) when not is_struct(old) and not is_struct(new) do
    cond do
      level == :item -> leaf_changes(old, new, raw ++ [key], [{:map, key, new} | acc], :inner)
      level == :top and key == "block" -> leaf_changes(old, new, raw ++ [key], [key | acc], :block)
      true -> leaf_changes(old, new, raw ++ [key], [key | acc], :inner)
    end
  end

  # The first picture starts a ref's gallery. Another editor can have started
  # it at the same time: there is one, with what each put in.
  defp key_changes("gallery" = key, nil, %{"id" => nil, "gallery_objects" => [_ | _] = objects} = new, raw, acc, :item) do
    path = Enum.reverse(["gallery_objects", {:map, key, %{new | "gallery_objects" => []}} | acc])
    [{raw ++ [key, "gallery_objects"], path, {:list, [], objects}}]
  end

  defp key_changes(key, old, new, raw, acc, _level) when is_list(old) and is_list(new),
    do: list_changes(key, old, new, raw, acc)

  defp key_changes(key, _old, new, raw, acc, _level), do: [{raw ++ [key], Enum.reverse([key | acc]), new}]

  defp list_changes(key, old, new, raw, acc) do
    identities = Enum.map(new, &identity(&1, key))
    old_identities = Enum.map(old, &identity(&1, key))

    alike? = repeated?(identities) or repeated?(old_identities)

    cond do
      # items without identities, or two named alike: the list, as this editor
      # has it
      :none in identities or :none in old_identities or alike? ->
        [{raw ++ [key], Enum.reverse([key | acc]), new}]

      # items added, removed or moved: what changed, to merge with others'
      identities != old_identities ->
        [{raw ++ [key], Enum.reverse([key | acc]), {:list, old, new}}]

      true ->
        list_item_changes(key, old, new, identities, raw, acc)
    end
  end

  # An entry the editor's map lost is removed. A value the editor's form
  # shows empty where the entry or field is missing is no change: the form
  # posts every field of every entry in the selection, empty but for the
  # ones that were filled, and two editors filling different fields of an
  # entry not yet stored both keep theirs.
  defp metas_changes(old, new, raw, acc) do
    (Map.keys(new) ++ Map.keys(old))
    |> Enum.uniq()
    |> Enum.flat_map(fn entry ->
      case {Map.fetch(old, entry), Map.fetch(new, entry)} do
        {{:ok, _}, :error} -> [metas_leaf(raw, acc, [entry], IdentifierMetas.removed())]
        # One that was picked just now
        {:error, {:ok, none}} when none == %{} -> [metas_leaf(raw, acc, [entry], IdentifierMetas.replaced(none))]
        {_, {:ok, %{} = fields}} when not is_struct(fields) -> entry_changes(entry, Map.get(old, entry), fields, raw, acc)
        {_, {:ok, value}} -> [metas_leaf(raw, acc, [entry], value)]
      end
    end)
  end

  defp entry_changes(entry, old_fields, fields, raw, acc) do
    old_fields = if is_map(old_fields), do: old_fields, else: %{}

    (Map.keys(fields) ++ Map.keys(old_fields))
    |> Enum.uniq()
    |> Enum.flat_map(&field_change(entry, Map.fetch(old_fields, &1), Map.fetch(fields, &1), raw, acc, &1))
  end

  defp field_change(entry, {:ok, _}, :error, raw, acc, field),
    do: [metas_leaf(raw, acc, [entry, field], IdentifierMetas.removed())]

  defp field_change(_entry, same, same, _raw, _acc, _field), do: []

  defp field_change(entry, was, {:ok, value}, raw, acc, field) do
    if blank_meta?(was) and value in [nil, ""], do: [], else: [metas_leaf(raw, acc, [entry, field], value)]
  end

  defp blank_meta?({:ok, value}), do: value in [nil, ""]
  defp blank_meta?(:error), do: true

  defp metas_leaf(raw, acc, keys, value), do: {raw ++ keys, Enum.reverse(acc) ++ keys, value}

  defp list_item_changes(key, old, new, identities, raw, acc) do
    skeleton = skeleton(new, key)

    [old, new, identities]
    |> Enum.zip()
    |> Enum.with_index()
    |> Enum.flat_map(fn {{old_item, new_item, identity}, index} ->
      item_raw = raw ++ [key, to_string(index)]
      leaf_changes(old_item, new_item, item_raw, [{:at, key, identity, skeleton} | acc], :item)
    end)
  end

  defp dom_get(value, []), do: {:ok, value}
  defp dom_get(%{} = map, [key | rest]) when is_map_key(map, key), do: dom_get(Map.fetch!(map, key), rest)

  defp dom_get(list, [index | rest]) when is_list(list) do
    with {i, ""} <- Integer.parse(index),
         true <- i < length(list),
         do: dom_get(Enum.at(list, i), rest),
         else: (_ -> :error)
  end

  defp dom_get(_value, _path), do: :error

  # The block's render artifacts, and a saved row's edit stamps. `level` is
  # as in `leaf_changes/5`: the artifacts are the block's own fields only.
  defp drop_unedited(%{} = map, level) when not is_struct(map) do
    # Its place is the order's to say
    artifacts = if level in @own_levels, do: ["sequence" | @render_artifacts], else: []
    keys = if is_map_key(map, "id"), do: artifacts ++ @edit_stamps, else: artifacts

    map
    |> Map.drop(keys)
    |> Map.new(fn
      {"block", v} when level == :top -> {"block", drop_unedited(v, :block)}
      {k, v} -> {k, drop_unedited(v, :inner)}
    end)
  end

  defp drop_unedited(list, _level) when is_list(list), do: Enum.map(list, &drop_unedited(&1, :inner))
  defp drop_unedited(other, _level), do: other

  # What names a list item whatever its index: a name it keeps through a save
  # (`@names`), else its id, its uid or its key. A select var's option is an embed
  # without an id, and is named by its value. An item with none of them cannot be
  # named, and its list is set whole. So is one in which two items are named alike
  # (`repeated?/1`).

  @doc "What names a row of the list `key`: the first name of its own that it has, with its value."
  @spec identity(term(), String.t()) :: {String.t(), term()} | :none
  def identity(item, key)

  def identity(%{} = item, key) when not is_struct(item) do
    names = Map.get(@names, key, []) ++ @row_identities ++ Map.get(@content_identities, key, [])

    Enum.find_value(names, :none, fn name ->
      case Map.get(item, name) do
        value when value not in [nil, ""] -> {name, value}
        _ -> nil
      end
    end)
  end

  def identity(_item, _key), do: :none

  @doc "Whether two rows of the list `key` are one. A variable whose key was changed has its ID."
  @spec same_row?(term(), term(), String.t()) :: boolean()
  def same_row?(row, other, key),
    do: (row_key(row, key) != :none and row_key(row, key) == row_key(other, key)) or same_id?(row, other)

  defp same_id?(%{"id" => id}, other) when id not in [nil, ""], do: same_item?(other, {"id", id})
  defp same_id?(_row, _other), do: false

  defp identity_map({key, value}), do: %{key => value}

  # A ref with its name too, by which `follow_ref/3` finds the one there is
  defp skeleton(rows, "refs" = key), do: Enum.map(rows, &Map.merge(identity_only(&1, key), Map.take(&1, ["name"])))

  # A row keeps its id, which says that it is saved
  defp skeleton(rows, key), do: Enum.map(rows, &identity_only(&1, key))

  defp repeated?(identities), do: length(Enum.uniq(identities)) != length(identities)

  # Whether a step of a path is a saved row, as the names of its list say
  defp saved_step?({:at, _key, {"id", _}, _names}), do: true
  defp saved_step?({:at, _key, identity, names}), do: names |> find_item(identity) |> saved_row?()
  defp saved_step?(_step), do: false

  defp set_fields(state, uid, changes, by) do
    if known?(state, uid) do
      root? = uid in state.order
      was = state.diffs |> Map.get(uid, %{}) |> open_metas(changes)
      removed = Map.get(state.removed_rows, uid, MapSet.new())
      saved = saved_row_lists(state, uid)
      had = marks(state, uid)

      {{diff, removed}, marks} =
        Enum.reduce(changes, {{was, removed}, had}, fn change, {before, marks} ->
          {path, value} = as_there(change, elem(before, 0), root?, saved)
          path = follow_ref(path, elem(before, 0), root?)
          now = put_there(before, path, value, root?, saved)
          # a change to a row that is gone, or to what is there already, is none
          changed? = now != before or came_along?(was, path, value, elem(now, 0))
          {now, if(changed?, do: mark_field(marks, path, value, elem(before, 0), elem(now, 0), by), else: marks)}
        end)

      state = state |> put_removed_rows(uid, removed) |> put_marks(uid, marks)
      state = Map.update!(state, :diffs, &Map.put(&1, uid, diff))

      {:ok,
       if(Enum.any?(changes, &sets_rows_of?/1), do: bin_rows(state, uid, was, had, by, unpicked(changes)), else: state)}
    else
      {:error, {:unknown_uid, uid}}
    end
  end

  # A form names one of two alike by its ID (`mark_twins/2`), until the other one is taken
  # out. The rows there go on as they were named.
  defp as_there({["block" | path], value}, diff, true, saved) do
    {path, value} = as_there({path, value}, as_map(diff["block"]), false, saved)
    {["block" | path], value}
  end

  defp as_there({[{:at, key, identity, names} | rest], value}, diff, false, saved) when key in ~w(vars table_rows) do
    [row] = named_as_in([find_item(names, identity) || identity_map(identity)], diff[key] || saved[key] || [], key)
    {[{:at, key, identity(row, key), names} | rest], value}
  end

  defp as_there({[key], {:list, before, after_list}}, diff, false, saved) when key in ~w(vars table_rows) do
    there = diff[key] || saved[key] || before
    {[key], {:list, named_as_in(before, there, key), named_as_in(after_list, there, key)}}
  end

  defp as_there(change, _diff, _root?, _saved), do: change

  # `rows` by the names they have in `there`. Of two alike each has its ID for a name
  # (`mark_twins/2`), and one that is left has the one they shared.
  defp named_as_in(rows, there, key) do
    names = Map.get(@names, key, [])
    there = for row <- there, saved_row?(row), into: %{}, do: {to_string(row["id"]), Map.take(row, names)}

    for row <- rows,
        do: if(named = there[to_string(row["id"])], do: row |> Map.drop(names) |> Map.merge(named), else: row)
  end

  # The path of a change in a ref's data has the data as it is after all of the
  # op. The first change to it brings the others along, which are changes too.
  defp came_along?(_was, :gone, _value, _now), do: false

  defp came_along?(was, path, value, now) do
    address = Authors.address(path)
    fetch_part(was, address) == :error and fetch_part(now, address) == {:ok, value}
  end

  defp put_field(before, :gone, _value, _root?, _saved), do: before

  defp put_field({diff, removed}, path, value, root?, saved) do
    case {table_rows_change(path, value), row_change(path)} do
      {nil, nil} -> {put_path(diff, path, value), removed}
      {nil, {key, step}} -> {put_row_change(diff, root?, {key, step}, saved[key], path, value), removed}
      {change, _} -> put_table_rows(diff, root?, change, {saved["table_rows"], removed})
    end
  end

  # A leaf of a list of rows the diff lacks brings the list along, as the
  # names its editor saw. After another write changed the block's rows the
  # state has their names (`keep_rows/2`): those are the rows there are.
  # The write took a row that is not among them, and the change goes with it.
  defp row_change(["block" | path]), do: row_change(path)
  defp row_change([{:at, key, _identity, _names} = step | _path]) when key in ~w(refs vars), do: {key, step}
  defp row_change([key]) when key in ~w(refs vars block_identifiers), do: {key, nil}
  defp row_change(_path), do: nil

  defp put_row_change(diff, _root?, _row, nil, path, value), do: put_path(diff, path, value)

  defp put_row_change(diff, root?, {key, step}, saved, path, value) do
    rows = row_list(diff, key, root?)
    path = Enum.map(path, &in_saved(&1, step && find_item(saved, elem(step, 2))))
    there? = &(step == nil or find_item(&1, elem(step, 2)) != nil)

    cond do
      # A new one is in the diff
      not there?.(saved) and (saved_step?(step) or not there?.(rows || [])) -> diff
      rows -> put_path(diff, path, value)
      true -> diff |> put_row_list(key, root?, Enum.map(saved, &identity_only(&1, key))) |> put_path(path, value)
    end
  end

  # So it is with the pictures of a gallery that the diff lacks
  defp in_saved({:map, "gallery", %{"id" => id, "gallery_objects" => was} = gallery}, %{
         "gallery" => %{"id" => id} = there
       }) do
    pictures =
      for one <- there["gallery_objects"], do: Map.merge(Enum.find(was, %{}, &same_row?(&1, one, "gallery_objects")), one)

    {:map, "gallery", %{gallery | "gallery_objects" => pictures}}
  end

  defp in_saved(step, _saved), do: step

  ## Rows that were taken out

  @doc """
  The rows somebody took out of a block's list, for the work others had in them:
  for each of them (`account`, and its form) the block with the row and nothing
  else, whose what is in it was, who has taken out the block since, whether the
  entry has been written without the row (`rows_written/2`), and the rows it came
  after, the nearest first.
  """
  @spec rows_out(t()) :: [
          {t(), authors(), author_id :: term(), %{account: account(), written?: boolean(), after: [params()]}}
        ]
  def rows_out(%__MODULE__{} = state) do
    for {uid, rows} <- state.row_bins, by <- block_there(state, uid), {{_address, account, _operation}, bin} <- rows do
      block = %__MODULE__{order: [uid], statuses: %{uid => :persisted}, diffs: %{uid => %{"block" => bin.diff}}}
      {block, %{uid => bin.marks}, by, %{account: account, written?: bin.written?, after: bin.after}}
    end
  end

  @doc """
  `state` with what `authors` have in rows of a block's lists that aren't there any more, as
  the rows somebody has taken out (`rows_out/1`). `was` is what they changed, and has the
  rows.
  """
  @spec keep_gone_rows(t(), t(), authors()) :: t()
  def keep_gone_rows(%__MODULE__{} = state, %__MODULE__{} = was, authors) do
    for {uid, marks} <- authors, known?(state, uid), known?(was, uid), reduce: state do
      state ->
        had = Map.reject(marks, fn {part, operations} -> pending?(state, %{uid => %{part => operations}}) end)
        gone = if had != %{}, do: was |> own_diff(uid) |> taken_rows(row_lists(state, uid)), else: []
        put_rows_out(state, was, uid, for({address, _new?} <- gone, do: address), had)
    end
  end

  @doc """
  The same for the rows at the addresses `gone` in the block `uid`, with `marks` in them. One
  that `was` doesn't have either, as its list has been set whole since, has nothing to keep: what
  there was in it is in the list as it is.
  """
  @spec put_rows_out(t(), t(), uid(), [[Authors.step()]], Authors.marks()) :: t()
  def put_rows_out(state, was, uid, gone, marks) do
    had = Authors.from_block(marks)
    before = Map.get(state.row_bins, uid, %{})
    was = own_diff(was, uid)

    gone =
      for address <- gone,
          had_in(had, address, false) != %{},
          {:ok, _} <- [fetch_part(was, address)],
          do: {address, false}

    bins = Enum.reduce(gone, before, &bin_row(&2, &1, was, had, %{author_id: nil}))
    # What another operation of theirs had in the same row
    had = fn {key, bin} ->
      {key, if(old = before[key], do: %{bin | marks: Map.merge(old.marks, bin.marks)}, else: bin)}
    end

    others = %{state | row_bins: Map.delete(state.row_bins, uid)}
    if gone == [], do: state, else: rows_written(others, %{state | row_bins: %{uid => Map.new(bins, had)}})
  end

  defp own_diff(state, uid) do
    diff = Map.get(state.diffs, uid, %{})
    if uid in state.order, do: as_map(diff["block"]), else: diff
  end

  # The rows there are, changed or as they are saved
  defp row_lists(state, uid) do
    diff = own_diff(state, uid)
    saved = saved_row_lists(state, uid)
    for {key, _field} <- @row_lists, rows = row_list(diff, key, false) || saved[key], into: %{}, do: {key, rows}
  end

  @doc "`state`, on rows that were just written, with what was in the rows taken out of `before`."
  @spec rows_written(t(), t()) :: t()
  def rows_written(%__MODULE__{} = state, %__MODULE__{row_bins: bins}) do
    written =
      Map.new(bins, fn {uid, rows} -> {uid, Map.new(rows, fn {key, bin} -> {key, %{bin | written?: true}} end)} end)

    %{state | row_bins: Map.merge(written, state.row_bins, fn _uid, one, other -> Map.merge(one, other) end)}
  end

  @doc "`state` without what `account` had in rows the entry has been written without: they have discarded it."
  @spec forget_rows_out(t(), account()) :: t()
  def forget_rows_out(%__MODULE__{} = state, account) do
    theirs? = fn {{_address, whose, _operation}, bin} -> whose == account and bin.written? end
    %{state | row_bins: Map.new(state.row_bins, fn {uid, rows} -> {uid, Map.reject(rows, theirs?)} end)}
  end

  defp block_there(state, uid) do
    if known?(state, uid),
      do: [nil],
      else: Enum.take(for({_uid, %{uids: uids} = bin} <- state.bins, uid in uids, do: bin[:by]), 1)
  end

  defp sets_rows_of?({_path, value}), do: is_nil(value) or is_list(value) or is_map(value) or is_tuple(value)

  # What `by` took out of a block, which was `was` with the marks `had`
  defp bin_rows(state, uid, was, had, by, unpicked \\ nil)
  defp bin_rows(state, _uid, _was, _had, nil, _unpicked), do: state

  defp bin_rows(state, uid, was, had, by, unpicked) do
    root? = uid in state.order
    [was, now] = for diff <- [was, state.diffs[uid] || %{}], do: if(root?, do: as_map(diff["block"]), else: diff)
    {back, bins} = state.row_bins |> Map.get(uid, %{}) |> Map.split_with(&as_it_was?(&1, now))

    theirs =
      for {{_address, account, _operation}, bin} <- back, mark <- own_marks(bin.marks, account), into: %{}, do: mark

    theirs = if root?, do: Authors.from_entry_block(theirs), else: theirs
    state = put_marks(state, uid, state |> marks(uid) |> Map.merge(theirs))
    had = Authors.from_block(had)
    bins = was |> taken_rows(now) |> Enum.reduce(bins, &bin_row(&2, &1, was, had, by))

    bins =
      was
      |> taken_metas(now, had, unpicked)
      |> Enum.reduce(bins, fn {row, was, had}, bins -> bin_row(bins, row, was, had, by) end)

    %{state | row_bins: if(bins == %{}, do: Map.delete(state.row_bins, uid), else: Map.put(state.row_bins, uid, bins))}
  end

  @doc """
  What `op` sets in rows that somebody has taken out of its block, in `state`: the address
  of each, and the value. It is its author's to look at.
  """
  @spec set_in_gone_rows(t(), op()) :: [{[Authors.step()], term()}]
  def set_in_gone_rows(state, {:set_field, uid, path, value, rev}),
    do: set_in_gone_rows(state, {:set_fields, uid, [{path, value}], rev})

  def set_in_gone_rows(%__MODULE__{} = state, {:set_fields, uid, changes, _rev}) do
    {diff, saved} = {own_diff(state, uid), saved_row_lists(state, uid)}
    picks = diff["block_identifiers"] || saved["block_identifiers"]

    for {path, value} <- changes,
        value not in [nil, "", IdentifierMetas.removed()],
        address = List.delete(Authors.address(path), "block"),
        in_gone_row?(address, diff, state.removed_rows[uid], saved) or unpicked?(address, picks),
        do: {address, value}
  end

  def set_in_gone_rows(_state, _op), do: []

  # None may have been stored for the entry that could say that they went
  defp unpicked?(["identifier_metas", entry, _field | _], picks) when is_list(picks),
    do: not IdentifierMetas.picked?(entry, picks)

  defp unpicked?(_address, _picks), do: false

  @doc """
  Where the metas at `address` are as something in the row of the identifier `id`: they have
  a place as long as that is picked (`Recovery`). Without an `id` they have none.
  """
  @spec in_row_of([Authors.step()], term()) :: [Authors.step()]
  def in_row_of(address, id), do: [{"block_identifiers", {"identifier_id", to_string(id || "none")}} | address]

  # A value that is set in a row that is gone is set nowhere
  defp put_there({diff, removed} = before, path, value, root?, saved) do
    own = if root?, do: as_map(diff["block"]), else: diff
    address = if path == :gone, do: [], else: List.delete(Authors.address(path), "block")
    if in_gone_row?(address, own, removed, saved), do: before, else: put_field(before, path, value, root?, saved)
  end

  # Whether what is at an address is in a row of a table that is gone, or for a picture or a
  # picked entry
  defp in_gone_row?([{"table_rows", name}, _in_row | _below] = address, diff, removed, saved) do
    rows = diff["table_rows"] || saved["table_rows"]
    name in (removed || []) or (rows != nil and find_item(rows, name) == nil) or unnamed?(address, diff)
  end

  defp in_gone_row?([{"refs", _}, "data", "data", {"gallery_object_overrides", name}, _in_row | _] = address, diff, _, _) do
    case fetch_part(diff, Enum.take(address, 3) ++ ["gallery_object_overrides"]) do
      {:ok, rows} when is_list(rows) -> find_item(rows, name) == nil
      _ -> false
    end
  end

  # Its metas went with it, and one that is picked again has none (`metas_changes/4`)
  defp in_gone_row?(["identifier_metas", entry, _field | _], diff, _removed, _saved),
    do: match?({:merge, %{^entry => change}} when change == :removed, diff["identifier_metas"])

  defp in_gone_row?(address, diff, _removed, _saved), do: unnamed?(address, diff)

  # One of two variables with one key, in a list that has been set whole since their block
  # moved: none there has its name
  defp unnamed?(address, diff) do
    with {above, [var, _in_var | _]} <- Enum.split_while(address, &(not match?({"vars", {"twin_id", _id}}, &1))),
         {:ok, [_ | _]} <- fetch_part(diff, above ++ ["vars"]) do
      fetch_part(diff, above ++ [var]) == :error
    else
      _ -> false
    end
  end

  # The entry that a change takes out of a selection, by its identifier
  defp unpicked(changes) do
    with [{before, left}] <- picks_changed(changes), [id] <- before -- left, do: id, else: (_ -> nil)
  end

  # The picks before and after each change to a selection, by their identifiers
  defp picks_changed(changes) do
    for {path, {:list, before, left}} <- changes,
        List.last(path) == "block_identifiers",
        do: {ids_of_picks(before), ids_of_picks(left)}
  end

  defp ids_of_picks(rows), do: Enum.map(rows, &to_string(&1["identifier_id"]))

  # Which entry a pick is of isn't told here. Once one is put back, from a draft or with a
  # revision, notes can be set again for any that was taken out (`in_gone_row?/4`).
  defp open_metas(diff, changes),
    do: if(Enum.any?(picks_changed(changes), fn {before, left} -> left -- before != [] end), do: opened(diff), else: diff)

  defp opened(%{"block" => %{} = block} = diff), do: %{diff | "block" => opened(block)}

  defp opened(%{"identifier_metas" => {:merge, metas}} = diff) do
    open = &if(&1 == IdentifierMetas.removed(), do: IdentifierMetas.replaced(%{}), else: &1)
    %{diff | "identifier_metas" => {:merge, Map.new(metas, fn {entry, change} -> {entry, open.(change)} end)}}
  end

  defp opened(diff), do: diff

  # The metas of each entry that is no longer picked, and who set them, in its row. Who takes
  # one out takes its metas along, and no other's.
  defp taken_metas(was, now, had, unpicked) do
    [was, now] =
      for diff <- [was, now], do: with({:merge, changes} <- as_map(diff)["identifier_metas"], do: changes) || %{}

    for {entry, change} <- was,
        %{} = fields <- [with({:replace, set} <- change, do: set)],
        now[entry] in [nil, IdentifierMetas.removed()] do
      [{_list, row}, _metas, _entry] = address = in_row_of(["identifier_metas", entry], unpicked)
      rows = [Map.new([row, {"identifier_metas", %{entry => fields}}])]
      in_row = for {["identifier_metas", ^entry | field], by} <- had, into: %{}, do: {address ++ field, by}
      {{address, false}, %{"block_identifiers" => rows}, in_row}
    end
  end

  defp bin_row(bins, {address, new?}, was, had, by) do
    marks = had_in(had, address, new?)
    bins = for bin <- bins, kept <- still_kept(bin, address, was, marks, by), into: %{}, do: kept
    bin = %{diff: only(was, address), marks: marks, written?: false, after: rows_before(was, address)}

    for {_part, operations} <- marks,
        %{author_id: author_id} = operation <- operations,
        author_id not in [nil, by.author_id],
        into: bins,
        do: {{address, account(operation), by[:id]}, bin}
  end

  # A row of one name can be put in again and taken out again. Of what an account
  # had in the one before, what it has put in this one since is let go. So is all
  # that whoever takes it out had in it, and in what is in it.
  defp still_kept({{at, {author_id, _form} = account, _operation} = key, bin}, address, was, marks, by) do
    own = own_marks(bin.marks, account)
    one? = at == address or (ref_name(bin.diff, at) != nil and ref_name(bin.diff, at) == ref_name(was, address))
    again = if one?, do: put_in_again(own, at, own_marks(marks, account), address), else: []

    cond do
      author_id == by.author_id and (one? or Authors.under?(at, address)) -> []
      map_size(own) == length(again) -> []
      true -> [{key, %{bin | marks: Map.drop(bin.marks, again)}}]
    end
  end

  @doc "The rows before the one at `address` in its list, in `params`, the nearest first: what names each."
  @spec rows_before(params(), [Authors.step()]) :: [params()]
  def rows_before(params, address) do
    with {{key, name}, above} <- List.pop_at(address, -1),
         {:ok, rows} <- fetch_part(params, above ++ [key]) do
      rows |> Enum.take(item_index(rows, name) || 0) |> Enum.reverse() |> Enum.map(&identity_only(&1, key))
    else
      # What is in a row, and no row
      _ -> []
    end
  end

  # The parts of the row `at` that have been changed again since, in the one at
  # `address`. That another ref was put in says nothing of what was in the first
  defp put_in_again(own, at, since, address) do
    for {part, _by} <- own,
        part != at or at == address,
        Authors.operations(since, address ++ Enum.drop(part, length(at))) != [],
        do: part
  end

  # A ref that is reset has another uid. Its name says which one of the block it is
  defp ref_name(params, [{"refs", _identity}] = address) do
    case fetch_part(params, address) do
      {:ok, %{"name" => name}} when is_binary(name) -> name
      _ -> nil
    end
  end

  defp ref_name(_params, _address), do: nil

  defp own_marks(marks, account),
    do: Map.filter(marks, fn {_part, by} -> Enum.any?(by, &(account(&1) == account)) end)

  defp account(operation), do: {operation.author_id, to_string(operation.form || :default)}

  defp as_it_was?({{_address, account, _operation}, %{diff: diff, marks: marks}}, now),
    do: Enum.all?(own_marks(marks, account), fn {part, _by} -> fetch_part(now, part) == fetch_part(diff, part) end)

  @doc "Where `was` has rows that `now` hasn't, in the lists that has, and whether each is a new one."
  @spec taken_rows(params(), params()) :: [{[Authors.step()], new? :: boolean()}]
  def taken_rows(was, now), do: taken_rows(was, now, [])

  defp taken_rows(%{} = was, now, above) when not is_struct(was) and (is_map(now) or is_nil(now)) do
    for {key, value} <- was, is_nil(now) or is_map_key(now, key), row <- taken_rows(value, now[key], key, above), do: row
  end

  defp taken_rows(_was, _now, _above), do: []

  defp taken_rows([%{} | _] = rows, now, key, above) do
    names = Enum.map(rows, &row_key(&1, key))

    for {row, name} <- Enum.zip(rows, names), :none not in names and not repeated?(names), at = above ++ [{key, name}] do
      left = now |> List.wrap() |> find_item(name)

      if left, do: taken_rows(row, left, at), else: [{at, not saved_row?(row)}]
    end
    |> Enum.concat()
  end

  defp taken_rows(value, now, key, above), do: taken_rows(value, now, above ++ [key])

  # The marks of a row and of what is in it. A new one without its own came with
  # what its list is in.
  defp had_in(marks, address, new?) do
    own = Map.filter(marks, fn {part, _} -> part == address or Authors.under?(part, address) end)
    if new?, do: Map.put_new(own, address, Authors.operations(marks, Enum.drop(address, -1))), else: own
  end

  # What is at an address by itself, with the names and kinds of what it is in
  defp only(part, []), do: part

  defp only(params, [step | rest]) do
    way = Map.take(params, ~w(type module_id module_origin))

    case step do
      {key, name} ->
        row = find_item(params[key], name)
        Map.put(way, key, [Map.merge(identity_only(row, key), only(row, rest))])

      key ->
        Map.put(way, key, only(params[key], rest))
    end
  end

  ## Authors

  @doc "Who changed what in the block `uid` (`Authors`)."
  @spec marks(t(), uid()) :: Authors.marks()
  def marks(%__MODULE__{} = state, uid), do: Map.get(state.authors, uid, %{})

  @doc "The ids of every operation with work in `state`."
  @spec operation_ids(t()) :: [term()]
  def operation_ids(%__MODULE__{authors: authors}) do
    for {_uid, marks} <- authors, {_part, operations} <- marks, %{id: id} <- operations, uniq: true, do: id
  end

  @doc "What of the work in `state` is of the operation `by`."
  @spec authors_by(t(), Authors.by()) :: authors()
  def authors_by(%__MODULE__{}, nil), do: %{}
  def authors_by(state, {:merged, operation}), do: authors_by(state, operation)

  def authors_by(%__MODULE__{authors: authors}, %{id: id}) do
    for {uid, marks} <- authors,
        its = Map.filter(marks, fn {_part, operations} -> Enum.any?(operations, &(&1.id == id)) end),
        its != %{},
        into: %{},
        do: {uid, its}
  end

  @doc """
  The blocks somebody has unsaved work in: the ones they changed, and the
  parent of one they added, moved or took out.
  """
  @spec worked(t()) :: MapSet.t(uid())
  def worked(%__MODULE__{} = state) do
    for {uid, marks} <- state.authors, uid <- [uid | worked_parent(state, uid, marks)], into: MapSet.new(), do: uid
  end

  defp worked_parent(state, uid, marks) when is_map_key(marks, :inserted) or is_map_key(marks, :place),
    do: List.wrap(state.parents[uid])

  defp worked_parent(_state, _uid, _marks), do: []

  defp mark(state, _uids, _part, nil), do: state

  defp mark(state, uids, part, by),
    do: uids |> List.wrap() |> Enum.reduce(state, &put_marks(&2, &1, Authors.put(marks(&2, &1), part, by)))

  defp put_marks(state, uid, marks) when marks == %{}, do: %{state | authors: Map.delete(state.authors, uid)}
  defp put_marks(state, uid, marks), do: %{state | authors: Map.put(state.authors, uid, marks)}

  @doc "`state` with `authors` for the blocks it names, where they still have what the authors changed."
  @spec put_authors(t(), authors()) :: t()
  def put_authors(%__MODULE__{} = state, authors) do
    Enum.reduce(authors, state, fn {uid, marks}, state ->
      put_marks(state, uid, state |> marks(uid) |> Map.merge(marks) |> only_held(Map.get(state.diffs, uid, %{})))
    end)
  end

  @doc """
  Whether `state` still holds a change by one of the operations in `authors`:
  nobody has saved it since, nor replaced it.
  """
  @spec pending?(t(), authors()) :: boolean()
  def pending?(%__MODULE__{} = state, authors) do
    Enum.any?(authors, fn {uid, marks} ->
      here = marks(state, uid)
      Enum.any?(marks, fn {part, [%{id: id} | _]} -> Enum.any?(Authors.operations(here, part), &(&1.id == id)) end)
    end)
  end

  # A change to a list says which rows it added, and what it changed in the
  # ones it had. Rows it took out take what was changed in them along.
  defp mark_field(marks, _path, _value, _was, _diff, nil), do: marks

  defp mark_field(marks, path, {:list, _before, _after_list} = value, was, diff, by),
    do: marks |> mark_started(path, was, by) |> mark_list(path, value, by) |> only_held(diff)

  defp mark_field(marks, path, _value, was, _diff, {:merged, _} = by), do: mark_merged(marks, path, was, by)

  # The metas of an entry that was picked just now: there is nothing in them yet
  defp mark_field(marks, path, {:replace, none}, _was, _diff, _by) when none == %{},
    do: Map.delete(marks, Authors.address(path))

  defp mark_field(marks, path, value, _was, _diff, by) do
    address = Authors.address(path)
    marks |> Authors.put(address, by) |> mark_rows_set(address, value, by)
  end

  # The gallery that a ref's first picture starts (`key_changes/6`) is there by
  # whoever put that in
  defp mark_started(marks, path, was, by) do
    with {above, [{:map, "gallery", %{"id" => nil}}, "gallery_objects"]} <- Enum.split(path, -2),
         address = Authors.address(above) ++ ["gallery"],
         false <- match?({:ok, %{}}, fetch_part(was, address)) do
      Authors.put(marks, address, by)
    else
      _ -> marks
    end
  end

  # A list set whole has its new rows from whoever set it, also when it is
  # changed row by row from then on
  defp mark_rows_set(marks, address, [%{} | _] = rows, by) do
    {key, above} = List.pop_at(address, -1)
    names = Enum.map(rows, &row_key(&1, key))

    if :none in names or repeated?(names),
      do: marks,
      else:
        for(
          {row, name} <- Enum.zip(rows, names),
          not saved_row?(row),
          reduce: marks,
          do: (marks -> Authors.put(marks, above ++ [{key, name}], by))
        )
  end

  defp mark_rows_set(marks, _address, _value, _by), do: marks

  # Text the session merged is everyone's who wrote some of it: whoever added
  # the block or the row too, unless its text was empty.
  defp mark_merged(marks, path, diff, by) do
    address = Authors.address(path)

    case fetch_part(diff, address) do
      {:ok, text} when text not in [nil, ""] -> Map.put(marks, address, Authors.operations(marks, address))
      _ -> Map.delete(marks, address)
    end
    |> Authors.put(address, by)
  end

  defp mark_list(marks, path, {:list, before, after_list}, by) do
    {key, above} = List.pop_at(path, -1)
    row = &(above ++ [{:at, key, identity(&1, key), []}])
    before_by = first_by_key(before, key)
    kept = MapSet.new(after_list, &row_key(&1, key))

    marks =
      before
      |> Enum.reject(&MapSet.member?(kept, row_key(&1, key)))
      |> Enum.reduce(marks, &Authors.drop(&2, Authors.address(row.(&1))))

    after_list
    |> Enum.reject(&(row_key(&1, key) == :none))
    |> Enum.reduce(marks, fn item, marks ->
      case lookup(before_by, row_key(item, key)) do
        nil -> Authors.put(marks, Authors.address(row.(item)), by)
        was -> mark_row(marks, row.(item), was, item, by)
      end
    end)
    |> Authors.put_list(Authors.address(path), by)
  end

  defp mark_row(marks, _path, same, same, _by), do: marks

  defp mark_row(marks, path, was, item, by) do
    was
    |> Map.delete("sequence")
    |> leaf_changes(Map.delete(item, "sequence"), [], [], :item)
    |> Enum.reduce(marks, fn
      {_raw, below, {:list, _, _} = value}, marks -> mark_list(marks, path ++ below, value, by)
      {_raw, below, _value}, marks -> Authors.put(marks, Authors.address(path ++ below), by)
    end)
  end

  # A diff set whole changes what it has otherwise than the one before it. A
  # field it has no more is back at what is saved.
  defp mark_params(state, _uid, same, same, _by), do: state

  defp mark_params(state, uid, before, now, by) do
    # everything in a block that was just inserted came with it
    changed? = by != nil and not (before == %{} and state.statuses[uid] == :inserted)
    marks = marks(state, uid)
    marks = if changed?, do: mark_changed(marks, before, now, {[], by}), else: marks
    put_marks(state, uid, only_held(marks, now))
  end

  @doc """
  `state` with the changes in the diffs of its saved blocks marked by `by`:
  what they have otherwise than `saved`, the saved blocks' params by uid. For
  a state whose diffs hold whole blocks, a restored copy's, where most of it
  is as it is saved.
  """
  @spec mark_changes(t(), %{optional(uid()) => params()}, Authors.by()) :: t()
  def mark_changes(%__MODULE__{} = state, saved, by) do
    for {uid, diff} <- state.diffs, state.statuses[uid] == :persisted, reduce: state do
      state ->
        {before, now} =
          if uid in state.order, do: {%{"block" => saved[uid] || %{}}, diff}, else: {saved[uid] || %{}, diff}

        parts = state |> marks(uid) |> Map.filter(fn {part, _} -> is_atom(part) end)
        put_marks(state, uid, mark_changed(parts, before, now, {[], by}))
    end
  end

  # Not input: what names a row or a block, where it sits, whose it is, and
  # what the save makes of it
  @not_input ~w(id uid sync_uid twin_id sequence children entry_id block_id parent_id table_row_id creator_id source
                module_version) ++ @render_artifacts ++ @edit_stamps ++ ~w(inserted_at updated_at)

  @doc "The columns of a block and its rows that are not anybody's input."
  @spec not_input() :: [String.t()]
  def not_input, do: @not_input

  defp mark_changed(marks, before, now, at, ignored \\ @not_input) do
    now
    |> Map.drop(ignored)
    |> Enum.reject(fn {key, value} -> Map.fetch(before, key) == {:ok, value} end)
    |> Enum.reduce(marks, fn {key, value}, marks -> mark_value(marks, key, before[key], value, at) end)
  end

  defp mark_value(marks, key, was, [_ | _] = rows, {above, by} = at) do
    was = if is_list(was), do: was

    if :none in Enum.map(rows ++ (was || []), &row_key(&1, key)),
      do: marks |> Authors.put(above ++ [key], by) |> mark_rows_set(above ++ [key], rows, by),
      else: mark_rows(marks, key, was, rows, at)
  end

  defp mark_value(marks, "block", was, %{} = value, {above, by}),
    do: mark_changed(marks, was || %{}, value, {above ++ ["block"], by})

  # An embed set for the first time comes whole
  defp mark_value(marks, key, %{} = was, %{} = value, {above, by}) when not is_struct(was) and not is_struct(value),
    do: mark_changed(marks, was, value, {above ++ [key], by}, [])

  defp mark_value(marks, key, _was, _value, {above, by}), do: Authors.put(marks, above ++ [key], by)

  defp mark_rows(marks, key, was, rows, {above, by}) do
    was_by = first_by_key(was || [], key)

    marks =
      Enum.reduce(rows, marks, fn row, marks ->
        address = above ++ [{key, row_key(row, key)}]
        old = lookup(was_by, row_key(row, key))

        if old || saved_row?(row),
          do: mark_changed(marks, old || %{}, row, {address, by}),
          else: Authors.put(marks, address, by)
      end)

    names = Enum.map(rows, &row_key(&1, key))
    listed? = if was, do: names != Enum.map(was, &row_key(&1, key)), else: not Enum.all?(rows, &saved_row?/1)
    if listed?, do: Authors.put_list(marks, above ++ [key], by), else: marks
  end

  defp only_held(marks, diff),
    do: Map.filter(marks, fn {part, _} -> is_atom(part) or fetch_part(diff, part) != :error end)

  @doc "What `params`, a block's diff or a snapshot of it, has at an address (`Authors.address/1`)."
  @spec fetch_part(term(), [Authors.step()]) :: {:ok, term()} | :error
  def fetch_part(value, []), do: {:ok, value}
  def fetch_part({tag, map}, address) when tag in [:merge, :replace], do: fetch_part(map, address)

  def fetch_part(%{} = map, [{key, name} | rest]) when not is_struct(map) do
    case map[key] |> List.wrap() |> find_item(name) do
      nil -> :error
      row -> fetch_part(row, rest)
    end
  end

  def fetch_part(%{} = map, [key | rest]) when is_map_key(map, key) and not is_struct(map), do: fetch_part(map[key], rest)
  def fetch_part(_value, _address), do: :error

  @doc """
  Whose work the block `uid` and the ones under it hold, for a place where
  their saved rows are new ones (`moved_params/2`). `params` is the block as it
  goes there. A change to a row that isn't there counts for the list the row is
  in. A field is named from the block, not from a root's entry block.
  """
  @spec moved_authors(t(), uid(), params()) :: authors()
  def moved_authors(%__MODULE__{} = state, uid, params) do
    marks = state |> marks(uid) |> Authors.from_block() |> nearest_held(params)

    for %{"uid" => child} = child_params <- List.wrap(params["children"]),
        reduce: %{uid => marks} do
      authors -> Map.merge(authors, moved_authors(state, child, child_params))
    end
  end

  @doc """
  Whose work a copy of the block `uid` is, and of the ones under it, named as
  `moved_authors/3` does. A new block belongs to everyone who had unsaved work
  in it or below it, or to nobody.
  """
  @spec copied_authors(t(), uid(), params()) :: authors()
  def copied_authors(%__MODULE__{} = state, uid, params),
    do: state |> moved_authors(uid, params) |> as_inserted(params)

  defp as_inserted(authors, %{"uid" => uid} = params) do
    children = List.wrap(params["children"])
    authors = Enum.reduce(children, authors, &as_inserted(&2, &1))
    parts = authors[uid] |> Map.values() |> Enum.concat()
    below = Enum.flat_map(children, &authors[&1["uid"]].inserted)

    inserted =
      case Enum.uniq_by(
             for(%{author_id: id} = operation when not is_nil(id) <- parts ++ below, do: operation),
             & &1.author_id
           ) do
        [] -> [Authors.operation(nil, nil, uid)]
        operations -> operations
      end

    Map.put(authors, uid, authors[uid] |> Map.drop([:place, :removed]) |> Map.put(:inserted, inserted))
  end

  defp nearest_held(marks, params) do
    Enum.reduce(marks, %{}, fn
      {part, operations}, held when is_atom(part) ->
        Map.put(held, part, operations)

      {address, operations}, held ->
        case held_address(params, address) do
          [] -> held
          ^address -> Map.put(held, address, operations)
          above -> Map.update(held, above, operations, &(&1 ++ (operations -- &1)))
        end
    end)
  end

  defp held_address(_params, []), do: []

  defp held_address(params, address) do
    if fetch_part(params, address) == :error do
      case List.pop_at(address, -1) do
        {{key, _name}, above} -> held_address(params, above ++ [key])
        {_key, above} -> held_address(params, above)
      end
    else
      address
    end
  end

  ## Table rows
  #
  # Table rows are added, removed and saved while others type in them, so
  # the rows of a change are always the ones there are: the diff's, else the
  # saved ones. A change to a row that is not among them, removed by someone
  # else, is dropped. An editor's list is merged with them (`merge_list/4`),
  # without the rows someone removed and the editor's browser still showed.

  defp table_rows_change(["block" | path], value), do: table_rows_change(path, value)
  defp table_rows_change([{:at, "table_rows", identity, names} | path], value), do: {:row, identity, names, path, value}
  defp table_rows_change(["table_rows"], {:list, _before, _after} = list), do: list
  defp table_rows_change(_path, _value), do: nil

  defp put_table_rows(diff, root?, {:row, identity, names, path, value}, {saved, removed}) do
    rows = Enum.reject(table_rows(diff, root?) || saved || names, &removed_row?(&1, removed))

    case Enum.find_index(rows, &same_item?(&1, identity)) do
      nil -> {diff, removed}
      index -> {put_rows(diff, root?, List.update_at(rows, index, &put_path(&1, path, value))), removed}
    end
  end

  defp put_table_rows(diff, root?, {:list, before, after_list}, {saved, removed}) do
    rows = Enum.reject(table_rows(diff, root?) || saved || before, &removed_row?(&1, removed))
    kept = Enum.reject(after_list, &removed_row?(&1, removed))
    removed_now = MapSet.difference(row_names(before), row_names(after_list))
    {put_rows(diff, root?, merge_list(before, kept, rows, "table_rows")), MapSet.union(removed, removed_now)}
  end

  defp table_rows(diff, root?), do: row_list(diff, "table_rows", root?)
  defp put_rows(diff, root?, rows), do: put_row_list(diff, "table_rows", root?, rows)

  defp row_list(diff, key, root?) do
    rows = if root?, do: diff |> Map.get("block") |> as_map() |> Map.get(key), else: Map.get(diff, key)
    if is_list(rows), do: rows
  end

  defp put_row_list(diff, key, true, rows),
    do: Map.put(diff, "block", diff |> Map.get("block") |> as_map() |> put_row_list(key, false, rows))

  defp put_row_list(diff, key, false, rows), do: Map.put(diff, key, rows)

  defp removed_row?(row, removed), do: not MapSet.disjoint?(row_names([row]), removed)

  defp row_names(rows),
    do: for(row <- rows, name = row_key(row, "table_rows"), name != :none, into: MapSet.new(), do: name)

  defp put_removed_rows(state, uid, removed) do
    if MapSet.size(removed) == 0,
      do: %{state | removed_rows: Map.delete(state.removed_rows, uid)},
      else: %{state | removed_rows: Map.put(state.removed_rows, uid, removed)}
  end

  @doc """
  Whether `op` holds a table row that has been removed: its editor's
  browser still showed the row, and so does the form made from what it sent.
  """
  @spec removed_rows?(t(), op()) :: boolean()
  def removed_rows?(%__MODULE__{} = state, {:set_field, uid, path, value, _rev}),
    do: removed_rows?(state, {:set_fields, uid, [{path, value}], nil})

  def removed_rows?(%__MODULE__{removed_rows: removed_rows}, {:set_fields, uid, changes, _rev})
      when is_map_key(removed_rows, uid) do
    Enum.any?(changes, fn {path, value} ->
      match?({:list, _, _}, table_rows_change(path, value)) and
        Enum.any?(elem(value, 2), &removed_row?(&1, removed_rows[uid]))
    end)
  end

  def removed_rows?(_state, _op), do: false

  @doc """
  `base`, rows that were just loaded, knowing which table rows are gone: the
  ones removed in `state`, and the ones another write took away since
  `old_base`, the rows `state` was built on. One that is there again (a
  restored revision) is not removed any more.
  """
  @spec keep_removed_rows(t(), t(), t()) :: t()
  def keep_removed_rows(%__MODULE__{} = base, %__MODULE__{} = state, %__MODULE__{} = old_base) do
    [base.removed_rows, state.removed_rows, rows_gone(old_base, base)]
    |> Enum.reduce(&Map.merge(&1, &2, fn _uid, one, other -> MapSet.union(one, other) end))
    |> Enum.reduce(%{base | removed_rows: %{}}, fn {uid, removed}, base ->
      put_removed_rows(base, uid, MapSet.difference(removed, present_row_names(base, uid)))
    end)
  end

  # The diffs of `state` without the table rows named in `removed_rows`.
  defp drop_table_rows(state, removed_rows) do
    Enum.reduce(removed_rows, state, fn {uid, removed}, state ->
      root? = uid in state.order
      diff = Map.get(state.diffs, uid, %{})

      case table_rows(diff, root?) do
        nil -> state
        rows -> put_in(state.diffs[uid], put_rows(diff, root?, Enum.reject(rows, &removed_row?(&1, removed))))
      end
    end)
  end

  defp present_row_names(state, uid) do
    rows = state.diffs |> Map.get(uid, %{}) |> table_rows(uid in state.order)
    row_names(rows || Map.get(saved_row_lists(state, uid), "table_rows", []))
  end

  # The saved rows of `old` that `new` lacks, where both know theirs
  defp rows_gone(old, new) do
    for {uid, %{"table_rows" => rows}} <- old.row_order,
        is_map_key(new.row_order, uid),
        there = new |> saved_row_lists(uid) |> Map.get("table_rows", []),
        gone = rows |> named_as_in(there, "table_rows") |> row_names() |> MapSet.difference(row_names(there)),
        MapSet.size(gone) > 0,
        into: %{},
        do: {uid, gone}
  end

  # A change in a ref whose row is gone, where the block has another of its name.
  # Two editors who take a ref from the module at once each make a row of it, and
  # one stays (`one_ref_per_name/4`): the change goes into that. A saved row was
  # replaced by a reset, which discards what is in it: the change goes with it.
  defp follow_ref(["block" | path], diff, true) do
    with path when is_list(path) <- follow_ref(path, as_map(diff["block"]), false), do: ["block" | path]
  end

  defp follow_ref([{:at, "refs" = key, identity, names} = step | rest] = path, diff, false) do
    with [_ | _] = refs <- diff[key],
         nil <- find_item(refs, identity),
         %{"name" => name} <- find_item(names, identity),
         %{} = ref <- Enum.find(refs, &(&1["name"] == name)) do
      if saved_step?(step), do: :gone, else: [{:at, key, identity(ref, key), names} | rest]
    else
      _ -> path
    end
  end

  defp follow_ref(path, _diff, _root?), do: path

  # A list set as what changed in it: merged with what the diff holds now.
  # A diff without the list has it as the editor had it before.
  defp put_path(map, [key], {:list, before, after_list}) when is_binary(key) do
    map = as_map(map)

    current =
      case Map.get(map, key) do
        list when is_list(list) -> list
        _ -> before
      end

    Map.put(map, key, merge_list(before, after_list, one_ref_per_name(before, after_list, current, key), key))
  end

  defp put_path(map, [key], value) when is_binary(key), do: Map.put(as_map(map), key, value)

  defp put_path(map, [key | rest], value) when is_binary(key) do
    map = as_map(map)
    Map.put(map, key, put_path(Map.get(map, key), rest, value))
  end

  defp put_path(map, [{:merge, key} | keys], value) do
    map = as_map(map)
    Map.put(map, key, put_metas(Map.fetch(map, key), keys, value))
  end

  defp put_path(map, [{:map, key, default} | rest], value) do
    map = as_map(map)

    current =
      case Map.get(map, key) do
        %{} = current -> current
        _ -> default
      end

    Map.put(map, key, put_path(current, rest, value))
  end

  defp put_path(map, [{:at, key, identity, skeleton} | rest], value) do
    map = as_map(map)

    list =
      case Map.get(map, key) do
        list when is_list(list) -> list
        _ -> Enum.map(skeleton, &Map.delete(&1, "name"))
      end

    list =
      case item_index(list, identity) do
        nil -> list ++ [put_path(identity_map(identity), rest, value)]
        index -> List.update_at(list, index, &put_path(&1, rest, value))
      end

    Map.put(map, key, list)
  end

  # The selection's metas in a diff are `{:merge, changes}`: what editors
  # changed by leaf, put over the stored map when the block is cast
  # (`Brando.Content.IdentifierMetas`). A whole map (or nil), as a new
  # block's snapshot or a whole-form update holds them, replaces the stored
  # one, and a leaf set after it is put in it. A value set in an entry the
  # changes hold as removed makes the entry hold that value alone
  # (`IdentifierMetas.put/3`): the stored values the editor no longer saw
  # stay out.
  defp put_metas(:error, keys, value), do: {:merge, IdentifierMetas.put(%{}, keys, value)}
  defp put_metas({:ok, {:merge, changes}}, keys, value), do: {:merge, IdentifierMetas.put(changes, keys, value)}
  defp put_metas({:ok, whole}, keys, value), do: IdentifierMetas.merge(whole, IdentifierMetas.put(%{}, keys, value))

  # `value`'s leaves put over `now`, as they would be set one by one: the
  # later side's changes win, the earlier side's other changes stay. A
  # replaced entry is set whole, as its removal and the values after it.
  defp combine_metas(now, {:merge, changes}) do
    changes
    |> Enum.flat_map(fn
      {entry, %{} = fields} when not is_struct(fields) and fields != %{} ->
        Enum.map(fields, fn {field, value} -> {[entry, field], value} end)

      {entry, value} ->
        [{[entry], value}]
    end)
    |> Enum.reduce(now, &put_metas({:ok, &2}, elem(&1, 0), elem(&1, 1)))
  end

  @doc """
  Three-way merge of a list by item identity (`identity/2`): `after_list` is
  what an editor made of `before`, `current` what the list is now, with other
  editors' changes since.

  The editor's additions, removals and item changes win; items it left as they
  were take their current version, items others removed stay removed, and items
  others added are kept.

  The order is that of an entry's lists (`Brando.EditSession.Rows.merge/2`). An
  editor who moved none of the rows both have leaves them in the order others
  gave them. Otherwise this editor's order is the one there is. A new row stands
  beside its neighbour, wherever that stands by now: after the nearest row before
  it, in the list it was put in, that is still there, else before the nearest one
  after it, else last. Of two with one neighbour, this editor's is nearer.

  A row that has been saved since it was put in has the id it has in `current`.
  A picture's `"sequence"`, or a picked entry's, is its place, so one that only moved is
  not changed.

  Under `"table_rows"` a row is merged cell by cell: the editor's changes to
  it go onto the row as it is now. Its place says its `"sequence"`, so a row
  that only moved is not changed. One someone else removed stays removed. The
  same goes for a text or a setting under `"gallery_object_overrides"`, also when
  both were the first to write a caption for the picture.

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> before = [%{"uid" => "a"}, %{"uid" => "b"}]
      iex> mine = before ++ [%{"uid" => "c"}]
      iex> theirs = [%{"uid" => "b"}, %{"uid" => "d"}, %{"uid" => "a"}]
      iex> Ops.merge_list(before, mine, theirs) |> Enum.map(& &1["uid"])
      ["b", "c", "d", "a"]

  """
  @spec merge_list([map()], [map()], [map()], String.t() | nil) :: [map()]
  def merge_list(before, after_list, current, key \\ nil) do
    [had, mine, theirs] = for list <- [before, after_list, current], do: numbered(list, key)
    [was, now] = for rows <- [had, theirs], do: Map.new(rows)

    kept =
      for {name, item} <- mine,
          item <- kept_version(item, was[name], now[name], key),
          do: {name, with_id_of(item, now[name])}

    added = for {name, _item} = row <- theirs, not is_map_key(was, name), do: row
    rows = Map.merge(Map.new(added), Map.new(kept))
    [had, mine, theirs] = for rows <- [had, mine, theirs], do: Enum.map(rows, &elem(&1, 0))
    both = mine |> Rows.common(theirs) |> Rows.common(had)
    both = if both == Rows.common(had, both), do: Rows.common(theirs, both), else: both
    [theirs, mine] = for names <- [theirs, mine], do: Enum.filter(names, &is_map_key(rows, &1))
    for name <- both |> Rows.merge(theirs) |> Rows.merge(mine), do: rows[name]
  end

  @doc "Whether the rows both lists have are in another order in one of them."
  @spec moved?([map()], [map()], String.t()) :: boolean()
  def moved?(rows, others, key) do
    [rows, others] = for rows <- [rows, others], do: Enum.map(rows, &row_key(&1, key))
    Rows.common(rows, others) != Rows.common(others, rows)
  end

  # Rows with their names. Of two with one name, and of those without, each has its number.
  defp numbered(rows, key) do
    {rows, _seen} =
      Enum.map_reduce(rows, %{}, fn row, seen ->
        name = row_key(row, key)
        {{{name, seen[name]}, row}, Map.update(seen, name, 1, &(&1 + 1))}
      end)

    rows
  end

  # Editors who take a ref from the module at once each make a row of it. The
  # block has it once: `current` is without those of a name `after_list` adds.
  defp one_ref_per_name(before, after_list, current, "refs" = key) do
    had = Enum.map(before, &row_key(&1, key))
    added = &for %{"name" => name} = ref when is_binary(name) <- &1, row_key(ref, key) not in had, do: ref
    names = after_list |> added.() |> Enum.map(& &1["name"])
    current -- Enum.filter(added.(current), &(&1["name"] in names))
  end

  defp one_ref_per_name(_before, _after_list, current, _key), do: current

  # A save can have stored it since, or it can be in a gallery that is a new one
  defp with_id_of(item, nil), do: item
  defp with_id_of(item, now), do: item |> Map.delete("id") |> Map.merge(Map.take(now, ["id"]))

  # added by this editor, or changed by it: its version; left as it was
  # and removed by someone else: gone; left as it was: as it is now
  defp kept_version(item, nil, %{} = now, "gallery_object_overrides"),
    do: [changed_row(now, empty_caption(item), item)]

  defp kept_version(item, nil, _now, _key), do: [item]
  defp kept_version(_item, _was, nil, key) when key in @merged_by_field, do: []
  defp kept_version(item, was, now, key) when key in @merged_by_field, do: [changed_row(now, was, item)]

  defp kept_version(item, was, now, key) when key in ~w(gallery_objects block_identifiers),
    do: if(Map.delete(item, "sequence") == Map.delete(was, "sequence"), do: List.wrap(now), else: [item])

  defp kept_version(item, was, _now, _key) when was != item, do: [item]
  defp kept_version(_item, _was, nil, _key), do: []
  defp kept_version(_item, _was, now, _key), do: [now]

  defp changed_row(now, was, item) do
    was
    |> Map.delete("sequence")
    |> leaf_changes(Map.delete(item, "sequence"), [], [], :item)
    |> Enum.reduce(now, fn {_raw, path, value}, row -> put_path(row, path, value) end)
  end

  defp repeated_keys?(items, key) do
    keys = items |> Enum.map(&row_key(&1, key)) |> Enum.reject(&(&1 == :none))
    length(Enum.uniq(keys)) != length(keys)
  end

  @doc "The `identity/2` of a row as a map key: its value is a string."
  @spec row_key(term(), String.t()) :: {String.t(), String.t()} | :none
  def row_key(%{} = item, key) when not is_struct(item) do
    case identity(item, key) do
      {name, value} -> {name, to_string(value)}
      :none -> :none
    end
  end

  def row_key(_item, _key), do: :none

  defp first_by_key(items, key) do
    Enum.reduce(items, %{}, fn item, acc ->
      case row_key(item, key) do
        :none -> acc
        k -> Map.put_new(acc, k, item)
      end
    end)
  end

  defp lookup(_map, :none), do: nil
  defp lookup(map, k), do: Map.get(map, k)

  defp as_map(%{} = map), do: map
  defp as_map(_), do: %{}

  @doc "Whether a row has the `identity/2`."
  @spec same_item?(term(), {String.t(), term()}) :: boolean()
  def same_item?(%{} = item, {key, value}),
    do: to_string(Map.get(item, key)) == to_string(value) or (key in ~w(twin_id sync_uid) and by_id?(item, key, value))

  def same_item?(_item, _identity), do: false

  # The one that is left of two alike goes by the ID it was named with, too
  defp by_id?(%{"id" => id}, "twin_id", value) when id not in [nil, ""], do: to_string(id) == to_string(value)
  defp by_id?(%{"id" => id}, "sync_uid", value) when id not in [nil, ""], do: TableRow.name(%{id: id}) == value
  defp by_id?(_item, _key, _value), do: false

  @doc "The rows an `identity/2` names: one, unless two can't be told apart."
  @spec named([term()], {String.t(), term()} | :none) :: [term()]
  def named(_rows, :none), do: []
  def named(rows, identity), do: Enum.filter(rows, &same_item?(&1, identity))

  @doc "The first of the rows `named/2`, nil when there is none."
  @spec find_item([term()], {String.t(), term()} | :none) :: term() | nil
  def find_item(rows, identity), do: rows |> named(identity) |> List.first()

  @doc "What a page has for a row (`blockItems` in `unstored.js`), the names that are never another's first."
  @spec page_names(term()) :: [{String.t(), String.t() | number()}]
  def page_names(%{} = names) do
    for name <- ~w(uid sync_uid id key),
        value = names[name],
        (is_binary(value) and value != "") or is_number(value),
        do: {name, value}
  end

  def page_names(_none), do: []

  @doc """
  The one of `rows` that a page has `names` for; nil when it is gone. Another can have its
  key, or its sync uid in old data: what has another ID isn't it, nor what has another
  lasting name, where one side has no ID yet.
  """
  @spec named_by_page([params()], term()) :: map() | nil
  def named_by_page(rows, names) do
    names = page_names(names)
    rows = Enum.reject(rows, &another?(&1, names))
    Enum.find_value(names, &only_one(named(rows, &1)))
  end

  # Of two alike in a table each has its ID for a sync uid here (`mark_twins/2`), and not on
  # the page: an ID says it alone
  defp another?(row, names) do
    same = for {name, _} = its <- names, row[name] not in [nil, ""], into: %{}, do: {name, same_item?(row, its)}
    if is_map_key(same, "id"), do: not same["id"], else: false in Map.values(Map.delete(same, "key"))
  end

  defp only_one([row]), do: row
  defp only_one(_none_or_more), do: nil

  @doc "Where in `rows` that is."
  @spec item_index([term()], {String.t(), term()} | :none) :: non_neg_integer() | nil
  def item_index(rows, identity),
    do: with(row when row != nil <- find_item(rows, identity), do: Enum.find_index(rows, &(&1 === row)))

  ## State plumbing

  defp valid_position?(:end), do: true
  defp valid_position?({:key, key}), do: is_binary(key) and key != ""
  defp valid_position?(at), do: is_integer(at) and at >= 0

  # Put `uid` into a sibling list kept in key order. A key places it among
  # the keys; an index gets a key between the neighbours at that index. Two
  # editors' blocks with the same key sort by uid. Neighbours without keys,
  # or with equal keys, are keyed again around it.
  defp place(list, keys, uid, {:key, key}) do
    index = Enum.find_index(list, &({Map.get(keys, &1), &1} > {key, uid})) || length(list)
    {List.insert_at(list, index, uid), Map.put(keys, uid, key)}
  end

  defp place(list, keys, uid, at) do
    index = clamp(at, list)
    list = List.insert_at(list, index, uid)

    case key_between(list, keys, index) do
      {:ok, key} -> {list, Map.put(keys, uid, key)}
      :rekey -> {list, FractionalKey.rekey(list, Map.delete(keys, uid))}
    end
  end

  # The key between the neighbours of `index` in `list`, if they allow one.
  defp key_between(list, keys, index) do
    before = if index > 0, do: Map.get(keys, Enum.at(list, index - 1)), else: :start
    next = if index + 1 < length(list), do: Map.get(keys, Enum.at(list, index + 1)), else: :end

    case {bound(before, :start), bound(next, :end)} do
      {:missing, _} -> :rekey
      {_, :missing} -> :rekey
      {before, next} when is_nil(before) or is_nil(next) or before < next -> {:ok, FractionalKey.between(before, next)}
      _equal -> :rekey
    end
  end

  # A neighbour's key, nil for the start or end of the list, `:missing` for a
  # neighbour without a key.
  defp bound(edge, edge), do: nil
  defp bound(nil, _edge), do: :missing
  defp bound(key, _edge), do: key

  @doc """
  The same op with its position as a fractional key, worked out on `state`,
  the editor's view when they made it. What the editor meant by "between
  these two" then survives other editors' ops that arrive first. Ops without
  a position, or whose neighbours allow no key, come back unchanged.
  """
  @spec keyed(t(), op()) :: op()
  def keyed(%__MODULE__{} = state, {:insert, uid, at, params}) when at == :end or is_integer(at),
    do: {:insert, uid, key_at(state.order, state.keys, at), params}

  def keyed(%__MODULE__{} = state, {:insert, uid, at, params, authors}) when at == :end or is_integer(at),
    do: {:insert, uid, key_at(state.order, state.keys, at), params, authors}

  def keyed(%__MODULE__{} = state, {:insert_child, parent_uid, uid, at, params}) when at == :end or is_integer(at),
    do: {:insert_child, parent_uid, uid, child_key_at(state, parent_uid, at), params}

  def keyed(%__MODULE__{} = state, {:insert_child, parent_uid, uid, at, params, authors})
      when at == :end or is_integer(at),
      do: {:insert_child, parent_uid, uid, child_key_at(state, parent_uid, at), params, authors}

  def keyed(%__MODULE__{} = state, {:move_to_parent, uid, parent_uid, at}) when at == :end or is_integer(at),
    do: {:move_to_parent, uid, parent_uid, child_key_at(state, parent_uid, at)}

  def keyed(%__MODULE__{} = state, {:move, uid, to}) when is_integer(to),
    do: {:move, uid, key_at(List.delete(state.order, uid), state.keys, to)}

  def keyed(_state, op), do: op

  defp child_key_at(state, parent_uid, at), do: key_at(Map.get(state.child_order, parent_uid, []), state.keys, at)

  defp key_at(list, keys, at) do
    index = clamp(at, list)

    case key_between(List.insert_at(list, index, :__new__), keys, index) do
      {:ok, key} -> {:key, key}
      :rekey -> at
    end
  end

  @doc """
  Give `base`, rows that were just loaded, the keys `state` already uses
  for the same blocks, so ops that name those keys still land where their
  editors meant. Blocks only `base` knows get keys between their neighbours.
  Which block a new one is (`sources`) comes along.
  """
  @spec adopt_keys(t(), t()) :: t()
  def adopt_keys(%__MODULE__{} = base, %__MODULE__{} = state) do
    keys =
      [base.order | Map.values(base.child_order)]
      |> Enum.reduce(Map.merge(base.keys, state.keys), &FractionalKey.rekey/2)
      |> Map.take(Map.keys(base.statuses))

    new = for {uid, :inserted} <- state.statuses, not known?(base, uid), do: uid
    sources = state.sources |> Map.take(new) |> Map.merge(base.sources)
    %{base | keys: keys, sources: sources, synced?: base.synced? or state.synced?}
  end

  defp clamp(:end, list), do: length(list)
  defp clamp(at, list), do: min(at, length(list))

  # The fewest blocks whose move explains the new order: all but the longest
  # run that kept its own
  defp moved(same, same), do: []

  defp moved(before, order) do
    places = before |> Enum.with_index() |> Map.new()

    kept =
      order
      |> Enum.reduce([], fn uid, runs ->
        # the best run of each length so far, longest first
        {longer, shorter} = Enum.split_while(runs, fn [last | _] -> places[last] > places[uid] end)
        Enum.drop(longer, -1) ++ [[uid | List.first(shorter, [])] | shorter]
      end)
      |> List.first([])

    order -- kept
  end

  defp sanitize_order(uids, current) do
    known = MapSet.new(current)
    sanitized = uids |> Enum.uniq() |> Enum.filter(&MapSet.member?(known, &1))
    # a reorder must never lose blocks — anything the new list forgot keeps
    # its relative order at the end
    sanitized ++ Enum.reject(current, &(&1 in sanitized))
  end

  # remove uid from its current position (root order or its parent's children)
  defp detach(state, uid) do
    case Map.get(state.parents, uid) do
      nil ->
        %{state | order: List.delete(state.order, uid)}

      parent_uid ->
        %{
          state
          | parents: Map.delete(state.parents, uid),
            child_order: Map.update(state.child_order, parent_uid, [], &List.delete(&1, uid))
        }
    end
  end

  defp attach_child(state, parent_uid, uid, at, params, by) do
    {siblings, keys} = place(Map.get(state.child_order, parent_uid, []), state.keys, uid, at)

    state = %{
      state
      | parents: Map.put(state.parents, uid, parent_uid),
        child_order: Map.put(state.child_order, parent_uid, siblings),
        keys: keys,
        statuses: Map.put(state.statuses, uid, :inserted)
    }

    state |> mark(uid, :inserted, by) |> register_params(uid, params, :block, by)
  end

  # Store a diff under uid, splitting any nested children params
  # (duplicate/paste/recovery inserts carry whole subtrees) into per-uid
  # diffs + registered structure. The stored diff keeps its "children" key
  # only as dead weight for :update ops — materialization ignores it.
  defp register_params(state, uid, params, shape, by, opts \\ []) do
    {block_params, put_back} =
      case shape do
        :entry_block -> {Map.get(params, "block", %{}), &Map.put(params, "block", &1)}
        :block -> {params, & &1}
      end

    {children_params, block_params} = pop_children(block_params)

    block_params =
      if Keyword.get(opts, :merge?, false) do
        deep_merge_params(stored_block_params(state, uid), block_params)
      else
        block_params
      end

    # a list set whole says which table rows there are
    removed = Map.get(state.removed_rows, uid, MapSet.new())
    state = put_removed_rows(state, uid, MapSet.difference(removed, row_names(block_params["table_rows"] || [])))
    diff = put_back.(block_params)
    state = mark_params(state, uid, Map.get(state.diffs, uid, %{}), diff, by)
    state = %{state | diffs: Map.put(state.diffs, uid, diff)}

    register_children_params(state, uid, children_params, by)
  end

  # Only ever called for `:block` (merging is child-only — see below), so the
  # stored diff is already block-shaped and needs no unwrapping.
  defp stored_block_params(state, uid), do: Map.get(state.diffs, uid, %{})

  # A child block's `validate_block` clause rebases on `apply_changes/1`, so the
  # diff it emits is a DELTA since the previous validate — not a cumulative diff
  # vs. the persisted row. Replacing the stored diff wholesale therefore dropped
  # every earlier edit: type in `description`, then in `anchor`, and the
  # description silently reverted at save.
  #
  # Roots keep replace semantics deliberately. They rebase on `changeset.data`,
  # so their diffs are already cumulative vs. the DB, and merging them would be a
  # bug in the other direction — a field the user edited and then reverted back
  # to its stored value emits no change at all, so the stale value would be
  # resurrected from the previous diff. A carry (`carry/3`) is different: the
  # stored diff is other editors' work, so `carry_update/3` merges a carried
  # root diff into it by field, the carried fields winning.
  #
  # Maps merge recursively. Relation lists (refs/vars/table_rows) merge ELEMENTWISE
  # BY IDENTITY, which is the case that matters most and the one that is easy to
  # get wrong: `changes_to_params/1` emits nested relations as LISTS, not
  # index-keyed maps (`change_value/1` on a list), so a naive "maps recurse,
  # everything else replaces" merge silently drops the earlier round's edits for
  # exactly the fields most likely to hold programmatic state. Pick an image on
  # ref A, then on ref B, and A's image would be gone before it reached SQL.
  #
  # The NEW list alone defines membership; the old one only contributes field
  # history for rows that appear in both. That asymmetry is deliberate and the
  # subtle part: when a relation key is present at all, its list is COMPLETE —
  # `change_value/1` maps every element — and a row the user deleted is dropped
  # from it (`:replace`/`:delete` changesets become `:drop`). Carrying old-only
  # rows over would therefore resurrect deleted refs, which is the same class of
  # bug in the opposite direction. A row with no identity on either side can't be
  # correlated, so it is taken from the new list as-is.
  #
  # A selection's metas are one value: changes by leaf (`{:merge, changes}`)
  # are put over what the diff holds, and a whole map replaces it, as it
  # replaces the stored map at the cast (`Brando.Content.IdentifierMetas`).
  defp deep_merge_params(old, {:merge, _} = new), do: combine_metas(old, new)

  defp deep_merge_params(old, new) when is_map(old) and is_map(new) do
    Map.merge(old, new, fn
      "identifier_metas", _old_value, new_value when not is_tuple(new_value) ->
        new_value

      key, [_ | _] = old_rows, new_rows when is_list(new_rows) ->
        by_name = first_by_key(old_rows, key)
        Enum.map(new_rows, &deep_merge_params(lookup(by_name, row_key(&1, key)), &1))

      _key, old_value, new_value ->
        deep_merge_params(old_value, new_value)
    end)
  end

  defp deep_merge_params(_old, new), do: new

  defp pop_children(params) when is_map(params) do
    case Map.pop(params, "children") do
      {children, rest} when is_list(children) -> {children, rest}
      {_, rest} -> {[], rest}
    end
  end

  defp register_children_params(state, _parent_uid, [], _by), do: state

  defp register_children_params(state, parent_uid, children_params, by) do
    Enum.reduce(children_params, state, &register_child_params(&2, parent_uid, &1, by))
  end

  defp register_child_params(state, parent_uid, child_params, by) do
    case Map.get(child_params, "uid") do
      uid when is_binary(uid) ->
        if known?(state, uid) do
          # subtree re-registration (e.g. a re-propagated insert) — keep
          # existing structure, refresh the diff
          register_params(state, uid, child_params, :block, by)
        else
          attach_child(state, parent_uid, uid, :end, child_params, by)
        end

      _ ->
        state
    end
  end

  defp change_value(%Changeset{action: action}) when action in [:replace, :delete], do: :drop

  # A real schema changeset (has __meta__) can be partially cast by id-matching,
  # so ship only its changes plus the pk to match on.
  defp change_value(%Changeset{data: %{__meta__: _}} = cs), do: cs |> changes_to_params() |> put_data_pk(cs)

  # Embedded-schema changesets (no __meta__, e.g. polymorphic ref data) have no
  # pk to match on — snapshot their full applied state instead.
  defp change_value(%Changeset{} = cs), do: snapshot_params(cs)

  defp change_value(list) when is_list(list) do
    list
    |> Enum.map(&change_value/1)
    |> Enum.reject(&(&1 == :drop))
  end

  # schema/embed structs placed with put_change (e.g. ref data blocks) must
  # become castable maps — cast/4 raises on struct params
  defp change_value(%mod{} = struct) do
    if function_exported?(mod, :__schema__, 1) do
      struct_to_params(struct)
    else
      struct
    end
  end

  defp change_value(other), do: other

  defp put_data_pk(params, %Changeset{data: %GalleryObject{id: id} = object}) when not is_nil(id),
    do: Map.merge(%{"id" => id, "uid" => GalleryObject.name(object)}, params)

  defp put_data_pk(params, %Changeset{data: %Ref{id: id} = ref}) when not is_nil(id),
    do: put_saved_name(params, ref, "refs")

  defp put_data_pk(params, %Changeset{data: %Var{id: id} = var}) when not is_nil(id),
    do: put_saved_name(params, var, "vars")

  defp put_data_pk(params, %Changeset{data: %TableRow{id: id} = row}) when not is_nil(id),
    do: put_saved_name(params, row, "table_rows")

  defp put_data_pk(params, %Changeset{data: %schema{} = data}) do
    if function_exported?(schema, :__schema__, 1) do
      schema.__schema__(:primary_key)
      |> Enum.reduce(params, &put_pk_value(&2, &1, Map.get(data, &1)))
    else
      params
    end
  end

  defp put_data_pk(params, _), do: params

  defp put_saved_name(params, %{id: id} = row, key), do: row |> saved_name(key) |> Map.put("id", id) |> Map.merge(params)

  defp put_pk_value(params, _pk_field, nil), do: params
  defp put_pk_value(params, pk_field, value), do: Map.put_new(params, to_string(pk_field), value)
end

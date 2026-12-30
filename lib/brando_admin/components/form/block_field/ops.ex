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
    by field, the carried fields winning, as for children; for a rejoin,
    its row lists merge by row as well (`carry/4`, `lists: :merge`). A field the carried diff lacks keeps the
    target's value, including one its editor set back to the saved value
    with a whole-form `{:update, ...}`, which sends no key for it. A
    recovery copy holds each root it changed whole (`restore_draft`), so it
    still sets every field of such a root.
  * Inserted params may carry a nested children tree (duplicate/paste/
    recovery); `apply_op/2` splits it into per-uid diffs and registers the
    structure, keeping the one-diff-per-uid invariant.
  * A block's table row exists from the op that added it to the op that
    removed it. A row an editor removed is noted in `removed_rows`, by every
    name it had (its sync uid, its id), so an op made by someone who still
    had it changes nothing, whatever order they arrive in, after a save and
    after a rejoin too (`put_table_rows/4`).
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
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.FractionalKey
  alias Ecto.Changeset

  defstruct order: [],
            parents: %{},
            child_order: %{},
            diffs: %{},
            statuses: %{},
            db_ids: %{},
            rel_ids: %{},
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
          rel_ids: %{optional(uid()) => %{optional({String.t(), String.t()}) => term()}},
          row_order: %{optional(uid()) => %{optional(String.t()) => [term()]}},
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

  @typedoc "What names the saved rows of a block, and of the blocks in it (`saved_names/1`)."
  @type saved_names :: %{rel_ids: map(), row_order: map()}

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
          | {:move_to_parent, uid(), new_parent :: uid(), position(), saved_names()}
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
          rel_ids: put_rel_ids(state.rel_ids, entry_block.block),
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
          rel_ids: put_rel_ids(state.rel_ids, child),
          row_order: put_row_order(state.row_order, child)
      }

      register_persisted_children(state, child)
    end)
  end

  defp register_persisted_children(state, _block_without_loaded_children), do: state

  # The ids of a block's rows, by what names them without an id: a ref by its
  # uid, a var by its key, a table row by its sync uid. A diff taken while
  # the block was new names its rows that way, and keeps naming them so when
  # it is replayed after a save gave them ids (`fill_rel_ids/2`).
  @rel_identities [{"refs", :uid}, {"vars", :key}, {"table_rows", :sync_uid}]

  # The ids of a table row's cells are kept with them, each under its row's
  # id and its own key: every row has the same keys.
  @cells "table_rows.vars"

  # Lists whose items are merged field by field (`merge_list/4`)
  @merged_by_field ~w(table_rows gallery_object_overrides)

  # What names a list item, in order (`identity/2`).
  @row_identities ~w(id uid key sync_uid)
  @content_identities %{"options" => ~w(value), "gallery_objects" => ~w(image_id video_id)}

  # The ids of a block's rows, in their order, by relation: the rows as
  # they are saved, for a rejoin whose session has no change to them
  # (`carry/4`).
  defp put_row_order(row_order, %{uid: uid} = block) do
    ids =
      for {key, _field} <- @rel_identities,
          rows = Map.get(block, String.to_existing_atom(key)),
          is_list(rows),
          into: %{},
          do: {key, for(%{id: id} <- rows, not is_nil(id), do: id)}

    Map.put(row_order, uid, ids)
  end

  # Rows that share a name, as two variables of a module can share a key, are
  # not named by it: they go by their ids alone.
  defp put_rel_ids(rel_ids, %{uid: uid} = block) do
    ids =
      for {key, field} <- @rel_identities,
          rows = Map.get(block, String.to_existing_atom(key)),
          is_list(rows),
          {name, id} <- ids_by_name(rows, field),
          into: %{},
          do: {{key, name}, id}

    ids = block |> Map.get(:table_rows) |> cell_ids() |> Map.merge(ids)
    if ids == %{}, do: rel_ids, else: Map.put(rel_ids, uid, ids)
  end

  defp cell_ids(rows) when is_list(rows) do
    for %{id: row_id, vars: vars} when not is_nil(row_id) and is_list(vars) <- rows,
        {key, id} <- ids_by_name(vars, :key),
        into: %{},
        do: {{@cells, cell_name(row_id, key)}, id}
  end

  defp cell_ids(_not_loaded), do: %{}

  defp ids_by_name(rows, field) do
    for {name, [%{id: id}]} when name not in [nil, ""] and not is_nil(id) <- Enum.group_by(rows, &Map.get(&1, field)),
        do: {to_string(name), id}
  end

  defp cell_name(row_id, key), do: "#{row_id}/#{key}"

  @doc """
  Keep the row ids (`rel_ids`) of `uids` only, and of the blocks with a
  diff.

  A diff names a block's rows by uid only when they were new, so only a
  block that has unsaved work, or had it when a save gave its rows ids,
  needs them. The edit session keeps the rest out of its state: for a long
  entry they are most of its size.

  `row_order` goes the same way. With `rows: :all` both stay whole: the
  session keeps them in its base, the rows as they are saved, which a
  rejoin merges lists against (`carry/4`): a rejoiner may name a row by
  the uid it had while new, after a save gave it an id.
  """
  @spec keep_rel_ids(t(), Enumerable.t(), keyword()) :: t()
  def keep_rel_ids(%__MODULE__{} = state, uids \\ [], opts \\ []) do
    if opts[:rows] == :all do
      state
    else
      keep = state.diffs |> Enum.reject(fn {_uid, diff} -> diff == %{} end) |> Enum.map(&elem(&1, 0)) |> Enum.concat(uids)
      %{state | rel_ids: Map.take(state.rel_ids, keep), row_order: Map.take(state.row_order, keep)}
    end
  end

  @doc "`state` with the row ids (`rel_ids`) and the row order `rows` has for `uids`."
  @spec take_rel_ids(t(), t(), [uid()]) :: t()
  def take_rel_ids(%__MODULE__{} = state, %__MODULE__{} = rows, uids) do
    %{
      state
      | rel_ids: Map.merge(state.rel_ids, Map.take(rows.rel_ids, uids)),
        row_order: Map.merge(state.row_order, Map.take(rows.row_order, uids))
    }
  end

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
  What names the saved rows of `block`, and of the blocks in it, without their
  ids: a move of it sends them (`apply_op/2`).
  """
  @spec saved_names(struct()) :: saved_names()
  def saved_names(%{uid: _} = block) do
    %__MODULE__{rel_ids: put_rel_ids(%{}, block), row_order: put_row_order(%{}, block)}
    |> register_persisted_children(block)
    |> Map.take([:rel_ids, :row_order])
  end

  defp fill_rel_ids(block_params, nil), do: block_params

  defp fill_rel_ids(block_params, ids) do
    Enum.reduce(@rel_identities, block_params, fn {key, _field}, params ->
      case params do
        %{^key => rows} when is_list(rows) -> Map.put(params, key, fill_row_ids(rows, key, ids))
        _ -> params
      end
    end)
  end

  defp fill_row_ids(rows, key, ids), do: Enum.map(rows, &fill_row_id(&1, key, ids))

  defp fill_row_id(%{} = row, key, ids) do
    {_, field} = List.keyfind(@rel_identities, key, 0)
    row = fill_id(row, field, &Map.get(ids, {key, &1}))

    case row do
      %{"id" => id, "vars" => cells} when key == "table_rows" and id not in [nil, ""] and is_list(cells) ->
        Map.put(row, "vars", fill_cell_ids(cells, id, ids))

      _ ->
        row
    end
  end

  defp fill_row_id(row, _key, _ids), do: row

  defp fill_cell_ids(cells, row_id, ids),
    do: Enum.map(cells, fn cell -> fill_id(cell, :key, &Map.get(ids, {@cells, cell_name(row_id, &1)})) end)

  defp fill_id(%{} = row, field, id_of) do
    with id when id in [nil, ""] <- Map.get(row, "id"),
         name when name not in [nil, ""] <- Map.get(row, to_string(field)),
         rel_id when not is_nil(rel_id) <- id_of.(to_string(name)) do
      Map.put(row, "id", rel_id)
    else
      _ -> row
    end
  end

  defp fill_id(row, _field, _id_of), do: row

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

        {:ok, state |> mark(uid, :inserted, by) |> register_params(uid, params, :entry_block, by)}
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
        {:ok, attach_child(state, parent_uid, uid, at, params, by)}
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

  # An editor's move. It says where the block goes and nothing about what is in
  # it, so what others change there stays, whichever comes first. The block's
  # diff stays one against its saved row, and whoever casts it fills it from
  # that row (`BlockField.fill_moved/3`).
  #
  # Under the new parent it is shown as new rows, which an edit names without
  # their ids, while an edit made before the move names them by id. With the
  # names both are one row. Rows saved since have others: the state's win. The
  # diffs say the blocks have unsaved work, so the names are kept
  # (`keep_rel_ids/3`).
  def apply_op(
        %__MODULE__{} = state,
        {:move_to_parent, uid, parent_uid, at, %{rel_ids: rel_ids, row_order: row_order}},
        by
      ) do
    with {:ok, state} <- apply_op(state, {:move_to_parent, uid, parent_uid, at}, by) do
      moved = Enum.filter([uid | descendants(state, uid)], &(state.statuses[&1] == :persisted))

      diffs =
        Enum.reduce(moved, state.diffs, fn uid, diffs ->
          Map.update(diffs, uid, %{"uid" => uid}, &Map.put_new(&1, "uid", uid))
        end)

      rel_ids = Map.merge(rel_ids, state.rel_ids)
      {:ok, %{state | rel_ids: rel_ids, row_order: Map.merge(row_order, state.row_order), diffs: diffs}}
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
  The blocks an op names as changed (`Replica.changed/1`).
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
  def op_uids({:move_to_parent, uid, parent, _at, _names}), do: [uid, parent]
  def op_uids({:remap_slot, uid, _destination, _params}), do: [uid]
  def op_uids({:reorder_children, parent, _uids}), do: [parent]
  def op_uids({:move, uid, _to, _from}), do: [uid]
  def op_uids({:reorder_children, parent, _uids, _expected}), do: [parent]
  def op_uids(_op), do: []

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
    |> fill_rel_ids(Map.get(state.rel_ids, uid))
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
    |> Brando.Drafts.Params.preserve_invalid(changeset)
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
    params = changeset |> Changeset.apply_changes() |> struct_to_params()
    Brando.Drafts.Params.preserve_invalid_tree(params, changeset)
  end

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

  defp struct_to_params(%mod{} = struct) do
    field_params =
      Map.new(mod.__schema__(:fields), fn field ->
        {to_string(field), struct |> Map.get(field) |> change_value()}
      end)

    field_params =
      if mod == Brando.Content.Block && struct.slot_remap,
        do: Map.put(field_params, "slot_remap", struct.slot_remap),
        else: field_params

    mod.__schema__(:associations)
    |> Enum.filter(&(&1 in @snapshot_assocs and not (mod == Brando.Content.Var and &1 == :gallery)))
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
  with the one held there: the target's other fields stay. The block's
  lists of rows (refs, vars, table rows) merge by row, keeping each side's
  additions, removals and changes (`carry_list/4`); a list below them keeps
  the carried side's items, with `lists: :merge` (a rejoin,
  `Brando.EditSession.Data`) merged so too. With `lists: :whole` the carried
  side's lists are the ones there are (a recovery copy). A rejoin gives what
  its last session had confirmed of `state`, and the ops it had not, as
  `:unconfirmed` (`table_changes/6`).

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
    without_gone = &(&1 |> drop_table_rows(removed_there) |> drop_table_rows(rows_gone(old_base, rows)))
    state = without_gone.(state)
    unconfirmed = with {%__MODULE__{} = confirmed, ops} <- opts[:unconfirmed], do: {without_gone.(confirmed), ops}
    acc = {adopt_keys(new_base, state), []}
    acc = Enum.reduce(state.deleted, acc, &carry_delete/2)
    acc = state |> inserted_tops() |> Enum.reduce(acc, &carry_insert(&1, &2, state))

    acc =
      state.diffs
      |> Enum.filter(fn {uid, diff} -> diff != %{} and state.statuses[uid] == :persisted end)
      |> Enum.sort_by(fn {uid, _} -> depth(state, uid) end)
      |> Enum.reduce(acc, &carry_update(&1, &2, state, {lists, old_base, rows, unconfirmed}))

    acc = state |> moved_children(old_base) |> Enum.reduce(acc, &carry_move(&1, &2, state))

    {carried, conflicts} = acc
    carried = carry_order(carried, state, old_base, new_base)

    %{removed_rows: removed_rows} =
      keep_removed_rows(%{carried | row_order: rows.row_order, rel_ids: rows.rel_ids}, state, old_base)

    bins = Map.merge(carried.bins, Map.reject(state.bins, fn {uid, _} -> known?(carried, uid) end))
    carried = carry_authors(%{carried | removed_rows: removed_rows, bins: bins}, state, new_base, unconfirmed)
    {carry_row_bins(carried, held, lists), Enum.reverse(conflicts)}
  end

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

  # Persisted blocks the editors moved to another parent.
  defp moved_children(state, old_base) do
    state.parents
    |> Enum.filter(fn {uid, parent} ->
      state.statuses[uid] == :persisted and Map.has_key?(old_base.statuses, uid) and old_base.parents[uid] != parent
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
  The new blocks `held` added (the tops of their subtrees) that `state`
  has as well, still unsaved, in another version: their own or their
  descendants' params, or the blocks under them, differ. (A block `state`
  has saved since is a row there, which holds no params to compare.)

  `carry/4` leaves a new block the target already has as it is there. A
  rejoining editor who held another version of it gets its own back as a
  copy (`Brando.EditSession`).
  """
  @spec diverged_inserts(t(), t()) :: [uid()]
  def diverged_inserts(%__MODULE__{} = held, %__MODULE__{} = state) do
    held
    |> inserted_tops()
    |> Enum.filter(&(state.statuses[&1] == :inserted and new_subtree(held, &1) != new_subtree(state, &1)))
  end

  # What the block holds, whichever way it got its params: as inserted,
  # or as a carry stored it (`carry_insert/3`), with its position, render
  # artifacts and children params in or out.
  defp new_subtree(state, uid) do
    uids = [uid | descendants(state, uid)]
    child_order = state.child_order |> Map.take(uids) |> Map.reject(fn {_uid, children} -> children == [] end)
    {Map.new(uids, &{&1, comparable(state, &1)}), child_order}
  end

  @incidental ~w(sequence rendered_html rendered_at children)

  defp comparable(state, uid) do
    diff = Map.get(state.diffs, uid, %{})

    if uid in state.order,
      do: diff |> Map.drop(@incidental) |> Map.update("block", %{}, &Map.drop(&1, @incidental)),
      else: Map.drop(diff, @incidental)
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

  defp carry_update({uid, diff}, {acc, conflicts}, state, {lists, old_base, rows, unconfirmed}) do
    if known?(acc, uid) do
      # Rows just loaded hold no diff, but live session state can (a
      # rejoin, a recovery copy), so the diff is merged with the one held
      # there. An `:update` replaces a root's diff and merges a child's onto
      # its own, which the merged diff already holds. A row one side named
      # by uid while it was new, and the other by the id a save gave it, is
      # one row: both are named by id first.
      root? = uid in acc.order

      ids =
        [state, rows, acc] |> Enum.map(&Map.get(&1.rel_ids, uid, %{})) |> Enum.reduce(&Map.merge(&2, &1))

      now = acc.diffs |> Map.get(uid, %{}) |> fill_diff_ids(root?, ids)
      diff = fill_diff_ids(diff, root?, ids)
      {diff, changes} = table_changes(diff, now, uid, root?, ids, unconfirmed)
      at = {:block, base_row_ids(old_base, uid)}

      diff =
        case lists do
          :merge ->
            now |> with_saved_rows(diff, root?, rows, uid) |> carry_merge(diff, at)

          :carried ->
            deep_merge_params(now, now |> with_saved_rows(diff, root?, rows, uid) |> merge_row_lists(diff, root?, at))

          :whole ->
            deep_merge_params(now, diff)
        end

      # the block keeps the names it was merged by: a save's replay of the
      # merge (`rejoin_log/3`) and its materialization name its rows so.
      # `changes` are made on its saved rows, which live state has only for
      # a block with unsaved work (`keep_rel_ids/3`)
      acc = take_rel_ids(acc, rows, [uid])
      acc = if ids == %{}, do: acc, else: %{acc | rel_ids: Map.put(acc.rel_ids, uid, ids)}
      acc = carry_apply(acc, {:update, uid, diff})
      {if(changes == [], do: acc, else: carry_apply(acc, {:set_fields, uid, changes, nil})), conflicts}
    else
      {acc, [uid | conflicts]}
    end
  end

  # `diff` with its lists of rows merged with the ones there are: a row the
  # write added stays, one it removed goes.
  defp merge_row_lists(now, diff, root?, at) do
    Enum.reduce(@rel_identities, diff, fn {key, _field}, diff ->
      current = row_list(now, key, root?)
      carried = row_list(diff, key, root?)
      if current && carried, do: put_row_list(diff, key, root?, carry_list(key, current, carried, at)), else: diff
    end)
  end

  # A list op leaves every row of a table whole, so the rows a rejoiner
  # holds do not say which cell it changed, or whether it moved one. Its
  # unconfirmed ops do: the rows it had confirmed go under the session's
  # (`now`), and the ops' changes, returned with the diff, are made again on
  # the result.
  defp table_changes(diff, _now, _uid, _root?, _ids, nil), do: {diff, []}

  defp table_changes(diff, now, uid, root?, ids, {confirmed, ops}) do
    if Enum.any?(ops, &sets_rows?(&1, uid)) do
      {diff, []}
    else
      now = table_rows(now, root?)
      was = confirmed.diffs |> Map.get(uid, %{}) |> fill_diff_ids(root?, ids) |> table_rows(root?)

      diff = if was, do: put_rows(diff, root?, put_under(was, now || [])), else: drop_rows(diff, root?)
      changes = Enum.flat_map(ops, &field_changes(&1, uid))
      {diff, Enum.filter(changes, fn {path, value} -> table_rows_change(path, value) end)}
    end
  end

  # Whose work the carried state holds: the author of a value goes with it. The
  # carried side's values win, also those its editor didn't change, so what the
  # target's editors changed there is gone with its author. Table rows are the
  # target's, but for the changes made in them again (`table_changes/6`).
  defp carry_authors(carried, state, new_base, unconfirmed) do
    [state.authors, carried.authors]
    |> Enum.flat_map(&Map.keys/1)
    |> Enum.uniq()
    |> Enum.reduce(%{carried | authors: %{}}, fn uid, acc ->
      ids = Map.get(carried.rel_ids, uid, %{})
      theirs = state |> marks(uid) |> name_by_ids(ids)
      here = carried |> marks(uid) |> name_by_ids(ids)
      put_marks(acc, uid, carried_marks(carried, uid, theirs, here, {state, new_base, ids, unconfirmed}))
    end)
  end

  defp carried_marks(carried, uid, theirs, here, {state, new_base, ids, unconfirmed}) do
    cond do
      not known?(carried, uid) ->
        removal_marks(carried, uid, Map.merge(here, theirs))

      state.statuses[uid] != :inserted ->
        diff = state.diffs |> Map.get(uid, %{}) |> fill_diff_ids(uid in state.order, ids)
        held = carried_changes(here, theirs, &(fetch_part(diff, &1) != :error), remade_rows(unconfirmed, uid))
        only_held(held, Map.get(carried.diffs, uid, %{}))

      # a new block both have is the target's (`carry_insert/3`)
      known?(new_base, uid) ->
        here

      true ->
        theirs
    end
  end

  # `sets?`: whether the carried block's diff has a part. Rows whose changes
  # were made again (`remade`) are the target's but for those.
  defp carried_changes(here, theirs, sets?, remade) do
    targets? = &(remade != nil and table_part?(&1))
    gone? = &(is_list(&1) and not is_map_key(theirs, &1) and sets?.(&1) and not targets?.(&1))

    here
    |> Map.reject(fn {part, _} -> gone?.(part) end)
    |> Map.merge(theirs, fn part, ours, value -> if(targets?.(part) and part not in remade, do: ours, else: value) end)
    |> Map.delete(:removed)
  end

  defp removal_marks(state, uid, marks), do: if(uid in state.deleted, do: Map.take(marks, [:removed]), else: %{})

  defp remade_rows({_confirmed, ops}, uid) do
    unless Enum.any?(ops, &sets_rows?(&1, uid)),
      do: for({path, _value} <- Enum.flat_map(ops, &field_changes(&1, uid)), do: Authors.address(path))
  end

  defp remade_rows(_none, _uid), do: nil

  defp table_part?(["block" | part]), do: table_part?(part)
  defp table_part?([{"table_rows", _name} | _part]), do: true
  defp table_part?(["table_rows"]), do: true
  defp table_part?(_part), do: false

  # Whether an op can set a block's rows other than by a change to them
  defp sets_rows?(op, uid) do
    elem(op, 0) in [:carry, :replace_state, :restore] or
      (elem(op, 0) in [:update, :insert, :insert_child, :remap_slot] and uid in op_uids(op))
  end

  defp field_changes({:set_field, uid, path, value, _rev}, uid), do: [{path, value}]
  defp field_changes({:set_fields, uid, changes, _rev}, uid), do: changes
  defp field_changes(_op, _uid), do: []

  # The rows of `now` in their order, with what only `was` has
  defp put_under(was, now) do
    was_by = first_by_key(was, "table_rows")

    []
    |> merge_list(now, was, "table_rows")
    |> Enum.map(&fill(&1, lookup(was_by, row_key(&1, "table_rows")), "table_rows"))
  end

  defp fill(%{} = now, %{} = was, _key) when not is_struct(now) and not is_struct(was),
    do: Map.merge(was, now, fn key, was, now -> fill(now, was, key) end)

  defp fill(now, was, "vars") when is_list(now) and is_list(was) do
    was_by = first_by_key(was, "vars")
    Enum.map(now, &fill(&1, lookup(was_by, row_key(&1, "vars")), "vars"))
  end

  defp fill(now, _was, _key), do: now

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
  # `at` is `{:block, base_ids}` in the block's own params (a root's
  # `"block"` included), whose lists are its rows, and `:nested` below.
  defp carry_merge(now, value, at)
       when is_map(now) and is_map(value) and not is_struct(now) and not is_struct(value),
       do: Map.merge(now, value, &carry_merge(&1, &2, &3, at))

  defp carry_merge(_now, value, _at), do: value

  defp carry_merge(_key, now, {:merge, _} = value, _at), do: combine_metas(now, value)
  defp carry_merge(key, now, value, at) when is_list(now) and is_list(value), do: carry_list(key, now, value, at)
  defp carry_merge("block", now, value, {:block, _} = at), do: carry_merge(now, value, at)
  defp carry_merge(_key, now, value, _at), do: carry_merge(now, value, :nested)

  # A list the rejoiner's diff has and the session's lacks is the rows as
  # they are saved, in their order (`rows`): rows saved while the rejoiner
  # was away are among them, and its list would drop them.
  defp with_saved_rows(now, diff, root?, rows, uid) do
    saved = saved_row_lists(rows, uid)
    {now_block, diff_block} = if root?, do: {Map.get(now, "block", %{}), Map.get(diff, "block", %{})}, else: {now, diff}

    filled =
      Enum.reduce(saved, now_block, fn {key, rows}, block ->
        if is_list(diff_block[key]) and not Map.has_key?(block, key), do: Map.put(block, key, rows), else: block
      end)

    if root?, do: Map.put(now, "block", filled), else: filled
  end

  # The block's saved rows by id, by relation, when the state has them
  # (`keep_rel_ids/3`).
  defp saved_row_lists(%__MODULE__{} = rows, uid),
    do: rows.row_order |> Map.get(uid, %{}) |> Map.new(fn {key, ids} -> {key, Enum.map(ids, &%{"id" => &1})} end)

  # The ids of the rows the rejoiner's rows had, by relation
  # (`row_order`): a saved row it lacks that is not among them was saved
  # while it was away, not removed by it.
  defp base_row_ids(%__MODULE__{} = base, uid) do
    base.row_order |> Map.get(uid, %{}) |> Map.new(fn {key, ids} -> {key, MapSet.new(ids, &to_string/1)} end)
  end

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
  # A saved row the rejoiner's own rows did not have (`base_row_ids/2`) was
  # saved while it was away: it stays.
  #
  # Below a row (`:nested`), an item without an id may be named by id on
  # the other side (a gallery object by its image, before a save gave it a
  # row), and only the block's own rows have ids to resolve that by
  # (`fill_diff_ids/3`): such a list is the rejoiner's.
  defp carry_list(key, current, carried, at) do
    named = Enum.map(current, &row_key(&1, key))
    carried_named = Enum.map(carried, &row_key(&1, key))

    cond do
      :none in named or :none in carried_named or repeated?(named) or repeated?(carried_named) ->
        carried

      at == :nested and not Enum.all?(current ++ carried, &saved_row?/1) ->
        deep_merge_params(current, carried)

      true ->
        known = with {:block, ids} <- at, do: Map.get(ids, key)
        merge_rows(key, current, named, carried, carried_named, known)
    end
  end

  defp merge_rows(key, current, named, carried, carried_named, known) do
    in_current = MapSet.new(named)
    current_by = Map.new(Enum.zip(named, current))

    before =
      (carried ++ current)
      |> Enum.filter(&(saved_row?(&1) and (not is_struct(known, MapSet) or MapSet.member?(known, to_string(&1["id"])))))
      |> Enum.map(&identity_only(&1, key))
      |> Enum.uniq()

    # The rejoiner's saved rows the session no longer has are left out; the
    # session's saved rows the rejoiner lacks are in `before`, so they stay
    # out too; the new rows of both come through.
    after_list =
      carried
      |> Enum.zip(carried_named)
      |> Enum.reject(fn {row, k} -> saved_row?(row) and k not in in_current end)
      |> Enum.map(&elem(&1, 0))

    before
    |> merge_list(after_list, one_ref_per_name(before, after_list, current, key), key)
    |> Enum.map(fn item ->
      case Map.fetch(current_by, row_key(item, key)) do
        {:ok, now} -> carry_merge(now, item, :nested)
        :error -> item
      end
    end)
  end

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
        # named as the merge named them: a row the rejoiner had new may be
        # a row with an id by now
        ids = Map.merge(Map.get(carried.rel_ids, uid, %{}), Map.get(merged.rel_ids, uid, %{}))
        diff = fill_diff_ids(diff, root?, ids)
        now_diff = now.diffs |> Map.get(uid, %{}) |> fill_diff_ids(root?, ids)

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

  @doc "What identifies a row of the list `key`, without the rest of it. An entry that was picked has another id in a block that moved."
  @spec identity_only(params(), String.t()) :: params()
  def identity_only(row, key) do
    {name, _value} = with(:none <- identity(row, key), do: lasting_name(row, key))
    picked = if key == "block_identifiers", do: ["identifier_id"], else: []
    Map.take(row, Enum.uniq([name | @row_identities] ++ picked))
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
  identity (`id`, `uid`, `key` or `sync_uid`) rather than index, and a list
  whose items have none, or whose items were added, removed or reordered,
  is one field, set whole. `"children"` is left out: the tree is the
  store's. Render artifacts and the editor's stamps (`edited_at`,
  `updated_by_id`) are not fields.

  `target` is the input the event names (LiveView's `_target`): its field
  is always a change.

  `replaced` is `{stale, replacing}` when another editor's change replaced
  the form a moment ago: the form the browser showed before, and the one
  that replaced it. The event can carry the browser's old values for the
  fields that change touched (where the two differ). A touched field set
  back to its `stale` value is that, not a change, and is left out; every
  other field counts, a backspace or a toggle set back included.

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
  @spec field_op(Changeset.t(), Changeset.t(), uid(), {Changeset.t(), Changeset.t()} | nil, [String.t()] | nil) ::
          {:ok, op() | nil} | :error
  def field_op(%Changeset{} = previous, %Changeset{} = changeset, uid, replaced \\ nil, target \\ nil) do
    before = fields_snapshot(previous)
    now = fields_snapshot(changeset)
    target = target_path(target)

    changes =
      before
      |> leaf_changes(now, [], [], :top)
      |> reject_unset_metas(before, target)
      |> reject_stale(replaced, target)

    case changes do
      [] -> {:ok, nil}
      [{_raw, path, value}] -> {:ok, {:set_field, uid, path, value, nil}}
      changes -> {:ok, {:set_fields, uid, Enum.map(changes, fn {_raw, path, value} -> {path, value} end), nil}}
    end
  rescue
    _ -> :error
  end

  defp reject_stale(changes, nil, _target), do: changes

  defp reject_stale(changes, {stale, replacing}, target) do
    stale = fields_snapshot(stale)
    replacing = fields_snapshot(replacing)

    changes
    |> reject_unset_metas(stale, target)
    |> Enum.reject(fn {raw, _path, value} ->
      old = dom_get(stale, raw)
      not targets?(target, raw) and old != dom_get(replacing, raw) and old == as_shown(value)
    end)
  end

  # A selection's meta inputs post a value whether or not the editor touched
  # them: blank for a text input, "false" for an unchecked toggle (the hidden
  # input of `Input.checkbox`). Where `form` (the form before the event, or
  # the stale one the browser showed) holds no value for the field, such a
  # value is the form's, not the editor's, unless the event names its input:
  # it would otherwise clear or turn off another editor's first value.
  @unset_metas [nil, "", "false"]

  defp reject_unset_metas(changes, form, target) do
    Enum.reject(changes, fn {raw, path, value} ->
      value in @unset_metas and Enum.any?(path, &match?({:merge, _}, &1)) and not targets?(target, raw) and
        blank_meta?(dom_get(form, raw))
    end)
  end

  # What a change sets, as a form shows it: a removal is a key it lacks
  defp as_shown(value) do
    if value == IdentifierMetas.removed(), do: :error, else: {:ok, list_after(value)}
  end

  # The input the event names (`_target`, without the form's name) is what
  # the editor changed: never an echo, even when it is set back to what it
  # was before another editor's change to it (a toggle turned off again).
  defp target_path([_form_name | path]) when path != [], do: path
  defp target_path(_target), do: nil

  defp targets?(nil, _raw), do: false
  defp targets?(target, raw), do: List.starts_with?(target, raw)

  defp list_after({:list, _before, after_list}), do: after_list
  defp list_after(value), do: value

  # The block's own fields. Its children are left out before the snapshot
  # (they are other blocks, with their own forms): on a block with many
  # children the snapshot is otherwise most of a keystroke's cost.
  defp fields_snapshot(changeset),
    do: changeset |> without_children() |> snapshot_params() |> drop_unedited(:top)

  @doc """
  Resolve a text input on the server's form to its field op and its stable
  name. The index only looks up the current row. The name survives a save
  giving new rows database ids and a move changing all their indices.
  """
  def text_field(changeset, raw) do
    snapshot = fields_snapshot(changeset)
    text_path(snapshot, raw, [], [])
  end

  defp text_path(%{"block" => block}, ["block" | rest], [], []) do
    text_path(block, rest, ["block"], [])
  end

  defp text_path(%{} = block, [key], path, []) when key in ["anchor", "description"] do
    {:ok, [key], :plain, block[key], path ++ [key]}
  end

  defp text_path(map, [key, index | rest], path, stable) when key in ~w(refs vars table_rows) and is_binary(index) do
    with rows when is_list(rows) <- map[key],
         {i, ""} when i >= 0 <- Integer.parse(index),
         %{} = row <- Enum.at(rows, i),
         false <- row["placement"] in [:hidden, "hidden"],
         {_, field} <- List.keyfind(@rel_identities, key, 0),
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

  # No list skeletons or ref defaults in binding state. Retain just the
  # row identities so a saved id and its stable key both find the leaf.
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

  def text_value(state, uid, stable, target) do
    if known?(state, uid) do
      diff = Map.get(state.diffs, uid, %{})
      # The diff can name a row by its id, and the target by the name it had
      # without one
      steps = Enum.map(target, &with({key, identity} <- &1, do: {:at, key, identity, []}))
      steps = resolve_ids(steps, uid in state.order, Map.get(state.rel_ids, uid, %{}))
      read_leaf(Map.get(diff, "block", diff), stable, Map.new(for {:at, key, identity, _} <- steps, do: {key, identity}))
    else
      :removed
    end
  end

  defp read_leaf(map, [{key, name} | rest], ids) when is_map_key(map, key) do
    {_, field} = List.keyfind(@rel_identities, key, 0)

    matches = fn row ->
      row[to_string(field)] == name or (ids[key] != nil and same_item?(row, ids[key]))
    end

    case Enum.find(List.wrap(map[key]), matches) do
      nil -> :removed
      row -> read_leaf(row, rest, ids)
    end
  end

  defp read_leaf(%{"data" => %{"data" => data}}, [key], _), do: Map.fetch(data, key)
  defp read_leaf(map, [key], _), do: Map.fetch(map, key)
  defp read_leaf(_, _, _), do: :error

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
    {_, field} = List.keyfind(@rel_identities, key, 0)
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
    |> Enum.reject(&((&1 in @render_artifacts and level in @own_levels) or &1 == "children"))
    |> Enum.flat_map(&key_changes(&1, Map.get(before, &1), Map.get(now, &1), raw, acc, level))
  end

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

  # Overrides stored before they had uids. The form gives them theirs, the same
  # in each editor's browser, and the whole list goes with the first change.
  defp key_changes("gallery_object_overrides" = key, [_ | _] = old, [_ | _] = new, raw, acc, _level) do
    if Enum.any?(old, &(GalleryObjectOverride.uid(&1) in [nil, ""])),
      do: [{raw ++ [key], Enum.reverse([key | acc]), {:list, GalleryObjectOverride.named_as(old, new), new}}],
      else: list_changes(key, old, new, raw, acc)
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
      :none in identities or :none in old_identities or (alike? and key != "gallery_objects") ->
        [{raw ++ [key], Enum.reverse([key | acc]), new}]

      # items added, removed or moved: what changed, to merge with others'. So
      # does a gallery with an image twice that isn't saved: either is the same.
      alike? or identities != old_identities ->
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
    artifacts = if level in @own_levels, do: @render_artifacts, else: []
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

  # What names a list item whatever its index: its row id, its uid, its key
  # (a var), its sync uid (a table row). An item with none of them cannot be
  # named, and its list is set whole.
  #
  # Two lists name an item without a row (or without one yet) by what it
  # holds, so it is named from the moment it is picked or typed, before any
  # save: a select var's option by its value (an embed, it never has an
  # id), a new gallery object by its image or video. A row's id comes
  # first, so two objects showing one image stay two; a list in which two
  # items are named alike is set whole (`repeated?/1`). Nothing is stored.

  @doc "What names a row of the list `key`: the first name of its own that it has, with its value."
  @spec identity(term(), String.t()) :: {String.t(), term()} | :none
  def identity(item, key)

  def identity(%{} = item, key) when not is_struct(item) do
    Enum.find_value(@row_identities ++ Map.get(@content_identities, key, []), :none, fn name ->
      case Map.get(item, name) do
        value when value not in [nil, ""] -> {name, value}
        _ -> nil
      end
    end)
  end

  def identity(_item, _key), do: :none

  @doc "What names a row of the list `key` through a save: a name it has before it has an id."
  @spec lasting_name(term(), String.t()) :: {String.t(), String.t()} | :none
  # An entry of a selection has no name of its own but its id, which a block
  # that moves gives it anew
  def lasting_name(%{"identifier_id" => id}, "block_identifiers") when id not in [nil, ""],
    do: {"identifier_id", to_string(id)}

  def lasting_name(%{} = row, key) do
    fields =
      case List.keyfind(@rel_identities, key, 0) do
        {_key, field} -> [to_string(field)]
        nil -> Map.get(@content_identities, key, [])
      end

    case Enum.find_value(fields, &(row[&1] not in [nil, ""] && {&1, to_string(row[&1])})) do
      nil -> row_key(row, key)
      name -> name
    end
  end

  def lasting_name(_row, _key), do: :none

  @doc "Whether two rows are one, by any name both have it under."
  @spec same_row?(params(), term()) :: boolean()
  def same_row?(row, other),
    do: Enum.any?(@row_identities, &(row[&1] not in [nil, ""] and same_item?(other, {&1, row[&1]})))

  @doc """
  The same for rows of the list `key`, where a new one can have the name of what it
  shows (`identity/2`), and an entry that was picked has another id in a block that moved.
  """
  @spec same_row?(params(), params(), String.t()) :: boolean()
  def same_row?(row, other, key) do
    name = if key == "block_identifiers", do: &lasting_name/2, else: &row_key/2
    same_row?(row, other) or (name.(row, key) != :none and name.(row, key) == name.(other, key))
  end

  defp identity_map({key, value}), do: %{key => value}

  # A ref with its name too, by which `follow_ref/3` finds the one there is
  defp skeleton(rows, "refs" = key),
    do: Enum.map(rows, &Map.merge(identity_map(identity(&1, key)), Map.take(&1, ["name"])))

  defp skeleton(rows, key), do: Enum.map(rows, &identity_map(identity(&1, key)))

  defp repeated?(identities), do: length(Enum.uniq(identities)) != length(identities)

  @doc "Whether `op` changes a row of the block it names by the row's id."
  @spec names_saved_row?(op()) :: boolean()
  def names_saved_row?({:set_field, _uid, path, _value, _rev}), do: Enum.any?(path, &match?({:at, _, {"id", _}, _}, &1))

  def names_saved_row?({:set_fields, uid, changes, rev}),
    do: Enum.any?(changes, fn {path, value} -> names_saved_row?({:set_field, uid, path, value, rev}) end)

  def names_saved_row?(_op), do: false

  defp set_fields(state, uid, changes, by) do
    if known?(state, uid) do
      ids = Map.get(state.rel_ids, uid, %{})
      root? = uid in state.order
      was = state.diffs |> Map.get(uid, %{}) |> fill_diff_ids(root?, ids)
      removed = Map.get(state.removed_rows, uid, MapSet.new())
      saved = saved_row_lists(state, uid)
      had = state |> marks(uid) |> name_by_ids(ids)

      {{diff, removed}, marks} =
        Enum.reduce(changes, {{was, removed}, had}, fn {path, value}, {before, marks} ->
          path = path |> resolve_ids(root?, ids) |> follow_ref(elem(before, 0), root?)
          value = resolve_list_ids(value, path, ids)
          now = put_field(before, path, value, root?, saved)
          # a change to a row that is gone, or to what is there already, is none
          changed? = now != before or came_along?(was, path, value, elem(now, 0))
          {now, if(changed?, do: mark_field(marks, path, value, elem(before, 0), elem(now, 0), by), else: marks)}
        end)

      state = state |> put_removed_rows(uid, removed) |> put_marks(uid, marks)
      state = Map.update!(state, :diffs, &Map.put(&1, uid, diff))
      {:ok, if(Enum.any?(changes, &sets_rows_of?/1), do: bin_rows(state, uid, was, had, by), else: state)}
    else
      {:error, {:unknown_uid, uid}}
    end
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
      {nil, {key, identity}} -> {put_row_change(diff, root?, {key, identity}, saved[key], path, value), removed}
      {change, _} -> put_table_rows(diff, root?, change, {saved["table_rows"], removed})
    end
  end

  # A leaf of a list of rows the diff lacks brings the list along, as the
  # names its editor saw. After another write changed the block's rows the
  # state has their names (`keep_rel_ids/3`): those are the rows there are.
  # The write took a row that is not among them, and the change goes with it.
  defp row_change(["block" | path]), do: row_change(path)
  defp row_change([{:at, key, identity, _names} | _path]) when key in ~w(refs vars), do: {key, identity}
  defp row_change([key]) when key in ~w(refs vars), do: {key, nil}
  defp row_change(_path), do: nil

  defp put_row_change(diff, _root?, _row, nil, path, value), do: put_path(diff, path, value)

  defp put_row_change(diff, root?, {key, identity}, saved, path, value) do
    cond do
      match?({"id", _}, identity) and not Enum.any?(saved, &same_item?(&1, identity)) -> diff
      row_list(diff, key, root?) -> put_path(diff, path, value)
      true -> diff |> put_row_list(key, root?, saved) |> put_path(path, value)
    end
  end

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
  defp bin_rows(state, _uid, _was, _had, nil), do: state

  defp bin_rows(state, uid, was, had, by) do
    root? = uid in state.order
    [was, now] = for diff <- [was, state.diffs[uid] || %{}], do: if(root?, do: as_map(diff["block"]), else: diff)
    {back, bins} = state.row_bins |> Map.get(uid, %{}) |> Map.split_with(&as_it_was?(&1, now))

    theirs =
      for {{_address, account, _operation}, bin} <- back, mark <- own_marks(bin.marks, account), into: %{}, do: mark

    theirs = if root?, do: Authors.from_entry_block(theirs), else: theirs
    state = put_marks(state, uid, state |> marks(uid) |> Map.merge(theirs))
    had = Authors.from_block(had)
    bins = was |> taken_rows(now) |> Enum.reduce(bins, &bin_row(&2, &1, was, had, by))
    %{state | row_bins: if(bins == %{}, do: Map.delete(state.row_bins, uid), else: Map.put(state.row_bins, uid, bins))}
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
    {{key, name}, above} = List.pop_at(address, -1)
    {:ok, rows} = fetch_part(params, above ++ [key])
    rows |> Enum.take(item_index(rows, name) || 0) |> Enum.reverse() |> Enum.map(&identity_only(&1, key))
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

      # Another one of the rows that showed the same is not this one
      if left == nil or (row_key(left, key) != name and row_key(left, key) in names),
        do: [{at, not saved_row?(row)}],
        else: taken_rows(row, left, at)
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
  Whether `state` still holds a change by one of the operations in `authors`,
  whose rows are named as in `rows`: nobody has saved it since, nor replaced it.
  """
  @spec pending?(t(), authors(), t()) :: boolean()
  def pending?(%__MODULE__{} = state, authors, %__MODULE__{} = rows) do
    Enum.any?(authors, fn {uid, marks} ->
      # the rows of a block that was moved are new ones there
      lasting = state.rel_ids |> Map.get(uid, %{}) |> lasting_names()
      here = state |> marks(uid) |> name_by(lasting) |> name_by_ids(Map.get(rows.rel_ids, uid, %{}))
      Enum.any?(marks, fn {part, [%{id: id} | _]} -> Enum.any?(Authors.operations(here, part), &(&1.id == id)) end)
    end)
  end

  # A change to a list says which rows it added, and what it changed in the
  # ones it had. Rows it took out take what was changed in them along.
  defp mark_field(marks, _path, _value, _was, _diff, nil), do: marks

  defp mark_field(marks, path, {:list, _before, _after_list} = value, was, diff, by),
    do: marks |> mark_started(path, was, by) |> mark_list(path, value, by) |> only_held(diff)

  defp mark_field(marks, path, _value, was, _diff, {:merged, _} = by), do: mark_merged(marks, path, was, by)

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
  @not_input ~w(id uid sync_uid sequence children entry_id block_id parent_id table_row_id creator_id source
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
  `state` with the saved rows its changes are in named by what they keep when
  the block they are in moves, and they are written as new ones: a uid, a key
  or a sync uid. `rows` has the ids they are saved under.
  """
  @spec with_lasting_names(t(), t()) :: t()
  def with_lasting_names(%__MODULE__{} = state, %__MODULE__{} = rows) do
    state.diffs
    |> Map.keys()
    |> Enum.concat(Map.keys(state.authors))
    |> Enum.uniq()
    |> Enum.reduce(state, fn uid, state ->
      ids = Map.merge(Map.get(rows.rel_ids, uid, %{}), Map.get(state.rel_ids, uid, %{}))
      names = lasting_names(ids)
      diff = Map.get(state.diffs, uid, %{})

      diff =
        if uid in state.order and is_map(diff["block"]),
          do: %{diff | "block" => put_names(diff["block"], names)},
          else: put_names(diff, names)

      put_marks(%{state | diffs: Map.put(state.diffs, uid, diff)}, uid, state |> marks(uid) |> name_by(names))
    end)
  end

  # The names of `rel_ids` by the ids they are for
  defp lasting_names(ids) do
    for {{key, name}, id} <- ids, into: %{} do
      case String.split(key, ".") do
        [key] -> {{key, to_string(id)}, {lasting_field(key), name}}
        # a cell's is its row's id and its own key (`cell_name/2`)
        [_rows, key] -> {{key, to_string(id)}, {lasting_field(key), name |> String.split("/", parts: 2) |> List.last()}}
      end
    end
  end

  defp lasting_field(key) do
    {_key, field} = List.keyfind(@rel_identities, key, 0)
    to_string(field)
  end

  defp put_names(params, names) when names == %{}, do: params

  defp put_names(params, names) do
    Enum.reduce(@rel_identities, params, fn {key, _field}, params ->
      case params do
        %{^key => rows} when is_list(rows) -> Map.put(params, key, Enum.map(rows, &put_name(&1, key, names)))
        _ -> params
      end
    end)
  end

  defp put_name(%{} = row, key, names) do
    row = if key == "table_rows", do: put_names(row, names), else: row

    case names[{key, to_string(row["id"])}] do
      {field, name} -> Map.put_new(row, field, name)
      nil -> row
    end
  end

  defp put_name(row, _key, _names), do: row

  defp name_by(marks, names) when names == %{} or marks == %{}, do: marks

  defp name_by(marks, names) do
    Authors.rename(marks, fn
      _above, key, {"id", id} = identity -> Map.get(names, {key, id}, identity)
      _above, _key, identity -> identity
    end)
  end

  # Rows named by the ids a save gave them, as an op's are (`resolve_ids/3`)
  defp name_by_ids(marks, ids) when ids == %{} or marks == %{}, do: marks

  defp name_by_ids(marks, ids) do
    Authors.rename(marks, fn above, key, {_name, value} = identity ->
      id =
        case {key, List.last(above)} do
          {"vars", {"table_rows", {"id", row_id}}} -> ids[{@cells, cell_name(row_id, value)}]
          _ -> ids[{key, value}]
        end

      if elem(identity, 0) == "id" or is_nil(id), do: identity, else: {"id", to_string(id)}
    end)
  end

  @doc """
  Whose work the block `uid` and the ones under it hold, for a place where
  their saved rows are new ones (`moved_params/2`): each row by its uid, key or
  sync uid. `params` is the block as it goes there and `saved` gives one as it
  is saved. A change to a row that has no name there counts for the list the
  row is in. A field is named from the block, not from a root's entry block.
  """
  @spec moved_authors(t(), uid(), params(), (uid() -> map() | nil)) :: authors()
  def moved_authors(%__MODULE__{} = state, uid, params, saved) do
    marks = state |> marks(uid) |> Authors.from_block() |> name_without_ids(saved.(uid)) |> nearest_held(params)

    for %{"uid" => child} = child_params <- List.wrap(params["children"]),
        reduce: %{uid => marks} do
      authors -> Map.merge(authors, moved_authors(state, child, child_params, saved))
    end
  end

  @doc """
  Whose work a copy of the block `uid` is, and of the ones under it, named as
  `moved_authors/4` does. A new block belongs to everyone who had unsaved work
  in it or below it, or to nobody.
  """
  @spec copied_authors(t(), uid(), params(), (uid() -> map() | nil)) :: authors()
  def copied_authors(%__MODULE__{} = state, uid, params, saved),
    do: state |> moved_authors(uid, params, saved) |> as_inserted(params)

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

  defp name_without_ids(marks, nil), do: marks

  defp name_without_ids(marks, block),
    do: name_by(marks, %{} |> put_rel_ids(block) |> Map.get(block.uid, %{}) |> lasting_names())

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

  defp drop_rows(%{"block" => %{} = block} = diff, true), do: %{diff | "block" => drop_rows(block, false)}
  defp drop_rows(diff, _root?), do: Map.delete(diff, "table_rows")

  defp removed_row?(row, removed), do: not MapSet.disjoint?(row_names([row]), removed)

  # Every name of each row: an op made before a save names a row by the sync
  # uid it was added with, a later one by its id.
  defp row_names(rows) do
    for %{} = row <- rows, name <- ~w(id sync_uid), value = row[name], value != "", into: MapSet.new() do
      {name, to_string(value)}
    end
  end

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
    case state.diffs |> Map.get(uid, %{}) |> table_rows(uid in state.order) do
      nil -> saved_row_names(state, uid)
      rows -> every_row_name(rows, state, uid)
    end
  end

  defp saved_row_names(state, uid),
    do: state |> saved_row_lists(uid) |> Map.get("table_rows", []) |> every_row_name(state, uid)

  # A saved row can be there by its id alone
  defp every_row_name(rows, state, uid) do
    names = row_names(rows)

    for {{"table_rows", sync_uid}, id} <- Map.get(state.rel_ids, uid, %{}),
        MapSet.member?(names, {"id", to_string(id)}),
        into: names,
        do: {"sync_uid", sync_uid}
  end

  # The saved rows of `old` that `new` lacks, where both know theirs.
  defp rows_gone(old, new) do
    for {uid, %{"table_rows" => _}} <- old.row_order,
        is_map_key(new.row_order, uid),
        gone = MapSet.difference(saved_row_names(old, uid), saved_row_names(new, uid)),
        MapSet.size(gone) > 0,
        into: %{},
        do: {uid, gone}
  end

  # A field op made while its rows were new names them by uid, key or sync
  # uid; once a save gave them ids (`rel_ids`), the op and the diff it lands
  # in name them by id as well, so both meet on one row however each was
  # made — a second item for the same row would be saved as a new row.
  defp fill_diff_ids(diff, _root?, ids) when ids == %{}, do: diff
  defp fill_diff_ids(%{"block" => %{} = block} = diff, true, ids), do: Map.put(diff, "block", fill_rel_ids(block, ids))
  defp fill_diff_ids(diff, true, _ids), do: diff
  defp fill_diff_ids(diff, false, ids), do: fill_rel_ids(diff, ids)

  defp resolve_ids(path, _root?, ids) when ids == %{}, do: path
  defp resolve_ids(["block" | rest], true, ids), do: ["block" | resolve_ids(rest, false, ids)]

  defp resolve_ids([{:at, key, identity, skeleton} | rest], false, ids) do
    if List.keymember?(@rel_identities, key, 0) do
      {name, value} = identity = [identity_map(identity)] |> fill_row_ids(key, ids) |> hd() |> identity(key)
      rest = if key == "table_rows" and name == "id", do: resolve_cell(rest, value, ids), else: rest
      [{:at, key, identity, fill_row_ids(skeleton, key, ids)} | rest]
    else
      [{:at, key, identity, skeleton} | rest]
    end
  end

  defp resolve_ids(path, _root?, _ids), do: path

  defp resolve_cell([{:at, "vars", identity, skeleton} | rest], row_id, ids) do
    [cell] = fill_cell_ids([identity_map(identity)], row_id, ids)
    [{:at, "vars", identity(cell, "vars"), fill_cell_ids(skeleton, row_id, ids)} | rest]
  end

  defp resolve_cell(path, _row_id, _ids), do: path

  # A change in a ref whose row is gone, where the block has another of its name.
  # Two editors who take a ref from the module at once each make a row of it, and
  # one stays (`one_ref_per_name/4`): the change goes into that. A saved row was
  # replaced by a reset, which discards what is in it: the change goes with it.
  defp follow_ref(["block" | path], diff, true) do
    with path when is_list(path) <- follow_ref(path, as_map(diff["block"]), false), do: ["block" | path]
  end

  defp follow_ref([{:at, "refs" = key, {name_by, _} = identity, names} | rest] = path, diff, false) do
    with [_ | _] = refs <- diff[key],
         nil <- Enum.find(refs, &same_item?(&1, identity)),
         %{"name" => name} <- Enum.find(names, &same_item?(&1, identity)),
         %{} = ref <- Enum.find(refs, &(&1["name"] == name)) do
      if name_by == "id", do: :gone, else: [{:at, key, identity(ref, key), names} | rest]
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

  # The rows of a list op name them as the editor had them; after a save
  # they have ids (`rel_ids`), so they meet the diff's by id. `path` is
  # resolved already.
  defp resolve_list_ids({:list, before, after_list}, path, ids) when ids != %{} and is_list(path) do
    fill =
      case Enum.take(path, -2) do
        [{:at, "table_rows", {"id", row_id}, _}, "vars"] -> &fill_cell_ids(&1, row_id, ids)
        [{:at, _, _, _}, _nested] -> & &1
        steps -> &fill_listed_ids(&1, List.last(steps), ids)
      end

    {:list, fill.(before), fill.(after_list)}
  end

  defp resolve_list_ids(value, _path, _ids), do: value

  defp fill_listed_ids(rows, key, ids),
    do: if(List.keymember?(@rel_identities, key, 0), do: fill_row_ids(rows, key, ids), else: rows)

  @doc """
  Three-way merge of a list by item identity (`id`, `uid`, `key`,
  `sync_uid`): `after_list` is what an editor made of `before`, `current`
  what the list is now, with other editors' changes since.

  The editor's order and its additions, removals and item changes win;
  items it left as they were take their current version, items others
  removed stay removed, and items others added are kept, after the item
  they follow in `current`. So when an editor adds or removes items, its
  order wins over a reorder someone else made meanwhile.

  Items are the same row when their first identity (of `id`, `uid`, `key`
  and `sync_uid`, in that order) is the same. In a list under `key`
  `"options"` (a select var's) an item without those is named by its
  `value`, and under `"gallery_objects"` by its `image_id` or `video_id`. A
  gallery object with an id in one of the lists and without one in another is
  the same object when both are the nth use of an image or video. Its
  `"sequence"` is its place, so an object that only moved is not changed.

  An editor who put in or took out objects of a gallery and moved none has the
  order others gave them meanwhile.

  Under `"table_rows"` a row is merged cell by cell: the editor's changes to
  it go onto the row as it is now. Its place says its `"sequence"`, so a row
  that only moved is not changed. One someone else removed stays removed. The
  same goes for a text or a setting under `"gallery_object_overrides"`.

  ## Examples

      iex> alias BrandoAdmin.Components.Form.BlockField.Ops
      iex> before = [%{"uid" => "a"}, %{"uid" => "b"}]
      iex> mine = before ++ [%{"uid" => "c"}]
      iex> theirs = before ++ [%{"uid" => "d"}]
      iex> Ops.merge_list(before, mine, theirs) |> Enum.map(& &1["uid"])
      ["a", "b", "d", "c"]

  """
  @spec merge_list([map()], [map()], [map()], String.t() | nil) :: [map()]
  def merge_list(before, after_list, current, key \\ nil) do
    current = name_as_changed(current, before, key)
    {before, after_list} = name_as_held(before, after_list, current, key)
    alike? = Enum.any?([before, after_list, current], &repeated_keys?(&1, key))
    merge_named(before, after_list, current, key, alike?)
  end

  # An image used twice in a gallery that isn't saved: each use by its number
  defp merge_named(before, after_list, current, "gallery_objects" = key, true) do
    [before, after_list, current] = for list <- [before, after_list, current], do: number_uses(list)
    before |> merge_named(after_list, current, key, false) |> Enum.map(&Map.delete(&1, "uid"))
  end

  defp merge_named(before, after_list, current, key, true), do: merge_list_alike(before, after_list, current, key)

  defp merge_named(before, after_list, current, key, false),
    do: after_list |> in_current_order(before, current, key) |> then(&merge_list_keyed(before, &1, current, key))

  defp number_uses(objects) do
    for {object, {media, use}} <- with_uses(objects), do: Map.put(object, "uid", "#{inspect(media)}-#{use || 0}")
  end

  # The form of a moved block has the objects of a saved gallery without their
  # ids (`moved_params/2`). When the gallery is changed on both sides of the
  # move, by one editor or by two, the op and the list as it is now can name one
  # object differently: by its id, and by its image or video. The op's objects
  # are named as the list has them, the nth use of an image as the nth there.
  defp name_as_held(before, after_list, current, "gallery_objects" = key) do
    held = Map.new(with_uses(current), fn {object, use} -> {use, object} end)
    ids = {row_ids(current), row_ids(before ++ after_list)}
    renamed = for {object, use} <- with_uses(before), do: name_object(object, held[use], ids)
    names = before |> Enum.map(&row_key(&1, key)) |> Enum.zip(renamed) |> Map.new()

    after_list =
      for {object, use} <- with_uses(after_list) do
        case names[row_key(object, key)] do
          nil -> name_object(object, held[use], ids)
          known -> put_id_of(object, known)
        end
      end

    {renamed, after_list}
  end

  defp name_as_held(before, after_list, _current, _key), do: {before, after_list}

  # A new block can have captions without names, as a copy of one that was stored
  # before they had any. The first change to one names them (`key_changes/6`).
  defp name_as_changed(current, before, "gallery_object_overrides" = key) do
    {unnamed, named} = Enum.split_with(current, &(identity(&1, key) == :none))
    if unnamed == [], do: current, else: GalleryObjectOverride.named_as(unnamed, before) ++ named
  end

  defp name_as_changed(current, _before, _key), do: current

  # The objects this editor had, in the places they have between them
  defp in_current_order(after_list, before, current, "gallery_objects" = key) do
    [had, has, now] = keys = for list <- [before, after_list, current], do: Enum.map(list, &row_key(&1, key))
    common = MapSet.intersection(MapSet.new(had), MapSet.intersection(MapSet.new(has), MapSet.new(now)))
    [had, has, now] = for list <- keys, do: Enum.filter(list, &(&1 in common))

    if had == has, do: in_order(after_list, now, common, key), else: after_list
  end

  defp in_current_order(after_list, _before, _current, _key), do: after_list

  defp in_order(objects, order, common, key) do
    by_key = first_by_key(objects, key)

    {objects, []} =
      Enum.map_reduce(objects, order, fn object, order ->
        if row_key(object, key) in common, do: {by_key[hd(order)], tl(order)}, else: {object, order}
      end)

    objects
  end

  # `same` is what the current list has for the object's use of its image
  defp name_object(object, nil, _ids), do: object

  defp name_object(object, same, {in_current, in_op}) do
    case {row_id(object), row_id(same)} do
      {nil, id} when not is_nil(id) -> if id in in_op, do: object, else: put_id_of(object, same)
      {id, nil} when not is_nil(id) -> if id in in_current, do: object, else: put_id_of(object, same)
      _ -> object
    end
  end

  defp put_id_of(object, %{"id" => id}), do: Map.put(object, "id", id)
  defp put_id_of(object, _without), do: Map.delete(object, "id")

  # Each gallery object with the image or video it shows, and which use of it in
  # the list it is.
  defp with_uses(objects) do
    {objects, _seen} =
      Enum.map_reduce(objects, %{}, fn object, seen ->
        media = for name <- @content_identities["gallery_objects"], id = object[name], id != "", do: {name, to_string(id)}
        {{object, {media, seen[media]}}, Map.update(seen, media, 1, &(&1 + 1))}
      end)

    objects
  end

  defp row_ids(rows), do: rows |> Enum.map(&row_id/1) |> MapSet.new()
  defp row_id(%{"id" => id}) when id not in [nil, ""], do: to_string(id)
  defp row_id(_row), do: nil

  # Editors who take a ref from the module at once each make a row of it. The
  # block has it once: `current` is without those of a name `after_list` adds.
  defp one_ref_per_name(before, after_list, current, "refs" = key) do
    had = Enum.map(before, &row_key(&1, key))
    added = &for %{"name" => name} = ref when is_binary(name) <- &1, row_key(ref, key) not in had, do: ref
    names = after_list |> added.() |> Enum.map(& &1["name"])
    current -- Enum.filter(added.(current), &(&1["name"] in names))
  end

  defp one_ref_per_name(_before, _after_list, current, _key), do: current

  # Identities once per item: a list of 200 rows is 40,000 comparisons
  # otherwise, in the session and again in every editor.
  defp merge_list_keyed(before, after_list, current, key) do
    before_by = first_by_key(before, key)
    current_keyed = Enum.map(current, &{row_key(&1, key), &1})
    current_by = first_by_key(current, key)

    kept =
      Enum.flat_map(after_list, fn item ->
        k = row_key(item, key)
        kept_version(item, lookup(before_by, k), lookup(current_by, k), key)
      end)

    kept_keys = kept |> Enum.map(&row_key(&1, key)) |> MapSet.new()

    # Items others added, each after the nearest item before it in
    # `current` that the result holds (one added before it included), or
    # first; several after one item, the later first.
    {after_anchor, _} = Enum.reduce(current_keyed, {%{}, :start}, &place_added(&1, &2, kept_keys, before_by))

    with_inserted = &[&1 | inserted_after(after_anchor, row_key(&1, key), key)]
    Enum.flat_map(Map.get(after_anchor, :start, []), with_inserted) ++ Enum.flat_map(kept, with_inserted)
  end

  # added by this editor, or changed by it: its version; left as it was
  # and removed by someone else: gone; left as it was: as it is now
  defp kept_version(item, nil, _now, _key), do: [item]
  defp kept_version(_item, _was, nil, key) when key in @merged_by_field, do: []
  defp kept_version(item, was, now, key) when key in @merged_by_field, do: [changed_row(now, was, item)]

  defp kept_version(item, was, now, "gallery_objects"),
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

  defp place_added({:none, item}, {inserts, anchor}, _kept_keys, _before_by),
    do: {Map.update(inserts, anchor, [item], &[item | &1]), anchor}

  defp place_added({k, item}, {inserts, anchor}, kept_keys, before_by) do
    cond do
      MapSet.member?(kept_keys, k) -> {inserts, k}
      Map.has_key?(before_by, k) -> {inserts, anchor}
      true -> {Map.update(inserts, anchor, [item], &[item | &1]), k}
    end
  end

  # The same merge, one comparison at a time, for lists with items named
  # alike: an item goes after the first one named like the one before it.
  defp merge_list_alike(before, after_list, current, key) do
    same_row? = &(row_key(&1, key) != :none and row_key(&1, key) == row_key(&2, key))

    kept =
      Enum.flat_map(after_list, fn item ->
        kept_version(item, Enum.find(before, &same_row?.(&1, item)), Enum.find(current, &same_row?.(&1, item)), key)
      end)

    current
    |> Enum.with_index()
    |> Enum.reject(fn {item, _} -> Enum.any?(before, &same_row?.(&1, item)) or Enum.any?(kept, &same_row?.(&1, item)) end)
    |> Enum.reduce(kept, fn {item, index}, merged ->
      preceding = current |> Enum.take(index) |> Enum.reverse()
      at = Enum.find_value(preceding, 0, fn prev -> (i = Enum.find_index(merged, &same_row?.(&1, prev))) && i + 1 end)
      List.insert_at(merged, at, item)
    end)
  end

  defp repeated_keys?(items, key) do
    keys = items |> Enum.map(&row_key(&1, key)) |> Enum.reject(&(&1 == :none))
    length(Enum.uniq(keys)) != length(keys)
  end

  defp inserted_after(_after_anchor, :none, _key), do: []

  defp inserted_after(after_anchor, k, key) do
    after_anchor |> Map.get(k, []) |> Enum.flat_map(&[&1 | inserted_after(after_anchor, row_key(&1, key), key)])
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
  def same_item?(%{} = item, {key, value}), do: to_string(Map.get(item, key)) == to_string(value)
  def same_item?(_item, _identity), do: false

  @doc """
  The rows an `identity/2` names: one, unless two can't be told apart. A picture is
  named by what it shows until it is saved. Saved ones beside it can show the same,
  and are not the one that is named. `beside` has the ids of the ones that were
  there before it, which it is not when it isn't there itself.
  """
  @spec named([term()], {String.t(), term()} | :none, [String.t()]) :: [term()]
  def named(rows, identity, beside \\ [])
  def named(_rows, :none, _beside), do: []

  def named(rows, {field, _value} = identity, beside) do
    named = Enum.filter(rows, &(same_item?(&1, identity) and to_string(&1["id"]) not in beside))
    unsaved = if field in @content_identities["gallery_objects"], do: Enum.reject(named, &saved_row?/1), else: []
    if unsaved == [], do: named, else: unsaved
  end

  @doc "The first of the rows `named/3`, nil when there is none."
  @spec find_item([term()], {String.t(), term()} | :none) :: term() | nil
  def find_item(rows, identity), do: rows |> named(identity) |> List.first()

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

  def keyed(%__MODULE__{} = state, {:move_to_parent, uid, parent_uid, at, names}) when at == :end or is_integer(at),
    do: {:move_to_parent, uid, parent_uid, child_key_at(state, parent_uid, at), names}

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
  """
  @spec adopt_keys(t(), t()) :: t()
  def adopt_keys(%__MODULE__{} = base, %__MODULE__{} = state) do
    keys =
      [base.order | Map.values(base.child_order)]
      |> Enum.reduce(Map.merge(base.keys, state.keys), &FractionalKey.rekey/2)
      |> Map.take(Map.keys(base.statuses))

    %{base | keys: keys}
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
  # Identity is `"id"` for persisted rows and `"uid"` for unsaved ones.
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
      "identifier_metas", _old_value, new_value when not is_tuple(new_value) -> new_value
      _key, old_value, new_value -> deep_merge_params(old_value, new_value)
    end)
  end

  defp deep_merge_params(old, new) when is_list(old) and is_list(new) do
    old_by_identity =
      old
      |> Enum.filter(&is_map/1)
      |> Enum.reduce(%{}, fn element, acc ->
        case relation_identity(element) do
          nil -> acc
          identity -> Map.put(acc, identity, element)
        end
      end)

    Enum.map(new, fn element ->
      with true <- is_map(element),
           identity when not is_nil(identity) <- relation_identity(element),
           stored when not is_nil(stored) <- Map.get(old_by_identity, identity) do
        deep_merge_params(stored, element)
      else
        _ -> element
      end
    end)
  end

  defp deep_merge_params(_old, new), do: new

  defp relation_identity(element) when is_map(element) do
    case {Map.get(element, "id"), Map.get(element, "uid")} do
      {id, _} when id not in [nil, ""] -> {:id, to_string(id)}
      {_, uid} when uid not in [nil, ""] -> {:uid, to_string(uid)}
      _ -> nil
    end
  end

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

  defp put_data_pk(params, %Changeset{data: %schema{} = data}) do
    if function_exported?(schema, :__schema__, 1) do
      schema.__schema__(:primary_key)
      |> Enum.reduce(params, &put_pk_value(&2, &1, Map.get(data, &1)))
    else
      params
    end
  end

  defp put_data_pk(params, _), do: params

  defp put_pk_value(params, _pk_field, nil), do: params
  defp put_pk_value(params, pk_field, value), do: Map.put_new(params, to_string(pk_field), value)
end

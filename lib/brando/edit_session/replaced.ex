defmodule Brando.EditSession.Replaced do
  @moduledoc """
  What a revision replaces of the unsaved work in its entry's session, when it is
  written over the entry from a working copy.

  A working copy is edited in a session of its own, and its entry's goes on beside
  it. When a copy is opened, the entry's session is told what its editor had seen
  there (`seen/3`), and which of that the copy replaces (`by/4`). It keeps both under
  the copy's session (`Brando.EditSession.note_copy/3`), so the boundary is the same after
  a reload and in another tab. What others do since isn't replaced. Nothing is once
  that session is gone: everybody's work stays then.

  What the revision leaves as the entry has it isn't replaced either, whoever has
  unsaved work there:

    * a field, a list or a field in a row that is not in the params that restore the
      revision (`Brando.Revisions.restore_params/4`);
    * a block field, or a field in a block, that the revision says nothing of
      (`Brando.EntryDocument.says?/2`), or that a save by this editor puts back
      (`Brando.Content.RefGuard`). An operation on several fields of a block stays
      when the revision leaves one of them.
  """

  import Brando.EditSession.RowKey

  alias Brando.Content.BlockIdentity
  alias Brando.Content.RefGuard
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Rows
  alias Brando.EntryDocument
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops

  defstruct seen: %{fields: [], blocks: []}, fields: %{}, blocks: MapSet.new()

  @typedoc "`fields`, the operation replaced at each key of the entry, and the IDs of those in the `blocks`."
  @type t :: %__MODULE__{seen: seen(), fields: map(), blocks: MapSet.t()}
  @opaque seen :: %{fields: list(), blocks: list()}

  @doc "What there is in the session: the operations on the entry's fields, and each block field's state."
  @spec seen(map(), %{optional(atom()) => Ops.t()}) :: seen()
  def seen(operations, blocks) do
    names = operations |> Rows.registers() |> Rows.names()

    %{
      fields: for({key, %{operation: operation} = held} <- operations, do: {key, address(key, held, names), operation}),
      blocks:
        for {field, state} <- blocks, {id, uid, address, markup?} <- block_operations(state) do
          {id, :"entry_#{field}", uid, address, markup?}
        end
    }
  end

  # An input that this editor may not have goes by a name that no row has: the
  # revision replaces what is in it with the row alone
  defp address(key, %{withheld?: true}, names),
    do: key |> Rows.address(names) |> List.replace_at(-1, :withheld)

  defp address(key, _held, names) when is_row_key(key), do: Rows.address(key, names)
  defp address(key, _held, _names), do: [Entry.parent(key)]

  @doc "What `revision`, which `params` restore for `user`, replaces of what was `seen`."
  @spec by(seen(), struct() | nil, map() | nil, struct()) :: t()
  def by(seen, revision, params, user) do
    fields = for {_id, field, _uid, _address, _markup?} <- seen.blocks, uniq: true, do: field
    blocks = Map.new(fields, &{&1, BlockIdentity.index(revision && Map.get(revision, &1))})
    put_back? = not RefGuard.may_change_markup?(user)

    says? = fn {_id, field, uid, address, markup?} ->
      block = blocks[field][uid]
      block = if markup? and put_back?, do: RefGuard.without_markup(block), else: block
      EntryDocument.says?(revision, [field]) and EntryDocument.says?(block, address)
    end

    unsaid = for operation <- seen.blocks, not says?.(operation), into: MapSet.new(), do: elem(operation, 0)

    %__MODULE__{
      seen: seen,
      fields:
        Map.new(for({key, address, operation} <- seen.fields, EntryDocument.says?(params, address), do: {key, operation})),
      blocks: for({id, _, _, _, _} <- seen.blocks, id not in unsaid, into: MapSet.new(), do: id)
    }
  end

  # Each with the block it is in, what of that it changed, and whether that is markup
  defp block_operations(%{authors: authors, diffs: diffs, order: order}) do
    for {uid, marks} <- authors,
        {part, operations} <- Authors.from_block(marks),
        %{id: id} <- operations,
        do: {id, uid, part |> steps() |> List.flatten(), markup?(part, diffs[uid], uid in order)}
  end

  # As `EntryDocument.says?/2` takes it. A block's address names a list with the
  # row in it. What isn't in a field (that it is new, or where it is) has none.
  defp steps(address) when is_list(address), do: Enum.map(address, &with({list, row} <- &1, do: [list, row]))
  defp steps(_part), do: []

  # By the type the ref has now: a gallery has a class too, which is not markup
  defp markup?(part, diff, true), do: markup?(part, diff["block"], false)

  defp markup?(part, diff, false) when is_list(part) do
    with {ref, ["data", "data", field | _]} <- Enum.split_while(part, &(&1 != "data")),
         {:ok, type} <- Ops.fetch_part(diff, ref ++ ["data", "type"]) do
      field in Enum.map(RefGuard.markup_fields(type), &to_string/1)
    else
      _ -> false
    end
  end

  defp markup?(_part, _diff, _root?), do: false
end

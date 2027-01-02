defmodule BrandoAdmin.Components.Form.BlockField.GoneWork do
  @moduledoc """
  What somebody has unsaved in blocks that are gone: the entry was written without them, or
  somebody took them out and that is saved.

  It is back when a block by that name has their operation on that part: one that is put back is
  a new one, and keeps them (`Ops.copied_authors/3`). So it is when they have changed the same
  part themselves since. That there is such a block says nothing of it: an undone proposal brings
  back what was stored. Until it is back the edit session has it in its author's draft
  (`Recovery.work/5`, `:gone`), and their page asks what to do with it (`BlockField`,
  `@deleted_here`).

  To have moved a block that is gone is no work.
  """

  alias Brando.EditSession.Recovery, as: Drafts
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery

  @enforce_keys [:state, :saved, :whose]
  defstruct @enforce_keys

  @typedoc """
  `state` has the blocks as they were, and for authors those whose work it is still. `saved` is
  what was stored in them where somebody changed it (`Recovery.saved_parts/2`). `whose` it is:
  everybody's, one editor's alone, or that of all but one, who took them out.
  """
  @type t :: %__MODULE__{state: Ops.t(), saved: Recovery.saved(), whose: whose()}
  @type whose :: :all | {:only | :except, author_id :: term()}
  @type operation :: {name :: String.t(), id :: term()}

  @doc "What `authors` have in their blocks in `state`, and in rows taken out of these, where somebody has anything."
  @spec new(Ops.t(), Ops.authors(), Recovery.saved(), whose()) :: [t()]
  def new(%Ops{} = state, authors, saved, whose) do
    uids = Map.keys(authors)

    authors =
      for {uid, marks} <- authors, marks = Map.drop(marks, [:place, :removed]), marks != %{}, into: %{}, do: {uid, marks}

    state = %{
      state
      | authors: authors,
        diffs: Map.take(state.diffs, uids),
        row_bins: Map.take(state.row_bins, uids),
        bins: %{}
    }

    somebodys(%__MODULE__{state: state, saved: Map.take(saved, uids), whose: whose})
  end

  @doc """
  What of it `now` lacks, where a block that was put back has the name of the one it was
  (`Ops.name/2`). `by` is who has just made an operation there, and what that set is theirs to
  have instead. `there` is what is known elsewhere (`operations/1`).
  """
  @spec lacking(t(), Ops.t(), Authors.by(), [operation()]) :: [t()]
  def lacking(%__MODULE__{state: state} = gone, %Ops{} = now, by \\ nil, there \\ []) do
    there = now.authors |> named(now) |> MapSet.new() |> MapSet.union(MapSet.new(there))
    since = for {uid, marks} <- Ops.authors_by(now, by), into: %{}, do: {Ops.name(now, uid), marks}
    ctx = %{there: there, by: by, since: since}

    authors =
      for {uid, marks} <- state.authors,
          left = marks_left(marks, Ops.name(state, uid), Ops.known?(now, uid), ctx),
          left != %{},
          into: %{},
          do: {uid, left}

    rows =
      for {uid, rows} <- state.row_bins,
          left = Map.filter(rows, &row_left?(&1, Ops.name(state, uid), ctx)),
          left != %{},
          into: %{},
          do: {uid, left}

    somebodys(%{gone | state: %{state | authors: authors, row_bins: rows}})
  end

  # A new block is in the draft whole, until it is there
  defp marks_left(%{inserted: by} = marks, name, false, ctx) do
    if Enum.any?(by, &left?(name, :inserted, &1, ctx)),
      do: filter(marks, fn _part, operation -> not there?(name, operation, ctx) end),
      else: %{}
  end

  defp marks_left(marks, name, _known?, ctx), do: marks |> Map.delete(:inserted) |> filter(&left?(name, &1, &2, ctx))

  defp row_left?({{_address, {author, _form}, _by}, %{marks: marks}}, name, ctx),
    do: Enum.any?(marks, fn {_part, by} -> Enum.any?(by, &(&1.author_id == author and not there?(name, &1, ctx))) end)

  defp left?(name, part, operation, %{by: by, since: since} = ctx) do
    again? = by_same?(by, operation) and Enum.any?([part, :inserted], &is_map_key(since[name] || %{}, &1))
    not again? and not there?(name, operation, ctx)
  end

  defp there?(name, operation, %{there: there}), do: {name, operation.id} in there

  @doc "What there is in `all` without the parts that their author has again in `later`."
  @spec without([t()], [t()]) :: [t()]
  def without(all, later) do
    again? = fn uid, part, operation ->
      Enum.any?(later, fn %{state: %{authors: authors}} ->
        Enum.any?((authors[uid] || %{})[part] || [], &(&1.author_id == operation.author_id))
      end)
    end

    for %{state: state} = gone <- all,
        authors = Map.new(state.authors, fn {uid, marks} -> {uid, filter(marks, &(not again?.(uid, &1, &2)))} end),
        gone <- somebodys(%{gone | state: %{state | authors: Map.reject(authors, fn {_uid, marks} -> marks == %{} end)}}),
        do: gone
  end

  @doc "It without what `account` has in the blocks `uids`."
  @spec forget(t(), Drafts.account(), [Ops.uid()]) :: [t()]
  def forget(%__MODULE__{state: state} = gone, account, uids) do
    marks = fn {uid, marks} ->
      {uid, if(uid in uids, do: filter(marks, fn _, by -> not of?(by, account) end), else: marks)}
    end

    rows = fn {uid, rows} ->
      {uid, if(uid in uids, do: Map.reject(rows, &(elem(elem(&1, 0), 1) == account)), else: rows)}
    end

    somebodys(%{gone | state: %{state | authors: Map.new(state.authors, marks), row_bins: Map.new(state.row_bins, rows)}})
  end

  @doc "The edits of it, as `Recovery.work/5` has those in the blocks that are there."
  @spec work(t(), atom() | String.t(), keyword()) :: Drafts.work()
  def work(%__MODULE__{state: state, saved: saved} = gone, field, opts) do
    field
    |> Recovery.work(state, state, saved, opts)
    |> Map.filter(fn {{author, _form}, _edits} -> whose?(gone, author) end)
  end

  @doc "The operations in it, each by the name of its block."
  @spec operations(t()) :: [operation()]
  def operations(%__MODULE__{state: %{authors: authors, row_bins: rows} = state}) do
    named(authors, state) ++ named(for({uid, rows} <- rows, {_key, %{marks: marks}} <- rows, do: {uid, marks}), state)
  end

  defp named(authors, state) do
    for {uid, marks} <- authors, {_part, operations} <- marks, %{id: id} <- operations, do: {Ops.name(state, uid), id}
  end

  defp somebodys(%{state: %{authors: authors, row_bins: rows}} = gone) do
    marks? = Enum.any?(authors, fn {_uid, marks} -> marks |> Authors.accounts() |> Enum.any?(&whose?(gone, &1)) end)
    rows? = for {_uid, rows} <- rows, {{_address, {author, _form}, _id}, _row} <- rows, whose?(gone, author), do: true
    if marks? or rows? != [], do: [gone], else: []
  end

  defp whose?(%{whose: :all}, _author), do: true
  defp whose?(%{whose: {:only, one}}, author), do: author == one
  defp whose?(%{whose: {:except, one}}, author), do: author != one

  defp filter(marks, keep?) do
    for {part, operations} <- marks,
        left = Enum.filter(operations, &keep?.(part, &1)),
        left != [],
        into: %{},
        do: {part, left}
  end

  defp by_same?({:merged, by}, operation), do: by_same?(by, operation)
  defp by_same?(by, operation), do: by != nil and by.author_id == operation.author_id
  defp of?(operation, {author, form}), do: operation.author_id == author and to_string(operation.form || :default) == form
end

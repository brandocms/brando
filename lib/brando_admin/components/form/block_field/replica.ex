defmodule BrandoAdmin.Components.Form.BlockField.Replica do
  @moduledoc """
  A BlockField's copy of its edit session's state (`Brando.EditSession`).

  The replica keeps two things apart:

  * `confirmed` — the session's state at `rev`: every op the session has
    broadcast, in its order.
  * `pending` — this editor's own ops, applied locally at once but not yet
    confirmed by the session, oldest first.

  What the editor shows is `confirmed` with `pending` applied on top
  (`displayed/1`). When another editor's op arrives, it goes onto
  `confirmed` and the pending ops are replayed after it, which is the order
  the session will apply them in. So every editor converges on the session's
  order, while its own typing never waits for a round trip.

  Each of this editor's ops has the name the session gives it (`by/2`), so
  what the replica shows says whose work it holds as the session does.

  Pure: the BlockField does the messaging and the rendering.
  """

  alias Brando.EditSession
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops

  require Logger

  defstruct session: nil,
            monitor: nil,
            ref: nil,
            epoch: nil,
            rev: 0,
            seq: 0,
            by: nil,
            confirmed: nil,
            pending: [],
            read_only: false

  @type t :: %__MODULE__{
          session: pid() | nil,
          monitor: reference() | nil,
          ref: map() | nil,
          epoch: integer() | nil,
          rev: non_neg_integer(),
          seq: non_neg_integer(),
          by: map() | nil,
          confirmed: Ops.t() | nil,
          pending: [{non_neg_integer(), Ops.op()}],
          read_only: boolean()
        }

  @doc "A replica of a session that answered a join with `info`."
  @spec new(map(), map(), reference() | nil) :: t()
  def new(ref, %{session: session, epoch: epoch, rev: rev, state: state} = info, monitor) do
    %__MODULE__{session: session, monitor: monitor, ref: ref, epoch: epoch, rev: rev, by: info[:by], confirmed: state}
  end

  @doc "This editor's op `seq`, as the session records whose it is (`Brando.EditSession.operation/2`)."
  @spec by(t(), non_neg_integer()) :: Authors.by()
  def by(%__MODULE__{by: nil}, _seq), do: nil
  def by(%__MODULE__{by: by}, seq), do: EditSession.operation(by, seq)

  @doc "The same for the op it makes next (`local/2`)."
  @spec next_by(t()) :: Authors.by()
  def next_by(%__MODULE__{seq: seq} = replica), do: by(replica, seq + 1)

  @doc """
  The blocks this editor's unconfirmed ops changed: the ones they name
  (`Ops.op_uids/1`), a deleted block and its parent, a restored subtree and
  where it goes back, and the blocks a carried state (a recovery copy) has
  work in. A rejoin sends them (`Brando.EditSession.join/4`, `:changed`).
  """
  @spec changed(t()) :: [String.t()]
  def changed(%__MODULE__{confirmed: confirmed, pending: pending}) do
    pending
    |> Enum.flat_map(fn {_seq, op} -> changed_by(op, confirmed) end)
    |> Enum.uniq()
  end

  defp changed_by({:delete, uid}, confirmed), do: [uid | List.wrap(confirmed && Map.get(confirmed.parents, uid))]

  defp changed_by({:restore, %{uids: uids} = snapshot}, _confirmed) do
    case snapshot[:location] do
      {:child, parent, _at} -> [parent | uids]
      _ -> uids
    end
  end

  defp changed_by({:carry, %Ops{} = carried, _base}, _confirmed), do: Ops.edited(carried)
  defp changed_by(op, _confirmed), do: Ops.op_uids(op)

  @doc "The ops the session never confirmed, and the ids it would have given them."
  @spec unconfirmed(t()) :: {[Ops.op()], [term()]}
  def unconfirmed(%__MODULE__{pending: pending} = replica),
    do: {Enum.map(pending, &elem(&1, 1)), for({seq, _op} <- pending, %{id: id} <- [by(replica, seq)], do: id)}

  @doc "What the editor shows: the confirmed state with the pending ops on top."
  @spec displayed(t()) :: Ops.t()
  def displayed(%__MODULE__{confirmed: confirmed, pending: pending} = replica) do
    Enum.reduce(pending, confirmed, fn {seq, op}, acc ->
      case Ops.apply_op(acc, op, by(replica, seq)) do
        {:ok, acc} -> acc
        # The session will reject it as well, and say so.
        {:error, _} -> acc
      end
    end)
  end

  @doc """
  Record an op this editor just applied locally. Returns the replica and the
  sequence number to cast it with.
  """
  @spec local(t(), Ops.op()) :: {t(), non_neg_integer()}
  def local(%__MODULE__{} = replica, op) do
    seq = replica.seq + 1
    {%{replica | seq: seq, pending: replica.pending ++ [{seq, op}]}, seq}
  end

  @doc """
  An op broadcast by the session.

  * `{:own, replica}` — this editor's op came back. It moves from pending to
    confirmed; what the editor shows does not change.
  * `{:remote, replica, displayed}` — another editor's op.
  * `:stale` — already part of the state (a broadcast that crossed the join).
  * `:resync` — a revision is missing or the op does not apply: ask the
    session for its state.
  """
  @spec receive_op(t(), map()) :: {:own, t()} | {:remote, t(), Ops.t()} | :stale | :resync
  def receive_op(%__MODULE__{epoch: epoch} = replica, %{epoch: epoch, rev: rev} = message) do
    cond do
      rev <= replica.rev -> :stale
      rev != replica.rev + 1 -> :resync
      true -> apply_broadcast(replica, message)
    end
  end

  def receive_op(%__MODULE__{}, _message), do: :stale

  defp apply_broadcast(replica, %{rev: rev, op: op, origin: origin} = message) do
    case Ops.apply_op(replica.confirmed, op, message[:by]) do
      {:ok, confirmed} ->
        settle(%{replica | confirmed: confirmed, rev: rev}, own_seq(origin))

      {:error, reason} ->
        Logger.warning("[EditSession] broadcast op did not apply on a replica: #{inspect(reason)}")
        :resync
    end
  end

  # Another editor's op: the pending ops replay on top of it.
  defp settle(replica, nil), do: {:remote, replica, displayed(replica)}

  defp settle(%{pending: [{seq, _op} | rest]} = replica, seq), do: {:own, %{replica | pending: rest}}

  # Our op, but not the one we expected next: drop what the session can no
  # longer confirm and carry on from its state.
  defp settle(replica, seq) do
    Logger.warning("[EditSession] replica lost track of op #{seq}")
    replica = %{replica | pending: Enum.reject(replica.pending, fn {pending_seq, _} -> pending_seq <= seq end)}
    {:remote, replica, displayed(replica)}
  end

  defp own_seq({pid, seq}) when pid == self(), do: seq
  defp own_seq(_origin), do: nil

  @doc """
  The session rejected one of this editor's ops. It leaves pending, and what
  the editor shows goes back to what the session holds.
  """
  @spec receive_rejected(t(), map()) :: {t(), Ops.t(), Ops.op() | nil} | :stale
  def receive_rejected(%__MODULE__{epoch: epoch} = replica, %{epoch: epoch, seq: seq}) do
    {rejected, pending} = Enum.split_with(replica.pending, fn {pending_seq, _} -> pending_seq == seq end)
    replica = %{replica | pending: pending}

    op =
      case rejected do
        [{_seq, op}] -> op
        _ -> nil
      end

    {replica, displayed(replica), op}
  end

  def receive_rejected(%__MODULE__{}, _message), do: :stale

  @doc """
  Replace the confirmed state wholesale: a rebase broadcast, a resync, or a
  join after the session was replaced.

  The session says which of this editor's ops the state already holds (the
  `:seq` of a reply, or this process's entry in a broadcast's `:seqs`).
  Those leave pending; replaying them over the new state would put an old
  value back over a later one from another editor. The rest stay pending
  and are replayed on top.
  """
  @spec reset(t(), map()) :: {t(), Ops.t()}
  def reset(%__MODULE__{} = replica, %{epoch: epoch, rev: rev, state: state} = info) do
    handled = handled_seq(info)

    replica = %{
      replica
      | epoch: epoch,
        rev: rev,
        confirmed: state,
        session: Map.get(info, :session, replica.session),
        pending: Enum.reject(replica.pending, fn {seq, _op} -> seq <= handled end)
    }

    {replica, displayed(replica)}
  end

  defp handled_seq(%{seq: seq}) when is_integer(seq), do: seq
  defp handled_seq(%{seqs: %{} = seqs}), do: Map.get(seqs, self(), 0)
  defp handled_seq(_info), do: 0

  @doc "Whether a rebase or resync message is newer than what the replica holds."
  @spec newer?(t(), map()) :: boolean()
  def newer?(%__MODULE__{epoch: epoch, rev: rev}, %{epoch: epoch, rev: message_rev}), do: message_rev > rev
  def newer?(%__MODULE__{}, %{epoch: _other}), do: false
end

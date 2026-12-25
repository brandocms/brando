defmodule Brando.Content.Proposals.Pending do
  @moduledoc """
  Proposals awaiting review on a saved entry, for its presence row.
  The entry topic only announces that the list changed. A colleague gets
  a mark, never a proposal id, a summary, or a link to a shared review.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Proposals.{Codec, Proposal, Record}
  alias Brando.Content.Transfer
  alias Brando.Repo
  alias Brando.Tenant.Topic

  def list(schema, id, user) do
    key = Proposal.key({schema, id})
    target = Codec.target({schema, id})

    # A copy also holds its source's fingerprint. Match the destination
    # (the optional "to" in Record.entries/1) in the database, so the
    # editor never loads the operations or a colleague's proposal id.
    Repo.all(
      from(r in Record,
        where: r.scope == ^Transfer.scope() and r.status in ~w(pending approved) and r.expires_at > ^DateTime.utc_now(),
        where: fragment("jsonb_exists(?, ?)", r.fingerprints, ^key),
        where:
          fragment(
            """
            EXISTS (SELECT 1 FROM unnest(?) AS op
                    WHERE coalesce(nullif(op->'to', 'null'::jsonb), op->'target') = ?)
            """,
            r.operations,
            type(^target, :map)
          ),
        order_by: [desc: r.inserted_at, desc: r.id],
        select: %{
          id: type(fragment("CASE WHEN ? = ? THEN ? END", r.actor_id, ^user.id, r.id), :binary_id),
          expires_at: r.expires_at
        }
      )
    )
  end

  def changed(records) do
    for record <- records,
        {type, id} when is_integer(id) <- Record.entries(record.operations),
        {:ok, schema} <- [Codec.schema(type)],
        uniq: true do
      Topic.entry("proposals", schema, id)
    end
    |> Enum.each(fn topic ->
      Repo.after_commit({__MODULE__, topic}, fn ->
        Phoenix.PubSub.broadcast(Brando.pubsub(), topic, {__MODULE__, :changed})
      end)
    end)
  end
end

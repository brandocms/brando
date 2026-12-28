defmodule Brando.Content.Proposals.Receipt do
  @moduledoc false
  # `undo` is what `Brando.Content.Proposals.Baseline.encode/2` keeps for undo:
  # whole entries. Only undo reads it (`Baseline.undo/1`), so a receipt is loaded
  # without it and does not show it.
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: false}
  @schema_prefix "public"
  schema "content_proposal_receipts" do
    field :version, :integer
    field :scope, :string
    field :actor_id, :integer
    field :before, :map
    field :after, :map
    field :mappings, :map
    field :undo, :binary, redact: true, load_in_query: false
    timestamps(type: :utc_datetime_usec)
  end
end

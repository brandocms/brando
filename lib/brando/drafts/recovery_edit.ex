defmodule Brando.Drafts.RecoveryEdit do
  @moduledoc """
  The latest value of one address in a `Brando.Drafts.RecoveryDraft`.

    * `value`: the value under its column's name (`%{"cover_id" => 5}`), so
      the media in it are found by their columns. `nil` once the edit has
      been saved, moved or discarded: the row stays to refuse a late write.
    * `base`: a checksum of the stored value the edit was made over.
    * `label`: the stored name of the row it is in.
    * `operation`: which edit the row holds, a number the edit session counts
      up from 1. Only numbers from the same writer can be compared.
    * `streams`: the highest input number taken from each page.
    * `collected`: the operation a save took in its transaction, also before
      that edit is stored. With the writer gone before it could verify the
      save, an edit no later than `collected` is `possibly_saved` on offer.
    * `saved_since`: set on an offer when the stored value is no longer the
      one the edit was made over.
  """
  use Ecto.Schema

  alias Brando.Drafts.Address
  alias Brando.Drafts.RecoveryDraft

  @primary_key false
  @foreign_key_type Ecto.UUID
  @schema_prefix "public"

  @type t :: %__MODULE__{}

  schema "entry_recovery_edits" do
    belongs_to :draft, RecoveryDraft, primary_key: true
    field :address, Address, primary_key: true
    field :value, :map, redact: true
    field :base, :string
    field :label, :string, redact: true
    field :operation, :integer
    field :streams, :map, default: %{}
    field :collected, :integer
    field :updated_at, :utc_datetime_usec
    field :possibly_saved, :boolean, virtual: true, default: false
    field :saved_since, :boolean, virtual: true, default: false
  end
end

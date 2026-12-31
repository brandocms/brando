defmodule Brando.Drafts.RecoveryDraft do
  @moduledoc """
  One account's unsaved work in one named form of an entry, from one edit
  session. Its values are in `Brando.Drafts.RecoveryEdit`.

    * `creation_id`: the new entry the form was opened for, until its first
      save names the entry. With an `entry_id` the row is that save's
      receipt, so a repeated first save finds the entry (`Brando.Drafts.Store.first_save/2`).
      It outlives the entry, closed and empty.
    * `copy_id`: the working copy of a revision the work was done in, until that
      ends. On a closed row it is the receipt of what ended it
      (`Brando.Drafts.Store.end_copy/2`), which stays as long as the entry.
    * `content_id`: the content the work was done on
      (`Brando.Tenant.Registry.content_id/2`), `nil` in a schema that no
      environment has. Work on content an environment copy has replaced is for
      review only.
    * `writer`: the token of the session that may write to it.
    * `status`: `:open` while it holds a value. A closed one keeps its header
      and its rows without values, which refuse late writes.
    * `next_id`: the draft that goes on where this one closed, or that a save
      took edits of before its first write.
    * `payload`: the definitions its blocks used, which of them somebody else
      has taken out, and the revision its working copy is of (`"working_copy"`,
      which says nothing without a `copy_id`), or
      the one it was typed in when that isn't open any more (`"typed_in"`). `nil`
      when it has not been read, or is not to be changed.
    * `payload_operation`: the last edit made when the payload was read. Left
      out of a write, it is the last of the write's edits.
    * `review_only`: set on an offer whose content has been replaced.
  """
  use Ecto.Schema

  alias Brando.Drafts.RecoveryEdit

  @primary_key {:id, Ecto.UUID, autogenerate: false}
  @foreign_key_type Ecto.UUID
  @schema_prefix "public"

  @type t :: %__MODULE__{}

  schema "entry_recovery_drafts" do
    field :owner_id, :id
    field :scope, :string
    field :entry_type, :string
    field :entry_id, :id
    field :form_name, :string
    field :creation_id, Ecto.UUID
    field :copy_id, Ecto.UUID
    field :content_id, Ecto.UUID
    field :writer, Ecto.UUID
    field :status, Ecto.Enum, values: [:open, :settled, :moved, :discarded], default: :open
    field :next_id, Ecto.UUID
    field :payload, :map, redact: true
    field :payload_operation, :integer
    field :dismissed_at, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec
    field :review_only, :boolean, virtual: true, default: false
    has_many :edits, RecoveryEdit, foreign_key: :draft_id
  end
end

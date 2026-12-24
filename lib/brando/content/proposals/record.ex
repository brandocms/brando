defmodule Brando.Content.Proposals.Record do
  @moduledoc """
  A stored proposal version.

  Each refinement is a new record with the next `version`; the previous
  version is marked `superseded`, and its approval no longer counts. The
  operations are stored frozen, in `Brando.Content.Proposals.Codec` form, so
  review, preview and apply all build the same content.

  `origin` says where the proposal came from: `"assistant"` (the admin's
  Assistant, in a conversation) or `"mcp"` (a tool connected over MCP, with
  no conversation). `client` names that tool when it is known, such as
  "Claude Code". Proposals stored before `brando_207` without a
  conversation have no origin.

  `auto_applied_grant_id` is the connection (`Brando.MCP.Grant`) under which
  the proposal was applied without review (`Brando.Content.Proposals.AutoApply`),
  kept without a foreign key so the mark outlives the connection. A proposal
  that asked to be applied so and was left for review instead keeps why in
  `auto_apply_reason`, apart from its `problems`.
  """
  use Ecto.Schema

  @statuses ~w(pending approved applied undone superseded cancelled)
  @origins ~w(assistant mcp)

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: false}
  @schema_prefix "public"
  schema "content_proposals" do
    field :conversation_id, :binary_id
    field :version, :integer
    field :supersedes_id, :binary_id
    field :scope, :string
    field :actor_id, :integer
    field :summary, :string
    field :origin, :string
    field :client, :string
    field :operations, {:array, :map}
    field :fingerprints, :map
    field :module_versions, {:array, :map}
    field :problems, {:array, :map}
    field :effects, :map
    field :status, :string, default: "pending"
    field :approved_at, :utc_datetime_usec
    field :auto_applied_grant_id, :integer
    field :auto_apply_reason, :string
    field :expires_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses
  def origins, do: @origins

  @doc "Entries changed or created, from frozen operations even when a type has left the catalogue."
  def entries(operations), do: operations |> Enum.flat_map(&changed_entries/1) |> Enum.uniq()

  # A copy to another entry changes only that one; a translation's source is only read.
  defp changed_entries(%{"op" => op, "ref" => ref}) when op in ~w(create_entry create_translation), do: [{:new, ref}]
  defp changed_entries(%{"op" => "copy_block", "to" => to}) when is_map(to), do: stored_entry(to)
  defp changed_entries(%{"target" => target}), do: stored_entry(target)
  defp changed_entries(_op), do: []

  defp stored_entry(%{"new" => ref}), do: [{:new, ref}]
  defp stored_entry(%{"content_type" => type, "id" => id}), do: [{type, id}]
  defp stored_entry(_target), do: []
end

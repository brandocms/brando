defmodule Brando.Content.Proposals.Proposal do
  @moduledoc """
  An immutable, validated set of content operations.

    * `targets` — the saved baseline of each existing entry, keyed by
      `{schema, id}`, and the schema of each new entry, keyed by `{:new, ref}`
    * `fingerprints` — the baseline fingerprint of each existing entry;
      a preview or apply against changed content is refused
    * `translation_sources` — entries read while validating translations,
      used for activity on preparation only and never stored
    * `module_versions` — the version of every module a block is built from
    * `problems` — blocking validation problems; an empty list means the
      proposal can be applied
    * `effects` — counts for review, and the published entries the proposal
      changes live
    * `status`, `version`, `conversation_id`, `summary`, `expires_at` — set
      once the proposal is stored with `Brando.Content.Proposals.propose/3`
    * `origin`, `client` — where the stored proposal came from: `"assistant"`
      or `"mcp"`, and the connected tool's name when known
    * `supersedes_id` — the stored version this one replaced, if any
    * `supersedes_summary` — that version's summary, set when the proposal is
      stored
  """
  defstruct [
    :id,
    :scope,
    :actor_id,
    :status,
    :conversation_id,
    :summary,
    :origin,
    :client,
    :supersedes_id,
    :supersedes_summary,
    :expires_at,
    :auto_apply_reason,
    version: 1,
    operations: [],
    targets: %{},
    fingerprints: %{},
    translation_sources: [],
    module_versions: %{},
    problems: [],
    effects: %{}
  ]

  @type target :: {module(), integer()} | {:new, String.t()}
  @type t :: %__MODULE__{}

  @doc "A stable string key for a target, used in receipts and preview maps."
  @spec key(target) :: String.t()
  def key({:new, ref}), do: "new:#{ref}"
  def key({schema, id}), do: "#{inspect(schema)}:#{id}"
end

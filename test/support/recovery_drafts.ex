defmodule Brando.Test.RecoveryDrafts do
  @moduledoc """
  Builds what an edit session gives `Brando.Drafts.Store`, with made-up
  addresses, and reads back what it stored.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Drafts.RecoveryEdit
  alias Brando.Repo
  alias Ecto.UUID

  @doc "A draft of `owner`'s on `entry`, a struct, or a schema for a new entry."
  def draft(entry, owner, attrs \\ [])

  def draft(%schema{id: id}, owner, attrs),
    do: draft(schema, owner, Keyword.merge([entry_id: id, creation_id: nil], attrs))

  def draft(schema, owner, attrs) do
    struct!(
      %RecoveryDraft{
        id: UUID.generate(),
        owner_id: owner.id,
        scope: Drafts.scope(),
        entry_type: to_string(schema),
        form_name: "default",
        creation_id: UUID.generate(),
        writer: UUID.generate()
      },
      attrs
    )
  end

  @doc "An edit of the column `name`, and with no value the same one settled."
  def edit(name, value, operation, attrs \\ []) do
    struct!(
      %RecoveryEdit{
        address: [name],
        value: %{name => value},
        operation: operation,
        streams: %{"page" => operation}
      },
      attrs
    )
  end

  def settled(name, operation), do: edit(name, nil, operation, value: nil)

  def flush(draft, edits, rest \\ []), do: Map.merge(%{draft: draft, edits: edits}, Map.new(rest))

  @doc "Stores one flush, and returns its own result."
  def store(draft, edits, rest \\ []), do: Drafts.store([flush(draft, edits, rest)])[draft.id]

  @doc "The draft's header as it is stored, or nil."
  def header(%{id: id}), do: Repo.get(RecoveryDraft, id)

  @doc "Every row of the draft, those without a value too, as `%{name => value}`."
  def values(%{id: id}) do
    from(e in RecoveryEdit, where: e.draft_id == ^id)
    |> Repo.all()
    |> Map.new(fn %{address: [name], value: value} -> {name, value && value[name]} end)
  end

  def row(%{id: id}, name), do: Repo.get_by!(RecoveryEdit, draft_id: id, address: [name])

  def identity(draft), do: Drafts.Access.identity(draft)

  @doc "Writes a frozen example to `path` as JSON, with what is `depth` levels in on a line each."
  def freeze!(path, value, depth), do: File.write!(path, [lines(value, depth, "\n"), "\n"])

  defp lines(%{} = map, depth, line) when depth > 0 and map != %{} do
    inner = line <> "  "
    parts = for {key, value} <- Enum.sort(map), do: [inner, Jason.encode!(key), ": ", lines(value, depth - 1, inner)]
    ["{", Enum.intersperse(parts, ","), line, "}"]
  end

  defp lines([_ | _] = list, depth, line) when depth > 0 do
    inner = line <> "  "
    ["[", Enum.map_intersperse(list, ",", &[inner, lines(&1, depth - 1, inner)]), line, "]"]
  end

  defp lines(value, _depth, _line), do: Jason.encode_to_iodata!(value, maps: :strict)
end

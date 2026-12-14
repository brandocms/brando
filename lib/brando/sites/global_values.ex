defmodule Brando.Sites.GlobalValues do
  @moduledoc """
  An editor's draft of the values in one global set.

  Each edited variable keeps a fingerprint of the value the editor started
  from. Refreshing the draft takes untouched values from the saved set and
  records a conflict when both sides changed a variable differently. A link
  counts as one value. A choice applies only to the pair the editor saw.
  """

  alias Brando.Content.VarGuard

  defstruct [:set, :error, base: %{}, edits: %{}, conflicts: %{}]

  @type t :: %__MODULE__{}

  def new(set), do: merge(set, %{}, %{})

  def change(draft, params, base) do
    # A replay can supply a starting point on a new mount. It cannot
    # advance the base of an outstanding conflict on this socket.
    base = Map.merge(base, Map.take(draft.base, Map.keys(draft.conflicts)))
    rows = VarGuard.global_values(draft.set, params) |> Map.get("vars", %{}) |> Map.values()
    merge(draft.set, base, Map.new(rows, &{&1["id"], &1}))
  end

  def refresh(draft, set), do: merge(set, draft.base, draft.edits)

  def params(draft), do: %{"vars" => Map.values(draft.edits)}

  def choose(draft, id, version, choice) when choice in ["mine", "saved"] do
    case draft.conflicts[id] do
      %{version: ^version, current: current} ->
        base = Map.put(draft.base, id, current)
        edits = if choice == "mine", do: draft.edits, else: Map.delete(draft.edits, id)
        merge(draft.set, base, edits)

      _ ->
        draft
    end
  end

  # Walk the stored rows: a removed variable cannot come back, a new one
  # starts untouched, and reordering changes none of the comparisons.
  defp merge(set, base, rows) do
    Enum.reduce(set.vars, %__MODULE__{set: set}, fn var, draft ->
      merge_value(draft, var, base[var.id], rows[var.id])
    end)
  end

  defp merge_value(draft, var, start, row) do
    saved = value(var, %{})
    local = if row, do: value(var, row), else: saved
    current = value_fingerprint(var.type, saved)

    if is_nil(start) or local == saved or value_fingerprint(var.type, local) in [current, start] do
      %{draft | base: Map.put(draft.base, var.id, current)}
    else
      draft = %{draft | base: Map.put(draft.base, var.id, start), edits: Map.put(draft.edits, var.id, local)}
      if current == start, do: draft, else: conflict(draft, var.id, local, saved, current)
    end
  end

  defp conflict(draft, id, local, saved, current) do
    # A click sent before the next patch is a choice about the old pair.
    version = Base.url_encode64(fingerprint({local, saved}), padding: false)
    conflict = %{local: local, saved: saved, current: current, version: version}
    %{draft | conflicts: Map.put(draft.conflicts, id, conflict)}
  end

  # Flatpickr writes UTC with milliseconds even when the stored text
  # had no fraction. Compare instants, keeping the original text for saves.
  defp value_fingerprint(:datetime, %{"value" => value} = row) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> fingerprint(%{row | "value" => DateTime.to_unix(datetime, :microsecond)})
      _ -> fingerprint(row)
    end
  end

  defp value_fingerprint(_type, row), do: fingerprint(row)

  defp fingerprint(value), do: :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))

  # Compare what the controls send. A missing member of a link stays as
  # stored, and only the active tab of the link has a destination input.
  defp value(var, row) do
    var.type
    |> fields()
    |> Map.new(fn key ->
      name = Atom.to_string(key)
      {name, to_string(Map.get(row, name, Map.fetch!(var, key)))}
    end)
    |> normalize()
    |> Map.put("id", var.id)
  end

  defp fields(:boolean), do: [:value_boolean]
  defp fields(:link), do: [:link_type, :value, :identifier_id, :link_text, :link_target_blank]
  defp fields(type) when type in [:image, :file, :video, :gallery, :form], do: [:"#{type}_id"]
  defp fields(_type), do: [:value]

  defp normalize(%{"link_type" => type} = link) do
    link
    |> Map.delete(if(type == "identifier", do: "value", else: "identifier_id"))
    |> Map.update!("link_type", &default(&1, "url"))
    |> Map.update!("link_target_blank", &default(&1, "false"))
  end

  defp normalize(%{"value_boolean" => value}), do: %{"value_boolean" => default(value, "false")}
  defp normalize(value), do: value

  defp default("", fallback), do: fallback
  defp default(value, _fallback), do: value
end

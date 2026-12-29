defmodule Brando.Drafts.Content do
  @moduledoc "Comparison of recovery content without changing the stored restore payload."

  @override_fields ~w(title credits alt caption autoplay loop muted controls preload)
  # Fields without a `use_default_*` flag: nil is the default
  @flagless_override_fields ~w(quality)
  @override_keys ["uid", "object_id", "object_type", "placement"] ++
                   @override_fields ++ @flagless_override_fields ++ Enum.map(@override_fields, &("use_default_" <> &1))

  @restore_keys ~w(working_copy actions)

  def checksum(payload), do: payload |> normalize_payload() |> Brando.Drafts.checksum()

  # Two copies of the same edits can restore differently. Keep the saved
  # baseline content-only, including when a working copy has no edits.
  def restore_checksum(payload, baseline \\ nil) do
    content = checksum(payload)
    metadata = Map.take(payload, @restore_keys)
    if content == baseline or metadata == %{}, do: content, else: Brando.Drafts.checksum([content, metadata])
  end

  # Which revision a copy is a working copy of says how to restore it, not
  # what it holds: a working copy that holds the saved entry is no change.
  defp normalize_payload(%{"main" => _, "blocks" => blocks} = payload) when is_map(blocks) do
    payload
    |> Map.drop(@restore_keys)
    |> Map.new(fn
      {"blocks", fields} -> {"blocks", Map.new(fields, fn {name, rows} -> {name, ordered(rows, &entry_block/1)} end)}
      {key, value} -> {key, normalize(value)}
    end)
    |> normalize_rows()
  end

  defp normalize_payload(payload), do: normalize(payload)

  # An editor's work in the entry's rows says how to restore them, and "main"
  # holds the result. Only text whose row is gone is in the work alone.
  defp normalize_rows(%{"rows" => %{"own" => own}} = payload) when is_list(own) do
    case for %{"loose" => true} = operation <- own, do: Map.take(operation, ["list", "name", "value"]) do
      [] -> Map.delete(payload, "rows")
      loose -> Map.put(payload, "rows", loose)
    end
  end

  defp normalize_rows(payload), do: payload

  defp normalize(values) when is_list(values), do: Enum.map(values, &normalize/1)
  defp normalize(value) when is_map(value), do: Map.new(value, &normalize_field/1)
  defp normalize(value), do: value

  defp normalize_field({"vars", vars}) when is_list(vars), do: {"vars", Enum.map(vars, &variable/1)}

  # An override's `uid` names it for the edit session; it is not content
  defp normalize_field({"gallery_object_overrides", overrides}) when is_list(overrides),
    do:
      {"gallery_object_overrides",
       overrides |> Enum.map(&without_uid/1) |> Enum.reject(&default_override?/1) |> normalize()}

  defp normalize_field({key, child}), do: {key, normalize(child)}

  defp entry_block(%{"block" => block} = row), do: row |> Map.put("block", block(block)) |> normalize()
  defp entry_block(row), do: block(row)

  defp block(value) when is_map(value) do
    value
    |> Map.delete("sequence")
    |> Map.new(fn
      {"children", children} -> {"children", ordered(children, &block/1)}
      {"refs", refs} -> {"refs", ordered(refs, &normalize/1)}
      {"table_rows", rows} -> {"table_rows", ordered(rows, &normalize/1)}
      {"block_identifiers", identifiers} -> {"block_identifiers", ordered(identifiers, &normalize/1)}
      field -> normalize_field(field)
    end)
  end

  defp block(value), do: normalize(value)

  # Ecto's positional casts and the block store derive these sequence values
  # from the list. Keep the list order: moving an item must still change the hash.
  defp ordered(rows, fun) when is_list(rows) do
    Enum.map(rows, fn
      row when is_map(row) -> row |> Map.delete("sequence") |> fun.()
      row -> fun.(row)
    end)
  end

  defp ordered(value, _), do: normalize(value)

  # Var casting fills missing ownership and rewrites sequence on mount. Neither
  # is an edit. Keep IDs, types, values, flags and configuration verbatim.
  defp variable(%{"key" => key, "type" => type} = var) when is_binary(key) and is_binary(type),
    do: var |> Map.drop(["creator_id", "sequence"]) |> normalize()

  defp variable(value), do: normalize(value)

  # A gallery initializes one override per object even when every value inherits
  # its default. Unknown keys, explicit false/empty values and dormant custom
  # values are retained, so comparison cannot conceal real or invalid input.
  defp default_override?(%{"object_id" => id, "object_type" => type} = override)
       when not is_nil(id) and type in ["image", "video"] do
    valid_object_id?(id) && Enum.all?(Map.keys(override), &(&1 in @override_keys)) &&
      Enum.all?(@override_fields, fn field ->
        is_nil(override[field]) && Map.get(override, "use_default_" <> field, true) == true
      end) && Enum.all?(@flagless_override_fields, &is_nil(override[&1]))
  end

  defp default_override?(_), do: false

  defp without_uid(%{} = override), do: Map.delete(override, "uid")
  defp without_uid(override), do: override

  defp valid_object_id?(id) when is_integer(id), do: id > 0

  defp valid_object_id?(id) when is_binary(id) do
    case Integer.parse(id) do
      {number, ""} when number > 0 -> true
      _ -> false
    end
  end

  defp valid_object_id?(_), do: false
end

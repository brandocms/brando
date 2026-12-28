defmodule Brando.Blueprint.Sensitive do
  @moduledoc "Fields that must never enter a shared editor or recovery copy."

  def field?(schema, field) do
    password?(field) or
      (function_exported?(schema, :__schema__, 1) and field in schema.__schema__(:redact_fields))
  end

  def password?(field) do
    name = to_string(field)

    name in ["password", "password_confirmation", "password_hash", "password_digest"] or
      String.ends_with?(name, ["_password", "_password_confirmation", "_password_hash", "_password_digest"])
  end

  def drop(params, schema) do
    if function_exported?(schema, :__schema__, 1),
      do: Map.drop(params, Enum.map(schema.__schema__(:redact_fields), &to_string/1)),
      else: params
  end

  # A cast error on the parent can leave raw, indexed rows instead of
  # child changesets. Resolve their metadata without trusting a posted key
  # to name an atom or a module.
  def invalid(value, schema, field) do
    if function_exported?(schema, :__schema__, 2) do
      child(value, schema.__schema__(:embed, field) || schema.__schema__(:association, field))
    else
      value
    end
  end

  defp child(value, %{cardinality: :one, related: schema}), do: row(value, schema)
  defp child(values, %{related: schema}) when is_list(values), do: Enum.map(values, &row(&1, schema))

  defp child(values, %{related: schema}) when is_map(values),
    do: Map.new(values, fn {key, value} -> {key, row(value, schema)} end)

  defp child(value, _), do: value

  defp row(params, schema) when is_map(params) do
    for field <- schema.__schema__(:embeds) ++ schema.__schema__(:associations),
        key = to_string(field),
        Map.has_key?(params, key),
        reduce: drop(params, schema) do
      acc -> Map.update!(acc, key, &invalid(&1, schema, field))
    end
  end

  defp row(value, _), do: value

  def safe?(%Ecto.Changeset{} = cs), do: safe?(cs.data) and safe?(cs.changes) and safe?(cs.params)

  def safe?(%schema{} = value) do
    (not function_exported?(schema, :__schema__, 1) or schema.__schema__(:redact_fields) == []) and
      safe?(Map.from_struct(value))
  end

  def safe?(map) when is_map(map), do: Enum.all?(map, fn {key, value} -> not password?(key) and safe?(value) end)
  def safe?(list) when is_list(list), do: Enum.all?(list, &safe?/1)
  def safe?(_), do: true
end

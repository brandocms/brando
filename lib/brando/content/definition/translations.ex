defmodule Brando.Content.Definition.Translations do
  @moduledoc false

  alias Brando.Content.Definition.{Error, Value}
  alias Brando.Villain.Translation

  # Keep both levels as lists until duplicates have been ruled out. A map
  # literal in a compiled definition would already have lost that information.
  def build!(uid, entries) do
    Enum.reduce(entries, %{}, fn %{key: key, languages: languages}, texts ->
      path = subject(uid, key)
      if Map.has_key?(texts, key), do: Error.raise!(path, "duplicate translation key")
      Map.put(texts, key, languages!(path, languages))
    end)
  end

  defp languages!(path, languages) do
    unless Keyword.keyword?(languages), do: Error.raise!(path, "expected a keyword list of languages")

    Enum.reduce(languages, %{}, fn {language, text}, values ->
      code = Atom.to_string(language)
      if Map.has_key?(values, code), do: Error.raise!(path, "duplicate language #{code}")
      Map.put(values, code, text)
    end)
  end

  # Only authored files and Spark declarations must cover today's site
  # languages. Old snapshots and exports may predate a language being added.
  def validate!(%{"kind" => "module", "uid" => uid} = definition, source) do
    texts = Map.get(definition, "translations", %{})
    var? = Enum.any?(definition["vars"], &(&1["key"] == "t"))
    unless is_map(texts), do: Error.raise!(uid, "expected a translations map")

    if texts != %{} and definition["type"] != "liquid",
      do: Error.raise!(uid, "translations require a Liquid template")

    if texts != %{} and var?,
      do: Error.raise!(uid, ~s(translations conflict with variable "t"))

    names = Map.new(texts, fn {key, languages} -> {key, validate_text!(uid, key, languages, source)} end)

    if definition["type"] == "liquid" and not var? and Regex.match?(~r/\bt[.\[]/, definition["code"]) do
      validate_references!(source, definition, names)
    end
  end

  def validate!(_other, _source), do: :ok

  defp validate_text!(uid, key, languages, source) do
    path = subject(uid, key)

    unless is_binary(key) and Regex.match?(~r/\A[a-zA-Z_][a-zA-Z_0-9-]*\??\z/, key),
      do: Error.raise!(path, "expected a Liquid identifier")

    unless is_map(languages) and map_size(languages) > 0, do: Error.raise!(path, "missing translations")

    if source == :source do
      for code <- Brando.Languages.codes() -- Map.keys(languages),
          do: Error.raise!(path, "missing translation for #{code}")
    end

    languages
    |> Enum.sort()
    |> Enum.reduce(nil, fn {language, text}, previous ->
      Value.nonempty!(text, "#{path} [#{language}]")
      names = Translation.names(text)

      if previous && previous != names do
        Error.raise!(
          path,
          "inconsistent placeholders for #{language}: expected #{inspect(previous)}, got #{inspect(names)}"
        )
      end

      names
    end)
  end

  defp validate_references!(:source, definition, names) do
    parser = Brando.config(Brando.Villain, :liquex_parser) || Brando.Villain.LiquexParser

    case Liquex.parse(definition["code"], parser) do
      {:ok, document} -> validate_references!({:parsed, document}, definition, names)
      error -> Error.raise!(definition["uid"], "invalid Liquid template: #{inspect(error)}")
    end
  end

  defp validate_references!({:parsed, document}, definition, names) do
    unless names == %{} and binds_t?(document), do: walk(document, definition["uid"], names)
  end

  # Templates without a dictionary can also bind t through assign, capture or a loop.
  defp binds_t?({key, "t"}) when key in [:left, :identifier], do: true
  defp binds_t?({_, value}), do: binds_t?(value)
  defp binds_t?(list) when is_list(list), do: Enum.any?(list, &binds_t?/1)
  defp binds_t?(_), do: false

  # Walk actual Liquid expressions (including assign, echo and nested tags),
  # never examples in comments, raw blocks or string literals.
  defp walk([{:field, [{:key, "t"}, access | _]}, {:filters, filters}], uid, names) do
    reference!(access, filters, uid, names)
    walk(filters, uid, names)
  end

  defp walk({:field, [{:key, "t"}, access | _]}, uid, names), do: reference!(access, [], uid, names)
  defp walk({_, value}, uid, names), do: walk(value, uid, names)
  defp walk(list, uid, names) when is_list(list), do: Enum.each(list, &walk(&1, uid, names))
  defp walk(_value, _uid, _names), do: :ok

  defp reference!({:accessor, {:literal, key}}, filters, uid, names), do: reference!({:key, key}, filters, uid, names)
  defp reference!({:accessor, _dynamic}, _filters, _uid, _names), do: :ok

  defp reference!({:key, key}, filters, uid, names) do
    path = subject(uid, key)
    required = Map.get_lazy(names, key, fn -> Error.raise!(path, "unknown translation key") end)

    supplied =
      case filters do
        [{:filter, ["interpolate", {:arguments, arguments}]} | _] ->
          argument_names!(arguments, path)

        _ ->
          []
      end

    case required -- supplied do
      [] -> :ok
      missing -> Error.raise!(path, "missing interpolation arguments: #{Enum.join(missing, ", ")}")
    end
  end

  defp argument_names!(arguments, path) do
    Enum.reduce(arguments, [], fn
      {:keyword, [name, _]}, names ->
        if name in names, do: Error.raise!(path, "duplicate interpolation argument #{name}")
        [name | names]

      _, _ ->
        Error.raise!(path, "interpolate expects named arguments")
    end)
  end

  defp subject(uid, key), do: ~s(module "#{uid}" translation "#{key}")
end

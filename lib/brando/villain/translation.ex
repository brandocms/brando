defmodule Brando.Villain.Translation do
  @moduledoc false

  alias Brando.Villain.{Markdown, Parser, TemplateView}
  alias Liquex.Context

  # Keep a parameterized string identifiable until the filter consumes it.
  # Printing it directly (e.g. after an admin template edit) is a render
  # failure, just like leaving an argument out of the filter.
  defstruct [:key, :language, :text, :required]

  @placeholder ~r/%\{([a-zA-Z_][a-zA-Z_0-9-]*\??)\}/

  def names(text) do
    @placeholder |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq() |> Enum.sort()
  end

  def assign(context, %{translations: translations}, base) when map_size(translations) > 0 do
    language = Context.get(base, "language")
    default = Brando.Languages.default_language()
    plain? = Markdown.template_context?(context)

    dictionary =
      Map.new(translations, fn {key, languages} ->
        selected = if Map.has_key?(languages, language), do: language, else: default
        text = languages[selected] || raise Liquex.Error, "Missing translation t.#{key} for #{language} and #{default}"
        {key, value(key, selected, text, plain?)}
      end)

    Context.assign(context, "t", dictionary)
  end

  def assign(context, _module, _base), do: context

  defp value(key, language, text, plain?) do
    escaped = if plain?, do: text, else: Parser.escape_var_value(text)

    case names(text) do
      [] -> escaped
      required -> %__MODULE__{key: key, language: language, text: escaped, required: required}
    end
  end

  def interpolate(%__MODULE__{} = value, arguments, context) do
    plain? = Markdown.template_context?(context)
    text = if plain?, do: value.text, else: Parser.unescape_var_value(value.text)

    values =
      Map.new(arguments, fn
        {:keyword, [name, argument]} -> {name, argument_text(argument, context, plain?)}
        _ -> raise Liquex.Error, "interpolate expects named arguments"
      end)

    result = Regex.replace(@placeholder, text, fn _, name -> values[name] || missing!(value, name) end)
    if plain?, do: result, else: Parser.escape_var_value(result)
  end

  # A record's fields and literals can be read as typed. Plain vars and
  # globals are already processed when the module puts them in the context.
  defp argument_text({:field, [{:key, name} | _]} = argument, context, false) do
    if TemplateView.view_mode(Context.get(context, name)) == :escape or not TemplateView.read?(argument, context) do
      argument_text(argument, context, true)
    else
      case TemplateView.eval_markup(argument, context) do
        nil -> nil
        value -> value |> text() |> Parser.unescape_var_value()
      end
    end
  end

  defp argument_text(argument, context, _plain?), do: argument |> TemplateView.eval_typed(context) |> text()

  defp text(nil), do: nil
  defp text(value), do: Liquex.Render.to_output_string(value)

  def missing!(%__MODULE__{key: key, language: language}, name),
    do: raise(Liquex.Error, "Missing interpolation argument #{name} for t.#{key} [#{language}]")

  defimpl String.Chars do
    def to_string(value), do: Brando.Villain.Translation.missing!(value, Enum.join(value.required, ", "))
  end
end

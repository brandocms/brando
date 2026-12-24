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

    if plain?,
      do: Context.assign(context, "t", dictionary),
      else: TemplateView.assign_dictionary(context, "t", dictionary)
  end

  def assign(context, _module, _base), do: context

  defp value(key, language, text, plain?) do
    case names(text) do
      [] ->
        text

      required ->
        escaped = if plain?, do: text, else: Parser.escape_var_value(text)
        %__MODULE__{key: key, language: language, text: escaped, required: required}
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

  # A field can cross several views (a child's processed vars, for
  # example). Read it as Liquid prints it, then undo just the output
  # escaping. A literal, including one assigned to a name, was never escaped.
  defp argument_text(argument, context, false) do
    value = argument |> TemplateView.eval_markup(context) |> text()
    if value && TemplateView.read?(argument, context), do: Parser.unescape_var_value(value), else: value
  end

  defp argument_text(argument, context, true), do: argument |> TemplateView.eval_typed(context) |> text()

  defp text(nil), do: nil
  defp text(value), do: Liquex.Render.to_output_string(value)

  def missing!(%__MODULE__{key: key, language: language}, name),
    do: raise(Liquex.Error, "Missing interpolation argument #{name} for t.#{key} [#{language}]")

  defimpl String.Chars do
    def to_string(value), do: Brando.Villain.Translation.missing!(value, Enum.join(value.required, ", "))
  end
end

defmodule Brando.Villain.Translation do
  @moduledoc false

  use Gettext, backend: Brando.Gettext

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
        {:keyword, [name, argument]} -> {name, argument_text(argument, context, plain?, value, name)}
        _ -> raise Liquex.Error, "interpolate expects named arguments"
      end)

    result = Regex.replace(@placeholder, text, fn _, name -> values[name] || missing!(value, name) end)
    if plain?, do: result, else: Parser.escape_var_value(result)
  rescue
    # Live Preview and frontend edit both render with block markers. While an
    # argument is incomplete, leave just this output blank, as the inline
    # editor does. A checked render must still diagnose the failed block.
    error in Liquex.Error ->
      if Brando.FrontendEdit.annotating?() and not Brando.Villain.RenderFailures.collecting?(),
        do: "",
        else: reraise(error, __STACKTRACE__)
  end

  # A field can cross several views (a child's processed vars, for
  # example). Read it as Liquid prints it, then undo just the output
  # escaping. A literal, including one assigned to a name, was never escaped.
  defp argument_text(argument, context, plain?, translation, name) do
    value = if plain?, do: TemplateView.eval_typed(argument, context), else: TemplateView.eval_markup(argument, context)
    text = text(value, translation, name)
    if text && !plain? && TemplateView.read?(argument, context), do: Parser.unescape_var_value(text), else: text
  end

  defp text(nil, _translation, _name), do: nil

  # Liquex also calls String.Chars on values nested inside lists and maps.
  # Keep its formatting for printable values, including link vars.
  defp text(value, translation, name) do
    Liquex.Render.to_output_string(value)
  rescue
    error in Protocol.UndefinedError ->
      if error.protocol != String.Chars, do: reraise(error, __STACKTRACE__)

      reraise Liquex.Error,
              gettext("Invalid interpolation argument %{name} for t.%{key} [%{language}]",
                name: name,
                key: translation.key,
                language: translation.language
              ),
              __STACKTRACE__
  end

  def missing!(%__MODULE__{key: key, language: language}, name),
    do: raise(Liquex.Error, "Missing interpolation argument #{name} for t.#{key} [#{language}]")

  defimpl String.Chars do
    def to_string(value), do: Brando.Villain.Translation.missing!(value, Enum.join(value.required, ", "))
  end
end

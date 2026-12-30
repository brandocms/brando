defmodule BrandoAdmin.Components.Form.Input.Options do
  @moduledoc """
  Shared expansion of the symbolic `:options` tokens a form input can declare.

  `input :language, :select, options: :languages` is resolved at render time,
  because the language lists come from config and Brando supports changing them
  at runtime (`Brando.RuntimeConfig`) — so this deliberately does NOT memoize.

  Select and MultiSelect cache prepared options against the expanded specification.
  Callable providers are loaded on mount, opening the picker, and explicit refresh.
  Declare `options_depends_on: [:language, ...]` for providers that also need to
  reload when particular form fields change. Other keystrokes do not query them.
  """

  use BrandoAdmin.Translator

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias BrandoAdmin.Components.Form.Input.OptionReads

  @tokens [:languages, :admin_languages]

  @doc "The `:options` tokens this module expands."
  def tokens, do: @tokens

  @doc """
  Expand `:languages` / `:admin_languages` into `%{label:, value:}` maps.

  Both config keys hold `[[value: "en", text: "English"], …]`.
  """
  def expand(token) when token in @tokens do
    token
    |> languages()
    |> Enum.map(fn [{:value, value}, {:text, text}] -> %{label: text, value: value} end)
  end

  def expand(other), do: other

  # The content languages are the current site's (`Brando.Languages`); the
  # admin's interface languages are the installation's.
  defp languages(:languages), do: Brando.Languages.languages()
  defp languages(:admin_languages), do: Brando.config(:admin_languages)

  @doc """
  Translate the labels of options declared in the Blueprint, like
  `%{value: :published, label: t("Published")}`, in the schema's gettext
  domain, as radios do. Options from a function are data (entry titles and
  the like) and are left alone, and so are a var's: its labels are text an
  admin typed, not msgids.
  """
  def translate_labels(options, %{form: %{source: %{data: %Brando.Content.Var{}}}}), do: options

  def translate_labels(options, %{form: %{source: %{data: %{__struct__: schema}}}}) when is_list(options) do
    Enum.map(options, fn
      %{label: label} = opt when is_binary(label) -> %{opt | label: schema |> g(label) |> Phoenix.HTML.safe_to_string()}
      opt -> opt
    end)
  end

  def translate_labels(options, _field), do: options

  @doc """
  An option label as HTML. Labels are text: entry titles, user names and
  module params come from data other admins control, so a binary label is
  escaped. Option lists written in code that need markup (swatches, icons)
  pass the label as `{:safe, iodata}` (`Phoenix.HTML.raw/1`), which is the
  only way markup reaches the page; stored data never arrives as a tuple.
  """
  def label_html({:safe, _} = label), do: Phoenix.HTML.safe_to_string(label)
  def label_html(nil), do: ""
  def label_html(label), do: label |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  @doc """
  An option label as plain text, for attributes and filtering: the text of a
  `{:safe, iodata}` label without its tags, its entities decoded.
  """
  def label_text({:safe, _} = label),
    do: label |> Phoenix.HTML.safe_to_string() |> HtmlSanitizeEx.strip_tags() |> HtmlEntities.decode()

  def label_text(nil), do: ""
  def label_text(label), do: to_string(label)

  @doc """
  Entry options with what their identifiers read loaded, in one query per
  association for the list (`Brando.Content.preload_identifier/2`), when
  they are entries of one Blueprint. Other lists are returned as they are.
  """
  def preload_identifiers([%module{} | _] = options) do
    if function_exported?(module, :__identifier_preloads__, 0) and Enum.all?(options, &is_struct(&1, module)),
      do: Brando.Content.preload_identifier(module, options),
      else: options
  end

  def preload_identifiers(options), do: options

  @doc """
  The options an input declares, as `normalize` makes them for the `picker` that
  shows them. Those of a function that doesn't take the form are read once for the
  rows that share it (`OptionReads`).
  """
  def read(field, opts, picker, normalize) do
    normalize = &(&1 |> normalize.() |> preload_identifiers())

    case opts |> Keyword.get(:options) |> expand() do
      nil -> []
      fun when is_function(fun) -> OptionReads.read(fun, field.form, opts, picker, normalize)
      options -> options |> translate_labels(field) |> normalize.()
    end
  end

  @doc """
  Toggles a picker, loading its options through `open` when it opens.

  A validation can have queued the new form just behind the click. Load a
  provider after that update, even when its automatic reload dependencies
  stayed the same. Static choices can open immediately.
  """
  def toggle(socket, open) do
    cond do
      socket.assigns.open || socket.assigns[:opening] ->
        close(socket)

      is_function(socket.assigns.opts[:options]) ->
        Phoenix.LiveView.send_update(socket.assigns.myself, action: :open_options)
        assign(socket, :opening, true)

      true ->
        open.(assign(socket, :open, true))
    end
  end

  @doc "Opens a queued picker with the current form unless the editor already closed it."
  def finish_open(%{assigns: %{opening: true}} = socket, open) do
    OptionReads.forget()
    open.(assign(socket, opening: false, open: true))
  end

  def finish_open(socket, _open), do: socket

  @doc "Whether the form has been drawn again, by a save or a replacement, since `field` was sent (`Form.Fields.send_edit/5`)."
  def overtaken?(%{assigns: %{field: shown}}, field), do: shown.form.options[:drawn] != field.form.options[:drawn]

  @doc "Closes the picker and cancels a pending request to open it."
  def close(socket), do: assign(socket, opening: false, open: false)

  @doc "Loads and caches options until the specification or a declared dependency changes, or a refresh is forced."
  def assign_options(socket, load, force? \\ false) do
    %{field: field, opts: opts} = socket.assigns
    expanded_opts = Keyword.update(opts, :options, nil, &expand/1)
    dependencies = Enum.map(Keyword.get(opts, :options_depends_on, []), &{&1, field.form[&1].value})
    key = {field.form.id, field.field, expanded_opts, dependencies}

    if !force? and socket.assigns[:input_options_key] == key do
      socket
    else
      socket
      |> assign(:input_options, load.(field, expanded_opts))
      |> assign(:input_options_key, key)
    end
  end
end

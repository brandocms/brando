defmodule BrandoAdmin.Components.Form.Input.Options do
  @moduledoc """
  Shared expansion of the symbolic `:options` tokens a form input can declare.

  `input :language, :select, options: :languages` is resolved at render time,
  because the language lists come from config and Brando supports changing them
  at runtime (`Brando.RuntimeConfig`) — so this deliberately does NOT memoize.

  Select and MultiSelect hold what they show (`assign_options/4`): all their options
  while the picker is open, and the selected ones while it is closed. An options
  function runs when the picker opens, on an explicit refresh, and for a closed one
  when it has something selected that it can't name yet.
  Declare `options_depends_on: [:language, ...]` for functions that also need to
  run again when particular form fields change. Other keystrokes do not run them.
  """

  use BrandoAdmin.Translator

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias BrandoAdmin.Components.Form.Input.OptionReads
  alias Ecto.Changeset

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

  # Those of a function that doesn't take the form are read once for the rows
  # that share it (`OptionReads`)
  defp read(%{form: form} = field, opts) do
    case opts[:options] do
      nil -> []
      fun when is_function(fun) -> OptionReads.read(fun, form, opts, &prepare_all/1)
      options -> options |> translate_labels(field) |> prepare_all()
    end
  end

  # The form's own rows can be the options: without those a save takes out
  defp prepare_all(options) do
    options
    |> Enum.reject(&match?(%Changeset{action: :replace}, &1))
    |> Enum.map(fn
      %Changeset{} = changeset -> Changeset.apply_changes(changeset)
      option -> option
    end)
    |> preload_identifiers()
    |> Enum.map(&prepare/1)
  end

  defp prepare(%{label: _, value: value} = option) when is_binary(value), do: option
  defp prepare(%{label: _, value: value} = option), do: %{option | value: to_string(value)}

  # Match an entry on its id even if it has a field of its own called "value"
  defp prepare(%module{} = entry) do
    if function_exported?(module, :__identifier__, 2),
      do: %{value: to_string(entry.id), entry: entry, origin: Map.get(entry, :library_origin)},
      else: entry
  end

  defp prepare(option), do: option

  # An entry's identifier is made when the picker shows it
  defp name(%{entry: %module{} = entry} = option) when not is_map_key(option, :label) do
    identifier = module.__identifier__(entry, skip_cover: true)

    Map.merge(option, %{
      label: Brando.Content.Identifier.title_text(identifier),
      status: identifier.status,
      language: Map.get(entry, :language)
    })
  end

  defp name(option), do: option

  # What the field shows of an option, open or closed. Without the entry a closed
  # picker is small, and the same as before when something else in the entry was saved.
  defp shown(option) do
    case name(option) do
      %{entry: %_{}} = option -> %{option | entry: nil}
      option -> option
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

  @doc "Closes the picker, which lets go of its options, and cancels a pending request to open it."
  def close(socket), do: assign(socket, opening: false, open: false, input_options: nil)

  @doc """
  Assigns what a picker shows: `:shown_options`, each of `selected` with its option,
  or nil when its options don't have it, and, while it is open, `:input_options` with
  all of them, else nil.

  They are read again when the specification or a declared dependency changes, with
  `force?`, and when a closed picker is to show one it hasn't seen.

  `key` gives what `selected` calls an option.
  """
  def assign_options(socket, selected, key, force? \\ false) do
    %{field: field, opts: opts, open: open?} = socket.assigns
    expanded_opts = Keyword.update(opts, :options, nil, &expand/1)
    dependencies = Enum.map(Keyword.get(opts, :options_depends_on, []), &{&1, field.form[&1].value})
    source = {field.form.id, field.field, expanded_opts, dependencies}

    same? = !force? and socket.assigns[:input_options_key] == source
    shown = if same?, do: socket.assigns.shown_options, else: %{}

    {options, shown} =
      cond do
        open? ->
          held = if same?, do: socket.assigns.input_options
          options = held || field |> read(expanded_opts) |> Enum.map(&name/1)
          {options, pick(options, selected, key, shown)}

        Enum.all?(selected, &is_map_key(shown, &1)) ->
          {nil, Map.take(shown, Enum.to_list(selected))}

        true ->
          {nil, field |> read(expanded_opts) |> pick(selected, key, shown)}
      end

    assign(socket, input_options: options, shown_options: shown, input_options_key: source)
  end

  @doc "The first option that `fun` holds for, with its label, also of a picker that is closed."
  def find(%{assigns: %{input_options: nil, field: field, opts: opts}}, fun) do
    option = field |> read(Keyword.update(opts, :options, nil, &expand/1)) |> Enum.find(fun)
    option && name(option)
  end

  def find(%{assigns: %{input_options: options}}, fun), do: Enum.find(options, fun)

  # The first of two options with the same key is the one that counts
  defp pick(options, selected, key, shown) do
    Enum.reduce(options, Map.new(selected, &{&1, shown[&1]}), fn option, shown ->
      key = key.(option)
      if match?(%{^key => nil}, shown), do: %{shown | key => shown(option)}, else: shown
    end)
  end
end

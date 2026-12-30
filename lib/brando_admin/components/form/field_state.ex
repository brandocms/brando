defmodule BrandoAdmin.Components.Form.FieldState do
  @moduledoc """
  What a keyed entry or row input draws. Comparing the FormField itself
  would compare its entire form. Keep the form available to the input when
  it renders, but track these values in the comprehension instead.
  """

  import Phoenix.Component, only: [used_input?: 1]

  alias Brando.Blueprint.Forms.Subform
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.Options
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Visibility

  @simple ~w(checkbox code color date datetime disclosed_text email hidden hidden_i18n
    i18n_text i18n_textarea number override_text override_toggle_group phone
    slug status status_compact text textarea toggle)a

  @known ~w(entries file gallery image multi_select password rich_text select string_list video)a

  @doc """
  Whether the input can read anything in the form, other lists' rows too: one
  of the site's own, or one with a function that gets the form each time.
  """
  def opaque?(%Subform{component: nil, style: {:transformer, _}, default: default}), do: is_function(default)

  def opaque?(%Subform{component: component}),
    do: component not in [nil, Input.Vars, Input.Globals, Input.IdentityTypeConfig]

  def opaque?(%{type: :radios, opts: opts}), do: is_function(opts[:options]) and is_nil(opts[:options_depends_on])
  def opaque?(%{type: type}), do: type not in @simple and type not in @known

  @doc """
  `inputs` with what each draws of `form`. `whole` is compared for an input
  that can read all of it.
  """
  def inputs(form, inputs, whole \\ nil) do
    # A declaration keeps its position even when show_if hides it. Two
    # mutually exclusive inputs can edit the same field.
    Enum.with_index(inputs, fn input, index ->
      state = for_input(form, input, whole)
      {index, if(state.hidden?, do: input, else: render_options(input, form)), state}
    end)
  end

  def for_input(form, input, whole \\ nil) do
    cond do
      Visibility.hidden?(Map.get(input, :opts), form) ->
        %{hidden?: true}

      # An edit reaches these rows past the fields around them
      # (`Fields.send_edit/5`), and any other change with a new `:drawn`.
      form.options[:drawn] && SubformHelpers.numbered?(input) ->
        %{hidden?: false, list: {form.id, form.options[:drawn]}}

      true ->
        %{
          hidden?: false,
          field: input_value(input, form[input.name]),
          row: SubformHelpers.row_key(form),
          dependencies: with(:form <- dependencies(input, form), do: whole || form)
        }
    end
  end

  # A prefix callback and an absolute URL can read any field. Compare
  # their results and let the slug use them without a second lookup.
  defp render_options(%{type: :slug, name: name, opts: opts} = input, form) do
    %{input | opts: Keyword.put(opts, :slug_preview, Input.slug_preview(form[name], opts))}
  end

  defp render_options(input, _form), do: input

  defp input_value(%{type: type}, field) when type in [:radios, :select, :checkbox, :toggle, :status, :status_compact],
    do: choice(field)

  defp input_value(_, field), do: value(field)

  # A choice can be normalized back to its previous value. The browser
  # still needs that value when it just submitted a different one.
  @doc false
  def choice(field), do: {value(field), field.form.params[to_string(field.field)]}

  defp value(field), do: {field.id, field.name, field.value, field.errors, field.errors != [] and used_input?(field)}

  defp dependencies(%{type: type}, _) when type in @simple, do: nil

  # Casting drops the blank lines string_list_rows/1 keeps while editing.
  defp dependencies(%{name: name, type: :string_list}, form), do: form.params[to_string(name)]

  # On rejoin TipTap holds its document through both the saved and the
  # recovered form. It needs the validation patch even when recovery kept
  # exactly the saved text (including a row another editor just saved).
  defp dependencies(%{type: :rich_text}, form), do: form.action

  # The input shows the association, but submits the foreign key and
  # displays its errors. Either one can change independently of the other.
  defp dependencies(%{name: name, type: type}, form) when type in [:image, :video, :file],
    do: value(form[:"#{name}_id"])

  defp dependencies(%{name: name, type: :gallery}, form), do: Map.get(form.data, name)

  defp dependencies(%{name: name, type: :password}, form), do: value(form[:"#{name}_confirmation"])

  defp dependencies(%{type: type, opts: opts}, form) when type in [:select, :radios] do
    case opts[:options] do
      # A select consults the current form on open and on forced refresh.
      # options_depends_on only controls automatic reloads.
      fun when is_function(fun) and type == :select ->
        :form

      fun when is_function(fun) ->
        # A radio provider without a declared list can read any field.
        case Keyword.fetch(opts, :options_depends_on) do
          {:ok, fields} -> Enum.map(fields, &form[&1].value)
          :error -> :form
        end

      options ->
        Options.expand(options)
    end
  end

  # A subform's default callback sees the whole entry when adding a row.
  defp dependencies(%Subform{default: default}, _form) when is_function(default), do: :form

  defp dependencies(%Subform{component: component, name: name}, form) when component in [nil, Input.Vars, Input.Globals],
    do: {form.action, Map.get(form.data, name)}

  defp dependencies(%Subform{component: Input.IdentityTypeConfig}, form), do: form[:type].value

  # Site components and inputs that work with the whole changeset (for
  # example a multi select) must always receive the latest form.
  defp dependencies(_input, _form), do: :form
end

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
    slug status status_compact string_list text textarea toggle)a

  def inputs(form, inputs) do
    for input <- inputs do
      state = for_input(form, input)
      {if(state.hidden?, do: input, else: render_options(input, form)), state}
    end
  end

  def for_input(form, input) do
    if Visibility.hidden?(Map.get(input, :opts), form) do
      %{hidden?: true}
    else
      %{
        hidden?: false,
        field: value(form[input.name]),
        row: SubformHelpers.row_key(form),
        dependencies: dependencies(input, form)
      }
    end
  end

  # A prefix callback and an absolute URL can read any field. Compare
  # their results and let the slug use them without a second lookup.
  defp render_options(%{type: :slug, name: name, opts: opts} = input, form) do
    %{input | opts: Keyword.put(opts, :slug_preview, Input.slug_preview(form[name], opts))}
  end

  defp render_options(input, _form), do: input

  defp value(field), do: {field.id, field.name, field.value, field.errors, field.errors != [] and used_input?(field)}

  defp dependencies(%{type: type}, _) when type in @simple, do: nil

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
      fun when is_function(fun) ->
        # A provider without a declared list can read anything on open.
        case Keyword.fetch(opts, :options_depends_on) do
          {:ok, fields} -> Enum.map(fields, &form[&1].value)
          :error -> form
        end

      options ->
        Options.expand(options)
    end
  end

  # A subform's default callback sees the whole entry when adding a row.
  defp dependencies(%Subform{default: default}, form) when is_function(default), do: form

  defp dependencies(%Subform{component: component, name: name}, form) when component in [nil, Input.Vars, Input.Globals],
    do: {form.action, Map.get(form.data, name)}

  defp dependencies(%Subform{component: Input.IdentityTypeConfig}, form), do: form[:type].value

  # Site components and inputs that work with the whole changeset (for
  # example a multi select) must always receive the latest form.
  defp dependencies(_input, form), do: form
end

defmodule BrandoAdmin.Components.Form.Fieldset do
  @moduledoc false
  use BrandoAdmin.Translator
  use BrandoAdmin, :component

  alias BrandoAdmin.Components.Form.Fieldset
  alias BrandoAdmin.Components.Form.FieldState

  # prop current_user, :any
  # prop fieldset, :any
  # prop form, :any
  # prop translations, :any
  # prop form_cid, :any
  # prop read_generation, :integer — the form's `Boundary.read_generation/0`:
  #   a change draws the fields again, so inputs that keep read decisions
  #   (`Input.Entries`, in a subform's rows too) decide anew

  # prop source_locked, :boolean — a synchronized translation's form
  #   (`Form.Translation.locked?/1`): media in its variables follows the source

  def render(assigns) do
    assigns =
      assigns
      |> Map.put_new(:read_only_text, %{})
      |> Map.put_new(:read_generation, nil)
      |> Map.put_new(:source_locked, false)
      # The keyed state below tracks the input's dependencies. Passing
      # @form here would also mark every input changed on every edit.
      |> Map.put(:current_form, assigns.form)

    ~H"""
    <fieldset
      :if={!@fieldset.superuser or BrandoAdmin.Authorization.superuser?(@current_user)}
      class={[
        @fieldset.size,
        @fieldset.label && "labelled",
        @fieldset.align == :end && "align-end",
        @fieldset.style == :inline && "inline",
        @fieldset.shaded && "shaded"
      ]}
    >
      <legend :if={@fieldset.label}>{g(@form.source.data.__struct__, @fieldset.label)}</legend>
      {if @fieldset.component, do: @fieldset.component.(assigns)}
      <Fieldset.Field.render
        :for={{index, input, state} <- FieldState.inputs(@form, @fieldset.fields)}
        :key={index}
        form={@current_form}
        state={state}
        relations={@relations}
        input={input}
        read_only_message={@read_only_text[input.name]}
        current_user={@current_user}
        form_cid={@form_cid}
        form_id={@form_id}
        read_generation={@read_generation}
        source_locked={@source_locked}
      />
    </fieldset>
    """
  end
end

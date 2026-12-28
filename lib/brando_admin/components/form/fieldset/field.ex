defmodule BrandoAdmin.Components.Form.Fieldset.Field do
  @moduledoc false
  use BrandoAdmin, :component
  use BrandoAdmin.Translator
  # use Phoenix.HTML

  alias BrandoAdmin.Components.Form.FieldState
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.Subform
  alias BrandoAdmin.Components.Form.Transformer

  # prop input, :map
  # prop form, :form
  # prop current_user, :any

  # data label, :string
  # data instructions, :string
  # data placeholder, :string

  def render(assigns) do
    assigns =
      assigns
      |> assign(:label, subform_text(assigns, :label))
      |> assign(:instructions, subform_text(assigns, :instructions))
      |> assign(:placeholder, nil)
      |> assign_new(:state, fn -> FieldState.for_input(assigns.form, assigns.input) end)
      |> assign_field()
      # Already resolved at Blueprint compile time by `Forms.Dsl.transform_form/1`.
      |> assign(:custom_component, Map.get(assigns.input, :component))
      |> assign_new(:form_cid, fn -> nil end)
      |> assign_new(:form_id, fn -> nil end)
      |> assign_new(:read_only_message, fn -> nil end)
      |> assign_new(:read_generation, fn -> nil end)
      |> assign_new(:source_locked, fn -> false end)

    ~H"""
    <%= unless @state.hidden? do %>
      <%= if @input.__struct__ == Brando.Blueprint.Forms.Subform do %>
        <%= if @custom_component do %>
          <.live_component
            module={@custom_component}
            id={"#{@form.id}-#{@input.name}-custom-component"}
            field={@field}
            label={@label}
            instructions={@instructions}
            placeholder={@placeholder}
            subform={@input}
            current_user={@current_user}
            form_cid={@form_cid}
            form_id={@form_id}
            read_generation={@read_generation}
            source_locked={@source_locked}
            opts={[]}
          />
        <% else %>
          <%= if match?({:transformer, _}, @input.style) do %>
            <.live_component
              module={Transformer}
              id={"#{@form.id}-transformer-#{@input.name}"}
              field={@field}
              subform={@input}
              label={@label}
              instructions={@instructions}
              current_user={@current_user}
              form_cid={@form_cid}
              form_id={@form_id}
              read_generation={@read_generation}
            />
          <% else %>
            <.live_component
              module={Subform}
              id={"#{@form.id}-subform-#{@input.name}"}
              field={@field}
              subform={@input}
              label={@label}
              relations={@relations}
              instructions={@instructions}
              placeholder={@placeholder}
              current_user={@current_user}
              form_cid={@form_cid}
              form_id={@form_id}
              read_generation={@read_generation}
            />
          <% end %>
        <% end %>
      <% else %>
        <input :if={@observed} type="hidden" name={"__entry_observed[#{@input.name}]"} value={@observed} />
        <Primitives.input
          field={@field}
          label={@label}
          instructions={if @read_only_message && @input.type != :rich_text, do: read_only_notice(@read_only_message)}
          placeholder={@placeholder}
          opts={user_opts(@input, @current_user, @read_only_message)}
          type={@input.type}
          current_user={@current_user}
          form_id={@form_id}
          target={@form_cid}
          ai_actions={if @read_only_message, do: [], else: @input.actions}
        />
      <% end %>
    <% end %>
    """
  end

  defp assign_field(assigns) do
    field = assigns.form[assigns.input.name]
    observed = unless assigns.state.hidden?, do: SharedText.observed_input(assigns[:form_id], field)
    field = if observed, do: put_in(field.form.options[:entry_observed], %{field.field => observed}), else: field
    assign(assigns, field: field, observed: observed)
  end

  # A top-level input renders locked exactly when a save ignores it
  # (`LockedFields`)
  defp user_opts(input, _user, message) when is_binary(message) and input.type != :rich_text do
    (input.opts || []) |> Keyword.delete(:instructions) |> Keyword.put(:locked, true)
  end

  defp user_opts(input, user, _) do
    locked? = LockedFields.locked_input?(input, BrandoAdmin.Authorization.superuser?(user))
    Keyword.put(input.opts || [], :locked, locked?)
  end

  defp read_only_notice(message) do
    assigns = %{message: message}

    ~H"""
    <span role="status">{@message}</span>
    """
  end

  # A subform's label and instructions from the form DSL, translated in the
  # schema's domain. Plain inputs resolve theirs in `Primitives.input/1`.
  defp subform_text(%{input: %Brando.Blueprint.Forms.Subform{} = subform, form: form}, key) do
    case Map.get(subform, key) do
      nil -> nil
      text -> form.source.data.__struct__ |> g(text) |> Phoenix.HTML.safe_to_string()
    end
  end

  defp subform_text(_assigns, _key), do: nil
end

defmodule BrandoAdmin.Components.Form.Input.CreateEntry do
  @moduledoc """
  The **Create** dialog of a `:select` or `:multi_select` with
  `form: {Module, :form_name}`: `Module`'s named form, cast as the regular
  form casts a new entry (the editor's content language, the form's `default_params`, and the fields it
  locks for the editor, `BrandoAdmin.Components.Form.LockedFields`), and
  saved through `Module`'s context.

  The input holds the state (`assign_create/2`). The dialog's changeset
  exists only while it is open: the target form's fields render only then
  (a form whose select creates entries of the same form would otherwise
  mount itself without end), an update from the parent form leaves an open
  dialog as it is, and opening it again starts empty.
  """
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  import Phoenix.LiveView, only: [push_event: 3]

  require Logger

  alias Brando.Authorization.Boundary
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Fieldset
  alias BrandoAdmin.Components.Form.Input.OptionReads
  alias BrandoAdmin.Components.Form.LockedFields
  alias Ecto.Changeset

  @doc """
  Assigns the dialog's target for the input's `form:` option. `assigns` are
  the ones the input's `update/2` receives.
  """
  def assign_create(socket, assigns) do
    socket
    |> assign_target(Keyword.get(assigns.opts, :form))
    |> assign_new(:creating, fn -> false end)
    |> assign_new(:select_changeset, fn -> nil end)
    |> assign_new(:create_modal_id, fn -> "create-#{assigns.id}-modal" end)
    |> assign_new(:create_form_key, fn -> "#{assigns.field.id}_new" end)
  end

  defp assign_target(socket, {module, form_name}) do
    if socket.assigns[:entry_form] == {module, form_name} do
      socket
    else
      assign(socket,
        entry_form: {module, form_name},
        select_form: module.__form__(form_name),
        module: module,
        singular: module.__naming__().singular,
        singular_label: translated_singular(module)
      )
    end
  end

  defp assign_target(socket, _none),
    do: assign(socket, entry_form: nil, select_form: nil, module: nil, singular: nil, singular_label: nil)

  # The singular in the editor's language, looked up as the listing's toasts do.
  defp translated_singular(module) do
    naming = module.__naming__()
    msgid = Brando.Utils.humanize(naming.singular, :downcase)
    domain = String.downcase("#{naming.domain}_#{naming.singular}")
    Gettext.dgettext(module.__modules__(:gettext), domain, msgid)
  end

  @doc "Opens the dialog on an empty form."
  def open(socket) do
    superuser? = BrandoAdmin.Authorization.superuser?(socket.assigns.current_user)
    assign(socket, creating: true, select_changeset: changeset(socket, %{}, superuser?))
  end

  @doc "Closes the dialog and forgets its form."
  def close(socket), do: assign(socket, creating: false, select_changeset: nil)

  @doc "Casts the form's values as the editor types."
  def validate(%{assigns: %{creating: true}} = socket, params) do
    superuser? = BrandoAdmin.Authorization.superuser?(socket.assigns.current_user)

    changeset =
      socket
      |> changeset(entry_params(socket, params), superuser?)
      |> Map.put(:action, :validate)

    assign(socket, :select_changeset, changeset)
  end

  def validate(socket, _params), do: socket

  @doc """
  Creates the entry from the submitted form. `{:ok, entry, socket}` closes
  the dialog (`notify_created/2` tells the editor); `{:error, socket}` keeps it open, with the errors on its fields
  or, when the context refuses the editor or answers another error, a notice sent.
  """
  def save(%{assigns: %{creating: true}} = socket, params) do
    %{module: module, singular: singular, current_user: user} = socket.assigns
    changeset = changeset(socket, entry_params(socket, params), Boundary.superuser?(user))
    context = module.__modules__().context

    case apply(context, :"create_#{singular}", [changeset, user]) do
      {:ok, entry} ->
        OptionReads.forget()

        {:ok, entry,
         socket
         |> close()
         |> push_event("js-exec", %{to: "##{socket.assigns.create_modal_id}", attr: "data-modal-close"})}

      {:error, %Changeset{} = changeset} ->
        {:error, assign(socket, :select_changeset, changeset)}

      {:error, :forbidden} ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        {:error, socket}

      {:error, reason} ->
        Logger.error("Creating #{inspect(module)} from a select failed: #{inspect(reason)}")

        message =
          gettext("%{singular} could not be created. Nothing was saved.", singular: capitalized_singular(socket))

        send(self(), {:toast, message})
        {:error, socket}
    end
  end

  def save(socket, _params), do: {:error, socket}

  @doc """
  Tells the editor the entry was created: `:selected` when the field took
  it, `:not_listed` when the field's options do not hold it, so the field
  keeps its selection.
  """
  def notify_created(socket, :selected),
    do: send(self(), {:toast, gettext("%{singular} created", singular: capitalized_singular(socket))})

  def notify_created(socket, :not_listed) do
    message =
      gettext("%{singular} created. It is not among this field's options, so the field keeps its selection.",
        singular: capitalized_singular(socket)
      )

    send(self(), {:toast, message})
  end

  defp capitalized_singular(socket), do: String.capitalize(socket.assigns.singular_label)

  defp entry_params(socket, params), do: Map.get(params, socket.assigns.create_form_key) || %{}

  # As the regular form casts and saves a new entry: in the editor's content
  # language, with its default params; a field the form locks for the editor,
  # in a row too, keeps the value Brando gives it, and a locked slug left
  # empty is derived from its source; the form's rich text is checked.
  defp changeset(%{assigns: %{module: module, select_form: form, current_user: user}}, params, superuser?) do
    entry = Form.prepare_empty_entry(module, user)
    default_params = Brando.Utils.stringify_keys(form.default_params || %{})
    defaults = module.changeset(entry, default_params, user)

    locked =
      {LockedFields.server_values(defaults, module, form, superuser?, entry), LockedFields.defaults(module, form, false)}

    params =
      params
      |> LockedFields.lock_row_params(module, form, superuser?, entry)
      |> LockedFields.lock(module, form, superuser?, locked, entry)
      |> then(&Map.merge(default_params, &1))

    changeset = module.changeset(entry, params, user)

    changeset =
      case LockedFields.derive_slugs(params, changeset, module, form, superuser?) do
        ^params -> changeset
        params -> module.changeset(entry, params, user)
      end

    changeset
    |> Brando.RichText.validate_form(form)
    |> LockedFields.lock_rows(module, form, superuser?)
  end

  @doc """
  The dialog, rendered once in the input whose `form:` is set. `close` is
  the input's command for Cancel and the dialog's close button.
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :form, :any, required: true, doc: "the target Blueprint form"
  attr :changeset, :any, required: true
  attr :form_key, :string, required: true
  attr :current_user, :any, required: true
  attr :target, :any, required: true
  attr :close, :any, required: true

  def modal(assigns) do
    ~H"""
    <Content.modal title={@title} id={@id} narrow={true} close={@close}>
      <.form
        :let={entry_form}
        :if={@changeset}
        id={"#{@id}-form"}
        for={@changeset}
        as={@form_key}
        phx-change="validate_new_entry"
        phx-submit="save_new_entry"
        phx-target={@target}
      >
        <div
          :for={tab <- @form.tabs}
          :key={tab.name}
          class={["form-tab", "active", "portal-form"]}
          data-tab-name={tab.name}
        >
          <div class="row">
            <Fieldset.render
              :for={fieldset <- tab.fields}
              form={entry_form}
              relations={%{}}
              current_user={@current_user}
              form_cid={nil}
              form_id={nil}
              fieldset={fieldset}
            />
          </div>
        </div>
      </.form>
      <:footer>
        <div class="button-group">
          <button type="button" class="btn btn--sm" phx-click={@close}>
            {gettext("Cancel")}
          </button>
          <button type="submit" form={"#{@id}-form"} class="btn btn--sm btn--primary">
            {gettext("Save")}
          </button>
        </div>
      </:footer>
    </Content.modal>
    """
  end
end

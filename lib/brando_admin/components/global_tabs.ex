defmodule BrandoAdmin.Components.GlobalTabs do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias Brando.Content.VarGuard
  alias Brando.Sites
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.RenderVar
  alias BrandoAdmin.Components.ImagePicker

  # Choosing a set patches the address, which updates this component: only
  # the first update and a change of content language read the sets again,
  # so the other sets keep their unsaved values.
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if socket.assigns[:language] == socket.assigns.current_user.config.content_language do
      {:ok, assign(socket, :active_key, active_key(socket.assigns.global_sets, socket.assigns.active_set))}
    else
      {:ok, load_global_sets(socket)}
    end
  end

  def render(assigns) do
    ~H"""
    <div>
      <%= if @global_sets == [] do %>
        <.alert type={:info}>
          <:icon><.icon name="circle-alert" /></:icon>
          {gettext("The application currently has no globals configured")}
        </.alert>
      <% else %>
        <div class="global-tabs">
          <.live_component module={ImagePicker} id="image-picker" current_user={@current_user} />
          <nav class="pill-tabs global-set-tabs" aria-label={gettext("Global sets")}>
            <button
              :for={{global_set, index} <- @indexed_global_sets}
              :key={global_set.key}
              id={"set-#{global_set.key}-#{global_set.language}"}
              type="button"
              aria-pressed={to_string(@active_key == global_set.key)}
              aria-controls={"set-#{index}"}
              phx-click={JS.push("select_tab", value: %{key: global_set.key}, target: @myself)}
            >
              {global_set.label}
            </button>
          </nav>
          <div
            :for={{global_set, index} <- @indexed_global_sets}
            :if={global_set.key == @active_key}
            :key={global_set.key}
            id={"set-#{index}"}
            role="region"
            aria-label={global_set.label}
          >
            <.set_form
              global_set={global_set}
              changeset={@changesets[global_set.id]}
              index={index}
              target={@myself}
            />
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  # The set's form shows the values its last `validate` or failed save
  # held, so a reconnect's replayed `phx-change` puts the editor's typing
  # back; the stored set otherwise.
  def set_form(assigns) do
    assigns = assign(assigns, :changeset, assigns.changeset || Sites.GlobalSet.changeset(assigns.global_set, %{}))

    ~H"""
    <.form
      :let={f}
      for={@changeset}
      id={"global-set-form-#{@global_set.id}"}
      phx-target={@target}
      phx-change="validate"
      phx-submit="submit"
    >
      <Input.input type={:hidden} field={f[:id]} />
      <Input.input type={:hidden} field={f[:language]} />
      <Input.input type={:hidden} field={f[:label]} />
      <Input.input type={:hidden} field={f[:key]} />

      <.inputs_for :let={var} field={f[:vars]}>
        <.live_component
          module={RenderVar}
          id={"set-#{@global_set.id}-#{var.id}-#{@index}"}
          var={var}
          render={:all}
          publish
          compact={false}
        />
      </.inputs_for>

      <div :if={BrandoAdmin.Authorization.allowed?(:update_values, Sites.GlobalSet)} class="global-save-actions">
        <button class="btn btn--primary">{gettext("Save")}</button>
      </div>
    </.form>
    """
  end

  def handle_event("focus", _, socket), do: {:noreply, socket}
  def handle_event("blur", _, socket), do: {:noreply, socket}

  def handle_event("select_tab", %{"key" => key}, socket) do
    {:noreply,
     socket
     |> push_patch(to: socket.assigns.path <> "?" <> URI.encode_query(set: key))
     |> push_event("b:component:remount", %{})}
  end

  def handle_event(
        "validate",
        %{"global_set" => params},
        %{assigns: %{current_user: current_user, global_sets: global_sets}} = socket
      ) do
    # get entry from params id
    entry = Enum.find(global_sets, &(&1.id == String.to_integer(params["id"])))

    changeset =
      entry
      |> Sites.GlobalSet.changeset(VarGuard.global_values(entry, params), current_user)
      |> Map.put(:action, :validate)

    {:noreply, put_changeset(socket, changeset)}
  end

  def handle_event(
        "submit",
        %{"global_set" => params},
        %{assigns: %{current_user: current_user, global_sets: global_sets}} = socket
      ) do
    # get entry from params id
    entry = Enum.find(global_sets, &(&1.id == String.to_integer(params["id"])))

    case Sites.update_global_values(entry, params, current_user) do
      {:ok, _entry} ->
        send(self(), {:toast, gettext("Global set updated")})

        {:noreply, load_global_sets(socket)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, put_changeset(socket, changeset)}

      {:error, :forbidden} ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        {:noreply, socket}
    end
  end

  defp load_global_sets(socket) do
    language = socket.assigns.current_user.config.content_language

    {:ok, global_sets} =
      Sites.list_global_sets(%{filter: %{language: language}, order: "asc label"})

    indexed_global_sets = Enum.with_index(global_sets)

    socket
    |> assign(:language, language)
    |> assign(:global_sets, global_sets)
    |> assign(:indexed_global_sets, indexed_global_sets)
    |> assign(:changesets, %{})
    |> assign(:active_key, active_key(global_sets, socket.assigns.active_set))
  end

  # The set the address names, or the first when it names none in this
  # language
  defp active_key(global_sets, key) do
    case Enum.find(global_sets, &(&1.key == key)) || List.first(global_sets) do
      nil -> nil
      global_set -> global_set.key
    end
  end

  defp put_changeset(socket, changeset),
    do: assign(socket, :changesets, Map.put(socket.assigns.changesets, changeset.data.id, changeset))
end

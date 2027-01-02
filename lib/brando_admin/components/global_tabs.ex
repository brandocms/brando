defmodule BrandoAdmin.Components.GlobalTabs do
  @moduledoc false
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias Brando.Content.VarGuard
  alias Brando.Sites
  alias Brando.Sites.GlobalSet
  alias Brando.Sites.GlobalValues
  alias BrandoAdmin.Components.FilePicker
  alias BrandoAdmin.Components.Form.Input
  alias BrandoAdmin.Components.Form.Input.RenderVar
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.VideoPicker

  def update(%{refresh: id}, socket) do
    {:ok, refresh(socket, id)}
  end

  # A tab switch patches the address. Keep every set's draft.
  def update(assigns, socket) do
    socket =
      socket
      |> assign_new(:impact_scope, &Brando.Impact.Resources.scope/0)
      |> assign(:impact_review, nil)
      |> assign(assigns)

    language = socket.assigns.current_user.config.content_language

    if socket.assigns[:language] == language do
      {:ok, put_drafts(socket, socket.assigns.drafts)}
    else
      {:ok, sets} = Sites.list_global_sets(%{filter: %{language: language}, order: "asc label"})
      {:ok, socket |> assign(:language, language) |> put_drafts(Enum.map(sets, &GlobalValues.new/1))}
    end
  end

  def render(assigns) do
    ~H"""
    <div>
      <%= if @drafts == [] do %>
        <.alert type={:info}>
          <:icon><.icon name="circle-alert" /></:icon>
          {gettext("The application currently has no globals configured")}
        </.alert>
      <% else %>
        <div class="global-tabs">
          <.live_component module={FilePicker} id="file-picker" current_user={@current_user} />
          <.live_component module={ImagePicker} id="image-picker" current_user={@current_user} />
          <.live_component module={VideoPicker} id="video-picker" current_user={@current_user} />
          <.live_component
            :if={@impact_review}
            module={BrandoAdmin.Components.EntryReview}
            id="global-impact"
            request={@impact_review}
            form_id={nil}
            user={@current_user}
            form_cid={@myself}
            origin={@impact_review.origin}
          />
          <nav class="pill-tabs global-set-tabs" aria-label={gettext("Global sets")}>
            <button
              :for={%{set: set} <- @drafts}
              :key={set.id}
              id={"set-#{set.key}-#{set.language}"}
              type="button"
              aria-pressed={to_string(@active_id == set.id)}
              aria-controls={"set-#{set.id}"}
              phx-click={JS.push("select_tab", value: %{key: set.key}, target: @myself)}
            >
              {set.label}
            </button>
          </nav>
          <div
            :for={draft <- @drafts}
            :if={draft.set.id == @active_id}
            :key={draft.set.id}
            id={"set-#{draft.set.id}"}
            role="region"
            aria-label={draft.set.label}
          >
            <.set_form draft={draft} current_user={@current_user} target={@myself} />
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  def set_form(%{draft: draft} = assigns) do
    token = Phoenix.Token.sign(Brando.endpoint(), salt(draft, assigns.current_user), draft.base, max_age: :infinity)

    assigns =
      assign(assigns,
        changeset: changeset(draft, assigns.current_user),
        token: token,
        editable: BrandoAdmin.Authorization.allowed?(:update_values, GlobalSet)
      )

    ~H"""
    <.form
      :let={f}
      for={@changeset}
      id={"global-set-form-#{@draft.set.id}"}
      phx-target={@target}
      phx-change="validate"
      phx-submit="submit"
    >
      <Input.input type={:hidden} field={f[:id]} />
      <Input.input type={:hidden} field={f[:language]} />
      <Input.input type={:hidden} field={f[:label]} />
      <Input.input type={:hidden} field={f[:key]} />
      <input type="hidden" name="global_set[base]" value={@token} />

      <.inputs_for :let={var} field={f[:vars]} skip_hidden skip_persistent_id>
        <.live_component
          module={RenderVar}
          id={"set-#{@draft.set.id}-var-#{var.data.id}"}
          var={value_form(f, var)}
          render={:all}
          publish
          compact={false}
        />
        <.conflict
          :if={@editable && @draft.conflicts[var.data.id]}
          conflict={@draft.conflicts[var.data.id]}
          var={var.data}
          target={@target}
        />
      </.inputs_for>

      <div :if={@editable} class="global-save-actions">
        <button type="button" class="btn" phx-click="review_globals" phx-target={@target} disabled={@draft.conflicts != %{}}>
          {gettext("Review changes")}
        </button>
        <button class="btn btn--primary" disabled={@draft.conflicts != %{}}>{gettext("Save")}</button>
      </div>
    </.form>
    """
  end

  # Moving the focused variable can flush its debounce in the middle of
  # a patch. Keep names and DOM ids with the variable, even while it moves.
  # RenderVar already includes the row's hidden id under that same name.
  defp value_form(form, var) do
    id = var.data.id
    %{var | id: "#{form.id}_vars_#{id}", name: "#{form.name}[vars][#{id}]"}
  end

  defp changeset(%{error: %Ecto.Changeset{} = error}, _user), do: error
  defp changeset(%{edits: edits, set: set}, _user) when map_size(edits) == 0, do: GlobalSet.changeset(set, %{})

  defp changeset(draft, user) do
    values = VarGuard.global_values(draft.set, GlobalValues.params(draft))
    %{GlobalSet.changeset(draft.set, values, user) | action: :validate}
  end

  defp conflict(assigns) do
    ~H"""
    <div class="global-conflict" role="group" aria-labelledby={"conflict-#{@var.id}"}>
      <strong id={"conflict-#{@var.id}"} role="alert">
        {gettext("Another editor changed %{field}. Choose a value before saving.",
          field: Brando.Type.I18nString.localized(@var.label)
        )}
      </strong>
      <div :for={
        {side, value, label} <- [
          {"mine", @conflict.local, gettext("Keep mine")},
          {"saved", @conflict.saved, gettext("Use saved value")}
        ]
      }>
        <span>{display(value)}</span>
        <button
          type="button"
          class="btn"
          phx-click="choose_value"
          phx-target={@target}
          phx-value-id={@var.id}
          phx-value-version={@conflict.version}
          phx-value-choice={side}
        >
          {label}
        </button>
      </div>
    </div>
    """
  end

  defp display(%{"link_type" => type} = link) do
    target = if type == "identifier", do: reference(link["identifier_id"]), else: display(%{"value" => link["value"]})
    window = if link["link_target_blank"] == "true", do: gettext("New window"), else: gettext("Same window")
    Enum.join(Enum.reject([link["link_text"], target, window], &(&1 == "")), " · ")
  end

  defp display(%{"value_boolean" => value}), do: if(value == "true", do: gettext("Yes"), else: gettext("No"))
  defp display(%{"value" => ""}), do: gettext("Empty")
  defp display(%{"value" => value}), do: value
  defp display(value), do: value |> Map.delete("id") |> Map.values() |> hd() |> reference()
  defp reference(""), do: gettext("Empty")
  defp reference(id), do: "##{id}"

  def handle_event("close_entry_review", _, socket), do: {:noreply, assign(socket, :impact_review, nil)}

  def handle_event("review_globals", _, socket) do
    user = socket.assigns.current_user

    with %{conflicts: conflicts} = draft when map_size(conflicts) == 0 <- active(socket),
         :ok <- Brando.Authorization.Boundary.authorize(user, :update_values, draft.set) do
      request = %{
        id: System.unique_integer([:positive]),
        entry: draft |> changeset(user) |> Brando.Impact.Dynamic.working(%{}),
        blueprint: GlobalSet.__form__(:default),
        scope: socket.assigns.impact_scope,
        origin: socket.host_uri,
        target: nil,
        revision: nil,
        revisioned?: false,
        values_only: true
      }

      {:noreply, assign(socket, :impact_review, request)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("focus", _, socket), do: {:noreply, socket}
  def handle_event("blur", _, socket), do: {:noreply, socket}

  def handle_event("select_tab", %{"key" => key}, socket) do
    {:noreply,
     socket
     |> push_patch(to: socket.assigns.path <> "?" <> URI.encode_query(set: key))
     |> push_event("b:component:remount", %{})}
  end

  def handle_event("choose_value", %{"id" => id, "version" => version, "choice" => choice}, socket)
      when choice in ["mine", "saved"] do
    case Integer.parse(id) do
      {id, ""} ->
        socket = refresh(socket, socket.assigns.active_id, &GlobalValues.choose(&1, id, version, choice))
        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event(event, %{"global_set" => params}, socket) when event in ["validate", "submit"] do
    user = socket.assigns.current_user

    with %{set: set} = draft <- active(socket),
         true <- to_string(set.id) == params["id"],
         token when is_binary(token) <- params["base"],
         {:ok, base} <- Phoenix.Token.verify(Brando.endpoint(), salt(draft, user), token) do
      draft = GlobalValues.change(draft, params, base)
      {:noreply, apply_event(socket, event, draft)}
    else
      _ -> {:noreply, socket}
    end
  end

  # The browser replays the whole old form on a new mount. Carry the
  # starting fingerprints with it, bound to this editor, set and tenant.
  defp salt(draft, user), do: Brando.Tenant.Topic.scoped("global-values:#{user.id}:#{draft.set.id}")

  defp apply_event(socket, "validate", draft), do: refresh(put_draft(socket, draft), draft.set.id)

  defp apply_event(socket, "submit", draft) do
    case Sites.update_global_values(draft.set, draft, socket.assigns.current_user) do
      {:ok, set} ->
        send(self(), {:toast, gettext("Global set updated")})
        put_draft(socket, GlobalValues.new(set))

      {:error, {:conflict, fresh}} ->
        put_draft(socket, fresh)

      {:error, :not_found} ->
        remove_set(socket, draft.set.id)

      {:error, %Ecto.Changeset{} = changeset} ->
        fresh = GlobalValues.refresh(draft, changeset.data)
        put_draft(socket, %{fresh | error: changeset})

      {:error, :forbidden} ->
        send(self(), {:toast, gettext("You do not have permission for this action.")})
        socket
    end
  end

  defp refresh(socket, id, after_refresh \\ &Function.identity/1) do
    with %{set: set} = draft <- Enum.find(socket.assigns.drafts, &(&1.set.id == id)),
         {:ok, fresh} when fresh.language == set.language <- Sites.get_global_set(%{matches: %{id: id}}) do
      put_draft(socket, after_refresh.(GlobalValues.refresh(draft, fresh)))
    else
      nil -> socket
      _ -> remove_set(socket, id)
    end
  end

  defp remove_set(socket, id) do
    send(self(), {:toast, gettext("This global set is no longer available.")})
    put_drafts(socket, Enum.reject(socket.assigns.drafts, &(&1.set.id == id)))
  end

  defp active(socket), do: Enum.find(socket.assigns.drafts, &(&1.set.id == socket.assigns.active_id))

  defp put_draft(socket, draft) do
    put_drafts(socket, Enum.map(socket.assigns.drafts, &if(&1.set.id == draft.set.id, do: draft, else: &1)))
  end

  defp put_drafts(socket, drafts) do
    active = Enum.find(drafts, &(&1.set.key == socket.assigns.active_set)) || List.first(drafts)
    assign(socket, drafts: drafts, active_id: active && active.set.id)
  end
end

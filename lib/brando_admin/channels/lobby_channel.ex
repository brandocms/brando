defmodule BrandoAdmin.LobbyChannel do
  @moduledoc "Workspace-aware activity tracking and administration notifications."
  use Phoenix.Channel
  alias Brando.Authorization.{Engine, Realtime, Scope}

  # Phoenix broadcasts tracker diffs on the channel topic. Clients do not use
  # these; only the authorized Chrome LiveView renders presence information.
  intercept(["presence_diff", "toast"])

  def join("lobby", %{"url" => url} = params, socket) when is_binary(url) do
    Realtime.allow_sandbox(socket)

    with true <- BrandoAdmin.AdminSocket.session_valid?(socket),
         {:ok, scope} <- resolve_scope(params["scope_token"], socket.assigns.user_id) do
      Realtime.subscribe()
      send(self(), :after_join)
      # What others have changed is told in the words of the one who reads it (`Toast.words/1`)
      {language, told?} = Realtime.reader(socket.assigns.user_id)
      Gettext.put_locale(to_string(language))
      {:ok, %{}, assign(socket, url: URI.parse(url).path, scope: scope, told?: told?)}
    else
      _ -> {:error, %{reason: "forbidden"}}
    end
  end

  def join(_, _, _), do: {:error, %{reason: "forbidden"}}

  def handle_in("user:state", %{"active" => active}, socket) when is_boolean(active) do
    update_presence(socket, &%{&1 | online_at: timestamp(), active: active})
  end

  def handle_in("user:state", %{"url" => url}, socket) when is_binary(url) do
    update_presence(socket, &%{&1 | online_at: timestamp(), url: URI.parse(url).path})
  end

  def handle_in(_, _, socket), do: {:reply, {:error, %{reason: "invalid_state"}}, socket}

  def handle_info(:after_join, socket) do
    if Realtime.authorize_scope(socket.assigns.scope) == :ok do
      {:ok, _} =
        Brando.presence().track(socket, socket.assigns.user_id, %{
          online_at: timestamp(),
          active: true,
          url: socket.assigns.url,
          scope: socket.assigns.scope
        })

      {:noreply, socket}
    else
      {:stop, :normal, socket}
    end
  end

  def handle_info({:authorization_changed, _}, socket) do
    if Realtime.authorize_scope(socket.assigns.scope) == :ok,
      do: {:noreply, socket},
      else: {:stop, :normal, socket}
  end

  def handle_out("presence_diff", _payload, socket), do: {:noreply, socket}

  def handle_out("toast", _payload, %{assigns: %{told?: false}} = socket), do: {:noreply, socket}

  # The one who made the change has seen it done
  def handle_out("toast", %{authorization: %{actor_id: id}}, %{assigns: %{user_id: id}} = socket), do: {:noreply, socket}

  def handle_out("toast", payload, socket) do
    if Realtime.notification_allowed?(socket.assigns.scope, payload),
      do:
        push(socket, "toast", payload |> Map.delete(:authorization) |> Map.update!(:payload, &BrandoAdmin.Toast.words/1))

    {:noreply, socket}
  end

  defp update_presence(socket, fun) do
    if Realtime.authorize_scope(socket.assigns.scope) == :ok do
      Brando.presence().update(socket, socket.assigns.user_id, fun)
      {:reply, :ok, socket}
    else
      {:stop, :normal, socket}
    end
  end

  defp resolve_scope(nil, id) do
    if not Engine.enabled?() and Brando.Tenant.mode() == :none and Realtime.authorize_account(id) == :ok,
      do: {:ok, Scope.standalone(%{id: id})},
      else: {:error, :forbidden}
  end

  defp resolve_scope(token, id), do: Realtime.verify_scope(token, id)
  defp timestamp, do: to_string(System.system_time(:second))
end

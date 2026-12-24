defmodule BrandoAdmin.Components.Form.SharedText do
  @moduledoc """
  The LiveView end of an edit session's field bindings. A form and its block
  components share a process. Keep the membership there, scoped by form id,
  so nested blocks need no new assigns or tracked render dependencies.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_event: 3]

  alias Brando.Authorization.Boundary
  alias Brando.Blueprint.Forms.Input
  alias Brando.EditSession
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Ecto.Changeset

  def join(%{assigns: %{entry: %{id: id} = entry, layout: :entry, blocks_detached?: false}} = socket)
      when not is_nil(id) do
    if connected?(socket) and Brando.config(:collaborative_text) == true do
      user = socket.assigns.current_user
      ref = EditSession.ref_for(entry)
      writable = Tabs.editing?() and Boundary.may_update?(user, entry)
      {:ok, pid, epoch, values} = EditSession.join_text(ref, user_id: user.id, read_only: not writable)
      id = socket.assigns.id
      monitor = monitor(id, pid)
      member = %{pid: pid, monitor: monitor, user: user, entry: entry, ref: ref, form: socket.assigns.form_blueprint}
      Process.put({__MODULE__, id}, member)
      socket = assign(socket, :text_session, if(writable, do: epoch, else: false))
      {socket, changes(member, values)}
    else
      {socket, []}
    end
  end

  def join(socket), do: {socket, []}

  defp monitor(id, pid) do
    case Process.get({__MODULE__, id}) do
      %{pid: ^pid, monitor: ref} ->
        ref

      _ ->
        ref = Process.monitor(pid)
        Process.put({__MODULE__, :monitor, ref}, id)
        ref
    end
  end

  def detach(socket) do
    if member = Process.delete({__MODULE__, socket.assigns.id}) do
      Process.demonitor(member.monitor, [:flush])
      Process.delete({__MODULE__, :monitor, member.monitor})
      EditSession.leave(member.pid, :shared_text)
    end

    assign(socket, :text_session, nil)
  end

  defp membership(%{assigns: %{block_field: _, form_id: id}}), do: Process.get({__MODULE__, id})
  defp membership(%{assigns: %{id: id}}), do: Process.get({__MODULE__, id})
  defp membership(_socket), do: nil

  def event(socket, %{"path" => path} = params) when is_list(path) do
    with %{pid: pid, user: user, entry: entry} = member <- membership(socket),
         true <- Tabs.editing?(),
         true <- Boundary.may_update?(user, entry),
         :ok <- Boundary.authorize(user, :read, entry),
         {:ok, key, kind, value, target} <- resolve(socket, member, path) do
      request(pid, key, kind, value, target, Map.put(params, :user, Map.take(user, [:id, :name])))
    else
      _ -> %{error: true}
    end
  end

  def event(_, _), do: %{error: true}

  defp request(pid, key, kind, value, _, %{"bind" => true, user: user}) do
    case EditSession.text(pid, {:bind, key, kind, value}) do
      {:ok, reply} -> Map.merge(reply, %{kind: kind, user: user})
      :error when kind == :rich -> %{unsupported: true}
      _ -> %{error: true}
    end
  end

  defp request(pid, key, _, _, target, %{"name" => name, "update" => update}) do
    case EditSession.text(pid, {:update, key, name, update, target}) do
      :ok -> %{ok: true}
      _ -> %{error: true}
    end
  end

  defp request(pid, key, :rich, _, _, %{"name" => name, "cursor" => cursor, user: user}) do
    if valid_cursor?(cursor) do
      EditSession.text(pid, {:cursor, key, name, user, cursor})
    end

    %{}
  end

  defp request(_, _, _, _, _, _), do: %{error: true}

  defp valid_cursor?(nil), do: true

  defp valid_cursor?(%{"anchor" => a, "head" => b} = cursor) when map_size(cursor) == 2,
    do: position?(a) and position?(b)

  defp valid_cursor?(_), do: false

  defp position?(%{} = pos) do
    Enum.all?(pos, fn
      {"assoc", n} ->
        is_integer(n)

      {"tname", value} ->
        is_nil(value) or (is_binary(value) and byte_size(value) <= 64)

      {key, nil} when key in ["type", "item"] ->
        true

      {key, %{"client" => id, "clock" => clock} = ref} when key in ["type", "item"] ->
        map_size(ref) == 2 and is_integer(id) and is_integer(clock)

      _ ->
        false
    end)
  end

  defp position?(_), do: false

  defp resolve(%{assigns: %{block_field: field, uid: uid, form: form}}, _, [root | path])
       when root == form.name do
    with {:ok, stable, kind, value, target} <- Ops.text_field(form.source, path) do
      {:ok, {:block, field, uid, stable}, kind, value, target}
    end
  end

  defp resolve(%{assigns: %{singular: root, form: form}}, member, [root, field]) do
    with %{name: key, type: type} <- inputs(member)[field] do
      {:ok, {:entry, key}, kind(type), Changeset.get_field(form.source, key), nil}
    end
  end

  defp resolve(_, _, _), do: :error

  defp kind(:rich_text), do: :rich
  defp kind(_), do: :plain

  defp inputs(%{entry: %schema{}, form: form, user: user}) do
    locked = LockedFields.keys(schema, form, Boundary.superuser?(user))

    for tab <- form.tabs,
        group <- tab.fields,
        %Input{name: key, type: type} = input <- group.fields,
        type in [:text, :textarea, :slug, :email, :url, :rich_text],
        schema.__schema__(:type, key) == :string,
        key not in locked,
        !input.opts[:hidden],
        into: %{},
        do: {Atom.to_string(key), input}
  end

  defp changes(_member, values) when values == %{}, do: []

  defp changes(member, values) do
    inputs = inputs(member)

    for {field, value} <- values, Map.has_key?(inputs, to_string(field)), do: %{field: field, value: value, assoc?: false}
  end

  # The browser may have submitted the form before the merged value reached
  # its DOM (or while the other editor's validate is still debounced).
  def overlay(params, socket) when is_map(params) do
    with %{pid: pid} = member <- membership(socket),
         %{} = values <- EditSession.text(pid, :values) do
      Enum.reduce(changes(member, values), params, &Map.put(&2, to_string(&1.field), &1.value))
    else
      _ -> params
    end
  end

  def overlay(params, _), do: params

  def receive_message(socket, pid, message) do
    with %{pid: ^pid} = member <- membership(socket),
         :ok <- Boundary.authorize(member.user, :read, member.entry) do
      deliver(socket, member, message)
    else
      _ -> {socket, []}
    end
  end

  defp deliver(socket, member, {:cursor, key, payload, origin}) do
    visible =
      case key do
        {:entry, field} -> Map.has_key?(inputs(member), to_string(field))
        {:block, field, _, _} -> Enum.any?(member.form.blocks, &(&1.name == field))
      end

    if origin != self() and visible, do: {push_event(socket, "b:text:cursor", payload), []}, else: {socket, []}
  end

  defp deliver(socket, _, {:reset, names}), do: {push_event(socket, "b:text:reset", %{names: names}), []}

  defp deliver(socket, member, {:change, {:entry, field}, payload, origin}) do
    case changes(member, %{field => payload.value}) do
      [] -> {socket, []}
      changes -> {send_update(socket, payload, origin), changes}
    end
  end

  defp deliver(socket, member, {:change, {:block, field, _, _}, payload, origin}) do
    if Enum.any?(member.form.blocks, &(&1.name == field)),
      do: {send_update(socket, payload, origin), []},
      else: {socket, []}
  end

  defp send_update(socket, _payload, origin) when origin == self(), do: socket
  defp send_update(socket, payload, _), do: push_event(socket, "b:text", Map.delete(payload, :value))

  def reset_fields(socket, fields) do
    if member = membership(socket) do
      EditSession.text(
        member.pid,
        {:reset,
         fn
           {:entry, key}, _ -> key in fields
           _, _ -> false
         end}
      )
    end

    socket
  end
end

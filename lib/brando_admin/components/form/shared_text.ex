defmodule BrandoAdmin.Components.Form.SharedText do
  @moduledoc """
  The LiveView end of an edit session's field bindings. A form and its block
  components share a process. Keep the membership there, scoped by form id,
  so nested blocks need no new assigns or tracked render dependencies.
  """

  use Gettext, backend: Brando.Gettext
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_event: 3]

  alias Brando.Authorization.Boundary
  alias Brando.Blueprint.Forms.Input
  alias Brando.EditSession
  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.SharedText.Rows
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Ecto.Changeset

  def join(%{assigns: %{entry: %{id: id} = entry, layout: :entry, blocks_detached?: false}} = socket)
      when not is_nil(id) do
    if connected?(socket) and Brando.config(:collaborative_text) == true and
         Boundary.authorize(socket.assigns.current_user, :read, entry) == :ok do
      user = socket.assigns.current_user
      ref = EditSession.ref_for(entry)
      writable = Tabs.editing?() and Boundary.may_update?(user, entry)
      {:ok, pid, epoch, values} = EditSession.join_text(ref, user_id: user.id, read_only: not writable)
      id = socket.assigns.id
      if match?(%{pid: previous} when previous != pid, membership(socket)), do: detach(socket)
      monitor = monitor(id, pid)
      member = %{pid: pid, monitor: monitor, user: user, entry: entry, ref: ref, form: socket.assigns.form_blueprint}
      Process.put({__MODULE__, id}, member)
      socket = assign(socket, :text_session, if(writable, do: epoch, else: false))
      {socket, changes(socket, member, values)}
    else
      if membership(socket), do: {detach(socket), []}, else: {socket, []}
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

  def joined?(socket, pid), do: match?(%{pid: ^pid}, membership(socket))

  defp membership(%{assigns: %{block_field: _, form_id: id}}), do: Process.get({__MODULE__, id})
  defp membership(%{assigns: %{id: id}}), do: Process.get({__MODULE__, id})
  defp membership(_socket), do: nil

  def event(socket, %{"path" => path} = params) when is_list(path) do
    with %{pid: pid, user: user, entry: entry} = member <- membership(socket),
         true <- length(path) <= 12 and Enum.all?(path, &is_binary/1),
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
      {:ok, reply} ->
        Map.merge(reply, %{kind: kind, user: user})

      :error when kind == :rich ->
        %{unsupported: gettext("This text contains formatting that shared editing cannot preserve. It is read-only.")}

      _ ->
        %{error: true}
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

  defp resolve(%{assigns: %{block_field: field, uid: uid, form: form}}, member, [root | path])
       when root == form.name do
    with true <- Enum.any?(member.form.blocks, &(&1.name == field)),
         {:ok, stable, kind, value, target} <- Ops.text_field(form.source, path) do
      {:ok, {:block, field, uid, stable}, kind, value, target}
    end
  end

  defp resolve(%{assigns: %{singular: root, form: form}}, member, [root | path]) do
    case inputs(member)[path] do
      {field, language} when is_binary(language) ->
        {:ok, {:entry, {field, language}}, :plain, translations(form.source, field)[language], nil}

      {field, type} ->
        {:ok, {:entry, field}, kind(type), Changeset.get_field(form.source, field), nil}

      nil ->
        Rows.resolve(form.source, member, path)
    end
  end

  defp resolve(_, _, _), do: :error

  defp kind(:rich_text), do: :rich
  defp kind(_), do: :plain

  defp inputs(%{entry: %schema{}, form: form, user: user}) do
    locked = LockedFields.keys(schema, form, Boundary.superuser?(user))

    for tab <- form.tabs,
        group <- tab.fields,
        %Input{name: key} = input <- group.fields,
        key not in locked,
        !input.opts[:hidden],
        pair <- leaves(input, schema.__schema__(:type, key)),
        into: %{},
        do: pair
  end

  defp leaves(%{name: key, type: type}, :string) when type in [:text, :textarea, :slug, :email, :url, :phone, :rich_text],
    do: [{[to_string(key)], {key, type}}]

  defp leaves(%{name: key, type: type, opts: opts}, I18nString) when type in [:i18n_text, :i18n_textarea] do
    for {language, _} <- BrandoAdmin.Components.Form.Input.i18n_languages(opts[:languages] || :admin),
        do: {[to_string(key), language], {key, language}}
  end

  defp leaves(_, _), do: []

  defp translations(source, field) do
    case I18nString.cast(Changeset.get_field(source, field)) do
      {:ok, map} -> map
      :error -> %{}
    end
  end

  defp path({field, language}), do: [to_string(field), language]
  defp path(field), do: [to_string(field)]

  defp changes(_socket, _member, values) when values == %{}, do: []

  defp changes(socket, member, values) do
    {rows, fields} = permitted(socket, member, values)
    source = socket.assigns.form.source

    values =
      Enum.reduce(fields, %{}, fn
        {{field, language}, value}, acc ->
          map = Map.get_lazy(acc, field, fn -> translations(source, field) end)
          Map.put(acc, field, Map.put(map, language, value))

        {field, value}, acc ->
          Map.put(acc, field, value)
      end)

    scalar = for {field, value} <- values, do: %{field: field, value: value, assoc?: false}
    scalar ++ Rows.changes(source, rows)
  end

  defp permitted(socket, member, values) do
    inputs = inputs(member)
    {rows, fields} = Enum.split_with(values, fn {key, _} -> match?({_, _, _}, key) end)

    {Enum.filter(rows, fn {key, _} -> Rows.permitted(socket.assigns.form.source, member, key) end),
     Enum.filter(fields, fn {key, _} -> Map.has_key?(inputs, path(key)) end)}
  end

  # The browser may have submitted the form before the merged value reached
  # its DOM (or while the other editor's validate is still debounced).
  def overlay(params, socket) when is_map(params) do
    with %{pid: pid} = member <- membership(socket),
         %{} = values <- EditSession.text(pid, :values) do
      {rows, fields} = permitted(socket, member, values)

      params = Enum.reduce(fields, params, &overlay_field(&1, &2, socket.assigns.form.source))
      Enum.reduce(rows, params, &Rows.overlay/2)
    else
      _ -> params
    end
  end

  def overlay(params, _), do: params

  defp overlay_field({{field, language}, value}, params, source) do
    key = to_string(field)
    map = if is_map(params[key]), do: params[key], else: translations(source, field)
    Map.put(params, key, Map.put(map, language, value))
  end

  defp overlay_field({field, value}, params, _), do: Map.put(params, to_string(field), value)

  def overlay_block(params, socket) do
    with %{pid: pid} <- membership(socket),
         [_ | _] = edits <- EditSession.text(pid, {:block_values, socket.assigns.block_field, socket.assigns.uid}) do
      Ops.overlay_text(params, edits)
    else
      _ -> params
    end
  end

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
        {:entry, {_, _, _} = key} -> Rows.permitted(socket.assigns.form.source, member, key)
        {:entry, field} -> Map.has_key?(inputs(member), path(field))
        {:block, field, _, _} -> Enum.any?(member.form.blocks, &(&1.name == field))
      end

    if origin != self() and visible, do: {push_event(socket, "b:text:cursor", payload), []}, else: {socket, []}
  end

  defp deliver(socket, _, {:reset, names}), do: {push_event(socket, "b:text:reset", %{names: names}), []}

  defp deliver(socket, member, {:change, {:entry, field}, payload, origin}) do
    case changes(socket, member, %{field => payload.value}) do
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
           {:entry, {key, _, _}}, _ -> key in fields
           {:entry, {key, _}}, _ -> key in fields
           {:entry, key}, _ -> key in fields
           _, _ -> false
         end}
      )
    end

    socket
  end
end

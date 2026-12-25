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
  alias Brando.Blueprint.Forms
  alias Brando.Blueprint.Forms.Input
  alias Brando.EditSession
  alias Brando.EditSession.Text
  alias Brando.Type.I18nString
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.SharedText.Rows
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Ecto.Changeset

  def join(%{assigns: %{entry: %{id: id} = entry, layout: :entry, blocks_detached?: false}} = socket)
      when not is_nil(id) do
    user = socket.assigns.current_user
    ref = EditSession.ref_for(entry)

    with true <- connected?(socket) and Brando.config(:collaborative_text) == true,
         {:ok, record} <- readable(%{entry: entry, user: user, ref: ref}),
         access = Tabs.current(),
         writable = access.mode == :editing and Boundary.may_update?(user, record),
         rows = Rows.keys(socket.assigns.form.source),
         # Without sessionStorage a reconnect has no stable tab ID. Keep
         # a waiting tab's receipts separate from the editing tab's.
         opts = [user_id: user.id, tab: access[:browser_tab] || access.mode, read_only: not writable, rows: rows],
         {:ok, pid, epoch, values} <- EditSession.join_text(ref, opts) do
      id = socket.assigns.id
      if match?(%{pid: previous} when previous != pid, membership(socket)), do: detach(socket)
      monitor = monitor(id, pid)

      member = %{
        pid: pid,
        monitor: monitor,
        user: user,
        entry: entry,
        ref: ref,
        form: socket.assigns.form_blueprint,
        mixed: mixed_fields(entry.__struct__, socket.assigns.form_blueprint),
        rows: rows
      }

      Process.put({__MODULE__, id}, member)
      socket = assign(socket, :text_session, if(writable, do: epoch, else: false))
      {read_only_inputs(socket, member), changes(socket, member, values)}
    else
      _ -> if membership(socket), do: {detach(socket), []}, else: {socket, []}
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

    socket |> assign(:text_session, nil) |> assign(:read_only_text, %{})
  end

  def joined?(socket, pid), do: match?(%{pid: ^pid}, membership(socket))

  defp membership(%{assigns: %{block_field: _, form_id: id}}), do: Process.get({__MODULE__, id})
  defp membership(%{assigns: %{id: id}}), do: Process.get({__MODULE__, id})
  defp membership(_socket), do: nil

  # Policies inspect persisted columns (e.g. the current owner). Query the
  # scoped record, without form preloads, only in groups mode. Legacy mode
  # checks the stored role and does not have per-record policies.
  defp readable(%{entry: %schema{id: id} = entry, user: user, ref: ref}) do
    record =
      if Brando.Authorization.enabled?() do
        scope = Boundary.actor_scope(user)
        scope |> Brando.Authorization.scope(:read, schema) |> Brando.Repo.get(id)
      else
        entry
      end

    with %{__struct__: ^schema} <- record,
         ^ref <- EditSession.ref_for(record),
         :ok <- Boundary.authorize(user, :read, record) do
      {:ok, record}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp writable?(member) do
    with true <- Tabs.editing?(), {:ok, record} <- readable(member) do
      Boundary.may_update?(member.user, record)
    else
      _ -> false
    end
  end

  def may_save?(socket) do
    case membership(socket) do
      nil -> true
      member -> writable?(member)
    end
  end

  # Add candidate IDs to the writer's collected revisions. Another save
  # must see an ID before it can promote the row. A normal return releases
  # the collection even on validation failure. If a callback raises, let
  # the session's monitor handle the uncertain commit.
  def with_row_ids(socket, changeset, save, store) do
    with %{pid: pid} <- membership(socket),
         nil <- get_in(save, [:text_snapshot, :unavailable?]),
         {prepared, keys} <- if(changeset.valid?, do: Rows.assign_ids(changeset), else: {changeset, %{}}),
         true <- keys != %{} or get_in(save, [:text_snapshot, :versions]) not in [nil, %{}] do
      save =
        if keys == %{} do
          save
        else
          record_written(pid, keys, save)
          Map.put(save, :written_rows, keys)
        end

      result = store.(prepared, save)
      EditSession.text(pid, :release_rows)
      result
    else
      _ -> store.(changeset, save)
    end
  end

  # Only new rows can move, but an outside write can observe any
  # collected field before the writer announces the save.
  def record_written(pid, keys, save, entry \\ nil) do
    collected = get_in(save, [:text_snapshot, :versions]) || %{}

    versions =
      for {{field, key, leaf}, version} <- collected,
          id = get_in(keys, [field, key]),
          reduce: %{} do
        rows -> Map.update(rows, {field, id}, %{leaf => version}, &Map.put(&1, leaf, version))
      end

    if entry do
      # An unchanged column in the returned struct can still be the
      # form's old base. Only a written field can explain a later value.
      changed = Map.filter(collected, fn {key, _} -> Map.has_key?(save.changeset.changes, parent(key)) end)
      returned = Text.written(entry, changed, keys)
      EditSession.text(pid, {:committed, keys, versions, returned})
    else
      EditSession.text(pid, {:written, keys, versions})
    end
  end

  def active?(socket), do: not is_nil(membership(socket))

  def event(socket, %{"path" => path} = params) when is_list(path) do
    with %{pid: pid, user: user} = member <- membership(socket),
         true <- length(path) <= 12 and Enum.all?(path, &is_binary/1),
         true <- writable?(member),
         {:ok, key, kind, value, target} <- resolve(socket, member, path) do
      request(pid, key, kind, value, target, Map.put(params, :user, Map.take(user, [:id, :name])))
    else
      _ -> %{error: true}
    end
  end

  def event(_, _), do: %{error: true}

  # Tell the session only when the set of visible row identities changes.
  # It must know about a new row even before the first field is opened.
  def keep_row_bindings(%{assigns: %{text_session: epoch}} = socket, source, received) when not is_nil(epoch) do
    with %{pid: pid, rows: previous} = member <- membership(socket),
         rows = Rows.keys(source),
         true <- rows != previous do
      removed = received_removals(member, rows, received)
      EditSession.text(pid, {:rows, rows, removed})
      Process.put({__MODULE__, socket.assigns.id}, %{member | rows: rows})
    end
  end

  def keep_row_bindings(_, _, _), do: :ok

  # Only a list this form actually received can tell it that a peer
  # discarded a temporary row. A save omitting an unseen addition can't.
  defp received_removals(member, rows, fields) do
    for {field, "new-" <> _ = key} = row <- member.rows,
        field in fields,
        not MapSet.member?(rows, row),
        reduce: %{} do
      acc -> Map.update(acc, field, MapSet.new([key]), &MapSet.put(&1, key))
    end
  end

  def submitted_rows(socket, params, recovery?) when is_map(params) do
    case membership(socket) do
      nil -> params
      member -> Rows.fresh_keys(params, socket.assigns.form.source, submitted_keys(socket, member, recovery?))
    end
  end

  def submitted_rows(_, params, _), do: params

  defp submitted_keys(_, member, false), do: member.rows

  defp submitted_keys(socket, member, true) do
    removed = removals(socket)
    MapSet.reject(recoverable(member), fn {field, key} -> key in (removed[field] || []) end)
  end

  defp recoverable(member) do
    case EditSession.text(member.pid, :recoverable_rows) do
      %MapSet{} = rows -> rows
      _ -> member.rows
    end
  end

  def removals(socket) do
    Map.new(socket.assigns[:row_edits] || %{}, fn {field, edits} -> {field, edits.removed} end)
  end

  def joined_rows(%{assigns: %{text_session: nil}}, changes), do: changes

  def joined_rows(socket, changes) do
    with %{pid: pid} <- membership(socket),
         true <- Enum.any?(changes, &is_list(&1.value)),
         ids when is_map(ids) and map_size(ids) > 0 <- EditSession.text(pid, :joined_ids) do
      Rows.joined(changes, socket.assigns.form.source.data, ids)
    else
      _ -> changes
    end
  end

  def saved_keys(socket, keys) do
    case promotions(socket) do
      latest when map_size(latest) > 0 -> Map.merge(keys || %{}, latest, fn _, a, b -> Map.merge(a, b) end)
      _ -> keys
    end
  end

  def promotions(socket) do
    with %{pid: pid} <- membership(socket),
         %{} = keys <- EditSession.text(pid, :promotions) do
      keys
    else
      _ -> %{}
    end
  end

  # Form notices name new rows. Only the session can also identify an
  # already saved ID that a second writer replaced.
  def replaced_row?(nil), do: false

  def replaced_row?(keys) do
    Enum.any?(keys, fn {key, id} -> is_nil(id) or match?("id-" <> _, key) end)
  end

  defp unsupported, do: gettext("This text contains formatting that shared editing cannot preserve. It is read-only.")

  defp incompatible, do: gettext("This field is shared as rich text. It is read-only in this form.")

  # Only plain inputs which another form can open as rich text need to
  # wait for the first binding. Ordinary text can merge typing on connect.
  def mixed_inputs(schema, form) do
    fields = mixed_fields(schema, form)
    if fields != [], do: Enum.map_join(fields, " ", &elem(&1, 0))
  end

  defp mixed_fields(schema, form) do
    for alternative <- schema.__forms__(),
        alternative.name != form.name,
        tab <- alternative.tabs,
        group <- tab.fields,
        %Input{type: :rich_text, name: key} <- group.fields,
        %Input{name: ^key, type: type} when type != :rich_text <- [Forms.get_field(key, form)],
        uniq: true,
        do: {key, type}
  end

  # Tiptap handles its own read-only notice and needs to stay bound for
  # the next reset. Both kinds of input must also hide field actions.
  defp lock(:retained, _type), do: unsupported()
  defp lock(:rich, type) when type != :rich_text, do: incompatible()
  defp lock(_, _), do: nil

  defp read_only_inputs(socket, member) do
    case EditSession.text(member.pid, :rich_fields) do
      fields when map_size(fields) > 0 ->
        messages =
          for {_, {key, type}} <- inputs(member), message = lock(fields[key], type), into: %{}, do: {key, message}

        assign(socket, :read_only_text, messages)

      %{} ->
        assign(socket, :read_only_text, %{})

      _ ->
        socket
    end
  end

  # A click or an acceptance can precede the notification that locks
  # this form. Check the current binding as well as the rendered state.
  def locked?(%{assigns: %{read_only_text: fields}}, field, _) when is_map_key(fields, field), do: true

  def locked?(socket, field, type) do
    with %{pid: pid} <- membership(socket),
         %{} = fields <- EditSession.text(pid, :rich_fields) do
      not is_nil(lock(fields[field], type))
    else
      nil -> false
      :error -> true
    end
  end

  defp request(pid, key, kind, value, target, %{"bind" => true, user: user}) do
    case EditSession.text(pid, {:bind, key, kind, value, target}) do
      {:ok, reply} ->
        Map.merge(reply, %{kind: kind, user: user})

      {:read_only, reply} ->
        Map.put(reply, :unsupported, unsupported())

      {:incompatible, reply} ->
        Map.put(reply, :unsupported, incompatible())

      :error when kind == :rich ->
        %{unsupported: unsupported()}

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

  defp resolve(%{assigns: %{singular: root, form: form}} = socket, member, [root | path]) do
    case inputs(member)[path] do
      {field, language} when is_binary(language) ->
        {:ok, {:entry, {field, language}}, :plain, translations(form.source, field)[language], nil}

      {field, type} ->
        {:ok, {:entry, field}, kind(type), Changeset.get_field(form.source, field), nil}

      nil ->
        Rows.resolve(socket, member, path)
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

  @single_line [:text, :slug, :email, :url, :phone]
  defp leaves(%{name: key, type: type}, :string) when type in @single_line or type in [:textarea, :rich_text],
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
    allowed = permitted(socket, member, values, [])
    {rows, fields} = Enum.split_with(allowed, fn {key, _} -> match?({_, _, _}, key) end)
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

  defp permitted(_, _, values, _) when values == %{}, do: []

  defp permitted(socket, member, values, stale) do
    inputs = inputs(member)

    Enum.filter(values, fn
      # A stale list stays as it was on this form. Its old value cannot
      # acknowledge a shared revision.
      {{field, _, _} = key, _} -> field not in stale and Rows.permitted(socket.assigns.form.source, member, key)
      {key, _} -> Map.has_key?(inputs, path(key))
    end)
  end

  # The browser may have submitted the form before the merged value reached
  # its DOM (or while the other editor's validate is still debounced).
  def overlay(params, socket, stale \\ [], purpose \\ :collect, target \\ nil)

  def overlay(params, socket, stale, purpose, target) when is_map(params) do
    with %{} = member <- membership(socket),
         {:ok, _} <- readable(member),
         {values, versions, seen} <- collect(socket, member, stale, purpose) do
      # A read-only single-line input loses line breaks. Ignore its copy,
      # but keep edits accepted before the first rich binding locked the
      # field. That binding has no shared revision to collect yet.
      source = socket.assigns.form.source
      params = keep_line_breaks(params, source, member.mixed, target)
      params = Enum.reduce(socket.assigns.read_only_text, params, &keep_change(&1, &2, source))

      # An outside restore can reach the session before the form sees
      # :saved. Only pristine retained HTML belongs on the cast's base.
      # Pending replacements go through normal validation with other edits.
      {stored, edits} = Enum.split_with(values, fn {key, _} -> versions[key] == :stored end)
      params = Enum.reduce(edits, params, &overlay_field(&1, &2, source))
      params = Enum.reduce(stored, params, &drop_input/2)
      stored = Map.new(stored)
      snapshot = %{versions: Map.drop(versions, Map.keys(stored)), seen: seen, stored: stored}
      {params, Enum.map(Map.keys(versions), &parent/1), snapshot}
    else
      :unavailable -> {params, [], %{unavailable?: true}}
      _ -> {params, [], %{}}
    end
  end

  def overlay(params, _, _, _, _), do: {params, [], %{}}

  # Even before the first binding, a single-line input echoes the HTML
  # without CR or LF. A failed submit would retain that copy as an edit.
  defp keep_line_breaks(params, source, mixed, target) do
    for {key, type} = input <- mixed,
        type in @single_line and key != target,
        value = Changeset.get_field(source, key),
        copy = params[to_string(key)],
        is_binary(value) and copy != value and copy == String.replace(value, ["\r", "\n"], ""),
        reduce: params do
      params -> keep_change(input, params, source)
    end
  end

  defp keep_change({key, _} = input, params, source) do
    case Changeset.fetch_change(source, key) do
      {:ok, value} -> Map.put(params, to_string(key), value)
      :error -> drop_input(input, params)
    end
  end

  defp drop_input({key, _}, params), do: Map.delete(params, to_string(key))

  # A save asks for permission before collecting text. Validation
  # only reads the values and can filter the reply locally.
  defp collect(socket, member, stale, request) do
    case EditSession.text(member.pid, request) do
      {:check, versions} ->
        keys = for {key, _} <- permitted(socket, member, versions, stale), do: key
        collect(socket, member, stale, {:collect_for_save, versions, keys})

      {values, versions, seen} when request == :collect ->
        allowed = permitted(socket, member, values, stale)
        {allowed, Map.take(versions, Enum.map(allowed, &elem(&1, 0))), seen}

      result ->
        result
    end
  end

  defp parent({field, _, _}), do: field
  defp parent({field, _}), do: field
  defp parent(field), do: field

  # An ordinary save carries local edits onto the stored record. For a
  # shared field, the session knows whether a different value is a later
  # edit or an earlier value that the write normalized.
  def after_save(socket, fields \\ :all) do
    with %{pid: pid} = member <- membership(socket),
         {:ok, _} <- readable(member),
         %{} = values <- EditSession.text(pid, :values) do
      source = socket.assigns.form.source
      values = if fields == :all, do: values, else: Map.filter(values, &(parent(elem(&1, 0)) in fields))
      Enum.reject(changes(socket, member, values), &unchanged?(source, &1))
    else
      _ -> []
    end
  end

  defp unchanged?(source, %{field: field, value: rows, rows?: true}),
    do: BrandoAdmin.Components.Form.Input.SubformHelpers.current_entries(source, field) == rows

  defp unchanged?(source, %{field: field, value: value}), do: Changeset.get_field(source, field) == value

  defp overlay_field({{_, _, _}, _} = row, params, _), do: Rows.overlay(row, params)

  defp overlay_field({{field, language}, value}, params, source) do
    key = to_string(field)
    map = if is_map(params[key]), do: params[key], else: translations(source, field)
    Map.put(params, key, Map.put(map, language, value))
  end

  defp overlay_field({field, value}, params, _), do: Map.put(params, to_string(field), value)

  def overlay_block(params, socket) do
    with %{pid: pid} = member <- membership(socket),
         {:ok, _} <- readable(member),
         true <- Enum.any?(member.form.blocks, &(&1.name == socket.assigns.block_field)),
         [_ | _] = edits <- EditSession.text(pid, {:block_values, socket.assigns.block_field, socket.assigns.uid}) do
      Ops.overlay_text(params, edits, socket.assigns.form.source)
    else
      _ -> params
    end
  end

  def receive_message(socket, pid, message) do
    with %{pid: ^pid} = member <- membership(socket),
         {:ok, _} <- readable(member) do
      deliver(socket, member, message)
    else
      _ -> {socket, []}
    end
  end

  defp deliver(socket, member, {:cursor, key, payload, origin}) do
    visible =
      case key do
        {:entry, {_, _, _} = key} ->
          Rows.permitted(socket.assigns.form.source, member, key)

        {:entry, field} ->
          Map.has_key?(inputs(member), path(field))

        {:block, field, _, _} ->
          Enum.any?(member.form.blocks, &(&1.name == field))
      end

    if origin != self() and visible, do: {push_event(socket, "b:text:cursor", payload), []}, else: {socket, []}
  end

  defp deliver(socket, member, :rich_bound), do: {read_only_inputs(socket, member), []}

  defp deliver(socket, member, {:reset, names}) do
    socket = read_only_inputs(socket, member)
    {push_event(socket, "b:text:reset", %{names: names}), []}
  end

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

  def reset_fields(socket, fields, source, mode) do
    with %{pid: pid} = member <- membership(socket),
         true <- writable?(member) do
      # Install the replacement before announcing the reset. A peer can
      # rebind before its ordinary field-sync message arrives.
      replacements =
        for {_, {key, type}} <- inputs(member), key in fields, into: %{}, do: replacement(source, key, type)

      rows = Rows.replacements(socket, source, member, mode)
      if replacements != %{} or rows != %{}, do: EditSession.text(pid, {:replace, Map.merge(replacements, rows)})
    end

    socket
  end

  defp replacement(source, key, language) when is_binary(language),
    do: {{key, language}, translations(source, key)[language]}

  defp replacement(source, key, _), do: {key, Changeset.get_field(source, key)}
end

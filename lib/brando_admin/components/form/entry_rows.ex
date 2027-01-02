defmodule BrandoAdmin.Components.Form.EntryRows do
  @moduledoc """
  The entry form's lists of rows. The Form calls this module where it takes
  an event or a component's changes (`take_event/4`, `take_changeset/3`),
  where it casts (`put_params/4`, `changes/2`) and where it draws
  (`drawn/2`). What the rows are is decided in `Form.Rows`, and in the
  entry's edit session, which orders every editor's changes.

  A form that has left the session, or has none, orders its own with the same
  reducer.
  """

  import Brando.EditSession.RowKey
  import Phoenix.Component, only: [assign: 3]

  alias Brando.Content.Var
  alias Brando.EditSession
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Rows, as: Registers
  alias Brando.EditSession.Text
  alias Brando.Galleries.GalleryObject
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.Rows.Recovery
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.TypedInput
  alias BrandoAdmin.Components.Form.TypedOver
  alias BrandoAdmin.Components.Form.Visibility
  alias Ecto.Changeset

  @doc "The entry's lists, by field (`Rows.Grants.lists/2`)."
  def lists(%{assigns: %{row_lists: lists}}), do: lists
  def lists(%{assigns: %{schema: schema} = assigns}), do: Grants.lists(schema, assigns[:form_blueprint])
  def lists(%{assigns: %{form: form} = assigns}), do: Grants.lists(form.source.data.__struct__, assigns[:form_blueprint])

  @doc "The names of the sort and drop params of the list `field`, if it is one."
  def control_params(socket, field) do
    case lists(socket) do
      %{^field => %{sort: sort, drop: drop}} -> [sort, drop]
      _ -> []
    end
  end

  def fields(socket), do: socket |> lists() |> Map.keys()
  def field?(socket, field), do: is_map_key(lists(socket), field)

  def state(socket), do: socket.assigns[:rows] || %Rows{}
  def put_state(socket, %Rows{} = state), do: assign(socket, :rows, state)

  @doc """
  The entry is about to be read. What a save had settled by then is in the
  entry, or something else has been written over it (`Rows.context/4`).
  """
  def read_at(socket) do
    now = Rows.now()
    put_state(socket, %{state(socket) | read_at: now, fields_read_at: now})
  end

  @doc "The same, for its rows alone. What its other fields have is as old as it was."
  def rows_read_at(socket), do: put_state(socket, %{state(socket) | read_at: Rows.now()})

  @doc "Whether `held`, the session's register of an ordinary field, says something since that was read (`Rows.newer?/2`)."
  def newer?(socket, held), do: Rows.newer?(%Rows{read_at: state(socket).fields_read_at}, held)

  @doc "The rows as the form has them now. `registers` narrows the session's (a save's)."
  def context(socket, opts \\ []) do
    member = SharedText.member(socket)
    registers = opts[:registers] || registers(socket, member)
    entry = opts[:entry] || socket.assigns[:entry] || struct(socket.assigns.schema)
    Rows.context(entry, registers, grants(socket, member), state(socket))
  end

  @doc "The rows of `entry`, another than the form's, as they are saved."
  def saved_context(socket, entry), do: Rows.context(entry, %{}, grants(socket, SharedText.member(socket)), %Rows{})

  defp registers(socket, nil), do: state(socket).local
  defp registers(_, member), do: Registers.registers(member.operations)

  defp grants(_, %{rows: %Grants{} = grants}), do: grants

  defp grants(%{assigns: assigns} = socket, _) do
    superuser? = BrandoAdmin.Authorization.superuser?(assigns[:current_user])
    lists = lists(socket)
    locked = LockedFields.keys(assigns.schema, assigns[:form_blueprint], superuser?)
    Grants.new(lists, Grants.offered(lists, locked, assigns[:frontend_edit]), superuser?)
  end

  @doc "The form joined a session. What it ordered on its own is the session's now, or was replaced by it."
  def joined(socket), do: if(lists(socket) == %{}, do: socket, else: put_state(socket, %{state(socket) | local: %{}}))

  ## Taking changes

  @doc """
  A browser event with the entry's `params`. `target` is `_target` below the
  entry, `:other` when it names something else (`Changes.event/4`).
  """
  def take_event(socket, params, target, identity) do
    if lists(socket) == %{} or not is_map(params) do
      socket
    else
      # The first event of a form nothing has drawn yet
      socket = if state(socket).rev == 0, do: socket |> drawn(socket.assigns.form.source) |> elem(0), else: socket
      ctx = context(socket)
      state = ctx.state
      rev = Rows.event_rev(params) || state.rev
      shown = [shown: Rows.shown(ctx, rev), since: Rows.shown_since(ctx, rev) ++ typed_over(socket)]
      opts = [source: :input, identity: identity, user_id: user_id(socket)] ++ shown

      edits =
        if target == :other, do: Changes.event(ctx, params, [], opts), else: Changes.event(ctx, params, target, opts)

      used = MapSet.union(state.used, Changes.used(ctx, params, opts))

      socket
      |> put_state(%{Rows.acknowledged(state, rev) | used: used})
      |> submit(edits)
    end
  end

  # What is on offer to its editor, and was not taken: their page has it in the input they are in
  defp typed_over(%{assigns: %{draft: %{watched: watched}}} = socket) do
    for {_offer, edits} <- watched,
        %{address: ["rows", "leaf" | _] = address} = edit <- edits,
        key = register(socket, address),
        do: %{key => TypedOver.typed(edit)}
  end

  defp typed_over(_socket), do: []

  @doc """
  A changeset the server made: a component's, a delivered asset's, a restored
  copy's. Its rows are compared with what the form showed when it was made,
  so what was added, typed or moved since stays. Returns the socket alone:
  `changes/2` puts the result in the form.

  The changeset carries that (`Rows.base/1`), unless a component built it on
  an entry of its own (`Changes.unbased/3`). `{key, base}` names a row put
  into the latest form from an earlier copy, and what the form showed then.
  """
  def take_changeset(socket, %Changeset{} = changeset, source, replaced \\ nil) do
    if lists(socket) == %{} do
      socket
    else
      ctx = context(socket)

      edits =
        case Rows.base(changeset) do
          nil -> Changes.unbased(ctx, changeset, source: source)
          base -> Changes.changeset(ctx, changeset, built_on(base, ctx, replaced), source: source)
        end

      socket
      |> put_state(Rows.keep_records(ctx.state, changeset, lists(socket)))
      |> submit(edits)
    end
  end

  @doc "A changeset built on the stored rows: a revision's, or an older recovery copy's."
  def take_stored(socket, %Changeset{} = changeset, source) do
    ctx = context(socket)
    shown = Rows.snapshot(Changeset.change(ctx.entry), lists(socket), ctx.names)
    edits = for edit <- Changes.changeset(ctx, changeset, shown, source: source), not there?(ctx, edit), do: edit
    socket |> put_state(Rows.keep_records(ctx.state, changeset, lists(socket))) |> submit(edits)
  end

  # What a colleague has typed that is in the copy too stays theirs
  defp there?(ctx, %{key: {:leaf, list, _, name} = key, value: value}) do
    case ctx.registers[key] do
      %{pending?: true, value: held} -> Changes.same?(Rows.spec(ctx, list), name, held, value)
      _ -> false
    end
  end

  defp there?(_ctx, _edit), do: false

  defp built_on(shown, ctx, {key, %{} = then}) do
    shown = Rows.canonical(shown, ctx.names)

    copied? = fn {{_, list, row, _}, _} -> in_row?(list, row, key, ctx.names) end
    Map.merge(shown, then |> Rows.canonical(ctx.names) |> Map.filter(copied?))
  end

  defp built_on(shown, ctx, _), do: Rows.canonical(shown, ctx.names)

  # The row itself, and the lists in it
  defp in_row?(list, row, key, names) do
    row == Registers.canonical_row(list, key, names) or
      case Enum.split(list, -2) do
        {[], _} -> false
        {outer, [owner, _]} -> in_row?(outer, owner, key, names)
      end
  end

  @doc """
  The rows a form opens with beside the stored ones: a new entry's default
  rows, a pending version of a translation. No editor made them, so they are
  in nobody's session. `names` is the same for every form that loads them:
  `{:version, id}` for a pending version's.
  """
  def open_with(socket, %Changeset{} = changeset, names) do
    if lists(socket) == %{} do
      socket
    else
      socket = put_state(socket, %{state(socket) | layer: %{}})
      ctx = context(socket, registers: %{})
      shown = Rows.snapshot(Changeset.change(ctx.entry), lists(socket), ctx.names)
      edits = Changes.changeset(ctx, changeset, shown, source: :default, names: names)
      # A new entry's are as if this editor had made them: nobody else has the entry
      client = if match?({:version, _id}, names), do: %{client(socket) | user_id: nil}, else: client(socket)
      layer = apply_edits(%{}, edits, client, 0)
      put_state(socket, %{Rows.keep_records(ctx.state, changeset, lists(socket)) | layer: layer})
    end
  end

  @doc """
  The rows that a form with the state `before` had from a pending version become this
  editor's work, as the translation follows its source no more. Not where somebody has
  changed them and nobody has saved that, or something else is stored since.
  """
  def keep_version(socket, %Rows{layer: layer}) do
    read = read(socket, socket.assigns.entry)
    held = context(socket).registers

    edits =
      for {{_kind, list, row, _name} = key, %{value: value, initial: initial}} <- layer,
          is_nil(held[key]) or not Rows.newer?(state(socket), held[key]),
          stored = Brando.EditSession.Text.stored(read, key),
          stored == initial or (stored == :unloaded and is_map_key(layer, Registers.member(list, row))),
          do: Entry.unless_changed(%{key: key, value: value, initial: initial, source: :action, identity: nil}, held[key])

    submit(socket, edits)
  end

  @doc """
  What a component did to the rows of `field`, by their keys. Each op is applied
  to the rows as they are by then:

    * `{:insert, row, anchor}`: a new row, a changeset, after the row `anchor`,
      first when nil and last when `:last`. Its `_key` names it, if it has one;
    * `{:remove, key}`;
    * `{:reorder, keys}`: the rows named, in that order. One that isn't named
      was added since, and stays where it is;
    * `{:put, key, values}`: raw values by column. An input's name can be given
      in place of the column, as a component has it;
    * `{:drop_upload, ref}`: the card an upload was for is gone. The row that
      `upload_key/1` names never comes;
    * `{:deliver, key, ref, values}`: what the upload `ref` puts in the row
      `key`, unless its card is gone;
    * `{:pick, row}` and `{:unpick, keys}`: a choice made or taken back. One
      made just now, which the form hasn't drawn, goes by `pick_key/1`;
    * `{:click, row, params}`: the image or video of `row`, a picture, was
      clicked in a picker, which sent `params` (`SubformHelpers.pick?/2`);
    * `{:upload, ref, entry}`: the upload `ref` puts `entry`, a struct, in last.

  `field` can be `{fields, key, nested}`, the list `nested` in the row `key`,
  which `fields`, one or a path of them, lead to. The rows of a gallery field
  are its pictures. The gallery starts with the first one. `identity` says which
  input of the page it was (`SharedText.identity/1`).
  """
  def edit(socket, field, ops, identity \\ nil) do
    Enum.reduce(ops, socket, fn op, socket ->
      socket = start_rows(socket, field, op)
      ctx = context(socket)

      case list_at(ctx, field) do
        nil ->
          socket

        list ->
          edits = Changes.op(ctx, list, op, source: :action, identity: identity)
          socket |> use_inputs(ctx, list, op) |> keep_records(op) |> submit(edits)
      end
    end)
  end

  # An input an editor has been in shows its error
  defp use_inputs(socket, ctx, list, {:put, key, values}) do
    row = Registers.canonical_row(list, key, ctx.names)
    names = Enum.map(values, fn {name, _} -> to_string(name) end)
    use_columns(socket, for(column <- Rows.spec(ctx, list).columns, to_string(column) in names, do: {list, row, column}))
  end

  defp use_inputs(socket, _, _, _), do: socket

  # What a new row points to, as the component that made it has loaded it
  defp keep_records(socket, {op, row, _}) when op in [:insert, :click],
    do: put_state(socket, Rows.keep_records(state(socket), [row]))

  defp keep_records(socket, {:pick, row}), do: put_state(socket, Rows.keep_records(state(socket), [row]))

  defp keep_records(socket, {:upload, _, entry}), do: put_state(socket, Rows.keep_records(state(socket), [entry]))

  defp keep_records(socket, _), do: socket

  @doc """
  A save asks for every input of the rows in `fields`, whose browser doesn't
  send them with the form: they show their errors from here on.
  """
  def use_rows(socket, fields) do
    ctx = context(socket)

    used =
      for field <- fields,
          spec = ctx.grants.lists[field],
          {row, _} <- Rows.rows(ctx, [field]),
          {column, _} <- spec.inputs,
          do: {[field], row, column}

    use_columns(socket, used)
  end

  defp use_columns(socket, used),
    do: put_state(socket, Map.update!(state(socket), :used, &MapSet.union(&1, MapSet.new(used))))

  # A choice in a one-to-one row that nobody has started starts it, and the
  # first picture in a gallery field its gallery
  defp start_rows(socket, _, {:click, _, %{"pick" => pick}}) when pick in [false, "false"], do: socket

  defp start_rows(socket, field, op) when elem(op, 0) in [:insert, :pick, :click, :upload] do
    ctx = context(socket)

    around =
      case field_at(ctx, field) do
        nil -> []
        list -> list |> rows_around() |> Enum.concat(for({list, row} <- gallery_at(ctx, list), do: {list, row}))
      end

    submit(socket, Enum.flat_map(around, fn {list, row} -> Changes.start(ctx, list, row, source: :action) end))
  end

  defp start_rows(socket, _, _), do: socket

  defp rows_around([_]), do: []

  defp rows_around(list) do
    {outer, [row, _]} = Enum.split(list, -2)
    rows_around(outer) ++ [{outer, row}]
  end

  defp list_at(ctx, field) do
    with list when list != nil <- field_at(ctx, field) do
      case gallery_at(ctx, list) do
        [{list, row}] -> list ++ [row, :gallery_objects]
        [] -> list
      end
    end
  end

  @doc "Whether the form has the list `field`, as `edit/3` names it."
  def list?(socket, field), do: field_at(context(socket), field) != nil

  @doc "Whether `field`, as `edit/3` names it, is a gallery that this editor may not change here."
  def locked?(socket, field) do
    ctx = context(socket)
    list = field_at(ctx, field)
    list != nil and Rows.spec(ctx, list).kind == :gallery and Grants.access(ctx.grants, Registers.order(list)) != :write
  end

  # The gallery in the field `list`, or the one it would start
  defp gallery_at(ctx, list) do
    case {Rows.spec(ctx, list), Rows.rows(ctx, list)} do
      {%{kind: :gallery}, [{row, _}]} -> [{list, row}]
      {%{kind: :gallery}, []} -> [{list, Rows.implicit_key(ctx, list)}]
      _ -> []
    end
  end

  # Whichever row a one-to-one field has, or starts
  defp field_at(ctx, {[field], nil, nested}) do
    list = [field]

    case Grants.spec(ctx.grants.lists, list) do
      %{cardinality: :one} ->
        key = Enum.find_value(Rows.rows(ctx, list), &elem(&1, 0)) || Rows.implicit_key(ctx, list)
        field_at(ctx, {list, key, nested})

      _ ->
        nil
    end
  end

  defp field_at(ctx, {fields, key, nested}) do
    fields = List.wrap(fields)

    with %{} <- Grants.spec(ctx.grants.lists, fields),
         list when list != nil <- Rows.locate(ctx, fields, key),
         row = Registers.canonical_row(list, key, ctx.names),
         inner = list ++ [row, nested],
         %{} <- Rows.spec(ctx, inner),
         do: inner
  end

  defp field_at(ctx, field), do: if(is_map_key(ctx.grants.lists, field), do: [field])

  defdelegate upload_key(ref), to: Changes
  defdelegate pick_key(value), to: Changes

  @doc "One row's change, by the row's key (`Changes`)."
  def submit(socket, []), do: socket

  def submit(socket, edits) do
    ctx = context(socket)
    member = SharedText.current_member(socket)
    shared? = is_nil(member) or (member != :forbidden and SharedText.may_edit?(member))
    ctx = if match?(%{rows: %Grants{}}, member), do: %{ctx | grants: member.rows}, else: ctx

    {shared, private} =
      socket |> allowed(ctx, edits) |> Enum.split_with(&(shared? and shareable?(socket, ctx, &1)))

    state = ctx.state
    kept = Map.drop(state.private, Enum.map(shared, & &1.key))
    own = apply_edits(ctx.registers, private, client(socket), epoch())
    socket = put_state(socket, %{state | private: Map.merge(kept, own)})

    cond do
      shared == [] ->
        socket

      member ->
        SharedText.submit_rows(socket, member, Enum.map(shared, &located(ctx, &1, user_id(socket))))

      true ->
        put_state(
          socket,
          Map.update!(state(socket), :local, &Map.merge(&1, apply_edits(&1, shared, client(socket), epoch())))
        )
    end
  end

  # What was typed is kept with where that was, for when its row is gone
  defp located(ctx, %{key: {:leaf, list, row, _}} = edit, user_id),
    do: Map.put(edit, :where, Recovery.place(ctx, list, row, user_id))

  defp located(_ctx, edit, _user_id), do: edit

  @doc "`edits` without those this editor may not make here."
  def allowed(socket, ctx, edits), do: Enum.reject(edits, &(sharing(ctx, rich(socket), &1) == :refused))
  defp shareable?(socket, ctx, edit), do: sharing(ctx, rich(socket), edit) == :shared

  # What goes to the session is checked as a typed field is. A default is the
  # server's value, so a lock on its input doesn't keep it back.
  defp sharing(ctx, rich, %{key: {_, list, _, _}} = edit) do
    if Rows.unloaded?(ctx, list) or creator?(ctx, edit), do: :refused, else: granted(ctx.grants, rich, edit)
  end

  # Whoever puts a picture in is its creator. A browser's event doesn't say who.
  defp creator?(ctx, %{key: {:leaf, list, _, :creator_id}, source: :input}),
    do: Rows.spec(ctx, list).schema == GalleryObject

  defp creator?(_, _), do: false

  defp granted(grants, rich, %{key: {kind, _, _, _} = key, source: source} = edit) do
    case Grants.access(grants, key) do
      access when access in [:write, :server] ->
        if kind != :leaf or Text.safe?(key, edit.value, rich), do: :shared, else: :private

      :private ->
        :private

      :unknown ->
        :refused

      # A component can write a list or an input this form doesn't have. Only
      # this form saves that.
      _ when source in [:input, :derived] ->
        :refused

      :locked when source == :default ->
        :shared

      _ ->
        :private
    end
  end

  @doc "The rich text inputs in the lists (`Rows.Grants.rich/2`)."
  def rich(socket) do
    case SharedText.member(socket) do
      %{fields: %{rich_rows: rich}} -> rich
      _ -> Grants.rich(socket.assigns.schema, socket.assigns[:form_blueprint])
    end
  end

  defp client(%{assigns: assigns} = socket),
    do: %{user_id: user_id(socket), form: assigns[:form_blueprint] && assigns.form_blueprint.name}

  def user_id(%{assigns: assigns}), do: assigns[:current_user] && Map.get(assigns.current_user, :id)

  # Later than anything a session has ordered so far, earlier than the next
  # one's edits
  defp epoch, do: System.unique_integer([:positive, :monotonic])

  @doc "`ctx` with `edits` by this editor on its rows, which nobody else sees."
  def try_edits(socket, ctx, edits) do
    changes = apply_edits(ctx.registers, edits, client(socket), epoch())
    Rows.with_registers(ctx, Map.merge(ctx.registers, changes))
  end

  @doc "`edits` on `registers`, without a session. Returns the registers they changed."
  def apply_edits(_, [], _, _), do: %{}

  def apply_edits(registers, edits, client, epoch) do
    held = Map.reject(registers, fn {_, held} -> is_map_key(held, :withheld?) end)
    {_, _, text} = Entry.restore(nil, held)
    {changes, _, _} = Entry.edit(text, edits, client, epoch)
    changes
  end

  @doc "The lists with changes only this form has: a refused text, a value the session may not hold."
  def unshared(socket), do: for({key, _} <- state(socket).private, uniq: true, do: Registers.field(key))

  ## Casting

  @doc """
  `params` for the cast, with the form's rows in place of the posted ones.
  Returns them with what `dress/3` needs.
  """
  def put_params(socket, params, purpose, opts \\ []) do
    lists = lists(socket)

    if lists == %{} or not is_map(params) do
      {params, nil}
    else
      ctx = context(socket, opts)
      ctx = if purpose == :collect, do: ctx, else: %{ctx | state: Rows.number_rows(ctx)}
      projected = Rows.project(ctx, purpose)
      rows = Map.new(projected, fn {field, rows} -> {Atom.to_string(field), rows} end)
      params = socket |> drop_params(params) |> Map.merge(rows)

      {params, {ctx, projected, purpose, socket.assigns[:current_user]}}
    end
  end

  @doc "`params` without the entry's lists, and what is posted of their order and of the rows taken out."
  def drop_params(socket, params) when is_map(params), do: Map.drop(params, posted(socket))
  def drop_params(_, params), do: params

  defp posted(socket),
    do:
      Enum.flat_map(lists(socket), fn {field, spec} ->
        [Atom.to_string(field), spec.sort, spec.drop, Changes.order_param(spec)]
      end)

  @doc "`entry` as what `put_params/4` gives is cast on (`Rows.base_entry/2`)."
  def base_entry(entry, nil), do: entry
  def base_entry(entry, {ctx, _, _, _}), do: Rows.base_entry(ctx, entry)

  @doc """
  `owner`, the entry or a changeset of it, with `media`, an image, a video or a
  file, as it is now in every row that shows it. `lists` are the owner's.
  """
  def refresh_media(%Changeset{data: data, changes: changes} = owner, lists, media) do
    changes = Map.new(changes, fn {field, rows} -> {field, refresh_rows(rows, lists[field], media)} end)
    %{owner | data: refresh_media(data, lists, media), changes: changes}
  end

  def refresh_media(owner, lists, media) do
    Enum.reduce(lists, owner, fn {field, spec}, owner -> Map.update!(owner, field, &refresh_rows(&1, spec, media)) end)
  end

  defp refresh_rows(rows, nil, _), do: rows
  defp refresh_rows(%Ecto.Association.NotLoaded{} = rows, _, _), do: rows
  defp refresh_rows(rows, spec, media) when is_list(rows), do: Enum.map(rows, &refresh_rows(&1, spec, media))
  defp refresh_rows(nil, _, _), do: nil

  defp refresh_rows(row, %{schema: schema} = spec, %media_schema{} = media) do
    fields =
      for name <- schema.__schema__(:associations),
          %Ecto.Association.BelongsTo{related: ^media_schema, owner_key: key} <- [schema.__schema__(:association, name)],
          do: {name, key}

    row
    |> refresh_media(Map.new(Grants.nested(spec), &{&1, Grants.spec_in(spec, &1)}), media)
    |> refresh_fields(fields, media)
  end

  defp refresh_fields(%Changeset{data: data} = row, fields, %{id: id} = media) do
    fields = Enum.filter(fields, fn {_, key} -> Changeset.get_field(row, key) == id end)
    %{row | data: Enum.reduce(fields, data, fn {name, _}, data -> Map.put(data, name, media) end)}
  end

  # An unsaved pick is on the stored row under the key it had
  defp refresh_fields(row, fields, %{id: id} = media) do
    for {name, key} <- fields,
        Map.get(row, key) == id or match?(%{id: ^id}, Map.get(row, name)),
        reduce: row,
        do: (row -> Map.put(row, name, media))
  end

  @doc "The stored rows of every list, as what `changes/2` gives is cast on."
  def base_lists(socket) do
    case {socket.assigns[:entry], fields(socket)} do
      {%{} = entry, [_ | _] = fields} -> socket |> context() |> Rows.base_entry(entry) |> Map.take(fields)
      _ -> %{}
    end
  end

  def dress(changeset, nil), do: changeset

  def dress(changeset, {ctx, projected, purpose, user}) do
    changeset = changeset |> Rows.cast_rest(ctx, projected, user) |> Rows.dress(ctx, projected, purpose)
    fields = Map.keys(projected)

    if purpose == :collect,
      do: changeset |> Rows.keep_ids(fields) |> Rows.drop_unchanged(ctx, fields),
      else: changeset
  end

  @doc """
  The form's rows in `fields` as values for the form
  (`Form.cast_remote/4`): each list's params, or `:stored` for one with
  nothing to put over the stored rows.
  """
  def changes(socket, fields \\ :all) do
    fields = if fields == :all, do: fields(socket), else: Enum.filter(fields, &field?(socket, &1))

    if fields == [] do
      []
    else
      ctx = context(socket)
      projected = Rows.project(%{ctx | state: Rows.number_rows(ctx)}, :show, fields)

      for field <- fields,
          do: %{field: field, value: Map.get(projected, field, :stored), list?: true}
    end
  end

  @doc "`changeset` as a cast of `changes/2` leaves it, with the rows' names and media."
  def dress_changes(socket, changeset, changes) do
    projected = for %{list?: true, field: field, value: value} <- changes, value != :stored, into: %{}, do: {field, value}

    if projected == %{} do
      changeset
    else
      ctx = context(socket)

      changeset
      |> Rows.cast_rest(ctx, projected, socket.assigns[:current_user])
      |> Rows.dress(%{ctx | state: Rows.number_rows(ctx)}, projected)
    end
  end

  @doc "Whether the form already shows what `changes/2` would put in it."
  def shown?(source, %{field: field, value: :stored}), do: not is_map_key(source.changes, field)
  def shown?(source, %{field: field, value: value}), do: (source.params || %{})[Atom.to_string(field)] == value

  @doc """
  `changeset`, the form's after a refused save, with the errors the write put
  on it and on its rows. A cast knows only its own.
  """
  def keep_errors(changeset, %Changeset{} = refused, socket),
    do: keep_errors(changeset, refused, Map.values(lists(socket)), [], context(socket).names)

  defp keep_errors(%Changeset{} = changeset, refused, specs, parent, names) do
    changeset = %{changeset | errors: changeset.errors ++ (refused.errors -- changeset.errors), valid?: false}

    Enum.reduce(specs, changeset, fn %{field: field} = spec, changeset ->
      list = parent ++ [field]
      key = &Registers.canonical_row(list, SubformHelpers.row_key(&1), names)
      refused = for %Changeset{valid?: false} = row <- List.wrap(refused.changes[field]), into: %{}, do: {key.(row), row}
      Rows.update_rows(changeset, field, &keep_row_errors(&1, refused[key.(&1)], spec, list ++ [key.(&1)], names))
    end)
  end

  defp keep_row_errors(row, nil, _, _, _), do: row
  defp keep_row_errors(row, refused, spec, address, names), do: keep_errors(row, refused, specs_in(spec), address, names)

  defp specs_in(spec), do: Enum.map(Grants.nested(spec), &Grants.spec_in(spec, &1))

  ## Drawing

  @doc """
  The form draws `changeset`: remembers what its rows show and returns it
  with the revision a browser event will name (`Rows.drawn/4`).
  """
  def drawn(socket, %Changeset{} = changeset) do
    lists = lists(socket)

    if lists == %{} do
      {socket, changeset}
    else
      ctx = context(socket)
      state = ctx |> Rows.number_rows() |> Rows.keep_records(changeset, lists) |> Rows.drawn(changeset, ctx)
      {put_state(socket, state), Rows.stamp(changeset, state)}
    end
  end

  @doc "The rows' inputs whose value stays in this form (`SharedText.kept_inputs/1`)."
  def kept_inputs(socket, singular) do
    for {{:leaf, list, row, name}, _held} <- state(socket).private do
      {fields, rows} = list |> Enum.chunk_every(2) |> Enum.map(&{hd(&1), Enum.at(&1, 1)}) |> Enum.unzip()
      column = name |> List.wrap() |> Enum.map(&if(is_tuple(&1), do: Tuple.to_list(&1), else: &1)) |> List.flatten()

      %{
        name: "#{singular}#{Enum.map_join(fields, &"[#{&1}][]")}#{Enum.map_join(column, &"[#{&1}]")}",
        rows: Enum.reject(rows, &is_nil/1) ++ [row]
      }
    end
  end

  @doc "Whether the input at `address`, a row's, holds `value` now, unsaved or saved."
  def holds?(socket, address, value) do
    case held(socket, address) do
      {_key, spec, leaf, held} -> same?(spec, leaf, held, value)
      nil -> false
    end
  end

  @doc "`SharedText.author/2` for a row's input."
  def author(socket, address) do
    case held(socket, address) do
      {_key, _spec, _leaf, %{operation: %{author_id: id}}} -> id
      _ -> nil
    end
  end

  @doc "`SharedText.value/2` for a row's input."
  def value(socket, address), do: with({_key, _spec, _leaf, held} <- held(socket, address), do: held[:value])

  @doc """
  The register of a value in a row, by what `Brando.Translations.Sync` names the row: its uid,
  or a variable's key. Nil when the form has no such row, and for a variable's media.
  """
  def leaf(socket, list, name, column) do
    case named(socket, list, name, column) do
      {list, row, column} when column != nil -> Registers.leaf(list, row, column)
      _ -> nil
    end
  end

  @doc """
  The input of what is named the same way, as the notices have it (`TypedOver`): the row, for a
  variable's media. Nil when the form has no such row.
  """
  def input(%{assigns: %{singular: singular}} = socket, list, name, column) do
    with {[list], row, column} <- named(socket, list, name, column),
         do: %{name: "#{singular}[#{list}][]" <> if(column, do: "[#{column}]", else: ""), row: row}
  end

  defp named(socket, list, name, column) do
    ctx = context(socket)
    list = [String.to_existing_atom(list)]
    var? = Rows.spec(ctx, list).schema == Var
    column = if var?, do: Map.get(%{"url" => "value", "media" => nil}, column, column), else: column
    row? = &(to_string(Rows.value(ctx, list, &1, if(var?, do: :key, else: :uid))) == name)

    with {row, _stored} <- Enum.find(Rows.rows(ctx, list), row?),
         do: {list, row, column && String.to_existing_atom(column)}
  end

  @doc "The register of the input at `address`, a row's. Nil when it has none."
  def register(socket, address), do: with({key, _spec, _leaf, _held} <- held(socket, address), do: key)

  @doc "`SharedText.changed_since/3` for a row's input. What was typed in a row that is gone has a place of its own."
  def changed_since(socket, address, shown) do
    with {{:leaf, list, row, _name}, spec, leaf, held} <- held(socket, address) do
      if Recovery.shown?(context(socket), list, row),
        do: Entry.changed_since(held, user_id(socket), shown, &same?(spec, leaf, held, &1))
    end
  end

  @doc "The same for `part` of that, which is all that the input shows."
  def changed_since(socket, address, part, shown) do
    with {_key, _spec, _leaf, held} <- held(socket, address),
         {:by, author, _value} <- Entry.changed_since(held, user_id(socket), shown, &TypedInput.shows?(part, &1)),
         do: {:by, author, part}
  end

  @doc """
  The row at `address`, `["rows", "member" | list and row]`, as it is now: who has
  unsaved work in it but this editor, and all it has. Nil when it isn't there.
  """
  def row(socket, ["rows", "member" | path]) do
    ctx = context(socket)
    {list, [row]} = Enum.split(path, -1)

    with {:member, list, row, _} <- Recovery.key(ctx, %{"op" => "remove", "list" => list, "row" => row}),
         true <- Recovery.shown?(ctx, list, row) do
      within = list ++ [row]

      authors =
        for {{:leaf, in_list, in_row, _name}, %{pending?: true, operation: %{author_id: id}}} <- ctx.registers,
            List.starts_with?(in_list ++ [in_row], within),
            id != user_id(socket),
            uniq: true,
            do: id

      %{list: list, row: row, authors: authors, values: Rows.whole(ctx, list, row)}
    else
      _ -> nil
    end
  end

  @doc "`SharedText.compared/2` for a row's input."
  def compared(socket, address) do
    case held(socket, address) do
      {key, _spec, _leaf, held} ->
        held = if is_map_key(state(socket).private, key), do: shared(socket)[key], else: held
        Entry.compared(nil, key, held)

      nil ->
        %{}
    end
  end

  @doc "The registers that the session has too: without what this form alone holds (`Rows`, `:private`)."
  def shared(socket), do: socket |> put_state(%{state(socket) | private: %{}}) |> context() |> Map.fetch!(:registers)

  defp same?(spec, leaf, held, value),
    do: TypedInput.shows?(held[:value], value) or (not is_map(value) and Changes.same?(spec, leaf, held[:value], value))

  # What an input has, with the list it is in and its name there
  defp held(socket, ["rows", "leaf" | path]) do
    ctx = context(socket)
    {list, [row, column | language]} = Enum.split(path, if(rem(length(path), 2) == 1, do: -2, else: -3))
    name = if language == [], do: column, else: [column | language]

    with {:leaf, address, _, leaf} = key <-
           Recovery.key(ctx, %{"op" => "type", "list" => list, "row" => row, "name" => name}) do
      # There is nothing yet in a row that isn't stored
      held = ctx.registers[key] || %{value: with(:unloaded <- Registers.stored(ctx.read, key), do: nil)}
      {key, Rows.spec(ctx, address), leaf, held}
    end
  end

  @doc "The entry's fields whose rows the form has drawn otherwise since `before`, an earlier state."
  def redrawn(socket, %Rows{rev: since}) when since > 0 do
    socket
    |> state()
    |> Map.get(:history)
    |> Enum.take_while(fn {rev, _} -> rev >= since end)
    |> Enum.flat_map(fn {_, replaced} -> Enum.map(replaced, fn {key, _} -> Registers.field(key) end) end)
    |> Enum.uniq()
  end

  # Nothing was drawn before
  def redrawn(_, _), do: []

  @doc """
  Where the input `name`, focused when the form had drawn `before`, is now:
  its name, and the values it showed then and shows now. Nil for an input
  that is in no list, or whose row has gone.
  """
  def focused(socket, %Rows{} = before, name, root) do
    with [^root, field | path] <- Regex.scan(~r/[^\[\]]+/, name) |> List.flatten(),
         {field, _} <- Enum.find(lists(socket), fn {list, _} -> Atom.to_string(list) == field end),
         state = state(socket),
         {key, to} <- focused_leaf(lists(socket), [field], path, before, state, "#{root}[#{field}]"),
         true <- is_map_key(state.shown, key) do
      {to, text(before.shown[key]), text(state.shown[key])}
    else
      _ -> nil
    end
  end

  defp focused_leaf(lists, list, path, before, now, name) do
    spec = Grants.spec(lists, list)
    {index, path} = if spec.cardinality == :one, do: {"0", path}, else: {List.first(path) || "", Enum.drop(path, 1)}

    with row when row != nil <- row_at(before, spec, list, index),
         at when at != nil <- index_of(now, spec, list, row),
         [column | rest] <- path,
         column when column != nil <- named_field(spec, column) do
      name = if(spec.cardinality == :one, do: name, else: "#{name}[#{at}]") <> "[#{column}]"

      cond do
        column not in spec.columns -> focused_leaf(lists, list ++ [row, column], rest, before, now, name)
        rest == [] -> {Registers.leaf(list, row, column), name}
        true -> {Registers.leaf(list, row, {column, hd(rest)}), name <> Enum.map_join(rest, &"[#{&1}]")}
      end
    else
      _ -> nil
    end
  end

  # The row whose inputs `state` drew under `index`, and the other way around:
  # its number, or its place in a list whose rows go by that
  defp row_at(state, spec, list, index) do
    case {Integer.parse(index), numbers(state, spec, list)} do
      {{place, ""}, nil} -> Enum.at(shown(state, list), place)
      {{number, ""}, numbers} -> Enum.find(shown(state, list), &(numbers[&1] == number))
      _ -> nil
    end
  end

  defp index_of(state, spec, list, row) do
    with nil <- numbers(state, spec, list)[row], do: Enum.find_index(shown(state, list), &(&1 == row))
  end

  @doc "`path`, a place in the form, as the names of its inputs have it: with the row's number, in a list that has them."
  def input_path(socket, [field, place | rest] = path) when is_integer(place) do
    list = [field]

    with %{^field => %{numbered?: true}} <- lists(socket),
         %{} = numbers <- state(socket).numbers[list],
         {row, _} <- socket |> context() |> Rows.rows(list) |> Enum.at(place) do
      [field, numbers[row] || place | rest]
    else
      _ -> path
    end
  end

  def input_path(_, path), do: path

  defp numbers(state, spec, list), do: if(spec.numbered?, do: state.numbers[list])
  defp shown(state, list), do: state.shown[Registers.order(list)] || []

  @doc """
  The input `name` for the browsers of the other editors. A row's number is
  this form's own, so its place in the name has the row's name instead
  (`entryLabel` in assets/src/Presence/fieldPresence.js).
  """
  def shared_name(socket, name) do
    with [root, field | path] <- Regex.scan(~r/[^\[\]]+/, name) |> List.flatten(),
         {field, %{numbered?: true} = spec} <- Enum.find(lists(socket), fn {list, _} -> Atom.to_string(list) == field end),
         [index | path] <- path,
         row when is_binary(row) <- row_at(state(socket), spec, [field], index) do
      "#{root}[#{field}][#{row}]" <> Enum.map_join(path, &"[#{&1}]")
    else
      _ -> name
    end
  end

  defp named_field(spec, name),
    do: Enum.find(spec.columns ++ Grants.nested(spec), &(Atom.to_string(&1) == name))

  @no_row 1_000_000

  @doc """
  `path`, a field in a row as the form had drawn it at `before`, where the
  row is now. The row may have moved, or one around it. One that is gone gets
  an index no row has, so nothing written there lands in another row. A
  one-to-one row that another has replaced gets one too.
  """
  def follow(socket, %Rows{} = before, [field | _] = path) do
    if field?(socket, field) do
      shown = {Rows.canonical(before.shown, context(socket).names), state(socket).shown}
      follow(lists(socket), shown, [], path)
    else
      path
    end
  end

  def follow(_, _, path), do: path

  @doc "`path` in a row that is gone, as `follow/3` has it."
  def no_row([field | path]), do: [field, @no_row | path]

  defp follow(lists, {before, now} = shown, list, [field | path]) when is_atom(field) do
    list = list ++ [field]
    rows = before[Registers.order(list)] || []

    case {Grants.spec(lists, list), path} do
      {%{cardinality: :many}, [index | rest]} when is_integer(index) ->
        [field | follow_row(lists, shown, list, Enum.at(rows, index), now[Registers.order(list)] || [], rest)]

      {%{cardinality: :one}, _} ->
        row = only_row(before, list)

        if row == nil or row == only_row(now, list),
          do: [field | follow(lists, shown, list ++ Enum.take(rows, 1), path)],
          else: [field, @no_row | path]

      _ ->
        [field | path]
    end
  end

  defp follow(_, _, _, path), do: path

  defp only_row(shown, list), do: List.first(shown[Registers.order(list)] || []) || shown[Registers.implicit(list)]

  defp follow_row(lists, shown, list, row, rows, path) do
    case Enum.find_index(rows, &(&1 == row)) do
      nil -> [@no_row | path]
      index -> [index | follow(lists, shown, list ++ [row], path)]
    end
  end

  @doc """
  `path` to a field in the row `key`, where that row is now, whichever of its
  names it goes by. `:gone` when the form has no such row, also when a
  one-to-one field has another by now. `:other` for a path through no list of
  rows.
  """
  def row_path(socket, [field | _] = path, key) do
    if field?(socket, field) do
      ctx = context(socket)
      fields = Enum.filter(path, &is_atom/1)
      lists = fields |> Enum.scan([], &(&2 ++ [&1])) |> Enum.take_while(&Grants.spec(ctx.grants.lists, &1))

      case Rows.locate(ctx, List.last(lists), key) do
        nil ->
          :gone

        list ->
          {:ok, list_path(ctx, list, Registers.canonical_row(list, key, ctx.names)) ++ Enum.drop(fields, length(lists))}
      end
    else
      :other
    end
  end

  def row_path(_, _, _), do: :other

  defp list_path(ctx, list, row) do
    index = Enum.find_index(Rows.rows(ctx, list), &(elem(&1, 0) == row))
    here = [List.last(list) | if(Rows.spec(ctx, list).cardinality == :many, do: [index], else: [])]

    case Enum.split(list, -2) do
      {[], _} -> here
      {outer, [owner, _]} -> list_path(ctx, outer, owner) ++ here
    end
  end

  defp text(value) when is_binary(value) or is_nil(value), do: value
  defp text(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp text(_), do: nil

  @doc "The form is built again on a stored entry: what was typed or opened on the last one is done with."
  def reset(socket), do: put_state(socket, %{state(socket) | layer: %{}, private: %{}, local: %{}, used: MapSet.new()})

  ## Saving

  @doc """
  The session's row registers among `versions` that this editor may write now.
  An added row that holds something its editor may not write is not written at
  all, and stays pending.
  """
  def collectable(socket, versions) do
    ctx = context(socket)
    left_out = left_out(ctx)

    for {key, _} <- versions, is_row_key(key), collect?(ctx, key, left_out), do: key
  end

  defp collect?(ctx, {kind, list, row, _} = key, left_out) do
    held = ctx.registers[key]

    Grants.access(ctx.grants, Registers.order([hd(list)])) == :write and held != nil and not is_map_key(held, :withheld?) and
      not inside?(list, row, left_out) and
      (kind != :leaf or (List.keymember?(Rows.rows(ctx, list), row, 0) and not hidden?(ctx, key, held)))
  end

  # What was typed in an input the row hides by now waits for it to be shown
  # again, as it does in the entry's own inputs.
  defp hidden?(ctx, {:leaf, list, row, name}, %{operation: %{source: source}}) when source in [:input, :text] do
    case Rows.spec(ctx, list).conditions[Registers.column(name)] do
      nil -> false
      conditions -> Enum.all?(conditions, &Visibility.hidden?(&1, Rows.row_form(ctx, list, row)))
    end
  end

  defp hidden?(_, _, _), do: false

  defp inside?(list, row, left_out),
    do:
      Enum.any?(left_out, fn {outer, added} ->
        {outer, added} == {list, row} or List.starts_with?(list, outer ++ [added])
      end)

  # The added rows that hold a pending value this editor may not write
  defp left_out(ctx) do
    withheld = for {{:leaf, list, row, _}, %{withheld?: true, pending?: true}} <- ctx.registers, do: {list, row}

    for {{:member, list, row, _}, %{value: :present}} <- ctx.registers,
        row not in Rows.stored_keys(ctx, list),
        Enum.any?(withheld, fn {inner, in_row} ->
          {inner, in_row} == {list, row} or List.starts_with?(inner, list ++ [row])
        end),
        do: {list, row}
  end

  @doc "Whether `grants`, read again before the write, still allow the rows collected at `versions`."
  def writable?(socket, grants, versions) do
    rows = Enum.filter(versions, fn {key, _} -> is_row_key(key) end)
    ctx = %{context(socket) | grants: grants}
    left_out = left_out(ctx)
    Enum.all?(rows, fn {key, _} -> collect?(ctx, key, left_out) end)
  end

  @doc """
  The collected `versions` of rows that the context's `entry` answers. What
  it returned unchanged, although the save asked for something else, it
  dropped: that stays pending.
  """
  def accepted(socket, versions, save, entry) do
    if versions == %{} do
      %{}
    else
      registers = Registers.name_positions(context(socket).registers, save[:named] || %{})
      ctx = %{before: Registers.read(save.changeset.data, registers), returned: Registers.read(entry, registers)}
      ctx = Map.put(ctx, :lists, lists(socket))
      asked = Rows.snapshot(save.changeset, lists(socket), Registers.names(registers))
      Map.filter(versions, fn {key, _} -> accepted?(key, ctx, asked, save) end)
    end
  end

  defp accepted?({:member, list, row, _} = key, ctx, asked, _) do
    wanted = if row in (asked[Registers.order(list)] || []), do: :present, else: :absent
    Registers.stored(ctx.returned, key) == wanted
  end

  defp accepted?({:order, _, _, _} = key, ctx, asked, _) do
    case {Registers.stored(ctx.returned, key), Registers.stored(ctx.before, key)} do
      {:unloaded, _} ->
        false

      {returned, before} ->
        wanted = Registers.common(asked[key] || [], returned)

        returned == wanted or before == :unloaded or
          Registers.common(returned, before) != Registers.common(before, returned)
    end
  end

  defp accepted?({:leaf, list, _, name} = key, ctx, asked, save) do
    returned = Registers.stored(ctx.returned, key)
    before = with :unloaded <- Registers.stored(ctx.before, key), do: nil

    cond do
      returned == :unloaded -> false
      # The write had it, and that is all it was for
      Registers.column(name) not in Grants.spec(ctx.lists, list).stored -> true
      # A different asset is a different pick, never a normalization.
      asset?(save.schema, list, name) -> returned == asked[key]
      true -> returned != before or asked[key] == before
    end
  end

  defp asset?(schema, list, column) do
    schema = Registers.schema(schema, list)

    Enum.any?(
      schema.__schema__(:associations),
      &match?(%Ecto.Association.BelongsTo{owner_key: ^column}, schema.__schema__(:association, &1))
    )
  end

  @doc """
  The register, kind and value of the row input at `path`, a position in the
  form, or in the rows named by `rows`, their keys from the outside in.
  """
  def resolve(socket, member, [name | path], rows) do
    ctx = %{context(socket) | grants: member.rows}

    with {field, _} <- Enum.find(lists(socket), fn {field, _} -> Atom.to_string(field) == name end),
         {list, {row, _} = held, column} <- resolve_leaf(ctx, [field], path, List.wrap(rows)),
         key = Registers.leaf(list, row, column),
         :write <- Grants.access(ctx.grants, key),
         spec = Rows.spec(ctx, list),
         kind when kind != nil <- text_kind(spec, column, &Rows.value(ctx, list, held, &1)),
         :string <- Registers.type(spec.schema, column) do
      {:ok, {:entry, key}, kind, Rows.value(ctx, list, held, column), nil}
    else
      _ -> :error
    end
  end

  def resolve(_, _, _, _), do: :error

  # A variable's value has the input of its type
  defp text_kind(%{schema: Var}, :value, get) do
    case {get.(:placement), get.(:type)} do
      {"hidden", _} -> nil
      {_, "rich_text"} -> :rich
      {_, type} when type in ["text", "string"] -> :plain
      _ -> nil
    end
  end

  defp text_kind(spec, column, _) do
    case spec.inputs[column] do
      %{type: :rich_text} -> :rich
      %{type: type} when type in [:text, :textarea, :email, :url, :phone, :slug] -> :plain
      _ -> nil
    end
  end

  defp resolve_leaf(ctx, list, path, rows) do
    spec = Rows.spec(ctx, list)

    {index, path, named, rows} =
      if spec.cardinality == :one,
        do: {"0", path, nil, rows},
        else: {List.first(path), Enum.drop(path, 1), List.first(rows), Enum.drop(rows, 1)}

    with [name | rest] <- path,
         {row, _} = held <- resolve_row(ctx, spec, list, index, named),
         field when field != nil <- named_field(spec, name) do
      if field in spec.columns, do: {list, held, field}, else: resolve_leaf(ctx, list ++ [row, field], rest, rows)
    else
      _ -> :error
    end
  end

  defp resolve_row(ctx, _, list, _, named) when is_binary(named) do
    List.keyfind(Rows.rows(ctx, list), Registers.canonical_row(list, named, ctx.names), 0)
  end

  defp resolve_row(ctx, spec, list, index, _),
    do: List.keyfind(Rows.rows(ctx, list), row_at(ctx.state, spec, list, to_string(index)), 0)

  @doc "Whether `changeset`, a save's, writes any list, so that it needs the entry's turn (`EditSession.take_turn/2`)."
  def writes?(socket, %Changeset{changes: changes}), do: Enum.any?(fields(socket), &is_map_key(changes, &1))

  @doc """
  The ids the added rows of `changeset`, a save's, are stored under: reserved
  in the session, so that every editor knows the row by either name before
  anyone can read it. They go into the changeset the context gets alone.
  """
  def reserve(socket, %Changeset{} = changeset) do
    ctx = context(socket)
    specs = Map.values(lists(socket))
    added = added_rows(changeset, specs, [], ctx.names)

    ids =
      for {{list, row}, %{data: %schema{}}} <- added,
          id = reserved(ctx, list, row) || new_id(schema),
          do: {{list, row}, id}

    if ids == [] do
      {socket, changeset}
    else
      {socket, held} = SharedText.reserve_rows(socket, Map.new(ids))
      ids = for {{:member, list, row, _}, %{row_id: id}} <- held, into: %{}, do: {{list, row}, id}
      {socket, put_ids(changeset, specs, [], ids, context(socket).names)}
    end
  end

  defp reserved(ctx, list, row), do: ctx.registers[Registers.member(list, row)][:row_id]

  # A row with neither a UUID nor a number from its table's sequence gets its
  # id from the write (`learn_ids/3`)
  defp new_id(schema) do
    case schema.__schema__(:autogenerate_id) do
      {:id, _, :binary_id} -> Ecto.UUID.generate()
      {:id, _, :id} -> Brando.Repo.next_id(schema)
      _ -> nil
    end
  end

  @doc """
  The ids that the write of `changeset` as `entry` gave to the added rows that
  had none reserved. They are told by their places, so a list the context has
  made longer or shorter tells none.
  """
  def learn_ids(socket, %Changeset{} = changeset, entry) do
    ids =
      for {list, _, _, pairs} <- written(socket, changeset, entry),
          {key, row, stored} <- pairs,
          is_nil(row_id(row)),
          id = Map.get(stored, :id),
          into: %{},
          do: {{list, key}, id}

    if ids == %{}, do: socket, else: socket |> SharedText.reserve_rows(ids) |> elem(0)
  end

  @doc "Ids kept by a form in no session."
  def reserve_locally(socket, ids) do
    state = state(socket)
    {_, _, text} = Entry.restore(nil, state.local)
    {held, _} = Entry.reserve(text, ids, client(socket), epoch())
    {put_state(socket, %{state | local: Map.merge(state.local, held)}), held}
  end

  # The added rows of `owner`, by their list and key. A stored row can hold
  # one, so every row is looked through.
  defp added_rows(%Changeset{changes: changes}, specs, parent, names) do
    for spec <- specs,
        list = parent ++ [spec.field],
        %Changeset{action: action, data: data} = row <- changes |> Map.get(spec.field) |> List.wrap(),
        action not in [:replace, :delete],
        key = Registers.canonical_row(list, SubformHelpers.row_key(row), names),
        added <- [
          if(action == :insert and is_nil(Map.get(data, :id)) and not is_map_key(row.changes, :id),
            do: {{list, key}, row}
          )
          | added_rows(row, specs_in(spec), list ++ [key], names)
        ],
        added != nil,
        do: added
  end

  defp put_ids(changeset, specs, parent, ids, names) do
    Enum.reduce(specs, changeset, fn %{field: field} = spec, changeset ->
      Rows.update_rows(changeset, field, &put_id(&1, spec, parent ++ [field], ids, names))
    end)
  end

  defp put_id(%Changeset{action: action} = row, spec, list, ids, names) do
    key = Registers.canonical_row(list, SubformHelpers.row_key(row), names)
    id = action == :insert && ids[{list, key}]
    row = if id, do: Changeset.put_change(row, :id, id), else: row
    if key, do: put_ids(row, specs_in(spec), list ++ [key], ids, names), else: row
  end

  @doc """
  The key each new row of `changeset`, a save's, had, with its list, and the one
  it is stored under (`reserve/2`, `learn_ids/3`): an upload that began in the
  row names the first. Two lists can each have a row by one name: a pick of the
  same thing, a new row of a translation's version. Without the rows of
  one-to-one fields: a gallery and a `has_one` are both `new-only` while they are
  new, and the form finds each by its field and that key, saved or not
  (`row_path/3`).
  """
  def saved_keys(socket, %Changeset{} = changeset) do
    ctx = context(socket)

    for {{list, row}, _} <- added_rows(changeset, Map.values(lists(socket)), [], ctx.names),
        Rows.spec(ctx, list).cardinality == :many,
        id = reserved(ctx, list, row),
        into: %{},
        do: {{list, row}, "id-#{id}"}
  end

  @doc """
  The same for the added rows of the entry's own lists that `entry`, just read,
  has, whoever saved them. A row that has an id reserved is not always stored.
  """
  def stored_keys(socket, entry) do
    for {{[field], _} = row, id} <- context(socket).names.ids,
        entry |> Map.get(field) |> List.wrap() |> Enum.any?(&(Map.get(&1, :id) == id)),
        into: %{},
        do: {row, "id-#{id}"}
  end

  @doc """
  The key that the row `key` is stored under by now, among `saved`
  (`saved_keys/2`). `fields`, atoms or names, lead to its list.
  """
  def saved_key(saved, fields, key) do
    fields = Enum.map(fields, &to_string/1)

    Enum.find_value(saved || %{}, key, fn {{list, row}, stored} ->
      if row == key and Enum.map(Registers.shape(list), &to_string/1) == fields, do: stored
    end)
  end

  @doc "What the rows of each list without row ids were called when `changeset` wrote them as `entry`, by address."
  def named(socket, %Changeset{} = changeset, entry) do
    for {list, keys, stored, [_ | _]} <- written(socket, changeset, entry),
        not Enum.all?(stored, &Map.get(&1, :id)),
        keys != [Registers.only_key()],
        into: %{},
        do: {list, {Registers.digest(stored), keys}}
  end

  # The rows `changeset` wrote as `entry`, list by list: the list's address,
  # their keys, what is stored, and `{key, row, stored row}` for each it can
  # tell
  defp written(socket, changeset, entry),
    do: written({changeset, entry}, Map.values(lists(socket)), [], context(socket).names)

  defp written({%Changeset{changes: changes}, owner}, specs, parent, names) do
    Enum.flat_map(specs, fn %{field: field} = spec ->
      list = parent ++ [field]
      stored = with %Ecto.Association.NotLoaded{} <- Map.get(owner, field), do: []
      stored = List.wrap(stored)
      rows = for row <- List.wrap(changes[field]), row.action not in [:replace, :delete], do: row
      keys = Enum.map(rows, &Registers.canonical_row(list, SubformHelpers.row_key(&1), names))
      pairs = if Enum.all?(rows, &row_id/1), do: by_id(rows, keys, stored), else: by_place(rows, keys, stored)
      inside = fn {key, row, held} -> written({row, held}, specs_in(spec), list ++ [key], names) end
      [{list, keys, stored, pairs} | Enum.flat_map(pairs, inside)]
    end)
  end

  # The context can have sorted the rows, or left some out
  defp by_id(rows, keys, stored) do
    written = for {row, key} <- Enum.zip(rows, keys), key, into: %{}, do: {row_id(row), {key, row}}
    for %{id: id} = held <- stored, {key, row} <- List.wrap(written[id]), do: {key, row, held}
  end

  defp by_place(rows, keys, stored),
    do: if(length(rows) == length(stored) and nil not in keys, do: Enum.zip([keys, rows, stored]), else: [])

  defp row_id(%Changeset{changes: changes, data: data}), do: changes[:id] || Map.get(data, :id)

  @doc "`entry` with its rows by the names this form knows (`Registers.read/2`)."
  def read(socket, entry, registers \\ %{}) do
    held = context(socket).registers

    # Another editor's save can be the first to say which stored row an added
    # one became
    named = fn _, held, known ->
      Map.merge(held, %{row_id: held[:row_id] || known[:row_id], named: Registers.keep_named(held[:named], known[:named])})
    end

    Registers.read(entry, Map.merge(held, Registers.registers(registers), named))
  end

  @doc "The session a form's save takes its turn in."
  def session(%{assigns: %{entry: %{id: id} = entry}}) when not is_nil(id), do: EditSession.ref_for(entry)
  def session(_), do: nil
end

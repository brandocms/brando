defmodule BrandoAdmin.Components.Form.UnsavedRows do
  @moduledoc """
  This editor's own unsaved work in the entry's rows
  (`Rows.Recovery`), where the form keeps it, takes it back and shows what
  has no row any more: recovery copies (`Form.Drafts`), a form LiveView
  recovered after a reconnect, and the notice `Form.LooseRows` draws.
  """

  alias Brando.Drafts.RecoveryEdit
  alias Brando.EditSession
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Rows, as: Registers
  alias Brando.Translations.Labels
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Recovery
  alias Ecto.Changeset

  ## Recovery drafts

  @doc "The addresses of `edits` whose row's input is saved with another value than the one they were made over, or is somebody else's now."
  def overtaken(socket, edits, payload) do
    if EntryRows.lists(socket) == %{} do
      []
    else
      given = EditSession.Recovery.given(edits, payload)
      bases = Map.new(edits, &{&1.address, &1.base})
      ctx = socket |> EntryRows.context() |> Recovery.naming(given.rows)
      user_id = EntryRows.user_id(socket)

      for %{"op" => "type", "address" => address} = operation <- given.rows["own"],
          key = Recovery.key(ctx, operation),
          saved = Registers.stored(ctx.read, key),
          (saved != :unloaded and EditSession.Recovery.checksum(saved) != bases[address]) or
            another_editors?(ctx.registers[key], user_id),
          do: address
    end
  end

  defp another_editors?(%{pending?: true} = held, user_id), do: not Entry.authored?(held, user_id)
  defp another_editors?(_, _), do: false

  @doc "The addresses of `edits` that have nothing the rows don't have as they are saved."
  def saved(socket, edits, payload), do: had(socket, edits, payload, &Recovery.saved?/2)

  @doc "The same, as this form has them: with everybody's unsaved work."
  def here(socket, edits, payload), do: had(socket, edits, payload, &Recovery.here?/2)

  defp had(socket, edits, payload, had?) do
    %{rows: %{"own" => own} = work} = EditSession.Recovery.given(edits, payload)

    if own == [] or EntryRows.lists(socket) == %{} do
      []
    else
      ctx = socket |> EntryRows.context() |> Recovery.naming(work)
      {saved, lacking} = Enum.split_with(own, &had?.(ctx, &1))
      Enum.uniq(addresses(saved)) -- addresses(lacking)
    end
  end

  defp addresses(operations), do: for(%{"address" => address} <- operations, do: address)

  @doc "`work` from a draft, with the values whose row the entry doesn't have marked `\"loose\"`."
  def marked(socket, work, opts) do
    if EntryRows.lists(socket) == %{} or work["own"] == [] do
      work
    else
      ctx = with_work(socket, work, opts)
      %{work | "own" => Enum.map(work["own"], &mark(&1, ctx))}
    end
  end

  defp mark(operation, ctx) do
    if operation["op"] == "type" and operation["name"] != "creator_id" and not in_a_row?(ctx, operation),
      do: Map.put(operation, "loose", true),
      else: operation
  end

  defp in_a_row?(ctx, operation) do
    case Recovery.key(ctx, operation) do
      {_, list, row, _} -> Recovery.shown?(ctx, list, row)
      nil -> false
    end
  end

  @doc """
  `main`, the entry's params in a copy, with its lists as `work` makes them of the
  rows of `opts[:entry]`, or without one of the rows there are here. A list that is in
  neither stays out: what is left of a partly saved copy holds only what is still
  unsaved. `cast` gives the params a cast leaves.
  """
  def put_params(socket, main, work, cast, opts \\ [])
  def put_params(_, main, nil, _, _), do: main

  def put_params(socket, main, work, cast, opts) do
    names =
      for field <- EntryRows.fields(socket),
          name = Atom.to_string(field),
          is_map_key(main, name) or in?(work, name),
          do: name

    rows =
      Map.new(Rows.project(with_work(socket, work, opts), :collect), fn {field, rows} -> {to_string(field), rows} end)

    main |> Map.drop(names) |> Map.merge(rows |> cast.() |> Map.take(names))
  end

  defp in?(work, name), do: Enum.any?(work["own"], &(hd(&1["list"]) == name))

  # The rows of an entry with nobody's work but this, or this on what everybody has here
  defp with_work(socket, work, opts) do
    ctx = EntryRows.context(socket, opts)
    ctx = if opts[:entry], do: Rows.with_registers(ctx, ctx.state.layer), else: ctx
    EntryRows.try_edits(socket, ctx, Recovery.edits(ctx, work, source: :restore))
  end

  @doc """
  This editor goes back to a draft's work, on the rows there are now. Returns the
  addresses of what is made, and where media that is gone since was
  (`Brando.Drafts.Media`). With `beside: true` it is some of it, and what this editor has
  done to the rows since stays.
  """
  def restore(socket, work, opts \\ []) do
    ctx = socket |> EntryRows.context() |> Recovery.naming(work)
    {own, gone} = available(ctx, List.wrap(work["own"]))
    work = %{work | "own" => own}
    author = EntryRows.user_id(socket)
    edits = Recovery.edits(ctx, work, source: :restore, author: if(!opts[:beside], do: author))
    id = %{restore: Ecto.UUID.generate()}
    shared = EntryRows.shared(socket)
    edits = for edit <- edits, do: %{edit | identity: compared(edit, shared, id)}
    socket = socket |> remember_places(ctx, work) |> EntryRows.submit(edits)

    # One that a colleague has just changed isn't made (`Entry.edit/4`)
    now = EntryRows.context(socket).registers
    refused = for edit <- edits, not made?(edit, ctx.registers[edit.key], now[edit.key], id), do: edit.key

    made =
      for %{"address" => address} = operation <- gone ++ own,
          operation in gone or Recovery.key(ctx, operation) not in refused,
          uniq: true,
          do: address

    {socket, made, Enum.map(gone, &location(ctx, &1))}
  end

  # A row goes with all there is in it
  defp compared(%{key: {:member, list, row, _}, value: :absent}, registers, id),
    do: Entry.compared_row(id, list, row, registers)

  defp compared(%{key: key}, registers, id), do: Entry.compared(id, key, registers[key])

  # Or it is as it would be: nothing was to be done
  defp made?(edit, before, now, id) do
    Entry.from?(now, id) or (now && now.value) == edit[:value] or
      (match?({:order, _, _, _}, edit.key) and now[:order] == before[:order])
  end

  @doc """
  What a page did to a list, `{address, value}` as a draft has it, done to the
  rows there are now. `identity` names the input it came from.
  """
  def change(socket, edits, identity) do
    edits = for {address, value} <- edits, do: %RecoveryEdit{address: address, value: value}
    %{rows: work} = EditSession.Recovery.given(edits, nil)
    EntryRows.submit(socket, socket |> EntryRows.context() |> Recovery.edits(work, source: :input, identity: identity))
  end

  defp location(ctx, operation) do
    {:leaf, list, row, column} = Recovery.key(ctx, operation)
    %{schema: schema} = Rows.spec(ctx, list)
    {_, field} = related(schema, column)

    {path, _list} =
      list
      |> Enum.chunk_every(2)
      |> Enum.map_reduce([], fn [name | key], above ->
        key = List.first(key) || row
        {{name, position(ctx, above ++ [name], key) || operation["at"], %{}}, above ++ [name, key]}
      end)

    {path, field}
  end

  defp position(ctx, list, row) do
    at = Enum.find_index(Rows.rows(ctx, list), &(elem(&1, 0) == row))
    at && at + 1
  end

  # What is gone goes on its own, but for a new picture in a gallery: that is
  # nothing without its image or video
  defp available(ctx, own) do
    {own, gone} = Enum.split_with(own, &available?(ctx, &1))
    row = &{&1["list"], &1["row"]}
    pictures = for operation <- gone, picture?(ctx, operation), do: row.(operation)
    added = for %{"op" => "add"} = operation <- own, row.(operation) in pictures, do: row.(operation)
    {Enum.reject(own, &(row.(&1) in added)), gone}
  end

  defp picture?(ctx, operation) do
    {:leaf, list, _, _} = Recovery.key(ctx, operation)
    Rows.spec(ctx, list).schema == Brando.Galleries.GalleryObject
  end

  # A picked asset can be in the trash, or gone, since the copy was made
  defp available?(ctx, %{"op" => "type", "value" => id} = operation) when id not in [nil, ""] do
    with {:leaf, list, _, column} <- Recovery.key(ctx, operation),
         %{schema: schema} = Rows.spec(ctx, list),
         {related, _field} <- related(schema, column),
         {:ok, id} <- Ecto.Type.cast(:id, id) do
      match?(%{deleted_at: nil}, Brando.Repo.get(related, id))
    else
      _ -> true
    end
  end

  defp available?(_, _), do: true

  defp related(schema, column) do
    Enum.find_value(schema.__schema__(:associations), fn name ->
      case schema.__schema__(:association, name) do
        %Ecto.Association.BelongsTo{owner_key: ^column, related: related} -> {related, name}
        _ -> nil
      end
    end)
  end

  @doc """
  A revision, or a whole copy from an earlier release: whole lists, which are
  compared with the stored ones. What the form opened with beside those is
  not in them. The rows in them that this editor has removed are there again.
  """
  def replace(socket, %Changeset{} = changeset) do
    if EntryRows.lists(socket) == %{} do
      socket
    else
      socket = EntryRows.put_state(socket, %{EntryRows.state(socket) | layer: %{}})
      socket |> EntryRows.submit(removed_since(socket, changeset)) |> EntryRows.take_stored(changeset, :restore)
    end
  end

  defp removed_since(socket, changeset) do
    ctx = EntryRows.context(socket)
    author = EntryRows.user_id(socket)

    for {{:order, list, _, _}, rows} <- Rows.snapshot(changeset, EntryRows.lists(socket), ctx.names),
        row <- rows,
        match?(%{value: :absent, operation: %{author_id: ^author}}, ctx.registers[Registers.member(list, row)]),
        do: Changes.undo_removal(ctx, list, row, source: :restore)
  end

  ## Without a row

  @doc """
  What this editor typed in rows that are gone: each with its `:id`, the
  names of the list, row and input as the form shows them, and its value.
  """
  def loose(socket) do
    if EntryRows.lists(socket) == %{} do
      []
    else
      ctx = EntryRows.context(socket)

      ctx
      |> Recovery.loose(EntryRows.user_id(socket))
      |> Enum.reject(&(id(&1) in ctx.state.dismissed))
      |> Enum.sort_by(fn {_, held} -> held.order end)
      |> describe_loose(ctx.state.gone, socket.assigns)
    end
  end

  defp describe_loose([], _, _), do: []

  defp describe_loose(loose, gone, %{schema: schema, form_blueprint: blueprint}) do
    labels = Labels.field_labels(schema, blueprint)

    for {{:leaf, list, row, name}, held} = leaf <- loose,
        do: schema |> describe(labels, list, name, gone[{list, row}], held.value) |> Map.put(:id, id(leaf))
  end

  @doc "A copy's loose values, as `loose/1` describes them."
  def loose_in(%{"own" => own}, schema, blueprint) when is_list(own) do
    labels = Labels.field_labels(schema, blueprint)

    for %{"loose" => true, "list" => list, "name" => name, "value" => value} = operation <- own,
        do: describe(schema, labels, list, name, %{at: operation["at"], label: operation["label"]}, value)
  end

  def loose_in(_, _, _), do: []

  @doc "What the input at `address`, a row's, is called: its list, its row and itself."
  def title(socket, address), do: socket |> describe_at(address, nil) |> DraftPreview.loose_title()

  @doc "What was typed in it, in lines."
  def lines(socket, address, value), do: describe_at(socket, address, value).value

  defp describe_at(%{assigns: %{schema: schema, form_blueprint: blueprint}} = socket, address, value) do
    {:leaf, list, row, name} = EntryRows.register(socket, address)
    place = socket |> EntryRows.context() |> Recovery.place(list, row, EntryRows.user_id(socket))
    describe(schema, Labels.field_labels(schema, blueprint), list, name, place, value)
  end

  @doc "What the row `EntryRows.row/2` gave is called: its list, its place in it and its label."
  def row_title(%{assigns: %{schema: schema, form_blueprint: blueprint}} = socket, %{list: list, row: row}) do
    place = socket |> EntryRows.context() |> Recovery.place(list, row, EntryRows.user_id(socket))
    names = list_title(Labels.field_labels(schema, blueprint), list)
    DraftPreview.row_title(%{list: names, position: place[:at], row: place[:label]})
  end

  defp list_title(labels, list) do
    fields = list |> Enum.take_every(2) |> Enum.map(&to_string/1)
    Enum.map_join(Enum.scan(fields, &"#{&2}/#{&1}"), " › ", &label(labels, &1))
  end

  defp id({key, held}), do: Brando.Drafts.checksum(inspect({key, held.order}))

  defp describe(schema, labels, list, name, place, value) do
    fields = list |> Enum.take_every(2) |> Enum.map(&to_string/1)
    [column | language] = name |> plain() |> Enum.map(&to_string/1)
    field = Enum.join(fields, "/")

    %{
      list: list_title(labels, list),
      position: place[:at],
      row: place[:label],
      input: Enum.join([label(labels, field <> "/" <> column) | language], " · "),
      value: DraftPreview.value(row_schema(schema, fields), column, value)
    }
  end

  defp row_schema(schema, fields) do
    Enum.reduce(fields, schema, fn field, schema ->
      lists = schema.__schema__(:embeds) ++ schema.__schema__(:associations)
      list = Enum.find(lists, &(Atom.to_string(&1) == field))
      (schema.__schema__(:embed, list) || schema.__schema__(:association, list)).related
    end)
  end

  defp plain(name) when is_tuple(name), do: Tuple.to_list(name)
  defp plain(name), do: List.wrap(name)

  # An input for an asset is named by its relation, and writes the key
  defp label(labels, field) do
    relation = String.replace_suffix(field, "_id", "")
    labels[field] || labels[relation] || relation |> String.split("/") |> List.last() |> Phoenix.Naming.humanize()
  end

  @doc "The author has seen it, and lets it go."
  def dismiss(socket, id) do
    ctx = EntryRows.context(socket)
    state = %{ctx.state | dismissed: MapSet.put(ctx.state.dismissed, id)}

    edits =
      for {key, held} = leaf <- Recovery.loose(ctx, EntryRows.user_id(socket)),
          id(leaf) == id,
          do: %{key: key, value: held.initial, initial: held.initial, source: :discard, identity: nil, order: held.order}

    socket |> EntryRows.put_state(state) |> EntryRows.submit(edits)
  end

  defp remember_places(socket, ctx, work) do
    places =
      for %{"op" => "type"} = operation <- work["own"],
          {:leaf, list, row, _} <- [Recovery.key(ctx, operation)],
          into: %{},
          do: {{list, row}, %{at: operation["at"], label: operation["label"]}}

    state = EntryRows.state(socket)
    EntryRows.put_state(socket, %{state | gone: Map.merge(places, state.gone)})
  end
end

defmodule BrandoAdmin.Components.Form.UnsavedRows do
  @moduledoc """
  This editor's own unsaved work in the entry's rows
  (`Rows.Recovery`), where the form keeps it, takes it back and shows what
  has no row any more: recovery copies (`Form.Drafts`), a form LiveView
  recovered after a reconnect, and the notice `Form.LooseRows` draws.
  """

  alias Brando.EditSession.Text
  alias Brando.Translations.Labels
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.Rows.Recovery
  alias Ecto.Changeset

  ## Recovery copies

  @doc """
  The work for a recovery copy, nil for a form without lists. It holds no
  value a copy may not keep, and none of a colleague's.

    * `:entry`: what is stored, when that isn't the form's entry;
    * `:params`: the entry's params as the browser has them now. What it has
      not sent yet is in the copy too, marked `"unsent"`;
    * `:page`: `{params, marker, offline}` from a recovered form, in place of
      what the session holds.

  A value whose row the copy doesn't have is marked `"loose"`.
  """
  def work(socket, opts \\ []) do
    if EntryRows.lists(socket) != %{} do
      ctx = EntryRows.context(socket, Keyword.take(opts, [:entry]))
      user_id = EntryRows.user_id(socket)
      {ctx, edits} = from_browser(ctx, opts[:page], opts[:params], user_id)
      ctx = EntryRows.try_edits(socket, ctx, EntryRows.allowed(socket, ctx, edits))
      work = Recovery.own(ctx, user_id)
      work = %{work | "own" => Enum.filter(work["own"], &storable?(socket, ctx, &1))}
      alone = alone(socket, ctx, work)
      unsent = if opts[:params], do: MapSet.new(edits, & &1.key), else: MapSet.new()
      %{work | "own" => Enum.map(work["own"], &mark(&1, alone, unsent))}
    end
  end

  def pending?(nil), do: false
  def pending?(work), do: work["own"] != []

  defp from_browser(ctx, {params, marker, offline}, _, user_id) do
    ctx = Rows.with_registers(ctx, ctx.state.layer)
    {ctx, Recovery.page_edits(ctx, params, marker, offline, source: :input, user_id: user_id)}
  end

  defp from_browser(ctx, _, params, _) when is_map(params),
    do: {ctx, Changes.event(ctx, params, nil, source: :input, shown: Rows.shown(ctx, Rows.event_rev(params)))}

  defp from_browser(ctx, _, _, _), do: {ctx, []}

  defp storable?(socket, ctx, %{"op" => "type", "value" => value} = operation) do
    case Recovery.key(ctx, operation) do
      nil -> false
      key -> Grants.access(ctx.grants, key) != :private and Text.safe?(key, value, EntryRows.rich(socket))
    end
  end

  defp storable?(_, _, _), do: true

  defp mark(%{"op" => "type"} = operation, alone, unsent) do
    {_, list, row, _} = key = Recovery.key(alone, operation)
    operation = if Recovery.shown?(alone, list, row), do: operation, else: Map.put(operation, "loose", true)
    if MapSet.member?(unsent, key), do: Map.put(operation, "unsent", true), else: operation
  end

  defp mark(operation, _, _), do: operation

  @doc """
  `main`, the entry's params in a copy, with its lists as the stored rows and
  `work` make them. A list that is in neither stays out: what is left of a
  partly saved copy holds only what is still unsaved. `cast` gives the
  params a cast leaves.
  """
  def put_params(socket, main, work, cast, opts \\ [])
  def put_params(_, main, nil, _, _), do: main

  def put_params(socket, main, work, cast, opts) do
    ctx = EntryRows.context(socket, opts)

    names =
      for field <- EntryRows.fields(socket),
          name = Atom.to_string(field),
          is_map_key(main, name) or in?(work, name),
          do: name

    rows = Map.new(Rows.project(alone(socket, ctx, work), :collect), fn {field, rows} -> {to_string(field), rows} end)
    main |> Map.drop(names) |> Map.merge(rows |> cast.() |> Map.take(names))
  end

  defp in?(work, name), do: Enum.any?(work["own"], &(hd(&1["list"]) == name))

  # The stored rows with nobody's work but this
  defp alone(socket, ctx, work) do
    ctx = Rows.with_registers(ctx, ctx.state.layer)
    EntryRows.try_edits(socket, ctx, Recovery.edits(ctx, work, source: :restore))
  end

  @doc "This editor goes back to a copy's work, on the rows there are now."
  def restore(socket, work, opts \\ [author?: true]) do
    ctx = socket |> EntryRows.context() |> Recovery.naming(work)
    work = %{work | "own" => available(ctx, List.wrap(work["own"]))}
    author = if opts[:author?], do: EntryRows.user_id(socket)
    socket |> remember_places(ctx, work) |> EntryRows.submit(Recovery.edits(ctx, work, source: :restore, author: author))
  end

  # A new picture in a gallery is nothing without its image or video
  defp available(ctx, own) do
    {own, gone} = Enum.split_with(own, &available?(ctx, &1))
    row = &{&1["list"], &1["row"]}
    pictures = for operation <- gone, picture?(ctx, operation), do: row.(operation)
    added = for %{"op" => "add"} = operation <- own, row.(operation) in pictures, do: row.(operation)
    Enum.reject(own, &(row.(&1) in added))
  end

  defp picture?(ctx, operation) do
    {:leaf, list, _, _} = Recovery.key(ctx, operation)
    Rows.spec(ctx, list).schema == Brando.Galleries.GalleryObject
  end

  # A picked asset can be in the trash, or gone, since the copy was made
  defp available?(ctx, %{"op" => "type", "value" => id} = operation) when id not in [nil, ""] do
    with {:leaf, list, _, column} <- Recovery.key(ctx, operation),
         %{schema: schema} = Rows.spec(ctx, list),
         related when related != nil <- related(schema, column),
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
        %Ecto.Association.BelongsTo{owner_key: ^column, related: related} -> related
        _ -> nil
      end
    end)
  end

  @doc "What another tab of this editor's had typed and not sent when it handed its copy over."
  def take_unsent(socket, %{"own" => own} = work) do
    case Enum.filter(own, & &1["unsent"]) do
      [] -> socket
      unsent -> restore(socket, %{work | "own" => unsent}, author?: false)
    end
  end

  def take_unsent(socket, _), do: socket

  @doc "The media in what `take_unsent/2` takes from a copy with `payload` that are gone, for the editor to be told of."
  def unsent_media(socket, %{"rows" => %{"own" => own}} = payload) do
    fields = for %{"unsent" => true, "list" => [field | _]} <- own, uniq: true, do: field
    lists = payload["main"] |> Map.merge(payload["transformers"] || %{}) |> Map.take(fields)
    {_, unavailable} = Brando.Drafts.Media.filter(socket.assigns.entry, lists, socket.assigns.form_blueprint.transformers)
    unavailable
  end

  def unsent_media(_, _), do: []

  @doc """
  A revision, or a copy from before copies held work: whole lists, which are
  compared with the stored ones. What the form opened with beside those is
  not in them.
  """
  def replace(socket, %Changeset{} = changeset) do
    if EntryRows.lists(socket) == %{} do
      socket
    else
      socket = EntryRows.put_state(socket, %{EntryRows.state(socket) | layer: %{}})
      EntryRows.take_stored(socket, changeset, :restore)
    end
  end

  ## A recovered form

  @doc "`params` are the entry's as LiveView recovered them, `offline` the paths of the inputs changed while away."
  def recover(socket, params, marker, offline, identity) do
    if EntryRows.lists(socket) == %{} or not is_map(params) do
      socket
    else
      ctx = EntryRows.context(socket)
      used = MapSet.union(ctx.state.used, ctx |> Recovery.page(marker) |> Changes.used(params))
      opts = [source: :input, identity: identity, user_id: EntryRows.user_id(socket)]
      edits = Recovery.page_edits(ctx, params, marker, offline, opts)
      edits = Enum.map(EntryRows.allowed(socket, ctx, edits), &let_go(&1, EntryRows.try_edits(socket, ctx, edits)))
      socket |> EntryRows.put_state(%{ctx.state | used: used}) |> EntryRows.submit(edits)
    end
  end

  # Shared text merges what was typed offline once the input is bound again.
  # An input whose row is gone never is, so its text is taken as it was sent.
  defp let_go(%{key: {:leaf, list, row, _}} = edit, ctx),
    do: if(Recovery.shown?(ctx, list, row), do: edit, else: %{edit | source: :restore})

  defp let_go(edit, _), do: edit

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

  defp id({key, held}), do: Brando.Drafts.checksum(inspect({key, held.order}))

  defp describe(schema, labels, list, name, place, value) do
    fields = list |> Enum.take_every(2) |> Enum.map(&to_string/1)
    [column | language] = name |> plain() |> Enum.map(&to_string/1)
    field = Enum.join(fields, "/")

    %{
      list: Enum.map_join(Enum.scan(fields, &"#{&2}/#{&1}"), " › ", &label(labels, &1)),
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

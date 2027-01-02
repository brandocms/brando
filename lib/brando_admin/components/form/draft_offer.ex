defmodule BrandoAdmin.Components.Form.DraftOffer do
  @moduledoc """
  Unsaved work as its author is offered it: a draft of edits
  (`Brando.Drafts.RecoveryDraft`) or a whole copy from an earlier release
  (`Brando.Drafts.EntryDraft`), without what they may not have now
  (`Form.RecoveryAccess`).

  `:original` is what is stored, for the store to act on. The page sees the
  rest: `:payload` is what it can download.
  """
  use Gettext, backend: Brando.Gettext

  alias Brando.Drafts.RecoveryDraft
  alias Brando.EditSession.Recovery
  alias Brando.EditSession.Text
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.PageInput
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.Drafts
  alias BrandoAdmin.Components.Form.RecoveryAccess
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.TypedInput
  alias BrandoAdmin.Components.Form.UnsavedRows

  @type t :: map()

  @doc """
  `original` as an offer, in a list: empty when nothing of it is for this editor. `same`
  has the addresses of what is there already, and `letters` the drafts of what was typed
  after it in the same places. They are shown, and done with, as one.
  """
  @spec new(Phoenix.LiveView.Socket.t(), struct(), [[String.t()]], [struct()]) :: [t()]
  def new(socket, original, same \\ [], letters \\ [])

  def new(socket, %RecoveryDraft{edits: edits, payload: payload} = draft, same, letters) do
    case permitted_edits(socket, with_letters(edits, letters), payload) do
      {:ok, [_ | _] = allowed} ->
        [
          offer(draft, %{
            kind: :draft,
            edits: allowed,
            same: same,
            letters: letters,
            dismissed_at: if(Enum.all?(letters, & &1.dismissed_at), do: draft.dismissed_at),
            payload: %{"edits" => Enum.map(allowed, &download/1)},
            updated_at: allowed |> Enum.map(& &1.updated_at) |> Enum.max(DateTime),
            attempted_at: nil,
            title: title(for(%{address: ["title"], value: %{"title" => title}} <- allowed, do: title), socket),
            blocks: Enum.count(allowed, &match?(["blocks" | _], &1.address))
          })
        ]

      _ ->
        []
    end
  end

  def new(socket, copy, _same, _letters) do
    case RecoveryAccess.new(socket, copy.payload["main"] || %{}) do
      {:ok, access} ->
        payload = RecoveryAccess.payload(access, copy.payload)

        [
          offer(copy, %{
            kind: :copy,
            payload: payload,
            updated_at: copy.updated_at,
            attempted_at: copy.attempted_at,
            title: title([payload["main"]["title"]], socket),
            blocks: count(payload["blocks"]),
            # Made in a working copy, it has all of that revision: restored here, it
            # would be unsaved work in the entry, for everybody in it
            made_in: get_in(copy.payload, ["working_copy", "revision"]),
            review_only?: is_map(copy.payload["working_copy"])
          })
        ]

      :error ->
        []
    end
  end

  # The newest of `letters` is first
  defp with_letters(edits, letters) do
    later = for draft <- Enum.reverse(letters), edit <- draft.edits, do: edit

    for %{address: address} = edit <- edits do
      for %{address: ^address} = now <- later, reduce: edit do
        edit -> %{edit | value: PageInput.join(edit.value, now.value), updated_at: now.updated_at}
      end
    end
  end

  defp offer(original, attrs) do
    Map.merge(
      %{
        id: original.id,
        original: original,
        dismissed_at: original.dismissed_at,
        # The revision that was open as a working copy, for work that can't go in
        # that any more (`Drafts.keep_apart/2`)
        typed_in: (Map.get(original, :payload) || %{})["typed_in"],
        made_in: nil,
        # Of what this editor typed where a colleague's change stays (`TypedOver`). Of
        # content that was replaced since there is nothing to ask
        over?: (Map.get(original, :payload) || %{})["over"] == true and not Map.get(original, :review_only, false),
        here?: (Map.get(original, :payload) || %{})["here"] == true,
        # Kept apart from what is in the entry (`Drafts.keep_apart/2`), and compared with that
        apart?: apart?(original) and not Map.get(original, :review_only, false),
        same: [],
        letters: [],
        # The content was replaced since, and has other rows by the same ids
        review_only?: Map.get(original, :review_only, false),
        # Whether `:some` or `:all` of it has no place any more, as the review finds it
        stays: nil,
        saved_since: [],
        possibly_saved?: false
      },
      attrs
    )
  end

  defp title(titles, %{assigns: %{entry: entry}}),
    do: Enum.find(titles ++ [Map.get(entry, :title)], &(is_binary(&1) and &1 != ""))

  defp count(%{} = blocks), do: blocks |> Map.values() |> Enum.filter(&is_list/1) |> Enum.map(&length/1) |> Enum.sum()
  defp count(_blocks), do: 0

  defp download(edit), do: %{"address" => edit.address, "value" => edit.value, "changed_at" => edit.updated_at}

  @doc """
  The `edits` this editor may have now, by the form as the work would leave it.
  `:error` when that can't be told. `allowed?` is one of `RecoveryAccess`'s rules.
  """
  @spec permitted_edits(Phoenix.LiveView.Socket.t(), [map()], map() | nil, function()) :: {:ok, [map()]} | :error
  def permitted_edits(socket, edits, payload, allowed? \\ &RecoveryAccess.allowed?/4) do
    params =
      for %{address: [_field | rest], value: value} <- edits,
          length(rest) < 2,
          into: %{},
          do: value |> Map.to_list() |> hd()

    with {:ok, access} <- RecoveryAccess.new(socket, params) do
      actions = List.wrap((payload || %{})["actions"])
      {:ok, Enum.filter(edits, &allowed?.(access, &1.address, &1.value, actions))}
    end
  end

  @doc """
  The edits of `draft` that have nothing the entry doesn't have as it is saved, and the
  rest: a save stored them and ended before it could say so, or a colleague has saved the
  same. Those of a working copy are over its revision, and only a save says so of them.
  What was kept apart from what is there, which can be unsaved, has to be there too.
  """
  @spec split_saved(Phoenix.LiveView.Socket.t(), struct()) :: {[struct()], [struct()]}
  def split_saved(%{assigns: %{entry: %{id: id}}}, %{review_only: review_only?, edits: edits})
      when is_nil(id) or review_only?,
      do: {[], edits}

  def split_saved(socket, %{copy_id: copy, edits: edits, payload: payload} = draft) do
    looked_at = if copy, do: Enum.filter(edits, & &1.possibly_saved), else: edits
    saved = saved_blocks(socket, looked_at) ++ UnsavedRows.saved(socket, looked_at, payload)
    saved = Enum.filter(looked_at, &(&1.address in saved or field_saved?(socket, &1)))
    saved = if apart?(draft), do: here(socket, saved, payload), else: saved
    {saved, edits -- saved}
  end

  @doc "Whether the draft is of what was kept apart from the entry (`Drafts.keep_apart/2`)."
  @spec apart?(struct()) :: boolean()
  def apart?(draft), do: match?(%{payload: %{"apart" => true}}, draft)

  # What of `edits` the entry has as this form has it, with everybody's unsaved work
  defp here(socket, edits, payload) do
    in_rows = UnsavedRows.here(socket, edits, payload)

    in_blocks =
      for {field, values, rows} <- block_work(socket, edits),
          %{} = state <- [SharedText.block_state(socket, String.to_existing_atom(field))],
          uid <- Map.keys(values) -- Map.keys(BlockField.Recovery.left_of(values, rows, state, nil)),
          do: ["blocks", field, uid]

    Enum.filter(edits, fn
      %{address: [kind | _] = address} when kind in ["rows", "blocks"] -> address in in_rows or address in in_blocks
      edit -> SharedText.holds?(socket, edit.address, edited_value(edit))
    end)
  end

  # The draft can have it as its input did, a toggle's as a text
  defp field_saved?(%{assigns: %{entry: entry}}, %{address: address} = edit) do
    case saved_value(entry, address) do
      {:ok, saved} ->
        value = edited_value(edit)
        Recovery.checksum(saved) == Recovery.checksum(value) or TypedInput.shows?(saved, value)

      :error ->
        false
    end
  end

  defp saved_blocks(socket, edits) do
    for {field, values, rows} <- block_work(socket, edits),
        uid <- BlockField.Recovery.saved(values, rows),
        do: ["blocks", field, uid]
  end

  # All of a field's at once: a block can be in one that another edit is of
  defp block_work(%{assigns: %{entry: %schema{} = entry}}, edits) do
    for {field, edits} <- edits |> Enum.filter(&(hd(&1.address) == "blocks")) |> Enum.group_by(&Enum.at(&1.address, 1)),
        rows = Map.get(entry, block_assoc(schema, field)),
        is_list(rows),
        do: {field, for(%{address: ["blocks", _field, uid], value: value} <- edits, into: %{}, do: {uid, value}), rows}
  end

  defp edited_value(%{address: [field], value: value}), do: value[field]
  defp edited_value(%{address: [field, language], value: value}), do: (value[field] || %{})[language]

  # An error for the address of a row or a block: they are compared elsewhere
  defp saved_value(%schema{} = entry, address) do
    fields = schema.__schema__(:fields) ++ schema.__schema__(:virtual_fields)

    case {Enum.find(fields, &(to_string(&1) == hd(address))), address} do
      {nil, _} -> :error
      {field, [_]} -> {:ok, Text.stored(entry, field)}
      {field, [_, language]} -> {:ok, Text.stored(entry, {field, language})}
      _ -> :error
    end
  end

  @doc "Whether the field at the address of `edit` is saved with another value than the edit was made over."
  @spec saved_since?(struct(), struct()) :: boolean()
  def saved_since?(entry, %{address: address, base: base}) do
    case saved_value(entry, address) do
      {:ok, saved} -> base != nil and Recovery.checksum(saved) != base
      :error -> false
    end
  end

  ## Beside the saved entry

  @doc """
  The offer beside `entry`, the entry as it is saved now. What was kept apart from what
  is there is beside that, as the form has it.
  """
  @spec review(Phoenix.LiveView.Socket.t(), t(), struct()) :: {:ok, %{offer: t(), preview: list()}} | :error
  def review(%{assigns: assigns}, %{kind: :copy} = offer, entry) do
    %{schema: schema, form_blueprint: blueprint, current_user: user} = assigns
    saved = Drafts.saved_payload(schema, blueprint, entry, user)
    {:ok, %{offer: offer, preview: DraftPreview.comparisons(saved, offer.payload, schema: schema, blueprint: blueprint)}}
  rescue
    _ -> :error
  end

  def review(%{assigns: assigns} = socket, %{kind: :draft, original: draft} = offer, entry) do
    %{schema: schema, form_blueprint: blueprint, current_user: user} = assigns
    given = Recovery.given(offer.edits, draft.payload)
    {saved, read_at} = beside(socket, offer, entry, Map.keys(given.blocks))
    main = Enum.reduce(given.fields, saved["main"], &put_field/2)
    rows = UnsavedRows.marked(socket, given.rows, read_at)
    cast = &Drafts.main_params(schema, blueprint, schema.changeset(entry, &1, user))
    main = UnsavedRows.put_params(socket, main, rows, cast, read_at)

    {blocks, gone, made?} =
      Enum.reduce(given.blocks, {saved["blocks"], [], false}, fn {field, edits}, {blocks, gone, made?} ->
        {snapshot, left, ops} = blocks(schema, entry, field, edits, user, block_state(socket, offer, entry, field))
        {Map.put(blocks, field, snapshot), gone ++ left, made? or ops != []}
      end)

    preview =
      DraftPreview.comparisons(saved, %{saved | "main" => main, "blocks" => blocks}, schema: schema, blueprint: blueprint)

    loose = UnsavedRows.loose_in(rows, schema, blueprint)
    in_rows? = Enum.any?(List.wrap(rows["own"]), &(!&1["loose"] and &1["name"] != "creator_id"))
    goes_back? = given.fields != [] or in_rows? or made?

    offer = %{
      offer
      | stays: if(loose ++ gone != [], do: if(goes_back?, do: :some, else: :all)),
        saved_since: saved_since(entry, offer.edits, schema, blueprint),
        possibly_saved?: Enum.any?(offer.edits, & &1.possibly_saved)
    }

    rest = DraftPreview.loose(loose) ++ DraftPreview.gone_blocks(gone)
    {:ok, %{offer: offer, preview: preview ++ rest}}
  rescue
    _ -> :error
  end

  # What the offer is compared with, and where the rows of that are read
  defp beside(%{assigns: assigns} = socket, %{apart?: true} = offer, entry, fields) do
    %{schema: schema, form_blueprint: blueprint, current_user: user, form: form} = assigns
    saved = Drafts.saved_payload(schema, blueprint, entry, user)

    blocks =
      for field <- fields, into: saved["blocks"] do
        {rows, module} = block_rows(schema, entry, field)
        {field, socket |> block_state(offer, entry, field) |> Settlement.snapshot(rows, module, user.id)}
      end

    {%{saved | "main" => Drafts.main_params(schema, blueprint, form.source), "blocks" => blocks}, []}
  end

  defp beside(%{assigns: assigns}, _offer, entry, _fields) do
    %{schema: schema, form_blueprint: blueprint, current_user: user} = assigns
    {Drafts.saved_payload(schema, blueprint, entry, user), [entry: entry]}
  end

  defp block_state(socket, offer, %{__struct__: schema} = entry, field) do
    unsaved = if offer.apart?, do: SharedText.block_state(socket, String.to_existing_atom(field))
    unsaved || schema |> block_rows(entry, field) |> elem(0) |> Ops.from_entry_blocks()
  end

  defp put_field({_address, field, nil, value}, main), do: Map.put(main, field, value)

  defp put_field({_address, field, language, value}, main) do
    languages = if is_map(main[field]), do: main[field], else: %{}
    Map.put(main, field, Map.put(languages, language, value))
  end

  defp block_rows(schema, entry, field) do
    assoc = block_assoc(schema, field)
    {Map.get(entry, assoc) || [], schema.__schema__(:association, assoc).queryable}
  end

  defp blocks(schema, entry, field, edits, user, state) do
    {rows, module} = block_rows(schema, entry, field)
    values = Map.new(edits, fn {uid, edit} -> {uid, edit.value} end)

    {ops, refused} = BlockField.Recovery.restore(values, rows, state)

    state =
      Enum.reduce(ops, state, fn {_uid, op}, state ->
        {:ok, state} = Ops.apply_op(state, op)
        state
      end)

    # What is on a block that is there is in its preview, but for the parts
    # that have no place in it
    {Settlement.snapshot(state, rows, module, user.id), Enum.map(refused, &values[&1]), ops}
  end

  defp block_assoc(schema, field), do: Enum.find(schema.__schema__(:associations), &(to_string(&1) == "entry_#{field}"))

  defp saved_since(entry, edits, schema, blueprint) do
    labels = Brando.Translations.Labels.field_labels(schema, blueprint)
    for edit <- edits, saved_since?(entry, edit), uniq: true, do: field_label(labels, hd(edit.address))
  end

  ## Labels

  @doc "Where a selection of media that is gone was: `Brando.Drafts.Media`'s location, or a field of the entry's."
  def asset_location(labels, {path, field}), do: DraftPreview.media_location(path, field, labels)
  def asset_location(labels, field), do: {field, field_label(labels, field)}

  defp field_label(labels, field), do: Map.get(labels, to_string(field)) || default_label(to_string(field))

  # The Meta drawer's image, when the form has no input of its own for it
  defp default_label("meta_image"), do: gettext("Meta image")
  defp default_label(field), do: Phoenix.Naming.humanize(field)
end

defmodule BrandoAdmin.Components.Form.TypedOver do
  @moduledoc """
  What this editor typed where a colleague's change stays (`Drafts.keep_apart/2`,
  `Drafts.keep_late/2`), as the notice above the form tells of it: for each edit of
  the draft what it is called, whose the last change there is, and where to go for it.
  There is nothing to tell of an edit while both have come to the same. One that this
  editor has changed again is settled (`settled/2`, `unsettled/3`). The form knows its
  fields and rows, and a block field its blocks (`in_blocks/4`).

  The notice names these, the review shows them, and what the editor answers is about
  them alone, as they were then (`print/1`). What they put in the place of a colleague's
  goes in the place of just that: `:there` goes along to where the session takes it
  (`in_place/2`), and is told again from what it is compared with there.
  """
  use Gettext, backend: Brando.Gettext

  alias Brando.Translations.Labels
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.TypedInput
  alias BrandoAdmin.Components.Form.UnsavedRows

  @typedoc """
  `:by` is an account, and nil when it isn't known, or is of several. `:place` is where
  a block is, as the review of a draft says it. `:there` tells what is there from
  something else: of a row or a block that was taken out all that is in it. `:at` is the
  parts of a block it is of, whose address is the block's.
  """
  @type item :: %{
          optional(:at) => [list()],
          address: [String.t()],
          label: String.t(),
          place: String.t() | nil,
          by: term(),
          there: String.t(),
          to: %{uid: String.t()} | %{name: String.t(), row: String.t() | nil}
        }

  @doc "What a page calls the edit at `address`."
  def key(address), do: Enum.join(address, "/")

  @doc "What tells `items`, and what was beside each, from any others."
  @spec print([map()]) :: String.t()
  def print(items) do
    items = for item <- items, do: {item.offer, item.address, item.there}
    items |> :erlang.term_to_binary([:deterministic]) |> Base.encode64() |> Brando.Drafts.checksum()
  end

  @doc "Which of `items` have in their place what stood there when their editor was `asked`, by address."
  @spec in_place([item()], %{optional(term()) => String.t()}) :: [term()]
  def in_place(items, asked), do: for(%{address: address, there: there} <- items, asked[address] == there, do: address)

  @doc "The edits in the entry's fields and rows."
  @spec in_fields(Phoenix.LiveView.Socket.t(), [map()]) :: [item()]
  def in_fields(socket, edits), do: rows_out(socket, edits) ++ in_inputs(socket, edits)

  # A row this editor took out, where a colleague has worked in it
  defp rows_out(%{assigns: %{singular: singular}} = socket, edits) do
    for %{address: ["rows", "member" | path] = address, value: %{"op" => "remove"}} <- edits,
        row = EntryRows.row(socket, address) do
      by = if match?([_], row.authors), do: hd(row.authors)
      there = checksum(row.values)
      to = %{name: "#{singular}#{lists(Enum.drop(path, -1))}", row: List.last(path)}
      %{address: address, label: UnsavedRows.row_title(socket, row), place: nil, by: by, there: there, to: to}
    end
  end

  # The same value typed and stored
  defp checksum(value), do: value |> TypedInput.displayed() |> Brando.EditSession.Recovery.checksum()

  defp lists(rows), do: rows |> Enum.take_every(2) |> Enum.map_join(&"[#{&1}][]")

  defp in_inputs(%{assigns: %{schema: schema, form_blueprint: blueprint, current_user: user}} = socket, edits) do
    labels = Labels.field_labels(schema, blueprint)

    for {%{address: address} = edit, module} <- asked_of(socket, edits),
        not again?(socket, module, address) and not module.holds?(socket, address, typed(edit)) do
      by = with id when id == user.id <- module.author(socket, address), do: nil
      there = checksum(module.value(socket, address))

      %{
        address: address,
        label: label(socket, address, labels),
        place: nil,
        by: by,
        there: there,
        to: input(socket, address)
      }
    end
  end

  @doc "Those of them that this editor has changed again since: what they typed before says nothing any more."
  @spec settled(Phoenix.LiveView.Socket.t(), [map()]) :: [map()]
  def settled(socket, edits),
    do: for({edit, module} <- asked_of(socket, edits), again?(socket, module, edit.address), do: edit)

  # Of a value with several parts, such as each day's hours, it can have been another
  defp again?(%{assigns: %{current_user: user}} = socket, module, address) do
    value = module.value(socket, address)
    module.author(socket, address) == user.id and not is_map(value) and not is_list(value)
  end

  defp asked_of(socket, edits) do
    for %{address: [first | _] = address} = edit <- edits,
        first != "blocks",
        first != "rows" or (match?(["rows", "leaf" | _], address) and EntryRows.register(socket, address) != nil),
        do: {edit, if(first == "rows", do: EntryRows, else: SharedText)}
  end

  @doc "What `edit`, of one input, has for it. A language's value is one further in."
  def typed(%{address: address, value: value}) do
    [value] = Map.values(value)
    {_rows, column} = column(address)
    if match?([_column, _language], column), do: value |> Map.values() |> hd(), else: value
  end

  # The lists and rows an address is in, and its input there
  defp column(["rows", "leaf" | path]), do: Enum.split(path, if(rem(length(path), 2) == 1, do: -1, else: -2))
  defp column(address), do: {[], address}

  defp label(socket, ["rows" | _] = address, _labels), do: UnsavedRows.title(socket, address)
  defp label(_socket, [field], labels), do: field_label(labels, field)
  defp label(_socket, [field, language], labels), do: "#{field_label(labels, field)} · #{String.upcase(language)}"

  defp field_label(labels, field), do: labels[field] || Phoenix.Naming.humanize(field)

  # Its name, but for where its rows are among the others, and the row
  defp input(%{assigns: %{singular: singular}}, address) do
    {rows, column} = column(address)
    %{name: "#{singular}#{lists(rows)}#{Enum.map_join(column, &"[#{&1}]")}", row: List.last(rows)}
  end

  @doc "The edits in the blocks of one field, `values` by uid, on its `rows` as `now` has them."
  @spec in_blocks(%{optional(Ops.uid()) => map()}, [struct()], Ops.t(), term()) :: [item()]
  def in_blocks(values, rows, %Ops{} = now, user_id) do
    left = Recovery.left_of(values, rows, now, nil)
    shown = Recovery.shown(now, rows, Map.keys(left))

    for {uid, value} <- left,
        at = Enum.flat_map(value["fields"] || [], &parts/1),
        # A block that was taken out goes with those in it
        with_it = if(value["removed"], do: Ops.descendants(now, uid), else: []),
        authors = Enum.flat_map([uid | with_it], &(now |> Ops.marks(&1) |> Authors.from_block() |> authors(at))),
        authors == [] or Enum.any?(authors, &(&1 != [user_id])) do
      others = authors |> List.flatten() |> Enum.uniq() |> List.delete(user_id)
      by = if match?([_], others), do: hd(others)
      label = block_label(values[uid], at, shown[uid])
      there = checksum(there({uid, value, at, with_it}, now, rows, shown[uid]))
      %{address: uid, at: at, label: label, place: place(now, uid), by: by, there: there, to: %{uid: uid}}
    end
  end

  defp there({uid, value, at, with_it}, now, rows, shown) do
    parts = for part <- at, {:ok, value} <- [Ops.fetch_part(shown, part)], do: value

    whole =
      if value["removed"],
        do: for({uid, block} <- Recovery.shown(now, rows, [uid | with_it]), do: [uid, now.parents[uid], block])

    [parts, if(value["place"], do: [now.parents[uid] | siblings(now, uid)]), Enum.sort(List.wrap(whole))]
  end

  defp siblings(now, uid),
    do: if(parent = now.parents[uid], do: Map.get(now.child_order, parent, []), else: now.order)

  @doc "What was typed in an edit, in lines. The order of a list, or a row or a block that was taken out, has none."
  @spec lines(Phoenix.LiveView.Socket.t(), map()) :: [map()]
  def lines(_socket, %{address: ["blocks" | _], value: value}) do
    value = Map.replace_lazy(value, "fields", fn fields -> Enum.reject(fields, &is_map_key(&1, "was")) end)
    for %{after: lines} <- DraftPreview.gone_blocks([value]), line <- lines, line[:type] != :heading, do: line
  end

  def lines(socket, %{address: ["rows", "leaf" | _] = address} = edit),
    do: UnsavedRows.lines(socket, address, typed(edit))

  def lines(_socket, %{address: ["rows" | _]}), do: []

  def lines(%{assigns: %{schema: schema}}, %{address: [field | _]} = edit),
    do: DraftPreview.value(schema, field, typed(edit))

  @doc "What an edit has beside a later one of the same address: the other parts of a block, nil when there are none."
  @spec beside(map(), map()) :: map() | nil
  def beside(%{"fields" => fields} = value, %{} = later) do
    at = for field <- later["fields"] || [], do: field["at"]
    unless_empty(%{value | "fields" => Enum.reject(fields, &(&1["at"] in at))})
  end

  def beside(_value, _later), do: nil

  defp unless_empty(value) do
    empty = if value["fields"] in [nil, []], do: ["fields"], else: []
    if Map.drop(value, ["module" | empty]) != %{}, do: value
  end

  @doc "The work in a block without what this editor has changed again since, nil when that is all of it."
  @spec unsettled(map(), Ops.uid(), Ops.t(), term()) :: map() | nil
  def unsettled(value, uid, %Ops{} = now, user_id) do
    marks = now |> Ops.marks(uid) |> Authors.from_block()
    own? = fn part -> match?([%{author_id: ^user_id} | _], marks[part]) end

    # Another row of a list can have been
    again? = fn %{"at" => at} = field ->
      at = Recovery.load_address(at)
      not is_map_key(field, "was") and Enum.any?(1..length(at), &own?.(Enum.take(at, &1)))
    end

    value = Map.replace_lazy(value, "fields", &Enum.reject(&1, again?))
    unless_empty(if own?.(:place), do: Map.delete(value, "place"), else: value)
  end

  # Of a list that is the rows that were taken out, when some were
  defp parts(%{"at" => at} = field) do
    {key, above} = at |> Recovery.load_address() |> List.pop_at(-1)
    out = for row <- field["was"] || [], not Enum.any?(field["value"], &Ops.same_row?(&1, row, key)), do: row
    if out == [], do: [above ++ [key]], else: for(row <- out, do: above ++ [{key, Ops.row_key(row, key)}])
  end

  @doc "Where the block `uid` is, by the one at the top of it."
  @spec place(Ops.t(), Ops.uid()) :: String.t() | nil
  def place(%Ops{} = now, uid) do
    index = Enum.find_index(now.order, &(&1 == Ops.root_of(now, uid)))
    index && gettext("Block %{number}", number: index + 1)
  end

  # Who has changed something last in each part, or in the block when it is all of that
  defp authors(marks, []), do: for({_part, [%{author_id: id} | _]} <- marks, do: [id])

  defp authors(marks, at) do
    for part <- at do
      for {address, [%{author_id: id} | _]} <- marks,
          is_list(address) and (List.starts_with?(address, part) or List.starts_with?(part, address)),
          uniq: true,
          do: id
    end
  end

  defp block_label(value, at, shown) do
    module = DraftPreview.module_name(value["module"] || %{}) || gettext("Block")
    part = if match?([_], at), do: part_label(hd(at), shown)
    Enum.join([module | List.wrap(part)], " › ")
  end

  defp part_label([{key, _name} = row | _below], shown) do
    case Ops.fetch_part(shown || %{}, [row]) do
      {:ok, row} -> DraftPreview.row_name(key, row)
      :error -> nil
    end
  end

  defp part_label([key | _below], _shown), do: Phoenix.Naming.humanize(key)
end

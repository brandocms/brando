defmodule BrandoAdmin.Components.Form.BlockField.Behind do
  @moduledoc """
  What a page that is behind still shows in the inputs of a block.

  A block's form posts all of its inputs. The one an event names (`_target`) has what its
  editor put there. Another can have what it showed before the server changed it: the page
  had not drawn that yet, or leaves the input alone while it has the focus. That is no
  edit, however late it comes.

  So a block keeps, for each input, what it showed before every change of the form that
  its own page didn't post: a colleague's, an undo, a restore, a save, a picked image
  (`note/3`). An input that has one of those, and isn't the one the event names, gets what
  the block has now (`catch_up/4`). So does a list that has the rows, in the order, that it
  had then.

  The form of an entry's rows posts the revision it was drawn at, and is compared with
  what was shown at that one and since (`Form.Rows.Changes`). A block's posts none: there
  is nothing to tell which of the values its page has come to.

  What is kept is a print of each value, by the names of the rows (`Ops.identity/2`). It is the
  latest 100 for each input: a page that is further behind has what it shows taken for
  an edit. The prints of a row go when the row does, and a block's with its form.

  The rows of a block's own lists, a gallery's pictures and its captions come here as if
  the page had seen the ones there are (`Block.PostedList`): which row is which is told by
  a name that lasts. The order that is kept here (`{:order, names}`) is for the rows that
  have none but what is typed in them, such as the parameters of an HTML block: a page
  that is behind in one's key shows a row that was never there.
  """

  alias BrandoAdmin.Components.Form.BlockField.Ops

  @kept 100
  @metas "identifier_metas"
  @captions "gallery_object_overrides"
  @none {[], %{}}
  @settled ~w(refs vars table_rows block_identifiers gallery_objects gallery_object_overrides)

  @typedoc "The prints of a value, the newest first, and what is kept for the values in it"
  @type t :: {[term()], %{optional(term()) => t()}}

  @doc "`behind` for a form that had `before` and gets `now`, as `Ops.snapshot_params/1` has them."
  @spec note(t() | nil, map(), map()) :: t()
  def note(behind, before, now), do: note(behind || @none, {:ok, before}, {:ok, now}, nil)

  defp note(behind, same, same, _at), do: behind

  # The page has an empty input for each value an entry of a selection could have
  defp note(behind, unset, {:ok, %{}} = now, @metas) when unset in [:error, {:ok, nil}],
    do: note(behind, {:ok, %{}}, now, @metas)

  defp note({prints, inside}, before, now, at) do
    case {parts(before, at), parts(now, at)} do
      {{:map, before}, {:map, now}} ->
        {prints, note_parts(inside, before, now, Map.keys(Map.merge(before, now)), at)}

      {{:rows, had, before}, {:rows, has, now}} ->
        prints = if had == has or at in @settled, do: prints, else: remember(prints, {:order, had})
        # So it has for the caption of a picture without one
        before = if at == @captions, do: Map.merge(Map.new(now, &empty/1), before), else: before
        {prints, inside |> Map.take(has) |> note_parts(before, now, Enum.filter(has, &is_map_key(before, &1)), :rows)}

      _ ->
        {remember(prints, value(before, at)), %{}}
    end
  end

  defp note_parts(inside, before, now, names, at) do
    for name <- names, was = Map.fetch(before, name), is = Map.fetch(now, name), was != is, reduce: inside do
      inside -> Map.put(inside, name, inside |> Map.get(name, @none) |> note(was, is, within(at, name)))
    end
  end

  defp empty({name, caption}), do: {name, Ops.empty_caption(caption)}

  defp remember(prints, value) do
    print = print(value)
    Enum.take([print | List.delete(prints, print)], @kept)
  end

  @doc """
  What an event posted, `now`, in a block that had `before`: with what the block has in
  the inputs the page is behind in. `target` is the input the event names.
  """
  @spec catch_up(map(), map(), t() | nil, [String.t()] | nil) :: map()
  def catch_up(now, _before, nil, _target), do: now

  def catch_up(now, before, behind, target) do
    {:ok, now} = caught_up({:ok, now}, {:ok, before}, behind, target, nil)
    now
  end

  defp caught_up(same, same, _behind, _target, _at), do: same

  defp caught_up({:ok, %{}} = now, unset, behind, target, @metas) when unset in [:error, {:ok, nil}],
    do: caught_up(now, {:ok, %{}}, behind, target, @metas)

  defp caught_up(now, before, {prints, inside}, target, at) do
    case {parts(now, at), parts(before, at)} do
      {{:map, posted}, {:map, known}} ->
        {:ok, caught_up_map(elem(now, 1), {posted, known}, inside, target, at)}

      {{:rows, has, _}, {:rows, had, known}} ->
        rows = has |> Enum.zip(elem(now, 1)) |> caught_up_rows(known, inside, target) |> Map.new()
        {:ok, for(name <- in_order(has, had, prints, target), do: rows[name] || known[name])}

      _ ->
        if target == nil and print(value(now, at)) in prints, do: before, else: now
    end
  end

  defp caught_up_map(map, {posted, known}, inside, target, at) do
    for {name, behind} <- inside, not made?(name, target, posted), reduce: map do
      map ->
        case caught_up(Map.fetch(posted, name), Map.fetch(known, name), behind, step(target, name), within(at, name)) do
          {:ok, value} -> Map.put(map, name, value)
          :error -> Map.delete(map, name)
        end
    end
  end

  defp caught_up_rows(rows, known, inside, target) do
    for {{name, row}, index} <- Enum.with_index(rows) do
      {:ok, row} = caught_up({:ok, row}, Map.fetch(known, name), inside[name] || @none, step(target, "#{index}"), :row)
      {name, row}
    end
  end

  # The rows there are, when the page has the ones there were
  defp in_order(has, had, prints, target),
    do: if(print({:order, has}) in prints and not orders?(target, has), do: had, else: has)

  # Whether the event is about the rows there are: it moves them, takes some out, or names
  # the input that has a row's name
  defp orders?(target, _names) when target in [:moved, []], do: true
  defp orders?([_row, input], names), do: List.keymember?(names, input, 0)
  defp orders?(_target, _names), do: false

  # `at` is the key a value is under, or `:row`. A row's number says what its place does.
  defp parts({:ok, %{} = map}, at) when not is_struct(map),
    do: {:map, if(at == :row, do: Map.delete(map, "sequence"), else: map)}

  defp parts({:ok, rows}, key) when is_list(rows) do
    names = Enum.map(rows, &Ops.row_key(&1, key))
    if :none in names or names != Enum.uniq(names), do: :value, else: {:rows, names, Map.new(Enum.zip(names, rows))}
  end

  defp parts(_value, _at), do: :value

  defp within(:rows, _name), do: :row
  defp within(@metas, _name), do: @metas
  defp within(_at, name), do: name

  # What the cast of the named input makes of another is its editor's too: a link that is
  # switched to a URL lets go of its entry (`Brando.Content.Block`), and the caption of a
  # picture says whether it is used. Which use of an image it is of is the form's to say.
  defp made?("identifier_id", ["link_type" | _], %{"link_type" => type}), do: to_string(type) == "url"
  defp made?("use_default_" <> field, [named | _], _posted), do: named == field
  defp made?("placement", _target, _posted), do: true
  defp made?(_name, _target, _posted), do: false

  # What is left of the way to the input the event names, once in `name`. The inputs that
  # move the rows of a list and take them out are beside it.
  defp step([name | rest], name), do: rest

  defp step([input | _rest], name) when is_binary(name) do
    row = String.trim_trailing(name, "s")
    if input in ["sort_#{row}_ids", "drop_#{row}_ids"], do: :moved
  end

  defp step(_target, _name), do: nil

  # A value nobody has set is an empty input, or a toggle that is off
  defp value(unset, @metas) when unset in [:error, {:ok, nil}, {:ok, ""}, {:ok, "false"}], do: :unset
  defp value(value, _at), do: value

  defp print(value), do: :erlang.phash2(value, 4_294_967_296)
end

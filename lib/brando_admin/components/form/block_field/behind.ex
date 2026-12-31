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

  What is kept is a print of each value, by the names rows have through a save. It is the
  latest 100 for each input: a page that is further behind has what it shows taken for
  an edit. The prints of a row go when the row does, and a block's with its form.
  """

  alias BrandoAdmin.Components.Form.BlockField.Ops

  @kept 100
  @metas "identifier_metas"
  @none {[], %{}}
  @orders_gallery ~w(sort_gallery_object_ids drop_gallery_object_ids)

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
        prints = if had == has, do: prints, else: remember(prints, {:order, had})
        {prints, inside |> Map.take(has) |> note_parts(before, now, had -- (had -- has), :rows)}

      _ ->
        {remember(prints, value(before, at)), %{}}
    end
  end

  defp note_parts(inside, before, now, names, at) do
    for name <- names, was = Map.fetch(before, name), is = Map.fetch(now, name), was != is, reduce: inside do
      inside -> Map.put(inside, name, inside |> Map.get(name, @none) |> note(was, is, within(at, name)))
    end
  end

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
        {:ok, now |> elem(1) |> caught_up_map({posted, known}, inside, target, at) |> follow_selection(posted, known)}

      {{:rows, has, _}, {:rows, had, known}} ->
        rows = caught_up_rows(Enum.zip(has, elem(now, 1)), known, inside, target)
        behind? = has != had and not orders?(target, has) and print({:order, has}) in prints
        {:ok, if(behind?, do: in_place(rows, had, known), else: Enum.map(rows, &elem(&1, 1)))}

      _ ->
        if target in [nil, :placed] and print(value(now, at)) in prints, do: before, else: now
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

  # Whether the event is about the rows there are: it moves them, takes some out, or names
  # the input that has a row's name
  defp orders?(target, _names) when target in [:moved, []], do: true
  defp orders?([_row, input], names), do: List.keymember?(names, input, 0)
  defp orders?(_target, _names), do: false

  # The rows there are, with what the page has in them
  defp in_place(rows, names, known) do
    rows = Map.new(rows)

    for name <- names do
      case {rows[name], known[name]} do
        {nil, row} -> row
        {row, %{"sequence" => sequence}} -> Map.put(row, "sequence", sequence)
        {row, _known} -> row
      end
    end
  end

  # An entry's metas are posted with it. Those of one the page didn't have are not gone,
  # and those of one that was taken out are.
  defp follow_selection(%{"block_identifiers" => selection} = block, posted, %{@metas => there})
       when selection != :erlang.map_get("block_identifiers", posted) do
    metas = block[@metas] || %{}
    Map.put(block, @metas, there && Map.new(there, fn {entry, values} -> {entry, Map.get(metas, entry, values)} end))
  end

  defp follow_selection(block, _posted, _known), do: block

  # `at` is the key a value is under, or `:row`. A row's number says what its place does.
  defp parts({:ok, %{} = map}, at) when not is_struct(map),
    do: {:map, if(at == :row, do: Map.delete(map, "sequence"), else: map)}

  defp parts({:ok, rows}, key) when is_list(rows) do
    names = Enum.map(rows, &Ops.lasting_name(&1, key))
    alike = names -- Enum.uniq(names)
    names = for {row, name} <- Enum.zip(rows, names), do: if(name in alike, do: Ops.identity(row, key), else: name)
    if :none in names or names != Enum.uniq(names), do: :value, else: {:rows, names, Map.new(Enum.zip(names, rows))}
  end

  defp parts(_value, _at), do: :value

  defp within(:rows, _name), do: :row
  defp within(@metas, _name), do: @metas
  defp within(_at, name), do: name

  # What the cast of the named input makes of another is its editor's too: a link that is
  # switched to a URL lets go of its entry (`Brando.Content.Block`), the caption of a
  # picture says whether it is used, and which use of an image it is of goes by the order
  # of the pictures (`GalleryObjectOverride`).
  defp made?("identifier_id", ["link_type" | _], %{"link_type" => type}), do: to_string(type) == "url"
  defp made?("use_default_" <> field, [named | _], _posted), do: named == field
  defp made?("placement", :placed, _posted), do: true
  defp made?(_name, _target, _posted), do: false

  # What is left of the way to the input the event names, once in `name`. The inputs that
  # move the rows of a list and take them out are beside it, and a gallery's captions too.
  defp step([name | rest], name), do: rest
  defp step(["gallery", input], "data") when input in @orders_gallery, do: :placed
  defp step(:placed, _name), do: :placed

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

defmodule Brando.EditSession.RowsTest do
  # The rows of a list in the session's reducer: which rows there are, their
  # order and their inputs, without a form. The outcomes are written down
  # here, never computed with the module under test.
  use ExUnit.Case, async: true

  alias Brando.EditSession
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Rows
  alias Brando.EditSession.Text
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleQuote

  @quotes [:quotes]
  @alice %{user_id: 20, form: :main}
  @bob %{user_id: 21, form: :details}

  # `seen`: the rows the editor has on screen, in order
  defp insert(row, anchor, seen, stored \\ nil, list \\ @quotes) do
    [
      %{key: Rows.member(list, row), value: :present, initial: :absent, source: :action, identity: nil},
      %{
        key: Rows.order(list),
        place: {row, anchor},
        base: seen,
        initial: stored || Enum.filter(seen, &String.starts_with?(&1, "id-")),
        source: :action,
        identity: nil
      }
    ]
  end

  defp move(row, anchor, seen, stored \\ nil),
    do: row |> insert(anchor, seen, stored) |> tl() |> Enum.map(&Map.put(&1, :move?, true))

  defp remove(row, stored? \\ true) do
    initial = if stored?, do: :present, else: :absent
    [%{key: Rows.member(@quotes, row), value: :absent, initial: initial, source: :action, identity: nil}]
  end

  defp undo(row) do
    edit = %{key: Rows.member(@quotes, row), value: :present, initial: :present, source: :action, identity: nil}
    [Map.put(edit, :undo?, true)]
  end

  defp type(row, value, opts \\ []) do
    [
      %{
        key: Rows.leaf(opts[:list] || @quotes, row, opts[:name] || :text),
        value: value,
        initial: opts[:initial],
        source: opts[:source] || :input,
        identity: opts[:identity]
      }
    ]
  end

  defp edit(text, edits, client \\ @alice) do
    {_, _, text} = Entry.edit(text, edits, client, 1)
    text
  end

  defp entry(rows), do: %Article{quotes: for({id, text} <- rows, do: %ArticleQuote{id: id, text: text})}

  # What an editor whose form loaded `entry` sees: `{row, text}` in order
  defp shown(text, entry, list \\ @quotes) do
    registers = Entry.project(text)
    read = Rows.read(entry, registers)
    stored = Rows.stored_rows(entry, list, read.names)
    present? = fn {row, _} -> not match?(%{value: :absent}, registers[Rows.member(list, row)]) end
    stored = stored |> Enum.filter(present?) |> Enum.map(&elem(&1, 0))
    added = for {{:member, ^list, row, _}, %{value: :present}} <- registers, row not in stored, do: row

    for row <- Rows.arrange(registers[Rows.order(list)], stored, Enum.sort(added)) do
      case registers[Rows.leaf(list, row, :text)] do
        nil -> {row, with(:unloaded <- Rows.stored(read, Rows.leaf(list, row, :text)), do: nil)}
        %{value: value} -> {row, value}
      end
    end
  end

  defp order(text), do: Entry.project(text)[Rows.order(@quotes)]
  defp pending(text), do: for({key, %{pending?: true}} <- Entry.project(text), do: key) |> Enum.sort()

  # A save that asked for `asked` and read back `stored` after its callbacks
  defp save(text, returned, stored, asked \\ :all) do
    versions = Text.versions(text)
    versions = if asked == :all, do: versions, else: Map.take(versions, asked)
    mode = {:save, versions, %{}}
    request = Text.verification(nil, 1, returned, mode, text)
    read = Text.reading(text, stored)
    proof = Text.confirmed({:verified, request}, read, mode, [])
    notice = text |> Entry.collect(versions) |> Entry.confirmation(proof, read)
    {_, saved, _} = Text.saved(text, stored, proof)
    Entry.saved(text, saved, notice)
  end

  describe "adding" do
    test "two rows at one position both land, whichever arrives first" do
      seen = ["id-1", "id-2"]
      amber = insert("new-amber", "id-1", seen) ++ type("new-amber", "Amber")
      blue = insert("new-blue", "id-1", seen) ++ type("new-blue", "Blue")
      entry = entry([{"1", "One"}, {"2", "Two"}])

      # The later one goes straight after the row its editor added it to
      assert nil |> edit(amber) |> edit(blue, @bob) |> shown(entry) ==
               [{"id-1", "One"}, {"new-blue", "Blue"}, {"new-amber", "Amber"}, {"id-2", "Two"}]

      assert nil |> edit(blue, @bob) |> edit(amber) |> shown(entry) ==
               [{"id-1", "One"}, {"new-amber", "Amber"}, {"new-blue", "Blue"}, {"id-2", "Two"}]
    end

    test "a redelivery adds nothing, and never replaces what the row holds" do
      [member, place] = insert("new-a", nil, [])
      typed = %{stream: "browser", sequence: 1}
      text = edit(nil, [member, place | type("new-a", "Amber", identity: typed)])

      assert {%{}, [], ^text} = Entry.edit(text, [member, place], @alice, 1)
      assert {%{}, [], ^text} = Entry.edit(text, type("new-a", "Other", identity: typed), @alice, 1)
    end

    test "a row goes last when the row it was put after is unknown" do
      text = edit(nil, insert("new-a", "id-gone", ["id-1", "id-2"]))
      assert shown(text, entry([{"1", "One"}, {"2", "Two"}])) == [{"id-1", "One"}, {"id-2", "Two"}, {"new-a", nil}]
    end
  end

  describe "removing" do
    test "a late edit does not bring the row back, and an undo returns it to its place with the edit" do
      seen = ["id-1", "id-2", "id-3"]
      entry = entry([{"1", "One"}, {"2", "Two"}, {"3", "Three"}])
      # An edit to the order, so that the place is kept by the session
      text = nil |> edit(insert("new-a", "id-2", seen)) |> edit(remove("id-2"))
      text = edit(text, type("id-2", "Two, late", initial: "Two"), @bob)
      assert shown(text, entry) == [{"id-1", "One"}, {"new-a", nil}, {"id-3", "Three"}]

      # Adding is not undoing
      assert {%{}, [], ^text} = Entry.edit(text, [hd(insert("id-2", nil, seen))], @bob, 1)

      assert text |> edit(undo("id-2")) |> shown(entry) ==
               [{"id-1", "One"}, {"id-2", "Two, late"}, {"new-a", nil}, {"id-3", "Three"}]
    end

    test "keeps the first who removed the row as its author" do
      text = nil |> edit(remove("id-1")) |> edit(remove("id-1"), @bob)
      assert Entry.project(text)[Rows.member(@quotes, "id-1")].operation.author_id == @alice.user_id
    end
  end

  describe "moving" do
    test "says which row goes after which, whatever was added or removed meanwhile" do
      seen = ["id-1", "id-2", "id-3"]
      entry = entry([{"1", "One"}, {"2", "Two"}, {"3", "Three"}])
      text = nil |> edit(insert("new-a", nil, seen)) |> edit(remove("id-2"), @bob)

      # Moved by an editor who has seen neither
      assert text |> edit(move("id-3", "id-1", seen), @bob) |> shown(entry) ==
               [{"new-a", nil}, {"id-1", "One"}, {"id-3", "Three"}]

      assert text |> edit(move("id-3", "id-1", seen), @bob) |> edit(undo("id-2")) |> shown(entry) ==
               [{"new-a", nil}, {"id-1", "One"}, {"id-3", "Three"}, {"id-2", "Two"}]
    end

    test "the moves between two orders are as few as there can be" do
      assert Rows.moves(~w(a b c d), ~w(a b c d)) == []
      assert Rows.moves(~w(a b c d), ~w(d a b c)) == [{"d", nil}]
      assert Rows.moves(~w(a b c d), ~w(b c d a)) == [{"a", "d"}]
      assert Rows.moves(~w(a b c d), ~w(a c b d)) |> length() == 1
      # Rows only one side has say nothing about the others
      assert Rows.moves(~w(a x b), ~w(a b y)) == []
    end

    test "the moves of one event are one operation, taken whole and once" do
      seen = ["id-1", "id-2", "id-3"]
      entry = entry([{"1", "One"}, {"2", "Two"}, {"3", "Three"}])
      moves = move("id-3", nil, seen) ++ move("id-2", "id-3", seen)
      moves = Enum.map(moves, &%{&1 | identity: %{stream: "browser", sequence: 4}})
      text = edit(nil, moves)
      assert shown(text, entry) == [{"id-3", "Three"}, {"id-2", "Two"}, {"id-1", "One"}]
      assert {%{}, [], ^text} = Entry.edit(text, moves, @alice, 1)
    end

    test "remembers who moved which row until it is saved" do
      seen = ["id-1", "id-2", "id-3"]
      text = nil |> edit(move("id-3", nil, seen)) |> edit(move("id-1", "id-2", seen), @bob)
      assert order(text).moved == %{"id-3" => 20, "id-1" => 21}

      stored = entry([{"3", "Three"}, {"2", "Two"}, {"1", "One"}])
      text = text |> save(stored, stored) |> edit(insert("new-a", nil, ["id-3", "id-2", "id-1"]))
      refute Map.has_key?(order(text), :moved)
    end
  end

  describe "going back to what is stored" do
    @seen ["id-1", "id-2", "id-3"]

    # As a form asks for it, from what it holds of the editor's own
    defp discard(text, held, client, stored) do
      read = Text.reading(held, stored)

      edits =
        for {key, %{pending?: true, order: order} = register} <- Entry.project(held),
            Entry.takes_back?(register, client.user_id),
            value = Text.stored(read, key),
            do: %{key: key, value: value, initial: value, source: :discard, identity: nil, order: order}

      edit(text, edits, client)
    end

    setup do: %{stored: entry([{"1", "One"}, {"2", "Two"}, {"3", "Three"}])}

    test "undoes an editor's own removal, and leaves a colleague's", %{stored: stored} do
      text = nil |> edit(remove("id-1")) |> edit(remove("id-2"), @bob)
      text = discard(text, text, @alice, stored)
      assert shown(text, stored) == [{"id-1", "One"}, {"id-3", "Three"}]
      assert pending(text) == [Rows.member(@quotes, "id-2")]
    end

    test "leaves a colleague's moves, made before the editor's or since", %{stored: stored} do
      mine = edit(nil, move("id-3", nil, @seen))
      later = edit(mine, move("id-1", "id-2", ["id-3", "id-1", "id-2"]), @bob)
      assert later |> discard(mine, @alice, stored) |> shown(stored) == shown(later, stored)

      both = nil |> edit(move("id-3", nil, @seen), @bob) |> edit(move("id-1", "id-2", ["id-3", "id-1", "id-2"]))
      text = discard(both, both, @alice, stored)
      assert shown(text, stored) == [{"id-3", "Three"}, {"id-1", "One"}, {"id-2", "Two"}]
      assert %{pending?: true, moved: %{"id-3" => 21}} = order(text)
      refute Entry.authored?(order(text), @alice.user_id)
    end

    test "takes back the editor's own move after a colleague's later one", %{stored: stored} do
      both = nil |> edit(move("id-1", "id-3", @seen)) |> edit(move("id-3", nil, ["id-2", "id-3", "id-1"]), @bob)
      assert shown(both, stored) == [{"id-3", "Three"}, {"id-2", "Two"}, {"id-1", "One"}]
      assert Entry.authored?(order(both), @alice.user_id)

      text = discard(both, both, @alice, stored)
      assert shown(text, stored) == [{"id-3", "Three"}, {"id-1", "One"}, {"id-2", "Two"}]
      assert %{pending?: true, moved: %{"id-3" => 21} = moved, operation: %{author_id: 21}} = order(text)
      assert map_size(moved) == 1
      refute Entry.authored?(order(text), @alice.user_id)
    end

    test "keeps the place of a colleague's unsaved row", %{stored: stored} do
      text =
        nil |> edit(insert("new-b", "id-1", @seen), @bob) |> edit(move("id-3", nil, ["id-1", "new-b", "id-2", "id-3"]))

      text = discard(text, text, @alice, stored)
      assert shown(text, stored) == [{"id-1", "One"}, {"new-b", nil}, {"id-2", "Two"}, {"id-3", "Three"}]
    end
  end

  # Every order in which the answers of the session can reach a returning
  # editor's new session, and twice, leaves the same rows.
  test "observations delivered in any order, and again, end the same" do
    entry = entry([{"1", "One"}, {"2", "Two"}])
    seen = ["id-1", "id-2"]

    steps = [
      {insert("new-a", "id-1", seen) ++ type("new-a", "Amber"), @alice},
      {type("id-2", "Two by Bob", initial: "Two"), @bob},
      {insert("new-b", "id-1", ["id-1", "new-a", "id-2"]) ++ type("new-b", "Blue"), @bob},
      {remove("id-1"), @alice},
      {move("id-2", nil, ["new-b", "new-a", "id-2"]), @bob},
      {type("new-a", "Amber, on"), @bob}
    ]

    {final, observations} =
      Enum.reduce(steps, {nil, []}, fn {edits, client}, {text, seen} ->
        text = edit(text, edits, client)
        {text, [Entry.replicas(text) | seen]}
      end)

    expected = [{"id-2", "Two by Bob"}, {"new-b", "Blue"}, {"new-a", "Amber, on"}]
    assert shown(final, entry) == expected

    for order <- permutations(observations) do
      text = Enum.reduce(order ++ order, nil, fn held, text -> elem(Entry.restore(text, held), 2) end)
      assert shown(text, entry) == expected
      assert unversioned(text) == unversioned(final)
    end
  end

  # A session numbers its own bindings
  defp unversioned(text), do: Map.new(Entry.replicas(text), fn {key, held} -> {key, Map.delete(held, :version)} end)

  # A plain list of rows, changed as an editor would change it, against the
  # session. Editors send against a screen some steps old.
  test "random edits by editors who lag behind agree with a plain list" do
    :rand.seed(:exsss, {4381, 1, 2})

    for _ <- 1..200 do
      stored = for id <- 1..3, do: {"#{id}", "Stored #{id}"}
      start = Enum.map(stored, fn {id, text} -> {"id-#{id}", text, true} end)

      {text, list, _} =
        Enum.reduce(1..12, {nil, start, []}, fn step, {text, list, screens} ->
          screen = Enum.random([list | Enum.take(screens, 2)])
          present = for {row, _, true} <- screen, do: row
          client = Enum.random([@alice, @bob])
          {edits, list} = random_edit(step, present, list)
          {edit(text, edits, client), list, [list | screens]}
        end)

      expected = for {row, value, true} <- list, do: {row, value}
      # The session places a row by the row it was put after, as the list does
      assert Enum.sort(shown(text, entry(stored))) == Enum.sort(expected)
      assert shown(text, entry(stored)) == expected
    end
  end

  defp random_edit(step, [], list), do: random_edit(step, :insert, nil, [], list)

  defp random_edit(step, present, list),
    do: random_edit(step, Enum.random([:insert, :remove, :move, :type]), Enum.random(present), present, list)

  defp random_edit(step, :insert, anchor, seen, list) do
    row = "new-#{step}"
    {insert(row, anchor, seen, ~w(id-1 id-2 id-3)), put_after(list, {row, nil, true}, anchor)}
  end

  defp random_edit(_, :remove, row, _, list),
    do: {remove(row, String.starts_with?(row, "id-")), change(list, row, fn {row, text, _} -> {row, text, false} end)}

  defp random_edit(step, :type, row, _, list),
    do: {type(row, "Typed #{step}"), change(list, row, fn {row, _, there?} -> {row, "Typed #{step}", there?} end)}

  defp random_edit(_, :move, row, seen, list) do
    anchor = Enum.random([nil | List.delete(seen, row)])
    {[moved], rest} = Enum.split_with(list, &(elem(&1, 0) == row))
    {move(row, anchor, seen, ~w(id-1 id-2 id-3)), put_after(rest, moved, anchor)}
  end

  defp put_after(list, row, nil), do: [row | list]

  defp put_after(list, row, anchor) do
    index = Enum.find_index(list, &(elem(&1, 0) == anchor))
    List.insert_at(list, index + 1, row)
  end

  defp change(list, row, fun), do: Enum.map(list, &if(elem(&1, 0) == row, do: fun.(&1), else: &1))

  defp permutations([]), do: [[]]
  defp permutations(list), do: for(item <- list, rest <- permutations(list -- [item]), do: [item | rest])

  describe "the id of an added row" do
    setup do
      %{text: edit(nil, insert("new-a", nil, []) ++ type("new-a", "Amber"))}
    end

    test "is reserved once, by whoever writes the row first", %{text: text} do
      key = Rows.member(@quotes, "new-a")
      {%{^key => %{row_id: "x"}}, text} = Entry.reserve(text, %{{@quotes, "new-a"} => "x"}, @alice, 1)
      assert {%{^key => %{row_id: "x"}}, ^text} = Entry.reserve(text, %{{@quotes, "new-a"} => "y"}, @bob, 1)
    end

    test "makes the stored row and the added one the same row", %{text: text} do
      {_, text} = Entry.reserve(text, %{{@quotes, "new-a"} => "x"}, @alice, 1)
      stored = entry([{"x", "Amber"}])
      # Read by a form before the save was announced
      assert shown(text, stored) == [{"new-a", "Amber"}]

      text = text |> save(stored, stored) |> edit(type("id-x", "Amber, on", initial: "Amber"), @bob)
      assert shown(text, stored) == [{"new-a", "Amber, on"}]
      assert pending(text) == [Rows.leaf(@quotes, "new-a", :text)]
    end

    # The session died after the save. One editor holds the added row, the
    # other opened later and knows only its id.
    test "joins what two editors hold under its two names, whoever returns first", %{text: text} do
      {_, text} = Entry.reserve(text, %{{@quotes, "new-a"} => "x"}, @alice, 1)
      stored = entry([{"x", "Amber"}, {"y", "Blue"}])
      added = text |> save(stored, stored) |> edit(insert("new-b", "id-x", ["id-x", "id-y"])) |> Entry.replicas()

      by_id =
        nil
        |> edit(type("id-x", "Amber by Bob", initial: "Amber"), @bob)
        |> edit(move("id-y", nil, ["id-x", "id-y"]), @bob)
        |> Entry.replicas()

      for order <- [[added, by_id], [by_id, added]] do
        text = Enum.reduce(order, nil, fn held, text -> elem(Entry.restore(text, held), 2) end)
        assert shown(text, stored) == [{"id-y", "Blue"}, {"new-a", "Amber by Bob"}, {"new-b", nil}]
        refute Enum.any?(Entry.project(text), fn {key, _} -> elem(key, 2) == "id-x" end)
        # Both names are understood from then on
        assert text |> edit(type("id-x", "Amber, last"), @bob) |> shown(stored) |> Enum.at(1) == {"new-a", "Amber, last"}
      end
    end
  end

  describe "a save" do
    setup do
      seen = ["id-1", "id-2"]

      text =
        nil
        |> edit(insert("new-a", "id-1", seen) ++ type("new-a", "Amber"))
        |> edit(type("id-2", "Two by Bob", initial: "Two"), @bob)

      {_, text} = Entry.reserve(text, %{{@quotes, "new-a"} => "a"}, @alice, 1)
      %{text: text, stored: entry([{"1", "One"}, {"a", "Amber"}, {"2", "Two by Bob"}])}
    end

    test "settles the rows, order and inputs it asked for, got back and could still read", c do
      saved = save(c.text, c.stored, c.stored)
      assert pending(saved) == []
      assert shown(saved, c.stored) == [{"id-1", "One"}, {"new-a", "Amber"}, {"id-2", "Two by Bob"}]
    end

    test "leaves what it did not ask for pending, on the stored rows", c do
      asked = [Rows.leaf(@quotes, "id-2", :text)]
      stored = entry([{"1", "One"}, {"2", "Two by Bob"}])
      saved = save(c.text, stored, stored, asked)
      assert pending(saved) == [Rows.leaf(@quotes, "new-a", :text), Rows.member(@quotes, "new-a"), Rows.order(@quotes)]
      assert shown(saved, stored) == [{"id-1", "One"}, {"new-a", "Amber"}, {"id-2", "Two by Bob"}]
    end

    test "that the context dropped an input or a row from settles neither", c do
      stored = entry([{"1", "One"}, {"2", "Two"}])
      # The form leaves out what came back unchanged (`SharedText.accepted_versions/2`)
      saved = save(c.text, stored, stored, [Rows.order(@quotes)])
      assert Rows.member(@quotes, "new-a") in pending(saved)
      assert Rows.leaf(@quotes, "id-2", :text) in pending(saved)
      assert shown(saved, stored) == [{"id-1", "One"}, {"new-a", "Amber"}, {"id-2", "Two by Bob"}]
    end

    test "whose context sorts the rows takes that order, and unsaved rows go beside their neighbour", c do
      text = edit(c.text, insert("new-b", "id-2", ["id-1", "new-a", "id-2"]) ++ type("new-b", "Blue"))
      asked = [Rows.order(@quotes), Rows.member(@quotes, "new-a"), Rows.leaf(@quotes, "new-a", :text)]
      sorted = entry([{"2", "Two"}, {"a", "Amber"}, {"1", "One"}])
      saved = save(text, sorted, sorted, asked)

      assert shown(saved, sorted) ==
               [{"id-2", "Two by Bob"}, {"new-b", "Blue"}, {"new-a", "Amber"}, {"id-1", "One"}]
    end

    test "keeps an edit made while it ran", c do
      versions = Text.versions(c.text)
      later = c.text |> edit(type("new-a", "Amber, on")) |> edit(remove("id-1"))
      proof = {:verified, versions, []}
      {_, saved, _} = Text.saved(later, c.stored, proof)
      saved = Entry.saved(later, saved)
      assert pending(saved) == [Rows.leaf(@quotes, "new-a", :text), Rows.member(@quotes, "id-1")]
      assert shown(saved, c.stored) == [{"new-a", "Amber, on"}, {"id-2", "Two by Bob"}]
    end

    test "by someone else that removed a saved row takes it out for everyone", c do
      saved = c.text |> save(c.stored, c.stored) |> edit(type("new-a", "Amber, on"), @bob)
      outside = entry([{"1", "One"}, {"2", "Two by Bob"}])
      {_, text, _} = Text.saved(saved, outside, {:outside, []})
      text = Entry.saved(saved, text)
      assert shown(text, outside) == [{"id-1", "One"}, {"id-2", "Two by Bob"}]
      # What was typed in it is still its author's, for review
      assert %{pending?: true, value: "Amber, on"} = Entry.project(text)[Rows.leaf(@quotes, "new-a", :text)]
    end
  end

  describe "rows without ids" do
    defp colors(rows), do: %{colors: for({name, hex} <- rows, do: %{name: name, hex: hex})}
    @colors [:colors]

    defp names(entry, text) do
      registers = if text, do: Entry.project(text), else: %{}
      entry |> Rows.stored_rows(@colors, Rows.names(registers)) |> Enum.map(&elem(&1, 0))
    end

    test "are named by the stored list and their position, the same for every editor" do
      entry = colors([{"Ink", "#000"}, {"Ink", "#000"}])
      assert [first, second] = names(entry, nil)
      assert first != second
      assert names(entry, nil) == [first, second]
      # Another writer's list has other rows, even where one reads the same
      assert names(colors([{"Ink", "#000"}, {"Paper", "#fff"}]), nil) |> Enum.any?(&(&1 in [first, second])) == false
    end

    test "keep their names through the saves of the forms" do
      before = colors([{"Ink", "#000"}, {"Paper", "#fff"}])
      [ink, paper] = names(before, nil)
      member = %{key: Rows.member(@colors, ink), value: :absent, initial: :present, source: :action, identity: nil}
      text = edit(nil, [member | type(paper, "#eee", list: @colors, name: :hex, initial: "#fff")])

      stored = colors([{"Paper", "#eee"}, {"Red", "#f00"}])
      named = %{@colors => {Rows.digest(stored.colors), [paper, "new-red"]}}
      {_, text} = Entry.name_rows(text, named, @alice, 1)
      assert names(stored, text) == [paper, "new-red"]
      # A form that still holds the earlier list
      assert names(before, text) == [ink, paper]
      # One that read the new list before it was told the names
      [positional, _] = names(stored, nil)
      text = edit(text, type(positional, "#ddd", list: @colors, name: :hex, initial: "#eee"), @bob)
      assert Entry.project(text)[Rows.leaf(@colors, paper, :hex)].value == "#ddd"
    end
  end

  describe "a list inside a row" do
    @links [:sections, "new-s", :links]

    defp sections(rows) do
      %{sections: for({id, links} <- rows, do: %{id: id, links: for({id, text} <- links, do: %{id: id, text: text})})}
    end

    test "is addressed by the row it is in, by either name of that row" do
      text = nil |> edit(insert("new-s", nil, [], [], [:sections])) |> edit(insert("new-l", nil, [], [], @links))
      text = edit(text, type("new-l", "Link", list: @links))
      {_, text} = Entry.reserve(text, %{{[:sections], "new-s"} => "s", {@links, "new-l"} => "l"}, @alice, 1)

      entry = sections([{"other", []}, {"s", [{"l", "Link"}]}])
      assert shown(text, entry, @links) == [{"new-l", "Link"}]

      # Named by its ids alone, by an editor who opened the entry since
      by_id = type("id-l", "Link by Bob", list: [:sections, "id-s", :links])
      assert text |> edit(by_id, @bob) |> shown(entry, @links) == [{"new-l", "Link by Bob"}]
    end

    test "is looked up in a stored version by the ids its rows are stored under" do
      text = nil |> edit(insert("new-s", nil, [], [], [:sections])) |> edit(insert("new-l", nil, [], [], @links))
      {_, text} = Entry.reserve(text, %{{[:sections], "new-s"} => "s"}, @alice, 1)
      names = text |> Entry.project() |> Rows.registers() |> Rows.names()

      assert Rows.address(Rows.order(@links), names) == [:sections, {:id, "s"}, :links]
      assert Rows.address(Rows.member([:sections], "id-7"), names) == [:sections, {:id, "7"}]
      note = Rows.leaf(@links, "new-l", {:note, "en"})
      assert Rows.address(note, names) == [:sections, {:id, "s"}, :links, {:id, nil}, :note]
    end
  end

  test "a leaf's text binding follows the row through a removal, its undo and the first save" do
    ref = EditSession.ref(Article, Ecto.UUID.generate())
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, form: :main)
    {:ok, _} = EditSession.text(pid, {:fields, insert("new-a", nil, []) ++ type("new-a", "Amber")})
    bind = &{:bind, {:entry, Rows.leaf(@quotes, &1, :text)}, :plain, "stale"}
    assert {:ok, %{name: name, value: "Amber"}} = EditSession.text(pid, bind.("new-a"))

    {:ok, _} = EditSession.text(pid, {:fields, remove("new-a", false)})
    {:ok, _} = EditSession.text(pid, {:fields, undo("new-a")})
    assert {:ok, %{name: ^name}} = EditSession.text(pid, bind.("new-a"))

    {:ok, _} = EditSession.text(pid, {:reserve, %{{@quotes, "new-a"} => "x"}})
    assert {:ok, %{name: ^name, value: "Amber"}} = EditSession.text(pid, bind.("id-x"))
  end

  test "a value no editor may share is refused in a row as elsewhere" do
    ref = EditSession.ref(Article, Ecto.UUID.generate())
    {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, form: :main, rich: [{:leaf, [:quotes], :text}])
    unsafe = type("id-1", ~s|<a href="javascript:alert(1)">x</a>|)
    assert {:ok, changes} = EditSession.text(pid, {:fields, unsafe})
    assert changes == %{}
    assert {:ok, changes} = EditSession.text(pid, {:fields, type("id-1", "<p>Safe</p>")})
    assert map_size(changes) == 1
  end

  describe "the turn to write a list" do
    setup do
      ref = EditSession.ref(Article, Ecto.UUID.generate())
      {:ok, pid, _, _} = EditSession.join_text(ref, user_id: 20, form: :main)
      %{ref: ref, pid: pid}
    end

    defp writer(ref, answer) do
      test = self()

      spawn_link(fn ->
        send(test, {answer, EditSession.take_turn(ref, 5_000)})
        receive do: (:release -> EditSession.release_turn(ref))
        receive do: (:stop -> :ok)
      end)
    end

    test "goes to one writer at a time, in the order they asked", %{ref: ref, pid: pid} do
      first = writer(ref, :first)
      assert_receive {:first, :ok}
      second = writer(ref, :second)
      Brando.EditSessionEditors.await(fn -> length(:sys.get_state(pid).turns) == 1 end)
      third = writer(ref, :third)
      Brando.EditSessionEditors.await(fn -> length(:sys.get_state(pid).turns) == 2 end)
      refute_received {:second, _}

      send(first, :release)
      assert_receive {:second, :ok}
      refute_received {:third, _}

      # A writer that goes gives it up too
      Process.unlink(second)
      Process.exit(second, :kill)
      assert_receive {:third, :ok}
      send(third, :release)
    end

    test "is not held for a writer that stopped waiting", %{ref: ref, pid: pid} do
      first = writer(ref, :first)
      assert_receive {:first, :ok}
      assert EditSession.take_turn(ref, 10) == :busy
      Brando.EditSessionEditors.await(fn -> :sys.get_state(pid).turns == [] end)
      send(first, :release)
      Brando.EditSessionEditors.await(fn -> :sys.get_state(pid).turn == nil end)
      assert EditSession.take_turn(ref, 10) == :ok
    end

    test "is free when nobody else has the entry open" do
      assert EditSession.take_turn(EditSession.ref(Article, Ecto.UUID.generate())) == :ok
    end
  end

  # The site's code sorts the rows it is given. A row added while the save ran
  # is not among them, and says nothing of the others' order.
  test "a row added during a save that sorted the others goes beside its neighbour" do
    entry = entry([{"1", "One"}, {"2", "Two"}, {"3", "Three"}])
    ctx = fn edits, text -> Entry.edit(text, edits, %{user_id: 1}, 1) |> elem(2) end
    order = Rows.order(@quotes)
    keys = ["id-1", "id-2", "id-3"]
    edit = fn key, attrs -> Map.merge(%{key: key, source: :action, identity: nil}, attrs) end

    place = fn row, anchor, attrs ->
      edit.(order, Map.merge(%{place: {row, anchor}, base: keys, initial: keys}, attrs))
    end

    text = ctx.([place.("id-3", nil, %{move?: true})], nil)
    versions = Brando.EditSession.Text.versions(text)
    add = [edit.(Rows.member(@quotes, "new-a"), %{value: :present, initial: :absent}), place.("new-a", "id-2", %{})]
    text = ctx.(add, text)
    assert Enum.map(shown(text, entry), &elem(&1, 0)) == ["id-3", "id-1", "id-2", "new-a"]

    # Stored as asked, then sorted by an outside write
    asked = entry([{"3", "Three"}, {"1", "One"}, {"2", "Two"}])
    {_, text, _} = Brando.EditSession.Text.saved(text, asked, {:save, versions, %{}})
    assert Enum.map(shown(text, asked), &elem(&1, 0)) == ["id-3", "id-1", "id-2", "new-a"]
    assert Enum.map(shown(text, entry), &elem(&1, 0)) == ["id-1", "id-2", "new-a", "id-3"]
  end

  # What an editor takes a row out with is all they have seen in it
  describe "a row that is taken out as it was" do
    defp remove_as_seen(row, seen) do
      [remove] = remove(row, row == "id-1")
      [%{remove | identity: Entry.compared_row(%{restore: 1}, @quotes, row, seen)}]
    end

    test "stays when somebody has changed anything in it since, and says what that is" do
      text = edit(nil, type("id-1", "Seen", initial: "One"), @bob)
      seen = Entry.project(text)

      for {change, key} <- [
            {type("id-1", "Typed since"), Rows.leaf(@quotes, "id-1", :text)},
            {type("id-1", "Another input", name: :author), Rows.leaf(@quotes, "id-1", :author)},
            {type("id-9", "In a list of its own", list: @quotes ++ ["id-1", :links]),
             Rows.leaf(@quotes ++ ["id-1", :links], "id-9", :text)}
          ] do
        text = edit(text, change, @bob)
        assert {%{^key => %{pending?: true}}, _names, ^text} = Entry.edit(text, remove_as_seen("id-1", seen), @alice, 1)
      end

      elsewhere = edit(text, type("id-2", "Elsewhere"), @bob)
      member = Rows.member(@quotes, "id-1")
      assert {%{^member => %{value: :absent}}, _, _} = Entry.edit(elsewhere, remove_as_seen("id-1", seen), @alice, 1)
    end

    test "is told by the name the session has for it" do
      text = edit(nil, insert("new-a", nil, []), @bob)
      {_, text} = Entry.reserve(text, %{{@quotes, "new-a"} => "7"}, @bob, 1)

      seen =
        text
        |> Entry.project()
        |> Map.new(fn {{kind, list, row, name}, held} -> {{kind, list, row && "id-7", name}, held} end)

      text = edit(text, type("new-a", "Typed since"), @bob)
      assert {_, _, ^text} = Entry.edit(text, remove_as_seen("id-7", seen), @alice, 1)
    end
  end
end

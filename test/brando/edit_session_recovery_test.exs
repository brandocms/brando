defmodule Brando.EditSession.RecoveryTest do
  # What a session has stored of its editors' work, from the registers it
  # holds. The store's part is played by the answers it gives.
  use ExUnit.Case, async: true

  alias Brando.EditSession.Entry
  alias Brando.EditSession.Recovery
  alias Brando.EditSession.Rows
  alias Brando.EditSession.Text

  @alice %{user_id: 20, form: :default}
  @bob %{user_id: 21, form: :default}
  @a {20, "default"}
  @b {21, "default"}
  @quotes [:quotes]
  @header %{scope: "public", entry_type: "Elixir.MyApp.Page", entry_id: 7}

  defp edit(text, edits, client) do
    {_, _, text} = Entry.edit(text, List.wrap(edits), client, 1)
    text
  end

  defp type(key, value, opts \\ []),
    do: %{key: key, value: value, initial: opts[:initial], source: :input, identity: opts[:identity]}

  defp add(row, anchor, seen) do
    [
      %{key: Rows.member(@quotes, row), value: :present, initial: :absent, source: :action, identity: nil},
      order(row, anchor, seen)
    ]
  end

  defp order(row, anchor, seen) do
    initial = Enum.filter(seen, &String.starts_with?(&1, "id-"))
    %{key: Rows.order(@quotes), place: {row, anchor}, base: seen, initial: initial, source: :action, identity: nil}
  end

  defp move(row, anchor, seen), do: Map.put(order(row, anchor, seen), :move?, true)

  defp remove(row),
    do: %{key: Rows.member(@quotes, row), value: :absent, initial: :present, source: :action, identity: nil}

  defp work(text), do: Recovery.entry_work(text)

  defp plan(recovery, text), do: Recovery.plan(recovery, work(text), @header)

  # The flushes went through
  defp store(recovery, flushes, answers \\ %{}) do
    Enum.reduce(flushes, recovery, fn flush, recovery ->
      default = {:ok, if(Enum.all?(flush.edits, &is_nil(&1.value)), do: :settled, else: :open)}
      {_, recovery} = Recovery.done(recovery, flush, Map.get(answers, flush.account, default))
      recovery
    end)
  end

  defp stored(flushes),
    do: for(%{account: account, edits: edits} <- flushes, edit <- edits, do: {account, edit.address, edit.value})

  describe "whose work it is" do
    test "each account's own fields, a language of a field by itself" do
      text =
        nil
        |> edit([type(:title, "Alice"), type({:summary, "en"}, "Hers", initial: "")], @alice)
        |> edit(type(:language, "no"), @bob)

      {flushes, _} = plan(Recovery.new(), text)

      assert Enum.sort(stored(flushes)) == [
               {@a, ["summary", "en"], %{"summary" => %{"en" => "Hers"}}},
               {@a, ["title"], %{"title" => "Alice"}},
               {@b, ["language"], %{"language" => "no"}}
             ]
    end

    test "an edit that replaces a colleague's is one's own, and empties theirs" do
      text = edit(nil, type(:title, "Alice"), @alice)
      {flushes, recovery} = plan(Recovery.new(), text)
      recovery = store(recovery, flushes)

      {flushes, _} = plan(recovery, edit(text, type(:title, "Bob"), @bob))
      assert Enum.sort(stored(flushes)) == [{@a, ["title"], nil}, {@b, ["title"], %{"title" => "Bob"}}]
    end

    test "text both have typed in is the work of both" do
      {:ok, field, text} = Text.bind(Text.new(), {:entry, :title}, :plain, "")
      text = bound(text, field, "a", @alice)
      text = bound(text, field, "b", @bob)

      {flushes, _} = plan(Recovery.new(), text)
      value = text.fields[{:entry, :title}].value
      assert String.length(value) == 2
      assert Enum.sort(stored(flushes)) == [{@a, ["title"], %{"title" => value}}, {@b, ["title"], %{"title" => value}}]
    end

    test "a value put back to the stored one is no work" do
      text = nil |> edit(type(:title, "New", initial: "Old"), @alice) |> edit(type(:title, "Old", initial: "Old"), @alice)
      assert work(text) == %{}
    end

    defp bound(text, field, letter, client) do
      doc = Yex.Doc.with_options(%Yex.Doc.Options{client_id: client.user_id, offset_kind: :utf16})
      :ok = Yex.apply_update(doc, Yex.encode_state_as_update!(text.doc))
      doc |> Yex.Doc.get_text(field.name) |> Yex.Text.insert(0, letter)
      update = Base.encode64(Yex.encode_state_as_update!(doc))
      {:ok, _, text} = Text.update(text, {:entry, :title}, field.name, update, false)
      {_, text} = Entry.bound(text, {:entry, :title}, client, 1, letter)
      text
    end
  end

  describe "rows" do
    test "an added row says what it goes after, never by a colleague's unsaved row" do
      text =
        nil
        |> edit(add("new-b", "id-1", ["id-1", "id-2"]), @bob)
        |> edit(add("new-a", "new-b", ["id-1", "new-b", "id-2"]), @alice)
        |> edit(type(Rows.leaf(@quotes, "new-a", :text), "Hers"), @alice)

      {flushes, _} = plan(Recovery.new(), text)

      assert stored(Enum.filter(flushes, &(&1.account == @a))) == [
               {@a, ["rows", "leaf", "quotes", "new-a", "text"], %{"text" => "Hers"}},
               {@a, ["rows", "member", "quotes", "new-a"], %{"op" => "add", "after" => "id-1", "at" => 2}}
             ]
    end

    test "a value typed in a colleague's row is one's own, and the row is not" do
      text =
        nil
        |> edit(add("new-b", nil, []), @bob)
        |> edit(type(Rows.leaf(@quotes, "new-b", :text), "Alice in Bob's"), @alice)

      {flushes, _} = plan(Recovery.new(), text)

      assert {@a, ["rows", "leaf", "quotes", "new-b", "text"], %{"text" => "Alice in Bob's"}} in stored(flushes)

      assert [{@b, ["rows", "member", "quotes", "new-b"], %{"op" => "add"}}] =
               Enum.reject(stored(flushes), &(elem(&1, 0) == @a))
    end

    test "a row Bob has removed leaves Alice her text in it, and one she removes herself takes it along" do
      text = edit(nil, type(Rows.leaf(@quotes, "id-1", :text), "Hers", initial: "Old"), @alice)

      {flushes, _} = plan(Recovery.new(), edit(text, remove("id-1"), @bob))
      assert {@a, ["rows", "leaf", "quotes", "id-1", "text"], %{"text" => "Hers"}} in stored(flushes)
      assert {@b, ["rows", "member", "quotes", "id-1"], %{"op" => "remove"}} in stored(flushes)

      {flushes, _} = plan(Recovery.new(), edit(text, remove("id-1"), @alice))
      assert stored(flushes) == [{@a, ["rows", "member", "quotes", "id-1"], %{"op" => "remove"}}]
    end

    test "text in a row of a row that a colleague has removed stays its author's when the outer row goes too" do
      links = @quotes ++ ["id-1", :links]
      text = edit(nil, type(Rows.leaf(links, "id-9", :label), "Hers", initial: "Old"), @alice)

      gone = fn list, row -> %{remove(row) | key: Rows.member(list, row)} end
      text = text |> edit(gone.(links, "id-9"), @bob) |> edit(gone.(@quotes, "id-1"), @bob)
      {flushes, _} = plan(Recovery.new(), text)
      assert {@a, ["rows", "leaf", "quotes", "id-1", "links", "id-9", "label"], %{"label" => "Hers"}} in stored(flushes)
    end

    test "a move is stored by who made it" do
      seen = ["id-1", "id-2", "id-3"]
      text = nil |> edit(move("id-1", "id-2", seen), @alice) |> edit(move("id-3", nil, ["id-2", "id-1", "id-3"]), @bob)

      {flushes, _} = plan(Recovery.new(), text)

      assert Enum.sort(stored(flushes)) == [
               {@a, ["rows", "order", "quotes"], %{"moves" => [["id-1", "id-2"]]}},
               {@b, ["rows", "order", "quotes"], %{"moves" => [["id-3", nil]]}}
             ]
    end
  end

  describe "what is written" do
    test "a keystroke rewrites its own address, with the sequence its page gave it" do
      stream = Ecto.UUID.generate()
      identity = &%{stream: stream, sequence: &1}
      text = edit(nil, [type(:title, "A", identity: identity.(1)), type(:language, "no", identity: identity.(1))], @alice)
      {[first], recovery} = plan(Recovery.new(), text)
      assert Enum.map(first.edits, & &1.operation) == [1, 2]
      recovery = store(recovery, [first])

      text = edit(text, type(:title, "AB", identity: identity.(2)), @alice)
      {[second], recovery} = plan(recovery, text)

      assert [%{address: ["title"], operation: 3, streams: %{^stream => 2}, value: %{"title" => "AB"}}] = second.edits
      assert second.draft.id == first.draft.id
      assert second.draft.writer == recovery.writer
      assert {[], _} = recovery |> store([second]) |> plan(text)
    end

    test "an edit whose value can't be made is left out, and tried again when it changes" do
      edit = fn mark, read -> %{mark: mark, streams: %{}, read: read} end
      fine = edit.(1, fn -> {%{"title" => "A"}, nil, nil} end)
      broken = ["blocks", "blocks", "x"]
      work = &%{@a => %{["title"] => fine, broken => &1}}

      {[flush], recovery} = Recovery.plan(Recovery.new(), work.(edit.(1, fn -> raise "private text" end)), %{})
      assert Enum.map(flush.edits, & &1.address) == [["title"]]
      assert Recovery.unread(recovery) == %{@a => %{broken => RuntimeError}}
      recovery = store(recovery, [flush])
      refute Recovery.unwritten?(recovery, @a)
      assert {[], ^recovery} = Recovery.plan(recovery, work.(edit.(1, fn -> flunk("read again") end)), %{})

      now = edit.(2, fn -> {%{"fields" => []}, nil, nil} end)
      assert {[%{edits: [%{address: ^broken}]}], recovery} = Recovery.plan(recovery, work.(now), %{})
      assert Recovery.unread(recovery) == %{}
    end

    test "nothing is written again while it is on its way, and a later edit is" do
      text = edit(nil, type(:title, "A"), @alice)
      {[flush], recovery} = plan(Recovery.new(), text)

      text = edit(text, type(:title, "AB"), @alice)
      recovery = store(recovery, [flush])
      assert Recovery.unwritten?(Recovery.number(recovery, work(text)), @a)
      assert {[%{edits: [%{value: %{"title" => "AB"}}]}], _} = plan(recovery, text)
    end

    test "what one account can't store doesn't hold up another, and is written again" do
      text = nil |> edit(type(:title, "Alice"), @alice) |> edit(type(:language, "no"), @bob)
      {flushes, recovery} = plan(Recovery.new(), text)
      recovery = store(recovery, flushes, %{@a => {:error, :failed}})

      assert Recovery.unwritten?(recovery, @a)
      refute Recovery.unwritten?(recovery, @b)
      assert {[%{account: @a, edits: [%{value: %{"title" => "Alice"}}]}], _} = plan(recovery, text)
    end

    test "an edit made while the last one was settled is not lost" do
      text = edit(nil, type(:title, "A", initial: "Old"), @alice)
      {[flush], recovery} = plan(Recovery.new(), text)
      {[settled], recovery} = recovery |> store([flush]) |> Recovery.plan(%{}, @header)

      later = edit(text, type(:title, "B", initial: "A"), @alice)
      recovery = Recovery.number(recovery, work(later))
      assert {[%{edits: [%{value: %{"title" => "B"}}]}], _} = recovery |> store([settled]) |> plan(later)
    end

    test "what was never stored goes to another draft when its own was closed or taken elsewhere, and what was stays there" do
      for reason <- [:closed, :taken] do
        text = edit(nil, [type(:title, "A"), type(:uri, "a")], @alice)
        {[flush], recovery} = plan(Recovery.new(), text)
        recovery = store(recovery, [flush])

        text = edit(text, [type(:title, "AB"), type(:language, "no")], @alice)
        {[second], recovery} = plan(recovery, text)
        # typed while that was on its way
        later = edit(text, type(:language, "nn"), @alice)
        assert {:retry, recovery} = Recovery.done(recovery, second, {:error, reason})

        {[next], recovery} = plan(recovery, later)
        assert next.draft.id != flush.draft.id
        assert next.continues == nil
        assert stored([next]) == [{@a, ["language"], %{"language" => "nn"}}, {@a, ["title"], %{"title" => "AB"}}]
        assert {[], _} = recovery |> store([next]) |> plan(later)
      end
    end

    test "nothing is left to write when all of a draft that was closed elsewhere was stored in it, or is saved" do
      text = edit(nil, type(:title, "A"), @alice)
      {[flush], recovery} = plan(Recovery.new(), text)
      {[settled], recovery} = recovery |> store([flush]) |> Recovery.plan(%{}, @header)
      assert {:retry, recovery} = Recovery.done(recovery, settled, {:error, :closed})
      assert {[], _} = Recovery.plan(recovery, %{}, @header)
    end

    test "one that has changed by the time the database refused it is written" do
      text = edit(nil, type(:title, "Bad"), @alice)
      {[flush], recovery} = plan(Recovery.new(), text)
      later = edit(text, type(:title, "Good"), @alice)
      recovery = Recovery.number(recovery, work(later))
      assert {:retry, recovery} = Recovery.done(recovery, flush, {:error, {:unstorable, [["title"]]}})
      assert {[flush], _} = plan(recovery, later)
      assert stored([flush]) == [{@a, ["title"], %{"title" => "Good"}}]
    end

    test "what is stored at an address is emptied also when the value after it could not be held" do
      text = edit(nil, type(:title, "A", initial: "Old"), @alice)
      {[flush], recovery} = plan(Recovery.new(), text)
      text = edit(text, type(:title, "Bad", initial: "Old"), @alice)
      {[bad], recovery} = recovery |> store([flush]) |> plan(text)
      {:retry, recovery} = Recovery.done(recovery, bad, {:error, {:unstorable, [["title"]]}})
      {[], recovery} = plan(recovery, text)

      assert {[flush], recovery} = Recovery.plan(recovery, %{}, @header)
      assert stored([flush]) == [{@a, ["title"], nil}]
      assert recovery |> store([flush]) |> Recovery.unread() == %{}
    end

    test "work on an entry, account or content that is gone is refused for good" do
      text = edit(nil, type(:title, "A"), @alice)
      {[flush], recovery} = plan(Recovery.new(), text)

      for reason <- [:entry_deleted, :owner_deleted, :content_replaced] do
        assert {:refused, recovery} = Recovery.done(recovery, flush, {:error, reason})
        assert {[], _} = plan(recovery, text)
      end
    end

    test "the payload is written when it changes" do
      text = edit(nil, type(:title, "A"), @alice)
      payload = fn @a, edits -> %{"count" => map_size(edits)} end
      {[flush], recovery} = Recovery.plan(Recovery.new(), work(text), @header, payload)
      assert flush.draft.payload == %{"count" => 1}
      recovery = store(recovery, [flush])

      text = edit(text, type(:title, "AB"), @alice)
      {[flush], recovery} = Recovery.plan(recovery, work(text), @header, payload)
      assert flush.draft.payload == nil

      text = edit(text, type(:language, "no"), @alice)
      {[flush], _} = recovery |> store([flush]) |> Recovery.plan(work(text), @header, payload)
      assert flush.draft.payload == %{"count" => 2}
    end
  end

  describe "a save" do
    test "names what it collected of everyone's, stored or not, and the saving account's draft in any case" do
      text = nil |> edit([type(:title, "Alice"), type(:language, "no")], @alice) |> edit(type(:uri, "bob"), @bob)
      {flushes, recovery} = plan(Recovery.new(), text)
      recovery = store(recovery, flushes)
      text = edit(text, type(:title, "Later"), @alice)

      {collected, recovery} = Recovery.collected(recovery, work(text), @header, @b, &(&1 == ["title"]))
      collected = Map.new(collected, &{&1.draft.owner_id, &1})
      assert [%{address: ["title"], operation: operation}] = collected[20].edits
      assert collected[21].edits == []

      # The number it was collected by is the one it is stored under
      {[flush], _} = plan(recovery, text)
      assert [%{address: ["title"], operation: ^operation, value: %{"title" => "Later"}}] = flush.edits
    end

    test "someone without work of their own has a draft to name" do
      assert {[%{draft: %{owner_id: 21, id: id}, edits: []}], recovery} =
               Recovery.collected(Recovery.new(), %{}, @header, @b, fn _ -> true end)

      assert {^id, ^recovery} = Recovery.draft_id(recovery, @b)
      assert {[], _} = Recovery.plan(recovery, %{}, @header)
    end
  end

  # A block's work, which can go with the block
  describe "work that is kept" do
    @block ["blocks", "blocks", "x"]
    @again ["blocks", "blocks", "again"]

    defp block_edit(mark), do: %{mark: mark, streams: %{}, name: "x", read: fn -> {%{"fields" => ["Hers"]}, nil, nil} end}
    # In the new one it was put back as
    defp again(mark), do: mark |> block_edit() |> Map.put(:new?, true)

    defp of_a(edits), do: %{@a => edits}
    defp plan_work(recovery, work), do: Recovery.plan(recovery, work, @header)

    test "is stored if it wasn't yet, and stays until it is there again and then gone" do
      edit = block_edit(1)
      recovery = Recovery.new() |> Recovery.number(of_a(%{@block => edit})) |> Recovery.keep(@a, %{@block => edit})
      {[flush], recovery} = plan_work(recovery, %{})
      assert stored([flush]) == [{@a, @block, %{"fields" => ["Hers"]}}]
      assert {[], recovery} = recovery |> store([flush]) |> plan_work(%{})
      refute Recovery.held?(recovery, @a)

      # Its removal was undone, and it was saved
      assert {[], recovery} = plan_work(recovery, of_a(%{@block => edit}))
      assert Recovery.held?(recovery, @a)
      {[flush], _} = plan_work(recovery, %{})
      assert stored([flush]) == [{@a, @block, nil}]
    end

    # The database has it, so that it can only be emptied by a session that knows
    test "is still known when the rest of its draft has been saved" do
      edits = %{
        @block => block_edit(1),
        ["title"] => %{mark: 1, streams: %{}, read: fn -> {%{"title" => "A"}, nil, nil} end}
      }

      payload = fn @a, edits -> %{"has" => Map.keys(edits)} end
      plan = &Recovery.plan(&1, of_a(&2), @header, payload)
      {[flush], recovery} = plan.(Recovery.new(), edits)
      recovery = recovery |> store([flush]) |> Recovery.keep(@a, Map.take(edits, [@block]))

      {[flush], recovery} = plan.(recovery, %{})
      assert stored([flush]) == [{@a, ["title"], nil}]
      {:stored, recovery} = Recovery.done(recovery, flush, {:ok, :open})

      # What the draft says of its blocks, such as their modules, goes on being said
      {[flush], recovery} = plan.(recovery, %{["title"] => %{edits[["title"]] | mark: 2}})
      assert flush.payload == %{"has" => [@block, ["title"]]}

      # Its removal was undone, and it was saved
      recovery = store(recovery, [flush])
      {[], recovery} = plan.(recovery, edits |> put_in([["title"], :mark], 2))
      assert {[flush], _} = plan.(recovery, %{["title"] => %{edits[["title"]] | mark: 2}})
      assert stored([flush]) == [{@a, @block, nil}]
    end

    test "holds on to no block once it is stored, and isn't emptied for it" do
      edit = block_edit(1)
      {[flush], recovery} = plan_work(Recovery.new(), of_a(%{@block => edit}))
      # The colleague's save came while it was being written, and that failed first
      recovery = recovery |> Recovery.keep(@a, %{@block => edit}) |> store([flush], %{@a => {:error, :failed}})
      {[flush], recovery} = recovery |> Recovery.let_go() |> plan_work(%{})
      assert stored([flush]) == [{@a, @block, %{"fields" => ["Hers"]}}]

      recovery = recovery |> store([flush]) |> Recovery.let_go()
      refute inspect(recovery, limit: :infinity) =~ "#Function"
      assert {[], _} = plan_work(recovery, %{})
      {[flush], _} = plan_work(recovery, of_a(%{@again => again(2)}))
      assert {@a, @block, nil} in stored([flush])
    end

    test "is let go once its block is put back with it" do
      edit = block_edit(1)
      {[flush], recovery} = plan_work(Recovery.new(), of_a(%{@block => edit}))
      recovery = recovery |> store([flush]) |> Recovery.keep(@a, %{@block => edit})
      {[flush], _} = plan_work(recovery, of_a(%{@again => again(2)}))
      assert Enum.sort(stored([flush])) == [{@a, @again, %{"fields" => ["Hers"]}}, {@a, @block, nil}]
    end

    test "is not taken for what one that was put back before it has" do
      edits = %{@block => block_edit(1), @again => again(2)}
      {[flush], recovery} = plan_work(Recovery.new(), of_a(edits))
      recovery = recovery |> store([flush]) |> Recovery.keep(@a, Map.take(edits, [@block]))
      assert {[], recovery} = plan_work(recovery, of_a(Map.take(edits, [@again])))

      # Nor for what its editor does in one that is saved
      assert {[flush], _} = plan_work(recovery, of_a(%{["blocks", "blocks", "saved"] => block_edit(3)}))
      refute {@a, @block, nil} in stored([flush])
    end

    test "is told to be gone by itself, once, and no longer when it is there again" do
      payload = fn @a, edits ->
        for {@block, %{gone?: true}} <- edits, into: %{"actions" => []}, do: {"gone", [["blocks", "x"]]}
      end

      plan = &Recovery.plan(&1, of_a(%{@block => &2}), @header, payload)
      gone = Map.put(block_edit(1), :gone?, true)
      {[first], recovery} = plan.(Recovery.new(), block_edit(1))
      assert {[flush], recovery} = recovery |> store([first]) |> plan.(gone)
      assert %{edits: [], draft: %{payload: %{"gone" => [["blocks", "x"]]}} = later} = flush
      assert later.payload_operation > first.draft.payload_operation
      assert {[], recovery} = recovery |> Recovery.done(flush, {:ok, :open}) |> elem(1) |> plan.(gone)
      assert {[%{edits: [], draft: %{payload: payload}}], _} = plan.(recovery, block_edit(1))
      assert payload == %{"actions" => []}
    end

    test "is no part of what a save collects" do
      work = of_a(%{@block => Map.put(block_edit(1), :gone?, true), @again => again(2)})
      {[%{edits: edits}], _} = Recovery.collected(Recovery.new(), work, @header, @a, fn _ -> true end)
      assert Enum.map(edits, & &1.address) == [@again]
    end
  end

  describe "a draft gone on from" do
    test "is emptied by the flush that stores its edits, of what is held alone" do
      source = Ecto.UUID.generate()
      text = edit(nil, type(:title, "A"), @alice)
      recovery = Recovery.moved(Recovery.new(), @a, source, [["title"], ["blocks", "blocks", "gone"]])

      {[flush], recovery} = plan(recovery, text)
      assert flush.moved == %{source => [["title"]]}
      assert {[], _} = recovery |> store([flush]) |> plan(text)
    end

    test "is told what is left of an edit that was made again in part, once the session's is stored" do
      source = Ecto.UUID.generate()
      text = edit(nil, type(:title, "A"), @alice)
      moved = [{["title"], %{"title" => "rest"}}, {["uri"], %{"uri" => "rest"}}]
      recovery = Recovery.moved(Recovery.new(), @a, source, moved)
      assert Recovery.moving(recovery, @a, fn -> %{@a => %{["title"] => %{}}} end) == [source]

      {[flush], recovery} = plan(recovery, text)
      assert flush.moved == %{source => [hd(moved)]}
      assert {[], recovery} = recovery |> store([flush]) |> plan(text)
      assert Recovery.moving(recovery, @a, fn -> %{@a => %{["title"] => %{}}} end) == []
    end

    test "is emptied of what was saved since, which the session has as the work of others alone" do
      source = Ecto.UUID.generate()
      recovery = Recovery.moved(Recovery.new(), @a, source, [["title"], ["uri"]])
      saved? = fn account, address -> {account, address} == {@a, ["title"]} end
      plan = &Recovery.plan(&1, %{}, @header, fn _, _ -> %{} end, saved?)

      assert {[%{account: @a, edits: [], moved: %{^source => [["title"]]}} = flush], recovery} = plan.(recovery)
      {:stored, recovery} = Recovery.done(recovery, flush, {:ok, :settled})
      assert {[], _} = plan.(recovery)
    end

    test "that is the session's own gives nothing away" do
      text = edit(nil, type(:title, "A"), @alice)
      {[flush], recovery} = plan(Recovery.new(), text)
      recovery = recovery |> store([flush]) |> Recovery.moved(@a, flush.draft.id, [["title"]])
      assert {[], _} = plan(recovery, text)
      later = edit(text, type(:title, "AB"), @alice)
      assert {[%{moved: moved, draft: draft}], _} = plan(recovery, later)
      assert {moved, draft.id} == {%{}, flush.draft.id}
    end

    test "that another session has is left to it, and the edits are stored all the same" do
      source = Ecto.UUID.generate()
      text = edit(nil, type(:title, "A"), @alice)
      {[flush], recovery} = Recovery.new() |> Recovery.moved(@a, source, [["title"]]) |> plan(text)

      assert {:retry, recovery} = Recovery.done(recovery, flush, {:error, {:not_moved, source, :taken}})
      assert {[%{moved: moved, edits: [%{value: %{"title" => "A"}}]}], _} = plan(recovery, text)
      assert moved == %{}
    end
  end

  describe "what a draft gives back" do
    test "the fields, and the rows' operations in the order they apply" do
      text =
        nil
        |> edit([type(:title, "A"), type({:summary, "en"}, "S", initial: "")], @alice)
        |> edit(add("new-2", "id-1", ["id-1"]), @alice)
        |> edit(add("new-1", "id-1", ["id-1", "new-2"]), @alice)
        |> edit(type(Rows.leaf(@quotes, "new-1", {:text, "en"}), "first", initial: ""), @alice)
        |> edit(remove("id-9"), @alice)

      {[%{edits: edits}], _} = plan(Recovery.new(), text)
      given = Recovery.given(Enum.shuffle(edits), %{"names" => [[["quotes"], "new-1", "id-4"]]})

      assert Enum.sort(given.fields) == [{["summary", "en"], "summary", "en", "S"}, {["title"], "title", nil, "A"}]

      assert Enum.map(given.rows["own"], &{&1["op"], &1["row"], &1["after"], &1["name"], &1["value"]}) == [
               {"add", "new-1", "id-1", nil, nil},
               {"add", "new-2", "new-1", nil, nil},
               {"type", "new-1", nil, ["text", "en"], "first"},
               {"remove", "id-9", nil, nil, nil}
             ]

      assert given.rows["names"] == [[["quotes"], "new-1", "id-4"]]
    end

    test "a row inside a row, and a value in it" do
      links = [:sections, "id-1", :links]
      text = edit(nil, type(Rows.leaf(links, "new-1", :url), "/a"), @alice)
      {[%{edits: edits}], _} = plan(Recovery.new(), text)
      assert Enum.map(edits, & &1.address) == [["rows", "leaf", "sections", "id-1", "links", "new-1", "url"]]

      assert [
               %{
                 "op" => "type",
                 "list" => ["sections", "id-1", "links"],
                 "row" => "new-1",
                 "name" => "url",
                 "value" => "/a"
               }
             ] =
               Recovery.given(edits, %{}).rows["own"]
    end

    test "the reserved id of an added row is among its names" do
      text = edit(nil, add("new-1", nil, []), @alice)
      {_, text} = Entry.reserve(text, %{{@quotes, "new-1"} => 12}, @alice, 1)
      assert Recovery.names(text) == [[["quotes"], "new-1", "id-12"]]
    end
  end
end

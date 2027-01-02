defmodule BrandoAdmin.EntryPlacesTest do
  # What two editors, Ann and Bob, do to an entry's title, its rows, its pictures and
  # its blocks, and to the rows and the pictures in its blocks. Each test does the same
  # in all of these places (`Brando.Test.EntryPlaces`), so that a fault that is mended
  # in one of them is not left in the others.
  #
  # Where a place still does it wrong, `but/2` says what comes of it there, after
  # "Known:". Mending it makes the test fail: take the line away then.
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, in_order: 2, with_call_timeout: 2]
  import Brando.EditSessionRejoin, only: [await_joined: 2, hold_session: 1, kill_session: 1]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0]
  import Brando.Test.EntryPlaces

  import Brando.TwoArticleEditors,
    only: [after_save: 2, blocks: 2, in_update: 2, revision!: 2, save: 1]

  alias Brando.EditSession
  alias Brando.SyncTest.Article
  alias Ecto.Changeset

  setup :article_with_places

  defp editors(c), do: {open(c, :ann), open(c, :bob)}

  # The same things in each place that holds a list. Its name is told to a function.
  defp everywhere(things), do: Map.new(lists(), &{&1, told(things, &1)})
  defp everywhere(things, field), do: Map.put(everywhere(things), :field, [told(field, :field)])
  defp told(things, place) when is_list(things), do: Enum.map(things, &told(&1, place))
  defp told(thing, place) when is_function(thing), do: thing.(place)
  defp told(thing, _place), do: thing

  defp but(expected, known), do: Map.merge(expected, known)

  defp by(who), do: &by(who, &1)
  defp by(who, place), do: "#{place} by #{who}"

  # Each of the forms comes to show what is expected
  defp agree(views, expected) do
    for view <- views, do: await(fn -> shown(view, Map.keys(expected)) == expected end)
  rescue
    ExUnit.AssertionError -> for view <- views, do: assert(shown(view, Map.keys(expected)) == expected)
  end

  defp saved(c, expected), do: assert(c |> stored() |> Map.take(Map.keys(expected)) == expected)

  defp leave(view) do
    html = settle(view)
    flush_all()
    kill_live(view)
    html
  end

  # Nobody is there any more, and what they had is stored
  defp ended(c, views) do
    for view <- views, do: leave(view)
    if pid = session(c), do: Process.exit(pid, :kill)
    await(fn -> session(c) == nil end)
  end

  defp back(c, who, html, typed \\ []) do
    view = open(c, who)
    page_returns(view, html, "article_form", typed)
    flush_all()
    settle(view)
    view
  end

  defp offered?(view), do: has_element?(view, "[data-testid=draft-notice]")

  defp loose(view), do: view |> element("[data-testid=loose-rows]") |> render()

  defp restore(view) do
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    flush_all()
    settle(view)
    view
  end

  # The places where an editor's stored work has none of `text`, which each place tells
  defp not_kept(c, who, text) do
    edits = for draft <- drafts(c[who]), edit <- draft.edits, do: edit.value
    edits = inspect(edits, limit: :infinity, printable_limit: :infinity)
    for place <- lists(), not String.contains?(edits, inspect(text.(place))), do: place
  end

  # Each event of a block whose page is behind has it drawn again, with the live preview
  test "a page that shows what there is is behind in nothing", c do
    {a, b} = editors(c)
    for place <- lists(), do: type(b, place, 1, "two by Bob")
    move(b, :block, 2, 0)
    for place <- lists(), do: await(fn -> "two by Bob" in shown(a, [place])[place] end)

    for step <- [fn -> settle(a) end, fn -> save(b) end], step.() do
      for view <- [a, b], "#entry_block_form-" <> uid = form <- block_forms(view) do
        params = view |> render() |> form_params(form)
        view |> element(form) |> render_change(Map.put(params, "_target", ~w(entry_block block description)))
        assert {uid, behind_in(view, uid)} == {uid, nil}
      end
    end
  end

  defp block_forms(view) do
    for id <- view |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^=entry_block_form-]", "id"),
        do: "#" <> id
  end

  defp behind_in(view, uid) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form.Block, _id, %{uid: ^uid} = assigns, _, _}} -> assigns[:caught_up]
      _ -> nil
    end)
  end

  describe "an editor whose page hasn't drawn a colleague's change yet" do
    changes = [
      move: ["three", "one", "two by Bob"],
      take_out: ["two by Bob", "three"],
      add: ["one", "two by Bob", "three", "new"]
    ]

    for {change, things} <- changes do
      @tag change: change, things: things, every_combination: change == :add
      test "types in the thing it was, and leaves the change (#{change})", c do
        {a, b} = views = editors(c)
        for place <- lists(), do: late(views, place, fn -> change(c, a, place) end, &type(b, place, 1, "two by Bob", &1))

        agree([a, b], everywhere(c.things))
        save(b)
        saved(c, everywhere(c.things))
      end
    end

    defp change(%{change: :move}, view, place), do: move(view, place, 2, 0)
    defp change(%{change: :add} = c, view, place), do: add(c, view, place, "new")
    defp change(%{change: :take_out}, view, place), do: take_out(view, place, 0)

    test "takes out or drags the thing it was, and leaves the change", c do
      {a, b} = views = editors(c)

      for place <- lists() do
        late(views, place, fn -> move(a, place, 2, 0) end, &take_out(b, place, 0, &1))
        late(views, place, fn -> take_out(a, place, 1) end, &move(b, place, 1, 0, &1))
      end

      agree([a, b], everywhere(["three"]))
    end

    # What `b` does with the page as it was before `change`
    defp late({a, b}, place, change, event) do
      html = render(b)
      change.()
      await(fn -> shown(a, [place]) == shown(b, [place]) end)
      event.(html)
      await(fn -> shown(a, [place]) == shown(b, [place]) end)
    end

    test "leaves what they have typed twice since", c do
      {a, b} = editors(c)

      for place <- lists() do
        html = render(b)
        for time <- ~w(once twice), do: type(a, place, 0, "#{time} by Ann")
        await(fn -> shown(a, [place]) == shown(b, [place]) end)
        type(b, place, 2, "three by Bob", html)
      end

      agree([a, b], everywhere(["twice by Ann", "two", "three by Bob"]))

      # In the other inputs of one block
      html = render(b)
      for time <- ~w(once twice), do: type(a, :block, 1, "#{time} by Ann")
      await(fn -> shown(a, [:block]) == shown(b, [:block]) end)
      type(b, :text, 1, "<p>Bob</p>", html)

      agree([a, b], %{block: ["twice by Ann", "twice by Ann", "three by Bob"]})
    end

    test "drags or takes out another, and leaves what they have typed twice since", c do
      {a, b} = editors(c)

      for place <- lists() do
        html = render(b)
        for time <- ~w(once twice), do: type(a, place, 0, "#{time} by Ann")
        await(fn -> shown(a, [place]) == shown(b, [place]) end)
        move(b, place, 2, 0, html)
        await(fn -> hd(shown(a, [place])[place]) == "three" end)

        html = render(b)
        for time <- ~w(thrice last), do: type(a, place, 1, "#{time} by Ann")
        await(fn -> shown(a, [place]) == shown(b, [place]) end)
        take_out(b, place, 2, html)
      end

      agree([a, b], everywhere(["three", "last by Ann"]))
    end

    test "drags one and then back before the page has drawn the first drag, and it is back", c do
      {a, b} = editors(c)

      for place <- lists() do
        html = render(a)
        move(a, place, 2, 0, html)
        move_back(a, place, 2, html)
        agree([a, b], %{place => ~w(one two three)})
      end
    end

    # So does the page of an older version, and a site's own list without an input for its order
    test "drags a thing also when the event names the form's first input", c do
      {a, b} = editors(c)

      for place <- [:cell, :block_picture, :picked] do
        html = render(a)
        add(c, b, place, "by Bob")
        drag_by_form(a, place, [2, 0, 1], html)
        agree([a, b], %{place => ["three", "by Bob", "one", "two"]})
        # Nothing else that is told of so is one
        drag_by_form(a, place, [0, 1, 2], html)
        agree([a, b], %{place => ["three", "by Bob", "one", "two"]})
      end
    end

    test "leaves the order a colleague has given the things when it types after a drag of its own", c do
      {a, b} = editors(c)

      for place <- [:cell, :block_picture, :picked] do
        html = render(a)
        move(a, place, 2, 0, html)
        agree([b], %{place => ~w(three one two)})
        move(b, place, 0, 2)
        move(b, place, 1, 0)
        agree([b], %{place => ~w(two one three)})
        type_dragged(a, place, [2, 0, 1], {0, "by Ann"}, html)
        agree([a, b], %{place => ["two", "by Ann", "three"]})
      end
    end

    # A page that hasn't heard that a block is gone is asked for what is typed in it, and has no
    # script here (`gone_block_typing_test.exs`).
    for behind <- [:page, :form] do
      @tag behind: behind
      test "has what they type in a thing that is gone (behind: the #{behind})", c do
        {a, b} = editors(c)
        places = if c.behind == :page, do: lists() -- [:block], else: lists()
        for place <- places, do: type_in_gone(c, {a, b}, place, [by("Bob", place)])
        agree([a, b], Map.take(everywhere(["one", "three"]), places))
        ended(c, [a, b])
        assert not_kept(c, :bob, by("Bob")) == lists() -- places
      end
    end

    for behind <- [:page, :form, :form_then_page] do
      for place <- [:cell, :block_picture, :picked] do
        @tag behind: behind, place: place
        test "is offered what they type in a #{place} that is gone at once (behind: the #{behind})", c do
          {a, b} = editors(c)
          type_in_gone(c, {a, b}, c.place, ["begun", by("Bob", c.place)])
          notice = "[data-testid=draft-notice] button[phx-click=draft_open]"
          await_selector(b, notice)
          b |> element(notice) |> render_click()
          panel = b |> element("[data-testid=draft-panel]") |> render()
          assert panel =~ by("Bob", c.place)
          # Once, as it was in the end
          refute panel =~ "begun"

          assert [_offer] =
                   b
                   |> render()
                   |> LazyHTML.from_document()
                   |> LazyHTML.query("button[phx-click=draft_review]")
                   |> Enum.to_list()

          refute offered?(a)
        end
      end
    end

    defp type_in_gone(%{behind: :page}, {a, b} = views, place, texts) do
      late(views, place, fn -> take_out(a, place, 1) end, fn html ->
        for text <- texts, do: type(b, place, 1, text, html)
      end)
    end

    defp type_in_gone(%{behind: :form_then_page} = c, {_a, b} = views, place, [first | texts]) do
      html = render(b)
      type_in_gone(%{c | behind: :form}, views, place, [first])
      await(fn -> length(shown(b, [place])[place]) == 2 end)
      for text <- texts, do: type(b, place, 1, text, html)
    end

    defp type_in_gone(%{behind: :form} = c, {a, b}, place, texts) do
      html = render(b)
      typed = for text <- texts, do: fn -> type(b, place, 1, text, html) end
      in_order(c.article, [fn -> take_out(a, place, 1) end | typed])
    end
  end

  describe "what an editor who has left had typed in a thing that a colleague takes out" do
    for saved? <- [false, true] do
      @tag saved: saved?
      test "is theirs (saved: #{saved?})", c do
        {a, b} = editors(c)
        for place <- lists(), do: type(a, place, 1, by("Ann", place))
        leave(a)
        agree([b], everywhere(["one", by("Ann"), "three"]))
        for place <- lists(), do: take_out(b, place, 1)
        if c.saved, do: save(b)
        ended(c, [b])

        assert not_kept(c, :ann, by("Ann")) == []
        assert titles_of_nothing(c) == []
        a = open(c, :ann)

        # What a save took out has no place to go back to, and no button says it has
        if c.saved do
          a |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
          assert has_element?(a, "[data-testid=draft-stays]")
          refute has_element?(a, "[data-testid=draft-panel] button[phx-click=draft_restore]")
          agree([a], everywhere(["one", "three"]))
        else
          agree([restore(a)], everywhere(["one", by("Ann"), "three"]))
        end

        assert not_kept(c, :ann, by("Ann")) == []
      end

      # A colleague's row takes nothing of theirs along
      @tag saved: saved?, every_combination: not saved?
      test "is theirs too when it was the colleague's own, not stored yet (saved: #{saved?})", c do
        {a, b} = editors(c)
        for place <- lists(), do: add(c, a, place, by("Ann", place))
        agree([b], everywhere(["one", "two", "three", by("Ann")]))
        for place <- lists(), do: type(b, place, 3, by("Bob", place))
        leave(b)
        for place <- lists(), do: take_out(a, place, 3)
        if c.saved, do: save(a)
        ended(c, [a])
        assert not_kept(c, :bob, by("Bob")) == []
        assert not_kept(c, :ann, by("Bob")) == lists()
      end
    end

    test "is theirs when the block that the thing was in goes later", c do
      {a, b} = editors(c)
      places = [:cell, :block_picture, :picked]
      for place <- places, do: type(a, place, 1, by("Ann", place))
      leave(a)
      agree([b], Map.take(everywhere(["one", by("Ann"), "three"]), places))
      for place <- places, do: take_out(b, place, 1)
      for uid <- ~w(table album picks), do: blocks(b, event: "delete_block", uid: uid)
      agree([b], Map.take(everywhere([]), places))
      flush_all()
      assert not_kept(c, :ann, by("Ann")) == [:item, :quote, :picture, :block]
    end
  end

  describe "a page that is back once the session is gone" do
    test "has what its editor added, and leaves out nothing and brings back nothing of a colleague's", c do
      a = open(c, :ann)
      for place <- lists(), do: add(c, a, place, by("Ann", place))
      html = settle(a)
      ended(c, [a])

      b = open(c, :bob)
      for place <- lists(), do: take_out(b, place, 1)
      for place <- lists(), do: add(c, b, place, by("Bob", place), 4)
      save(b)

      a = back(c, :ann, html)
      agree([a, b], everywhere(["one", "three", by("Ann"), by("Bob")]))
      refute offered?(a)
      save(a)
      saved(c, everywhere(["one", "three", by("Ann"), by("Bob")]))
    end

    # Known: a row of the entry's that its editor had added, and that was never stored,
    # comes back as text to copy. In a block it is a row again.
    test "leaves out what a colleague has taken out, and gives it back when it is asked for", c do
      {a, b} = editors(c)
      for place <- lists(), do: add(c, a, place, "new " <> by("Ann", place))
      for place <- lists(), do: type(a, place, 0, by("Ann", place))
      html = settle(a)
      agree([b], everywhere([by("Ann"), "two", "three", &("new " <> by("Ann", &1))]))
      for place <- lists(), do: take_out(b, place, 3)
      ended(c, [a, b])

      a = back(c, :ann, html)
      agree([a], everywhere([by("Ann"), "two", "three"]))
      assert not_kept(c, :ann, &("new " <> by("Ann", &1))) == []
      to_copy? = fn -> for place <- [:item, :quote, :picture], do: assert(loose(a) =~ "new #{place} by Ann") end
      to_copy?.()

      restore(a)
      to_copy?.()

      in_blocks =
        Map.new([:cell, :block_picture, :picked, :block], &{&1, [by("Ann", &1), "two", "three", "new #{&1} by Ann"]})

      agree([a], Map.merge(everywhere([by("Ann"), "two", "three"]), in_blocks))
      # Nobody types who has put a picture in
      refute loose(a) =~ "Creator"
    end

    for ended? <- [false, true], saved? <- [false, true] do
      @tag ended: ended?, saved: saved?, every_combination: ended? == saved?
      test "leaves what a colleague has typed over its editor's (session ended: #{ended?}, saved: #{saved?})", c do
        {a, b} = editors(c)
        for place <- places(), do: type(a, place, 0, by("Ann", place))
        html = leave(a)
        if c.ended, do: ended(c, [b])
        b = if c.ended, do: open(c, :bob), else: b
        for place <- places(), text <- ["first", by("Bob", place)], do: type(b, place, 0, text)
        if c.saved, do: save(b)
        a = back(c, :ann, html)
        agree([a, b], everywhere([by("Bob"), "two", "three"], by("Bob")))
        # A session that was there saw them typed one after the other
        assert not_kept(c, :ann, by("Ann")) == if(c.ended, do: [], else: lists())
      end
    end

    for first <- [:ann, :bob] do
      @tag first: first
      test "has everybody's, whoever is first (#{first})", c do
        {a, b} = editors(c)
        for place <- places(), do: type(a, place, 0, by("Ann", place))
        for place <- lists(), do: take_out(b, place, 1)
        for place <- lists(), do: add(c, a, place, "new")
        for place <- lists(), do: move(b, place, 2, 0)
        expected = everywhere(["new", by("Ann"), "three"], by("Ann"))
        agree([a, b], expected)
        html = %{ann: settle(a), bob: settle(b)}
        ended(c, [a, b])
        views = for who <- [c.first | [:ann, :bob] -- [c.first]], do: back(c, who, html[who])
        agree(views, expected)
      end
    end

    test "has nothing on offer when all of it is there again", c do
      a = open(c, :ann)
      for place <- places(), do: type(a, place, 0, by("Ann", place))
      for place <- lists(), do: take_out(a, place, 1)
      for place <- lists(), do: add(c, a, place, "new")
      for place <- lists(), do: move(a, place, 2, 0)
      html = settle(a)
      ended(c, [a])
      a = back(c, :ann, html)
      agree([a], everywhere(["new", by("Ann"), "three"], by("Ann")))

      refute offered?(a)
      assert [_] = drafts(c.ann)
      save(a)
      saved(c, everywhere(["new", by("Ann"), "three"], by("Ann")))
    end
  end

  # The next session goes on from the drafts of the one that died, and hears what its
  # editors had done since.
  #
  # Known: a block that its editor had put in and takes out is offered
  test "what an editor takes back as the session dies is not offered again", c do
    a = open(c, :ann)
    for place <- lists(), do: type(a, place, 0, by("Ann", place))
    for place <- lists(), do: add(c, a, place, "new")
    assert not_kept(c, :ann, by("Ann")) == []
    hold_session(c.article)

    with_call_timeout(50, fn ->
      for place <- lists(), do: type(a, place, 0, "one")
      for place <- lists(), do: take_out(a, place, 3)
    end)

    kill_session(c.article)
    await_joined(a, c.article)
    agree([a], everywhere(~w(one two three)))
    leave(a)
    assert not_kept(c, :ann, by("Ann")) == lists()

    known =
      for draft <- drafts(c.ann),
          edit <- draft.edits,
          do: Enum.take(edit.address, 2) ++ [is_map_key(edit.value, "inserted")]

    assert known == [["blocks", "blocks", true]]
  end

  describe "what an editor's offered work puts back" do
    test "is where they put it, among what a colleague has done to the others", c do
      a = open(c, :ann)

      for place <- lists() do
        add(c, a, place, "new")
        move(a, place, 3, 1)
      end

      ended(c, [a])
      b = open(c, :bob)
      for place <- lists(), do: move(b, place, 2, 0)
      save(b)
      a = restore(open(c, :ann))
      agree([a, b], everywhere(["three", "one", "new", "two"]))
      refute offered?(a)
    end

    test "is nothing for what they, or a colleague, have set back to what is stored", c do
      {a, b} = editors(c)
      for place <- places(), do: type(a, place, 0, by("Ann", place))
      agree([b], everywhere([by("Ann"), "two", "three"], by("Ann")))
      for place <- places(), do: type(b, place, 0, "one")
      for place <- lists(), do: type(a, place, 2, by("Ann", place))
      for place <- lists(), do: type(a, place, 2, "three")
      ended(c, [a, b])

      for who <- [:ann, :bob], do: assert(drafts(c[who]) == [])
    end

    test "is not offered once somebody has saved the same", c do
      a = open(c, :ann)
      for place <- places(), do: type(a, place, 0, "alike")
      for place <- lists(), do: take_out(a, place, 1)
      ended(c, [a])
      a = open(c, :ann)
      assert offered?(a)
      ended(c, [a])

      b = open(c, :bob)
      for place <- places(), do: type(b, place, 0, "alike")
      for place <- lists(), do: take_out(b, place, 1)
      save(b)
      ended(c, [b])
      assert drafts(c.ann) != []
      refute offered?(open(c, :ann))
      assert drafts(c.ann) == []
    end
  end

  describe "a save" do
    test "leaves nothing of what it stored on offer, whoever's it is", c do
      {a, b} = editors(c)
      # Neither the form nor the database takes a null character
      for place <- places(), do: type(a, place, 0, "by\0Ann")
      for place <- lists(), do: take_out(a, place, 1)
      for place <- lists(), do: add(c, a, place, "new")
      for place <- lists(), do: move(a, place, 2, 0)
      leave(a)
      expected = everywhere(["new", "byAnn", "three"], "byAnn")
      agree([b], expected)
      save(b)
      saved(c, expected)
      assert drafts(c.ann) == []
      refute offered?(open(c, :ann))
    end

    # What each had is stored as a draft, and nobody has said that it is saved
    test "leaves nothing on offer when the server stops right after it", c do
      {a, b} = editors(c)
      for place <- places(), do: type(a, place, 0, by("Ann", place))
      for place <- lists(), do: type(b, place, 2, by("Bob", place))
      for place <- lists(), do: take_out(b, place, 1)
      for place <- lists(), do: add(c, a, place, "new")
      for place <- lists(), do: move(a, place, 2, 0)
      expected = everywhere(["new", by("Ann"), by("Bob")], by("Ann"))
      agree([a, b], expected)
      flush_all()

      test = self()
      after_save(a, fn _entry, _user -> tap(:ok, fn _ -> hold(test) end) end)
      push_save(a, "article_form", %{"stay" => true})
      assert_push_event(a, "b:submit", %{token: token}, 5_000)
      spawn(fn -> push_save(a, "article_form", %{"token" => token}) end)
      assert_receive {:written, _writer}, 5_000
      Process.exit(session(c), :kill)
      for view <- [a, b], do: kill_live(view)
      await(fn -> session(c) == nil end)

      saved(c, expected)
      assert drafts(c.ann) != []
      for who <- [:ann, :bob], do: refute(offered?(settled(open(c, who))))
      for who <- [:ann, :bob], do: assert(drafts(c[who]) == [])
    end

    defp settled(view), do: tap(view, &settle/1)

    test "leaves to be saved what the site's code drops, everybody's", c do
      {a, b} = editors(c)
      for place <- places(), do: type(a, place, 0, by("Ann", place))
      for place <- lists(), do: take_out(b, place, 1)
      for place <- lists(), do: add(c, a, place, "new")
      in_update(a, &%{&1 | changes: %{}})
      save(a)
      saved(c, everywhere(~w(one two three), "one"))
      expected = everywhere([by("Ann"), "three", "new"], by("Ann"))
      agree([a, b], expected)
      assert not_kept(c, :ann, by("Ann")) == []
      save(b)
      saved(c, expected)
      for who <- [:ann, :bob], do: assert(drafts(c[who]) == [])
    end

    # Between the two requests of a save its rows are collected
    for typist <- [:ann, :bob], moment <- [:collected, :written], {typist, moment} != {:ann, :written} do
      @tag typist: typist, moment: moment, every_combination: typist == :ann
      test "leaves what #{typist} types when it has #{moment} the rest", c do
        views = {a, b} = editors(c)
        typist = elem(views, if(c.typist == :ann, do: 0, else: 1))
        for place <- places(), do: type(a, place, 0, "first")
        agree([b], everywhere(~w(first two three), "first"))
        on = fn -> for place <- places(), do: type(typist, place, 0, "on") end
        test = self()
        # While the form that saves waits for its own callback
        written = fn _entry, _user -> tap(:ok, fn _ -> hold(test) end) end
        if c.moment == :written, do: after_save(a, written)

        push_save(a, "article_form", %{"stay" => true})
        assert_push_event(a, "b:submit", %{token: token}, 5_000)
        if c.moment == :collected, do: on.()
        writes = Task.async(fn -> push_save(a, "article_form", %{"token" => token}) end)

        if c.moment == :written do
          assert_receive {:written, writer}, 5_000
          on.()
          send(writer, :go_on)
        end

        Task.await(writes)
        agree([a, b], everywhere(~w(on two three), "on"))
        save(b)
        saved(c, everywhere(~w(on two three), "on"))
        for who <- [:ann, :bob], do: assert(drafts(c[who]) == [])
      end
    end

    defp hold(test) do
      send(test, {:written, self()})
      assert_receive :go_on, 5_000
    end

    test "leaves a colleague in the thing they type in, which it stores for the first time", c do
      {a, b} = editors(c)
      for place <- lists(), do: add(c, a, place, "new")
      agree([b], everywhere(~w(one two three new)))
      html = render(b)
      save(a)
      settle(b)
      for place <- lists(), do: type(b, place, 3, by("Bob", place), html)
      agree([a, b], everywhere(["one", "two", "three", by("Bob")]))
      save(b)
      saved(c, everywhere(["one", "two", "three", by("Bob")]))
    end
  end

  describe "two editors at once" do
    @tag :empty
    test "each start a list, and both things are there, once", c do
      {a, b} = editors(c)

      for place <- lists() do
        in_order(c.article, [fn -> add_only(c, a, place, 3) end, fn -> add_only(c, b, place, 4) end])
        await(fn -> length(shown(a, [place])[place]) == 2 and length(shown(b, [place])[place]) == 2 end)
        type(a, place, 0, by("Ann", place))
        type(b, place, 1, by("Bob", place))
      end

      agree([a, b], everywhere([by("Ann"), by("Bob")]))
      save(b)
      saved(c, everywhere([by("Ann"), by("Bob")]))
    end

    for {change, things} <- [add: ~w(three one two), take_out: ~w(three one)] do
      @tag change: change, things: things, every_combination: change == :take_out
      test "drag one thing and #{change} another, and both are done", c do
        {a, b} = editors(c)

        for place <- lists() do
          html = render(b)
          other = if c.change == :add, do: &add_only(c, a, &1, 3), else: &take_out(a, &1, 1)
          in_order(c.article, [fn -> move(b, place, 2, 0, html) end, fn -> other.(place) end])
          old = &Enum.filter(shown(&1, [place])[place], fn thing -> thing in ~w(one two three) end)
          for view <- [a, b], do: await(fn -> old.(view) == c.things end)
        end
      end
    end

    test "take out and drag the same thing, and it is gone", c do
      {a, b} = editors(c)

      for place <- lists() do
        html = render(b)
        in_order(c.article, [fn -> take_out(a, place, 1) end, fn -> move(b, place, 1, 0, html) end])
      end

      agree([a, b], everywhere(~w(one three)))
      save(b)
      saved(c, everywhere(~w(one three)))
    end

    test "go on when the session dies under them", c do
      {a, b} = editors(c)
      for place <- places(), do: type(a, place, 0, by("Ann", place))
      for place <- lists(), do: take_out(b, place, 1)
      for place <- lists(), do: add(c, a, place, "new")
      for place <- lists(), do: move(b, place, 2, 0)
      pid = session(c)
      Process.exit(pid, :kill)
      await(fn -> session(c) not in [nil, pid] end)
      expected = everywhere(["new", by("Ann"), "three"], by("Ann"))
      agree([a, b], expected)
      for place <- lists(), do: type(b, place, 0, by("Bob", place))
      expected = Map.merge(expected, everywhere([by("Bob"), by("Ann"), "three"]))
      agree([a, b], expected)
      save(a)
      saved(c, expected)
      for who <- [:ann, :bob], do: assert(drafts(c[who]) == [])
    end
  end

  test "a text that something else has written stays beside what an editor has typed in another", c do
    a = open(c, :ann)
    places = [:cell, :block_picture, :picked]
    for place <- places, do: type(a, place, 0, by("Ann", place))
    write_elsewhere(c.article)
    expected = Map.take(everywhere([by("Ann"), "elsewhere", "three"]), places)
    agree([a], expected)
    save(a)
    saved(c, expected)
  end

  defp write_elsewhere(%{id: id} = article) do
    blocks = for %{block: block} <- EditSession.saved_rows(Article, id).blocks, into: %{}, do: {block.uid, block}
    %{vars: [cell]} = Enum.at(blocks["table"].table_rows, 1)
    cell |> Changeset.change(value: "elsewhere") |> Repo.update!()

    [%{data: %{data: data} = album} = ref] = blocks["album"].refs
    titles = List.update_at(data.gallery_object_overrides, 1, &%{&1 | title: "elsewhere"})
    ref |> Changeset.change(data: %{album | data: %{data | gallery_object_overrides: titles}}) |> Repo.update!()

    picks = Repo.preload(blocks["picks"], block_identifiers: :identifier)
    entry = picks.block_identifiers |> Enum.sort_by(& &1.sequence) |> Enum.at(1) |> Map.fetch!(:identifier)
    metas = Map.put(picks.identifier_metas, "#{inspect(entry.schema)}_#{entry.entry_id}", %{"note" => "elsewhere"})
    picks |> Changeset.change(identifier_metas: metas) |> Repo.update!()
    EditSession.sync_saved(article)
  end

  describe "things that are gone" do
    test "from the stored entry stay away, whatever an editor had done to them", c do
      a = open(c, :ann)
      for place <- lists(), do: type(a, place, 1, by("Ann", place))
      for place <- lists(), do: add(c, a, place, "new")
      take_out_elsewhere(c.article)
      expected = everywhere(~w(one three new))
      agree([a], Map.delete(expected, :block))
      # Who wrote in a block is told, and can put it back
      a |> element("[data-testid=taken-out] button", "Put it back") |> render_click()
      await(fn -> length(shown(a, [:block]).block) == 4 end)
      assert Enum.sort(shown(a, [:block]).block) == Enum.sort(["one", "three", "new", "block by Ann"])
      assert not_kept(c, :ann, by("Ann")) == []
      save(a)
      saved(c, Map.delete(expected, :block))
    end

    defp take_out_elsewhere(%{id: id} = article) do
      stored = Article |> Repo.get!(id) |> Repo.preload([:items, photos: :gallery_objects])
      second = &(&1 |> Enum.sort_by(fn row -> row.sequence end) |> Enum.at(1))
      Repo.delete!(second.(stored.items))
      Repo.delete!(second.(stored.photos.gallery_objects))
      stored |> Changeset.change(quotes: List.delete_at(stored.quotes, 1)) |> Repo.update!()
      blocks = for %{block: block} <- EditSession.saved_rows(Article, id).blocks, into: %{}, do: {block.uid, block}
      Repo.delete!(blocks["two"])
      Repo.delete!(second.(blocks["table"].table_rows))
      Repo.delete!(second.(hd(blocks["album"].refs).gallery.gallery_objects))
      Repo.delete!(second.(Repo.preload(blocks["picks"], :block_identifiers).block_identifiers))
      EditSession.sync_saved(article)
    end

    test "from their places are where the stored entry has them, and what is new beside its neighbour", c do
      {a, b} = editors(c)
      for place <- lists(), do: add(c, a, place, "new")
      turn_round_elsewhere(c.article)
      expected = everywhere(~w(three new two one))
      agree([a, b], expected)
      save(a)
      saved(c, expected)
    end

    defp turn_round_elsewhere(%{id: id} = article) do
      stored = Article |> Repo.get!(id) |> Repo.preload([:items, photos: :gallery_objects])
      stored |> Changeset.change(quotes: Enum.reverse(stored.quotes)) |> Repo.update!()
      entry_blocks = EditSession.saved_rows(Article, id).blocks
      apart = ~w(table album picks)
      [table, album, picks] = for uid <- apart, %{block: %{uid: ^uid} = block} <- entry_blocks, do: block
      blocks = Enum.reject(entry_blocks, &(&1.block.uid in apart))

      for rows <- [
            stored.items,
            stored.photos.gallery_objects,
            blocks,
            table.table_rows,
            hd(album.refs).gallery.gallery_objects,
            Repo.preload(picks, :block_identifiers).block_identifiers
          ],
          {row, n} <- rows |> Enum.sort_by(& &1.sequence, :desc) |> Enum.with_index(),
          do: row |> Changeset.change(sequence: n) |> Repo.update!()

      EditSession.sync_saved(article)
    end

    test "are not those that were added to the stored entry as its editor dragged the others", c do
      a = open(c, :ann)
      drag_during(a, [:cell, :block_picture, :picked], fn -> add_elsewhere(c) end)
      expected = %{cell: ["three", "new", "one", "two"], block_picture: ["three", nil, "one", "two"]}
      expected = Map.put(expected, :picked, ["three", "", "one", "two"])
      agree([a], expected)
      save(a)
      saved(c, expected)
    end

    defp add_elsewhere(%{article: %{id: id} = article} = c) do
      blocks = for %{block: block} <- EditSession.saved_rows(Article, id).blocks, into: %{}, do: {block.uid, block}
      [%{vars: [cell]} = row | _] = blocks["table"].table_rows
      new = [id: nil, sequence: 3]
      row = Repo.insert!(struct!(row, [sync_uid: "row-new", vars: []] ++ new) |> Ecto.put_meta(state: :built))
      Repo.insert!(struct!(cell, id: nil, value: "new", table_row_id: row.id) |> Ecto.put_meta(state: :built))
      [%{gallery: %{id: gallery}}] = blocks["album"].refs
      picture = %Brando.Galleries.GalleryObject{gallery_id: gallery, image_id: Enum.at(c.images, 3).id, sequence: 3}
      Repo.insert!(%{picture | creator_id: c.bob.id})
      pick = %Brando.Content.BlockIdentifier{block_id: blocks["picks"].id, sequence: 3}
      Repo.insert!(%{pick | identifier_id: Enum.at(c.entries, 3).id})
      EditSession.sync_saved(article)
    end

    # The entry's session goes on beside the revision's page, and has what was done since
    test "with a revision that is put back stay when a colleague has typed in them since it was opened", c do
      number = revision!(c.article, c.ann)
      {a, b} = editors(c)
      for place <- lists(), do: add(c, a, place, "new")
      save(a)
      # On pages that have it as it is saved
      ended(c, [a, b])
      b = open(c, :bob)
      agree([b], everywhere(~w(one two three new)))
      a = open(c, :ann, "?revision=#{number}")
      for place <- lists(), do: type(b, place, 3, by("Bob", place))
      leave(b)
      save(a)
      agree([a], everywhere(["one", "two", "three", by("Bob")]))
      saved(c, everywhere(["one", "two", "three", by("Bob")]))
    end

    # The lists of an entry itself: embedded_row_sequences_test.exs
    test "or have moved are where a page drags them, or takes them out, offline", c do
      {a, b} = editors(c)
      places = [:cell, :block_picture, :picked]
      html = leave(a)
      for place <- places, do: add(c, b, place, "new")
      for place <- places, do: type(b, place, 2, by("Bob", place))
      # two first, and then without one
      typed = for place <- places, change <- [{"sort", [1, 0, 2]}, {"drop", [0]}], do: listed_offline(html, place, change)
      a = back(c, :ann, html, typed)
      expected = Map.take(everywhere(["two", by("Bob"), "new"]), places)
      agree([a, b], expected)
      # and once more, when the page did not hear that it was taken
      hand_typing(a, "article_form", typed)
      settle(a)
      agree([a, b], expected)
      save(b)
      saved(c, expected)
      assert titles_of_nothing(c) == []
    end

    test "stay when a colleague has typed in them since, and the page took them out offline", c do
      {a, b} = editors(c)
      places = [:cell, :block_picture, :picked]
      html = leave(a)
      for place <- places, do: type(b, place, 1, by("Bob", place))

      typed =
        for place <- places do
          held = html |> typed_offline(place, 1, "two") |> Map.take(~w(name rows)) |> Map.put("was", "two")
          html |> listed_offline(place, {"drop", [1]}) |> Map.put("holds", [held])
        end

      a = back(c, :ann, html, typed)
      agree([a, b], Map.take(everywhere(["one", by("Bob"), "three"]), places))
      a |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
      agree([a, b], Map.take(everywhere(~w(one three)), places))
    end

    for ended? <- [false, true] do
      @tag titles: false, ended: ended?
      test "have what a page typed offline for a picture without a title (session ended: #{ended?})", c do
        {a, b} = editors(c)
        html = leave(a)
        if c.ended, do: ended(c, [b]), else: move(b, :block_picture, 2, 0)
        typed = for {index, text} <- [{0, ""}, {1, "by Ann"}], do: typed_offline(html, :block_picture, index, text)
        a = back(c, :ann, html, typed)
        agree([a], %{block_picture: if(c.ended, do: [nil, "by Ann", nil], else: [nil, nil, "by Ann"])})
        refute offered?(a)
      end
    end

    # An entry's picture has no input that a page could send again: its texts are sent by
    # an event of their own
    test "or have moved are where a page finds what it typed offline, or not", c do
      {a, b} = editors(c)
      html = leave(a)

      typed =
        for place <- places() -- [:picture],
            index <- [0, 1],
            do: typed_offline(html, place, index, "#{place} #{index} by Ann")

      for place <- lists(), do: take_out(b, place, 1)
      for place <- lists(), do: move(b, place, 1, 0)
      a = back(c, :ann, html, typed)
      agree([a, b], but(everywhere(["three", &"#{&1} 0 by Ann"], "field 1 by Ann"), %{picture: ~w(three one)}))
      loose = a |> element("[data-testid=loose-rows]") |> render()
      for place <- [:item, :quote], do: assert(loose =~ "#{place} 1 by Ann")
      a |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      offer = a |> element("[data-testid=draft-panel]") |> render()
      for place <- [:cell, :block_picture, :picked, :block], do: assert(offer =~ "#{place} 1 by Ann")
    end

    # A session that has just begun has the block as it is stored
    for place <- [:cell, :block_picture, :picked] do
      @tag place: place
      test "are so for a page that typed in a #{place} offline also once the session is gone", c do
        {a, b} = editors(c)
        html = leave(a)
        take_out(b, c.place, 1)
        save(b)
        ended(c, [b])
        a = back(c, :ann, html, [typed_offline(html, c.place, 1, "#{c.place} by Ann")])
        agree([a], %{c.place => ~w(one three)})
        a |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
        assert a |> element("[data-testid=draft-panel]") |> render() =~ "#{c.place} by Ann"
      end
    end
  end
end

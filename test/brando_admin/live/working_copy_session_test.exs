defmodule BrandoAdmin.WorkingCopySessionTest do
  # A revision opened as a working copy is edited in a session of its own. One
  # save settles it there and what it replaced in the entry's session, whether
  # the write is refused, partial or overlaps another editor's.
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, text_path: 0, type: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]
  import Brando.TwoArticleEditors

  alias Brando.EditSession
  alias Brando.SyncTest.Article

  setup :two_editors

  # A revision of an article that has moved on since, opened by Ann over
  # unsaved work of hers
  defp opened(c) do
    number = revision!(c.article, c.ann)
    type(c.a, "one", "<p>Moved on</p>")
    describe(c.a, "two", "Moved on")
    type_title(c.a, "Moved on")
    save(c.a)
    assert hd(stored(c.article)) == {"one", nil, "<p>Moved on</p>"}

    type(c.a, "one", "<p>Discarded by Ann</p>")
    type_title(c.a, "Discarded by Ann")
    describe(c.b, "three", "By Bob, before")
    await(fn -> description(c.a, "three") == "By Bob, before" end)
    load_revision(c.a, number)
    await(fn -> shown_text(c.a, "one") == "<p>one</p>" end)
    assert title(c.a) == "Blocks"
    number
  end

  defp discarded?(article), do: inspect(state(article)) =~ "Discarded" or unsaved_title(article) == "Discarded by Ann"

  test "what is typed in a working copy stays out of the entry's session", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    type_title(c.a, "In the copy")

    assert shown_text(c.b, "one") == "<p>Discarded by Ann</p>"
    assert {title(c.b), shown_text(c.b, "two")} == {"Discarded by Ann", "<p>two</p>"}
    refute inspect(state(c.article)) =~ "In the copy"
    assert unsaved(c.article, "one") == [c.ann.id]

    # its session dying loses none of it
    %{private_session: id} = form_assigns(c.a)
    ref = EditSession.ref(Article, id)
    pid = EditSession.whereis(ref)
    Process.exit(pid, :kill)
    await(fn -> EditSession.whereis(ref) not in [nil, pid] end)
    settle(c.a)
    type(c.a, "three", "<p>In the copy too</p>")
    save(c.a)
    assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the copy</p>", "<p>In the copy too</p>"]
    assert Repo.reload!(c.article).title == "In the copy"
  end

  @tag :capture_log
  test "a refused save settles neither session, and the next one settles both", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    describe(c.b, "one", "By Bob, after")
    type_title(c.a, "")
    save(c.a)

    assert hd(stored(c.article)) == {"one", nil, "<p>Moved on</p>"}
    assert shown_text(c.a, "two") == "<p>In the copy</p>"
    assert form_assigns(c.a).working_copy != nil
    assert discarded?(c.article)
    assert unsaved(c.article, "one") == Enum.sort([c.ann.id, c.bob.id])

    type_title(c.a, "Saved copy")
    save(c.a)

    assert stored(c.article) == [
             {"one", nil, "<p>one</p>"},
             {"two", nil, "<p>In the copy</p>"},
             {"three", nil, "<p>three</p>"}
           ]

    assert Repo.reload!(c.article).title == "Saved copy"
    refute discarded?(c.article)

    # Bob's work from before the copy was opened went with it. What he did
    # since is still his, and in both forms.
    assert unsaved(c.article, "three") == []
    assert unsaved(c.article, "one") == [c.bob.id]

    for view <- [c.a, c.b] do
      await(fn -> {shown_text(view, "one"), description(view, "one")} == {"<p>one</p>", "By Bob, after"} end)
      await(fn -> {title(view), description(view, "three")} == {"Saved copy", ""} end)
    end

    save(c.b)
    assert hd(stored(c.article)) == {"one", "By Bob, after", "<p>one</p>"}
    assert state(c.article).authors == %{}
  end

  test "what the site's code drops from a working copy is offered as a draft of its own", c do
    number = opened(c)
    type(c.a, "two", "<p>Kept</p>")
    describe(c.a, "three", "Dropped")
    type_title(c.a, "Kept")
    describe(c.b, "two", "By Bob, after")

    in_update(c.a, fn changeset ->
      # typed while the save runs
      describe(c.b, "one", "By Bob meanwhile")
      update_in(changeset.changes.entry_blocks, &without(&1, "three", [:description]))
    end)

    save(c.a)
    assert List.last(stored(c.article)) == {"three", nil, "<p>three</p>"}
    refute discarded?(c.article)
    assert {unsaved(c.article, "one"), unsaved(c.article, "two")} == {[c.bob.id], [c.bob.id]}
    assert unsaved(c.article, "three") == []

    # Ann's form is the entry's again, with Bob's work in it
    assert form_assigns(c.a).working_copy == nil
    await(fn -> description(c.a, "one") == "By Bob meanwhile" end)
    assert {title(c.a), description(c.a, "two"), description(c.a, "three")} == {"Kept", "By Bob, after", ""}

    assert [draft] = drafts(c.ann)
    assert draft.payload["working_copy"]["revision"] == number
    assert [{["blocks", "blocks", "three"], value}] = Map.to_list(edits(draft))
    assert [%{"value" => "Dropped"}] = value["fields"]
  end

  test "a colleague's save while the copy is open leaves the copy's save its own", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    describe(c.b, "three", "Saved by Bob")
    save(c.b)
    # the entry's session wrote everything it had
    assert stored(c.article) == [
             {"one", nil, "<p>Discarded by Ann</p>"},
             {"two", "Moved on", "<p>two</p>"},
             {"three", "Saved by Bob", "<p>three</p>"}
           ]

    describe(c.b, "three", "By Bob, after his save")
    save(c.a)
    assert [{"one", nil, "<p>one</p>"}, {"two", nil, "<p>In the copy</p>"}, {"three", _, _}] = stored(c.article)
    assert Repo.reload!(c.article).title == "Blocks"
    assert state(c.article).authors |> Map.keys() == ["three"]
    for view <- [c.a, c.b], do: await(fn -> description(view, "three") == "By Bob, after his save" end)
  end

  test "a colleague's save that collected before the copy's was stored writes the copy's rows", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    describe(c.b, "three", "By Bob, after")
    push_save(c.b, "article_form", %{"stay" => true})
    assert_push_event(c.b, "b:submit", %{token: token}, 5_000)

    save(c.a)
    await(fn -> shown_text(c.b, "two") == "<p>In the copy</p>" end)
    push_save(c.b, "article_form", %{"token" => token})
    assert_push_event(c.b, "b:submit", %{token: again}, 5_000)
    push_save(c.b, "article_form", %{"token" => again})
    settle(c.b)

    assert stored(c.article) == [
             {"one", nil, "<p>one</p>"},
             {"two", nil, "<p>In the copy</p>"},
             {"three", "By Bob, after", "<p>three</p>"}
           ]

    assert state(c.article).authors == %{}
  end

  # Nobody else is there, and the entry's session waits for somebody
  test "leaving the copy for what was unsaved before it finds that work in its session, and it stays stored", c do
    opened(c)
    session = c.article |> EditSession.ref_for() |> EditSession.whereis()
    grace = fn ms -> :sys.replace_state(session, &%{&1 | grace_ms: ms}) end
    grace.(30_000)
    kill_live(c.b)
    [draft] = Enum.reject(drafts(c.ann), & &1.payload["working_copy"])
    before = edits(draft)
    assert %{["title"] => _, ["blocks", "blocks", "one"] => _} = before

    Phoenix.LiveView.send_update(c.a.pid, BrandoAdmin.Components.Form, id: "article_form", event: "recheck_reads")
    settle(c.a)
    c.a |> with_target(cid_of(c.a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => draft.id})
    await(fn -> title(c.a) == "Discarded by Ann" and shown_text(c.a, "one") == "<p>Discarded by Ann</p>" end)
    grace.(0)
    assert EditSession.whereis(EditSession.ref_for(c.article)) == session

    type(c.a, "two", "<p>Since</p>")

    now =
      c.ann |> drafts() |> Enum.reject(& &1.payload["working_copy"]) |> Enum.map(&edits/1) |> Enum.reduce(&Map.merge/2)

    assert Map.keys(now) == Enum.sort([["blocks", "blocks", "two"] | Map.keys(before)])
    assert now[["title"]] == before[["title"]]
  end

  # The boundary goes with the copy: opened again from its draft, it still
  # replaces what it did, and nothing done since.
  test "a working copy restored after a reload keeps what others have done since it was first opened", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    describe(c.b, "one", "By Bob, after")
    type_title(c.b, "By Bob, after")

    kill_live(c.a)
    a = open(c.conn, c.article)
    assert title(a) == "By Bob, after"
    copy = Enum.find(drafts(c.ann), & &1.payload["working_copy"])
    a |> with_target(cid_of(a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => copy.id})
    await(fn -> shown_text(a, "two") == "<p>In the copy</p>" end)
    settle(a)
    save(a)

    assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the copy</p>", "<p>three</p>"]
    refute discarded?(c.article)
    assert unsaved(c.article, "one") == [c.bob.id]
    assert unsaved_title(c.article) == "By Bob, after"
    for view <- [a, c.b], do: await(fn -> description(view, "one") == "By Bob, after" end)
  end

  # The copy's session can be there still when the page is back, or be gone
  for back <- [:reconnect, :restart] do
    test "what is typed offline in a copy is in the copy after a #{back}, and in nobody's entry", c do
      number = opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      drafts(c.ann)
      html = render(c.a)
      copy = EditSession.whereis(EditSession.ref(Article, form_assigns(c.a).private_session))
      if unquote(back) == :reconnect, do: :sys.replace_state(copy, &%{&1 | grace_ms: 30_000})
      kill_live(c.a)

      if unquote(back) == :restart do
        monitor = Process.monitor(copy)
        assert_receive {:DOWN, ^monitor, _, _, _}
      end

      a = open(c.conn, c.article)

      typed = [
        typed_input("article[title]", "Copy, offline"),
        typed_in_block(html, "two", "blocks", text_path(), "<p>Two, offline</p>"),
        typed_in_block(html, "three", "blocks", text_path(), "<p>Three, offline</p>")
      ]

      page_returns(a, html, "article_form", typed)
      await(fn -> shown_text(a, "three") == "<p>Three, offline</p>" end)
      assert {title(a), shown_text(a, "two")} == {"Copy, offline", "<p>Two, offline</p>"}
      assert form_assigns(a).working_copy == number
      assert shown_text(a, "one") == "<p>one</p>"
      refute inspect(state(c.article)) =~ "offline"
      refute unsaved_title(c.article) =~ "offline"
      for uid <- ~w(two three), do: refute(shown_text(c.b, uid) =~ "offline")

      save(a)
      assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>Two, offline</p>", "<p>Three, offline</p>"]
      assert Repo.reload!(c.article).title == "Copy, offline"
    end
  end

  test "activating a revision that is open as a working copy drops what the copy replaced", c do
    number = opened(c)
    describe(c.b, "two", "By Bob, after")
    drawer(c.a, "activate_revision", %{"value" => number})

    await(fn -> hd(stored(c.article)) == {"one", nil, "<p>one</p>"} end)
    refute discarded?(c.article)
    assert unsaved(c.article, "two") == [c.bob.id]
    assert {unsaved(c.article, "one"), unsaved(c.article, "three")} == {[], []}

    for view <- [c.a, c.b] do
      await(fn -> has_element?(view, "#entry_block_form-one") and shown_text(view, "one") == "<p>one</p>" end)
      await(fn -> {title(view), description(view, "two")} == {"Blocks", "By Bob, after"} end)
    end
  end

  test "a pick in the second of two variables with one key stays there when the copy is saved", c do
    [image, _] = two_photos(c)
    opened(c)
    pick_photo(c.b, "photos", 1, image)
    await(fn -> unsaved(c.article, "photos") == [c.bob.id] end)
    save(c.a)

    assert unsaved(c.article, "photos") == [c.bob.id]
    for view <- [c.a, c.b], do: await(fn -> shown_photos(view) == [nil, image] end)
    save(c.b)
    assert stored_photos(c.article) == [nil, image]
    assert state(c.article).authors == %{}
  end

  test "what is typed in the copy while it is saved is not lost", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    push_save(c.a, "article_form", %{"stay" => true})
    assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
    type(c.a, "two", "<p>Typed while saving</p>")
    push_save(c.a, "article_form", %{"token" => token})
    settle(c.a)

    assert Enum.at(stored(c.article), 1) == {"two", nil, "<p>In the copy</p>"}
    assert [draft] = drafts(c.ann)
    assert inspect(edits(draft)) =~ "Typed while saving"
  end

  # Handled once the save has written, before the blocks are read again
  test "a keystroke that waits behind the copy's save goes along to the entry's session", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    form = "#entry_block_form-three"
    path = text_path()
    params = c.a |> render() |> form_params(form) |> put_in(path, "<p>Behind the save</p>") |> Map.put("_target", path)
    value = Plug.Conn.Query.encode(params)
    payload = %{"type" => "form", "event" => "validate_block", "value" => value, "cid" => cid_of(c.a, form)}
    keystroke = %Phoenix.Socket.Message{topic: "lv:" <> c.a.id, event: "event", ref: nil, payload: payload}

    in_update(c.a, fn changeset ->
      send(self(), keystroke)
      changeset
    end)

    save(c.a)
    assert List.last(stored(c.article)) == {"three", nil, "<p>three</p>"}
    assert unsaved(c.article, "three") == [c.ann.id]
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "three") == "<p>Behind the save</p>" end)

    save(c.b)
    assert List.last(stored(c.article)) == {"three", nil, "<p>Behind the save</p>"}
  end

  defp form_assigns(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
      _ -> nil
    end)
  end
end

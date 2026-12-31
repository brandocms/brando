defmodule BrandoAdmin.WorkingCopySessionTest do
  # A revision opened as a working copy is edited in a session of its own. One
  # save settles it there and what it replaced in the entry's session, whether
  # the write is refused, partial or overlaps another editor's.
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, await: 2, shown_text: 2, text_path: 0, type: 3]
  import Brando.EditSessionRejoin, only: [await_joined: 2, kill_session: 1, let_in: 1, shut_out: 2]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]
  import Brando.TwoArticleEditors
  import Ecto.Query, only: [from: 2]

  alias Brando.EditSession
  alias Brando.ProposalFixtures
  alias Brando.Revisions
  alias Brando.StoredVersions
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias Brando.Villain.Blocks
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.LiveView.Form.Tabs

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

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "stored as a revision, the copy leaves everybody's work as it was, #{mode}", c do
      opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      describe(c.b, "two", "By Bob, meanwhile")
      await(fn -> unsaved(c.article, "two") == [c.bob.id] end)
      before = state(c.article)

      c.a |> with_target(cid_of(c.a, "#article_form-el")) |> render_hook("store_revision", %{})
      await(fn -> match?({:ok, _}, Revisions.get_document(Article, c.article.id, 2)) end)
      {:ok, {%{active: false}, copy}} = Revisions.get_document(Article, c.article.id, 2)

      assert [_, %{block: %{refs: [%{data: %{data: %{text: "<p>In the copy</p>"}}}], description: nil}}, _] =
               copy.entry_blocks

      # Neither has saved anything, and Bob has heard of nothing
      assert state(c.article) == before
      assert {shown_text(c.b, "two"), description(c.b, "two")} == {"<p>two</p>", "By Bob, meanwhile"}
      assert hd(stored(c.article)) == {"one", nil, "<p>Moved on</p>"}
      for view <- [c.a, c.b], do: await(fn -> render(view) =~ ~s(draft-save-state" data-state="dirty") end)
      assert form_assigns(c.a).working_copy != nil
      assert unsaved(c.article, "two") == [c.bob.id]
    end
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

    in_context(c.a, &without(&1, "three", [:description]))

    # typed while the save runs. Its transaction is done by then: until it is, no
    # other page can read
    giving_back(c.a, fn article ->
      describe(c.b, "one", "By Bob meanwhile")
      article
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

  # The entry's session has his title still, as saved
  for write <- [:save, :activate] do
    test "a title a colleague saved while the copy was open doesn't come back after the copy's #{write}", c do
      number = opened(c)
      describe(c.b, "two", "By Bob")
      type_title(c.b, "By Bob")
      save(c.b)
      assert Repo.reload!(c.article).title == "By Bob"

      if unquote(write) == :save,
        do: save(c.a),
        else: drawer(c.a, "activate_revision", %{"value" => number})

      await(fn -> Repo.reload!(c.article).title == "Blocks" end)
      for view <- [c.a, c.b], do: await(fn -> title(view) == "Blocks" and shown_text(view, "one") == "<p>one</p>" end)
      assert unsaved_title(c.article) == nil

      type(c.b, "three", "<p>Since</p>")
      save(c.b)
      assert Repo.reload!(c.article).title == "Blocks"
      assert title(c.a) == "Blocks"
    end
  end

  test "a row a colleague saved while the copy was open doesn't come back after the copy's save", c do
    Repo.insert!(%Brando.SyncTest.ArticleItem{article_id: c.article.id, uid: "item", label: "Item", sequence: 0})
    for view <- [c.a, c.b], do: kill_live(view)
    c = %{c | a: open(c.conn, c.article), b: open(c.bob_conn, c.article)}
    label = ~w(article items 0 label)
    shown = fn view -> view |> render() |> form_params("#article_form_form") |> get_in(label) end

    opened(c)
    params = c.b |> render() |> form_params("#article_form_form") |> put_in(label, "By Bob") |> Map.put("_target", label)
    c.b |> element("#article_form_form") |> render_change(params)
    save(c.b)
    assert %{items: [%{label: "By Bob"}]} = Repo.preload(Repo.reload!(c.article), :items)

    params = c.a |> render() |> form_params("#article_form_form") |> put_in(label, "By Ann") |> Map.put("_target", label)
    c.a |> element("#article_form_form") |> render_change(params)
    save(c.a)
    for view <- [c.a, c.b], do: await(fn -> shown.(view) == "By Ann" end)
    type(c.b, "three", "<p>Since</p>")
    save(c.b)
    assert %{items: [%{label: "By Ann"}]} = Repo.preload(Repo.reload!(c.article), :items)
  end

  # It is written, and its form's callback runs: nobody has heard of it yet
  test "nor one whose save isn't announced when the copy is saved", c do
    opened(c)
    b = saved_unannounced(c, &type_title(&1, "Written after save, by Bob"))
    assert Repo.reload!(c.article).title == "Blocks"
    for view <- [c.a, b], do: await(fn -> title(view) == "Blocks" end)
    assert unsaved_title(c.article) == nil
  end

  test "nor one in a row that is saved like that", c do
    for view <- [c.a, c.b], do: kill_live(view)
    Repo.insert!(%Brando.SyncTest.ArticleItem{article_id: c.article.id, label: "In the revision", sequence: 0})
    number = revision!(c.article, c.ann)
    path = ~w(article items 0 label)
    label = fn view -> view |> render() |> form_params("#article_form_form") |> get_in(path) end

    type_label = fn view, value ->
      params = view |> render() |> form_params("#article_form_form") |> put_in(path, value) |> Map.put("_target", path)
      view |> element("#article_form_form") |> render_change(with_operation(params, view))
    end

    c = %{c | a: open(c.conn, c.article), b: open(c.bob_conn, c.article)}
    type_label.(c.a, "Moved on")
    save(c.a)
    load_revision(c.a, number)
    assert label.(c.a) == "In the revision"

    b =
      saved_unannounced(c, fn view ->
        type_title(view, "Written after save, by Bob")
        type_label.(view, "By Bob")
      end)

    assert %{items: [%{label: "In the revision"}]} = Repo.preload(Repo.reload!(c.article), :items)
    for view <- [c.a, b], do: await(fn -> label.(view) == "In the revision" end)
  end

  # Bob saves what `fun` types, and is still in his form's callback when Ann saves her copy
  defp saved_unannounced(c, fun) do
    kill_live(c.b)
    test = self()
    {b, _html} = live_form(c.bob_conn, "/admin/articles/update/#{c.article.id}/elsewhere", "article_form")
    fun.(b)

    :sys.replace_state(b.pid, fn state ->
      Process.put({Brando.SyncTest, :after_save}, fn ->
        send(test, {:written, self()})
        receive do: (:announce -> :ok)
      end)

      state
    end)

    push_save(b, "article_form", %{"stay" => true})
    assert_push_event(b, "b:submit", %{token: token}, 5_000)
    saving = Task.async(fn -> push_save(b, "article_form", %{"token" => token}) end)
    assert_receive {:written, pid}, 5_000
    save(c.a)
    send(pid, :announce)
    Task.await(saving)
    settle(b)
    b
  end

  # Two processes of Ann's page show the copy, and the first hears nothing of the other
  defp shown_twice(c) do
    number = opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    drafts(c.ann)
    html = render(c.a)
    topics = [EditSession.ref(Article, form_assigns(c.a).private_session).topic, Tabs.topic(Article, c.article.id)]

    :sys.replace_state(c.a.pid, fn state ->
      for topic <- topics, do: Phoenix.PubSub.unsubscribe(Brando.pubsub(), topic)
      state
    end)

    a = in_tab(c)
    page_returns(a, html, "article_form", [])
    await(fn -> {form_assigns(a).working_copy, shown_text(a, "two")} == {number, "<p>In the copy</p>"} end)
    {a, number}
  end

  describe "a working copy is written over the entry once" do
    setup c do
      kill_live(c.a)
      {:ok, a: in_tab(c)}
    end

    test "and a second save shows the entry, with what was typed since on offer", c do
      {a, _number} = shown_twice(c)
      save(a)
      type_title(c.b, "By Bob, since")
      save(c.b)

      type(c.a, "three", "<p>Typed late</p>")
      save(c.a)
      await(fn -> form_assigns(c.a).working_copy == nil end)
      assert Repo.reload!(c.article).title == "By Bob, since"
      assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the copy</p>", "<p>three</p>"]
      assert {title(c.a), shown_text(c.a, "three")} == {"By Bob, since", "<p>three</p>"}

      assert [draft] = drafts(c.ann)
      assert %{["blocks", "blocks", "three"] => _} = edits(draft)
      assert draft.copy_id == nil

      # They are work on the entry now
      c.a |> with_target(cid_of(c.a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => draft.id})
      await(fn -> shown_text(c.a, "three") == "<p>Typed late</p>" end)
      assert form_assigns(c.a).working_copy == nil
      await(fn -> shown_text(c.b, "three") == "<p>Typed late</p>" end)
    end

    for second <- [:save, :activate] do
      test "also when a revision is activated from it, before the #{second} of another process", c do
        {a, number} = shown_twice(c)
        drawer(a, "activate_revision", %{"value" => number})
        await(fn -> form_assigns(a).working_copy == nil end)
        assert Enum.at(stored(c.article), 1) == {"two", nil, "<p>two</p>"}
        describe(c.b, "one", "By Bob, since")
        save(c.b)

        type(c.a, "three", "<p>Typed late</p>")
        if unquote(second) == :save, do: save(c.a), else: drawer(c.a, "activate_revision", %{"value" => number})
        await(fn -> form_assigns(c.a).working_copy == nil end)

        assert stored(c.article) == [
                 {"one", "By Bob, since", "<p>one</p>"},
                 {"two", nil, "<p>two</p>"},
                 {"three", nil, "<p>three</p>"}
               ]

        # What was in it went with it
        assert drafts(c.ann) == []
      end
    end

    test "as every process that shows it hears", c do
      number = opened(c)
      html = render(c.a)
      a = in_tab(c)
      page_returns(a, html, "article_form", [])
      drawer(a, "activate_revision", %{"value" => number})
      await(fn -> form_assigns(c.a).working_copy == nil end)
      type(c.b, "three", "<p>Since</p>")
      for view <- [c.a, a], do: await(fn -> shown_text(view, "three") == "<p>Since</p>" end)
    end

    test "also when there is nothing in it to write", c do
      number = revision!(c.article, c.ann)
      drawer(c.a, "select_revision", %{"revision" => to_string(number)})
      await(fn -> form_assigns(c.a).working_copy != nil end)
      settle(c.a)
      %{copy_id: copy} = form_assigns(c.a)
      save(c.a)
      assert form_assigns(c.a).working_copy == nil
      assert %{status: :settled} = Repo.get_by!(Brando.Drafts.RecoveryDraft, copy_id: copy)
    end

    # The page's save went through, and it never heard
    test "and a page that is back after its save shows the entry", c do
      opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      drafts(c.ann)
      html = render(c.a)
      monitor = Process.monitor(c.a.pid)
      Process.flag(:trap_exit, true)
      giving_back(c.a, fn _article -> Process.exit(self(), :kill) end)

      push_save(c.a, "article_form", %{"stay" => true})
      assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
      catch_exit(push_save(c.a, "article_form", %{"token" => token}))
      assert_receive {:DOWN, ^monitor, _, _, _}

      a = in_tab(c)
      page_returns(a, html, "article_form", [])
      assert form_assigns(a).working_copy == nil
      assert Enum.at(stored(c.article), 1) == {"two", nil, "<p>In the copy</p>"}
      # What was stored of the copy is in the entry now
      assert drafts(c.ann) == []

      # What it replaced goes now, and Bob doesn't save it over the copy
      for view <- [a, c.b],
          {uid, text} <- [{"one", "<p>one</p>"}, {"two", "<p>In the copy</p>"}],
          do: await(fn -> shown_text(view, uid) == text end)

      assert {title(a), unsaved_title(c.article)} == {"Blocks", nil}
      refute discarded?(c.article)
      describe(c.b, "two", "By Bob, since")
      save(c.b)
      assert hd(stored(c.article)) == {"one", nil, "<p>one</p>"}
      assert Repo.reload!(c.article).title == "Blocks"
    end

    # What the entry has is something else than what the revision had
    test "and what is typed in it is its work also when the entry has the same", c do
      opened(c)
      type(c.a, "one", "<p>Moved on</p>")
      assert hd(stored(c.article)) == {"one", nil, "<p>Moved on</p>"}

      typed = fn ->
        for %{copy_id: id} = draft when id != nil <- drafts(c.ann),
            %{address: ["blocks", _, "one"], value: value} <- draft.edits,
            do: hd(value["fields"])["value"]
      end

      assert typed.() == ["<p>Moved on</p>"]
      kill_live(c.a)
      settle(in_tab(c))
      assert typed.() == ["<p>Moved on</p>"]
    end

    # The session was gone, or too busy to answer, when the form joined or saves
    test "also when nothing says what is in it", c do
      {a, number} = shown_twice(c)

      forget = fn view ->
        :sys.replace_state(view.pid, fn state ->
          Process.put({SharedText, "article_form"}, %{Process.get({SharedText, "article_form"}) | draft: nil})
          state
        end)
      end

      forget.(a)
      save(a)
      forget.(c.a)
      type_title(c.b, "By Bob, since")
      save(c.b)
      save(c.a)
      await(fn -> form_assigns(c.a).working_copy == nil end)
      assert Repo.reload!(c.article).title == "By Bob, since"

      load_revision(c.a, number)
      forget.(c.a)
      %{copy_id: copy} = form_assigns(c.a)
      drawer(c.a, "activate_revision", %{"value" => number})
      await(fn -> form_assigns(c.a).working_copy == nil end)
      assert %{status: :discarded} = Repo.get_by!(Brando.Drafts.RecoveryDraft, copy_id: copy)
    end

    # As only a made-up message can: the form of another entry names it
    test "and is never shown in the form of another entry", c do
      opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      html = render(c.a)
      other = Repo.insert!(%Article{title: "Other", slug: "other", language: :en, status: :draft, creator_id: c.ann.id})
      {view, _html} = live_form(c.conn, "/admin/articles/update/#{other.id}", "article_form")
      page_returns(view, html, "article_form", [])

      assert %{working_copy: nil, private_session: nil} = form_assigns(view)
      assert title(view) == "Other"
      save(view)
      assert %{title: "Other"} = Repo.reload!(other)
      assert form_assigns(c.a).working_copy != nil
      save(c.a)
      assert Enum.at(stored(c.article), 1) == {"two", nil, "<p>In the copy</p>"}
    end
  end

  # A callback of the site's own runs after the write, and can take the page with it
  test "what a copy replaced goes though its form's callback fails", c do
    kill_live(c.a)
    {a, _html} = live_form(c.conn, "/admin/articles/update/#{c.article.id}/elsewhere", "article_form")
    number = revision!(c.article, c.ann)
    type_title(a, "Discarded by Ann")
    await(fn -> title(c.b) == "Discarded by Ann" end)
    load_revision(a, number)
    type_title(a, "Written after save, by Ann")
    monitor = Process.monitor(a.pid)
    Process.flag(:trap_exit, true)

    :sys.replace_state(a.pid, fn state ->
      Process.put({Brando.SyncTest, :after_save}, fn -> Process.exit(self(), :kill) end)
      state
    end)

    push_save(a, "article_form", %{"stay" => true})
    assert_push_event(a, "b:submit", %{token: token}, 5_000)
    catch_exit(push_save(a, "article_form", %{"token" => token}))
    assert_receive {:DOWN, ^monitor, _, _, _}

    await(fn -> title(c.b) == "Written after save, by Ann" end)
    assert unsaved_title(c.article) == nil
  end

  # No answer isn't that it replaces nothing. Whoever settles it next has the note.
  test "what a copy replaced goes with the next settle when the entry's session was too busy to say", c do
    opened(c)
    %{copy_id: copy} = form_assigns(c.a)
    session = c.article |> EditSession.ref_for() |> EditSession.whereis()
    :sys.suspend(session)
    settling = Task.async(fn -> SharedText.settle_copy(c.article, copy) end)

    # It has given up the first question by the time it asks another
    asked = fn ->
      for {:"$gen_call", _from, request} <- elem(Process.info(session, :messages), 1), do: elem(request, 0)
    end

    await(fn -> :text in asked.() end, 400)
    :sys.resume(session)
    Task.await(settling, 10_000)
    assert discarded?(c.article)

    SharedText.settle_copy(c.article, copy)
    refute discarded?(c.article)
  end

  # An entry that many revisions are opened from is told of the latest ones, and of those
  # that are open
  test "what copies replace is forgotten once it is gone, and for all but the latest that were left", c do
    opened(c)
    session = c.article |> EditSession.ref_for() |> EditSession.whereis()
    assert [_note] = :sys.get_state(session).copies
    %{copy_id: copy} = form_assigns(c.a)

    for _ <- 1..60 do
      id = Ecto.UUID.generate()
      EditSession.note_copy(session, id, EditSession.ref(Article, "copy-" <> id), %EditSession.Replaced{})
    end

    assert length(:sys.get_state(session).copies) == 51
    save(c.a)
    refute discarded?(c.article)
    refute List.keymember?(:sys.get_state(session).copies, copy, 0)
  end

  # Whose work it is can't be told from what was done since
  test "a copy replaces nothing in an entry whose session has died", c do
    opened(c)
    kill_session(c.article)
    await_joined(c.b, c.article)
    await(fn -> shown_text(c.b, "one") == "<p>Discarded by Ann</p>" end)
    save(c.a)

    assert {unsaved(c.article, "one"), unsaved(c.article, "three")} == {[c.ann.id], [c.bob.id]}
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "one") == "<p>Discarded by Ann</p>" end)
    assert hd(stored(c.article)) == {"one", nil, "<p>one</p>"}
  end

  # Bob added the row, and didn't take it out
  test "what a colleague types in a row they had saved is on offer when a revision without the row is activated", c do
    label = ["article", "items", "0", "label"]

    type_item = fn text ->
      params = c.b |> render() |> form_params("#article_form_form") |> put_in(label, text) |> Map.put("_target", label)
      c.b |> element("#article_form_form") |> render_change(params)
    end

    number = opened(c)
    c.b |> element("#article_items-table .add-entry-button") |> render_click()
    type_item.("By Bob")
    save(c.b)
    assert %{items: [%{label: "By Bob"}]} = Repo.preload(Repo.reload!(c.article), :items)
    type_item.("By Bob, since")

    drawer(c.a, "activate_revision", %{"value" => number})
    await(fn -> Repo.preload(Repo.reload!(c.article), :items).items == [] end)
    await(fn -> has_element?(c.b, "[data-testid=loose-rows]", "By Bob, since") end)
    refute has_element?(c.a, "[data-testid=loose-rows]")
    assert inspect(c.bob |> drafts() |> Enum.map(&edits/1)) =~ "By Bob, since"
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
      a = open(c.conn, c.article)

      typed = [
        typed_input("article[title]", "Copy, offline"),
        typed_in_block(html, "two", "blocks", text_path(), "<p>Two, offline</p>"),
        typed_in_block(html, "three", "blocks", text_path(), "<p>Three, offline</p>")
      ]

      page_returns(a, html, "article_form", typed)
      await(fn -> shown_text(a, "three") == "<p>Three, offline</p>" end)
      await(fn -> {title(a), shown_text(a, "two")} == {"Copy, offline", "<p>Two, offline</p>"} end)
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

  # The server notices a lost connection only when its heartbeat runs out. Until
  # then the page's old process is there, and shows the copy.
  describe "a page that is back before its old process is gone" do
    setup c do
      Repo.insert!(%Brando.SyncTest.ArticleItem{article_id: c.article.id, uid: "item", label: "Item", sequence: 0})
      for view <- [c.a, c.b], do: kill_live(view)
      {:ok, a: in_tab(c), b: open(c.bob_conn, c.article)}
    end

    # Of the processes with one tab's ID, the newest is the tab
    defp in_tab(c, tab \\ "ann") do
      params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
      c.conn |> Phoenix.LiveViewTest.put_connect_params(params) |> open(c.article)
    end

    defp typed_offline(html) do
      [
        typed_input("article[title]", "Copy, offline"),
        typed_in_form(html, "article[items][0][label]", "Item, offline"),
        typed_in_block(html, "three", "blocks", text_path(), "<p>Three, offline</p>")
      ]
    end

    defp item(view), do: view |> render() |> form_params("#article_form_form") |> get_in(~w(article items 0 label))

    for copy <- [:edited, :untouched] do
      test "goes on in the copy that one shows, #{copy}", c do
        number = opened(c)
        if unquote(copy) == :edited, do: type(c.a, "two", "<p>In the copy</p>")
        html = render(c.a)
        two = shown_text(c.a, "two")

        a = in_tab(c)
        page_returns(a, html, "article_form", typed_offline(html))
        await(fn -> shown_text(a, "three") == "<p>Three, offline</p>" end)
        await(fn -> {title(a), item(a), shown_text(a, "two")} == {"Copy, offline", "Item, offline", two} end)
        assert form_assigns(a).working_copy == number
        assert Process.alive?(c.a.pid)
        assert_nothing_in_the_entry(c)

        save(a)
        assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", two, "<p>Three, offline</p>"]

        assert %{title: "Copy, offline", items: [%{label: "Item, offline"}]} =
                 Repo.preload(Repo.reload!(c.article), :items)

        refute discarded?(c.article)
      end
    end

    # The page that is back, or the tab that takes over, has read the entry as a
    # colleague left it. The copy was opened on the rows there were.
    for way <- [:page_back, :takeover], change <- [:added, :moved, :deleted] do
      test "goes on in the copy, #{way}, when a colleague has #{change} a block and saved", c do
        number = opened(c)
        type(c.a, "two", "<p>In the copy</p>")
        html = render(c.a)
        changed(c, unquote(change))

        a = go_on(c, html, unquote(way))
        await(fn -> shown_text(a, "three") == "<p>Three, offline</p>" end)
        assert {title(a), item(a), form_assigns(a).working_copy} == {"Copy, offline", "Item, offline", number}
        assert_nothing_in_the_entry(c)

        save(a)
        assert_saved_over(c, unquote(change), "<p>Three, offline</p>")

        assert %{title: "Copy, offline", items: [%{label: "Item, offline"}]} =
                 Repo.preload(Repo.reload!(c.article), :items)
      end
    end

    defp go_on(c, html, :page_back) do
      a = in_tab(c)
      page_returns(a, html, "article_form", typed_offline(html))
      a
    end

    defp go_on(c, html, :takeover) do
      a = in_tab(c, "ann-2")
      take_over(a, c.a, typed_offline(html), html)
      a
    end

    defp take_over(view, from, typed, html) do
      view |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
      assert_push_event(from, "b:recovery", %{release: true}, 5_000)
      hand_typing(from, "article_form", typed, html |> form_params("#article_form_form") |> Map.get("__entry_draft"))
      await(fn -> form_assigns(view).tab_editing? end)
      settle(view)
    end

    defp assert_nothing_in_the_entry(c) do
      refute inspect(state(c.article)) =~ "offline"
      refute (unsaved_title(c.article) || "") =~ "offline"
      refute shown_text(c.b, "three") =~ "offline"
      assert {title(c.b), item(c.b)} == {"Discarded by Ann", "Item"}
    end

    # A tab that doesn't edit any more still shows the copy it handed over
    test "shows the entry when another tab has saved the copy, as it is by then", c do
      opened(c)
      b = in_tab(c, "ann-2")
      take_over(b, c.a, [], render(c.a))
      assert form_assigns(b).private_session == form_assigns(c.a).private_session
      type(c.b, "three", "<p>By Bob</p>")
      save(c.b)
      save(b)
      type_title(b, "Since")
      save(b)

      assert {form_assigns(c.a).working_copy, shown_text(c.a, "three")} == {nil, "<p>By Bob</p>"}
      take_over(c.a, b, [], render(b))
      assert title(c.a) == "Since"
      save(c.a)
      assert Repo.reload!(c.article).title == "Since"
    end

    test "shows the entry when another tab has saved the copy and closed", c do
      opened(c)
      b = in_tab(c, "ann-2")
      take_over(b, c.a, [], render(c.a))
      save(b, false)
      await(fn -> form_assigns(c.a).working_copy == nil end)
      assert shown_text(c.a, "one") == "<p>one</p>"
    end

    test "leaves a copy that its old process saves meanwhile", c do
      opened(c)
      html = render(c.a)
      a = in_tab(c)
      page_returns(a, html, "article_form", [])
      assert SharedText.copy_name(%{assigns: form_assigns(a)})
      EditSession.copy_saved(EditSession.whereis(EditSession.ref(Article, form_assigns(a).private_session)))
      settle(a)
      settle(a)
      assert form_assigns(a).working_copy == nil
      type(a, "three", "<p>Since</p>")
      await(fn -> shown_text(c.b, "three") == "<p>Since</p>" end)
    end

    # The session of the copy began again without its blocks
    test "shows the entry as a whole when a block field can't get into the copy", c do
      number = opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      drafts(c.ann)
      html = render(c.a)
      ref = EditSession.ref(Article, form_assigns(c.a).private_session)
      kill_live(c.a)

      {:ok, _, _, _} =
        EditSession.join_text(ref,
          user_id: c.ann.id,
          copy: %{id: Ecto.UUID.generate(), revision: number, entry_id: c.article.id}
        )

      a = in_tab(c)
      typed = typed_offline(html)
      page_returns(a, html, "article_form", typed)
      assert_push_event(a, "b:alert", %{title: "The revision could not be opened"})
      assert form_assigns(a).working_copy == nil
      assert {title(a), shown_text(a, "two")} == {"Discarded by Ann", "<p>two</p>"}
      assert_kept_apart(a, typed, number)
      assert_nothing_in_the_entry(c)
    end

    # Nothing says any more what the copy was
    test "is offered what it typed when the copy is gone and none of it was stored", c do
      number = opened(c)
      html = render(c.a)
      kill_live(c.a)
      Repo.delete_all(from(d in Brando.Drafts.RecoveryDraft, where: not is_nil(d.payload["working_copy"])))

      a = in_tab(c)
      typed = typed_offline(html)
      page_returns(a, html, "article_form", typed)
      assert_kept_apart(a, typed, number)
      assert title(a) == "Discarded by Ann"
      assert_nothing_in_the_entry(c)
    end

    test "is offered what it typed in the entry when the form shows a copy", c do
      html = render(c.a)
      number = opened(c)
      typed = typed_offline(html)
      hand_typing(c.a, "article_form", typed, html |> form_params("#article_form_form") |> Map.get("__entry_draft"))
      settle(c.a)
      assert_kept_apart(c.a, typed, nil)
      assert form_assigns(c.a).working_copy == number
      assert {title(c.a), item(c.a), shown_text(c.a, "three")} == {"Blocks", "Item", "<p>three</p>"}
      assert_nothing_in_the_entry(c)
    end

    # The page can hold an input of the entry's still when a revision is opened
    test "puts in the copy what was typed in it, whatever else the page holds", c do
      typed = fn name, value -> Map.put(typed_input("article[#{name}]", value), "draft", draft_name(c.a)) end
      entry = typed.("title", "Title, offline")
      opened(c)
      hand_typing(c.a, "article_form", [entry, typed.("subtitle", "Copy, offline")])
      settle(c.a)

      article = c.a |> render() |> form_params("#article_form_form") |> Map.get("article")
      assert %{"title" => "Blocks", "subtitle" => "Copy, offline"} = article
      kept = for draft <- drafts(c.ann), is_nil(draft.payload["working_copy"]), do: edits(draft)
      assert %{["title"] => %{"title" => "Title, offline"}} in kept
      refute unsaved_title(c.article) =~ "offline"
    end

    defp draft_name(view), do: view |> render() |> form_params("#article_form_form") |> Map.get("__entry_draft")

    # `revision` is the one it was typed in, when that was no typing in the entry
    defp assert_kept_apart(view, typed, revision) do
      keys = typed |> Enum.map(& &1["key"]) |> Enum.sort()
      assert_push_event(view, "b:recovery", %{forget: [_ | _] = forgotten, hold: []})
      assert Enum.sort(forgotten) == keys
      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      panel = view |> element("[data-testid=draft-panel]") |> render()
      for text <- ["Copy, offline", "Item, offline", "Three, offline"], do: assert(panel =~ text)
      where = "[data-testid=draft-typed-in]"

      if revision,
        do: assert(view |> element(where) |> render() =~ "version #{revision}"),
        else: refute(has_element?(view, where))
    end
  end

  # Its session hears of no save. What the copy has as the entry had it is no work
  # of its editor's, and gives way to what was saved.
  for change <- [:added, :moved, :deleted] do
    test "a copy's save goes over the rows there are when a colleague has #{change} a block and saved", c do
      opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      changed(c, unquote(change))
      save(c.a)
      assert_saved_over(c, unquote(change), "<p>three</p>")
      assert form_assigns(c.a).working_copy == nil
    end
  end

  defp changed(c, change) do
    blocks(
      c.b,
      case change do
        :added -> [event: "insert_block", sequence: 1, module_id: c.text_module.id]
        :moved -> [event: "move_block", uid: "three", by: -1]
        :deleted -> [event: "delete_block", uid: "two"]
      end
    )

    settle(c.b)
    save(c.b)
  end

  # Bob's description of `three`, saved while the copy was open, stays
  defp assert_saved_over(c, change, three) do
    one = {"one", nil, "<p>one</p>"}
    three = {"three", "By Bob, before", three}
    two = "<p>In the copy</p>"

    case {change, stored(c.article)} do
      {:added, blocks} -> assert [^one, {_new, nil, "Default body"}, {"two", nil, ^two}, ^three] = blocks
      {:moved, blocks} -> assert blocks == [one, three, {"two", nil, two}]
      # Taken out by Bob with work of Ann's in it
      {:deleted, blocks} -> assert blocks == [one, three, {"two-kept", nil, two}]
    end
  end

  # The draft has something for the title alone. The field goes along all the same.
  for restored <- [:page_back, :on_request] do
    test "a restored copy with the entry's own blocks has them in its session, #{restored}", c do
      number = revision!(c.article, c.ann)
      type_title(c.a, "Moved on")
      save(c.a)
      load_revision(c.a, number)
      type_title(c.a, "In the copy")
      [%{id: draft} = kept] = drafts(c.ann)
      assert Map.keys(edits(kept)) == [["title"]]
      html = render(c.a)
      kill_live(c.a)

      a = open(c.conn, c.article)

      if unquote(restored) == :page_back,
        do: page_returns(a, html, "article_form", []),
        else: a |> with_target(cid_of(a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => draft})

      settle(a)
      assert {form_assigns(a).working_copy, title(a)} == {number, "In the copy"}
      type(a, "three", "<p>In the copy</p>")
      settle(a)
      assert shown_text(c.b, "three") == "<p>three</p>"
      assert unsaved(c.article, "three") == []
      save(a)
      assert {"three", nil, "<p>In the copy</p>"} in stored(c.article)
    end
  end

  # The second is what the revision has otherwise than the entry as it is by then. The
  # form that showed the first knew the entry as it was before.
  test "a revision opened from another one puts back what was saved while that was open", c do
    number = opened(c)
    type(c.a, "two", "<p>In the first</p>")
    type(c.b, "three", "<p>By Bob</p>")
    params = c.b |> render() |> form_params("#article_form_form") |> put_in(~w(article subtitle), "By Bob")
    c.b |> element("#article_form_form") |> render_change(Map.put(params, "_target", ~w(article subtitle)))
    save(c.b)
    first = form_assigns(c.a).private_session

    load_revision(c.a, number)
    await(fn -> shown_text(c.a, "two") == "<p>two</p>" end)
    refute form_assigns(c.a).private_session == first
    assert shown_text(c.a, "three") == "<p>three</p>"
    type(c.a, "two", "<p>In the second</p>")
    assert shown_text(c.b, "two") == "<p>two</p>"
    save(c.a)

    assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the second</p>", "<p>three</p>"]
    assert %{title: "Blocks", subtitle: nil} = Repo.reload!(c.article)
    refute discarded?(c.article)
  end

  # The site's own code can give the form an entry it has written
  test "an entry that is put in the form takes its working copy's place", c do
    opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    message = [id: "article_form", action: :update_entry, updated_entry: entry]
    Phoenix.LiveView.send_update(c.a.pid, BrandoAdmin.Components.Form, message)
    await(fn -> form_assigns(c.a).working_copy == nil and has_element?(c.a, "#entry_block_form-two") end)
    settle(c.a)
    assert shown_text(c.a, "two") == "<p>two</p>"
    type(c.a, "three", "<p>In the entry</p>")
    await(fn -> shown_text(c.b, "three") == "<p>In the entry</p>" end)
  end

  # They are for a moment after a revision is activated
  test "a revision isn't opened while the block fields are away to be drawn again", c do
    number = revision!(c.article, c.ann)
    in_form(c.a, &%{&1 | block_map: []})
    drawer(c.a, "select_revision", %{"revision" => number})
    assert_push_event(c.a, "b:alert", %{title: "The revision could not be opened"})
    assert {form_assigns(c.a).working_copy, form_assigns(c.a).entering_copy} == {nil, nil}

    Phoenix.LiveView.send_update(c.a.pid, BrandoAdmin.Components.Form, id: "article_form", event: "set_block_map")
    await(fn -> has_element?(c.a, "#entry_block_form-two") end)
    type(c.a, "two", "<p>In the entry</p>")
    await(fn -> shown_text(c.b, "two") == "<p>In the entry</p>" end)
  end

  # The session can't be started again, say
  describe "blocks without a session" do
    for shown <- [:entry, :copy] do
      test "take nothing, say so and are not saved, in #{shown}", c do
        if unquote(shown) == :copy, do: opened(c)
        type(c.a, "two", "<p>Before</p>")
        drafts(c.ann)
        html = render(c.a)
        before = stored(c.article)
        ref = SharedText.session_ref(form_assigns(c.a))
        refusing = shut_out(ref, [c.a, c.b])

        await(fn -> has_element?(c.a, "[data-testid=blocks-closed]") end)
        assert has_element?(c.a, ".blocks-content[inert]")
        assert_push_event(c.a, "b:recovery", %{release: true})

        # On its way when the field was closed
        [_title, _item, block] = typed = [nil, nil, typed_in_block(html, "three", "blocks", text_path(), "<p>Typed</p>")]
        type(c.a, "three", "<p>Typed</p>")
        assert_push_event(c.a, "b:recovery", %{release: true})

        hand_typing(
          c.a,
          "article_form",
          Enum.reject(typed, &is_nil/1),
          html |> form_params("#article_form_form") |> Map.get("__entry_draft")
        )

        key = block["key"]
        assert_push_event(c.a, "b:recovery", %{forget: [^key], hold: []})
        assert shown_text(c.a, "three") == "<p>three</p>"

        push_save(c.a, "article_form", %{"stay" => true})
        settle(c.a)
        refute_push_event(c.a, "b:submit", %{}, 0)
        assert stored(c.article) == before
        refute form_assigns(c.a).processing

        let_in(refusing)
        save(c.a)
        refute has_element?(c.a, "[data-testid=blocks-closed]")
        assert {"two", nil, "<p>Before</p>"} in stored(c.article)
      end
    end
  end

  describe "a slot that a revision has another kind of media in" do
    # The block `slot`, whose module takes a picture or a video in it
    setup c do
      data = %{available_blocks: ["picture", "video"], template_picture: %{}, template_video: %{}}
      empty = %{"available_blocks" => ["picture", "video"], "template_picture" => %{}, "template_video" => %{}}
      add_slot!(c, %{type: "media", data: data}, %{"type" => "media", "data" => empty})
      %{empty: stored_slot(c.article)}
    end

    # The block `slot` with `data` in the one ref of its module
    defp add_slot!(c, definition, data) do
      module =
        ProposalFixtures.module!(c.user, "Slot", "{% ref refs.it %}", refs: [ProposalFixtures.ref("it", definition)])

      ref = %{"uid" => "slot-ref", "name" => "it", "data" => data}
      add_root!(c, %{"uid" => "slot", "type" => "module", "module_id" => module.id, "refs" => [ref]})
    end

    defp stored_slot(article) do
      rows = EditSession.saved_rows(Article, article.id).blocks
      Enum.find_value(rows, &(&1.block.uid == "slot" && hd(&1.block.refs).data))
    end

    # Revision 0 has `data` in the slot
    defp revision_with!(article, data) do
      entry = Article |> Repo.get!(article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))

      StoredVersions.revision!(%{entry | title: "Then"}, 0, fn entry ->
        at = Enum.find_index(entry.entry_blocks, &(&1.block.uid == "slot"))
        change = fn row -> update_in(row.block.refs, fn [ref] -> [%{ref | data: data}] end) end
        %{entry | entry_blocks: List.update_at(entry.entry_blocks, at, change)}
      end)
    end

    @kind ~w(entry_block block refs 0 data type)
    @alt ~w(entry_block block refs 0 data data alt)

    defp in_slot(view, path), do: view |> render() |> form_params("#entry_block_form-slot") |> get_in(path)

    defp pick_picture(view) do
      slot = "#block-slot-ref-media-wrapper"
      await(fn -> has_element?(view, slot) end)
      view |> with_target(cid_of(view, slot)) |> render_click("select_block", %{"block" => "picture"})
      await(fn -> in_slot(view, @kind) == "picture" end)
    end

    for kind <- ["video", "media"] do
      test "keeps the revision's (#{kind}), whatever a colleague had typed in the picture it had", c do
        video = %Blocks.VideoBlock{type: "video", data: %Blocks.VideoBlock.Data{title: "Then"}}
        revision_with!(c.article, if(unquote(kind) == "video", do: video, else: c.empty))
        pick_picture(c.a)
        save(c.a)
        assert %Blocks.PictureBlock{} = stored_slot(c.article)
        await(fn -> in_slot(c.b, @kind) == "picture" end)
        Brando.EditSessionEditors.set(c.b, "slot", @alt, "By Bob")
        await(fn -> in_slot(c.a, @alt) == "By Bob" end)

        load_revision(c.a, 0)
        assert in_slot(c.a, @kind) == unquote(kind)
        save(c.a)
        for view <- [c.a, c.b], do: await(fn -> in_slot(view, @kind) == unquote(kind) end)
        assert unsaved(c.article, "slot") == []
        save(c.b)
        assert stored_slot(c.article).type == unquote(kind)
      end
    end

    test "is empty again when the picture its editor picked is replaced by the revision", c do
      revision_with!(c.article, c.empty)
      pick_picture(c.a)
      load_revision(c.a, 0)
      assert in_slot(c.a, @kind) == "media"
      save(c.a)
      settle(c.a)
      for view <- [c.a, c.b], do: await(fn -> in_slot(view, @kind) == "media" end)
      save(c.a)
      assert stored_slot(c.article).type == "media"
    end
  end

  describe "markup that only a superuser may change" do
    @markup ~w(entry_block block refs 0 data data text)
    @class ~w(entry_block block refs 0 data data class)
    @rights ~w(brando.admin.access brando.synctest_articles.read brando.synctest_articles.update
               brando.synctest_articles.publish)

    # Ann is a superuser, as Bob is. This editor is not.
    defp open_as_editor(c) do
      kill_live(c.a)
      editor = Users.insert_user([role: :editor] ++ if(c[:mode] == :groups, do: [permissions: @rights], else: []))
      Phoenix.ConnTest.build_conn() |> log_in_user(editor) |> open(c.article)
    end

    defp html(text), do: %Blocks.HtmlBlock{type: "html", data: %Blocks.HtmlBlock.Data{text: text}}

    # Revision 0 has other markup than the entry, where Bob has typed some
    defp over_bobs_markup(c) do
      add_slot!(c, %{type: "html", data: %{text: ""}}, %{"type" => "html", "data" => %{"text" => "<b>Stored</b>"}})
      revision_with!(c.article, html("<b>Then</b>"))
      Brando.EditSessionEditors.set(c.b, "slot", @markup, "<b>By Bob</b>")
      await(fn -> unsaved(c.article, "slot") == [c.bob.id] end)
    end

    for mode <- [:legacy, :groups], way <- [:saved, :activated] do
      @tag mode: mode
      test "stays unsaved when an editor's copy is #{way}, #{mode}", c do
        over_bobs_markup(c)
        a = open_as_editor(c)
        load_revision(a, 0)
        assert in_slot(a, @markup) =~ "Stored"
        if unquote(way) == :saved, do: save(a), else: drawer(a, "activate_revision", %{"value" => 0})
        await(fn -> Repo.reload!(c.article).title == "Then" end)
        assert stored_slot(c.article).data.text == "<b>Stored</b>"

        await(fn -> title(c.b) == "Then" end)
        assert unsaved(c.article, "slot") == [c.bob.id]
        assert in_slot(c.b, @markup) =~ "By Bob"
        save(c.b)
        assert stored_slot(c.article).data.text == "<b>By Bob</b>"
      end
    end

    test "is replaced by a superuser's copy, which writes it", c do
      over_bobs_markup(c)
      load_revision(c.a, 0)
      assert in_slot(c.a, @markup) =~ "Then"
      save(c.a)
      assert stored_slot(c.article).data.text == "<b>Then</b>"
      assert unsaved(c.article, "slot") == []
      for view <- [c.a, c.b], do: await(fn -> in_slot(view, @markup) =~ "Then" end)
    end

    # An SVG's class is markup, and a gallery's is not
    for {now, kind} <- [{"gallery", "svg"}, {"svg", "gallery"}] do
      test "is not what a slot had in it, #{now}, when the revision has #{kind} there", c do
        kinds = %{available_blocks: ["gallery", "svg"], template_gallery: %{}, template_svg: %{code: "<svg></svg>"}}
        svg = %Blocks.SvgBlock{type: "svg", data: %Blocks.SvgBlock.Data{code: "<svg></svg>", class: "then"}}
        gallery = %Blocks.GalleryBlock{type: "gallery", data: %Blocks.GalleryBlock.Data{class: "then"}}
        stored = if unquote(now) == "svg", do: %{"code" => "<svg></svg>", "class" => "now"}, else: %{"class" => "now"}
        add_slot!(c, %{type: "media", data: kinds}, %{"type" => unquote(now), "data" => stored})
        revision_with!(c.article, if(unquote(kind) == "svg", do: svg, else: gallery))
        Brando.EditSessionEditors.set(c.b, "slot", @class, "by-bob")
        await(fn -> unsaved(c.article, "slot") == [c.bob.id] end)

        a = open_as_editor(c)
        load_revision(a, 0)
        assert in_slot(a, @kind) == unquote(kind)
        save(a)
        for view <- [a, c.b], do: await(fn -> in_slot(view, @kind) == unquote(kind) end)
        assert unsaved(c.article, "slot") == []
      end
    end
  end

  # A revision with the blocks the entry has now
  defp moved_on(c) do
    number = revision!(c.article, c.ann)
    type_title(c.a, "Moved on")
    save(c.a)
    number
  end

  # Ann's changes to the order of the entry's blocks, one of them undone, and a
  # new block she took out again
  defp rearrange(view) do
    before = roots(view)
    in_field(view, "reposition", %{"uid" => "one", "old" => 0, "new" => 2})
    assert roots(view) == ~w(two three one)
    in_field(view, "undo_structure")
    assert roots(view) == before

    blocks(view, event: "duplicate_block", uid: "two")
    await(fn -> length(roots(view)) == 4 end)
    [new] = roots(view) -- before
    blocks(view, event: "delete_block", uid: new)
    await(fn -> has_element?(view, "[data-testid=block-bin]") end)

    # Last, so that it can be made again
    in_field(view, "reposition", %{"uid" => "one", "old" => 0, "new" => 2})
    in_field(view, "undo_structure")
    assert roots(view) == before
  end

  # None of it can be put in the copy
  defp nothing_to_redo(view) do
    refute has_element?(view, "[data-testid=block-bin]")

    for event <- ~w(redo_structure undo_structure) do
      in_field(view, event)
      assert roots(view) == ~w(one two three)
    end
  end

  defp in_field(view, event, params \\ %{}) do
    view |> with_target(cid_of(view, "[data-undo]")) |> render_hook(event, params)
    settle(view)
  end

  defp roots(view),
    do: ~r/id="base-(?!block-)([^"]+)"/ |> Regex.scan(render(view), capture: :all_but_first) |> List.flatten()

  test "what was undone and taken out in the entry can't be put in a copy that is restored", c do
    number = moved_on(c)
    load_revision(c.a, number)
    type_title(c.a, "In the copy")
    copy = Enum.find(drafts(c.ann), & &1.payload["working_copy"])
    assert Map.keys(edits(copy)) == [["title"]]
    kill_live(c.a)

    a = open(c.conn, c.article)
    rearrange(a)
    a |> with_target(cid_of(a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => copy.id})
    await(fn -> title(a) == "In the copy" and shown_text(a, "one") == "<p>one</p>" end)
    settle(a)
    nothing_to_redo(a)
  end

  test "nor in one that another tab hands over", c do
    number = moved_on(c)
    kill_live(c.a)
    a = open_tab(c, "tab-a")
    rearrange(a)

    b = open_tab(c, "tab-b")
    take_over(b, a)
    load_revision(b, number)
    take_over(a, b)
    await(fn -> title(a) == "Blocks" end)
    nothing_to_redo(a)
  end

  defp open_tab(c, tab) do
    params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    c.conn |> Phoenix.LiveViewTest.put_connect_params(params) |> open(c.article)
  end

  # `to` presses Edit here, and `from`'s browser answers with what it has typed
  defp take_over(to, from) do
    to |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    assert_push_event(from, "b:recovery", %{release: true}, 5_000)
    hand_typing(from, "article_form", [])
    await(fn -> not has_element?(to, ~s([data-testid="tab-notice"])) end)
    settle(to)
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
    save_before(c.a, "three", "<p>Behind the save</p>")
    assert List.last(stored(c.article)) == {"three", nil, "<p>three</p>"}
    assert unsaved(c.article, "three") == [c.ann.id]
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "three") == "<p>Behind the save</p>" end)

    save(c.b)
    assert List.last(stored(c.article)) == {"three", nil, "<p>Behind the save</p>"}
  end

  # The block that is saved gets its saved row then, and the keystroke has gone by
  test "a keystroke that waits behind a save stays in its block, which the save has written", c do
    for text <- ["<p>Behind the save</p>", "<p>Behind the next</p>"] do
      type(c.a, "three", "<p>Saved</p>")
      save_before(c.a, "three", text)
      assert List.last(stored(c.article)) == {"three", nil, "<p>Saved</p>"}
      for view <- [c.a, c.b], do: await(fn -> shown_text(view, "three") == text end)
    end
  end

  defp save_before(view, uid, text) do
    form = "#entry_block_form-#{uid}"
    path = text_path()
    params = view |> render() |> form_params(form) |> put_in(path, text) |> Map.put("_target", path)
    value = Plug.Conn.Query.encode(params)
    payload = %{"type" => "form", "event" => "validate_block", "value" => value, "cid" => cid_of(view, form)}
    keystroke = %Phoenix.Socket.Message{topic: "lv:" <> view.id, event: "event", ref: nil, payload: payload}

    in_update(view, fn changeset ->
      send(self(), keystroke)
      changeset
    end)

    save(view)
  end

  defp form_assigns(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
      _ -> nil
    end)
  end
end

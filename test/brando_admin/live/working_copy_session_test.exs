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

  alias Brando.EditSession
  alias Brando.ProposalFixtures
  alias Brando.Revisions
  alias Brando.StoredVersions
  alias Brando.SyncTest.Article
  alias Brando.Test.EditorTab
  alias Brando.Test.QueryPause
  alias Brando.Test.Users
  alias Brando.Villain.Blocks
  alias BrandoAdmin.Components.Form.SharedText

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
    a = open_revision(c.a, number)
    assert {title(a), shown_text(a, "one")} == {"Blocks", "<p>one</p>"}
    Map.merge(c, %{a: a, number: number})
  end

  defp discarded?(article), do: inspect(state(article)) =~ "Discarded" or unsaved_title(article) == "Discarded by Ann"

  test "what is typed in a working copy stays out of the entry's session", c do
    c = opened(c)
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

  test "a copy says where its save goes, and its editor isn't in the entry", c do
    save_button = ".form-tool-save-button"
    await(fn -> Enum.sort(faces(c.b)) == Enum.sort([c.ann.id, c.bob.id]) end)
    assert has_element?(c.a, save_button, "Save and close")
    number = revision!(c.article, c.ann)
    a = open_revision(c.a, number)

    notice = "[data-testid=working-copy-notice]"
    assert has_element?(a, notice, "Revision #{number} is open as a working copy.")
    assert has_element?(a, notice, "When you save, it goes into the entry.")
    assert has_element?(a, save_button, "Save to the entry")
    await(fn -> faces(c.b) == [c.bob.id] end)
    assert faces(a) == [c.ann.id]

    Brando.endpoint().subscribe("user:#{c.ann.id}")
    save(a)
    message = "Revision #{number} is now in the entry."
    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: ^message}}
  end

  # Whoever else opens a copy's address gets a copy of their own there
  test "who is in a field or a block of a copy is told nobody until it is the entry", c do
    a = open_revision(c.a, revision!(c.article, c.ann))
    other = open(c.bob_conn, c.article, address(a))
    await(fn -> Enum.map([a, other, c.b], &faces/1) == [[c.ann.id], [c.bob.id], [c.bob.id]] end)

    for view <- [other, c.b, a] do
      render_hook(view, "block_focused", %{"uid" => "one", "field" => "f", "label" => "L"})
      focus_title(view)
    end

    for view <- [a, other, c.b] do
      refute_push_event(view, "b:set_active_field", %{}, 50)
      refute_push_event(view, "b:set_active_block", %{}, 50)
    end

    save(a)
    await(fn -> Enum.sort(faces(a)) == Enum.sort([c.ann.id, c.bob.id]) end)
    ann = c.ann.id
    assert_push_event(c.b, "b:set_active_field", %{field: "article[title]", user_id: ^ann})
    focus_title(c.b)
    assert_push_event(a, "b:set_active_field", %{field: "article[title]"})
  end

  defp focus_title(view) do
    form = with_target(view, cid_of(view, "#article_form-el"))
    render_hook(form, "focus", %{"field" => "article[title]"})
  end

  test "a copy of a published entry says that its save is published", c do
    c.article |> Ecto.Changeset.change(status: :published) |> Repo.update!()
    a = c |> tab_conn("tab-p") |> open(c.article) |> open_revision(revision!(c.article, c.ann))
    assert has_element?(a, "[data-testid=working-copy-notice]", "When you save, it goes into the published entry.")
  end

  defp faces(view) do
    for id <-
          view
          |> render()
          |> Floki.parse_document!()
          |> Floki.attribute(".page-presences [data-presence-user-id]", "data-presence-user-id"),
        do: String.to_integer(id)
  end

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "stored as a revision, the copy leaves everybody's work as it was, #{mode}", c do
      c = opened(c)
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
      assert form_assigns(c.a).copy != nil
      assert unsaved(c.article, "two") == [c.bob.id]
    end
  end

  @tag :capture_log
  test "a refused save settles neither session, and the next one settles both", c do
    c = opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    describe(c.b, "one", "By Bob, after")
    type_title(c.a, "")
    save(c.a)

    assert hd(stored(c.article)) == {"one", nil, "<p>Moved on</p>"}
    assert shown_text(c.a, "two") == "<p>In the copy</p>"
    assert form_assigns(c.a).copy != nil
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
    c = opened(c)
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
    assert form_assigns(c.a).copy == nil
    await(fn -> description(c.a, "one") == "By Bob meanwhile" end)
    assert {title(c.a), description(c.a, "two"), description(c.a, "three")} == {"Kept", "By Bob, after", ""}

    assert [draft] = drafts(c.ann)
    assert draft.payload["working_copy"]["revision"] == c.number
    assert [{["blocks", "blocks", "three"], value}] = Map.to_list(edits(draft))
    assert [%{"value" => "Dropped"}] = value["fields"]
  end

  test "a colleague's save while the copy is open leaves the copy's save its own", c do
    c = opened(c)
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
      c = opened(c)
      describe(c.b, "two", "By Bob")
      type_title(c.b, "By Bob")
      save(c.b)
      assert Repo.reload!(c.article).title == "By Bob"

      c = if unquote(write) == :save, do: tap(c, &save(&1.a)), else: activated(c, :a)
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

    c = opened(c)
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

  # What an editor did in the copy is saved, and nobody's unsaved work in the entry
  for typed? <- [true, false] do
    test "a row that a copy's save added is gone with a revision that hasn't it, typed in the copy #{typed?}", c do
      without = revision!(c.article, c.ann)
      item = Repo.insert!(%Brando.SyncTest.ArticleItem{article_id: c.article.id, label: "In the revision", sequence: 0})
      number = revision!(c.article, c.ann)
      Repo.delete!(item)
      for view <- [c.a, c.b], do: kill_live(view)
      b = open(c.bob_conn, c.article)
      a = c.conn |> open(c.article) |> open_revision(number)
      path = ~w(article items 0 label)
      # Without a row the list is an empty text
      label = fn view ->
        with %{"0" => row} <- form_params(render(view), "#article_form_form")["article"]["items"], do: row["label"]
      end

      items = fn -> for %{label: label} <- Repo.preload(Repo.reload!(c.article), :items).items, do: label end

      if unquote(typed?) do
        params = a |> render() |> form_params("#article_form_form") |> put_in(path, "By Ann") |> Map.put("_target", path)
        a |> element("#article_form_form") |> render_change(with_operation(params, a))
      end

      save(a)
      shown = if unquote(typed?), do: "By Ann", else: "In the revision"
      assert items.() == [shown]
      for view <- [a, b], do: await(fn -> label.(view) == shown end)

      drawer(a, "activate_revision", %{"value" => without})
      await(fn -> items.() == [] end)
      for view <- [a, b], do: await(fn -> label.(view) in [nil, ""] end)
      type(a, "three", "<p>Since</p>")
      save(a)
      assert items.() == []
    end
  end

  # It is written, and its form's callback runs: nobody has heard of it yet
  test "nor one whose save isn't announced when the copy is saved", c do
    c = opened(c)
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
    c = %{c | a: open_revision(c.a, number)}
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

  # Activates the revision `who` shows a copy of, from there. The page goes to the entry.
  defp activated(c, who) do
    drawer(c[who], "activate_revision", %{"value" => c.number})
    Map.put(c, who, follow(c[who]))
  end

  # Of the processes with one tab's ID, the newest is the tab
  defp in_tab(c, tab, address \\ ""), do: c |> tab_conn(tab) |> open(c.article, address)

  defp tab_conn(c, tab) do
    params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    Phoenix.LiveViewTest.put_connect_params(c.conn, params)
  end

  # Two processes of Ann's page show the copy, and the first hears nothing of the other
  defp shown_twice(c) do
    c = opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    drafts(c.ann)
    html = render(c.a)
    %{private_session: name, copy: copy} = form_assigns(c.a)
    topics = [EditSession.ref(Article, name).topic, Brando.Tenant.Topic.entry("tabs", Article, name)]

    :sys.replace_state(c.a.pid, fn state ->
      for topic <- topics, do: Phoenix.PubSub.unsubscribe(Brando.pubsub(), topic)
      state
    end)

    again = in_tab(c, "ann", address(c.a))
    page_returns(again, html, "article_form", [])
    await(fn -> {form_assigns(again).copy, shown_text(again, "two")} == {copy, "<p>In the copy</p>"} end)
    Map.put(c, :again, again)
  end

  describe "a working copy is written over the entry once" do
    setup c do
      kill_live(c.a)
      {:ok, a: in_tab(c, "ann")}
    end

    test "and a second save shows the entry, with what was typed since on offer", c do
      c = shown_twice(c)
      save(c.again)
      type_title(c.b, "By Bob, since")
      save(c.b)

      type(c.a, "three", "<p>Typed late</p>")
      save(c.a)
      c = %{c | a: led_on(c.a)}
      assert form_assigns(c.a).copy == nil
      assert Repo.reload!(c.article).title == "By Bob, since"
      assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the copy</p>", "<p>three</p>"]
      assert {title(c.a), shown_text(c.a, "three")} == {"By Bob, since", "<p>three</p>"}

      assert [draft] = drafts(c.ann)
      assert %{["blocks", "blocks", "three"] => _} = edits(draft)
      assert draft.copy_id == nil

      # They are work on the entry now
      c.a |> with_target(cid_of(c.a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => draft.id})
      await(fn -> shown_text(c.a, "three") == "<p>Typed late</p>" end)
      assert form_assigns(c.a).copy == nil
      await(fn -> shown_text(c.b, "three") == "<p>Typed late</p>" end)
    end

    for second <- [:save, :activate] do
      test "also when a revision is activated from it, before the #{second} of another process", c do
        c = c |> shown_twice() |> activated(:again)
        assert Enum.at(stored(c.article), 1) == {"two", nil, "<p>two</p>"}
        describe(c.b, "one", "By Bob, since")
        save(c.b)

        type(c.a, "three", "<p>Typed late</p>")
        if unquote(second) == :save, do: save(c.a), else: drawer(c.a, "activate_revision", %{"value" => c.number})
        assert form_assigns(led_on(c.a)).copy == nil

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
      c = opened(c)
      c = c |> Map.put(:again, in_tab(c, "ann-2", address(c.a))) |> activated(:again)
      c = %{c | a: led_on(c.a)}
      type(c.b, "three", "<p>Since</p>")
      for view <- [c.a, c.again], do: await(fn -> shown_text(view, "three") == "<p>Since</p>" end)
    end

    test "and a page that opened it meanwhile hears so", c do
      assigns = form_assigns(opened(c).a)
      copy = SharedText.shown_copy(%{assigns: assigns})
      test = self()

      # Its address is read as it mounts, and the form joins the copy after that
      :telemetry.attach(
        copy.id,
        [:phoenix, :live_view, :mount, :stop],
        fn _event, _took, %{socket: socket}, _config ->
          if Phoenix.LiveView.connected?(socket) and test in Process.get(:"$callers", []) do
            :telemetry.detach(copy.id)
            {:ok, :ok} = Repo.transaction(fn -> Brando.Drafts.end_copy(copy) end)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(copy.id) end)
      address = "?revision=#{assigns.copy.revision}&copy=#{copy.copy_id}"
      a = c |> in_tab("ann-3", address) |> led_on()
      assert form_assigns(a).copy == nil
    end

    test "also when there is nothing in it to write", c do
      c = %{c | a: open_revision(c.a, revision!(c.article, c.ann))}
      %{copy: %{id: copy}} = form_assigns(c.a)
      save(c.a)
      assert form_assigns(c.a).copy == nil
      assert %{status: :settled} = Repo.get_by!(Brando.Drafts.RecoveryDraft, copy_id: copy)
    end

    # The page's save went through, and it never heard
    test "and a page that is back after its save shows the entry", c do
      c = opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      drafts(c.ann)
      {html, address} = {render(c.a), address(c.a)}
      monitor = Process.monitor(c.a.pid)
      Process.flag(:trap_exit, true)
      giving_back(c.a, fn _article -> Process.exit(self(), :kill) end)

      push_save(c.a, "article_form", %{"stay" => true})
      assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
      catch_exit(push_save(c.a, "article_form", %{"token" => token}))
      assert_receive {:DOWN, ^monitor, _, _, _}

      a = in_tab(c, "ann", address)
      page_returns(a, html, "article_form", [])
      assert form_assigns(a).copy == nil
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
      c = opened(c)
      type(c.a, "one", "<p>Moved on</p>")
      assert hd(stored(c.article)) == {"one", nil, "<p>Moved on</p>"}

      typed = fn ->
        for %{copy_id: id} = draft when id != nil <- drafts(c.ann),
            %{address: ["blocks", _, "one"], value: value} <- draft.edits,
            do: hd(value["fields"])["value"]
      end

      assert typed.() == ["<p>Moved on</p>"]
      address = address(c.a)
      kill_live(c.a)
      a = in_tab(c, "ann", address)
      assert shown_text(a, "one") == "<p>Moved on</p>"
      assert typed.() == ["<p>Moved on</p>"]
    end

    # The session was gone, or too busy to answer, when the form joined or saves
    test "also when nothing says what is in it", c do
      c = shown_twice(c)

      forget = fn view ->
        :sys.replace_state(view.pid, fn state ->
          Process.put({SharedText, "article_form"}, %{Process.get({SharedText, "article_form"}) | draft: nil})
          state
        end)
      end

      forget.(c.again)
      save(c.again)
      forget.(c.a)
      type_title(c.b, "By Bob, since")
      save(c.b)
      save(c.a)
      c = %{c | a: led_on(c.a)}
      assert Repo.reload!(c.article).title == "By Bob, since"

      c = %{c | a: open_revision(c.a, c.number)}
      forget.(c.a)
      %{copy: %{id: copy}} = form_assigns(c.a)
      activated(c, :a)
      assert %{status: :discarded} = Repo.get_by!(Brando.Drafts.RecoveryDraft, copy_id: copy)
    end

    # Its address, and what its page holds, sent to another entry's
    test "and is never shown in the form of another entry", c do
      c = opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      html = render(c.a)
      other = Repo.insert!(%Article{title: "Other", slug: "other", language: :en, status: :draft, creator_id: c.ann.id})
      {view, _html} = live_form(c.conn, "/admin/articles/update/#{other.id}#{address(c.a)}", "article_form")
      page_returns(view, html, "article_form", [])

      assert %{copy: nil, private_session: nil} = form_assigns(view)
      assert title(view) == "Other"
      save(view)
      assert %{title: "Other"} = Repo.reload!(other)
      assert form_assigns(c.a).copy != nil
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
    a = open_revision(a, number)
    type_title(a, "Written after save, by Ann")
    save_failing(a, fn -> Process.exit(self(), :kill) end)

    await(fn -> title(c.b) == "Written after save, by Ann" end)
    assert unsaved_title(c.article) == nil
  end

  # In a site's callback, once the save is written
  defp save_failing(view, callback) do
    monitor = Process.monitor(view.pid)
    Process.flag(:trap_exit, true)

    :sys.replace_state(view.pid, fn state ->
      Process.put({Brando.SyncTest, :after_save}, callback)
      state
    end)

    push_save(view, "article_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    catch_exit(push_save(view, "article_form", %{"token" => token}))
    assert_receive {:DOWN, ^monitor, _, _, _}
  end

  @tag :capture_log
  test "a copy is over in its other tab, and its session ends, though its form's callback fails", c do
    put_test_env(EditSession, grace_period: 30_000)
    kill_live(c.a)
    path = "/admin/articles/update/#{c.article.id}/elsewhere"
    {a, _html} = c |> tab_conn("ann") |> live_form(path, "article_form")
    a = open_revision(a, revision!(c.article, c.ann))
    {again, _html} = c |> tab_conn("ann-2") |> live_form(path <> address(a), "article_form")
    ended = Article |> EditSession.ref(form_assigns(a).private_session) |> EditSession.whereis() |> Process.monitor()
    type_title(a, "Written after save, in the copy")
    await(fn -> title(again) == "Written after save, in the copy" end)
    save_failing(a, fn -> raise "a site's own" end)

    again = led_on(again)
    assert {form_assigns(again).copy, title(again)} == {nil, "Written after save, in the copy"}
    assert_receive {:DOWN, ^ended, _, _, :normal}
  end

  # No answer isn't that it replaces nothing. Whoever settles it next has the note.
  test "what a copy replaced goes with the next settle when the entry's session was too busy to say", c do
    c = opened(c)
    %{copy: %{id: copy}} = form_assigns(c.a)
    session = c.article |> EditSession.ref_for() |> EditSession.whereis()
    :sys.suspend(session)
    settling = Task.async(fn -> SharedText.settle_copy(c.article, c.ann, copy) end)

    # It has given up the first question by the time it asks another
    await(fn -> :text in asked(session) end, 400)
    :sys.resume(session)
    Task.await(settling, 10_000)
    assert discarded?(c.article)

    SharedText.settle_copy(c.article, c.ann, copy)
    refute discarded?(c.article)
  end

  # It answers again before the page is told that the copy is saved
  test "a copy's save takes its blocks to the entry's session when the copy's was too busy to say what is left", c do
    c = opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    copy = Article |> EditSession.ref(form_assigns(c.a).private_session) |> EditSession.whereis()

    busy =
      Task.async(fn ->
        receive do: (:busy -> :ok)
        # It has given up the first question by the time it asks another
        await(fn -> match?([:rebase, _next | _], Enum.drop_while(asked(copy), &(&1 != :rebase))) end, 800)
        :sys.resume(copy)
      end)

    after_save(c.a, fn _entry, _user ->
      :sys.suspend(copy)
      send(busy.pid, :busy)
    end)

    save(c.a)
    Task.await(busy)
    assert Enum.at(stored(c.article), 1) == {"two", nil, "<p>In the copy</p>"}

    type(c.a, "three", "<p>And on</p>")
    await(fn -> shown_text(c.b, "three") == "<p>And on</p>" end)
    assert unsaved(c.article, "three") == [c.ann.id]
    type(c.b, "two", "<p>By Bob</p>")
    await(fn -> shown_text(c.a, "two") == "<p>By Bob</p>" end)
  end

  # What a session that is suspended is asked, the first first
  defp asked(session) do
    for {:"$gen_call", _from, request} <- elem(Process.info(session, :messages), 1), do: elem(request, 0)
  end

  # The address gives everybody a copy of their own, under the one ID
  for write <- [:save, :activate] do
    test "a colleague's copy at the address of another's replaces nothing the other had seen, #{write}", c do
      c = opened(c)
      cid = Users.insert_user(role: :superuser)
      theirs = Phoenix.ConnTest.build_conn() |> log_in_user(cid) |> open(c.article, address(c.a))
      type(theirs, "three", "<p>By Cid</p>")

      if unquote(write) == :save,
        do: save(theirs),
        else: theirs |> tap(&drawer(&1, "activate_revision", %{"value" => c.number})) |> follow()

      assert unsaved(c.article, "three") == [c.bob.id]
      assert description(c.b, "three") == "By Bob, before"
      assert discarded?(c.article)

      # What it wrote is in the other's copy, whose save replaces what its editor had seen
      if unquote(write) == :save, do: await(fn -> shown_text(c.a, "three") == "<p>By Cid</p>" end)
      save(c.a)
      refute discarded?(c.article)
      assert unsaved(c.article, "three") == []
    end
  end

  test "a block that two editors of one address have each changed is there from both when it was taken out", c do
    c = opened(c)
    cid = Users.insert_user(role: :superuser)
    theirs = Phoenix.ConnTest.build_conn() |> log_in_user(cid) |> open(c.article, address(c.a))
    type(c.a, "two", "<p>By Ann</p>")
    type(theirs, "two", "<p>By Cid</p>")
    changed(c, :deleted)
    await(fn -> {brought_back(c.a), brought_back(theirs)} == {["<p>By Ann</p>"], ["<p>By Cid</p>"]} end)

    save(c.a)
    await(fn -> brought_back(theirs) == ["<p>By Ann</p>", "<p>By Cid</p>"] end)
    save(theirs)
    texts = for {uid, _, text} <- stored(c.article), uid not in ~w(one three), do: text
    assert Enum.sort(texts) == ["<p>By Ann</p>", "<p>By Cid</p>"]
  end

  # It is put back there and then by the tab that edits, and there is none
  test "a copy in a tab that only shows it is asked about a block that was taken out once it edits", c do
    kill_live(c.a)
    c = opened(%{c | a: in_tab(c, "ann")})
    type(c.a, "two", "<p>By Ann</p>")
    shows = in_tab(c, "ann-2", address(c.a))
    await(fn -> shown_text(shows, "two") == "<p>By Ann</p>" end)
    kill_live(c.a)
    changed(c, :deleted)
    await(fn -> not has_element?(shows, "#entry_block_form-two") end)
    settle(shows)
    refute form_assigns(shows).tab_editing?
    refute has_element?(shows, "[data-testid=taken-out]")

    shows |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    await(fn -> form_assigns(shows).tab_editing? end)
    shows |> element("[data-testid=taken-out] button", "Put it back") |> render_click()
    await(fn -> brought_back(shows) == ["<p>By Ann</p>"] end)
  end

  defp brought_back(view) do
    forms = view |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^='entry_block_form-']", "id")
    Enum.sort(for "entry_block_form-" <> uid <- forms, uid not in ~w(one two three), do: shown_text(view, uid))
  end

  # No draft gets markup that a rich text refuses: the page has it alone, and asks before
  # it is left for good
  test "a page takes what is stored nowhere along to a revision it opens, and leaves the rest where it is", c do
    number = revision!(c.article, c.ann)
    kill_live(c.a)
    refused = ~s{<p><a href="javascript:alert(1)">link</a></p>}
    tab = EditorTab.open(c.conn, "ann", "article_form", "/admin/articles/update/#{c.article.id}/notes")
    tab = EditorTab.type(tab, "article_form_form", ["article", "subtitle"], refused)
    tab = tab |> EditorTab.type("article_form_form", ["article", "title"], "Unsaved") |> quiet()
    assert tab.waiting?

    EditorTab.push(tab, "select_revision", %{"revision" => number}, "#article_form-revisions-drawer-tab-activity")
    tab = quiet(tab)
    assert tab.path =~ "/notes?revision=#{number}&copy="
    assert {tab.waiting?, title(tab.view)} == {true, "Blocks"}
    assert Enum.any?(tab.told, &(&1 =~ "keep this editor open"))
    assert unsaved_title(c.article) == "Unsaved"
    assert [%{edits: [%{address: ["title"]}]}] = drafts(c.ann)
  end

  test "what a page hasn't sent yet is in the entry when a revision is opened from it", c do
    number = revision!(c.article, c.ann)
    html = render(c.a)

    typed = [
      typed_input("article[title]", "Last words", was: "Blocks"),
      typed_in_block(html, "one", "blocks", text_path(), "<p>Last words</p>", was: "<p>one</p>")
    ]

    in_drawer(c.a, "select_revision", %{"revision" => number})
    a = led_on(c.a, typed)
    assert {title(a), shown_text(a, "one"), form_assigns(a).copy.revision} == {"Blocks", "<p>one</p>", number}
    await(fn -> {title(c.b), shown_text(c.b, "one")} == {"Last words", "<p>Last words</p>"} end)
    assert unsaved(c.article, "one") == [c.ann.id]

    # It was there when the copy was opened, so the copy replaces it
    save(a)
    for view <- [a, c.b], do: await(fn -> {title(view), shown_text(view, "one")} == {"Blocks", "<p>one</p>"} end)
    assert {unsaved_title(c.article), unsaved(c.article, "one")} == {nil, []}
  end

  # A page lets go of its typing when it hears that it is stored, or is led on
  test "what a page hasn't sent yet is stored before the page goes to a revision", c do
    number = revision!(c.article, c.ann)
    # Nothing else has it written for a minute
    session = EditSession.whereis(EditSession.ref_for(c.article))
    :sys.replace_state(session, &put_in(&1.recovery.started_at, System.monotonic_time(:millisecond) + 60_000))
    {test, view} = {self(), c.a.pid}

    :telemetry.attach(
      {__MODULE__, view},
      [:phoenix, :live_component, :handle_event, :stop],
      fn _event, _took, %{event: event}, _config ->
        if self() == view and event == "unstored",
          do: send(test, {:stored, Enum.map(Repo.all(Brando.Drafts.RecoveryEdit), & &1.value)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, view}) end)
    in_drawer(c.a, "select_revision", %{"revision" => number})
    led_on(c.a, [typed_input("article[title]", "Last words", was: "Blocks")])
    assert_receive {:stored, [%{"title" => "Last words"}]}
  end

  # A page lets go of nothing that isn't stored. It takes it along, and sends it again as
  # typing in the entry.
  for why <- [:refused, :away] do
    test "what can't be stored in the entry goes along to a revision, and is stored from there, #{why}", c do
      number = revision!(c.article, c.ann)
      kill_live(c.a)
      tab = EditorTab.open(c.conn, "ann", "article_form", "/admin/articles/update/#{c.article.id}")
      session = EditSession.whereis(EditSession.ref_for(c.article))

      # Of content that an environment copy has replaced since, or the database takes nothing
      if unquote(why) == :refused,
        do: :sys.replace_state(session, &put_in(&1.recovery.header.content_id, Ecto.UUID.generate())),
        else: Repo.query!("SET ROLE pg_read_all_data")

      tab = EditorTab.type(tab, "article_form_form", ["article", "title"], "Last words")
      EditorTab.push(tab, "select_revision", %{"revision" => number}, "#article_form-revisions-drawer-tab-activity")
      settle(tab.view)
      {true, tab} = EditorTab.hear(tab)
      Repo.query!("RESET ROLE")

      tab = heard_until(tab, &(&1.path =~ "?revision=#{number}&copy="))
      assert tab.waiting?
      heard_until(tab, &(not &1.waiting?))
      # Its session can store it too, once the database is back
      drafts = Brando.Drafts.RecoveryDraft |> Repo.all() |> Repo.preload(:edits)
      titles = for %{status: :open, edits: edits} <- drafts, %{value: %{"title" => title}} <- edits, do: title
      assert Enum.uniq(titles) == ["Last words"]
    end
  end

  # As long as a page waits for it
  @tag :every_combination
  test "what takes too long to store stays with the page when a revision is opened", c do
    number = revision!(c.article, c.ann)
    pause = QueryPause.pause(Repo, "entry_recovery_edits")
    in_drawer(c.a, "select_revision", %{"revision" => number})
    assert_push_event(c.a, "b:recovery", %{release: true}, 5_000)
    typed = [typed_input("article[title]", "Last words", was: "Blocks")]
    page = Task.async(fn -> hand_typing(c.a, "article_form", typed) end)
    writer = QueryPause.await(pause)
    assert_push_event(c.a, "b:recovery", %{leads_to: "/admin/articles/update/" <> _} = told, 10_000)
    QueryPause.resume(pause, writer)
    Task.await(page)
    refute is_map_key(told, :stored)
  end

  defp heard_until(tab, there?, tries \\ 500) do
    {said?, tab} = EditorTab.hear(tab)

    cond do
      there?.(tab) -> tab
      tries == 0 -> flunk("the page is at #{tab.path}, and #{if tab.waiting?, do: "holds", else: "doesn't hold"} typing")
      true -> if(said?, do: :ok, else: Process.sleep(10)) && heard_until(tab, there?, tries - 1)
    end
  end

  defp quiet(tab) do
    Brando.Test.EditSessionFlushes.flush_all()
    {said?, tab} = EditorTab.hear(tab)
    EditorTab.settle(tab)
    if said?, do: quiet(tab), else: tab
  end

  # Whether anything is stored of it or not
  for stores? <- [true, false] do
    test "an activation asks before it discards what is changed in a copy, stored #{stores?}", c do
      asks? = &(render(&1) =~ "What you have changed in this working copy is discarded.")
      opened = if unquote(stores?), do: & &1.(), else: &storing_nothing/1

      # The address of the copy too, in another tab
      a =
        opened.(fn ->
          kill_live(c.a)
          c.conn |> open(c.article) |> open_revision(revision!(c.article, c.ann))
        end)

      b = opened.(fn -> in_tab(c, "ann-2", address(a)) end)

      for view <- [a, b] do
        view |> with_target(cid_of(view, "#article_form-el")) |> render_hook("toggle_revisions_drawer_status", %{})
        in_drawer(view, "tab", %{"tab" => "revisions"})
        in_drawer(view, "fetch_revisions", %{})
        await(fn -> render(view) =~ "This immediately replaces the saved entry." end)
        refute asks?.(view)
      end

      type(a, "one", "<p>In the copy</p>")
      await(fn -> asks?.(a) end)

      take_over(b, a, [], render(a))
      await(fn -> asks?.(b) end)
    end
  end

  # An entry that many revisions are opened from is told of the latest ones, and of those
  # that are open
  test "what copies replace is forgotten once it is gone, and for all but the latest that were left", c do
    c = opened(c)
    session = c.article |> EditSession.ref_for() |> EditSession.whereis()
    assert [_note] = :sys.get_state(session).copies
    %{copy: %{id: copy}} = form_assigns(c.a)

    for _ <- 1..60 do
      copy = EditSession.copy_ref(c.article, c.ann.id, Ecto.UUID.generate())
      EditSession.note_copy(session, copy, %EditSession.Replaced{})
    end

    assert length(:sys.get_state(session).copies) == 51
    save(c.a)
    refute discarded?(c.article)
    refute List.keymember?(:sys.get_state(session).copies, EditSession.copy_ref(c.article, c.ann.id, copy).key, 0)
  end

  # Whose work it is can't be told from what was done since
  test "a copy replaces nothing in an entry whose session has died", c do
    c = opened(c)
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

    c = opened(c)
    c.b |> element("#article_items-table .add-entry-button") |> render_click()
    type_item.("By Bob")
    save(c.b)
    assert %{items: [%{label: "By Bob"}]} = Repo.preload(Repo.reload!(c.article), :items)
    type_item.("By Bob, since")

    c = activated(c, :a)
    assert Repo.preload(Repo.reload!(c.article), :items).items == []
    await(fn -> has_element?(c.b, "[data-testid=loose-rows]", "By Bob, since") end)
    refute has_element?(c.a, "[data-testid=loose-rows]")
    assert inspect(c.bob |> drafts() |> Enum.map(&edits/1)) =~ "By Bob, since"
  end

  test "a colleague's save that collected before the copy's was stored writes the copy's rows", c do
    c = opened(c)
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

  # The boundary goes with the copy: opened again from its draft, it still
  # replaces what it did, and nothing done since.
  test "a working copy restored after a reload keeps what others have done since it was first opened", c do
    c = opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    describe(c.b, "one", "By Bob, after")
    type_title(c.b, "By Bob, after")

    kill_live(c.a)
    a = open(c.conn, c.article)
    assert title(a) == "By Bob, after"
    copy = Enum.find(drafts(c.ann), & &1.payload["working_copy"])
    a |> with_target(cid_of(a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => copy.id})
    a = led_on(a)
    assert shown_text(a, "two") == "<p>In the copy</p>"
    save(a)

    assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the copy</p>", "<p>three</p>"]
    refute discarded?(c.article)
    assert unsaved(c.article, "one") == [c.bob.id]
    assert unsaved_title(c.article) == "By Bob, after"
    for view <- [a, c.b], do: await(fn -> description(view, "one") == "By Bob, after" end)
  end

  @main "#article_form_form"
  @typed_places [
    field: {@main, ~w(article title), "%"},
    row: {@main, ~w(article quotes 0 text), "%"},
    block: {"#entry_block_form-one", text_path(), "<p>%</p>"}
  ]

  # It is no change to the entry, and one to the revision
  for {place, at} <- @typed_places, shared <- [false, true] do
    @tag shared: shared, at: at
    test "what the entry has is in a copy it was typed in after a reload, also when it is another by then, #{place}, shared #{shared}",
         %{at: {form, path, text}} = c do
      put_test_env(:collaborative_text, c.shared)
      at = &(&1 |> render() |> form_params(form) |> get_in(path))
      text = &String.replace(text, "%", &1)

      put = fn view, value ->
        params = view |> render() |> form_params(form) |> put_in(path, text.(value)) |> Map.put("_target", path)
        view |> element(form) |> render_change(params)
        await(fn -> at.(view) == text.(value) end)
      end

      c.article |> Ecto.Changeset.change(quotes: [%{text: "Revision"}]) |> Repo.update!() |> EditSession.sync_saved()
      await(fn -> render(c.b) =~ "article[quotes][0][text]" end)
      put.(c.b, "Revision")
      save(c.b)
      number = revision!(c.article, c.ann)
      put.(c.b, "Entry")
      save(c.b)

      a = open_revision(c.a, number)
      assert at.(a) == text.("Revision")
      put.(a, "Entry")
      address = address(a)
      b = in_tab(c, "ann-2", address)
      assert at.(b) == text.("Entry")
      kill_live(b)

      again = fn a ->
        drafts(c.ann)
        kill_live(a)
        a = open(c.conn, c.article, address)
        assert at.(a) == text.("Entry")
        a
      end

      a = again.(a)
      put.(c.b, "Later")
      save(c.b)
      settle(a)
      assert at.(a) == text.("Entry")
      a = again.(a)

      # The same while no page has the copy
      kill_live(a)
      put.(c.b, "Last")
      save(c.b)
      a = open(c.conn, c.article, address)
      assert at.(a) == text.("Entry")
      save(a)
      await(fn -> at.(c.b) == text.("Entry") end)
    end
  end

  # The copy's session can be there still when the page is back, or be gone
  for back <- [:reconnect, :restart] do
    test "what is typed offline in a copy is in the copy after a #{back}, and in nobody's entry", c do
      c = opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      drafts(c.ann)
      {html, address} = {render(c.a), address(c.a)}
      copy = EditSession.whereis(EditSession.ref(Article, form_assigns(c.a).private_session))
      if unquote(back) == :reconnect, do: :sys.replace_state(copy, &%{&1 | grace_ms: 30_000})
      kill_live(c.a)
      a = open(c.conn, c.article, address)

      typed = [
        typed_input("article[title]", "Copy, offline"),
        typed_in_block(html, "two", "blocks", text_path(), "<p>Two, offline</p>"),
        typed_in_block(html, "three", "blocks", text_path(), "<p>Three, offline</p>")
      ]

      page_returns(a, html, "article_form", typed)
      await(fn -> shown_text(a, "three") == "<p>Three, offline</p>" end)
      await(fn -> {title(a), shown_text(a, "two")} == {"Copy, offline", "<p>Two, offline</p>"} end)
      assert form_assigns(a).copy.revision == c.number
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
      {:ok, a: in_tab(c, "ann"), b: open(c.bob_conn, c.article)}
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
        c = opened(c)
        if unquote(copy) == :edited, do: type(c.a, "two", "<p>In the copy</p>")
        html = render(c.a)
        two = shown_text(c.a, "two")

        a = in_tab(c, "ann", address(c.a))
        page_returns(a, html, "article_form", typed_offline(html))
        await(fn -> shown_text(a, "three") == "<p>Three, offline</p>" end)
        await(fn -> {title(a), item(a), shown_text(a, "two")} == {"Copy, offline", "Item, offline", two} end)
        assert form_assigns(a).copy == form_assigns(c.a).copy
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
        c = opened(c)
        type(c.a, "two", "<p>In the copy</p>")
        html = render(c.a)
        changed(c, unquote(change))

        a = go_on(c, html, unquote(way))
        await(fn -> shown_text(a, "three") == "<p>Three, offline</p>" end)
        assert {title(a), item(a), form_assigns(a).copy.revision} == {"Copy, offline", "Item, offline", c.number}
        assert_nothing_in_the_entry(c)

        save(a)
        assert_saved_over(c, unquote(change), "<p>Three, offline</p>")

        assert %{title: "Copy, offline", items: [%{label: "Item, offline"}]} =
                 Repo.preload(Repo.reload!(c.article), :items)
      end
    end

    defp go_on(c, html, :page_back) do
      a = in_tab(c, "ann", address(c.a))
      page_returns(a, html, "article_form", typed_offline(html))
      a
    end

    defp go_on(c, html, :takeover) do
      a = in_tab(c, "ann-2", address(c.a))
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
      c = opened(c)
      b = in_tab(c, "ann-2", address(c.a))
      take_over(b, c.a, [], render(c.a))
      assert form_assigns(b).private_session == form_assigns(c.a).private_session
      type(c.b, "three", "<p>By Bob</p>")
      save(c.b)
      save(b)
      type_title(b, "Since")
      save(b)

      c = %{c | a: led_on(c.a)}
      assert {form_assigns(c.a).copy, shown_text(c.a, "three")} == {nil, "<p>By Bob</p>"}
      take_over(c.a, b, [], render(b))
      assert title(c.a) == "Since"
      save(c.a)
      assert Repo.reload!(c.article).title == "Since"
    end

    test "shows the entry when another tab has saved the copy and closed", c do
      c = opened(c)
      b = in_tab(c, "ann-2", address(c.a))
      take_over(b, c.a, [], render(c.a))
      save(b, false)
      a = led_on(c.a)
      assert {form_assigns(a).copy, shown_text(a, "one")} == {nil, "<p>one</p>"}
    end

    # Nobody had changed anything in the copy that was stored, and the revision is gone
    test "is offered what it typed when there is nothing left of the copy", c do
      c = opened(c)
      {html, address} = {render(c.a), address(c.a)}
      kill_live(c.a)
      {1, _} = Revisions.delete_revision(Article, c.article.id, c.number, c.ann)

      a = in_tab(c, "ann", address)
      typed = typed_offline(html)
      page_returns(a, html, "article_form", typed)
      assert_kept_apart(a, typed, c.number)
      assert {form_assigns(a).copy, title(a)} == {nil, "Discarded by Ann"}
      assert_nothing_in_the_entry(c)
    end

    test "puts in the copy what was typed in it, whatever else the page holds", c do
      typed = fn view, name, value -> Map.put(typed_input("article[#{name}]", value), "draft", draft_name(view)) end
      entry = typed.(c.a, "title", "Title, offline")
      c = opened(c)
      hand_typing(c.a, "article_form", [entry, typed.(c.a, "subtitle", "Copy, offline")])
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
      c = opened(c)
      type(c.a, "two", "<p>In the copy</p>")
      changed(c, unquote(change))
      save(c.a)
      assert_saved_over(c, unquote(change), "<p>three</p>")
      assert form_assigns(c.a).copy == nil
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
      {:deleted, blocks} -> assert [^one, {_new, nil, ^two}, ^three] = blocks
    end
  end

  # The draft has something for the title alone. The field goes along all the same.
  for restored <- [:page_back, :on_request] do
    test "a restored copy with the entry's own blocks has them in its session, #{restored}", c do
      number = revision!(c.article, c.ann)
      type_title(c.a, "Moved on")
      save(c.a)
      c = %{c | a: open_revision(c.a, number)}
      type_title(c.a, "In the copy")
      [%{id: draft} = kept] = drafts(c.ann)
      assert Map.keys(edits(kept)) == [["title"]]
      {html, address} = {render(c.a), address(c.a)}
      kill_live(c.a)

      a =
        if unquote(restored) == :page_back do
          c.conn |> open(c.article, address) |> tap(&page_returns(&1, html, "article_form", []))
        else
          a = open(c.conn, c.article)
          a |> with_target(cid_of(a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => draft})
          led_on(a)
        end

      assert {form_assigns(a).copy.revision, title(a)} == {number, "In the copy"}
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
    c = opened(c)
    type(c.a, "two", "<p>In the first</p>")
    type(c.b, "three", "<p>By Bob</p>")
    params = c.b |> render() |> form_params("#article_form_form") |> put_in(~w(article subtitle), "By Bob")
    c.b |> element("#article_form_form") |> render_change(Map.put(params, "_target", ~w(article subtitle)))
    save(c.b)
    first = form_assigns(c.a).private_session

    c = %{c | a: open_revision(c.a, c.number)}
    assert shown_text(c.a, "two") == "<p>two</p>"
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
  test "a copy goes on over an entry that is put in its form", c do
    c = opened(c)
    type(c.a, "two", "<p>In the copy</p>")
    c.article |> Ecto.Changeset.change(subtitle: "Written by the site") |> Repo.update!()
    entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    message = [id: "article_form", action: :update_entry, updated_entry: entry]
    Phoenix.LiveView.send_update(c.a.pid, BrandoAdmin.Components.Form, message)
    settle(c.a)
    assert form_assigns(c.a).copy
    assert {title(c.a), shown_text(c.a, "two")} == {"Blocks", "<p>In the copy</p>"}
    subtitle = fn view -> view |> render() |> form_params("#article_form_form") |> get_in(~w(article subtitle)) end
    assert subtitle.(c.a) == "Written by the site"
  end

  # The session can't be started again, say
  describe "blocks without a session" do
    for shown <- [:entry, :copy] do
      test "take nothing, say so and are not saved, in #{shown}", c do
        c = if unquote(shown) == :copy, do: opened(c), else: c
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

        c = %{c | a: open_revision(c.a, 0)}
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
      c = %{c | a: open_revision(c.a, 0)}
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
        a = open_revision(a, 0)
        assert in_slot(a, @markup) =~ "Stored"
        if unquote(way) == :saved, do: save(a), else: activated(%{a: a, number: 0}, :a)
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
      c = %{c | a: open_revision(c.a, 0)}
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
        a = open_revision(a, 0)
        assert in_slot(a, @kind) == unquote(kind)
        save(a)
        for view <- [a, c.b], do: await(fn -> in_slot(view, @kind) == unquote(kind) end)
        assert unsaved(c.article, "slot") == []
      end
    end
  end

  test "activating a revision that is open as a working copy drops what the copy replaced", c do
    c = opened(c)
    describe(c.b, "two", "By Bob, after")
    c = activated(c, :a)
    assert hd(stored(c.article)) == {"one", nil, "<p>one</p>"}
    refute discarded?(c.article)
    assert unsaved(c.article, "two") == [c.bob.id]
    assert {unsaved(c.article, "one"), unsaved(c.article, "three")} == {[], []}

    for view <- [c.a, c.b] do
      await(fn -> has_element?(view, "#entry_block_form-one") and shown_text(view, "one") == "<p>one</p>" end)
      await(fn -> {title(view), description(view, "two")} == {"Blocks", "By Bob, after"} end)
    end
  end

  # A session waits a while for its editors. That of a copy that is over has nobody to
  # wait for, and what it has left is on offer once it is gone.
  test "what is typed in the copy while it is saved is on offer in the entry at once", c do
    put_test_env(EditSession, grace_period: 30_000)
    c = opened(c)
    copy = EditSession.ref(Article, form_assigns(c.a).private_session)
    type(c.a, "two", "<p>In the copy</p>")
    push_save(c.a, "article_form", %{"stay" => true})
    assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
    type(c.a, "two", "<p>Typed while saving</p>")
    push_save(c.a, "article_form", %{"token" => token})
    settle(c.a)

    assert Enum.at(stored(c.article), 1) == {"two", nil, "<p>In the copy</p>"}
    await(fn -> has_element?(c.a, "[data-testid=draft-notice]") end)
    assert EditSession.whereis(copy) == nil
    assert [draft] = drafts(c.ann)
    assert inspect(edits(draft)) =~ "Typed while saving"

    # One that isn't over is there for a page that is back
    a = open_revision(c.a, c.number)
    copy = EditSession.ref(Article, form_assigns(a).private_session)
    kill_live(a)
    settle(c.b)
    assert %{clients: clients} = copy |> EditSession.whereis() |> :sys.get_state()
    assert clients == %{}
  end

  # Handled once the save has written, before the blocks are read again
  test "a keystroke that waits behind the copy's save goes along to the entry's session", c do
    c = opened(c)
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

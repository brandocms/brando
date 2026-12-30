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
  alias Brando.ProposalFixtures
  alias Brando.Revisions
  alias Brando.StoredVersions
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias Brando.Villain.Blocks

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

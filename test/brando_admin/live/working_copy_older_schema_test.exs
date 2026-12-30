defmodule BrandoAdmin.WorkingCopyOlderSchemaTest do
  # A revision from before a block field, a list or a field says nothing of it.
  # Opened as a working copy it leaves that as the entry has it, however the
  # copy is edited, stored, saved or restored
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, set: 4, shown_text: 2, text_path: 0, type: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]
  import Brando.TwoArticleEditors
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.EntryDocument
  alias Brando.ProposalFixtures
  alias Brando.Revisions
  alias Brando.StoredVersions
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleItem
  alias Brando.SyncTest.ArticleQuote
  alias Brando.Translations
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.BlockField

  @moduletag notes: true

  setup :two_editors

  # Revision 0 is from before `notes` and `subtitle`. The entry has moved on
  # since, and has both.
  defp older!(c) do
    entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    StoredVersions.revision!(entry, 0, &Map.drop(&1, [:entry_notes, :subtitle]))
    Repo.update_all(from(b in Block, where: b.uid == "note"), set: [module_version: 7])
    type(c.a, "one", "<p>Since</p>")
    type(c.a, "note", "<p>Noted since</p>")
    type_title(c.a, "Since")
    type_field(c.a, "subtitle", "<p>Since</p>")
    save(c.a)
    assert %{title: "Since", subtitle: "<p>Since</p>"} = Repo.reload!(c.article)
    note()
  end

  defp note, do: Repo.one!(from(b in Block, where: b.uid == "note", select: map(b, [:id, :sync_uid, :module_version])))

  defp type_field(view, field, value) do
    params = view |> render() |> form_params("#article_form_form") |> put_in(["article", field], value)
    view |> element("#article_form_form") |> render_change(Map.put(params, "_target", ["article", field]))
  end

  defp field(view, field), do: view |> render() |> form_params("#article_form_form") |> get_in(["article", field])

  defp shows_older(view) do
    await(fn -> shown_text(view, "one") == "<p>one</p>" end)
    assert {title(view), field(view, "subtitle")} == {"Blocks", "<p>Since</p>"}
    assert shown_text(view, "note") == "<p>Noted since</p>"
  end

  # What the open drawer says of the revision that is loaded
  defp notice(view) do
    drawer = "#article_form-revisions-drawer"
    unless has_element?(view, "#{drawer} .activity-timeline"), do: form_event(view, "toggle_revisions_drawer_status")
    view |> element("#{drawer} .revision-preview-notice") |> render()
  end

  defp form_event(view, event, params \\ %{}),
    do: view |> with_target(cid_of(view, "#article_form-el")) |> render_hook(event, params)

  defp revision(c, number) do
    {:ok, {_revision, document}} = Revisions.get_document(Article, c.article.id, number)
    document
  end

  for mode <- [:legacy, :groups], documents? <- [false, true] do
    describe "with #{mode} and stored as #{if documents?, do: "a document", else: "a term"}," do
      @describetag mode: mode

      setup do
        put_test_env(:store_entry_documents, unquote(documents?))
        :ok
      end

      test "what the revision lacks is shown, stored and saved as the entry has it", c do
        note = older!(c)
        load_revision(c.a, 0)
        shows_older(c.a)
        type(c.a, "two", "<p>In the copy</p>")
        assert notice(c.a) =~ "Revision 0 is loaded"
        assert notice(c.a) =~ "from before these fields, which keep what the entry has now: subtitle and notes."

        form_event(c.a, "store_revision")
        await(fn -> match?({:ok, _}, Revisions.get_document(Article, c.article.id, 2)) end)
        assert %{title: "Blocks", subtitle: "<p>Since</p>", entry_notes: [%{block: %{uid: "note"}}]} = revision(c, 2)

        save(c.a)
        assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the copy</p>", "<p>three</p>"]
        assert stored(c.article, :notes) == [{"note", nil, "<p>Noted since</p>"}]
        assert note() == note
        assert %{title: "Blocks", subtitle: "<p>Since</p>"} = Repo.reload!(c.article)
      end
    end
  end

  test "what the revision lacks is edited in the copy alone", c do
    older!(c)
    load_revision(c.a, 0)
    type(c.a, "note", "<p>In the copy</p>")
    refute inspect(state(c.article, :notes)) =~ "In the copy"
    type(c.b, "note", "<p>By Bob</p>")

    save(c.a)
    assert stored(c.article, :notes) == [{"note", nil, "<p>In the copy</p>"}]
  end

  # Bob had unsaved work in what revision 0 lacks, and in what it has, before Ann
  # loads it
  defp opened_over_bobs_work(c) do
    older!(c)
    type(c.b, "note", "<p>By Bob</p>")
    type_field(c.b, "subtitle", "<p>By Bob</p>")
    describe(c.b, "one", "By Bob")
    await(fn -> {shown_text(c.a, "note"), field(c.a, "subtitle")} == {"<p>By Bob</p>", "<p>By Bob</p>"} end)
    load_revision(c.a, 0)
    shows_older(c.a)
  end

  # Nothing of it is saved, and it is still unsaved in the forms
  defp keeps_bobs_work(c, views) do
    assert Repo.reload!(c.article).title == "Blocks"
    assert Repo.reload!(c.article).subtitle == "<p>Since</p>"
    assert stored(c.article, :notes) == [{"note", nil, "<p>Noted since</p>"}]

    for view <- views do
      await(fn -> {shown_text(view, "note"), field(view, "subtitle")} == {"<p>By Bob</p>", "<p>By Bob</p>"} end)
      # What the revision has replaced his work, as it did
      await(fn -> description(view, "one") == "" end)
    end

    save(c.b)
    assert stored(c.article, :notes) == [{"note", nil, "<p>By Bob</p>"}]
    assert Repo.reload!(c.article).subtitle == "<p>By Bob</p>"
  end

  test "saving the copy leaves what a colleague had unsaved in what the revision lacks", c do
    opened_over_bobs_work(c)
    type(c.a, "two", "<p>In the copy</p>")
    save(c.a)
    keeps_bobs_work(c, [c.a, c.b])
  end

  test "so does activating the revision while the copy is open", c do
    opened_over_bobs_work(c)
    drawer(c.a, "activate_revision", %{"value" => 0})
    await(fn -> Repo.reload!(c.article).title == "Blocks" end)
    await(fn -> has_element?(c.a, "#entry_block_form-note") end)
    keeps_bobs_work(c, [c.a, c.b])
  end

  test "so does saving a copy that is restored after a reload", c do
    opened_over_bobs_work(c)
    type(c.a, "two", "<p>In the copy</p>")
    assert [draft] = drafts(c.ann)
    kill_live(c.a)

    a = open(c.conn, c.article, "/notes")
    form_event(a, "draft_restore", %{"id" => draft.id})
    await(fn -> shown_text(a, "two") == "<p>In the copy</p>" end)
    settle(a)
    shows_older(a)
    save(a)
    keeps_bobs_work(c, [a, c.b])
  end

  # The copy comes back whole, and with what was typed in it meanwhile
  test "so does saving a copy whose page is back after a lost connection", c do
    opened_over_bobs_work(c)
    type(c.a, "two", "<p>In the copy</p>")
    a = come_back(c, c.a, "/notes")
    shows_older(a)
    assert notice(a) =~ "Revision 0 is loaded"
    save(a)
    keeps_bobs_work(c, [a, c.b])
  end

  test "what is typed offline in what the revision lacks is the copy's, and leaves a colleague's work on it", c do
    opened_over_bobs_work(c)
    type(c.a, "two", "<p>In the copy</p>")
    html = render(c.a)
    a = come_back(c, c.a, "/notes", [typed_in_block(html, "note", "notes", text_path(), "<p>Offline</p>")])
    await(fn -> shown_text(a, "note") == "<p>Offline</p>" end)
    assert shown_text(c.b, "note") == "<p>By Bob</p>"
    save(a)
    assert stored(c.article, :notes) == [{"note", nil, "<p>Offline</p>"}]
    assert Repo.reload!(c.article).subtitle == "<p>Since</p>"
    for view <- [a, c.b], do: await(fn -> shown_text(view, "note") == "<p>By Bob</p>" end)
  end

  # Ann's page, which had the copy with something typed in block `two`, is back.
  # Gives the view it is in.
  defp come_back(c, a, form, typed \\ []) do
    drafts(c.ann)
    html = render(a)
    kill_live(a)
    a = open(c.conn, c.article, form)
    page_returns(a, html, "article_form", typed)
    await(fn -> shown_text(a, "two") == "<p>In the copy</p>" end)
    settle(a)
    a
  end

  test "what a colleague saves in what the revision lacks stays when the copy is saved", c do
    older!(c)
    load_revision(c.a, 0)
    type(c.a, "two", "<p>In the copy</p>")
    type(c.b, "note", "<p>Saved by Bob</p>")
    type_field(c.b, "subtitle", "<p>Saved by Bob</p>")
    save(c.b)
    assert stored(c.article, :notes) == [{"note", nil, "<p>Saved by Bob</p>"}]
    save(c.a)
    assert Repo.reload!(c.article).title == "Blocks"
    assert stored(c.article, :notes) == [{"note", nil, "<p>Saved by Bob</p>"}]
    assert Repo.reload!(c.article).subtitle == "<p>Saved by Bob</p>"
  end

  # Which operations a copy replaced is of the revision it shows, or that is
  # activated, not of the one that was open before
  test "a revision that has the field replaces what was unsaved there, whichever copy is open", c do
    older!(c)
    number = revision!(c.article, c.ann)
    type_title(c.a, "Moved on")
    save(c.a)
    type(c.b, "note", "<p>By Bob</p>")
    type_field(c.b, "subtitle", "<p>By Bob</p>")
    await(fn -> {shown_text(c.a, "note"), field(c.a, "subtitle")} == {"<p>By Bob</p>", "<p>By Bob</p>"} end)
    load_revision(c.a, 0)
    load_revision(c.a, number)
    assert title(c.a) == "Since"
    save(c.a)
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "note") == "<p>Noted since</p>" end)
    await(fn -> field(c.b, "subtitle") == "<p>Since</p>" end)
    assert state(c.article, :notes).authors == %{}
  end

  test "activating a revision without the field leaves the work there, though the open copy has it", c do
    older!(c)
    number = revision!(c.article, c.ann)
    type_title(c.a, "Moved on")
    save(c.a)
    type(c.b, "note", "<p>By Bob</p>")
    await(fn -> shown_text(c.a, "note") == "<p>By Bob</p>" end)
    load_revision(c.a, number)
    await(fn -> shown_text(c.a, "note") == "<p>Noted since</p>" end)
    drawer(c.a, "activate_revision", %{"value" => 0})
    await(fn -> Repo.reload!(c.article).title == "Blocks" end)
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "note") == "<p>By Bob</p>" end)
  end

  test "an editor's own unsaved work there is theirs again when the copy is saved", c do
    older!(c)
    type(c.a, "note", "<p>By Ann, before</p>")
    type_field(c.a, "subtitle", "<p>By Ann, before</p>")
    load_revision(c.a, 0)
    shows_older(c.a)
    save(c.a)
    assert stored(c.article, :notes) == [{"note", nil, "<p>Noted since</p>"}]
    await(fn -> shown_text(c.a, "note") == "<p>By Ann, before</p>" end)
    assert field(c.a, "subtitle") == "<p>By Ann, before</p>"
    assert [draft] = drafts(c.ann)
    assert Map.keys(edits(draft)) == [["blocks", "notes", "note"], ["subtitle"]]

    save(c.a)
    assert stored(c.article, :notes) == [{"note", nil, "<p>By Ann, before</p>"}]
    assert Repo.reload!(c.article).subtitle == "<p>By Ann, before</p>"
  end

  test "and when the copy is let go", c do
    older!(c)
    type(c.a, "note", "<p>By Ann, before</p>")
    type_field(c.a, "subtitle", "<p>By Ann, before</p>")
    load_revision(c.a, 0)
    shows_older(c.a)
    drawer(c.a, "activate_revision", %{"value" => 0})
    await(fn -> Repo.reload!(c.article).title == "Blocks" end)
    await(fn -> has_element?(c.a, "#entry_block_form-note") and shown_text(c.a, "note") == "<p>By Ann, before</p>" end)
    assert field(c.a, "subtitle") == "<p>By Ann, before</p>"
  end

  test "what the copy's editor saves there leaves a colleague's unsaved work on it", c do
    opened_over_bobs_work(c)
    type(c.a, "note", "<p>In the copy</p>")
    describe(c.a, "note", "In the copy")
    type_field(c.a, "subtitle", "<p>In the copy</p>")
    save(c.a)
    assert stored(c.article, :notes) == [{"note", "In the copy", "<p>In the copy</p>"}]
    assert Repo.reload!(c.article).subtitle == "<p>In the copy</p>"

    for view <- [c.a, c.b] do
      await(fn -> {shown_text(view, "note"), description(view, "note")} == {"<p>By Bob</p>", "In the copy"} end)
      await(fn -> field(view, "subtitle") == "<p>By Bob</p>" end)
    end
  end

  test "a block the copy's editor takes out there comes back with a colleague's unsaved work in it", c do
    opened_over_bobs_work(c)
    Phoenix.LiveView.send_update(c.a.pid, BlockField, id: "article_form-blocks-notes", event: "delete_block", uid: "note")
    await(fn -> not has_element?(c.a, "#entry_block_form-note") end)
    save(c.a)
    assert stored(c.article, :notes) == []
    for view <- [c.a, c.b], do: await(fn -> render(view) =~ "By Bob" end)
    assert inspect(state(c.article, :notes)) =~ "By Bob"
  end

  test "restored after a reload, the copy still leaves it, and keeps to itself", c do
    note = older!(c)
    load_revision(c.a, 0)
    type(c.a, "two", "<p>In the copy</p>")
    assert [draft] = drafts(c.ann)
    kill_live(c.a)
    describe(c.b, "three", "By Bob")

    a = open(c.conn, c.article, "/notes")
    form_event(a, "draft_restore", %{"id" => draft.id})
    await(fn -> shown_text(a, "two") == "<p>In the copy</p>" end)
    settle(a)
    shows_older(a)
    await(fn -> description(a, "three") == "" end)

    # Its other block field is the copy's too, though nothing was done there
    type(a, "note", "<p>Mine alone</p>")
    refute inspect(state(c.article, :notes)) =~ "Mine alone"
    type(a, "note", "<p>Noted since</p>")
    save(a)

    assert Enum.map(stored(c.article), &elem(&1, 2)) == ["<p>one</p>", "<p>In the copy</p>", "<p>three</p>"]
    assert stored(c.article, :notes) == [{"note", nil, "<p>Noted since</p>"}]
    assert note() == note
    assert Repo.reload!(c.article).subtitle == "<p>Since</p>"
  end

  test "a translation keeps what the source's revision lacks", c do
    older!(c)
    {:ok, target} = Translations.create_target(Article, c.article.id, :no, c.ann)
    load_revision(c.a, 0)
    save(c.a)
    assert Repo.reload!(c.article).title == "Blocks"

    version = Translations.get_pending_version(Article, target.id)
    {:ok, translation} = Translations.load_entry(Article, target.id)
    assert [%{block: %{refs: [ref]}}] = Translations.pending_content(version, translation).entry_notes
    assert ref.data.data.text == "<p>Noted since</p>"
    assert {:ok, _} = Translations.save_work(Article, target.id, %{texts: %{"title" => "Blokker"}}, c.ann)
    assert [{_uid, nil, "<p>Noted since</p>"}] = stored(target, :notes)
    assert %{title: "Blokker", subtitle: "<p>Since</p>"} = Repo.get!(Article, target.id)
  end

  defp noticed?(view), do: has_element?(view, "#article_form-revisions-drawer .revision-preview-notice")

  test "the drawer speaks of a copy for as long as the form shows it", c do
    older!(c)
    load_revision(c.a, 0)
    type(c.a, "two", "<p>In the copy</p>")
    assert notice(c.a) =~ "keep what the entry has now: subtitle and notes."
    assert [draft] = drafts(c.ann)
    save(c.a)
    refute noticed?(c.a)

    load_revision(c.a, 0)
    assert notice(c.a) =~ "Revision 0 is loaded"
    drawer(c.a, "activate_revision", %{"value" => 0})
    settle(c.a)
    refute noticed?(c.a)
    assert draft.payload["working_copy"]["revision"]
  end

  test "and of one that is restored, until other work is", c do
    older!(c)
    type(c.a, "three", "<p>In the entry</p>")
    load_revision(c.a, 0)
    type(c.a, "two", "<p>In the copy</p>")
    {[copy], [work]} = c.ann |> drafts() |> Enum.split_with(& &1.payload["working_copy"])
    for view <- [c.a, c.b], do: kill_live(view)
    await(fn -> c.article |> EditSession.ref_for() |> EditSession.whereis() == nil end)

    a = open(c.conn, c.article, "/notes")
    form_event(a, "draft_restore", %{"id" => copy.id})
    await(fn -> shown_text(a, "two") == "<p>In the copy</p>" end)
    settle(a)
    assert notice(a) =~ "Revision 0 is loaded"
    assert notice(a) =~ "keep what the entry has now: subtitle and notes."

    form_event(a, "draft_restore", %{"id" => work.id})
    await(fn -> shown_text(a, "three") == "<p>In the entry</p>" end)
    settle(a)
    refute noticed?(a)
  end

  # Ann's other tab goes on in the copy. Bob's work from before it was opened is
  # as safe there
  test "a copy that moves to another tab leaves the same, and is spoken of there", c do
    opened_over_bobs_work(c)
    type(c.a, "two", "<p>In the copy</p>")
    b = take_over(c, c.a, "/notes")
    shows_older(b)
    assert notice(b) =~ "Revision 0 is loaded"
    assert notice(b) =~ "keep what the entry has now: subtitle and notes."

    save(b)
    refute noticed?(b)
    keeps_bobs_work(c, [b, c.b])
  end

  # Gives the other tab
  defp take_over(c, a, form) do
    tab = Phoenix.LiveViewTest.put_connect_params(c.conn, %{"brando_tab" => "tab-b", "brando_tab_seq" => 1})
    b = open(tab, c.article, form)
    b |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    assert_push_event(a, "b:recovery", %{release: true}, 5_000)
    hand_typing(a, "article_form", [])
    await(fn -> shown_text(b, "two") == "<p>In the copy</p>" end)
    settle(b)
    b
  end

  # The release before this one opened such a field empty, and its whole copies
  # say so. Nobody emptied it.
  test "a whole copy from an earlier release leaves it too", c do
    note = older!(c)
    entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    older = %{(revision(c, 0) |> EntryDocument.fill(entry)) | entry_notes: []}
    blueprint = Article.__form__(:notes)

    payload =
      Article
      |> Form.Drafts.saved_payload(blueprint, older, c.ann)
      |> Map.put("working_copy", %{"revision" => 0})

    identity = Drafts.identity(Article, entry.id, c.ann.id, blueprint.name)
    version = Brando.Blueprint.Snapshot.get_current_version(Article)
    {:ok, copy} = Drafts.write(identity, Ecto.UUID.generate(), 1, payload, Drafts.fingerprint(entry), version)

    kill_live(c.a)
    a = open(c.conn, c.article, "/notes")
    form_event(a, "draft_restore", %{"id" => copy.id})
    settle(a)
    shows_older(a)
    save(a)
    assert stored(c.article, :notes) == [{"note", nil, "<p>Noted since</p>"}]
    assert note() == note
  end

  # `quotes` are embeds and `items` rows of their own. Revision 0 is from before
  # both, and each has a row now.
  defp older_lists!(c) do
    entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    StoredVersions.revision!(entry, 0, &Map.drop(&1, [:quotes, :items]))
    item = Repo.insert!(%ArticleItem{article_id: entry.id, label: "Since", uid: "since", sequence: 0})
    quotes = [%ArticleQuote{uid: "since", text: "Since"}]
    entry |> Ecto.Changeset.change(title: "Since") |> Ecto.Changeset.put_embed(:quotes, quotes) |> Repo.update!()
    item
  end

  defp lists(view) do
    article = view |> render() |> form_params("#article_form_form") |> Map.fetch!("article")
    for {list, key} <- [{"items", "label"}, {"quotes", "text"}], do: get_in(article, [list, "0", key])
  end

  defp type_row(view, list, index \\ "0", key, value) do
    path = ["article", list, index, key]
    params = view |> render() |> form_params("#article_form_form") |> put_in(path, value)
    view |> element("#article_form_form") |> render_change(Map.put(params, "_target", path))
  end

  # The copy Ann has typed in, in block `two`, is written. Gives her view.
  defp finish(_c, a, :saved) do
    save(a)
    a
  end

  defp finish(_c, a, :activated) do
    drawer(a, "activate_revision", %{"value" => 0})
    settle(a)
    a
  end

  defp finish(c, a, :restored) do
    [draft] = c.ann |> drafts() |> Enum.filter(& &1.payload["working_copy"])
    kill_live(a)
    a = open(c.conn, c.article)
    form_event(a, "draft_restore", %{"id" => draft.id})
    await(fn -> shown_text(a, "two") == "<p>In the copy</p>" end)
    settle(a)
    finish(c, a, :saved)
  end

  defp finish(c, a, :returned), do: finish(c, come_back(c, a, ""), :saved)
  defp finish(c, a, :taken_over), do: finish(c, take_over(c, a, ""), :saved)

  for way <- [:saved, :activated, :restored, :returned, :taken_over] do
    @tag notes: false
    test "work a colleague had unsaved in such lists stays when the copy is #{way}",
         c do
      older_lists!(c)
      for view <- [c.a, c.b], do: kill_live(view)
      [a, b] = for conn <- [c.conn, c.bob_conn], do: open(conn, c.article)
      type_row(b, "items", "label", "By Bob")
      type_row(b, "quotes", "text", "By Bob")
      await(fn -> lists(a) == ["By Bob", "By Bob"] end)
      load_revision(a, 0)
      assert lists(a) == ["Since", "Since"]
      type(a, "two", "<p>In the copy</p>")

      a = finish(c, a, unquote(way))
      assert %{title: "Blocks", quotes: [%{text: "Since"}]} = article = Repo.reload!(c.article)
      assert [%{label: "Since"}] = Repo.preload(article, :items).items
      for view <- [a, b], do: await(fn -> lists(view) == ["By Bob", "By Bob"] end)
      save(b)
      assert %{quotes: [%{text: "By Bob"}]} = article = Repo.reload!(c.article)
      assert [%{label: "By Bob"}] = Repo.preload(article, :items).items
    end
  end

  defp row(view, index) do
    article = view |> render() |> form_params("#article_form_form") |> Map.fetch!("article")
    if row = get_in(article, ["items", index]), do: {row["label"], row["link"]}
  end

  for way <- [:saved, :activated, :restored, :returned, :taken_over] do
    # Revision 0 has the first item, from before items had a link
    @tag notes: false
    test "so does work in a field its rows lack, but not in a row it lacks, when the copy is #{way}",
         c do
      for view <- [c.a, c.b], do: kill_live(view)

      for {label, n} <- Enum.with_index(["Then", "Later"]),
          do: Repo.insert!(%ArticleItem{article_id: c.article.id, label: label, link: "/#{n}", uid: "#{n}", sequence: n})

      entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
      StoredVersions.revision!(entry, 0, fn entry -> %{entry | items: [Map.delete(hd(entry.items), :link)]} end)
      entry |> Ecto.Changeset.change(title: "Since") |> Repo.update!()

      [a, b] = for conn <- [c.conn, c.bob_conn], do: open(conn, c.article)
      for {index, key} <- [{"0", "label"}, {"0", "link"}, {"1", "link"}], do: type_row(b, "items", index, key, "By Bob")
      await(fn -> {row(a, "0"), row(a, "1")} == {{"By Bob", "By Bob"}, {"Later", "By Bob"}} end)

      load_revision(a, 0)
      assert {row(a, "0"), row(a, "1")} == {{"Then", "/0"}, nil}
      type(a, "two", "<p>In the copy</p>")
      a = finish(c, a, unquote(way))

      assert [%{label: "Then", link: "/0"}] = Repo.preload(Repo.reload!(c.article), :items).items
      for view <- [a, b], do: await(fn -> {row(view, "0"), row(view, "1")} == {{"Then", "By Bob"}, nil} end)
      save(b)
      assert [%{label: "Then", link: "By Bob"}] = Repo.preload(Repo.reload!(c.article), :items).items
    end

    # Revision 0 is from before blocks had a description and variables a value,
    # and from before the module got its second text and variable
    @tag notes: false
    test "and work in what its blocks lack, but not in a text or variable they lack, when the copy is #{way}",
         c do
      facts!(c)
      entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
      StoredVersions.revision!(%{entry | title: "Then"}, 0, &older_blocks/1)

      type(c.b, "one", "<p>By Bob</p>")
      set_fact(c.b, ["description"], "By Bob")
      set_fact(c.b, ["anchor"], "by-bob")
      for index <- ["0", "1"], do: set_fact(c.b, text_at(index), "<p>By Bob</p>")
      for index <- ["0", "1"], do: set_fact(c.b, ["vars", index, "value"], "By Bob")
      await(fn -> facts(c.a) == {"By Bob", "by-bob", ["<p>By Bob</p>", "<p>By Bob</p>"], ["By Bob", "By Bob"]} end)

      load_revision(c.a, 0)
      assert facts(c.a) == {"Stored", "stored", ["<p>Stored</p>"], ["Stored"]}
      type(c.a, "two", "<p>In the copy</p>")
      a = finish(c, c.a, unquote(way))

      # Activating gives the block what its module has now, empty
      second = if unquote(way) == :activated, do: [""], else: []
      assert stored_facts(c.article) == {"Stored", "stored", ["<p>Stored</p>" | second], ["Stored" | second]}
      after_it = {"By Bob", "stored", ["<p>By Bob</p>" | second], ["By Bob" | second]}

      for view <- [a, c.b] do
        await(fn -> has_element?(view, "#entry_block_form-facts") and facts(view) == after_it end)
        assert shown_text(view, "one") == "<p>one</p>"
      end

      save(c.b)
      assert stored_facts(c.article) == after_it
    end
  end

  # A root with two texts and two variables
  defp facts!(c) do
    data = %{type: "text", data: %{text: ""}}
    refs = for name <- ~w(first second), do: ProposalFixtures.ref(name, data)
    vars = for key <- ~w(first second), do: %{type: "string", key: key, label: key, value: ""}
    code = "{% ref refs.first %}{% ref refs.second %}{{ first }}{{ second }}"
    module = ProposalFixtures.module!(c.user, "Facts", code, refs: refs, vars: vars)
    stored = %{"type" => "text", "data" => %{"text" => "<p>Stored</p>"}}

    add_root!(c, %{
      "uid" => "facts",
      "type" => "module",
      "module_id" => module.id,
      "description" => "Stored",
      "anchor" => "stored",
      "refs" => for(name <- ~w(first second), do: %{"uid" => "facts-" <> name, "name" => name, "data" => stored}),
      "vars" =>
        for {key, n} <- Enum.with_index(~w(first second)) do
          %{"type" => "string", "key" => key, "label" => key, "value" => "Stored", "sequence" => n}
        end
    })
  end

  defp older_blocks(entry) do
    at = Enum.find_index(entry.entry_blocks, &(&1.block.uid == "facts"))
    update_in(entry.entry_blocks, &List.update_at(&1, at, fn row -> %{row | block: older_block(row.block)} end))
  end

  # The text's data is from before it had a text, too
  defp older_block(block) do
    [ref] = Enum.filter(block.refs, &(&1.name == "first"))
    [var] = Enum.filter(block.vars, &(&1.key == "first"))
    ref = update_in(ref.data.data, &Map.delete(&1, :text))
    Map.delete(%{block | refs: [ref], vars: [Map.delete(var, :value)]}, :description)
  end

  defp text_at(index), do: ["refs", index, "data", "data", "text"]
  defp set_fact(view, path, value), do: set(view, "facts", ["entry_block", "block" | path], value)

  defp facts(view) do
    block = view |> render() |> form_params("#entry_block_form-facts") |> get_in(["entry_block", "block"])
    texts = for index <- Map.keys(block["refs"]), do: get_in(block, text_at(index))
    {block["description"], block["anchor"], texts, Enum.map(block["vars"], fn {_index, var} -> var["value"] end)}
  end

  defp stored_facts(article) do
    rows = EditSession.saved_rows(Article, article.id).blocks
    %{block: block} = Enum.find(rows, &(&1.block.uid == "facts"))

    texts = for ref <- block.refs, do: ref.data.data.text || ""
    {block.description, block.anchor, texts, for(var <- block.vars, do: var.value || "")}
  end

  @tag notes: false
  test "lists the revision lacks stay as the entry has them", c do
    kill_live(c.a)
    item = older_lists!(c)
    a = open(c.conn, c.article)
    load_revision(a, 0)
    assert title(a) == "Blocks"
    assert lists(a) == ["Since", "Since"]

    save(a)
    assert %{title: "Blocks", quotes: [%{text: "Since"}]} = article = Repo.reload!(c.article)
    assert [%{id: id, label: "Since"}] = Repo.preload(article, :items).items
    assert id == item.id
  end

  test "a revision without blocks in a field still empties it", c do
    older!(c)
    entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    StoredVersions.revision!(%{entry | entry_notes: [], subtitle: nil}, 9)
    assert EntryDocument.held?(revision(c, 9), :entry_notes)
    load_revision(c.a, 9)
    await(fn -> not has_element?(c.a, "#entry_block_form-note") end)
    assert notice(c.a) =~ "Revision 9 is loaded"
    refute notice(c.a) =~ "from before"
    save(c.a)
    assert stored(c.article, :notes) == []
    assert Repo.reload!(c.article).subtitle == nil
  end
end

defmodule BrandoAdmin.WorkingCopyOlderSchemaTest do
  # A revision from before a block field, a list or a field says nothing of it.
  # Opened as a working copy it leaves that as the entry has it, however the
  # copy is edited, stored, saved or restored
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1]
  import Brando.TwoArticleEditors
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Drafts
  alias Brando.EntryDocument
  alias Brando.Revisions
  alias Brando.StoredVersions
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleItem
  alias Brando.SyncTest.ArticleQuote
  alias Brando.Translations
  alias BrandoAdmin.Components.Form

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

  # `quotes` are embeds and `items` rows of their own
  @tag notes: false
  test "lists the revision lacks stay as the entry has them", c do
    entry = Article |> Repo.get!(c.article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    StoredVersions.revision!(entry, 0, &Map.drop(&1, [:quotes, :items]))
    kill_live(c.a)
    item = Repo.insert!(%ArticleItem{article_id: entry.id, label: "Since", uid: "since", sequence: 0})
    quotes = [%ArticleQuote{uid: "since", text: "Since"}]
    entry |> Ecto.Changeset.change(title: "Since") |> Ecto.Changeset.put_embed(:quotes, quotes) |> Repo.update!()

    a = open(c.conn, c.article)
    load_revision(a, 0)
    assert title(a) == "Blocks"
    params = a |> render() |> form_params("#article_form_form")
    assert %{"items" => %{"0" => %{"label" => "Since"}}, "quotes" => %{"0" => %{"text" => "Since"}}} = params["article"]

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

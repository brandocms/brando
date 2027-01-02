defmodule BrandoAdmin.OtherEditorsReceiveTest do
  # What the other editors of an entry receive from a form, through real
  # LiveViews on an article: `notes` draws the subtitle as rich text,
  # `rich_quotes` a quote's text, and the default form draws both as plain
  # text. Synchronous, as EntryFieldSyncTest: both editors' Presence
  # lookups outlive an async test's sandbox.
  use Brando.LiveCase

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]

  alias Brando.SyncTest

  @unsafe ~s{<p><a href="javascript:alert(1)">link</a></p>}

  setup %{current_user: me} do
    {:ok, article} =
      SyncTest.create_article(
        %{
          title: "Andre",
          slug: "andre",
          language: "no",
          status: "published",
          subtitle: "<p>Stored</p>",
          quotes: [%{text: "<p>Første</p>"}, %{text: "<p>Andre</p>"}]
        },
        me
      )

    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    %{article: article, other: other, other_conn: log_in_user(Phoenix.ConnTest.build_conn(), other)}
  end

  # `form`: a named form, or nil for the default form
  defp open(conn, article, form) do
    {view, _html} =
      live_form(conn, Enum.join(["/admin/articles/update", article.id | List.wrap(form)], "/"), "article_form")

    view
  end

  # A browser tab of the editor's: its id goes with every join
  defp open_tab(conn, article, form, tab) do
    params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    conn |> Phoenix.LiveViewTest.put_connect_params(params) |> open(article, form)
  end

  # `to` presses Edit here; `from`'s browser sends what it has typed
  defp take_over(to, from, typed \\ []) do
    to |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    assert_push_event(from, "b:recovery", %{release: true})
    hand_typing(from, "article_form", typed)

    await(fn -> :sys.get_state(to.pid).socket.assigns.tab_access.mode == :editing end)
    settle(to)
  end

  defp form_of(view), do: with_target(view, cid_of(view, "#article_form-el"))

  defp params(view), do: view |> render() |> form_params("#article_form_form")

  # A keystroke as the browser sends it: the whole form, one field changed
  defp type(view, field, value, stamp \\ nil) do
    path = ["article" | List.wrap(field)]
    params = view |> params() |> put_in(path, value) |> Map.put("_target", path)
    params = if stamp, do: Map.put(params, "__entry_operation", stamp), else: params
    view |> element("#article_form_form") |> render_change(params)
  end

  # Leaving a field ships what the editor changed
  defp leave(view, name) do
    view |> form_of() |> render_hook("focus", %{"field" => name})
    view |> form_of() |> render_hook("blur", %{"field" => name})
  end

  # "Save and continue editing": two submits, the first collects the
  # blocks, the second writes
  defp save(view) do
    view |> form_of() |> render_hook("save_redirect_target", %{})
    view |> element("#article_form_form") |> render_submit(%{})
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#article_form_form") |> render_submit(%{})
  end

  defp faces(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute(".page-presences [data-presence-user-id]", "data-presence-user-id")
    |> Enum.map(&String.to_integer/1)
    |> Enum.sort()
  end

  defp form_source(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns.form.source
      _ -> nil
    end)
  end

  defp safe_draft(c, name) do
    assert [draft] = drafts(c.current_user)
    assert draft.form_name == to_string(name)
    assert edits(draft)[["title"]] == %{"title" => "Safe edit"}
    refute draft |> edits() |> inspect() =~ "javascript:"
  end

  # The error messages the form shows under a field
  defp shown_errors(view, id), do: view |> render() |> Floki.parse_document!() |> Floki.find("##{id}-error .field-error")

  defp subtitle(view), do: Ecto.Changeset.get_field(form_source(view), :subtitle)

  defp quotes(view) do
    view
    |> params()
    |> get_in(["article", "quotes"])
    |> Enum.sort_by(fn {index, _row} -> String.to_integer(index) end)
    |> Enum.map(fn {_index, row} -> row["text"] end)
  end

  # The page is told what is stored, and what it has to keep
  defp flush_kept(view) do
    view
    |> form_of()
    |> render_hook("validate", Map.merge(params(view), %{"_target" => ["article", "language"], "__entry_push" => "7"}))

    assert_push_event(view, "b:recovery", %{stored: 7, keep: [%{name: "article[subtitle]", rows: []}]}, 5_000)
  end

  # Whatever one editor shipped has reached the other's form: B handles a
  # shipment once A has, and a render of each settles its mailbox
  defp settle_both(a, b), do: Enum.each([a, b, a, b], &settle/1)

  # Who opens the form of a new entry while another saves one there is not in that entry
  test "a first save takes along nobody from the form of a new entry", %{conn: conn, current_user: me} = c do
    topic = "url:/admin/articles/create"
    Phoenix.PubSub.subscribe(Brando.pubsub(), topic)
    {a, _html} = live_form(conn, "/admin/articles/create", "article_form")
    other = c.other.id
    live_form(c.other_conn, "/admin/articles/create", "article_form")
    assert_receive {BrandoAdmin.Presence, {:uri_presence, %{user_joined: %{user: %{id: ^other}}}}} = came
    await(fn -> faces(a) == Enum.sort([me.id, other]) end)

    type(a, "title", "New")
    type(a, "slug", "new")
    # This form has no status input
    status = Ecto.Changeset.put_change(form_source(a), :status, :draft)

    Phoenix.LiveView.send_update(a.pid, BrandoAdmin.Components.Form,
      id: "article_form",
      action: :update_changeset,
      changeset: status
    )

    save(a)
    await(fn -> faces(a) == [me.id] end)

    # It came while the page was saving
    send(a.pid, came)
    assert faces(a) == [me.id]
  end

  describe "a rich-text value the form's check refuses" do
    test "stays out of the other editor's form until it is corrected", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, nil)

      type(a, "subtitle", @unsafe)
      assert Brando.RichText.refused?(form_source(a), :subtitle)
      leave(a, "article[subtitle]")
      settle_both(a, b)
      assert subtitle(b) == "<p>Stored</p>"

      type(a, "subtitle", "<p>Fixed</p>")
      leave(a, "article[subtitle]")
      await(fn -> subtitle(b) == "<p>Fixed</p>" end)
    end

    test "in a row stays out of the other editor's rows until it is corrected", %{conn: conn, article: article} = c do
      a = open(conn, article, "rich_quotes")
      b = open(c.other_conn, article, "rich_quotes")

      type(a, ["quotes", "1", "text"], @unsafe)
      leave(a, "article[quotes][1][text]")
      settle_both(a, b)
      assert quotes(b) == ["<p>Første</p>", "<p>Andre</p>"]

      type(a, ["quotes", "1", "text"], "<p>Fixed</p>")
      leave(a, "article[quotes][1][text]")
      await(fn -> quotes(b) == ["<p>Første</p>", "<p>Fixed</p>"] end)
    end

    # The value stays out, but the field is marked as edited, so the other
    # editor doesn't take it for untouched and type over the edit
    test "is marked as edited in the other editor's form", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "notes")

      type(a, "subtitle", @unsafe)
      assert_push_event(b, "b:set_dirty_fields", %{fields: ["article[subtitle]"]}, 5_000)
      leave(a, "article[subtitle]")
      settle_both(a, b)
      refute_push_event(b, "b:set_dirty_fields", %{fields: []})
      assert subtitle(b) == "<p>Stored</p>"
    end

    test "in a row marks its relation as edited in the other editor's form", %{conn: conn, article: article} = c do
      a = open(conn, article, "rich_quotes")
      b = open(c.other_conn, article, "rich_quotes")

      type(a, ["quotes", "1", "text"], @unsafe)
      assert_push_event(b, "b:set_dirty_fields", %{fields: ["article[quotes]"]}, 5_000)
      leave(a, "article[quotes][1][text]")
      settle_both(a, b)
      refute_push_event(b, "b:set_dirty_fields", %{fields: []})
      assert quotes(b) == ["<p>Første</p>", "<p>Andre</p>"]
    end

    # Not shipped, it is still this editor's edit. The other editor's form
    # has no subtitle, which its save leaves as stored.
    test "stays in the editor's form when the other editor saves", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "rich_quotes")

      type(a, "subtitle", @unsafe)
      leave(a, "article[subtitle]")
      settle_both(a, b)

      type(b, "title", "Lagret")
      save(b)
      await(fn -> Brando.Repo.get!(SyncTest.Article, article.id).title == "Lagret" end)
      await(fn -> Ecto.Changeset.get_field(form_source(a), :title) == "Lagret" end)
      assert subtitle(a) == @unsafe
      assert subtitle(b) == "<p>Stored</p>"
      assert Brando.Repo.get!(SyncTest.Article, article.id).subtitle == "<p>Stored</p>"
    end

    # A value the check refuses is in no session, and no draft: the page holds
    # it, and gives it back. The other editor's save keeps it theirs. The other
    # editor is on `notes` too, whose save sends the subtitle as the form holds
    # it.
    test "stays out of the other editor's form after a reconnect", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "notes")

      type(a, "subtitle", @unsafe)
      flush_kept(a)
      page = render(a)
      kill_live(a)

      a = open(conn, article, "notes")
      settle_both(a, b)
      page_returns(a, page, "article_form", [typed_input("article[subtitle]", @unsafe)])
      assert Brando.RichText.refused?(form_source(a), :subtitle)
      settle_both(a, b)
      assert subtitle(b) == "<p>Stored</p>"

      type(b, "title", "Lagret")
      save(b)
      await(fn -> Brando.Repo.get!(SyncTest.Article, article.id).title == "Lagret" end)
      await(fn -> Ecto.Changeset.get_field(form_source(a), :title) == "Lagret" end)
      assert subtitle(a) == @unsafe
      assert Brando.RichText.refused?(form_source(a), :subtitle)
      assert Brando.Repo.get!(SyncTest.Article, article.id).subtitle == "<p>Stored</p>"

      type(a, "subtitle", "<p>Fixed</p>")
      leave(a, "article[subtitle]")
      await(fn -> subtitle(b) == "<p>Fixed</p>" end)
    end

    # The other editor's older value doesn't replace it
    test "typed offline stays when the join reply comes after the recovery", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "notes")

      type(b, "subtitle", "<p>From B</p>")
      leave(b, "article[subtitle]")
      await(fn -> subtitle(a) == "<p>From B</p>" end)

      page = render(a)
      kill_live(a)

      # B's join reply waits until A's recovered form is in
      :sys.suspend(b.pid)
      a = open(conn, article, "notes")
      page_returns(a, page, "article_form", [typed_input("article[subtitle]", @unsafe, was: "<p>From B</p>")])
      :sys.resume(b.pid)
      settle_both(a, b)

      assert subtitle(a) == @unsafe
      assert subtitle(b) == "<p>From B</p>"
    end

    # What was refused went nowhere, so what is there is what the editor began with
    test "is typed on offline when the page never heard that it was refused", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "notes")
      type(b, "subtitle", "<p>From B</p>")
      leave(b, "article[subtitle]")
      await(fn -> subtitle(a) == "<p>From B</p>" end)

      page = Ecto.UUID.generate()
      type(a, "subtitle", @unsafe, page <> ":1")
      html = render(a)
      kill_live(a)
      a = open(conn, article, "notes")
      opts = [was: "<p>From B</p>", pushed: [{page <> ":1", @unsafe}], stamp: page <> ":2"]
      page_returns(a, html, "article_form", [typed_input("article[subtitle]", "<p>From A</p>", opts)])
      settle_both(a, b)
      for view <- [a, b], do: assert(subtitle(view) == "<p>From A</p>")
    end

    # A late notice about the version the form already saw before it
    # recovered must not erase the editor's error.
    test "typed offline stays when a reply older than the recovery comes after it",
         %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "notes")

      type(b, "subtitle", "<p>From B</p>")
      leave(b, "article[subtitle]")
      await(fn -> subtitle(a) == "<p>From B</p>" end)

      page = render(a)
      kill_live(a)
      a = open(conn, article, "notes")
      settle_both(a, b)
      assert subtitle(a) == "<p>From B</p>"
      page_returns(a, page, "article_form", [typed_input("article[subtitle]", @unsafe, was: "<p>From B</p>")])

      pid = Brando.EditSession.whereis(Brando.EditSession.ref_for(article))
      send(a.pid, {:edit_text, pid, {:fields, [:subtitle]}})
      settle(a)

      assert subtitle(a) == @unsafe
      assert Brando.RichText.refused?(form_source(a), :subtitle)
    end

    # A refused value is this form's alone: an editor who joins gets the one
    # the others hold
    test "typed offline stays from an editor who joins", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "notes")

      type(a, "subtitle", "<p>From A</p>")
      leave(a, "article[subtitle]")
      await(fn -> subtitle(b) == "<p>From A</p>" end)

      page = render(a)
      kill_live(a)

      :sys.suspend(b.pid)
      a = open(conn, article, "notes")
      page_returns(a, page, "article_form", [typed_input("article[subtitle]", @unsafe)])
      :sys.resume(b.pid)
      settle_both(a, b)
      assert subtitle(a) == @unsafe

      # A's join reply reaches the third editor before B's
      third = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      :sys.suspend(b.pid)
      d = open(log_in_user(Phoenix.ConnTest.build_conn(), third), article, "notes")
      settle_both(a, d)
      :sys.resume(b.pid)
      settle_both(b, d)

      assert subtitle(d) == "<p>From A</p>"
    end
  end

  # Another of the editor's tabs goes on with their work. The rejected markup
  # and its inline error belong only to the input where it was typed.
  describe "a refused value when another of the editor's tabs takes over" do
    test "stays out of the draft, which keeps other edits", %{conn: conn, article: article} = c do
      a = open_tab(conn, article, "notes", "tab-a")
      b = open_tab(conn, article, "notes", "tab-b")
      other = open(c.other_conn, article, "notes")

      type(a, "title", "Safe edit")
      type(a, "subtitle", @unsafe)
      assert [_ | _] = shown_errors(a, "article_subtitle")
      take_over(b, a)

      safe_draft(c, :notes)
      assert subtitle(b) == "<p>Stored</p>"
      assert shown_errors(b, "article_subtitle") == []
      assert Ecto.Changeset.get_field(form_source(b), :title) == "Safe edit"

      type(b, "subtitle", @unsafe)
      assert [_ | _] = shown_errors(b, "article_subtitle")
      leave(b, "article[subtitle]")
      settle_both(b, other)
      assert subtitle(other) == "<p>Stored</p>"
    end

    test "stays out of a working copy, which keeps other edits", %{conn: conn, article: article} = c do
      entry =
        SyncTest.Article
        |> Brando.Repo.get!(article.id)
        |> Brando.Repo.preload(Brando.Blueprint.preloads_for(SyncTest.Article))

      {:ok, revision} = Brando.Revisions.create_revision(entry, c.current_user)
      a = open_tab(conn, article, "notes", "tab-a")
      a = open_revision(a, revision.revision)
      [_, copy] = String.split(opened_at(a), "?")
      b = open_tab(conn, article, "notes?#{copy}", "tab-b")
      type(a, "title", "Safe edit")
      type(a, "subtitle", @unsafe)
      assert [_ | _] = shown_errors(a, "article_subtitle")
      take_over(b, a)

      safe_draft(c, :notes)
      assert subtitle(b) == "<p>Stored</p>"
      assert shown_errors(b, "article_subtitle") == []
      assert Ecto.Changeset.get_field(form_source(b), :title) == "Safe edit"
    end

    test "in a row stays out of the draft, checked by the form in use", %{conn: conn, article: article} = c do
      a = open_tab(conn, article, "rich_quotes", "tab-a")
      b = open_tab(conn, article, "rich_quotes", "tab-b")
      other = open(c.other_conn, article, "rich_quotes")

      type(a, "title", "Safe edit")
      type(a, ["quotes", "1", "text"], @unsafe)
      assert [_ | _] = shown_errors(a, "article_quotes_1_text")
      take_over(b, a)

      safe_draft(c, :rich_quotes)
      assert quotes(b) == ["<p>Første</p>", "<p>Andre</p>"]
      assert shown_errors(b, "article_quotes_1_text") == []
      assert Ecto.Changeset.get_field(form_source(b), :title) == "Safe edit"

      type(b, ["quotes", "1", "text"], @unsafe)
      assert [_ | _] = shown_errors(b, "article_quotes_1_text")
      leave(b, "article[quotes][1][text]")
      settle_both(b, other)
      assert quotes(other) == ["<p>Første</p>", "<p>Andre</p>"]
    end
  end

  describe "a rich-text value the form's check rewrites" do
    test "reaches the other editor as stored", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, nil)

      type(a, "subtitle", "<p>A subtitle</p><!-- note -->")
      leave(a, "article[subtitle]")
      await(fn -> subtitle(b) == "<p>A subtitle</p>" end)
    end
  end

  # The editor follows its hidden input (the TipTap hook's `followInput`),
  # which the server renders with the other editor's value; no
  # `b:tiptap:update` is sent for a field only a named form draws as rich
  # text.
  describe "a rich-text editor only a named form draws" do
    test "has its input rendered with the other editor's change", %{conn: conn, article: article} = c do
      a = open(conn, article, "notes")
      b = open(c.other_conn, article, "notes")

      type(b, "subtitle", "<p>Ny</p>")
      leave(b, "article[subtitle]")
      await(fn -> subtitle(a) == "<p>Ny</p>" end)

      assert a
             |> render()
             |> Floki.parse_document!()
             |> Floki.attribute("#article_subtitle-rich-text input.tiptap-text", "value") ==
               ["<p>Ny</p>"]
    end
  end
end

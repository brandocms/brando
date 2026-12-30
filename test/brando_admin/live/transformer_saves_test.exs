defmodule BrandoAdmin.TransformerSavesTest do
  # Saves that stay on the form, through the real form, of an entry with a
  # transformer subform: with blocks (an article's `transformer_rich_items`
  # form) and without (an album). Each save is the browser's: a first
  # `save_form` collects the rows (and blocks), the server answers with
  # `b:submit` and its token, and a second `save_form` with that token
  # writes. The rows are edited as the Transformer's hooks edit them.
  use Brando.LiveCase, async: true

  @moduletag :capture_log

  import Brando.TransformerForms,
    only: [
      add_row: 2,
      await: 1,
      browser_form: 2,
      form_assigns: 2,
      form_target: 1,
      saved_title: 1,
      set_field: 4,
      transformer: 1,
      transformer_target: 1
    ]

  import Ecto.Query, only: [from: 2]

  alias Brando.SyncTest
  alias Brando.SyncTest.ArticleItem

  @unsafe ~s{<p onclick="alert(1)">Row</p>}

  setup %{current_user: me} do
    {:ok, article} =
      SyncTest.create_article(
        %{title: "Rows", slug: "rows", language: "en", status: "published", items: [%{label: "A", sequence: 0}]},
        me
      )

    [stored] = Repo.preload(article, :items).items
    %{article: article, stored: stored}
  end

  @forms %{
    "with blocks" => {"/admin/articles/update/:id/transformer_rich_items", "article_form", "article"},
    "without blocks" => {"/admin/albums/update/:id", "album_form", "album"}
  }

  defp open(conn, article, kind) do
    {path, id, singular} = Map.fetch!(@forms, kind)
    tab = %{"brando_tab" => "rows", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}

    {view, _} =
      conn |> put_connect_params(tab) |> live_form(String.replace(path, ":id", to_string(article.id)), id)

    await(fn -> form_assigns(view, id).tab_editing? end)
    %{view: view, id: id, singular: singular}
  end

  defp dom_id_of(form, label) do
    Enum.find_value(transformer(form).items, fn item ->
      if item.entry.label == label, do: item.dom_id
    end)
  end

  # "Save and continue editing" as the browser makes it: the first push
  # collects, the second answers `b:submit` with its token
  defp save(form, changes \\ []) do
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, changes), "stay" => true})
    assert_push_event(form.view, "b:submit", %{token: token}, 5_000)
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, changes), "token" => token})
    settle(form.view)
    token
  end

  defp rows(article) do
    Repo.all(
      from i in ArticleItem, where: i.article_id == ^article.id, order_by: i.sequence, select: {i.id, i.label, i.link}
    )
  end

  test "a review opened while a save waits for its token has the rows, and so has the save",
       %{conn: conn, article: article} do
    form = open(conn, article, "with blocks")
    add_row(form, "Saving")
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, []), "stay" => true})
    assert_push_event(form.view, "b:submit", %{token: token}, 5_000)
    add_row(form, "Later")
    form |> form_target() |> render_hook("review_entry", %{})
    Brando.Test.await_selector(form.view, "#article_form-impact")
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, []), "token" => token})
    settle(form.view)
    assert [{_, "A", _}, {_, "Saving", _}, {_, "Later", _}] = rows(article)
  end

  test "a revision taken while a save waits for its token has the rows, and so has the save",
       %{conn: conn, article: article} do
    form = open(conn, article, "with blocks")
    add_row(form, "Saving")
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, []), "stay" => true})
    assert_push_event(form.view, "b:submit", %{token: token}, 5_000)
    add_row(form, "Later")
    form |> form_target() |> render_hook("store_revision", %{})

    await(fn ->
      match?({:ok, {%{active: false}, _}}, Brando.Revisions.get_last_revision(SyncTest.Article, article.id))
    end)

    assert {:ok, {_, {_, revision}}} = Brando.Revisions.get_last_revision(SyncTest.Article, article.id)
    assert Enum.map(revision.items, & &1.label) == ["A", "Saving", "Later"]
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, []), "token" => token})
    settle(form.view)
    assert [{_, "A", _}, {_, "Saving", _}, {_, "Later", _}] = rows(article)
  end

  for kind <- ["with blocks", "without blocks"] do
    describe "a row added in the transformer, #{kind}" do
      test "is inserted once, then updated, left alone and deleted", %{conn: conn, article: article, stored: stored} do
        form = open(conn, article, unquote(kind))

        add_row(form, "New")
        save(form)
        assert [{a, "A", nil}, {new, "New", nil}] = rows(article)
        assert a == stored.id

        # No change to the row: the same row, untouched
        save(form, [{[form.singular, "title"], "Rows, again"}])
        await(fn -> saved_title(article) == "Rows, again" end)
        assert rows(article) == [{a, "A", nil}, {new, "New", nil}]

        # An edit updates the row
        set_field(form, dom_id_of(form, "New"), "label", "New, edited")
        save(form)
        assert rows(article) == [{a, "A", nil}, {new, "New, edited", nil}]

        # A row added after the first save is inserted once
        add_row(form, "Later")
        save(form)
        assert [{^a, "A", nil}, {^new, "New, edited", nil}, {later, "Later", nil}] = rows(article)
        save(form)
        assert rows(article) == [{a, "A", nil}, {new, "New, edited", nil}, {later, "Later", nil}]

        # Removing it deletes it once
        form |> transformer_target() |> render_hook("remove_entry", %{"dom_id" => dom_id_of(form, "New, edited")})
        save(form)
        assert rows(article) == [{a, "A", nil}, {later, "Later", nil}]
        save(form)
        assert rows(article) == [{a, "A", nil}, {later, "Later", nil}]
      end

      test "is kept by later saves after a refused save is corrected", %{conn: conn, article: article} do
        form = open(conn, article, unquote(kind))

        dom_id = add_row(form, "New")
        set_field(form, dom_id, "link", @unsafe)
        save(form)
        assert [{_a, "A", nil}] = rows(article)

        set_field(form, dom_id, "link", "<p>Row</p>")
        save(form)
        assert [{a, "A", nil}, {new, "New", "<p>Row</p>"}] = rows(article)

        save(form)
        assert rows(article) == [{a, "A", nil}, {new, "New", "<p>Row</p>"}]
      end
    end
  end

  describe "a row added with the entry, with blocks" do
    # The create stays on the form (`push_patch` to the entry's update
    # route); the form without blocks navigates to it instead.
    test "is kept by the next save", %{conn: conn} do
      tab = %{"brando_tab" => "reel", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
      {view, _} = conn |> put_connect_params(tab) |> live_form("/admin/reels/create", "reel_form")
      form = %{view: view, id: "reel_form", singular: "reel"}
      await(fn -> form_assigns(view, "reel_form").tab_editing? end)

      add_row(form, "New")
      save(form, [{["reel", "title"], "Reel"}])
      reel = Repo.one!(from a in "synctest_articles", where: a.title == "Reel", select: %{id: a.id})
      assert_patch(view, "/admin/reels/update/#{reel.id}")
      assert [{new, "New", nil}] = rows(reel)

      save(form)
      assert rows(reel) == [{new, "New", nil}]
    end

    # The connection was lost before the page heard of its first save
    test "is offered what was typed in its card since, in the entry", %{conn: conn} do
      open = fn path ->
        tab = %{"brando_tab" => "reel", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
        {view, _} = conn |> put_connect_params(tab) |> live_form(path, "reel_form")
        await(fn -> form_assigns(view, "reel_form").tab_editing? end)
        %{view: view, id: "reel_form", singular: "reel"}
      end

      form = open.("/admin/reels/create")
      dom_id = add_row(form, "New")
      form |> transformer_target() |> render_hook("toggle_entry", %{"dom_id" => dom_id})
      page = render(form.view)
      [key] = page |> Floki.parse_document!() |> Floki.attribute("[data-list=items][data-card]", "data-card")
      save(form, [{["reel", "title"], "Reel"}])
      "/admin/reels/update/" <> id = path = assert_patch(form.view)
      kill_live(form.view)

      typed = [
        typed_input("reel[title]", "Reel, offline"),
        typed_input("reel[items][0][label]", "New, offline", rows: [key]),
        typed_input("reel[items][0][link]", "<p>Offline, linked</p>", rows: [key])
      ]

      form = open.("/admin/reels/create")
      form |> form_target() |> render_hook("recover_form", recovery_params(page, "#reel_form_form"))
      assert_push_event(form.view, "b:recovery", %{release: true})
      hand_typing(form.view, "reel_form", typed)
      assert_redirect(form.view, path)

      %{view: view} = form = open.(path)
      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      offered = view |> element("[data-testid=draft-panel]") |> render()
      for text <- ["Reel, offline", "New, offline", "Offline, linked"], do: assert(offered =~ text)
      view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      save(form)
      assert saved_title(%{id: String.to_integer(id)}) == "Reel, offline"
    end
  end

  describe "a row's listing card" do
    test "shows the row as saved after the save", %{conn: conn, article: article, stored: stored} do
      tab = %{"brando_tab" => "reel", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
      {view, _} = conn |> put_connect_params(tab) |> live_form("/admin/reels/update/#{article.id}", "reel_form")
      form = %{view: view, id: "reel_form", singular: "reel"}
      await(fn -> form_assigns(view, "reel_form").tab_editing? end)

      dom_id = add_row(form, "New")
      refute has_element?(view, "##{dom_id} .saved-row")

      # The editor has the other row open, and edited, during the save
      open = "transformer-item-#{stored.id}"
      form |> transformer_target() |> render_hook("toggle_entry", %{"dom_id" => open})
      set_field(form, open, "label", "A, edited")

      save(form)
      assert [{_, "A, edited", nil}, {new, "New", nil}] = rows(article)
      assert has_element?(view, ~s{##{dom_id} .saved-row[data-row-id="#{new}"]})
      assert has_element?(view, ~s{##{open} .subform-fields input[value="A, edited"]})
    end
  end

  describe "a revision refused for a row, without blocks" do
    # The refused changeset is the form's (`store_revision/2`), until the next
    # edit of the row.
    test "is stored once the row is corrected, as the preview shows it",
         %{conn: conn, article: article, stored: stored} do
      form = open(conn, article, "without blocks")
      revisions = fn -> Repo.aggregate(from(r in Brando.Revisions.Revision, where: r.entry_id == ^article.id), :count) end
      before = revisions.()
      dom_id = "transformer-item-#{stored.id}"

      set_field(form, dom_id, "link", @unsafe)
      form |> form_target() |> render_hook("store_revision", %{})
      assert_push_event(form.view, "b:scroll_to_first_error", %{}, 5_000)
      assert revisions.() == before
      assert [%{errors: [link: _]}] = form_assigns(form.view, form.id).form.source.changes.items

      set_field(form, dom_id, "link", "<p>Corrected</p>")
      form |> form_target() |> render_hook("store_revision", %{})
      await(fn -> revisions.() == before + 1 end)
      assert form_assigns(form.view, form.id).form.source.valid?

      form |> form_target() |> render_hook("open_live_preview", %{})
      assert_push_event(form.view, "b:live_preview", %{cache_key: key}, 5_000)
      assert {:ok, html} = Brando.LivePreview.get_cache(key)
      assert html =~ "&lt;p&gt;Corrected&lt;/p&gt;"
      refute html =~ "onclick"
    end
  end

  describe "the save without blocks" do
    # The browser sends each `b:submit`'s token once; the same token again
    # is a save that wrote already, and the save with blocks ignores it
    test "does not write again for a token already used", %{conn: conn, article: article} do
      form = open(conn, article, "without blocks")
      token = save(form, [{["album", "title"], "Saved once"}])
      await(fn -> saved_title(article) == "Saved once" end)

      # The editor types on, unsaved, and the form is to stay open on a write
      params = form.view |> render() |> form_params("#album_form_form") |> put_in(["album", "title"], "Typed")
      form.view |> element("#album_form_form") |> render_change(Map.put(params, "_target", ["album", "title"]))
      form |> form_target() |> render_hook("save_redirect_target", %{})

      form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, []), "token" => token})

      # Were the form to ask for the rows again, the browser would answer
      receive do
        {_ref, {:push_event, "b:submit", %{token: again}}} ->
          form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, []), "token" => again})
      after
        500 -> :ok
      end

      settle(form.view)
      assert saved_title(article) == "Saved once"
    end
  end

  describe "a plain save, twice, with no transformer" do
    test "of an entry with blocks writes each time", %{conn: conn, article: article, stored: stored} do
      tab = %{"brando_tab" => "plain", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
      {view, _} = conn |> put_connect_params(tab) |> live_form("/admin/articles/update/#{article.id}", "article_form")
      form = %{view: view, id: "article_form", singular: "article"}
      await(fn -> form_assigns(view, "article_form").tab_editing? end)

      for title <- ["First", "Second"] do
        save(form, [{["article", "title"], title}])
        await(fn -> saved_title(article) == title end)
        assert rows(article) == [{stored.id, "A", nil}]
      end
    end

    test "of an entry without blocks writes each time", %{conn: conn, article: article, stored: stored} do
      tab = %{"brando_tab" => "plain", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
      {view, _} = conn |> put_connect_params(tab) |> live_form("/admin/shelves/update/#{article.id}", "shelf_form")
      form = %{view: view, id: "shelf_form", singular: "shelf"}
      await(fn -> form_assigns(view, "shelf_form").tab_editing? end)

      for title <- ["First", "Second"] do
        # One push writes: there is nothing to collect
        form
        |> form_target()
        |> render_hook("save_form", %{"form" => browser_form(form, [{["shelf", "title"], title}]), "stay" => true})

        await(fn -> saved_title(article) == title end)
        assert rows(article) == [{stored.id, "A", nil}]
      end
    end
  end
end

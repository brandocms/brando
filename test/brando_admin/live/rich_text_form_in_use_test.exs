defmodule BrandoAdmin.RichTextFormInUseTest do
  # The admin form checks the rich text of the form it saves from: the
  # article's `notes` form draws its subtitle as rich text, its
  # `rich_quotes` form a quote's text, and the default form draws both as
  # plain text. Through the real form: validate, save and a stored
  # revision. The article has block fields, so every form of it saves
  # through the save with blocks; the save without blocks casts its params
  # the same way (`cast_entry_params/4`).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Revisions.Revision
  alias Brando.SyncTest
  alias Brando.SyncTest.Article

  @unsafe [
    ~s{<p><a href="javascript:alert(1)">link</a></p>},
    ~s{<p onclick="alert(1)">text</p>},
    "<p>text</p><script>alert(1)</script>"
  ]
  @commented "<p>A subtitle</p><!-- note -->"
  @sanitized "<p>A subtitle</p>"

  setup %{current_user: me} do
    {:ok, article} =
      SyncTest.create_article(
        %{
          title: "Rik tekst",
          slug: "rik-tekst",
          language: "no",
          status: "published",
          subtitle: "Stored",
          quotes: [%{text: "<p>Stored</p>"}]
        },
        me
      )

    %{article: article}
  end

  defp open(conn, article, form) do
    path = if form, do: "/admin/articles/update/#{article.id}/#{form}", else: "/admin/articles/update/#{article.id}"
    {view, _html} = live_form(conn, path, "article_form")
    view
  end

  defp form_of(view), do: with_target(view, cid_of(view, "#article_form-el"))

  # A keystroke as the browser sends it: the whole form, one field changed
  defp type(view, field, value) do
    path = ["article" | List.wrap(field)]

    params =
      view
      |> render()
      |> form_params("#article_form_form")
      |> put_in(path, value)
      |> Map.put("_target", path)

    view |> element("#article_form_form") |> render_change(params)
  end

  # "Save and continue editing": two submits, the first collects the
  # blocks, the second writes.
  # `params`: what the browser sends, the form as it shows it by default
  defp save(view, params \\ %{}) do
    view |> form_of() |> render_hook("save_redirect_target", %{})
    view |> element("#article_form_form") |> render_submit(params)
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#article_form_form") |> render_submit(params)
    render(view)
  end

  defp other_editor(article, form) do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    open(log_in_user(Phoenix.ConnTest.build_conn(), other), article, form)
  end

  # The rich editor checks the value as it arrives. The plain editor
  # keeps the literal text it typed.
  defp other_types_subtitle(other_view, view, html) do
    type(other_view, "subtitle", html)
    other_view |> form_of() |> render_hook("focus", %{"field" => "article[subtitle]"})
    other_view |> form_of() |> render_hook("blur", %{"field" => "article[subtitle]"})
    {:ok, clean} = Brando.RichText.sanitize_html(html)
    await(fn -> Ecto.Changeset.get_field(form_source(view), :subtitle) == clean end)
  end

  # A server control can change a field without a browser cast. It still
  # needs the check used for a named form's save and stored revision.
  defp put_subtitle(view, html) do
    changeset = Ecto.Changeset.put_change(form_source(view), :subtitle, html)

    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form,
      id: "article_form",
      action: :update_changeset,
      changeset: changeset
    )

    await(fn -> Ecto.Changeset.get_field(form_source(view), :subtitle) == html end)
  end

  # The revision is stored once the blocks arrive; a refused one shows the
  # form's errors
  defp store_revision(view) do
    view |> form_of() |> render_hook("store_revision", %{})
    assert_push_event(view, "b:scroll_to_first_error", %{}, 5_000)
  end

  defp form_source(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns.form.source
      _ -> nil
    end)
  end

  defp saved(article), do: Brando.Repo.get!(Article, article.id)

  describe "a top-level rich-text input only a named form declares" do
    @tag :capture_log
    test "is refused with unsafe markup on validate and on save", %{conn: conn, article: article} do
      view = open(conn, article, "notes")

      for html <- @unsafe do
        type(view, "subtitle", html)
        assert Keyword.has_key?(form_source(view).errors, :subtitle), html

        save(view)
        assert Keyword.has_key?(form_source(view).errors, :subtitle), html
        assert saved(article).subtitle == "Stored"
      end
    end

    test "is stored sanitized", %{conn: conn, article: article} do
      view = open(conn, article, "notes")
      type(view, "subtitle", @commented)
      save(view)
      await(fn -> saved(article).subtitle == @sanitized end)
    end

    test "is stored as typed from the default form, where it is plain text", %{conn: conn, article: article} do
      view = open(conn, article, nil)
      type(view, "subtitle", @commented)
      save(view)
      await(fn -> saved(article).subtitle == @commented end)
    end

    test "a literal refused as HTML stays out of the edit's initial value and a later baseline", %{
      conn: conn,
      article: article
    } do
      literal = hd(@unsafe)
      stored = article |> Ecto.Changeset.change(subtitle: literal) |> Repo.update!()
      view = open(conn, stored, nil)
      type(view, "subtitle", "A correction")
      pid = Brando.EditSession.whereis(Brando.EditSession.ref_for(article))
      assert %{subtitle: correction} = Brando.EditSession.text(pid, :operations)
      assert correction.value == "A correction"
      refute correction.initial == literal
      Brando.EditSession.sync_saved(stored)
      assert %{subtitle: pending} = Brando.EditSession.text(pid, :operations)
      assert pending.pending?
      refute pending.initial == literal
      save(view)
      await(fn -> saved(article).subtitle == "A correction" end)
    end

    # A value the rich form would refuse must stay out of the document
    # even if it was typed in a plain alternate form. A server action in
    # the rich form still has to be checked over stale browser params.
    for html <- [~s{<p><a href="javascript:alert(1)">link</a></p>}, ~s{<p onclick="alert(1)">text</p>}] do
      @tag :capture_log
      test "is private in a plain form and refused after a server action: #{html}", %{conn: conn, article: article} do
        view = open(conn, article, "notes")
        other_view = other_editor(article, nil)
        stale = view |> render() |> form_params("#article_form_form")
        assert stale["article"]["subtitle"] == "Stored"

        type(other_view, "subtitle", unquote(html))
        settle(view)
        assert Ecto.Changeset.get_field(form_source(view), :subtitle) == "Stored"
        pid = Brando.EditSession.whereis(Brando.EditSession.ref_for(article))
        refute Map.has_key?(Brando.EditSession.text(pid, :values), :subtitle)

        put_subtitle(view, unquote(html))
        save(view, stale)

        assert Keyword.has_key?(form_source(view).errors, :subtitle)
        assert saved(article).subtitle == "Stored"
      end
    end

    @tag :capture_log
    test "is refused in a stored revision", %{conn: conn, article: article} do
      view = open(conn, article, "notes")
      revisions = fn -> Brando.Repo.aggregate(from(r in Revision, where: r.entry_id == ^article.id), :count) end
      before = revisions.()

      type(view, "subtitle", hd(@unsafe))
      store_revision(view)

      assert Keyword.has_key?(form_source(view).errors, :subtitle)
      assert revisions.() == before
    end

    @tag :capture_log
    test "is refused in a stored revision after a server action",
         %{conn: conn, article: article} do
      view = open(conn, article, "notes")
      revisions = fn -> Brando.Repo.aggregate(from(r in Revision, where: r.entry_id == ^article.id), :count) end
      before = revisions.()

      put_subtitle(view, hd(@unsafe))

      store_revision(view)

      assert Keyword.has_key?(form_source(view).errors, :subtitle)
      assert revisions.() == before
    end
  end

  describe "another editor's value the form's check rewrites" do
    # `notes` draws the subtitle as rich text and stores it as browsers
    # parse it. The other editor's value, kept over the browser's old form,
    # stays theirs: the form must not take it for its own edit, or the next
    # event from the old form would put the stored value back and ship it.
    for value <- ["Rock & Roll", "<p>A subtitle</p><!-- note -->"] do
      test "stays in both forms while the browser sends its old form: #{value}", %{conn: conn, article: article} do
        value = unquote(value)
        view = open(conn, article, "notes")
        other_view = other_editor(article, nil)
        stale = view |> render() |> form_params("#article_form_form")
        other_types_subtitle(other_view, view, value)

        for title <- ["T1", "T2"] do
          params = stale |> put_in(["article", "title"], title) |> Map.put("_target", ["article", "title"])
          view |> element("#article_form_form") |> render_change(params)
          refute Ecto.Changeset.get_field(form_source(view), :subtitle) == "Stored"
        end

        view |> form_of() |> render_hook("focus", %{"field" => "article[title]"})
        view |> form_of() |> render_hook("blur", %{"field" => "article[title]"})
        await(fn -> Ecto.Changeset.get_field(form_source(other_view), :title) == "T2" end)
        assert Ecto.Changeset.get_field(form_source(other_view), :subtitle) == value
      end
    end
  end

  describe "a revision refused for a server action" do
    @tag :capture_log
    test "is stored once the other editor corrects the value", %{conn: conn, article: article} do
      view = open(conn, article, "notes")
      other_view = other_editor(article, nil)
      revisions = fn -> Brando.Repo.aggregate(from(r in Revision, where: r.entry_id == ^article.id), :count) end
      before = revisions.()

      put_subtitle(view, hd(@unsafe))
      store_revision(view)
      assert revisions.() == before

      other_types_subtitle(other_view, view, "<p>Fine</p>")
      view |> form_of() |> render_hook("store_revision", %{})
      await(fn -> revisions.() == before + 1 end)
    end
  end

  describe "a subform row's rich-text input only a named form declares" do
    @tag :capture_log
    test "is refused with unsafe markup on save", %{conn: conn, article: article} do
      view = open(conn, article, "rich_quotes")

      for html <- @unsafe do
        type(view, ["quotes", "0", "text"], html)
        save(view)
        assert [%{errors: [text: _]}] = Ecto.Changeset.get_change(form_source(view), :quotes), html
        assert Enum.map(saved(article).quotes, & &1.text) == ["<p>Stored</p>"]
      end
    end

    test "is stored sanitized", %{conn: conn, article: article} do
      view = open(conn, article, "rich_quotes")
      type(view, ["quotes", "0", "text"], @commented)
      save(view)
      await(fn -> Enum.map(saved(article).quotes, & &1.text) == [@sanitized] end)
    end
  end
end

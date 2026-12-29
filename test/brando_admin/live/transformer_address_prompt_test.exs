defmodule BrandoAdmin.TransformerAddressPromptTest do
  # B saves a new transformer row with a change of the entry's address, and
  # the form asks whether to redirect the old address. While B's prompt is
  # open, A saves the entry. B's form takes A's save then, its rows and
  # rich-text editors too: B's row shows once, and B's next save stores it once.
  #
  # Each save is the browser's, as in TransformerSavedElsewhereTest: a first
  # `save_form` collects the rows (and blocks), the second, with the token
  # from `b:submit`, writes. Answering the prompt changes the SEO redirects,
  # whose cache is the node's: not async. Its two editors also join presence,
  # whose lookups outlive an async test's sandbox (AuthorizationSitesLiveTest).
  use Brando.LiveCase, async: false

  @moduletag :capture_log

  import Brando.Test.EditSessionFlushes, only: [drafts: 1]

  import Brando.TransformerForms,
    only: [
      open_tab: 4,
      await: 1,
      browser_form: 2,
      form_assigns: 2,
      form_target: 1,
      form_title: 1,
      rows: 1,
      saved_title: 1,
      shown: 1,
      transformer: 1,
      transformer_target: 1
    ]

  import Ecto.Query, only: [from: 2]

  alias Brando.SyncTest
  alias BrandoAdmin.Components.Form.Drafts

  setup %{conn: conn, current_user: me} do
    preserve_cache(:seo)

    {:ok, article} =
      SyncTest.create_article(
        %{
          title: "Rows",
          slug: "rows",
          language: "en",
          status: "published",
          items: [%{label: "A", sequence: 0}, %{label: "B", sequence: 1}]
        },
        me
      )

    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)
    %{article: article, a_conn: conn, b_conn: other_conn}
  end

  @forms %{
    "with blocks" => {"/admin/reels/update/:id", "reel_form", "reel"},
    "without blocks" => {"/admin/albums/update/:id", "album_form", "album"}
  }

  defp open(conn, article, kind, tab), do: open_tab(conn, article, Map.fetch!(@forms, kind), tab)

  defp add_row(form, label) do
    before = Enum.map(transformer(form).items, & &1.dom_id)
    form |> transformer_target() |> render_hook("add_entry", %{})
    [dom_id] = Enum.map(transformer(form).items, & &1.dom_id) -- before

    form
    |> transformer_target()
    |> render_hook("update_field", %{"dom_id" => dom_id, "field" => "label", "value" => label})
  end

  # The row cards the browser draws with `label`
  defp drawn(%{view: view}, label) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(".subform-listing strong")
    |> Enum.count(&(Floki.text(&1) == label))
  end

  # The first `save_form` collects the rows; the second, with the token
  # from `b:submit`, writes
  defp save(form, changes \\ []) do
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, changes), "stay" => true})
    assert_push_event(form.view, "b:submit", %{token: token}, 5_000)
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, changes), "token" => token})
    settle(form.view)
  end

  defp save_title(form, article, title) do
    save(form, [{[form.singular, "title"], title}])
    await(fn -> saved_title(article) == title end)
  end

  defp prompt(%{view: view, id: id}), do: form_assigns(view, id).pending_permalink_redirect

  defp answer(form, event) do
    form |> form_target() |> render_hook(event, %{})
    settle(form.view)
  end

  # B saves a new row with a new address, and A saves while B's prompt is
  # open: A's change of the title, or A's own new row
  defp save_under_prompt(a, b, article, a_saves) do
    add_row(b, "From B")
    save(b, [{[b.singular, "slug"], "moved"}])
    assert prompt(b)
    [{"A", a_id}, {"B", b_id}, {"From B", from_b}] = rows(article)

    await(fn -> Enum.map(shown(a), &elem(&1, 0)) == ["A", "B", "From B"] end)
    a_saves.(a)
    settle(b.view)

    {a_id, b_id, from_b}
  end

  for kind <- ["with blocks", "without blocks"] do
    describe "#{kind}, A saving while B's address prompt is open" do
      test "shows B's new row once, and B's next save stores it once",
           %{a_conn: a_conn, b_conn: b_conn, article: article} do
        a = open(a_conn, article, unquote(kind), "a")
        b = open(b_conn, article, unquote(kind), "b")

        {a_id, b_id, from_b} = save_under_prompt(a, b, article, &save_title(&1, article, "Saved by A"))
        assert Enum.map(shown(b), &elem(&1, 0)) == ["A", "B", "From B"]
        assert drawn(b, "From B") == 1

        answer(b, "skip_permalink_redirect")
        assert shown(b) == [{"A", a_id}, {"B", b_id}, {"From B", from_b}]
        assert drawn(b, "From B") == 1
        assert form_title(b) == "Saved by A"

        save_title(b, article, "Saved by B")
        assert rows(article) == [{"A", a_id}, {"B", b_id}, {"From B", from_b}]
      end

      for event <- ["skip_permalink_redirect", "create_permalink_redirect"] do
        test "#{event}: shows the stored rows once, A's new row too",
             %{a_conn: a_conn, b_conn: b_conn, article: article} do
          a = open(a_conn, article, unquote(kind), "a")
          b = open(b_conn, article, unquote(kind), "b")

          a_saves = fn a ->
            add_row(a, "From A")
            save(a)
            await(fn -> length(rows(article)) == 4 end)
          end

          save_under_prompt(a, b, article, a_saves)
          answer(b, unquote(event))
          refute prompt(b)

          saved = rows(article)
          assert [{"A", _}, {"B", _}, {"From B", _}, {"From A", _}] = saved
          assert shown(b) == saved
          assert drawn(b, "From B") == 1

          save_title(b, article, "Saved by B")
          assert rows(article) == saved
          assert shown(b) == saved
        end
      end

      # Stored, it would come back as a row of its own when restored
      test "nothing is stored of B's saved row, nor of what A saved", %{a_conn: a_conn, b_conn: b_conn, article: article} do
        a = open(a_conn, article, unquote(kind), "a")
        b = open(b_conn, article, unquote(kind), "b")

        save_under_prompt(a, b, article, &save_title(&1, article, "Saved by A"))
        for form <- [a, b], do: assert(drafts(form_assigns(form.view, form.id).current_user) == [])

        answer(b, "skip_permalink_redirect")
        for form <- [a, b], do: assert(drafts(form_assigns(form.view, form.id).current_user) == [])
      end

      # A rich-text editor in B's browser keeps its text until the form
      # sends it the new one
      test "B's rich-text editor shows the text A saved", %{a_conn: a_conn, b_conn: b_conn, article: article} do
        a = open(a_conn, article, unquote(kind), "a")
        b = open(b_conn, article, unquote(kind), "b")

        save_under_prompt(a, b, article, fn a ->
          save(a, [{[a.singular, "subtitle"], "<p>Saved by A</p>"}])
          await(fn -> Repo.one(from x in "synctest_articles", where: x.id == ^article.id, select: x.subtitle) end)
        end)

        answer(b, "skip_permalink_redirect")
        assert_push_event(b.view, "b:tiptap:update", %{html: "<p>Saved by A</p>"})
      end
    end
  end
end

defmodule BrandoAdmin.EntryFieldSyncTest do
  # Two editors in one entry's fields (title, URI), through real LiveViews.
  # The entry session orders the targeted inputs, including reverts. A
  # stale sibling that the browser happens to send is never an edit.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Pages.Page

  setup :two_editors

  # Also the setup of the synchronous module below
  def two_editors(%{current_user: me, conn: conn}) do
    page = Factory.insert(:page, creator: me, title: "Om oss", uri: "om-oss-#{System.unique_integer([:positive])}")
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    other_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)

    a = open(conn, page)
    b = open(other_conn, page)

    %{page: page, me: me, other: other, other_conn: other_conn, a: a, b: b}
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    view
  end

  # Both editors open the entry again, as after a reload: the tabs from the
  # setup close first, or the new ones would not edit (one tab per user).
  defp reopen(c) do
    kill_live(c.a)
    kill_live(c.b)
    {open(c.conn, c.page), open(c.other_conn, c.page)}
  end

  # The Form component, which takes the focus and blur of its fields.
  defp form(view), do: with_target(view, cid_of(view, "#page_form-el"))

  defp focus(view, field), do: view |> form() |> render_hook("focus", %{"field" => "page[#{field}]"})

  defp blur(view, field \\ "title"), do: view |> form() |> render_hook("blur", %{"field" => "page[#{field}]"})

  # A keystroke as the browser sends it: the whole form, from what the view
  # shows (or showed: `shown`), with one field changed and named.
  defp type(view, field, value, shown \\ nil) do
    params =
      (shown || render(view))
      |> form_params("#page_form_form")
      |> put_in(["page", field], value)
      |> Map.put("_target", ["page", field])

    view |> element("#page_form_form") |> render_change(params)
  end

  def edit(view, field, value) do
    focus(view, field)
    type(view, field, value)
    blur(view)
  end

  defp shown(view, field), do: view |> render() |> form_params("#page_form_form") |> get_in(["page", field])

  defp shows?(view, field, value), do: shown(view, field) == value

  # A field as the Form component holds it.
  defp form_field(view, field) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} ->
        Ecto.Changeset.get_field(assigns.form.source, field)

      _ ->
        nil
    end)
  end

  def await_shown(view, field, value), do: await(fn -> shows?(view, field, value) end)

  # Both editors end where they should, and stay there once every message
  # has arrived.
  defp assert_both(%{a: a, b: b}, expected) do
    for view <- [a, b], {field, value} <- expected, do: await_shown(view, field, value)
    settle(a) && settle(b)
    for view <- [a, b], {field, value} <- expected, do: assert(shown(view, field) == value)
  end

  test "a title set back to its saved value reaches the other editor, and their next field doesn't undo it", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    edit(c.b, "title", "Om oss")
    await_shown(c.a, "title", "Om oss")

    edit(c.a, "uri", "om-oss-a")

    assert_both(c, %{"title" => "Om oss", "uri" => "om-oss-a"})
  end

  test "a cleared title reaches the peer before blur and remains blank across sibling edits", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    focus(c.a, "title")
    type(c.a, "title", "")
    await_shown(c.b, "title", "")
    assert Keyword.has_key?(form_errors(c.b), :title)
    blur(c.a)
    edit(c.a, "uri", "om-oss-a")
    await_shown(c.b, "uri", "om-oss-a")
    settle(c.a) && settle(c.b)

    assert shown(c.a, "title") == ""
    assert shown(c.b, "title") == ""
    type(c.b, "title", "Corrected")
    await_shown(c.a, "title", "Corrected")
    refute Keyword.has_key?(form_errors(c.a), :title)
  end

  test "a required field saved blank and cleared again reaches the other editor blank", c do
    page = Factory.insert(:page, creator: c.me, title: "Tom", uri: "")
    a = open(c.conn, page)
    b = open(c.other_conn, page)

    edit(a, "uri", "tom")
    await_shown(b, "uri", "tom")

    edit(a, "uri", "")
    await_shown(b, "uri", "")
  end

  # The expiry flagged by another rule (before the publishing date) has a
  # value A chose: set back to the saved one, it ships.
  test "a field set back to its saved value while another rule flags it reaches the other editor", c do
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id),
      set: [publish_at: ~U[2026-01-01 10:00:00Z], unpublish_at: ~U[2026-03-01 10:00:00Z]]
    )

    {a, b} = reopen(c)

    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-01-01T10:00:00Z", "unpublish_at" => "2026-06-01T10:00:00Z"})
    await(fn -> form_field(b, :unpublish_at) == ~U[2026-06-01 10:00:00Z] end)

    edit_dates(a, "publish_at", %{"publish_at" => "2026-04-01T10:00:00Z", "unpublish_at" => "2026-06-01T10:00:00Z"})
    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-04-01T10:00:00Z", "unpublish_at" => "2026-03-01T10:00:00Z"})
    assert Keyword.has_key?(form_errors(a), :unpublish_at)

    await(fn -> form_field(b, :unpublish_at) == ~U[2026-03-01 10:00:00Z] end)
  end

  test "moving publication across expiry adds and clears the expiry error on the peer", c do
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id),
      set: [publish_at: ~U[2026-01-01 10:00:00Z], unpublish_at: ~U[2026-03-01 10:00:00Z]]
    )

    {a, b} = reopen(c)
    edit_dates(a, "publish_at", %{"publish_at" => "2026-04-01T10:00:00Z", "unpublish_at" => "2026-03-01T10:00:00Z"})
    await(fn -> form_field(b, :publish_at) == ~U[2026-04-01 10:00:00Z] end)
    assert Keyword.has_key?(form_errors(b), :unpublish_at)
    refute source(b).valid?

    edit_dates(a, "publish_at", %{"publish_at" => "2026-02-01T10:00:00Z", "unpublish_at" => "2026-03-01T10:00:00Z"})
    await(fn -> form_field(b, :publish_at) == ~U[2026-02-01 10:00:00Z] end)
    refute Keyword.has_key?(form_errors(b), :unpublish_at)
    assert source(b).valid?
  end

  test "an invalid date and its correction reach the other editor as input", c do
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id),
      set: [publish_at: ~U[2026-01-01 10:00:00Z], unpublish_at: ~U[2026-03-01 10:00:00Z]]
    )

    {a, b} = reopen(c)

    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-01-01T10:00:00Z", "unpublish_at" => "2026-06-01T10:00:00Z"})
    await(fn -> form_field(b, :unpublish_at) == ~U[2026-06-01 10:00:00Z] end)

    edit_dates(a, "unpublish_at", %{"publish_at" => "2026-01-01T10:00:00Z", "unpublish_at" => "not a date"})
    assert Keyword.has_key?(form_errors(a), :unpublish_at)
    edit(a, "uri", "om-oss-a")
    await_shown(b, "uri", "om-oss-a")
    settle(a) && settle(b)

    assert Keyword.has_key?(form_errors(b), :unpublish_at)
    assert source(b).params["unpublish_at"] == "not a date"
    edit_dates(b, "unpublish_at", %{"unpublish_at" => "2026-07-01T10:00:00Z"})
    await(fn -> form_field(a, :unpublish_at) == ~U[2026-07-01 10:00:00Z] end)
    refute Keyword.has_key?(form_errors(a), :unpublish_at)
  end

  # A revision's expiry isn't restored, and neither is a parent page that is gone
  for way <- ["saved", "activated"] do
    test "a colleague's unsaved expiry and parent stay when a revision that sets neither is #{way}", c do
      parents = for title <- ~w(Gone Other), do: Factory.insert(:page, creator: c.me, title: title, uri: title)
      [gone, other] = Enum.map(parents, & &1.id)

      Repo.update_all(from(p in Page, where: p.id == ^c.page.id),
        set: [publish_at: ~U[2026-01-01 10:00:00Z], unpublish_at: ~U[2027-03-01 10:00:00Z]]
      )

      entry = Page |> Repo.get!(c.page.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))

      {:ok, %{revision: number}} =
        Brando.Revisions.create_revision(%{entry | title: "Then", parent_id: gone}, c.me, false)

      Repo.delete_all(from(p in Page, where: p.id == ^gone))

      {a, b} = reopen(c)
      edit(b, "title", "By Bob")
      edit(b, "parent_id", to_string(other))
      edit_dates(b, "unpublish_at", %{"publish_at" => "2026-01-01T10:00:00Z", "unpublish_at" => "2027-06-01T10:00:00Z"})
      await(fn -> {form_field(a, :unpublish_at), form_field(a, :parent_id)} == {~U[2027-06-01 10:00:00Z], other} end)

      drawer = cid_of(a, "#page_form-revisions-drawer-tab-activity")
      a |> with_target(drawer) |> render_hook("select_revision", %{"revision" => number})
      await_shown(a, "title", "Then")
      assert {form_field(a, :unpublish_at), form_field(a, :parent_id)} == {~U[2027-03-01 10:00:00Z], nil}

      if unquote(way) == "saved",
        do: save_and_stay(a),
        else: a |> with_target(drawer) |> render_hook("activate_revision", %{"value" => number})

      await(fn -> Repo.reload!(c.page).title == "Then" end)
      assert %{unpublish_at: ~U[2027-03-01 10:00:00Z], parent_id: nil} = Repo.reload!(c.page)

      for view <- [a, b] do
        await_shown(view, "title", "Then")
        await(fn -> form_field(view, :unpublish_at) == ~U[2027-06-01 10:00:00Z] end)
        await(fn -> form_field(view, :parent_id) == other end)
      end

      save_and_stay(b)
      await(fn -> match?(%{unpublish_at: ~U[2027-06-01 10:00:00Z], parent_id: ^other}, Repo.reload!(c.page)) end)
    end
  end

  # The date inputs don't redraw their value: a keystroke sends the dates as
  # the browser holds them.
  defp edit_dates(view, field, dates) do
    focus(view, field)

    params =
      view
      |> render()
      |> form_params("#page_form_form")
      |> Map.update!("page", &Map.merge(&1, dates))
      |> Map.put("_target", ["page", field])

    view |> element("#page_form_form") |> render_change(params)
    blur(view, field)
  end

  defp form_errors(view), do: source(view).errors

  defp source(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns.form.source
      _ -> nil
    end)
  end

  test "another editor's new title survives the first editor's next field", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")

    edit(c.a, "uri", "om-oss-a")

    assert_both(c, %{"title" => "Om oss, B", "uri" => "om-oss-a"})
  end

  test "three reverts in a row each reach the other editor", c do
    for n <- 1..3 do
      edit(c.a, "title", "Om oss #{n}")
      await_shown(c.b, "title", "Om oss #{n}")

      edit(c.b, "title", "Om oss")
      await_shown(c.a, "title", "Om oss")

      edit(c.a, "uri", "om-oss-#{n}")
      assert_both(c, %{"title" => "Om oss", "uri" => "om-oss-#{n}"})
    end
  end

  test "two editors typing in different fields without leaving them in between", c do
    focus(c.a, "title")
    focus(c.b, "uri")

    type(c.a, "title", "Om oss, A")
    type(c.b, "uri", "om-oss-b")
    type(c.a, "title", "Om oss, AA")
    type(c.b, "uri", "om-oss-bb")

    blur(c.a)
    await_shown(c.b, "title", "Om oss, AA")
    type(c.b, "uri", "om-oss-bbb")
    blur(c.b)

    assert_both(c, %{"title" => "Om oss, AA", "uri" => "om-oss-bbb"})
  end

  # The browser sends the form as it showed it: a keystroke B sent before
  # A's title reached its page carries B's old title.
  test "a keystroke sent before another editor's change arrived does not undo that change", c do
    focus(c.b, "uri")
    before = render(c.b)

    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")

    type(c.b, "uri", "om-oss-b", before)
    blur(c.b)

    assert_both(c, %{"title" => "Om oss, A", "uri" => "om-oss-b"})
  end

  test "a change that arrives while the field is focused applies on blur when nothing was typed", c do
    focus(c.a, "title")

    edit(c.b, "title", "Om oss, B")
    settle(c.a)
    blur(c.a)

    assert_both(c, %{"title" => "Om oss, B"})
  end

  test "what was typed in a focused field wins over a change that arrived meanwhile", c do
    focus(c.a, "title")

    edit(c.b, "title", "Om oss, B")
    settle(c.a)
    type(c.a, "title", "Om oss, A")
    blur(c.a)

    assert_both(c, %{"title" => "Om oss, A"})
  end

  test "each editor saves what both see", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")
    edit(c.b, "title", "Om oss")
    await_shown(c.a, "title", "Om oss")
    edit(c.a, "uri", "om-oss-a")
    assert_both(c, %{"title" => "Om oss", "uri" => "om-oss-a"})

    # A save is two submits: the first collects the blocks, the second writes.
    c.b |> element("#page_form_form") |> render_submit()
    assert_push_event(c.b, "b:submit", %{}, 5_000)
    c.b |> element("#page_form_form") |> render_submit()

    await(fn ->
      saved = Repo.get!(Page, c.page.id)
      saved.title == "Om oss" and saved.uri == "om-oss-a"
    end)
  end

  # Also what B is still typing
  test "an editor who joins gets the unsaved fields", c do
    edit(c.a, "title", "Om oss, A")
    await_shown(c.b, "title", "Om oss, A")
    focus(c.b, "uri")
    type(c.b, "uri", "om-oss-b")

    third = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    joiner = open(log_in_user(Phoenix.ConnTest.build_conn(), third), c.page)

    await_shown(joiner, "title", "Om oss, A")
    await_shown(joiner, "uri", "om-oss-b")
    assert_both(c, %{"title" => "Om oss, A", "uri" => "om-oss-b"})
  end

  # The reconnected tab's browser sends its old form (`recover_form`); the
  # other editor changed the title meanwhile. The recovered title is not a
  # change of B's and must not undo A's.
  test "a reconnect doesn't ship the browser's old values", c do
    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")
    before = render(c.b)
    kill_live(c.b)

    edit(c.a, "title", "Om oss, A")
    b = open(c.other_conn, c.page)
    await_shown(b, "title", "Om oss, A")

    recovered = before |> form_params("#page_form_form") |> Map.put("_target", ["image_editor_upload"])
    b |> form() |> render_hook("recover_form", recovered)
    assert shown(b, "title") == "Om oss, A"

    # After a reconnect the input can still have the focus, so a blur comes
    # without a focus first, and still ships what was typed.
    type(b, "uri", "om-oss-b")
    blur(b, "uri")

    await_shown(c.a, "uri", "om-oss-b")
    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, A", "uri" => "om-oss-b"})
  end

  test "an editor of an entry without block fields who joins gets the unsaved fields", %{conn: conn, me: me} do
    {:ok, article} =
      Brando.SyncTest.create_article(
        %{title: "No blocks", slug: "no-blocks-sync", language: "en", status: "published", year: 2020},
        me
      )

    path = "/admin/articles/update/#{article.id}/no-blocks"
    {a, _html} = live_form(conn, path, "article_form")
    a_form = with_target(a, cid_of(a, "#article_form-el"))
    a_form |> render_hook("focus", %{"field" => "article[title]"})

    params =
      a
      |> render()
      |> form_params("#article_form_form")
      |> put_in(["article", "title"], "No blocks, typed by A")
      |> Map.put("_target", ["article", "title"])

    a |> element("#article_form_form") |> render_change(params)

    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {b, _html} = live_form(log_in_user(Phoenix.ConnTest.build_conn(), other), path, "article_form")

    await(fn ->
      b |> render() |> form_params("#article_form_form") |> get_in(["article", "title"]) ==
        "No blocks, typed by A"
    end)
  end

  # A blur may arrive in any order. The last input wins.
  test "two editors leaving one field at once end with the same value", c do
    focus(c.a, "title")
    focus(c.b, "title")
    type(c.a, "title", "Om oss, A")
    type(c.b, "title", "Om oss, B")

    blur(c.a)
    blur(c.b)

    settle(c.a) && settle(c.b)
    assert_both(c, %{"title" => "Om oss, B"})
  end

  # "Save and continue editing": the form stays open after the save. A save
  # is two submits: the first collects the blocks, the second writes.
  defp save_and_stay(view) do
    view |> form() |> render_hook("save_redirect_target", %{})
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
  end

  defp saved_title(page), do: Repo.get!(Page, page.id).title

  # An edit made after a reload wins even while an older editor cannot reply.
  test "edits after a save and a reload win, both ways", c do
    for n <- 1..5, do: edit(c.a, "title", "Om oss #{n}")
    await_shown(c.b, "title", "Om oss 5")
    save_and_stay(c.a)
    await(fn -> saved_title(c.page) == "Om oss 5" end)

    # B reloads and edits while A is suspended.
    kill_live(c.b)
    :sys.suspend(c.a.pid)
    b = open(c.other_conn, c.page)
    edit(b, "title", "Om oss, B after reload")
    :sys.resume(c.a.pid)
    await_shown(c.a, "title", "Om oss, B after reload")

    edit(c.a, "title", "Om oss, A again")
    await_shown(b, "title", "Om oss, A again")
    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, A again"})
  end

  test "an edit after a reconnect wins", c do
    for n <- 1..3, do: edit(c.a, "title", "Om oss #{n}")
    await_shown(c.b, "title", "Om oss 3")

    kill_live(c.a)
    a = open(c.conn, c.page)
    await_shown(a, "title", "Om oss 3")
    edit(a, "title", "Om oss, A after reconnect")

    await_shown(c.b, "title", "Om oss, A after reconnect")
  end

  # The page sends what it has typed and not heard is stored; those are fresh
  # edits and win over the older value the others send the reconnected tab.
  test "typing done offline survives the reconnect", c do
    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")
    page = render(c.b)
    kill_live(c.b)

    b = open(c.other_conn, c.page)
    await_shown(b, "title", "Om oss, B")

    page_returns(b, page, "page_form", [typed_input("page[title]", "Om oss, typed offline")])

    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, typed offline"})
  end

  # What the page showed there before the typing says whether its editor had seen it
  describe "what a colleague types in a field while an editor's page is away" do
    defp offline(c, field, value, fun, opts \\ []) do
      page = render(c.b)
      kill_live(c.b)
      fun.()
      settle(c.a)
      b = open(c.other_conn, c.page)
      page_returns(b, page, "page_form", [typed_input("page[#{field}]", value, opts)])
      settle(b)
      %{a: c.a, b: b}
    end

    defp offered(view) do
      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      view |> element("[data-testid=draft-panel]") |> render()
    end

    for saved? <- [false, true] do
      test "stays, and what the editor typed is on offer, saved #{saved?}", c do
        change = fn ->
          edit(c.a, "title", "Om oss, A")
          if unquote(saved?), do: save_and_stay(c.a)
        end

        views = offline(c, "title", "Om oss, B", change, was: "Om oss")
        assert_both(views, %{"title" => "Om oss, A"})
        assert offered(views.b) =~ "Om oss, B"
        refute has_element?(c.a, "[data-testid=draft-notice]")

        views.b |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
        assert_both(views, %{"title" => "Om oss, B"})
      end
    end

    test "is offered over when the page doesn't say what it showed", c do
      views = offline(c, "title", "Om oss, B", fn -> edit(c.a, "title", "Om oss, A") end)
      assert_both(views, %{"title" => "Om oss, A"})
      assert offered(views.b) =~ "Om oss, B"
    end

    test "is replaced when the editor had seen it, or has typed there since, and in another field stays", c do
      edit(c.a, "title", "Om oss, A")
      await_shown(c.b, "title", "Om oss, A")
      views = offline(c, "title", "Om oss, B", fn -> edit(c.a, "uri", "a") end, was: "Om oss, A")
      assert_both(views, %{"title" => "Om oss, B", "uri" => "a"})

      # What the page showed first is older than what it had sent
      views = offline(%{c | b: views.b}, "title", "Om oss, B again", fn -> :ok end, was: "Om oss, A")
      assert_both(views, %{"title" => "Om oss, B again"})
      refute has_element?(views.b, "[data-testid=draft-notice]")
    end

    test "is told by a checksum when it is long, and is the same with other line breaks", c do
      long = String.duplicate("Lang tekst, æøå. ", 100)
      edit(c.a, "meta_description", long <> "\r\nTo")
      settle(c.b)
      print = %{"size" => byte_size(long <> "\nTo"), "sum" => fnv(long <> "\nTo")}
      views = offline(c, "meta_description", "B", fn -> :ok end, was: print)
      assert_both(views, %{"meta_description" => "B"})

      views =
        offline(%{c | b: views.b}, "meta_description", "B again", fn -> edit(c.a, "meta_description", long) end,
          was: print
        )

      assert_both(views, %{"meta_description" => long})
    end

    # As `print` in `assets/src/Presence/unstored.js` has it
    defp fnv(text) do
      for <<byte <- text>>, reduce: 2_166_136_261, do: (sum -> rem(Bitwise.bxor(sum, byte) * 16_777_619, 4_294_967_296))
    end
  end

  # The same while the other editor cannot participate in recovery.
  test "typing done offline survives a join reply after the recovery", c do
    edit(c.b, "title", "Om oss, B")
    await_shown(c.a, "title", "Om oss, B")
    page = render(c.b)
    kill_live(c.b)

    :sys.suspend(c.a.pid)
    b = open(c.other_conn, c.page)
    page_returns(b, page, "page_form", [typed_input("page[title]", "Om oss, typed offline")])
    :sys.resume(c.a.pid)

    assert_both(%{a: c.a, b: b}, %{"title" => "Om oss, typed offline"})
  end

  # A tab that was alone gets its unsaved form back from the browser. An
  # editor who opens the entry later gets those values too, or their save
  # would revert them.
  test "a value recovered in a tab that was alone reaches a later joiner", c do
    kill_live(c.b)
    edit(c.a, "title", "Om oss, A alone")
    recovered_form = c.a |> render() |> form_params("#page_form_form")
    kill_live(c.a)

    a = open(c.conn, c.page)
    a |> form() |> render_hook("recover_form", Map.put(recovered_form, "_target", ["image_editor_upload"]))
    assert shown(a, "title") == "Om oss, A alone"

    b = open(c.other_conn, c.page)
    await_shown(b, "title", "Om oss, A alone")

    # It is the oldest value there is: any edit beats it.
    edit(b, "title", "Om oss, B")
    await_shown(a, "title", "Om oss, B")
  end

  # A shipped "X" and lost its connection; B then saved "Y". A's recovered
  # "X" is older than B's save, whichever reaches A first: B's join reply
  # (a clock, no value, since B saved) or A's recovered form.
  for order <- [:reply_first, :recovery_first] do
    test "a recovered value older than another editor's save goes back to the save (#{order})", c do
      edit(c.a, "title", "Om oss, X")
      await_shown(c.b, "title", "Om oss, X")
      recovered = c.a |> render() |> form_params("#page_form_form") |> Map.put("_target", ["image_editor_upload"])
      kill_live(c.a)

      edit(c.b, "title", "Om oss, Y")
      save_and_stay(c.b)
      await(fn -> saved_title(c.page) == "Om oss, Y" end)

      a =
        case unquote(order) do
          :reply_first ->
            a = open(c.conn, c.page)
            settle(c.b) && settle(a)
            a |> form() |> render_hook("recover_form", recovered)
            a

          :recovery_first ->
            :sys.suspend(c.b.pid)
            a = open(c.conn, c.page)
            a |> form() |> render_hook("recover_form", recovered)
            :sys.resume(c.b.pid)
            a
        end

      assert_both(%{a: a, b: c.b}, %{"title" => "Om oss, Y"})
      refute shown(a, "title") == "Om oss, X"
    end
  end

  describe "field locks" do
    setup c do
      Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Tenant.Topic.entry("active_field", Page, c.page.id))
      :ok
    end

    test "a blur releases the field for the other editors", c do
      focus(c.a, "title")
      assert_receive {:active_field, "page[title]", user_id, _tab} when user_id == c.me.id
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]"})

      blur(c.a)
      assert_receive {:active_field, nil, user_id, _tab} when user_id == c.me.id
      assert_push_event(c.b, "b:set_active_field", %{field: nil})
      await(fn -> presence_meta(c.page, c.me).active_field == nil end)
    end

    # Every presence write is a diff every editor's process handles. The
    # meta only serves editors who join later, so moving between fields
    # writes it once, after the moves settle.
    test "moving between fields writes the tab's presence once", c do
      Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Tenant.Topic.scoped("url:/admin/pages/update/#{c.page.id}"))

      # Together, as sent one by one on a busy machine they take longer than the
      # moment the write waits
      cid = cid_of(c.a, "#page_form-el")

      queue_events(c.a, fn push ->
        for {event, field} <- [{"focus", "title"}, {"blur", "title"}, {"focus", "uri"}],
            do: push.(cid, "hook", event, %{"field" => "page[#{field}]"})
      end)

      await(fn -> presence_meta(c.page, c.me).active_field == "page[uri]" end)
      # time for a second write (`:active_field_write_ms`) to show up
      Process.sleep(2 * Application.fetch_env!(:brando, :active_field_write_ms))

      diffs = for %Phoenix.Socket.Broadcast{event: "presence_diff"} <- messages(), do: :diff
      assert length(diffs) == 1
    end

    # The write goes to the page it was scheduled on, carried in the timer.
    test "the delayed presence write carries the page it is for", c do
      :erlang.trace(c.a.pid, true, [:receive])
      focus(c.a, "title")
      path = "/admin/pages/update/#{c.page.id}"

      assert_receive {:trace, _, :receive, {:brando_active_field_write, _token, ^path, "page[title]"}}
    after
      if Process.alive?(c.a.pid), do: :erlang.trace(c.a.pid, false, [:receive])
    end

    test "leaving the entry releases the field", c do
      focus(c.a, "title")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]"})
      await(fn -> presence_meta(c.page, c.me).active_field == "page[title]" end)

      kill_live(c.a)
      user_id = c.me.id
      assert_push_event(c.b, "b:clear_user_presence", %{user_id: ^user_id})
    end

    test "an image field is locked while its drawer is open, and every way of closing it releases it", c do
      image = Factory.insert(:image, creator: c.me, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)
      Repo.update_all(from(p in Page, where: p.id == ^c.page.id), set: [meta_image_id: image.id])
      kill_live(c.a)
      a = open(c.conn, c.page)

      # ×, Done and the backdrop; Escape runs the drawer's `data-modal-close`,
      # the same commands as ×.
      for close <- [".drawer-close-button", ".drawer-footer .btn--primary", "+ .media-drawer-backdrop"] do
        a |> element("#page_meta_image-media button[phx-click*=open_image]") |> render_click()
        assert_push_event(c.b, "b:set_active_field", %{field: "page[meta_image]"})

        # The drawer's own inputs are the image's, not the entry's: they
        # neither take the lock nor release it.
        a |> form() |> render_hook("focus", %{"field" => "image[alt][en]"})
        a |> form() |> render_hook("blur", %{"field" => "image[alt][en]"})
        refute_push_event(c.b, "b:set_active_field", %{field: nil}, 100)

        a |> element("#image-drawer #{close}") |> render_click()
        assert_push_event(c.b, "b:set_active_field", %{field: nil})
      end

      assert a |> element("#image-drawer") |> render() =~ ~s(data-modal-close=)
      assert a |> element("#image-drawer") |> render() =~ "&quot;blur&quot;"
    end

    test "removing the image from its drawer ships the removal", c do
      image = Factory.insert(:image, creator: c.me, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)
      Repo.update_all(from(p in Page, where: p.id == ^c.page.id), set: [meta_image_id: image.id])
      {a, b} = reopen(c)

      a |> element("#page_meta_image-media button[phx-click*=open_image]") |> render_click()
      a |> element("#image-drawer button.menu-item--danger") |> render_click()

      await_shown(b, "meta_image_id", "")
    end

    # One editor with the entry open in two tabs: one of them edits (one tab
    # per user), and the other takes no field. Closing the tab that edits
    # releases its field, and the editor stays present in the other.
    test "a tab that doesn't edit takes no field, and closing the other releases only its own", c do
      second_tab = open(c.conn, c.page)

      focus(c.a, "title")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]", tab: first})
      focus(second_tab, "uri")
      refute_push_event(c.b, "b:set_active_field", %{field: "page[uri]"}, 300)

      kill_live(c.a)
      assert_push_event(c.b, "b:set_active_field", %{field: nil, tab: ^first})
      refute_push_event(c.b, "b:clear_user_presence", %{}, 300)
    end

    # Moving to another field updates the tab's presence: a leave and a join
    # of the same tab. That must not release the field it moved to.
    test "a tab moving between fields is never released by its own presence update", c do
      _second_tab = open(c.conn, c.page)

      focus(c.a, "title")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[title]", tab: tab})
      focus(c.a, "uri")
      assert_push_event(c.b, "b:set_active_field", %{field: "page[uri]", tab: ^tab})
      await(fn -> Enum.any?(presence_metas(c.page, c.me), &(&1.active_field == "page[uri]")) end)
      settle(c.b)

      refute_push_event(c.b, "b:set_active_field", %{field: nil, tab: ^tab}, 300)
    end
  end

  defp messages, do: self() |> Process.info(:messages) |> elem(1)

  defp presence_meta(page, user), do: page |> presence_metas(user) |> List.first(%{active_field: :absent})

  defp presence_metas(page, user) do
    "url:/admin/pages/update/#{page.id}"
    |> Brando.Tenant.Topic.scoped()
    |> Brando.presence().list()
    |> then(&(Map.get(&1, to_string(user.id)) || Map.get(&1, user.id) || %{metas: []}))
    |> Map.get(:metas)
  end
end

defmodule BrandoAdmin.EntryFieldSyncTest.AITest do
  use Brando.LiveCase, async: true

  import BrandoAdmin.EntryFieldSyncTest, only: [edit: 3, await_shown: 3]

  setup {BrandoAdmin.EntryFieldSyncTest, :two_editors}

  # A value the form writes itself, with no browser event to follow, ships at
  # once: an accepted AI suggestion here, an image copy or an uploaded video
  # likewise (`update_changeset/3,4`).
  test "a value the form writes itself reaches the other editor", c do
    Brando.AIStub.configure()
    Brando.AIStub.reply("A description by A")
    # The form was open before AI was configured: an edit renders the
    # Meta drawer's actions
    edit(c.a, "title", "Om oss, A")

    c.a
    |> element("button[phx-click='run_field_action'][phx-value-field='meta_description']")
    |> render_click()

    await_selector(c.a, "#page_meta_description-meta-ai-actions .ai-proposal[data-status='ready']")
    c.a |> element("#page_meta_description-meta-ai-actions button", "Accept") |> render_click()

    await_shown(c.b, "meta_description", "A description by A")
  end
end

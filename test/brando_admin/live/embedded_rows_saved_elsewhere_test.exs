defmodule BrandoAdmin.EmbeddedRowsSavedElsewhereTest do
  # Two editors in one article; A saves the quotes, an embedded list stored
  # in one column, while B is working in them. Each editor's change to a row
  # or an input stands beside the other's, and a save writes what both
  # editors see. EmbeddedRowSequencesTest has the sequences of the rows
  # themselves; these are what else a form does with them.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]

  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.FormRows

  setup %{conn: conn, current_user: me} do
    {:ok, article} =
      SyncTest.create_article(
        %{
          title: "Quotes",
          slug: "quotes",
          language: "en",
          status: "published",
          quotes: [%{text: "One"}, %{text: "Two"}, %{text: "Three"}]
        },
        me
      )

    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    path = "/admin/articles/update/#{article.id}"
    b_conn = log_in_user(Phoenix.ConnTest.build_conn(), other)
    {a, _} = live_form(conn, path, "article_form")
    {b, _} = live_form(b_conn, path, "article_form")

    %{article: article, a: a, b: b, b_conn: b_conn, path: path}
  end

  defp form_of(view), do: with_target(view, cid_of(view, "#article_form-el"))

  defp params(view), do: view |> render() |> form_params("#article_form_form")

  defp focus(view, index),
    do: view |> form_of() |> render_hook("focus", %{"field" => "article[quotes][#{index}][text]"})

  # B leaves the field it is in
  defp leave(view), do: view |> form_of() |> render_hook("blur", %{})

  # A keystroke as the browser sends it: the whole form, one field changed
  defp type(view, index, value) do
    event = view |> params() |> FormRows.change(["article", "quotes", to_string(index), "text"], value)
    view |> element("#article_form_form") |> render_change(event)
  end

  defp subform(view), do: with_target(view, cid_of(view, ~s(input[name="article[quotes][0][text]"])))

  defp add(view), do: view |> subform() |> render_click("add_subentry", %{})

  defp remove(view, article, text) do
    %{id: id} = Enum.find(Repo.get!(Article, article.id).quotes, &(&1.text == text))
    params = params(view)
    place = Enum.find_index(FormRows.rows(params["article"], "quotes"), &(&1["id"] == id))
    view |> element("#article_form_form") |> render_change(FormRows.remove(params, ["article", "quotes"], place))
  end

  # "Save and continue editing": the first submit collects the blocks, the
  # second writes
  defp save(view) do
    view |> form_of() |> render_hook("save_redirect_target", %{})
    view |> element("#article_form_form") |> render_submit(%{})
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#article_form_form") |> render_submit(%{})
  end

  defp quotes(view), do: for(row <- FormRows.rows(params(view)["article"], "quotes"), do: row["text"])

  defp stored(article), do: Enum.map(Repo.get!(Article, article.id).quotes, & &1.text)

  # A saves; B's form shows `shown` once the save reaches it and B has left
  # the field, and B's save stores it.
  defp a_saves_then_b(c, shown) do
    save(c.a)
    settle(c.b)
    leave(c.b)
    await(fn -> quotes(c.b) == shown end)

    save(c.b)
    await(fn -> stored(c.article) == shown end)
  end

  # The row does not come back because B typed in it. B gets the text to put
  # elsewhere, and only B.
  test "a row A removed that B changed goes, and B is shown the text", c do
    focus(c.b, 1)
    type(c.b, 1, "Two by B")

    focus(c.a, 0)
    remove(c.a, c.article, "Two")
    a_saves_then_b(c, ["One", "Three"])

    notice = c.b |> element("[data-testid=loose-rows]") |> render()
    assert notice =~ "Two by B"
    assert notice =~ "row 2"
    refute has_element?(c.a, "[data-testid=loose-rows]")

    c.b |> element("[data-testid=loose-rows] button") |> render_click()
    refute has_element?(c.b, "[data-testid=loose-rows]")
  end

  # Two empty rows are two rows, and A's save writes them both.
  test "a new quote each editor added and left empty stays, one each", c do
    focus(c.b, 0)
    type(c.b, 0, "One by B")

    focus(c.a, 0)
    add(c.a)
    add(c.b)
    type(c.b, 0, "One by B, on")

    save(c.a)
    await(fn -> stored(c.article) == ["One by B, on", "Two", "Three", nil, nil] end)
    settle(c.b)
    leave(c.b)
    await(fn -> quotes(c.b) == ["One by B, on", "Two", "Three", "", ""] end)

    save(c.b)
    await(fn -> stored(c.article) == ["One by B, on", "Two", "Three", nil, nil] end)
  end

  # C's change reached A and B while both were in the list
  test "a save keeps a change a third editor sent before it", c do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {third, _} = live_form(log_in_user(Phoenix.ConnTest.build_conn(), other), c.path, "article_form")

    focus(c.b, 1)
    focus(c.a, 0)
    type(c.a, 0, "One by A")
    leave(c.a)
    await(fn -> quotes(third) == ["One by A", "Two", "Three"] end)

    focus(c.a, 0)
    focus(third, 2)
    type(third, 2, "Three by C")
    leave(third)
    settle(c.a)
    settle(c.b)

    a_saves_then_b(c, ["One by A", "Two", "Three by C"])
  end

  # C adds a row while B is in the list; A, elsewhere, takes it and saves
  # it. The row keeps the id A's save gave it, and no form shows it twice.
  test "a form takes a row a third editor added that the save wrote, once", c do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {third, _} = live_form(log_in_user(Phoenix.ConnTest.build_conn(), other), c.path, "article_form")
    four = ["One", "Two", "Three", "Four by C"]

    focus(c.b, 1)
    add(third)
    focus(third, 3)
    type(third, 3, "Four by C")
    leave(third)
    await(fn -> quotes(c.a) == four end)

    c.a |> element("#article_form_form") |> render_change(put_in(params(c.a), ["article", "title"], "Title by A"))
    save(c.a)
    await(fn -> stored(c.article) == four end)
    ids = Enum.map(Repo.get!(Article, c.article.id).quotes, & &1.id)
    settle(c.b)
    leave(c.b)
    await(fn -> quotes(c.b) == four end)

    c.b |> element("#article_form_form") |> render_change(put_in(params(c.b), ["article", "title"], "Title by B"))
    save(c.b)
    await(fn -> Repo.get!(Article, c.article.id).title == "Title by B" end)
    assert stored(c.article) == four
    assert Enum.map(Repo.get!(Article, c.article.id).quotes, & &1.id) == ids
    settle(third)
    assert quotes(third) == four
  end

  # B's tab went and came back: its browser's recovered form reaches the
  # new tab before the others' reply to it, so the quote B only received
  # is in what B recovered. B types in another quote while A changes it.
  test "a quote B only received before a reconnect takes A's saved text", c do
    focus(c.a, 0)
    type(c.a, 0, "One by A")
    leave(c.a)
    await(fn -> quotes(c.b) == ["One by A", "Two", "Three"] end)

    recovered = c.b |> render() |> form_params("#article_form_form") |> Map.put("_target", ["image_editor_upload"])
    kill_live(c.b)
    :sys.suspend(c.a.pid)
    {b, _} = live_form(c.b_conn, c.path, "article_form")
    b |> form_of() |> render_hook("recover_form", recovered)
    :sys.resume(c.a.pid)
    settle(c.a)
    settle(b)

    focus(b, 1)
    type(b, 1, "Two by B")
    focus(c.a, 0)
    type(c.a, 0, "One by A, on")
    leave(c.a)
    a_saves_then_b(%{c | b: b}, ["One by A, on", "Two by B", "Three"])
  end
end

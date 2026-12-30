defmodule BrandoAdmin.EmbedRowSyncTest do
  # Two editors in an article's embeds_many rows (`quotes`, a rich text per
  # row), through real LiveViews: inline on the `rich_quotes` form, as a
  # listing on `quote_listing`. A row one editor adds, inserts, removes or
  # moves reaches the other editor at the click, as the whole relation
  # (#3757, #3805). Synchronous, as EntryFieldSyncTest: both editors'
  # Presence lookups outlive an async test's sandbox.
  use Brando.LiveCase

  import Brando.EditSessionEditors, only: [await: 1]

  alias Brando.SyncTest
  alias Brando.Test.FormRows

  @rows ["<p>Første</p>", "<p>Andre</p>", "<p>Tredje</p>"]

  setup %{current_user: me} do
    {:ok, article} =
      SyncTest.create_article(
        %{
          title: "Sitater",
          slug: "sitater",
          language: "no",
          status: "published",
          quotes: Enum.map(@rows, &%{text: &1})
        },
        me
      )

    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    %{article: article, other_conn: log_in_user(Phoenix.ConnTest.build_conn(), other)}
  end

  defp open(conn, article, form) do
    {view, _html} = live_form(conn, "/admin/articles/update/#{article.id}/#{form}", "article_form")
    view
  end

  defp editors(%{conn: conn, article: article, other_conn: other_conn}, form),
    do: {open(conn, article, form), open(other_conn, article, form)}

  defp form(view), do: with_target(view, cid_of(view, "#article_form-el"))

  defp params(view), do: view |> render() |> form_params("#article_form_form")

  defp quotes(view), do: for(row <- FormRows.rows(params(view)["article"], "quotes"), do: row["text"])

  defp form_assigns(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
      _ -> nil
    end)
  end

  # Rows are named by their place on the page
  defp type(view, path, value) do
    event = FormRows.change(params(view), ["article" | path], value)
    view |> element("#article_form_form") |> render_change(event)
  end

  defp add_row(view), do: view |> element(".add-entry-button") |> render_click()

  defp insert_row(view, index), do: view |> element("#article_quotes_#{index}-entry .subform-insert") |> render_click()

  defp remove_row(view, index),
    do: view |> form() |> render_hook("validate", FormRows.remove(params(view), ["article", "quotes"], index))

  defp reorder(view, order),
    do: view |> form() |> render_hook("validate", FormRows.reorder(params(view), ["article", "quotes"], order))

  for form <- ["rich_quotes", "quote_listing"] do
    describe "on #{form}, a row the other editor" do
      @describetag form: form

      test "adds reaches this editor at the click", %{form: form} = c do
        {a, b} = editors(c, form)

        add_row(a)
        assert length(quotes(a)) == 4
        await(fn -> length(quotes(b)) == 4 end)
        assert Enum.take(quotes(b), 3) == @rows
      end

      test "removes reaches this editor at the click", %{form: form} = c do
        {a, b} = editors(c, form)
        assert quotes(b) == @rows

        remove_row(a, 1)
        assert quotes(a) == ["<p>Første</p>", "<p>Tredje</p>"]
        await(fn -> quotes(b) == ["<p>Første</p>", "<p>Tredje</p>"] end)
        assert Process.alive?(b.pid)
      end

      test "moves reaches this editor at the click", %{form: form} = c do
        {a, b} = editors(c, form)

        reorder(a, [2, 0, 1])
        assert quotes(a) == ["<p>Tredje</p>", "<p>Første</p>", "<p>Andre</p>"]
        await(fn -> quotes(b) == ["<p>Tredje</p>", "<p>Første</p>", "<p>Andre</p>"] end)
      end
    end
  end

  # Removing the added row gives the rows B's browser showed before A added
  # it, and it is B's removal, not B's browser lagging behind
  test "a row the other editor added can be removed by this editor", c do
    {a, b} = editors(c, "rich_quotes")

    add_row(a)
    await(fn -> length(quotes(b)) == 4 end)

    remove_row(b, 3)
    assert quotes(b) == @rows
    await(fn -> quotes(a) == @rows end)
  end

  # The same for a move: moving back rows the other editor moved
  test "rows the other editor moved can be moved back by this editor", c do
    {a, b} = editors(c, "rich_quotes")

    reorder(a, [2, 0, 1])
    await(fn -> quotes(b) == ["<p>Tredje</p>", "<p>Første</p>", "<p>Andre</p>"] end)

    reorder(b, [1, 2, 0])
    assert quotes(b) == @rows
    await(fn -> quotes(a) == @rows end)
  end

  test "a row the other editor inserts reaches this editor at the click", c do
    {a, b} = editors(c, "rich_quotes")

    insert_row(a, 1)
    assert [_, nil, _, _] = quotes(a) |> Enum.map(&blank_to_nil/1)
    await(fn -> length(quotes(b)) == 4 end)
    assert ["<p>Første</p>", blank, "<p>Andre</p>", "<p>Tredje</p>"] = quotes(b)
    assert blank_to_nil(blank) == nil
  end

  # Refused text stays with its author, and keeps nothing else back (#3790)
  test "a row added beside a refused one arrives, without the refused text", c do
    {a, b} = editors(c, "rich_quotes")
    refused = ~s{<p><a href="javascript:alert(1)">link</a></p>}

    type(a, ["quotes", "1", "text"], refused)
    add_row(a)
    assert Enum.at(quotes(a), 1) == refused
    assert Brando.RichText.refused?(form_assigns(a).form.source, :quotes)

    await(fn -> length(quotes(b)) == 4 end)
    assert Enum.take(quotes(b), 3) == @rows

    type(a, ["quotes", "1", "text"], "<p>Rettet</p>")
    await(fn -> Enum.at(quotes(b), 1) == "<p>Rettet</p>" end)
  end

  # Each form numbers its rows itself: the one moved first here is 2 in this
  # form, and 0 in one that opens it once that is saved
  test "a field an editor is in is marked in the same row for one who opened the entry later", c do
    a = open(c.conn, c.article, "rich_quotes")
    reorder(a, [2, 0, 1])
    push_save(a, "article_form", %{"stay" => true})
    assert_push_event(a, "b:submit", %{token: token})
    push_save(a, "article_form", %{"token" => token})
    b = open(c.other_conn, c.article, "rich_quotes")
    assert Enum.at(quotes(b), 0) == "<p>Tredje</p>"

    focus = fn view, number ->
      view |> form() |> render_hook("focus", %{"field" => "article[quotes][#{number}][text]"})
    end

    for {from, number, to, there} <- [{a, 2, b, 0}, {b, 1, a, 0}] do
      focus.(from, number)

      [row] =
        to |> render() |> Floki.parse_document!() |> Floki.attribute("#article_quotes_#{there}-entry", "data-row-name")

      field = "article[quotes][#{row}][text]"
      assert_push_event(to, "b:set_active_field", %{field: ^field})
    end
  end

  # The rows left are 1 and 2 in the names of their inputs, and the new one is
  # the third
  test "a row a view beside the form adds gets the focus, after another was removed", c do
    a = open(c.conn, c.article, "rich_quotes")
    remove_row(a, 0)

    Phoenix.LiveView.send_update(a.pid, BrandoAdmin.Components.Form,
      id: "article_form",
      event: "append_embed",
      field: :quotes,
      attrs: %{text: "<p>Ny</p>"},
      focus: :text
    )

    assert_push_event(a, "b:scroll_to", %{selector: selector})
    assert a |> render() |> Floki.parse_document!() |> Floki.attribute(selector, "value") == ["<p>Ny</p>"]
  end

  # The editor is in a row while the list changes above and below it
  for op <- [:add, :insert, :remove, :move] do
    @tag op: op
    test "an editor typing in a row keeps the row and their text when the other editor's #{op} arrives", c do
      {a, b} = editors(c, "rich_quotes")
      b |> form() |> render_hook("focus", %{"field" => "article[quotes][1][text]"})
      type(b, ["quotes", "1", "text"], "<p>Andre, B</p>")
      await(fn -> Enum.at(quotes(a), 1) == "<p>Andre, B</p>" end)

      {index, rows} =
        case c.op do
          :add -> {1, ["<p>Første</p>", "<p>Andre, B</p>", "<p>Tredje</p>", ""]}
          :insert -> {2, ["", "<p>Første</p>", "<p>Andre, B</p>", "<p>Tredje</p>"]}
          :remove -> {0, ["<p>Andre, B</p>", "<p>Tredje</p>"]}
          :move -> {2, ["<p>Tredje</p>", "<p>Første</p>", "<p>Andre, B</p>"]}
        end

      case c.op do
        :add -> add_row(a)
        :insert -> insert_row(a, 0)
        :remove -> remove_row(a, 0)
        :move -> reorder(a, [2, 0, 1])
      end

      for editor <- [a, b], do: await(fn -> quotes(editor) == rows end)
      # The input they are in has the name it had, and what they type next is in it
      assert form_assigns(b).focused_field == "article[quotes][1][text]"
      type(b, ["quotes", to_string(index), "text"], "<p>Andre, B igjen</p>")
      for editor <- [a, b], do: await(fn -> Enum.at(quotes(editor), index) == "<p>Andre, B igjen</p>" end)
    end
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value
end

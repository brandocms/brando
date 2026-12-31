defmodule BrandoAdmin.ClosedFieldTest do
  # A block field whose edit session can't be joined takes nothing, and says so
  # (`BlockField.without_session/2`).
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.EditSessionRejoin, only: [keep_out: 1, kill_session: 1, let_in: 1, shut_out: 2]
  import Brando.TwoArticleEditors

  alias Brando.EditSession
  alias Brando.Revisions
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form
  alias Phoenix.Socket.Broadcast

  @closed "[data-testid=blocks-closed]"

  # A revision with another text than the entry has by now
  defp revised(c) do
    number = revision!(c.article, c.ann)
    type(c.b, "two", "<p>Since</p>")
    save(c.b)
    await(fn -> shown_text(c.a, "two") == "<p>Since</p>" end)
    number
  end

  # The block fields start over on its rows
  defp activate(c, number) do
    drawer(c.a, "activate_revision", %{"value" => number})
    await(fn -> shown_text(c.a, "two") == "<p>two</p>" end)
  end

  # Every query fails, as when the database is away: this test's connection has a role
  # that may read nothing
  defp without_reading(fun) do
    Repo.query!("SET ROLE pg_monitor")
    fun.()
  after
    Repo.query!("RESET ROLE")
  end

  # What the page was asked for so far
  defp drain(%{proxy: {ref, _topic, _pid}} = view) do
    receive do
      {^ref, {:push_event, "b:recovery", %{release: true}}} -> drain(view)
    after
      0 -> :ok
    end
  end

  defp closed_fields(view) do
    test = self()
    in_form(view, &tap(&1, fn assigns -> send(test, {:closed, assigns.closed_fields}) end))
    assert_receive {:closed, fields}
    fields
  end

  describe "in an article" do
    setup :two_editors

    test "a field that starts over and gets in is no longer closed", c do
      number = revised(c)
      refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed) end)
      assert closed_fields(c.a) == [:blocks]
      let_in(refusing)

      activate(c, number)
      refute has_element?(c.a, "#{@closed}, .blocks-content[inert]")
      assert closed_fields(c.a) == []
      drain(c.a)

      # The page isn't asked for everything again with each key
      type(c.a, "two", "<p>Typed</p>")
      await(fn -> unsaved(c.article, "two") == [c.ann.id] end)
      assert shown_text(c.a, "two") == "<p>Typed</p>"
      refute_push_event(c.a, "b:recovery", %{release: true}, 0)
    end

    test "a field that starts over and doesn't get in either stays closed, and gets in when it can", c do
      number = revised(c)
      refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed) end)
      activate(c, number)
      assert has_element?(c.a, @closed)
      assert closed_fields(c.a) == [:blocks]
      let_in(refusing)

      save(c.a)
      refute has_element?(c.a, @closed)
      assert closed_fields(c.a) == []
    end

    # A rejoin reads the rows again
    @tag :capture_log
    test "a field whose rows can't be read is closed, and gets in when they can", c do
      type(c.b, "two", "<p>By Bob</p>")
      type(c.a, "one", "<p>By Ann</p>")
      await(fn -> {shown_text(c.a, "two"), shown_text(c.b, "one")} == {"<p>By Bob</p>", "<p>By Ann</p>"} end)

      without_reading(fn ->
        kill_session(c.article)
        for view <- [c.a, c.b], do: await(fn -> has_element?(view, @closed) end)
      end)

      save(c.a)
      refute has_element?(c.a, @closed)
      assert [{"one", _, "<p>By Ann</p>"}, {"two", _, "<p>By Bob</p>"} | _] = stored(c.article)
    end

    test "footnotes that can't be edited say so", c do
      notes = [footnote_fields: %{title: %{blocks: :blocks, module_set: "all", enabled: true}}]
      number = revised(c)

      in_form(c.a, fn assigns ->
        update_in(assigns.form_blueprint.blocks, &for(field <- &1, do: %{field | opts: notes}))
      end)

      # The field has them from its form, and is one of footnotes as it starts over
      Phoenix.LiveView.send_update(c.a.pid, Form, id: "article_form", event: "set_block_map")
      activate(c, number)
      assert has_element?(c.a, ".footnote-storage #block-field-blocks")
      refute has_element?(c.a, @closed)

      shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed, "The footnotes can't be edited right now.") end)
      assert has_element?(c.a, ".footnote-storage > .blocks-content[inert]")
    end
  end

  # Ann's page shows what she had when the session died. Bob is back, and has saved.
  describe "in a page that is behind what a colleague has saved" do
    setup [:model, :two_editors, :behind]

    # The page offers its AI actions as it opens
    defp model(_), do: Brando.AIStub.configure()

    defp behind(c) do
      refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      for view <- [c.a, c.b], do: await(fn -> has_element?(view, @closed) end)
      let_in(refusing)
      save(c.b)
      type(c.b, "two", "<p>By Bob</p>")
      save(c.b)
      Brando.endpoint().subscribe("user:#{c.ann.id}")
      %{before: revisions(c), kept_out: keep_out(EditSession.ref_for(c.article))}
    end

    defp revisions(c), do: for(r <- elem(Revisions.list_revision_metadata(Article, c.article.id), 1), do: r.revision)

    defp ask(view, event), do: view |> with_target(cid_of(view, "#article_form-el")) |> render_hook(event, %{})

    defp refused(c) do
      settle(c.a)
      assert_receive %Broadcast{event: "toast", payload: %{level: :error, payload: message}}
      assert message =~ "The blocks can't be saved right now"
    end

    test "a revision is stored only once the field has what is there now", c do
      ask(c.a, "store_revision")
      refused(c)
      assert revisions(c) == c.before

      let_in(c.kept_out)
      ask(c.a, "store_revision")
      await(fn -> revisions(c) != c.before end)
      [number] = revisions(c) -- c.before
      {:ok, {_, {_, version}}} = Revisions.get_revision(Article, c.article.id, number)
      texts = for %{block: block} <- version.entry_blocks, do: hd(block.refs).data.data.text
      assert texts == ["<p>one</p>", "<p>By Bob</p>", "<p>three</p>"]
    end

    test "changes are reviewed only once it has", c do
      ask(c.a, "review_entry")
      refused(c)
      refute has_element?(c.a, ".entry-review")

      let_in(c.kept_out)
      ask(c.a, "review_entry")
      await(fn -> has_element?(c.a, ".entry-review") end)
    end

    test "a preview and an AI request get what it shows", c do
      test = self()

      Brando.AIStub.reply(fn prompt ->
        send(test, {:prompt, prompt})
        "Summary"
      end)

      c.a |> element("button[phx-click='run_field_action'][phx-value-action='summarize']") |> render_click()
      assert_receive {:prompt, prompt}
      assert prompt =~ "one"

      ask(c.a, "open_live_preview")
      assert_push_event(c.a, "b:live_preview", %{cache_key: key})
      on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)
      assert {:ok, _html} = Brando.LivePreview.get_cache(key)
    end
  end

  describe "on the website" do
    setup %{current_user: user} do
      put_test_env(Brando.FrontendEdit, enabled: true)
      Brando.FrontendEditFixtures.page_with_blocks(user)
    end

    test "a block that can't be edited says so", %{conn: conn, intro: intro, page: page} do
      {view, _html} = live_form(conn, "/admin/frontend-edit?uid=#{intro.uid}", "page_form")
      await_selector(view, "#base-#{intro.uid}")
      refute has_element?(view, @closed)

      shut_out(EditSession.ref_for(page), [view])
      await(fn -> has_element?(view, @closed, "The blocks can't be edited right now.") end)
      assert has_element?(view, ".is-frontend-focus > .blocks-content[inert]")
      # The wrapper would hide the notice from a screen reader
      refute has_element?(view, ".is-frontend-focus[inert]")
    end
  end
end

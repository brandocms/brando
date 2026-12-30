defmodule BrandoAdmin.ClosedFieldTest do
  # A block field whose edit session can't be joined takes nothing, and says so
  # (`BlockField.without_session/2`).
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.EditSessionRejoin, only: [kill_session: 1, let_in: 1, shut_out: 2]
  import Brando.TwoArticleEditors

  alias Brando.EditSession

  @closed "[data-testid=blocks-closed]"

  # The block fields are drawn anew
  defp activate(c, number) do
    drawer(c.a, "activate_revision", %{"value" => number})
    await(fn -> not has_element?(c.a, "#block-field-blocks") end)
    await(fn -> has_element?(c.a, "#entry_block_form-two") end)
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

    test "a field that is drawn anew and gets in is no longer closed to the form", c do
      number = revision!(c.article, c.ann)
      refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed) end)
      assert closed_fields(c.a) == [:blocks]
      let_in(refusing)

      activate(c, number)
      refute has_element?(c.a, @closed)
      assert closed_fields(c.a) == []
      drain(c.a)

      # The page isn't asked for everything again with each key
      type(c.a, "two", "<p>Typed</p>")
      await(fn -> unsaved(c.article, "two") == [c.ann.id] end)
      assert shown_text(c.a, "two") == "<p>Typed</p>"
      refute_push_event(c.a, "b:recovery", %{release: true}, 0)
    end

    test "a field that is drawn anew and doesn't get in either is closed once", c do
      number = revision!(c.article, c.ann)
      refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed) end)
      activate(c, number)
      await(fn -> has_element?(c.a, @closed) end)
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
      number = revision!(c.article, c.ann)

      in_form(c.a, fn assigns ->
        update_in(assigns.form_blueprint.blocks, &for(field <- &1, do: %{field | opts: notes}))
      end)

      activate(c, number)
      assert has_element?(c.a, ".footnote-storage #block-field-blocks")
      refute has_element?(c.a, @closed)

      shut_out(EditSession.ref_for(c.article), [c.a, c.b])
      await(fn -> has_element?(c.a, @closed, "The footnotes can't be edited right now.") end)
      assert has_element?(c.a, ".footnote-storage > .blocks-content[inert]")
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

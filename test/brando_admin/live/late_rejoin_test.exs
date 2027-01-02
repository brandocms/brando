defmodule BrandoAdmin.LateRejoinTest do
  # A block field that is without its session for a while holds everybody's
  # unsaved work from when that died. The others go on in a new one meanwhile.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.EditSessionRejoin
  import Brando.Test.EditSessionFlushes, only: [edits: 1, flush_all: 0, stored_drafts: 1]
  import Brando.TransformerForms, only: [form_assigns: 2]
  import Brando.TwoArticleEditors
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Module
  alias Brando.EditSession

  setup :two_editors

  # Bob's text and Ann's are unsaved, and seen by both, when the session dies
  defp unsaved_by_both(c) do
    type(c.b, "two", "<p>Bob's first</p>")
    type(c.a, "one", "<p>Ann's</p>")
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "one") == "<p>Ann's</p>" end)
    await(fn -> shown_text(c.a, "two") == "<p>Bob's first</p>" end)
  end

  defp close_both(c) do
    refusing = shut_out(EditSession.ref_for(c.article), [c.a, c.b])
    for view <- [c.a, c.b], do: await(fn -> has_element?(view, "[data-testid=blocks-closed]") end)
    # The form tries to get in by itself, and can do so after its field. In vain, it asks
    # its page for what that holds.
    for view <- [c.a, c.b], do: assert_push_event(view, "b:recovery", %{release: true}, 5_000)
    let_in(refusing)
  end

  # Bob goes, and the session with him: by itself, unless Ann's form is in it
  defp leave_alone(c) do
    session = EditSession.whereis(EditSession.ref_for(c.article))
    monitor = Process.monitor(session)
    GenServer.stop(c.b.pid)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}
  end

  # A save that finds the field closed, and can't get it in either
  defp try_in_vain(c) do
    kept_out = keep_out(EditSession.ref_for(c.article))
    push_save(c.a, "article_form", %{"stay" => true})
    settle(c.a)
    refute_push_event(c.a, "b:submit", %{}, 0)
    let_in(kept_out)
  end

  # A block Bob adds, seen by both
  defp blocks_added(c) do
    blocks(c.b, event: "insert_block", sequence: 0, module_id: c.text_module.id)
    await(fn -> new_blocks(c) != [] end)
    [new] = new_blocks(c)
    await(fn -> has_element?(c.a, "#entry_block_form-#{new}") end)
    new
  end

  defp new_blocks(c), do: state(c.article).order -- ["one", "two", "three"]

  defp texts(article), do: for({uid, _description, text} <- stored(article), into: %{}, do: {uid, text})

  test "a closed field that gets in later leaves what a colleague has written since", c do
    unsaved_by_both(c)
    close_both(c)

    save(c.b)
    assert %{"two" => "<p>Bob's first</p>"} = texts(c.article)
    type(c.b, "two", "<p>Bob's second</p>")
    save(c.b)
    type(c.b, "three", "<p>Bob's third</p>")

    save(c.a)

    assert %{"one" => "<p>Ann's</p>", "two" => "<p>Bob's second</p>"} = texts(c.article)
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "two") == "<p>Bob's second</p>" end)
    await(fn -> shown_text(c.a, "three") == "<p>Bob's third</p>" end)
  end

  test "a closed field that gets in once the others are done leaves what they saved", c do
    unsaved_by_both(c)
    close_both(c)

    save(c.b)
    type(c.b, "two", "<p>Bob's second</p>")
    save(c.b)
    leave_alone(c)

    save(c.a)

    assert %{"one" => "<p>Ann's</p>", "two" => "<p>Bob's second</p>"} = texts(c.article)
    await(fn -> shown_text(c.a, "two") == "<p>Bob's second</p>" end)
  end

  test "a closed field that gets in later leaves what a colleague has saved over its own editor's text", c do
    unsaved_by_both(c)
    close_both(c)

    save(c.b)
    assert %{"one" => "<p>Ann's</p>"} = texts(c.article)
    type(c.b, "one", "<p>Ann's, by Bob</p>")
    save(c.b)
    save(c.a)

    assert %{"one" => "<p>Ann's, by Bob</p>"} = texts(c.article)
    await(fn -> shown_text(c.a, "one") == "<p>Ann's, by Bob</p>" end)
  end

  test "a form whose session dies never hears that nothing is unsaved while it has unsaved blocks", c do
    type(c.a, "one", "<p>Ann's</p>")
    flush_all()
    settle(c.a)
    me = self()

    :sys.install(
      c.a.pid,
      {fn
         told, {:in, {:edit_text, _session, {:recovery, %{status: :stored, unsaved?: unsaved?}}}}, _state ->
           send(me, {:unsaved?, unsaved?})
           told

         told, _event, _state ->
           told
       end, nil}
    )

    kill_session(c.article)
    assert_receive {:unsaved?, true}
    flush_all()
    settle(c.a)
    refute_received {:unsaved?, false}
    refute has_element?(c.a, "[data-testid=draft-status]", "No unsaved changes")
  end

  test "a try that fails after a save makes no difference once the others are done", c do
    unsaved_by_both(c)
    close_both(c)
    save(c.b)
    type(c.b, "two", "<p>Bob's second</p>")
    save(c.b)
    leave_alone(c)

    try_in_vain(c)
    save(c.a)

    assert %{"one" => "<p>Ann's</p>", "two" => "<p>Bob's second</p>"} = texts(c.article)
    await(fn -> shown_text(c.a, "two") == "<p>Bob's second</p>" end)
  end

  test "a try that fails after a save makes no difference to the others' session", c do
    unsaved_by_both(c)
    close_both(c)
    save(c.b)
    for uid <- ["one", "two"], do: type(c.b, uid, "<p>Bob's second</p>")
    save(c.b)

    try_in_vain(c)
    save(c.a)

    assert %{"one" => "<p>Bob's second</p>", "two" => "<p>Bob's second</p>"} = texts(c.article)
    for uid <- ["one", "two"], do: await(fn -> shown_text(c.a, uid) == "<p>Bob's second</p>" end)
  end

  test "an editor whose page is late to the new session leaves what a colleague has written since", c do
    unsaved_by_both(c)
    hold(c.a)
    kill_session(c.article)
    await_joined(c.b, c.article)
    type(c.b, "two", "<p>Bob's second</p>")

    release(c.a)
    await_joined(c.a, c.article)

    for view <- [c.a, c.b] do
      await(fn -> {shown_text(view, "one"), shown_text(view, "two")} == {"<p>Ann's</p>", "<p>Bob's second</p>"} end)
    end

    assert {unsaved(c.article, "one"), unsaved(c.article, "two")} == {[c.ann.id], [c.bob.id]}
  end

  test "what an editor did in a colleague's new block comes along, and what the colleague did since stays", c do
    new = blocks_added(c)
    type(c.a, new, "<p>Ann in Bob's</p>")
    await(fn -> shown_text(c.b, new) == "<p>Ann in Bob's</p>" end)
    hold(c.a)
    kill_session(c.article)
    await_joined(c.b, c.article)
    type(c.b, new, "<p>Bob again</p>")

    release(c.a)
    await_joined(c.a, c.article)
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, new) == "<p>Bob again</p>" end)
    assert new_blocks(c) == [new]
  end

  test "a block a colleague deletes and gets back stays, whoever is late", c do
    blocks(c.b, event: "delete_block", uid: "three")
    await(fn -> not has_element?(c.a, "#entry_block_form-three") end)
    hold(c.a)
    kill_session(c.article)
    await_joined(c.b, c.article)
    c.b |> element(".block-bin-undo") |> render_click()
    await(fn -> has_element?(c.b, "#entry_block_form-three") end)

    release(c.a)
    await_joined(c.a, c.article)
    await(fn -> has_element?(c.a, "#entry_block_form-three") end)
    assert has_element?(c.b, "#entry_block_form-three")
    assert state(c.article).deleted == []
  end

  # Bob's page is back in a new session, and does `fun` there before Ann's is
  defp late(c, fun) do
    hold(c.a)
    kill_session(c.article)
    await_joined(c.b, c.article)
    fun.()
    release(c.a)
    await_joined(c.a, c.article)
    settle(c.a)
  end

  defp shown(c, fun, value), do: for(view <- [c.a, c.b], do: await(fn -> fun.(view) == value end))

  defp offered(view) do
    view |> element("[data-testid=typed-over] button[data-action=compare]") |> render_click()
    view |> element("[data-testid=draft-panel]") |> render()
  end

  defp offered?(view), do: has_element?(view, "[data-testid=typed-over]")

  # It is asked about only where a colleague's is in its place
  test "what was in a block that is gone is no question when it is stored at the second try", c do
    edits = [{["blocks", "blocks", "gone"], %{"fields" => []}, %{}}]
    Repo.query!("SET ROLE pg_read_all_data")

    Phoenix.LiveView.send_update(c.a.pid, BrandoAdmin.Components.Form,
      id: "article_form",
      event: "late_work",
      edits: edits,
      titles: %{},
      over?: false
    )

    settle(c.a)
    Repo.query!("RESET ROLE")
    assert form_assigns(c.a, "article_form").draft.status == :error

    type(c.a, "one", "<p>Ann's</p>")
    flush_all()
    await(fn -> form_assigns(c.a, "article_form").draft.late == [] end)
    drafts = for draft <- stored_drafts(c.ann), is_map_key(edits(draft), ["blocks", "blocks", "gone"]), do: draft
    assert [%{payload: %{"apart" => true} = payload}] = drafts
    refute payload["over"]
  end

  describe "what a colleague has done since and not saved" do
    test "in an editor's own text stays, and theirs is on offer", c do
      unsaved_by_both(c)
      describe(c.a, "one", "Described by Ann")
      shown(c, &description(&1, "one"), "Described by Ann")
      late(c, fn -> type(c.b, "one", "<p>Typed over by Bob</p>") end)

      shown(c, &shown_text(&1, "one"), "<p>Typed over by Bob</p>")
      shown(c, &description(&1, "one"), "Described by Ann")
      assert unsaved(c.article, "one") == Enum.sort([c.ann.id, c.bob.id])

      # The text alone: the description is there
      assert c.a |> element("[data-testid=typed-over] a") |> render() =~ ">Text › Body<"
      assert offered(c.a) =~ "Ann&#39;s"
      refute offered?(c.b)

      c.a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      shown(c, &shown_text(&1, "one"), "<p>Ann's</p>")
      flush_all()
      await(fn -> not offered?(c.a) end)
    end

    test "in a new block of an editor's stays, and their text is on offer", c do
      blocks(c.a, event: "insert_block", sequence: 0, module_id: c.text_module.id)
      await(fn -> new_blocks(c) != [] end)
      [new] = new_blocks(c)
      type(c.a, new, "<p>Ann's</p>")
      shown(c, &shown_text(&1, new), "<p>Ann's</p>")
      late(c, fn -> type(c.b, new, "<p>Typed over by Bob</p>") end)

      shown(c, &shown_text(&1, new), "<p>Typed over by Bob</p>")
      assert new_blocks(c) == [new]
      assert offered(c.a) =~ "Ann&#39;s"
    end

    test "to the order of the blocks stays", c do
      blocks(c.a, event: "move_block", uid: "three", by: -1)
      shown_order = fn -> state(c.article).order end
      await(fn -> shown_order.() == ~w(one three two) end)
      settle(c.b)
      late(c, fn -> blocks(c.b, event: "move_block", uid: "three", by: -1) && settle(c.b) end)

      assert shown_order.() == ~w(three one two)
      assert unsaved(c.article, "three") == [c.bob.id]
      assert offered?(c.a)
    end

    test "to a block an editor has written in stays: it is gone, and they can put it back", c do
      unsaved_by_both(c)
      late(c, fn -> blocks(c.b, event: "delete_block", uid: "one") && settle(c.b) end)

      assert state(c.article).order == ~w(two three)
      refute offered?(c.a)
      save(c.b)
      flush_all()
      await(fn -> has_element?(c.a, "[data-testid=taken-out]") end)
      c.a |> element("[data-testid=taken-out] button", "Put it back") |> render_click()
      await(fn -> length(state(c.article).order) == 3 end)
      [back, "two", "three"] = state(c.article).order
      shown(c, &shown_text(&1, back), "<p>Ann's</p>")
      await(fn -> not has_element?(c.a, "[data-testid=taken-out]") end)
      flush_all()
      settle(c.a)
      refute offered?(c.a)
    end

    test "stays where an editor had typed the last before the session heard of it", c do
      hold_session(c.article)
      type(c.a, "one", "<p>Ann's</p>")

      late(c, fn ->
        type(c.b, "one", "<p>Bob's</p>")
        describe(c.b, "one", "Described by Bob")
      end)

      shown(c, &shown_text(&1, "one"), "<p>Bob's</p>")
      shown(c, &description(&1, "one"), "Described by Bob")
      assert offered(c.a) =~ "Ann&#39;s"
    end
  end

  # A page that lost its connection, whose own process is gone
  for saved? <- [false, true] do
    test "what is typed offline in a block leaves what a colleague typed there meanwhile, saved #{saved?}", c do
      describe(c.b, "two", "Described by Bob")
      await(fn -> description(c.a, "two") == "Described by Bob" end)
      html = render(c.a)
      kill_live(c.a)
      describe(c.b, "one", "By Bob, meanwhile")
      if unquote(saved?), do: save(c.b)
      settle(c.b)

      a = open(c.conn, c.article)
      typed = &typed_in_block(html, &1, "blocks", ["entry_block", "block", "description"], "Offline", was: &2)
      page_returns(a, html, "article_form", [typed.("one", ""), typed.("two", "Described by Bob"), typed.("three", "")])
      settle(a)

      for view <- [a, c.b],
          {uid, text} <- [{"one", "By Bob, meanwhile"}, {"two", "Offline"}, {"three", "Offline"}],
          do: await(fn -> description(view, uid) == text end)

      a |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
      for view <- [a, c.b], do: await(fn -> description(view, "one") == "Offline" end)
    end
  end

  test "a closed field that is the first one back brings what the others had unsaved", c do
    unsaved_by_both(c)
    close_both(c)
    save(c.a)

    assert %{"one" => "<p>Ann's</p>", "two" => "<p>Bob's first</p>"} = texts(c.article)
  end

  # A page brings nobody's work when it only follows, or is opened just then. Bob has
  # left, so his is in Ann's page alone.
  for first <- [:viewer, :editor] do
    test "a #{first}'s page that is there first doesn't keep the others' work out", c do
      unsaved_by_both(c)
      user = Brando.Test.Users.insert_user(role: unquote(if first == :viewer, do: :user, else: :superuser))
      conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
      viewer = if unquote(first) == :viewer, do: open(conn, c.article)
      GenServer.stop(c.b.pid)
      hold(c.a)
      kill_session(c.article)
      other = viewer || open(conn, c.article)
      # The form joins first, and its blocks after it
      session = await_joined(other, c.article)
      await(fn -> match?({:ok, _}, EditSession.fetch(session, :blocks)) end)
      assert unsaved(c.article, "two") == []

      release(c.a)
      await_joined(c.a, c.article)

      for view <- [other, c.a],
          {uid, text} <- [{"one", "<p>Ann's</p>"}, {"two", "<p>Bob's first</p>"}],
          do: await(fn -> shown_text(view, uid) == text end)

      assert {unsaved(c.article, "one"), unsaved(c.article, "two")} == {[c.ann.id], [c.bob.id]}
    end
  end

  # What a row has beside it, a module or a picture, is no save of the row
  test "a module that is saved while a field is closed doesn't cost it the others' work", c do
    # rows as the form reads them back after its own save
    type(c.a, "three", "<p>Saved</p>")
    save(c.a)
    unsaved_by_both(c)
    close_both(c)
    GenServer.stop(c.b.pid)
    {1, _} = Repo.update_all(from(m in Module, where: m.id == ^c.text_module.id), set: [class: "changed"])
    save(c.a)

    assert %{"one" => "<p>Ann's</p>", "two" => "<p>Bob's first</p>"} = texts(c.article)
  end

  # A session that begins has nothing: the first one back brings everybody's
  test "the first one back brings what the others had unsaved", c do
    unsaved_by_both(c)
    leave_alone(c)
    await_joined(c.a, c.article)

    assert shown_text(c.a, "two") == "<p>Bob's first</p>"
    assert {unsaved(c.article, "one"), unsaved(c.article, "two")} == {[c.ann.id], [c.bob.id]}
  end
end

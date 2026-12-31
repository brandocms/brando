defmodule BrandoAdmin.CreationSessionTest do
  # A new entry is edited in a session of its own, its blocks too: they outlive
  # the page's connection, keep their author, and go to the entry's session with
  # the first save.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors
  import Brando.TwoArticleEditors, only: [in_form: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1, flush_all: 0, stored_edits: 1]

  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops

  @blocks "page_form-blocks-blocks"

  setup %{conn: conn, current_user: user} do
    header =
      Fixtures.module!(user, "Header", "{% ref refs.h1 %}",
        refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header", level: 1}})]
      )

    a = create(conn)
    a |> form("#page_form_form", %{"page" => %{"title" => "New page", "uri" => "new-page"}}) |> render_change()
    [one, two] = for n <- 0..1, do: insert(a, header, n)
    type(a, one, "One")
    type(a, two, "Two")
    {:ok, a: a, header: header, one: one, two: two}
  end

  defp create(conn) do
    {view, _html} = live_form(conn, "/admin/pages/create")
    view
  end

  defp insert(view, module, at) do
    before = uids(view)

    Phoenix.LiveView.send_update(view.pid, BlockField,
      id: @blocks,
      event: "insert_block",
      sequence: at,
      module_id: module.id
    )

    await(fn -> length(uids(view)) > length(before) end)
    [uid] = uids(view) -- before
    uid
  end

  defp uids(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  defp form_assigns(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns
      _ -> nil
    end)
  end

  # How long the session waits for somebody to come back
  defp grace(pid, ms), do: :sys.replace_state(pid, &%{&1 | grace_ms: ms})

  defp session(view), do: EditSession.ref(Page, form_assigns(view).private_session)

  defp state(ref) do
    {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(ref), :blocks)
    state
  end

  defp save(view) do
    push_save(view, "page_form", %{"stay" => true}, &put_in(&1, ["page", "status"], "draft"))
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token}, &put_in(&1, ["page", "status"], "draft"))
    "/admin/pages/update/" <> id = assert_patch(view)
    settle(view)
    Repo.get!(Page, id)
  end

  defp saved(page), do: Enum.map(rows(page), &{&1.block.uid, hd(&1.block.refs).data.data.text})

  test "its blocks are in the creation's session, by the editor who made them", c do
    state = state(session(c.a))
    assert state.order == [c.one, c.two]
    for uid <- state.order, do: assert(state |> Ops.marks(uid) |> Authors.accounts() == MapSet.new([c.current_user.id]))
    assert [%{form: :default}] = Ops.marks(state, c.one).inserted
  end

  test "a page that reconnects gets its blocks back, with what it had not sent", c do
    page = render(c.a)
    ref = session(c.a)
    # Somebody in it, for the grace the session has no time to give in tests
    {:ok, _, _, _} = EditSession.join_text(ref, read_only: true)
    kill_live(c.a)

    b = create(c.conn)
    assert uids(b) == []
    # typed as the connection dropped
    page_returns(b, page, "page_form", [typed_in_block(page, c.two, "blocks", text_path(), "Two, unsent")])
    assert uids(b) == [c.one, c.two]
    assert session(b).key == ref.key
    assert {shown_text(b, c.one), shown_text(b, c.two)} == {"One", "Two, unsent"}

    assert saved(save(b)) == [{c.one, "One"}, {c.two, "Two, unsent"}]
  end

  test "a page that is back before its session ends isn't offered what it goes on with, and loses none of it", c do
    page = render(c.a)
    flush_all()
    held = stored_edits(c.current_user)
    assert is_map_key(held, ["title"]) and is_map_key(held, ["blocks", "blocks", c.two])
    pid = c.a |> session() |> EditSession.whereis()
    grace(pid, 30_000)
    kill_live(c.a)

    # The page opens as any new one does, before it says which it was
    b = create(c.conn)
    [%{id: id}] = drafts(c.current_user)
    assert has_element?(b, "[data-testid=draft-notice]")
    page_returns(b, page, "page_form")
    grace(pid, 0)
    assert EditSession.whereis(session(b)) == pid
    refute has_element?(b, "[data-testid=draft-notice]")
    refute has_element?(b, ".draft-save-history")

    # A click on it that was on its way
    for event <- ~w(draft_restore draft_discard),
        do: b |> with_target(cid_of(b, "#page_form-el")) |> render_hook(event, %{"id" => id})

    type(b, c.two, "Two, after")
    flush_all()
    assert Map.keys(stored_edits(c.current_user)) == Map.keys(held)

    monitor = Process.monitor(pid)
    kill_live(b)
    assert_receive {:DOWN, ^monitor, _, _, _}
    view = create(c.conn)
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> uids(view) == [c.one, c.two] end)
    assert {shown_text(view, c.one), shown_text(view, c.two)} == {"One", "Two, after"}
    assert form_params(render(view), "#page_form_form")["page"]["title"] == "New page"
  end

  test "another tab with a new entry isn't offered what this one is writing", c do
    flush_all()
    b = create(c.conn)
    refute has_element?(b, "[data-testid=draft-notice]")
    refute has_element?(b, ".draft-save-history")
  end

  # Its tab was asleep when the other one opened, and is awake again
  test "work another tab was offered can't be taken or discarded there once its own tab goes on with it", c do
    page = render(c.a)
    flush_all()
    pid = c.a |> session() |> EditSession.whereis()
    grace(pid, 30_000)
    kill_live(c.a)
    other = create(c.conn)
    [%{id: id}] = drafts(c.current_user)
    assert has_element?(other, "[data-testid=draft-notice]")
    held = stored_edits(c.current_user)

    a = create(c.conn)
    page_returns(a, page, "page_form")
    grace(pid, 0)

    for event <- ~w(draft_restore draft_discard) do
      other |> with_target(cid_of(other, "#page_form-el")) |> render_hook(event, %{"id" => id})
      settle(other)
      assert uids(other) == []
      refute has_element?(other, "[data-testid=draft-notice]")
    end

    type(a, c.one, "One, after")
    flush_all()
    assert [%{id: ^id} = draft] = drafts(c.current_user)
    assert draft |> edits() |> Map.keys() == Map.keys(held)
  end

  # The other tab took the draft while this one slept, and works on it
  test "a page that is back leaves the draft its work went on in to the tab that has it", c do
    page = render(c.a)
    flush_all()
    ended = c.a |> session() |> EditSession.whereis() |> Process.monitor()
    kill_live(c.a)
    assert_receive {:DOWN, ^ended, _, _, _}
    b = create(c.conn)
    b |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    b |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> uids(b) == [c.one, c.two] end)
    flush_all()

    a = create(c.conn)
    page_returns(a, page, "page_form", [typed_input("page[meta_title]", "Typed asleep")])
    assert uids(a) == []
    type(b, c.one, "One, in the other tab")
    flush_all()

    assert [%{"meta_title" => "Typed asleep"}, %{} = theirs] =
             for(draft <- drafts(c.current_user), do: draft |> edits() |> Map.values() |> Enum.reduce(&Map.merge/2))
             |> Enum.sort_by(&map_size/1)

    assert %{"title" => "New page", "uri" => "new-page"} = theirs
    assert inspect(theirs) =~ "One, in the other tab"
  end

  test "a page whose draft was discarded elsewhere has what it typed since when it is back", c do
    flush_all()
    [draft] = Drafts.offers(Drafts.identity(Page, nil, c.current_user.id)).drafts
    :ok = Drafts.discard(draft)
    c.a |> form("#page_form_form", %{"page" => %{"meta_title" => "Since"}}) |> render_change()
    flush_all()
    assert stored_edits(c.current_user) == %{["meta_title"] => %{"meta_title" => "Since"}}

    page = settle(c.a)
    kill_live(c.a)
    b = create(c.conn)
    page_returns(b, page, "page_form")
    assert %{"meta_title" => "Since", "title" => ""} = form_params(render(b), "#page_form_form")["page"]
  end

  # Pasted from a PDF. PostgreSQL has no place for it, in a draft or an entry
  test "a null character in what is typed goes, and the rest is stored and saved", c do
    c.a |> form("#page_form_form", %{"page" => %{"title" => "Pas\0ted"}}) |> render_change()
    type(c.a, c.one, "O\0ne")
    page = render(c.a)
    hand_typing(c.a, "page_form", [typed_in_block(page, c.two, "blocks", text_path(), "T\0wo")])
    flush_all()
    assert %{["title"] => %{"title" => "Pasted"}} = stored = stored_edits(c.current_user)
    assert inspect(stored[["blocks", "blocks", c.two]]) =~ ~s("Two")
    page = save(c.a)
    assert {page.title, saved(page)} == {"Pasted", [{c.one, "One"}, {c.two, "Two"}]}
  end

  test "a page that reconnects after the session is gone has its blocks in a new one", c do
    page = render(c.a)
    ref = session(c.a)
    pid = EditSession.whereis(ref)
    flush_all()
    kill_live(c.a)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}

    b = create(c.conn)
    page_returns(b, page, "page_form", [typed_in_block(page, c.two, "blocks", text_path(), "Two, unsent")])
    await(fn -> uids(b) == [c.one, c.two] end)
    settle(b)
    assert state(ref).order == [c.one, c.two]
    assert shown_text(b, c.two) == "Two, unsent"
    refute has_element?(b, "[data-testid=draft-notice]")
    assert saved(save(b)) == [{c.one, "One"}, {c.two, "Two, unsent"}]
    await(fn -> flush_all() == :ok and stored_edits(c.current_user) == %{} end)
  end

  test "saving and closing leaves nothing unsaved", c do
    flush_all()
    assert stored_edits(c.current_user) != %{}
    push_save(c.a, "page_form", %{}, &put_in(&1, ["page", "status"], "draft"))
    assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
    push_save(c.a, "page_form", %{"token" => token}, &put_in(&1, ["page", "status"], "draft"))
    assert_redirect(c.a, 5_000)
    flush_all()
    assert stored_edits(c.current_user) == %{}
  end

  for restored? <- [false, true] do
    test "a page that is saved and kept open says that nothing is unsaved (restored #{restored?})", c do
      flush_all()

      view =
        if unquote(restored?) do
          kill_live(c.a)
          view = create(c.conn)
          view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
          view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
          await(fn -> uids(view) == [c.one, c.two] end)
          flush_all()
          settle(view)
          view
        else
          c.a
        end

      save(view)
      settle(view)
      await(fn -> flush_all() == :ok and has_element?(view, "[data-testid=draft-status]", "No unsaved changes") end)
    end
  end

  test "a creation's session that dies takes no block with it", c do
    ref = session(c.a)
    pid = EditSession.whereis(ref)
    Process.exit(pid, :kill)
    await(fn -> EditSession.whereis(ref) not in [nil, pid] end)
    settle(c.a)
    type(c.a, c.one, "One, after")
    assert state(ref).order == [c.one, c.two]
    assert saved(save(c.a)) == [{c.one, "One, after"}, {c.two, "Two"}]
  end

  test "what is typed during a first save whose callback raises is on offer in the entry it made", c do
    page = render(c.a)
    in_form(c.a, &put_in(&1.form_blueprint.after_save, fn _page, _user -> raise "after the save" end), "page_form")
    push_save(c.a, "page_form", %{"stay" => true}, &put_in(&1, ["page", "status"], "draft"))
    assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
    type(c.a, c.two, "Two, during the save")
    Process.flag(:trap_exit, true)
    catch_exit(push_save(c.a, "page_form", %{"token" => token}, &put_in(&1, ["page", "status"], "draft")))
    %{id: id} = saved = Repo.get_by!(Page, uri: "new-page")
    assert saved(saved) == [{c.one, "One"}, {c.two, "Two"}]

    # The page is back, and is led to the entry
    b = create(c.conn)
    form = with_target(b, cid_of(b, "#page_form-el"))
    render_hook(form, "recover_form", recovery_params(page, "#page_form_form"))
    hand_typing(b, "page_form", [])
    path = "/admin/pages/update/#{id}"
    assert_redirect(b, path)

    {view, _html} = live_form(c.conn, path)
    assert shown_text(view, c.two) == "Two"
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert view |> element("[data-testid=draft-panel]") |> render() =~ "Two, during the save"
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> shown_text(view, c.two) == "Two, during the save" end)
    assert uids(view) == [c.one, c.two]
    await(fn -> flush_all() == :ok and length(drafts(c.current_user)) == 1 end)
    [draft] = drafts(c.current_user)
    assert for(["blocks", "blocks", uid] <- draft |> edits() |> Map.keys(), do: uid) == [c.two]
  end

  # The page heard nothing of its first save, and typed on. It has no element for
  # the block any more when it is back.
  test "a page is led to the entry it made once all it typed has come, whatever it sent first", c do
    page = render(c.a)
    %{id: id} = save(c.a)
    kill_live(c.a)

    b = create(c.conn)
    form = with_target(b, cid_of(b, "#page_form-el"))
    render_hook(form, "recover_form", recovery_params(page, "#page_form_form"))
    assert_push_event(b, "b:recovery", %{release: true})

    [block | fields] = [
      typed_in_block(page, c.two, "blocks", text_path(), "Two, offline"),
      typed_input("page[title]", "Offline"),
      typed_input("page[uri]", "offline")
    ]

    push = &%{"inputs" => &1, "push" => System.unique_integer([:positive, :monotonic])}
    render_hook(form, "unstored", [block] |> push.() |> Map.put("part", true))
    key = block["key"]
    assert_push_event(b, "b:recovery", %{forget: [^key]})
    assert_push_event(b, "b:recovery", %{release: true})

    path = "/admin/pages/update/#{id}"
    render_hook(form, "unstored", push.(fields))
    assert_push_event(b, "b:recovery", %{leads_to: ^path})
    assert_redirect(b, path)

    {view, _html} = live_form(c.conn, path)

    for draft <- drafts(c.current_user), do: restore(view, draft)
    saved = save_again(view, id)
    assert {saved.title, saved.uri, saved(saved)} == {"Offline", "offline", [{c.one, "One"}, {c.two, "Two, offline"}]}
  end

  # It hears nothing of its first save, and holds what it typed just before
  test "a page isn't offered what its first save stored, and what it typed since is", c do
    page = render(c.a)
    stream = Ecto.UUID.generate()

    [title, since] =
      for {title, n} <- [{"Just before", 1}, {"Since", 2}], do: typed_input("page[title]", title, stamp: "#{stream}:#{n}")

    path = ~w(page title)
    event = %{"_target" => path, "__entry_operation" => title["stamp"]}
    params = page |> form_params("#page_form_form") |> put_in(path, "Just before") |> Map.merge(event)

    for {typed, offered} <- [{title, %{}}, {since, %{["title"] => %{"title" => "Since"}}}] do
      a = create(c.conn)
      a |> element("#page_form_form") |> render_change(params)
      creation = a |> render() |> recovery_params("#page_form_form")
      %{id: id} = save(a)
      kill_live(a)

      b = create(c.conn)
      form = with_target(b, cid_of(b, "#page_form-el"))
      render_hook(form, "recover_form", creation)
      assert_push_event(b, "b:recovery", %{release: true})
      hand_typing(b, "page_form", [typed])
      path = "/admin/pages/update/#{id}"
      key = typed["key"]
      # In one word: what is typed when the page hears it goes along
      assert_push_event(b, "b:recovery", %{forget: [^key], hold: [], leads_to: ^path})
      assert_redirect(b, path)
      offers = for draft <- drafts(c.current_user), draft.entry_id == id, do: edits(draft)
      assert Enum.reduce(offers, %{}, &Map.merge/2) == offered
      Repo.delete!(Repo.get!(Page, id))
    end
  end

  # It leaves the session that would have told it so
  test "a page is told by its first save what it needn't hold any more", c do
    page = %{"title" => "Just before"}
    c.a |> element("#page_form_form") |> render_change(%{"page" => page, "__entry_push" => "7"})
    save(c.a)
    assert_push_event(c.a, "b:recovery", %{saved: true, stored: 7})
  end

  # The page keeps such a value until it hears that the entry is saved
  test "a page is led to the entry it made with what no draft may hold", c do
    path = "/admin/categories/create"
    {a, page} = live_form(c.conn, path, "category_form")
    a |> form("#category_form_form", %{"category" => %{"title" => "New"}}) |> render_change()
    push_save(a, "category_form", %{"stay" => true})
    {entry, _flash} = assert_redirect(a)

    {b, _html} = live_form(c.conn, path, "category_form")
    form = with_target(b, cid_of(b, "#category_form-el"))
    render_hook(form, "recover_form", recovery_params(page, "#category_form_form"))
    [title, note] = for name <- ~w(title note), do: typed_input("category[#{name}]", "Typed offline")
    hand_typing(b, "category_form", [title, note])
    key = title["key"]
    assert_push_event(b, "b:recovery", %{forget: [^key], hold: [^note], leads_to: ^entry})
    refute_push_event(b, "b:alert", %{}, 0)
    assert_redirect(b, entry)
    # beside that of the page the setup leaves open
    assert [offer] = Enum.filter(drafts(c.current_user), & &1.entry_id)
    assert edits(offer) == %{["title"] => %{"title" => "Typed offline"}}
  end

  # A page that came back before the server had noticed that it was gone: its old
  # process saves too
  test "two first saves at once make one entry, and the page that is there goes on in it with its block's text", c do
    page = render(c.a)
    b = create(c.conn)
    page_returns(b, page, "page_form")
    assert uids(b) == [c.one, c.two]

    [first, _second] =
      for view <- [c.a, b] do
        push_save(view, "page_form", %{"stay" => true}, &put_in(&1, ["page", "status"], "draft"))
        assert_push_event(view, "b:submit", %{token: token}, 5_000)
        token
      end

    type(b, c.two, "Two, during the saves")
    push_save(c.a, "page_form", %{"token" => first}, &put_in(&1, ["page", "status"], "draft"))
    "/admin/pages/update/" <> id = path = assert_patch(c.a)
    assert_push_event(b, "b:recovery", %{release: true})
    hand_typing(b, "page_form", [typed_in_block(page, c.one, "blocks", text_path(), "One, not sent")])
    assert_redirect(b, path)
    kill_live(c.a)

    assert [%{id: only}] = Repo.all(Page)
    assert to_string(only) == id
    assert saved(Repo.get!(Page, id)) == [{c.one, "One"}, {c.two, "Two"}]

    {view, _html} = live_form(c.conn, path)
    flush_all()
    for draft <- drafts(c.current_user), do: restore(view, draft)
    assert uids(view) == [c.one, c.two]
    assert {shown_text(view, c.one), shown_text(view, c.two)} == {"One, not sent", "Two, during the saves"}
    assert saved(save_again(view, id)) == [{c.one, "One, not sent"}, {c.two, "Two, during the saves"}]
  end

  defp restore(view, draft) do
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("draft_restore", %{"id" => draft.id})
    settle(view)
  end

  @tag :capture_log
  test "a new block is saved once when its first save was refused and tried again", c do
    push_save(c.a, "page_form", %{"stay" => true}, &put_in(&1, ["page", "title"], ""))
    assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
    push_save(c.a, "page_form", %{"token" => token}, &put_in(&1, ["page", "title"], ""))
    settle(c.a)
    assert Repo.all(Page) == []
    type(c.a, c.two, "Two, again")
    c.a |> form("#page_form_form", %{"page" => %{"title" => "New page"}}) |> render_change()

    page = save(c.a)
    assert saved(page) == [{c.one, "One"}, {c.two, "Two, again"}]
    await(fn -> flush_all() == :ok and stored_edits(c.current_user) == %{} end)
  end

  defp save_again(view, id) do
    push_save(view, "page_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token})
    settle(view)
    Repo.get!(Page, id)
  end

  test "what is typed during the first save goes to the entry's session as its author's", c do
    push_save(c.a, "page_form", %{"stay" => true}, &put_in(&1, ["page", "status"], "draft"))
    assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
    type(c.a, c.two, "Two, during the save")
    push_save(c.a, "page_form", %{"token" => token}, &put_in(&1, ["page", "status"], "draft"))
    "/admin/pages/update/" <> id = assert_patch(c.a)
    settle(c.a)
    page = Repo.get!(Page, id)

    assert saved(page) == [{c.one, "One"}, {c.two, "Two"}]
    state = state(EditSession.ref_for(page))
    assert Map.keys(state.authors) == [c.two]
    assert state |> Ops.marks(c.two) |> Authors.accounts() == MapSet.new([c.current_user.id])
    assert shown_text(c.a, c.two) == "Two, during the save"
  end
end

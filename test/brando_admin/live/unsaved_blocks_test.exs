defmodule BrandoAdmin.UnsavedBlocksTest do
  # What an editor hasn't saved in an entry's blocks is theirs again when their
  # page is back, unasked: from the session when it is still there, from their
  # draft when it isn't. Each block is there once, whole and in its place, also
  # when the page sends what the session has had.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors
  import Brando.Test.EditSessionFlushes, only: [flush_all: 0, stored_edits: 1]

  alias Brando.Content.Ref
  alias Brando.Content.Seed
  alias Brando.Content.Var
  alias Brando.EditSession
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.Villain.Blocks.TextBlock
  alias BrandoAdmin.Components.Form.BlockField

  @blocks "page_form-blocks-blocks"
  @child_text ["child_block", "refs", "0", "data", "data", "text"]

  setup %{current_user: user} do
    text = &Fixtures.ref(&1, %{type: "text", data: %{text: "<p>#{&1}</p>"}})
    body = Fixtures.module!(user, "Body", "{% ref refs.body %}", refs: [text.("body")])

    aside =
      Fixtures.module!(user, "Aside", "{% ref refs.body %}{% if refs.body %}{% ref refs.aside %}{% endif %}",
        refs: [text.("body"), text.("aside")]
      )

    {:ok, body: body, aside: aside}
  end

  # Its fields are drawn before its blocks have loaded
  test "a revision of an entry with 22 blocks opens, and comes back with what was changed in it", c do
    page = c.current_user |> page_of(c.body, 22) |> Map.put(:title, "Of the revision")
    [first | _] = uids(open(c.conn, page))
    copy = open_revision(open(c.conn, page), page)
    await_selector(copy, "[data-block-uid]")
    assert form_params(render(copy), "#page_form_form")["page"]["title"] == "Of the revision"
    type(copy, first, "<p>In the copy</p>")
    await(fn -> shown_text(copy, first) == "<p>In the copy</p>" end)
    flush_all()
    kill_live(copy)

    {copy, _html} = live_form(c.conn, opened_at(copy))
    await_selector(copy, "[data-block-uid]")
    assert form_params(render(copy), "#page_form_form")["page"]["title"] == "Of the revision"
    assert shown_text(copy, first) == "<p>In the copy</p>"
    assert length(uids(copy)) == 22
  end

  for back <- [:reconnect, :restart] do
    describe "after a #{back}" do
      @describetag back: back

      # More than an entry opens with (`BlockField`, "Drawn in turn")
      test "a block added after 21 others is there once, last, with its text", c do
        page = page_of(c.current_user, c.body, 21)
        saved = uids(view = open(c.conn, page))
        new = insert(view, c.body, 21)
        type(view, new, "<p>Twenty-second</p>")
        html = leave(view, page, c.back)

        view = open(c.conn, page)
        typed = [typed_in_block(html, new, "blocks", text_path(), "<p>Twenty-second, on</p>")]
        page_returns(view, html, "page_form", typed)
        await(fn -> uids(view) == saved ++ [new] end)
        assert shown_text(view, new) == "<p>Twenty-second, on</p>"

        # The page never heard that it was stored, and sends it once more
        hand_typing(view, "page_form", typed)
        settle(view)
        assert uids(view) == saved ++ [new]
        refute has_element?(view, "[data-testid=draft-notice]")

        save(view)
        assert [{^new, "<p>Twenty-second, on</p>"} | rest] = page |> saved() |> Enum.reverse()
        assert length(rest) == 21
        await(fn -> flush_all() == :ok and stored_edits(c.current_user) == %{} end)
      end

      test "a new block has the ref its template shows by a condition", c do
        page = page_of(c.current_user, c.body, 1)
        view = open(c.conn, page)
        new = insert(view, c.aside, 1)
        type(view, new, "<p>Typed</p>")
        html = leave(view, page, c.back)

        view = open(c.conn, page)
        page_returns(view, html, "page_form")
        await(fn -> new in uids(view) end)

        save(view)
        block = Enum.find(rows(page), &(&1.block.uid == new)).block

        assert Map.new(block.refs, &{&1.name, &1.data.data.text}) == %{
                 "body" => "<p>Typed</p>",
                 "aside" => "<p>aside</p>"
               }
      end

      # In all of 41 blocks it is in e2e/playwright/tests/blocks/offline-typing.spec.js
      test "what was typed offline is in each block it was typed in, a new one in a row among them", c do
        # a text, and three projects in a row
        %{work: page, multi_uid: multi, child_uids: [child | _] = saved} = Fixtures.multi_context(Fixtures.context())
        with_bodies(page, c.body, c.current_user, 4)
        view = open(c.conn, page)
        view |> element("#block-#{child}-dropdown button[phx-click=duplicate_block]") |> render_click()
        await(fn -> length(child_uids(view)) == 4 end)
        [new] = child_uids(view) -- saved
        html = leave(view, page, c.back)

        roots = uids_in(html)
        children = child_uids_in(html)
        assert length(roots) + length(children) == 10
        document = Floki.parse_document!(html)
        before = Map.merge(texts(document, roots, text_path()), texts(document, children, @child_text))

        typed =
          for uid <- [List.last(roots), Enum.at(roots, 2), new, List.last(children)], do: {uid, "<p>Offline #{uid}</p>"}

        inputs =
          for {uid, text} <- typed do
            path = if uid in roots, do: text_path(), else: @child_text
            typed_in_block(document, uid, "blocks", path, text)
          end

        view = open(c.conn, page)
        page_returns(view, html, "page_form", inputs)
        await(fn -> child_uids(view) == children end)
        save(view)

        assert Enum.map(saved(page), &elem(&1, 0)) == roots
        row = Enum.find(rows(page), &(&1.block.uid == multi)).block
        assert Enum.map(row.children, & &1.uid) == children

        assert Map.new(saved(page) ++ Enum.map(row.children, &{&1.uid, hd(&1.refs).data.data.text})) ==
                 Map.merge(before, Map.new(typed))
      end
    end
  end

  # Another of the editor's tabs took over while this one had no connection
  test "typing offline in a saved block and in one that never was, after a takeover, is offered in the tab that edits",
       c do
    page = page_of(c.current_user, c.body, 21)
    a = open_tab(c.conn, page, "tab-a")
    new = insert(a, c.body, 21)
    type(a, new, "<p>Twenty-second</p>")
    flush_all()
    html = render(a)
    [saved | _] = uids_in(html)
    b = open_tab(c.conn, page, "tab-b")
    kill_live(a)
    await(fn -> b |> render() |> String.contains?("The other tab was closed") end, 250)
    b |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
    await(fn -> not has_element?(b, "#page_form_form[inert]") end)
    assert shown_text(b, new) == "<p>Twenty-second</p>"

    a = open_tab(c.conn, page, "tab-a")
    typed = for uid <- [saved, new], do: typed_in_block(html, uid, "blocks", text_path(), "<p>Offline #{uid}</p>")
    page_returns(a, html, "page_form", typed)
    keys = Enum.map(typed, & &1["key"])
    assert_push_event(a, "b:recovery", %{forget: ^keys, hold: []})
    assert {shown_text(b, saved), shown_text(b, new)} == {"<p>1</p>", "<p>Twenty-second</p>"}

    await(fn -> has_element?(b, "[data-testid=draft-notice]") end)
    b |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
    b |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> shown_text(b, new) == "<p>Offline #{new}</p>" end)
    save(b)
    stored = Map.new(saved(page))
    assert map_size(stored) == 22
    assert Map.take(stored, [saved, new]) == Map.new([saved, new], &{&1, "<p>Offline #{&1}</p>"})
  end

  test "typing in a field and a block that comes back after its editor lost access stays with the page alone", c do
    page = page_of(c.current_user, c.body, 1)
    view = open(c.conn, page)
    [uid] = uids(view)
    html = leave(view, page, :restart)
    superuser = c.current_user.role
    c.current_user |> Ecto.Changeset.change(role: :user) |> Repo.update!()

    view = open(c.conn, page)

    typed = [
      typed_input("page[title]", "Typed offline"),
      typed_in_block(html, uid, "blocks", text_path(), "<p>Typed offline</p>")
    ]

    page_returns(view, html, "page_form", typed)
    assert_push_event(view, "b:recovery", %{forget: [], hold: held})
    assert Enum.sort_by(held, & &1["key"]) == Enum.sort_by(typed, & &1["key"])
    assert shown_text(view, uid) == "<p>1</p>"
    assert view |> render() |> form_params("#page_form_form") |> get_in(~w(page title)) == page.title
    flush_all()
    assert stored_edits(c.current_user) == %{}

    # Its page sends it again by itself, and the access can be back by then
    c.current_user
    |> Ecto.Changeset.change(role: :user)
    |> Ecto.Changeset.force_change(:role, superuser)
    |> Repo.update!()

    kill_live(view)
    view = open(c.conn, page)
    page_returns(view, html, "page_form", typed)
    assert shown_text(view, uid) == "<p>Typed offline</p>"
    assert view |> render() |> form_params("#page_form_form") |> get_in(~w(page title)) == "Typed offline"
  end

  test "a block sent before its page shows a ref and a variable added elsewhere keeps them", c do
    page = page_of(c.current_user, c.body, 1)
    [%{block: block}] = rows(page)
    view = open(c.conn, page)
    form = "#entry_block_form-#{block.uid}"

    posted =
      view |> render() |> form_params(form) |> put_in(text_path(), "<p>Typed</p>") |> Map.put("_target", text_path())

    data = %TextBlock{type: "text", data: %TextBlock.Data{text: "<p>Added</p>"}}
    Repo.insert!(%Ref{block_id: block.id, name: "aside", uid: "aside", sequence: 1, data: data})
    Repo.insert!(%Var{block_id: block.id, type: :string, key: "kicker", label: "Kicker", value: "Added", sequence: 0})
    EditSession.sync_saved(page)
    settle(view)
    cid = cid_of(view, form)
    queue_events(view, & &1.(cid, "form", "validate_block", Plug.Conn.Query.encode(posted)))
    settle(view)
    assert shown_text(view, block.uid) == "<p>Typed</p>"

    save(view)
    [%{block: saved}] = rows(page)
    assert Map.new(saved.refs, &{&1.name, &1.data.data.text}) == %{"body" => "<p>Typed</p>", "aside" => "<p>Added</p>"}
    assert [%{key: "kicker", value: "Added"}] = saved.vars
  end

  # What a new block's form posts names its variables by key, and once they are
  # saved by id alone
  test "typing in a new block through its first save keeps each variable and ref once", c do
    vars = for key <- ~w(headline kicker), do: %{type: "string", key: key, label: key, value: ""}
    refs = [Fixtures.ref("body", %{type: "text", data: %{text: "<p>Body</p>"}})]
    module = Fixtures.module!(c.current_user, "Parity", "{{ headline }}{% ref refs.body %}", refs: refs, vars: vars)
    page = page_of(c.current_user, c.body, 1)
    view = open(c.conn, page)
    uid = insert(view, module, 1)
    form = "#entry_block_form-#{uid}"
    path = ~w(entry_block block vars 0 value)
    before = view |> render() |> form_params(form)
    save(view)
    saved = view |> render() |> form_params(form)

    # The first of them was on its way as the save was written
    for {posted, text} <- [{before, "One"}, {saved, "One, two"}, {before, "One, two, three"}, {saved, "All"}] do
      posted = posted |> put_in(path, text) |> Map.put("_target", path)
      cid = cid_of(view, form)
      queue_events(view, & &1.(cid, "form", "validate_block", Plug.Conn.Query.encode(posted)))
      settle(view)
      shown = view |> render() |> form_params(form) |> get_in(["entry_block", "block"])
      assert {map_size(shown["vars"]), map_size(shown["refs"])} == {2, 1}
      assert get_in(shown, ["vars", "0", "value"]) == text
    end

    save(view)
    %{block: block} = Enum.find(rows(page), &(&1.block.uid == uid))
    assert Map.new(block.vars, &{&1.key, &1.value || ""}) == %{"headline" => "All", "kicker" => ""}
    assert length(block.refs) == 1
  end

  test "typing that is back is in blocks that are not drawn yet", c do
    page = page_of(c.current_user, c.body, 21)
    view = open(c.conn, page)
    html = leave(view, page, :restart)
    uids = [first | rest] = uids_in(html)
    typed = Map.new([first | Enum.take(rest, -3)], &{&1, "<p>Offline #{&1}</p>"})

    conn = put_connect_params(c.conn, %{"brando_asks_for_blocks" => true})
    {:ok, view, _html} = live(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    assert length(uids(view)) == 12
    inputs = for {uid, text} <- typed, do: typed_in_block(html, uid, "blocks", text_path(), text)
    page_returns(view, html, "page_form", inputs)

    view |> with_target("[phx-hook='Brando.BlockField']") |> render_hook("more_blocks", %{"to" => List.last(uids)})
    settle(view)
    assert uids(view) == uids
    for {uid, text} <- typed, do: assert(shown_text(view, uid) == text)

    save(view)
    assert page |> saved() |> Map.new() |> Map.take(Map.keys(typed)) == typed
  end

  test "the page hears that a rich text it sent as it was left is stored, as it does of any typing", c do
    page = page_of(c.current_user, c.body, 1)
    view = open(c.conn, page)
    [uid] = uids(view)
    form = "#entry_block_form-#{uid}"

    for {event, number} <- [{"validate_block", 7}, {"commit_tiptap", 8}] do
      posted = view |> render() |> form_params(form) |> put_in(text_path(), "<p>Push #{number}</p>")
      posted = Map.put(posted, "__entry_push", to_string(number))

      params =
        if event == "commit_tiptap",
          do: %{"form" => Plug.Conn.Query.encode(posted), "target" => text_path()},
          else: Map.put(posted, "_target", text_path())

      view |> with_target(cid_of(view, form)) |> render_hook(event, params)
      settle(view)
      flush_all()
      assert_push_event(view, "b:recovery", %{stored: ^number})
    end
  end

  # The session writes at its own pace, and the change is still on its way to it
  test "a page that is about to be left has what it just sent of a block stored at once", c do
    put_test_env(EditSession, grace_period: 0, flush_interval: :timer.minutes(1))
    page = page_of(c.current_user, c.body, 1)
    view = open(c.conn, page)
    [uid] = uids(view)
    form = "#entry_block_form-#{uid}"
    block = view |> render() |> form_params(form)
    {in_block, in_entry} = {cid_of(view, form), cid_of(view, "#page_form-el")}

    push_text = fn push, number ->
      sent = %{"_target" => text_path(), "__entry_push" => to_string(number)}
      params = block |> put_in(text_path(), "<p>Push #{number}</p>") |> Map.merge(sent)
      push.(in_block, "form", "validate_block", Plug.Conn.Query.encode(params))
    end

    queue_events(view, &push_text.(&1, 5))
    assert_push_event(view, "b:recovery", %{stored: 5}, 2_000)

    queue_events(view, fn push ->
      push_text.(push, 6)
      push.(in_entry, "hook", "store", %{})
    end)

    assert_push_event(view, "b:recovery", %{stored: 6}, 500)
  end

  test "a push of the entry's form is told of after the block's push before it has reached the session", c do
    page = page_of(c.current_user, c.body, 1)
    view = open(c.conn, page)
    [uid] = uids(view)
    html = render(view)
    form = "#entry_block_form-#{uid}"
    block = html |> form_params(form) |> put_in(text_path(), "<p>In the block</p>")
    entry = html |> form_params("#page_form_form") |> put_in(~w(page title), "In the entry")
    session = page |> EditSession.ref_for() |> EditSession.whereis()
    1 = :erlang.trace(session, true, [:receive])

    pushes = [
      {form, "validate_block", Map.merge(block, %{"_target" => text_path(), "__entry_push" => "5"})},
      {"#page_form_form", "validate", Map.merge(entry, %{"_target" => ~w(page title), "__entry_push" => "6"})}
    ]

    pushes = for {form, event, params} <- pushes, do: {cid_of(view, form), event, Plug.Conn.Query.encode(params)}
    queue_events(view, fn push -> for {cid, event, params} <- pushes, do: push.(cid, "form", event, params) end)

    assert [:op, 5, 6] = for(_ <- 1..3, do: next_told())
  end

  # The next change of a block, or number of a push, that a traced session gets
  defp next_told do
    receive do
      {:trace, _session, :receive, {:"$gen_cast", {:op, _view, _field, _op, _seq, _stamp}}} -> :op
      {:trace, _session, :receive, {:"$gen_cast", {:received, _view, number}}} when is_integer(number) -> number
    after
      1_000 -> nil
    end
  end

  test "typing in two fields of a block that is gone by then is offered, all of it", c do
    page = page_of(c.current_user, c.body, 2)
    view = open(c.conn, page)
    [uid | _] = uids(view)
    html = leave(view, page, :restart)
    page |> rows() |> Enum.find(&(&1.block.uid == uid)) |> Repo.delete!()

    view = open(c.conn, page)
    refute uid in uids(view)

    typed =
      for {path, text} <- [{text_path(), "<p>Offline text</p>"}, {~w(entry_block block description), "Offline note"}],
          do: typed_in_block(html, uid, "blocks", path, text)

    page_returns(view, html, "page_form", typed)
    view |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
    offered = view |> element("[data-testid=draft-panel]") |> render()
    assert offered =~ "Offline text"
    assert offered =~ "Offline note"
  end

  # The page sends it when it next hears from the server: LiveView drops what an
  # input still held back when its element goes
  test "the last keystrokes in a block a colleague takes out meanwhile are offered, and heard of", c do
    page = page_of(c.current_user, c.body, 2)
    view = open(c.conn, page)
    [uid, other] = uids(view)
    typed = typed_in_block(render(view), uid, "blocks", text_path(), "<p>Not sent yet</p>")
    bob = build_conn() |> log_in_user(Brando.Test.Users.insert_user(role: :superuser)) |> open(page)
    bob |> element("#block-#{uid}-dropdown button[phx-click=delete_block]") |> render_click()
    await(fn -> uids(view) == [other] end)

    hand_typing(view, "page_form", [typed])
    settle(view)
    key = typed["key"]
    assert_push_event(view, "b:recovery", %{forget: [^key], hold: []})
    view |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
    assert view |> element("[data-testid=draft-panel]") |> render() =~ "Not sent yet"
    assert uids(view) == [other]
  end

  test "typing that comes back in several blocks of a container draws each of its blocks once", c do
    %{work: page, multi_uid: multi, child_uids: children} = Fixtures.multi_context(Fixtures.context())
    view = open(c.conn, page)
    drawn = count_drawn(view)
    typed = for uid <- children, do: typed_input("child_block[description]", "Typed", in: {uid, "blocks"})
    hand_typing(view, "page_form", typed)
    settle(view)
    html = render(view)

    for uid <- children,
        do: assert(html |> form_params("#child_block_form-#{uid}") |> get_in(~w(child_block description)) == "Typed")

    assert length(children) == 3
    assert drawn.() == Map.new([multi | children], &{&1, 1})
  end

  # A page can send what has no input any more while the blocks still have what it
  # sent before
  test "typing sent twice, one right after the other, is all in the form or on offer", c do
    page = page_of(c.current_user, c.body, 2)
    view = open(c.conn, page)
    [uid, gone] = uids(view)
    html = render(view)
    view |> element("#block-#{gone}-dropdown button[phx-click=delete_block]") |> render_click()
    await(fn -> uids(view) == [uid] end)

    first =
      for {uid, text} <- [{uid, "<p>In the block</p>"}, {gone, "<p>In no block</p>"}],
          do: typed_in_block(html, uid, "blocks", text_path(), text)

    cid = cid_of(view, "#page_form-el")

    queue_events(view, fn push ->
      push.(cid, "hook", "unstored", %{"inputs" => first, "push" => 101})
      push.(cid, "hook", "unstored", %{"inputs" => [typed_input("page[title]", "In the entry")], "push" => 102})
    end)

    key = first |> List.last() |> Map.fetch!("key")
    assert_push_event(view, "b:recovery", %{forget: [^key], hold: []})
    assert shown_text(view, uid) == "<p>In the block</p>"
    assert view |> render() |> form_params("#page_form_form") |> get_in(~w(page title)) == "In the entry"
    flush_all()
    assert_push_event(view, "b:recovery", %{stored: 102})
  end

  # Its script knows nothing of the server's numbers. LiveView sends the page's
  # forms as they were, and then puts what is saved in them. The script collects
  # them after that.
  test "a page opened before the upgrade is offered what was typed in a field and a block during the deploy", c do
    page = page_of(c.current_user, c.body, 2)
    view = open(c.conn, page)
    [uid, other] = uids(view)
    form = "#entry_block_form-#{uid}"
    html = render(view)
    kill_live(view)

    title =
      html |> form_params("#page_form_form") |> Map.delete("__entry_draft") |> put_in(~w(page title), "In the deploy")

    block = html |> form_params(form) |> put_in(text_path(), "<p>In the deploy</p>")

    # LiveView sends the forms whose id and `phx-change` are what the page has:
    # as 0.54 drew them. The event's name is the new markup's.
    view = open(c.conn, page)
    assert has_element?(view, ~s(form#page_form_form[phx-change="validate"][phx-auto-recover="recover_form"]))
    assert has_element?(view, ~s(form#{form}[phx-change="validate_block"][phx-auto-recover="ignore"]))
    target = with_target(view, cid_of(view, "#page_form-el"))
    render_hook(target, "recover_form", Map.put(title, "_target", ["page", "title"]))
    view |> with_target(cid_of(view, form)) |> render_hook("ignore", Map.put(block, "_target", text_path()))

    capture = fn number ->
      html = render(view)

      blocks =
        for id <- [uid, other],
            into: %{},
            do: {id, html |> form_params("#entry_block_form-#{id}") |> Plug.Conn.Query.encode()}

      main = html |> form_params("#page_form_form") |> Plug.Conn.Query.encode()
      render_hook(target, "draft_capture", %{main: main, blocks: blocks, generation: number, request_id: number})
      assert_push_event(view, "b:draft-saved", %{request_id: ^number})
    end

    capture.(1)

    # It goes on collecting, and what is typed since comes the usual way
    capture.(2)
    assert shown_text(view, uid) == "<p>1</p>"

    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> shown_text(view, uid) == "<p>In the deploy</p>" end)
    assert shown_text(view, other) == "<p>2</p>"
    assert view |> render() |> form_params("#page_form_form") |> get_in(~w(page title)) == "In the deploy"
  end

  # The page of an editor who loses the connection, as it was. A colleague's
  # page keeps the session, or it dies when it has stored the work.
  defp leave(view, page, back) do
    html = render(view)
    session = page |> EditSession.ref_for() |> EditSession.whereis()
    flush_all()
    if back == :reconnect, do: {:ok, _, _, _} = EditSession.join_text(EditSession.ref_for(page), read_only: true)
    kill_live(view)

    if back == :restart do
      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}
    end

    html
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp open_tab(conn, page, tab) do
    params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    conn |> put_connect_params(params) |> open(page)
  end

  defp insert(view, module, at) do
    before = uids(view)
    message = [id: @blocks, event: "insert_block", sequence: at, module_id: module.id]
    Phoenix.LiveView.send_update(view.pid, BlockField, message)
    await(fn -> length(uids(view)) > length(before) end)
    [uid] = uids(view) -- before
    uid
  end

  defp save(view) do
    push_save(view, "page_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token})
    settle(view)
  end

  defp uids(view), do: view |> render() |> uids_in()
  defp uids_in(html), do: ids(html, "entry_block_form-")
  defp child_uids(view), do: view |> render() |> child_uids_in()
  defp child_uids_in(html), do: ids(html, "child_block_form-")

  defp ids(html, prefix) do
    html
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=#{prefix}]", "id")
    |> Enum.map(&String.replace_prefix(&1, prefix, ""))
  end

  defp texts(document, uids, path) do
    for uid <- uids, into: %{} do
      form = if path == @child_text, do: "#child_block_form-#{uid}", else: "#entry_block_form-#{uid}"
      {uid, document |> form_params(form) |> get_in(path)}
    end
  end

  defp saved(page) do
    for %{block: block} <- rows(page), do: {block.uid, block.refs |> List.first() |> then(&(&1 && &1.data.data.text))}
  end

  defp page_of(user, module, count), do: with_bodies(Factory.insert(:page, creator: user), module, user, count)

  defp with_bodies(page, module, user, count) do
    blocks = for n <- 1..count, do: Seed.block(module, user, refs: %{"body" => %{text: "<p>#{n}</p>"}})
    {:ok, page} = Seed.add_blocks(page, blocks, user)
    page
  end
end

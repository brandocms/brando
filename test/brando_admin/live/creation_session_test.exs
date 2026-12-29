defmodule BrandoAdmin.CreationSessionTest do
  # A new entry is edited in a session of its own, its blocks too: they outlive
  # the page's connection, keep their author, and go to the entry's session with
  # the first save.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors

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

  defp session(view), do: EditSession.ref(Page, form_assigns(view).private_session)

  defp state(ref) do
    {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(ref), :blocks)
    state
  end

  # What the page holds when its connection drops: the entry's form, and the
  # blocks' as the BlockField hook captures them
  defp page_state(view) do
    html = render(view)

    %{
      main: form_params(html, "#page_form_form"),
      uids: uids(view),
      blocks: Map.new(uids(view), &{"entry_block_form-#{&1}", form_params(html, "#entry_block_form-#{&1}")})
    }
  end

  defp recover_form(view, page),
    do: view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("recover_form", page.main)

  # The hook asks for the blocks the form came back without
  defp recover_blocks(view, page) do
    view
    |> with_target(cid_of(view, "##{@blocks}-wrapper"))
    |> render_hook("recover_blocks", %{
      "rootUids" => page.uids,
      "missingUids" => page.uids -- uids(view),
      "forms" => page.blocks,
      "childOrder" => %{}
    })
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
    page = page_state(c.a)
    ref = session(c.a)
    # Somebody in it, for the grace the session has no time to give in tests
    {:ok, _, _, _} = EditSession.join_text(ref, read_only: true)
    kill_live(c.a)

    b = create(c.conn)
    assert uids(b) == []
    recover_form(b, page)
    assert uids(b) == [c.one, c.two]
    assert session(b).key == ref.key
    recover_blocks(b, page)

    # typed as the connection dropped: the hook sends the form as it was
    params = put_in(page.blocks["entry_block_form-#{c.two}"], text_path(), "Two, unsent")
    params = Map.put(params, "_target", ["entry_block", "block", "uid"])
    b |> with_target(cid_of(b, "#entry_block_form-#{c.two}")) |> render_hook("validate_block", params)
    assert {shown_text(b, c.one), shown_text(b, c.two)} == {"One", "Two, unsent"}

    assert saved(save(b)) == [{c.one, "One"}, {c.two, "Two, unsent"}]
  end

  test "a page that reconnects after the session is gone brings its blocks to a new one", c do
    page = page_state(c.a)
    ref = session(c.a)
    pid = EditSession.whereis(ref)
    kill_live(c.a)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}

    b = create(c.conn)
    recover_form(b, page)
    assert uids(b) == []
    recover_blocks(b, page)
    assert uids(b) == [c.one, c.two]
    assert state(ref).order == [c.one, c.two]
    assert saved(save(b)) == [{c.one, "One"}, {c.two, "Two"}]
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

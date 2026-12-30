defmodule BrandoAdmin.RefusedBlockChangesTest do
  # Whose changes to an entry's blocks its edit session takes, and what an
  # editor sees of a change it refuses: the block goes back to what the others
  # have, and the editor is told.
  # Grouped, one at a time: the groups mode takes the authorization lock
  # (Brando.Authorization.Groups.lock!/0)
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors
  import Ecto.Query, only: [from: 2]

  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.BlockField

  @blocks "page_form-blocks-blocks"
  @no_permission "You do not have permission for this action."

  setup do
    c = Fixtures.context()
    Map.put(c, :uids, c.identity |> rows() |> Enum.map(& &1.block.uid))
  end

  defp log_in(attrs),
    do: log_in_user(Phoenix.ConnTest.build_conn(), Brando.Test.Users.insert_user(attrs))

  defp open(conn, path) do
    {view, _html} = live_form(conn, path)
    view
  end

  defp blocks(view, message), do: Phoenix.LiveView.send_update(view.pid, BlockField, [{:id, @blocks} | message])

  defp shown(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  defp session_order(page) do
    {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(EditSession.ref_for(page)), :blocks)
    state.order
  end

  defp watch_toasts(view) do
    %{current_user: user} = :sys.get_state(view.pid).socket.assigns
    Phoenix.PubSub.subscribe(Brando.pubsub(), "user:#{user.id}")
  end

  defp assert_told, do: assert_receive(%Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: @no_permission}})

  test "an account that may create and not update stores the blocks of its new entry", c do
    put_test_env(:authorization_mode, :groups)
    conn = log_in(permissions: ~w(brando.admin.access brando.pages.read brando.pages.create))
    view = open(conn, "/admin/pages/create")
    view |> form("#page_form_form", %{"page" => %{"title" => "By a creator", "uri" => "by-a-creator"}}) |> render_change()
    blocks(view, event: "insert_block", sequence: 0, module_id: c.text_module.id)
    await(fn -> length(shown(view)) == 1 end)
    [uid] = shown(view)
    type(view, uid, "<p>First</p>")

    draft = &put_in(&1, ["page", "status"], "draft")
    push_save(view, "page_form", %{"stay" => false}, draft)
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token}, draft)
    assert_redirect(view)

    page = Repo.get_by!(Page, uri: "by-a-creator")
    assert [%{block: %{uid: ^uid, refs: [ref]}}] = rows(page)
    assert ref.data.data.text == "<p>First</p>"
  end

  describe "someone who may only read the entry" do
    setup c do
      view = open(log_in(role: :user), "/admin/pages/update/#{c.identity.id}")
      await_selector(view, "[data-block-uid]")
      watch_toasts(view)
      %{view: view}
    end

    test "sees what they typed go back, and is told once for a block", %{view: view, uids: [first, second | _]} do
      text = shown_text(view, first)
      type(view, first, "<p>Refused</p>")
      assert_told()
      await(fn -> shown_text(view, first) == text end)

      type(view, first, "<p>Refused again</p>")
      await(fn -> shown_text(view, first) == text end)
      refute_receive %Phoenix.Socket.Broadcast{event: "toast"}, 50

      type(view, second, "<p>Refused there</p>")
      assert_told()
    end

    test "sees a block they add go, and one they remove or move come back", c do
      blocks(c.view, event: "insert_block", sequence: 0, module_id: c.text_module.id)
      assert_told()
      await(fn -> shown(c.view) == c.uids end)

      blocks(c.view, event: "delete_block", uid: hd(c.uids))
      assert_told()
      await(fn -> shown(c.view) == c.uids end)
      # there is nothing to undo
      refute has_element?(c.view, "[data-testid=block-bin]")

      target = with_target(c.view, cid_of(c.view, "##{@blocks}-wrapper"))
      render_hook(target, "reposition", %{"uid" => hd(c.uids), "old" => 0, "new" => 2})
      assert_told()
      await(fn -> shown(c.view) == c.uids end)
      assert session_order(c.identity) == c.uids
    end

    # How they see the entry is their own
    test "keeps the blocks they collapse collapsed", %{view: view, uids: [first | _]} do
      view |> with_target(cid_of(view, "##{@blocks}-wrapper")) |> render_hook("collapse_root_blocks", %{})

      collapsed =
        &(&1 |> render() |> form_params("#entry_block_form-#{first}") |> get_in(~w(entry_block block collapsed)))

      await(fn -> collapsed.(view) == "true" end)
      refute_receive %Phoenix.Socket.Broadcast{event: "toast"}, 200
      assert collapsed.(view) == "true"
    end
  end

  # The role is read again with each change
  test "someone whose account may only read by now sees that a deletion is not undone", %{uids: [first | rest]} = c do
    view = open(log_in(role: :editor), "/admin/pages/update/#{c.identity.id}")
    await_selector(view, "[data-block-uid]")
    blocks(view, event: "delete_block", uid: first)
    await(fn -> session_order(c.identity) == rest and has_element?(view, ".block-bin-undo") end)

    %{current_user: user} = :sys.get_state(view.pid).socket.assigns
    ignore_authority_news(view)
    Repo.update_all(from(u in Brando.Users.User, where: u.id == ^user.id), set: [role: :user])
    watch_toasts(view)
    view |> element(".block-bin-undo") |> render_click()
    assert_told()
    await(fn -> shown(view) == rest end)
    assert session_order(c.identity) == rest
  end
end

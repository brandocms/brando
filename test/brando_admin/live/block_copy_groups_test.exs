defmodule BrandoAdmin.BlockCopyGroupsTest do
  # A copied block has a gallery of its own, and a gallery variable's is
  # written when the copy is made. Both ask for the right to change the entry,
  # and for nothing about galleries: these are the groups' side of "a copy's
  # gallery" in block_actions_store_test.exs, which has the roles.
  # Grouped, one at a time: granting permissions takes the authorization lock
  # (`Brando.Authorization.Groups.lock!/0`), held until the test ends.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Grant
  alias Brando.Content.Var
  alias Brando.Galleries.Gallery
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures

  setup c do
    vars = [%{type: "gallery", key: "album", label: "Album"}]
    module = Fixtures.module!(c.current_user, "Album", "{{ album }}", vars: vars)
    page = Factory.insert(:page, creator: c.current_user, title: "Album", status: :draft)
    block = Brando.Test.insert_block(page, module, user: c.current_user)
    gallery = Factory.insert(:gallery)
    Repo.update_all(from(v in Var, where: v.block_id == ^block.id), set: [gallery_id: gallery.id])

    put_test_env(:authorization_mode, :groups)
    editor = Brando.Test.insert_user(permissions: ~w(brando.admin.access brando.pages.read))
    group = Brando.Test.grant_permissions(editor, ["brando.pages.update"])
    {view, _html} = live_form(log_in_user(admin_conn(), editor), "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    {:ok, page: page, uid: block.uid, gallery: gallery, group: group, view: view}
  end

  test "an editor whose group has no right to galleries gets one for each copy", c do
    click(c.view, c.uid, "copy_block")
    click(c.view, c.uid, "duplicate_block")
    c.view |> element(".blocks-content > .block-plus-wrapper .block-paste") |> render_click()
    settle(c.view)

    c.view |> element("#page_form_form") |> render_submit()
    assert_push_event(c.view, "b:submit", %{}, 5_000)
    c.view |> element("#page_form_form") |> render_submit()
    assert_redirect(c.view)

    albums = from(v in Var, join: b in Page.Blocks, on: b.block_id == v.block_id, where: b.entry_id == ^c.page.id)
    ids = Repo.all(from(v in albums, select: v.gallery_id))
    assert length(ids) == 3
    assert ids -- Enum.uniq(ids) == []
    assert c.gallery.id in ids
  end

  # The click is what the open view finds it out by
  for event <- ["duplicate_block", "paste_block"] do
    @tag event: event
    test "nothing is written once the group may only read (#{event})", c do
      click(c.view, c.uid, "copy_block")
      ignore_authority_news(c.view)
      Repo.delete_all(from(g in Grant, where: g.group_id == ^c.group.id))
      Process.flag(:trap_exit, true)
      catch_exit(click(c.view, c.uid, c.event))
      assert sent_to() == "/admin/access-denied"
      assert Repo.aggregate(Gallery, :count) == 1
    end
  end

  # The view sends the redirect and stops with it. The test's client reports
  # whichever it hears of first: the redirect, or the exit.
  defp sent_to do
    receive do
      {_ref, {:redirect, _topic, %{to: to}}} -> to
      {:EXIT, _view, {:shutdown, {:redirect, %{to: to}}}} -> to
    after
      ExUnit.configuration()[:assert_receive_timeout] -> flunk("the view went nowhere")
    end
  end

  defp click(view, uid, "paste_block") do
    view |> element("#base-block-#{uid} > .block-plus-wrapper .block-paste") |> render_click()
    settle(view)
  end

  defp click(view, uid, event) do
    view |> element("#block-#{uid}-dropdown button[phx-click=#{event}]") |> render_click()
    settle(view)
  end
end

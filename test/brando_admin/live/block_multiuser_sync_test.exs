defmodule BrandoAdmin.BlockMultiuserSyncTest do
  # Two editors in one entry: what one does in the blocks reaches the other,
  # and the other's save keeps it. Presence, field locks and TipTap, which
  # renders a rich text from its input, are the browser's
  # (block-multiuser-sync.spec.js).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors

  alias Brando.ProposalFixtures, as: Fixtures

  setup %{current_user: user} do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {:ok, other_conn: log_in_user(Phoenix.ConnTest.build_conn(), other), user: user}
  end

  # The create form becomes the entry's form by a patch, not a reload: the
  # edit session has to start there
  test "an entry saved and kept open from its create form shares its blocks", c do
    header =
      Fixtures.module!(c.user, "Styled Header", "{% ref refs.h1 %}",
        refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header Text", level: 1}})]
      )

    {a, _html} = live_form(c.conn, "/admin/pages/create")

    a
    |> form("#page_form_form", %{"page" => %{"title" => "Multiuser Fresh Test", "uri" => "multiuser-fresh-test"}})
    |> render_change()

    a |> element("[data-testid=all-modules]") |> render_click()
    first = insert(a, header)
    type(a, first, "Alpha")
    a |> element(".blocks-content > .block-plus-wrapper .block-plus") |> render_click()
    second = insert(a, header)
    type(a, second, "Beta")

    # Save and continue editing
    draft = &put_in(&1, ["page", "status"], "draft")
    push_save(a, "page_form", %{"stay" => true}, draft)
    assert_push_event(a, "b:submit", %{token: token}, 5_000)
    type(a, second, "Beta edited during the first save")
    push_save(a, "page_form", %{"token" => token}, draft)
    "/admin/pages/update/" <> id = assert_patch(a)
    page = Repo.get!(Brando.Pages.Page, id)
    assert Enum.map(rows(page), &hd(&1.block.refs).data.data.text) == ["Alpha", "Beta"]

    {b, _html} = live_form(c.other_conn, "/admin/pages/update/#{id}")
    await_selector(b, "[data-block-uid]")
    assert shown_text(b, first) == "Alpha"
    assert shown_text(b, second) == "Beta edited during the first save"

    type(a, first, "Alpha edited by A")
    await(fn -> shown_text(b, first) == "Alpha edited by A" end)

    # B saves without having touched anything
    save(b)

    assert Enum.map(rows(page), &hd(&1.block.refs).data.data.text) == [
             "Alpha edited by A",
             "Beta edited during the first save"
           ]
  end

  test "a child deleted by one editor leaves the other's at once", c do
    section = Fixtures.module!(c.user, "Team Section", "<section>{{ content }}</section>", multi: true)

    member =
      Fixtures.module!(c.user, "Team Member", "<div>{{ name }}</div>",
        parent_id: section.id,
        vars: [%{type: "string", key: "name", label: "Name", value: "Member"}]
      )

    page = Factory.insert(:page, creator: c.user, title: "Multiuser Child Delete")
    row = insert_row!(c, page, section, nil)
    child = insert_row!(c, page, member, row)
    a = open(c.conn, page)
    b = open(c.other_conn, page)
    assert has_element?(b, "#child-#{child.uid}")

    a |> element("#block-#{child.uid}-dropdown button[phx-click=delete_block]") |> render_click()
    await(fn -> not has_element?(b, "#child-#{child.uid}") end)
  end

  defp insert(view, module) do
    before = root_uids(view)
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    settle(view)
    [uid] = root_uids(view) -- before
    uid
  end

  defp root_uids(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  defp insert_row!(c, page, module, parent) do
    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => if(parent, do: "module_entry", else: "module"),
          "module_id" => module.id,
          "multi" => module.multi || false,
          "parent_id" => parent && parent.id,
          "creator_id" => c.user.id,
          "source" => to_string(Brando.Pages.Page.Blocks)
        },
        c.user
      )
      |> Repo.insert!()

    unless parent, do: Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    block
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end
end

defmodule BrandoAdmin.BlockMultiuserSyncTest do
  # Two editors in one entry: what one does in the blocks reaches the other,
  # and the other's save keeps it. Presence, field locks and TipTap, which
  # renders a rich text from its input, are the browser's
  # (block-multiuser-sync.spec.js).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors

  alias Brando.EditSession
  alias Brando.ProposalFixtures, as: Fixtures

  setup %{current_user: user} do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {:ok, other_conn: log_in_user(Phoenix.ConnTest.build_conn(), other), user: user}
  end

  # The create form becomes the entry's form by a patch, not a reload: the
  # edit session has to start there
  test "an entry saved and kept open from its create form shares its blocks", c do
    header = header(c.user)
    a = create(c.conn)
    first = insert(a, header)
    type(a, first, "Alpha")
    second = insert(a, header)
    type(a, second, "Beta")

    token = collect(a)
    type(a, second, "Beta edited during the first save")
    page = finish_create(a, token)
    assert Enum.map(rows(page), &hd(&1.block.refs).data.data.text) == ["Alpha", "Beta"]

    b = open(c.other_conn, page)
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

  test "undoing a deletion during the first save keeps edits to the restored rows", c do
    header = header(c.user)
    a = create(c.conn)

    # Undo places the block by its key among its neighbours. The keys the
    # create form gave them differ from the ones a fresh load assigns.
    order = for _ <- 1..3, do: insert(a, header)
    [_, uid, _] = order
    type(a, uid, "Beta")

    token = collect(a)
    delete_block(a, uid)
    a |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
    await_selector(a, "#entry_block_form-#{uid}")
    type(a, uid, "Beta edited during the first save")
    assert shown_text(a, uid) == "Beta edited during the first save"
    added = insert(a, header)

    page = finish_create(a, token)
    assert [_, original, _] = rows(page)
    assert original.block.uid == uid
    assert [ref] = original.block.refs
    assert ref.data.data.text == "Beta"

    session = EditSession.whereis(EditSession.ref_for(page))
    assert {:ok, %{state: state}} = EditSession.fetch(session, :blocks)
    assert state.statuses[uid] == :persisted
    assert state.db_ids[uid] == {original.id, original.block.id}
    assert state.statuses[added] == :inserted

    b = open(c.other_conn, page)
    assert root_uids(b) == order ++ [added]
    assert shown_text(b, uid) == "Beta edited during the first save"
    save(b)

    persisted = rows(page)
    assert Enum.map(persisted, & &1.block.uid) == order ++ [added]
    [_, saved, _, _] = persisted
    assert {saved.id, saved.block.id} == {original.id, original.block.id}
    assert [saved_ref] = saved.block.refs
    assert {saved_ref.id, saved_ref.uid} == {ref.id, ref.uid}
    assert saved_ref.data.data.text == "Beta edited during the first save"
  end

  test "undo during the first save keeps the new table row's identity across a peer's save", c do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: Brando.Utils.generate_uid(), name: "Names"})

    Repo.insert!(%Brando.Content.Var{
      type: :string,
      key: "name",
      label: %{"en" => "Name"},
      table_template_id: template.id,
      sequence: 0
    })

    table =
      Fixtures.module!(c.user, "Names", "{% for row in table_rows %}{{ row.name }}{% endfor %}",
        table_template_id: template.id
      )

    a = create(c.conn)
    uid = insert(a, table)
    a |> element("#block-#{uid} [data-testid=add-table-row]") |> render_click()
    settle(a)
    set(a, uid, ["entry_block", "block", "table_rows", "0", "vars", "0", "value"], "Alba")

    token = collect(a)
    delete_block(a, uid)
    a |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
    await_selector(a, "#entry_block_form-#{uid}")
    page = finish_create(a, token)
    assert [%{block: %{table_rows: [original]}}] = rows(page)
    assert original.sync_uid
    assert [%{value: "Alba"}] = original.vars

    b = open(c.other_conn, page)
    save(b)

    assert [%{block: %{table_rows: [saved]}}] = rows(page)
    assert {saved.id, saved.sync_uid} == {original.id, original.sync_uid}
    assert [%{value: "Alba"}] = saved.vars
    assert hd(saved.vars).id == hd(original.vars).id
  end

  test "a child moved during the first save stays in its new row when the old one is deleted", c do
    {section, member} = team(c.user)
    a = create(c.conn)
    from = insert(a, section)
    a |> element("#block-#{from} .block-plus") |> render_click()
    pick(a, member)

    ["child_block_form-" <> uid] =
      a |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^=child_block_form-]", "id")

    to = insert(a, section)

    token = collect(a)
    drop_on_canvas(a, uid, from, to)
    delete_block(a, from)
    assert root_uids(a) == [to]
    assert has_element?(a, "#block-#{to} #child-#{uid}")

    page = finish_create(a, token)
    assert [source, target] = rows(page)
    assert %{uid: ^from, children: [%{uid: ^uid}]} = source.block
    assert %{uid: ^to, children: []} = target.block

    b = open(c.other_conn, page)
    assert root_uids(b) == [to]
    assert has_element?(b, "#block-#{to} #child-#{uid}")
    save(b)

    assert [saved] = rows(page)
    assert {saved.id, saved.block.id} == {target.id, target.block.id}
    assert %{uid: ^to, children: [%{uid: ^uid, vars: [%{value: "Member"}]}]} = saved.block
  end

  test "a child deleted by one editor leaves the other's at once", c do
    {section, member} = team(c.user)
    page = Factory.insert(:page, creator: c.user, title: "Multiuser Child Delete")
    row = insert_row!(c, page, section, nil)
    child = insert_row!(c, page, member, row)
    a = open(c.conn, page)
    b = open(c.other_conn, page)
    assert has_element?(b, "#child-#{child.uid}")

    a |> element("#block-#{child.uid}-dropdown button[phx-click=delete_block]") |> render_click()
    await(fn -> not has_element?(b, "#child-#{child.uid}") end)
  end

  defp header(user) do
    Fixtures.module!(user, "Styled Header", "{% ref refs.h1 %}",
      refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header Text", level: 1}})]
    )
  end

  defp team(user) do
    section = Fixtures.module!(user, "Team Section", "<section>{{ content }}</section>", multi: true)

    member =
      Fixtures.module!(user, "Team Member", "<div>{{ name }}</div>",
        parent_id: section.id,
        vars: [%{type: "string", key: "name", label: "Name", value: "Member"}]
      )

    {section, member}
  end

  defp create(conn) do
    {view, _html} = live_form(conn, "/admin/pages/create")
    uri = "multiuser-fresh-test-#{System.unique_integer([:positive])}"

    view
    |> form("#page_form_form", %{"page" => %{"title" => "Multiuser Fresh Test", "uri" => uri}})
    |> render_change()

    view
  end

  defp collect(view) do
    push_save(view, "page_form", %{"stay" => true}, &put_in(&1, ["page", "status"], "draft"))
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    token
  end

  defp finish_create(view, token) do
    push_save(view, "page_form", %{"token" => token}, &put_in(&1, ["page", "status"], "draft"))
    "/admin/pages/update/" <> id = assert_patch(view)
    Repo.get!(Brando.Pages.Page, id)
  end

  defp drop_on_canvas(view, uid, from, to) do
    view
    |> with_target(cid_of(view, ~s(.block-children[data-parent-uid="#{from}"])))
    |> render_hook("reposition", %{
      "uid" => uid,
      "parent_uid" => from,
      "old" => 0,
      "new" => 0,
      "from" => %{"parentUid" => from},
      "to" => %{"parentUid" => to}
    })

    await_selector(view, "#block-#{to} #child-#{uid}")
  end

  defp delete_block(view, uid) do
    view |> element("#block-#{uid}-dropdown button[phx-click=delete_block]") |> render_click()
    await_selector(view, "[data-testid=block-bin] .block-bin-undo")
  end

  defp insert(view, module) do
    before = root_uids(view)
    button = if before == [], do: "[data-testid=all-modules]", else: ".blocks-content > .block-plus-wrapper .block-plus"
    view |> element(button) |> render_click()
    pick(view, module)
    [uid] = root_uids(view) -- before
    uid
  end

  defp pick(view, module) do
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    settle(view)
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

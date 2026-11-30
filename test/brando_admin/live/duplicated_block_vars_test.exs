defmodule BrandoAdmin.DuplicatedBlockVarsTest do
  # A block duplicated in the editor holds the entry and the image its
  # original's vars point at. Given its own, in a var or in a table row's
  # var, the copy saves with them, and the original keeps its own.
  use Brando.LiveCase

  import Brando.EditSessionEditors

  alias Brando.Content.Block
  alias Brando.Pages.Page

  @vars ["entry_block", "block", "vars"]
  @row_vars ["entry_block", "block", "table_rows", "0", "vars"]

  setup %{current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Cards", uri: "cards")
    first = Factory.insert(:page, creator: user, title: "First page", uri: "first")
    second = Factory.insert(:page, creator: user, title: "Second page", uri: "second")
    {:ok, first} = Brando.Content.create_identifier(Page, first)
    {:ok, second} = Brando.Content.create_identifier(Page, second)

    %{page: page, first: first, second: second, image: Factory.insert(:image, creator_id: user.id)}
  end

  test "a duplicated block's link and image", c do
    user = c.current_user

    module =
      Brando.ProposalFixtures.module!(user, "Card", ~s(<p>{{ project.identifier.title }}</p>),
        vars: [
          %{key: "project", type: "link", label: "Project", link_type: "identifier"},
          %{key: "photo", type: "image", label: "Photo"}
        ]
      )

    vars = [
      Map.merge(link_var("project"), %{"sequence" => 0, "identifier_id" => c.first.id}),
      %{"key" => "photo", "type" => "image", "label" => "Photo", "sequence" => 1, "image_id" => c.image.id}
    ]

    uid = insert_block!(c, module, %{"vars" => vars})
    image = Factory.insert(:image, creator_id: user.id)

    view = open(c.conn, c.page)
    copy = duplicate(view, uid)
    set(view, copy, @vars ++ ["0", "identifier_id"], to_string(c.second.id))

    # What the var's input sends its block once an image is picked (`RenderVar.on_change/2`)
    Phoenix.LiveView.send_update(view.pid, %Phoenix.LiveComponent.CID{cid: cid_of(view, "#entry_block_form-#{copy}")},
      event: "update_block_var",
      var_key: "photo",
      var_type: :image,
      data: %{image: image, image_id: image.id}
    )

    render(view)
    save(view)

    vars = fn uid -> uid |> saved(c.page) |> Map.get(:vars) |> Map.new(&{&1.key, &1}) end
    assert {vars.(uid)["project"].identifier_id, vars.(uid)["photo"].image_id} == {c.first.id, c.image.id}
    assert {vars.(copy)["project"].identifier_id, vars.(copy)["photo"].image_id} == {c.second.id, image.id}
  end

  test "a duplicated block's table row link", c do
    user = c.current_user

    template =
      Repo.insert!(%Brando.Content.TableTemplate{
        uid: Brando.Utils.generate_uid(),
        name: "Links",
        vars: [%Brando.Content.Var{type: :link, key: "cta", label: "Link", sequence: 0, link_type: :identifier}]
      })

    module = Brando.ProposalFixtures.module!(user, "Links", "<table></table>", table_template_id: template.id)
    row = %{"sequence" => 0, "vars" => [Map.merge(link_var("cta"), %{"sequence" => 0, "identifier_id" => c.first.id})]}
    uid = insert_block!(c, module, %{"table_rows" => [row]})

    view = open(c.conn, c.page)
    copy = duplicate(view, uid)
    set(view, copy, @row_vars ++ ["0", "identifier_id"], to_string(c.second.id))
    save(view)

    link = fn uid -> uid |> saved(c.page) |> then(fn %{table_rows: [%{vars: [var]}]} -> var.identifier_id end) end
    assert {link.(uid), link.(copy)} == {c.first.id, c.second.id}
  end

  # Unsaved, the copy's var posts back what its inputs hold, and its link
  # settings have no input outside the module's var editor
  test "a duplicated block's link settings", c do
    module =
      Brando.ProposalFixtures.module!(c.current_user, "Card", ~s(<p>{{ project.identifier.title }}</p>),
        vars: [%{key: "project", type: "link", label: "Project", link_type: "identifier"}]
      )

    settings = %{
      "link_identifier_schemas" => ["Brando.Pages.Page"],
      "link_allow_custom_text" => false,
      "link_default_type" => "identifier"
    }

    var = link_var("project") |> Map.merge(settings) |> Map.merge(%{"sequence" => 0, "identifier_id" => c.first.id})
    uid = insert_block!(c, module, %{"vars" => [var]})

    view = open(c.conn, c.page)
    copy = duplicate(view, uid)
    refute link_text_input?(view, copy), "before"
    set(view, copy, @vars ++ ["0", "identifier_id"], to_string(c.second.id))
    refute link_text_input?(view, copy), "after"
    save(view)

    [saved] = saved(copy, c.page).vars

    assert {saved.link_identifier_schemas, saved.link_allow_custom_text, saved.link_default_type} ==
             {["Brando.Pages.Page"], false, :identifier}
  end

  test "a block inserted from a module keeps the module's link settings", c do
    module =
      Brando.ProposalFixtures.module!(c.current_user, "Card", ~s(<p>{{ project.identifier.title }}</p>),
        vars: [
          %{
            key: "project",
            type: "link",
            label: "Project",
            link_identifier_schemas: ["Brando.Pages.Page"],
            link_allow_custom_text: false,
            link_default_type: "identifier"
          }
        ]
      )

    page = Factory.insert(:page, creator: c.current_user, title: "Empty", uri: "empty")
    view = open_empty(c.conn, page)
    view |> element(~s([data-testid="all-modules"])) |> render_click()
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    [uid] = block_forms(view)

    refute link_text_input?(view, uid), "before"
    set(view, uid, @vars ++ ["0", "identifier_id"], to_string(c.second.id))
    refute link_text_input?(view, uid), "after"
    save(view)

    [saved] = saved(uid, page).vars

    assert {saved.identifier_id, saved.link_identifier_schemas, saved.link_allow_custom_text, saved.link_default_type} ==
             {c.second.id, ["Brando.Pages.Page"], false, :identifier}
  end

  defp link_text_input?(view, uid),
    do: has_element?(view, ~s(#entry_block_form-#{uid} input[name$="[link_text]"]))

  defp link_var(key),
    do: %{
      "key" => key,
      "type" => "link",
      "label" => "Link",
      "link_type" => "identifier",
      "link_identifier_schemas" => ["Brando.Pages.Page"]
    }

  defp insert_block!(c, module, params) do
    block =
      %Block{}
      |> Block.recursive_block_changeset(
        Map.merge(
          %{
            "uid" => Brando.Utils.generate_uid(),
            "type" => "module",
            "module_id" => module.id,
            "creator_id" => c.current_user.id,
            "source" => to_string(Page.Blocks)
          },
          params
        ),
        c.current_user
      )
      |> Repo.insert!()

    struct(Page.Blocks, %{entry_id: c.page.id, block_id: block.id, sequence: 0}) |> Repo.insert!()
    block.uid
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp open_empty(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, ~s([data-testid="all-modules"]))
    view
  end

  # "Duplicate here" in the menu of the page's one block; the copy is the
  # block form that was not there before
  defp duplicate(view, uid) do
    assert block_forms(view) == [uid]
    view |> element(~s(button[phx-click="duplicate_block"])) |> render_click()
    [copy] = block_forms(view) -- [uid]
    copy
  end

  defp block_forms(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> form("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> form("#page_form_form") |> render_submit()
  end

  defp saved(uid, page), do: page |> rows() |> Enum.find(&(&1.block.uid == uid)) |> Map.get(:block)
end

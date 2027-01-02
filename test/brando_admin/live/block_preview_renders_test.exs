defmodule BrandoAdmin.BlockPreviewRendersTest do
  # What an open live preview is sent while blocks are edited: a var, a ref,
  # an upload, a delete, the active switch and a duplicate each reach the
  # preview as a render of the block (`update_block`) or of the page
  # (`update`). The iframe applying them is the browser's
  # (block-live-preview.spec.js, live-preview-iframe-script.spec.js).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [set: 4]

  alias Brando.ProposalFixtures, as: Fixtures
  alias Phoenix.Socket.Broadcast

  @vars ["entry_block", "block", "vars"]
  @refs ["entry_block", "block", "refs"]

  setup %{current_user: user} do
    {:ok, page: Factory.insert(:page, creator: user, title: "Preview page")}
  end

  describe "inline module translations" do
    @tag :capture_log
    test "a stale key leaves the editor open and the ref editable", c do
      code = "<h2>{{ t.greetng | interpolate: name: entry.title }}</h2>{% ref refs.h1 %}"
      module = translated_header(c, code)
      block = insert_block!(c, module)
      view = open(c)
      set(view, block.uid, @refs ++ ["0", "data", "data", "text"], "Still editable")
      assert render(view) =~ "Still editable"
    end

    test "direct bracket references resolve without evaluating logic or other filters", c do
      code = """
      <h2>{{ t['email'] }} {{ t['greeting'] | interpolate: name: entry.title }}</h2>
      {% if true %}<span class="hidden-branch">{{ t.email }}</span>{% endif %}
      <span class="filtered">{{ t.email | upcase }}</span>
      """

      insert_block!(c, translated_header(c, code))
      view = open(c)
      assert has_element?(view, ".block-liquex-preview h2", "Email Hello Preview page")
      refute has_element?(view, ".block-liquex-preview .hidden-branch")
      refute has_element?(view, ".block-liquex-preview .filtered", "EMAIL")
    end

    test "direct outputs read the block and its current ref values", c do
      code = """
      <h2>{{ t.greeting | interpolate: name: block.description }}</h2>
      <h3>{{ t.greeting | interpolate: name: refs.h1.data.data.text }}</h3>{% ref refs.h1 %}
      """

      module = translated_header(c, code)
      block = insert_block_row!(c, %{module: module, type: :module, refs: Enum.map(module.refs, &ref_row/1)})
      block |> Ecto.Changeset.change(description: "You & me") |> Repo.update!()
      view = open(c)
      assert has_element?(view, ".block-liquex-preview h2", "Hello You & me")
      assert has_element?(view, ".block-liquex-preview h3", "Hello Header Text")
      set(view, block.uid, @refs ++ ["0", "data", "data", "text"], "New heading")
      assert has_element?(view, ".block-liquex-preview h3", "Hello New heading")
    end

    @tag :capture_log
    test "a nonprintable argument leaves the inline and full previews editable", c do
      code = "<h2>{{ t.greeting | interpolate: name: refs.h1.data.data }}</h2>{% ref refs.h1 %}"
      module = translated_header(c, code)
      block = insert_block_row!(c, %{module: module, type: :module, refs: Enum.map(module.refs, &ref_row/1)})
      view = open(c)
      key = open_preview(view)
      set(view, block.uid, @refs ++ ["0", "data", "data", "text"], "Still editable")
      assert render(view) =~ "Still editable"
      assert_block_preview(key, block.uid, &(&1 =~ "<h1>Still editable</h1>"))
    end

    for field <- ["entry['title']", ~s(entry[ "title" ])] do
      test "a translation reading #{field} follows title edits", c do
        code = "<h2>{{ t['greeting'] | interpolate: name: #{unquote(field)} }}</h2>"
        insert_block!(c, translated_header(c, code))
        view = open(c)
        assert has_element?(view, ".block-liquex-preview h2", "Hello Preview page")

        change_entry(view, "title", "Edited title")
        assert has_element?(view, ".block-liquex-preview h2", "Hello Edited title")
      end
    end

    for location <- [:root, :container] do
      test "block.sequence follows a move in a #{location} list", c do
        parent = if unquote(location) == :container, do: insert_root!(c, nil, :container)
        module = translated_header(c, "<h3>{{ t.greeting | interpolate: name: block.sequence }}</h3>{% ref refs.h1 %}")

        [first, _second] =
          for n <- 0..1 do
            insert_block_row!(c, %{
              module: module,
              type: :module,
              parent: parent,
              refs: Enum.map(module.refs, &ref_row/1),
              sequence: n
            })
          end

        view = open(c)
        heading = "#base-block-#{first.uid} .block-liquex-preview h3"
        assert has_element?(view, heading, "Hello 0")
        view |> element("#block-#{first.uid}-dropdown [data-block-move=down]") |> render_click()
        assert has_element?(view, heading, "Hello 1")
        assert Repo.get!(Brando.Content.Block, first.id).sequence == 0

        key = open_preview(view)

        if parent do
          set_child(view, first.uid, ["child_block", "refs", "0", "data", "data", "text"], "Edited")
        else
          set(view, first.uid, @refs ++ ["0", "data", "data", "text"], "Edited")
        end

        assert_preview(key, &(&1 =~ "<h3>Hello 1</h3><h1>Edited</h1>"))
        assert has_element?(view, heading, "Hello 1")

        save_and_stay(view)
        assert Repo.get!(Brando.Content.Block, first.id).sequence == 1
        assert has_element?(view, heading, "Hello 1")
        view |> element("#block-#{first.uid}-dropdown [data-block-move=up]") |> render_click()
        assert has_element?(view, heading, "Hello 0")
      end
    end

    test "multi module children read their own loop position and sequence", c do
      first = translated_pair(c)
      view = open(c)
      heading = "#child-#{first.uid} .block-liquex-preview h3"
      assert has_element?(view, heading, "1 of 2")
      assert has_element?(view, heading, "0 / 0")
      view |> element("#block-#{first.uid}-dropdown [data-block-move=down]") |> render_click()
      assert has_element?(view, heading, "1 / 1")
      assert has_element?(view, heading, "2 of 2")
      assert Repo.get!(Brando.Content.Block, first.id).sequence == 0
      save(view)
      assert Repo.get!(Brando.Content.Block, first.id).sequence == 1
      assert Repo.get!(Brando.Pages.Page, c.page.id).rendered_blocks =~ "1 / 1"
    end

    test "moving a child keeps the language selected in the form", c do
      first = translated_pair(c)
      view = open(c)
      heading = "#child-#{first.uid} .block-liquex-preview h3"
      change_entry(view, "language", "no")
      assert has_element?(view, heading, "1 av 2")
      view |> element("#block-#{first.uid}-dropdown [data-block-move=down]") |> render_click()
      assert has_element?(view, heading, "2 av 2")
      set_child(view, first.uid, ["child_block", "vars", "0", "value"], "Ada")
      assert has_element?(view, heading, "Ada 2 av 2")
    end

    test "a parent reading only the title cannot roll back its child's language", c do
      first = translated_pair(c, "{{ entry.title }} {{ content }}")
      view = open(c)
      heading = "#child-#{first.uid} .block-liquex-preview h3"

      change_entry(view, "language", "no")
      assert has_element?(view, heading, "Member 1 av 2")
      change_entry(view, "title", "New title")
      set_child(view, first.uid, ["child_block", "vars", "0", "value"], "Ada")
      assert has_element?(view, heading, "Ada 1 av 2")
      view |> element("#block-#{first.uid}-dropdown [data-block-move=down]") |> render_click()
      assert has_element?(view, heading, "Ada 2 av 2")

      change_entry(view, "language", "en")
      change_entry(view, "title", "Another title")
      view |> element("#block-#{first.uid}-dropdown [data-block-move=up]") |> render_click()
      assert has_element?(view, heading, "Ada 1 of 2")
    end

    test "a translated child reading a dynamic entry field follows the parent title through a move", c do
      first = translated_pair(c, "{{ entry.title }} {{ content }}", "entry[name]")
      view = open(c)
      heading = "#child-#{first.uid} .block-liquex-preview h3"
      set_child(view, first.uid, ["child_block", "vars", "0", "value"], "title")
      change_entry(view, "language", "no")
      assert has_element?(view, heading, "Preview page 1 av 2")
      change_entry(view, "title", "New title")
      assert has_element?(view, heading, "New title 1 av 2")
      view |> element("#block-#{first.uid}-dropdown [data-block-move=down]") |> render_click()
      assert has_element?(view, heading, "New title 2 av 2")
    end

    test "a translated child follows direct title and language changes independently of its parent", c do
      first = translated_pair(c, "{{ entry.title }} {{ content }}", "entry.title")
      view = open(c)
      heading = "#child-#{first.uid} .block-liquex-preview h3"

      change_entry(view, "language", "no")
      change_entry(view, "title", "New title")
      assert has_element?(view, heading, "New title 1 av 2")
      view |> element("#block-#{first.uid}-dropdown [data-block-move=down]") |> render_click()
      assert has_element?(view, heading, "New title 2 av 2")
      change_entry(view, "language", "en")
      assert has_element?(view, heading, "New title 2 of 2")

      change_entry(view, "language", "no")
      assert has_element?(view, heading, "New title 2 av 2")

      view = open_revision(view, with_blocks(%{c.page | title: "Restored"}))
      assert has_element?(view, heading, "Restored 1 of 2")
    end

    test "restoring the original entry resets a translated child's targeted edits", c do
      first = translated_pair(c, "{{ entry.title }} {{ content }}", "entry.title")
      view = open(c)
      heading = "#child-#{first.uid} .block-liquex-preview h3"
      change_entry(view, "language", "no")
      change_entry(view, "title", "New title")
      assert has_element?(view, heading, "New title 1 av 2")
      view = open_revision(view, with_blocks(c.page))
      assert has_element?(view, heading, "Preview page 1 of 2")
    end

    defp with_blocks(page), do: %{page | entry_blocks: Brando.EditSessionEditors.rows(page)}

    test "a translated dynamic block lookup alone follows a move", c do
      code = "<h3>{{ t.position | interpolate: index: block[field_name] }}</h3>"
      field = %{"type" => "string", "key" => "field_name", "label" => "Field", "value" => "sequence"}

      module =
        Fixtures.module!(c.current_user, "Position", code, vars: [field])
        |> Ecto.Changeset.change(translations: %{"position" => %{"en" => "Position %{index}"}})
        |> Repo.update!()

      [first, _second] =
        for n <- 0..1 do
          insert_block_row!(c, %{module: module, type: :module, vars: [field], sequence: n})
        end

      view = open(c)
      heading = "#base-block-#{first.uid} .block-liquex-preview h3"
      assert has_element?(view, heading, "Position 0")
      view |> element("#block-#{first.uid}-dropdown [data-block-move=down]") |> render_click()
      assert has_element?(view, heading, "Position 1")
    end

    defp change_entry(view, field, value) do
      path = ["page", field]

      params =
        view
        |> render()
        |> form_params("#page_form_form")
        |> put_in(path, value)
        |> Map.put("_target", path)

      view |> element("#page_form_form") |> render_change(params)
    end

    test "the open preview keeps the child's loop position through clearing and retyping", c do
      first = translated_pair(c)
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ "Member 1 of 2"
      set_child(view, first.uid, ["child_block", "vars", "0", "value"], "")
      assert_preview(key, &(&1 =~ "Member 2 of 2" and not (&1 =~ "Member 1 of 2")))
      assert has_element?(view, "iframe[src*='#{key}']")
      set_child(view, first.uid, ["child_block", "vars", "0", "value"], "Ada")
      assert_preview(key, &(&1 =~ "Ada 1 of 2" and &1 =~ "Member 2 of 2"))
    end

    @tag :capture_log
    test "a cleared argument in a single block stays editable and a failed save keeps the previous HTML", c do
      code = "<h3>{{ t.greeting | interpolate: name: name }}</h3>"
      name = %{"type" => "string", "key" => "name", "label" => "Name", "value" => "Member"}

      module =
        Fixtures.module!(c.current_user, "Member", code, vars: [name])
        |> Ecto.Changeset.change(translations: %{"greeting" => %{"en" => "Hello %{name}"}})
        |> Repo.update!()

      block = insert_block_row!(c, %{module: module, type: :module, vars: [name]})
      {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, c.page.id)
      stored = Repo.get!(Brando.Pages.Page, c.page.id).rendered_blocks
      assert stored =~ "Hello Member"
      view = open(c)
      key = open_preview(view)
      set(view, block.uid, @vars ++ ["0", "value"], "")
      assert_block_preview(key, block.uid, &(not (&1 =~ "Hello Member")))
      set(view, block.uid, @vars ++ ["0", "value"], "Ada")
      assert_block_preview(key, block.uid, &(&1 =~ "Hello Ada"))

      set(view, block.uid, @vars ++ ["0", "value"], "")
      save(view)
      assert_push_event(view, "b:alert", %{type: "error", html: html}, 5_000)
      assert html =~ "Missing interpolation argument name for t.greeting [en]"
      assert Repo.get!(Brando.Pages.Page, c.page.id).rendered_blocks == stored
    end

    test "the frontend editor can clear and retype a translated child's argument", c do
      put_test_env(Brando.FrontendEdit, enabled: true)
      first = translated_pair(c)
      {view, _html} = live_form(c.conn, "/admin/frontend-edit?uid=#{first.uid}")
      await_selector(view, "#child_block_form-#{first.uid}")

      set_child(view, first.uid, ["child_block", "vars", "0", "value"], "")
      assert_push_event(view, "b:frontend-edit", %{type: "update_block", rendered_html: cleared})
      assert cleared =~ "Member 2 of 2"
      refute cleared =~ "Member 1 of 2"
      set_child(view, first.uid, ["child_block", "vars", "0", "value"], "Ada")
      assert_push_event(view, "b:frontend-edit", %{type: "update_block", rendered_html: updated})
      assert updated =~ "Ada 1 of 2"
      assert updated =~ "Member 2 of 2"
    end

    defp translated_pair(c, parent_code \\ "{{ content }}", name_source \\ "name") do
      group = Fixtures.module!(c.current_user, "Group", parent_code, multi: true)

      code = """
      <h3>{{ t.member | interpolate: name: #{name_source}, index: forloop.index, count: forloop.count }}
      {{ t.position | interpolate: index: forloop.index0, sequence: block.sequence }}</h3>
      """

      name = %{"type" => "string", "key" => "name", "label" => "Name", "value" => "Member"}

      module =
        Fixtures.module!(c.current_user, "Member", code, parent_id: group.id, vars: [name])
        |> Ecto.Changeset.change(
          translations: %{
            "member" => %{"en" => "%{name} %{index} of %{count}", "no" => "%{name} %{index} av %{count}"},
            "position" => %{"en" => "%{index} / %{sequence}"}
          }
        )
        |> Repo.update!()

      parent = insert_block_row!(c, %{module: group, type: :module})
      attrs = %{module: module, type: :module_entry, parent: parent, vars: [name]}
      first = insert_block_row!(c, attrs)
      insert_block_row!(c, Map.put(attrs, :sequence, 1))
      first
    end

    defp translated_header(c, code) do
      translations = %{"email" => %{"en" => "Email"}, "greeting" => %{"en" => "Hello %{name}"}}
      c.current_user |> header_module() |> Ecto.Changeset.change(code: code, translations: translations) |> Repo.update!()
    end
  end

  describe "a var or a ref changed in the editor" do
    test "a picture block's caption var and an uploaded image", c do
      module = picture_module(c.current_user)
      block = insert_block!(c, module)
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ "<figcaption>Default caption text</figcaption>"

      set(view, block.uid, @vars ++ ["0", "value"], "Updated caption text")
      assert_preview(key, &(&1 =~ "<figcaption>Updated caption text</figcaption>"))

      image = Factory.insert(:image, creator_id: c.current_user.id, status: :processed)
      [ref] = block.refs
      send(view.pid, {:asset_ready, %{"kind" => "block_ref_picture", "component_id" => "#{ref.uid}-picture"}, image})
      assert_preview(key, &(&1 =~ "<picture" and &1 =~ "Updated caption text"))
    end

    test "a boolean var turns an attribute on and off", c do
      block = insert_block!(c, picture_module(c.current_user))
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      refute document =~ ~s(data-border="true")

      set(view, block.uid, @vars ++ ["1", "value_boolean"], "true")
      assert_preview(key, &(&1 =~ ~s(data-border="true")))

      set(view, block.uid, @vars ++ ["1", "value_boolean"], "false")
      assert_preview(key, &(&1 =~ "single-image" and not (&1 =~ ~s(data-border="true"))))
    end

    test "a gallery block's title, layout select and stagger switch", c do
      block = insert_block!(c, gallery_module(c.current_user))
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(<h2 class="gallery-title">Gallery Title</h2>)
      assert document =~ ~s(data-layout="grid")

      set(view, block.uid, @vars ++ ["0", "value"], "My Custom Gallery")
      assert_preview(key, &(&1 =~ ~s(<h2 class="gallery-title">My Custom Gallery</h2>)))

      set(view, block.uid, @vars ++ ["1", "value"], "list")
      assert_preview(key, &(&1 =~ ~s(data-layout="list")))

      set(view, block.uid, @vars ++ ["2", "value_boolean"], "true")
      assert_preview(key, &(&1 =~ ~s(data-stagger="true") and &1 =~ ~s(data-layout="list")))
    end

    test "a header block's alignment select and its heading", c do
      block = insert_block!(c, header_module(c.current_user))
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ "text-align: left"
      assert document =~ "Header Text"

      set(view, block.uid, @vars ++ ["0", "value"], "center")
      assert_preview(key, &(&1 =~ "text-align: center"))

      set(view, block.uid, @vars ++ ["0", "value"], "right")
      assert_preview(key, &(&1 =~ "text-align: right"))

      set(view, block.uid, @refs ++ ["0", "data", "data", "text"], "Custom Header")
      assert_preview(key, &(&1 =~ "Custom Header" and &1 =~ "text-align: right"))
    end

    test "a switch that shows part of the template", c do
      block = insert_block!(c, article_module(c.current_user))
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(class="intro")

      set(view, block.uid, @vars ++ ["0", "value_boolean"], "false")
      assert_preview(key, &(&1 =~ "rich-text" and not (&1 =~ ~s(class="intro"))))

      set(view, block.uid, @vars ++ ["0", "value_boolean"], "true")
      assert_preview(key, &(&1 =~ ~s(class="intro")))
    end

    test "a video block's autoplay and controls switches", c do
      block = insert_block!(c, video_module(c.current_user))
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(data-autoplay="false")
      assert document =~ ~s(data-controls="true")

      set(view, block.uid, @vars ++ ["0", "value_boolean"], "true")
      assert_preview(key, &(&1 =~ ~s(data-autoplay="true")))

      set(view, block.uid, @vars ++ ["1", "value_boolean"], "false")
      assert_preview(key, &(&1 =~ ~s(data-controls="false") and &1 =~ ~s(data-autoplay="true")))
    end

    test "changes in two blocks each reach the preview", c do
      header = insert_block!(c, header_module(c.current_user))
      picture = insert_block!(c, picture_module(c.current_user))
      view = open(c)
      key = open_preview(view)

      set(view, header.uid, @vars ++ ["0", "value"], "right")
      assert_block_preview(key, header.uid, &(&1 =~ "text-align: right"))

      set(view, picture.uid, @vars ++ ["0", "value"], "Multi block caption")
      assert_block_preview(key, picture.uid, &(&1 =~ "<figcaption>Multi block caption</figcaption>"))
    end
  end

  test "a saved var shows in the preview of the reopened entry", c do
    block = insert_block!(c, header_module(c.current_user))
    view = open(c)
    set(view, block.uid, @vars ++ ["0", "value"], "center")
    save(view)

    view = open(c)

    assert view |> render() |> form_params("#entry_block_form-#{block.uid}") |> get_in(@vars ++ ["0", "value"]) ==
             "center"

    key = open_preview(view)
    assert {:ok, document} = Brando.LivePreview.get_cache(key)
    assert document =~ "text-align: center"
  end

  describe "a block's place on the page" do
    test "a deleted block leaves the preview, and the others stay", c do
      header = insert_block!(c, header_module(c.current_user))
      insert_block!(c, picture_module(c.current_user))
      view = open(c)
      key = open_preview(view)

      view |> element("#block-#{header.uid}-dropdown button[phx-click=delete_block]") |> render_click()
      assert_preview(key, &(&1 =~ ~s(b-tpl="single-image") and not (&1 =~ "styled-header")), ["update"])
    end

    test "a block switched off leaves the preview, and comes back switched on", c do
      block = insert_block!(c, header_module(c.current_user))
      view = open(c)
      key = open_preview(view)

      set(view, block.uid, ["entry_block", "block", "active"], "false")
      assert_preview(key, &(not (&1 =~ "styled-header")))

      set(view, block.uid, ["entry_block", "block", "active"], "true")
      assert_preview(key, &(&1 =~ ~s(b-tpl="styled-header")))
    end

    test "a duplicated block shows twice", c do
      block = insert_block!(c, header_module(c.current_user), refs: %{"h1" => %{text: "Original Header"}})
      view = open(c)
      key = open_preview(view)

      view |> element("#block-#{block.uid}-dropdown button[phx-click=duplicate_block]") |> render_click()
      html = assert_preview(key, &(length(String.split(&1, ~s(b-tpl="styled-header"))) == 3), ["update"])
      assert length(String.split(html, "Original Header")) == 3
    end
  end

  describe "a multi module's entries" do
    test "show when the preview opens, follow their vars, and survive a save", c do
      %{member: member} = team!(c, nil)
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(<div b-tpl="team-member"><h3>Member</h3></div>)

      set_child(view, member.uid, ["child_block", "vars", "0", "value"], "Grace Hopper")
      assert_preview(key, &(&1 =~ "<h3>Grace Hopper</h3>"))

      save(view)
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(<div b-tpl="team-member"><h3>Grace Hopper</h3></div>)
    end

    test "in a multi module inside a container follow their vars", c do
      container = insert_root!(c, nil, :container)
      %{member: member} = team!(c, container)
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(b-tpl="team-member")

      set_child(view, member.uid, ["child_block", "vars", "0", "value"], "Alan Turing")
      assert_preview(key, &(&1 =~ "<h3>Alan Turing</h3>"))
    end

    # An entry module flagged `multi` itself, as projects make them: the block
    # carries multi = true and never takes children of its own.
    test "whose module is itself flagged multi follow their vars", c do
      %{member: lead} = team!(c, nil, multi_member: true)
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(b-tpl="team-member")

      set_child(view, lead.uid, ["child_block", "vars", "0", "value"], "Ada Lovelace")
      assert_preview(key, &(&1 =~ "<h3>Ada Lovelace</h3>"))
    end
  end

  # A module's `blocks` refs render the blocks in their regions. Switched off
  # and on again, the owner renders whole: its regions' unsaved blocks, and no
  # region placeholder left (b8399c702).
  describe "a module's regions, after the module is switched off and on" do
    for {syntax, nested?} <- [{:liquid, false}, {:liquid, true}, {:heex, false}] do
      test "keep their unsaved blocks (#{syntax}#{if nested?, do: ", in a container"})", c do
        owner_parent = if unquote(nested?), do: insert_root!(c, nil, :container)
        %{owner: owner, sidebar: [first, _second]} = regions!(c, unquote(syntax), owner_parent)

        {owner_form, active} =
          if owner_parent,
            do: {"child_block", ["child_block", "active"]},
            else: {"entry_block", ["entry_block", "block", "active"]}

        view = open(c)
        key = open_preview(view)
        assert {:ok, document} = Brando.LivePreview.get_cache(key)
        assert regions(document) == {["First sidebar block", "Second sidebar block"], ["Related block"]}

        edited = {["Unsaved sidebar edit", "Second sidebar block"], ["Related block"]}
        set_child(view, first.uid, ["child_block", "refs", "0", "data", "data", "text"], "<p>Unsaved sidebar edit</p>")
        assert_preview(key, &(regions(&1) == edited))

        set_any(view, owner.uid, owner_form, active, "false")
        assert_preview(key, &(not (&1 =~ "region-preview")))

        set_any(view, owner.uid, owner_form, active, "true")

        html = assert_preview(key, &(regions(&1) == edited))

        refute html =~ "[$ slot:"
        refute html =~ "[$ content $]"
      end
    end
  end

  # `{% if refs.<name>.active == false %}` swaps in a fallback, here one
  # pulled from a link var's entry through `get_entry`.
  describe "a ref switched off" do
    test "a ref and a headless ref each swap in their template's fallback", c do
      %{object: object} = fallback!(c)
      view = open(c)
      key = open_preview(view)
      assert {:ok, document} = Brando.LivePreview.get_cache(key)
      assert document =~ ~s(<div class="text">Caption body</div>)
      refute document =~ "media-fallback"

      set_child(view, object.uid, ["child_block", "refs", "0", "active"], "false")
      assert_preview(key, &(&1 =~ ~s(<div class="media-fallback">)))

      set_child(view, object.uid, ["child_block", "refs", "1", "active"], "false")
      assert_preview(key, &(&1 =~ ~s(<div class="text-fallback">) and &1 =~ ~s(<div class="media-fallback">)))
    end

    test "the fallback shows the entry the link var points at", c do
      linked = Factory.insert(:page, creator: c.current_user, title: "Linked project", uri: "linked-project")
      {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, linked)
      %{object: object} = fallback!(c)
      view = open(c)
      key = open_preview(view)

      set_child(view, object.uid, ["child_block", "vars", "0", "identifier_id"], to_string(identifier.id))
      set_child(view, object.uid, ["child_block", "refs", "0", "active"], "false")

      html = assert_preview(key, &(&1 =~ ~s(<div class="entry-fallback">)))
      assert html =~ ~s(<div class="entry-fallback">Linked project</div>)
      refute html =~ "media-fallback"
    end
  end

  # An HTML ref's markup is a superuser's; editors fill in its parameters.
  describe "an HTML ref" do
    test "an editor fills in a parameter, and the preview renders it", c do
      editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      block = insert_block!(c, checkin_module(c.current_user))
      view = open(%{c | conn: log_in_user(build_conn(), editor)})
      form = "#entry_block_form-#{block.uid}"

      assert has_element?(view, ~s(#{form} input[name$="[values][checkin_id]"]))
      refute has_element?(view, "#{form} .code-editor")
      refute has_element?(view, ~s(#{form} button[value="new"][name$="[sort_param_ids][]"]))

      key = open_preview(view)
      value = @refs ++ ["0", "data", "data", "values", "checkin_id"]
      set(view, block.uid, value, "abc-123")
      assert_preview(key, &(&1 =~ ~s(data-checkin="abc-123")))

      # A value that is not an ID renders as nothing, and the field says so
      set(view, block.uid, value, "abc 123")
      assert_preview(key, &(&1 =~ ~s(data-checkin="")))
      assert has_element?(view, "#{form} .field-error")
    end

    test "a superuser edits the markup and declares parameters", c do
      block = insert_block!(c, checkin_module(c.current_user))
      view = open(c)
      form = "#entry_block_form-#{block.uid}"

      assert has_element?(view, "#{form} .code-editor")
      assert has_element?(view, ~s(#{form} input[name$="[params][0][key]"][value="checkin_id"]))

      click_change(view, form, ~s(button[value="new"][name$="[sort_param_ids][]"]))
      assert has_element?(view, ~s(#{form} input[name$="[params][1][key]"]))
      refute has_element?(view, ~s(#{form} input[name$="[values][venue_id]"]))

      set(view, block.uid, @refs ++ ["0", "data", "data", "params", "1", "key"], "venue_id")
      assert has_element?(view, ~s(#{form} input[name$="[values][venue_id]"]))
    end
  end

  defp picture_module(user) do
    Fixtures.module!(
      user,
      "Single Image",
      ~s(<figure b-tpl="single-image" {% if show_border %}data-border="true"{% endif %}>) <>
        ~s({% ref refs.image %}<figcaption>{{ caption }}</figcaption></figure>),
      refs: [Fixtures.ref("image", %{type: "picture", data: %{}})],
      vars: [
        %{type: "string", key: "caption", label: "Caption", value: "Default caption text"},
        %{type: "boolean", key: "show_border", label: "Show border", value_boolean: false}
      ]
    )
  end

  defp gallery_module(user) do
    Fixtures.module!(
      user,
      "Gallery",
      ~s(<section b-tpl="gallery-controls" data-layout="{{ layout }}" {% if stagger %}data-stagger="true"{% endif %}>) <>
        ~s(<h2 class="gallery-title">{{ title }}</h2>{% ref refs.gallery %}</section>),
      refs: [Fixtures.ref("gallery", %{type: "gallery", data: %{}})],
      vars: [
        %{type: "string", key: "title", label: "Title", value: "Gallery Title"},
        select_var("layout", "grid", ~w(grid list masonry)),
        %{type: "boolean", key: "stagger", label: "Stagger animation", value_boolean: false}
      ]
    )
  end

  defp header_module(user) do
    Fixtures.module!(
      user,
      "Styled Header",
      ~s(<header b-tpl="styled-header" style="text-align: {{ alignment }}">{% ref refs.h1 %}</header>),
      refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header Text", level: 1}})],
      vars: [select_var("alignment", "left", ~w(left center right))]
    )
  end

  defp article_module(user) do
    Fixtures.module!(
      user,
      "Rich Text Article",
      ~s(<article b-tpl="rich-text">{% if show_intro %}<div class="intro">Intro</div>{% endif %}{% ref refs.content %}</article>),
      refs: [Fixtures.ref("content", %{type: "text", data: %{text: "<p>Article content</p>"}})],
      vars: [%{type: "boolean", key: "show_intro", label: "Show intro", value_boolean: true}]
    )
  end

  defp video_module(user) do
    Fixtures.module!(
      user,
      "Video Player",
      ~s(<div b-tpl="video-player" data-autoplay="{{ autoplay }}" data-controls="{{ show_controls }}">{% ref refs.video %}</div>),
      refs: [Fixtures.ref("video", %{type: "video", data: %{}})],
      vars: [
        %{type: "boolean", key: "autoplay", label: "Autoplay", value_boolean: false},
        %{type: "boolean", key: "show_controls", label: "Show controls", value_boolean: true}
      ]
    )
  end

  defp checkin_module(user) do
    Fixtures.module!(user, "Check-in widget", ~s(<section b-tpl="checkin-widget">{% ref refs.embed %}</section>),
      refs: [
        Fixtures.ref("embed", %{
          type: "html",
          data: %{
            text: ~s(<div class="checkin" data-checkin="{{ checkin_id }}">Check in</div>),
            params: [%{key: "checkin_id", label: "Check-in ID", type: "id"}],
            values: %{}
          }
        })
      ]
    )
  end

  # A Team Section multi module holding one Team Member, at the root or in
  # `parent`
  defp team!(c, parent, opts \\ []) do
    section =
      Fixtures.module!(c.current_user, "Team Section", ~s(<section b-tpl="team-section">{{ content }}</section>),
        multi: true
      )

    member_module =
      Fixtures.module!(c.current_user, "Team Member", ~s(<div b-tpl="team-member"><h3>{{ name }}</h3></div>),
        parent_id: section.id,
        multi: Keyword.get(opts, :multi_member, false),
        vars: [%{type: "string", key: "name", label: "Name", value: "Member"}]
      )

    multi = insert_block_row!(c, %{module: section, type: :module, parent: parent})

    member =
      insert_block_row!(c, %{
        module: member_module,
        type: :module_entry,
        parent: multi,
        vars: [%{"type" => "string", "key" => "name", "label" => "Name", "value" => "Member"}]
      })

    %{multi: multi, member: member}
  end

  # A module with two `blocks` refs, sidebar (two Text blocks) and related
  # (one), at the root or in `parent`
  defp regions!(c, syntax, parent) do
    code =
      case syntax do
        :liquid ->
          ~s(<article class="region-preview"><aside>{% ref refs.sidebar %}</aside><section>{% ref refs.related %}</section></article>)

        :heex ->
          ~s(<article class="region-preview"><aside><.ref block={@block} ref={:sidebar} /></aside>) <>
            ~s(<section><.ref block={@block} ref={:related} /></section></article>)
      end

    region = &Fixtures.ref(&1, %{type: "blocks", data: %{module_set: "all"}})
    module = Fixtures.module!(c.current_user, "Regions", code, refs: [region.("sidebar"), region.("related")])
    Repo.update!(Ecto.Changeset.change(module, type: syntax))

    text_module =
      Fixtures.module!(c.current_user, "Text", "{% ref refs.body %}",
        refs: [Fixtures.ref("body", %{type: "text", data: %{text: ""}})]
      )

    owner =
      insert_block_row!(c, %{module: module, type: :module, parent: parent, refs: Enum.map(module.refs, &ref_row/1)})

    [sidebar, related] =
      for {name, texts} <- [{"sidebar", ["First sidebar block", "Second sidebar block"]}, {"related", ["Related block"]}] do
        slot =
          :region
          |> Brando.Content.BlockSlots.build(name, "all", Brando.Pages.Page.Blocks, c.current_user.id)
          |> Ecto.Changeset.put_change(:parent_id, owner.id)
          |> Repo.insert!()

        texts
        |> Enum.with_index()
        |> Enum.map(fn {text, n} ->
          body = %{
            "uid" => Brando.Utils.generate_uid(),
            "name" => "body",
            "data" => %{"type" => "text", "data" => %{"text" => "<p>#{text}</p>"}}
          }

          insert_block_row!(c, %{module: text_module, type: :module, parent: slot, sequence: n, refs: [body]})
        end)
      end

    %{owner: owner, sidebar: sidebar, related: related}
  end

  # A Fallback Group multi module holding one Fallback Object: a picture ref,
  # a headless text ref and a link var
  defp fallback!(c) do
    group =
      Fixtures.module!(c.current_user, "Fallback Group", ~s(<section b-tpl="fallback-group">{{ content }}</section>),
        multi: true
      )

    code = """
    {% if project and project.identifier %}{% assign e = project.identifier | get_entry %}{% endif %}
    <article b-tpl="fallback-object">
      <div class="media">
        {% ref refs.media %}
        {% hide %}{% if refs.media.active == false %}{% if e %}<div class="entry-fallback">{{ e.title }}</div>{% else %}<div class="media-fallback">FALLBACK MEDIA</div>{% endif %}{% endif %}{% endhide %}
      </div>
      {% headless_ref refs.text %}
      {% if refs.text.active %}<div class="text">{{ refs.text.data.data.text }}</div>{% else %}<div class="text-fallback">FALLBACK TEXT</div>{% endif %}
    </article>
    """

    link = %{type: "link", key: "project", label: "Project", link_type: "identifier", link_allow_custom_text: true}

    object_module =
      Fixtures.module!(c.current_user, "Fallback Object", code,
        parent_id: group.id,
        multi: true,
        refs: [
          Fixtures.ref("media", %{type: "picture", data: %{}}),
          Fixtures.ref("text", %{type: "text", data: %{text: "Caption body"}})
        ],
        vars: [link]
      )

    multi = insert_block_row!(c, %{module: group, type: :module})

    object =
      insert_block_row!(c, %{
        module: object_module,
        type: :module_entry,
        parent: multi,
        refs: Enum.map(object_module.refs, &ref_row/1),
        vars: [Map.new(link, fn {k, v} -> {to_string(k), v} end)]
      })

    %{object: object}
  end

  defp ref_row(ref),
    do: %{
      "uid" => Brando.Utils.generate_uid(),
      "name" => ref.name,
      "data" => Map.from_struct(ref.data) |> Map.update!(:data, &Map.from_struct/1)
    }

  defp insert_root!(c, module, type), do: insert_block_row!(c, %{module: module, type: type})

  # A saved block, a root block of the page unless it has a `parent`
  defp insert_block_row!(c, attrs) do
    module = attrs[:module]
    parent = attrs[:parent]

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => to_string(attrs.type),
          "module_id" => module && module.id,
          "multi" => (module && module.multi) || false,
          "parent_id" => parent && parent.id,
          "sequence" => Map.get(attrs, :sequence, 0),
          "creator_id" => c.current_user.id,
          "source" => to_string(Brando.Pages.Page.Blocks),
          "refs" => attrs |> Map.get(:refs, []) |> Enum.with_index(&Map.put(&1, "sequence", &2)),
          "vars" => attrs |> Map.get(:vars, []) |> Enum.with_index(&Map.put(&1, "sequence", &2))
        },
        c.current_user
      )
      |> Repo.insert!()

    unless parent do
      Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: c.page.id, block_id: block.id, sequence: block.sequence})
    end

    block
  end

  defp select_var(key, value, values),
    do: %{type: "select", key: key, label: key, value: value, options: Enum.map(values, &%{label: &1, value: &1})}

  defp insert_block!(c, module, opts \\ []),
    do: Brando.Test.Blocks.insert_block(c.page, module, Keyword.put(opts, :user, c.current_user))

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp set_child(view, uid, path, value), do: set_any(view, uid, "child_block", path, value)

  # A change to one field of a block's form, as the browser sends it
  defp set_any(view, uid, form, path, value) do
    selector = "##{form}_form-#{uid}"

    params =
      view
      |> render()
      |> form_params(selector)
      |> put_in(path, value)
      |> Map.put("_target", path)

    view |> element(selector) |> render_change(params)
  end

  # A button whose click dispatches `change` on its form, as "Add parameter"
  # does: the browser posts the form with the button's own name and value
  defp click_change(view, form, button) do
    html = render(view)
    [{"button", attrs, _}] = html |> Floki.parse_document!() |> Floki.find("#{form} #{button}")
    attrs = Map.new(attrs)
    assert Jason.decode!(attrs["phx-click"]) == [["dispatch", %{"event" => "change"}]]

    params =
      Plug.Conn.Query.encode(form_params(html, form)) <>
        "&" <> URI.encode_query([{attrs["name"], attrs["value"]}])

    target = attrs["name"] |> String.trim_trailing("[]") |> String.split(["[", "]"], trim: true)
    view |> element(form) |> render_change(params |> Plug.Conn.Query.decode() |> Map.put("_target", target))
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
  end

  defp save_and_stay(view) do
    push_save(view, "page_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token})
    settle(view)
  end

  # The HTML of the first preview render in `events` that `accept?` takes:
  # a block's (`update_block`), the page's `<main>` (`update`, `rerender`),
  # or the cached page a `reload` loads.
  defp assert_preview(key, accept?, events \\ ~w(update update_block rerender reload)),
    do: await_preview(key, fn event, _payload, html -> event in events and accept?.(html) end)

  # The HTML of the first `update_block` for the block `uid` that `accept?`
  # takes: the iframe puts a block's patch where that uid is
  defp assert_block_preview(key, uid, accept?),
    do:
      await_preview(key, fn event, payload, html -> event == "update_block" and payload.uid == uid and accept?.(html) end)

  defp await_preview(
         key,
         match?,
         deadline \\ System.monotonic_time(:millisecond) + ExUnit.configuration()[:assert_receive_timeout],
         seen \\ []
       ) do
    receive do
      %Broadcast{event: event, payload: payload} ->
        html = sent_html(key, event, payload)

        if is_binary(html) and match?.(event, payload, html),
          do: html,
          else: await_preview(key, match?, deadline, [{event, payload[:uid], html} | seen])
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        flunk("no preview render was accepted; sent: #{inspect(Enum.reverse(seen), pretty: true)}")
    end
  end

  # The texts of the regions' paragraphs, in order: the sidebar's, the related's
  defp regions(html), do: {texts(html, ".region-preview aside p"), texts(html, ".region-preview section p")}

  defp texts(html, selector), do: html |> Floki.parse_document!() |> Floki.find(selector) |> Enum.map(&Floki.text/1)

  defp sent_html(key, "reload", _payload) do
    {:ok, document} = Brando.LivePreview.get_cache(key)
    document
  end

  defp sent_html(_key, _event, payload), do: payload[:html] || payload[:rendered_html]
end

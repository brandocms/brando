defmodule BrandoAdmin.BlockActionsStoreTest do
  # What an action does with a block comes from the block field's store: the
  # block, the blocks in it and the block it is in need no component in the
  # page (`unmount_block/2`).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1, in_order: 2, rows: 1, shared_edit: 4, type_shared: 4]
  import Brando.Test.Combinations
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2]

  alias Brando.BlockFixtures
  alias Brando.BlockMedia
  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.BlockField
  alias Phoenix.Socket.Broadcast

  @name ~w(child_block vars 0 value)
  @body ~w(child_block refs 0 data data text)
  @cell ~w(child_block table_rows 0 vars 0 value)

  # `box` holds a text with a footnote, a multi block with two entries and a
  # table with two rows. `other` holds one text.
  setup %{current_user: user} = c do
    put_test_env(:collaborative_text, Map.get(c, :shared, false))

    text_ref =
      Fixtures.ref("body", %{type: "text", data: %{text: "Default", footnotes: true, footnote_module_set: "all"}})

    plain = Fixtures.module!(user, "Plain", "{% ref refs.body %}", refs: [body_ref()])
    text = Fixtures.module!(user, "Text", "{% ref refs.body %}", refs: [text_ref])
    team = Fixtures.module!(user, "Team", "<section>{{ content }}</section>", multi: true)

    member =
      Fixtures.module!(user, "Member", "<h3>{{ name }}</h3>",
        parent_id: team.id,
        vars: [%{type: "string", key: "name", label: "Name", value: "Member"}]
      )

    template = Repo.insert!(%Brando.Content.TableTemplate{uid: uid(), name: "People"})

    Repo.insert!(%Brando.Content.Var{
      type: :string,
      key: "cell",
      label: %{"en" => "Cell"},
      table_template_id: template.id
    })

    table = Fixtures.module!(user, "People", "<table></table>", table_template_id: template.id)

    page = Factory.insert(:page, creator: user, title: "Store", uri: "store-#{System.unique_integer([:positive])}")
    uids = Map.new(~w(box text note note_text team ann bob table other last)a, &{&1, uid()})

    insert_root!(user, page, 0, %{
      "uid" => uids.box,
      "type" => "container",
      "children" => [
        %{
          "uid" => uids.text,
          "module_id" => text.id,
          "refs" => [
            text_params(~s(<p>Body<sup data-footnote-uid="#{uids.note}">1</sup></p>), %{
              "footnotes" => true,
              "footnote_module_set" => "all"
            })
          ],
          "children" => [
            %{
              "uid" => uids.note,
              "type" => "slot",
              "slot_kind" => "footnote",
              "slot_name" => "body",
              "slot_module_set" => "all",
              "children" => [
                %{"uid" => uids.note_text, "module_id" => plain.id, "refs" => [text_params("<p>Note</p>")]}
              ]
            }
          ]
        },
        %{
          "uid" => uids.team,
          "module_id" => team.id,
          "multi" => true,
          "children" =>
            for {key, name} <- [ann: "Ann", bob: "Bob"] do
              %{
                "uid" => uids[key],
                "type" => "module_entry",
                "module_id" => member.id,
                "vars" => [string_var("name", name)]
              }
            end
        },
        %{
          "uid" => uids.table,
          "module_id" => table.id,
          "table_rows" => for(name <- ~w(Alba Beta), do: %{"vars" => [string_var("cell", name)]})
        }
      ]
    })

    insert_root!(user, page, 1, %{
      "uid" => uids.other,
      "type" => "container",
      "children" => [%{"uid" => uids.last, "module_id" => plain.id, "refs" => [text_params("<p>Last</p>")]}]
    })

    {:ok, page: page, uids: uids, member: member, plain: plain, team: team}
  end

  describe "a block with unsaved work in the blocks in it" do
    for mounted? <- [true, false] do
      @tag mounted?: mounted?
      test "is duplicated whole, its blocks #{if mounted?, do: "mounted", else: "not mounted"}", c do
        view = c |> open() |> edit(c)
        unless c.mounted?, do: unmount_children(view, c.uids.box)

        click(view, c.uids.box, "duplicate_block")
        save(view)

        assert [box, copy, _other] = saved(c.page)
        assert_copy(box, copy)
        assert_edited(copy)
      end

      @tag mounted?: mounted?
      test "is copied and pasted whole, its blocks #{if mounted?, do: "mounted", else: "not mounted"}", c do
        view = c |> open() |> edit(c)
        unless c.mounted?, do: unmount_children(view, c.uids.box)

        click(view, c.uids.box, "copy_block")
        view |> element(".blocks-content > .block-plus-wrapper .block-paste") |> render_click()
        save(view)

        assert [box, _other, copy] = saved(c.page)
        assert_copy(box, copy)
        assert_edited(copy)
      end
    end

    test "is duplicated inside its parent, below itself", c do
      view = c |> open() |> edit(c)
      unmount_children(view, c.uids.team)
      click(view, c.uids.team, "duplicate_block")

      assert [text, team, copied, table] = shown_children(view, c.uids.box)
      assert [text, team, table] == [c.uids.text, c.uids.team, c.uids.table]
      assert Enum.map(shown_children(view, copied), &shown_name(view, &1)) == ["Ann typed", "Bob", "New"]

      save(view)
      assert [%{children: [_text, team, copy, _table]}, _other] = saved(c.page)
      assert_copy(team, copy)
    end

    test "one without blocks is duplicated below itself too", c do
      view = open(c)
      set(view, c.uids.ann, @name, "Ann typed")
      click(view, c.uids.ann, "duplicate_block")

      assert [ann, _copy, bob] = shown_children(view, c.uids.team)
      assert [ann, bob] == [c.uids.ann, c.uids.bob]
      save(view)
      assert c.page |> saved() |> team_names() == ["Ann typed", "Ann typed", "Bob"]
    end

    test "takes what a colleague has typed in them", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      unmount_children(view, c.uids.box)
      set(colleague, c.uids.bob, @name, "Bob from the colleague")
      set(colleague, c.uids.note_text, @body, "<p>Note from the colleague</p>")
      # Nothing in this page can show it, so the block field is asked
      await(fn -> Map.has_key?(field_assigns(view).block_ops.diffs, c.uids.note_text) end)

      click(view, c.uids.box, "duplicate_block")
      save(view)

      assert [box, copy, _other] = saved(c.page)
      assert_copy(box, copy)
      assert [%{children: [%{children: [note]}]}, %{children: [_ann, bob]}, _table] = copy.children
      assert text(note) == "<p>Note from the colleague</p>"
      assert name(bob) == "Bob from the colleague"
    end

    @tag :shared
    test "takes the shared text of a field that is being typed in", c do
      view = open(c)
      type_shared(view, "#child_block_form-#{c.uids.ann}", @name, "Shared ")
      click(view, c.uids.team, "duplicate_block")
      save(view)

      assert [%{children: [_text, team, copy, _table]}, _other] = saved(c.page)
      assert Enum.map(team.children, &name/1) == ["Shared Ann", "Bob"]
      assert_copy(team, copy)
    end
  end

  # The action comes from somewhere else than the block: the outline, the
  # picker, a menu of the field, an upload that failed
  describe "a parent that is not mounted" do
    test "takes a new block, a pasted one and a copy", c do
      view = open(c)
      click(view, c.uids.last, "copy_block")
      # The picker is opened from the container before it goes
      view |> element("#block-#{c.uids.box} > .block-plus-wrapper .block-plus") |> render_click()
      unmount_block(view, c.uids.box)

      view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{c.plain.id}"])) |> render_click()
      to_field(view, event: "paste_child_block", uid: c.uids.box)
      to_field(view, event: "duplicate_block", uid: c.uids.bob)
      save(view)

      assert [%{children: [_text, team, _table, inserted, pasted]}, _other] = saved(c.page)
      assert Enum.map(team.children, &name/1) == ["Ann", "Bob", "Bob"]
      assert {inserted.module_id, text(inserted)} == {c.plain.id, "Default"}
      assert text(pasted) == "<p>Last</p>"
    end

    test "takes nothing once a colleague has removed it, and the editor is told", c do
      Brando.endpoint().subscribe("user:#{c.current_user.id}")
      view = open(c)
      colleague = c |> colleague() |> open()
      view |> element("#block-#{c.uids.box} > .block-plus-wrapper .block-plus") |> render_click()
      click(colleague, c.uids.box, "delete_block")
      await(fn -> not has_element?(view, "#base-#{c.uids.box}") end)

      view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{c.plain.id}"])) |> render_click()
      assert_receive %Broadcast{event: "toast", payload: %{payload: "Another editor removed the block" <> _}}
      save(view)
      assert [%{uid: other}] = saved(c.page)
      assert other == c.uids.other
    end

    test "has its blocks reordered from the outline, and the move undone", c do
      view = open(c)
      unmount_block(view, c.uids.box)
      outline(view, c.uids.table, 2, 0, c.uids.box, c.uids.box)
      assert outlined(view, c.uids.box) == [c.uids.table, c.uids.text, c.uids.team]

      outline(view, c.uids.ann, 0, 1, c.uids.team, c.uids.team)
      assert outlined(view, c.uids.team) == [c.uids.bob, c.uids.ann]

      view |> element("[data-testid=block-moved] .block-bin-undo") |> render_click()
      save(view)

      assert BlockFixtures.saved_children(c.uids.box) == [c.uids.table, c.uids.text, c.uids.team]
      assert BlockFixtures.saved_children(c.uids.team) == [c.uids.ann, c.uids.bob]
    end

    test "gives a block to another one that is not mounted either", c do
      view = open(c)
      set(view, c.uids.text, @body, "<p>Typed</p>")
      unmount_block(view, c.uids.box)
      unmount_block(view, c.uids.other)
      outline(view, c.uids.text, 0, 1, c.uids.box, c.uids.other)
      save(view)

      assert BlockFixtures.saved_children(c.uids.box) == [c.uids.team, c.uids.table]
      assert BlockFixtures.saved_children(c.uids.other) == [c.uids.last, c.uids.text]
      assert [_box, %{children: [_last, moved]}] = saved(c.page)
      assert text(moved) == "<p>Typed</p>"
      assert [%{type: :slot, children: [_note]}] = moved.children
    end

    test "loses a deleted block, which comes back with undo", c do
      view = open(c)
      set(view, c.uids.bob, @name, "Bob typed")
      unmount_block(view, c.uids.box)
      to_field(view, event: "delete_block", uid: c.uids.ann)
      to_field(view, event: "delete_block", uid: c.uids.bob)
      view |> element("#block-field-blocks-bin .block-bin-undo") |> render_click()
      save(view)

      assert c.page |> saved() |> team_names() == ["Bob typed"]
    end
  end

  test "the picker offers a container and a fragment only for a place at the root", c do
    view = open(c)
    offered = fn -> attributes(view, ".module-picker-extras button", "phx-click") |> length() end

    view |> element("#block-#{c.uids.box} > .block-plus-wrapper .block-plus") |> render_click()
    assert offered.() == 0
    view |> element("#base-block-#{c.uids.box} > .block-plus-wrapper .block-plus") |> render_click()
    assert offered.() == 2
  end

  # The link dialog offers them (`tiptap_link_dialog` in assets/src/hooks/TipTap)
  test "the page has the anchor of every block that has one", %{current_user: user} = c do
    fragment = Factory.insert(:fragment, creator: user, language: :en)
    uid = uid()

    insert_root!(user, c.page, 2, %{"uid" => uid, "type" => "fragment", "fragment_id" => fragment.id, "anchor" => "hours"})

    view = open(c)
    anchors = fn -> attributes(view, "[data-block-anchor]", "data-block-anchor") end
    await(fn -> anchors.() == ["hours"] end)

    set(view, c.uids.box, ~w(entry_block block anchor), "rooms")
    set(view, c.uids.text, ~w(child_block anchor), "prices")
    settle(view)
    assert anchors.() == ["rooms", "prices", "hours"]
    set(view, c.uids.text, ~w(child_block anchor), "")
    settle(view)
    assert anchors.() == ["rooms", "hours"]
  end

  describe "collapsing from the field's menu" do
    test "reaches every root block, mounted or not", c do
      view = open(c)
      unmount_block(view, c.uids.other)
      menu(view, "collapse_root_blocks")

      assert has_element?(view, "#base-block-#{c.uids.box}.collapsed")
      save(view)
      assert Enum.map(saved(c.page), & &1.collapsed) == [true, true]

      view = open(c)
      assert has_element?(view, "#base-block-#{c.uids.other}.collapsed")
      unmount_block(view, c.uids.box)
      menu(view, "expand_root_blocks")
      refute has_element?(view, "#base-block-#{c.uids.other}.collapsed")
      save(view)
      assert Enum.map(saved(c.page), & &1.collapsed) == [false, false]
    end

    test "reaches the entries of a multi block, and keeps what they hold unsaved", c do
      row = insert_root!(c.current_user, c.page, 2, team_params(c, [{"Cid", uid()}, {"Dee", uid()}]))
      [cid, dee] = BlockFixtures.saved_children(row.uid)
      view = open(c)
      set(view, cid, @name, "Cid typed")
      unmount_block(view, dee)
      menu(view, "collapse_multi_children")

      assert has_element?(view, "#base-block-#{cid}.collapsed.dirty")
      assert shown_name(view, cid) == "Cid typed"
      save(view)

      assert [_box, _other, %{collapsed: false, children: children}] = saved(c.page)
      assert Enum.map(children, &{name(&1), &1.collapsed}) == [{"Cid typed", true}, {"Dee", true}]
    end

    test "keeps the error a field shows", c do
      dated =
        Fixtures.module!(c.current_user, "Dated", "{{ born }}", vars: [%{type: "date", key: "born", label: "Born"}])

      var = %{"type" => "date", "key" => "born", "label" => "Born", "value" => "1980-01-01"}
      row = insert_root!(c.current_user, c.page, 2, %{"uid" => uid(), "module_id" => dated.id, "vars" => [var]})
      view = open(c)
      set(view, row.uid, ~w(entry_block block vars 0 value), "the eighties")
      assert has_element?(view, "#entry_block_form-#{row.uid} .field-error")

      menu(view, "collapse_root_blocks")
      assert has_element?(view, "#base-block-#{row.uid}.collapsed .field-error")
    end

    test "is one change of one field for a colleague typing in the block", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      menu(view, "collapse_root_blocks")
      set(view, c.uids.ann, @name, "Ann typed")
      await(fn -> has_element?(colleague, "#base-block-#{c.uids.box}.collapsed") end)
      await(fn -> shown_name(colleague, c.uids.ann) == "Ann typed" end)

      {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(EditSession.ref_for(c.page)), :blocks)
      assert state.diffs[c.uids.box] == %{"block" => %{"collapsed" => true}}
    end
  end

  test "a root block that a change leaves as it was is not rendered again", c do
    view = open(c)
    test = self()
    handler = {__MODULE__, make_ref()}

    # Every block of every open form is told of a module that is updated, by
    # another test too
    :telemetry.attach(
      handler,
      [:phoenix, :live_component, :update, :start],
      fn _event, _measurements, %{component: component, assigns_sockets: updates}, _config ->
        if self() == view.pid and component == BrandoAdmin.Components.Form.Block do
          for {assigns, _socket} <- updates, assigns[:event] != "module_updated", do: send(test, {:updated, assigns.id})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    click(view, c.uids.other, "duplicate_block")

    assert [_box, _other, copy] = attributes(view, "#block-field-blocks > .entry-block", "data-uid")
    updated = received_updates()
    assert "block-#{copy}" in updated
    assert Enum.reject(updated, &String.starts_with?(&1, "block-#{copy}")) == []
  end

  defp received_updates do
    receive do
      {:updated, id} -> [id | received_updates()]
    after
      0 -> []
    end
  end

  describe "opening a note" do
    setup c, do: Brando.endpoint().subscribe("user:#{c.current_user.id}")

    test "finds the note in the store when the text's own list of blocks lacks it", c do
      view = open(c)
      unmount_children(view, c.uids.text)
      forget_children(view, c.uids.text)
      open_note(view, c.uids.text, c.uids.note)
      assert open_slot(view, c.uids.text) == c.uids.note
    end

    test "says so for a note the block does not have", c do
      view = open(c)
      open_note(view, c.uids.text, uid())
      assert open_slot(view, c.uids.text) == nil
      assert_receive %Broadcast{event: "toast", payload: %{payload: "This footnote could not be found." <> _}}

      # Another block's blocks are not its notes
      open_note(view, c.uids.text, c.uids.note_text)
      assert open_slot(view, c.uids.text) == nil
    end
  end

  # A flash put in a component is never shown
  describe "adding a note when its module set has no module for one" do
    test "in a block's text says so", c do
      Brando.endpoint().subscribe("user:#{c.current_user.id}")
      ref = Fixtures.ref("body", %{type: "text", data: %{text: "", footnotes: true, footnote_module_set: "Empty"}})
      module = Fixtures.module!(c.current_user, "Unset", "{% ref refs.body %}", refs: [ref])
      text = text_params("<p>Text</p>", %{"footnotes" => true, "footnote_module_set" => "Empty"})
      row = insert_root!(c.current_user, c.page, 2, %{"uid" => uid(), "module_id" => module.id, "refs" => [text]})
      view = open(c)

      view
      |> with_target(cid_of(view, "#entry_block_form-#{row.uid}"))
      |> render_hook("create_footnote", %{"ref_name" => "body", "tiptap_id" => "block-#{text["uid"]}-rich-text"})

      assert_receive %Broadcast{event: "toast", payload: %{payload: "Add a Text module to the Empty module set" <> _}}
      assert shown_children(view, row.uid) == []
    end

    test "in a rich-text field says so" do
      fields = %{intro: %{enabled: true, module_set: "Empty"}}
      socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, footnote_fields: fields)

      assert {:ok, ^socket} = BlockField.update(%{event: "create_footnote", field: :intro, params: %{}}, socket)
      assert_received {:toast, "This field’s footnote module set has no suitable modules." <> _}
    end
  end

  # A block that holds notes renders the whole page, so this one is of its own
  test "a block switched on again shows the unsaved blocks in it in the preview", c do
    row = insert_root!(c.current_user, c.page, 2, team_params(c, [{"Cid", uid()}, {"Dee", uid()}]))
    [cid, _dee] = BlockFixtures.saved_children(row.uid)
    view = open(c)
    set(view, cid, @name, "Cid typed")
    unmount_children(view, row.uid)
    active = ~w(entry_block block active)
    key = open_preview(view)

    set(view, row.uid, active, "false")
    assert patched(key, row.uid) == ""
    set(view, row.uid, active, "true")
    assert patched(key, row.uid) == "<section><h3>Cid typed</h3><h3>Dee</h3></section>"
  end

  # As the SVG field does once a file is dropped on it
  test "a ref that renders its whole block shows the unsaved blocks in it in the preview", c do
    head = Fixtures.ref("head", %{type: "header", data: %{text: "Old", level: 2}})
    code = "<section>{% ref refs.head %}{{ content }}</section>"
    module = Fixtures.module!(c.current_user, "Headed", code, multi: true, refs: [head])
    ref = %{"uid" => uid(), "name" => "head", "data" => %{"type" => "header", "data" => %{"text" => "Old", "level" => 2}}}
    params = c |> team_params([{"Cid", uid()}]) |> Map.merge(%{"module_id" => module.id, "refs" => [ref]})
    row = insert_root!(c.current_user, c.page, 2, params)
    [cid] = BlockFixtures.saved_children(row.uid)
    view = open(c)
    set(view, cid, @name, "Cid typed")
    unmount_children(view, row.uid)
    key = open_preview(view)

    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form.Block,
      id: "block-#{row.uid}",
      event: "update_ref_data",
      ref_name: "head",
      ref_data: %{text: "New", level: 2},
      force_render: true
    )

    assert patched(key, row.uid) == "<section><h2>New</h2><h3>Cid typed</h3></section>"
  end

  # Two events the view had before it handled the first: what the first one
  # sent on is still on its way when the second is handled.
  describe "right after another event" do
    test "a copy holds the picture and the variable the block in it let go of", c do
      box = photo!(c)
      view = open(c)
      fields = for field <- [".picture-block", "[data-var-key=logo]"], do: cid_of(view, field)
      box = block_cid(view, box)

      queue_events(view, fn push ->
        for field <- fields, do: push.(field, "click", "reset_image", %{})
        push.(box, "click", "duplicate_block", %{})
      end)

      save(view)
      assert [_box, _other, %{children: [photo]}, %{children: [copy]}] = saved(c.page)
      assert {images(photo), images(copy)} == {[nil, nil], [nil, nil]}
    end

    test "a block is copied before it is deleted, with what it let go of", c do
      box_uid = photo!(c)
      view = open(c)
      field = cid_of(view, ".picture-block")
      box = block_cid(view, box_uid)

      queue_events(view, fn push ->
        push.(field, "click", "reset_image", %{})
        push.(box, "click", "copy_block", %{})
        push.(box, "click", "delete_block", %{})
      end)

      settle(view)
      view |> element(".blocks-content > .block-plus-wrapper .block-paste") |> render_click()
      save(view)

      assert [_box, _other, %{uid: pasted, children: [photo]}] = saved(c.page)
      assert pasted != box_uid
      assert [nil, image] = images(photo)
      assert image
    end

    @tag :shared
    test "a copy holds the shared text typed", c do
      view = open(c)
      typed = shared_edit(view, "#child_block_form-#{c.uids.ann}", @name, "Shared ")
      [ann, team] = for uid <- [c.uids.ann, c.uids.team], do: block_cid(view, uid)

      queue_events(view, fn push ->
        push.(ann, "hook", "shared_text", typed)
        push.(team, "click", "duplicate_block", %{})
      end)

      save(view)
      assert [%{children: [_text, team, copy, _table]}, _other] = saved(c.page)
      assert Enum.map(team.children, &name/1) == ["Shared Ann", "Bob"]
      assert_copy(team, copy)
    end

    # The block has the entry as it was before it was saved
    @tag :shared
    test "a copy holds the shared text typed, in an entry this form made", c do
      module =
        Fixtures.module!(c.current_user, "Solo", "{{ name }}", vars: [%{type: "string", key: "name", label: "Name"}])

      uri = "made-#{System.unique_integer([:positive])}"
      {view, _html} = live_form(c.conn, "/admin/pages/create")

      view
      |> form("#page_form_form", %{"page" => %{"title" => "Made", "uri" => uri}})
      |> render_change()

      await_selector(view, "[data-testid=all-modules]")
      view |> element("[data-testid=all-modules]") |> render_click()
      pick(view, module)
      [uid] = roots(view)
      save_and_stay(view)
      page = Repo.get_by!(Page, uri: uri)

      typed = shared_edit(view, "#entry_block_form-#{uid}", ~w(entry_block block vars 0 value), "Shared")
      solo = block_cid(view, uid)

      queue_events(view, fn push ->
        push.(solo, "hook", "shared_text", typed)
        push.(solo, "click", "duplicate_block", %{})
      end)

      save(view)
      assert Enum.map(saved(page), &name/1) == ["Shared", "Shared"]
    end

    test "a copy holds what a colleague typed", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      team = block_cid(view, c.uids.team)

      queue_events(view, fn push ->
        set(colleague, c.uids.bob, @name, "Bob typed")
        in_session(colleague, c)
        push.(team, "click", "duplicate_block", %{})
      end)

      save(view)
      assert [%{children: [_text, team, copy, _table]}, _other] = saved(c.page)
      assert Enum.map(team.children, &name/1) == ["Ann", "Bob typed"]
      assert_copy(team, copy)
    end

    for order <- [[:copy, :drag], [:drag, :copy]] do
      @tag order: order
      test "a #{Enum.join(order, " and then a ")} are shown as the store has them", c do
        view = open(c)
        [ann, team] = for uid <- [c.uids.ann, c.uids.team], do: block_cid(view, uid)

        queue_events(view, fn push ->
          for event <- c.order do
            if event == :copy,
              do: push.(ann, "click", "duplicate_block", %{}),
              else: push.(team, "hook", "reposition", drag(c.uids.bob, c.uids.team, 1, 0))
          end
        end)

        assert_shown_as_saved(c, view, ["Bob", "Ann", "Ann"])
      end
    end

    test "a save writes the copy and the removal asked for just before it", c do
      view = open(c)
      [ann, table] = for uid <- [c.uids.ann, c.uids.table], do: block_cid(view, uid)
      form = cid_of(view, "#page_form-el")
      params = view |> render() |> form_params("#page_form_form") |> Plug.Conn.Query.encode()

      queue_events(view, fn push ->
        push.(ann, "click", "duplicate_block", %{})
        push.(table, "click", "delete_block", %{})
        push.(form, "hook", "save_form", %{"form" => params})
      end)

      assert_push_event(view, "b:submit", %{token: token})
      push_save(view, "page_form", %{"token" => token})
      assert_redirect(view)
      assert [%{children: [_text, team]}, _other] = saved(c.page)
      assert Enum.map(team.children, &name/1) == ["Ann", "Ann", "Bob"]
    end

    test "a new block and then a drag are shown as the store has them", c do
      view = open(c)
      view |> element("#base-block-#{c.uids.bob} > .block-plus-wrapper .block-plus") |> render_click()
      [picker, team] = [cid_of(view, choice(c.member)), block_cid(view, c.uids.team)]
      [module] = attributes(view, choice(c.member), "phx-value-module-id")

      queue_events(view, fn push ->
        push.(picker, "click", "insert_module", %{"module-id" => module})
        push.(team, "hook", "reposition", drag(c.uids.bob, c.uids.team, 1, 0))
      end)

      assert_shown_as_saved(c, view, ["Bob", "Ann", "Member"])
    end
  end

  describe "a note or a region" do
    setup c do
      refs = [
        Fixtures.ref("body", %{type: "text", data: %{text: "", footnotes: true, footnote_module_set: "all"}}),
        Fixtures.ref("side", %{type: "blocks", data: %{module_set: "all"}})
      ]

      module = Fixtures.module!(c.current_user, "Aside", "{% ref refs.body %}{% ref refs.side %}", refs: refs)
      side = %{"uid" => uid(), "name" => "side", "data" => %{"type" => "blocks", "data" => %{"module_set" => "all"}}}
      note = uid()
      params = %{"uid" => uid(), "module_id" => module.id, "refs" => [noted(note), side], "children" => [note(c, note)]}
      row = insert_root!(c.current_user, c.page, 2, params)
      view = open(c)
      {:ok, row: row.uid, note: note, view: view, cid: block_cid(view, row.uid)}
    end

    # A visit to a block in it goes on with the answer (`Form/visitBlock.js`)
    test "opens with the answer to the click", c do
      open = %{"uid" => c.note, "ref_name" => "body"}
      assert c.view |> with_target(c.cid) |> render_hook("open_footnote", open) =~ "block-slot-drawer visible"
      assert opened(c.view) == [{"footnote", c.note}]
    end

    # The block asks its field for a note its own list lacks
    for listed? <- [true, false] do
      @tag listed?: listed?
      test "closed before it opened stays closed (in the block's list: #{listed?})", c do
        unless c.listed?, do: forget_children(c.view, c.row)

        queue_events(c.view, fn push ->
          push.(c.cid, "hook", "open_footnote", %{"uid" => c.note, "ref_name" => "body"})
          push.(c.cid, "click", "close_block_slot", %{"slot_uid" => c.note})
        end)

        assert open_slot(c.view, c.row) == nil
        queue_events(c.view, & &1.(c.cid, "hook", "open_footnote", %{"uid" => c.note, "ref_name" => "body"}))
        settle(c.view)
        assert open_slot(c.view, c.row) == c.note
      end

      @tag listed?: listed?
      test "opened after another one is the one that is open (in the block's list: #{listed?})", c do
        unless c.listed?, do: forget_children(c.view, c.row)

        queue_events(c.view, fn push ->
          push.(c.cid, "hook", "open_footnote", %{"uid" => c.note, "ref_name" => "body"})
          push.(c.cid, "click", "open_block_slot", %{"ref_name" => "side"})
        end)

        settle(c.view)
        assert [{"region", side}] = opened(c.view)
        assert open_slot(c.view, c.row) == side
      end
    end
  end

  describe "a note no text points to" do
    setup c do
      module = Repo.get_by!(Block, uid: c.uids.text).module_id
      note = uid()
      params = %{"uid" => uid(), "module_id" => module, "refs" => [noted(nil)], "children" => [note(c, note)]}
      {:ok, row: insert_root!(c.current_user, c.page, 2, params).uid, note: note}
    end

    test "is deleted from the block's list of them", c do
      view = open(c)
      view |> element("#unused-collections-#{c.row} [phx-click=delete_unused_collection]") |> render_click()
      settle(view)
      assert shown_children(view, c.row) == []
      save(view)
      assert [_box, _other, %{children: []}] = saved(c.page)
    end

    test "is kept once a colleague points to it again", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      row = block_cid(view, c.row)

      queue_events(view, fn push ->
        set(colleague, c.row, ~w(entry_block block refs 0 data data text), noted_text(c.note, "Back"))
        in_session(colleague, c)
        push.(row, "click", "delete_unused_collection", %{"uid" => c.note})
      end)

      save(view)
      assert [_box, _other, row] = saved(c.page)
      assert {notes(row), marked(row)} == {[c.note], [c.note]}
    end
  end

  describe "a block moved to another parent" do
    test "keeps what a colleague typed in it before the move", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      field = field_cid(view)

      queue_events(view, fn push ->
        set(colleague, c.uids.text, @body, noted_text(c.uids.note, "Theirs"))
        set(colleague, c.uids.note_text, @body, "<p>Their note</p>")
        in_session(colleague, c)
        push.(field, "hook", "outline_reposition", move(c.uids.text, c.uids.box, c.uids.other))
      end)

      save(view)
      assert_moved_text(c)
    end

    test "keeps what a colleague typed in it before they heard of the move", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      set(view, c.uids.text, ~w(child_block description), "Mine")
      session = in_session(view, c)
      await(fn -> get_in(shown(colleague, c.uids.text), ~w(child_block description)) == "Mine" end)

      # Both leave for the session before either hears of the other
      :sys.suspend(session)
      render_hook(with_target(view, field_cid(view)), "outline_reposition", move(c.uids.text, c.uids.box, c.uids.other))
      settle(view)
      set(colleague, c.uids.text, @body, noted_text(c.uids.note, "Theirs"))
      set(colleague, c.uids.note_text, @body, "<p>Their note</p>")
      settle(colleague)
      :sys.resume(session)

      await(fn -> get_in(shown(view, c.uids.text), @body) =~ "Theirs" end)
      await(fn -> get_in(shown(view, c.uids.note_text), @body) == "<p>Their note</p>" end)
      # Typed in where it is now
      set(view, c.uids.text, ~w(child_block anchor), "mine")
      save(view)
      assert %{description: "Mine", anchor: "mine"} = assert_moved_text(c)
    end

    test "keeps the cells changed in it before and after the move", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      field = field_cid(view)

      queue_events(view, fn push ->
        set(colleague, c.uids.table, @cell, "Alba theirs")
        in_session(colleague, c)
        push.(field, "hook", "outline_reposition", move(c.uids.table, c.uids.box, c.uids.other))
      end)

      await(fn -> get_in(shown(view, c.uids.table), @cell) == "Alba theirs" end)
      set(view, c.uids.table, ~w(child_block table_rows 1 vars 0 value), "Beta mine")
      save(view)

      assert [_box, %{children: [table, _last]}] = saved(c.page)
      assert Enum.map(table.table_rows, &hd(&1.vars).value) == ["Alba theirs", "Beta mine"]
    end

    test "keeps the image a colleague put in its gallery", c do
      {box, album, [first, second]} = album!(c, "ref")
      view = open(c)
      colleague = c |> colleague() |> open()
      field = field_cid(view)

      queue_events(view, fn push ->
        add_image(colleague, album, second)
        in_session(colleague, c)
        push.(field, "hook", "outline_reposition", move(album, box, c.uids.other))
      end)

      save(view)
      assert [_box, %{children: [album, _last]}, %{children: []}] = saved(c.page)
      assert in_gallery(album) == [first.id, second.id]
    end

    test "keeps what is typed in it while a save writes the move", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      outline(view, c.uids.text, 0, 0, c.uids.box, c.uids.other)
      await(fn -> hd(shown_children(colleague, c.uids.other)) == c.uids.text end)

      # The save has read the blocks, and writes this one as a new row
      view |> element("#page_form_form") |> render_submit()
      assert_push_event(view, "b:submit", %{}, 5_000)
      set(colleague, c.uids.text, @body, noted_text(c.uids.note, "Theirs"))
      set(colleague, c.uids.note_text, @body, "<p>Their note</p>")
      in_session(colleague, c)
      view |> element("#page_form_form") |> render_submit()
      assert_redirect(view)

      in_session(colleague, c)
      save(colleague)
      assert_moved_text(c)
    end

    test "is the row it was when it is moved back, with what was typed on the way", c do
      view = open(c)
      set(view, c.uids.text, ~w(child_block description), "Before")
      outline(view, c.uids.text, 0, 0, c.uids.box, c.uids.other)
      settle(view)
      set(view, c.uids.text, @body, noted_text(c.uids.note, "There"))
      outline(view, c.uids.text, 0, 0, c.uids.other, c.uids.box)
      settle(view)
      set(view, c.uids.text, ~w(child_block anchor), "back")
      id = Repo.get_by!(Block, uid: c.uids.text).id
      save(view)

      assert [%{children: [text, _team, _table]}, _other] = saved(c.page)
      assert %{id: ^id, description: "Before", anchor: "back", children: [%{children: [_note]}]} = text
      assert text(text) == noted_text(c.uids.note, "There")
    end

    @tag :shared
    test "keeps the shared text typed in it before and after the move", c do
      row = insert_root!(c.current_user, c.page, 2, team_params(c, [{"Cid", uid()}]))
      view = open(c)
      colleague = c |> colleague() |> open()
      type_shared(colleague, "#child_block_form-#{c.uids.ann}", @name, "Theirs ")
      in_session(colleague, c)
      outline(view, c.uids.ann, 0, 0, c.uids.team, row.uid)
      await(fn -> hd(shown_children(view, row.uid)) == c.uids.ann end)
      type_shared(view, "#child_block_form-#{c.uids.ann}", @name, "Mine ")
      save(view)

      assert [_box, _other, %{children: [ann, _cid]}] = saved(c.page)
      assert name(ann) == "Mine Theirs Ann"
    end
  end

  test "a copied block keeps the gallery of its variable, as one of its own", c do
    {box, _album, [first, _]} = album!(c, "var")
    view = open(c)
    click(view, box, "duplicate_block")
    save(view)

    assert [_box, _other, %{children: [album]}, %{children: [copy]}] = saved(c.page)
    assert {in_gallery(album), in_gallery(copy)} == {[first.id], [first.id]}
    assert hd(album.vars).gallery_id != hd(copy.vars).gallery_id
  end

  # The editor has no fields for such a ref, and a copy no saved row to keep it in
  test "a copy keeps a ref its module shows only sometimes, when it is typed in", c do
    refs = [body_ref(), Fixtures.ref("more", %{type: "text", data: %{text: "Default"}})]
    code = "{% ref refs.body %}{% if more %}{% ref refs.more %}{% endif %}"
    module = Fixtures.module!(c.current_user, "Sometimes", code, refs: refs)
    params = [text_params("<p>Body</p>"), %{text_params("<p>More</p>") | "name" => "more"}]
    row = insert_root!(c.current_user, c.page, 2, %{"uid" => uid(), "module_id" => module.id, "refs" => params})
    view = open(c)
    click(view, row.uid, "duplicate_block")
    [_box, _other, _row, copy] = roots(view)
    set(view, copy, ~w(entry_block block refs 0 data data text), "<p>Typed</p>")
    save(view)

    assert [_box, _other, _row, %{uid: ^copy, refs: refs}] = saved(c.page)
    assert Map.new(refs, &{&1.name, &1.data.data.text}) == %{"body" => "<p>Typed</p>", "more" => "<p>More</p>"}
  end

  # Typed on through a save: the page sends the block as it was before the save
  # gave its rows ids, once or more, and then as it is after
  for {[level, times], more?} <- combinations([[:root, :child], [1, 2]]) do
    @tag level: level, times: times, every_combination: more?
    test "a new #{level} typed in all through its first save keeps one of each ref (#{times} sent before)", c do
      view = open(c)
      list = if c.level == :root, do: ".blocks-content", else: "#block-#{c.uids.box}"
      view |> element("#{list} > .block-plus-wrapper .block-plus") |> render_click()
      pick(view, c.plain)
      new = List.last(if c.level == :root, do: roots(view), else: shown_children(view, c.uids.box))
      path = if c.level == :root, do: ~w(entry_block block refs 0 data data text), else: @body
      before = for n <- 1..c.times, do: posted(view, new, path, "<p>During #{n}</p>")
      save_and_stay(view)
      later = posted(view, new, path, "<p>During, and after</p>")
      form = block_cid(view, new)

      queue_events(view, fn push -> for params <- before ++ [later], do: push.(form, "form", "validate_block", params) end)

      save(view)

      assert [%{refs: [_only]} = block] = c.page |> saved() |> Enum.flat_map(&tree/1) |> Enum.filter(&(&1.uid == new))
      assert text(block) == "<p>During, and after</p>"
    end
  end

  # One change sent before the page heard of the save that gave the refs ids: it
  # has no field for `more`, for the region being off or for the image's settings
  for made <- [:copied_root, :copied_child, :moved] do
    @tag made: made
    test "a #{made} typed in during its first save keeps what the page has no fields for", c do
      %{uid: uid, box: box} = sometimes!(c, c.made != :copied_root)
      view = open(c)

      uid =
        case c.made do
          :copied_root ->
            click(view, uid, "duplicate_block")
            List.last(roots(view))

          :copied_child ->
            click(view, uid, "duplicate_block")
            List.last(shown_children(view, box))

          :moved ->
            outline(view, uid, 0, 0, box, c.uids.other)
            uid
        end

      form = if c.made == :copied_root, do: ~w(entry_block block), else: ~w(child_block)
      set(view, uid, form ++ ["description"], "Typed")
      during = posted(view, uid, form ++ ~w(refs 0 data data text), "<p>During</p>")
      save_and_stay(view)
      first = refs_of(uid)
      assert %{"body" => %{text: "<p>Body</p>"}, "more" => %{text: "<p>More</p>"}, "aside" => %{active: false}} = first
      assert %{"album" => %{gallery: {_id, [{_object, _image, %{"alt" => "Its alt"}}]}}} = first

      cid = block_cid(view, uid)
      queue_events(view, fn push -> push.(cid, "form", "validate_block", during) end)
      set(view, uid, form ++ ["anchor"], "after")
      save(view)

      # The same rows, with what was typed
      assert refs_of(uid) == put_in(first["body"].text, "<p>During</p>")
    end
  end

  # The page sends the block with the refs it had, once before it hears that one
  # is gone and once after
  for {[level, by], more?} <- combinations([[:root, :child], [:editor, :colleague, :colleague_who_saved]]) do
    @tag level: level, by: by, shared: true, every_combination: more?
    test "a ref its module dropped stays away from a #{level} once it is reset by the #{by}", c do
      %{uid: uid, module: module} = sometimes!(c, c.level == :child)
      view = open(c)
      other = if c.by == :editor, do: view, else: c |> colleague() |> open()
      form = if c.level == :root, do: ~w(entry_block block), else: ~w(child_block)
      late = posted(view, uid, form ++ ~w(refs 0 data data text), "<p>Late</p>")

      module.refs |> Enum.find(&(&1.name == "more")) |> Repo.delete!()
      Brando.Cache.Query.evict({:ok, module})
      other |> with_target(block_cid(other, uid)) |> render_click("reset_refs", %{})
      in_session(other, c)
      if c.by == :colleague_who_saved, do: save_and_stay(other)
      settle(view)
      cid = block_cid(view, uid)
      queue_events(view, fn push -> push.(cid, "form", "validate_block", late) end)
      set(view, uid, form ++ ["description"], "Typed")
      save(view)

      assert %{"body" => %{text: "Default"}, "album" => %{gallery: nil}} = refs = refs_of(uid)
      assert Map.keys(refs) == ~w(album aside body)
    end
  end

  for {[level, shared], more?} <- combinations([[:root, :child], [true, false]]) do
    @tag level: level, shared: shared, every_combination: more?
    test "refs taken from the module again are a #{level}'s own, shared text #{if shared, do: "on", else: "off"}", c do
      refs = [body_ref(), Fixtures.ref("more", %{type: "text", data: %{text: "More"}})]
      module = Fixtures.module!(c.current_user, "Two texts", "{% ref refs.body %}{% ref refs.more %}", refs: refs)

      [fetched, one, all] =
        for sequence <- 2..4 do
          params = %{"module_id" => module.id, "refs" => [text_params("<p>Body</p>")]}

          if c.level == :root,
            do: insert_root!(c.current_user, c.page, sequence, Map.put(params, "uid", uid())).uid,
            else: c |> in_container!(params) |> elem(1)
        end

      view = open(c)
      ask = fn uid, event, params -> view |> with_target(block_cid(view, uid)) |> render_click(event, params) end
      ask.(fetched, "fetch_missing_refs", %{})
      ask.(one, "reset_ref", %{"id" => "body"})
      ask.(all, "reset_refs", %{})
      save(view)

      texts = fn uid -> Map.new(refs_of(uid), fn {name, ref} -> {name, ref.text} end) end
      assert texts.(fetched) == %{"body" => "<p>Body</p>", "more" => "More"}
      assert texts.(one) == %{"body" => "Default"}
      assert texts.(all) == %{"body" => "Default", "more" => "More"}

      # In the module's order, and the module keeps its own
      form = if c.level == :root, do: ~w(entry_block block refs), else: ~w(child_block refs)
      shown = c |> open() |> render() |> form_params("##{hd(form)}_form-#{all}") |> get_in(form)
      assert for(index <- ~w(0 1), do: get_in(shown, [index | ~w(data data text)])) == ~w(Default More)
      assert Repo.preload(module, :refs, force: true).refs == module.refs
    end
  end

  for {[level, event], more?} <- combinations([[:root, :child], ["reset_refs", "fetch_missing_refs"]]) do
    @tag level: level, event: event, every_combination: more?
    test "a #{level} has each ref once when two editors ask for #{event} at once", c do
      refs = [body_ref(), Fixtures.ref("more", %{type: "text", data: %{text: "More"}})]
      module = Fixtures.module!(c.current_user, "Two texts", "{% ref refs.body %}{% ref refs.more %}", refs: refs)
      params = %{"module_id" => module.id, "refs" => [text_params("<p>Body</p>")]}

      uid =
        if c.level == :root,
          do: insert_root!(c.current_user, c.page, 2, Map.put(params, "uid", uid())).uid,
          else: c |> in_container!(params) |> elem(1)

      views = for c <- [c, colleague(c)], do: open(c)
      ask = fn view -> view |> with_target(block_cid(view, uid)) |> render_click(c.event, %{}) end
      in_order(c.page, for(view <- views, do: fn -> ask.(view) end))
      # Each has heard of the other's by then
      for view <- views, do: in_session(view, c) && settle(view)

      form = if c.level == :root, do: ~w(entry_block block refs), else: ~w(child_block refs)

      shown = fn view -> view |> render() |> form_params("##{hd(form)}_form-#{uid}") |> get_in(form) |> map_size() end
      for view <- views, do: await(fn -> shown.(view) == 2 end)
      save(hd(views))

      names = for ref <- Repo.preload(Repo.get_by!(Block, uid: uid), :refs).refs, do: ref.name
      assert Enum.sort(names) == ~w(body more)
    end
  end

  for level <- [:root, :child] do
    @tag level: level
    test "a text typed in a #{level}'s ref stays when another editor's reset has replaced the ref", c do
      module = Fixtures.module!(c.current_user, "Text", "{% ref refs.body %}", refs: [body_ref()])
      params = %{"module_id" => module.id, "refs" => [text_params("<p>Body</p>")]}

      uid =
        if c.level == :root,
          do: insert_root!(c.current_user, c.page, 2, Map.put(params, "uid", uid())).uid,
          else: c |> in_container!(params) |> elem(1)

      [view, other] = for c <- [c, colleague(c)], do: open(c)
      reset = fn view -> view |> with_target(block_cid(view, uid)) |> render_click("reset_refs", %{}) end
      form = if c.level == :root, do: ~w(entry_block block refs), else: ~w(child_block refs)
      type = fn -> set(view, uid, form ++ ~w(0 data data text), "<p>Typed</p>") end

      in_order(c.page, [fn -> reset.(view) end, fn -> reset.(other) end, type])
      for view <- [view, other], do: in_session(view, c) && settle(view)

      shown = fn view -> view |> render() |> form_params("##{hd(form)}_form-#{uid}") |> get_in(form) end
      for view <- [view, other], do: await(fn -> get_in(shown.(view), ~w(0 data data text)) == "<p>Typed</p>" end)
      assert map_size(shown.(view)) == 1

      save(view)

      assert [%{name: "body", data: %{data: %{text: "<p>Typed</p>"}}}] =
               Repo.get_by!(Block, uid: uid) |> Ecto.assoc(:refs) |> Repo.all()
    end
  end

  for shared <- [true, false] do
    @tag shared: shared
    test "a reset discards a saved ref's text for whoever still sends it, shared text #{if shared, do: "on", else: "off"}",
         c do
      [view, other] = for c <- [c, colleague(c)], do: open(c)
      reset = fn -> view |> with_target(block_cid(view, c.uids.last)) |> render_click("reset_refs", %{}) end

      in_order(c.page, [reset, fn -> set(other, c.uids.last, @body, "<p>Discarded</p>") end])
      for view <- [view, other], do: in_session(view, c) && settle(view)

      shown = fn view -> view |> render() |> form_params("#child_block_form-#{c.uids.last}") |> get_in(@body) end
      for view <- [view, other], do: await(fn -> shown.(view) == "Default" end)

      save(view)
      refs = Repo.get_by!(Block, uid: c.uids.last) |> Ecto.assoc(:refs) |> Repo.all()
      assert for(ref <- refs, do: {ref.name, ref.data.data.text}) == [{"body", "Default"}]
    end
  end

  # A module save that didn't reach the block (`Brando.Content.StaleBlocks`), whose variable
  # is still what it was
  describe "a saved variable that is not what its definition is" do
    setup c do
      options = for {label, value} <- [{"Small", "s"}, {"Large", "l"}], do: option(label, value)
      size = %{type: "select", key: "size", label: "How big", value: "l", options: options}
      note = %{type: "string", key: "note", label: "Note"}
      module = Fixtures.module!(c.current_user, "Sized", "{{ size }}", vars: [size, note])
      %{uid: uid} = insert_root!(c.current_user, c.page, 2, sized(module, uid()))
      {_box, child} = in_container!(c, sized(module, nil))
      Map.merge(c, %{uid: uid, child: child})
    end

    for {name, events, was, typed, now} <- [
          {"reset", [{"reset_var", %{"id" => "size"}}], "Typed", nil, "l"},
          {"reset, from the default it has", [{"reset_var", %{"id" => "size"}}], "l", nil, "l"},
          {"reset with the others, and chosen anew", [{"reset_vars", %{}}], "Typed", "s", "s"},
          {"deleted and fetched", [{"delete_var", %{"id" => "size"}}, {"fetch_missing_vars", %{}}], "Typed", nil, "l"}
        ],
        level <- [:uid, :child] do
      @tag events: events, was: was, typed: typed, now: now, level: level
      test "is that once it is #{name} (#{level}), also when a colleague goes on with what they had", c do
        uid = c[c.level]
        put_size!(uid, type: :string, value: c.was, label: %{"en" => "Size"}, options: [])
        [view, other] = for c <- [c, colleague(c)], do: open(c)
        target = fn -> with_target(view, block_cid(view, uid)) end
        reset = for {event, params} <- c.events, do: fn -> render_click(target.(), event, params) end
        late = if c.was == "l", do: [], else: [fn -> put_var(other, c, "size", "Late") end]
        in_order(c.page, reset ++ late)
        for view <- [view, other], do: in_session(view, c) && settle(view)
        if c.typed, do: put_var(view, c, "size", c.typed)
        put_var(other, c, "note", "Noted")
        settle(view)
        save(view)

        size = var(uid, "size")
        assert {size.type, size.value, size.label["en"]} == {:select, c.now, "How big"}
        assert Enum.map(size.options, & &1.value) == ["s", "l"]
      end
    end

    # A page posts the options of a select by their index, and "10" comes before "2"
    for level <- [:uid, :child] do
      @tag level: level
      test "stays as it is when somebody types in another (#{level})", c do
        uid = c[c.level]
        options = for n <- 1..11, do: %{label: %{"en" => "Number #{n}"}, value: "v#{n}"}
        put_size!(uid, type: :select, value: "v3", options: options)
        view = open(c)
        put_var(view, c, "note", "Noted")
        save(view)
        size = var(uid, "size")
        assert {size.value, length(size.options)} == {"v3", 11}
      end
    end

    defp put_var(view, c, key, value) do
      form = if c.level == :child, do: ["child_block"], else: ["entry_block", "block"]
      vars = view |> render() |> form_params("##{hd(form)}_form-#{c[c.level]}") |> get_in(form ++ ["vars"])
      # A saved one has its ID alone
      id = to_string(var(c[c.level], key).id)
      {index, _var} = Enum.find(vars, fn {_index, var} -> key == var["key"] or id == var["id"] end)
      set(view, c[c.level], form ++ ["vars", index, "value"], value)
    end

    defp option(label, value), do: %{"label" => %{"en" => label}, "value" => value}

    defp sized(module, uid),
      do: %{"uid" => uid, "module_id" => module.id, "vars" => [string_var("size", "s"), string_var("note", "")]}

    defp put_size!(uid, changes), do: uid |> var("size") |> Ecto.Changeset.change(changes) |> Repo.update!()
    defp var(uid, key), do: Repo.get_by!(Block, uid: uid) |> Ecto.assoc(:vars) |> Repo.get_by!(key: key)
  end

  describe "a copy's gallery" do
    test "is written by the save that writes the copy, with an image not saved yet", c do
      {box, album, [first, second]} = album!(c, "ref")
      view = open(c)
      add_image(view, album, second)
      count = galleries()
      click(view, box, "duplicate_block")
      assert galleries() == count
      save(view)

      assert [_box, _other, %{children: [album]}, %{children: [copy]}] = saved(c.page)
      assert {in_gallery(album), in_gallery(copy)} == {[first.id, second.id], [first.id, second.id]}
      assert hd(album.refs).gallery_id != hd(copy.refs).gallery_id
    end

    test "is not written for a parent that is gone", c do
      {box, album, [first, _]} = album!(c, "var")
      view = open(c)
      click(view, album, "copy_block")
      click(view, box, "delete_block")
      count = galleries()
      to_field(view, event: "paste_child_block", uid: box)
      assert galleries() == count

      to_field(view, event: "paste_child_block", uid: c.uids.box)
      save(view)
      assert [%{children: [_text, _team, _table, pasted]}, _other] = saved(c.page)
      assert in_gallery(pasted) == [first.id]
    end

    test "is not written for an account that may only read", c do
      Brando.endpoint().subscribe("user:#{c.current_user.id}")
      {box, album, _images} = album!(c, "var")
      view = open(c)
      click(view, album, "copy_block")
      ignore_authority_news(view)
      c.current_user |> Ecto.Changeset.change(role: :user) |> Repo.update!()
      count = galleries()

      click(view, box, "duplicate_block")
      to_field(view, event: "paste_child_block", uid: box)
      view |> element(".blocks-content > .block-plus-wrapper .block-paste") |> render_click()

      assert galleries() == count
      assert shown_children(view, box) == [album]
      assert roots(view) == [c.uids.box, c.uids.other, box]
      assert_receive %Broadcast{event: "toast", payload: %{payload: "You do not have permission" <> _}}
    end
  end

  describe "a module picked for a place" do
    test "above a root block goes above it, wherever it is by then", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      view |> element("#base-block-#{c.uids.other} > .block-plus-wrapper .block-plus") |> render_click()
      click(colleague, c.uids.box, "duplicate_block")
      await(fn -> length(roots(view)) == 3 end)
      pick(view, c.plain)
      assert [box, _copy, _new, other] = roots(view)
      assert {box, other} == {c.uids.box, c.uids.other}
    end

    test "above a block in a block goes above it, wherever it is by then", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      view |> element("#base-block-#{c.uids.table} > .block-plus-wrapper .block-plus") |> render_click()
      click(colleague, c.uids.text, "duplicate_block")
      await(fn -> length(shown_children(view, c.uids.box)) == 4 end)
      pick(view, c.plain)
      assert [text, _copy, team, new, table] = shown_children(view, c.uids.box)
      assert [text, team, table] == [c.uids.text, c.uids.team, c.uids.table]
      assert_push_event(view, "b:visit_block", %{uid: ^new})
    end

    test "at the end goes last, and so does one above a block that is gone", c do
      view = open(c)
      colleague = c |> colleague() |> open()
      view |> element("#block-#{c.uids.box} > .block-plus-wrapper .block-plus") |> render_click()
      click(colleague, c.uids.table, "duplicate_block")
      await(fn -> length(shown_children(view, c.uids.box)) == 4 end)
      pick(view, c.plain)
      assert [text, team, table, _copy, _new] = before = shown_children(view, c.uids.box)
      assert [text, team, table] == [c.uids.text, c.uids.team, c.uids.table]

      view |> element("#base-block-#{team} > .block-plus-wrapper .block-plus") |> render_click()
      click(colleague, team, "delete_block")
      await(fn -> team not in shown_children(view, c.uids.box) end)
      pick(view, c.plain)
      assert Enum.drop(shown_children(view, c.uids.box), -1) == before -- [team]
    end
  end

  for level <- [:root, :entry] do
    @tag level: level
    test "a #{level} collapsed with its own button and expanded from the menu stays expanded", c do
      row = insert_root!(c.current_user, c.page, 2, team_params(c, [{"Cid", uid()}]))
      [cid] = BlockFixtures.saved_children(row.uid)

      {uid, block, event} =
        if c.level == :root,
          do: {row.uid, ~w(entry_block block), "expand_root_blocks"},
          else: {cid, ~w(child_block), "expand_multi_children"}

      view = open(c)
      set(view, uid, block ++ ["description"], "Typed")
      set(view, uid, block ++ ["collapsed"], "true")
      menu(view, event)
      set(view, uid, block ++ ["description"], "Typed again")
      save(view)

      assert [_box, _other, row] = saved(c.page)
      block = row |> tree() |> Enum.find(&(&1.uid == uid))
      assert {block.collapsed, block.description} == {false, "Typed again"}
    end
  end

  # What the preview is sent for the block next, without the markers around
  # the blocks and the space between them
  defp patched(key, uid) do
    topic = "live_preview:" <> key
    assert_receive %Broadcast{topic: ^topic, event: "update_block", payload: %{uid: ^uid, rendered_html: html}}
    html |> String.replace(~r/<!--.*?-->/s, "") |> String.replace(~r/>\s+</, "><") |> String.trim()
  end

  ## What the saved rows hold

  defp saved(page), do: page |> rows() |> Enum.map(& &1.block)

  # Another row all the way down, with the same content
  defp assert_copy(original, copy) do
    assert content(copy) == content(original)
    assert MapSet.disjoint?(MapSet.new(identities(copy)), MapSet.new(identities(original)))
    assert notes(copy) == marked(copy)
  end

  defp assert_edited(%{children: [text, team, table]}) do
    assert text(text) =~ "Body"
    assert [%{type: :slot, children: [note]}] = text.children
    assert text(note) == "<p>Note typed</p>"
    assert Enum.map(team.children, &name/1) == ["Ann typed", "Bob", "New"]
    assert Enum.map(table.table_rows, &hd(&1.vars).value) == ["Alba typed", "Beta"]
  end

  defp content(block) do
    %{
      fields: Map.take(block, [:type, :module_id, :multi, :active, :collapsed, :slot_kind, :slot_name, :slot_module_set]),
      vars: Enum.map(block.vars, &{&1.key, &1.value}),
      refs: Enum.map(block.refs, &{&1.name, String.replace(&1.data.data.text, ~r/uid="[^"]+"/, "")}),
      rows: Enum.map(block.table_rows, fn row -> Enum.map(row.vars, &{&1.key, &1.value}) end),
      children: Enum.map(block.children, &content/1)
    }
  end

  defp identities(block) do
    rows = [block | block.refs ++ block.table_rows]
    names = for row <- rows, key <- [:id, :uid, :sync_uid], name = Map.get(row, key), do: {row.__struct__, key, name}
    names ++ Enum.flat_map(block.children, &identities/1)
  end

  defp notes(block), do: for(%{type: :slot, uid: uid} <- tree(block), do: uid)

  defp marked(block) do
    for %{refs: refs} <- tree(block),
        ref <- refs,
        [_, uid] <- Regex.scan(~r/data-footnote-uid="([^"]+)"/, ref.data.data.text),
        do: uid
  end

  defp tree(block), do: [block | Enum.flat_map(block.children, &tree/1)]

  defp team_names([%{children: [_text, team, _table]}, _other]), do: Enum.map(team.children, &name/1)
  defp name(%{vars: [%{value: name}]}), do: name
  defp text(%{refs: [%{data: %{data: %{text: text}}}]}), do: text

  ## The editor

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp colleague(c) do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    %{c | conn: log_in_user(Phoenix.ConnTest.build_conn(), user)}
  end

  # Unsaved: an entry's name, a note's text, a table's cell and a new entry
  defp edit(view, c) do
    set(view, c.uids.ann, @name, "Ann typed")
    set(view, c.uids.note_text, @body, "<p>Note typed</p>")
    set(view, c.uids.table, @cell, "Alba typed")

    view |> element("#block-#{c.uids.team} > .block-plus-wrapper .block-plus") |> render_click()
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{c.member.id}"])) |> render_click()
    settle(view)
    [_ann, _bob, new] = shown_children(view, c.uids.team)
    set(view, new, @name, "New")
    view
  end

  # A change to one field, as the browser sends it
  defp set(view, uid, [form | _] = path, value) do
    selector = "##{form}_form-#{uid}"
    params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)
    view |> element(selector) |> render_change(params)
  end

  # What the page would send now for such a change
  defp posted(view, uid, [form | _] = path, value) do
    params = view |> render() |> form_params("##{form}_form-#{uid}") |> put_in(path, value)
    params |> Map.put("_target", path) |> Plug.Conn.Query.encode()
  end

  # What the view did has reached the session, and the other editors' mailboxes
  defp in_session(view, c) do
    settle(view)
    session = EditSession.whereis(EditSession.ref_for(c.page))
    {:ok, _} = EditSession.fetch(session, :blocks)
    session
  end

  defp block_cid(view, uid), do: cid_of(view, ~s(form[id$="_block_form-#{uid}"]))
  defp field_cid(view), do: cid_of(view, "#block-field-blocks")
  defp choice(module), do: ~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])

  defp pick(view, module) do
    view |> element(choice(module)) |> render_click()
    settle(view)
  end

  defp drag(uid, parent, old, new), do: %{"id" => nil, "uid" => uid, "old" => old, "new" => new, "parent_uid" => parent}

  defp move(uid, from, to),
    do: %{"uid" => uid, "old" => 0, "new" => 0, "from" => %{"parentUid" => from}, "to" => %{"parentUid" => to}}

  defp assert_shown_as_saved(c, view, names) do
    settle(view)
    shown = shown_children(view, c.uids.team)
    save(view)
    assert [%{children: [_text, team, _table]}, _other] = saved(c.page)
    assert Enum.map(team.children, & &1.uid) == shown
    assert Enum.map(team.children, &name/1) == names
  end

  defp assert_moved_text(c) do
    assert [%{children: [_team, _table]}, %{children: [text, _last]}] = saved(c.page)
    assert text.uid == c.uids.text
    assert text(text) == noted_text(c.uids.note, "Theirs")
    assert [%{uid: note, type: :slot, children: [note_text]}] = text.children
    assert {note, text(note_text)} == {c.uids.note, "<p>Their note</p>"}
    text
  end

  # The notes and regions open in the page: their kind and uid
  defp opened(view) do
    html = view |> settle() |> Floki.parse_document!()

    for {_, attrs, _} = slot <- Floki.find(html, "[data-block-slot]"),
        {_, uid} = List.keyfind(attrs, "data-block-slot", 0),
        Floki.find(slot, "#block-slot-drawer-#{uid}.visible") != [] do
      {attrs |> List.keyfind("data-slot-kind", 0) |> elem(1), uid}
    end
  end

  defp click(view, uid, event) do
    view |> element("#block-#{uid}-dropdown button[phx-click=#{event}]") |> render_click()
    settle(view)
  end

  defp menu(view, event) do
    view |> element("#block-field-blocks-actions-dropdown button[phx-click=#{event}]") |> render_click()
    settle(view)
  end

  # What a block sends its field, for a block that is not there to send it
  defp to_field(view, message) do
    Phoenix.LiveView.send_update(view.pid, BlockField, [id: "page_form-blocks-blocks"] ++ message)
    settle(view)
  end

  defp field_assigns(view) do
    {cids, _ids, _uuids} = :sys.get_state(view.pid).components
    Enum.find_value(cids, fn {_cid, {module, _id, assigns, _, _}} -> if module == BlockField, do: assigns end)
  end

  defp outline(view, uid, old, new, from, to) do
    params = %{"uid" => uid, "old" => old, "new" => new, "from" => %{"parentUid" => from}, "to" => %{"parentUid" => to}}
    view |> with_target(cid_of(view, "#block-field-blocks")) |> render_hook("outline_reposition", params)
    settle(view)
  end

  defp outlined(view, uid), do: attributes(view, "#outline-children-#{uid} > .outline-item", "data-uid")

  defp open_note(view, uid, note) do
    view
    |> with_target(cid_of(view, "#child_block_form-#{uid}"))
    |> render_hook("open_footnote", %{"uid" => note, "ref_name" => "body", "number" => "1"})

    settle(view)
  end

  defp open_slot(view, uid), do: block_assigns(view, uid).open_slot_uid

  # The block's own list of the blocks in it is empty, as before a
  # colleague's new note has reached it
  defp forget_children(view, uid), do: update_block(view, uid, &%{&1 | block_list: [], children_forms: %{}})

  defp shown_children(view, uid), do: attributes(view, ~s([id^=child-][data-parent_uid="#{uid}"]), "data-uid")
  defp shown_name(view, uid), do: view |> shown(uid) |> get_in(@name)
  defp shown(view, uid), do: view |> render() |> form_params("#child_block_form-#{uid}")
  defp roots(view), do: attributes(view, "#block-field-blocks > .entry-block", "data-uid")

  defp attributes(view, selector, name),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(selector, name)

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end

  defp save_and_stay(view) do
    draft = &put_in(&1, ["page", "status"], "draft")
    push_save(view, "page_form", %{"stay" => true}, draft)
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token}, draft)
    settle(view)
  end

  ## Rows

  defp uid, do: Brando.Utils.generate_uid()
  defp body_ref, do: Fixtures.ref("body", %{type: "text", data: %{text: "Default"}})
  defp string_var(key, value), do: %{"type" => "string", "key" => key, "label" => key, "value" => value}

  defp text_params(text, data \\ %{}),
    do: %{"uid" => uid(), "name" => "body", "data" => %{"type" => "text", "data" => Map.put(data, "text", text)}}

  defp team_params(c, entries) do
    %{
      "uid" => uid(),
      "module_id" => c.team.id,
      "multi" => true,
      "children" =>
        for {name, uid} <- entries do
          %{"uid" => uid, "type" => "module_entry", "module_id" => c.member.id, "vars" => [string_var("name", name)]}
        end
    }
  end

  defp noted_text(note, text), do: ~s(<p>#{text}<sup data-footnote-uid="#{note}">1</sup></p>)

  # A text that takes notes, with a marker for the note `uid`, or none
  defp noted(uid) do
    text = if uid, do: noted_text(uid, "Body"), else: "<p>Body</p>"
    text_params(text, %{"footnotes" => true, "footnote_module_set" => "all"})
  end

  defp note(c, uid) do
    %{
      "uid" => uid,
      "type" => "slot",
      "slot_kind" => "footnote",
      "slot_name" => "body",
      "slot_module_set" => "all",
      "children" => [%{"uid" => uid(), "module_id" => c.plain.id, "refs" => [text_params("<p>Note</p>")]}]
    }
  end

  # A container with a block that shows an image in a ref and in a variable
  defp photo!(c) do
    refs = [Fixtures.ref("cover", %{type: "picture", data: %{}})]
    var = %{"type" => "image", "key" => "logo", "label" => "Logo"}
    code = "{% ref refs.cover %}"

    module =
      Fixtures.module!(c.current_user, "Photo", code, refs: refs, vars: [%{type: "image", key: "logo", label: "Logo"}])

    [cover, logo] = for _ <- 1..2, do: Factory.insert(:image, creator_id: c.current_user.id).id
    ref = %{"uid" => uid(), "name" => "cover", "image_id" => cover, "data" => %{"type" => "picture", "data" => %{}}}
    in_container!(c, %{"module_id" => module.id, "refs" => [ref], "vars" => [Map.put(var, "image_id", logo)]}) |> elem(0)
  end

  defp images(%{refs: [ref], vars: [var]}), do: [ref.image_id, var.image_id]

  # A block with a text, a region that is off, a gallery whose image has a setting
  # of its own, and a text its module shows only sometimes
  defp sometimes!(c, in_container?) do
    image = Factory.insert(:image, creator_id: c.current_user.id)
    code = "{% ref refs.body %}{% ref refs.aside %}{% ref refs.album %}{% if more %}{% ref refs.more %}{% endif %}"

    refs = [
      body_ref(),
      Fixtures.ref("aside", %{type: "blocks", data: %{module_set: "all"}}),
      Fixtures.ref("album", %{type: "gallery", data: %{}}),
      Fixtures.ref("more", %{type: "text", data: %{text: "Default"}})
    ]

    module = Fixtures.module!(c.current_user, "Sometimes", code, refs: refs)
    objects = [%{"image_id" => image.id, "config" => %{"alt" => "Its alt"}}]
    data = &%{"type" => &1, "data" => &2}

    rows = [
      text_params("<p>Body</p>"),
      %{"uid" => uid(), "name" => "aside", "active" => false, "data" => data.("blocks", %{"module_set" => "all"})},
      %{
        "uid" => uid(),
        "name" => "album",
        "data" => data.("gallery", %{}),
        "gallery" => %{"config_target" => "default", "gallery_objects" => objects}
      },
      %{text_params("<p>More</p>") | "name" => "more"}
    ]

    params = %{"module_id" => module.id, "refs" => Enum.with_index(rows, &Map.put(&1, "sequence", &2))}

    if in_container? do
      {box, uid} = in_container!(c, params)
      %{uid: uid, box: box, module: module}
    else
      row = insert_root!(c.current_user, c.page, 2, Map.put(params, "uid", uid()))
      %{uid: row.uid, box: nil, module: module}
    end
  end

  # The saved refs of the block by name, with their rows
  defp refs_of(uid) do
    block = Repo.preload(Repo.get_by!(Block, uid: uid), refs: [gallery: :gallery_objects])

    Map.new(block.refs, fn ref ->
      objects = if ref.gallery, do: Enum.map(ref.gallery.gallery_objects, &{&1.id, &1.image_id, &1.config})

      {ref.name,
       %{
         id: ref.id,
         active: ref.active,
         text: Map.get(ref.data.data, :text),
         gallery: ref.gallery && {ref.gallery.id, objects}
       }}
    end)
  end

  # A container with a block that has a gallery of one image, in a ref or in a
  # variable, and an image the gallery does not hold
  defp album!(c, place) do
    images = [first, _second] = for _ <- 1..2, do: Factory.insert(:image, creator_id: c.current_user.id)
    gallery = %{"config_target" => "default", "gallery_objects" => [%{"image_id" => first.id}]}
    ref = %{"uid" => uid(), "name" => "album", "data" => %{"type" => "gallery", "data" => %{}}, "gallery" => gallery}
    var = %{type: "gallery", key: "album", label: "Album"}

    {opts, params} =
      if place == "ref" do
        {[refs: [Fixtures.ref("album", %{type: "gallery", data: %{}})]], %{"refs" => [ref]}}
      else
        {:ok, %{id: id}} = Brando.Galleries.create_gallery(gallery, c.current_user)
        {[vars: [var]], %{"vars" => [Map.new(var, fn {k, v} -> {to_string(k), v} end) |> Map.put("gallery_id", id)]}}
      end

    module = Fixtures.module!(c.current_user, "Album", "{% ref refs.album %}", opts)
    {box, album} = in_container!(c, Map.put(params, "module_id", module.id))
    {box, album, images}
  end

  defp in_gallery(%{refs: refs, vars: vars}) do
    [%{gallery_id: id}] = refs ++ vars
    objects = from(o in Brando.Galleries.GalleryObject, where: o.gallery_id == ^id, order_by: [o.sequence, o.id])
    Repo.all(from(o in objects, select: o.image_id))
  end

  # Uploads for a gallery are taken one at a time, a moment apart
  defp add_image(view, uid, image) do
    BlockMedia.deliver(view, uid, "block_ref_gallery", image)
    await(fn -> length(attributes(view, "#block-#{uid} .gallery-object", "id")) == 2 end)
  end

  defp galleries, do: Repo.aggregate(Brando.Galleries.Gallery, :count)

  defp in_container!(c, params) do
    [box, child] = [uid(), uid()]
    children = [Map.put(params, "uid", child)]
    insert_root!(c.current_user, c.page, 2, %{"uid" => box, "type" => "container", "children" => children})
    {box, child}
  end

  defp insert_root!(user, page, sequence, params) do
    block = %Block{} |> Block.recursive_block_changeset(row_params(params, user, sequence), user) |> Repo.insert!()
    Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: sequence})
    block
  end

  defp row_params(params, user, sequence) do
    children = params |> Map.get("children", []) |> Enum.with_index(&row_params(&1, user, &2))

    Map.merge(
      %{"type" => "module", "creator_id" => user.id, "source" => to_string(Page.Blocks), "sequence" => sequence},
      Map.put(params, "children", children)
    )
  end
end

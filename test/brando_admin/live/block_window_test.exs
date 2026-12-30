defmodule BrandoAdmin.BlockWindowTest do
  # An entry with more blocks than fit in a window (`BlockField.Window`) opens
  # with the first of them. The page asks for the others as the editor gets near
  # them ("show_blocks"), and has a placeholder for each until then. The browser's
  # part is in block-window.spec.js.
  use Brando.LiveCase, async: true

  import Brando.BlockFixtures, only: [insert_root!: 4, insert_root!: 5]
  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.EditSessionFlushes, only: [flush_all: 0, stored_edits: 1]
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView, only: [send_update: 3]

  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form.BlockField

  @root_text ~w(entry_block block refs 0 data data text)
  @text ~w(child_block refs 0 data data text)
  @name ~w(child_block vars 0 value)
  @root_name ~w(entry_block block vars 0 value)
  @drawn ~s|[phx-hook="Brando.Block"]:not(.ref_block)|

  setup %{current_user: user} = c do
    put_test_env(:collaborative_text, Map.get(c, :shared, false))

    text =
      Fixtures.module!(user, "Text", "{% ref refs.body %}",
        refs: [
          Fixtures.ref("body", %{type: "text", data: %{text: "Default", footnotes: true, footnote_module_set: "all"}})
        ]
      )

    team = Fixtures.module!(user, "Team", "<section>{{ content }}</section>", multi: true)

    member =
      Fixtures.module!(user, "Member", "<h3>{{ name }}</h3>",
        parent_id: team.id,
        vars: [%{type: "string", key: "name", label: "Name", value: "Member"}]
      )

    plain =
      Fixtures.module!(user, "Plain", "{% ref refs.body %}",
        refs: [Fixtures.ref("body", %{type: "text", data: %{text: "Default"}})]
      )

    page = Factory.insert(:page, creator: user, title: "Long", uri: "long-#{System.unique_integer([:positive])}")
    {:ok, page: page, text: text, plain: plain, team: team, member: member}
  end

  describe "a long entry" do
    test "opens with its first blocks, and says what the others are", c do
      uids = texts!(c, 25, %{23 => %{"description" => "Prices", "active" => false}})
      view = open(c)

      assert drawn(view) == Enum.take(uids, 20)
      assert waiting(view) == Enum.drop(uids, 20)
      # Each where its block will be
      assert attributes(view, "#block-field-blocks > .entry-block", "data-uid") == uids

      assert said(view, Enum.at(uids, 22)) == "Module | Text"
      assert said(view, Enum.at(uids, 23)) == "Module | Text <Deactivated> Prices"
    end

    test "counts blocks in blocks, and stops in the middle of a container", c do
      inner = uids(60)
      [page, last] = uids(2)

      roots!(c, [
        container(page, Enum.map(inner, &text(c, &1, "In"))),
        container(last, [text(c, uid(), "a"), text(c, uid(), "b")])
      ])

      view = open(c)

      assert drawn(view) == [page | Enum.take(inner, 19)]
      assert waiting(view) == Enum.drop(inner, 19) ++ [last]
      assert attributes(view, "#block-#{page}-children > div", "data-uid") == inner
      assert said(view, last) == "Container | 2 blocks"
    end

    test "opens whole with as many as fit", c do
      [box, last] = uids(2)
      roots!(c, [container(box, for(_ <- 1..18, do: text(c, uid(), "In"))), text(c, last, "Last")])
      view = open(c)

      assert length(drawn(view)) == 20
      assert waiting(view) == []
    end
  end

  describe "the page asking for blocks" do
    test "draws them, with what they hold, and leaves the ones there as they are", c do
      uids = texts!(c, 30)
      view = open(c)
      type(view, hd(uids), @root_text, "<p>Typed</p>")

      wanted = Enum.slice(uids, 26, 2)
      show(view, [hd(uids) | wanted])

      assert drawn(view) == Enum.take(uids, 20) ++ wanted
      assert typed(view, Enum.at(uids, 26), @root_text) == "<p>26</p>"
      assert typed(view, hd(uids), @root_text) == "<p>Typed</p>"
    end

    test "gets no more at a time than an entry opens with, the first it names", c do
      uids = texts!(c, 60)
      view = open(c)

      show(view, uids |> Enum.drop(20) |> Enum.reverse())
      assert drawn(view) == Enum.take(uids, 20) ++ Enum.drop(uids, 40)
    end

    test "draws the blocks around the one it names, at any depth", c do
      texts!(c, 20)
      [box, team, ann, bob, other] = uids(5)

      roots!(c, [
        container(box, [text(c, uid(), "First"), team(c, team, [{ann, "Ann"}, {bob, "Bob"}])]),
        container(other, [])
      ])

      view = open(c)
      assert said(view, box) == "Container | 4 blocks"

      show(view, [bob])
      assert [^box, ^team, ^bob] = Enum.take(drawn(view), -3)
      assert typed(view, bob, @name) == "Bob"
      assert waiting(view) -- [other, ann] != []
      assert said(view, ann) == "Entry | Member"

      # The team is there, and shows its other entry as well
      show(view, [ann])
      assert [^box, ^team, ^ann, ^bob] = Enum.take(drawn(view), -4)
    end

    test "is answered when a block it names is gone, or was never there", c do
      uids = texts!(c, 25)
      view = open(c)
      show(view, ["x", "", Enum.at(uids, 24)])
      assert drawn(view) == Enum.take(uids, 20) ++ [Enum.at(uids, 24)]
    end
  end

  describe "work in a long entry" do
    test "is saved with every block that was never drawn", c do
      uids = texts!(c, 30)
      last = List.last(uids)
      view = open(c)

      type(view, hd(uids), @root_text, "<p>First</p>")
      show(view, [last])
      type(view, last, @root_text, "<p>Last</p>")
      save(view)

      texts = Enum.map(1..28, &"<p>#{&1}</p>")
      assert Enum.map(saved(c.page), &{&1.uid, body(&1)}) == Enum.zip(uids, ["<p>First</p>"] ++ texts ++ ["<p>Last</p>"])
    end

    test "of a colleague in blocks this editor has not seen is there when they get to it", c do
      uids = texts!(c, 24)
      [box, one, two] = uids(3)
      roots!(c, [container(box, [text(c, one, "One"), text(c, two, "Two")])])
      [typed_in, moved, deleted] = Enum.slice(uids, 21, 3)

      view = open(c)
      colleague = c |> colleague() |> open()
      show(colleague, [typed_in, moved, deleted, box])

      type(colleague, typed_in, @root_text, "<p>Theirs</p>")
      set(colleague, typed_in, ~w(entry_block block description), "Renamed")
      type(colleague, two, @text, "<p>Their two</p>")
      click(colleague, one, "delete_block")
      click(colleague, deleted, "delete_block")
      colleague |> with_target(cid_of(colleague, "#block-field-blocks")) |> render_hook("reposition", drag(moved, 22, 0))

      await(fn -> hd(roots(view)) == moved end)
      await(fn -> said(view, box) == "Container | 1 block" end)
      assert deleted not in roots(view)
      assert said(view, typed_in) == "Module | Text Renamed"
      assert drawn(view) == Enum.take(uids, 20)

      show(view, [typed_in, two])
      assert typed(view, typed_in, @root_text) == "<p>Theirs</p>"
      assert typed(view, two, @text) == "<p>Their two</p>"

      save(view)
      assert [%{uid: ^moved} | _] = blocks = saved(c.page)
      assert Enum.map(blocks, & &1.uid) == [moved] ++ Enum.take(uids, 22) ++ [box]
      assert [%{uid: ^two} = child] = List.last(blocks).children
      assert body(child) == "<p>Their two</p>"
    end

    test "of a colleague in a block inside one that is drawn", c do
      inner = uids(30)
      box = uid()
      roots!(c, [container(box, Enum.map(inner, &text(c, &1, "In")))])
      last = List.last(inner)

      view = open(c)
      colleague = c |> colleague() |> open()
      show(colleague, [last])
      set(colleague, last, ~w(child_block description), "Renamed")
      type(colleague, last, @text, "<p>Theirs</p>")

      await(fn -> said(view, last) == "Module | Text Renamed" end)
      show(view, [last])
      assert typed(view, last, @text) == "<p>Theirs</p>"
    end

    test "of a colleague in a block they moved to another parent in the same container", c do
      [box, from, to, moved, stays, one, two] = uids(7)

      roots!(c, [
        container(
          box,
          [team(c, from, [{moved, "Saved"}, {stays, "Stays"}])] ++
            for(_ <- 1..20, do: text(c, uid(), "In")) ++ [team(c, to, [{one, "One"}, {two, "Two"}])]
        )
      ])

      view = open(c)
      show(view, [one])
      assert two in waiting(view)

      colleague = c |> colleague() |> open()
      set(colleague, moved, @name, "Changed")
      move(colleague, moved, {from, 0}, {to, 2})

      await(fn -> moved in waiting(view) end)
      show(view, [moved])
      assert typed(view, moved, @name) == "Changed"
      save(view)
      assert [%{children: children}] = saved(c.page)
      assert %{uid: ^to, children: [_, _, %{uid: ^moved, vars: [%{value: "Changed"}]}]} = List.last(children)
    end

    # The reply of "Translate with AI" (`TranslationFill`), to a block in a container
    # where it has another parent than when it was saved
    test "a text is filled in a block that was moved in its container", c do
      [box, from, to, moved, stays, one] = uids(6)
      roots!(c, [container(box, [team(c, from, [{moved, "Saved"}, {stays, "Stays"}]), team(c, to, [{one, "One"}])])])
      view = open(c)
      move(view, moved, {from, 0}, {to, 1})

      path = ["vars", "name", "value"]
      field = &send_update(view.pid, BlockField, [id: "page_form-blocks-blocks", run: 1] ++ &1)
      field.(event: "translation_fill_start", field: :blocks, targets: [{"name", moved, path}])
      field.(event: "translation_fill", generation: 0, texts: [{"name", moved, path, "Filled"}])
      settle(view)
      assert typed(view, moved, @name) == "Filled"
    end

    test "a new block of a colleague's waits like the others, and is drawn where all are", c do
      uids = texts!(c, 25)
      view = open(c)
      colleague = c |> colleague() |> open()

      new = Brando.Test.add_block(colleague, Page, c.text)
      await(fn -> new in roots(view) end)
      assert waiting(view) == Enum.drop(uids, 20) ++ [new]

      show(view, waiting(view))
      assert waiting(view) == []
      second = Brando.Test.add_block(colleague, Page, c.text)
      await(fn -> second in roots(view) end)
      assert second in drawn(view)
    end

    test "a block of this editor's own is drawn wherever it goes", c do
      texts!(c, 25)
      view = open(c)
      new = Brando.Test.add_block(view, Page, c.text)
      assert new in drawn(view)
      assert List.last(roots(view)) == new
    end

    test "a deleted block is put back from a parent that was never drawn", c do
      texts!(c, 22)
      [box, one, two] = uids(3)
      roots!(c, [container(box, [text(c, one, "One"), text(c, two, "Two")])])
      view = open(c)

      show(view, [one, two])
      click(view, one, "delete_block")
      view |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      settle(view)
      assert attributes(view, "#block-#{box}-children > div", "data-uid") == [one, two]
      assert_push_event(view, "b:visit_block", %{uid: ^one})
    end

    test "duplicates and copies a container with the blocks in it that were never drawn", c do
      inner = uids(30)
      box = uid()
      roots!(c, [container(box, Enum.map(inner, &text(c, &1, "In #{&1}")))])
      view = open(c)

      click(view, box, "duplicate_block")
      click(view, box, "copy_block")
      view |> element(".blocks-content > .block-plus-wrapper .block-paste") |> render_click()
      settle(view)
      save(view)

      texts = Enum.map(inner, &"<p>In #{&1}</p>")
      assert [^texts, ^texts, ^texts] = for(root <- saved(c.page), do: Enum.map(root.children, &body/1))
    end

    for {event, param} <- [{"activate_revision", "value"}, {"select_revision", "revision"}] do
      @tag event: event, param: param
      test "is replaced whole by a revision (#{event})", c do
        uids = texts!(c, 24)

        {:ok, %{revision: revision}} =
          c.page |> Repo.preload(Brando.Blueprint.preloads_for(Page)) |> Brando.Revisions.create_revision(c.current_user)

        [added] = texts!(c, 1)
        renamed = Enum.at(uids, 22)
        Repo.update_all(from(b in Brando.Content.Block, where: b.uid == ^renamed), set: [description: "Later"])

        view = open(c)
        assert roots(view) == uids ++ [added]
        assert said(view, renamed) == "Module | Text Later"

        drawer = with_target(view, cid_of(view, "#page_form-revisions-drawer-tab-activity"))
        render_hook(drawer, c.event, %{c.param => revision})
        await(fn -> roots(view) == uids end)
        assert said(view, renamed) == "Module | Text"
        assert drawn(view) == Enum.take(uids, 20)

        if c.event == "select_revision", do: save(view)
        assert Enum.map(saved(c.page), &{&1.uid, &1.description}) == Enum.map(uids, &{&1, nil})
      end
    end

    test "is shared whole, with a colleague's changes to a block that was never drawn", c do
      uids = texts!(c, 24)
      changed = Enum.at(uids, 22)
      view = open(c)
      colleague = c |> colleague() |> open()
      show(colleague, [changed])
      type(colleague, changed, @root_text, "<p>Theirs</p>")
      await(fn -> session(c).diffs[changed] not in [nil, %{}] end)

      form = with_target(view, cid_of(view, "#page_form-el"))
      render_hook(form, "select_preview_target", %{"name" => "blocks"})
      render_hook(form, "share_link", %{})
      assert_push_event(view, "b:alert", %{type: "info"}, 5_000)
      html = Brando.Utils.binary_to_term(Repo.one!(Brando.Sites.Preview).html)
      texts = Regex.scan(~r/<p>(\d+|Theirs)<\/p>/, html, capture: :all_but_first) |> List.flatten()
      assert texts == Enum.map(0..21, &to_string/1) ++ ["Theirs", "23"]
      assert changed in waiting(view)
    end

    test "comes back from a recovery copy", c do
      uids = texts!(c, 24)
      {:ok, entry} = Brando.Blueprint.EntryQuery.get(Page, c.page.id)

      blocks = %{
        "blocks" =>
          entry.entry_blocks
          |> Brando.Drafts.Params.snapshot()
          |> List.update_at(22, &put_in(&1, ["block", "refs", Access.at(0), "data", "data", "text"], "<p>Copy</p>"))
          |> List.update_at(23, &put_in(&1, ["block", "description"], "From the copy"))
      }

      payload = %{
        "main" => %{"title" => "Long"},
        "blocks" => blocks,
        "transformers" => %{},
        "modules" => Brando.Drafts.Modules.manifest(blocks)
      }

      id = Ecto.UUID.generate()
      identity = Brando.Drafts.identity(Page, c.page.id, c.current_user.id, :default)
      version = Brando.Blueprint.Snapshot.get_current_version(Page)
      {:ok, _} = Brando.Drafts.write(identity, id, 1, payload, Brando.Drafts.fingerprint(entry), version)

      view = open(c)
      view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("draft_restore", %{"id" => id})
      await(fn -> said(view, List.last(uids)) == "Module | Text From the copy" end)
      assert drawn(view) == Enum.take(uids, 20)
      save(view)
      assert c.page |> saved() |> Enum.map(&body/1) |> Enum.take(-3) == ["<p>21</p>", "<p>Copy</p>", "<p>23</p>"]
    end

    test "a save leaves on the page what was there", c do
      uids = texts!(c, 25)
      view = open(c)
      last = List.last(uids)
      show(view, [last])
      type(view, last, @root_text, "<p>Last</p>")
      save_and_stay(view)

      assert drawn(view) == Enum.take(uids, 20) ++ [last]
      assert typed(view, last, @root_text) == "<p>Last</p>"
      type(view, last, @root_text, "<p>Again</p>")
      save(view)
      assert c.page |> saved() |> Enum.map(&body/1) |> Enum.take(-2) == ["<p>23</p>", "<p>Again</p>"]
    end
  end

  describe "a page that comes back from a lost connection" do
    test "has the blocks it was in, in its first render, and the blocks they are in", c do
      uids = texts!(c, 60)
      [box, one, two] = uids(3)
      roots!(c, [container(box, [text(c, one, "One"), text(c, two, "Two")])])
      wanted = [two | Enum.slice(uids, 40, 3)] ++ ["gone"]

      {:ok, view, html} = back(c, wanted)
      assert find(html, "#page_form_form[inert]") == []
      assert find(html, ".blocks-loading") == []
      assert drawn_in(html) == Enum.slice(uids, 40, 3) ++ [box, two]
      assert drawn(view) == drawn_in(html)
      assert roots(view) == uids ++ [box]
    end

    test "has every block of an entry that opens whole, and the first ones when it names none", c do
      uids = texts!(c, 20)
      {:ok, _view, html} = back(c, Enum.take(uids, -2))
      assert drawn_in(html) == uids

      more = texts!(c, 5)
      {:ok, _view, html} = back(c, [])
      assert drawn_in(html) == uids
      assert find(html, "#placeholder-#{hd(more)}") != []
    end
  end

  describe "unsaved work in a long entry" do
    for back <- [:reconnect, :restart] do
      # In a browser it is in offline-typing.spec.js.
      @tag back: back
      test "is in each block again after a #{back}, also in more blocks than come back at once", c do
        uids = texts!(c, 43)
        inner = uids(24)
        box = uid()
        roots!(c, [container(box, for({uid, n} <- Enum.with_index(inner), do: text(c, uid, "In #{n}")))])
        view = open(c)
        show(view, Enum.slice(uids, 20, 20))
        show(view, Enum.drop(uids, 40) ++ [box])

        # A container nobody has saved, with blocks in it that were never drawn
        click(view, box, "duplicate_block")
        copy = List.last(roots(view))
        [child | _] = in_copy = attributes(view, "#block-#{copy}-children > div", "data-uid")
        assert List.last(in_copy) in waiting(view)

        html = leave(c, view)
        page = Floki.parse_document!(html)
        offline = for {uid, n} <- Enum.with_index(uids), do: {uid, "<p>Offline #{n}</p>"}

        typing =
          [typed_in_block(page, child, "blocks", @text, "<p>Offline in</p>")] ++
            for {uid, text} <- offline, do: typed_in_block(page, uid, "blocks", @root_text, text)

        view = open(c, %{"brando_blocks" => Enum.take([copy | Enum.reverse(uids)], 40)})
        page_returns(view, html, "page_form", typing)
        await(fn -> roots(view) == uids ++ [box, copy] end)
        refute has_element?(view, "[data-testid=draft-notice]")
        assert hd(uids) in waiting(view)

        # The page never heard that it was stored, and sends it once more
        hand_typing(view, "page_form", typing)
        show_all(view)
        page = view |> render() |> Floki.parse_document!()
        shown = for {uid, _} <- offline, do: {uid, page |> form_params("#entry_block_form-#{uid}") |> get_in(@root_text)}
        assert shown == offline

        save(view)
        blocks = saved(c.page)
        assert blocks |> Enum.take(43) |> Enum.map(&{&1.uid, body(&1)}) == offline
        assert [%{uid: ^box}, %{uid: ^copy, children: children}] = Enum.drop(blocks, 43)
        assert Enum.map(children, & &1.uid) == in_copy
        assert Enum.map(children, &body/1) == ["<p>Offline in</p>" | for(n <- 1..23, do: "<p>In #{n}</p>")]
      end
    end

    test "goes in a block that is not drawn, which says so, and the page hears it is stored", c do
      uids = texts!(c, 24)
      far = List.last(uids)
      view = open(c)
      typing = typed_input("entry_block[block][description]", "Offline", in: {far, "blocks"})

      view
      |> with_target(cid_of(view, "#page_form-el"))
      |> render_hook("unstored", %{"inputs" => [typing], "push" => 7})

      settle(view)
      assert said(view, far) == "Module | Text Offline"
      assert drawn(view) == Enum.take(uids, 20)
      assert has_element?(view, ".draft-save-state[data-state=dirty]")

      flush_all()
      assert_push_event(view, "b:recovery", %{stored: 7})
      assert [["blocks", "blocks", ^far]] = c.current_user |> stored_edits() |> Map.keys()

      save_and_stay(view)
      await(fn -> has_element?(view, ".draft-save-state[data-state=clean]") end)
      assert List.last(saved(c.page)).description == "Offline"
    end

    test "that comes back in many blocks of a container shows the container once", c do
      inner = uids(24)
      box = uid()
      roots!(c, [container(box, Enum.map(inner, &text(c, &1, "In")))])
      view = open(c)
      drawn = count_shown(view)

      hand_typing(
        view,
        "page_form",
        for(uid <- inner, do: typed_input("child_block[description]", "Typed", in: {uid, "blocks"}))
      )

      settle(view)
      assert said(view, List.last(inner)) == "Module | Text Typed"
      assert typed(view, hd(inner), ~w(child_block description)) == "Typed"
      assert drawn.() == Map.new([box | Enum.take(inner, 19)], &{&1, 1})
    end

    @tag back: :restart
    test "is offered to an editor who opens the entry, and put back in blocks that are not drawn", c do
      uids = texts!(c, 24)
      far = List.last(uids)
      [box, one, two] = uids(3)
      roots!(c, [container(box, [text(c, one, "One"), text(c, two, "Two")])])

      view = open(c)
      show(view, [far, one, two])
      type(view, far, @root_text, "<p>Unsaved</p>")
      set(view, far, ~w(entry_block block description), "Changed")
      click(view, one, "duplicate_block")
      type(view, two, @text, "<p>Unsaved two</p>")
      new = Brando.Test.add_block(view, Page, c.text)
      leave(c, view)

      view = open(c)
      assert {said(view, far), said(view, box)} == {"Module | Text", "Container | 2 blocks"}
      view |> element("[data-testid=draft-notice] button", "Review") |> render_click()
      review = view |> element("[data-testid=draft-panel]") |> render()
      assert review =~ "Unsaved two"
      assert review =~ "Changed"

      view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      await(fn -> said(view, far) == "Module | Text Changed" end)
      assert said(view, box) == "Container | 3 blocks"
      assert drawn(view) == Enum.take(uids, 20)
      assert new in waiting(view)

      show(view, [two])
      assert typed(view, two, @text) == "<p>Unsaved two</p>"
      save(view)
      assert [%{uid: ^far} = block, %{uid: ^box, children: children}, %{uid: ^new}] = Enum.take(saved(c.page), -3)
      assert {body(block), block.description} == {"<p>Unsaved</p>", "Changed"}
      assert Enum.map(children, &body/1) == ["<p>One</p>", "<p>One</p>", "<p>Unsaved two</p>"]
    end

    test "in a revision opened as a working copy is in it again", c do
      uids = texts!(c, 24)
      [near, far] = [Enum.at(uids, 1), List.last(uids)]

      {:ok, %{revision: revision}} =
        c.page |> Repo.preload(Brando.Blueprint.preloads_for(Page)) |> Brando.Revisions.create_revision(c.current_user)

      Repo.update_all(from(b in Brando.Content.Block, where: b.uid in ^uids), set: [description: "Later"])
      view = open(c)
      drawer = with_target(view, cid_of(view, "#page_form-revisions-drawer-tab-activity"))
      render_hook(drawer, "select_revision", %{"revision" => revision})
      await(fn -> said(view, far) == "Module | Text" end)
      type(view, near, @root_text, "<p>In the copy</p>")
      html = render(view)
      flush_all()
      kill_live(view)

      view = open(c)
      assert said(view, far) == "Module | Text Later"
      description = typed_input("entry_block[block][description]", "Offline", in: {far, "blocks"})
      page_returns(view, html, "page_form", [description])
      await(fn -> said(view, far) == "Module | Text Offline" end)
      assert typed(view, near, @root_text) == "<p>In the copy</p>"
      assert drawn(view) == Enum.take(uids, 20)

      save(view)
      blocks = saved(c.page)
      assert Enum.map(blocks, & &1.uid) == uids
      assert body(Enum.at(blocks, 1)) == "<p>In the copy</p>"
      assert blocks |> Enum.map(& &1.description) |> Enum.uniq() == [nil, "Offline"]
    end

    test "that has not been sent goes along to the tab that takes over", c do
      uids = texts!(c, 24)
      far = List.last(uids)
      [first, second] = for tab <- ~w(first second), do: open(c, %{"brando_tab" => tab, "brando_tab_seq" => 1})
      show(first, [far])
      type(first, far, @root_text, "<p>Sent</p>")
      typing = typed_in_block(render(first), far, "blocks", ~w(entry_block block description), "Not sent")

      second |> element("[data-testid=tab-notice] button[phx-click=brando_tab_claim]") |> render_click()
      assert_push_event(first, "b:recovery", %{release: true}, 5_000)
      hand_typing(first, "page_form", [typing])
      await(fn -> said(second, far) == "Module | Text Not sent" end)
      assert drawn(second) == Enum.take(uids, 20)

      save(second)
      assert %{uid: ^far, description: "Not sent"} = block = List.last(saved(c.page))
      assert body(block) == "<p>Sent</p>"
    end
  end

  describe "a refused save" do
    setup c do
      options = [%{label: "Half", value: "half"}, %{label: "Full", value: "full"}]
      size = %{type: "select", key: "size", label: "Size", value: "half", options: options}
      {:ok, sized: Fixtures.module!(c.current_user, "Sized", "{{ size }}", vars: [size])}
    end

    test "names the first block it refused, which shows its error when it is drawn", c do
      texts!(c, 20)
      [box, one, two] = uids(3)
      roots!(c, [container(box, [sized(c, one), sized(c, two)])])

      view = open(c)
      colleague = c |> colleague() |> open()
      show(colleague, [one, two])
      set(colleague, two, @name, "gone")
      await(fn -> Enum.any?(session(c).diffs, fn {uid, _diff} -> uid == two end) end)

      assert refused(view) == two
      show(view, [two])
      assert errors(view) == [two]
      assert typed(view, two, @name) == "gone"
    end

    test "shows what a colleague changed in a block that is drawn", c do
      [root, box, one, two] = uids(4)
      roots!(c, [sized(c, root), container(box, [sized(c, one), sized(c, two)])])
      view = open(c)
      colleague = c |> colleague() |> open()

      # This editor is in the block next to it.
      render_hook(view, "block_focused", %{"uid" => one, "field" => "f", "label" => "L"})
      set(colleague, two, @name, "gone")
      await(fn -> typed(view, two, @name) == "gone" end)
      assert errors(view) == []
      assert refused(view) == two
      assert errors(view) == [two]

      # The container is shown from the store once more when they leave it.
      render_hook(view, "block_focused", %{"uid" => root, "field" => "f", "label" => "L"})
      settle(view)
      assert errors(view) == [two]

      set(colleague, two, @name, "full")
      set(colleague, root, @root_name, "gone")
      await(fn -> typed(view, root, @root_name) == "gone" end)
      assert errors(view) == []
      assert refused(view) == root
      assert errors(view) == [root]

      set(colleague, root, @root_name, "full")
      await(fn -> typed(view, root, @root_name) == "full" end)
      assert errors(view) == []
      save(view)
      assert [%{vars: [%{value: "full"}]}, %{children: [_, %{vars: [%{value: "full"}]}]}] = saved(c.page)
    end

    test "goes on showing why while the blocks around it are changed", c do
      [box, one, two, three] = uids(4)
      roots!(c, [container(box, [sized(c, one), sized(c, two), sized(c, three)])])
      view = open(c)
      colleague = c |> colleague() |> open()
      set(colleague, two, @name, "gone")
      await(fn -> typed(view, two, @name) == "gone" end)
      assert refused(view) == two
      assert errors(view) == [two]
      children = fn -> attributes(view, "#block-#{box}-children > div", "data-uid") end

      # Added, moved and removed by a colleague, and put back by this editor
      click(colleague, one, "duplicate_block")
      await(fn -> length(children.()) == 4 end)
      assert errors(view) == [two]
      move(colleague, three, {box, 3}, {box, 0})
      await(fn -> hd(children.()) == three end)
      assert errors(view) == [two]
      click(view, three, "delete_block")
      view |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      settle(view)
      assert errors(view) == [two]

      set(colleague, two, @name, "full")
      await(fn -> typed(view, two, @name) == "full" end)
      assert errors(view) == []
    end
  end

  describe "the editor on the website" do
    test "draws the block it opens, wherever that is in the entry", c do
      put_test_env(Brando.FrontendEdit, enabled: true)
      uids = texts!(c, 25)
      last = List.last(uids)
      inner = uids(30)
      box = uid()
      roots!(c, [container(box, Enum.map(inner, &text(c, &1, "In")))])
      nested = Enum.at(inner, 27)

      {view, _html} = live_form(c.conn, "/admin/frontend-edit?uid=#{last}")
      Brando.Test.await_selector(view, "#block-#{last}")
      assert {drawn(view), waiting(view)} == {[last], []}
      type(view, last, @root_text, "<p>Last</p>")

      view |> element("#frontend-editor") |> render_hook("select", %{"uid" => nested})
      Brando.Test.await_selector(view, ".focus-target[data-block-uid='#{nested}']")
      assert {drawn(view), waiting(view)} == {[box, nested], []}
      type(view, nested, @text, "<p>Nested</p>")

      # From one block to another in the same container
      first = hd(inner)
      view |> element("#frontend-editor") |> render_hook("select", %{"uid" => first})
      Brando.Test.await_selector(view, ".focus-target[data-block-uid='#{first}']")
      assert typed(view, first, @text) == "<p>In</p>"

      view |> element("#page_form_form") |> render_submit()
      assert_push_event(view, "b:submit", %{}, 5_000)
      view |> element("#page_form_form") |> render_submit()
      assert_push_event(view, "b:frontend-edit", %{type: "saved"}, 5_000)
      blocks = saved(c.page)
      assert Enum.map(blocks, & &1.uid) == uids ++ [box]
      assert body(Enum.at(blocks, 24)) == "<p>Last</p>"
      assert blocks |> List.last() |> Map.get(:children) |> Enum.at(27) |> body() == "<p>Nested</p>"
    end
  end

  describe "a block gone back to in the editor on the website" do
    setup do
      put_test_env(Brando.FrontendEdit, enabled: true)
      :ok
    end

    test "is as it was left, and so is one in the container it is seen with", c do
      [box, one, two, team, ann, bob] = uids(6)
      roots!(c, [container(box, [text(c, one, "One"), text(c, two, "Two"), team(c, team, [{ann, "Ann"}, {bob, "Bob"}])])])

      {view, _html} = live_form(c.conn, "/admin/frontend-edit?uid=#{one}")
      Brando.Test.await_selector(view, "#block-#{one}")
      type(view, one, @text, "<p>Mine</p>")
      select(view, team)
      set(view, ann, @name, "Anne")

      select(view, one)
      assert typed(view, one, @text) == "<p>Mine</p>"
      select(view, team)
      assert typed(view, ann, @name) == "Anne"

      select(view, box)
      assert drawn(view) == [box, one, two, team, ann, bob]
      assert typed(view, one, @text) == "<p>Mine</p>"
      assert typed(view, ann, @name) == "Anne"

      type(view, one, @text, "<p>Mine again</p>")
      select(view, two)
      select(view, box)
      assert typed(view, one, @text) == "<p>Mine again</p>"
    end

    test "is as it was left when a colleague took it out and put it back", c do
      [one, two] = texts!(c, 2)
      {view, _html} = live_form(c.conn, "/admin/frontend-edit?uid=#{one}")
      Brando.Test.await_selector(view, "#block-#{one}")
      type(view, one, @root_text, "<p>Mine</p>")

      colleague = c |> colleague() |> open()
      click(colleague, one, "delete_block")
      await(fn -> drawn(view) == [] end)
      colleague |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      await(fn -> drawn(view) == [one] end)
      assert typed(view, one, @root_text) == "<p>Mine</p>"
      assert roots(colleague) == [one, two]
    end

    test "has the blocks of its notes as they were left, and those added there", c do
      [box, owner, other, slot, inner] = uids(5)
      owner_block = Map.put(text(c, owner, noted(slot)), "children", [note(c, slot, inner)])
      roots!(c, [container(box, [owner_block, text(c, other, "Other")])])

      {view, _html} = live_form(c.conn, "/admin/frontend-edit?uid=#{owner}")
      Brando.Test.await_selector(view, "#block-#{inner}")
      type(view, inner, @text, "<p>My note</p>")
      click(view, inner, "duplicate_block")
      assert [^inner, copy] = notes = attributes(view, "#block-slot-drawer-#{slot} [data-parent_uid]", "data-uid")

      select(view, other)
      select(view, owner)
      assert attributes(view, "#block-slot-drawer-#{slot} [data-parent_uid]", "data-uid") == notes
      assert typed(view, inner, @text) == "<p>My note</p>"
      assert typed(view, copy, @text) == "<p>My note</p>"
    end
  end

  describe "the block fields of an entry" do
    setup %{current_user: user} do
      # `Article` hides its blocks at this title, and has notes in another form
      {:ok, article} =
        Brando.SyncTest.create_article(
          %{title: "Hide the blocks", slug: "long", language: "no", status: "published", year: 2020},
          user
        )

      {:ok, article: article}
    end

    test "share the first blocks, and each draws its own", %{article: article} = c do
      blocks = article_texts!(c, Article.Blocks, 15)
      notes = article_texts!(c, Article.Notes, 15)
      {view, _html} = live_form(c.conn, "/admin/articles/update/#{article.id}/notes", "article_form")
      Brando.Test.await_selector(view, "#block-field-notes")

      assert drawn(view) == blocks ++ Enum.take(notes, 5)
      show(view, [List.last(notes)], "#block-field-notes")
      assert drawn(view) == blocks ++ Enum.take(notes, 5) ++ [List.last(notes)]
    end

    test "open with none of a hidden one's, until it shows", %{article: article} = c do
      uids = article_texts!(c, Article.Blocks, 25)
      {view, _html} = live_form(c.conn, "/admin/articles/update/#{article.id}", "article_form")
      Brando.Test.await_selector(view, "#block-field-blocks")
      assert waiting(view) == uids

      params = view |> render() |> form_params("#article_form_form") |> put_in(["article", "title"], "Long")
      view |> element("#article_form_form") |> render_change(Map.put(params, "_target", ["article", "title"]))
      show(view, Enum.take(uids, 2))
      assert drawn(view) == Enum.take(uids, 2)
    end
  end

  describe "what a placeholder says" do
    test "follows collapsing and moving blocks nobody has drawn", c do
      texts!(c, 20)
      [from, to, moved, stays] = uids(4)
      roots!(c, [container(from, [text(c, moved, "M"), text(c, stays, "S")]), container(to, [text(c, uid(), "T")])])
      view = open(c)

      menu(view, "collapse_root_blocks")
      assert waiting(view, ".is-collapsed") == [from, to]
      menu(view, "expand_root_blocks")
      assert waiting(view, ".is-collapsed") == []

      move(view, moved, {from, 0}, {to, 1})
      assert {said(view, from), said(view, to)} == {"Container | 1 block", "Container | 2 blocks"}

      show(view, [moved])
      assert attributes(view, "#block-#{to}-children > div", "data-uid") |> List.last() == moved
      assert typed(view, moved, @text) == "<p>M</p>"
    end

    test "lists the blocks, notes and anchors in it, the notes as they are drawn", c do
      texts!(c, 20)
      [box, one, two, note_one, note_two, inner] = uids(6)
      anchor = ~s(<span data-type="jump-anchor" id="caf&eacute;">Here</span>)

      roots!(c, [
        container(box, [
          Map.put(text(c, one, noted(note_one)), "children", [note(c, note_one, inner)]),
          text(c, two, noted(note_two) <> anchor)
        ])
      ])

      view = open(c)
      placeholder = &attributes(view, "#placeholder-#{box}", &1)
      assert placeholder.("data-blocks") == [Enum.join([box, one, note_one, inner, two], " ")]
      assert placeholder.("data-notes") == [Enum.join([note_one, note_two], " ")]
      assert placeholder.("data-anchors") == [~s(["café"])]
      # The drawer is no block of its own
      assert said(view, box) == "Container | 3 blocks"
    end
  end

  describe "a region or a footnote" do
    test "is drawn with its block, and what is in it when it is asked for", c do
      [block, slot, inner] = uids(3)
      texts!(c, 19)
      roots!(c, [Map.put(text(c, block, noted(slot)), "children", [note(c, slot, inner)])])
      view = open(c)

      # The block is the 20th, its note the 21st
      assert List.last(drawn(view)) == block
      assert has_element?(view, "#block-slot-drawer-#{slot} #placeholder-#{inner}")

      show(view, [inner])
      assert has_element?(view, "#block-slot-drawer-#{slot} #block-#{inner}")
    end
  end

  ## The page

  defp open(c, connect \\ %{}) do
    {view, _html} = c.conn |> put_connect_params(connect) |> live_form("/admin/pages/update/#{c.page.id}")
    Brando.Test.await_selector(view, "#block-field-blocks")
    view
  end

  defp back(c, uids) do
    c.conn |> put_connect_params(%{"brando_blocks" => uids}) |> live("/admin/pages/update/#{c.page.id}")
  end

  # The page as it was when it lost its connection. The session has stored the
  # work. It lives on in the page of a colleague, or ends too.
  defp leave(c, view) do
    html = render(view)
    ref = EditSession.ref_for(c.page)
    session = EditSession.whereis(ref)
    flush_all()
    if c.back == :reconnect, do: {:ok, _, _, _} = EditSession.join_text(ref, read_only: true)
    kill_live(view)

    if c.back == :restart do
      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}
    end

    html
  end

  defp find(html, selector), do: html |> Floki.parse_document!() |> Floki.find(selector)
  defp drawn_in(html), do: html |> find(@drawn) |> Floki.attribute("data-block-uid")

  defp colleague(c) do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    %{c | conn: log_in_user(Phoenix.ConnTest.build_conn(), user)}
  end

  defp session(c) do
    {:ok, %{state: state}} = c.page |> EditSession.ref_for() |> EditSession.whereis() |> EditSession.fetch(:blocks)
    state
  end

  # As the page asks, and hears when they are there
  defp show(view, uids, field \\ "#block-field-blocks") do
    request = System.unique_integer([:positive])

    view
    |> with_target(cid_of(view, field))
    |> render_hook("show_blocks", %{"uids" => uids, "request" => request})

    assert_push_event(view, "b:blocks_shown", %{request: ^request})
    settle(view)
  end

  # How often each block has been given its form again since
  defp count_shown(view) do
    {id, test, pid} = {make_ref(), self(), view.pid}

    :telemetry.attach(
      id,
      [:phoenix, :live_component, :update, :start],
      fn _event, _measurements, %{assigns_sockets: updates}, _config ->
        for {%{event: "replace_form"}, socket} <- updates, self() == pid, do: send(test, {id, socket.assigns.uid})
      end,
      nil
    )

    fn ->
      :telemetry.detach(id)
      Enum.frequencies(received(id))
    end
  end

  defp received(id) do
    receive do
      {^id, uid} -> [uid | received(id)]
    after
      0 -> []
    end
  end

  defp show_all(view) do
    case waiting(view) do
      [] -> view
      uids -> view |> tap(&show(&1, uids)) |> show_all()
    end
  end

  defp select(view, uid) do
    view |> element("#frontend-editor") |> render_hook("select", %{"uid" => uid})
    Brando.Test.await_selector(view, ".focus-target[data-block-uid='#{uid}']")
    settle(view)
  end

  defp drawn(view), do: attributes(view, @drawn, "data-block-uid")
  defp waiting(view, state \\ ""), do: attributes(view, "[data-block-placeholder]#{state}", "data-block-placeholder")
  defp roots(view), do: attributes(view, "#block-field-blocks > .entry-block", "data-uid")

  defp said(view, uid) do
    button = view |> element("#placeholder-#{uid}") |> render() |> Floki.parse_fragment!()
    button |> Floki.text(sep: " ") |> String.split() |> Enum.join(" ")
  end

  defp attributes(view, selector, name),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(selector, name)

  defp typed(view, uid, [form | _] = path),
    do: view |> render() |> form_params("##{form}_form-#{uid}") |> get_in(path)

  defp type(view, uid, path, text), do: set(view, uid, path, text)

  defp set(view, uid, [form | _] = path, value) do
    selector = "##{form}_form-#{uid}"
    params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)
    view |> element(selector) |> render_change(params)
    settle(view)
  end

  defp click(view, uid, event) do
    view |> element("#block-#{uid}-dropdown button[phx-click=#{event}]") |> render_click()
    settle(view)
  end

  defp menu(view, event) do
    view |> element("#block-field-blocks-actions-dropdown button[phx-click=#{event}]") |> render_click()
    settle(view)
  end

  # From one parent to another, in the outline
  defp move(view, uid, {from, old}, {to, new}) do
    params = Map.merge(drag(uid, old, new), %{"from" => %{"parentUid" => from}, "to" => %{"parentUid" => to}})
    view |> with_target(cid_of(view, "#block-field-blocks")) |> render_hook("outline_reposition", params)
    settle(view)
  end

  defp drag(uid, old, new), do: %{"uid" => uid, "old" => old, "new" => new}

  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end

  # The block a save that is refused goes to
  defp refused(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:scroll_to_first_error", %{block: uid}, 5_000)
    uid
  end

  # The blocks that show an error
  defp errors(view) do
    page = view |> render() |> Floki.parse_document!()
    for uid <- drawn(view), Floki.find(page, "form[id$='_form-#{uid}'] .field-error") != [], do: uid
  end

  defp save_and_stay(view) do
    draft = &put_in(&1, ["page", "status"], "draft")
    push_save(view, "page_form", %{"stay" => true}, draft)
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token}, draft)
    settle(view)
  end

  ## Rows

  defp saved(page), do: page |> Brando.EditSessionEditors.rows() |> Enum.map(& &1.block)
  defp body(%{refs: [%{data: %{data: %{text: text}}}]}), do: text

  defp uid, do: Brando.Utils.generate_uid()
  defp uids(count), do: for(_ <- 1..count, do: uid())

  # `count` texts at the end of the page, numbered from 0, with `extra` params
  # by number
  defp texts!(c, count, extra \\ %{}) do
    uids = uids(count)
    roots!(c, for({uid, n} <- Enum.with_index(uids), do: Map.merge(text(c, uid, "#{n}"), Map.get(extra, n, %{}))))
    uids
  end

  defp article_texts!(c, join, count) do
    for n <- 1..count, do: insert_root!(c.current_user, c.article, n, text(c, uid(), "#{n}"), join).uid
  end

  defp text(c, uid, text) do
    text = if String.starts_with?(text, "<"), do: text, else: "<p>#{text}</p>"
    data = %{"text" => text, "footnotes" => true, "footnote_module_set" => "all"}
    %{"uid" => uid, "module_id" => c.text.id, "refs" => [ref(data)]}
  end

  defp sized(c, uid) do
    options = [%{"label" => "Half", "value" => "half"}, %{"label" => "Full", "value" => "full"}]
    size = %{"type" => "select", "key" => "size", "label" => "Size", "value" => "half", "options" => options}
    %{"uid" => uid, "module_id" => c.sized.id, "vars" => [size]}
  end

  defp ref(data), do: %{"uid" => uid(), "name" => "body", "data" => %{"type" => "text", "data" => data}}
  defp noted(note), do: ~s(<p>Body<sup data-footnote-uid="#{note}">•</sup></p>)
  defp container(uid, children), do: %{"uid" => uid, "type" => "container", "children" => children}

  defp team(c, uid, members) do
    children =
      for {uid, name} <- members do
        vars = [%{"type" => "string", "key" => "name", "label" => "Name", "value" => name}]
        %{"uid" => uid, "type" => "module_entry", "module_id" => c.member.id, "vars" => vars}
      end

    %{"uid" => uid, "module_id" => c.team.id, "multi" => true, "children" => children}
  end

  defp note(c, uid, inner) do
    slot = %{"type" => "slot", "slot_kind" => "footnote", "slot_name" => "body", "slot_module_set" => "all"}

    Map.merge(slot, %{
      "uid" => uid,
      "children" => [%{"uid" => inner, "module_id" => c.plain.id, "refs" => [ref(%{"text" => "<p>Note</p>"})]}]
    })
  end

  defp roots!(c, roots) do
    first = Repo.aggregate(from(j in Page.Blocks, where: j.entry_id == ^c.page.id), :count)
    for {params, sequence} <- Enum.with_index(roots, first), do: insert_root!(c.current_user, c.page, sequence, params)
  end
end

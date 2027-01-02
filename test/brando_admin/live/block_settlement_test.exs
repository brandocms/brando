defmodule BrandoAdmin.BlockSettlementTest do
  # A save settles a change to a block when the write asked for it, the site's
  # context returned it and the entry still has it once its callbacks have run.
  # Whatever fails one of the three is still its author's unsaved work, in every
  # editor's form. Two editors in an article whose context a test decides.
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, remove_row: 3, set: 4, shown_text: 2, type: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1, flush_all: 0]
  import Brando.TwoArticleEditors

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.EditSession
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  # By the session it was in, or from before it
  @on_offer "[data-testid=taken-out] button, [data-testid=draft-notice] button"

  setup c do
    put_test_env(:collaborative_text, c[:shared] || false)
    two_editors(c)
  end

  test "a save that stores everything leaves nothing pending", c do
    type(c.a, "one", "<p>One by Ann</p>")
    describe(c.b, "two", "Two by Bob")
    save(c.a)

    assert stored(c.article) == [
             {"one", nil, "<p>One by Ann</p>"},
             {"two", "Two by Bob", "<p>two</p>"},
             {"three", nil, "<p>three</p>"}
           ]

    assert %{authors: authors, diffs: diffs} = state(c.article)
    assert {authors, diffs} == {%{}, %{}}
  end

  test "a field the site's code drops stays its author's unsaved work, and the next save stores it", c do
    type(c.a, "one", "<p>One by Ann</p>")
    describe(c.b, "one", "Described by Bob")
    await(fn -> description(c.a, "one") == "Described by Bob" end)
    in_context(c.a, &without(&1, "one", [:description]))
    save(c.a)

    assert hd(stored(c.article)) == {"one", nil, "<p>One by Ann</p>"}
    assert unsaved(c.article, "one") == [c.bob.id]
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "Described by Bob" end)

    save(c.a)
    assert hd(stored(c.article)) == {"one", "Described by Bob", "<p>One by Ann</p>"}
    assert unsaved(c.article, "one") == []
  end

  test "text in a ref the site's code drops keeps the ref's other settings as they are stored", c do
    type(c.a, "one", "<p>One by Ann</p>")

    in_context(c.a, &without(&1, "one", [:refs]))

    # something else in the same ref is stored meanwhile
    after_save(c.a, fn article, _user ->
      [%{block: %{refs: [ref]}} | _] = EditSession.saved_rows(Article, article.id).blocks
      ref |> Changeset.change(description: "Kept") |> Repo.update!()
    end)

    save(c.a)
    assert unsaved(c.article, "one") == [c.ann.id]
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "one") == "<p>One by Ann</p>" end)

    save(c.b)
    assert hd(stored(c.article)) == {"one", nil, "<p>One by Ann</p>"}
    assert hd(hd(EditSession.saved_rows(Article, c.article.id).blocks).block.refs).description == "Kept"
    assert state(c.article).diffs == %{}
  end

  test "a value the site's code makes another settles it", c do
    describe(c.a, "one", "described by ann")

    in_context(
      c.a,
      &in_block(&1, "one", fn block -> Changeset.update_change(block, :description, fn d -> String.upcase(d) end) end)
    )

    save(c.a)

    assert hd(stored(c.article)) == {"one", "DESCRIBED BY ANN", "<p>one</p>"}
    assert unsaved(c.article, "one") == []
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "DESCRIBED BY ANN" end)
  end

  # A new block comes back with what it has not got left out
  test "a value the site's code makes another settles it beside a new block too", c do
    row = add_row!(c)
    describe(c.a, "one", "described by ann")

    in_context(
      c.a,
      &in_block(&1, "one", fn block -> Changeset.update_change(block, :description, fn d -> String.upcase(d) end) end)
    )

    save(c.a)
    assert {"one", "DESCRIBED BY ANN", _} = hd(stored(c.article))
    assert [_, _, _, {^row, _, _}] = stored(c.article)
    assert state(c.article).authors == %{}
  end

  # Of a module with one block that comes with it
  defp add_row!(c) do
    row = Fixtures.module!(c.user, "Row", "<section>{{ content }}</section>", multi: true)
    item = Fixtures.module!(c.user, "Item", "<p></p>", parent_id: row.id)
    blocks(c.a, event: "insert_block", sequence: 3, module_id: row.id)
    await(fn -> length(state(c.article).order) == 4 end)
    [_, _, _, uid] = state(c.article).order
    await(fn -> has_element?(c.a, "#entry_block_form-#{uid}") end)
    blocks(c.a, event: "insert_block", parent_uid: uid, module_id: item.id, type: :module_entry, sequence: 0)
    await(fn -> match?([_], state(c.article).child_order[uid]) end)
    uid
  end

  test "a value a callback replaces after the write is unsaved again", c do
    describe(c.a, "one", "Described by Ann")

    after_save(c.a, fn _article, _user ->
      Block |> Repo.get_by!(uid: "one") |> Changeset.change(description: "Replaced") |> Repo.update!()
    end)

    save(c.a)
    assert unsaved(c.article, "one") == [c.ann.id]
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "Described by Ann" end)
  end

  test "a new block the site's code leaves out stays new, with everybody's work in it", c do
    blocks(c.a, event: "insert_block", sequence: 1, module_id: c.text_module.id)

    await(fn -> length(state(c.article).order) == 4 end)
    [_, uid | _] = state(c.article).order
    await(fn -> has_element?(c.b, "#entry_block_form-#{uid}") end)
    type(c.b, uid, "<p>New by Bob</p>")
    await(fn -> shown_text(c.a, uid) == "<p>New by Bob</p>" end)

    in_context(c.a, fn blocks -> Enum.reject(blocks, &(Changeset.get_field(&1, :block).uid == uid)) end)
    save(c.a)
    assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(one two three)
    assert %{order: ["one", ^uid, "two", "three"], statuses: %{^uid => :inserted}} = state(c.article)
    assert unsaved(c.article, uid) == Enum.sort([c.ann.id, c.bob.id])

    save(c.b)
    assert [{"one", _, _}, {^uid, _, "<p>New by Bob</p>"}, _, _] = stored(c.article)
    assert state(c.article).authors == %{}
  end

  test "a removal and a new order the site's code ignores are still to be saved", c do
    blocks(c.a, event: "delete_block", uid: "one")

    target = with_target(c.b, cid_of(c.b, "#article_form-blocks-blocks-wrapper"))
    await(fn -> state(c.article).order == ["two", "three"] end)
    await(fn -> not has_element?(c.b, "#entry_block_form-one") end)
    render_hook(target, "reposition", %{"uid" => "three", "old" => 1, "new" => 0})
    await(fn -> state(c.article).order == ["three", "two"] end)

    in_update(c.a, &%{&1 | changes: Map.delete(&1.changes, :entry_blocks)})

    save(c.a)
    assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(one two three)
    assert %{order: ["three", "two"], deleted: ["one"]} = state = state(c.article)
    assert Ops.marks(state, "one").removed |> hd() |> Map.get(:author_id) == c.ann.id
    assert Ops.marks(state, "three").place |> hd() |> Map.get(:author_id) == c.bob.id

    save(c.b)
    assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(three two)
    assert %{authors: authors, deleted: []} = state(c.article)
    assert authors == %{}
  end

  # Markup is a superuser's to change. A save by anyone else writes the block
  # with the markup it had, and must not take the change for saved.
  test "markup an editor may not save stays the superuser's unsaved work", %{article: article} = c do
    icon =
      Fixtures.module!(c.user, "Icon", "{% ref refs.icon %}",
        refs: [Fixtures.ref("icon", %{type: "svg", data: %{code: "<svg><!-- module --></svg>"}})]
      )

    ref = %{"uid" => "icon-ref", "name" => "icon", "data" => %{"type" => "svg", "data" => %{"code" => "<svg></svg>"}}}

    params = %{
      "uid" => "icon",
      "type" => "module",
      "module_id" => icon.id,
      "source" => to_string(Article.Blocks),
      "refs" => [ref]
    }

    block = %Block{} |> Block.recursive_block_changeset(params, c.ann) |> Repo.insert!()
    Repo.insert!(%Article.Blocks{entry_id: article.id, block_id: block.id, sequence: 3})
    EditSession.sync_saved(article)
    editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    d = open(log_in_user(Phoenix.ConnTest.build_conn(), editor), article)
    code = ["entry_block", "block", "refs", "0", "data", "data", "code"]
    stored = fn -> hd(List.last(EditSession.saved_rows(Article, article.id).blocks).block.refs).data.data.code end

    await(fn -> has_element?(c.a, "#entry_block_form-icon") end)
    set(c.a, "icon", code, "<svg><path/></svg>")
    await(fn -> unsaved(article, "icon") == [c.ann.id] end)
    describe(d, "one", "By an editor")
    save(d)
    assert hd(stored(article)) == {"one", "By an editor", "<p>one</p>"}
    assert stored.() == "<svg></svg>"
    assert unsaved(article, "icon") == [c.ann.id]
    assert unsaved(article, "one") == []

    save(c.a)
    assert stored.() == "<svg><path/></svg>"
    assert unsaved(article, "icon") == []
  end

  test "a save that closes the form keeps what the site's code dropped in its author's draft", c do
    describe(c.a, "one", "Described by Ann")
    describe(c.b, "two", "Described by Bob")
    await(fn -> description(c.a, "two") == "Described by Bob" end)

    in_context(c.a, fn blocks -> Enum.reduce(~w(one two), blocks, &without(&2, &1, [:description])) end)

    save(c.a, false)
    assert_redirect(c.a)
    assert unsaved(c.article, "one") == [c.ann.id]
    assert unsaved(c.article, "two") == [c.bob.id]
    await(fn -> description(c.b, "one") == "Described by Ann" end)

    assert [draft] = drafts(c.ann)
    assert %{["blocks", "blocks", "one"] => %{"fields" => [field]}} = edits(draft)
    assert %{"value" => "Described by Ann"} = field
    assert map_size(edits(draft)) == 1
  end

  # What is typed while the save runs is on top of what it left
  test "a change made during a save goes over the one the save dropped", c do
    describe(c.a, "one", "First")
    test = self()

    in_context(c.a, &without(&1, "one", [:description]))

    # The transaction is done by then: while it runs, no other page can read
    giving_back(c.a, fn article ->
      describe(c.b, "two", "By Bob meanwhile")
      send(test, :written)
      article
    end)

    save(c.a)
    assert_received :written
    assert unsaved(c.article, "one") == [c.ann.id]
    assert unsaved(c.article, "two") == [c.bob.id]
    describe(c.b, "one", "Over it")
    await(fn -> description(c.a, "one") == "Over it" end)
    assert unsaved(c.article, "one") == [c.bob.id]
  end

  describe "with two variables that share a key," do
    setup c, do: {:ok, images: two_photos(c)}

    test "one picked in the second during the save stays there", %{images: [first, second]} = c do
      pick_photo(c.a, "photos", 1, first)
      push_save(c.a, "article_form", %{"stay" => true})
      assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
      pick_photo(c.a, "photos", 1, second)
      push_save(c.a, "article_form", %{"token" => token})
      settle(c.a)

      assert stored_photos(c.article) == [nil, first]
      assert unsaved(c.article, "photos") == [c.ann.id]
      for view <- [c.a, c.b], do: await(fn -> shown_photos(view) == [nil, second] end)
      save(c.a)
      assert stored_photos(c.article) == [nil, second]
      assert state(c.article).authors == %{}
    end

    test "one the site's code drops from the second stays there", %{images: [first, second]} = c do
      pick_photo(c.a, "photos", 0, first)
      pick_photo(c.b, "photos", 1, second)
      await(fn -> shown_photos(c.a) == [first, second] end)

      without_last = fn vars -> List.update_at(vars, -1, &Changeset.delete_change(&1, :image_id)) end
      in_context(c.a, &in_block(&1, "photos", fn block -> update_in(block.changes.vars, without_last) end))
      save(c.a)
      assert stored_photos(c.article) == [first, nil]
      assert unsaved(c.article, "photos") == [c.bob.id]
      for view <- [c.a, c.b], do: await(fn -> shown_photos(view) == [first, second] end)

      save(c.b)
      assert stored_photos(c.article) == [first, second]
      assert state(c.article).authors == %{}
    end

    # A new block's variables have no ids
    test "a new block has them each with its own, also after a pick during its first save", %{images: images} = c do
      [first, second] = images
      uid = insert_photos(c)
      pick_photo(c.a, uid, 1, first)

      push_save(c.a, "article_form", %{"stay" => true})
      assert_push_event(c.a, "b:submit", %{token: token}, 5_000)
      pick_photo(c.a, uid, 0, second)
      push_save(c.a, "article_form", %{"token" => token})
      settle(c.a)

      assert stored_photos(c.article, uid) == [nil, first]
      for view <- [c.a, c.b], do: await(fn -> shown_photos(view, uid) == [second, first] end)
      save(c.a)
      assert stored_photos(c.article, uid) == [second, first]
      assert state(c.article).authors == %{}
    end

    test "one in a new block that a callback replaces is unsaved again", %{images: [first, second]} = c do
      uid = insert_photos(c)
      pick_photo(c.a, uid, 0, first)
      await(fn -> shown_photos(c.b, uid) == [first, nil] end)
      pick_photo(c.b, uid, 1, second)
      await(fn -> shown_photos(c.a, uid) == [first, second] end)

      after_save(c.a, fn _article, _user ->
        [_, last] = Repo.preload(Repo.get_by!(Block, uid: uid), :vars).vars
        last |> Changeset.change(image_id: first) |> Repo.update!()
      end)

      save(c.a)
      assert stored_photos(c.article, uid) == [first, first]
      for view <- [c.a, c.b], do: await(fn -> shown_photos(view, uid) == [first, second] end)
      save(c.b)
      assert stored_photos(c.article, uid) == [first, second]
      assert state(c.article).authors == %{}
    end

    # Dragged to another row, a block has new variables in its form, without an ID to tell
    # the two apart: they are one value there. The change to one of them from before has no
    # place once that is set, and a save must not end the session over it
    test "the session goes on after a save when a colleague picked before a drag, and somebody after it", c do
      [first, second] = c.images
      rows_with_photos(c)
      pick_in_row(c.b, 0, first)
      await(fn -> photos_in_row(c.a) == [first, nil] end)
      drag(c.a, "pair", {"from", 0}, {"to", 0})
      await(fn -> photos_in_row(c.a) == [first, nil] and state(c.article).parents["pair"] == "to" end)
      pick_in_row(c.a, 1, second)
      await(fn -> photos_in_row(c.b) == [first, second] end)
      saved_by_both(c, [first, second])
    end

    test "what is picked in the block where it was, as somebody drags it and picks, is on offer", c do
      [first, second] = c.images
      rows_with_photos(c)
      session = EditSession.whereis(EditSession.ref_for(c.article))
      :sys.suspend(session)
      drag(c.a, "pair", {"from", 0}, {"to", 0})
      pick_in_row(c.a, 1, second)
      pick_in_row(c.b, 0, first)
      :sys.resume(session)
      await(fn -> photos_in_row(c.b) == [nil, second] end)
      saved_by_both(c, [nil, second])
      assert inspect(edits(c.bob |> drafts() |> hd())) =~ "#{first}"
    end

    defp saved_by_both(c, photos) do
      session = EditSession.whereis(EditSession.ref_for(c.article))

      for view <- [c.a, c.b] do
        save(view)
        assert %{vars: vars, parent_id: parent} = Block |> Repo.get_by!(uid: "pair") |> Repo.preload(:vars)
        assert {Enum.map(vars, & &1.image_id), parent} == {photos, Repo.get_by!(Block, uid: "to").id}
        assert EditSession.whereis(EditSession.ref_for(c.article)) == session
        assert state(c.article).authors == %{}
      end

      flush_all()
      assert drafts(c.ann) == []
    end

    defp rows_with_photos(c) do
      row = Fixtures.module!(c.user, "Row", "<section>{{ content }}</section>", multi: true)
      %{module_id: module, vars: vars} = Block |> Repo.get_by!(uid: "photos") |> Repo.preload(:vars)
      vars = for var <- vars, do: %{"type" => "image", "key" => var.key, "label" => "Photo", "sequence" => var.sequence}
      pair = %{"uid" => "pair", "type" => "module_entry", "module_id" => module, "vars" => vars, "sequence" => 0}

      for {uid, children} <- [{"from", [pair]}, {"to", []}],
          do:
            add_root!(c, %{
              "uid" => uid,
              "type" => "module",
              "module_id" => row.id,
              "multi" => true,
              "children" => children
            })

      Block |> Repo.get_by!(uid: "pair") |> Fixtures.one_key!("photo")
      EditSession.sync_saved(c.article)
    end

    defp pick_in_row(view, index, image) do
      form = "#child_block_form-pair"
      path = ["child_block", "vars", to_string(index), "image_id"]
      params = view |> render() |> form_params(form) |> put_in(path, to_string(image)) |> Map.put("_target", path)
      view |> element(form) |> render_change(params)
    end

    defp photos_in_row(view) do
      params = view |> render() |> form_params("#child_block_form-pair")

      for n <- ~w(0 1),
          id = get_in(params, ["child_block", "vars", n, "image_id"]),
          do: if(id != "", do: String.to_integer(id))
    end

    defp insert_photos(c) do
      module = Repo.get_by!(Block, uid: "photos").module_id
      blocks(c.a, event: "insert_block", sequence: 0, module_id: module)
      await(fn -> length(state(c.article).order) == 5 end)
      [uid | _] = state(c.article).order
      for view <- [c.a, c.b], do: await(fn -> has_element?(view, "#entry_block_form-#{uid}") end)
      uid
    end
  end

  # What is stored of the user's blocks, by uid
  defp stored_blocks(user) do
    assert [draft] = drafts(user)
    for {["blocks", "blocks", uid], value} <- edits(draft), into: %{}, do: {uid, value}
  end

  defp insert_text(view, c) do
    known = state(c.article).order
    blocks(view, event: "insert_block", sequence: 1, module_id: c.text_module.id)
    await(fn -> length(state(c.article).order) > length(known) end)
    [uid] = state(c.article).order -- known
    for view <- [c.a, c.b], do: await(fn -> has_element?(view, "#entry_block_form-#{uid}") end)
    uid
  end

  test "the saver's draft has nothing others wrote in a block that is left out", c do
    [anns, bobs] = for view <- [c.a, c.b], do: insert_text(view, c)
    describe(c.a, anns, "Ann in hers")
    type(c.b, anns, "<p>Bob in Ann's</p>")
    describe(c.b, bobs, "Bob in his")
    type(c.a, bobs, "<p>Ann in Bob's</p>")
    describe(c.b, "two", "Bob in a saved one")
    await(fn -> shown_text(c.a, anns) == "<p>Bob in Ann's</p>" and description(c.a, "two") == "Bob in a saved one" end)

    in_update(c.a, &%{&1 | changes: Map.delete(&1.changes, :entry_blocks)})
    save(c.a, false)
    assert_redirect(c.a)
    assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(one two three)

    kept = stored_blocks(c.ann)
    refute inspect(kept, limit: :infinity, printable_limit: :infinity) =~ "Bob in"
    module_id = c.text_module.id

    assert %{"inserted" => %{"description" => "Ann in hers", "module_id" => ^module_id, "refs" => [%{"name" => "body"}]}} =
             kept[anns]

    assert %{"fields" => [%{"value" => "<p>Ann in Bob's</p>"}], "module" => %{"module_id" => ^module_id}} = kept[bobs]

    # everybody's is still in the session
    assert unsaved(c.article, anns) == Enum.sort([c.ann.id, c.bob.id])
    await(fn -> shown_text(c.b, bobs) == "<p>Ann in Bob's</p>" and shown_text(c.b, anns) == "<p>Bob in Ann's</p>" end)
  end

  # What a slot takes in is of the kind that was picked for it, by whoever
  test "the saver's draft has what was put in a slot for media, with their other fields", c do
    data = %{available_blocks: ["picture", "gallery"], template_picture: %{}, template_gallery: %{}}
    slot = Fixtures.ref("it", %{type: "media", data: data})
    module = Fixtures.module!(c.user, "Slot", "{% ref refs.it %}", refs: [slot])
    kept = %{"available_blocks" => ["picture", "gallery"], "template_picture" => %{}, "template_gallery" => %{}}
    ref = %{"name" => "it", "data" => %{"type" => "media", "data" => kept}}

    for uid <- ~w(hers his) do
      refs = [Map.put(ref, "uid", uid <> "-ref")]
      add_root!(c, %{"uid" => uid, "type" => "module", "module_id" => module.id, "refs" => refs})
    end

    pick(c.a, "hers", "gallery")
    pick(c.b, "his", "picture")
    alt = ~w(entry_block block refs 0 data data alt)
    await(fn -> c.a |> render() |> form_params("#entry_block_form-his") |> get_in(alt) != nil end)
    set(c.a, "his", alt, "Ann in his")
    type_title(c.a, "By Ann")

    in_update(c.a, &%{&1 | changes: %{}})
    save(c.a, false)
    assert_redirect(c.a)
    assert [draft] = drafts(c.ann)
    assert %{["title"] => %{"title" => "By Ann"}} = edits(draft)
    # What only a slot has is emptied with the pick
    [hers, [his]] =
      for uid <- ~w(hers his), do: Enum.reject(stored_blocks(c.ann)[uid]["fields"], &is_nil(&1["value"]))

    # Which kind it is, and what one of that kind starts with
    assert Enum.all?(hers, &(&1["kind"] == "gallery"))
    assert %{"value" => "gallery"} = Enum.find(hers, &match?([_ref, "data", "type"], &1["at"]))
    assert %{"value" => ["image", "video"]} = Enum.find(hers, &match?([_ref, "data", "data", "allowed_types"], &1["at"]))
    assert %{"at" => [_ref, "data", "data", "alt"], "kind" => "picture", "value" => "Ann in his"} = his
  end

  defp pick(view, uid, kind) do
    slot = "#block-#{uid}-ref-media-wrapper"
    await(fn -> has_element?(view, slot) end)
    view |> with_target(cid_of(view, slot)) |> render_click("select_block", %{"block" => kind})
    await(fn -> not has_element?(view, slot) end)
  end

  for saved? <- [false, true] do
    test "what is in a block a colleague removes stays on offer to who wrote it (saved: #{saved?})", c do
      type(c.a, "two", "<p>Written by Ann</p>")
      flush_all()
      kill_live(c.a)
      blocks(c.b, event: "delete_block", uid: "two")
      await(fn -> not has_element?(c.b, "#entry_block_form-two") end)
      if unquote(saved?), do: save(c.b)
      flush_all()
      kill_live(c.b)
      await(fn -> EditSession.whereis(EditSession.ref_for(c.article)) == nil end)
      assert length(stored(c.article)) == if(unquote(saved?), do: 2, else: 3)

      a = open(c.conn, c.article)
      a |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
      assert a |> element("[data-testid=draft-panel]") |> render() =~ "Written by Ann"
      a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()

      if unquote(saved?) do
        # It has no place to go to, and stays
        await(fn -> has_element?(a, "[data-testid=draft-notice]") or has_element?(a, ".draft-save-history") end)
        assert [draft] = drafts(c.ann)
        assert inspect(edits(draft)) =~ "Written by Ann"
      else
        await(fn -> shown_text(a, "two") == "<p>Written by Ann</p>" end)
      end
    end
  end

  test "what is in a block a colleague's save removed is on offer to who wrote it while the colleague goes on", c do
    type(c.a, "two", "<p>Written by Ann</p>")
    flush_all()
    kill_live(c.a)
    blocks(c.b, event: "delete_block", uid: "two")
    await(fn -> not has_element?(c.b, "#entry_block_form-two") end)
    save(c.b)
    flush_all()

    a = open(c.conn, c.article)
    a |> element("[data-testid=taken-out] button", "Have a look") |> render_click()
    assert a |> element("[data-testid=draft-panel]") |> render() =~ "Written by Ann"
    assert a |> element("[data-testid=draft-status]") |> render() =~ "No unsaved changes"

    a |> element("[data-testid=draft-panel] button[phx-click=draft_discard]") |> render_click()
    assert drafts(c.ann) == []
    type(a, "one", "<p>Since then</p>")
    assert [draft] = drafts(c.ann)
    assert [{["blocks", "blocks", "one"], one}] = Map.to_list(edits(draft))
    assert inspect(one) =~ "Since then"
  end

  # One of a module nothing else of hers has
  defp insert_own(c) do
    ref = Fixtures.ref("body", %{type: "text", data: %{text: ""}})
    module = Fixtures.module!(c.user, "Own", "{% ref refs.body %}", refs: [ref])
    uid = insert_text(c.a, %{c | text_module: module})
    type(c.a, uid, "<p>Written by Ann</p>")
    await(fn -> shown_text(c.b, uid) == "<p>Written by Ann</p>" end)
    flush_all()
    uid
  end

  defp remove(view, uid) do
    blocks(view, event: "delete_block", uid: uid)
    await(fn -> not has_element?(view, "#entry_block_form-#{uid}") end)
  end

  defp ended(c, views) do
    for view <- views, do: kill_live(view)
    await(fn -> EditSession.whereis(EditSession.ref_for(c.article)) == nil end)
  end

  test "a block that came back from the panel can be removed again, and put back", c do
    uid = insert_own(c)
    remove(c.b, uid)
    save(c.b)
    await(fn -> has_element?(c.a, "[data-testid=taken-out] button", "Have a look") end)
    c.a |> element("[data-testid=taken-out] button", "Have a look") |> render_click()
    c.a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    for view <- [c.a, c.b], do: await(fn -> has_element?(view, "#entry_block_form-#{uid}") end)

    remove(c.b, uid)
    await(fn -> has_element?(c.a, "[data-testid=taken-out] button", "Put it back") end)
    c.a |> element("[data-testid=taken-out] button", "Put it back") |> render_click()
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, uid) == "<p>Written by Ann</p>" end)
    await(fn -> not has_element?(c.a, "[data-testid=taken-out]") end)
  end

  test "a new block a colleague removes can be restored after its author has gone on in others", c do
    uid = insert_own(c)
    remove(c.b, uid)
    flush_all()
    type(c.a, "one", "<p>Ann in one</p>")
    settle(c.a)
    flush_all()
    describe(c.a, "two", "Ann in two")
    settle(c.a)
    flush_all()
    ended(c, [c.a, c.b])

    a = open(c.conn, c.article)
    a |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
    a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> has_element?(a, "#entry_block_form-#{uid}") end)
    assert shown_text(a, uid) == "<p>Written by Ann</p>"
    assert shown_text(a, "one") == "<p>Ann in one</p>"
    await(fn -> not has_element?(a, "[data-testid=draft-notice]") end)
    assert [_draft] = drafts(c.ann)
  end

  for ended? <- [false, true] do
    test "a page that is back doesn't bring back a new block a colleague removed (session ended: #{ended?})", c do
      uid = insert_own(c)
      if unquote(ended?), do: describe(c.a, "one", "Ann in one")
      page = settle(c.a)
      flush_all()
      remove(c.b, uid)
      if unquote(ended?), do: kill_live(c.b), else: save(c.b)
      flush_all()
      kill_live(c.a)
      if unquote(ended?), do: await(fn -> EditSession.whereis(EditSession.ref_for(c.article)) == nil end)

      a = open(c.conn, c.article)
      page_returns(a, page, "article_form")
      if unquote(ended?), do: await(fn -> description(a, "one") == "Ann in one" end)
      flush_all()
      settle(a)
      assert state(c.article).order == ~w(one two three)
      refute has_element?(a, "#entry_block_form-#{uid}")

      # It is there when she asks for it
      a |> element(@on_offer, "Have a look") |> render_click()
      a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      await(fn -> has_element?(a, "#entry_block_form-#{uid}") end)
      assert shown_text(a, uid) == "<p>Written by Ann</p>"
    end
  end

  for answer <- ~w(draft_dismiss draft_restore) do
    test "an editor is asked about what they went on writing after #{answer}", c do
      type(c.a, "two", "<p>Written by Ann</p>")
      settle(c.a)
      flush_all()
      kill_live(c.a)
      remove(c.b, "two")
      save(c.b)
      flush_all()

      a = open(c.conn, c.article)
      a |> element("[data-testid=taken-out] button", "Have a look") |> render_click()
      a |> element("[data-testid=draft-panel] button[phx-click=#{unquote(answer)}]") |> render_click()
      settle(a)
      type(a, "one", "<p>Since then</p>")
      settle(a)
      flush_all()
      ended(c, [a, c.b])

      again = open(c.conn, c.article)
      again |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
      assert again |> element("[data-testid=draft-panel]") |> render() =~ "Since then"
    end
  end

  # A block with a table that has two rows
  defp people(c) do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: "people", name: "People"})
    name = %{type: :string, key: "name", label: %{"en" => "Name"}, table_template_id: template.id, sequence: 0}
    Repo.insert!(struct!(Brando.Content.Var, name))
    loop = "{% for row in table_rows %}{{ row.name }}{% endfor %}"
    module = Fixtures.module!(c.user, "People", loop, table_template_id: template.id)
    var = %{"type" => "string", "key" => "name", "label" => "Name"}

    rows =
      for {name, n} <- Enum.with_index(~w(Alice Carol)),
          do: %{"sync_uid" => name, "sequence" => n, "vars" => [Map.put(var, "value", name)]}

    add_root!(c, %{"uid" => "table", "type" => "module", "module_id" => module.id, "table_rows" => rows})
    :ok
  end

  describe "what was typed in a row of a table that a colleague removes" do
    setup :people

    defp name_row(view, index, name) do
      set(view, "table", ["entry_block", "block", "table_rows", "#{index}", "vars", "0", "value"], name)
      # Until the block has told the form's block field, which tells the session
      settle(view)
    end

    defp row_names(view) do
      rows = view |> render() |> form_params("#entry_block_form-table") |> get_in(["entry_block", "block", "table_rows"])
      for {_index, %{"vars" => %{"0" => %{"value" => name}}}} <- Enum.sort(rows || %{}), do: name
    end

    defp offered(view) do
      view |> element(@on_offer, "Have a look") |> render_click()
      view |> element("[data-testid=draft-panel]") |> render()
    end

    test "is on offer to who typed it when the colleague doesn't save, and is there again", c do
      name_row(c.a, 1, "Carol by Ann")
      describe(c.a, "table", "By Ann")
      flush_all()
      kill_live(c.a)
      remove_row(c.b, "table", 1)
      assert row_names(c.b) == ["Alice"]
      flush_all()
      ended(c, [c.b])

      a = open(c.conn, c.article)
      assert offered(a) =~ "Carol by Ann"
      a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      await(fn -> row_names(a) == ["Alice", "Carol by Ann"] end)
      assert description(a, "table") == "By Ann"
      await(fn -> not has_element?(a, "[data-testid=taken-out]") end)
    end

    test "is kept for who typed it when the colleague saves, and is no unsaved work of theirs", c do
      name_row(c.a, 1, "Carol by Ann")
      flush_all()
      remove_row(c.b, "table", 1)
      save(c.b)
      flush_all()
      await(fn -> c.a |> element("[data-testid=draft-status]") |> render() =~ "No unsaved changes" end)
      assert row_names(c.a) == ["Alice"]
      assert inspect(stored_blocks(c.ann)) =~ "Carol by Ann"

      # What she goes on with in the block is saved as ever, and that stays
      name_row(c.a, 0, "Alice by Ann")
      save(c.a)
      flush_all()
      assert %{"table" => %{"fields" => [%{"value" => "Carol by Ann"}]}} = stored_blocks(c.ann)
      ended(c, [c.a, c.b])
      a = open(c.conn, c.article)
      assert offered(a) =~ "Carol by Ann"
      assert row_names(a) == ["Alice by Ann"]
    end

    for how <- [:save, :outside] do
      test "is still theirs when the block goes later (#{how})", c do
        name_row(c.a, 1, "Carol by Ann")
        flush_all()
        kill_live(c.a)
        remove_row(c.b, "table", 1)
        save(c.b)
        flush_all()

        if unquote(how) == :save do
          remove(c.b, "table")
          save(c.b)
        else
          Repo.delete!(Repo.get_by!(Block, uid: "table"))
          EditSession.sync_saved(c.article)
          await(fn -> not has_element?(c.b, "#entry_block_form-table") end)
        end

        assert %{"table" => %{"fields" => [%{"value" => "Carol by Ann"}]}} = stored_blocks(c.ann)
        ended(c, [c.b])
        assert c.conn |> open(c.article) |> offered() =~ "Carol by Ann"
      end
    end

    test "is gone for good once its author has discarded it, also when they go on in the block", c do
      name_row(c.a, 1, "Carol by Ann")
      flush_all()
      kill_live(c.a)
      remove_row(c.b, "table", 1)
      save(c.b)
      flush_all()

      a = open(c.conn, c.article)
      assert offered(a) =~ "Carol by Ann"
      a |> element("[data-testid=draft-panel] button[phx-click=draft_discard]") |> render_click()
      assert drafts(c.ann) == []
      name_row(a, 0, "Alice by Ann")
      assert %{"table" => %{"fields" => [%{"value" => "Alice by Ann"}]}} = stored_blocks(c.ann)
    end

    # Ann writes in a row, and Bob saves the entry without it
    defp saved_without(c) do
      name_row(c.a, 1, "Carol by Ann")
      flush_all()
      remove_row(c.b, "table", 1)
      save(c.b)
      await(fn -> has_element?(c.a, "[data-testid=taken-out] button", "Have a look") end)
    end

    # Each page begins the next with all it knows of
    defp session_dies(c, views) do
      ref = EditSession.ref_for(c.article)
      old = EditSession.whereis(ref)
      Process.exit(old, :kill)
      await(fn -> EditSession.whereis(ref) not in [nil, old] end)
      for view <- views, do: settle(view)
    end

    for others <- [:alone, :with_a_colleague] do
      test "isn't offered again when the session dies after its author has discarded it (#{others})", c do
        saved_without(c)
        assert offered(c.a) =~ "Carol by Ann"
        c.a |> element("[data-testid=draft-panel] button[phx-click=draft_discard]") |> render_click()
        assert drafts(c.ann) == []
        if unquote(others) == :alone, do: kill_live(c.b)

        session_dies(c, if(unquote(others) == :alone, do: [c.a], else: [c.a, c.b]))
        assert drafts(c.ann) == []
        refute has_element?(c.a, "[data-testid=taken-out]")
      end
    end

    test "is on offer still when the session dies before its author has answered, and they have gone on", c do
      saved_without(c)
      name_row(c.a, 0, "Alice by Ann")
      flush_all()
      session_dies(c, [c.a, c.b])
      save(c.a)
      flush_all()
      ended(c, [c.a, c.b])
      a = open(c.conn, c.article)
      assert row_names(a) == ["Alice by Ann"]
      assert offered(a) =~ "Carol by Ann"
    end

    for what <- [:row, :block] do
      test "is offered in the form its author still has open, once what it was in is saved away (#{what})", c do
        name_row(c.a, 1, "Carol by Ann")
        flush_all()
        if unquote(what) == :row, do: remove_row(c.b, "table", 1), else: remove(c.b, "table")
        flush_all()
        settle(c.a)
        # A block is told of at once, and can be put back until it is saved away
        put_back = "[data-testid=taken-out] button[phx-click=put_back]"
        assert has_element?(c.a, put_back) == (unquote(what) == :block)
        assert has_element?(c.a, "[data-testid=taken-out]") == (unquote(what) == :block)

        save(c.b)
        await(fn -> has_element?(c.a, "[data-testid=taken-out] button", "Have a look") end)
        refute has_element?(c.a, put_back)

        told =
          if unquote(what) == :block,
            do: "The block you were writing in was deleted",
            else: "Somebody else took out what you were writing in"

        assert has_element?(c.a, "[data-testid=taken-out]", told)
        assert c.a |> element("[data-testid=draft-status]") |> render() =~ "No unsaved changes"
        assert offered(c.a) =~ "Carol by Ann"

        # Not while there is work in the same draft, and no more once she has put it away
        type(c.a, "one", "<p>One by Ann</p>")
        await(fn -> not has_element?(c.a, "[data-testid=taken-out], [data-testid=draft-panel]") end)
        save(c.a)
        await(fn -> has_element?(c.a, "[data-testid=taken-out]") end)
        c.a |> element("[data-testid=taken-out] button", "Discard") |> render_click()
        type(c.a, "one", "<p>One, on</p>")
        save(c.a)
        flush_all()
        settle(c.a)
        assert c.a |> element("[data-testid=draft-status]") |> render() =~ "No unsaved changes"
        refute has_element?(c.a, "[data-testid=taken-out]")
      end
    end

    # Ann has answered for the block as it was then
    test "is asked about in a block she discarded before, which is back", c do
      name_row(c.a, 1, "Carol by Ann")
      flush_all()
      remove(c.b, "table")
      await(fn -> has_element?(c.a, "[data-testid=taken-out]") end)
      c.a |> element("[data-testid=taken-out] button", "Discard") |> render_click()
      c.b |> with_target(cid_of(c.b, "#block-field-blocks")) |> render_hook("restore_block", %{})
      await(fn -> has_element?(c.a, "#entry_block_form-table") and length(row_names(c.a)) == 2 end)

      name_row(c.a, 1, "Carol again")
      flush_all()
      remove_row(c.b, "table", 1)
      save(c.b)
      await(fn -> has_element?(c.a, "[data-testid=taken-out] button", "Have a look") end)
      assert offered(c.a) =~ "Carol again"
    end

    test "isn't put back with a new row unasked", c do
      c.a |> element("#block-table [data-testid=add-table-row]") |> render_click()
      await(fn -> length(row_names(c.a)) == 3 end)
      name_row(c.a, 2, "Dave by Ann")
      name_row(c.a, 0, "Alice by Ann")
      describe(c.a, "table", "Described by Ann")
      page = settle(c.a)
      await(fn -> length(row_names(c.b)) == 3 end)
      remove_row(c.b, "table", 2)
      flush_all()
      ended(c, [c.a, c.b])

      a = open(c.conn, c.article)
      page_returns(a, page, "article_form")
      flush_all()
      settle(a)
      # The rest of what she had in the block is
      assert row_names(a) == ["Alice by Ann", "Carol"]
      assert description(a, "table") == "Described by Ann"
      # and is no more on offer: she goes on with it, and saves some
      name_row(a, 0, "Alicia by Ann")
      save(a)
      describe(a, "table", "Described again by Ann")
      refute (offer = offered(a)) =~ "Alice by Ann"
      assert offer =~ "Dave by Ann"
      a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      await(fn -> row_names(a) == ["Alicia by Ann", "Carol", "Dave by Ann"] end)
      assert description(a, "table") == "Described again by Ann"
      await(fn -> not has_element?(a, "[data-testid=taken-out], [data-testid=draft-panel]") end)
    end
  end

  describe "a page that comes back with a row it added to a table" do
    setup :people

    test "takes none of the others out when a colleague has added one since", c do
      c.a |> element("#block-table [data-testid=add-table-row]") |> render_click()
      await(fn -> length(row_names(c.a)) == 3 end)
      name_row(c.a, 2, "Dave by Ann")
      page = settle(c.a)
      flush_all()
      ended(c, [c.a, c.b])

      b = open(c.bob_conn, c.article)
      b |> element("#block-table [data-testid=add-table-row]") |> render_click()
      await(fn -> length(row_names(b)) == 3 end)
      name_row(b, 2, "Eve by Bob")
      save(b)

      a = open(c.conn, c.article)
      page_returns(a, page, "article_form")
      flush_all()
      settle(a)
      assert row_names(a) == ["Alice", "Carol", "Dave by Ann", "Eve by Bob"]
    end
  end

  test "a removed row and what a colleague moved out of it are each in their own draft", c do
    c = two_rows(c)
    drag(c.b, "x", {"left", 0}, {"right", 1})
    await(fn -> Enum.map(shown_row(c.a, "right"), &elem(&1, 0)) == ~w(z x) end)
    blocks(c.a, event: "delete_block", uid: "left")
    await(fn -> state(c.article).order == ~w(one two three right) end)

    in_update(c.a, &%{&1 | changes: Map.delete(&1.changes, :entry_blocks)})
    save(c.a, false)
    assert_redirect(c.a)

    assert %{"left" => %{"removed" => true}, "y" => %{"removed" => true}} = anns = stored_blocks(c.ann)
    assert map_size(anns) == 2
    assert %{"x" => %{"place" => %{"parent" => "right", "after" => ["z"]}}} = bobs = stored_blocks(c.bob)
    assert map_size(bobs) == 1
  end

  describe "a context that gives the entry back without its blocks" do
    setup c do
      giving_back(c.a, &Repo.get!(Article, &1.id))
      describe(c.a, "one", "Described by Ann")
      :ok
    end

    test "leaves nothing of a save that stored everything", c do
      type(c.b, "two", "<p>Two by Bob</p>")
      await(fn -> shown_text(c.a, "two") == "<p>Two by Bob</p>" end)
      save(c.a)
      assert [{"one", "Described by Ann", _}, {"two", _, "<p>Two by Bob</p>"}, _] = stored(c.article)
      assert state(c.article).authors == %{}
    end

    test "says nothing of a value a callback stores instead", c do
      after_save(c.a, fn _article, _user ->
        Block |> Repo.get_by!(uid: "one") |> Changeset.change(description: "Replaced") |> Repo.update!()
      end)

      save(c.a)
      assert unsaved(c.article, "one") == [c.ann.id]
      for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "Described by Ann" end)
    end
  end

  describe "is all stored, and leaves nothing pending," do
    test "a region given another name", c do
      region = Fixtures.ref("old", %{type: "blocks", data: %{module_set: "all"}})
      module = Fixtures.module!(c.user, "Aside", "{% ref refs.new %}", refs: [region])

      slot = %{
        "uid" => "slot",
        "type" => "slot",
        "slot_kind" => "region",
        "slot_name" => "old",
        "slot_module_set" => "all"
      }

      add_root!(c, %{"uid" => "aside", "type" => "module", "module_id" => module.id, "children" => [slot]})
      # the module's region has another name since
      Ref |> Repo.get_by!(module_id: module.id) |> Changeset.change(name: "new") |> Repo.update!()
      Brando.Cache.Query.evict_schema(Brando.Content.Module)

      reply_to = %Phoenix.LiveComponent.CID{cid: cid_of(c.a, "#entry_block_form-aside")}
      blocks(c.a, event: "remap_region", owner_uid: "aside", uid: "slot", name: "new", reply_to: reply_to)
      await(fn -> unsaved(c.article, "slot") == [c.ann.id] end)
      save(c.a)
      assert Repo.get_by!(Block, uid: "slot").slot_name == "new"
      assert state(c.article).authors == %{}
      assert drafts(c.ann) == []
    end

    # The module's refs in a list of their own order, which is not the stored one
    @tag :shared
    test "refs reset, or fetched, from the module", c do
      ref = &Fixtures.ref(&1, %{type: "text", data: %{text: &1}})
      module = Fixtures.module!(c.user, "Two", "{% ref refs.a %}{% ref refs.b %}", refs: [ref.("a"), ref.("b")])
      add_root!(c, %{"uid" => "both", "type" => "module", "module_id" => module.id, "refs" => []})
      config = &(c.a |> with_target(cid_of(c.a, "#entry_block_form-both")) |> render_hook(&1, %{}))

      refs = fn ->
        Repo.get_by!(Block, uid: "both") |> Repo.preload(:refs) |> Map.get(:refs) |> Enum.map(& &1.name) |> Enum.sort()
      end

      for event <- ~w(fetch_missing_refs reset_refs) do
        config.(event)
        await(fn -> unsaved(c.article, "both") == [c.ann.id] end)
        save(c.a)
        assert refs.() == ~w(a b)
        assert state(c.article).authors == %{}
      end
    end
  end
end

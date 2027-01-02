defmodule BrandoAdmin.BlockGalleryEditorsTest do
  # A gallery in a block, with two editors in it at once and with replies that
  # come late: an upload, a click in a picker, a copy from the image editor. An
  # image is named by a letter; `aa` has one image twice.
  #
  # Grouped, one at a time: applying a proposal takes the lock of the page tree.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.Combinations

  alias Brando.BlockMedia
  alias Brando.Content.Block
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.DeleteBlock
  alias Brando.Content.Proposals.SetBlockMedia
  alias Brando.EditSession
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form

  @gallery ~w(entry_block block refs 0 gallery)

  setup c do
    uri = "gallery-#{System.unique_integer([:positive])}"
    page = Factory.insert(:page, creator: c.current_user, title: "Gallery", uri: uri)
    images = for _ <- 1..4, do: Factory.insert(:image, creator_id: c.current_user.id, status: :processed)
    c = Map.merge(c, %{page: page, uid: uid(), images: images})
    insert_block!(c, if(c[:picture], do: picture(c), else: block(c[:album], c)))
    colleague = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {:ok, Map.put(c, :other_conn, log_in_user(Phoenix.ConnTest.build_conn(), colleague))}
  end

  describe "two editors at once" do
    steps = [
      {"", {:add, :c}, {:add, :d}, [c: "", d: ""]},
      {"", {:pick, :c}, {:pick, :d}, [c: "", d: ""]},
      {"ab", {:add, :c}, {:add, :d}, [a: "0", b: "1", c: "", d: ""]},
      {"ab", {:pick, :c}, {:pick, :c}, [a: "0", b: "1", c: "", c: ""]},
      {"ab", {:add, :c}, {:drop, 0}, [b: "1", c: ""]},
      {"ab", {:title, 0, "Mine"}, {:title, 1, "Theirs"}, [a: "Mine", b: "Theirs"]},
      {"aba", {:drop, 2}, {:title, 0, "Theirs"}, [a: "Theirs", b: "1"]},
      {"aba", {:drop, 0}, {:title, 2, "Theirs"}, [b: "1", a: "Theirs"]},
      {"aba", {:drag, 2, 0}, {:title, 0, "Theirs"}, [a: "2", a: "Theirs", b: "1"]},
      {"aba", {:drag, 2, 0}, {:add, :c}, [a: "2", a: "0", b: "1", c: ""]}
    ]

    for {[{album, mine, theirs, shown}, first], more?} <- combinations([steps, [:mine, :theirs]]) do
      @tag album: album, mine: mine, theirs: theirs, shown: shown, first: first, every_combination: more?
      test "#{inspect(album)}: #{inspect(mine)} and #{inspect(theirs)} are both kept (first: #{first})", c do
        {a, b} = editors(c)
        changes = [fn -> change(a, c, c.mine) end, fn -> change(b, c, c.theirs) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> Enum.sort(shown(view, c)) == Enum.sort(c.shown) end)
        assert shown(a, c) == shown(b, c)
        # A new one follows the picture it was put after, wherever that is by then
        assert Enum.reject(shown(a, c), &(elem(&1, 0) in [:c, :d])) == Enum.reject(c.shown, &(elem(&1, 0) in [:c, :d]))
        ends_with(c, a, shown(a, c))
      end
    end

    for first <- [:mine, :theirs] do
      @tag album: "a", first: first
      test "an image that both pick is there twice, each with its text (first: #{first})", c do
        {a, b} = editors(c)
        pick = fn view, text -> fn -> for change <- [{:pick, :c}, {:title, 1, text}], do: change(view, c, change) end end
        changes = [pick.(a, "Mine"), pick.(b, "Theirs")]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> Enum.sort(shown(view, c)) == [a: "0", c: "Mine", c: "Theirs"] end)
        assert shown(a, c) == shown(b, c)
        change(b, c, {:title, 2, "Again"})
        [_one, {:c, first}, _two] = shown(b, c)
        for view <- [a, b], do: await(fn -> shown(view, c) == [a: "0", c: first, c: "Again"] end)
        ends_with(c, a, a: "0", c: first, c: "Again")
      end
    end

    # As before 0.55, when a text had no name of its own
    for first <- [:mine, :theirs] do
      @tag album: "ab", first: first, named: false, every_combination: first == :theirs
      test "texts stored without names are both kept (first: #{first})", c do
        {a, b} = editors(c)
        changes = [fn -> change(a, c, {:title, 0, "Mine"}) end, fn -> change(b, c, {:title, 1, "Theirs"}) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> shown(view, c) == [a: "Mine", b: "Theirs"] end)
        ends_with(c, a, a: "Mine", b: "Theirs")
      end
    end

    # Nothing in the copy has the names the form gives them
    @tag album: "ab", named: false
    test "texts of a copy of a block stored without names are both kept", c do
      {a, b} = editors(c)
      hook_block(a, c, "duplicate_block", %{})
      copy = %{c | uid: hd(blocks(a) -- [c.uid])}
      await_selector(b, "#block-#{copy.uid} .gallery-object")
      at_once(copy, [fn -> change(a, copy, {:title, 0, "Mine"}) end, fn -> change(b, copy, {:title, 1, "Theirs"}) end])
      for view <- [a, b], do: await(fn -> shown(view, copy) == [a: "Mine", b: "Theirs"] end)
      ends_with(copy, a, a: "Mine", b: "Theirs")
    end
  end

  # What a page posts was drawn before it heard of the colleague's change
  describe "a page that is behind" do
    @tag album: "aba"
    test "takes out the use of an image it showed, and no other picture", c do
      {a, b} = editors(c)
      drawn = params(b, c)
      change(a, c, {:drag, 2, 0})
      change(a, c, {:add, :c})
      await(fn -> length(shown(b, c)) == 4 end)
      post(b, c, put_in(drawn, @gallery ++ ["drop_gallery_object_ids"], ["", "2"]), ["drop_gallery_object_ids"])
      for view <- [a, b], do: await(fn -> Enum.sort(shown(view, c)) == [a: "0", b: "1", c: ""] end)
    end

    @tag album: "ab"
    test "brings nothing back into a gallery that is empty by now", c do
      {a, b} = editors(c)
      drawn = params(b, c)
      for letter <- [:a, :b], do: change(a, c, {:pick, letter})
      await(fn -> shown(b, c) == [] end)
      post(b, c, put_in(drawn, @gallery ++ ["drop_gallery_object_ids"], ["", "1"]), ["drop_gallery_object_ids"])
      for view <- [a, b], do: assert(shown(view, c) == [])
      ends_with(c, b, [])
    end
  end

  @tag album: "ab"
  test "a gallery that is emptied stays so when something else in its block is changed", c do
    {a, b} = editors(c)
    for letter <- [:a, :b], do: change(a, c, {:pick, letter})
    await(fn -> shown(b, c) == [] end)

    for view <- [a, b] do
      path = ~w(entry_block block description)
      view |> element(form(c)) |> render_change(view |> params(c) |> put_in(path, "Again") |> Map.put("_target", path))
      settle(view)
      assert shown(view, c) == []
    end

    ends_with(c, a, [])
  end

  # The texts of two uses of one image say which one each is of
  @tag album: "aba"
  test "a use of an image that is dragged back after a colleague moved it has its own text", c do
    {a, b} = editors(c)

    for {view, change, shown} <- [
          {b, {:drag, 2, 0}, [a: "2", a: "0", b: "1"]},
          {a, {:drag, 0, 2}, [a: "0", b: "1", a: "2"]}
        ] do
      change(view, c, change)
      for view <- [a, b], do: await(fn -> shown(view, c) == shown end)
    end

    ends_with(c, a, a: "0", b: "1", a: "2")
  end

  # A new block's pictures have no ids until it is saved, so only their texts
  # tell the two uses of the image apart
  describe "in a new block with an image twice," do
    @describetag album: "aba"

    setup c do
      {a, b} = editors(c)
      hook_block(a, c, "duplicate_block", %{})
      copy = %{c | uid: hd(blocks(a) -- [c.uid])}
      await_selector(b, "#block-#{copy.uid} .gallery-object")
      assert shown(a, copy) == [a: "0", b: "1", a: "2"]
      %{a: a, b: b, copy: copy}
    end

    for {theirs, shown} <- [
          {{:drag, 2, 0}, [d: "2", a: "0", b: "1"]},
          {{:drop, 0}, [b: "1", d: "2"]},
          {{:drop, 2}, [a: "0", b: "1"]}
        ] do
      @tag theirs: theirs, shown: shown
      test "a copy from the image editor goes to the use it was made from (#{inspect(theirs)} since)",
           %{copy: copy} = c do
        hook(c.a, copy, "open_image_editor", %{"image_id" => to_string(image(c, "a").id), "index" => 2})

        reply = copy_reply(c.a, image(c, "d"))
        change(c.b, copy, c.theirs)
        await(fn -> shown(c.a, copy) == shown(c.b, copy) end)
        reply.()
        for view <- [c.a, c.b], do: await(fn -> shown(view, copy) == c.shown end)
        ends_with(copy, c.a, c.shown)
      end
    end

    for first <- [:mine, :theirs] do
      @tag first: first
      test "one use is taken out while a colleague adds a picture (first: #{first})", %{copy: copy} = c do
        changes = [fn -> change(c.a, copy, {:drop, 0}) end, fn -> change(c.b, copy, {:add, :c}) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [c.a, c.b], do: await(fn -> Enum.sort(shown(view, copy)) == [a: "2", b: "1", c: ""] end)
        assert shown(c.a, copy) == shown(c.b, copy)
        ends_with(copy, c.a, shown(c.a, copy))
      end
    end

    test "an open popover stays with its use of the image", %{copy: copy} = c do
      # Sent before the browser drew the change
      save = popover(c.a, copy, 2)
      change(c.b, copy, {:drag, 2, 0})
      await(fn -> shown(c.a, copy) == [a: "2", a: "0", b: "1"] end)
      save.("<p>Typed</p>")
      for view <- [c.a, c.b], do: await(fn -> shown(view, copy) == [a: "<p>Typed</p>", a: "0", b: "1"] end)
    end
  end

  # A picture has the name in a copy that it has in the original. A name says which
  # picture it is in its own gallery, and nowhere else.
  for named <- [true, false] do
    @tag album: "aba", named: named
    test "what is done with a picture of a block is not done with that of its copy (texts with names: #{named})", c do
      {a, b} = editors(c)
      hook_block(a, c, "duplicate_block", %{})
      copy = %{c | uid: hd(blocks(a) -- [c.uid])}
      await_selector(b, "#block-#{copy.uid} .gallery-object")

      # In the settings, in the popover, from the image editor and in the form
      both = fn change ->
        for {view, block} <- [{a, c}, {b, copy}], do: change.(view, block, if(block == c, do: "Own", else: "Copy"))
      end

      both.(fn view, block, text -> change(view, block, {:title, 0, text}) end)
      both.(fn view, block, text -> popover(view, block, 1).("<p>#{text}</p>") end)
      hook(b, copy, "open_image_editor", %{"image_id" => to_string(image(c, "a").id), "index" => 2})
      copy_reply(b, image(c, "d")).()
      change(a, c, {:drag, 2, 0})

      own = [a: "2", a: "Own", b: "<p>Own</p>"]
      copied = [a: "Copy", b: "<p>Copy</p>", d: "2"]
      for view <- [a, b], do: await(fn -> {shown(view, c), shown(view, copy)} == {own, copied} end)

      submit(a)
      assert_redirect(a)
      view = open(c.conn, c)
      assert {shown(view, c), shown(view, copy)} == {own, copied}
    end
  end

  # The revision has the pictures as they were stored before they had names
  describe "an older revision opened as a working copy" do
    for {change, shown} <- [
          {{:drop, 1}, [a: "0", c: "2"]},
          {{:drag, 2, 0}, [c: "2", a: "0", b: "1"]},
          {{:title, 1, "Mine"}, [a: "0", b: "Mine", c: "2"]},
          {{:edit, 1, :d}, [a: "0", d: "1", c: "2"]},
          {{:add, :d}, [a: "0", b: "1", c: "2", d: ""]}
        ],
        named <- [true, false] do
      @tag album: "abc", change: change, shown: shown, named: named
      test "is saved with #{inspect(change)} (texts with names: #{named})", c do
        entry = Page |> Repo.get!(c.page.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
        {:ok, %{revision: number}} = Brando.Revisions.create_revision(entry, c.current_user, false)

        # Another picture, and another text, since
        [%{gallery_id: gallery_id}] = Repo.all(GalleryObject) |> Enum.uniq_by(& &1.gallery_id)
        Repo.insert!(%GalleryObject{gallery_id: gallery_id, image_id: image(c, "d").id, sequence: 3})
        Repo.query!(~s|UPDATE content_refs SET data = replace(data::text, '"title": "2"', '"title": "Since"')::jsonb|)

        a = open(c.conn, c)
        assert shown(a, c) == [a: "0", b: "1", c: "Since", d: ""]
        a = open_revision(a, number)
        await(fn -> shown(a, c) == [a: "0", b: "1", c: "2"] end)

        change(a, c, c.change)
        assert shown(a, c) == c.shown
        ends_with(c, a, c.shown)
        assert length(Repo.all(GalleryObject)) == length(c.shown)
      end
    end
  end

  # It comes back with the pictures of the rows that are gone
  for named <- [true, false] do
    @tag album: "ab", named: named
    test "a block that is put back after it was removed takes what two editors do at once (names: #{named})", c do
      {a, b} = editors(c)
      change(a, c, {:title, 0, "Mine"})
      await(fn -> shown(b, c) == [a: "Mine", b: "1"] end)
      propose(c, %DeleteBlock{target: {Page, c.page.id}, block_uid: c.uid})
      button = "[data-testid=taken-out] button[phx-click=put_back]"
      await(fn -> has_element?(a, button) end)
      a |> element(button) |> render_click()
      [_, uid] = Regex.run(~r/id="entry_block_form-([^"]+)"/, render(a))
      back = %{c | uid: uid}
      for view <- [a, b], do: await(fn -> shown(view, back) == [a: "Mine", b: "1"] end)

      at_once(back, [fn -> change(a, back, {:add, :c}) end, fn -> change(b, back, {:add, :d}) end])
      for view <- [a, b], do: await(fn -> Enum.sort(shown(view, back)) == [a: "Mine", b: "1", c: "", d: ""] end)
      change(b, back, {:title, 1, "Theirs"})
      change(b, back, {:drop, 0})
      for view <- [a, b], do: await(fn -> Enum.sort(shown(view, back)) == [b: "Theirs", c: "", d: ""] end)
      assert shown(a, back) == shown(b, back)
      ends_with(back, a, shown(a, back))
    end
  end

  # The proposal writes every picture as a new row. Of an image that is there twice, the
  # first is the first.
  for named <- [true, false] do
    @tag album: "aba", named: named
    test "an unsaved text stays with its use of an image when a proposal changes the gallery (names: #{named})", c do
      {a, b} = editors(c)
      change(a, c, {:title, 2, "Mine"})
      await(fn -> shown(b, c) == [a: "0", b: "1", a: "Mine"] end)

      pictures = for letter <- ~w(c a a), do: {:image, image(c, letter).id}
      propose(c, %SetBlockMedia{target: {Page, c.page.id}, block_uid: c.uid, ref: :it, asset: {:gallery, pictures}})

      for view <- [a, b], do: await(fn -> shown(view, c) == [c: "", a: "0", a: "Mine"] end)
      ends_with(c, a, c: "", a: "0", a: "Mine")
    end
  end

  # The proposal writes the pictures as new rows while the image editor is open
  for {pictures, shown, told?} <- [
        {~w(c a b), [c: "", d: "0", b: "1"], false},
        {~w(b c), [b: "1", c: ""], true}
      ] do
    @tag album: "ab", pictures: pictures, shown: shown, told?: told?
    test "a copy from the image editor finds its picture after a proposal, #{pictures}", c do
      {a, b} = editors(c)
      hook(a, c, "open_image_editor", %{"image_id" => to_string(image(c, "a").id), "index" => 0})
      reply = copy_reply(a, image(c, "d"))
      pictures = for letter <- c.pictures, do: {:image, image(c, letter).id}
      propose(c, %SetBlockMedia{target: {Page, c.page.id}, block_uid: c.uid, ref: :it, asset: {:gallery, pictures}})
      await(fn -> length(shown(a, c)) == length(pictures) and Enum.any?(shown(a, c), &(elem(&1, 0) == :c)) end)
      reply.()
      for view <- [a, b], do: await(fn -> shown(view, c) == c.shown end)
      if c.told?, do: assert_push_event(a, "b:toast", %{message: "The copy is in the library." <> _})
      ends_with(c, a, c.shown)
    end
  end

  # As in a gallery that an import or a proposal made: the page has inputs for it anyway
  for stored <- [[], [0]] do
    @tag album: "aba", stored: stored
    test "a caption is kept for a picture that has none stored (stored: #{inspect(stored)})", c do
      {a, b} = editors(c)
      change(a, c, {:title, 2, "In the dialog"})
      popover(a, c, 1).("<p>In the popover</p>")
      expected = [a: if(c.stored == [], do: "", else: "0"), b: "<p>In the popover</p>", a: "In the dialog"]
      for view <- [a, b], do: await(fn -> shown(view, c) == expected end)
      # And so as it is dragged, by whoever has it in their page
      change(b, c, {:drag, 2, 0})
      for view <- [a, b], do: await(fn -> shown(view, c) == Enum.slide(expected, 2, 0) end)
      for view <- [a, b], do: refute(has_element?(view, "[data-testid=draft-notice]"))
      ends_with(c, a, Enum.slide(expected, 2, 0))
    end
  end

  # The page has an input for each, and posts them all
  describe "captions that aren't stored" do
    @describetag album: "ab", stored: []

    test "are not by anything else that is done in the block", c do
      {a, b} = editors(c)
      describe(a, c, "Typed")
      for view <- [a, b], do: await(fn -> description(view, c) == "Typed" end)
      # As the other page tells when it is drawn there (`Brando.PublishInput`)
      describe(b, c, "Typed", Map.put(params(b, c), "_publish_input", "nobody"))
      change(a, c, {:add, :c})
      await(fn -> length(shown(b, c)) == 3 end)
      change(a, c, {:drag, 1, 0})
      change(a, c, {:title, 0, ""})
      submit(a)
      assert stored_captions(c) == []
    end

    for first <- [:mine, :theirs] do
      @tag first: first
      test "leave a colleague's first one alone when something else is typed at once (first: #{first})", c do
        {a, b} = editors(c)
        changes = [fn -> describe(a, c, "Typed") end, fn -> popover(b, c, 0).("<p>Theirs</p>") end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))

        for view <- [a, b],
            do: await(fn -> {description(view, c), shown(view, c)} == {"Typed", [a: "<p>Theirs</p>", b: ""]} end)

        ends_with(c, a, a: "<p>Theirs</p>", b: "")
      end

      @tag first: first
      test "are both there when two are the first at once (first: #{first})", c do
        {a, b} = editors(c)
        changes = [fn -> change(a, c, {:title, 0, "Mine"}) end, fn -> change(b, c, {:title, 1, "Theirs"}) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> shown(view, c) == [a: "Mine", b: "Theirs"] end)
        # And in two inputs for one picture
        changes = [fn -> change(a, c, {:alt, 0, "Mine too"}) end, fn -> change(b, c, {:title, 0, "Theirs too"}) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> shown(view, c) == [a: "Theirs too", b: "Theirs"] end)
        submit(a)
        assert [%{title: "Theirs too", alt: "Mine too"}, %{title: "Theirs"}] = stored_captions(c)
      end

      @tag first: first
      test "are one when two are the first for one picture at once (first: #{first})", c do
        {a, b} = editors(c)
        changes = [fn -> change(a, c, {:alt, 0, "Mine"}) end, fn -> change(b, c, {:title, 0, "Theirs"}) end]
        at_once(c, if(c.first == :mine, do: changes, else: Enum.reverse(changes)))
        for view <- [a, b], do: await(fn -> shown(view, c) == [a: "Theirs", b: ""] end)
        submit(b)
        assert [%{title: "Theirs", alt: "Mine"}] = stored_captions(c)
      end
    end

    test "stay a colleague's when a page that still has the empty input is typed in", c do
      {a, b} = editors(c)
      drawn = params(a, c)
      popover(b, c, 0).("<p>Theirs</p>")
      await(fn -> shown(a, c) == [a: "<p>Theirs</p>", b: ""] end)
      describe(a, c, "Typed", drawn)

      for view <- [a, b],
          do: await(fn -> {description(view, c), shown(view, c)} == {"Typed", [a: "<p>Theirs</p>", b: ""]} end)

      ends_with(c, a, a: "<p>Theirs</p>", b: "")
    end
  end

  # Sent before the browser drew the change
  @tag album: "abaa"
  test "a caption whose picture a colleague took out is refused, says so, and is its author's to copy", c do
    {a, b} = editors(c)
    save = popover(a, c, 0)
    change(b, c, {:drop, 0})
    for view <- [a, b], do: await(fn -> shown(view, c) == [b: "1", a: "2", a: "3"] end)
    save.("<p>Typed</p>")
    assert_push_event(a, "b:toast", %{message: "The text was not saved." <> _})
    for view <- [a, b], do: assert(shown(view, c) == [b: "1", a: "2", a: "3"])
    a |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    assert a |> element("[data-testid=draft-panel]") |> render() =~ "Typed"
    refute has_element?(b, "[data-testid=draft-notice]")
  end

  # Its first save gives a new picture an id
  for saver <- [:mine, :theirs] do
    @tag album: "aba", saver: saver
    test "an open caption stays with a new picture through its first save (#{saver})", c do
      {a, b} = editors(c)
      change(a, c, {:add, :c})
      await(fn -> length(shown(b, c)) == 4 end)
      popover(a, c, 3)
      saver = if c.saver == :mine, do: a, else: b
      saver |> with_target(cid_of(saver, "#page_form-el")) |> render_hook("save_redirect_target", %{})
      submit(saver)
      new = "#block-#{c.uid} .gallery-object:nth-child(4)"
      await(fn -> has_element?(a, ~s(#{new} input[name$="[gallery_objects][3][id]"][value])) end)

      assert [params] = attributes(a, "#{new} .gallery-text-editor", "data-params")
      hook(a, c, "save_object_text", params |> Jason.decode!() |> Map.put("value", "<p>Typed</p>"))
      expected = [a: "0", b: "1", a: "2", c: "<p>Typed</p>"]
      for view <- [a, b], do: await(fn -> shown(view, c) == expected end)
      ends_with(c, b, expected)
    end
  end

  # The page says what it showed at the click (`b:media-picker:click`)
  @tag album: "aba"
  test "a click in the picker changes nothing when a colleague has made the same choice since", c do
    {a, b} = editors(c)

    click = fn view, letter, pick ->
      hook(view, c, "select_image", %{"id" => to_string(image(c, letter).id), "pick" => pick})
    end

    click.(b, "c", "true")
    await(fn -> length(shown(a, c)) == 4 end)
    click.(a, "c", "true")
    assert shown(a, c) == [a: "0", b: "1", a: "2", c: ""]
    click.(b, "a", "false")
    await(fn -> length(shown(a, c)) == 2 end)
    click.(a, "a", "false")
    for view <- [a, b], do: await(fn -> shown(view, c) == [b: "1", c: ""] end)
  end

  # As in an entry's gallery (`BrandoAdmin.GalleryPlacementsTest`)
  @tag album: "ab"
  test "who put a picture in is not the browser's to say", c do
    {a, _b} = editors(c)
    other = Factory.insert(:random_user)
    path = ~w(gallery_objects 0 creator_id)
    post(a, c, put_in(params(a, c), @gallery ++ path, to_string(other.id)), path)
    submit(a)
    assert_redirect(a)
    [%{block: %{refs: [%{gallery: %{gallery_objects: objects}}]}}] = EditSession.saved_rows(Page, c.page.id).blocks
    assert Enum.map(objects, & &1.creator_id) == [c.current_user.id, c.current_user.id]
  end

  # A name is what a site's own code says, and two that are stored can have the same one
  for stored <- [[], [0, 1, 2, 3]] do
    @tag album: "abcd", stored: stored
    test "pictures whose names are alike, or are no IDs, are shown and have their texts (stored: #{inspect(stored)})",
         c do
      [%{block: %{refs: [%{gallery: %{gallery_objects: objects}}]}}] = saved(c)

      for {object, uid} <- Enum.zip(objects, ["same", "same", "hero.jpg", "a/b [c]"]),
          do: Repo.update!(Ecto.Changeset.change(object, uid: uid))

      {a, b} = editors(c)

      ids =
        a
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#block-#{c.uid} .gallery-object, #block-#{c.uid} .gallery-object [id]")
        |> LazyHTML.attribute("id")

      assert ids != [] and ids == Enum.uniq(ids)
      assert Enum.reject(ids, &(&1 =~ ~r/^[\w-]+$/)) == []
      for index <- 0..3, do: change(a, c, {:title, index, "Title #{index}"})
      expected = [a: "Title 0", b: "Title 1", c: "Title 2", d: "Title 3"]
      for view <- [a, b], do: await(fn -> shown(view, c) == expected end)
      ends_with(c, a, expected)
    end
  end

  # Whoever has the page open and does nothing
  @tag album: "ab"
  test "a saved picture is the same one once its image or its video is processed", c do
    [%{block: %{refs: [%{gallery: %{id: gallery, gallery_objects: [first, _]}}]}}] = saved(c)
    uploader = Factory.insert(:random_user)
    image = c |> image("a") |> Ecto.Changeset.change(status: :unprocessed) |> Repo.update!()
    first |> Ecto.Changeset.change(config: %{"wide" => true}, creator_id: uploader.id) |> Repo.update!()
    meta = %{"mux" => %{"playback_id" => "clip"}}
    video = Factory.insert(:video, creator_id: uploader.id, type: :mux, meta: meta, status: :processing)
    object = %Brando.Galleries.GalleryObject{gallery_id: gallery, video_id: video.id, sequence: 2, config: %{"x" => 1}}
    Repo.insert!(%{object | creator_id: uploader.id})
    pictures = fn -> for %{block: %{refs: [ref]}} <- saved(c), do: Enum.map(ref.gallery.gallery_objects, &as_saved/1) end
    before = pictures.()

    view = open(c.conn, c)
    processed(image, video)
    for src <- ~w(raw.jpg mux.com/clip), do: await(fn -> shows?(view, c, src) end)
    settle(view)
    assert Brando.Test.EditSessionFlushes.stored_edits(c.current_user) == %{}
    {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(EditSession.ref_for(c.page)), :blocks)
    assert state.diffs == %{}

    change(view, c, {:title, 1, "Mine"})
    submit(view)
    assert_redirect(view)
    assert pictures.() == before
  end

  defp as_saved(object), do: Map.take(object, [:id, :image_id, :video_id, :sequence, :config, :creator_id])
  defp saved(c), do: EditSession.saved_rows(Page, c.page.id).blocks
  defp shows?(view, c, src), do: has_element?(view, ~s(#block-#{c.uid} .gallery-object img[src*="#{src}"]))

  defp processed(image, video) do
    sizes = Map.new(~w(small thumb xlarge), &{&1, "images/#{&1}/raw.jpg"})
    image = image |> Ecto.Changeset.change(status: :processed, sizes: sizes) |> Repo.update!()
    video = video |> Ecto.Changeset.change(status: :ready) |> Repo.update!()
    Brando.Assets.ProcessingStatus.broadcast(:image, image, :done)
    Brando.Assets.ProcessingStatus.broadcast(:video, video, :done)
  end

  @tag album: "ab"
  test "an image or a video that is processed late shows in a colleague's gallery too, and nobody has edited it", c do
    image = Factory.insert(:image, creator_id: c.current_user.id, status: :unprocessed)
    meta = %{"mux" => %{"playback_id" => "clip"}}
    video = Factory.insert(:video, creator_id: c.current_user.id, type: :mux, meta: meta, status: :processing)
    {a, b} = editors(c)
    for asset <- [image, video], do: BlockMedia.deliver(a, c.uid, "block_ref_gallery", asset)
    await(fn -> b |> render() |> LazyHTML.from_document() |> LazyHTML.query(".gallery-object") |> Enum.count() == 4 end)
    for src <- ~w(raw.jpg mux.com/clip), do: refute(shows?(b, c, src))
    held = fn -> {:ok, %{state: _}} = EditSession.fetch(EditSession.whereis(EditSession.ref_for(c.page)), :blocks) end
    before = held.()

    processed(image, video)
    for view <- [a, b], src <- ~w(raw.jpg mux.com/clip), do: await(fn -> shows?(view, c, src) end)
    assert held.() == before
  end

  # The image of a picture block goes by the same rule
  for {theirs, stays} <- [{:none, false}, {:other, true}] do
    @tag picture: true, theirs: theirs, stays: stays
    test "a copy from the image editor leaves a picture chosen since alone (#{theirs})", c do
      {a, b} = editors(c)
      picture = fn view -> view |> params(c) |> get_in(~w(entry_block block refs 0 image_id)) end
      hook(a, c, "open_image_editor", %{})
      reply = copy_reply(a, image(c, "d"))
      if c.theirs == :other, do: BlockMedia.deliver(b, c.uid, "block_ref_picture", image(c, "b"))
      await(fn -> picture.(a) == picture.(b) end)
      reply.()
      expected = to_string(image(c, if(c.stays, do: "b", else: "d")).id)
      for view <- [a, b], do: await(fn -> picture.(view) == expected end)
    end
  end

  # Opens the caption of the picture at `index`. Returns what saves a text in it.
  defp popover(view, c, index) do
    tile = "#block-#{c.uid} .gallery-object:nth-child(#{index + 1})"
    view |> element("#{tile} button[aria-label=Caption]") |> render_click()
    settle(view)
    [params] = attributes(view, ".gallery-text-editor", "data-params")
    fn text -> hook(view, c, "save_object_text", params |> Jason.decode!() |> Map.put("value", text)) end
  end

  # The form hands the copy back where the editor was opened (`Form.image_editor_copy_created/2`)
  defp copy_reply(view, copy) do
    %{edit_image: %{block_target: {module, id}} = edit} = component(view, Form)
    reply = [id: id, event: "image_editor_new_copy", new_image: copy]
    reply = reply ++ Map.to_list(Map.take(edit, [:old_image_id, :gallery_object]))

    fn ->
      Phoenix.LiveView.send_update(view.pid, module, reply)
      settle(view)
    end
  end

  ## The block

  defp picture(c) do
    module =
      Fixtures.module!(c.current_user, "Picture", "{% ref refs.it %}",
        refs: [Fixtures.ref("it", %{type: "picture", data: %{}})]
      )

    data = %{"type" => "picture", "data" => %{}}
    ref = %{"uid" => uid(), "name" => "it", "data" => data, "image_id" => image(c, "a").id}
    %{"module_id" => module.id, "refs" => [ref]}
  end

  defp block(album, c) do
    objects = for {letter, n} <- album |> String.graphemes() |> Enum.with_index(), do: {image(c, letter), n}

    texts =
      for {image, n} <- objects, n in (c[:stored] || 0..9) do
        placement = Enum.count(objects, fn {other, at} -> other.id == image.id and at < n end)
        text = %{"title" => to_string(n), "use_default_title" => false, "placement" => placement}
        text = if c[:named] == false, do: text, else: Map.put(text, "uid", "text-#{n}")
        Map.merge(text, %{"object_id" => to_string(image.id), "object_type" => "image"})
      end

    gallery = %{
      "config_target" => "default",
      "gallery_objects" => for({image, n} <- objects, do: %{"image_id" => image.id, "sequence" => n})
    }

    data = %{"type" => "gallery", "data" => %{"gallery_object_overrides" => texts}}
    ref = %{"uid" => uid(), "name" => "it", "data" => data}
    refs = [Fixtures.ref("it", %{type: "gallery", data: %{}})]
    module = Fixtures.module!(c.current_user, "Gallery", "{% ref refs.it %}", refs: refs)
    %{"module_id" => module.id, "refs" => [if(objects == [], do: ref, else: Map.put(ref, "gallery", gallery))]}
  end

  defp insert_block!(c, params) do
    row = %{"uid" => c.uid, "type" => "module", "creator_id" => c.current_user.id, "source" => to_string(Page.Blocks)}
    changeset = Block.recursive_block_changeset(%Block{}, Map.merge(row, params), c.current_user)
    Repo.insert!(%Page.Blocks{entry_id: c.page.id, block_id: Repo.insert!(changeset).id, sequence: 0})
  end

  defp uid, do: Brando.Utils.generate_uid()

  defp letters(c), do: Enum.zip(~w(a b c d)a, c.images)
  defp image(c, letter), do: Keyword.fetch!(letters(c), :"#{letter}")

  ## The browser

  defp editors(c), do: {open(c.conn, c), open(c.other_conn, c)}

  defp open(conn, c) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "#block-#{c.uid} [data-kind^=block_ref]")
    view
  end

  # The images and the texts they have here, as the page shows them
  defp shown(view, c) do
    names = Map.new(letters(c), fn {letter, image} -> {to_string(image.id), letter} end)

    for picture <- view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{c.uid} .gallery-object") do
      [id, title] =
        for name <- ~w(image_id title),
            do: picture |> Floki.attribute(~s(input[name$="[#{name}]"]), "value") |> List.first()

      {names[id], title || ""}
    end
  end

  defp attributes(view, selector, name),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(selector, name)

  defp params(view, c), do: view |> render() |> form_params(form(c))
  defp form(c), do: "#entry_block_form-#{c.uid}"

  defp post(view, c, params, path) do
    view |> element(form(c)) |> render_change(Map.put(params, "_target", @gallery ++ path))
    settle(view)
  end

  defp hook(view, c, event, params) do
    [id] =
      view |> render() |> Floki.parse_document!() |> Floki.attribute("#block-#{c.uid} [data-kind^=block_ref]", "id")

    view |> with_target(cid_of(view, "##{id}")) |> render_click(event, params)
    settle(view)
  end

  defp hook_block(view, c, event, params) do
    view |> with_target(cid_of(view, form(c))) |> render_click(event, params)
    settle(view)
  end

  defp blocks(view) do
    for id <- view |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^=entry_block_form-]", "id"),
        do: String.replace_prefix(id, "entry_block_form-", "")
  end

  defp component(view, module) do
    {components, _, _} = :sys.get_state(view.pid).components
    Enum.find_value(components, fn {_cid, {held, _, assigns, _, _}} -> held == module && assigns end)
  end

  # An upload, which a gallery takes a moment after it comes
  defp change(view, c, {:add, letter}) do
    pictures = length(shown(view, c))
    BlockMedia.deliver(view, c.uid, "block_ref_gallery", image(c, letter))
    await(fn -> length(shown(view, c)) == pictures + 1 end)
  end

  # In the picker
  defp change(view, c, {:pick, letter}), do: hook(view, c, "select_image", %{"id" => to_string(image(c, letter).id)})

  defp change(view, c, {:drop, index}) do
    path = ["drop_gallery_object_ids"]
    post(view, c, put_in(params(view, c), @gallery ++ path, ["", to_string(index)]), path)
  end

  defp change(view, c, {:drag, from, to}) do
    path = ["sort_gallery_object_ids"]
    params = params(view, c)
    {index, rest} = params |> get_in(@gallery ++ path) |> List.pop_at(from)
    post(view, c, put_in(params, @gallery ++ path, List.insert_at(rest, to, index)), path)
  end

  # A copy from the image editor
  defp change(view, c, {:edit, index, letter}) do
    [id] = shown(view, c) |> Enum.slice(index, 1) |> Enum.map(fn {shown, _text} -> to_string(image(c, shown).id) end)
    hook(view, c, "open_image_editor", %{"image_id" => id, "index" => index})
    copy_reply(view, image(c, letter)).()
  end

  defp change(view, c, {field, index, title}) when field in [:title, :alt] do
    picture =
      view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{c.uid} .gallery-object") |> Enum.at(index)

    [name] = Floki.attribute(picture, ~s(input[name$="[#{field}]"]), "name")
    path = name |> String.replace("]", "") |> String.split("[")
    view |> element(form(c)) |> render_change(view |> params(c) |> put_in(path, title) |> Map.put("_target", path))
    settle(view)
  end

  # Another input of the block
  defp describe(view, c, text, params \\ nil) do
    path = ~w(entry_block block description)
    params = (params || params(view, c)) |> put_in(path, text) |> Map.put("_target", path)
    view |> element(form(c)) |> render_change(params)
    settle(view)
  end

  defp description(view, c), do: get_in(params(view, c), ~w(entry_block block description))

  defp stored_captions(c) do
    [%{block: %{refs: [ref]}}] = saved(c)
    Enum.sort_by(ref.data.data.gallery_object_overrides, & &1.object_id)
  end

  # Applied from outside the editors
  defp propose(c, op) do
    assert {:ok, %{id: id, version: version, problems: []}} = Proposals.propose([op], c.current_user)
    {:ok, _} = Proposals.approve(id, version, c.current_user)
    {:ok, _} = Proposals.apply(id, version, c.current_user)
  end

  # Both before either has heard of the other's
  defp at_once(c, changes) do
    session = EditSession.whereis(EditSession.ref_for(c.page))
    :sys.suspend(session)
    for change <- changes, do: change.()
    :sys.resume(session)
  end

  defp ends_with(c, view, expected) do
    submit(view)
    assert_redirect(view)
    assert c.conn |> open(c) |> shown(c) == expected
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp submit(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
  end
end

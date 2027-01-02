defmodule BrandoAdmin.MovedBlockContentTest do
  # A block moved to another parent is written as new rows by the save, and its
  # form has none of the saved ids until then: what a field posts is all there
  # is of a row in it. So every kind of content a block can hold goes through
  # the same steps here: the block is moved, something else in it is changed,
  # the content itself is changed, and the entry is saved.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.Combinations
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0]
  import Ecto.Query, only: [from: 2]

  alias Brando.BlockMedia
  alias Brando.Content.Block
  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias Ecto.Association.NotLoaded

  defmodule Datasources do
    use Brando.Blueprint,
      application: "BrandoIntegration",
      domain: "Tests",
      schema: "MovedBlockDatasource",
      singular: "moved_block_datasource",
      plural: "moved_block_datasources",
      gettext_module: Brando.Gettext

    datasources do
      datasource :pages do
        type :selection
        list fn _, language, _ -> Brando.Content.list_identifiers([Brando.Pages.Page], %{language: language}) end
        get fn identifiers -> {:ok, Enum.map(identifiers, &Brando.Repo.get!(Brando.Pages.Page, &1.entry_id))} end
        meta :note, :text, label: "Note"
      end
    end
  end

  @text ~w(child_block refs 0 data data text)
  @value ~w(child_block vars 0 value)
  @note ~r/data-footnote-uid=\\"([^"\\]+)/

  @kinds ~w(refs vars media gallery conditional_ref table entries region footnote multi container)a

  setup c do
    uri = "moved-#{System.unique_integer([:positive])}"
    page = Factory.insert(:page, creator: c.current_user, title: "Moved", uri: uri)
    c = Map.merge(c, %{page: page, from: uid(), to: uid(), uid: uid(), images: images(c, 4)})
    c = Map.put(c, :plain, Fixtures.module!(c.current_user, "Plain", "{% ref refs.body %}", refs: [ref("body", "text")]))
    kind = kind(c[:kind], c)
    insert_root!(c, 0, %{"uid" => c.from, "type" => "container", "children" => [Map.put(kind.block, "uid", c.uid)]})
    insert_root!(c, 1, %{"uid" => c.to, "type" => "container", "children" => [text_block(c, "<p>Last</p>")]})
    {:ok, Map.put(c, :content, Map.put_new(kind, :describe, &describe_block/2))}
  end

  # The page has no fields for a fragment in another block
  for kind <- [:fragment | @kinds] do
    @tag kind: kind
    test "#{kind}: is what it was when something else in the block is changed", c do
      saved = row(c.uid)
      view = open(c)
      shown = content(view, c.uid)
      move(view, c)
      assert content(view, c.uid) == shown
      c.content.describe.(view, c.uid)
      described = content(view, c.uid)
      assert without_descriptions(described) == shown
      save(view)
      assert c |> open() |> content(c.uid) == described
      assert without_descriptions(row(c.uid)) == without_descriptions(saved)
    end
  end

  for kind <- @kinds do
    # By a colleague, who gets the moved block by a refresh
    @tag kind: kind
    test "#{kind}: is saved as shown when it is changed before the move and after it", c do
      mover = open(c)
      view = c |> colleague() |> open()
      first = content(view, c.uid)
      c.content.before.(view, c.uid)
      before = content(view, c.uid)
      assert before != first
      await(fn -> content(mover, c.uid) == before end)
      move(mover, c)
      await(fn -> c.uid in shown_children(view, c.to) end)
      settle(view)
      assert content(view, c.uid) == before

      c.content.change.(view, c.uid)
      c.content.describe.(view, c.uid)
      changed = content(view, c.uid)
      refute without_descriptions(changed) == before
      save(view)
      assert c |> open() |> content(c.uid) == changed
    end
  end

  # The entry is written without the block, with work of its editor's in it, and they put it
  # back: as a new one, which has new names for all there is in it
  for kind <- @kinds do
    @tag kind: kind
    test "#{kind}: is what it was when it is put back", c do
      view = open(c)
      c.content.before.(view, c.uid)
      c.content.describe.(view, c.uid)
      shown = content(view, c.uid)
      Block |> Repo.get_by!(uid: c.uid) |> Repo.delete!()
      EditSession.sync_saved(c.page)
      await(fn -> shown_children(view, c.from) == [] end)
      view |> element("[data-testid=taken-out] button", "Put it back") |> render_click()
      await(fn -> match?([_uid], shown_children(view, c.from)) end)
      settle(view)
      [uid] = shown_children(view, c.from)
      assert unnamed(content(view, uid)) == unnamed(shown)

      save(view)
      view = open(%{c | uid: uid})
      assert unnamed(content(view, uid)) == unnamed(shown)
      notes = notes(content(view, uid))
      assert length(notes) == if(c.kind == :footnote, do: 1, else: 0)
      assert notes -- shown_children(view, uid) == []
    end
  end

  @tag kind: :footnote
  test "a footnote is its block's own in a working copy that brings the block back", c do
    entry = Page |> Repo.get!(c.page.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
    {:ok, %{revision: revision}} = Brando.Revisions.create_revision(entry, c.current_user)
    view = open(c)
    Repo.delete_all(from j in Page.Blocks, join: b in assoc(j, :block), where: b.uid == ^c.from)
    EditSession.sync_saved(c.page)
    await(fn -> shown_children(view, c.from) == [] end)

    view = open_revision(view, revision)
    [row] = view |> attributes("[id^=child-]", "data-parent_uid") |> Enum.uniq() |> Kernel.--([c.to]) |> Enum.take(1)
    [uid] = shown_children(view, row)
    assert [note] = notes(content(view, uid))
    assert note in shown_children(view, uid)
  end

  # Without the names of the footnotes in its texts
  defp unnamed(content), do: content |> in_full() |> String.replace(@note, "")
  defp notes(content), do: for([_, note] <- Regex.scan(@note, in_full(content)), do: note)
  defp in_full(content), do: inspect(content, limit: :infinity, printable_limit: :infinity)

  # The images are named by a letter, in the gallery's order. `twice` has the
  # first one two times, each with a text of its own. The one in front
  # is who takes the steps before the move in a plain run: the rest are the same
  # steps in more orders, and by the other editor.
  describe "a gallery in a moved block" do
    @describetag kind: :gallery

    for {plain, gallery, before, later, shown} <- [
          {nil, :once, [], [{:add, :c}], [a: "First", b: "", c: ""]},
          {nil, :once, [], [{:drop, 0}], [b: ""]},
          {:mover, :once, [], [{:drop, 0}, {:drop, 0}], []},
          {nil, :once, [], [{:pick, :a}, {:pick, :b}], []},
          {:mover, :once, [], [{:pick, :a}, {:pick, :b}, {:pick, :c}], [c: ""]},
          {:mover, :once, [], [{:drag, 1, 0}, {:title, 0, "Second"}], [b: "Second", a: "First"]},
          {:colleague, :once, [{:add, :c}], [{:drop, 0}], [b: "", c: ""]},
          {nil, :once, [{:add, :c}], [{:pick, :a}, {:pick, :a}], [b: "", c: "", a: ""]},
          {nil, :once, [{:add, :c}], [{:drag, 2, 0}, {:add, :d}], [c: "", a: "First", b: "", d: ""]},
          {nil, :once, [{:pick, :a}, {:pick, :b}], [], []},
          {:mover, :once, [{:pick, :a}, {:pick, :b}], [{:add, :c}, {:title, 0, "Third"}], [c: "Third"]},
          {nil, :once, [{:drop, 0}], [{:add, :c}, {:title, 0, "Second"}], [b: "Second", c: ""]},
          {nil, :once, [{:title, 1, "Second"}], [{:drop, 0}, {:add, :c}], [b: "Second", c: ""]},
          {nil, :twice, [], [{:drop, 0}], [a: "Two", b: ""]},
          {:mover, :twice, [], [{:drop, 1}, {:add, :c}], [a: "One", b: "", c: ""]},
          {nil, :twice, [], [{:drag, 1, 0}, {:title, 0, "Second"}], [a: "Second", a: "One", b: ""]},
          {nil, :twice, [{:add, :c}], [{:drop, 0}], [a: "Two", b: "", c: ""]},
          {nil, :twice, [{:add, :c}], [{:drop, 1}, {:title, 0, "First"}], [a: "First", b: "", c: ""]},
          {nil, :twice, [{:add, :c}], [{:drag, 1, 0}, {:drop, 2}], [a: "Two", a: "One", c: ""]},
          {:colleague, :twice, [{:title, 1, "Second"}], [{:drag, 2, 0}, {:title, 1, "First"}],
           [b: "", a: "First", a: "Second"]},
          {:mover, :twice, [{:drop, 0}], [{:add, :c}, {:drag, 1, 0}], [b: "", a: "Two", c: ""]}
        ],
        editor <- if(before == [], do: [:mover], else: [:mover, :colleague]) do
      @tag gallery: gallery, before: before, later: later, shown: shown, editor: editor
      @tag every_combination: editor != plain
      test "(#{gallery}) by the #{editor}, #{inspect(before)} before and #{inspect(later)} after", c do
        mover = open(c)
        first = if c.editor == :mover, do: mover, else: c |> colleague() |> open()
        for change <- c.before, do: change_album(first, c, change)
        before = album_shown(first, c)
        await(fn -> album_shown(mover, c) == before end)
        move(mover, c)
        assert album_shown(mover, c) == before
        for change <- c.later, do: change_album(mover, c, change)
        assert album_shown(mover, c) == c.shown
        save(mover)
        assert c |> open() |> album_shown(c) == c.shown
        # An object's own settings, which the page does not show
        for %{"image_id" => id, "config" => config} <- objects(c), do: assert(config == config(c, id))
      end
    end

    # The colleague has the block where it was. Their change and the editor's
    # reach the session in either order.
    steps = [
      {[{:drop, 0}], {:add, :c}, [b: "", c: ""]},
      {[{:add, :c}], {:drop, 0}, [b: "", c: ""]},
      {[{:title, 0, "Mine"}], {:title, 1, "Theirs"}, [a: "Mine", b: "Theirs"]},
      {[{:add, :c}, {:title, 2, "Mine"}], {:title, 0, "Theirs"}, [a: "Theirs", b: "", c: "Mine"]},
      {[{:drop, 0}], {:drop, 1}, []},
      {[{:drag, 1, 0}], {:drop, 1}, [a: "First"]}
    ]

    for {[{mine, theirs, shown}, first], more?} <- combinations([steps, [:mine, :theirs]]) do
      @tag gallery: :once, mine: mine, theirs: theirs, shown: shown, first: first, every_combination: more?
      test "keeps #{inspect(mine)} after the move, and #{inspect(theirs)} by one who has not heard of it (first: #{first})",
           c do
        view = open(c)
        colleague = c |> colleague() |> open()
        session = EditSession.whereis(EditSession.ref_for(c.page))

        mine = fn ->
          move(view, c)
          for change <- c.mine, do: change_album(view, c, change)
        end

        theirs = fn -> change_album(colleague, c, c.theirs) end
        :sys.suspend(session)
        if c.first == :mine, do: {mine.(), theirs.()}, else: {theirs.(), mine.()}
        :sys.resume(session)

        await(fn -> album_shown(view, c) == c.shown end)
        await(fn -> album_shown(colleague, c) == c.shown end)
        save(view)
        assert c |> open() |> album_shown(c) == c.shown
      end
    end

    @tag gallery: :once
    test "is the same gallery when nothing in it is changed", c do
      # As an import can leave it: an edit of the block gives them a creator
      Repo.update_all(from(o in GalleryObject, where: o.gallery_id == ^gallery_id(c)), set: [creator_id: nil])
      gallery = gallery_id(c)
      count = Repo.aggregate(Brando.Galleries.Gallery, :count)
      view = open(c)
      move(view, c)
      describe_block(view, c.uid)
      save(view)
      assert {gallery_id(c), Repo.aggregate(Brando.Galleries.Gallery, :count)} == {gallery, count}
    end

    # Their texts have neither a name nor what they are of
    for gallery <- [:once, :twice] do
      @tag gallery: gallery
      test "keeps the texts it had before they had names (#{gallery})", c do
        Repo.query!("""
        UPDATE content_refs SET data = jsonb_set(data, '{data,gallery_object_overrides}',
          (SELECT jsonb_agg(text - 'uid' - 'object_type')
           FROM jsonb_array_elements(data->'data'->'gallery_object_overrides') text))
        WHERE block_id IS NOT NULL AND data->>'type' = 'gallery'
        """)

        view = open(c)
        assert [{:a, text} | _] = shown = album_shown(view, c)
        assert text in ["First", "One"]
        move(view, c)
        save(view)
        assert c |> open() |> album_shown(c) == shown
      end
    end

    @tag gallery: :once
    test "changed there and moved back with the block, is in the row it was", c do
      %{id: id} = Repo.get_by!(Block, uid: c.uid)
      view = open(c)
      move(view, c)
      change_album(view, c, {:drop, 0})
      move(view, %{c | from: c.to, to: c.from})
      change_album(view, c, {:add, :c})
      assert album_shown(view, c) == [b: "", c: ""]
      save(view)
      assert c |> open() |> album_shown(c) == [b: "", c: ""]
      assert Repo.get_by!(Block, uid: c.uid).id == id
      assert [%{"config" => %{"alt" => "Its alt"}}, _added] = objects(c)
    end

    @tag gallery: :once
    test "is copied with the block", c do
      view = open(c)
      move(view, c)
      push(view, c.uid, "duplicate_block", %{})
      [_, copy, _] = shown_children(view, c.to)
      copy = %{c | uid: copy}
      change_album(view, copy, {:add, :c})
      save(view)

      view = open(c)
      assert album_shown(view, c) == [a: "First", b: ""]
      assert album_shown(view, copy) == [a: "First", b: "", c: ""]
      assert [_, %{"config" => %{"alt" => "Its alt"}}, _added] = objects(copy)
    end

    @tag gallery: :once
    test "comes back with the block when its removal is undone", c do
      view = open(c)
      move(view, c)
      change_album(view, c, {:drop, 0})
      push(view, c.uid, "delete_block", %{})
      refute c.uid in shown_children(view, c.to)
      view |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      settle(view)
      assert album_shown(view, c) == [b: ""]
      change_album(view, c, {:add, :c})
      save(view)
      assert c |> open() |> album_shown(c) == [b: "", c: ""]
    end

    for {later, shown} <- [{[], [a: "First", b: ""]}, {[{:drop, 0}], [b: ""]}] do
      @tag gallery: :once, later: later, shown: shown
      test "is there again when its editor is back, #{inspect(later)} after", c do
        view = open(c)
        move(view, c)
        describe_block(view, c.uid)
        for change <- c.later, do: change_album(view, c, change)
        draft = stored_draft(view, c)

        view = restore(c, draft)
        assert album_shown(view, c) == c.shown
        save(view)
        assert c |> open() |> album_shown(c) == c.shown
        assert %{"config" => %{"alt" => "Its alt"}} = List.last(objects(c))
        assert drafts(c.current_user) == []
      end
    end

    @tag gallery: :once
    test "is not made again when its block is gone by then, and stays on offer", c do
      view = open(c)
      move(view, c)
      describe_block(view, c.uid)
      change_album(view, c, {:drop, 0})
      draft = stored_draft(view, c)
      Block |> Repo.get_by!(uid: c.uid) |> Repo.delete!()

      view = restore(c, draft)
      refute c.uid in shown_children(view, c.to)
      assert [%{id: ^draft}] = drafts(c.current_user)
    end

    # A whole copy from an earlier release makes a block that is gone again. It
    # has a gallery nobody changed by its id alone. In one emptied before, the
    # block's form still had that id, or the ref's row did.
    for {emptied, moved?} <- [{"after", true}, {"before", true}, {"before", false}] do
      @tag gallery: :once, emptied: emptied, moved?: moved?
      test "stays empty, emptied #{emptied} its block is restored as a new one (moved: #{moved?})", c do
        empty = fn view -> for letter <- [:a, :b], do: change_album(view, c, {:pick, letter}) end
        view = open(c)
        if c.moved?, do: move(view, c)
        describe_block(view, c.uid)
        if c.emptied == "before", do: empty.(view)
        copy = old_copy(view, c)
        kill_live(view)
        flush_all()
        Block |> Repo.get_by!(uid: c.uid) |> Repo.delete!()

        view = restore(c, copy, "draft_restore_compatible")
        if c.emptied == "after", do: empty.(view)
        assert album_shown(view, c) == []
        save(view)
        assert c |> open() |> album_shown(c) == []
      end
    end

    @tag gallery: :once
    test "is shown and kept in a revision's working copy, restored from its draft", c do
      gallery = gallery_id(c)
      entry = Page |> Repo.get!(c.page.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
      {:ok, %{revision: revision}} = Brando.Revisions.create_revision(entry, c.current_user)
      view = c |> open() |> open_revision(revision)
      move(view, c)
      assert album_shown(view, c) == [a: "First", b: ""]
      draft = stored_draft(view, c)

      view = open(c)
      view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("draft_restore", %{"id" => draft})
      view = led_on(view)
      assert c.uid in shown_children(view, c.to)
      assert album_shown(view, c) == [a: "First", b: ""]
      describe_block(view, c.uid)
      save(view)
      assert c |> open() |> album_shown(c) == [a: "First", b: ""]
      assert gallery_id(c) == gallery
    end
  end

  ## Kinds of content: a block that holds it, and two changes to it

  defp kind(nil, c), do: %{block: text_block(c, "<p>One</p>")}

  # Every kind a module has one row for, in one block. The gallery is its own.
  defp kind(:refs, c) do
    [image, image2, image3 | _] = c.images
    [video, video2, video3] = videos()
    [file, file2, file3] = files(c)
    texts = for type <- ~w(text header html markdown comment), do: {type, %{"text" => "One"}, %{}, ["Two", "Three"]}

    kinds =
      texts ++
        [
          {"svg", %{"code" => "<svg></svg>"}, %{}, ["<svg><g></g></svg>", "<svg><a></a></svg>"]},
          {"map", %{"embed_url" => "https://a.example", "source" => "gmaps"}, %{},
           ["https://b.example", "https://c.example"]},
          {"picture", %{"title" => "Title", "alt" => "Alt"}, %{"image_id" => image.id}, [image2, image3]},
          {"video", %{"title" => "Title"}, %{"video_id" => video.id}, [video2, video3]},
          {"file", %{"title" => "Title", "description" => "About"}, %{"file_id" => file.id}, [file2, file3]}
        ]

    code = Enum.map_join(kinds, fn {type, _, _, _} -> "{% ref refs.#{type} %}" end)
    refs = for {type, _, _, _} <- kinds, do: ref(type, type)
    module = Fixtures.module!(c.current_user, "Refs", code, refs: refs)
    rows = for {type, data, fields, _} <- kinds, do: type |> ref_params(type, data) |> Map.merge(fields)

    [before, change] = in_turn(for({type, _, _, values} <- kinds, do: {type, values}), &change_ref/3)
    %{block: %{"module_id" => module.id, "refs" => in_sequence(rows)}, before: before, change: change}
  end

  # A slot that holds a picture
  defp kind(:media, %{images: [one, two, three | _]} = c) do
    data = %{available_blocks: ["picture", "gallery"], template_picture: %{}, template_gallery: %{}}
    module = Fixtures.module!(c.current_user, "Media", "{% ref refs.slot %}", refs: [ref("slot", "media", data)])
    ref = "slot" |> ref_params("picture", %{"alt" => "Alt"}) |> Map.put("image_id", one.id)
    block = %{"module_id" => module.id, "refs" => [ref]}
    %{block: block, before: deliver("block_ref_picture", two), change: deliver("block_ref_picture", three)}
  end

  defp kind(:gallery, %{images: [_, _, three | _]} = c),
    do: %{block: album(c), before: &add_image(&1, &2, three), change: &drop_image(&1, &2, 0)}

  # The editor has no fields for the refs in an {% if %}
  defp kind(:conditional_ref, c) do
    code = "{% ref refs.body %}{% if show %}{% ref refs.extra %}{% ref refs.album %}{% endif %}"
    refs = [ref("body", "text"), ref("extra", "text"), ref("album", "gallery")]
    module = Fixtures.module!(c.current_user, "Sometimes", code, refs: refs)
    %{"refs" => [album]} = album(c)

    refs = [
      ref_params("body", "text", %{"text" => "One"}),
      ref_params("extra", "text", %{"text" => "Extra"}),
      %{album | "name" => "album"}
    ]

    %{
      block: %{"module_id" => module.id, "refs" => in_sequence(refs)},
      before: set(@text, "Two"),
      change: set(@text, "Three")
    }
  end

  # The editor has no field for the last one
  defp kind(:vars, c) do
    options = for value <- ~w(one two three), do: %{"label" => value, "value" => value}
    [link, link2, link3] = for n <- 1..3, do: identifier!(c, "Linked #{n}").id
    [image, image2, image3 | _] = c.images
    [file, file2, file3] = files(c)
    [video, video2, video3] = videos()
    params = %{"config_target" => "default", "gallery_objects" => [%{"image_id" => image.id}]}
    {:ok, gallery} = Brando.Galleries.create_gallery(params, c.current_user)

    kinds = [
      {"string", %{"value" => "One"}, ["Two", "Three"]},
      {"select", %{"value" => "one", "options" => options}, ["two", "three"]},
      {"boolean", %{"value_boolean" => true}, ["false", "true"]},
      {"link", %{"link_type" => "identifier", "link_text" => "Read", "identifier_id" => link}, [link2, link3]},
      {"image", %{"image_id" => image.id}, [image2, image3]},
      {"file", %{"file_id" => file.id}, [file2, file3]},
      {"video", %{"video_id" => video.id}, [video2, video3]},
      {"gallery", %{"gallery_id" => gallery.id}, [image2, image3]}
    ]

    vars =
      for({type, fields, _} <- kinds, do: var(type, type, fields)) ++
        [var("kept", "string", %{"value" => "Kept", "placement" => "hidden"})]

    code = Enum.map_join(kinds, " ", fn {type, _, _} -> "{{ #{type} }}" end)
    definitions = Enum.map(vars, &Map.take(&1, ~w(key label type link_type options placement)))
    module = Fixtures.module!(c.current_user, "Variables", code, vars: definitions)

    [before, change] = in_turn(for({type, _, values} <- kinds, do: {type, values}), &change_var/3)
    %{block: %{"module_id" => module.id, "vars" => in_sequence(vars)}, before: before, change: change}
  end

  # Rows with an image and a file in their cells
  defp kind(:table, %{images: [one, two, three | _]} = c) do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: uid(), name: "People"})

    for {{type, key}, n} <- Enum.with_index(string: "name", image: "photo", file: "cv") do
      label = %{"en" => key}
      Repo.insert!(%Brando.Content.Var{type: type, key: key, label: label, table_template_id: template.id, sequence: n})
    end

    module = Fixtures.module!(c.current_user, "People", "<table></table>", table_template_id: template.id)

    rows =
      for {name, file} <- Enum.zip(~w(Ann Bob), files(c)) do
        cells = [
          var("name", "string", %{"value" => name}),
          var("photo", "image", %{"image_id" => one.id}),
          var("cv", "file", %{"file_id" => file.id})
        ]

        %{"vars" => in_sequence(cells)}
      end

    # An upload names its row
    deliver = fn image ->
      fn view, uid ->
        [row | _] = attributes(view, "#block-#{uid} [data-table-row-key]", "data-table-row-key")
        target = %{"kind" => "entry_var", "component_id" => block_id(view, uid), "var_key" => "photo", "path" => []}
        send(view.pid, {:asset_ready, Map.merge(target, %{"asset_type" => "image", "row_key" => row}), image})
        settle(view)
      end
    end

    block = %{"module_id" => module.id, "table_rows" => in_sequence(rows)}
    %{block: block, before: deliver.(two), change: deliver.(three)}
  end

  # Picked entries, with a note on one
  defp kind(:entries, c) do
    module =
      Fixtures.module!(c.current_user, "Entries", "{% for e in entries %}{{ e.title }}{% endfor %}",
        datasource: true,
        datasource_module: inspect(Datasources),
        datasource_type: :selection,
        datasource_query: "pages"
      )

    [one, two, three] = for n <- 1..3, do: identifier!(c, "Entry #{n}")
    metas = %{"#{inspect(Page)}_#{one.entry_id}" => %{"note" => "Noted"}}

    block = %{
      "module_id" => module.id,
      "block_identifiers" => [%{"identifier_id" => one.id}],
      "identifier_metas" => metas
    }

    pick = fn %{id: id} -> &push(&1, &2, "select_identifier", %{"id" => to_string(id)}) end
    %{block: block, before: pick.(two), change: pick.(three)}
  end

  defp kind(:fragment, c) do
    fragment = Factory.insert(:fragment, creator: c.current_user, title: "Embedded", rendered_blocks: "<p>Embedded</p>")
    %{block: %{"type" => "fragment", "fragment_id" => fragment.id}, describe: fn _view, _uid -> :ok end}
  end

  defp kind(:region, c) do
    refs = [ref("it", "blocks", %{module_set: "all"})]
    module = Fixtures.module!(c.current_user, "Aside", "{% ref refs.it %}", refs: refs)
    ref = ref_params("it", "blocks", %{"module_set" => "all"})
    block = %{"module_id" => module.id, "refs" => [ref], "children" => [slot(c, uid(), "region", "it")]}
    %{block: block, before: inside(2, set(@text, "Two")), change: inside(2, set(@text, "Three"))}
  end

  defp kind(:footnote, c) do
    note = uid()
    notes = %{"footnotes" => true, "footnote_module_set" => "all"}
    text = ~s(<p>Body<sup data-footnote-uid="#{note}">1</sup></p>)
    block = ref_block(c, "text", Map.put(notes, "text", text), %{}, Map.put(notes, "text", ""))
    block = Map.put(block, "children", [slot(c, note, "footnote", "it")])
    %{block: block, before: inside(2, set(@text, "Two")), change: inside(2, set(@text, "Three"))}
  end

  defp kind(:multi, c) do
    name = var("name", "string", %{})
    team = Fixtures.module!(c.current_user, "Team", "<section>{{ content }}</section>", multi: true)
    member = Fixtures.module!(c.current_user, "Member", "{{ name }}", parent_id: team.id, vars: [name])

    entries =
      for value <- ~w(Ann Bob) do
        vars = [Map.put(name, "value", value)]
        %{"uid" => uid(), "type" => "module_entry", "module_id" => member.id, "vars" => vars}
      end

    block = %{"module_id" => team.id, "multi" => true, "children" => entries}
    %{block: block, before: inside(1, set(@value, "Cid")), change: inside(1, set(@value, "Dan"))}
  end

  defp kind(:container, %{images: [_, _, three | _]} = c) do
    block = %{"type" => "container", "children" => [Map.put(album(c), "uid", uid()), text_block(c, "<p>One</p>")]}

    %{
      block: block,
      before: inside(1, &add_image(&1, &2, three)),
      change: inside(1, &drop_image(&1, &2, 0)),
      # It has no settings of its own in another block
      describe: inside(1, &describe_block/2)
    }
  end

  ## Blocks

  defp ref(name, type, data \\ %{}), do: Fixtures.ref(name, %{type: type, data: data})
  defp ref_params(name, type, data), do: %{"uid" => uid(), "name" => name, "data" => %{"type" => type, "data" => data}}

  defp ref_block(c, type, data, fields, defaults \\ %{}) do
    module = Fixtures.module!(c.current_user, type, "{% ref refs.it %}", refs: [ref("it", type, defaults)])
    %{"module_id" => module.id, "refs" => ["it" |> ref_params(type, data) |> Map.merge(fields)]}
  end

  defp var(key, type, fields), do: Map.merge(%{"key" => key, "label" => key, "type" => type}, fields)

  defp text_block(c, text),
    do: %{"uid" => uid(), "module_id" => c.plain.id, "refs" => [ref_params("body", "text", %{"text" => text})]}

  defp slot(c, uid, kind, name) do
    fields = %{"uid" => uid, "type" => "slot", "slot_kind" => kind, "slot_name" => name, "slot_module_set" => "all"}
    Map.put(fields, "children", [text_block(c, "One")])
  end

  # A gallery of two images, with a text for the first here
  defp album(%{gallery: :twice, images: [one, two | _]} = c) do
    objects = in_sequence(for image <- [one, one, two], do: %{"image_id" => image.id})
    texts = [text(one, "One", 0), text(one, "Two", 1), text(two, nil)]
    gallery = %{"config_target" => "default", "gallery_objects" => objects}
    ref_block(c, "gallery", %{"gallery_object_overrides" => texts}, %{"gallery" => gallery})
  end

  defp album(%{images: [one, two | _]} = c) do
    objects = in_sequence([%{"image_id" => one.id}, %{"image_id" => two.id, "config" => config(c, two.id)}])
    texts = for {image, title} <- [{one, "First"}, {two, nil}], do: text(image, title)
    gallery = %{"config_target" => "default", "gallery_objects" => objects}
    ref_block(c, "gallery", %{"gallery_object_overrides" => texts}, %{"gallery" => gallery})
  end

  defp config(%{gallery: :once, images: [_, %{id: id} | _]}, id), do: %{"alt" => "Its alt"}
  defp config(_c, _id), do: %{}

  defp text(image, title, placement \\ nil) do
    %{
      "uid" => "image-#{image.id}#{placement}",
      "object_id" => to_string(image.id),
      "object_type" => "image",
      "placement" => placement,
      "title" => title,
      "use_default_title" => is_nil(title)
    }
  end

  defp in_sequence(rows), do: Enum.with_index(rows, &Map.put(&1, "sequence", &2))
  defp images(c, n), do: for(_ <- 1..n, do: Factory.insert(:image, creator_id: c.current_user.id, status: :processed))
  defp videos, do: for(_ <- 1..3, do: Factory.insert(:video, config_target: "default"))

  defp files(c) do
    file = %Brando.Files.File{filename: "cv.pdf", filesize: 1, config_target: "default", creator_id: c.current_user.id}
    for _ <- 1..3, do: Repo.insert!(file)
  end

  defp identifier!(c, title) do
    page =
      Factory.insert(:page, creator: c.current_user, title: title, uri: "entry-#{System.unique_integer([:positive])}")

    {:ok, identifier} = Brando.Content.create_identifier(Page, page)
    identifier
  end

  defp insert_root!(c, sequence, params) do
    block = %Block{} |> Block.recursive_block_changeset(row_params(params, c, sequence), c.current_user) |> Repo.insert!()
    Repo.insert!(%Page.Blocks{entry_id: c.page.id, block_id: block.id, sequence: sequence})
  end

  defp row_params(params, c, sequence) do
    children = params |> Map.get("children", []) |> Enum.with_index(&row_params(&1, c, &2))

    row = %{
      "type" => "module",
      "creator_id" => c.current_user.id,
      "source" => to_string(Page.Blocks),
      "sequence" => sequence
    }

    row |> Map.merge(params) |> Map.put("children", children)
  end

  ## The saved rows of a block, apart from what names them and when they were written

  @names ~w(__meta__ id block_id parent_id gallery_id table_row_id sequence inserted_at updated_at edited_at
            updated_by_id rendered_html rendered_at)a
  @rows [:vars, :block_identifiers, :children, refs: [gallery: :gallery_objects], table_rows: :vars]

  defp row(uid), do: Block |> Repo.get_by!(uid: uid) |> loaded() |> plain()

  defp loaded(block) do
    block = Repo.preload(block, @rows)
    %{block | children: Enum.map(block.children, &loaded/1)}
  end

  defp plain(%NotLoaded{}), do: nil
  defp plain(%module{} = struct) when module not in [DateTime, NaiveDateTime], do: struct |> Map.from_struct() |> plain()

  defp plain(%{} = map) when not is_struct(map),
    do: map |> Map.drop(@names) |> Map.new(fn {key, value} -> {to_string(key), plain(value)} end)

  defp plain([%{sequence: _} | _] = rows), do: rows |> Enum.sort_by(& &1.sequence) |> Enum.map(&plain/1)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  ## What the page shows of a block and the blocks in it: the values their
  ## forms post, apart from what names the rows

  @block ~w(description anchor active collapsed fragment_id identifier_metas)
  @var ~w(value value_boolean image_id video_id file_id gallery_id identifier_id link_text)
  @override ~w(object_id title alt)

  defp content(view, uid) do
    html = view |> render() |> Floki.parse_document!()

    for form <- Floki.find(html, "#child-#{uid} form[id^=child_block_form-]") do
      block = [form] |> Floki.raw_html() |> form_params("form") |> Map.get("child_block", %{})

      block
      |> Map.take(@block)
      |> Map.put("refs", for(ref <- rows(block["refs"]), shown = ref_content(ref), do: shown))
      |> Map.put("vars", var_content(block["vars"]))
      |> Map.put("table_rows", for(row <- rows(block["table_rows"]), do: var_content(row["vars"])))
      |> Map.put("entries", for(row <- rows(block["block_identifiers"]), do: row["identifier_id"]))
      |> filled()
    end
  end

  defp ref_content(%{"data" => %{"data" => data}} = ref) do
    {overrides, data} = Map.pop(data, "gallery_object_overrides")
    objects = for %{"image_id" => id} <- rows(ref["gallery"]["gallery_objects"]), do: id

    ref
    |> Map.take(~w(image_id video_id file_id))
    |> Map.merge(%{"data" => data, "gallery" => objects})
    |> Map.put("texts", for(row <- rows(overrides), do: row |> Map.take(@override) |> filled()))
    |> filled()
  end

  # One without fields
  defp ref_content(_ref), do: nil

  # A saved variable that is hidden posts its id alone, a new one all it holds
  defp var_content(vars) do
    for var <- rows(vars), var["placement"] != "hidden", Map.take(var, @var) != %{} do
      {gallery, var} = var |> Map.take(@var) |> Map.pop("gallery_id")
      filled(Map.put(var, "album", in_gallery(gallery)))
    end
  end

  defp in_gallery(id) when id in [nil, ""], do: []

  defp in_gallery(id) do
    objects = from(o in GalleryObject, where: o.gallery_id == ^id, order_by: [o.sequence, o.id])
    Repo.all(from(o in objects, select: type(o.image_id, :string)))
  end

  # A caption has its name for an index
  defp rows(rows) when is_map(rows), do: rows |> Enum.sort_by(&Integer.parse(elem(&1, 0))) |> Enum.map(&elem(&1, 1))
  defp rows(_none), do: []

  defp filled(%{} = map),
    do:
      map |> Map.new(fn {key, value} -> {key, filled(value)} end) |> Map.reject(fn {_, v} -> v in [nil, "", [], %{}] end)

  defp filled(value), do: value

  defp without_descriptions(blocks) when is_list(blocks), do: Enum.map(blocks, &without_descriptions/1)

  defp without_descriptions(block),
    do: block |> Map.delete("description") |> Map.replace_lazy("children", &without_descriptions(&1 || []))

  ## The editor

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "#child-#{c.uid}")
    view
  end

  defp colleague(c) do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    %{c | conn: log_in_user(Phoenix.ConnTest.build_conn(), user)}
  end

  defp move(view, c) do
    params = %{"uid" => c.uid, "old" => 0, "new" => 0, "from" => %{"parentUid" => c.from}, "to" => %{"parentUid" => c.to}}
    view |> with_target(cid_of(view, "#block-field-blocks")) |> render_hook("outline_reposition", params)
    settle(view)
  end

  # Something else in the block
  defp describe_block(view, uid), do: in_settings(view, uid, ~w(child_block description), "Described")

  # A field of the block's settings, which some blocks post only when open
  defp in_settings(view, uid, path, value) do
    push(view, uid, "open_block_config", %{"uid" => uid})
    set(path, value).(view, uid)
    push(view, uid, "close_block_config", %{})
  end

  defp push(view, uid, event, params) do
    view |> with_target(cid_of(view, "#child_block_form-#{uid}")) |> render_click(event, params)
    settle(view)
  end

  # A change to one field, as the browser sends it
  defp set(path, value) do
    fn view, uid ->
      selector = "#child_block_form-#{uid}"
      params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)
      view |> element(selector) |> render_change(params)
      settle(view)
    end
  end

  defp deliver(field, asset), do: &BlockMedia.deliver(&1, &2, field, asset)

  # A change to every row with its first value, and one with its second. Each is
  # seen on the page.
  defp in_turn(rows, change) do
    for time <- 0..1 do
      changes = for {{type, values}, at} <- Enum.with_index(rows), do: change.(type, at, Enum.at(values, time))
      fn view, uid -> Enum.each(changes, &seen(&1, view, uid)) end
    end
  end

  defp seen(change, view, uid) do
    shown = content(view, uid)
    change.(view, uid)
    refute content(view, uid) == shown
  end

  defp change_ref(type, at, text) when is_binary(text) do
    field = %{"svg" => "code", "map" => "embed_url"}[type] || "text"
    set(["child_block", "refs", to_string(at), "data", "data", field], text)
  end

  defp change_ref(type, _at, asset), do: deliver("block_ref_#{type}", asset)

  defp change_var("gallery", _at, image), do: &add_to_variable(&1, &2, image)
  defp change_var("boolean", at, value), do: set(["child_block", "vars", to_string(at), "value_boolean"], value)
  defp change_var("link", at, id), do: set(["child_block", "vars", to_string(at), "identifier_id"], to_string(id))
  defp change_var(_type, at, text) when is_binary(text), do: set(["child_block", "vars", to_string(at), "value"], text)
  defp change_var(type, _at, asset), do: deliver(~s([data-kind="block_var"][data-var-key="#{type}"]), asset)

  # The images of the block's gallery and their texts, as the page has them
  defp album_shown(view, c) do
    letters = Map.new(letters(c), fn {letter, id} -> {to_string(id), letter} end)

    for object <- view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{c.uid} .gallery-object") do
      [id, title] =
        for name <- ~w(image_id title),
            do: object |> Floki.attribute(~s(input[name$="[#{name}]"]), "value") |> List.first()

      {letters[id], title || ""}
    end
  end

  defp gallery_id(c), do: hd(Repo.preload(Repo.get_by!(Block, uid: c.uid), :refs).refs).gallery_id

  defp objects(c) do
    [%{"gallery" => gallery}] = row(c.uid)["refs"]
    if gallery, do: gallery["gallery_objects"], else: []
  end

  defp letters(c), do: Enum.zip(~w(a b c d)a, Enum.map(c.images, & &1.id))

  @album ~w(child_block refs 0 gallery)

  defp change_album(view, c, {:add, letter}),
    do: add_image(view, c.uid, Enum.find(c.images, &(&1.id == letters(c)[letter])))

  defp change_album(view, c, {:drop, index}), do: drop_image(view, c.uid, index)

  # In the picker, which adds an image or takes it out
  defp change_album(view, c, {:pick, letter}) do
    gallery = cid_of(view, ".gallery-upload-wrapper")
    view |> with_target(gallery) |> render_click("select_image", %{"id" => to_string(letters(c)[letter])})
    settle(view)
  end

  defp change_album(view, c, {:drag, from, to}) do
    path = @album ++ ["sort_gallery_object_ids"]
    params = view |> render() |> form_params("#child_block_form-#{c.uid}")
    {index, rest} = params |> get_in(path) |> List.pop_at(from)
    set(path, List.insert_at(rest, to, index)).(view, c.uid)
  end

  defp change_album(view, c, {:title, index, title}) do
    object =
      view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{c.uid} .gallery-object") |> Enum.at(index)

    [name] = Floki.attribute(object, ~s(input[name$="[title]"]), "name")
    path = name |> String.replace("]", "") |> String.split("[")
    set(path, title).(view, c.uid)
  end

  # The editor's page goes away, and their session with it when it has stored
  # their work
  defp stored_draft(view, c) do
    kill_live(view)
    assert [draft] = drafts(c.current_user)
    draft.id
  end

  # The form as a page of an earlier release had it stored
  defp old_copy(view, c) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    %{assigns: field} = Enum.find(components, &(&1.module == BlockField))
    blocks = %{"blocks" => Settlement.snapshot(field.block_ops, field.entry_blocks, Page.Blocks, c.current_user.id)}
    payload = %{"main" => %{}, "blocks" => blocks, "modules" => Drafts.Modules.manifest(blocks)}
    entry = Page |> Repo.get!(c.page.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))
    identity = Drafts.identity(Page, c.page.id, c.current_user.id)
    version = Brando.Blueprint.Snapshot.get_current_version(Page)
    {:ok, copy} = Drafts.write(identity, Ecto.UUID.generate(), 1, payload, Drafts.fingerprint(entry), version)
    copy.id
  end

  # The entry opened again, with what is stored put back
  defp restore(c, id, event \\ "draft_restore") do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook(event, %{"id" => id})
    settle(view)
    view
  end

  # In the first block inside, so many levels down
  defp inside(0, change), do: change
  defp inside(levels, change), do: fn view, uid -> inside(levels - 1, change).(view, hd(shown_children(view, uid))) end

  # Uploads for a gallery are taken one at a time, a moment apart
  defp add_image(view, uid, image) do
    shown = length(attributes(view, "#block-#{uid} .gallery-object", "id"))
    BlockMedia.deliver(view, uid, "block_ref_gallery", image)
    await(fn -> length(attributes(view, "#block-#{uid} .gallery-object", "id")) == shown + 1 end)
  end

  defp add_to_variable(view, uid, image) do
    BlockMedia.deliver(view, uid, ~s([data-kind="block_var_gallery"]), image)

    await(fn ->
      [%{"vars" => vars}] = content(view, uid)
      Enum.any?(vars, &(to_string(image.id) in (&1["album"] || [])))
    end)
  end

  defp drop_image(view, uid, index),
    do: set(~w(child_block refs 0 gallery drop_gallery_object_ids), ["", to_string(index)]).(view, uid)

  defp block_id(view, uid) do
    {_cids, ids, _uuids} = :sys.get_state(view.pid).components
    Enum.find(Map.keys(ids[BrandoAdmin.Components.Form.Block]), &String.ends_with?(&1, uid))
  end

  defp shown_children(view, uid), do: attributes(view, ~s([id^=child-][data-parent_uid="#{uid}"]), "data-uid")

  defp attributes(view, selector, name),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(selector, name)

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end

  defp uid, do: Brando.Utils.generate_uid()
end

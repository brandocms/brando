defmodule BrandoAdmin.RestoreNestedMediaTest do
  use Brando.LiveCase, async: true

  import Brando.Test.EditSessionFlushes, only: [drafts: 1]

  alias Brando.Blueprint.EntryQuery
  alias Brando.Drafts
  alias Brando.Drafts.Params
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleItem
  alias Brando.Test.FormRows
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Settlement

  @form "#article_form_form"
  @notice "[data-testid=draft-unavailable-assets] li"

  setup %{current_user: user} do
    {:ok, article} =
      SyncTest.create_article(%{title: "Media", slug: "media", language: "en", status: "published"}, user)

    {:ok, article: article, first: image(user), second: image(user), picked: image(user)}
  end

  defp image(user), do: Factory.insert(:image, creator: user, status: :processed)

  defp make_unavailable(asset, :trashed),
    do: asset |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

  defp make_unavailable(asset, :deleted), do: Repo.delete!(asset)

  defp entry(article) do
    {:ok, entry} = EntryQuery.get(Article, article.id)
    entry
  end

  # Store the JSON the editor captured, then lose the selection before opening the form.
  defp restore(c, main, blocks \\ %{}, form \\ :default) do
    id = Ecto.UUID.generate()
    identity = Drafts.identity(Article, c.article.id, c.current_user.id, form)

    payload = %{
      "main" => Map.put(main, "title", "Recovered"),
      "blocks" => blocks,
      "transformers" => Map.get(c, :transformers, %{}),
      "modules" => Drafts.Modules.manifest(blocks)
    }

    assert {:ok, _} =
             Drafts.write(
               identity,
               id,
               1,
               payload,
               Drafts.fingerprint(entry(c.article)),
               Brando.Blueprint.Snapshot.get_current_version(Article)
             )

    open_copy(c, id, form)
  end

  defp open_copy(c, id, form) do
    make_unavailable(c.picked, c.state)
    suffix = if form == :default, do: "", else: "/#{form}"
    {view, _} = live_form(c.conn, "/admin/articles/update/#{c.article.id}#{suffix}", "article_form")
    target = with_target(view, cid_of(view, "#article_form-el"))
    render_hook(target, "draft_restore", %{"id" => id})

    if has_element?(view, "button[phx-click=draft_restore_compatible]"),
      do: render_hook(target, "draft_restore_compatible", %{"id" => id})

    assert params(view)["title"] == "Recovered"
    view
  end

  defp params(view), do: view |> render() |> form_params(@form) |> Map.fetch!("article")

  defp validate_and_save(view, article) do
    view |> form(@form, article: %{slug: "after-validation"}) |> render_change()
    view |> form(@form) |> render_submit(%{})
    assert_push_event(view, "b:submit", %{}, 5000)
    view |> form(@form) |> render_submit(%{})
    assert_redirect(view)
    saved = entry(article)
    assert {saved.title, saved.slug} == {"Recovered", "after-validation"}
    saved
  end

  for state <- [:trashed, :deleted] do
    @tag state: state
    test "a #{state} image in reordered and new subform rows", c do
      [a, b] =
        for {image, index} <- Enum.with_index([c.first, c.second]) do
          Repo.insert!(%ArticleItem{article_id: c.article.id, sequence: index, cover_id: image.id})
        end

      rows = [
        %{"id" => b.id, "label" => "Moved", "cover_id" => c.picked.id},
        %{"cover_id" => c.picked.id},
        Params.snapshot(a)
      ]

      view = restore(c, %{"items" => rows})
      [%{"_persistent_id" => number} | _] = items = FormRows.rows(params(view), "items")
      assert Enum.map(items, & &1["cover_id"]) == [to_string(c.second.id), "", to_string(c.first.id)]
      # The row keeps the number its inputs had before it moved
      assert has_element?(view, ~s(#article_items_#{number}_cover-media[data-asset-id="#{c.second.id}"]))
      assert has_element?(view, @notice, "Items 1 › Cover")
      assert has_element?(view, @notice, "Items 2 › Cover")

      [moved, new, last] = validate_and_save(view, c.article).items
      assert {moved.id, moved.cover_id, moved.label} == {b.id, c.second.id, "Moved"}
      assert new.cover_id == nil
      assert {last.id, last.cover_id} == {a.id, c.first.id}
    end

    @tag state: state
    test "a #{state} image in reordered and new gallery objects", c do
      gallery = Repo.insert!(%Gallery{config_target: "default"})
      c.article |> Ecto.Changeset.change(photos_id: gallery.id) |> Repo.update!()

      [a, b] =
        for {image, index} <- Enum.with_index([c.first, c.second]) do
          Repo.insert!(%GalleryObject{gallery_id: gallery.id, sequence: index, image_id: image.id})
        end

      objects = [
        %{"id" => b.id, "image_id" => c.picked.id, "config" => %{"caption" => "Moved"}},
        %{"image_id" => c.picked.id},
        Params.snapshot(a)
      ]

      view = restore(c, %{"photos" => %{"id" => gallery.id, "gallery_objects" => objects}}, %{}, :media)
      shown = params(view)["photos"]["gallery_objects"]
      assert map_size(shown) == 2
      assert shown["0"]["image_id"] == to_string(c.second.id)
      assert shown["1"]["image_id"] == to_string(c.first.id)
      assert has_element?(view, @notice, "Photos › Item 1")
      assert has_element?(view, @notice, "Photos › Item 2")

      [moved, last] = validate_and_save(view, c.article).photos.gallery_objects
      assert {moved.id, moved.image_id, moved.config["caption"]} == {b.id, c.second.id, "Moved"}
      assert {last.id, last.image_id} == {a.id, c.first.id}
    end

    @tag state: state
    test "a #{state} image in a block's ref and variable and a new block", c do
      mod =
        Fixtures.module!(c.current_user, "Showcase", "{% ref refs.hero %}{{ inset }}",
          refs: [Fixtures.ref("hero", %{type: "picture", data: %{}})],
          vars: [%{type: "image", key: "inset", label: "Inset", placement: "content"}]
        )

      saved = block(c, mod, c.first, c.second)

      save_block(c, saved)
      [row] = entry(c.article).entry_blocks

      copied =
        Params.snapshot(row)
        |> put_in(["block", "refs", Access.at(0), "image_id"], c.picked.id)
        |> put_in(["block", "vars", Access.at(0), "image_id"], c.picked.id)
        |> put_in(["block", "description"], "Recovered block")

      new = block(c, mod, c.picked, c.picked)
      view = restore(c, %{}, %{"blocks" => [%{"block" => new}, copied]})
      assert block_images(view, row.block.uid) == [to_string(c.first.id), to_string(c.second.id)]
      assert block_images(view, new["uid"]) == ["", ""]
      assert has_element?(view, @notice, "Showcase")
      assert has_element?(view, @notice, "Hero")
      assert has_element?(view, @notice, "Inset")

      blocks = validate_and_save(view, c.article).entry_blocks
      assert length(blocks) == 2
      existing = Enum.find(blocks, &(&1.id == row.id)).block
      added = Enum.find(blocks, &(&1.block.uid == new["uid"])).block
      assert existing.description == "Recovered block"
      assert {hd(existing.refs).image_id, hd(existing.vars).image_id} == {c.first.id, c.second.id}
      assert {hd(added.refs).image_id, hd(added.vars).image_id} == {nil, nil}
    end
  end

  @tag state: :trashed
  test "a mixed transformer keeps the saved asset when a replacement of the other kind disappears", c do
    video = Factory.insert(:video)
    replacement = Factory.insert(:video, remote_id: "replacement")
    photo = Repo.insert!(%ArticleItem{article_id: c.article.id, sequence: 0, cover_id: c.first.id})
    film = Repo.insert!(%ArticleItem{article_id: c.article.id, sequence: 1, clip_id: video.id})

    items = [
      %{"id" => photo.id, "label" => "Photo", "clip_id" => replacement.id, "cover_id" => nil},
      %{"id" => film.id, "label" => "Film", "clip_id" => nil, "cover_id" => c.picked.id}
    ]

    make_unavailable(replacement, :deleted)
    view = restore(Map.put(c, :transformers, %{"items" => items}), %{}, %{}, :mixed_items)
    assert has_element?(view, @notice, "Items 1 › Clip")
    assert has_element?(view, @notice, "Items 2 › Cover")
    [first, second] = validate_and_save(view, c.article).items
    assert {first.label, first.cover_id, first.clip_id} == {"Photo", c.first.id, nil}
    assert {second.label, second.cover_id, second.clip_id} == {"Film", nil, video.id}
  end

  @tag state: :trashed
  test "a gallery variable selected by id keeps its saved value without editing the picked gallery", c do
    mod =
      Fixtures.module!(c.current_user, "Album", "{{ album }}",
        vars: [%{type: "gallery", key: "album", label: "Pictures", placement: "content"}]
      )

    previous = Repo.insert!(%Gallery{config_target: "default"})
    selected = Repo.insert!(%Gallery{config_target: "default"})

    objects =
      for {image, index} <- Enum.with_index([c.first, c.picked, c.second]) do
        Repo.insert!(%GalleryObject{gallery_id: selected.id, sequence: index, image_id: image.id})
      end

    build = fn gallery ->
      BlockField.build_block(mod.id, c.current_user.id, nil, Article.Blocks, :module)
      |> Params.snapshot()
      |> put_in(["vars", Access.at(0), "gallery_id"], gallery.id)
    end

    save_block(c, build.(previous))
    [row] = entry(c.article).entry_blocks

    copied =
      Params.snapshot(row)
      |> update_in(["block", "vars", Access.at(0)], &(&1 |> Map.delete("gallery") |> Map.put("gallery_id", selected.id)))

    view = restore(c, %{}, %{"blocks" => [copied, %{"block" => build.(selected)}]})
    assert has_element?(view, @notice, "Block 1 › Album › Pictures")
    assert has_element?(view, @notice, "Block 2 › Album › Pictures")
    {[saved], [added]} = Enum.split_with(validate_and_save(view, c.article).entry_blocks, &(&1.id == row.id))
    assert hd(saved.block.vars).gallery_id == previous.id
    assert hd(added.block.vars).gallery_id == nil
    assert Enum.map(Repo.preload(selected, :gallery_objects).gallery_objects, & &1.id) == Enum.map(objects, & &1.id)
  end

  @tag state: :deleted
  test "a skipped module does not renumber the following block in a missing media notice", c do
    mod =
      Fixtures.module!(c.current_user, "Showcase", "{% ref refs.hero %}{{ inset }}",
        refs: [Fixtures.ref("hero", %{type: "picture", data: %{}})],
        vars: [%{type: "image", key: "inset", label: "Inset", placement: "content"}]
      )

    incompatible = Map.put(block(c, mod, c.first, c.second), "module_id", -1)
    later = block(c, mod, c.picked, c.second)
    view = restore(c, %{}, %{"blocks" => [%{"block" => incompatible}, %{"block" => later}]})
    assert has_element?(view, @notice, "Block 2 › Showcase › Hero")
    [saved] = validate_and_save(view, c.article).entry_blocks
    assert saved.block.uid == later["uid"]
    assert hd(saved.block.refs).image_id == nil
  end

  defp table_child(c) do
    template =
      Repo.insert!(%Brando.Content.TableTemplate{
        uid: Brando.Utils.generate_uid(),
        name: "Portraits",
        vars: [%Brando.Content.Var{type: :image, key: "face", label: %{"en" => "Face"}, sequence: 0}]
      })

    mod =
      Fixtures.module!(c.current_user, "Showcase", "{% ref refs.hero %}{{ inset }}",
        refs: [Fixtures.ref("hero", %{type: "picture", data: %{}})],
        vars: [%{type: "image", key: "inset", label: "Inset", placement: "content"}],
        table_template_id: template.id
      )

    rows =
      for image <- [c.first, c.second] do
        %{"vars" => [%{"type" => "image", "key" => "face", "label" => "Face", "image_id" => image.id}]}
      end

    Map.put(block(c, mod, c.first, c.second), "table_rows", rows)
  end

  defp containers(c, child) do
    save_block(c, %{"uid" => Brando.Utils.generate_uid(), "type" => "container", "children" => [child]})
    save_block(c, %{"uid" => Brando.Utils.generate_uid(), "type" => "container", "children" => []})
    roots = entry(c.article).entry_blocks
    {[source], [destination]} = Enum.split_with(roots, &(&1.block.children != []))
    [saved] = source.block.children
    {roots, source.block.uid, destination.block.uid, saved}
  end

  # The blocks as the open form has them
  defp shown_blocks(view) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    %{assigns: field} = Enum.find(components, &(&1.module == BlockField))
    snapshot(field.current_user, field.entry_blocks, field.block_ops)
  end

  defp snapshot(user, roots, ops), do: Settlement.snapshot(ops, roots, Article.Blocks, user.id)

  # The editor's work as their session stores it, with another title
  defp stored_draft(c, view) do
    view |> element(@form) |> render_change(%{"article" => %{"title" => "Recovered"}, "_target" => ~w(article title)})
    assert [draft] = drafts(c.current_user)
    draft.id
  end

  defp move_child(view, uid, source, destination) do
    view
    |> with_target(cid_of(view, "#block-field-blocks"))
    |> render_hook("outline_reposition", %{
      "uid" => uid,
      "old" => 0,
      "new" => 0,
      "from" => %{"parentUid" => source},
      "to" => %{"parentUid" => destination}
    })

    await_selector(view, ~s(#child-#{uid}[data-parent_uid="#{destination}"]))
  end

  defp change_first_image(view, selector, image) do
    cell = ~w(child_block table_rows 0 vars 0 image_id)
    posted = view |> render() |> form_params(selector) |> put_in(cell, to_string(image.id))
    view |> element(selector) |> render_change(Map.put(posted, "_target", cell))
  end

  @tag state: :trashed
  test "an editor joining after a move can change a table cell and recover its saved image", c do
    {_roots, source, destination, saved} = containers(c, table_child(c))
    path = "/admin/articles/update/#{c.article.id}"
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {mover, _} = live_form(log_in_user(build_conn(), other), path, "article_form")
    selector = "#child_block_form-#{saved.uid}"
    await_selector(mover, selector)
    move_child(mover, saved.uid, source, destination)

    {view, _} = live_form(c.conn, path, "article_form")
    await_selector(view, ~s(#child-#{saved.uid}[data-parent_uid="#{destination}"]))
    change_first_image(view, selector, c.picked)
    id = stored_draft(c, view)
    kill_live(mover)
    kill_live(view)

    view = open_copy(c, id, :default)
    assert has_element?(view, @notice, "Table row 1")
    [child] = Enum.flat_map(validate_and_save(view, c.article).entry_blocks, & &1.block.children)
    assert Enum.map(child.table_rows, &hd(&1.vars).image_id) == [c.first.id, c.second.id]
    assert Enum.map(child.table_rows, & &1.sync_uid) == Enum.map(saved.table_rows, & &1.sync_uid)
  end

  @tag state: :trashed
  test "moving a child back before saving keeps its rows and their saved images on recovery", c do
    {_roots, source, destination, saved} = containers(c, table_child(c))
    {view, _} = live_form(c.conn, "/admin/articles/update/#{c.article.id}", "article_form")
    selector = "#child_block_form-#{saved.uid}"
    await_selector(view, selector)
    change_first_image(view, selector, c.picked)
    move_child(view, saved.uid, source, destination)
    move_child(view, saved.uid, destination, source)

    posted = view |> render() |> form_params(selector)
    rows = posted["child_block"]["table_rows"]
    assert Enum.map(~w(0 1), &rows[&1]["sync_uid"]) == Enum.map(saved.table_rows, & &1.sync_uid)
    id = stored_draft(c, view)
    kill_live(view)

    view = open_copy(c, id, :default)
    assert has_element?(view, @notice, "Table row 1")
    [child] = Enum.flat_map(validate_and_save(view, c.article).entry_blocks, & &1.block.children)
    assert Enum.map(child.table_rows, &hd(&1.vars).image_id) == [c.first.id, c.second.id]
  end

  @tag state: :trashed
  test "reordering table rows after a move keeps the saved image of each row on recovery", c do
    {_roots, source, destination, saved} = containers(c, table_child(c))
    {view, _} = live_form(c.conn, "/admin/articles/update/#{c.article.id}", "article_form")
    selector = "#child_block_form-#{saved.uid}"
    await_selector(view, selector)

    change_first_image(view, selector, c.picked)
    move_child(view, saved.uid, source, destination)
    posted = view |> render() |> form_params(selector)
    assert get_in(posted, ~w(child_block table_rows 0 vars 0 image_id)) == to_string(c.picked.id)
    sort = ~w(child_block sort_table_row_ids)
    view |> element(selector) |> render_change(posted |> put_in(sort, ["1", "0"]) |> Map.put("_target", sort))
    id = stored_draft(c, view)
    kill_live(view)

    view = open_copy(c, id, :default)
    assert has_element?(view, @notice, "Table row 2")
    [child] = Enum.flat_map(validate_and_save(view, c.article).entry_blocks, & &1.block.children)
    assert Enum.map(child.table_rows, &hd(&1.vars).image_id) == [c.second.id, c.first.id]
  end

  @tag state: :trashed
  test "a child moved between containers keeps saved ref, variable and reordered table images", c do
    {roots, _, destination, saved} = containers(c, table_child(c))

    moved =
      saved
      |> Ecto.Changeset.change()
      |> BlockField.moved_child_changeset(c.current_user.id)
      |> Ops.block_diff_params()
      |> put_in(["refs", Access.at(0), "image_id"], c.picked.id)
      |> put_in(["vars", Access.at(0), "image_id"], c.picked.id)
      |> update_in(["table_rows"], &Enum.reverse/1)
      |> put_in(["table_rows", Access.all(), "vars", Access.at(0), "image_id"], c.picked.id)

    ops = moved_ops(roots, saved, destination, moved)
    copied = snapshot(c.current_user, roots, ops)
    view = restore(c, %{}, %{"blocks" => copied})
    assert has_element?(view, @notice, "Table row 1")

    [recaptured] = Enum.flat_map(shown_blocks(view), & &1["block"]["children"])
    expected = Enum.map(Enum.reverse(saved.table_rows), & &1.sync_uid)
    assert Enum.map(recaptured["table_rows"], & &1["sync_uid"]) == expected

    saved_roots = validate_and_save(view, c.article).entry_blocks
    [child] = Enum.flat_map(saved_roots, & &1.block.children)
    assert child.uid == saved.uid
    assert Enum.map(child.table_rows, & &1.sync_uid) == expected
    assert {hd(child.refs).image_id, hd(child.vars).image_id} == {c.first.id, c.second.id}
    assert Enum.map(child.table_rows, &hd(&1.vars).image_id) == [c.second.id, c.first.id]
  end

  defp album_child(c, images) do
    mod =
      Fixtures.module!(c.current_user, "Album", "{% ref refs.collection %}",
        refs: [Fixtures.ref("collection", %{type: "gallery", data: %{}})]
      )

    BlockField.build_block(mod.id, c.current_user.id, nil, Article.Blocks, :module)
    |> Params.snapshot()
    |> put_in(["refs", Access.at(0), "gallery"], %{
      "config_target" => "default",
      "gallery_objects" => for(image <- images, do: %{"image_id" => image.id})
    })
  end

  # The gallery is a new one there, whose pictures have no ids
  @tag state: :deleted
  test "a picture in a moved block has its saved image when the one it was given is gone", c do
    {roots, _, destination, saved} = containers(c, album_child(c, [c.first, c.second]))
    [one, two] = for object <- hd(saved.refs).gallery.gallery_objects, do: Brando.Galleries.GalleryObject.name(object)
    pictures = [%{"uid" => two, "image_id" => c.second.id}, %{"uid" => one, "image_id" => c.picked.id}]

    moved =
      saved
      |> Ecto.Changeset.change()
      |> BlockField.moved_child_changeset(c.current_user.id)
      |> Ops.block_diff_params()
      |> update_in(["refs", Access.at(0)], fn ref ->
        ref
        |> Map.delete("gallery_id")
        |> Map.put("gallery", %{"config_target" => "default", "gallery_objects" => pictures})
      end)

    ops = moved_ops(roots, saved, destination, moved)
    view = restore(c, %{}, %{"blocks" => snapshot(c.current_user, roots, ops)})
    assert has_element?(view, @notice, "Collection")
    [child] = Enum.flat_map(validate_and_save(view, c.article).entry_blocks, & &1.block.children)
    objects = hd(child.refs).gallery.gallery_objects
    assert Enum.map(objects, &{&1.uid, &1.image_id}) == [{two, c.second.id}, {one, c.first.id}]
  end

  @tag state: :deleted
  test "a moved gallery ref skips its deleted gallery when the copy holds just its id", c do
    {roots, _, destination, saved} = containers(c, album_child(c, [c.first]))
    gallery = hd(saved.refs).gallery

    moved =
      saved
      |> Ecto.Changeset.change()
      |> BlockField.moved_child_changeset(c.current_user.id)
      |> Ops.block_diff_params()

    ops = moved_ops(roots, saved, destination, moved)
    copied = snapshot(c.current_user, roots, ops)
    [copy] = Enum.flat_map(copied, & &1["block"]["children"])
    [ref] = copy["refs"]
    assert ref["gallery_id"] == gallery.id
    refute ref["gallery"]

    view = restore(%{c | picked: gallery}, %{}, %{"blocks" => copied})
    [recaptured] = Enum.flat_map(shown_blocks(view), & &1["block"]["children"])
    assert hd(recaptured["refs"])["gallery_id"] == nil
    assert has_element?(view, @notice, "Collection")
    [child] = Enum.flat_map(validate_and_save(view, c.article).entry_blocks, & &1.block.children)
    assert hd(child.refs).gallery_id == nil
  end

  # The store after a move and a change of everything the block holds
  defp moved_ops(roots, child, destination, params) do
    move = {:move_to_parent, child.uid, destination, 0}
    {:ok, ops} = roots |> Ops.from_entry_blocks() |> Ops.apply_op(move)
    {:ok, ops} = Ops.apply_op(ops, {:update, child.uid, params})
    ops
  end

  @tag state: :trashed
  test "a video ref keeps its video and saved cover when its new cover is trashed", c do
    mod =
      Fixtures.module!(c.current_user, "Film", "{% ref refs.trailer %}",
        refs: [Fixtures.ref("trailer", %{type: "video", data: %{}})]
      )

    video = Factory.insert(:video)

    block =
      BlockField.build_block(mod.id, c.current_user.id, nil, Article.Blocks, :module)
      |> Params.snapshot()
      |> put_in(["refs", Access.at(0), "video_id"], video.id)
      |> put_in(["refs", Access.at(0), "data", "data", "cover_image_id"], c.first.id)

    save_block(c, block)
    [row] = entry(c.article).entry_blocks

    copied =
      Params.snapshot(row)
      |> put_in(["block", "refs", Access.at(0), "data", "data", "cover_image_id"], c.picked.id)

    view = restore(c, %{}, %{"blocks" => [copied]})
    selector = "#entry_block_form-#{row.block.uid}"
    posted = view |> render() |> form_params(selector)
    assert get_in(posted, ~w(entry_block block refs 0 data data cover_image_id)) == to_string(c.first.id)
    assert has_element?(view, @notice, "Trailer › Image")
    [join] = validate_and_save(view, c.article).entry_blocks
    [ref] = join.block.refs
    assert {ref.video_id, ref.data.data.cover_image_id} == {video.id, c.first.id}
  end

  @tag state: :deleted
  test "an image deletion that removed its gallery object keeps both neighbours in the copied order", c do
    gallery = Repo.insert!(%Gallery{config_target: "default"})
    c.article |> Ecto.Changeset.change(photos_id: gallery.id) |> Repo.update!()

    [a, gone, b] =
      for {image, index} <- Enum.with_index([c.first, c.picked, c.second]) do
        Repo.insert!(%GalleryObject{gallery_id: gallery.id, sequence: index, image_id: image.id})
      end

    objects = Params.snapshot([b, gone, a])
    view = restore(c, %{"photos" => %{"id" => gallery.id, "gallery_objects" => objects}}, %{}, :media)
    assert is_nil(Repo.get(GalleryObject, gone.id))
    assert has_element?(view, @notice, "Photos › Item 2")
    assert map_size(params(view)["photos"]["gallery_objects"]) == 2

    saved = validate_and_save(view, c.article)
    assert Enum.map(saved.photos.gallery_objects, & &1.id) == [b.id, a.id]
  end

  @tag state: :trashed
  test "a saved selection the copy did not change stays in place without a warning", c do
    row = Repo.insert!(%ArticleItem{article_id: c.article.id, sequence: 0, cover_id: c.picked.id})
    view = restore(c, %{"items" => [Params.snapshot(row)]})
    refute has_element?(view, @notice)
    assert params(view)["items"]["0"]["cover_id"] == to_string(c.picked.id)
    assert hd(validate_and_save(view, c.article).items).cover_id == c.picked.id
  end

  @tag state: :deleted
  test "a nested block's gallery ref and table variable are checked before the block validates", c do
    user = c.current_user |> Ecto.Changeset.change(language: :no) |> Repo.update!()
    c = %{c | current_user: user, conn: log_in_user(Phoenix.ConnTest.build_conn(), user)}
    label = %{"en" => "Portrait", "no" => "Portrett"}

    template =
      Repo.insert!(%Brando.Content.TableTemplate{
        uid: Brando.Utils.generate_uid(),
        name: "Portraits",
        vars: [%Brando.Content.Var{type: :image, key: "face", label: label, sequence: 0}]
      })

    mod =
      Fixtures.module!(c.current_user, "Album", "{% ref refs.collection %}",
        refs: [Fixtures.ref("collection", %{type: "gallery", data: %{}})],
        table_template_id: template.id
      )

    child =
      BlockField.build_block(mod.id, c.current_user.id, nil, Article.Blocks, :module)
      |> Params.snapshot()
      |> put_in(["refs", Access.at(0), "gallery"], %{
        "config_target" => "default",
        "gallery_objects" => [%{"image_id" => c.picked.id}, %{"image_id" => c.first.id}]
      })
      |> put_in(
        ["refs", Access.at(0), "data", "data", "gallery_object_overrides"],
        for image <- [c.picked, c.first] do
          %{
            "object_type" => "image",
            "object_id" => to_string(image.id),
            "title" => "Caption",
            "use_default_title" => false
          }
        end
      )
      |> Map.put("table_rows", [
        %{"vars" => [%{"type" => "image", "key" => "face", "label" => label, "image_id" => c.picked.id}]}
      ])

    container = %{"uid" => Brando.Utils.generate_uid(), "type" => "container", "children" => [child]}
    view = restore(c, %{}, %{"blocks" => [%{"block" => container}]})
    selector = "#child_block_form-#{child["uid"]}"
    await_selector(view, selector)
    assert has_element?(view, @notice, "Collection › Galleri › Element 1")
    assert has_element?(view, @notice, "Tabellrad 1 › Portrett")
    form = Brando.TransformerForms.form_assigns(view, "article_form").form.source
    [restored] = Ecto.Changeset.get_field(form, :entry_blocks)
    [ref] = hd(restored.block.children).refs
    assert Enum.map(ref.data.data.gallery_object_overrides, & &1.object_id) == [to_string(c.first.id)]
    posted = view |> render() |> form_params(selector)
    assert get_in(posted, ~w(child_block table_rows 0 vars 0 image_id)) == ""
    assert get_in(posted, ~w(child_block refs 0 gallery gallery_objects 0 image_id)) == to_string(c.first.id)
    assert is_nil(get_in(posted, ~w(child_block refs 0 gallery gallery_objects 1)))

    path = ~w(child_block collapsed)
    view |> element(selector) |> render_change(posted |> put_in(path, "true") |> Map.put("_target", path))
    [join] = validate_and_save(view, c.article).entry_blocks
    [child] = join.block.children
    [object] = hd(child.refs).gallery.gallery_objects
    assert object.image_id == c.first.id
    [override] = hd(child.refs).data.data.gallery_object_overrides
    assert {override.object_id, override.title} == {to_string(c.first.id), "Caption"}
    assert hd(hd(child.table_rows).vars).image_id == nil
  end

  @tag state: :deleted
  test "a draft's row takes its other edits and leaves a video that is gone out", c do
    video = Factory.insert(:video)
    row = Repo.insert!(%ArticleItem{article_id: c.article.id, sequence: 0, clip_id: video.id})
    picked = Factory.insert(:video, remote_id: "replacement")
    {view, _} = live_form(c.conn, "/admin/articles/update/#{c.article.id}", "article_form")

    for {field, value} <- [{"clip_id", to_string(picked.id)}, {"label", "Kept"}] do
      path = ["article", "items", "0", field]
      params = view |> render() |> form_params(@form) |> put_in(path, value) |> Map.put("_target", path)
      view |> element(@form) |> render_change(params)
    end

    id = stored_draft(c, view)
    kill_live(view)
    view = open_copy(%{c | picked: picked}, id, :default)
    assert has_element?(view, @notice, "Items 1 › Clip")
    assert params(view)["items"]["0"]["clip_id"] == to_string(video.id)
    assert params(view)["items"]["0"]["label"] == "Kept"
    [saved] = validate_and_save(view, c.article).items
    assert {saved.id, saved.clip_id, saved.label} == {row.id, video.id, "Kept"}
  end

  defp save_block(c, block) do
    Article.Blocks.changeset(struct(Article.Blocks, entry_id: c.article.id), %{"block" => block}, c.current_user.id, true)
    |> Repo.insert!()
  end

  defp block(c, mod, ref, var) do
    BlockField.build_block(mod.id, c.current_user.id, nil, Article.Blocks, :module)
    |> Params.snapshot()
    |> put_in(["refs", Access.at(0), "image_id"], ref.id)
    |> put_in(["vars", Access.at(0), "image_id"], var.id)
  end

  defp block_images(view, uid) do
    await_selector(view, "#entry_block_form-#{uid}")
    params = view |> render() |> form_params("#entry_block_form-#{uid}")
    for name <- ~w(refs vars), do: get_in(params, ["entry_block", "block", name, "0", "image_id"])
  end
end

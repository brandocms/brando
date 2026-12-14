defmodule BrandoAdmin.RestoreNestedMediaTest do
  use Brando.LiveCase, async: true

  alias Brando.Blueprint.EntryQuery
  alias Brando.Drafts
  alias Brando.Drafts.Params
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleItem
  alias BrandoAdmin.Components.Form.BlockField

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
      items = params(view)["items"]
      assert items["0"]["cover_id"] == to_string(c.second.id)
      assert items["1"]["cover_id"] == ""
      assert items["2"]["cover_id"] == to_string(c.first.id)
      assert has_element?(view, ~s(#article_items_0_cover-media[data-asset-id="#{c.second.id}"]))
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

  test "the tab taking over a row takes its other edits but leaves its deleted video out", c do
    video = Factory.insert(:video)
    row = Repo.insert!(%ArticleItem{article_id: c.article.id, sequence: 0, clip_id: video.id})
    picked = Factory.insert(:video, remote_id: "replacement")

    [a, b] =
      for tab <- ~w(tab-a tab-b) do
        params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}

        {view, _} =
          c.conn |> put_connect_params(params) |> live_form("/admin/articles/update/#{c.article.id}", "article_form")

        view
      end

    main =
      params(a)
      |> put_in(~w(items 0 clip_id), to_string(picked.id))
      |> put_in(~w(items 0 label), "Handed over")

    Repo.delete!(picked)
    b |> element("button[phx-click=brando_tab_claim]") |> render_click()
    assert_push_event(a, "b:draft-release", %{}, 5000)

    a
    |> with_target(cid_of(a, "#article_form-el"))
    |> render_hook(
      "draft_capture",
      %{"main" => Plug.Conn.Query.encode(%{"article" => main}), "blocks" => %{}, "generation" => 1, "request_id" => 1}
    )

    await_selector(b, @notice)
    assert has_element?(b, @notice, "Items 1 › Clip")
    assert params(b)["items"]["0"]["clip_id"] == to_string(video.id)
    assert params(b)["items"]["0"]["label"] == "Handed over"
    b |> form(@form, article: %{title: "Recovered"}) |> render_change()
    [saved] = validate_and_save(b, c.article).items
    assert {saved.id, saved.clip_id, saved.label} == {row.id, video.id, "Handed over"}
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

defmodule Brando.Content.VideoRerenderTest do
  # Saved entries serve their blocks' stored HTML. A change to a video they show
  # (its quality, what Bunny has of it, its title) renders them again.
  use ExUnit.Case, async: true
  use Brando.ConnCase

  alias Brando.Cache.Freshness
  alias Brando.Cache.Query
  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.Blocks
  alias Brando.Content.RenderQueue
  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Pages.Fragment
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.SyncTest
  alias Brando.SyncTest.Article

  # A site's selection can be declared on a different module from the
  # entries it selects. Article has the video field of a testimonial.
  defmodule Testimonials do
    use Brando.Blueprint,
      application: "BrandoIntegration",
      domain: "Tests",
      schema: "Testimonials",
      singular: "testimonial",
      plural: "testimonials",
      gettext_module: Brando.Gettext

    datasources do
      datasource :chosen do
        type :selection
        list fn _, language, _ -> Brando.Content.list_identifiers([Article], %{language: language}) end

        get fn identifiers ->
          {:ok, Enum.map(identifiers, &testimonial(&1.entry_id))}
        end
      end
    end

    def testimonial(id) do
      {:ok, entry} = SyncTest.get_article(%{matches: %{id: id}, preload: [:clip], cache: true})
      entry
    end
  end

  setup do
    put_test_env(Brando.Videos.Uploaders.Bunny, cdn_hostname: "vz-1.b-cdn.net")
    user = Factory.insert(:random_user)

    video =
      Factory.insert(:video,
        creator: user,
        type: :bunny,
        status: :ready,
        meta: %{"bunny" => %{"video_guid" => "g-1", "has_mp4_fallback" => true, "available_resolutions" => "360p,720p"}}
      )

    {:ok, user: user, video: video}
  end

  defp block_with_ref(user, ref) do
    module =
      ProposalFixtures.module!(user, "Film #{System.unique_integer([:positive])}", ~s(<div>{% ref refs.clip %}</div>),
        refs: [ProposalFixtures.ref("clip", %{type: "video", data: %{}})]
      )

    block!(user, module, %{
      "refs" => [Map.merge(%{"uid" => Brando.Utils.generate_uid(), "name" => "clip", "sequence" => 0}, ref)]
    })
  end

  defp block!(user, module, attrs \\ %{}) do
    %Block{}
    |> Block.recursive_block_changeset(
      Map.merge(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "sequence" => 0,
          "creator_id" => user.id,
          "source" => to_string(Page.Blocks)
        },
        attrs
      ),
      user
    )
    |> Repo.insert!()
  end

  defp page!(user, block) do
    page = Factory.insert(:page, creator: user, uri: "film-#{System.unique_integer([:positive])}")
    Repo.insert!(struct(Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))
    {:ok, page} = Blocks.render_entry(Page, page.id)
    page
  end

  defp testimonial!(%{user: user, video: video}) do
    article =
      Repo.insert!(%Article{
        title: "Interview",
        slug: "interview-#{System.unique_integer([:positive])}",
        creator_id: user.id,
        status: :published,
        language: :en,
        clip_id: video.id
      })

    {:ok, identifier} = Brando.Content.create_identifier(Article, article)
    identifier
  end

  test "a selection reads the updated video from a cached testimonial for stored and fresh HTML", ctx do
    identifier = testimonial!(ctx)

    module =
      ProposalFixtures.module!(ctx.user, "Testimonials", "{% for item in entries %}{% video item.clip %}{% endfor %}",
        datasource: true,
        datasource_type: :selection,
        datasource_module: to_string(Testimonials),
        datasource_query: "chosen"
      )

    block = block!(ctx.user, module)
    Repo.insert!(%BlockIdentifier{block_id: block.id, identifier_id: identifier.id, sequence: 0})
    page = page!(ctx.user, block)
    assert page.rendered_blocks =~ "g-1/thumbnail.jpg"
    assert Testimonials.testimonial(identifier.entry_id).clip.meta == ctx.video.meta
    query = %{cache: true, preload: [:clip], filter: %{title: "Interview"}}
    assert {:ok, [before]} = SyncTest.list_articles(query)
    assert before.clip.meta == ctx.video.meta

    meta = put_in(ctx.video.meta, ["bunny", "thumbnail_url"], "thumbnail_new.jpg")

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} = Brando.Videos.update_video(ctx.video, %{meta: meta}, ctx.user)

      # The page may render first. The owner's render must not be what
      # clears either the single or the list that preloaded the old clip.
      assert Testimonials.testimonial(identifier.entry_id).clip.meta == meta
      assert {:ok, [updated]} = SyncTest.list_articles(query)
      assert updated.clip.meta == meta
      Oban.drain_queue(queue: :default)
    end)

    assert Repo.reload!(page).rendered_blocks =~ "g-1/thumbnail_new.jpg"
    assert {:ok, fresh} = Blocks.render_entry(Page, page.id)
    assert fresh.rendered_blocks =~ "g-1/thumbnail_new.jpg"
  end

  defp listing!(ctx) do
    module =
      ProposalFixtures.module!(ctx.user, "Interviews", "{% for item in entries %}{% video item.clip %}{% endfor %}",
        datasource: true,
        datasource_type: :list,
        datasource_module: to_string(Article),
        datasource_query: "interviews"
      )

    page!(ctx.user, block!(ctx.user, module))
  end

  defp ref_page!(ctx, data) do
    ref = %{"video_id" => ctx.video.id, "data" => %{"type" => "video", "data" => data}}
    page!(ctx.user, block_with_ref(ctx.user, ref))
  end

  test "a delivered thumbnail holds its ref and cached list pages for cleanup", ctx do
    cdn = %Brando.CDN.Config{enabled: true, keep_local_copy: false, media_url: "https://images.example.test"}
    put_test_env(Brando.Images, Keyword.put(Brando.config(Brando.Images), :cdn, cdn))
    image = Factory.insert(:image, path: "images/portrait.jpg", cdn: false)
    Repo.update!(Ecto.Changeset.change(ctx.video, thumbnail_id: image.id))
    identifier = testimonial!(ctx)
    pages = [ref_page!(ctx, %{}), listing!(ctx)]
    for page <- pages, do: assert(page.rendered_blocks =~ ~s( poster="/media/images/portrait.jpg"))

    Repo.update!(Ecto.Changeset.change(image, cdn: true))
    entries = Brando.Images.Rerender.entries([image.id])
    assert Enum.sort(Map.get(entries, Page, [])) == Enum.sort(Enum.map(pages, & &1.id))
    assert entries[Article] == [identifier.entry_id]

    Oban.Testing.with_testing_mode(:manual, fn ->
      jobs = Brando.Images.Rerender.queue([image.id], confirm: true)
      assert length(jobs) == 3
      for {:ok, job} <- jobs, do: assert(job.meta["brando_hold"] == ["brando_image_burst"])
      refute Brando.Content.RenderState.clear_for_cleanup?(entries)
      assert %{failure: 0} = Oban.drain_queue(queue: :default, with_scheduled: true)
      assert Brando.Content.RenderState.clear_for_cleanup?(entries)
    end)

    for page <- pages, do: assert(Repo.reload!(page).rendered_blocks =~ cdn.media_url <> "/media/images/portrait.jpg")
  end

  test "processing a block's own cover holds its page without changing the shared video", ctx do
    image = Factory.insert(:image, path: "images/override.jpg")
    page = ref_page!(ctx, %{"cover_image_id" => image.id})
    assert page.rendered_blocks =~ "images/override.jpg"
    processed = Repo.update!(Ecto.Changeset.change(image, path: "images/crop.jpg"))

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert [{:ok, job}] = Brando.Images.Rerender.after_processing(image, processed, hold: "crop")
      assert job.meta["brando_hold"] == ["crop"]
      assert RenderQueue.release("crop") == 1
      Oban.drain_queue(queue: :default)
    end)

    assert Repo.reload!(page).rendered_blocks =~ "images/crop.jpg"
    assert Repo.reload!(ctx.video).thumbnail_id == nil
  end

  defp global_video_page!(ctx, code \\ ~S|<.video src={Brando.Sites.global("en", "footer", "clip").video} />|) do
    module = Factory.insert(:module, type: :heex, code: code)
    page!(ctx.user, block!(ctx.user, module))
  end

  test "image delivery refreshes stored HEEx posters read through both global getters", ctx do
    preserve_cache(:globals)
    cdn = %Brando.CDN.Config{enabled: true, keep_local_copy: false, media_url: "https://images.example.test"}
    put_test_env(Brando.Images, Keyword.put(Brando.config(Brando.Images), :cdn, cdn))
    image = Factory.insert(:image, path: "images/footer.jpg", cdn: false)
    Repo.update!(Ecto.Changeset.change(ctx.video, thumbnail_id: image.id))
    vars = [%Var{key: "clip", type: :video, video_id: ctx.video.id}]
    Factory.insert(:global_set, key: "footer", language: :en, creator: ctx.user, vars: vars)
    Brando.Cache.Globals.set()

    pages = [
      global_video_page!(ctx),
      global_video_page!(ctx, ~S|<% clip = Brando.Sites.global "en", "footer", "clip" %><.video src={clip.video} />|),
      global_video_page!(
        ctx,
        ~S|<% {:ok, clip} = Brando.Sites.get_global("en", "footer", "clip") %><.video src={clip.video} />|
      )
    ]

    for page <- pages, do: assert(page.rendered_blocks =~ ~s(poster="/media/images/footer.jpg"))

    Oban.Testing.with_testing_mode(:manual, fn ->
      Repo.update!(Ecto.Changeset.change(image, cdn: true))
      jobs = Brando.Images.Rerender.queue([image.id], hold: "sizes")
      assert Enum.sort(for {:ok, job} <- jobs, do: job.args["entry_id"]) == Enum.sort(Enum.map(pages, & &1.id))
      for {:ok, job} <- jobs, do: assert(job.meta["brando_hold"] == ["sizes"])
      assert RenderQueue.release("sizes") == length(pages)
      assert %{failure: 0} = Oban.drain_queue(queue: :default)
    end)

    for page <- pages do
      assert Repo.reload!(page).rendered_blocks =~ ~s(poster="https://images.example.test/media/images/footer.jpg")
    end
  end

  test "a committed cover reaches cached globals, gallery videos and the pages reading globals", ctx do
    preserve_cache(:globals)
    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery_id: gallery.id, video_id: ctx.video.id)

    vars = [
      %Var{key: "clip", type: :video, video_id: ctx.video.id},
      %Var{key: "album", type: :gallery, gallery_id: gallery.id}
    ]

    Factory.insert(:global_set, key: "footer", language: :en, creator: ctx.user, vars: vars)
    Brando.Cache.Globals.set()
    page = global_video_page!(ctx)
    assert page.rendered_blocks =~ "g-1/thumbnail.jpg"
    image = Factory.insert(:image, path: "images/portrait.jpg")
    clip = fn -> Brando.Sites.global("en", "footer", "clip").video end

    Oban.Testing.with_testing_mode(:manual, fn ->
      Brando.Repo.transaction(fn ->
        assert {:ok, _} = Brando.Videos.update_video(ctx.video, %{thumbnail_id: image.id}, ctx.user)
        assert clip.().thumbnail_id == nil
      end)

      assert clip.().thumbnail_id == image.id
      [object] = Brando.Sites.global("en", "footer", "album").gallery.gallery_objects
      assert object.video.thumbnail.id == image.id
      assert [_] = all_enqueued(worker: Brando.Worker.EntryRenderer, args: %{entry_id: page.id})
      assert %{failure: 0} = Oban.drain_queue(queue: :default)
    end)

    assert Repo.reload!(page).rendered_blocks =~ ~s(poster="/media/images/portrait.jpg")
  end

  test "a global gallery cover follows the same image hold as other pages", ctx do
    preserve_cache(:globals)
    image = Factory.insert(:image, path: "images/first.jpg")
    Repo.update!(Ecto.Changeset.change(ctx.video, thumbnail_id: image.id))
    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery_id: gallery.id, video_id: ctx.video.id)
    vars = [%Var{key: "album", type: :gallery, gallery_id: gallery.id}]
    Factory.insert(:global_set, key: "footer", language: :en, creator: ctx.user, vars: vars)
    Brando.Cache.Globals.set()
    module = ProposalFixtures.module!(ctx.user, "Footer", "<div>{{ globals.footer.album }}</div>", [])
    page = page!(ctx.user, block!(ctx.user, module))

    thumbnail = fn ->
      [object] = Brando.Sites.global("en", "footer", "album").gallery.gallery_objects
      object.video.thumbnail.path
    end

    Repo.update!(Ecto.Changeset.change(image, path: "images/second.jpg"))

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert Brando.Images.Rerender.entries([image.id]) == %{Page => [page.id]}
      assert thumbnail.() == "images/first.jpg"
      assert [] == all_enqueued(worker: Brando.Worker.EntryRenderer)
      assert [{:ok, job}] = Brando.Images.Rerender.queue([image.id], hold: "sizes")
      assert job.meta["brando_hold"] == ["sizes"]
      assert thumbnail.() == "images/second.jpg"
    end)
  end

  # The list as rendering the page has cached it. A read that overlaps a write of
  # its schema, such as another test's, is left out of the cache: the next one
  # is stored.
  defp cached_interview(page) do
    query = %{cache: true, preload: [clip: :thumbnail], filter: %{title: "Interview"}}
    key = Query.hash_query({:list, Article.__schema__(:source), query})

    cached =
      Enum.find_value(0..20, fn renders ->
        if renders > 0, do: assert({:ok, _} = Blocks.render_entry(Page, page.id))
        Query.get(key)
      end)

    assert [old] = cached
    {key, old}
  end

  defp embed!(user, entry, fragment) do
    join = Module.concat(entry.__struct__, "Blocks")

    block =
      Repo.insert!(%Block{
        uid: Brando.Utils.generate_uid(),
        type: :fragment,
        source: join,
        creator_id: user.id,
        fragment_id: fragment.id
      })

    Repo.insert!(struct(join, entry_id: entry.id, block_id: block.id, sequence: 1))
    {:ok, entry} = Blocks.render_entry(entry.__struct__, entry.id)
    entry
  end

  defp posters(html), do: html |> Floki.parse_fragment!() |> Floki.attribute("video[data-video]", "poster")

  defp perform_render!(entry) do
    args = %{schema: entry.__struct__, entry_id: entry.id}
    assert [job] = all_enqueued(worker: Brando.Worker.EntryRenderer, args: args)
    assert {:ok, _} = Brando.Worker.EntryRenderer.perform(job)
    Repo.update!(Ecto.Changeset.change(job, state: "completed"))
    Repo.reload!(entry).rendered_blocks
  end

  test "nested fragment renders keep a cached listing fresh on another node", ctx do
    preserve_cache({Freshness, :tokens})
    testimonial!(ctx)
    page = listing!(ctx)
    {key, old} = cached_interview(page)

    inner = Factory.insert(:fragment, creator: ctx.user, key: "film", parent_key: "site")
    module = ProposalFixtures.module!(ctx.user, "Film", "{% video film %}", [])
    block = block!(ctx.user, module, %{"source" => to_string(Fragment.Blocks)})
    Repo.insert!(struct(Fragment.Blocks, entry_id: inner.id, block_id: block.id, sequence: 0))
    Repo.insert!(%Var{type: :video, key: "film", label: "Film", block_id: block.id, video_id: ctx.video.id})
    {:ok, inner} = Blocks.render_entry(Fragment, inner.id)
    outer = Factory.insert(:fragment, creator: ctx.user, key: "footer", parent_key: "site")
    outer = embed!(ctx.user, outer, inner)
    page = embed!(ctx.user, page, outer)
    assert [before, before] = posters(page.rendered_blocks)
    assert before =~ "g-1/thumbnail.jpg"
    image = Factory.insert(:image, path: "images/portrait.jpg")

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} = Brando.Videos.update_video(ctx.video, %{thumbnail_id: image.id}, ctx.user)
      assert posters(perform_render!(page)) == ["/media/images/portrait.jpg", before]
      assert perform_render!(inner) =~ "images/portrait.jpg"

      # An independent request has no batch token. The follow-up must
      # add it when it coalesces into this waiting job.
      assert [{:ok, waiting}] = RenderQueue.enqueue_map(%{Page => [page.id]})
      refute waiting.args["query_sources"][Article.__schema__(:source)]
      assert perform_render!(outer) =~ "images/portrait.jpg"

      # The follow-up page render lands on a node still awaiting CacheSync.
      Brando.Cache.del({Freshness, :tokens})
      Query.put(key, [old])
      assert posters(perform_render!(page)) == ["/media/images/portrait.jpg", "/media/images/portrait.jpg"]
    end)
  end

  test "a coalesced render on a node still caching the old testimonial uses the new cover", ctx do
    testimonial!(ctx)
    page = listing!(ctx)
    {key, old} = cached_interview(page)
    image = Factory.insert(:image, path: "images/portrait.jpg")

    Oban.Testing.with_testing_mode(:manual, fn ->
      RenderQueue.enqueue_map(%{Page => [page.id]})
      assert {:ok, _} = Brando.Videos.update_video(ctx.video, %{thumbnail_id: image.id}, ctx.user)
      assert [job] = all_enqueued(worker: Brando.Worker.EntryRenderer, args: %{schema: Page, entry_id: page.id})

      # Restore the other node's cache before its delayed eviction arrives.
      Query.put(key, [old])
      assert {:ok, _} = Brando.Worker.EntryRenderer.perform(job)
      assert Repo.reload!(page).rendered_blocks =~ "images/portrait.jpg"
    end)
  end

  test "a cached list datasource shows a new Brando thumbnail without a selection", ctx do
    testimonial!(ctx)

    page = listing!(ctx)
    assert page.rendered_blocks =~ "g-1/thumbnail.jpg"

    cover = Factory.insert(:image, path: "images/portrait.jpg")
    assert {:ok, _} = Brando.Videos.update_video(ctx.video, %{thumbnail_id: cover.id}, ctx.user)
    assert Repo.reload!(page).rendered_blocks =~ ~s( poster="/media/images/portrait.jpg")
  end

  test "a replacement's thumbnail leaves the old asset and its translation alone", ctx do
    old = Factory.insert(:video, type: :bunny, meta: %{"bunny" => %{"video_guid" => "previous"}})
    source = testimonial!(%{ctx | video: old})

    {:ok, alternate} =
      SyncTest.create_article(
        %{title: "Intervju", slug: "intervju", status: "published", language: "no", clip_id: old.id},
        ctx.user
      )

    Article.Alternate.add(source.entry_id, alternate.id)
    source = Repo.get!(Article, source.entry_id)
    Repo.update!(Ecto.Changeset.change(source, clip_id: ctx.video.id))
    cover = Factory.insert(:image, path: "images/new.jpg")

    assert {:ok, _} = Brando.Videos.update_video(ctx.video, %{thumbnail_id: cover.id}, ctx.user)
    assert Repo.reload!(alternate).clip_id == old.id
    assert Repo.reload!(old).meta == old.meta
    assert Repo.reload!(old).thumbnail_id == old.thumbnail_id
  end

  test "page and table variables, including galleries, queue each live owner once", ctx do
    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery_id: gallery.id, video_id: ctx.video.id)
    module = ProposalFixtures.module!(ctx.user, "Clips", "<p>Clips</p>", [])
    block = block!(ctx.user, module)
    table = page!(ctx.user, block)
    row = Repo.insert!(%Brando.Content.TableRow{block_id: block.id})
    direct = Factory.insert(:page, creator: ctx.user, uri: "clip-#{ctx.video.id}")
    album = Factory.insert(:page, creator: ctx.user, uri: "gallery-#{ctx.video.id}")

    removed =
      Factory.insert(:page, creator: ctx.user, uri: "removed-#{ctx.video.id}", deleted_at: DateTime.utc_now(:second))

    for page <- [direct, removed] do
      Repo.insert!(%Var{type: :video, key: "film", label: "Film", page_id: page.id, video_id: ctx.video.id})
    end

    Repo.insert!(%Var{type: :video, key: "film", label: "Film", table_row_id: row.id, video_id: ctx.video.id})
    Repo.insert!(%Var{type: :gallery, key: "album", label: "Album", table_row_id: row.id, gallery_id: gallery.id})
    Repo.insert!(%Var{type: :gallery, key: "album", label: "Album", page_id: album.id, gallery_id: gallery.id})

    Oban.Testing.with_testing_mode(:manual, fn ->
      jobs = Blocks.render_entries_with_video_id(ctx.video.id)
      assert Enum.sort(for {:ok, job} <- jobs, do: job.args["entry_id"]) == Enum.sort([table.id, direct.id, album.id])
    end)
  end

  test "a link variable's get_entry sees a new Brando cover on the testimonial", ctx do
    identifier = testimonial!(ctx)

    module =
      ProposalFixtures.module!(ctx.user, "Interview", "{% assign t = card.identifier | get_entry %}{% video t.clip %}",
        vars: [%{type: :link, key: "card", label: "Card", link_type: :identifier, creator_id: ctx.user.id}]
      )

    block = block!(ctx.user, module)

    Repo.insert!(%Var{
      type: :link,
      key: "card",
      label: "Card",
      link_type: :identifier,
      identifier_id: identifier.id,
      block_id: block.id,
      creator_id: ctx.user.id
    })

    page = page!(ctx.user, block)
    assert page.rendered_blocks =~ "g-1/thumbnail.jpg"

    cover = Factory.insert(:image, path: "images/interview.jpg")
    assert {:ok, _} = Brando.Videos.update_video(ctx.video, %{thumbnail_id: cover.id}, ctx.user)
    assert Repo.reload!(page).rendered_blocks =~ ~s(poster="/media/images/interview.jpg")
  end

  test "a saved page showing the video in a ref renders it again when the video changes", ctx do
    page = Factory.insert(:page, creator: ctx.user, uri: "film-#{System.unique_integer([:positive])}")

    block =
      block_with_ref(ctx.user, %{"video_id" => ctx.video.id, "data" => %{"type" => "video", "data" => %{}}})

    Repo.insert!(struct(Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))
    {:ok, page} = Blocks.render_entry(Page, page.id)
    assert page.rendered_blocks =~ "/play_720p.mp4"

    {:ok, _video} = Brando.Videos.update_video(ctx.video, %{quality: :hls}, ctx.user)

    assert Repo.reload!(page).rendered_blocks =~ "/playlist.m3u8"
  end

  test "blocks show a video through a ref, a var, or a gallery in a ref", ctx do
    in_ref = block_with_ref(ctx.user, %{"video_id" => ctx.video.id, "data" => %{"type" => "video", "data" => %{}}})

    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery: gallery, gallery_id: gallery.id, video: ctx.video, video_id: ctx.video.id)

    in_gallery =
      block_with_ref(ctx.user, %{"gallery_id" => gallery.id, "data" => %{"type" => "gallery", "data" => %{}}})

    in_var = block_with_ref(ctx.user, %{"data" => %{"type" => "video", "data" => %{}}})

    Repo.insert!(%Brando.Content.Var{
      type: :video,
      key: "film",
      label: "Film",
      block_id: in_var.id,
      video_id: ctx.video.id
    })

    elsewhere = block_with_ref(ctx.user, %{"data" => %{"type" => "video", "data" => %{}}})

    ids = Blocks.list_block_ids_using_video(ctx.video.id)
    assert Enum.sort(ids) == Enum.sort([in_ref.id, in_gallery.id, in_var.id])
    refute elsewhere.id in ids
  end
end

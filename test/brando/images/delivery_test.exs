defmodule Brando.Images.DeliveryTest do
  # Not async: replaces the ExAws HTTP transport application-wide.
  use Brando.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest, only: [assert_push_event: 3, element: 2, render: 1, render_change: 2]

  alias Brando.CDN.Client
  alias Brando.Content.Blocks
  alias Brando.Content.RenderState
  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Images
  alias Brando.Images.Delivery
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.Repo
  alias Brando.Worker.ImageDeliveryMaintenance, as: Maintenance

  require Brando.Test

  setup do
    aws = Application.get_all_env(:ex_aws)
    {:ok, store} = Agent.start_link(fn -> %{} end)
    Application.delete_env(:ex_aws, :http_client)
    Application.put_env(:ex_aws, :retries, max_attempts: 1)

    Application.put_env(:ex_aws, :req_opts,
      plug: fn conn ->
        {:ok, bytes, conn} = Plug.Conn.read_body(conn)
        key = String.trim_leading(conn.request_path, "/bucket/")
        Agent.update(store, &Map.put(&1, key, {bytes, Map.new(conn.req_headers)}))
        Plug.Conn.send_resp(conn, 200, "")
      end
    )

    cfg = %{
      Brando.Type.ImageConfig.default_config()
      | srcset: %{default: [{"small", "80w"}, {"large", "128w"}]},
        sizes: %{"small" => %{"size" => "80"}, "large" => %{"size" => "128"}},
        formats: [:original, :webp, :avif]
    }

    cdn = %Brando.CDN.Config{
      enabled: true,
      versioned: true,
      bucket: "bucket",
      media_url: "https://images.example.test",
      s3: %Brando.CDN.S3Config{
        access_key_id: "K",
        secret_access_key: "S",
        host: "ams3.digitaloceanspaces.com",
        region: "ams3"
      }
    }

    put_test_env(
      Images,
      Keyword.merge(Brando.config(Images), default_config: cfg, cdn: cdn, processor_module: Images.Processor.Vix)
    )

    on_exit(fn ->
      for {key, _} <- Application.get_all_env(:ex_aws), do: Application.delete_env(:ex_aws, key)
      for {key, value} <- aws, do: Application.put_env(:ex_aws, key, value)
    end)

    stub_edge(store)
    {:ok, cfg: cfg, store: store, cdn: cdn}
  end

  defp stub_edge(store) do
    put_test_env(:image_cdn_probe_opts,
      plug: fn conn ->
        assert conn.host == "images.example.test"
        assert conn.method == "HEAD"
        key = String.trim_leading(conn.request_path, "/")
        {_, headers} = Agent.get(store, &Map.fetch!(&1, key))

        conn
        |> Plug.Conn.put_resp_header("content-type", headers["content-type"])
        |> Plug.Conn.send_resp(if(headers["x-amz-acl"] == "private", do: 403, else: 200), "")
      end
    )
  end

  defp stub_origin(store) do
    bucket = Agent.get(store, & &1)

    Mox.stub(Client.Mock, :get_object, fn "bucket", key, _ ->
      {body, _} = Map.fetch!(bucket, key)
      {:ok, %{body: body}}
    end)

    Mox.stub(Client.Mock, :head_object, fn "bucket", key, _ ->
      assert Map.has_key?(bucket, key)
      {:ok, %{}}
    end)
  end

  defp upload(cfg) do
    meta = %{path: "test/fixtures/sample.jpg", config_target: "default"}
    entry = %{client_name: "Readable.jpg", client_type: "image/jpeg", client_size: File.stat!(meta.path).size}
    {:ok, image} = Brando.Uploads.store_upload(meta, entry, cfg, :system)
    on_exit(fn -> File.rm_rf(Images.Utils.media_path(Path.dirname(image.path))) end)
    image
  end

  defp generate(image) do
    {:ok, _} = Images.Processing.queue_processing(image, :system)
    assert %{success: 1, failure: 0} = Oban.drain_queue(with_safety: false, queue: :image_processing)
    pending_image(image)
  end

  defp pending_image(image) do
    pending = Repo.get!(Images.Image, image.id)
    generation = pending.delivery["pending"]["generation"]
    on_exit(fn -> File.rm_rf(Images.Utils.media_path("brando-images/default/#{generation}")) end)
    pending
  end

  test "Vix through ExAws and Req publishes a private original and all six immutable variants", %{cfg: cfg, store: store} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      first = upload(cfg)
      refute first.path == upload(cfg).path
      assert {:error, :versioned_image} = Brando.CDN.upload_image_files(first, cfg, :system)
      pending = generate(first)
      refute pending.cdn
      assert %{success: 1, failure: 0} = Oban.drain_queue(with_safety: false, queue: :image_delivery)
      saved = Repo.get!(Images.Image, first.id)
      assert saved.cdn
      assert saved.delivery["state"] == "delivered"
      objects = Agent.get(store, & &1)
      assert map_size(objects) == 7

      assert {source, %{"x-amz-acl" => "private", "cache-control" => "private, no-store"}} =
               objects[Delivery.original_key(saved)]

      assert source == File.read!("test/fixtures/sample.jpg")

      for key <- saved.delivery["active"]["keys"] do
        assert {bytes, headers} = Map.fetch!(objects, key)
        assert byte_size(bytes) > 0
        assert headers["x-amz-acl"] == "public-read"
        assert headers["content-type"] == MIME.from_path(key)
        assert headers["cache-control"] == "public, max-age=31536000, immutable"
      end

      assert Brando.Utils.img_url(saved, :original) == "https://images.example.test/media/" <> saved.sizes["large"]
      assert Brando.JSONLD.Schema.ImageObject.build(saved).url == Brando.Utils.img_url(saved, :largest)
      assert Images.URL.editor_url(saved) == "/admin/api/content/image/#{first.id}/original"

      assert Brando.Utils.img_url(saved, :small, cache: "new") ==
               "https://images.example.test/media/" <> saved.sizes["small"] <> "?new"

      html =
        Brando.HTML.Images.picture(%{
          src: saved,
          opts: [key: :small, prefix: "/media", srcset: [{"small", "80w"}, {"large", "128w"}]],
          __changed__: nil
        })
        |> Phoenix.LiveViewTest.rendered_to_string()

      refute html =~ "brando-private"
      for key <- saved.delivery["active"]["keys"], do: assert(html =~ "https://images.example.test/" <> key)

      meta =
        Brando.Meta.HTML.put_record_meta(
          Plug.Test.conn(:get, "/"),
          %{cover: saved, title: "Page", meta_description: "Description"},
          img_field_size: "large"
        )

      assert Brando.Meta.HTML.get_meta(meta, "og:image") == Brando.Utils.img_url(saved, :large)

      new = generate(saved)
      assert new.sizes == saved.sizes
      assert new.cdn
      refute new.delivery["pending"]["sizes"] == saved.sizes
      assert %{success: 1} = Oban.drain_queue(with_safety: false, queue: :image_delivery)
      assert Repo.get!(Images.Image, first.id).sizes == new.delivery["pending"]["sizes"]
    end)
  end

  test "an unavailable size, an HTML response, a redirect or an exposed source stops activation", %{
    cfg: cfg,
    store: store
  } do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(with_safety: false, queue: :image_delivery)
      saved = Repo.get!(Images.Image, image.id)
      candidate = generate(saved)
      pending = candidate.delivery["pending"]

      for {status, type} <- [{503, "image/avif"}, {200, "text/html"}, {302, "image/avif"}] do
        put_test_env(:image_cdn_probe_opts,
          plug: fn conn ->
            cond do
              conn.request_path =~ "/private/" -> Plug.Conn.send_resp(conn, 403, "")
              conn.request_path =~ ".avif" -> edge_response(conn, status, type)
              true -> edge_response(conn, 200, "image/jpeg")
            end
          end
        )

        assert {:error, :edge_unavailable} = Delivery.deliver(candidate, pending["generation"], :system, %{})
        assert Repo.get!(Images.Image, image.id).delivery["active"] == saved.delivery["active"]
      end

      put_test_env(:image_cdn_probe_opts, plug: &edge_response(&1, 200, "image/jpeg"))
      assert [job] = all_enqueued(worker: Brando.Worker.ImageUploader)
      assert {:error, :source_public} = Brando.Worker.ImageUploader.perform(%{job | attempt: job.max_attempts})
      assert Repo.get!(Images.Image, image.id).sizes == saved.sizes
      assert Maintenance.inventory().failures == [{image.id, "source_public"}]
      assert [] == all_enqueued(worker: Brando.Worker.EntryRenderer)
      stub_edge(store)
      assert %{success: 1} = Oban.drain_queue(with_safety: false, queue: :image_delivery)
      assert Repo.get!(Images.Image, image.id).sizes == pending["sizes"]
      assert Maintenance.inventory().failures == []
    end)
  end

  defp edge_response(conn, status, type) do
    conn |> Plug.Conn.put_resp_header("content-type", type) |> Plug.Conn.send_resp(status, "")
  end

  @tag :capture_log
  test "cleanup keeps local files after job pruning and while the previous HTML still needs them", %{
    cfg: cfg,
    cdn: cdn,
    store: store
  } do
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | keep_local_copy: false}))

    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      path = image.sizes["large"]
      local = Images.Utils.media_path(path)
      user = Factory.insert(:random_user)
      page = Factory.insert(:page, creator: user)
      template = ProposalFixtures.module!(user, "Photo", ~s(<img src="/media/#{path}">), [])
      ProposalFixtures.root_block!(%{work: page, user: user}, :module, template, 0)
      Repo.insert!(%Var{page_id: page.id, type: :image, key: "hero", label: "Hero", image_id: image.id})
      assert {:ok, first} = Blocks.render_entry(Page, page.id)
      assert first.rendered_blocks =~ "/media/" <> path
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      stub_origin(store)
      entries = %{Page => [page.id]}
      refute RenderState.clear_for_cleanup?(entries)
      template_query = from m in Brando.Content.Module, where: m.id == ^template.id
      Repo.update_all(template_query, set: [code: " "])
      Oban.drain_queue(queue: :default, with_scheduled: true, with_safety: false)

      assert {1, _} =
               Repo.delete_all(
                 from j in Oban.Job, where: j.worker == "Brando.Worker.EntryRenderer" and j.state == "cancelled"
               )

      assert %{snoozed: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
      assert File.regular?(local)
      assert [waiting] = all_enqueued(worker: Brando.Worker.ImageLocalCleanup)
      assert :ok = Brando.Worker.ImageLocalCleanup.perform(%{waiting | meta: %{"snoozed" => 6}})
      assert Repo.get!(Page, page.id).rendered_blocks == first.rendered_blocks
      refute RenderState.clear_for_cleanup?(entries)

      code = ~s(<img src="#{cdn.media_url}/media/#{path}">)
      Repo.update_all(template_query, set: [code: code])
      assert %{rows: [rejected]} = RenderState.list()
      assert {:ok, _} = RenderState.act("retry", rejected.token, :system)
      assert %{success: 1} = Oban.drain_queue(queue: :default, with_safety: false)
      assert RenderState.clear_for_cleanup?(entries)
      assert %{snoozed: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
      assert File.regular?(local)

      Repo.update_all(template_query, set: [code: "<div>#{code}</div>"])
      assert {:ok, _} = Blocks.render_entry(Page, page.id)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
      refute File.exists?(local)
    end)
  end

  test "an obsolete worker cannot publish and a missing alternate preserves the active set", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(with_safety: false, queue: :image_delivery)
      saved = Repo.get!(Images.Image, image.id)
      old = generate(saved)
      new = generate(old)
      assert :superseded == Delivery.deliver(old, old.delivery["pending"]["generation"], :system, %{})
      "media/" <> path = List.last(new.delivery["pending"]["keys"])
      File.rm!(Images.Utils.media_path(path))
      assert {:error, :enoent} = Delivery.deliver(new, new.delivery["pending"]["generation"], :system, %{})
      assert Repo.get!(Images.Image, image.id).sizes == saved.sizes
      refute Map.has_key?(Images.Image.changeset(image, %{delivery: %{"state" => "forged"}}, :system).changes, :delivery)
    end)
  end

  test "direct uploads are privately staged, validated, copied, then removed", %{cdn: cdn} do
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | direct: true, direct_acl: "public-read"}))
    body = File.read!("test/fixtures/sample.jpg")

    {:ok, upload} =
      Brando.Uploads.Direct.presign(:image, "default", %{name: "Photo.jpg", type: "image/jpeg", size: byte_size(body)})

    assert upload.key =~ "brando-staging/default/"
    refute upload.upload_headers["x-amz-acl"]
    key = upload.key

    Mox.expect(Client.Mock, :head_object, fn "bucket", ^key, _ ->
      {:ok, %{headers: [{"content-length", to_string(byte_size(body))}, {"content-type", "image/jpeg"}]}}
    end)

    Mox.expect(Client.Mock, :get_object, fn "bucket", ^key, _ -> {:ok, %{body: body}} end)
    Mox.expect(Client.Mock, :delete_object, fn "bucket", ^key, _ -> {:ok, %{}} end)
    {:ok, image} = Oban.Testing.with_testing_mode(:manual, fn -> Brando.Uploads.Direct.complete(upload.ref) end)
    assert image.path =~ "brando-private/default/"
    refute image.path == key
    assert {:ok, ^body} = Images.read_original(image)
    File.rm_rf!(Images.Utils.media_path(Path.dirname(image.path)))
    Mox.verify!()
  end

  test "an editor upload overtakes a sync in both queues and the sync finishes", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      images = [upload(cfg), upload(cfg)]
      assert {:ok, _} = Maintenance.start("sync", :system)
      assert %{success: 3} = Oban.drain_queue(queue: :image_delivery, with_safety: false, with_recursion: true)

      # Leave one older job waiting at each stage.
      drain_one(:image_processing)
      {[second], [first]} = Enum.split_with(images, &Images.Processing.processing_queued?/1)
      pending_image(first)
      {:ok, verify} = Maintenance.start("verify", :system)
      editor = upload(cfg)
      {:ok, _} = Images.Processing.queue_processing(editor, :system, [], silent: true)
      drain_one(:image_processing)
      assert Images.Processing.processing_queued?(second)
      pending_image(editor)

      drain_one(:image_delivery)
      assert Repo.get!(Images.Image, editor.id).cdn
      refute Repo.get!(Images.Image, first.id).cdn
      assert Repo.get!(Oban.Job, verify.id).state == "available"

      drain_one(:image_processing)
      pending_image(second)
      assert %{success: 3, failure: 0} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      assert Repo.get!(Images.Image, first.id).cdn
      assert Repo.get!(Images.Image, second.id).cdn
    end)
  end

  defp drain_one(queue) do
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: queue, with_limit: 1, with_safety: false)
  end

  test "repair leaves an editor's pending delivery alone and picks it up if interrupted", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = generate(upload(cfg))
      args = %{"action" => "repair", "image_id" => image.id}
      assert :ok = Maintenance.perform(%Oban.Job{args: args})
      refute Images.Processing.processing_queued?(image)

      id = Repo.one!(from j in Oban.Job, where: j.queue == "image_delivery", select: j.id)
      :ok = Oban.cancel_job(id)
      assert :ok = Maintenance.perform(%Oban.Job{args: args})
      assert Images.Processing.processing_queued?(image)
    end)
  end

  test "a resize superseding an editor's pending generation keeps delivery priority", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      pending = generate(upload(cfg))
      run = Ecto.UUID.generate()
      assert 1 = Images.SizeRun.queue([pending], :system, run: run)
      drain_one(:image_processing)
      replacement = pending_image(pending)
      refute replacement.delivery["pending"]["generation"] == pending.delivery["pending"]["generation"]
      assert Brando.CDN.pending_upload_priority(replacement) == 0
      assert %{success: 2} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, pending.id)
      assert saved.delivery["active"]["generation"] == replacement.delivery["pending"]["generation"]
    end)
  end

  @tag :capture_log
  test "old local rendering survives an orphan scan after a second generation", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      path = image.sizes["large"]
      local = Images.Utils.media_path(path)
      user = Factory.insert(:random_user)
      page = Factory.insert(:page, creator: user)
      template = ProposalFixtures.module!(user, "Photo", ~s(<img src="/media/#{path}">), [])
      ProposalFixtures.root_block!(%{work: page, user: user}, :module, template, 0)
      Repo.insert!(%Var{page_id: page.id, type: :image, key: "hero", label: "Hero", image_id: image.id})
      assert {:ok, first} = Blocks.render_entry(Page, page.id)
      assert first.rendered_blocks =~ "/media/" <> path
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      Repo.update_all(from(m in Brando.Content.Module, where: m.id == ^template.id), set: [code: " "])
      Oban.drain_queue(queue: :default, with_scheduled: true, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      generate(saved)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      Oban.drain_queue(queue: :default, with_scheduled: true, with_safety: false)
      refute Repo.get!(Images.Image, image.id).sizes["large"] == path
      assert Repo.get!(Page, page.id).rendered_blocks == first.rendered_blocks
      assert %{rows: [%{failure: %{"kind" => "empty"}}]} = RenderState.list()
      File.touch!(local, System.os_time(:second) - 90_000)
      assert {:ok, result} = Brando.Media.OrphanCleanup.run(nil, dry_run: true)
      refute path in result.deleted
    end)
  end

  test "keyword config renders a URL that still works after cleanup", %{cfg: cfg, cdn: cdn, store: store} do
    opts = Map.to_list(Map.from_struct(%{cdn | keep_local_copy: false}))
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, opts))

    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      stub_origin(store)
      saved = Repo.get!(Images.Image, image.id)
      assert saved.cdn
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
      refute File.exists?(Images.Utils.media_path(saved.sizes["large"]))
      assert Brando.Utils.img_url(saved, :large, prefix: "/media") == cdn.media_url <> "/media/" <> saved.sizes["large"]
    end)
  end

  test "cleanup racing a restore cannot leave a broken successful restore", %{cfg: cfg, cdn: cdn, store: store} do
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | keep_local_copy: false}))

    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      stub_origin(store)
      bucket = Agent.get(store, & &1)
      first = hd(saved.delivery["active"]["keys"])

      Mox.stub(Client.Mock, :get_object, fn "bucket", key, _ ->
        if key == first do
          assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
          refute File.exists?(Images.Utils.media_path(saved.path))
        end

        {body, _} = Map.fetch!(bucket, key)
        {:ok, %{body: body}}
      end)

      job = %Oban.Job{args: %{"image_id" => image.id, "action" => "restore"}}
      assert :ok = Maintenance.perform(job)
      assert Repo.get!(Images.Image, image.id).delivery["restored"] == true
      assert File.regular?(Images.Utils.media_path(saved.path))
    end)
  end

  test "a failed or superseded restore installs none of its downloads", %{cfg: cfg, cdn: cdn, store: store} do
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | keep_local_copy: false}))

    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      stub_origin(store)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
      last = List.last(saved.delivery["active"]["keys"])
      bucket = Agent.get(store, & &1)

      Mox.stub(Client.Mock, :get_object, fn "bucket", key, _ ->
        if key == last, do: {:error, :unavailable}, else: {:ok, %{body: elem(Map.fetch!(bucket, key), 0)}}
      end)

      assert {:error, _} = Images.DeliveryCheck.restore(saved, %{cfg | cdn: cdn})
      refute File.exists?(Images.Utils.media_path(saved.path))
      refute File.exists?(Images.Utils.media_path(saved.sizes["large"]))
      refute Repo.get!(Images.Image, saved.id).delivery["restored"]

      stub_origin(store)
      assert :ok = Delivery.record(saved, %{"state" => "pending"})
      assert :superseded = Images.DeliveryCheck.restore(saved, %{cfg | cdn: cdn})
      refute File.exists?(Images.Utils.media_path(saved.path))
      refute Repo.get!(Images.Image, saved.id).delivery["restored"]
      assert [] == Path.wildcard(Images.Utils.media_path("brando-private/restore-*"))
    end)
  end

  test "a page first saved after delivery needs no publication marker for cleanup", %{cfg: cfg, cdn: cdn, store: store} do
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | keep_local_copy: false}))

    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      stub_origin(store)
      user = Factory.insert(:random_user)
      page = Factory.insert(:page, creator: user)
      code = ~s(<img src="#{Brando.Utils.img_url(saved, :large, prefix: "/media")}">)
      template = ProposalFixtures.module!(user, "Photo", code, [])
      ProposalFixtures.root_block!(%{work: page, user: user}, :module, template, 0)
      Repo.insert!(%Var{page_id: page.id, type: :image, key: "hero", label: "Hero", image_id: image.id})
      assert {:ok, first} = Blocks.render_entry(Page, page.id)
      assert first.rendered_blocks =~ cdn.media_url
      assert %{Page => [page_id]} = Images.Rerender.entries([image.id])
      assert page_id == page.id
      assert is_nil(RenderState.before_load(Page, page.id))
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
      refute File.exists?(Images.Utils.media_path(saved.sizes["large"]))
    end)
  end

  test "sync, verification, checked cleanup and restore all use the same objects", %{cfg: cfg, store: store} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg)
      assert Maintenance.inventory().local >= 1
      assert {:ok, _} = Maintenance.start("sync", :system)
      assert %{success: 2} = Oban.drain_queue(queue: :image_delivery, with_safety: false, with_recursion: true)
      assert %{success: 1} = Oban.drain_queue(queue: :image_processing, with_safety: false)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      generation = saved.delivery["active"]["generation"]
      on_exit(fn -> File.rm_rf(Images.Utils.media_path("brando-images/default/#{generation}")) end)
      stub_origin(store)

      {:ok, _} = Maintenance.start("verify", :system)
      assert %{success: 2} = Oban.drain_queue(queue: :image_delivery, with_safety: false, with_recursion: true)
      assert Maintenance.inventory().verified == 1
      {:ok, config} = Images.get_config_for(saved)
      cdn = Images.effective_cdn(config)
      put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | keep_local_copy: false}))
      Brando.Worker.ImageLocalCleanup.schedule(saved)
      assert %{success: 0} = Oban.drain_queue(queue: :image_delivery)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false, with_scheduled: true)
      refute File.exists?(Images.Utils.media_path(saved.path))
      assert {:ok, bytes} = Images.read_original(saved)
      assert bytes == File.read!("test/fixtures/sample.jpg")
      assert {:ok, duplicate} = Images.duplicate_image(saved.id, :system)
      refute duplicate.cdn
      assert File.read!(Images.Utils.media_path(duplicate.path)) == bytes
      File.rm_rf!(Images.Utils.media_path(Path.dirname(duplicate.path)))
      {:ok, _} = Maintenance.start("restore", :system)
      assert %{success: 3} = Oban.drain_queue(queue: :image_delivery, with_safety: false, with_recursion: true)
      assert File.read!(Images.Utils.media_path(saved.path)) == bytes
      for path <- Map.values(saved.sizes), do: assert(File.regular?(Images.Utils.media_path(path)))
    end)
  end

  test "a crop keeps the published sizes until the new generation is complete", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery)
      before = Repo.get!(Images.Image, image.id)
      binary = File.read!("test/fixtures/sample.jpg") <> "edit"
      assert {:ok, edit} = Images.Crop.save_replace(before, binary, %{x: 55, y: 45}, :system)
      on_exit(fn -> File.rm_rf(Images.Utils.media_path(Path.dirname(edit.path))) end)
      refute edit.path == before.path
      assert edit.sizes == before.sizes
      assert edit.content_hash == Delivery.hash(binary)
      assert %{success: 1} = Oban.drain_queue(queue: :image_processing, with_safety: false)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      generation = saved.delivery["active"]["generation"]
      on_exit(fn -> File.rm_rf(Images.Utils.media_path("brando-images/default/#{generation}")) end)
      assert Delivery.original_key(saved) != Delivery.original_key(before)
      assert Delivery.original_key(before) in saved.delivery["originals"]
      assert saved.sizes != before.sizes
    end)
  end

  test "the private source cannot be read through the media plug, the editor reads authenticated bytes", %{cfg: cfg} do
    image = upload(cfg)
    result = Plug.Test.conn(:get, "/media/" <> image.path) |> Brando.Plug.Media.call(Brando.Plug.Media.init(at: "/media"))
    assert result.status == 404
    user = Factory.insert(:random_user, role: :superuser)
    conn = Plug.Test.conn(:get, Images.URL.editor_url(image)) |> Plug.Conn.assign(:current_user, user)
    result = BrandoAdmin.API.Content.Upload.ImageController.original(conn, %{"id" => to_string(image.id)})
    assert result.status == 200
    assert result.resp_body == File.read!("test/fixtures/sample.jpg")
    assert Plug.Conn.get_resp_header(result, "cache-control") == ["private, no-store"]
    assert Plug.Conn.get_resp_header(result, "content-security-policy") == ["sandbox"]
  end

  test "ten replacements in an open page form finish CDN delivery without queuing a render before save", %{
    conn: conn,
    cfg: cfg
  } do
    {conn, user} = Brando.Test.log_in_as(conn)
    page = Factory.insert(:page, creator: user)
    original = Factory.insert(:image, creator: user, status: :processed)

    vars =
      for i <- 0..9 do
        Repo.insert!(%Var{
          page_id: page.id,
          type: :image,
          key: "photo_#{i}",
          label: %{"en" => "Photo #{i}"},
          sequence: i,
          image_id: original.id
        })
      end

    saved_ids = from v in Var, where: v.page_id == ^page.id, order_by: v.sequence, select: v.image_id
    page_render = [worker: Brando.Worker.EntryRenderer, args: %{schema: to_string(Page), entry_id: page.id}]

    Oban.Testing.with_testing_mode(:manual, fn ->
      {view, _html} = Brando.Test.open_form(conn, page)

      replacements =
        for i <- 0..9 do
          image = upload(cfg)
          replace_page_image(view, i, Enum.at(vars, i), image)
          generate(image)
          assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
          assert Repo.get!(Images.Image, image.id).cdn
          refute_enqueued(page_render)
          image.id
        end

      assert Repo.all(saved_ids) == List.duplicate(original.id, 10)
      assert {:ok, _} = Brando.Test.save_form(view, Page)
      assert Repo.all(saved_ids) == replacements

      # A later change to the same images now reaches the saved page.
      Images.Rerender.queue(replacements)
      assert_enqueued(page_render)
    end)
  end

  defp replace_page_image(view, index, var, image) do
    target = %{
      "kind" => "entry_var",
      "component_id" => "page_vars-render-var-id-#{var.id}",
      "var_key" => var.key,
      "expected_asset_id" => var.image_id
    }

    send(view.pid, {:asset_ready, target, image})

    # The browser writes the variable's hidden input and validates the parent form.
    field = "page[vars][#{index}][image_id]"
    id = image.id
    assert_push_event(view, "b:validate", %{target: ^field, value: ^id})
    path = String.split(field, ["[", "]"], trim: true)
    params = view |> render() |> Brando.LiveCase.form_params("#page_form_form") |> put_in(path, to_string(id))
    view |> element("#page_form_form") |> render_change(Map.put(params, "_target", path))
  end

  test "a page's saved image variables share one pending render until an immediate render is requested", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      page = Factory.insert(:page)

      for key <- ["cover", "second", "third"] do
        image = upload(cfg)
        Repo.insert!(%Var{type: :image, key: key, label: key, page_id: page.id, image_id: image.id})
        generate(image)
      end

      assert [local_render] = all_enqueued(worker: Brando.Worker.EntryRenderer)
      assert %{success: 3} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      assert [render] = all_enqueued(worker: Brando.Worker.EntryRenderer)
      assert render.id == local_render.id
      assert render.state == "scheduled"
      assert render.args["entry_id"] == page.id
      {:ok, _} = Brando.Content.RenderQueue.enqueue(%{schema: Page, entry_id: page.id})
      assert [%{state: "available"}] = all_enqueued(worker: Brando.Worker.EntryRenderer)
    end)
  end

  test "the inventory lists only this site's managed, unreferenced keys and reports a missing object", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      [missing | current] = Brando.CDN.image_keys(saved)
      orphan = "media/brando-images/default/retired/small/image.jpg"

      Application.put_env(:ex_aws, :req_opts,
        plug: fn conn ->
          assert conn.method == "GET"
          prefix = Plug.Conn.fetch_query_params(conn).query_params["prefix"]
          assert prefix in ["media/brando-images/default/", "media/brando-sources/default/"]

          items =
            Enum.map_join(
              [orphan, "media/brando-images/elsewhere/x.jpg" | current],
              &"<Contents><Key>#{&1}</Key></Contents>"
            )

          Plug.Conn.send_resp(conn, 200, "<ListBucketResult><IsTruncated>false</IsTruncated>#{items}</ListBucketResult>")
        end
      )

      assert {:ok, %{unreferenced: [^orphan], missing: [^missing]}} = Images.DeliveryInventory.report()
    end)
  end

  test "wrong checksum is rejected and a public source is explicitly opt-in", %{cfg: cfg, cdn: cdn} do
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | public_originals: true}))

    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      assert Brando.Utils.img_url(saved, :original) == cdn.media_url <> "/" <> Delivery.original_key(saved)
      File.rm!(Images.Utils.media_path(saved.path))
      Mox.expect(Client.Mock, :get_object, fn "bucket", _, _ -> {:ok, %{body: "incorrect bytes"}} end)
      assert {:error, :original_checksum_mismatch} = Images.restore_original(saved)
      refute File.regular?(Images.Utils.media_path(saved.path))
    end)
  end

  test "an SVG has one public display object and no invented raster encodings", %{cfg: cfg, store: store} do
    source = Path.join(System.tmp_dir!(), "brando-#{Ecto.UUID.generate()}.svg")
    svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>)
    File.write!(source, svg)
    on_exit(fn -> File.rm(source) end)
    entry = %{client_name: "example.svg", client_type: "image/svg+xml", client_size: byte_size(svg)}
    {:ok, image} = Brando.Uploads.store_upload(%{path: source, config_target: "default"}, entry, cfg, :system)
    on_exit(fn -> File.rm_rf(Images.Utils.media_path(Path.dirname(image.path))) end)

    Oban.Testing.with_testing_mode(:manual, fn ->
      generate(image)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)
      saved = Repo.get!(Images.Image, image.id)
      assert saved.formats == [:svg]
      assert map_size(Agent.get(store, & &1)) == 2
      assert saved.sizes["small"] == saved.sizes["large"]
      assert String.ends_with?(Brando.Utils.img_url(saved, :original), "/display.svg")
    end)
  end

  test "disabled keyword CDN settings keep the server upload on disk", %{cfg: cfg} do
    put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, enabled: false, bucket: "test"))
    cfg = %{cfg | upload_path: "images/#{Ecto.UUID.generate()}"}
    image = upload(cfg)
    assert image.path == cfg.upload_path <> "/readable.jpg"
    refute image.cdn
    refute image.delivery
  end

  test "the site key isolates source folders, while environments share a site's prefix", %{cfg: cfg} do
    put_test_env(:tenancy_mode, :multi)

    for prefix <- ["tenant_first_staging", "tenant_first_production", "tenant_second_production"] do
      Brando.Tenant.with_prefix(prefix, fn ->
        site = Brando.Tenant.site_key_of(prefix)
        assert String.starts_with?(Delivery.source_path(cfg, "a.jpg"), "brando-private/#{site}/")
      end)
    end
  end

  test "doctor distinguishes the Spaces API endpoint from the CDN", %{cdn: cdn} do
    for url <- [
          "https://bucket.ams3.digitaloceanspaces.com",
          "https://media.example.test/media",
          "http://media.example.test"
        ] do
      put_test_env(Images, Keyword.put(Brando.config(Images), :cdn, %{cdn | media_url: url}))
      assert {:error, _, _} = Brando.Doctor.Checks.Configuration.cdn(Images)
    end

    put_test_env(
      Images,
      Keyword.put(Brando.config(Images), :cdn, %{cdn | media_url: "https://bucket.ams3.cdn.digitaloceanspaces.com"})
    )

    assert {:ok, _, nil} = Brando.Doctor.Checks.Configuration.cdn(Images)
  end

  test "a stale flat upload request leaves the current generation queued", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      original = upload(cfg)
      pending = generate(original)
      {:ok, _} = Brando.CDN.queue_upload(original, :system)
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_safety: false)

      assert Repo.get!(Images.Image, original.id).delivery["active"]["generation"] ==
               pending.delivery["pending"]["generation"]
    end)
  end

  test "a multipart upload keeps the source private at initiation and sends every part", %{cfg: cfg, cdn: cdn} do
    image = upload(cfg)
    path = Images.Utils.media_path(image.path)
    File.write!(path, :binary.copy("x", 5 * 1024 * 1024 + 100))
    {:ok, parts} = Agent.start_link(fn -> [] end)

    Application.put_env(:ex_aws, :req_opts,
      plug: fn conn ->
        case {conn.method, conn.query_string} do
          {"POST", "uploads" <> _} ->
            assert Plug.Conn.get_req_header(conn, "x-amz-acl") == ["private"]
            assert Plug.Conn.get_req_header(conn, "cache-control") == ["private, no-store"]
            assert Plug.Conn.get_req_header(conn, "content-type") == ["image/jpeg"]

            Plug.Conn.send_resp(
              conn,
              200,
              "<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>test.jpg</Key><UploadId>test</UploadId></InitiateMultipartUploadResult>"
            )

          {"PUT", _} ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            Agent.update(parts, &[byte_size(body) | &1])
            conn |> Plug.Conn.put_resp_header("etag", ~s("etag")) |> Plug.Conn.send_resp(200, "")

          {"POST", _} ->
            Plug.Conn.send_resp(
              conn,
              200,
              "<CompleteMultipartUploadResult><Location>l</Location><Bucket>bucket</Bucket><Key>test.jpg</Key><ETag>test</ETag></CompleteMultipartUploadResult>"
            )
        end
      end
    )

    assert {:ok, "test.jpg"} =
             Brando.CDN.upload_image("media/" <> image.path, "test.jpg", %{cfg | cdn: cdn}, :system,
               remove_local: false,
               acl: :private,
               cache_control: "private, no-store"
             )

    assert Enum.sort(Agent.get(parts, & &1)) == [100, 5 * 1024 * 1024]
  end

  defp last_attempt(image) do
    {:ok, job} = Images.Processing.queue_processing(image, :system)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing", attempt: job.max_attempts])
    Repo.get!(Oban.Job, job.id)
  end

  test "verification during the last processing attempt does not hide its failure from editors", %{cfg: cfg, store: store} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      drain_one(:image_delivery)
      saved = Repo.get!(Images.Image, image.id)
      File.rm!(Images.Utils.media_path(saved.path))
      Phoenix.PubSub.subscribe(Brando.pubsub(), Images.image_topic(image.id))
      Brando.Assets.ProcessingStatus.subscribe(:image, image.id)

      Mox.expect(Client.Mock, :get_object, fn "bucket", _, _ ->
        assert :ok = Maintenance.perform(%Oban.Job{args: %{"image_id" => image.id, "action" => "verify"}})
        assert Repo.get!(Images.Image, image.id).delivery["verification"] == "ok"
        {:error, :unavailable}
      end)

      stub_origin(store)
      assert {:error, _} = Brando.Worker.ImageProcessor.perform(last_attempt(saved))
      assert_received {:asset_processing, :image, %{delivery: reported}, :failed}
      assert_received {_, [:image, :error], _}
      latest = Repo.get!(Images.Image, image.id)
      assert %{"state" => "failed", "error" => "processing", "verification" => "ok"} = latest.delivery
      assert reported == latest.delivery
      assert latest.delivery["active"] == saved.delivery["active"]
      Mox.verify!()
    end)
  end

  test "publishing an earlier resize keeps the current processing attempt responsible for reporting failure", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      drain_one(:image_delivery)
      pending = generate(Repo.get!(Images.Image, image.id))
      generation = pending.delivery["pending"]["generation"]
      file = Images.Utils.media_path(pending.path)
      File.rm!(file)
      Brando.Assets.ProcessingStatus.subscribe(:image, image.id)

      Mox.expect(Client.Mock, :get_object, fn "bucket", _, _ ->
        File.cp!("test/fixtures/sample.jpg", file)
        drain_one(:image_delivery)
        {:error, :unavailable}
      end)

      assert {:error, _} = Brando.Worker.ImageProcessor.perform(last_attempt(pending))
      assert_received {:asset_processing, :image, %{delivery: reported}, :failed}
      assert reported["active"]["generation"] == generation
      refute reported["pending"]
      assert reported["error"] == "processing"
      assert reported == Repo.get!(Images.Image, image.id).delivery
      Mox.verify!()
    end)
  end

  test "a newer generation of the same source supersedes a late processing failure", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      older = upload(cfg) |> generate()
      drain_one(:image_delivery)
      newer = generate(Repo.get!(Images.Image, older.id))
      drain_one(:image_delivery)
      assert :superseded = Delivery.processing_failed(older, fn -> :ok end)
      published = Repo.get!(Images.Image, older.id)
      assert published.delivery["active"]["generation"] == newer.delivery["pending"]["generation"]
      assert published.delivery["state"] == "delivered"
    end)
  end

  test "a superseded restore failure leaves editors waiting for the new processor", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg) |> generate()
      drain_one(:image_delivery)
      saved = Repo.get!(Images.Image, image.id)
      File.rm!(Images.Utils.media_path(saved.path))
      Phoenix.PubSub.subscribe(Brando.pubsub(), Images.image_topic(image.id))
      Brando.Assets.ProcessingStatus.subscribe(:image, image.id)

      Mox.expect(Client.Mock, :get_object, fn "bucket", _, _ ->
        assert {:ok, _} = Images.Processing.queue_processing(saved, :system)
        {:error, :unavailable}
      end)

      assert {:error, _} = Brando.Worker.ImageProcessor.perform(last_attempt(saved))
      assert Images.Processing.processing_queued?(saved)
      assert Repo.get!(Images.Image, image.id).delivery == saved.delivery
      refute_received {:asset_processing, :image, _, :failed}
      refute_received {_, [:image, :error], _}

      Mox.expect(Client.Mock, :get_object, fn "bucket", _, _ -> {:error, :unavailable} end)
      assert {:error, _} = Brando.Worker.ImageProcessor.perform(last_attempt(saved))
      assert_received {:asset_processing, :image, _, :failed}
      assert_received {_, [:image, :error], _}
      assert Repo.get!(Images.Image, image.id).delivery["state"] == "failed"
      Mox.verify!()
    end)
  end

  # Interrupt the last attempt after it has stored its candidate and before
  # it hands off to the uploader. A replacement runs its own callback.
  defp fail_last_callback(cfg, image, before_failure) do
    Brando.Assets.ProcessingStatus.subscribe(:image, image.id)

    callback = fn old, _user ->
      if old.path == image.path do
        pending_image(old)
        before_failure.(old)
        raise "old callback failed"
      end
    end

    put_test_env(Images, Keyword.put(Brando.config(Images), :default_config, %{cfg | completed_callback: callback}))

    assert_raise RuntimeError, "old callback failed", fn ->
      Brando.Worker.ImageProcessor.perform(last_attempt(image))
    end

    Repo.get!(Images.Image, image.id)
  end

  test "a late processor failure cannot mark an already delivered replacement failed", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      initial = upload(cfg)

      latest =
        fail_last_callback(cfg, initial, fn old ->
          binary = File.read!("test/fixtures/sample.jpg") <> "edit"
          {:ok, edit} = Images.Crop.save_replace(old, binary, %{x: 55, y: 45}, :system)
          on_exit(fn -> File.rm_rf(Images.Utils.media_path(Path.dirname(edit.path))) end)
          drain_one(:image_processing)
          pending_image(edit)
          drain_one(:image_delivery)
          assert Repo.get!(Images.Image, initial.id).delivery["active"]["path"] == edit.path
        end)

      refute latest.path == initial.path
      refute_received {:asset_processing, :image, _, :failed}
      assert latest.delivery["active"]["path"] == latest.path
      assert latest.delivery["state"] == "delivered"
    end)
  end

  test "a late processor failure skips an image refocused before the next generation", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      latest =
        fail_last_callback(cfg, upload(cfg), fn old ->
          assert {:ok, _} = Images.update_image(old, %{focal: %{x: 12, y: 34}}, :system)
        end)

      assert latest.focal.x == 12
      assert latest.delivery["state"] == "pending"
    end)
  end

  test "a late processor failure skips a requeued image even before its metadata changes", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      latest =
        fail_last_callback(cfg, upload(cfg), fn old ->
          assert {:ok, _} = Images.Processing.queue_processing(old, :system)
        end)

      assert Images.Processing.processing_queued?(latest)
      assert latest.delivery["state"] == "pending"
    end)
  end

  test "a final callback failure marks its own pending generation failed", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      latest = fail_last_callback(cfg, upload(cfg), fn _ -> :ok end)
      assert %{"state" => "failed", "error" => "processing"} = latest.delivery
      assert_received {:asset_processing, :image, _, :failed}
    end)
  end

  test "a size run waits through the uploader's per-file timeout and keeps its render held", %{cfg: cfg} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      run = Ecto.UUID.generate()
      page = Factory.insert(:page)
      image = upload(cfg)
      Repo.insert!(%Var{page_id: page.id, type: :image, key: "hero", label: "Hero", image_id: image.id})
      assert 1 = Images.SizeRun.queue([image], :system, run: run)
      drain_one(:image_processing)
      pending_image(image)
      assert [job] = all_enqueued(worker: Brando.Worker.ImageUploader)
      assert job.meta["image_size_run"] == run
      timeout = Brando.Worker.ImageUploader.timeout(job)
      assert timeout == :timer.seconds(1260)
      query = from j in Oban.Job, where: j.id == ^job.id
      Repo.update_all(query, set: [state: "executing", attempted_at: DateTime.add(DateTime.utc_now(), -410)])

      assert Images.SizeRun.remaining(run) == 1
      assert {:snooze, _} = Images.SizeRun.watch(%Oban.Job{args: %{"run" => run}}, :system)
      assert [render] = all_enqueued(worker: Brando.Worker.EntryRenderer)
      assert render.state == "scheduled"
      assert render.meta["brando_hold"] == [Images.SizeRun.hold_key(run)]
      assert run in render.meta["brando_runs"]
      Repo.update_all(query, set: [attempted_at: DateTime.add(DateTime.utc_now(), -timeout, :millisecond)])
      assert Images.SizeRun.remaining(run) == 0
    end)
  end

  test "a page saved before first processing gets local sizes, then the published URLs", %{cfg: cfg, cdn: cdn} do
    Oban.Testing.with_testing_mode(:manual, fn ->
      image = upload(cfg)
      user = Factory.insert(:random_user)
      page = Factory.insert(:page, creator: user)
      code = ~s(<div>{% picture photo { prefix: '/media', srcset: 'default' } %}</div>)
      template = ProposalFixtures.module!(user, "Photo", code, [])
      block = ProposalFixtures.root_block!(%{work: page, user: user}, :module, template, 0)
      Repo.insert!(%Var{block_id: block.id, type: :image, key: "photo", label: "Photo", image_id: image.id})
      assert {:ok, _} = Blocks.render_entry(Page, page.id)
      pending = generate(image)
      assert [render] = all_enqueued(worker: Brando.Worker.EntryRenderer)
      assert render.meta["brando_hold"] == ["brando_image_burst"]
      Oban.drain_queue(queue: :default, with_scheduled: true, with_safety: false)
      assert Repo.get!(Page, page.id).rendered_blocks =~ ~s(src="/media/#{pending.sizes["large"]}")

      drain_one(:image_delivery)
      saved = Repo.get!(Images.Image, image.id)
      Oban.drain_queue(queue: :default, with_scheduled: true, with_safety: false)
      assert Repo.get!(Page, page.id).rendered_blocks =~ ~s(src="#{cdn.media_url}/media/#{saved.sizes["large"]}")

      generate(saved)
      assert [] == all_enqueued(worker: Brando.Worker.EntryRenderer)
      drain_one(:image_delivery)
      assert [_] = all_enqueued(worker: Brando.Worker.EntryRenderer)
    end)
  end
end

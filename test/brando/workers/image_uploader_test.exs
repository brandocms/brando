defmodule Brando.Worker.ImageUploaderTest do
  # An image is on the CDN (`cdn: true`) only once every one of its files is:
  # a size that failed would otherwise be served from a bucket without it.
  # Until then its files stay in the media folder, even with
  # `keep_local_copy: false`, and the image is served from there.
  # Not async: changes the application environment; writes :persistent_term
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Ecto.Query, only: [from: 2]

  alias Brando.Factory
  alias Brando.Images.Image
  alias Brando.Tenant.Storage

  # Answers ExAws's multipart upload calls, refusing every request for a key
  # that contains the failing marker
  defmodule FakeS3 do
    @behaviour ExAws.Request.HttpClient

    @impl true
    def request(method, url, _body, _headers, _opts) do
      %URI{path: path, query: query} = URI.parse(url)
      call = call(method, query || "")
      Agent.update(__MODULE__, &[{call, path} | &1])
      if call == :complete, do: :persistent_term.get({__MODULE__, :on_complete}, fn -> :ok end).()
      if refused?(path), do: {:ok, %{status_code: 403, headers: [], body: "<Error/>"}}, else: respond(call)
    end

    defp call(:put, ""), do: :complete
    defp call(:post, "uploads" <> _), do: :initiate
    defp call(:post, query), do: if(String.contains?(query, "uploadId"), do: :complete, else: :post)
    defp call(method, _query), do: method

    defp refused?(path), do: path =~ "failing" or (path =~ "flaky" and :persistent_term.get({__MODULE__, :flaky}, false))

    defp respond(:initiate), do: {:ok, %{status_code: 200, headers: [], body: initiated()}}
    defp respond(:put), do: {:ok, %{status_code: 200, headers: [{"ETag", "\"etag\""}], body: ""}}
    defp respond(_call), do: {:ok, %{status_code: 200, headers: [], body: completed()}}

    defp initiated,
      do:
        "<InitiateMultipartUploadResult><Bucket>bucket</Bucket><Key>k</Key><UploadId>U1</UploadId></InitiateMultipartUploadResult>"

    defp completed,
      do:
        "<CompleteMultipartUploadResult><Location>l</Location><Bucket>bucket</Bucket><Key>k</Key><ETag>e</ETag></CompleteMultipartUploadResult>"

    def keys, do: __MODULE__ |> Agent.get(& &1) |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    # The objects whose upload completed (`POST ?uploadId=`), in order
    def completed_keys,
      do: __MODULE__ |> Agent.get(&Enum.reverse/1) |> Enum.filter(&match?({:complete, _}, &1)) |> Enum.map(&elem(&1, 1))
  end

  # Fails every size it is asked for
  defmodule FailingProcessor do
    def get_dominant_color(_path), do: nil
    def process_image(_conversion_parameters), do: {:error, :failed}
  end

  setup do
    start_supervised!(%{id: FakeS3, start: {Agent, :start_link, [fn -> [] end, [name: FakeS3]]}})

    ex_aws = Application.get_all_env(:ex_aws)
    images = Brando.config(Brando.Images)

    cdn = %Brando.CDN.Config{
      enabled: true,
      bucket: "bucket",
      media_url: "https://images.example.test",
      keep_local_copy: false,
      s3: %Brando.CDN.S3Config{access_key_id: "K", secret_access_key: "S", host: "s3.example.test", region: "r"}
    }

    put_test_env(:image_cdn_probe_opts,
      plug: fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", MIME.from_path(conn.request_path))
        |> Plug.Conn.send_resp(200, "")
      end
    )

    Application.put_env(:ex_aws, :http_client, FakeS3)
    Application.put_env(:ex_aws, :retries, max_attempts: 1)
    put_test_env(Brando.Images, Keyword.put(images, :cdn, cdn))

    on_exit(fn ->
      :persistent_term.erase({FakeS3, :flaky})
      :persistent_term.erase({FakeS3, :on_complete})
      for {key, _} <- Application.get_all_env(:ex_aws), do: Application.delete_env(:ex_aws, key)
      for {key, value} <- ex_aws, do: Application.put_env(:ex_aws, key, value)
    end)

    dir = "images/cdn-upload/#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf(Path.join(Storage.current_media_root(), dir)) end)
    {:ok, dir: dir}
  end

  defp image_with_files(dir, sizes, formats \\ [:jpg]) do
    root = Storage.current_media_root()
    paths = [Path.join(dir, "original.jpg") | Enum.map(sizes, &Path.join([dir, &1, "original.jpg"]))]

    for path <- paths, format <- formats do
      file = Path.join(root, Brando.Utils.change_extension(path, to_string(format)))
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "IMAGE")
    end

    Factory.insert(:image,
      path: hd(paths),
      sizes: Map.new(Enum.zip(sizes, tl(paths))),
      formats: formats,
      status: :processed,
      cdn: false
    )
  end

  defp local?(path), do: File.exists?(Path.join(Storage.current_media_root(), path))

  # Its pages were rendered with the media folder's addresses, whose files
  # go (`keep_local_copy: false`): they render again with the CDN's
  test "an image put on the CDN renders the entries that show it again", %{dir: dir} do
    image = image_with_files(dir, ["thumb", "large"])
    page = Factory.insert(:page)
    Repo.insert!(%Brando.Content.Var{type: :image, key: "photo", label: "Photo", page_id: page.id, image_id: image.id})

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, _job} = Brando.CDN.queue_upload(image, :system, [])
      assert %{failure: 0} = Oban.drain_queue(queue: :default)
    end)

    assert Repo.get!(Image, image.id).cdn

    assert [render] =
             Repo.all(
               from(j in Oban.Job,
                 where:
                   j.worker == "Brando.Worker.EntryRenderer" and
                     fragment("(? ->> 'entry_id')::bigint", j.args) == ^page.id
               )
             )

    assert render.priority == Brando.Content.RenderQueue.bulk_priority()
    assert render.meta["brando_hold"] == ["brando_image_burst"]
    assert local?(image.path)
    assert local?(image.sizes["large"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert %{failure: 0, cancelled: 0} = Oban.drain_queue(queue: :default, with_scheduled: true, with_safety: false)
      assert Repo.get!(Oban.Job, render.id).state == "completed"
      assert Brando.Content.RenderState.clear_for_cleanup?(%{Brando.Pages.Page => [page.id]})
      assert %{success: 1} = Oban.drain_queue(queue: :image_delivery, with_scheduled: true, with_safety: false)
      refute local?(image.path)
      refute local?(image.sizes["large"])
    end)
  end

  test "a local video poster survives a flat upload until the stored HTML no longer uses it", %{dir: dir} do
    {page, _video, image} = local_poster(dir)
    assert_poster_delivery(page, image)
  end

  test "trashing the video leaves its live page dependent on the local poster", %{dir: dir} do
    put_test_env(Brando.Videos.Uploaders.Mux, delete_remote_on: false)
    {page, video, image} = local_poster(dir)
    assert {:ok, _} = Brando.Videos.delete_video(video.id, :system)
    assert Repo.reload!(video).deleted_at
    assert Repo.reload!(page).rendered_blocks =~ "/media/" <> image.path
    assert_poster_delivery(page, image)
  end

  defp local_poster(dir) do
    image = image_with_files(dir, ["thumb", "large"])
    user = Factory.insert(:random_user)
    page = Factory.insert(:page, creator: user)

    video =
      Factory.insert(:video,
        type: :mux,
        status: :ready,
        thumbnail_id: image.id,
        meta: %{"mux" => %{"playback_id" => "film"}}
      )

    module = Brando.ProposalFixtures.module!(user, "Clip", "{% video film %}", [])
    block = Brando.ProposalFixtures.root_block!(%{work: page, user: user}, :module, module, 0)
    Repo.insert!(%Brando.Content.Var{type: :video, key: "film", label: "Film", block_id: block.id, video_id: video.id})
    {:ok, page} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)
    assert page.rendered_blocks =~ "/media/" <> image.path

    {page, video, image}
  end

  defp assert_poster_delivery(page, image) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, _} = Brando.CDN.queue_upload(image, :system, [])
      assert %{failure: 0} = Oban.drain_queue(queue: :default)
      assert local?(image.path)
      assert [cleanup] = all_enqueued(worker: Brando.Worker.ImageLocalCleanup)
      assert {:snooze, _} = Brando.Worker.ImageLocalCleanup.perform(cleanup)
      assert %{failure: 0} = Oban.drain_queue(queue: :default, with_scheduled: true)
      assert Repo.reload!(page).rendered_blocks =~ "https://images.example.test/media/" <> image.path

      # The recovery copy still names the local poster.
      assert {:snooze, _} = Brando.Worker.ImageLocalCleanup.perform(cleanup)
      assert local?(image.path)
    end)
  end

  test "a flat upload keeps the local image when the public endpoint returns an error page", %{dir: dir} do
    image = image_with_files(dir, ["thumb"])

    put_test_env(:image_cdn_probe_opts,
      plug: fn conn ->
        conn |> Plug.Conn.put_resp_header("content-type", "text/html") |> Plug.Conn.send_resp(200, "")
      end
    )

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, _} = Brando.CDN.queue_upload(image, :system, [])
      assert %{failure: 1} = Oban.drain_queue(queue: :default)
      refute Repo.get!(Image, image.id).cdn
      assert local?(image.path)
      assert local?(image.sizes["thumb"])
    end)
  end

  # Flat uploads join the same burst even when processing was part of a size run.
  test "an image a size run processed and put on the CDN joins the image burst", %{dir: dir} do
    image = image_with_files(dir, ["thumb", "large"])
    page = Factory.insert(:page)
    Repo.insert!(%Brando.Content.Var{type: :image, key: "photo", label: "Photo", page_id: page.id, image_id: image.id})
    run = Ecto.UUID.generate()

    Oban.Testing.with_testing_mode(:manual, fn ->
      processed =
        %{image_id: image.id}
        |> Brando.Worker.ImageProcessor.new(meta: %{"image_size_run" => run})
        |> Oban.insert!()

      Repo.update_all(from(j in Oban.Job, where: j.id == ^processed.id), set: [state: "completed"])

      {:ok, _watcher} =
        %{task: "recreate_sizes", user_id: nil, run: run, watch: true}
        |> Brando.Worker.ImageMaintenance.new(schedule_in: 60)
        |> Oban.insert()

      {:ok, _job} = Brando.CDN.queue_upload(image, :system, [])
      assert %{failure: 0} = Oban.drain_queue(queue: :default)
    end)

    assert [render] =
             Repo.all(
               from(j in Oban.Job,
                 where:
                   j.worker == "Brando.Worker.EntryRenderer" and
                     fragment("(? ->> 'entry_id')::bigint", j.args) == ^page.id
               )
             )

    assert render.state == "scheduled"
    assert render.meta["brando_hold"] == ["brando_image_burst"]
  end

  test "an image whose files are all uploaded is on the CDN, and its local files go", %{dir: dir} do
    image = image_with_files(dir, ["thumb", "large"])

    {:ok, _job} = Brando.CDN.queue_upload(image, :system, [])

    assert Repo.get!(Image, image.id).cdn
    assert Enum.sort(FakeS3.keys()) == Enum.sort(Enum.map(Brando.CDN.image_keys(image), &"/bucket/#{&1}"))
    refute Enum.any?([image.path | Map.values(image.sizes)], &local?/1)
  end

  # `<picture>` has a source per format
  test "each size goes up in each of the image's formats", %{dir: dir} do
    image = image_with_files(dir, ["thumb"], [:jpg, :webp])

    {:ok, _job} = Brando.CDN.queue_upload(image, :system, [])

    assert Repo.get!(Image, image.id).cdn

    assert Enum.sort(FakeS3.completed_keys()) ==
             Enum.sort([
               "/bucket/media/#{dir}/original.jpg",
               "/bucket/media/#{dir}/thumb/original.jpg",
               "/bucket/media/#{dir}/thumb/original.webp"
             ])
  end

  # Processed again while it ran (a new crop): the job queued then uploads
  # the new files, so this one neither marks the image nor removes them.
  test "an upload with another one waiting leaves the image to it", %{dir: dir} do
    image = image_with_files(dir, ["thumb"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, running} = Brando.CDN.queue_upload(image, :system, [])

      {:ok, _waiting} =
        %{image_id: image.id, config_target: image.config_target, user_id: nil, field_full_path: [], files: 2}
        |> Brando.Tenant.Job.attach()
        |> Brando.Worker.ImageUploader.new(tags: ["image_upload_#{image.id}"])
        |> Oban.insert()

      assert :ok = Brando.Worker.ImageUploader.perform(Repo.get!(Oban.Job, running.id))
    end)

    refute Repo.get!(Image, image.id).cdn
    assert local?(image.path)
  end

  test "a missing alternate prevents publication", %{dir: dir} do
    image = image_with_files(dir, ["thumb"])
    image = image |> Ecto.Changeset.change(formats: [:jpg, :avif]) |> Repo.update!()

    {:ok, _job} = Brando.CDN.queue_upload(image, :system, [])

    refute Repo.get!(Image, image.id).cdn
    assert local?(image.path)
    refute Enum.any?(FakeS3.keys(), &String.ends_with?(&1, ".avif"))
  end

  defp processing_job(image, state) do
    job =
      %{image_id: image.id, user_id: nil, field_full_path: [], config_target: image.config_target}
      |> Brando.Tenant.Job.attach()
      |> Brando.Worker.ImageProcessor.new()
      |> Oban.insert!()

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: state])
    job
  end

  # Its files are changing, and processing queues an upload when it is done
  test "an upload waits for the image's processing to finish", %{dir: dir} do
    image = image_with_files(dir, ["thumb"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      processing = processing_job(image, "executing")
      {:ok, upload} = Brando.CDN.queue_upload(image, :system, [])

      assert {:snooze, _} = Brando.Worker.ImageUploader.perform(Repo.get!(Oban.Job, upload.id))
      assert FakeS3.keys() == []

      Repo.update_all(from(j in Oban.Job, where: j.id == ^processing.id), set: [state: "completed"])
      assert {:ok, _} = Brando.Worker.ImageUploader.perform(Repo.get!(Oban.Job, upload.id))
    end)

    assert Repo.get!(Image, image.id).cdn
  end

  # A job that snoozes never runs out of attempts. It fails instead, so Oban
  # retries it a few times (if the processing is cancelled meanwhile, it
  # uploads), and doesn't remove files the processing still needs.
  test "an upload stops waiting for processing after a while", %{dir: dir} do
    image = image_with_files(dir, ["thumb"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      _slow = processing_job(image, "available")
      {:ok, upload} = Brando.CDN.queue_upload(image, :system, [])
      job = %{Repo.get!(Oban.Job, upload.id) | meta: %{"snoozed" => 120}}
      assert {:error, :processing} = Brando.Worker.ImageUploader.perform(job)
    end)

    refute Repo.get!(Image, image.id).cdn
    assert local?(image.path)
  end

  # Processing queues an upload when it is done, which replaces one waiting
  # for it
  test "a bulk upload replacing a snoozing edit keeps its priority", %{dir: dir} do
    image = image_with_files(dir, ["thumb"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, snoozing} = Brando.CDN.queue_upload(image, :system, [])
      Repo.update_all(from(j in Oban.Job, where: j.id == ^snoozing.id), set: [state: "scheduled"])
      {:ok, new} = Brando.CDN.queue_upload(image, :system, [], priority: Brando.Images.Processing.bulk_priority())
      assert new.priority == 0

      uploads = for job <- Repo.all(Oban.Job), "image_upload_#{image.id}" in job.tags, do: job.id
      assert uploads == [new.id]
    end)
  end

  # Processing done while it ran queued an upload of the files as they are now
  test "an upload leaves the image to one queued while it ran", %{dir: dir} do
    image = image_with_files(dir, ["thumb"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, upload} = Brando.CDN.queue_upload(image, :system, [])

      :persistent_term.put({FakeS3, :on_complete}, fn ->
        :persistent_term.erase({FakeS3, :on_complete})

        %{image_id: image.id, config_target: image.config_target, user_id: nil, field_full_path: [], files: 2}
        |> Brando.Tenant.Job.attach()
        |> Brando.Worker.ImageUploader.new(tags: ["image_upload_#{image.id}"])
        |> Oban.insert!()
      end)

      assert :ok = Brando.Worker.ImageUploader.perform(Repo.get!(Oban.Job, upload.id))
    end)

    refute Repo.get!(Image, image.id).cdn
    assert local?(image.path)
  end

  @tag :capture_log
  test "an image with a size that fails to upload stays off the CDN, with its files", %{dir: dir} do
    image = image_with_files(dir, ["thumb", "failing"])

    {:ok, job} = Brando.CDN.queue_upload(image, :system, [])

    refute job.state == "completed"
    refute Repo.get!(Image, image.id).cdn
    assert Enum.all?([image.path | Map.values(image.sizes)], &local?/1)
  end

  test "an image whose path leaves the media root is cancelled, not uploaded" do
    image = Factory.insert(:image, path: "../../../etc/passwd", sizes: %{}, status: :processed, cdn: false)

    {:ok, job} = Brando.CDN.queue_upload(image, :system, [])

    assert job.state == "cancelled"
    refute Repo.get!(Image, image.id).cdn
    assert FakeS3.keys() == []
  end

  @tag :capture_log
  test "a retry after a failed file puts the image on the CDN", %{dir: dir} do
    image = image_with_files(dir, ["thumb", "flaky"])
    :persistent_term.put({FakeS3, :flaky}, true)

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, job} = Brando.CDN.queue_upload(image, :system, [])

      assert {:error, _} = Brando.Worker.ImageUploader.perform(Repo.get!(Oban.Job, job.id))
      refute Repo.get!(Image, image.id).cdn
      assert local?(image.path)

      :persistent_term.put({FakeS3, :flaky}, false)
      assert {:ok, _} = Brando.Worker.ImageUploader.perform(Repo.get!(Oban.Job, job.id))
    end)

    assert Repo.get!(Image, image.id).cdn
    refute local?(image.path)
  end

  # Before, each file had a job. The first to run after an upgrade queues one
  # for the image, which doesn't upload again what an earlier per-file job
  # uploaded and removed (`keep_local_copy: false`).
  test "per-file jobs queued before an upgrade upload the rest of the image once", %{dir: dir} do
    image = image_with_files(dir, ["thumb", "large"])
    [original | sizes] = Brando.CDN.image_keys(image)
    # The original's job ran before the upgrade
    File.rm!(Path.join(Storage.current_media_root(), image.path))

    Oban.Testing.with_testing_mode(:manual, fn ->
      [first | _] =
        for key <- sizes do
          %{
            src_key: key,
            dest_key: key,
            image_id: image.id,
            config_target: image.config_target,
            user_id: nil,
            field_full_path: []
          }
          |> Brando.Tenant.Job.attach()
          |> Brando.Worker.ImageUploader.new(tags: ["image_upload_#{image.id}"])
          |> Oban.insert!()
        end

      assert :ok = Brando.Worker.ImageUploader.perform(Repo.get!(Oban.Job, first.id))

      # (`perform/1` leaves the job's row `available`, which the new job's
      # queueing deletes; a running one is `executing`, which stays)
      [whole] = for job <- Repo.all(Oban.Job), "image_upload_#{image.id}" in job.tags, job.id != first.id, do: job
      assert whole.args["files"] == 3
      assert {:ok, _} = Brando.Worker.ImageUploader.perform(whole)
    end)

    assert Repo.get!(Image, image.id).cdn
    assert FakeS3.completed_keys() == Enum.map(sizes, &"/bucket/#{&1}")
    refute "/bucket/#{original}" in FakeS3.keys()
  end

  describe "recreating the sizes of an image whose original is only on the CDN" do
    import Mox

    setup :verify_on_exit!

    # Uploaded with `keep_local_copy: false`: the media folder kept nothing.
    # Processed for real, so each size has its file to deliver. Off the CDN,
    # as an image is whose delivery failed before one job per image.
    setup %{dir: dir} do
      images = Brando.config(Brando.Images)
      put_test_env(Brando.Images, Keyword.put(images, :processor_module, Brando.Images.Processor.Vix))

      bytes = File.read!(Path.expand("../../fixtures/sample.jpg", __DIR__))

      image =
        Factory.insert(:image,
          path: Path.join(dir, "harbour.jpg"),
          config_target: "default",
          sizes: %{},
          status: :processed,
          cdn: false
        )

      {:ok, image: image, bytes: bytes}
    end

    test "processes it again from the CDN's copy, and delivers every size", %{image: image, bytes: bytes} do
      object_key = "media/" <> image.path

      expect(Brando.CDN.Client.Mock, :get_object, fn "bucket", ^object_key, _ ->
        {:ok, %{status_code: 200, body: bytes}}
      end)

      {:ok, _job} = Brando.Images.Processing.recreate_sizes_for_image(image, :system)

      image = Repo.get!(Image, image.id)
      assert image.status == :processed
      assert map_size(image.sizes) > 0
      assert image.cdn
      assert Enum.sort(FakeS3.completed_keys()) == Enum.sort(Enum.map(Brando.CDN.image_keys(image), &"/bucket/#{&1}"))
      # Removed again once delivered
      refute Enum.any?([image.path | Map.values(image.sizes)], &local?/1)
    end

    test "a size run passes its lower priority to a flat CDN upload", %{image: image, bytes: bytes} do
      expect(Brando.CDN.Client.Mock, :get_object, fn _, _, _ -> {:ok, %{status_code: 200, body: bytes}} end)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert 1 = Brando.Images.SizeRun.queue([image], :system)
        assert %{success: 1} = Oban.drain_queue(queue: :image_processing, with_safety: false)
        upload = Repo.one!(from j in Oban.Job, where: j.worker == "Brando.Worker.ImageUploader")
        assert upload.priority > 0
        assert %{failure: 0} = Oban.drain_queue(queue: :default, with_safety: false)
        assert Repo.get!(Oban.Job, upload.id).state == "completed"
        assert Repo.get!(Image, image.id).cdn
      end)
    end

    test "an original the CDN can't give fails the processing, and leaves nothing", %{image: image} do
      expect(Brando.CDN.Client.Mock, :get_object, fn _, _, _ -> {:error, {:http_error, 404, %{}}} end)

      {:ok, _job} = Brando.Images.Processing.recreate_sizes_for_image(image, :system)

      assert Repo.get!(Image, image.id).sizes == %{}
      refute local?(image.path)
      assert Path.wildcard(Path.join(Storage.current_media_root(), image.path <> "*")) == []
      assert FakeS3.keys() == []
    end

    # Recreated twice at once: neither writes into the other's download
    test "a download leaves another one under way alone", %{image: image, bytes: bytes} do
      expect(Brando.CDN.Client.Mock, :get_object, fn _, _, _ -> {:ok, %{status_code: 200, body: bytes}} end)

      others =
        for name <- [".download", ".download-other"], do: Path.join(Storage.current_media_root(), image.path <> name)

      File.mkdir_p!(Path.dirname(hd(others)))
      Enum.each(others, &File.write!(&1, "PARTIAL"))

      assert {:ok, :restored} = Brando.Images.restore_original(image)
      assert File.read!(Path.join(Storage.current_media_root(), image.path)) == bytes
      assert Enum.map(others, &File.read!/1) == ["PARTIAL", "PARTIAL"]
    end

    # Processing fails, and never hands the image over for delivery
    test "an original fetched for a run that fails is removed again", %{image: image, bytes: bytes} do
      images = Brando.config(Brando.Images)
      put_test_env(Brando.Images, Keyword.put(images, :processor_module, FailingProcessor))
      expect(Brando.CDN.Client.Mock, :get_object, fn _, _, _ -> {:ok, %{status_code: 200, body: bytes}} end)

      assert_raise Brando.Exception.ImageProcessingError, fn ->
        Brando.Images.Processing.recreate_sizes_for_image(image, :system)
      end

      refute local?(image.path)
      assert FakeS3.keys() == []
    end

    # Processed, but its config's callback fails the job before delivery
    test "an original fetched for a run whose callback raises is removed again", %{image: image, bytes: bytes} do
      images = Brando.config(Brando.Images)
      callback = fn _image, _user -> raise "callback failed" end
      default_config = images |> Keyword.get(:default_config, %{}) |> Map.new() |> Map.put(:completed_callback, callback)
      put_test_env(Brando.Images, Keyword.put(images, :default_config, default_config))
      expect(Brando.CDN.Client.Mock, :get_object, fn _, _, _ -> {:ok, %{status_code: 200, body: bytes}} end)

      assert_raise RuntimeError, "callback failed", fn ->
        Brando.Images.Processing.recreate_sizes_for_image(image, :system)
      end

      refute local?(image.path)
      assert FakeS3.keys() == []
    end

    # Missing where local copies are kept: the media folder is more likely
    # empty or not mounted than the original gone
    test "an original is not fetched where the CDN keeps local copies", %{image: image} do
      images = Brando.config(Brando.Images)
      put_test_env(Brando.Images, Keyword.update!(images, :cdn, &%{&1 | keep_local_copy: true}))

      assert {:ok, :unchanged} = Brando.Images.restore_original(image)
      refute local?(image.path)
    end
  end
end

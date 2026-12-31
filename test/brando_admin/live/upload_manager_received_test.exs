defmodule BrandoAdmin.UploadManagerReceivedTest do
  @moduledoc """
  The manager judges the entry that arrived, not the event that announced it:
  a crafted client can declare one file at intake and send another.
  """
  use Brando.LiveCase, async: true

  @moduletag admin_views: true

  alias Brando.Tenant.Storage

  @fixture Path.expand("../../fixtures/sample.jpg", __DIR__)
  @queue_form "form#brando-upload-manager-queue-form"
  @upload_path "upload_manager_received"

  defmodule FailingWriter do
    @moduledoc false
    @behaviour Phoenix.LiveView.UploadWriter

    @impl true
    def init(_opts), do: {:ok, nil}

    @impl true
    def write_chunk(_bytes, state), do: {:error, :enospc, state}

    @impl true
    def close(state, _reason), do: {:ok, state}

    @impl true
    def meta(_state), do: %{}
  end

  setup %{current_user: user} do
    original = Brando.config(Brando.Images)

    put_test_env(
      Brando.Images,
      Keyword.put(original, :default_config, %{
        upload_path: @upload_path,
        allowed_mimetypes: ["image/jpeg", "image/svg+xml"],
        random_filename: false,
        size_limit: 1_000_000,
        # A field shows an image at its smallest size other than "thumb"
        sizes: %{
          "thumb" => %{"size" => "150x150", "quality" => 70, "crop" => true},
          "small" => %{"size" => "300", "quality" => 70}
        }
      })
    )

    dir = Path.join(Storage.current_media_root(), @upload_path)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, page: Factory.insert(:page, creator: user), dir: dir}
  end

  @tag :capture_log
  test "declared small, arrived over the limit: refused, and nothing is written", %{conn: conn, page: page, dir: dir} do
    manager = mount_manager(conn, page)
    ref = intake(manager, "small.jpg", 1_000, "image/jpeg")

    transfer(manager, ref, "small.jpg", File.read!(@fixture) <> :binary.copy(<<0>>, 1_100_000), "image/jpeg")

    assert %{status: :error, error: error} = items(manager)[ref]
    assert is_binary(error)
    assert stored(dir) == []
    assert entries(manager) == []
  end

  test "declared one name, arrived as another: refused, and nothing is written", %{conn: conn, page: page, dir: dir} do
    manager = mount_manager(conn, page)
    ref = intake(manager, "photo.jpg", 1_000, "image/jpeg")

    transfer(manager, ref, "orphan.html", "<html></html>", "image/jpeg")

    assert %{status: :error} = items(manager)[ref]
    assert stored(dir) == []
  end

  test "declared one type, arrived as another: refused, and nothing is written", %{conn: conn, page: page, dir: dir} do
    manager = mount_manager(conn, page)
    ref = intake(manager, "photo.jpg", 1_000, "image/jpeg")

    transfer(manager, ref, "photo.jpg", File.read!(@fixture), "image/svg+xml")

    assert %{status: :error} = items(manager)[ref]
    assert stored(dir) == []
  end

  test "an item refused at intake takes no bytes", %{conn: conn, page: page, dir: dir} do
    manager = mount_manager(conn, page)
    ref = intake(manager, "photo.jpg", 2_000_000, "image/jpeg")
    assert %{status: :error} = items(manager)[ref]

    transfer(manager, ref, "photo.jpg", File.read!(@fixture), "image/jpeg")

    assert %{status: :error} = items(manager)[ref]
    assert stored(dir) == []
  end

  test "a second transfer under a finished ref stores nothing more", %{conn: conn, page: page, dir: dir} do
    manager = mount_manager(conn, page)
    body = File.read!(@fixture)
    ref = intake(manager, "photo.jpg", byte_size(body), "image/jpeg")

    transfer(manager, ref, "photo.jpg", body, "image/jpeg")
    assert %{status: status} = items(manager)[ref]
    assert status in [:processing, :done]
    assert [_] = stored(dir)

    transfer(manager, ref, "photo.jpg", body, "image/jpeg")
    assert [_] = stored(dir)
  end

  describe "progress events" do
    test "a writer failure drops the retained entry and releases its slot once", %{conn: conn, page: page, dir: dir} do
      manager = mount_manager(conn, page)
      ref = intake(manager, "full.jpg", 1_000, "image/jpeg")

      :sys.replace_state(manager.pid, fn state ->
        put_in(state.socket.assigns.uploads.queue.writer, fn _, _, _ -> {FailingWriter, []} end)
      end)

      transfer(manager, ref, "full.jpg", File.read!(@fixture), "image/jpeg")

      assert_push_event(manager, "b:uploads:released", %{ref: ^ref}, 1_000)
      assert %{status: :error, progress: 0, error: message} = items(manager)[ref]
      refute message =~ "enospc"
      assert entries(manager) == []
      assert stored(dir) == []
      refute_push_event(manager, "b:uploads:released", %{ref: ^ref})
    end

    test "a channel that times out between chunks releases an unfinished upload", %{conn: conn, page: page, dir: dir} do
      manager = mount_manager(conn, page)
      ref = intake(manager, "slow.jpg", 1_000, "image/jpeg")
      name = "#{ref}::slow.jpg"

      upload =
        file_input(manager, @queue_form, :queue, [%{name: name, content: File.read!(@fixture), type: "image/jpeg"}])

      render_upload(upload, name, 50)
      assert %{status: :uploading, progress: 50} = items(manager)[ref]
      socket = :sys.get_state(manager.pid).socket
      [entry] = socket.assigns.uploads.queue.entries
      %{^name => channel} = Phoenix.LiveViewTest.UploadClient.channel_pids(upload)
      send(channel, :chunk_timeout)

      assert_push_event(manager, "b:uploads:released", %{ref: ^ref}, 1_000)
      assert %{status: :error, progress: 50} = items(manager)[ref]
      assert entries(manager) == []
      assert stored(dir) == []

      # The two timers have the same deadline. The client event can reach
      # the manager after the channel dies but before it processes :DOWN.
      timeout = %{"entry_ref" => entry.ref, "reason" => "timeout"}
      assert {:noreply, ^socket} = BrandoAdmin.UploadManager.handle_event("cancel_item", timeout, socket)
    end

    test "a progress event does not reopen a finished server upload", %{conn: conn, page: page, dir: dir} do
      manager = mount_manager(conn, page)
      body = File.read!(@fixture)
      ref = intake(manager, "photo.jpg", byte_size(body), "image/jpeg")

      transfer(manager, ref, "photo.jpg", body, "image/jpeg")
      assert %{status: finished} = items(manager)[ref]
      assert finished in [:processing, :done]

      for event <- ["direct_progress", "external_progress"] do
        render_hook(manager, event, %{"ref" => ref, "progress" => 10})
        assert %{status: ^finished, progress: 100} = items(manager)[ref]
      end

      images = Repo.aggregate(Brando.Images.Image, :count)
      Phoenix.PubSub.subscribe(Brando.pubsub(), items(manager)[ref].target["deliver_topic"])

      transfer(manager, ref, "photo.jpg", body, "image/jpeg")

      assert [_] = stored(dir)
      assert Repo.aggregate(Brando.Images.Image, :count) == images
      refute_receive {:asset_ready, _target, _asset}, 100
    end

    test "a progress event does not move a queued server upload", %{conn: conn, page: page} do
      manager = mount_manager(conn, page)
      ref = intake(manager, "photo.jpg", 1_000, "image/jpeg")

      render_hook(manager, "direct_progress", %{"ref" => ref, "progress" => 10})
      render_hook(manager, "external_progress", %{"ref" => ref, "progress" => 10})

      assert %{status: :queued, progress: 0} = items(manager)[ref]
    end

    test "a provider's progress reaches its item, until it finishes", %{conn: conn, page: page} do
      manager = mount_manager(conn, page)
      ref = Ecto.UUID.generate()
      render_hook(manager, "external_track", %{"ref" => ref, "filename" => "clip.mp4", "size" => 10})

      render_hook(manager, "external_progress", %{"ref" => ref, "progress" => 40})
      assert %{status: :uploading, progress: 40} = items(manager)[ref]

      render_hook(manager, "direct_progress", %{"ref" => ref, "progress" => 60})
      assert %{status: :uploading, progress: 40} = items(manager)[ref]

      render_hook(manager, "external_complete", %{"ref" => ref})
      render_hook(manager, "external_progress", %{"ref" => ref, "progress" => 50})
      assert %{status: :done, progress: 100} = items(manager)[ref]
    end

    @tag :capture_log
    test "a direct transfer's progress reaches its item, until it fails", %{conn: conn, page: page} do
      original = Brando.config(Brando.Images)

      put_test_env(
        Brando.Images,
        Keyword.put(original, :default_config, %{
          upload_path: @upload_path,
          allowed_mimetypes: ["image/jpeg"],
          random_filename: false,
          size_limit: 1_000_000,
          sizes: %{"thumb" => %{"size" => "150x150", "quality" => 70, "crop" => true}},
          cdn: %{
            enabled: true,
            direct: true,
            bucket: "testbucket",
            media_url: "https://testbucket.ams3.digitaloceanspaces.com",
            s3: %Brando.CDN.S3Config{
              access_key_id: "TESTKEY",
              secret_access_key: "TESTSECRET",
              scheme: "https://",
              host: "ams3.digitaloceanspaces.com",
              region: "ams3"
            },
            keep_local_copy: false
          }
        })
      )

      manager = mount_manager(conn, page)
      ref = intake(manager, "photo.jpg", 1_000, "image/jpeg")
      assert %{transport: :direct, status: :queued} = items(manager)[ref]

      render_hook(manager, "direct_progress", %{"ref" => ref, "progress" => 40})
      assert %{status: :uploading, progress: 40} = items(manager)[ref]

      render_hook(manager, "external_progress", %{"ref" => ref, "progress" => 60})
      assert %{status: :uploading, progress: 40} = items(manager)[ref]

      render_hook(manager, "direct_error", %{"ref" => ref, "message" => "failed"})
      render_hook(manager, "direct_progress", %{"ref" => ref, "progress" => 50})
      assert %{status: :error, progress: 40} = items(manager)[ref]
    end
  end

  # The image editor's "save as new copy" is the one upload the form owns
  describe "image editor copy" do
    # The size is the editor's own export, which can pass the limit its source met
    test "over the config's limit still saves", %{conn: conn, page: page, dir: dir} do
      {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
      body = File.read!(@fixture) <> :binary.copy(<<0>>, 1_100_000)
      image = Factory.insert(:image)

      Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form,
        id: "page_form",
        action: :update_edit_image,
        edit_image: %{id: image.id, path: [], field: :meta_image, relation_field: nil, image: image}
      )

      view
      |> with_target(cid_of(view, "#page_form-el"))
      |> render_hook("image_editor_save", %{"mode" => "new_copy", "focal_x" => 40, "focal_y" => 60})

      view
      |> file_input("#page_form_form", :image_editor_upload, [%{name: "copy.jpg", content: body, type: "image/jpeg"}])
      |> render_upload("copy.jpg")

      assert stored(dir) == ["copy.jpg"]
    end

    @tag :capture_log
    test "a name outside the image list: refused, and the editor is told", %{conn: conn, page: page, dir: dir} do
      {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
      images = Repo.aggregate(Brando.Images.Image, :count)
      body = File.read!(@fixture)

      view
      |> file_input("#page_form_form", :image_editor_upload, [%{name: "copy.html", content: body, type: "image/jpeg"}])
      |> render_upload("copy.html")

      assert_push_event(view, "b:alert", %{type: "error", message: "Unsupported image type" <> _})
      assert Repo.aggregate(Brando.Images.Image, :count) == images
      assert stored(dir) == []
    end

    @tag :capture_log
    test "a type the config does not allow: refused, and the editor is told", %{conn: conn, page: page, dir: dir} do
      {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
      images = Repo.aggregate(Brando.Images.Image, :count)
      body = File.read!(Path.expand("../../fixtures/sample.png", __DIR__))

      view
      |> file_input("#page_form_form", :image_editor_upload, [%{name: "copy.png", content: body, type: "image/png"}])
      |> render_upload("copy.png")

      assert_push_event(view, "b:alert", %{type: "error", message: message})
      assert message =~ "image/png"
      assert Repo.aggregate(Brando.Images.Image, :count) == images
      assert stored(dir) == []
    end
  end

  test "an honest upload still lands, with the real size", %{conn: conn, page: page, dir: dir} do
    manager = mount_manager(conn, page)
    body = File.read!(@fixture)
    ref = intake(manager, "photo.jpg", byte_size(body), "image/jpeg")

    transfer(manager, ref, "photo.jpg", body, "image/jpeg")

    assert %{status: status, error: nil} = items(manager)[ref]
    assert status in [:processing, :done]
    assert stored(dir) == ["photo.jpg"]
  end

  # The rows of a table all hold the same variables
  test "uploads into one variable of two rows both arrive, and a new one replaces its row's", c do
    manager = mount_manager(c.conn, c.page)
    body = File.read!(@fixture)
    topic = "form:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Brando.pubsub(), topic)

    portrait = fn row_key ->
      %{
        "kind" => "entry_var",
        "component_id" => "block-table",
        "row_key" => row_key,
        "var_key" => "portrait",
        "path" => [],
        "asset_type" => "image",
        "config_target" => "default",
        "deliver_topic" => topic
      }
    end

    uploads =
      for {name, row_key} <- [{"alice.jpg", "row-alice"}, {"bob.jpg", "row-bob"}, {"bob-2.jpg", "row-bob"}],
          do: {intake(manager, name, byte_size(body), "image/jpeg", portrait.(row_key)), name}

    for {ref, name} <- uploads, do: transfer(manager, ref, name, body, "image/jpeg")

    arrived =
      for _ <- 1..2 do
        assert_receive {:asset_ready, %{"row_key" => row_key}, image}
        {row_key, Path.basename(image.path)}
      end

    assert arrived == [{"row-alice", "alice.jpg"}, {"row-bob", "bob-2.jpg"}]
    refute_receive {:asset_ready, _target, _asset}, 100
  end

  defp mount_manager(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    find_live_child(view, "brando-upload-manager-lv")
  end

  defp intake(manager, filename, size, type, target \\ nil) do
    before = manager |> items() |> Map.keys() |> MapSet.new()

    meta_image = %{
      "kind" => "entry_field",
      "field" => "meta_image",
      "asset_type" => "image",
      "config_target" => "default",
      "deliver_topic" => "form:#{Ecto.UUID.generate()}"
    }

    render_hook(manager, "intake", %{
      "files" => [%{"index" => 0, "name" => filename, "size" => size, "type" => type}],
      "target" => target || meta_image
    })

    [ref] = manager |> items() |> Map.keys() |> Enum.reject(&MapSet.member?(before, &1))
    ref
  end

  defp transfer(manager, ref, name, content, type) do
    tagged = "#{ref}::#{name}"
    upload = file_input(manager, @queue_form, :queue, [%{name: tagged, content: content, type: type}])
    render_upload(upload, tagged)
  end

  defp stored(dir) do
    case File.ls(dir) do
      {:ok, files} -> Enum.reject(files, &File.dir?(Path.join(dir, &1)))
      _ -> []
    end
  end

  defp items(manager), do: :sys.get_state(manager.pid).socket.assigns.items
  defp entries(manager), do: :sys.get_state(manager.pid).socket.assigns.uploads.queue.entries
end

defmodule BrandoAdmin.VideoListLiveTest do
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  import Ecto.Query, only: [where: 2]

  alias Brando.Factory
  alias Brando.Videos
  alias Brando.Videos.Video
  alias BrandoAdmin.Images.FolderBrowser

  test "a video is renamed in place, played in a dialog, and shows where it is used", %{conn: conn} do
    video = Factory.insert(:video, title: nil)

    {:ok, view, html} = live(conn, "/admin/assets/videos")
    assert html =~ "Not in use"

    view
    |> form("#list-row-#{video.id} .library-video-rename", %{"video_id" => video.id, "title" => "Example Hotel"})
    |> render_submit()

    assert {:ok, %{title: "Example Hotel"}} = Videos.get_video(%{matches: %{id: video.id}})

    view |> element("#list-row-#{video.id} .library-video-play") |> render_click()
    assert has_element?(view, "#video-player-modal iframe[src*='youtube.com/embed/#{video.remote_id}']")

    render_click(view, "close_video", %{})
    refute has_element?(view, "#video-player-modal")
  end

  # A Bunny or Mux video has no thumbnail image of its own until one is
  # fetched; the row shows its provider's frame meanwhile, as the picker does.
  test "a provider video without a thumbnail image shows its provider's frame", %{conn: conn} do
    video = Factory.insert(:video, type: :mux, remote_id: "m1", meta: %{"mux" => %{"playback_id" => "pb-1"}})
    stream = Factory.insert(:video, type: :external_file, source_url: "https://vz-abc.b-cdn.net/0f1e2d3c/playlist.m3u8")

    {:ok, view, _html} = live(conn, "/admin/assets/videos")

    assert has_element?(
             view,
             ~s(#list-row-#{video.id} .library-video-play img[src="https://image.mux.com/pb-1/thumbnail.jpg"])
           )

    assert has_element?(
             view,
             ~s(#list-row-#{stream.id} .library-video-play img[src="https://vz-abc.b-cdn.net/0f1e2d3c/thumbnail.jpg"])
           )
  end

  # Every video missing a thumbnail or title gets a lookup, one insert each:
  # the list queues one job that does that, and shows the lookups as one
  # piece of work beside the button.
  test "fetching missing details queues one job for the lookups", %{conn: conn} do
    video = Factory.insert(:video, title: nil)
    Req.Test.stub(Brando.Videos.Metadata, &Plug.Conn.send_resp(&1, 404, ""))

    test = self()
    handler = "video-metadata-insert-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:oban, :engine, :insert_job, :start],
      # Called in the process that inserts: this test's jobs only
      fn _event, _measurements, %{changeset: changeset}, _config ->
        if self() == test or test in Process.get(:"$callers", []) do
          send(test, {:queued, Ecto.Changeset.get_field(changeset, :worker), Ecto.Changeset.get_field(changeset, :args)})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, view, _html} = live(conn, "/admin/assets/videos")
    view |> element("button[phx-click='fetch_metadata']") |> render_click()

    # Oban runs inline in tests: the sweep, then the lookup it queued.
    assert_received {:queued, "Brando.Worker.VideoMetadataSweep", _args}
    assert_received {:queued, "Brando.Worker.VideoMetadata", %{"video_id" => video_id}}
    assert video_id == video.id

    # The source answered 404: the lookup gave up, and the video still misses its details
    BrandoAdmin.Work.Registry.sync()

    assert has_element?(
             view,
             ~s(.work-status[data-work-id="video-metadata"][data-status="failed"]),
             "Some videos could not be looked up"
           )

    assert has_element?(view, "button[phx-click='fetch_metadata']:not([disabled])")
  end

  test "fetching details shows the lookups running, and their result when they are in", %{conn: conn} do
    Factory.insert(:video, title: nil)
    {:ok, view, _html} = live(conn, "/admin/assets/videos")
    user = :sys.get_state(view.pid).socket.assigns.current_user

    # As the sweep reports, before its lookups end
    BrandoAdmin.Work.start(user, "video-metadata", "Looking up 2 videos", total: 2, done: "Thumbnails and titles fetched")
    BrandoAdmin.Work.advance(user, "video-metadata")
    BrandoAdmin.Work.Registry.sync()

    assert has_element?(view, "button[phx-click='fetch_metadata'][disabled][aria-busy]", "Fetching thumbnails and titles")
    assert has_element?(view, ~s(.work-status[data-status="running"] .work-count), "1 / 2")

    BrandoAdmin.Work.advance(user, "video-metadata")
    BrandoAdmin.Work.Registry.sync()

    assert has_element?(view, ~s(.work-status[data-status="finished"]), "Thumbnails and titles fetched")
    refute has_element?(view, "button[phx-click='fetch_metadata'][disabled]")

    # A reload while it ran shows it running
    BrandoAdmin.Work.start(user, "video-metadata", "Looking up 1 video", total: 1)
    BrandoAdmin.Work.Registry.sync()
    {:ok, view, _html} = live(conn, "/admin/assets/videos")
    assert has_element?(view, "button[phx-click='fetch_metadata'][aria-busy]")
    BrandoAdmin.Work.finish(user, "video-metadata")
  end

  test "the Not in use filter lists unused videos, and switching it off drops it", %{conn: conn} do
    unused = Factory.insert(:video, title: "Loose end")

    {:ok, view, _html} = live(conn, "/admin/assets/videos")

    view |> element(".boolean-filter input") |> render_click()
    assert_patch(view) =~ "filter%3Aunused=true"
    assert has_element?(view, "#list-row-#{unused.id}")
    assert has_element?(view, ".active-filters .filter", "Not in use")

    view |> element(".boolean-filter input") |> render_click()
    refute assert_patch(view) =~ "unused"
    refute has_element?(view, ".active-filters")
  end

  # The lookups store what they find as the system, so asking for them needs
  # the right to update videos, as storing did when they ran as the user.
  test "fetching missing details needs the right to update videos" do
    alias Brando.Authorization.{Boundary, Groups, Migration, Scope}

    put_test_env(:authorization_mode, :groups)
    Boundary.put_scope(nil)
    owner = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {:ok, _} = Migration.run()
    _video = Factory.insert(:video, title: nil)

    reader = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    scope = Scope.standalone(owner)
    {:ok, group} = Groups.create(scope, %{name: "Readers"}, ~w(brando.admin.access brando.videos.read))
    {:ok, :ok} = Groups.add_member(scope, group.id, reader.id)
    conn = log_in_user(Phoenix.ConnTest.build_conn(), reader)

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, view, _html} = live(conn, "/admin/assets/videos")
      render_click(view, "fetch_metadata", %{})
      assert Brando.Repo.all(where(Oban.Job, worker: "Brando.Worker.VideoMetadataSweep")) == []
    end)
  end

  test "fetching missing details is refused to a legacy user demoted since the list opened" do
    editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    _video = Factory.insert(:video, title: nil)
    conn = log_in_user(Phoenix.ConnTest.build_conn(), editor)

    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, view, _html} = live(conn, "/admin/assets/videos")
      ignore_authority_news(view)
      Brando.Repo.update_all(Ecto.Query.from(u in Brando.Users.User, where: u.id == ^editor.id), set: [role: :user])

      # The view ends, for the client to rejoin at the stored role
      Process.flag(:trap_exit, true)
      catch_exit(render_click(view, "fetch_metadata", %{}))
      assert Brando.Repo.all(where(Oban.Job, worker: "Brando.Worker.VideoMetadataSweep")) == []
    end)
  end

  test "Title or source also finds an uploaded video by its file's name", %{conn: conn} do
    file = Brando.Repo.insert!(%Brando.Files.File{filename: "harbour-raw.mp4", filesize: 1, config_target: "default"})
    uploaded = Factory.insert(:upload_video, title: "Opening titles", file_id: file.id)
    other = Factory.insert(:video, title: "Interview")

    {:ok, view, _html} = live(conn, "/admin/assets/videos?filter%3Apath=raw.mp4")

    assert has_element?(view, "#list-row-#{uploaded.id}")
    refute has_element?(view, "#list-row-#{other.id}")
  end

  test "rows show a video's size, length and source without its query, and follow the folder in view", %{conn: conn} do
    {:ok, cfg} = Videos.get_config_for(%{config_target: "default"})
    scope = FolderBrowser.scope_for(cfg.upload_path)
    {:ok, _} = FolderBrowser.create_folder("Campaigns", scope)
    folder_id = FolderBrowser.folder_id_for("Campaigns", scope)

    insert = fn title, folder_id ->
      Brando.Repo.insert!(%Video{
        title: title,
        type: :external_file,
        source_url: "https://example.com/Launch%20film.mp4?signature=private-query",
        width: 1920,
        height: 1080,
        duration: "00:31",
        config_target: "default",
        folder_id: folder_id
      })
    end

    launch = insert.("Launch%20film.mp4", nil)
    tour = insert.("Studio tour", nil)
    campaign = insert.("Campaign film", folder_id)

    {:ok, view, html} = live(conn, "/admin/assets/videos")
    launch_row = "#list-row-#{launch.id}"
    assert has_element?(view, ~s(#{launch_row} input[name="title"][value="Launch film.mp4"]))
    assert has_element?(view, "#{launch_row} a", "example.com/Launch film.mp4")
    assert has_element?(view, launch_row, "1920 × 1080")
    assert has_element?(view, launch_row, "00:31")
    refute html =~ "private-query"
    assert has_element?(view, "#list-row-#{tour.id}")
    refute has_element?(view, "#list-row-#{campaign.id}")
    assert has_element?(view, ".image-picker-main-actions > span", "2 videos")

    {:ok, view, _html} = live(conn, "/admin/assets/videos?filter%3Apath=Studio+tour")
    assert has_element?(view, "#list-row-#{tour.id}")
    refute has_element?(view, launch_row)

    {:ok, view, _html} = live(conn, "/admin/assets/videos")
    view |> element(".folder-row", "Campaigns") |> render_click()
    assert_patch(view) =~ "folder_id=#{folder_id}"
    assert has_element?(view, ~s(#list-row-#{campaign.id} input[name="title"][value="Campaign film"]))
    refute has_element?(view, launch_row)
    assert has_element?(view, ".image-picker-main-actions > span", "1 video")
  end

  test "the Not in use filter offers to delete every unused video in the folder, after a confirmation", %{conn: conn} do
    {:ok, cfg} = Videos.get_config_for(%{config_target: "default"})
    folder_id = FolderBrowser.folder_id_for("Sweep", FolderBrowser.scope_for(cfg.upload_path))

    [used, unused] =
      for title <- ["Spring film", "Old showreel"], do: Factory.insert(:video, title: title, folder_id: folder_id)

    page = Factory.insert(:page, title: "Spring campaign")
    Brando.Content.create_identifier(Brando.Pages.Page, page)

    block =
      Brando.Repo.insert!(%Brando.Content.Block{
        type: :module,
        source: "Elixir.Brando.Pages.Page.Blocks",
        uid: Brando.Utils.generate_uid()
      })

    Brando.Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    Factory.insert(:ref, block_id: block.id, video_id: used.id)

    {:ok, view, _html} = live(conn, "/admin/assets/videos?filter:folder_id=#{folder_id}&filter:unused=true")
    refute has_element?(view, "button[phx-click=sweep_open]")
    assert has_element?(view, "#list-row-#{unused.id}")
    refute has_element?(view, "#list-row-#{used.id}")

    # The browser asks first, in a destructive dialog, and a cancel sends
    # nothing (assets/image-picker-delete-cancel.spec.js cancels one)
    delete = "[phx-click=delete_unused][data-confirm]:not([data-confirm=''])[data-confirm-destructive][data-confirm-ok]"
    view |> element(delete) |> render_click()
    render_async(view)
    assert Brando.Repo.get!(Video, unused.id).deleted_at
    refute Brando.Repo.get!(Video, used.id).deleted_at
    refute has_element?(view, "#list-row-#{unused.id}")
    refute has_element?(view, "button[phx-click=delete_unused]")
  end
end

defmodule Brando.Videos.ProviderLibrarySharingTest do
  # Audit NV6: the provider accounts are the installation's, so in a multi-site
  # installation what one site may list, add and delete at the provider follows
  # the sites' provider library groups.
  # Not async: sets Brando.Videos.ProviderHoldings, Mux, Vimeo, :repo_module for the node; changes
  # the Logger configuration; registers the sites nv-alpha to nv-delta, fixed keys, creates their
  # schemas and clears the tenant cache (Brando.Test.ProviderLibrarySharing.setup_sites/1)
  use Brando.ConnCase, async: false

  import Brando.Test.Support, only: [put_test_env: 2]

  import Brando.Test.ProviderLibrarySharing,
    only: [
      site: 4,
      environment: 2,
      environment: 3,
      as_site: 2,
      site_prefix: 1,
      superuser: 1,
      uploaded_here: 1,
      expire: 1,
      vimeo_video: 1,
      hold_lock: 3,
      release_lock: 3,
      lock_free?: 3
    ]

  import ExUnit.CaptureLog
  import Plug.Conn

  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Test.ProviderLibrarySharing
  alias Brando.Videos.ProviderHoldings
  alias Brando.Videos.ProviderLibrary
  alias Brando.Videos.Uploader
  alias Brando.Videos.Uploaders.Mux
  alias Brando.Videos.Uploaders.Vimeo
  alias Brando.Videos.Video

  # A repo of its own, to give the pool a short checkout deadline.
  defmodule ShortCheckoutRepo do
    use Ecto.Repo, otp_app: :brando, adapter: Ecto.Adapters.Postgres
  end

  setup {ProviderLibrarySharing, :setup_sites}

  describe "a site in no group" do
    test "gets no provider library, and adding is refused", %{sites: sites, user: user} do
      as_site(sites.alpha, fn ->
        assert ProviderLibrary.providers() == []
        assert {:error, {:unknown_strategy, :vimeo}} = ProviderLibrary.list(:vimeo)
        assert {:error, {:unknown_strategy, :vimeo}} = ProviderLibrary.import(:vimeo, "2", user)
        assert {:error, {:unknown_strategy, :vimeo}} = ProviderLibrary.import(:vimeo, "4", user)
        assert Repo.aggregate(Video, :count) == 1
      end)

      refute_received {:vimeo, _method, _path}
    end

    test "outside any site, nothing is offered", %{user: user} do
      assert Tenant.current_prefix() == nil
      assert ProviderLibrary.providers() == []
      assert {:error, {:unknown_strategy, :vimeo}} = ProviderLibrary.collections(:vimeo)
      assert {:error, {:unknown_strategy, :vimeo}} = ProviderLibrary.import(:vimeo, "4", user)
    end
  end

  describe "a site in a group" do
    test "gets the collections' names, without counts that take in other sites' videos", %{sites: sites} do
      as_site(sites.beta, fn ->
        assert ProviderLibrary.collections(:vimeo) == {:ok, [%{id: "7", name: "News", count: nil}]}
      end)

      as_site(sites.alpha, fn ->
        assert {:error, {:unknown_strategy, :vimeo}} = ProviderLibrary.collections(:vimeo)
      end)
    end

    test "a search within a folder reads a bounded number of pages", %{sites: sites} do
      me = self()

      # Each page of the account's search has more, and none of folder 7's
      Req.Test.stub(Vimeo, fn conn ->
        send(me, {:vimeo, conn.method, conn.request_path})

        case conn.request_path do
          "/me/videos" ->
            page = String.to_integer(conn.query_params["page"])
            Req.Test.json(conn, %{"paging" => %{"next" => "/me/videos?page=#{page + 1}"}, "data" => [vimeo_video("4")]})

          "/me/projects/7" ->
            Req.Test.json(conn, %{"uri" => "/users/1/projects/7"})
        end
      end)

      as_site(sites.beta, fn ->
        assert {:ok, %{items: [], next: next}} = ProviderLibrary.list(:vimeo, query: "harbour", collection: "7")
        assert next
      end)

      searches = Stream.repeatedly(fn -> receive do: ({:vimeo, "GET", "/me/videos"} -> 1), after: (0 -> nil) end)
      assert searches |> Enum.take_while(& &1) |> length() == 5
      assert_received {:vimeo, "GET", "/me/projects/7"}
    end

    test "lists what its group holds and what no site holds", %{sites: sites} do
      as_site(sites.beta, fn ->
        assert [%{strategy: :vimeo}] = ProviderLibrary.providers()
        assert {:ok, %{items: items}} = ProviderLibrary.list(:vimeo)
        assert Enum.map(items, & &1.remote_id) == ["2", "4"]
      end)

      as_site(sites.delta, fn ->
        assert {:ok, %{items: items}} = ProviderLibrary.list(:vimeo)
        assert items |> Enum.map(& &1.remote_id) |> Enum.sort() == ["3", "4"]
      end)
    end

    test "adds a video its group holds, and one no site holds", %{sites: sites, user: user} do
      as_site(sites.beta, fn ->
        assert {:ok, %Video{meta: %{"imported" => true}}} = ProviderLibrary.import(:vimeo, "2", user)
        assert {:ok, %Video{meta: %{"imported" => true}}} = ProviderLibrary.import(:vimeo, "4", user)
        assert Repo.aggregate(Video, :count) == 2
      end)
    end

    test "is refused another group's video or an isolated site's, by id", %{sites: sites, user: user} do
      as_site(sites.beta, fn ->
        assert {:error, :not_found} = ProviderLibrary.import(:vimeo, "1", user)
        assert {:error, :not_found} = ProviderLibrary.import(:vimeo, "3", user)
        assert Repo.aggregate(Video, :count) == 0
      end)

      as_site(sites.delta, fn ->
        assert {:error, :not_found} = ProviderLibrary.import(:vimeo, "2", user)
      end)

      # Refused before Vimeo is asked about it.
      refute_received {:vimeo, "GET", "/videos/" <> _id}
    end

    test "a video held both in and outside the group is shared", %{sites: sites, user: user} do
      as_site(sites.delta, fn -> uploaded_here("2") end)

      as_site(sites.beta, fn ->
        assert {:ok, %{items: items}} = ProviderLibrary.list(:vimeo)
        assert "2" in Enum.map(items, & &1.remote_id)
        assert {:ok, _video} = ProviderLibrary.import(:vimeo, "2", user)
      end)
    end

    test "a site that leaves the group stops sharing at once", %{sites: sites, user: user} do
      {:ok, _gamma} = Registry.put_provider_library_group(sites.gamma, "", :system)

      as_site(sites.beta, fn ->
        assert {:ok, %{items: items}} = ProviderLibrary.list(:vimeo)
        assert Enum.map(items, & &1.remote_id) == ["4"]
        assert {:error, :not_found} = ProviderLibrary.import(:vimeo, "2", user)
      end)
    end

    test "when it cannot be told who holds a video, none is listed or added", %{sites: sites, user: user} do
      broken = site("Broken", "nv-broken", "news", tables: :unreadable)
      assert broken.provider_library_group == "news"

      as_site(sites.beta, fn ->
        assert {:error, :holdings_unavailable} = ProviderLibrary.list(:vimeo)
        assert {:error, :holdings_unavailable} = ProviderLibrary.import(:vimeo, "4", user)
      end)
    end
  end

  describe "deleting at the provider" do
    test "is refused while another site holds the video", %{sites: sites, held: held, user: user} do
      as_site(sites.beta, fn -> {:ok, _added} = ProviderLibrary.import(:vimeo, "2", user) end)

      as_site(sites.gamma, fn ->
        assert Uploader.get_delete_timing(held.gamma) == :on_purge
        assert {:error, :held_by_another_site} = Uploader.delete_remote(held.gamma)
      end)

      refute_received {:vimeo, "DELETE", _path}

      # Once Beta's record is gone, Gamma's own delete reaches Vimeo.
      as_site(sites.beta, fn -> Repo.delete_all(Video) end)
      as_site(sites.gamma, fn -> assert :ok = Uploader.delete_remote(held.gamma) end)
      assert_received {:vimeo, "DELETE", "/videos/2"}
    end

    test "a soft-deleted record elsewhere still holds it", %{sites: sites, held: held} do
      as_site(sites.delta, fn ->
        "2" |> uploaded_here() |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      end)

      as_site(sites.gamma, fn ->
        assert {:error, :held_by_another_site} = Uploader.delete_remote(held.gamma)
      end)

      refute_received {:vimeo, "DELETE", _path}
    end

    test "the site's own other environments hold it, as another site's", %{sites: sites, held: held} do
      staging = environment(sites.gamma, "staging")
      Tenant.with_prefix(Tenant.prefix(sites.gamma, staging), fn -> uploaded_here("2") end)

      as_site(sites.gamma, fn -> assert {:error, :held_by_another_environment} = Uploader.delete_remote(held.gamma) end)
      refute_received {:vimeo, "DELETE", _path}
    end

    test "is refused when it cannot be told who holds it", %{sites: sites, held: held} do
      site("Broken", "nv-broken", nil, tables: :unreadable)

      as_site(sites.alpha, fn ->
        assert {:error, :holdings_unavailable} = Uploader.delete_remote(held.alpha)
      end)

      refute_received {:vimeo, "DELETE", _path}
    end
  end

  describe "a Mux upload still waiting for its asset" do
    setup do
      put_test_env(Mux, access_token_id: "id", access_token_secret: "secret", req_options: [plug: {Req.Test, Mux}])
      me = self()

      Req.Test.stub(Mux, fn conn ->
        send(me, {:mux, conn.method, conn.request_path})

        case {conn.method, conn.request_path} do
          {"GET", "/video/v1/assets"} ->
            Req.Test.json(conn, %{"data" => [mux_asset("uploading", "up-1"), mux_asset("free", nil)]})

          {"GET", "/video/v1/assets/" <> id} ->
            Req.Test.json(conn, %{"data" => mux_asset(id, if(id == "uploading", do: "up-1"))})
        end
      end)

      :ok
    end

    test "is held by the site uploading it", %{sites: sites, user: user} do
      # Delta's upload: Mux has made the asset, and its webhook has not come.
      as_site(sites.delta, fn ->
        Repo.insert!(%Video{
          type: :mux,
          title: "Uploading",
          status: :uploading,
          meta: %{"provider" => "mux", "mux" => %{"upload_id" => "up-1"}}
        })
      end)

      as_site(sites.beta, fn ->
        assert {:ok, %{items: [item]}} = ProviderLibrary.list(:mux)
        assert item.remote_id == "free"
        refute Map.has_key?(item, :holding_keys)
        assert {:error, :not_found} = ProviderLibrary.import(:mux, "uploading", user)
        assert Repo.aggregate(Video, :count) == 0
      end)

      as_site(sites.delta, fn ->
        assert {:ok, %{items: items}} = ProviderLibrary.list(:mux)
        assert Enum.map(items, & &1.remote_id) == ["uploading", "free"]
        assert {:ok, %Video{meta: %{"imported" => true}}} = ProviderLibrary.import(:mux, "free", user)
      end)
    end

    test "is the site's own record, listed and added as that", %{sites: sites, user: user} do
      upload =
        as_site(sites.delta, fn ->
          Repo.insert!(%Video{
            type: :mux,
            title: "Uploading",
            status: :uploading,
            meta: %{"provider" => "mux", "mux" => %{"upload_id" => "up-1"}}
          })
        end)

      for mode <- [:multi, :single] do
        put_test_env(:tenancy_mode, mode)

        as_site(sites.delta, fn ->
          assert {:ok, %{items: items}} = ProviderLibrary.list(:mux)
          assert %{"uploading" => upload.id, "free" => nil} == Map.new(items, &{&1.remote_id, &1.video_id})

          count = Repo.aggregate(Video, :count)
          assert {:ok, %Video{id: id}} = ProviderLibrary.import(:mux, "uploading", user)
          assert id == upload.id
          assert Repo.aggregate(Video, :count) == count
        end)
      end
    end

    test "a site's own asset is added without asking Mux about it", %{sites: sites, user: user} do
      as_site(sites.beta, fn ->
        assert {:ok, %Video{id: id}} = ProviderLibrary.import(:mux, "free", user)
        assert_received {:mux, "GET", "/video/v1/assets/free"}
        flush_mux()

        assert {:ok, %Video{id: ^id}} = ProviderLibrary.import(:mux, "free", user)
        refute_received {:mux, _method, _path}
      end)
    end
  end

  describe "a delete and an add of one video" do
    setup {ProviderLibrarySharing, :start_lock_conn}

    test "a delete waits while the video is being added", %{sites: sites, held: held, lock_conn: conn} do
      hold_lock(conn, "vimeo.video_id", "2")
      task = Task.async(fn -> as_site(sites.gamma, fn -> Uploader.delete_remote(held.gamma) end) end)

      refute_receive {:vimeo, "DELETE", _path}, 300
      release_lock(conn, "vimeo.video_id", "2")

      assert Task.await(task) == :ok
      assert_received {:vimeo, "DELETE", "/videos/2"}
    end

    test "an add waits while the video is being deleted", %{sites: sites, user: user, lock_conn: conn} do
      hold_lock(conn, "vimeo.video_id", "4")
      task = Task.async(fn -> as_site(sites.beta, fn -> ProviderLibrary.import(:vimeo, "4", user) end) end)

      refute_receive {:vimeo, "GET", "/videos/4"}, 300
      release_lock(conn, "vimeo.video_id", "4")

      assert {:ok, %Video{}} = Task.await(task)
      assert_received {:vimeo, "GET", "/videos/4"}
    end

    test "the provider is asked outside a transaction, and the lock ends with the call",
         %{sites: sites, held: held, user: user, lock_conn: conn} do
      me = self()

      Req.Test.stub(Vimeo, fn conn ->
        send(me, {:in_transaction?, conn.method, Repo.repo().in_transaction?()})

        case conn.method do
          "GET" -> Req.Test.json(conn, vimeo_video(Path.basename(conn.request_path)))
          "DELETE" -> send_resp(conn, 204, "")
        end
      end)

      as_site(sites.beta, fn -> assert {:ok, %Video{}} = ProviderLibrary.import(:vimeo, "4", user) end)
      assert_received {:in_transaction?, "GET", false}
      assert lock_free?(conn, "vimeo.video_id", "4")

      as_site(sites.alpha, fn -> assert :ok = Uploader.delete_remote(held.alpha) end)
      assert_received {:in_transaction?, "DELETE", false}
      assert lock_free?(conn, "vimeo.video_id", "1")
    end

    test "inside the caller's transaction, the lock lasts until that ends", %{sites: sites, held: held, lock_conn: conn} do
      as_site(sites.alpha, fn ->
        Repo.transaction(fn ->
          assert :ok = Uploader.delete_remote(held.alpha)
          refute lock_free?(conn, "vimeo.video_id", "1")
        end)
      end)
    end

    test "a lock held too long is an error, and the delete is kept for the next purge",
         %{sites: sites, held: held, user: user, lock_conn: conn} do
      put_test_env(Brando.Videos.ProviderHoldings, lock_timeout: 200)
      hold_lock(conn, "vimeo.video_id", "4")
      hold_lock(conn, "vimeo.video_id", "1")

      as_site(sites.beta, fn -> assert {:error, :busy} = ProviderLibrary.import(:vimeo, "4", user) end)
      as_site(sites.alpha, fn -> assert {:error, :busy} = Uploader.delete_remote(held.alpha) end)

      as_site(sites.alpha, fn ->
        expire(held.alpha)
        Brando.SoftDelete.Query.clean_up_soft_deletions()
        assert Repo.aggregate(Video, :count) == 1
      end)

      refute_received {:vimeo, "GET", "/videos/4"}
      refute_received {:vimeo, "DELETE", _path}

      release_lock(conn, "vimeo.video_id", "1")

      as_site(sites.alpha, fn ->
        Brando.SoftDelete.Query.clean_up_soft_deletions()
        assert Repo.aggregate(Video, :count) == 0
      end)

      assert_received {:vimeo, "DELETE", "/videos/1"}
    end

    # A pool drops a checkout that outlasts its deadline (15 s by default, the
    # repo's `:timeout`) and closes its connection, which ends the session's
    # lock. Here the deadline is 200 ms.
    test "the lock is held for as long as the call takes, past the pool's checkout deadline", %{lock_conn: conn} do
      use_short_checkout_repo()

      assert ProviderHoldings.with_video_lock("vimeo.video_id", "slow", fn ->
               Process.sleep(500)
               lock_free?(conn, "vimeo.video_id", "slow")
             end) == false

      assert lock_free?(conn, "vimeo.video_id", "slow")
    end

    test "a wait past the pool's checkout deadline is still :busy", %{lock_conn: conn} do
      use_short_checkout_repo()
      put_test_env(Brando.Videos.ProviderHoldings, lock_timeout: 500)
      hold_lock(conn, "vimeo.video_id", "slow")

      assert {:error, :busy} = ProviderHoldings.with_video_lock("vimeo.video_id", "slow", fn -> :ran end)
    end
  end

  describe "a delete with delete_remote_on: :on_delete" do
    setup {ProviderLibrarySharing, :start_lock_conn}

    setup do
      put_test_env(Vimeo,
        access_token: "vimeo-token",
        delete_remote_on: :on_delete,
        req_options: [plug: {Req.Test, Vimeo}]
      )

      me = self()

      Req.Test.stub(Vimeo, fn conn ->
        send(me, {:vimeo_delete, conn.request_path, Repo.repo().in_transaction?(), Tenant.current_prefix()})
        send_resp(conn, 204, "")
      end)

      :ok
    end

    for authorization_mode <- [:legacy, :groups], tenancy_mode <- [:none, :multi] do
      @authorization_mode authorization_mode
      @tenancy_mode tenancy_mode

      test "asks the provider once it has committed, #{authorization_mode} authorization, #{tenancy_mode} tenancy",
           %{sites: sites, held: held} do
        put_test_env(:tenancy_mode, @tenancy_mode)
        superuser = superuser(@authorization_mode)

        {video, prefix} =
          case @tenancy_mode do
            :none -> {uploaded_here("5"), nil}
            :multi -> {held.alpha, site_prefix(sites.alpha)}
          end

        in_prefix(prefix, fn -> assert {:ok, _video} = Brando.Videos.delete_video(video.id, superuser) end)

        path = "/videos/#{video.remote_id}"
        assert_received {:vimeo_delete, ^path, false, ^prefix}
      end
    end

    test "a delete rolled back is not made at the provider", %{sites: sites, held: held} do
      superuser = superuser(:groups)

      as_site(sites.alpha, fn ->
        assert {:error, :undone} =
                 Repo.transaction(fn ->
                   {:ok, _video} = Brando.Videos.delete_video(held.alpha.id, superuser)
                   Repo.rollback(:undone)
                 end)
      end)

      refute_received {:vimeo_delete, _path, _in_transaction?, _prefix}
    end

    test "a video whose lock is busy is deleted at the provider later", %{sites: sites, held: held, lock_conn: conn} do
      put_test_env(Brando.Videos.ProviderHoldings, lock_timeout: 200)
      hold_lock(conn, "vimeo.video_id", "1")
      Logger.put_module_level(Brando.Videos, :info)
      on_exit(fn -> Logger.delete_module_level(Brando.Videos) end)

      Oban.Testing.with_testing_mode(:manual, fn ->
        log =
          capture_log([level: :info], fn ->
            as_site(sites.alpha, fn -> assert {:ok, _video} = Brando.Videos.delete_video(held.alpha.id, :system) end)
          end)

        refute_received {:vimeo_delete, _path, _in_transaction?, _prefix}
        assert log =~ "Video #{held.alpha.id}"
        assert log =~ "busy"

        [job] = all_enqueued(worker: Brando.Worker.VideoRemoteDelete)
        assert job.args["video_id"] == held.alpha.id

        release_lock(conn, "vimeo.video_id", "1")
        assert :ok = perform_job(Brando.Worker.VideoRemoteDelete, job.args)
      end)

      assert_received {:vimeo_delete, "/videos/1", _in_transaction?, _prefix}
    end
  end

  describe "an environment being created or copied" do
    test "holds nothing until its schema is there", %{sites: sites, held: held, user: user} do
      pending = site("Pending", "nv-pending", "news", schema: false)
      environment(pending, "staging", tables: false)

      as_site(sites.beta, fn ->
        assert {:ok, %{items: items}} = ProviderLibrary.list(:vimeo)
        assert Enum.map(items, & &1.remote_id) == ["2", "4"]
        assert {:ok, _video} = ProviderLibrary.import(:vimeo, "4", user)
      end)

      as_site(sites.alpha, fn -> assert :ok = Uploader.delete_remote(held.alpha) end)
      assert_received {:vimeo, "DELETE", "/videos/1"}
    end

    test "an unreadable holding leaves the editor's transaction usable", %{sites: sites, held: held} do
      site("Broken", "nv-broken", nil, tables: :unreadable)

      as_site(sites.alpha, fn ->
        assert {:ok, 1} =
                 Repo.transaction(fn ->
                   assert {:error, :holdings_unavailable} = Uploader.delete_remote(held.alpha)
                   Repo.aggregate(Video, :count)
                 end)
      end)
    end
  end

  defp in_prefix(nil, fun), do: fun.()
  defp in_prefix(prefix, fun), do: Tenant.with_prefix(prefix, fun)

  defp use_short_checkout_repo do
    config = Keyword.drop(Repo.repo().config(), [:pool, :ownership_pool, :pool_size, :name])
    start_supervised!({ShortCheckoutRepo, Keyword.merge(config, pool_size: 2, timeout: 200)})
    put_test_env(:repo_module, ShortCheckoutRepo)
  end

  defp flush_mux do
    receive do
      {:mux, _method, _path} -> flush_mux()
    after
      0 -> :ok
    end
  end

  defp mux_asset(id, upload_id) do
    Map.reject(
      %{
        "id" => id,
        "status" => "ready",
        "upload_id" => upload_id,
        "passthrough" => "Asset #{id}",
        "playback_ids" => [%{"id" => "pb-#{id}", "policy" => "public"}],
        "tracks" => []
      },
      fn {_key, value} -> is_nil(value) end
    )
  end
end

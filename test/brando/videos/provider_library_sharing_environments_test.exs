defmodule Brando.Videos.ProviderLibrarySharingEnvironmentsTest do
  # Audit NV6, continued from Brando.Videos.ProviderLibrarySharingTest: purging
  # soft-deleted videos, a site's named environments, single-site
  # installations and choosing a site's group.
  # Not async: sets Mux, Vimeo, :site_key for the node; changes the Logger configuration; registers
  # the sites nv-alpha to nv-delta, fixed keys, creates their schemas and clears the tenant cache
  # (Brando.Test.ProviderLibrarySharing.setup_sites/1)
  use Brando.ConnCase, async: false

  import Brando.Test.Support, only: [put_test_env: 2]

  import Brando.Test.ProviderLibrarySharing,
    only: [
      site: 4,
      environment: 2,
      environment: 3,
      content_tables: 0,
      clone_table: 2,
      as_site: 2,
      site_prefix: 1,
      superuser: 1,
      expire: 1,
      start_lock_conn: 1,
      lock_free?: 3
    ]

  import ExUnit.CaptureLog
  import Plug.Conn

  alias Brando.Authorization.Migration
  alias Brando.Factory
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Test.HangingProvider
  alias Brando.Test.ProviderLibrarySharing
  alias Brando.Videos.ProviderLibrary
  alias Brando.Videos.Uploader
  alias Brando.Videos.Uploaders.Mux
  alias Brando.Videos.Uploaders.Vimeo
  alias Brando.Videos.Video
  alias Ecto.Adapters.SQL

  setup {ProviderLibrarySharing, :setup_sites}

  describe "purging soft-deleted videos" do
    test "an environment whose purge fails does not stop the others, and the job fails", %{sites: sites} do
      old = DateTime.add(DateTime.utc_now(:second), -31, :day)

      # In every environment the images table is gone, which fails that
      # schema's purge, and an expired page, a later schema, waits
      for {_name, site} <- sites do
        SQL.query!(Repo.repo(), ~s(DROP TABLE "#{site_prefix(site)}"."images" CASCADE))
        as_site(site, fn -> Factory.insert(:page, deleted_at: old) end)
      end

      log = capture_log(fn -> assert {:error, _} = perform_job(Brando.Worker.SoftDeletePurger, %{}) end)

      for {_name, site} <- sites do
        assert log =~ "Purging Brando.Images.Image in site #{site.key}, environment production failed: undefined_table"
        as_site(site, fn -> assert Repo.aggregate(Brando.Pages.Page, :count) == 0 end)
      end
    end

    test "keeps a video whose holders cannot be told, for the next run", %{sites: sites, held: held} do
      broken = site("Broken", "nv-broken", nil, tables: :unreadable)
      as_site(sites.alpha, fn -> expire(held.alpha) end)

      as_site(sites.alpha, fn ->
        Brando.SoftDelete.Query.clean_up_soft_deletions()
        assert Repo.aggregate(Video, :count) == 1
      end)

      refute_received {:vimeo, "DELETE", _path}

      [environment] = broken.environments
      SQL.query!(Repo.repo(), ~s(DROP TABLE "#{Tenant.prefix(broken, environment)}"."videos"))

      as_site(sites.alpha, fn ->
        Brando.SoftDelete.Query.clean_up_soft_deletions()
        assert Repo.aggregate(Video, :count) == 0
      end)

      assert_received {:vimeo, "DELETE", "/videos/1"}
    end

    test "deletes a video another site holds, and leaves it at the provider", %{sites: sites, held: held, user: user} do
      as_site(sites.beta, fn -> {:ok, _added} = ProviderLibrary.import(:vimeo, "2", user) end)
      as_site(sites.gamma, fn -> expire(held.gamma) end)

      as_site(sites.gamma, fn ->
        Brando.SoftDelete.Query.clean_up_soft_deletions()
        assert Repo.aggregate(Video, :count) == 0
      end)

      refute_received {:vimeo, "DELETE", _path}
    end

    # Each call to a provider that hangs waits out its client's timeout, and
    # the purger has one deadline for every environment.
    test "asks a provider that cannot be reached once in a run, for every environment", %{sites: sites, held: held} do
      put_test_env(Vimeo, access_token: "vimeo-token", req_options: [plug: {Req.Test, Vimeo}, retry: false])

      for {site, video} <- [alpha: held.alpha, gamma: held.gamma, delta: held.delta],
          do: as_site(sites[site], fn -> expire(video) end)

      me = self()

      Req.Test.stub(Vimeo, fn conn ->
        send(me, {:vimeo, conn.method, conn.request_path})
        Req.Test.transport_error(conn, :timeout)
      end)

      capture_log(fn -> assert :ok = perform_job(Brando.Worker.SoftDeletePurger, %{}) end)

      assert_received {:vimeo, "DELETE", _path}
      refute_received {:vimeo, "DELETE", _path}
      for site <- [:alpha, :gamma, :delta], do: as_site(sites[site], fn -> assert Repo.aggregate(Video, :count) == 1 end)

      # The next run asks again.
      Req.Test.stub(Vimeo, fn conn ->
        send(me, {:vimeo, conn.method, conn.request_path})
        send_resp(conn, 204, "")
      end)

      assert :ok = perform_job(Brando.Worker.SoftDeletePurger, %{})

      for path <- ["/videos/1", "/videos/2", "/videos/3"], do: assert_received({:vimeo, "DELETE", ^path})
      for site <- [:alpha, :gamma, :delta], do: as_site(sites[site], fn -> assert Repo.aggregate(Video, :count) == 0 end)
    end

    # #3457: a provider that never completes the connect, such as one behind
    # a firewall that drops its packets. The delete gives up at its connect
    # timeout, set low here so the test need not wait 5 seconds, and the
    # purge goes on within its deadline.
    test "gives up on a provider that never answers the connect, and purges everything else", %{sites: sites, held: held} do
      HangingProvider.route(HangingProvider.unanswered_connect())
      me = self()

      put_test_env(Vimeo,
        access_token: "vimeo-token",
        delete_connect_timeout: 200,
        req_options: [adapter: HangingProvider, retry: false]
      )

      put_test_env(Mux,
        access_token_id: "id",
        access_token_secret: "secret",
        req_options: [plug: {Req.Test, Mux}, retry: false]
      )

      Req.Test.stub(Mux, fn conn ->
        send(me, {:mux, conn.method, conn.request_path})
        send_resp(conn, 204, "")
      end)

      for {site, video} <- [alpha: held.alpha, gamma: held.gamma, delta: held.delta] do
        as_site(sites[site], fn ->
          expire(video)
          expire(mux_uploaded_here("asset-#{site}"))
          Factory.insert(:image, deleted_at: DateTime.add(DateTime.utc_now(:second), -31, :day))
        end)
      end

      started = System.monotonic_time(:millisecond)
      capture_log(fn -> assert :ok = perform_job(Brando.Worker.SoftDeletePurger, %{}) end)
      assert System.monotonic_time(:millisecond) - started < 2_000

      # Asked once, and kept for the next run, in every environment.
      assert_received {:hanging_provider, "DELETE", _path}
      refute_received {:hanging_provider, "DELETE", _path}

      for site <- [:alpha, :gamma, :delta] do
        assert_received {:mux, "DELETE", "/video/v1/assets/asset-" <> _site}

        as_site(sites[site], fn ->
          assert [%Video{type: :vimeo_account}] = Repo.all(Video)
          assert Repo.aggregate(Brando.Images.Image, :count) == 0
        end)
      end
    end
  end

  # #3420: an environment copied from another has the same remote videos, so
  # one environment's delete must not take the video from the others.
  describe "a site's named environments" do
    setup %{sites: sites} do
      put_test_env(Mux, access_token_id: "id", access_token_secret: "secret", req_options: [plug: {Req.Test, Mux}])
      # With `:single` tenancy, alpha is the installation's site.
      put_test_env(:site_key, sites.alpha.key)
      Logger.put_module_level(Uploader, :info)
      on_exit(fn -> Logger.delete_module_level(Uploader) end)
      me = self()

      Req.Test.stub(Mux, fn conn ->
        send(me, {:mux, conn.method, conn.request_path, Tenant.current_prefix()})
        send_resp(conn, 204, "")
      end)

      # Production uploaded the asset, and staging was copied from it.
      staging = environment(sites.alpha, "staging")
      production_prefix = site_prefix(sites.alpha)
      staging_prefix = Tenant.prefix(sites.alpha, staging)

      {:ok,
       production: Tenant.with_prefix(production_prefix, fn -> mux_uploaded_here("asset-1") end),
       staging: Tenant.with_prefix(staging_prefix, fn -> mux_uploaded_here("asset-1") end),
       production_prefix: production_prefix,
       staging_prefix: staging_prefix}
    end

    for tenancy_mode <- [:single, :multi] do
      @tenancy_mode tenancy_mode

      test "a purge in staging leaves production's video at the provider, #{tenancy_mode} tenancy", context do
        put_test_env(:tenancy_mode, @tenancy_mode)
        Tenant.with_prefix(context.staging_prefix, fn -> expire(context.staging) end)

        log =
          capture_log([level: :info], fn ->
            Tenant.with_prefix(context.staging_prefix, fn ->
              Brando.SoftDelete.Query.clean_up_soft_deletions()
              assert Repo.aggregate(Video, :count) == 0
            end)
          end)

        refute_received {:mux, "DELETE", _path, _prefix}
        assert log =~ "Video #{context.staging.id} left at its provider: held_by_another_environment"
        assert log =~ context.production_prefix

        # Production still plays it, and once it is the last holder its own
        # purge deletes the asset at Mux.
        Tenant.with_prefix(context.production_prefix, fn ->
          assert Repo.get!(Video, context.production.id).deleted_at == nil
          expire(context.production)
          Brando.SoftDelete.Query.clean_up_soft_deletions()
          refute Repo.get(Video, context.production.id)
        end)

        production_prefix = context.production_prefix
        assert_received {:mux, "DELETE", "/video/v1/assets/asset-1", ^production_prefix}
      end
    end

    for authorization_mode <- [:legacy, :groups] do
      @authorization_mode authorization_mode

      test "with delete_remote_on: :on_delete, only the last holder's delete reaches the provider, " <>
             "#{authorization_mode} authorization",
           context do
        put_test_env(:tenancy_mode, :single)

        put_test_env(Mux,
          access_token_id: "id",
          access_token_secret: "secret",
          delete_remote_on: :on_delete,
          req_options: [plug: {Req.Test, Mux}]
        )

        superuser = superuser(@authorization_mode)

        Tenant.with_prefix(context.staging_prefix, fn ->
          assert {:ok, _video} = Brando.Videos.delete_video(context.staging.id, superuser)
        end)

        refute_received {:mux, "DELETE", _path, _prefix}

        # Staging's record is soft-deleted, and its purge will not ask the
        # provider, so it no longer holds the video from production.
        Tenant.with_prefix(context.staging_prefix, fn ->
          assert Repo.get!(Video, context.staging.id).deleted_at
        end)

        Tenant.with_prefix(context.production_prefix, fn ->
          assert {:ok, _video} = Brando.Videos.delete_video(context.production.id, superuser)
        end)

        production_prefix = context.production_prefix
        assert_received {:mux, "DELETE", "/video/v1/assets/asset-1", ^production_prefix}
      end
    end

    test "with delete_remote_on: :on_purge, a soft-deleted record in another environment still holds it", context do
      put_test_env(:tenancy_mode, :single)

      Tenant.with_prefix(context.staging_prefix, fn ->
        context.staging |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      end)

      Tenant.with_prefix(context.production_prefix, fn ->
        assert {:error, :held_by_another_environment} = Uploader.delete_remote(context.production)
      end)

      refute_received {:mux, "DELETE", _path, _prefix}
    end

    test "with delete_remote_on: :on_delete, an environment with a live record besides a deleted one still holds it",
         context do
      put_test_env(:tenancy_mode, :single)

      put_test_env(Mux,
        access_token_id: "id",
        access_token_secret: "secret",
        delete_remote_on: :on_delete,
        req_options: [plug: {Req.Test, Mux}]
      )

      Tenant.with_prefix(context.staging_prefix, fn ->
        "asset-1" |> mux_uploaded_here() |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      end)

      Tenant.with_prefix(context.production_prefix, fn ->
        assert {:error, :held_by_another_environment} = Uploader.delete_remote(context.production)
      end)

      refute_received {:mux, "DELETE", _path, _prefix}
    end

    test "with delete_remote_on: :on_delete, another site's soft-deleted record still holds it", context do
      put_test_env(:tenancy_mode, :multi)

      put_test_env(Mux,
        access_token_id: "id",
        access_token_secret: "secret",
        delete_remote_on: :on_delete,
        req_options: [plug: {Req.Test, Mux}]
      )

      Tenant.with_prefix(context.staging_prefix, fn -> Repo.delete_all(Video) end)

      as_site(context.sites.gamma, fn ->
        "asset-1" |> mux_uploaded_here() |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      end)

      Tenant.with_prefix(context.production_prefix, fn ->
        assert {:error, :held_by_another_site} = Uploader.delete_remote(context.production)
      end)

      refute_received {:mux, "DELETE", _path, _prefix}
    end

    # Two purges of one video, in two environments, must not both read the
    # other's row and both leave the video at the provider: the row is purged
    # before the lock is given back, so the next purge does not see it.
    for tenancy_mode <- [:single, :multi] do
      @tenancy_mode tenancy_mode

      test "a purge deletes its row while it holds the video's lock, #{tenancy_mode} tenancy", context do
        put_test_env(:tenancy_mode, @tenancy_mode)
        {:ok, lock_conn: conn} = start_lock_conn(context)
        Tenant.with_prefix(context.staging_prefix, fn -> expire(context.staging) end)

        me = self()
        staging_id = context.staging.id
        handler = {__MODULE__, :purge_lock, make_ref()}

        :telemetry.attach(
          handler,
          Repo.repo().config()[:telemetry_prefix] ++ [:query],
          fn _event, _measurements, metadata, _config ->
            # Staging's row, by its id.
            if metadata.source == "videos" and String.starts_with?(metadata.query, "DELETE") and
                 staging_id in List.flatten(metadata.params),
               do: send(me, {:staging_row_deleted, lock_free?(conn, "mux.asset_id", "asset-1")})
          end,
          nil
        )

        on_exit(fn -> :telemetry.detach(handler) end)

        Tenant.with_prefix(context.staging_prefix, fn ->
          Brando.SoftDelete.Query.clean_up_soft_deletions()
          assert Repo.aggregate(Video, :count) == 0
        end)

        assert_received {:staging_row_deleted, false}
        refute_received {:mux, "DELETE", _path, _prefix}
        assert lock_free?(conn, "mux.asset_id", "asset-1")
      end
    end

    # Only a live record of the restoring environment refuses a restore from
    # the trash: production's record is the copy staging was made from.
    for tenancy_mode <- [:single, :multi], authorization_mode <- [:legacy, :groups] do
      @tenancy_mode tenancy_mode
      @authorization_mode authorization_mode

      test "a restore is refused while a live record of the environment plays the video, " <>
             "#{tenancy_mode} tenancy, #{authorization_mode} authorization",
           context do
        put_test_env(:tenancy_mode, @tenancy_mode)
        superuser = superuser(@authorization_mode)

        Tenant.with_prefix(context.staging_prefix, fn ->
          deleted = context.staging |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
          assert {:ok, %Video{deleted_at: nil} = restored} = Brando.Authorization.Boundary.restore(superuser, deleted)

          deleted = restored |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
          live = Repo.insert!(%Video{type: :mux, title: "Added again", status: :ready, meta: imported_meta()})

          assert {:error, {:recorded_here, %Video{id: live_id}}} =
                   Brando.Authorization.Boundary.restore(superuser, deleted)

          assert live_id == live.id
          assert Repo.get!(Video, deleted.id).deleted_at
        end)
      end
    end

    test "another site's environments do not count as the site's own", context do
      gamma_prefix = site_prefix(context.sites.gamma)
      gamma = Tenant.with_prefix(gamma_prefix, fn -> mux_uploaded_here("asset-2") end)

      for mode <- [:single, :multi] do
        put_test_env(:tenancy_mode, mode)

        # Alpha's two environments hold asset-1, not gamma's asset-2.
        Tenant.with_prefix(gamma_prefix, fn -> assert :ok = Uploader.delete_remote(gamma) end)
        assert_received {:mux, "DELETE", "/video/v1/assets/asset-2", ^gamma_prefix}

        # Alpha's staging is alpha's own, not another site.
        Tenant.with_prefix(context.production_prefix, fn ->
          assert {:error, :held_by_another_environment} = Uploader.delete_remote(context.production)
        end)

        refute_received {:mux, "DELETE", "/video/v1/assets/asset-1", _prefix}
      end

      # With one site, alpha's staging does not hold gamma's video, nor gamma
      # alpha's: only the deleting site's environments are read.
      put_test_env(:tenancy_mode, :single)
      Tenant.with_prefix(gamma_prefix, fn -> mux_uploaded_here("asset-3") end)
      alpha = Tenant.with_prefix(context.production_prefix, fn -> mux_uploaded_here("asset-3") end)

      Tenant.with_prefix(context.production_prefix, fn -> assert :ok = Uploader.delete_remote(alpha) end)
      assert_received {:mux, "DELETE", "/video/v1/assets/asset-3", _prefix}
    end

    test "held by another site and by another environment of its own, another site's holding is told", context do
      put_test_env(:tenancy_mode, :multi)
      as_site(context.sites.gamma, fn -> mux_uploaded_here("asset-1") end)

      log =
        capture_log([level: :info], fn ->
          Tenant.with_prefix(context.production_prefix, fn ->
            assert {:error, :held_by_another_site} = Uploader.delete_remote(context.production)
          end)
        end)

      assert log =~ "Video #{context.production.id} left at its provider: held_by_another_site"
      refute_received {:mux, "DELETE", _path, _prefix}
    end

    test "an archive does not hold it", context do
      archive = context.production_prefix <> "_archive_20260101000000"
      SQL.query!(Repo.repo(), ~s(CREATE SCHEMA "#{archive}"))
      Enum.each(content_tables(), &clone_table(archive, &1))
      video = Tenant.with_prefix(context.production_prefix, fn -> mux_uploaded_here("asset-2") end)

      SQL.query!(
        Repo.repo(),
        ~s(INSERT INTO "#{archive}"."videos" SELECT * FROM "#{context.production_prefix}"."videos" WHERE id = $1),
        [video.id]
      )

      put_test_env(:tenancy_mode, :single)
      Tenant.with_prefix(context.production_prefix, fn -> assert :ok = Uploader.delete_remote(video) end)
      assert_received {:mux, "DELETE", "/video/v1/assets/asset-2", _prefix}
    end

    test "is refused when one of the site's environments cannot be read", context do
      put_test_env(:tenancy_mode, :single)
      environment(context.sites.alpha, "broken", tables: :unreadable)
      Tenant.with_prefix(context.staging_prefix, fn -> expire(context.staging) end)

      Tenant.with_prefix(context.staging_prefix, fn ->
        assert {:error, :holdings_unavailable} = Uploader.delete_remote(context.staging)
        Brando.SoftDelete.Query.clean_up_soft_deletions()
        assert Repo.aggregate(Video, :count) == 1
      end)

      refute_received {:mux, "DELETE", _path, _prefix}
    end

    # #3436: the video added again in the environment that deleted it.
    for tenancy_mode <- [:single, :multi] do
      @tenancy_mode tenancy_mode

      test "a live record in the purging environment holds it, #{tenancy_mode} tenancy", context do
        put_test_env(:tenancy_mode, @tenancy_mode)
        Tenant.with_prefix(context.production_prefix, fn -> Repo.delete_all(Video) end)

        log =
          capture_log([level: :info], fn ->
            Tenant.with_prefix(context.staging_prefix, fn ->
              expire(context.staging)
              "asset-1" |> mux_uploaded_here() |> Ecto.Changeset.change(meta: imported_meta()) |> Repo.update!()
              Brando.SoftDelete.Query.clean_up_soft_deletions()
              assert Repo.aggregate(Video, :count) == 1
            end)
          end)

        refute_received {:mux, "DELETE", _path, _prefix}
        assert log =~ "Video #{context.staging.id} left at its provider: held_in_this_environment"
      end
    end

    test "without named environments, deletes as before" do
      put_test_env(:tenancy_mode, :none)
      video = mux_uploaded_here("asset-1")

      assert :ok = Uploader.delete_remote(video)
      assert_received {:mux, "DELETE", "/video/v1/assets/asset-1", nil}
    end
  end

  describe "single-site installations" do
    test "list and add the whole account, and delete as before", %{sites: sites, held: held, user: user} do
      for mode <- [:single, :none] do
        put_test_env(:tenancy_mode, mode)

        as_site(sites.alpha, fn ->
          assert [%{strategy: :vimeo}] = ProviderLibrary.providers()
          assert {:ok, %{items: items}} = ProviderLibrary.list(:vimeo)
          assert Enum.map(items, & &1.remote_id) == ~w(1 2 3 4)
          assert {:ok, %Video{}} = ProviderLibrary.import(:vimeo, "3", user)
          # Another site's record does not count without several sites.
          assert :ok = Uploader.delete_remote(held.gamma)
        end)

        assert_received {:vimeo, "DELETE", "/videos/2"}
      end
    end
  end

  describe "choosing a site's group" do
    test "only an installation superuser may, in legacy mode", %{sites: sites} do
      for role <- [:admin, :editor, :user] do
        assert {:error, changeset} =
                 Registry.put_provider_library_group(sites.alpha, "news", Factory.insert(:random_user, role: role))

        assert [provider_library_group: _message] = changeset.errors
      end

      assert {:error, _changeset} = Registry.put_provider_library_group(sites.alpha, "news", nil)
      assert Registry.get_site(sites.alpha.id).provider_library_group == nil

      superuser = Factory.insert(:random_user, role: :superuser)

      assert {:ok, %{provider_library_group: "news"}} =
               Registry.put_provider_library_group(sites.alpha, " news ", superuser)

      assert {:ok, %{provider_library_group: nil}} = Registry.put_provider_library_group(sites.alpha, "", superuser)

      assert {:error, changeset} = Registry.put_provider_library_group(sites.alpha, "News Room", superuser)
      assert [provider_library_group: _format] = changeset.errors
    end

    test "in groups mode, the Superuser group decides", %{sites: sites} do
      put_test_env(:authorization_mode, :groups)
      owner = Factory.insert(:random_user, role: :superuser)
      {:ok, _} = Migration.run()

      # Holds the legacy role, but is in no Superuser group.
      assert {:error, _changeset} =
               Registry.put_provider_library_group(sites.alpha, "news", Factory.insert(:random_user, role: :superuser))

      assert {:ok, %{provider_library_group: "news"}} = Registry.put_provider_library_group(sites.alpha, "news", owner)
    end

    test "its errors are in the editor's language", %{sites: sites} do
      superuser = Factory.insert(:random_user, role: :superuser)

      # A malformed key, and one too long.
      for group <- ["News Room", String.duplicate("a", 41)] do
        [en, no] =
          for locale <- ["en", "no"] do
            Gettext.with_locale(Brando.Gettext, locale, fn ->
              {:error, changeset} = Registry.put_provider_library_group(sites.alpha, group, superuser)
              assert [provider_library_group: {message, _opts}] = changeset.errors
              message
            end)
          end

        refute en == no
        refute en =~ "%{"
      end
    end

    test "an ordinary site update does not change it", %{sites: sites} do
      assert {:ok, site} = Registry.update_site(sites.beta, %{provider_library_group: nil, name: "Beta renamed"})
      assert site.provider_library_group == "news"
    end
  end

  defp mux_uploaded_here(asset_id) do
    Repo.insert!(%Video{
      type: :mux,
      title: "Asset #{asset_id}",
      status: :ready,
      meta: %{"provider" => "mux", "mux" => %{"asset_id" => asset_id, "playback_id" => "pb-#{asset_id}"}}
    })
  end

  defp imported_meta do
    %{"provider" => "mux", "imported" => true, "mux" => %{"asset_id" => "asset-1", "playback_id" => "pb-asset-1"}}
  end
end

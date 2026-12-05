defmodule Brando.Test.ProviderLibrarySharing do
  @moduledoc false
  # The sites, environments and videos the Brando.Videos.ProviderLibrarySharing*
  # tests share

  import Brando.Test.Support, only: [put_test_env: 2]
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Plug.Conn, only: [send_resp: 3]

  alias Brando.Authorization.Migration
  alias Brando.Factory
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry
  alias Brando.Videos.Uploaders.Bunny
  alias Brando.Videos.Uploaders.Cloudflare
  alias Brando.Videos.Uploaders.Mux
  alias Brando.Videos.Uploaders.Vimeo
  alias Brando.Videos.Video
  alias Ecto.Adapters.SQL
  alias Req.Test

  # Four sites in a multi-site installation, with Vimeo stubbed and a video
  # each site uploaded.
  def setup_sites(_context) do
    put_test_env(Mux, [])
    put_test_env(Bunny, [])
    put_test_env(Cloudflare, [])
    put_test_env(Vimeo, access_token: "vimeo-token", req_options: [plug: {Test, Vimeo}])
    put_test_env(:tenancy_mode, :multi)
    Cache.clear()

    me = self()

    Test.stub(Vimeo, fn conn ->
      send(me, {:vimeo, conn.method, conn.request_path})

      case {conn.method, conn.request_path} do
        {"GET", "/me/videos"} ->
          Test.json(conn, %{"paging" => %{"next" => nil}, "data" => Enum.map(~w(1 2 3 4), &vimeo_video/1)})

        {"GET", "/videos/" <> id} ->
          Test.json(conn, vimeo_video(id))

        {"GET", "/me/projects"} ->
          Test.json(conn, %{
            "paging" => %{"next" => nil},
            "data" => [
              %{
                "uri" => "/users/1/projects/7",
                "name" => "News",
                "metadata" => %{"connections" => %{"videos" => %{"total" => 4}}}
              }
            ]
          })

        {"DELETE", "/videos/" <> _id} ->
          send_resp(conn, 204, "")
      end
    end)

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Cache.clear()
    end)

    # Alpha is in no group; Beta and Gamma share "news"; Delta is in "other".
    alpha = site("Alpha", "nv-alpha", nil)
    beta = site("Beta", "nv-beta", "news")
    gamma = site("Gamma", "nv-gamma", "news")
    delta = site("Delta", "nv-delta", "other")

    # Uploaded through Brando by one site each, and "4" by nobody.
    held = %{
      alpha: uploaded(alpha, "1"),
      gamma: uploaded(gamma, "2"),
      delta: uploaded(delta, "3")
    }

    {:ok, user: Factory.insert(:random_user), sites: %{alpha: alpha, beta: beta, gamma: gamma, delta: delta}, held: held}
  end

  def site(name, key, group, opts \\ []) do
    {:ok, site} =
      Registry.create_site(%{
        name: name,
        key: key,
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    {:ok, site} = Registry.put_provider_library_group(site, group, :system)
    environment(site, "production", opts)
    Registry.get_site(site.id)
  end

  # The content tables' structure, as an environment has them. With
  # `tables: false`, a schema with none, as while an environment is created
  # or copied; with `schema: false`, no schema at all. With
  # `tables: :unreadable`, a `videos` table the holdings cannot read.
  def environment(site, key, opts \\ []) do
    {:ok, environment} = Registry.create_environment(site, %{name: key, key: key, live: key == "production"})
    prefix = Tenant.prefix(site, environment)

    if Keyword.get(opts, :schema, true) do
      SQL.query!(Repo.repo(), ~s(CREATE SCHEMA "#{prefix}"))

      case Keyword.get(opts, :tables, true) do
        true -> Enum.each(content_tables(), &clone_table(prefix, &1))
        false -> :ok
        :unreadable -> SQL.query!(Repo.repo(), ~s|CREATE TABLE "#{prefix}"."videos" (id bigint)|)
      end
    end

    environment
  end

  def content_tables do
    %{rows: rows} = SQL.query!(Repo.repo(), "SELECT tablename FROM pg_tables WHERE schemaname = 'public'")
    rows |> List.flatten() |> Enum.reject(&Tenant.SharedTables.member?/1)
  end

  def clone_table(prefix, table) do
    escaped = String.replace(table, "\"", "\"\"")
    SQL.query!(Repo.repo(), ~s|CREATE TABLE "#{prefix}"."#{escaped}" (LIKE public."#{escaped}" INCLUDING ALL)|)
  end

  def as_site(site, fun) do
    Tenant.with_prefix(site_prefix(site), fun)
  end

  def site_prefix(site) do
    site = Registry.get_site(site.id)
    environment = Enum.find(site.environments, & &1.live)
    Tenant.prefix(site, environment)
  end

  def superuser(:legacy), do: Factory.insert(:random_user, role: :superuser)

  def superuser(:groups) do
    put_test_env(:authorization_mode, :groups)
    superuser = Factory.insert(:random_user, role: :superuser)
    {:ok, _} = Migration.run()
    superuser
  end

  defp uploaded(site, remote_id), do: as_site(site, fn -> uploaded_here(remote_id) end)

  def uploaded_here(remote_id) do
    Repo.insert!(%Video{
      type: :vimeo_account,
      title: "Video #{remote_id}",
      remote_id: remote_id,
      status: :ready,
      meta: %{"provider" => "vimeo", "vimeo" => %{"video_id" => remote_id}}
    })
  end

  def expire(video) do
    video |> Ecto.Changeset.change(deleted_at: DateTime.add(DateTime.utc_now(:second), -31, :day)) |> Repo.update!()
  end

  def vimeo_video(id) do
    %{
      "uri" => "/videos/#{id}",
      "name" => "Video #{id}",
      "link" => "https://vimeo.com/#{id}",
      "status" => "available",
      "transcode" => %{"status" => "complete"},
      "width" => 1280,
      "height" => 720,
      "duration" => 30,
      "created_time" => "2026-09-01T10:00:00+00:00",
      "files" => [%{"quality" => "hls", "link" => "https://player.vimeo.com/external/#{id}.m3u8?s=x"}]
    }
  end

  # A session of its own, outside the sandbox, to hold and test locks with.
  def start_lock_conn(_context) do
    {:ok, conn} = Postgrex.start_link(Keyword.drop(Repo.repo().config(), [:pool, :ownership_pool, :pool_size, :name]))
    {:ok, lock_conn: conn}
  end

  # Another session holds the video's lock, as a delete or an add in progress.
  def hold_lock(conn, path, remote_id) do
    Postgrex.query!(conn, "SELECT pg_advisory_lock(hashtextextended($1, 0))", [lock_key(path, remote_id)])
  end

  def release_lock(conn, path, remote_id) do
    Postgrex.query!(conn, "SELECT pg_advisory_unlock(hashtextextended($1, 0))", [lock_key(path, remote_id)])
  end

  # Takes the lock and gives it back at once, if no other session holds it.
  def lock_free?(conn, path, remote_id) do
    case Postgrex.query!(conn, "SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [lock_key(path, remote_id)]) do
      %{rows: [[true]]} ->
        release_lock(conn, path, remote_id)
        true

      %{rows: [[false]]} ->
        false
    end
  end

  defp lock_key(path, remote_id), do: "brando:provider_video:#{path}:#{remote_id}"
end

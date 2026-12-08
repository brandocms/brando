defmodule Brando.Assets.SiteAssetsTest do
  # Not async: sets :media_path, :site_assets_path, :sites_path for the node; writes the shared and
  # tenant caches
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Assets.SiteAssets
  alias Brando.Assets.Vite.Manifest
  alias Brando.SiteAssetsFixtures
  alias Brando.Tenant

  setup do
    root = Path.join(System.tmp_dir!(), "brando-site-assets-#{System.unique_integer([:positive])}")
    media_path = Path.join(root, "media")
    sites_path = Path.join(root, "sites")
    site_assets_path = Path.join(root, "site_assets")

    put_test_env(:tenancy_mode, :none)
    put_test_env(:media_path, media_path)
    put_test_env(:sites_path, sites_path)
    put_test_env(:site_assets_path, site_assets_path)
    SiteAssets.invalidate_cache()

    on_exit(fn ->
      File.rm_rf(root)
      Tenant.put_prefix(nil)
      SiteAssets.invalidate_cache()
      Brando.Tenant.Cache.clear()
      :persistent_term.erase({:vite, "cache_manifest"})
      :persistent_term.erase({:vite, "critical_css"})
    end)

    %{root: root}
  end

  test "registers, activates, serves, and reverts a standalone set" do
    set_path = SiteAssetsFixtures.create_set(nil, "20260816_abc123", "standalone", "standalone.css")

    assert {:ok, registered} =
             SiteAssets.register_set(set_path, %{
               uploaded_at: "2026-08-16T12:30:00Z",
               revision: "abc123"
             })

    refute registered.active
    assert registered.file_count == 3
    assert registered.size > 0
    assert registered.metadata["revision"] == "abc123"
    assert SiteAssets.cached() == nil
    refute Brando.Plug.SiteAssets.call(conn("assets/20260816_abc123.js"), []).halted

    assert {:ok, active} = SiteAssets.activate_set(registered.id)
    assert active.active

    assert %{files: files, manifest: manifest} = SiteAssets.cached()
    assert MapSet.member?(files, "assets/20260816_abc123.js")
    assert manifest["src/main.js"]["file"] == "assets/20260816_abc123.js"

    served = Brando.Plug.SiteAssets.call(conn("assets/20260816_abc123.js"), [])
    assert served.halted
    assert served.status == 200
    assert served.resp_body == "standalone"

    parsed_manifest = Manifest.read(:app)
    assert parsed_manifest.entries.files == ["/assets/20260816_abc123.js"]
    assert parsed_manifest.entries.css_files == ["/assets/standalone.css"]

    assert :ok = SiteAssets.deactivate()
    assert SiteAssets.cached() == nil
    refute Brando.Plug.SiteAssets.call(conn("assets/20260816_abc123.js"), []).halted
  end

  test "sets_root/1 takes a site key as well as a site" do
    assert SiteAssets.sets_root("acme") == SiteAssets.sets_root(%Brando.Sites.Site{key: "acme"})
    assert_raise ArgumentError, fn -> SiteAssets.sets_root("../acme") end
  end

  test "activation validates manifests before replacing the current set" do
    first_path = SiteAssetsFixtures.create_set(nil, "first", "first", "first.css")
    assert {:ok, first} = SiteAssets.register_set(first_path)
    assert {:ok, _active} = SiteAssets.activate_set(first.id)

    invalid_path = Path.join(SiteAssets.sets_root(nil), "invalid")
    File.mkdir_p!(invalid_path)
    File.write!(Path.join(invalid_path, "manifest.json"), "not-json")

    assert {:ok, invalid} = SiteAssets.register_set(invalid_path)
    assert {:error, {:invalid_asset_manifest, _, _}} = SiteAssets.activate_set(invalid.id)
    assert SiteAssets.active_set().id == first.id
  end

  test "rejects registration outside the managed sets directory", %{root: root} do
    outside = Path.join(root, "outside")
    File.mkdir_p!(outside)

    assert {:error, {:invalid_asset_set_path, _, _}} = SiteAssets.register_set(outside)
  end

  test "isolates active files and manifests per site host" do
    put_test_env(:tenancy_mode, :multi)
    Brando.Tenant.Cache.clear()

    {:ok, acme} = SiteAssetsFixtures.create_site("Asset Acme", "asset-acme", "assets.acme.test")
    {:ok, beta} = SiteAssetsFixtures.create_site("Asset Beta", "asset-beta", "assets.beta.test")

    acme_path = SiteAssetsFixtures.create_set(acme, "acme-set", "acme-js", "acme.css")
    beta_path = SiteAssetsFixtures.create_set(beta, "beta-set", "beta-js", "beta.css")

    assert {:ok, acme_set} = SiteAssets.register_set(acme, acme_path, %{revision: "acme"})
    assert {:ok, beta_set} = SiteAssets.register_set(beta.key, beta_path, %{revision: "beta"})
    assert {:ok, _active} = SiteAssets.activate_set(acme_set.id)
    assert {:ok, _active} = SiteAssets.activate_set(beta_set.id)

    acme_conn = Brando.Plug.SiteAssets.call(conn("assets/acme-set.js", "assets.acme.test"), [])
    beta_conn = Brando.Plug.SiteAssets.call(conn("assets/beta-set.js", "assets.beta.test"), [])

    assert acme_conn.resp_body == "acme-js"
    assert beta_conn.resp_body == "beta-js"
    refute Brando.Plug.SiteAssets.call(conn("assets/acme-set.js", "assets.beta.test"), []).halted

    Tenant.put_prefix(Tenant.prefix(acme.key, "production"))
    assert Manifest.read(:app).entries.files == ["/assets/acme-set.js"]

    Tenant.put_prefix(Tenant.prefix(beta.key, "production"))
    assert Manifest.read(:app).entries.files == ["/assets/beta-set.js"]
  end

  # A sandboxed live preview's origin is opaque, so its module scripts and
  # fonts load cross-origin: the site's static files carry
  # `Access-Control-Allow-Origin: *`, with no credentials allowed, whichever
  # plug before the router sends them.
  describe "the cross-origin header" do
    test "is on the files of an active set" do
      set_path = SiteAssetsFixtures.create_set(nil, "20260816_cors", "standalone", "standalone.css")
      {:ok, registered} = SiteAssets.register_set(set_path, %{uploaded_at: "2026-08-16T12:30:00Z", revision: "c"})
      {:ok, _} = SiteAssets.activate_set(registered.id)

      served = Brando.Plug.SiteAssets.call(conn("assets/20260816_cors.js"), [])
      assert served.status == 200
      assert get_resp_header(served, "access-control-allow-origin") == ["*"]
      assert get_resp_header(served, "access-control-allow-credentials") == []
    end

    test "is on what the release's Plug.Static sends after it" do
      static = Plug.Static.init(at: "/", from: {:brando, "priv/static"}, only: ~w(js))

      sent =
        conn("js/livepreview_storage.js")
        |> Brando.Plug.SiteAssets.call([])
        |> Plug.Static.call(static)

      assert sent.status == 200
      assert get_resp_header(sent, "access-control-allow-origin") == ["*"]

      # Revalidated: the browser keeps the header it cached only if it is sent again
      etag = sent |> get_resp_header("etag") |> List.first()

      revalidated =
        conn("js/livepreview_storage.js")
        |> put_req_header("if-none-match", etag)
        |> Brando.Plug.SiteAssets.call([])
        |> Plug.Static.call(static)

      assert revalidated.status == 304
      assert get_resp_header(revalidated, "access-control-allow-origin") == ["*"]
    end

    test "is not on admin paths, previews, routed pages or misses" do
      for path <- ["admin/pages", "__livepreview/client-0.js", "__livepreview"] do
        sent = path |> conn() |> Brando.Plug.SiteAssets.call([]) |> send_resp(200, "")
        assert get_resp_header(sent, "access-control-allow-origin") == [], path
      end

      routed =
        conn("about")
        |> Brando.Plug.SiteAssets.call([])
        |> put_private(:phoenix_router, BrandoIntegrationWeb.Router)
        |> send_resp(200, "page")

      assert get_resp_header(routed, "access-control-allow-origin") == []

      missing = "assets/missing.js" |> conn() |> Brando.Plug.SiteAssets.call([]) |> send_resp(404, "")
      assert get_resp_header(missing, "access-control-allow-origin") == []
    end
  end

  defp conn(relative_path, host \\ "standalone.test") do
    :get
    |> Plug.Test.conn("https://#{host}/#{relative_path}")
    |> Map.put(:host, host)
  end
end

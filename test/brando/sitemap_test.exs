defmodule BrandoIntegrationWeb.Sitemap do
  import Brando.Sitemap
  alias Brando.Pages

  sitemap "pages" do
    Pages.list_pages(
      %{filter: %{has_url: true}, status: :published, select: [:title, :uri, :updated_at]},
      :stream
    )
    |> Stream.map(fn _entry ->
      page_url = Brando.Utils.hostname("index")

      lastmod = ~N[2023-08-10 10:00:00]

      url(%{
        priority: 0.7,
        changefreq: :weekly,
        loc: page_url,
        lastmod: lastmod
      })
    end)
  end
end

defmodule Brando.SitemapTest do
  # Not async: sets :environment_schema_cloner, :media_path, :sites_path, :tenant_migrator and 1
  # more for the node; creates tenant schemas; writes the shared and tenant caches; changes the Logger
  # configuration
  use ExUnit.Case, async: false
  use Brando.ConnCase
  alias Brando.Factory
  alias Brando.Pages
  alias Brando.Sitemap
  alias Sitemapper.URL

  test "url/1 percent-encodes loc once" do
    assert Sitemap.url(%{loc: "http://localhost/news/Some post"}).loc ==
             "http://localhost/news/Some%20post"

    assert Sitemap.url(%{loc: "http://localhost/news/Some%20post"}).loc ==
             "http://localhost/news/Some%20post"

    assert Sitemap.url(%{loc: "http://localhost/illustrators/eno-_janelle?x=1"}).loc ==
             "http://localhost/illustrators/eno-_janelle?x=1"
  end

  test "check_lastmod/1" do
    url = %URL{lastmod: ~N[2023-12-20 14:00:00], loc: "/"}
    checked_url = Sitemap.check_lastmod(url)
    assert DateTime.to_iso8601(checked_url.lastmod) == "2023-12-20T15:00:00+01:00"
    url = %URL{lastmod: checked_url.lastmod, loc: "/"}
    checked_url = Sitemap.check_lastmod(url)
    assert DateTime.to_iso8601(checked_url.lastmod) == "2023-12-20T15:00:00+01:00"
  end

  test "reject_without_loc/2 drops entries without a URL and says how many" do
    previous = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous) end)

    urls = [%URL{loc: "http://localhost/a"}, %URL{loc: nil}, %URL{loc: ""}]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert [%URL{loc: "http://localhost/a"}] = urls |> Sitemap.reject_without_loc("pages") |> Enum.to_list()
      end)

    assert log =~ "Sitemap pages: skipped 2 entries without a URL"
  end

  test "sitemap/1" do
    usr = Factory.insert(:random_user)

    {:ok, _p1} =
      Pages.create_page(
        Factory.params_for(:page, title: "Title English", language: :en),
        usr
      )

    assert Sitemap.exists?()
    assert BrandoIntegrationWeb.Sitemap.__info__(:functions) == [__sitemap_for_pages__: 0]
    assert {:ok, _} = Sitemap.generate_sitemap(gzip: false)

    sitemap_index_path = Path.join([Brando.config(:media_path), "sitemaps", "sitemap.xml"])
    sitemap_index = File.read!(sitemap_index_path)

    assert sitemap_index =~ "<loc>http://localhost/sitemaps/sitemap-00001.xml</loc>"

    sitemap_path = Path.join([Brando.config(:media_path), "sitemaps", "sitemap-00001.xml"])
    sitemap = File.read!(sitemap_path)

    assert sitemap =~
             "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:schemaLocation=\"http://www.sitemaps.org/schemas/sitemap/0.9 http://www.sitemaps.org/schemas/sitemap/0.9/sitemap.xsd\" xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n<url>\n  <loc>http://localhost/index</loc>\n  <lastmod>2023-08-10T12:00:00+02:00</lastmod>\n  <changefreq>weekly</changefreq>\n  <priority>0.7</priority>\n</url>\n</urlset>\n"
  end

  describe "in multi-site mode" do
    defmodule Migrator do
      @behaviour Brando.Environments.Migrator

      @impl true
      def migrate(_site, _environment), do: {:ok, []}
    end

    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      put_test_env(:media_path, Path.join(dir, "media"))
      put_test_env(:sites_path, Path.join(dir, "sites"))
      put_test_env(:tenant_migrator, Migrator)
      put_test_env(:tenant_structure_cloner, Brando.TenantCloners)
      put_test_env(:environment_schema_cloner, Brando.TenantCloners)
      put_test_env(:tenancy_mode, :multi)
      Brando.Tenant.put_prefix(nil)
      Brando.Tenant.Cache.clear()
      cached = for key <- ~w(identity seo navigation)a, do: {key, Brando.Cache.get(key)}

      on_exit(fn ->
        Brando.Tenant.put_prefix(nil)
        Brando.Tenant.Cache.clear()
        Brando.TenantCaches.clear(["tenant_acme_production", "tenant_acme_staging"])

        for {key, value} <- cached,
            do: if(value, do: Brando.Cache.put(key, value, :infinite), else: Brando.Cache.del(key))
      end)

      creator = Factory.insert(:random_user, role: :superuser, avatar: nil)

      {:ok, _site} =
        Brando.Tenant.Setup.create_site(
          %{name: "Acme", key: "acme", languages: ["en"], default_language: "en", status: :active},
          creator,
          environments: [
            %{name: "Production", key: "production", live: true, domain: "acme.test"},
            %{name: "Staging", key: "staging", live: false, domain: "staging.acme.test"}
          ]
        )

      %{sitemaps: Path.join([dir, "media", "acme", "sitemaps"]), creator: creator}
    end

    test "the index and the entries name the site's host, not the endpoint's", %{sitemaps: sitemaps} do
      Brando.Tenant.with_prefix("tenant_acme_production", fn ->
        assert {:ok, _} = Sitemap.generate_sitemap(gzip: false)
      end)

      assert File.read!(Path.join(sitemaps, "sitemap.xml")) =~ "<loc>http://acme.test/sitemaps/sitemap-00001.xml</loc>"
      assert File.read!(Path.join(sitemaps, "sitemap-00001.xml")) =~ "<loc>http://acme.test/index</loc>"
    end

    test "generated while Staging is selected, it lists the live environment's pages on its host", %{
      sitemaps: sitemaps,
      creator: creator
    } do
      live_count =
        Brando.Tenant.with_prefix("tenant_acme_production", fn ->
          {:ok, _} = Pages.create_page(Factory.params_for(:page, title: "Live", uri: "live"), creator)
          published_pages()
        end)

      Brando.Tenant.with_prefix("tenant_acme_staging", fn ->
        for uri <- ~w(draft-a draft-b),
            do: {:ok, _} = Pages.create_page(Factory.params_for(:page, title: uri, uri: uri), creator)

        assert published_pages() != live_count
        assert {:ok, _} = Sitemap.generate_sitemap(gzip: false)
        assert Brando.Tenant.current_prefix() == "tenant_acme_staging"
      end)

      assert File.read!(Path.join(sitemaps, "sitemap.xml")) =~ "<loc>http://acme.test/sitemaps/sitemap-00001.xml</loc>"

      sitemap = File.read!(Path.join(sitemaps, "sitemap-00001.xml"))
      refute sitemap =~ "staging.acme.test"
      assert length(Regex.scan(~r/<loc>http:\/\/acme\.test\/index<\/loc>/, sitemap)) == live_count
    end

    test "with group authorization and Staging selected, it lists the live environment's pages", %{
      sitemaps: sitemaps,
      creator: creator
    } do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()

      live_count =
        Brando.Tenant.with_prefix("tenant_acme_production", fn ->
          {:ok, _} = Pages.create_page(Factory.params_for(:page, title: "Live", uri: "live"), creator)
          published_pages()
        end)

      Brando.Tenant.with_prefix("tenant_acme_staging", fn ->
        for uri <- ~w(draft-a draft-b),
            do: {:ok, _} = Pages.create_page(Factory.params_for(:page, title: uri, uri: uri), creator)

        assert published_pages() != live_count

        # The admin's scope names Staging
        scope = Brando.Authorization.Scope.current(creator)
        assert scope.prefix == "tenant_acme_staging"

        Brando.Authorization.Boundary.with_scope(scope, fn ->
          assert {:ok, _} = Sitemap.generate_sitemap(gzip: false)
          assert Brando.Authorization.Boundary.current_scope() == scope
        end)
      end)

      sitemap = File.read!(Path.join(sitemaps, "sitemap-00001.xml"))
      assert length(Regex.scan(~r/<loc>http:\/\/acme\.test\/index<\/loc>/, sitemap)) == live_count
    end

    test "write_static/2 writes the selected environment's sitemap, with entries on the public base URL", %{
      sitemaps: sitemaps,
      creator: creator,
      tmp_dir: dir
    } do
      Brando.Tenant.with_prefix("tenant_acme_production", fn ->
        {:ok, _} = Pages.create_page(Factory.params_for(:page, title: "Live", uri: "live"), creator)
      end)

      output = Path.join(dir, "build/sitemaps")

      staging_count =
        Brando.Tenant.with_prefix("tenant_acme_staging", fn ->
          for uri <- ~w(draft-a draft-b),
              do: {:ok, _} = Pages.create_page(Factory.params_for(:page, title: uri, uri: uri), creator)

          assert {:ok, ["sitemap-00001.xml", "sitemap.xml"]} = Sitemap.write_static(output, gzip: false)
          published_pages()
        end)

      assert File.read!(Path.join(output, "sitemap.xml")) =~ "<loc>http://acme.test/sitemaps/sitemap-00001.xml</loc>"

      sitemap = File.read!(Path.join(output, "sitemap-00001.xml"))
      refute sitemap =~ "staging.acme.test"
      assert length(Regex.scan(~r/<loc>http:\/\/acme\.test\/index<\/loc>/, sitemap)) == staging_count

      # The sitemap the site serves is not touched
      refute File.exists?(sitemaps)
    end

    test "write_static/2 writes nothing without a sitemap module", %{tmp_dir: dir} do
      assert {:ok, []} = Sitemap.write_static(Path.join(dir, "build/sitemaps"), module: nil)
      refute File.exists?(Path.join(dir, "build/sitemaps"))
    end

    defp published_pages do
      {:ok, pages} = Pages.list_pages(%{filter: %{has_url: true}, status: :published})
      length(pages)
    end
  end

  @tag :tmp_dir
  test "exists? finds a sitemap module that isn't loaded yet, as in a mix task", %{tmp_dir: dir} do
    # A module on the code path but not loaded, as an application's modules
    # are when `mix brando.doctor` starts
    module = :"Elixir.Brando.SitemapTest.Unloaded#{System.unique_integer([:positive])}"
    [{^module, beam}] = Code.compile_string("defmodule #{inspect(module)} do\nend")
    File.write!(Path.join(dir, "#{module}.beam"), beam)
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)
    true = :code.add_patha(String.to_charlist(dir))
    on_exit(fn -> :code.del_path(String.to_charlist(dir)) end)
    refute :erlang.module_loaded(module)

    assert Sitemap.exists?(module)
    refute Sitemap.exists?(:"Elixir.Brando.SitemapTest.NoSuchModule")
  end
end

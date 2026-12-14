defmodule Brando.Doctor.SiteFrontendsTest do
  # Not async: it registers sites and clears the tenant cache, which is the node's.
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Content.{Block, Container, SiteEnabledContainer, SiteEnabledModule}
  alias Brando.Doctor.Checks
  alias Brando.Doctor.Context
  alias Brando.Doctor.Result
  alias Brando.Factory
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Villain.Blocks.HtmlBlock

  defmodule Layouts do
    @moduledoc false
    use Phoenix.Component

    def root(assigns), do: ~H"{@inner_content}"
  end

  defmodule AcmePageHTML do
    @moduledoc false
    use Phoenix.Component

    def index(assigns), do: ~H"<main>index</main>"
    def default(assigns), do: ~H"<main>default</main>"
  end

  defmodule GlobexPageHTML do
    @moduledoc false
    use Phoenix.Component

    def index(assigns), do: ~H"<main>index</main>"
  end

  defmodule Acme do
    @moduledoc false
    use Brando.Site.Frontend, root_layout: {Layouts, :root}, page_html: AcmePageHTML
  end

  defmodule Globex do
    @moduledoc false
    use Brando.Site.Frontend, root_layout: {Layouts, :root}, page_html: GlobexPageHTML
  end

  setup do
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:site_frontends, nil)
    Tenant.put_prefix(nil)
    Tenant.Cache.clear()

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Tenant.Cache.clear()
    end)

    user = Brando.Factory.insert(:random_user)

    for {key, environments} <- [{"acme-check", ["production", "staging"]}, {"globex-check", ["production"]}] do
      {:ok, site} =
        Registry.create_site(%{
          name: key,
          key: key,
          languages: ["en"],
          default_language: "en",
          status: :active,
          delivery_mode: :dynamic
        })

      for environment <- environments do
        {:ok, _} = Registry.create_environment(site, %{name: environment, key: environment}, actor: :system)
        prefix = "tenant_#{key}_#{environment}"
        Repo.query!(~s|CREATE SCHEMA "#{prefix}"|)
        Repo.query!(~s|CREATE TABLE "#{prefix}".pages (LIKE public.pages INCLUDING ALL)|)
      end
    end

    %{user: user}
  end

  defp context, do: Context.new(locale: "en")

  defp page(prefix, template, user) do
    page = Brando.Factory.build(:page, template: template, creator: nil, creator_id: user.id)
    Tenant.with_prefix(prefix, fn -> Brando.Repo.insert!(page) end)
  end

  describe "Sites without a frontend" do
    test "is skipped outside :multi or with an empty registry" do
      assert %Result{status: :skipped} = Checks.SiteFrontends.run(context())

      put_test_env(:site_frontends, %{"acme-check" => Acme})
      put_test_env(:tenancy_mode, :single)
      assert %Result{status: :skipped} = Checks.SiteFrontends.run(context())
    end

    test "passes when every active site has an entry, its own or one per environment" do
      put_test_env(:site_frontends, %{"acme-check" => Acme, "globex-check" => Globex})
      assert %Result{status: :ok} = Checks.SiteFrontends.run(context())

      put_test_env(:site_frontends, %{
        {"acme-check", "production"} => Acme,
        {"acme-check", "staging"} => Acme,
        "globex-check" => Globex
      })

      assert %Result{status: :ok} = Checks.SiteFrontends.run(context())
    end

    test "warns for each active site or environment without an entry" do
      put_test_env(:site_frontends, %{{"acme-check", "production"} => Acme})
      result = Checks.SiteFrontends.run(context())
      assert result.status == :warning
      assert result.summary == "2 sites without a frontend: their pages answer 404 and cannot be previewed"
      assert result.items == ["acme-check/staging: no frontend", "globex-check: no frontend"]
      assert result.fix =~ "mix brando.gen.site --site KEY"
    end

    test "leaves out a site that is not active" do
      put_test_env(:site_frontends, %{"acme-check" => Acme})
      globex = Enum.find(Registry.list_sites(), &(&1.key == "globex-check"))
      {:ok, _} = Registry.update_site(globex, %{status: :suspended})
      Tenant.Cache.clear()

      assert %Result{status: :ok} = Checks.SiteFrontends.run(context())
    end

    test "warns for each entry that names no site or environment" do
      put_test_env(:site_frontends, %{
        "acme-check" => Acme,
        "globex-check" => Globex,
        "initech" => Acme,
        {"globex-check", "staging"} => Globex
      })

      result = Checks.SiteFrontends.run(context())
      assert result.status == :warning
      assert result.summary == "2 site_frontends entries name no site"
      assert Enum.sort(result.items) == ["globex-check/staging: names no site", "initech: names no site"]
    end

    test "in the admin, checks the site it runs in" do
      put_test_env(:site_frontends, %{"acme-check" => Acme})
      admin = Context.new(locale: "en", mode: :admin, prefix: "tenant_acme-check_production")
      assert %Result{status: :ok} = Checks.SiteFrontends.run(admin)

      admin = Context.new(locale: "en", mode: :admin, prefix: "tenant_globex-check_production")
      assert %Result{status: :warning, items: ["globex-check: no frontend"]} = Checks.SiteFrontends.run(admin)
    end
  end

  @filtered "{{ entry.rendered_blocks | strip | raw }}"

  defp template_tables(prefix) do
    for table <- ~w(content_modules content_containers content_refs content_blocks navigation_menus) do
      Repo.query!(~s|CREATE TABLE "#{prefix}".#{table} (LIKE public.#{table} INCLUDING ALL)|)
    end
  end

  test "checks the shared templates and module refs effective in each environment" do
    acme = Registry.get_site_by_key("acme-check")
    production = Tenant.prefix(acme.key, "production")
    staging = Tenant.prefix(acme.key, "staging")
    globex = Tenant.prefix("globex-check", "production")
    for prefix <- [production, staging, globex], do: template_tables(prefix)

    shared = Factory.insert(:module, name: "Enabled", code: @filtered)
    html = %HtmlBlock{data: %HtmlBlock.Data{text: @filtered}}
    Factory.insert(:ref, module_id: shared.id, name: "shared-markup", data: html)
    frame = Repo.insert!(%Container{name: "Frame", uid: Brando.Utils.generate_uid(), code: @filtered})
    Repo.insert!(%SiteEnabledModule{site_id: acme.id, module_id: shared.id})
    Repo.insert!(%SiteEnabledContainer{site_id: acme.id, container_id: frame.id})

    # An unrelated local row can have the same name and id as the shared module.
    Repo.insert!(Factory.build(:module, id: shared.id, name: "Enabled", code: @filtered), prefix: production)

    # Staging has its own overrides. Production still uses a disabled module.
    override = Repo.insert!(Factory.build(:module, source_module_id: shared.id), prefix: staging)
    Repo.insert!(Factory.build(:ref, module_id: override.id, name: "local-markup", data: html), prefix: staging)

    Repo.insert!(%Container{name: "Override", uid: Brando.Utils.generate_uid(), source_container_id: frame.id},
      prefix: staging
    )

    old = Factory.insert(:module, name: "Disabled", code: @filtered)
    Repo.insert!(%Block{type: :module, module_id: old.id, module_origin: :shared}, prefix: production)
    Repo.insert!(Factory.build(:module, source_module_id: old.id, code: @filtered), prefix: staging)

    result = Checks.RenderedBlockFilters.run(context())
    assert length(result.items) == 6

    for name <- ["Enabled", "shared-markup", "Frame", "Disabled"] do
      assert Enum.any?(result.items, &(&1 =~ "[acme-check/production] [public]" and &1 =~ name))
    end

    assert Enum.any?(result.items, &(&1 =~ "[acme-check/production] module Enabled"))
    assert Enum.any?(result.items, &(&1 =~ "[acme-check/staging]" and &1 =~ "local-markup"))
    assert Checks.RenderedBlockFilters.run(Context.new(mode: :admin, prefix: globex)).status == :ok
  end

  test "an absent block owner table leaves other refs and later environments readable", %{user: user} do
    production = Tenant.prefix("acme-check", "production")
    staging = Tenant.prefix("acme-check", "staging")
    for prefix <- [production, staging], do: template_tables(prefix)
    Repo.query!(~s|CREATE TABLE "#{production}".pages_blocks (LIKE public.pages_blocks INCLUDING ALL)|)
    page = page(production, "default.html", user)
    html = %HtmlBlock{data: %HtmlBlock.Data{text: @filtered}}
    module = Repo.insert!(Factory.build(:module), prefix: production)
    Repo.insert!(Factory.build(:ref, module_id: module.id, name: "module-markup", data: html), prefix: production)

    for {source, name} <- [{Brando.Pages.Page.Blocks, "page-markup"}, {Brando.Pages.Fragment.Blocks, "missing"}] do
      block = Repo.insert!(%Block{type: :module, module_id: module.id, source: source}, prefix: production)
      Repo.insert!(Factory.build(:ref, block_id: block.id, name: name, data: html), prefix: production)

      if source == Brando.Pages.Page.Blocks do
        Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: page.id, block_id: block.id}, prefix: production)
      end
    end

    Repo.insert!(%Brando.Navigation.Menu{key: "later", template: @filtered}, prefix: staging)
    ctx = Context.new(environments: [{"live", production}, {"staging", staging}])

    {:ok, result} =
      Repo.transaction(fn ->
        result = Checks.RenderedBlockFilters.run(ctx)
        assert Repo.query!("SELECT 1").rows == [[1]]
        result
      end)

    assert Enum.any?(result.items, &(&1 =~ "[live]" and &1 =~ "could not check"))
    assert Enum.any?(result.items, &(&1 =~ "module-markup"))
    assert Enum.any?(result.items, &(&1 =~ "page-markup"))
    assert Enum.any?(result.items, &(&1 =~ "[staging]" and &1 =~ "later"))
  end

  @tag :tmp_dir
  test "rendered blocks are checked in each environment, with definition files once per site", %{tmp_dir: root} do
    put_test_env(Brando.Content.Definitions, release_path: "priv/modules/{site_key}")
    template = "{{ entry.rendered_blocks | strip | raw }}"

    for {site, environment} <- [{"acme-check", "production"}, {"acme-check", "staging"}, {"globex-check", "production"}] do
      prefix = Tenant.prefix(site, environment)

      if site == "globex-check" do
        # The library and block tables have not all been migrated.
        for table <- ~w(content_modules navigation_menus content_refs) do
          Repo.query!(~s|CREATE TABLE "#{prefix}".#{table} (LIKE public.#{table} INCLUDING ALL)|)
        end

        Repo.insert!(Factory.build(:module, name: "Migrating", code: template), prefix: prefix)
      else
        template_tables(prefix)
      end

      Tenant.with_prefix(prefix, fn ->
        Brando.Repo.insert!(%Brando.Navigation.Menu{key: "#{site}-#{environment}", template: template})
      end)

      directory = Path.join([root, "priv/modules", site])
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "hero.liquid"), template)
    end

    # An environment still awaiting its migrations, and an unreadable file.
    File.write!(Path.join(root, "priv/modules/globex-check/bad.exs"), "not a definition")
    context = Context.new(root: root)
    context = %{context | environments: [{"missing/live", "tenant_missing_live"} | context.environments]}
    result = Brando.Doctor.run_check(Checks.RenderedBlockFilters, context)
    assert result.status == :warning
    assert Enum.count(result.items, &String.contains?(&1, "hero.liquid")) == 2
    assert Enum.any?(result.items, &String.contains?(&1, "bad.exs"))
    assert Enum.any?(result.items, &String.contains?(&1, "[missing/live]"))
    assert Enum.any?(result.items, &(&1 =~ "[acme-check/production]" and &1 =~ "acme-check-production"))
    assert Enum.any?(result.items, &(&1 =~ "[acme-check/staging]" and &1 =~ "acme-check-staging"))
    assert Enum.any?(result.items, &(&1 =~ "[globex-check/production]" and &1 =~ "globex-check-production"))
    assert Enum.any?(result.items, &(&1 =~ "[globex-check/production]" and &1 =~ "Migrating"))

    admin = Context.new(root: root, mode: :admin, prefix: "tenant_acme-check_staging")
    result = Brando.Doctor.run_check(Checks.RenderedBlockFilters, admin)
    assert result.status == :warning
    assert length(result.items) == 2
    assert Enum.any?(result.items, &String.contains?(&1, "acme-check-staging"))
    assert Enum.any?(result.items, &String.contains?(&1, "acme-check/hero.liquid"))
    assert Tenant.current_prefix() == nil
  end

  describe "Pages without their template" do
    test "is skipped outside :multi or with an empty registry" do
      assert %Result{status: :skipped} = Checks.PageTemplates.run(context())
    end

    test "passes when every page's template is in its site's PageHTML", %{user: user} do
      put_test_env(:site_frontends, %{"acme-check" => Acme, "globex-check" => Globex})
      page("tenant_acme-check_production", "default.html", user)
      page("tenant_globex-check_production", "index.html", user)

      assert %Result{status: :ok} = Checks.PageTemplates.run(context())
    end

    test "counts, per site and environment, the pages whose template the site's PageHTML lacks", %{user: user} do
      put_test_env(:site_frontends, %{"acme-check" => Acme, "globex-check" => Globex})
      page("tenant_acme-check_production", "default.html", user)
      page("tenant_acme-check_staging", "landing.html", user)
      # Globex's PageHTML has no default/1.
      for _ <- 1..2, do: page("tenant_globex-check_production", "default.html", user)
      page("tenant_globex-check_production", "landing.html", user)

      result = Checks.PageTemplates.run(context())
      assert result.status == :warning
      assert result.summary == "4 pages whose template their site's PageHTML lacks"

      assert result.items == [
               "[acme-check/staging] 1 page (landing.html)",
               "[globex-check/production] 3 pages (default.html, landing.html)"
             ]
    end

    test "leaves a site without a frontend to the other check", %{user: user} do
      put_test_env(:site_frontends, %{"acme-check" => Acme})
      page("tenant_globex-check_production", "landing.html", user)

      assert %Result{status: :ok} = Checks.PageTemplates.run(context())
    end
  end
end

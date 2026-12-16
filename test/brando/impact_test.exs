defmodule Brando.ImpactTest do
  # Not async: changes the node-wide sites path and local delivery routes.
  use Brando.ConnCase, async: false

  alias Brando.Authorization.{Catalog, Groups, Scope}
  alias Brando.FrontendEditFixtures
  alias Brando.Impact
  alias Brando.Impact.Visual
  alias Brando.Sites.Site
  alias Brando.SSG.Build
  alias Brando.SSG.Builds

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    put_test_env(:sites_path, root)

    site = %Site{
      id: 1,
      key: "kyst",
      status: :active,
      delivery_mode: :static,
      environments: [%{live: true, domain: "kyst.test"}]
    }

    old = artifact(site, 1, :deployed)
    new = artifact(site, 2, :ready)
    %{site: site, old: old, new: new}
  end

  defp artifact(site, id, status) do
    path = Path.join(Builds.build_root(site), "v#{id}")
    File.mkdir_p!(path)

    %Build{
      id: id,
      site_id: site.id,
      build_path: path,
      version: "v#{id}",
      status: status,
      environment: nil,
      deploy_config: %{"strategy" => "local"}
    }
  end

  defp write(build, path, content) do
    file = Path.join(build.build_path, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, content)
  end

  defp page(body, head \\ "") do
    ~s(<html><head><link rel="canonical" href="/">#{head}</head><body>#{body}</body></html>)
  end

  defp review(%{site: site, old: old, new: new}) do
    assert {:ok, report} = Impact.compare(site, old, new)
    report
  end

  test "a visual review uses each artifact's own resources without running the site",
       %{site: site, old: old, new: new} = ctx do
    for build <- [old, new] do
      write(
        build,
        "index.html",
        page(
          ~s|<a href="/admin">Home</a><img src="/logo.png" onerror="alert(1)"><script>window.secret = true</script><iframe src="https://outside.test"></iframe>|,
          ~s|<link rel="stylesheet" href="/assets/style.css"><meta http-equiv="refresh" content="0;url=/admin">|
        )
      )

      write(build, "assets/style.css", ~s|body{background:url(../logo.png)}|)
      write(build, "logo.png", build.version)
    end

    [row] = review(ctx).pages
    assert {:ok, frames} = Visual.compare(site, old, new, row, nil)

    for {frame, build} <- [{frames.before, old}, {frames.proposed, new}] do
      assert frame.html =~ "Content-Security-Policy"
      assert frame.html =~ "data:image/png;base64," <> Base.encode64(build.version)
      assert frame.html =~ "body{background:url("
      refute frame.html =~ ~r/<script|<iframe|onerror|refresh|\/admin|outside.test/
    end

    assert {:error, :unavailable} = Visual.compare(%{site | id: 2}, old, new, row, nil)
    File.rm!(Path.join(new.build_path, "index.html"))
    assert {:error, :unavailable} = Visual.compare(site, old, new, row, nil)
  end

  test "a visual review links only matching saved blocks, including nested blocks",
       %{site: site, new: new, old: old} = ctx do
    user = Brando.Factory.insert(:random_user, role: :superuser)
    %{page: entry, intro: intro, child: child} = FrontendEditFixtures.page_with_blocks(user)
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
    file = Path.join(String.trim(identifier.url, "/"), "index.html")
    write(new, file, page(entry.rendered_blocks))
    [row] = review(ctx).pages
    assert {:ok, %{before: nil, proposed: frame}} = Visual.compare(site, old, new, row, user)
    assert frame.html =~ ~s(data-impact-source="#{intro.uid}")
    assert frame.html =~ ~s(data-impact-source="#{child.uid}")
    assert hd(frame.sources).uid == intro.uid
    assert Enum.any?(frame.sources, &(&1.edit =~ "/admin/pages/update/#{entry.id}?block=#{intro.uid}"))
    write(new, file, page(~s|<p data-impact-source="#{intro.uid}">Stale</p>|))
    assert {:ok, %{proposed: %{sources: [], html: html}}} = Visual.compare(site, old, new, row, user)
    refute html =~ "data-impact-source"
  end

  test "both forms of local CSS imports contribute changes and keep their own relative media paths",
       %{site: site, old: old, new: new} = ctx do
    for build <- [old, new] do
      write(build, "index.html", page("Hello", ~s(<link rel="stylesheet" href="/css/main.css">)))
      write(build, "css/main.css", ~s|@import url(theme/palette.css);|)
      write(build, "css/theme/palette.css", ~s|@import "details/base.css" screen;|)
      write(build, "css/theme/details/base.css", ~s|p{color:var(--#{build.version});background:url(icon.png)}|)
      write(build, "css/theme/details/icon.png", "picture")
    end

    assert [%{replaced: ["/css/theme/details/base.css"]} = row] = review(ctx).pages
    assert {:ok, frames} = Visual.compare(site, old, new, row, nil)

    for {frame, build} <- [{frames.before, old}, {frames.proposed, new}] do
      assert frame.html =~ "@media screen"
      assert frame.html =~ "p{color:var(--#{build.version})"
      assert frame.html =~ "data:image/png;base64," <> Base.encode64("picture")
      refute frame.limited
    end
  end

  test "imports preserve layers and feature checks separately from media queries", %{site: site, new: new} do
    write(new, "index.html", page("Hello", ~s|<style>@import "theme.css" layer(theme);</style>|))
    write(new, "theme.css", ~s|@import url(grid.css) layer supports(display: grid) screen and (min-width: 600px);|)
    write(new, "grid.css", "h1{color:red}")
    assert {:ok, %{proposed: frame}} = Visual.compare(site, nil, new, %{before: nil, proposed: "index.html"}, nil)

    assert frame.html =~
             "@layer theme{@layer{@supports (display: grid){@media screen and (min-width: 600px){h1{color:red}}}}}"

    refute frame.limited
  end

  test "an import cycle stops, remote imports stay out, and nested styles cannot close the style tag",
       %{site: site, old: old, new: new} = ctx do
    write(new, "index.html", page("Hello", ~s|<style>@import "css/main.css";</style>|))
    write(new, "css/main.css", ~s|@import url("other.css"); body{color:red}|)

    write(
      new,
      "css/other.css",
      ~s|@import 'main.css'; @import "https://remote.test/x.css"; p::before{content:"</style><script>"}|
    )

    [row] = review(ctx).pages
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, nil)
    assert frame.html =~ "p::before"
    assert frame.html =~ "body{color:red}"
    assert frame.limited
    refute frame.html =~ ~r/@import|remote.test|<\/style><script>/i
  end

  test "a styled anchor keeps link semantics without a navigable destination",
       %{site: site, old: old, new: new} = ctx do
    write(
      new,
      "index.html",
      page(
        ~s|<a href="/admin" target="_parent" ping="/log">Link</a><a>Other</a>|,
        "<style>a[href]:any-link {padding:10px}</style>"
      )
    )

    [row] = review(ctx).pages
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, nil)
    assert frame.html =~ ~s|<a href="about:srcdoc#">Link</a><a>Other</a>|
    refute frame.html =~ "/admin"
    refute frame.html =~ "/log"
  end

  test "a statically delivered form and the other blocks in its field keep their attribution" do
    user = Brando.Factory.insert(:random_user, role: :superuser)

    {:ok, _} =
      Brando.Forms.create_form(
        %{
          "title" => "Contact",
          "key" => "contact",
          "language" => "en",
          "status" => "published",
          "fields" => [%{"key" => "email", "type" => "email", "label" => "Email"}]
        },
        user
      )

    {:ok, module} =
      Brando.Content.create_module(
        Brando.Factory.params_for(:module,
          code: "{% form 'contact' %}",
          name: "Form",
          namespace: "all",
          help_text: "Help"
        ),
        user
      )

    form = FrontendEditFixtures.text_block(module, user, Brando.Pages.Page.Blocks, "")
    %{page: entry, intro: intro} = FrontendEditFixtures.page_with_blocks(user, extra_roots: [form])
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
    file = Path.join(String.trim(identifier.url, "/"), "index.html")

    put_test_env(:tenancy_mode, :multi)
    on_exit(&Brando.Tenant.Cache.clear/0)

    {:ok, site} =
      Brando.Tenant.Registry.create_site(%{
        name: "Contact",
        key: "contact",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :static
      })

    env = tenant_environment!(site, "staging")
    site = Brando.Tenant.Registry.get_site(site.id)
    new = %{artifact(site, 2, :ready) | environment: env, environment_id: env.id}

    Brando.Tenant.with_prefix(Brando.Tenant.prefix(site, env), fn ->
      delivered = Brando.Forms.Delivery.finalize(entry.rendered_blocks)
      assert delivered =~ "/__brando/forms/static/contact/staging/contact"
      refute delivered =~ "$csrftoken"
      write(new, file, page(delivered))
      assert {:ok, %{pages: [row]}} = Impact.compare(site, nil, new)
      assert {:ok, %{proposed: frame}} = Visual.compare(site, nil, new, row, user)
      assert Enum.any?(frame.sources, &(&1.uid == intro.uid))
      assert Enum.any?(frame.sources, &(&1.uid == form.uid))
      write(new, file, page(String.replace(delivered, "Hello from the intro", "Stale")))
      assert {:ok, %{proposed: %{sources: []}}} = Visual.compare(site, nil, new, row, user)
    end)
  end

  test "reusing a staging prefix cannot attribute the previous build to replacement content" do
    user = Brando.Factory.insert(:random_user, role: :superuser)
    %{page: entry} = FrontendEditFixtures.page_with_blocks(user)
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
    file = Path.join(String.trim(identifier.url, "/"), "index.html")
    put_test_env(:tenancy_mode, :multi)
    on_exit(&Brando.Tenant.Cache.clear/0)

    {:ok, site} =
      Brando.Tenant.Registry.create_site(%{
        name: "Reuse",
        key: "reuse",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :static
      })

    env = tenant_environment!(site, "staging")
    site = Brando.Tenant.Registry.get_site(site.id)
    new = %{artifact(site, 2, :ready) | environment: env, environment_id: env.id}
    write(new, file, page(entry.rendered_blocks))
    assert {:ok, %{pages: [row]}} = Impact.compare(site, nil, new)

    review = fn ->
      Brando.Tenant.with_prefix(Brando.Tenant.prefix(site, env), fn -> Visual.compare(site, nil, new, row, user) end)
    end

    assert {:ok, %{proposed: %{sources: [source | _] = sources}}} = review.()

    refresh = fn ->
      Brando.Tenant.with_prefix(Brando.Tenant.prefix(site, env), fn ->
        Brando.Impact.Sources.refresh(sources, source.uid, site, new, user)
      end)
    end

    assert refresh.() == source
    # Keep identical content in the schema, as after copying the same production site again.
    assert {:ok, _} = Brando.Tenant.Registry.delete_environment(env)
    assert {:ok, _} = Brando.Tenant.Registry.create_environment(site, %{name: env.name, key: env.key})
    assert {:ok, %{proposed: %{sources: []}}} = review.()
    assert is_nil(refresh.())
  end

  test "block attribution and edit links follow separate read and update grants",
       %{site: site, new: new, old: old} = ctx do
    admin = Brando.Factory.insert(:random_user, role: :superuser)
    %{page: entry} = FrontendEditFixtures.page_with_blocks(admin)
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
    write(new, Path.join(String.trim(identifier.url, "/"), "index.html"), page(entry.rendered_blocks))
    [row] = review(ctx).pages

    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    reader = Brando.Factory.insert(:random_user, role: :user)
    scope = Scope.standalone(admin)
    assert {:ok, %{proposed: %{sources: []}}} = Visual.compare(site, old, new, row, reader)

    {:ok, readers} =
      Groups.create(scope, %{name: "Readers"}, [
        Catalog.get(:access, :backend).key,
        Catalog.get(:read, Brando.Pages.Page).key
      ])

    {:ok, :ok} = Groups.add_member(scope, readers.id, reader.id)
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, reader)
    assert frame.sources != []
    assert Enum.all?(frame.sources, &is_nil(&1.edit))
    {:ok, editors} = Groups.create(scope, %{name: "Editors"}, [Catalog.get(:update, Brando.Pages.Page).key])
    {:ok, :ok} = Groups.add_member(scope, editors.id, reader.id)
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, reader)
    assert Enum.any?(frame.sources, &is_binary(&1.edit))
  end

  defmodule CreateOnlyRouter do
    @moduledoc false
    def __routes__, do: [%{helper: "admin_page_form", plug_opts: :create}]
  end

  test "a missing update route leaves the block visible without an edit link",
       %{site: site, old: old, new: new} = ctx do
    user = Brando.Factory.insert(:random_user, role: :superuser)
    %{page: entry} = FrontendEditFixtures.page_with_blocks(user)
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
    write(new, Path.join(String.trim(identifier.url, "/"), "index.html"), page(entry.rendered_blocks))
    [row] = review(ctx).pages
    put_test_env(:router_module, CreateOnlyRouter)
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, user)
    assert frame.sources != []
    assert Enum.all?(frame.sources, &is_nil(&1.edit))
  end

  test "attribution stays in the candidate environment", %{site: site, old: old, new: new} = ctx do
    user = Brando.Factory.insert(:random_user, role: :superuser)
    %{page: entry} = FrontendEditFixtures.page_with_blocks(user)
    {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
    file = Path.join(String.trim(identifier.url, "/"), "index.html")
    write(new, file, page(entry.rendered_blocks))
    [row] = review(ctx).pages

    put_test_env(:tenancy_mode, :multi)
    env = %Brando.Environments.Environment{id: 2, site_id: site.id, key: "working"}
    candidate = %{new | environment: env, environment_id: env.id}

    Brando.Tenant.with_prefix(Brando.Tenant.prefix(site.key, "production"), fn ->
      assert {:ok, %{proposed: %{sources: [], html: html}}} = Visual.compare(site, old, candidate, row, user)
      refute html =~ "data-impact-source"
    end)
  end

  test "a removed page is viewable only within its site and non-HTML changes stay text-only",
       %{site: site, old: old, new: new} = ctx do
    write(old, "index.html", page("Before"))
    write(new, "robots.txt", "User-agent: *")
    [removed, robots] = review(ctx).pages
    assert {:ok, %{proposed: nil, before: %{html: html}}} = Visual.compare(site, old, new, removed, nil)
    assert html =~ "Before"
    refute Visual.available?(robots)
    assert {:error, :unavailable} = Visual.compare(site, old, new, robots, nil)
    assert {:error, :unavailable} = Visual.compare(site, old, %{new | site_id: 2}, removed, nil)
  end

  test "a shared fragment resolves to its own editor and the pages that actually use it",
       %{site: site, new: new, old: old} = ctx do
    user = Brando.Factory.insert(:random_user, role: :superuser)
    module = FrontendEditFixtures.text_module(user)
    %{fragment: fragment, block: block} = FrontendEditFixtures.fragment_with_block(user, module)

    wrapper = Brando.Factory.insert(:fragment, creator: user, key: "wrapper")
    inner = FrontendEditFixtures.fragment_block(fragment, user, Brando.Pages.Fragment.Blocks)
    FrontendEditFixtures.attach(Brando.Pages.Fragment.Blocks, wrapper, [inner])
    {:ok, wrapper} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, wrapper.id)

    urls =
      for {uri, source} <- [{"first", fragment}, {"second", wrapper}] do
        embed = FrontendEditFixtures.fragment_block(source, user, Brando.Pages.Page.Blocks)
        entry = Brando.Factory.insert(:page, creator: user, uri: uri)
        FrontendEditFixtures.attach(Brando.Pages.Page.Blocks, entry, [embed])
        {:ok, entry} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, entry.id)
        {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
        file = Path.join(String.trim(identifier.url, "/"), "index.html")
        write(new, file, page(entry.rendered_blocks))
        identifier.url
      end

    [row | _] = review(ctx).pages
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, user)
    assert [%{shared: true, paths: ^urls, uid: uid, edit: edit}] = frame.sources
    assert uid == block.uid
    assert edit == Brando.Pages.Fragment.__admin_route__(:update, [fragment.id]) <> "?block=" <> block.uid
  end

  test "shared modules match decoded identifiers with a trailing slash and link to the review path",
       %{site: site, new: new, old: old} = ctx do
    user = Brando.Factory.insert(:random_user, role: :superuser)
    module = FrontendEditFixtures.text_module(user)

    for {url, file} <- [{"/blå/", "blå/index.html"}, {"/r%C3%B8d/", "rød/index.html"}] do
      %{page: entry} = FrontendEditFixtures.page_with_blocks(user, module: module)
      {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
      Repo.update!(Ecto.Changeset.change(identifier, url: url))
      write(new, file, page(entry.rendered_blocks))
    end

    pages = review(ctx).pages

    for row <- pages do
      assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, user)
      assert [%{paths: paths} | _] = frame.sources
      assert paths == Enum.map(pages, & &1.path)
    end
  end

  test "a shared stylesheet is grouped once across all affected pages", %{old: old, new: new} = ctx do
    for build <- [old, new] do
      for file <- ["index.html", "about/index.html"] do
        write(build, file, page("Hello", ~s(<link rel="stylesheet" href="/style.css">)))
      end

      write(build, "style.css", build.version)
    end

    assert [{"/style.css", [{"/", 0}, {"/about", 1}]}] = review(ctx).shared
  end

  test "a dependency is shared by changed, added and removed pages, also on first publication",
       %{site: site, old: old, new: new} = ctx do
    for {build, extra} <- [{old, "gone"}, {new, "added"}] do
      for file <- ["index.html", "#{extra}/index.html"] do
        write(build, file, page("Hello", ~s(<link rel="stylesheet" href="/style.css">)))
      end

      write(build, "style.css", build.version)
    end

    assert [{"/style.css", [{"/", 0}, {"/added", 1}, {"/gone", 2}]}] = review(ctx).shared
    assert {:ok, %{shared: [{"/style.css", [{"/", 0}, {"/added", 1}]}]}} = Impact.compare(site, nil, new)
  end

  test "responsive variants leave room for other images", %{site: site, new: new} do
    variants = for width <- 1..10, do: "#{width}.png #{width * 200}w"
    for n <- 1..10, do: write(new, "#{n}.png", :binary.copy(<<n>>, 1024 * 1024))
    write(new, "tail.png", "tail")
    write(new, "index.html", page(~s|<img src="10.png" srcset="#{Enum.join(variants, ", ")}"><img src="tail.png">|))
    assert {:ok, %{proposed: frame}} = Visual.compare(site, nil, new, %{before: nil, proposed: "index.html"}, nil)
    refute frame.limited
    assert frame.html =~ "data:image/png;base64," <> Base.encode64("tail")
    assert frame.html =~ "srcset=\"data:image/png;base64,"
    assert byte_size(frame.html) < 5 * 1024 * 1024
  end

  test "a photo case can exceed the inline limit on both sides without inflating the frame", ctx do
    %{site: site, old: old, new: new} = ctx
    user = Brando.Factory.insert(:random_user, role: :superuser)
    gallery = for n <- 1..24, into: "", do: ~s|<img src="/#{n}.jpg" alt="Photo #{n}">|

    for build <- [old, new] do
      write(build, "index.html", page(gallery <> gallery, ~s|<style>body{background:url('/1.jpg')}</style>|))

      for n <- 1..24 do
        pixels = if n == 24, do: build.id, else: n
        write(build, "#{n}.jpg", :binary.copy(<<pixels>>, 1024 * 1024))
      end
    end

    [row] = review(ctx).pages
    assert {:ok, frames} = Visual.compare(site, old, new, row, user, URI.parse("https://admin.test"))

    urls = fn frame ->
      refute frame.limited
      assert byte_size(frame.html) < 24 * 1024
      assert frame.html =~ "img-src data: https://admin.test/admin/config/publishing/review-image/"
      refute frame.html =~ "data:image/jpeg"
      for [_, url] <- Regex.scan(~r/<img src="([^"]+)"/, frame.html), do: url
    end

    before = urls.(frames.before)
    proposed = urls.(frames.proposed)
    assert length(before) == 48
    assert length(Enum.uniq(proposed)) == 24
    assert Enum.take(before, 23) == Enum.take(proposed, 23)
    refute List.last(before) == List.last(proposed)
  end

  test "responsive variants use the image slot width, including on picture sources", %{site: site, new: new} do
    variants = for width <- [200, 400, 800, 1600], do: "#{width}.png #{width}w"
    candidates = Enum.join(variants, ", ")
    write(new, "200.png", "small")
    write(new, "400.png", "medium")

    write(
      new,
      "index.html",
      page("""
      <picture>
        <source sizes="200px" srcset="#{candidates}">
        <img srcset="#{candidates}" sizes="(max-width: 600px) 50vw, 400px">
      </picture>
      """)
    )

    assert {:ok, %{proposed: frame}} = Visual.compare(site, nil, new, %{before: nil, proposed: "index.html"}, nil)
    small = "data:image/png;base64," <> Base.encode64("small") <> " 200w"
    medium = "data:image/png;base64," <> Base.encode64("medium") <> " 400w"
    assert frame.html =~ ~s|srcset="#{small}"|
    assert frame.html =~ ~s|srcset="#{small}, #{medium}"|
    refute frame.limited
  end

  test "responsive variants leave complex slot expressions for the browser" do
    candidates = "small.png 200w, medium.png 400w, large.png 800w"

    assert {[{"small.png", _}, {"medium.png", _}, {"large.png", _}], false} =
             Impact.Srcset.select(candidates, "calc(100vw - 5rem)")

    assert {[{"small.png", _}, {"medium.png", _}], false} =
             Impact.Srcset.select(candidates, "(min-width: 48em) 25rem, 12.5em")
  end

  test "a candidate with no descriptor is standard resolution even after a 2x variant", %{site: site, new: new} do
    write(new, "index.html", page(~s|<img src="/original.png" srcset="/big.png 2x, /small.png">|))
    write(new, "small.png", "small")
    assert {:ok, %{proposed: frame}} = Visual.compare(site, nil, new, %{before: nil, proposed: "index.html"}, nil)
    assert frame.html =~ "data:image/png;base64," <> Base.encode64("small")
    refute frame.limited
  end

  test "a density srcset selects standard resolution regardless of source order", %{site: site, new: new} do
    write(new, "index.html", page(~s|<img src="/original.png" srcset="/big.png 2x, /small.png 1x">|))
    write(new, "small.png", "small")
    assert {:ok, %{proposed: frame}} = Visual.compare(site, nil, new, %{before: nil, proposed: "index.html"}, nil)
    assert frame.html =~ "data:image/png;base64," <> Base.encode64("small") <> " 1x"
    refute frame.limited
  end

  test "repeated files use a bounded space of their own without crowding out later images", %{site: site, new: new} do
    write(new, "logo.svg", :binary.copy("a", 1024 * 1024))
    write(new, "last.png", "last")
    images = String.duplicate(~s|<img src="/logo.svg">|, 100)
    write(new, "index.html", page(images <> ~s|<img src="/last.png">|))
    assert {:ok, %{proposed: frame}} = Visual.compare(site, nil, new, %{before: nil, proposed: "index.html"}, nil)
    assert frame.html =~ "data:image/png;base64," <> Base.encode64("last")
    assert frame.limited
    assert byte_size(frame.html) < 16 * 1024 * 1024
  end

  test "a shifted size cutoff marks an unchanged image differently from a missing one", %{site: site, old: old, new: new} do
    for build <- [old, new] do
      prefix = if build == new, do: ~s|<img src="/first.png">|, else: ""
      write(build, "index.html", page(prefix <> ~s|<img src="/last.png"><img src="/missing.png">|))
      write(build, "last.png", "last")
    end

    write(new, "first.png", :binary.copy("a", 8 * 1024 * 1024))
    assert {:ok, frames} = Visual.compare(site, old, new, %{before: "index.html", proposed: "index.html"}, nil)
    assert frames.before.html =~ "data:image/png;base64," <> Base.encode64("last")
    assert frames.proposed.html =~ ~s|src="data:,impact-omitted"|
    assert frames.proposed.html =~ ~s|src="data:,"|
  end

  test "large resources stay out of visual frames and oversized pages retain the file review",
       %{site: site, old: old, new: new} = ctx do
    write(new, "index.html", page(~s(<img src="/large.png">)))
    write(new, "large.png", :binary.copy(<<0>>, 8 * 1024 * 1024 + 1))
    [row] = review(ctx).pages
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, nil)
    assert frame.limited
    assert byte_size(frame.html) < 1024
    write(new, "index.html", page(:binary.copy("x", 2 * 1024 * 1024)))
    assert {:error, :unavailable} = Visual.compare(site, old, new, row, nil)
    assert {:ok, _} = Impact.details(site, old, new, row)
  end

  test "standalone assets and symlinks cannot escape the retained build",
       %{site: site, old: old, new: new, tmp_dir: root} = ctx do
    write(new, "index.html", page(~s(<img src="/local.png"><img src="https://elsewhere.test/image.png">)))
    [row] = review(ctx).pages
    assert {:ok, %{proposed: frame}} = Visual.compare(site, old, new, row, nil)
    assert frame.limited
    refute frame.html =~ "elsewhere.test"
    File.write!(Path.join(root, "outside.png"), "outside")
    File.ln_s!(Path.join(root, "outside.png"), Path.join(new.build_path, "local.png"))
    assert {:ok, %{proposed: %{limited: true, html: html}}} = Visual.compare(site, old, new, row, nil)
    refute html =~ Base.encode64("outside")
  end

  test "uses the retained pictures behind Brando lazy placeholders",
       %{site: site, old: old, new: new} = ctx do
    for build <- [old, new] do
      write(
        build,
        "index.html",
        page(
          """
          <picture><source data-srcset="/hero.webp 2x">
          <img src="/placeholder.png" data-src="/hero.png" loading="lazy"></picture>
          """,
          "<style>@media (width < 480px) { img { width: 100% } }</style>"
        )
      )

      for ext <- ~w(webp png), do: write(build, "hero." <> ext, build.version <> ext)
    end

    [row] = review(ctx).pages
    assert {:ok, frames} = Visual.compare(site, old, new, row, nil)

    for {frame, build} <- [{frames.before, old}, {frames.proposed, new}] do
      assert frame.html =~ ~s(src="data:image/png;base64,#{Base.encode64(build.version <> "png")}")
      assert frame.html =~ ~s(srcset="data:image/webp;base64,#{Base.encode64(build.version <> "webp")} 2x")
      assert frame.html =~ "(width < 480px)"
      refute frame.limited
    end
  end

  test "a partially pruned build is unavailable on either side of a review", %{site: site, old: old, new: new} do
    for build <- [old, new], do: write(build, "index.html", "Home")
    assert {:error, :unavailable} = Impact.compare(site, old, %{new | file_count: 2, total_size: 9})
    assert {:error, :unavailable} = Impact.compare(site, %{old | file_count: 1, total_size: 9}, new)

    write(new, ".well-known/test.txt", "extra")
    assert {:ok, _} = Impact.compare(site, old, %{new | file_count: 2, total_size: 9})
  end

  test "a change of base changes the destinations of relative links and images", %{old: old, new: new} = ctx do
    for build <- [old, new] do
      write(
        build,
        "index.html",
        page(~s(<a href="buy">Buy</a><img src="tile.png">), ~s(<base href="/#{build.version}/">))
      )

      write(build, "#{build.version}/tile.png", "image")
    end

    findings = review(ctx).findings
    assert [%{kind: :alt, target: "/v2/tile.png"}, %{kind: :link, target: "/v2/buy"}] = findings.introduced
    assert [%{kind: :alt, target: "/v1/tile.png"}, %{kind: :link, target: "/v1/buy"}] = findings.resolved
    assert findings.existing == []
  end

  test "moving an image to an external base changes the missing-alt finding", %{old: old, new: new} = ctx do
    write(old, "index.html", page(~s(Home<img src="tile.png">)))
    write(old, "tile.png", "image")
    write(new, "index.html", page(~s(Home<img src="/tile.png">), ~s(<base href="https://other.test/">)))

    findings = review(ctx).findings
    assert [%{kind: :alt, target: "https://other.test/tile.png"}] = findings.introduced
    assert [%{kind: :alt, target: "/tile.png"}] = findings.resolved
    assert findings.existing == []
  end

  test "relative assets resolve against the source page or stylesheet's directory", %{new: new} = ctx do
    write(new, "index.html", page("Home"))

    for dir <- ["one", "two"] do
      write(
        new,
        "#{dir}/news/index.html",
        page(~s(<img src="tile.png">), ~s(<link rel="stylesheet" href="style.css">))
      )

      write(new, "#{dir}/style.css", ~s|body { background: url(tile.png) }|)
    end

    assert [
             %{kind: :alt, target: "/one/tile.png", paths: ["/one/news"]},
             %{kind: :alt, target: "/two/tile.png", paths: ["/two/news"]},
             %{kind: :asset, target: "/one/tile.png", paths: ["/one/news"]},
             %{kind: :asset, target: "/two/tile.png", paths: ["/two/news"]}
           ] = review(ctx).findings.introduced
  end

  test "a listed redirect shows the original path and a regex rule keeps its pattern", %{new: new} = ctx do
    write(new, "about/index.html", page("About"))
    listed = [%{source: "/old-about.html", target: "/about", status: 301}]
    rules = [{"en", %{from: "/docs/[0-9]+$", to: "/about", code: 302}}]
    {list, []} = Brando.SSG.RedirectList.build(listed, ["/about"], rules)
    write(new, "_redirects.json", Jason.encode!(list))

    {_, lines} = review(ctx).redirects
    assert "/old-about.html 301 /about" in lines
    assert "en /docs/[0-9]+$ 302 /about" in lines
  end

  test "saved redirect languages affect routing even with the same rules", %{old: old, new: new} = ctx do
    redirects = [%{source: "/old", pattern: "/old$", exact: true, language: "en", target: "/", status: 301}]

    for {build, default} <- [{old, "en"}, {new, "no"}] do
      write(build, "index.html", page("Home"))

      write(
        build,
        "_redirects.json",
        Jason.encode!(%{languages: ["en", "no"], default_language: default, redirects: redirects})
      )
    end

    assert {before, proposed} = review(ctx).redirects
    assert "default_language en" in before
    assert "default_language no" in proposed
    assert "languages en no" in proposed
  end

  test "changes to the error page and robots file show up without SEO checks", %{site: site, old: old, new: new} = ctx do
    for build <- [old, new] do
      write(build, "index.html", page("Home"))
      write(build, "404.html", ~s(<meta name="robots" content="noindex"><h1>#{build.version}</h1>))
      write(build, "robots.txt", "User-agent: *\nDisallow: /#{build.version}")
    end

    report = review(ctx)
    assert [%{path: "/404.html"} = error, %{path: "/robots.txt"} = robots] = report.pages
    assert {:ok, [{:text, "v1", "v2"}]} = Impact.details(site, old, new, error)

    assert {:ok, [{:text, "User-agent: *\nDisallow: /v1", "User-agent: *\nDisallow: /v2"}]} =
             Impact.details(site, old, new, robots)

    assert report.checked == 1
    assert report.findings.existing == []
    assert report.findings.introduced == []

    File.rm!(Path.join(new.build_path, "robots.txt"))
    File.rm!(Path.join(new.build_path, "404.html"))
    assert %{counts: %{removed: 2}, findings: %{introduced: []}} = review(ctx)
  end

  test "first publication, then a change to text, metadata and a link", %{old: old, new: new, site: site} = ctx do
    write(new, "index.html", page(~s(<a href="/other">New</a>), "<title>New</title>"))
    assert {:ok, %{counts: %{added: 1}}} = Impact.compare(site, nil, new)
    write(old, "index.html", page(~s(<a href="/gone">Old</a>), "<title>Old</title>"))
    assert %{pages: [row], counts: %{modified: 1}} = review(ctx)
    assert row.layers == [:text, :metadata, :links]
    assert {:ok, [{:text, "Old", "New"}, {:metadata, _, _}, {:links, _, _}]} = Impact.details(site, old, new, row)
  end

  test "unchanged documents ignore nonces and CSRF, but referenced file contents count", %{old: old, new: new} = ctx do
    for build <- [old, new] do
      write(
        build,
        "index.html",
        page(
          ~s(<script nonce="#{build.id}" src="/app.js"></script>Home),
          ~s(<meta name="csrf-token" content="#{build.id}">)
        )
      )

      write(build, "app.js", "abc")
    end

    assert %{pages: []} = review(ctx)
    write(new, "app.js", "xyz")
    assert %{pages: [%{layers: [:assets], replaced: ["/app.js"]}]} = review(ctx)
  end

  test "a removed destination breaks links even on unchanged pages, with old and fixed issues separate",
       %{old: old, new: new} = ctx do
    for build <- [old, new] do
      for path <- ["index.html", "en/about/index.html"] do
        write(build, path, page(~s(<a href="https://kyst.test/tickets/?lang=en#buy">Buy</a>
        <a href="/old">Old</a><a href="/fixed">Fixed</a><a href="https://elsewhere.test">Away</a>)))
      end
    end

    write(old, "tickets/index.html", page("Tickets"))
    write(new, "fixed/index.html", page("Fixed"))
    report = review(ctx)
    assert report.counts == %{removed: 1, added: 1}

    assert [%{kind: :link, paths: ["/", "/en/about"]}, %{kind: :removed, paths: ["/tickets"]}] =
             report.findings.introduced

    assert [%{target: "/old"}] = report.findings.existing
    assert [%{target: "/fixed"}] = report.findings.resolved
  end

  test "applies the build's redirect language and detects a loop", %{old: old, new: new} = ctx do
    write(old, "was/index.html", page("Old"))
    write(new, "index.html", page(~s(<a href="/was">Was</a><a href="/loop">Loop</a>)))

    write(
      new,
      "_redirects.json",
      Jason.encode!(%{
        languages: ["en", "no"],
        default_language: "en",
        redirects:
          for(
            {from, to, lang} <- [
              {"/was", "/bad", "no"},
              {"/was", "/", "en"},
              {"/loop", "/back", "en"},
              {"/back", "/loop", "en"}
            ],
            do: %{source: from, pattern: from <> "$", exact: true, language: lang, target: to, status: 301}
          )
      })
    )

    report = review(ctx)
    assert report.redirects
    assert Enum.all?(report.findings.introduced, &(&1.kind == :loop))
    assert Enum.any?(report.findings.introduced, &("/" in &1.paths))
  end

  test "finds SEO, image and heading regressions and separates dynamic routes", %{old: old, new: new} = ctx do
    put_test_env(Brando.SSG.LocalDelivery, dynamic_paths: ["/api"])
    write(old, "index.html", page("Old", ~s(<link rel="alternate" hreflang="no" href="/">)))

    write(
      new,
      "index.html",
      page(
        ~s(<h1>Title</h1><h3>Oops</h3><img src="/gone.jpg" srcset="/a.jpg 1x, /b.jpg 2x"><a href="/api/news">News</a>),
        ~s(<meta name="robots" content="noindex, follow">)
      )
    )

    write(new, "a.jpg", "a")
    report = review(ctx)
    assert Enum.map(report.findings.introduced, & &1.kind) == [:alt, :asset, :asset, :headings, :language, :noindex]
    assert [%{target: "/api/news"}] = report.findings.unverified
  end

  test "follows shared CSS dependencies and downloads, including an import cycle", %{old: old, new: new} = c do
    for build <- [old, new] do
      write(
        build,
        "index.html",
        page(~s(<a href="/guide.pdf">Guide</a>), ~s(<link rel="stylesheet" href="/assets/site.css">))
      )

      write(build, "assets/site.css", ~s|@import url(nested.css); body { background: url(../hero.jpg) }|)
      write(build, "assets/nested.css", ~s|@import url(site.css); @font-face { src: url("missing.woff2") }|)
      write(build, "hero.jpg", build.version)
      write(build, "guide.pdf", build.version)
    end

    report = review(c)
    assert [%{kind: :asset, target: "/assets/missing.woff2"}] = report.findings.existing
    assert [%{layers: [:assets], replaced: files}] = report.pages
    assert Enum.sort(files) == ["/guide.pdf", "/hero.jpg"]
  end

  test "srcset, inline CSS, media, and the deployment host use the selected site's files", %{new: new} = c do
    write(
      new,
      "index.html",
      page("""
      <img alt="" srcset="data:image/gif;base64,AAAA 1x, /one.jpg, /two.jpg 2x">
      <img alt="" src="//cdn.kyst.test/media/new.jpg">
      <div style="background: url('/bg.jpg')">Page</div>
      <style>.icon { background-image: url(/icon.svg); }</style>
      <a href="https://other-site.test/absent">Another site</a>
      """)
    )

    for strategy <- ["rsync", "s3"] do
      report = review(%{c | new: %{new | deploy_config: %{"strategy" => strategy, "cdn_url" => "https://cdn.kyst.test"}}})

      assert Enum.map(report.findings.introduced, & &1.target) ==
               ["//cdn.kyst.test/media/new.jpg", "/bg.jpg", "/icon.svg", "/one.jpg", "/two.jpg"]
    end
  end

  test "attribute-only changes have a readable HTML diff, with tokens removed", %{site: site, old: old, new: new} = c do
    for build <- [old, new] do
      write(build, "index.html", page(~s(<div nonce="secret" id="#{build.version}">Home</div>)))
    end

    assert [row] = review(c).pages
    assert {:ok, [{:markup, before, proposed}]} = Impact.details(site, old, new, row)
    assert before =~ ~s(id="v1")
    assert proposed =~ ~s(id="v2")
    refute proposed =~ "secret"
    assert {:error, :unavailable} = Impact.details(site, old, new, %{row | proposed: "../v1/index.html"})
  end

  test "removing a file with no markup change still gives the editor a diff", %{site: site, old: old, new: new} = c do
    for build <- [old, new], do: write(build, "index.html", page(~s(<img alt="" src="/logo.png">Home)))
    write(old, "logo.png", "image")
    assert [row] = review(c).pages
    assert {:ok, [{:assets, "logo.png", ""}]} = Impact.details(site, old, new, row)
  end

  test "moving an unresolved link to a runtime route does not count as a fix", %{old: old, new: new} = c do
    put_test_env(Brando.SSG.LocalDelivery, dynamic_paths: ["/api"])
    for build <- [old, new], do: write(build, "index.html", page(~s(<a href="/api/data">Data</a>)))
    report = review(%{c | old: %{old | deploy_config: %{"strategy" => "rsync"}}})
    assert report.findings.resolved == []
    assert [%{target: "/api/data"}] = report.findings.unverified
  end

  test "a comparison cannot cross sites, read pruned files or follow symlinks", %{site: site, old: old, new: new} = ctx do
    assert {:error, :unavailable} = Impact.compare(site, old, %{new | site_id: 2})
    assert {:error, :unavailable} = Impact.compare(site, %{old | pruned_at: DateTime.utc_now()}, new)
    assert {:error, :unavailable} = Impact.compare(site, old, %{new | build_path: "/tmp/unmanaged"})
    write(old, "private/index.html", page("No"))
    File.ln_s!(Path.join(old.build_path, "private"), Path.join(new.build_path, "linked"))
    assert [%{path: "/private", state: :removed}] = review(ctx).pages
  end
end

defmodule Brando.ImpactTest do
  # Not async: changes the node-wide sites path and local delivery routes.
  use Brando.ConnCase, async: false

  alias Brando.Impact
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

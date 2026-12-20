defmodule E2E.MultiSiteHosts do
  @moduledoc """
  Two sites whose environments are bound to hosts in every served-hosts
  state, for screenshots of the environments and sites screens. Needs a
  server started with `BRANDO_E2E_MULTI_SITE=1` (`config/e2e.exs`), which
  turns on multi-site tenancy and the served hosts file with this module as
  its resolver. Runs inside the screenshot's sandbox, like any fixture.

  Acme, which the admin opens on, has a served domain and redirect hosts
  that are served, waiting for DNS and not resolving; a staging domain
  waiting for DNS with a redirect host that is not a full host name; an
  environment with no domain; an environment with a key of 30 characters
  and no hyphen, a domain of 60 characters and a longer redirect host, none
  of them resolving; and three entries in its operation log. Beta has a
  redirect host stored with a trailing dot, which is never served, and a
  long staging domain that does not resolve.

  Options: `:site_admin` makes the E2E admin a site administrator of Acme
  instead of a superuser, who sees the hosts but may not change them;
  `:unwritable` adds a host the file cannot take, so it is "not in the file
  yet" and the screen shows the file's error. `:static` makes Acme a static
  site the installation serves itself (the deploy strategy `:local`), for the
  publishing screen; `:published` adds three builds to it, the newest
  deployed and so published, with a ready one before it and one whose three
  URLs failed; with `:no_preview_host` too, Acme's environments then have no
  domain, so the publishing screen has no host for its previews. `:queued` adds Norwegian to Acme and schedules a copy from
  its production to its staging environment for tomorrow, with Oban in
  manual mode, so the sites screen shows the seeding queued and the
  environments screen the pending copy. `:deploy_targets` makes Acme static
  with two allowed S3 targets, for the sites screen's lists. `:rsync` makes
  Acme static, deploying with rsync to an allowed target, with its SSH key
  made, for the delivery setup's SSH key; `rsync: :review` adds its host
  key accepted, a connection test that succeeded and a listing of the target
  to review, `rsync: :unknown` the same with the target reviewed and files
  Brando did not put there, `rsync: :choice` a second allowed target. `:publisher`, with
  `:rsync` and groups authorization (`BRANDO_AUTHORIZATION_MODE=groups`),
  adds a ready and a failed build and makes the E2E admin an editor of Acme
  who may build and deploy, not configure publishing. `:many_sites` adds
  eleven more sites with a live environment each, the first with a long name,
  and a schema for Acme's staging environment and the long-named site, which
  the navigation's switcher can switch to. `:usage` gives Acme 30 days of
  usage, measured and with traffic, and adds Gamma, with traffic and no
  measurement, for the sites screen's usage; Beta has none. `:publish`,
  with `:published`, puts the navigation's Publish button in a state:
  `:changes` (two pages created since the deploy), `:ready` (a build made
  without deploying it), `:failed` or `:publishing` (a build halfway).
  `:every_state`, with `:static`, gives Acme a build in each state the
  publishing screen shows: one earlier with its files removed, one earlier,
  a failed one, the live one, a ready one, one building and one scheduled.
  """

  @behaviour Brando.Tenant.ServedHosts.Resolver

  import Ecto.Query, only: [from: 2]

  alias Brando.Environments.Environment
  alias Brando.Repo
  alias Brando.Sites.Usage
  alias Brando.SSG.Builds
  alias Brando.Tenant
  alias Brando.Tenant.{Access, Cache, Registry, ServedHosts}
  alias Ecto.Adapters.SQL

  @server {203, 0, 113, 10}
  @elsewhere {198, 51, 100, 24}

  @impl Brando.Tenant.ServedHosts.Resolver
  def lookup(host)
      when host in ~w(acme.example.com www.acme.example.com shop.acme.example.com beta.example.com www.beta.example.com),
      do: {:ok, [@server]}

  def lookup("acme.example.net"), do: {:ok, [@elsewhere]}

  def lookup("staging.acme.example.com"),
    do: {:ok, [@elsewhere, {0x2001, 0xDB8, 0, 0, 0, 0, 0, 0x24}]}

  def lookup(_host), do: {:error, :nxdomain}

  def setup(admin, opts \\ []) do
    unless Tenant.mode() == :multi and ServedHosts.enabled?() do
      raise "the multi-site-hosts fixture needs a server started with BRANDO_E2E_MULTI_SITE=1"
    end

    reset_file()
    # Database rollback reuses the same site key and version numbers. Each
    # scenario needs its own artifacts, removed with the server instance.
    root = Path.dirname(Path.dirname(file()))
    Application.put_env(:brando, :sites_path, Path.join(root, "sites-#{System.unique_integer([:positive])}"))

    # Sites cached from an earlier sandbox are gone from the database
    Cache.clear()

    %{acme: acme, acme_live: acme_live, acme_staging: acme_staging, acme_hosts: acme_hosts} =
      create_sites(admin)

    if opts[:unwritable], do: unwritable(acme_live, acme_hosts)

    delivery_options(acme, acme_live, admin, opts)
    deploy_options(acme, acme_live, admin, opts)
    state_options(acme, acme_live, acme_staging, admin, opts)

    if opts[:site_admin] do
      admin = admin |> Ecto.Changeset.change(role: :admin) |> Repo.update!()
      {:ok, _} = Access.grant(admin, acme, :admin)
      admin
    else
      admin
    end
  end

  defp create_sites(admin) do
    acme = site("Acme", "acme")
    beta = site("Beta", "beta")

    acme_hosts = ~w(www.acme.example.com acme.example.net old-acme.example.org)

    acme_live =
      environment(acme, admin, "production", "Production", true, "acme.example.com", acme_hosts)

    acme_staging =
      environment(acme, admin, "staging", "Staging", false, "staging.acme.example.com", [
        "preview"
      ])

    acme_spring = environment(acme, admin, "spring", "Spring redesign", false, nil, [])

    environment(
      acme,
      admin,
      "autumncampaignlandingpages2026",
      "Autumn campaign",
      false,
      "autumn-campaign-landing-pages-for-the-north.acme.example.com",
      ["www.autumn-campaign-landing-pages-for-the-north.acme.example.com"]
    )

    beta_live =
      environment(beta, admin, "production", "Production", true, "beta.example.com", [
        "www.beta.example.com"
      ])

    environment(
      beta,
      admin,
      "staging",
      "Staging",
      false,
      "staging-for-the-autumn-campaign.beta.example.com",
      []
    )

    # Stored before Brando refused a trailing dot: no request names it
    Repo.update_all(
      from(e in Environment, where: e.id == ^beta_live.id),
      [set: [redirect_hosts: ["www.beta.example.com", "beta.example.org."]]],
      prefix: "public"
    )

    for environment <- [acme_live, beta_live], do: create_schema(environment)

    for {environment, operation, note} <- [
          {acme_spring, :create, nil},
          {acme_staging, :copy, "Product texts for the spring campaign, copied from production"},
          {acme_live, :set_live, nil}
        ] do
      Repo.insert!(
        %Brando.Environments.OperationLog{
          site_id: acme.id,
          target_environment_id: environment.id,
          creator_id: admin.id,
          operation: operation,
          note: note
        },
        prefix: "public"
      )
    end

    Cache.warm()
    ServedHosts.check()

    %{acme: acme, acme_live: acme_live, acme_staging: acme_staging, acme_hosts: acme_hosts}
  end

  # In the file already, then a host the file cannot take
  defp unwritable(acme_live, acme_hosts) do
    File.chmod!(Path.dirname(file()), 0o555)

    Repo.update_all(
      from(e in Environment, where: e.id == ^acme_live.id),
      [set: [redirect_hosts: acme_hosts ++ ["shop.acme.example.com"]]],
      prefix: "public"
    )

    Cache.warm()
    ServedHosts.check()
  end

  defp delivery_options(acme, acme_live, admin, opts) do
    if opts[:static] || opts[:published] || opts[:deploy_targets],
      do: serve_statically(acme, acme_live, admin, opts[:published])

    if opts[:no_preview_host], do: unbind(acme)
    if opts[:publish], do: publish_state(acme, acme_live, admin, opts[:publish])
    if opts[:every_state], do: every_state(acme, acme_live, admin)
  end

  defp deploy_options(acme, acme_live, admin, opts) do
    if opts[:rsync], do: deploy_with_rsync(acme, admin, opts[:rsync])
    if opts[:publisher], do: publisher(acme, acme_live, admin)

    if opts[:deploy_targets] do
      {:ok, _acme} =
        Registry.update_site_deploy_targets(
          Registry.get_site(acme.id),
          %{allowed_s3_targets: ["s3://acme-first", "s3://acme-second"]},
          :system
        )

      Cache.warm()
    end
  end

  defp state_options(acme, acme_live, acme_staging, admin, opts) do
    if opts[:queued], do: queue(acme, acme_live, acme_staging, admin)
    # Both switcher scenarios enter a working environment.
    if opts[:many_sites] || opts[:publish] == :ready, do: create_schema(acme_staging)
    if opts[:review], do: review_pages(acme, acme_live, acme_staging, admin)
    if opts[:many_sites], do: many_sites(admin)
    if opts[:usage], do: usage(acme, acme_live, admin)
  end

  defp review_pages(site, live, staging, admin) do
    create_schema(staging)

    for {environment, title} <- [{live, "Spring collection"}, {staging, "Summer collection"}] do
      Tenant.with_prefix(Tenant.prefix(site, environment), fn ->
        {:ok, _} =
          Brando.Pages.create_page(
            %{
              title: title,
              uri: "collections",
              language: "en",
              template: "frontend_edit.html",
              status: :published
            },
            admin
          )
      end)
    end
  end

  @doc """
  Makes the served hosts file's folder writable again after the
  `:unwritable` fixture, so the next fixture of any kind finds it as the
  server left it. `scripts/server.sh stop` does the same and removes the
  folder. Does nothing on a server started without `BRANDO_E2E_MULTI_SITE=1`.
  """
  def restore_file_dir do
    with config when is_list(config) <- Application.get_env(:brando, ServedHosts),
         file when is_binary(file) <- config[:file],
         true <- File.dir?(Path.dirname(file)) do
      File.chmod!(Path.dirname(file), 0o755)
    end

    :ok
  end

  # No environment of the site has a host left to open a build's preview on
  defp unbind(site) do
    Repo.update_all(
      from(e in Environment, where: e.site_id == ^site.id),
      [set: [domain: nil, redirect_hosts: []]],
      prefix: "public"
    )

    Cache.warm()
  end

  defp serve_statically(site, live, admin, published?) do
    {:ok, site} =
      Registry.update_site(site, %{
        delivery_mode: :static,
        deploy_config: %{strategy: :local, retention_count: 10}
      })

    if published? do
      ready = build(site, live, admin)

      {:ok, _failed} =
        Builds.update(build(site, live, admin, false), %{
          status: :failed,
          built_at: DateTime.utc_now(),
          url_count: 3,
          # A failed build stores the URLs it wrote
          processed_urls: 0,
          failed_urls: ["/ (HTTP 500)", "/about (HTTP 500)", "/contact (HTTP 500)"],
          build_log: "Build failed: 3 URLs failed\n"
        })

      {:ok, _deployed} = Brando.SSG.Deploy.deploy(build(site, live, admin), creator: admin)
      ready
    end

    Cache.warm()
  end

  # After `:published`: two pages created since the deployed build, a build
  # made with Preview first, a failed build, or a build that is building
  defp publish_state(site, live, admin, :changes) do
    Tenant.with_prefix(Tenant.prefix(site, live), fn ->
      for {title, uri} <- [{"Opening hours", "opening-hours"}, {"Spring campaign", "spring-campaign"}] do
        {:ok, _page} =
          Brando.Pages.create_page(
            %{title: title, uri: uri, language: "en", template: "default.html", status: :published},
            admin
          )
      end
    end)
  end

  defp publish_state(site, live, admin, :visual) do
    deployed = Builds.deployed_build(site.id)
    candidate = build(site, live, admin)

    {url, html} =
      Tenant.with_prefix(Tenant.prefix(site, live), fn ->
        page = Repo.get_by!(Brando.Pages.Page, uri: "index", language: :en)
        {:ok, entry} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)
        {:ok, identifier} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
        shared_pages(page, admin)
        {identifier.url, entry.rendered_blocks}
      end)

    # A valid pixel with padding beyond the inline review limit.
    pixel = Base.decode64!("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
    photo = pixel <> :binary.copy(<<0>>, 9 * 1024 * 1024)

    for {build, heading, colour} <- [
          {deployed, "Welcome", "midnightblue"},
          {candidate, "Welcome to Brando!", "darkslategray"}
        ] do
      style = """
      @import "links.css" layer(nav) supports(selector(a:any-link)) screen;
      body { margin:0; font: 24px/1.5 system-ui; color: #{colour}; background: linen }
      header { display:flex; justify-content:space-between; margin:0 7%; padding:32px 0; border-bottom:1px solid; }
      article { min-height:1200px; padding:48px 7%; }
      h1 { margin:0 0 48px; font:normal 8vw/1.05 Georgia; letter-spacing:-.055em; }
      p { max-width:32em; }
      @media(min-width:700px) and (max-width:800px) { article {display:none} }
      footer { color:black; padding:0 7%; }
      [data-ll-srcset], [data-ll-srcset] img { opacity:0; }
      [data-ll-srcset-initialized], [data-ll-srcset] img[data-ll-loaded] { opacity:1; }
      @media(max-width:480px) { body{font-size:18px} h1{font-size:44px;max-width:230px;white-space:nowrap;overflow:hidden} }
      #{if build == candidate, do: "@media(max-width:480px) { footer section { opacity:0 } }"}
      """

      page = """
      <!doctype html><html><head><title>Acme</title><link rel="canonical" href="#{url}">
      <link rel="stylesheet" href="/design.css"></head><body>
      <header><strong>Acme</strong><a href="/admin">Journal</a></header>
      #{String.replace(html, "Welcome to Brando!", heading)}
      <footer>
      #{if build == candidate, do: "<p>South</p><p>North</p>", else: "<p>North</p><p>South</p>"}
      <section><p>Opening hours</p></section>
      <picture data-ll-srcset><source data-srcset="/large-mark.svg 2x, /mark.svg"><img data-ll-srcset-image src="/placeholder.svg" data-src="/mark.svg" alt="Mark"></picture>
      </footer>
      <script>document.body.replaceChildren()</script></body></html>
      """

      file = Path.join(String.trim(url, "/"), "index.html")

      files =
        Map.new([
          {"index.html", page},
          {file, page},
          {"journal/index.html", page},
          {"details/index.html", visual_details(build == candidate)},
          {"images/index.html",
           """
           <div><picture><source media="(max-width: 500px)" srcset="/mobile.png"><img src="/photo.png" alt="Case cover"></picture></div>
           <img src="/large.svg" width="12" height="8" alt="Large"><img src="/missing.svg" width="12" height="8" alt="Missing">
           """},
          {"photo.png", photo},
          {"mobile.png", pixel <> build.version},
          {"large.svg",
           ~s(<svg xmlns="http://www.w3.org/2000/svg" width="12" height="8"></svg>) <>
             if(build == candidate, do: :binary.copy(" ", 8 * 1024 * 1024), else: "")},
          {"design.css", style},
          {"links.css", "header a[href]:any-link { padding-right: 10px; }"},
          {"large-mark.svg",
           """
           <svg xmlns="http://www.w3.org/2000/svg" width="48" height="16">
             <rect width="24" height="16" fill="navy"/><rect x="24" width="24" height="16" fill="orange"/>
           </svg>
           """},
          {"mark.svg",
           """
           <svg xmlns="http://www.w3.org/2000/svg" width="#{if build == candidate, do: 18, else: 12}" height="8">
             <rect width="100%" height="8" fill="#{colour}"/>
           </svg>
           """}
        ])

      files = if build == deployed, do: Map.put(files, "missing.svg", files["large.svg"]), else: files

      for {name, data} <- files do
        path = Path.join(build.build_path, name)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, data)
      end

      bytes = Enum.sum_by(Map.values(files), &byte_size/1)
      {:ok, _} = Builds.update(build, %{file_count: map_size(files), total_size: bytes})
    end
  end

  defp publish_state(site, live, admin, :impact) do
    deployed = Builds.deployed_build(site.id)
    candidate = build(site, live, admin)

    for {build, page, title} <- [{deployed, "studio", "Studio"}, {candidate, "work", "Our work"}] do
      for {path, content} <- [
            {"", ~s(<h1>Acme</h1><a href="/#{page}">#{title}</a>)},
            {page, "<h1>#{title}</h1>"},
            {"about", ~s(<h1>About</h1><a href="/studio">Studio</a><img src="/logo.svg" alt="Acme">)}
          ] do
        dir = Path.join(build.build_path, path)
        File.mkdir_p!(dir)

        File.write!(
          Path.join(dir, "index.html"),
          ~s(<head><title>Acme</title><link rel="canonical" href="/#{path}"></head><body>#{content}</body>)
        )
      end

      files = Path.wildcard(Path.join(build.build_path, "**/index.html"))
      bytes = Enum.sum_by(files, &File.stat!(&1).size)
      {:ok, _} = Builds.update(build, %{file_count: length(files), total_size: bytes})
    end
  end

  defp publish_state(site, live, admin, :ready), do: build(site, live, admin)

  defp publish_state(site, live, admin, :failed) do
    {:ok, _failed} =
      Builds.update(build(site, live, admin, false), %{
        status: :failed,
        built_at: DateTime.utc_now(),
        build_log: "Build failed: the renderer did not answer\n"
      })
  end

  # Its job is running, as far as the button can tell
  defp publish_state(site, live, admin, :publishing) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, build} =
        Builds.request_build(Registry.get_site(site.id), live, creator: admin, auto_deploy: true)

      {:ok, _building} =
        Builds.update(build, %{
          status: :building,
          started_at: DateTime.utc_now(),
          url_count: 40,
          processed_urls: 12
        })

      Repo.update_all(
        from(job in Oban.Job, where: job.worker == "Brando.Worker.SSGBuild"),
        [set: [state: "executing", attempted_at: DateTime.utc_now()]],
        prefix: "public"
      )
    end)
  end

  defp visual_details(candidate?) do
    {price, city, focal, fit} = if candidate?, do: {40, "Oslo", "90%", "contain"}, else: {20, "Rome", "10%", "cover"}

    """
    #{if candidate?, do: "<style>@media (max-width: 480px) { #price { display: none; } }</style>"}
    <div id="price"><strong>Price</strong> $#{price}</div>
    <div id="city">Visit <strong>#{city}</strong></div>
    <div id="hero" style="height:100px;background-image:url(/mark.svg)"></div>
    <img src="/large-mark.svg" alt="Focal" width="80" height="80" style="object-fit:cover;object-position:#{focal} 50%">
    <img src="/large-mark.svg" alt="Fit" width="80" height="80" style="object-fit:#{fit}">
    <svg width="240" height="80">
      <foreignObject width="240" height="80"><p id="caption">#{city}</p></foreignObject>
    </svg>
    """
  end

  defp shared_pages(page, admin) do
    [%{block: block} | _] = Repo.preload(page, entry_blocks: :block).entry_blocks

    for uri <- ~w(journal about archive atlas autumn catalogue contact design exhibitions identity information
                  interviews library news people posters projects publications research services studio summer winter) do
      entry =
        Repo.insert!(%Brando.Pages.Page{
          uri: uri,
          title: String.capitalize(uri),
          language: :en,
          status: :published,
          creator_id: admin.id,
          template: "default.html",
          entry_blocks: [
            %Brando.Pages.Page.Blocks{
              sequence: 0,
              block: %Brando.Content.Block{
                type: :module,
                uid: Brando.Utils.generate_uid(),
                module_id: block.module_id,
                source: Brando.Pages.Page.Blocks,
                creator_id: admin.id
              }
            }
          ]
        })

      {:ok, _} = Brando.Content.create_identifier(Brando.Pages.Page, entry)
    end
  end

  # Each deploy makes the build before it earlier (archived)
  defp every_state(site, live, admin) do
    deploy = fn note ->
      ready = build(site, live, admin)
      {:ok, ready} = Builds.update(ready, %{note: note})
      {:ok, deployed} = Brando.SSG.Deploy.deploy(ready, creator: admin)
      deployed
    end

    pruned = deploy.(nil)
    {:ok, _pruned} = Builds.update(pruned, %{pruned_at: DateTime.utc_now()})
    deploy.("Opening hours")

    {:ok, _failed} =
      Builds.update(build(site, live, admin, false), %{
        status: :failed,
        built_at: DateTime.utc_now(),
        url_count: 12,
        processed_urls: 9,
        failed_urls: ["/en/shop (HTTP 500)", "/en/shop/gifts (HTTP 500)", "/en/contact (HTTP 500)"],
        build_log: "Build failed: 3 URLs failed\n"
      })

    deploy.("Homepage campaign update")
    {:ok, _ready} = Builds.update(build(site, live, admin), %{note: "Christmas campaign"})

    # Their jobs wait: the E2E server would run them at once
    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, building} = Builds.request_build(Registry.get_site(site.id), live, creator: admin)

      {:ok, _building} =
        Builds.update(building, %{
          status: :building,
          started_at: DateTime.utc_now(),
          url_count: 12,
          processed_urls: 5
        })

      tomorrow = Brando.timezone() |> DateTime.now!() |> DateTime.add(1, :day)
      at = %{tomorrow | hour: 6, minute: 0, second: 0, microsecond: {0, 6}}

      {:ok, _scheduled} =
        Builds.request_build(Registry.get_site(site.id), live,
          creator: admin,
          note: "Christmas opening hours",
          scheduled_at: at
        )
    end)

    Cache.warm()
  end

  defp deploy_with_rsync(site, admin, found) do
    target = "deploy@static.example.com:/srv/sites/acme"
    next = "deploy@static.example.com:/srv/sites/acme-next"
    allowed = if found == :choice, do: [target, next], else: [target]

    {:ok, site} =
      Registry.update_site_deploy_targets(Registry.get_site(site.id), %{allowed_rsync_targets: allowed}, :system)

    {:ok, site} =
      Registry.update_site(site, %{
        delivery_mode: :static,
        deploy_config: %{strategy: :rsync, target: target, port: 2222}
      })

    # Deploy files are on disk, outside the sandbox: an earlier run's would stay
    File.rm_rf!(Brando.SSG.DeployFiles.dir(site))
    {:ok, _public_key} = Brando.SSG.SSH.ensure_key(site, admin)
    if found in [:review, :unknown], do: target_found(site, target, found)
    Cache.warm()
  end

  @host_key "AAAAC3NzaC1lZDI1NTE5AAAAIMRFzTKqWAU2MmY9UVN3ZoZSvU9eRSHMLtR+ApYIr5Ru"

  # Out of the installation's groups, into a group of Acme's that publishes
  defp publisher(site, live, admin) do
    alias Brando.Authorization.{Groups, Migration, Scope}

    {:ok, _} = Migration.run()
    build(site, live, admin)

    {:ok, _failed} =
      Builds.update(build(site, live, admin, false), %{
        status: :failed,
        built_at: DateTime.utc_now(),
        url_count: 3,
        processed_urls: 1,
        failed_urls: ["/about (HTTP 500)"],
        build_log: "Deploying to deploy@static.example.com:/srv/sites/acme\nBuild failed: 1 URL failed\n"
      })

    scope = Scope.site(admin, site)

    {:ok, group} =
      Groups.create(
        scope,
        %{name: "Publishers"},
        ~w(brando.admin.access brando.profile.read brando.profile.update brando.publishing.read brando.publishing.build brando.publishing.deploy)
      )

    {:ok, :ok} = Groups.add_member(scope, group.id, admin.id)

    Repo.delete_all(from(m in "authorization_user_groups", where: m.user_id == ^admin.id and m.group_id != ^group.id),
      prefix: "public"
    )

    admin |> Ecto.Changeset.change(role: :editor) |> Repo.update!()
    {:ok, _} = Access.grant(Repo.get!(Brando.Users.User, admin.id), site, :editor)
    Cache.warm()
  end

  # The files `Brando.SSG.TargetReview` keeps, as a test of the target writes them
  defp target_found(site, target, found) do
    alias Brando.SSG.DeployFiles

    :ok = DeployFiles.write(site, :known_hosts, "[static.example.com]:2222 ssh-ed25519 #{@host_key}\n")

    paths =
      case found do
        :review ->
          ~w(.htaccess .well-known/ .well-known/acme-challenge/ .well-known/acme-challenge/a1 cgi-bin/ cgi-bin/mail.cgi
             index.php old-site/ old-site/about.html old-site/contact.html old-site/img/ old-site/img/logo.png wp-content/
             wp-content/uploads/ wp-content/uploads/2023.jpg)

        :unknown ->
          ["error_log", "backup-2025.zip", "stats/", "stats/index.html", "stats/usage.png"]
      end

    htaccess = "# BEGIN WordPress\nRewriteEngine On\nRewriteRule ^index\\.php$ - [L]\n# END WordPress\n"

    state = %{
      target: target,
      port: 2222,
      host_keys: [{"ssh-ed25519", @host_key}],
      reviewed: found == :unknown,
      uploaded: if(found == :unknown, do: ["index.html"], else: []),
      confirmed: [],
      found: %{
        paths: paths,
        digest: Brando.SSG.TargetPaths.digest(paths),
        htaccess: if(found == :review, do: {:ok, htaccess})
      }
    }

    :ok = DeployFiles.write(site, :target_state, :erlang.term_to_binary(state))

    # The record of a connection test that succeeded (`Brando.SSG.SSH.connection/1`)
    {:ok, public_key} = Brando.SSG.SSH.public_key(site)

    tested = %{
      target: target,
      port: 2222,
      key: :crypto.hash(:sha256, public_key),
      host_keys: [{"ssh-ed25519", @host_key}]
    }

    connection = %{tested: tested, result: :connected, at: DateTime.utc_now()}
    :ok = DeployFiles.write(site, :connection, :erlang.term_to_binary(connection))
  end

  # Jobs the inline Oban of the E2E server would run at once
  defp queue(site, live, staging, admin) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      {:ok, _site} = Registry.update_site(Registry.get_site(site.id), %{languages: ["en", "no"]})

      {:ok, _job} =
        Brando.Environments.schedule_copy(live, staging, DateTime.add(DateTime.utc_now(), 1, :day), creator: admin)
    end)

    Cache.warm()
  end

  defp many_sites(admin) do
    names = [
      "Northern Lights Photography Festival and Archive",
      "Cedar",
      "Delta",
      "Elm",
      "Fjord",
      "Granite",
      "Harbour",
      "Iris",
      "Juniper",
      "Kestrel",
      "Linden"
    ]

    for {name, index} <- Enum.with_index(names) do
      site = site(name, "site-#{index}")
      live = environment(site, admin, "production", "Production", true, nil, [])
      if index == 0, do: create_schema(live)
    end

    Cache.warm()
  end

  defp usage(acme, acme_live, admin) do
    today = Date.utc_today()
    schema = Tenant.prefix(Registry.get_site(acme.id), acme_live)

    for offset <- 0..29 do
      day = Date.add(today, -offset)
      requests = 1_200 + rem(offset * 7_919, 900) - offset * 12
      :ok = Usage.add_traffic([{acme.id, day, requests, requests * 48_000}])

      :ok =
        Usage.put_measurement(acme.id, day, %{
          media_bytes: 2_400_000_000 - offset * 9_000_000,
          builds_bytes: 0,
          databases: [
            %{"schema" => schema, "environment" => "production", "archive" => false, "bytes" => 48_000_000},
            %{"schema" => "tenant_acme_staging", "environment" => "staging", "archive" => false, "bytes" => 46_500_000},
            %{
              "schema" => "#{schema}_archive_20261102140312",
              "environment" => "production",
              "archive" => true,
              "bytes" => 47_200_000
            }
          ]
        })
    end

    gamma = site("Gamma", "gamma")
    environment(gamma, admin, "production", "Production", true, "gamma.example.com", [])
    :ok = Usage.add_traffic([{gamma.id, today, 312, 9_400_000}])

    Cache.warm()
  end

  # A build with a page, ready to deploy
  defp build(site, environment, admin, ready? \\ true) do
    {:ok, build} = Builds.request_build(Registry.get_site(site.id), environment, creator: admin)
    File.mkdir_p!(build.build_path)
    File.write!(Path.join(build.build_path, "index.html"), "<h1>Acme</h1>")

    if ready? do
      {:ok, ready} =
        Builds.update(build, %{
          status: :ready,
          built_at: DateTime.utc_now(),
          file_count: 24,
          total_size: 182_000,
          url_count: 12,
          processed_urls: 12
        })

      ready
    else
      build
    end
  end

  defp file, do: Application.fetch_env!(:brando, ServedHosts)[:file]

  defp reset_file do
    File.mkdir_p!(Path.dirname(file()))
    restore_file_dir()
    File.rm_rf!(file())
  end

  defp site(name, key) do
    {:ok, site} =
      Registry.create_site(%{
        name: name,
        key: key,
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    site
  end

  defp environment(site, admin, key, name, live, domain, redirect_hosts) do
    {:ok, environment} =
      Registry.create_environment(
        site,
        %{name: name, key: key, live: live, domain: domain, redirect_hosts: redirect_hosts},
        actor: admin
      )

    environment
  end

  # The admin enters a site's live environment, whose schema has to hold the
  # application's tables: a copy of the seeded ones
  defp create_schema(environment) do
    prefix = Tenant.prefix(Registry.get_site(environment.site_id), environment)
    SQL.query!(E2eProject.Repo, ~s(CREATE SCHEMA "#{prefix}"))

    %{rows: rows} =
      SQL.query!(
        E2eProject.Repo,
        "SELECT tablename FROM pg_tables WHERE schemaname = 'public'"
      )

    rows
    |> List.flatten()
    |> Enum.reject(&Tenant.SharedTables.member?/1)
    |> Enum.each(fn table ->
      escaped = String.replace(table, "\"", "\"\"")

      SQL.query!(
        E2eProject.Repo,
        ~s|CREATE TABLE "#{prefix}"."#{escaped}" (LIKE public."#{escaped}" INCLUDING ALL)|
      )

      SQL.query!(
        E2eProject.Repo,
        ~s(INSERT INTO "#{prefix}"."#{escaped}" SELECT * FROM public."#{escaped}")
      )
    end)
  end
end

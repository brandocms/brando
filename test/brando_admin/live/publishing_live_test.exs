defmodule BrandoAdmin.Sites.PublishingLiveTest do
  # Not async: it registers sites in the tenant cache and sets :media_path,
  # :sites_path and the SSG and deploy settings, which are the node's
  use Brando.LiveCase, async: false

  alias Brando.FrontendEditFixtures
  alias Brando.Pages.Page
  alias Brando.SSG.Builds
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry

  setup do
    root = Path.join(System.tmp_dir!(), "brando-publishing-live-#{System.unique_integer([:positive])}")
    put_test_env(:tenancy_mode, :multi)

    put_test_env(Brando.Sites.DeployConfig,
      rsync_targets: ["deploy@example.test:/srv/www", "web@static.example.test:/srv/site"],
      s3_targets: ["s3://publishing-site/releases"]
    )

    put_test_env(:sites_path, Path.join(root, "sites"))
    put_test_env(:media_path, Path.join(root, "media"))
    Cache.clear()

    on_exit(fn ->
      File.rm_rf(root)
      Cache.clear()
    end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Publishing Acme",
        key: "publishing-acme-#{System.unique_integer([:positive])}",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :static,
        deploy_config: %{strategy: :rsync, target: "deploy@example.test:/srv/www"}
      })

    {:ok, environment} =
      Registry.create_environment(site, %{
        name: "Production",
        key: "production",
        live: true
      })

    %{site: Registry.get_site(site.id), environment: environment}
  end

  defmodule Builder do
    @moduledoc false
    def build(_site, _environment, opts) do
      File.mkdir_p!(opts[:output_path])
      {:ok, %{file_count: 0, total_size: 0, url_count: 0, processed_urls: 0, failed_urls: []}}
    end
  end

  test "review follows its own build, expands a page, then goes stale when another build goes live", c do
    put_test_env(:ssg_builder, Builder)
    {:ok, candidate} = Oban.Testing.with_testing_mode(:manual, fn -> Builds.request_build(c.site, c.environment, []) end)
    {:ok, view, _} = live(c.conn, "/admin/config/publishing/review/#{candidate.id}")
    assert has_element?(view, "#impact-review", "Waiting for the build")
    File.mkdir_p!(candidate.build_path)
    File.write!(Path.join(candidate.build_path, "index.html"), "<h1>Home</h1>")
    {:ok, _} = Builds.update(candidate, %{status: :ready})
    assert render_async(view) =~ "First publication"
    assert has_element?(view, "#impact-review [phx-click=deploy]")
    view |> element("#impact-page-0 button") |> render_click()
    assert render_async(view) =~ "Home"

    {:ok, other} = Builds.request_build(c.site, c.environment, [])
    {:ok, _} = Builds.update(other, %{status: :deployed})
    assert has_element?(view, "#impact-review [role=alert]", "changed during this review")
    refute has_element?(view, "#impact-review [phx-click=deploy]")
  end

  defp other_site! do
    {:ok, other} =
      Registry.create_site(%{
        name: "Other site",
        key: "beta-#{System.unique_integer([:positive])}",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :static,
        deploy_config: %{strategy: :local}
      })

    {:ok, env} = Registry.create_environment(other, %{name: "Production", key: "production", live: true})
    {Registry.get_site(other.id), env}
  end

  test "an admin of both sites cannot open a review for one while working in the other", c do
    put_test_env(:ssg_builder, Builder)
    {other, env} = other_site!()
    {:ok, own} = Builds.request_build(c.site, c.environment)
    {:ok, foreign} = Builds.request_build(other, env)
    assert own.version == foreign.version
    File.write!(Path.join(foreign.build_path, "index.html"), "<h1>Other site only</h1>")
    conn = Plug.Conn.put_session(c.conn, "brando_site_key", c.site.key)
    {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{foreign.id}")
    assert has_element?(view, "#impact-review", c.site.name)
    assert has_element?(view, "#impact-review [role=alert]", "Could not read")
    refute has_element?(view, "#impact-pages")
    refute has_element?(view, "#impact-review [phx-click=deploy]")
  end

  test "the review does not disclose an unknown build", c do
    {:ok, view, _} = live(c.conn, "/admin/config/publishing/review/999999999")
    assert has_element?(view, "#impact-review [role=alert]", "Could not read")
    refute has_element?(view, "#impact-pages")
  end

  test "a waiting review closes when only the administrator's site role is lowered", c do
    put_test_env(:authorization_mode, :legacy)
    admin = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    {:ok, _} = Brando.Tenant.Access.grant(admin, c.site, :admin)
    {:ok, build} = Oban.Testing.with_testing_mode(:manual, fn -> Builds.request_build(c.site, c.environment) end)
    conn = c.conn |> recycle() |> log_in_user(admin)
    {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{build.id}")
    assert has_element?(view, "#impact-review", "Waiting for the build")

    {:ok, _} = Brando.Tenant.Access.grant(admin, c.site, :editor)
    File.mkdir_p!(build.build_path)
    File.write!(Path.join(build.build_path, "index.html"), "<h1>Private</h1>")
    {:ok, _} = Builds.update(build, %{status: :ready})
    assert_redirect(view, "/admin/access-denied")
  end

  test "a waiting review closes when the site is suspended before the authorization broadcast", c do
    put_test_env(:authorization_mode, :legacy)
    {:ok, build} = Oban.Testing.with_testing_mode(:manual, fn -> Builds.request_build(c.site, c.environment) end)
    {:ok, view, _} = live(c.conn, "/admin/config/publishing/review/#{build.id}")
    assert has_element?(view, "#impact-review", "Waiting for the build")

    c.site |> Ecto.Changeset.change(status: :suspended) |> Brando.Repo.update!()
    File.mkdir_p!(build.build_path)
    File.write!(Path.join(build.build_path, "index.html"), "<h1>Private</h1>")
    {:ok, _} = Builds.update(build, %{status: :ready})
    assert_redirect(view, "/admin/access-denied")
  end

  test "opening a page checks the stored site role even before the authorization broadcast", c do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:ssg_builder, Builder)
    admin = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    {:ok, assignment} = Brando.Tenant.Access.grant(admin, c.site, :admin)
    {:ok, build} = Builds.request_build(c.site, c.environment)
    File.write!(Path.join(build.build_path, "index.html"), "<h1>Private</h1>")
    conn = c.conn |> recycle() |> log_in_user(admin)
    {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{build.id}")
    render_async(view)

    assignment |> Ecto.Changeset.change(role: :editor) |> Brando.Repo.update!()
    view |> element("#impact-page-0 button") |> render_click()
    assert_redirect(view, "/admin/access-denied")
  end

  test "a review offers the candidate preview when only the deployed preview has expired", c do
    put_test_env(Brando.SSG, preview_host: "{site_key}.preview.test")
    put_test_env(:ssg_builder, Builder)
    {:ok, deployed} = Builds.request_build(c.site, c.environment)
    File.write!(Path.join(deployed.build_path, "index.html"), "<h1>Before</h1>")
    expired = DateTime.add(DateTime.utc_now(), -1, :hour)
    {:ok, _} = Builds.update(deployed, %{status: :deployed, preview_expires_at: expired})
    {:ok, ready} = Builds.request_build(c.site, c.environment)
    File.write!(Path.join(ready.build_path, "index.html"), "<h1>After</h1>")

    {:ok, view, _} = live(c.conn, "/admin/config/publishing/review/#{ready.id}")
    render_async(view)
    view |> element("#impact-page-0 button") |> render_click()
    assert has_element?(view, ~s(.impact-previews a[href*="#{ready.preview_token}"]))
    refute has_element?(view, ~s(.impact-previews a[href*="#{deployed.preview_token}"]))
    render_async(view)
    assert has_element?(view, ~s(.impact-previews button[aria-pressed=true]), "Visual")
    assert has_element?(view, ~s(.impact-visual [data-side=before] iframe[srcdoc*="Before"]))
    assert has_element?(view, ~s(.impact-visual [data-side=after] iframe[srcdoc*="After"]))
    refute has_element?(view, "#impact-0-text")
    view |> element(".impact-previews button", "Content") |> render_click()
    assert has_element?(view, ~s(.impact-previews button[aria-pressed=true]), "Content")
    assert has_element?(view, "#impact-0-text", "Before")
    assert has_element?(view, "#impact-0-text", "After")
    view |> element(".impact-previews button", "Visual") |> render_click()
    refute has_element?(view, "#impact-0-text")
    view |> element("#impact-page-0 .impact-row") |> render_click()
    refute has_element?(view, ".impact-visual")
  end

  test "non-HTML files go straight to their content without comparison tabs", c do
    put_test_env(:ssg_builder, Builder)
    {:ok, build} = Builds.request_build(c.site, c.environment)
    File.write!(Path.join(build.build_path, "robots.txt"), "User-agent: *")
    {:ok, view, _} = live(c.conn, "/admin/config/publishing/review/#{build.id}")
    render_async(view)
    view |> element("#impact-page-0 .impact-row") |> render_click()
    render_async(view)
    refute has_element?(view, ".impact-previews .pill-tabs")
    refute has_element?(view, ".impact-visual")
    assert has_element?(view, "#impact-0-text", "User-agent")
  end

  test "an oversized HTML page falls back to the content comparison", c do
    put_test_env(:ssg_builder, Builder)
    {:ok, build} = Builds.request_build(c.site, c.environment)
    html = ["<h1>Large page</h1><!--", String.duplicate("x", 2 * 1024 * 1024), "-->"]
    File.write!(Path.join(build.build_path, "index.html"), html)
    {:ok, view, _} = live(c.conn, "/admin/config/publishing/review/#{build.id}")
    render_async(view)
    view |> element("#impact-page-0 .impact-row") |> render_click()
    render_async(view)
    assert has_element?(view, ".impact-details [role=alert]", "visual comparison is unavailable")
    refute has_element?(view, ".impact-previews .pill-tabs")
    assert has_element?(view, "#impact-0-text", "Large page")
  end

  test "queues and renders a static build from the selected environment", context do
    put_test_env(:ssg_builder, Builder)
    {:ok, view, html} = live(context.conn, "/admin/config/publishing")

    assert html =~ "Publishing"
    assert has_element?(view, "#build-static-site")

    Oban.Testing.with_testing_mode(:manual, fn ->
      view
      |> form("#build-static-site",
        build: %{
          environment_id: context.environment.id,
          note: "Campaign release"
        }
      )
      |> render_submit()
    end)

    assert [build] = Builds.list_builds(context.site)
    assert build.version == "v1"
    assert build.note == "Campaign release"
    assert build.environment_id == context.environment.id
    assert has_element?(view, "#ssg-build-#{build.id}", "Campaign release")

    # The build ran inline in the LiveView's process, and reported on its
    # row, which keeps it out of a toast
    BrandoAdmin.Work.Registry.sync()
    assert has_element?(view, "#ssg-build-#{build.id} .work-status[data-status=finished]", "Static build v1 is ready")
  end

  test "a build scheduled from the one build form keeps its note", context do
    put_test_env(:ssg_builder, Builder)
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    refute has_element?(view, "#build-scheduled-at")

    view |> form("#build-static-site", build: %{when: "later"}) |> render_change()
    assert has_element?(view, "#build-scheduled-at")
    assert has_element?(view, ~s(#build-static-site[phx-submit="schedule_build"]))

    at = Brando.timezone() |> DateTime.now!() |> DateTime.add(1, :day)

    view
    |> form("#build-static-site",
      build: %{
        when: "later",
        scheduled_at: Calendar.strftime(at, "%Y-%m-%dT%H:%M"),
        environment_id: context.environment.id,
        note: "Christmas opening hours"
      }
    )
    |> render_submit()

    assert [%{note: "Christmas opening hours", scheduled_at: %DateTime{}} = build] = Builds.list_builds(context.site)
    assert BrandoAdmin.Dates.short(build.scheduled_at) == BrandoAdmin.Dates.short(at)
  end

  # LiveView keeps only the focused field's value when the form is drawn again
  test "the New build form keeps what the editor entered through a switch of When and a build update", context do
    put_test_env(:ssg_builder, Builder)
    {:ok, _site} = Registry.update_site(context.site, %{deploy_config: %{auto_deploy: true}})
    {:ok, staging} = Registry.create_environment(context.site, %{name: "Staging", key: "staging", live: false})
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, ~s|#build-static-site input[name="build[auto_deploy]"][value=true][checked]|)

    entered = %{"environment_id" => "#{staging.id}", "note" => "Held back", "auto_deploy" => "false"}
    form = element(view, "#build-static-site")
    render_change(form, %{"build" => Map.put(entered, "when", "now")})
    render_change(form, %{"build" => Map.put(entered, "when", "later")})

    kept = fn ->
      assert has_element?(view, ~s(#build-note[value="Held back"]))
      assert has_element?(view, ~s(#build-environment option[value="#{staging.id}"][selected]))
      refute has_element?(view, ~s|#build-static-site input[name="build[auto_deploy]"][value=true][checked]|)
    end

    kept.()
    assert has_element?(view, "#build-scheduled-at")

    friday = Brando.timezone() |> DateTime.now!() |> DateTime.add(4, :day) |> Calendar.strftime("%Y-%m-%dT%H:%M")
    entered = Map.put(entered, "scheduled_at", friday)
    render_change(form, %{"build" => Map.put(entered, "when", "later")})
    render_change(form, %{"build" => entered |> Map.delete("scheduled_at") |> Map.put("when", "now")})
    refute has_element?(view, "#build-scheduled-at")
    render_change(form, %{"build" => entered |> Map.delete("scheduled_at") |> Map.put("when", "later")})
    assert has_element?(view, ~s(#build-scheduled-at[value="#{friday}"]))

    {:ok, other} = Builds.request_build(context.site, context.environment, [])
    send(view.pid, {:ssg_build_updated, other})
    kept.()
    assert has_element?(view, ~s(#build-scheduled-at[value="#{friday}"]))

    render_submit(form, %{"build" => Map.put(entered, "when", "later")})
    assert [%{note: "Held back", auto_deploy: false} = scheduled, _other] = Builds.list_builds(context.site)
    assert scheduled.environment_id == staging.id

    # Sent, the form starts over
    refute has_element?(view, "#build-scheduled-at")
    refute has_element?(view, ~s(#build-note[value="Held back"]))
    refute has_element?(view, ~s(#build-environment option[value="#{staging.id}"][selected]))
    assert has_element?(view, ~s|#build-static-site input[name="build[auto_deploy]"][value=true][checked]|)
  end

  # The submit event changes with the reply to When: sent before it, the form
  # names the one and is sent as the other
  test "a build for later sent as a build now builds nothing and keeps the form at a set time", context do
    put_test_env(:ssg_builder, Builder)
    Brando.endpoint().subscribe("user:#{context.current_user.id}")
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    render_submit(view, "request_build", %{
      "build" => %{"when" => "later", "environment_id" => "#{context.environment.id}", "note" => "Friday"}
    })

    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}
    assert Builds.list_builds(context.site) == []
    assert has_element?(view, ~s(#build-static-site[phx-submit="schedule_build"]))
    assert has_element?(view, "#build-scheduled-at")
    assert has_element?(view, ~s(#build-note[value="Friday"]))
  end

  test "a build for now sent as a scheduled one schedules nothing and keeps the form at Now", context do
    put_test_env(:ssg_builder, Builder)
    Brando.endpoint().subscribe("user:#{context.current_user.id}")
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    view |> form("#build-static-site", build: %{when: "later"}) |> render_change()

    render_submit(view, "schedule_build", %{
      "build" => %{
        "when" => "now",
        "environment_id" => "#{context.environment.id}",
        "scheduled_at" => "2099-01-01T09:00",
        "note" => "Today"
      }
    })

    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}
    assert Builds.list_builds(context.site) == []
    assert has_element?(view, ~s(#build-static-site[phx-submit="request_build"]))
    assert has_element?(view, ~s(#build-note[value="Today"]))
  end

  # A select drawn again with no option marked shows none, and is required
  test "Content from always has an environment chosen, also before the form is touched", context do
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, "#build-environment option[selected]")

    send(view.pid, {:ssg_build_updated, nil})
    assert has_element?(view, "#build-environment option[selected]")
  end

  test "Schedule, like Build now, is disabled while the form is sent", context do
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, "#build-static-site button[type=submit][phx-disable-with]")
    view |> form("#build-static-site", build: %{when: "later"}) |> render_change()
    assert has_element?(view, "#build-static-site button[type=submit][phx-disable-with]")
  end

  test "Live now shows the deployed build, when it went live and its address", context do
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, "#publishing-live p")
    refute has_element?(view, "#publishing-live dl")
    refute has_element?(view, "#publishing-live a")

    {:ok, _environment} = Registry.update_environment(context.environment, %{domain: "www.acme.test"}, actor: :system)
    {:ok, build} = Builds.request_build(Registry.get_site(context.site.id), context.environment, note: "Campaign")
    deployed_at = ~U[2026-11-30 09:12:00.000000Z]
    {:ok, _deployed} = Builds.update(build, %{status: :deployed, deployed_at: deployed_at})

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    refute has_element?(view, "#publishing-live > p")
    assert has_element?(view, "#publishing-live dd", "Campaign")
    assert has_element?(view, "#publishing-live dd", "Production")
    assert has_element?(view, "#publishing-live .publishing-time", BrandoAdmin.Dates.short(deployed_at))
    assert has_element?(view, ~s(#publishing-live dd a[href="https://www.acme.test/"]), "www.acme.test")
  end

  test "Deploy is the primary action on the newest ready build only", context do
    builds =
      for _n <- 1..3 do
        {:ok, build} = Builds.request_build(context.site, context.environment, [])
        {:ok, ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})
        ready
      end

    [older, newest, pruned] = builds
    {:ok, _pruned} = Builds.update(pruned, %{pruned_at: DateTime.utc_now()})

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, "#ssg-build-#{newest.id} button.btn--primary[phx-click=deploy]")
    assert has_element?(view, "#ssg-build-#{older.id} button[phx-click=deploy]")
    refute has_element?(view, "#ssg-build-#{older.id} button.btn--primary")
  end

  test "a failed build's progress says what was built and how many failed", context do
    {:ok, ready} = Builds.request_build(context.site, context.environment, [])
    {:ok, ready} = Builds.update(ready, %{status: :ready, url_count: 3, processed_urls: 3})
    {:ok, failed} = Builds.request_build(context.site, context.environment, [])

    {:ok, failed} =
      Builds.update(failed, %{
        status: :failed,
        url_count: 3,
        processed_urls: 1,
        failed_urls: ["/about (HTTP 500)", "/contact (HTTP 500)"]
      })

    # Stopped by an error partway, with no URL failing: nothing is counted as failed
    {:ok, raised} = Builds.request_build(context.site, context.environment, [])
    {:ok, raised} = Builds.update(raised, %{status: :failed, url_count: 100, processed_urls: 39, failed_urls: []})

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    # Stacked on a narrow screen, the count is read without its column's heading
    assert has_element?(view, "#ssg-build-#{failed.id} .publishing-pages", "1 of 3 pages")
    assert has_element?(view, "#ssg-build-#{failed.id} .publishing-pages-failed", "2 failed")
    assert has_element?(view, "#ssg-build-#{raised.id} .publishing-pages", "39 of 100")
    refute has_element?(view, "#ssg-build-#{raised.id} .publishing-pages-failed")
    assert has_element?(view, "#ssg-build-#{ready.id} .publishing-pages", "3 of 3")
  end

  test "a deploy reports on the build's row", context do
    {:ok, build} = Builds.request_build(context.site, context.environment, [])
    {:ok, ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    user = :sys.get_state(view.pid).socket.assigns.current_user

    # The job runs inline: without a strategy it fails at once, with retries
    # left, rather than calling out
    {:ok, _site} = Registry.update_site(context.site, %{deploy_config: %{strategy: nil, target: nil}})
    view |> element("#ssg-build-#{ready.id} button[phx-click=deploy]") |> render_click()

    BrandoAdmin.Work.Registry.sync()
    assert has_element?(view, "#ssg-build-#{ready.id} .work-status[data-status=running]", "Deploying v1")
    BrandoAdmin.Work.finish(user, Brando.Worker.SSGBuild.work_key(ready.id), nil, global: true)
  end

  # Both ask first, in the admin's dialog (assets/src/confirm.js)
  test "deploying and rolling back a build ask before acting", context do
    {:ok, first} = Builds.request_build(context.site, context.environment, [])
    {:ok, archived} = Builds.update(first, %{status: :archived, built_at: DateTime.utc_now()})
    {:ok, second} = Builds.request_build(context.site, context.environment, [])
    {:ok, ready} = Builds.update(second, %{status: :ready, built_at: DateTime.utc_now()})
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    assert has_element?(
             view,
             ~s(#ssg-build-#{ready.id} button[phx-click="deploy"][phx-value-id="#{ready.id}"]) <>
               ~s|[data-confirm="Deploy #{ready.version}?"][data-confirm-ok="Deploy"]:not([data-confirm-destructive])|
           )

    assert has_element?(
             view,
             ~s(#ssg-build-#{archived.id} button[phx-click="rollback"][phx-value-id="#{archived.id}"]) <>
               ~s([data-confirm="Roll back to #{archived.version}?"][data-confirm-ok="Roll back"]) <>
               ":not([data-confirm-destructive])"
           )
  end

  test "does not link a preview on a host where it would answer 404", context do
    admin_host = URI.parse(Brando.endpoint().url()).host

    context.environment
    |> Ecto.Changeset.change(domain: admin_host)
    |> Brando.Repo.update!(prefix: "public")

    Brando.Tenant.Cache.invalidate()

    build =
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, build} = Builds.request_build(context.site, context.environment, creator_id: context.current_user.id)
        build
      end)

    File.mkdir_p!(build.build_path)
    {:ok, _ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    refute has_element?(view, ~s(#ssg-build-#{build.id} a[href*="#{admin_host}"]))
    refute has_element?(view, ~s(#ssg-build-#{build.id} a[href*="__ssg_preview__"]))

    context.environment
    |> Ecto.Changeset.change(domain: "https://static-acme.test")
    |> Brando.Repo.update!(prefix: "public")

    Brando.Tenant.Cache.invalidate()
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    refute has_element?(view, ~s(#ssg-build-#{build.id} a[href*="__ssg_preview__"]))
  end

  # A preview opens only on its own site's hosts, which need not be the admin's
  test "links a build's preview on its environment's domain", context do
    {:ok, _environment} = Registry.update_environment(context.environment, %{domain: "static-acme.test"}, actor: :system)

    build =
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, build} = Builds.request_build(context.site, context.environment, creator_id: context.current_user.id)
        build
      end)

    File.mkdir_p!(build.build_path)
    {:ok, _ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    assert has_element?(
             view,
             ~s(#ssg-build-#{build.id} a[href="http://static-acme.test/__ssg_preview__/#{build.preview_token}/"])
           )
  end

  describe "with a preview host pattern" do
    setup context do
      put_test_env(Brando.SSG, preview_host: "{site_key}.preview.test")

      build =
        Oban.Testing.with_testing_mode(:manual, fn ->
          {:ok, build} = Builds.request_build(context.site, context.environment, creator_id: context.current_user.id)
          build
        end)

      File.mkdir_p!(build.build_path)
      {:ok, ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})
      %{build: ready}
    end

    test "links a build's preview on the site's preview host, also when its environment has a domain", context do
      {:ok, _environment} =
        Registry.update_environment(context.environment, %{domain: "static-acme.test"}, actor: :system)

      {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

      assert has_element?(
               view,
               ~s(#ssg-build-#{context.build.id} a[href="http://#{context.site.key}.preview.test/__ssg_preview__/#{context.build.preview_token}/"])
             )

      refute has_element?(view, "#publishing-no-preview-host")
    end

    test "links no preview of a build whose environment was deleted, and says nothing of a missing host",
         context do
      {:ok, staging} = Registry.create_environment(context.site, %{name: "Staging", key: "staging", live: false})

      build =
        Oban.Testing.with_testing_mode(:manual, fn ->
          {:ok, build} = Builds.request_build(context.site, staging, creator_id: context.current_user.id)
          build
        end)

      File.mkdir_p!(build.build_path)
      {:ok, _ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})
      {:ok, _deleted} = Registry.delete_environment(staging)

      {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

      refute has_element?(view, ~s(#ssg-build-#{build.id} a[href*="__ssg_preview__"]))
      assert has_element?(view, ~s(#ssg-build-#{context.build.id} a[href*="__ssg_preview__"]))
      refute has_element?(view, "#publishing-no-preview-host")
    end

    test "says once that the site has no host for previews when it has none", context do
      # An environment bound to the host before the pattern was set holds it
      {:ok, old_staging} =
        Registry.create_environment(context.site, %{name: "Old staging", key: "old-staging", live: false})

      old_staging
      |> Ecto.Changeset.change(domain: "#{context.site.key}.preview.test")
      |> Brando.Repo.update!(prefix: "public")

      Cache.invalidate()

      {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

      refute has_element?(view, ~s(#ssg-build-#{context.build.id} a[href*="__ssg_preview__"]))
      assert has_element?(view, "#publishing-no-preview-host a[href*=\"#preview-hosts\"]")
    end
  end

  test "says that the site has no host for previews without the pattern or a domain", context do
    build =
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, build} = Builds.request_build(context.site, context.environment, creator_id: context.current_user.id)
        build
      end)

    File.mkdir_p!(build.build_path)
    {:ok, _ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, "#publishing-no-preview-host")

    {:ok, _environment} = Registry.update_environment(context.environment, %{domain: "static-acme.test"}, actor: :system)
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    refute has_element?(view, "#publishing-no-preview-host")
  end

  test "offers automatic deployment only with a deployment target", context do
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, ~s(#build-static-site input[name="build[auto_deploy]"]))
    view |> form("#build-static-site", build: %{when: "later"}) |> render_change()
    assert has_element?(view, ~s(#build-static-site input[name="build[auto_deploy]"]))

    {:ok, _site} = Registry.update_site(context.site, %{deploy_config: %{strategy: nil, target: nil}})
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    refute has_element?(view, ~s(input[name="build[auto_deploy]"]))
  end

  test "hides publishing from dynamically delivered sites", context do
    {:ok, _dynamic_site} = Registry.update_site(context.site, %{delivery_mode: :dynamic})

    assert {:error, {:redirect, %{to: "/admin"}}} =
             live(context.conn, "/admin/config/publishing")
  end

  test "a build served by this installation deploys without a target, and says it is served", context do
    {:ok, site} = Registry.update_site(context.site, %{deploy_config: %{strategy: :local}})
    {:ok, build} = Builds.request_build(site, context.environment, [])
    File.mkdir_p!(build.build_path)
    {:ok, ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, "#ssg-build-#{ready.id} button[phx-click=deploy]:not([disabled])")
    {:ok, _deployed} = Brando.SSG.Deploy.deploy(ready)

    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
    assert has_element?(view, "#ssg-build-#{ready.id}", "served by this installation")
    assert has_element?(view, "#ssg-build-#{ready.id} .badge.badge--success .badge-dot")
  end

  # The deletion's broadcast sends the view to the access-denied page; a
  # build's broadcast already on its way reaches the view first
  test "a site deleted while the screen is open sends it to the dashboard", context do
    {:ok, build} = Builds.request_build(context.site, context.environment, [])
    {:ok, view, _html} = live(context.conn, "/admin/config/publishing")

    :sys.suspend(view.pid)
    send(view.pid, {:ssg_build_updated, build})
    {:ok, _site} = Registry.delete_site(context.site)
    :sys.resume(view.pid)

    assert_redirect(view, "/admin")
  end

  describe "the delivery setup's notice" do
    defp site_admin(context) do
      admin = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      {:ok, _} = Brando.Tenant.Access.grant(admin, context.site, :admin)
      admin
    end

    defp open_as_user(context, user), do: live(context.conn |> recycle() |> log_in_user(user), "/admin/config/publishing")

    test "names the step missing, with the way to it for a superuser", context do
      {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
      assert has_element?(view, "#publishing-setup-notice[data-next=key]")
      assert has_element?(view, ~s(#publishing-setup-notice a[href="/admin/config/publishing/setup"]))
      assert has_element?(view, ~s(.publishing-heading a[href="/admin/config/publishing/setup"]))
    end

    # Without groups a site's administrator builds and deploys: the setup and
    # the build's log, which names the server, are a superuser's
    test "names it to a site's administrator without the host, the way to it or the log", context do
      {:ok, _key} = Brando.SSG.SSH.ensure_key(context.site, context.current_user)
      {:ok, build} = Builds.request_build(context.site, context.environment, creator: context.current_user)
      {:ok, failed} = Builds.update(build, %{status: :failed, build_log: "log-sentinel", failed_urls: ["/en/x"]})

      {:ok, view, html} = open_as_user(context, site_admin(context))

      assert has_element?(view, "#publishing-setup-notice[data-next=host_key]")
      refute has_element?(view, ~s(a[href^="/admin/config/publishing/setup"]))
      refute html =~ "example.test"
      refute html =~ "log-sentinel"
      assert has_element?(view, "#ssg-build-#{failed.id}", "/en/x")
      assert has_element?(view, "#build-static-site button[type=submit]:not([disabled])")
    end

    test "counts what a deploy found on the target, with Review files for a superuser", context do
      {:ok, _key} = Brando.SSG.SSH.ensure_key(context.site, context.current_user)

      :ok =
        Brando.SSG.DeployFiles.write(
          context.site,
          :known_hosts,
          Brando.SSGSSHFixtures.keyscan_line("example.test") <> "\n"
        )

      Brando.SSGSSHFixtures.review_target(context.site, "deploy@example.test:/srv/www")
      # Set up before tests were kept: the reviewed target counts as connected
      File.rm!(Brando.SSG.DeployFiles.path(context.site, :connection))
      {:ok, state} = Brando.SSG.DeployFiles.read(context.site, :target_state)
      found = %{paths: ["stray.html", "logs/", "logs/a.log"], digest: "d"}

      :ok =
        Brando.SSG.DeployFiles.write(
          context.site,
          :target_state,
          :erlang.term_to_binary(%{:erlang.binary_to_term(state) | found: found})
        )

      {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
      refute has_element?(view, "#publishing-setup-notice")
      assert has_element?(view, "#publishing-unknown-notice a[href^='/admin/config/publishing/setup?step=review']")

      {:ok, view, html} = open_as_user(context, site_admin(context))
      assert has_element?(view, "#publishing-unknown-notice")
      refute has_element?(view, "#publishing-unknown-notice a")
      refute html =~ "stray.html"
    end

    test "links the live site at the live environment's domain when no public URL is saved", context do
      {:ok, _environment} =
        Registry.update_environment(context.environment, %{domain: "www.acme.test"}, actor: :system)

      {:ok, build} = Builds.request_build(Registry.get_site(context.site.id), context.environment, [])
      {:ok, deployed} = Builds.update(build, %{status: :deployed, built_at: DateTime.utc_now()})

      {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
      assert has_element?(view, ~s(#publishing-live a.btn[href="https://www.acme.test/"]))
      refute has_element?(view, ~s(#ssg-build-#{deployed.id} a[href="https://www.acme.test/"]))
    end
  end

  describe "with capabilities, configuring is apart from building and deploying" do
    setup do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
      test_pid = self()

      put_test_env(:ssg_deploy_runner, fn program, args, _opts ->
        send(test_pid, {:ran, program, args})
        {"", 0}
      end)

      :ok
    end

    defp member(context, capabilities),
      do: Brando.SSGSSHFixtures.publishing_member(context.site, context.current_user, capabilities)

    defp publisher(context), do: member(context, ["brando.publishing.build", "brando.publishing.deploy"])

    defp open_as(context, user), do: live(context.conn |> recycle() |> log_in_user(user), "/admin/config/publishing")

    defp ready_build_for(context) do
      {:ok, build} = Builds.request_build(context.site, context.environment, creator: context.current_user)
      File.mkdir_p!(build.build_path)
      File.write!(Path.join(build.build_path, "index.html"), "built")
      {:ok, ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})
      ready
    end

    defp flush_ran do
      receive do
        {:ran, _program, _args} -> flush_ran()
      after
        0 -> :ok
      end
    end

    # A webhook URL can carry a token; a log names the server and its paths
    test "someone who may build and deploy sees the builds and a summary, and no target, URL, key or log", context do
      {:ok, site} =
        Registry.update_site(context.site, %{
          deploy_config: %{webhook_url: "https://hooks.example.com/hook-sentinel", auto_deploy: true}
        })

      {:ok, _public_key} = Brando.SSG.SSH.ensure_key(site, context.current_user)
      {:ok, build} = Builds.request_build(site, context.environment, creator: context.current_user)

      {:ok, failed} =
        Builds.update(build, %{
          status: :failed,
          build_log: "rsync to deploy@example.test:/srv/www log-sentinel",
          failed_urls: ["/en/failed-page"]
        })

      {:ok, view, html} = open_as(context, publisher(context))

      for page <- [html, render(view)] do
        refute page =~ "hook-sentinel"
        refute page =~ "log-sentinel"
        refute page =~ "example.test"
        refute page =~ "ssh-ed25519"
        assert page =~ "/en/failed-page"
      end

      # What the setup lacks, without the host, and no way into it
      assert has_element?(view, "#publishing-setup-notice[data-next=host_key]")
      refute has_element?(view, ~s(a[href^="/admin/config/publishing/setup"]))
      refute has_element?(view, "#publishing-read-only")
      assert has_element?(view, "#ssg-build-#{failed.id}")
      assert has_element?(view, "#build-static-site button[type=submit]:not([disabled])")
      # The per-build tick is the deploy's
      assert has_element?(view, ~s|#build-static-site input[name="build[auto_deploy]"][checked]:not([disabled])|)
    end

    test "someone who may configure sees the log, and the way into the delivery setup", context do
      {:ok, _public_key} = Brando.SSG.SSH.ensure_key(context.site, context.current_user)
      {:ok, build} = Builds.request_build(context.site, context.environment, creator: context.current_user)
      {:ok, failed} = Builds.update(build, %{status: :failed, build_log: "log-sentinel"})

      {:ok, view, html} = open_as(context, member(context, "brando.publishing.configure"))

      assert html =~ "log-sentinel"
      assert has_element?(view, "#ssg-build-#{failed.id}-log", "log-sentinel")
      assert has_element?(view, ~s(.publishing-heading a[href="/admin/config/publishing/setup"]))
      assert has_element?(view, ~s(#publishing-setup-notice a[href="/admin/config/publishing/setup"]))
      assert has_element?(view, "#publishing-setup-notice", "example.test")
      refute has_element?(view, "#publishing-read-only")
      # Building is not configuring's
      assert has_element?(view, "#build-static-site button[type=submit][disabled]")
    end

    test "the notice that nothing can be done here is for someone who may only view", context do
      {:ok, view, _html} = open_as(context, member(context, []))
      assert has_element?(view, "#publishing-read-only")
    end

    test "only someone who may schedule gets At a set time, and a crafted schedule is refused", context do
      put_test_env(:ssg_builder, Builder)

      {:ok, view, _html} =
        open_as(context, member(context, ["brando.publishing.build", "brando.publishing.schedule"]))

      assert has_element?(view, ~s(#build-static-site input[name="build[when]"][value="later"]))

      {:ok, view, _html} = open_as(context, publisher(context))
      refute has_element?(view, ~s(#build-static-site input[name="build[when]"]))

      at = Brando.timezone() |> DateTime.now!() |> DateTime.add(1, :day) |> Calendar.strftime("%Y-%m-%dT%H:%M")
      params = %{"build" => %{"when" => "later", "scheduled_at" => at, "environment_id" => "#{context.environment.id}"}}

      render_change(view, "change_build", params)
      refute has_element?(view, "#build-scheduled-at")
      assert has_element?(view, ~s(#build-static-site[phx-submit="request_build"]))

      render_submit(view, "schedule_build", params)
      # Sent as a build now, a build for later builds nothing either
      render_submit(view, "request_build", params)
      assert Builds.list_builds(context.site) == []
      refute has_element?(view, "#build-scheduled-at")

      render_submit(view, "request_build", %{"build" => %{params["build"] | "when" => "now"}})
      assert [%{scheduled_at: nil}] = Builds.list_builds(context.site)
    end

    test "a crafted event to configure from someone who may build and deploy writes nothing", context do
      {:ok, public_key} = Brando.SSG.SSH.ensure_key(context.site, context.current_user)
      user = publisher(context)
      {:ok, view, _html} = open_as(context, user)
      flush_ran()

      for {event, params} <- [
            {"save_deploy_config", %{"deploy" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}}},
            {"save_target", %{"target" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}}},
            {"save_options", %{"options" => %{"retention_count" => "3"}}},
            {"make_deploy_key", %{}},
            {"rotate_deploy_key", %{}},
            {"test_connection", %{}},
            {"accept_host_keys", %{}},
            {"confirm_target_review", %{"digest" => "d"}},
            {"keep_unknown_files", %{}},
            {"delete_unknown_files", %{"digest" => "d"}},
            {"add_keep_path", %{"keep_path" => "x/"}},
            {"remove_keep_path", %{"path" => ".well-known/"}}
          ] do
        render_click(view, event, params)
        render_async(view)
      end

      site = Registry.get_site(context.site.id)
      assert %{strategy: :rsync, target: "deploy@example.test:/srv/www"} = site.deploy_config
      assert site.deploy_config.keep_paths == [".well-known/", "cgi-bin/"]
      assert {:ok, ^public_key} = Brando.SSG.SSH.public_key(site)
      refute File.exists?(Brando.SSG.DeployFiles.path(site, :target_state))
      refute_received {:ran, _, _}

      # The save is refused where it writes, not only on the screen
      assert {:error, :forbidden} = Builds.update_deploy_config(site, %{retention_count: 3}, user)
    end

    test "a publishing reader may inspect page changes but cannot deploy the reviewed build", c do
      ready = ready_build_for(c)
      reader = member(c, [])
      conn = c.conn |> recycle() |> log_in_user(reader)
      {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{ready.id}")
      render_async(view)
      view |> element("#impact-page-0 button") |> render_click()
      render_async(view)
      assert has_element?(view, ".impact-visual [data-side=after] iframe")
      refute has_element?(view, ".impact-visual [data-side=before]")
      view |> element(".impact-previews button", "Content") |> render_click()
      assert has_element?(view, "#impact-0-text", "built")
      refute has_element?(view, "#impact-review [phx-click=deploy]")
      assert {:error, :forbidden} = Brando.SSG.Publishing.publish_review(c.site, ready.id, nil, reader)
      assert Builds.get_build(ready.id).status == :ready
    end

    test "review images follow the signed site after switching sites in another tab", c do
      {other, _} = other_site!()
      ready = ready_build_for(c)
      File.write!(Path.join(ready.build_path, "photo.jpg"), "site A image")
      scope = Brando.Authorization.Scope.site(c.current_user, c.site)
      grants = ~w(brando.admin.access brando.publishing.read)
      {reader, grant} = group_member!(scope, grants)
      join_group!(Brando.Authorization.Scope.site(c.current_user, other), reader, grants)
      photos = Brando.Impact.Photos.new(URI.parse("https://admin.test"), reader)
      {url, _} = Brando.Impact.Photos.url(photos, ready, "photo.jpg")

      fetch = fn ->
        conn = c.conn |> recycle() |> log_in_user(reader) |> put_session("brando_site_key", other.key)
        conn = get(conn, URI.parse(url).path)
        assert conn.assigns.current_site.id == other.id
        conn
      end

      assert response(fetch.(), 200) == "site A image"
      {:ok, :ok} = Brando.Authorization.Groups.remove_member(scope, grant.id, reader.id)
      assert response(fetch.(), 404) == ""
    end

    test "single-site review images require the same reader, site, accessible build and retained regular file", c do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, c.site.key)
      ready = ready_build_for(c)
      path = Path.join(ready.build_path, "photo.jpg")
      File.write!(path, "saved image")
      reader = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      scope = Brando.Authorization.Scope.site(c.current_user, c.site)
      grant = join_group!(scope, reader, ~w(brando.admin.access brando.publishing.read))
      photos = Brando.Impact.Photos.new(URI.parse("https://admin.test"), reader)
      {url, _} = Brando.Impact.Photos.url(photos, ready, "photo.jpg")
      token = Path.basename(url)
      assert {:ok, ^path} = Brando.Impact.Photos.resolve(token, reader, c.site)
      assert :error = Brando.Impact.Photos.resolve(token, c.current_user, c.site)
      assert :error = Brando.Impact.Photos.resolve(token, reader, %{c.site | id: c.site.id + 1})
      assert :error = Brando.Impact.Photos.resolve(token <> "x", reader, c.site)
      conn = c.conn |> recycle() |> log_in_user(reader) |> get(URI.parse(url).path)
      assert response(conn, 200) == "saved image"
      assert get_resp_header(conn, "content-type") == ["image/jpeg"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      File.rm!(path)
      File.ln_s!(Path.join(ready.build_path, "index.html"), path)
      assert :error = Brando.Impact.Photos.resolve(token, reader, c.site)
      File.rm!(path)
      File.write!(path, "saved image")
      {:ok, :ok} = Brando.Authorization.Groups.remove_member(scope, grant.id, reader.id)
      assert :error = Brando.Impact.Photos.resolve(token, reader, c.site)
      {:ok, :ok} = Brando.Authorization.Groups.add_member(scope, grant.id, reader.id)
      assert {:ok, ^path} = Brando.Impact.Photos.resolve(token, reader, c.site)
      {:ok, _} = Builds.update(ready, %{pruned_at: DateTime.utc_now()})
      assert :error = Brando.Impact.Photos.resolve(token, reader, c.site)
    end

    test "a frequently used module keeps its total and prioritizes links to changed pages" do
      paths = Enum.map(1..1_000, &"/page-#{&1}") ++ ["/r%C3%B8d"]

      sources =
        for n <- 1..12,
            do: %{
              uid: to_string(n),
              label: "Text",
              edit: nil,
              shared: false,
              dependency: {:module, 3, "local"},
              paths: paths
            }

      html =
        render_component(&BrandoAdmin.Components.ImpactVisual.viewer/1,
          id: "visual",
          path: "/page-1",
          pages: [%{path: "/page-1"}, %{path: "/r%C3%B8d"}],
          versions: %{proposed: "v2"},
          visual: %{before: nil, proposed: %{html: "", limited: false, sources: sources}}
        )

      document = Floki.parse_fragment!(html)
      assert Floki.text(Floki.find(document, ".visual-block summary")) =~ "(1001)"
      assert length(Floki.find(document, ".visual-block li")) <= 10
      assert Floki.text(Floki.find(document, ".visual-block button[phx-value-index='1']")) =~ "/r%C3%B8d"
      assert Floki.text(Floki.find(document, ".visual-block")) =~ "View all 1001 pages"

      pages = [%{path: "/page-1"}, %{path: "/r%C3%B8d"}]
      fetch = fn uid -> Enum.find(sources, &(&1.uid == uid)) end
      usage = &BrandoAdmin.Components.ImpactVisual.usage(&1, &2, fetch, pages, 0)
      state = usage.(nil, %{"uid" => "1"})
      assert state.last == 51
      assert %{page: 2} = second = usage.(state, %{"step" => "next"})
      assert %{page: 1, results: [{"/r%C3%B8d", 1}]} = usage.(second, %{"query" => "RØD"})
      assert is_nil(usage.(state, %{"uid" => "unknown"}))
    end

    test "the usage drawer rechecks draft ownership before opening, searching and paging", c do
      alias Brando.Content.Identifier
      alias Brando.SyncPolicyTest.Article

      prefix = Brando.Tenant.prefix(c.site, c.environment)
      {:ok, build} = Builds.request_build(c.site, c.environment, creator: c.current_user)
      tenant_tables!(prefix)
      reader = member(c, ~w(authorization.policy_articles.read))

      drafts =
        Brando.Tenant.with_prefix(prefix, fn ->
          module = FrontendEditFixtures.text_module(c.current_user)

          drafts =
            for n <- 100..124, into: %{} do
              article = Brando.Repo.insert!(%Article{creator_id: reader.id, status: :draft, title: "Draft #{n}"})
              block = FrontendEditFixtures.text_block(module, reader, Article.Blocks, "Draft")
              FrontendEditFixtures.attach(Article.Blocks, article, [block])
              Brando.Repo.insert!(%Identifier{schema: Article, entry_id: article.id, url: "/draft-#{n}"})
              {n, article}
            end

          {:ok, source} = Brando.Content.Blocks.render_entry(Article, drafts[100].id)
          path = Path.join([build.build_path, "draft-100", "index.html"])
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, source.rendered_blocks)
          drafts
        end)

      {:ok, build} = Builds.update(build, %{status: :ready})
      conn = c.conn |> recycle() |> log_in_user(reader)
      {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{build.id}")
      render_async(view)
      view |> element("#impact-page-0 .impact-row") |> render_click()
      render_async(view)
      assert has_element?(view, ".visual-block button", "View all 25 pages")
      refute render(view) =~ "/draft-112"

      # No permission change or content notification before these reads.
      transfer = fn n -> drafts[n] |> Ecto.Changeset.change(creator_id: c.current_user.id) |> Repo.update!() end
      transfer.(112)
      view |> element(".visual-block button", "View all") |> render_click()
      assert has_element?(view, "#impact-usage li", "/draft-113")
      refute has_element?(view, "#impact-usage li", "/draft-112")

      transfer.(124)
      view |> element("#impact-usage button", "Next") |> render_click()
      assert has_element?(view, "#impact-usage li", "/draft-123")
      refute has_element?(view, "#impact-usage li", "/draft-124")

      transfer.(113)
      render_change(view, "review_usage", %{"query" => "draft-11"})
      refute has_element?(view, "#impact-usage li", "/draft-113")
      assert has_element?(view, "#impact-usage li", "/draft-114")
      transfer.(114)
      send(view.pid, {:ssg_content_changed, c.environment.id})
      refute has_element?(view, "#impact-usage li", "/draft-114")
      assert has_element?(view, "#impact-usage li", "/draft-115")
      refute has_element?(view, "#impact-usage li", "/draft-101")

      # Losing the source itself should remove the open drawer and its trigger.
      transfer.(100)
      send(view.pid, {:ssg_content_changed, c.environment.id})
      render_async(view)
      assert has_element?(view, "iframe")
      refute has_element?(view, ".visual-block")
      refute has_element?(view, "#impact-usage li")
    end

    test "revoking page access removes open block links and usage while the review stays available", c do
      prefix = Brando.Tenant.prefix(c.site, c.environment)
      {:ok, build} = Builds.request_build(c.site, c.environment, creator: c.current_user)
      tenant_tables!(prefix)

      Brando.Tenant.with_prefix(prefix, fn ->
        module = FrontendEditFixtures.text_module(c.current_user)

        for uri <- ["index", "second"] do
          page = Factory.build(:page, creator: c.current_user, uri: uri) |> Brando.Repo.insert!()
          block = FrontendEditFixtures.text_block(module, c.current_user, Page.Blocks, "Body")
          FrontendEditFixtures.attach(Page.Blocks, page, [block])
          {:ok, page} = Brando.Content.Blocks.render_entry(Page, page.id)
          {:ok, id} = Brando.Content.create_identifier(Page, page)

          if uri == "index" do
            path = Path.join([build.build_path, String.trim(id.url, "/"), "index.html"])
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, page.rendered_blocks)
          end
        end
      end)

      {:ok, build} = Builds.update(build, %{status: :ready})

      scope = Brando.Authorization.Scope.site(c.current_user, c.site)
      reader = member(c, [])
      grant = join_group!(scope, reader, ~w(brando.pages.read brando.pages.update))
      conn = c.conn |> recycle() |> log_in_user(reader)
      {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{build.id}")
      render_async(view)
      view |> element("#impact-page-0 .impact-row") |> render_click()
      render_async(view)
      assert has_element?(view, ".visual-block a")
      assert has_element?(view, ".visual-block details")
      [uid] = view |> render() |> Floki.parse_document!() |> Floki.attribute(".visual-block", "data-source")
      render_click(view, "review_usage", %{"uid" => uid})
      assert has_element?(view, "#impact-usage li", "/second")
      view |> element(".impact-previews button", "Content") |> render_click()
      assert has_element?(view, ".visual-block a")
      {:ok, :ok} = Brando.Authorization.Groups.remove_member(scope, grant.id, reader.id)
      render_async(view)
      assert has_element?(view, "#impact-page-0 .impact-row")
      refute has_element?(view, ".visual-block")
      refute has_element?(view, "#impact-usage li")
      refute render(view) =~ "data-impact-source"
    end

    test "authorization refresh invalidates a visual result already in flight", c do
      scope = Brando.Authorization.Scope.site(c.current_user, c.site)
      reader = member(c, [])
      grant = join_group!(scope, reader, ~w(brando.pages.read))
      build = ready_build_for(c)
      conn = c.conn |> recycle() |> log_in_user(reader)
      {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{build.id}")
      render_async(view)
      view |> element("#impact-page-0 .impact-row") |> render_click()
      render_async(view)
      ref = make_ref()

      :sys.replace_state(view.pid, fn state ->
        update_in(state.socket, &Phoenix.Component.assign(&1, visual: {:loading, ref}))
      end)

      {:ok, :ok} = Brando.Authorization.Groups.remove_member(scope, grant.id, reader.id)
      render(view)
      socket = :sys.get_state(view.pid).socket
      frames = %{before: nil, proposed: %{sources: [%{uid: "revoked"}]}}
      {:noreply, updated} = BrandoAdmin.Sites.ImpactLive.handle_async({:visual, 0, ref}, {:ok, {:ok, frames}}, socket)
      refute updated.assigns.visual == frames
    end

    test "a publisher can deploy a reviewed rsync build without seeing the target", c do
      Brando.SSGSSHFixtures.trust_hosts(c.site, ["example.test"])
      Brando.SSGSSHFixtures.review_target(c.site, "deploy@example.test:/srv/www")
      ready = ready_build_for(c)
      conn = c.conn |> recycle() |> log_in_user(member(c, "brando.publishing.deploy"))
      {:ok, view, _} = live(conn, "/admin/config/publishing/review/#{ready.id}")
      refute render_async(view) =~ "deploy@example.test"
      view |> element("#impact-review [phx-click=deploy]") |> render_click()
      assert Builds.get_build(ready.id).status == :deployed
      assert_received {:ran, "rsync", _args}
    end

    test "someone who may deploy but not configure deploys to a reviewed target", context do
      Brando.SSGSSHFixtures.trust_hosts(context.site, ["example.test"])
      Brando.SSGSSHFixtures.review_target(context.site, "deploy@example.test:/srv/www")
      ready = ready_build_for(context)

      {:ok, view, _html} = open_as(context, member(context, "brando.publishing.deploy"))
      view |> element("#ssg-build-#{ready.id} button[phx-click=deploy]") |> render_click()

      assert Builds.get_build(ready.id).status == :deployed
      assert_received {:ran, "rsync", _args}
    end

    # The log that says why is theirs who may configure
    test "a deploy to a target that waits for its setup says so at once, and queues nothing", context do
      ready = ready_build_for(context)
      user = member(context, "brando.publishing.deploy")
      Brando.endpoint().subscribe("user:#{user.id}")
      {:ok, view, _html} = open_as(context, user)

      not_set_up = fn ->
        view |> element("#ssg-build-#{ready.id} button[phx-click=deploy]") |> render_click()
        assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error, payload: message}}
        message
      end

      # No key, then no host key, then no review: each says what is missing
      messages =
        for step <- [
              fn -> :ok end,
              fn -> Brando.SSG.DeployFiles.write(context.site, :key, "not a key\n") end,
              fn -> Brando.SSGSSHFixtures.trust_hosts(context.site, ["example.test"]) end
            ] do
          step.()
          not_set_up.()
        end

      render_click(view, "deploy", %{"id" => "0"})
      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error, payload: failed}}

      assert length(Enum.uniq([failed | messages])) == 4
      assert Builds.get_build(ready.id).status == :ready
      refute_received {:ran, _, _}
    end

    test "every strategy a site may have stored shows, and the notice names what is missing", context do
      user = publisher(context)

      put_test_env(Brando.Sites.DeployConfig,
        local_delivery: true,
        rsync_targets: ["deploy@example.test:/srv/www"],
        s3_targets: ["s3://publishing-site/releases"]
      )

      for strategy <- [nil | Ecto.Enum.values(Brando.Sites.DeployConfig, :strategy)] do
        target =
          case strategy do
            :rsync -> "deploy@example.test:/srv/www"
            :s3 -> "s3://publishing-site/releases"
            _strategy -> "publishing"
          end

        {:ok, _site} = Registry.update_site(context.site, %{deploy_config: %{strategy: strategy, target: target}})

        {:ok, view, _html} = open_as(context, user)

        case strategy do
          nil -> assert has_element?(view, "#publishing-setup-notice[data-next=strategy]")
          :cloudflare_pages -> assert has_element?(view, "#publishing-setup-notice[data-next=unavailable]")
          :rsync -> assert has_element?(view, "#publishing-setup-notice[data-next=key]")
          _set_up -> refute has_element?(view, "#publishing-setup-notice")
        end
      end
    end

    # The deploy decides about a build made for another target: the site's
    # rsync settings set up since are not its
    test "a build made for another target deploys and rolls back without the stored target's setup", context do
      {:ok, site} =
        Registry.update_site(context.site, %{
          deploy_config: %{strategy: :s3, target: "s3://publishing-site/releases"}
        })

      {:ok, s3_build} = Builds.request_build(site, context.environment, creator: context.current_user)
      {:ok, s3_build} = Builds.update(s3_build, %{status: :archived, built_at: DateTime.utc_now()})

      {:ok, _site} =
        Registry.update_site(site, %{deploy_config: %{strategy: :rsync, target: "deploy@example.test:/srv/www"}})

      user = member(context, "brando.publishing.deploy")
      {:ok, view, _html} = open_as(context, user)

      # The job runs inline: with the bucket no longer allowed it fails at
      # once, with retries left, rather than calling out
      put_test_env(Brando.Sites.DeployConfig, rsync_targets: ["deploy@example.test:/srv/www"], s3_targets: [])
      view |> element("#ssg-build-#{s3_build.id} button[phx-click=rollback]") |> render_click()

      BrandoAdmin.Work.Registry.sync()
      assert has_element?(view, "#ssg-build-#{s3_build.id} .work-status[data-status=running]")
      BrandoAdmin.Work.finish(user, Brando.Worker.SSGBuild.work_key(s3_build.id), nil, global: true)
    end

    # The build's log, which says why its deploy failed, is theirs who may configure
    test "a build that deploys itself to a target that waits for its setup is refused at once", context do
      put_test_env(:ssg_builder, Builder)
      user = publisher(context)
      Brando.endpoint().subscribe("user:#{user.id}")
      {:ok, view, _html} = open_as(context, user)

      view
      |> form("#build-static-site", build: %{environment_id: context.environment.id, auto_deploy: "true"})
      |> render_submit()

      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}
      assert Builds.list_builds(context.site) == []

      # Built without deploying, it waits for no one
      view
      |> form("#build-static-site", build: %{environment_id: context.environment.id})
      |> render_submit()

      assert [%{auto_deploy: false}] = Builds.list_builds(context.site)
    end

    test "an Editor of a site made since may open Publishing from the menu, build and deploy", context do
      editor = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      {:ok, _} = Brando.Tenant.Access.grant(editor, context.site, :editor)
      {:ok, _} = Brando.Authorization.Migration.run()
      site = Registry.get_site(context.site.id)

      assert Builds.can_manage?(editor, site)
      refute Builds.can_configure?(editor, site)

      Brando.Tenant.put_prefix(Brando.Tenant.prefix(site, context.environment))

      urls =
        for menu <- BrandoAdmin.Menu.get_menu(editor, site),
            item <- menu.items,
            entry <- [item | Map.get(item, :items) || []],
            do: entry[:url]

      assert "/admin/config/publishing" in urls

      {:ok, view, _html} = open_as(context, editor)
      assert has_element?(view, "#build-static-site button[type=submit]:not([disabled])")
    end
  end
end

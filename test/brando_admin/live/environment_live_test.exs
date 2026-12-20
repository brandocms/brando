defmodule BrandoAdmin.Sites.EnvironmentLiveTest do
  # Not async: it registers sites with fixed keys in the tenant cache and sets
  # the tenant settings, which are the node's
  use Brando.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Groups
  alias Brando.Authorization.Migration
  alias Brando.Authorization.Scope
  alias Brando.Environments
  alias Brando.Environments.OperationLog
  alias Brando.Environments.Schema
  alias Brando.Tenant
  alias Brando.Tenant.Access
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry

  defmodule Migrator do
    @behaviour Brando.Environments.Migrator

    @impl true
    def migrate(_site, _environment), do: {:ok, [20_260_816_000_001]}
  end

  defmodule SchemaCloner do
    @behaviour Brando.Environments.SchemaCloner

    @impl true
    def clone_schema(_source_prefix, target_prefix), do: Schema.create(target_prefix)
  end

  defmodule StructureCloner do
    @behaviour Brando.Environments.StructureCloner

    @impl true
    def clone_structure(_source_prefix, _target_prefix), do: :ok
  end

  setup do
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:tenant_migrator, Migrator)
    put_test_env(:tenant_structure_cloner, StructureCloner)
    put_test_env(:environment_schema_cloner, SchemaCloner)
    Cache.clear()
    Tenant.put_prefix(nil)

    on_exit(fn ->
      Cache.clear()
      Tenant.put_prefix(nil)
    end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Acme",
        key: "acme-environment-live",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    {:ok, production} =
      Environments.create_environment(site, %{
        name: "Production",
        key: "production",
        live: true
      })

    %{site: site, production: production}
  end

  test "reviewing the live switch pairs by path, excludes drafts and refuses changes after queueing",
       %{conn: conn, site: site, production: production, current_user: user} do
    alias Brando.Impact.Environments, as: Impact
    alias Brando.Pages.Page
    {:ok, staging} = Environments.create_environment(site, %{name: "Staging", key: "staging"}, creator: :system)

    for env <- [production, staging] do
      prefix = Tenant.prefix(site, env)
      :ok = Brando.TenantCloners.clone_structure("public", prefix)

      Tenant.with_prefix(prefix, fn ->
        for {uri, status} <- [{"about", :published}, {env.key, :published}, {"secret", :draft}] do
          page = Factory.build(:page, creator: user, uri: uri, status: status, title: env.name) |> Brando.Repo.insert!()
          Brando.Repo.insert!(%Brando.Content.Identifier{entry_id: page.id, schema: Page, url: "/" <> uri})
        end
      end)
    end

    Tenant.with_prefix(Tenant.prefix(site, staging), fn ->
      Brando.Impact.Overrides.run(%{navigation: :staging}, fn ->
        assert Brando.Impact.Overrides.get(:navigation, nil) == :staging

        refute Tenant.with_prefix(Tenant.prefix(site, production), fn -> Brando.Impact.Overrides.get(:navigation, nil) end)
      end)
    end)

    {:ok, report} = Impact.review(site.id, staging.id, user)

    assert Enum.map(report.rows, &{&1.path, &1.state}) == [
             {"/about", :changed},
             {"/production", :removed},
             {"/staging", :added}
           ]

    assert {:ok, visual} = Impact.compare(report, "/about", user, nil, :listing)
    assert visual.before.html =~ production.name
    assert visual.proposed.html =~ staging.name
    assert {:ok, %{before: nil}} = Impact.compare(report, "/staging", user, nil, :listing)
    assert :ok = Impact.check(staging, user.id, report.fingerprint)
    assert {:error, :stale_review} = Impact.review(site.id, production.id, user)

    {:ok, view, _} = live(conn, "/admin/config/environments")
    view |> element("#environment-#{staging.id} [phx-click=review_environment]") |> render_click()
    render_async(view)
    assert has_element?(view, "#environment-review code", "/about")
    refute has_element?(view, "#environment-review code", "/secret")
    view |> element("#environment-filter") |> render_change(%{"query" => "about"})
    refute has_element?(view, "#environment-review code", "/production")

    # Oban checks the inserting process as well as its callers. Hold the
    # job until the other editor has changed staging.
    :sys.replace_state(view.pid, fn state ->
      Process.put(:oban_testing, :manual)
      state
    end)

    Oban.Testing.with_testing_mode(:manual, fn ->
      view |> element("#environment-review [phx-click=set_reviewed_live]") |> render_click()
    end)

    refute has_element?(view, "#environment-review [phx-click=set_reviewed_live]")
    job = Brando.Repo.one!(from j in Oban.Job, where: j.worker == "Brando.Worker.EnvironmentSetLive")
    assert job.args["review"] == report.fingerprint
    assert job.args["creator_id"] == user.id
    # Earlier workers accept any job with this key and ignore its review.
    refute match?(%Oban.Job{args: %{"environment_id" => _}}, job)
    assert job.args["reviewed_environment_id"] == staging.id
    assert has_element?(view, "#environment-job-#{job.id}", "Set Staging live")

    view |> element("#environment-#{staging.id} [phx-click=review_environment]") |> render_click()
    render_async(view)
    assert has_element?(view, "#environment-review [phx-click=set_reviewed_live]")

    Tenant.with_prefix(Tenant.prefix(site, staging), fn ->
      page = Brando.Repo.get_by!(Page, uri: "about")
      Brando.Repo.update!(Ecto.Changeset.change(page, title: "Updated during review"))
    end)

    assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
    assert {:cancel, :stale_review} = Brando.Worker.EnvironmentSetLive.perform(job)
    assert Registry.get_environment(production.id).live
    assert {:error, :stale_review} = Impact.compare(report, "/about", user, nil)
    assert has_element?(view, "#environment-review [role=alert]")
    refute has_element?(view, "#environment-review [phx-click=set_reviewed_live]")
  end

  test "a cancelled page comparison cannot replace the page list or an invalidated review" do
    alias BrandoAdmin.Sites.EnvironmentLive

    for review <- [%{state: :ready, path: nil, visual: nil}, %{state: :stale, visual: nil}],
        result <- [{:exit, :cancelled}, {:ok, {:ok, %{before: nil, proposed: nil}}}, {:ok, {:error, :stale_review}}] do
      socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, :environment_review, review)
      assert {:noreply, ^socket} = EnvironmentLive.handle_async(:environment_review, result, socket)
    end
  end

  @tag :tmp_dir
  test "replacing a manifestless asset set invalidates a reviewed live switch", %{
    site: site,
    production: production,
    current_user: user,
    tmp_dir: root
  } do
    alias Brando.Assets.SiteAssets
    alias Brando.Impact.Environments, as: Impact
    put_test_env(:sites_path, Path.join(root, "sites"))
    SiteAssets.invalidate_cache()
    on_exit(&SiteAssets.invalidate_cache/0)
    staging = review_environments(site, production)

    [first, second] =
      for name <- ["first", "second"] do
        dir = Path.join(SiteAssets.sets_root(site), name)
        File.mkdir_p!(Path.join(dir, "assets"))
        File.write!(Path.join(dir, "assets/site.css"), ".#{name} {}")
        {:ok, set} = SiteAssets.register_set(site, dir, %{})
        set
      end

    {:ok, _} = SiteAssets.activate_set(first.id)
    {:ok, report} = Impact.review(site.id, staging.id, user)
    refute report.assets_changed
    {:ok, _} = SiteAssets.activate_environment_set(second.id, staging)
    assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
    {:ok, revised} = Impact.review(site.id, staging.id, user)
    assert revised.assets_changed
    {:ok, _} = SiteAssets.activate_set(second.id)
    assert {:error, :stale_review} = Impact.check(staging, user.id, revised.fingerprint)
  end

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "review and promotion skip identifiers for removed or embedded blueprints in #{mode} mode",
         %{site: site, production: production, current_user: user, mode: mode} do
      put_test_env(:authorization_mode, mode)
      if mode == :groups, do: {:ok, _} = Migration.run()
      staging = review_environments(site, production)

      for schema <- [RemovedBlueprint, Brando.Sites.Link] do
        Brando.Repo.insert!(
          %Brando.Content.Identifier{entry_id: System.unique_integer([:positive]), schema: schema, url: "/retired"},
          prefix: Tenant.prefix(site, staging)
        )
      end

      assert {:ok, %{rows: []} = report} = Brando.Impact.Environments.review(site.id, staging.id, user)
      assert {:ok, %{live: true}} = Environments.set_live(staging, creator: user, review: report.fingerprint)
    end
  end

  for mode <- [:single, :multi] do
    @tag tmp_dir: true, mode: mode
    test "a reviewed switch locks delivery, hosts, content and the first asset selection in #{mode} mode",
         %{site: site, production: production, current_user: user, tmp_dir: root, mode: mode} do
      alias Brando.Assets.SiteAssets
      put_test_env(:tenancy_mode, mode)
      put_test_env(:site_key, site.key)
      put_test_env(:sites_path, Path.join(root, "sites"))
      put_test_env(:site_assets_path, Path.join(root, "standalone"))
      SiteAssets.invalidate_cache()
      on_exit(&SiteAssets.invalidate_cache/0)

      staging = review_environments(site, production)
      scope = if mode == :multi, do: site
      assert SiteAssets.list_sets(scope) == []
      {:ok, report} = Brando.Impact.Environments.review(site.id, staging.id, user)
      selection = {:locked_selection, SiteAssets.lock_key(scope) <> ":selection"}
      id = make_ref()
      :ok = :telemetry.attach(id, [:brando_integration, :repo, :query], &trace_switch/4, {self(), id})

      try do
        assert {:ok, %{live: true}} = Environments.set_live(staging, creator: user, review: report.fingerprint)

        assert_events(id, [
          :checked,
          :checked,
          :locked_site,
          :locked_hosts,
          selection,
          :locked_entries,
          :checked,
          :locked_entries,
          :checked
        ])

        path = Brando.SiteAssetsFixtures.create_set(scope, "first", "first", "first.css")
        {:ok, set} = SiteAssets.register_set(scope, path, %{})
        refute_received {^id, ^selection}
        assert {:ok, _} = SiteAssets.activate_set(set.id)
        assert_events(id, [selection, :asset_write, :asset_write])
        assert :ok = SiteAssets.deactivate(scope)
        assert_events(id, [selection, :asset_write])
      after
        :telemetry.detach(id)
      end
    end
  end

  defp assert_events(id, events) do
    for expected <- events do
      assert_received {^id, event}
      assert event == expected
    end
  end

  defp trace_switch(_, _, metadata, {test, id}) when test == self() do
    if event = switch_event(metadata), do: send(test, {id, event})
  end

  defp trace_switch(_, _, _, _), do: :ok

  defp switch_event(%{query: "SELECT pg_advisory_xact_lock(" <> _, params: ["site-assets:" <> _ = key]}),
    do: {:locked_selection, key}

  defp switch_event(%{query: "SELECT pg_try_advisory_xact_lock(" <> _, params: ["site-assets:" <> _ = key]}),
    do: {:locked_selection, key}

  defp switch_event(%{query: "UPDATE " <> _, source: "site_asset_sets"}), do: :asset_write
  defp switch_event(%{query: "LOCK TABLE " <> tables}), do: if(tables =~ "content_identifiers", do: :locked_entries)
  defp switch_event(%{source: "sites", query: query}), do: if(query =~ "FOR SHARE", do: :locked_site)
  defp switch_event(%{source: "environments", query: query}), do: if(query =~ "FOR UPDATE", do: :locked_hosts)
  defp switch_event(%{source: "activity_events"}), do: :checked
  defp switch_event(_), do: nil

  defp review_environments(site, production) do
    {:ok, staging} = Environments.create_environment(site, %{name: "Staging", key: "staging"}, creator: :system)

    for env <- [production, staging] do
      :ok = Brando.TenantCloners.clone_structure("public", Tenant.prefix(site, env))
    end

    staging
  end

  describe "reviewing a dynamic environment" do
    alias Brando.Activity.Event
    alias Brando.Content.Identifier
    alias Brando.Impact.Environments, as: Impact
    alias Brando.Pages.Page

    setup %{site: site, production: production} do
      staging = review_environments(site, production)
      %{staging: staging, prefix: Tenant.prefix(site, staging)}
    end

    defp add_page(prefix, user, path, attrs \\ []) do
      Tenant.with_prefix(prefix, fn ->
        page =
          Factory.build(:page, Keyword.merge([creator: user, uri: String.trim(URI.decode(path), "/")], attrs))
          |> Brando.Repo.insert!()

        Brando.Repo.insert!(%Identifier{entry_id: page.id, schema: Page, url: path})
        page
      end)
    end

    test "a single-site review is bound to the configured site",
         %{site: site, staging: staging, current_user: user} do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, "another-site")
      assert {:error, :stale_review} = Impact.review(site.id, staging.id, user)
    end

    test "a queued review cannot switch a different site or silently succeed for an already live target",
         %{site: site, production: production, staging: staging, current_user: user} do
      {:ok, report} = Impact.review(site.id, staging.id, user)

      args = %{
        "site_id" => site.id,
        "creator_id" => user.id,
        "environment_id" => staging.id,
        "review" => report.fingerprint
      }

      assert {:cancel, :stale_review} =
               Brando.Worker.EnvironmentSetLive.perform(%Oban.Job{args: %{args | "site_id" => -1}})

      assert Registry.get_environment(production.id).live
      assert {:ok, %{live: true}} = Environments.set_live(staging, creator: user)
      assert {:cancel, :stale_review} = Brando.Worker.EnvironmentSetLive.perform(%Oban.Job{args: args})
      assert [%{operation: :set_live}] = Environments.list_archives(site)
    end

    test "deleting a reviewed target cancels and leaves a record on the site",
         %{site: site, staging: staging, current_user: user} do
      {:ok, report} = Impact.review(site.id, staging.id, user)

      args = %{
        "site_id" => site.id,
        "creator_id" => user.id,
        "environment_id" => staging.id,
        "review" => report.fingerprint
      }

      {:ok, _} = Registry.delete_environment(staging)
      assert {:cancel, :stale_review} = Brando.Worker.EnvironmentSetLive.perform(%Oban.Job{args: args})

      assert Enum.any?(
               Environments.list_operation_logs(site),
               &(&1.cancelled_reason == :stale_review and is_nil(&1.target_environment_id))
             )
    end

    test "the reviewed button queues a working job without exposing the guard to the browser",
         %{site: site, production: production, staging: staging, current_user: user, conn: conn} do
      {:ok, report} = Impact.review(site.id, staging.id, user)
      {:ok, view, _} = live(conn, "/admin/config/environments")
      view |> element("#environment-#{staging.id} [phx-click=review_environment]") |> render_click()
      refute render_async(view) =~ report.fingerprint
      render_click(view, "set_reviewed_live", %{"review" => "stale confirmation"})
      assert Registry.get_environment(production.id).live
      view |> element("#environment-review [phx-click=set_reviewed_live]") |> render_click()
      assert Registry.get_environment(staging.id).live
      assert [%{operation: :set_live}] = Environments.list_archives(site)
    end

    test "a static site offers only the ordinary switch",
         %{site: site, staging: staging, current_user: user, conn: conn} do
      Repo.update!(Ecto.Changeset.change(site, delivery_mode: :static))
      {:ok, view, _} = live(conn, "/admin/config/environments")
      refute has_element?(view, "[phx-click=review_environment]")
      assert has_element?(view, "#environment-#{staging.id} [phx-click=queue_set_live]")
      assert {:error, :stale_review} = Impact.review(site.id, staging.id, user)
    end

    test "only published entries count and a normalized path can match different IDs",
         %{site: site, production: live, staging: staging, prefix: prefix, current_user: user} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      add_page(prefix, user, "/later", publish_at: DateTime.add(now, 3600))
      add_page(prefix, user, "/gone", deleted_at: now)
      add_page(prefix, user, "/%61bout/")
      add_page(Tenant.prefix(site, live), user, "/about")
      Brando.Repo.insert!(%Identifier{entry_id: -1, schema: Page, url: "/orphan"}, prefix: prefix)
      assert {:ok, %{rows: [%{path: "/about", state: :unchanged}]}} = Impact.review(site.id, staging.id, user)
    end

    test "two entries at the same normalized path cannot be reviewed as one",
         %{site: site, staging: staging, prefix: prefix, current_user: user} do
      add_page(prefix, user, "/about")
      add_page(prefix, user, "/%61bout/", uri: "alias")
      assert {:error, :ambiguous_path} = Impact.review(site.id, staging.id, user)
    end

    test "a missing table for an identified entry blocks review and invalidates a queued switch",
         %{site: site, staging: staging, prefix: prefix, current_user: user} do
      add_page(prefix, user, "/about")
      {:ok, report} = Impact.review(site.id, staging.id, user)
      Repo.query!(~s|DROP TABLE "#{prefix}".pages|)
      assert {:error, :unavailable} = Impact.review(site.id, staging.id, user)
      assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
    end

    test "only the environment with a URL for the blueprint needs its table",
         %{site: site, production: live, staging: staging, prefix: prefix, current_user: user} do
      add_page(prefix, user, "/about")
      Repo.query!(~s|DROP TABLE "#{Tenant.prefix(site, live)}".pages|)
      {:ok, report} = Impact.review(site.id, staging.id, user)
      assert {:ok, %{live: true}} = Environments.set_live(staging, creator: user, review: report.fingerprint)
    end

    test "losing access during an interactive review logs no scheduled cancellation",
         %{site: site, staging: staging, current_user: user} do
      put_test_env(:authorization_mode, :legacy)
      {:ok, report} = Impact.review(site.id, staging.id, user)
      Repo.update!(Ecto.Changeset.change(user, active: false))

      level = Logger.level()
      Logger.configure(level: :warning)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        Brando.Test.OwnLog.capture(fn ->
          assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
        end)

      refute log =~ "was cancelled"

      job = %Oban.Job{args: %{"environment_id" => staging.id, "creator_id" => user.id}}

      log =
        Brando.Test.OwnLog.capture(fn ->
          assert {:cancel, :scheduler_not_authorized} = Brando.Worker.EnvironmentSetLive.perform(job)
        end)

      assert log =~ "was cancelled"
    end

    test "notes and account events leave review valid, but content activity counts",
         %{site: site, staging: staging, prefix: prefix, current_user: user} do
      page = add_page(prefix, user, "/about")
      {:ok, report} = Impact.review(site.id, staging.id, user)

      for {schema, action} <- [{Page, :note_added}, {Brando.Users.User, :updated}] do
        Brando.Repo.insert!(%Event{schema: to_string(schema), entry_id: page.id, action: action}, prefix: prefix)
      end

      assert :ok = Impact.check(staging, user.id, report.fingerprint)
      Brando.Repo.insert!(%Event{schema: to_string(Page), entry_id: page.id, action: :updated}, prefix: prefix)
      assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
    end

    test "shared content invalidates review even without an activity event",
         %{site: site, staging: staging, prefix: prefix, current_user: user} do
      alias Brando.Navigation.Menu
      alias Brando.Sites.GlobalSet
      put_test_env(Brando.Activity, ignore: [Menu, GlobalSet, Brando.Pages.Fragment])
      menu = %Menu{title: "Main", key: "main", status: :published, language: :en, creator_id: user.id}
      globals = %GlobalSet{key: "contact", label: "Contact", language: :en, creator_id: user.id}
      set = Brando.Repo.insert!(globals, prefix: prefix)

      for row <- [
            menu,
            Factory.build(:fragment, creator: user),
            Factory.build(:var_text, creator: user, global_set_id: set.id)
          ] do
        {:ok, report} = Impact.review(site.id, staging.id, user)
        Brando.Repo.insert!(row, prefix: prefix)
        assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
      end
    end

    test "a linked identifier guards its external destination and fallback title without listing either",
         %{site: site, staging: staging, prefix: prefix, current_user: user} do
      alias Brando.Content.Var
      alias Brando.Sites.GlobalSet
      set = %GlobalSet{key: "contact", label: "Contact", language: :en, creator_id: user.id}
      set = Repo.insert!(set, prefix: prefix)

      identifier =
        Repo.insert!(
          %Identifier{
            schema: Page,
            entry_id: System.unique_integer([:positive]),
            external_url: "https://example.org",
            title: "Private destination"
          },
          prefix: prefix
        )

      Repo.insert!(
        %Var{
          key: "destination",
          type: :link,
          link_type: :identifier,
          identifier_id: identifier.id,
          global_set_id: set.id
        },
        prefix: prefix
      )

      for attrs <- [[external_url: "https://changed.example.org"], [title: "New title"]] do
        {:ok, %{rows: []} = report} = Impact.review(site.id, staging.id, user)
        refute inspect(report) =~ "Private destination"
        refute inspect(report) =~ "example.org"
        Repo.update!(Ecto.Changeset.change(identifier, attrs), prefix: prefix)
        assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
      end
    end

    test "a promoter sees no restricted paths or counts but those entries still guard the switch",
         %{site: site, production: production, staging: staging, prefix: prefix, current_user: owner} do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Migration.run()
      user = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      scope = Scope.site(owner, site, production)

      {:ok, group} =
        Groups.create(scope, %{name: "Promote"}, [
          "brando.admin.access",
          "brando.environments.read",
          "brando.environments.promote"
        ])

      {:ok, :ok} = Groups.add_member(scope, group.id, user.id)
      page = add_page(prefix, owner, "/restricted")
      {:ok, %{rows: []} = report} = Impact.review(site.id, staging.id, user)
      assert {:error, :stale_review} = Impact.compare(report, "/restricted", user, nil)
      {:ok, view, _} = live(log_in_user(build_conn(), user), "/admin/config/environments")
      view |> element("#environment-#{staging.id} [phx-click=review_environment]") |> render_click()
      html = render_async(view)
      refute html =~ "/restricted"
      assert has_element?(view, "#environment-review", "entire environment")
      assert has_element?(view, "#environment-review dt", "Added")

      assert ["0", "0", "0", "0"] =
               html
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#environment-review dd")
               |> Enum.map(&String.trim(LazyHTML.text(&1)))

      Brando.Repo.update!(Ecto.Changeset.change(page, title: "Change"), prefix: prefix)
      assert {:error, :stale_review} = Impact.check(staging, user.id, report.fingerprint)
      {:ok, :ok} = Groups.remove_member(scope, group.id, user.id)
      assert {:error, :stale_review} = Impact.review(site.id, staging.id, user)

      job = %Oban.Job{
        args: %{
          "creator_id" => user.id,
          "environment_id" => staging.id,
          "site_id" => site.id,
          "review" => report.fingerprint
        }
      }

      assert {:cancel, :scheduler_not_authorized} = Brando.Worker.EnvironmentSetLive.perform(job)
    end
  end

  @tag :tmp_dir
  test "review photos keep the signed site across tabs, check access again and stay in public media",
       %{tmp_dir: root, site: site, production: env, current_user: other} do
    alias Brando.Impact.{Photos, Resources}
    put_test_env(:media_path, root)
    editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    {:ok, _} = Access.grant(editor, site, :editor)
    dir = Path.join(root, site.key)
    File.mkdir_p!(Path.join(dir, "brando-private"))
    file = Path.join(dir, "photo.jpg")
    File.write!(file, "photo")
    File.ln_s!(file, Path.join(dir, "alias.jpg"))
    File.write!(Path.join(dir, "brando-private/private.jpg"), "private")
    photos = Photos.new(URI.parse("https://admin.test"), editor)

    token =
      Tenant.with_prefix(Tenant.prefix(site, env), fn ->
        assert Resources.path("media/alias.jpg") == nil
        assert Resources.path("media/brando-private/private.jpg") == nil
        assert Resources.path("media/../other/photo.jpg") == nil
        context = {Resources.scope(), [{Brando.Pages.Page, 1}]}
        {url, _} = Resources.url(photos, context, "media/photo.jpg")
        Path.basename(url)
      end)

    Tenant.with_prefix("tenant_elsewhere_live", fn ->
      assert {:ok, ^file} = Photos.resolve(token, editor, %{id: -1})
      assert Tenant.current_prefix() == "tenant_elsewhere_live"
      assert :error = Photos.resolve(token, other, site)
      :ok = Access.revoke(editor, site)
      assert :error = Photos.resolve(token, editor, site)
    end)
  end

  test "lists the live environment first, then the others by name", %{conn: conn, site: site, production: production} do
    {:ok, staging} = Environments.create_environment(site, %{name: "Staging", key: "staging"}, creator: :system)
    {:ok, preview} = Environments.create_environment(site, %{name: "Preview", key: "preview"}, creator: :system)

    {:ok, _view, html} = live(conn, "/admin/config/environments")

    rows =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query(".environment-list tbody tr")
      |> LazyHTML.attribute("id")

    assert rows == Enum.map([production, preview, staging], &"environment-#{&1.id}")
  end

  # Audit F02: which site answers on a host is the installation's decision.
  describe "binding a host" do
    setup %{site: site} do
      {:ok, other_site} =
        Registry.create_site(%{
          name: "Other",
          key: "other-environment-live",
          languages: ["en"],
          default_language: "en",
          status: :active,
          delivery_mode: :dynamic
        })

      {:ok, other} =
        Environments.create_environment(
          other_site,
          %{name: "Production", key: "production", live: true, domain: "www.other.test"},
          creator: :system
        )

      {:ok, staging} =
        Environments.create_environment(
          site,
          %{name: "Staging", key: "staging", domain: "staging.acme.test"},
          creator: :system
        )

      %{other: other, staging: staging}
    end

    defp site_admin_conn(site) do
      admin = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      {:ok, _assignment} = Access.grant(admin, site, :admin)
      log_in_user(build_conn(), admin)
    end

    defp group_admin_conn(site, production, owner) do
      {:ok, _} = Migration.run()
      admin = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      owner_scope = Scope.site(owner, site, production)

      {:ok, group} =
        Groups.create(owner_scope, %{name: "Site admins"}, [
          "brando.admin.access",
          "brando.environments.read",
          "brando.environments.create",
          "brando.environments.update"
        ])

      {:ok, :ok} = Groups.add_member(owner_scope, group.id, admin.id)
      log_in_user(build_conn(), admin)
    end

    # Submits along with the domain the screen shows for the environment, as its form does
    defp submit_domain(view, environment, domain),
      do: submit_domain(view, environment, domain, shown_domain(view, environment))

    defp submit_domain(view, environment, domain, shown),
      do:
        render_submit(view, "update_domain", %{
          "environment_id" => environment.id,
          "domain" => domain,
          "shown_domain" => shown
        })

    defp submit_new(view, key, domain),
      do:
        render_submit(view, "create_environment", %{"environment" => %{"name" => key, "key" => key, "domain" => domain}})

    defp assert_refused(view, site, environment) do
      for host <- ["cms.free.test", "localhost", "www.other.test.", ""] do
        submit_domain(view, environment, host)
        assert Registry.get_environment(environment.id).domain == environment.domain, inspect(host)
      end

      submit_new(view, "claimed", "cms.free.test")
      refute Registry.get_environment_by_key(site, "claimed")
      refute Cache.get_env_by_domain("cms.free.test")
    end

    test "a per-site admin in legacy mode cannot bind, move or clear one", %{site: site, staging: staging} do
      {:ok, view, _html} = live(site_admin_conn(site), "/admin/config/environments")

      assert_refused(view, site, staging)
      # The hosts as text, with no field to change them in
      assert has_element?(view, "#environment-#{staging.id} .environment-hosts dd", "staging.acme.test")
      refute has_element?(view, ~s(#environment-#{staging.id} input[name="domain"]))
      refute has_element?(view, ~s(#create-environment-form input[name="environment[domain]"]))
    end

    test "a site admin in groups mode cannot either", %{
      site: site,
      production: production,
      staging: staging,
      current_user: owner
    } do
      put_test_env(:authorization_mode, :groups)
      {:ok, view, _html} = live(group_admin_conn(site, production, owner), "/admin/config/environments")

      assert_refused(view, site, staging)
      assert has_element?(view, "#environment-#{staging.id} .environment-hosts dd", "staging.acme.test")
      refute has_element?(view, ~s(#environment-#{staging.id} input[name="domain"]))
    end

    test "an admin in single-site mode cannot either", %{conn: _conn, site: site, staging: staging} do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, site.key)
      Cache.invalidate()
      admin = Factory.insert(:random_user, role: :admin, config: %Brando.Users.UserConfig{})
      {:ok, view, _html} = live(log_in_user(build_conn(), admin), "/admin/config/environments")

      assert_refused(view, site, staging)
    end

    test "a per-site admin still creates an environment without a host", %{site: site} do
      {:ok, view, _html} = live(site_admin_conn(site), "/admin/config/environments")

      submit_new(view, "no-host", "")

      assert %{domain: nil} = Registry.get_environment_by_key(site, "no-host")
    end

    test "a superuser binds, moves and clears one, in both modes", %{
      conn: conn,
      site: site,
      staging: staging
    } do
      for {mode, host} <- [legacy: "one.acme.test", groups: "two.acme.test"] do
        put_test_env(:authorization_mode, mode)
        if mode == :groups, do: {:ok, _} = Migration.run()
        {:ok, view, _html} = live(conn, "/admin/config/environments")

        submit_domain(view, staging, "  #{String.upcase(host)} ")
        assert Registry.get_environment(staging.id).domain == host
        assert {%{id: site_id}, %{id: staging_id}} = Cache.get_env_by_domain(host)
        assert {site_id, staging_id} == {site.id, staging.id}

        submit_domain(view, staging, "")
        assert Registry.get_environment(staging.id).domain == nil
        refute Cache.get_env_by_domain(host)
      end
    end

    test "a superuser in groups mode is the Superuser group's, not the role's", %{
      site: site,
      staging: staging,
      production: production,
      current_user: owner
    } do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Migration.run()
      # A superuser by legacy role, whose authority here is a site group only
      role_only = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      owner_scope = Scope.site(owner, site, production)

      {:ok, group} =
        Groups.create(owner_scope, %{name: "Site admins"}, [
          "brando.admin.access",
          "brando.environments.read",
          "brando.environments.update"
        ])

      {:ok, :ok} = Groups.add_member(owner_scope, group.id, role_only.id)

      installation = Scope.installation(owner)
      {:ok, installation_groups} = Groups.list(installation)

      for %{id: id} <- installation_groups, id != group.id do
        Groups.remove_member(installation, id, role_only.id)
      end

      {:ok, view, _html} = live(log_in_user(build_conn(), role_only), "/admin/config/environments")

      submit_domain(view, staging, "cms.free.test")

      assert Registry.get_environment(staging.id).domain == "staging.acme.test"
    end

    test "a superuser cannot bind what is no host, the installation's or another site's", %{
      conn: conn,
      staging: staging
    } do
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      for host <- ["localhost", "https://x.test", "x.test.", "www.other.test"] do
        submit_domain(view, staging, host)
        assert Registry.get_environment(staging.id).domain == "staging.acme.test", inspect(host)
      end
    end

    test "setting a live environment moves its stored host, however it is spelled", %{
      site: site,
      production: production,
      staging: staging
    } do
      for stored <- ["Staging.Acme.TEST", "staging.acme.test.", "https://staging.acme.test"] do
        # Back to production live with no domain, staging holding the stored one
        for {id, set} <- [
              {production.id, [domain: nil]},
              {staging.id, [domain: stored, live: false]},
              {production.id, [live: true]}
            ] do
          Brando.Repo.update_all(from(e in Brando.Environments.Environment, where: e.id == ^id), [set: set],
            prefix: "public"
          )
        end

        assert {:ok, %{live: true, domain: nil}} =
                 Environments.set_live(Registry.get_environment(staging.id), creator: :system)

        assert Registry.get_environment(production.id).domain == stored
        assert Cache.get_live_env(site.key).id == staging.id
      end
    end

    test "a per-site admin sets an environment with a stored host live", %{
      site: site,
      production: production,
      staging: staging
    } do
      {:ok, view, _html} = live(site_admin_conn(site), "/admin/config/environments")

      Oban.Testing.with_testing_mode(:manual, fn ->
        render_submit(view, "schedule_set_live", %{
          "operation" => %{
            "environment_id" => staging.id,
            "scheduled_at" =>
              DateTime.utc_now()
              |> DateTime.add(7200)
              |> DateTime.shift_zone!(Brando.timezone())
              |> Calendar.strftime("%Y-%m-%dT%H:%M")
          }
        })
      end)

      assert has_element?(view, "#environment-#{staging.id}")

      assert {:ok, %{live: true, domain: nil}} =
               Environments.set_live(Registry.get_environment(staging.id), creator: :system)

      assert Registry.get_environment(production.id).domain == "staging.acme.test"
    end

    # A live switch moves hosts without a superuser, so a superuser's screen
    # can show a host an environment no longer holds
    test "a domain submitted from a stale screen leaves the moved hosts alone", %{
      conn: conn,
      production: production,
      staging: staging
    } do
      {:ok, _production} = Registry.update_environment(production, %{domain: "www.acme.test"}, actor: :system)
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      # The hosts swap underneath, with nothing telling the screen
      for {id, domain} <- [{production.id, nil}, {staging.id, "www.acme.test"}, {production.id, "staging.acme.test"}] do
        Brando.Repo.update_all(
          from(e in Brando.Environments.Environment, where: e.id == ^id),
          [set: [domain: domain]],
          prefix: "public"
        )
      end

      # Clearing the www.acme.test the screen shows for production
      submit_domain(view, production, "")

      assert Registry.get_environment(production.id).domain == "staging.acme.test"
      assert Registry.get_environment(staging.id).domain == "www.acme.test"
      # The screen now shows the hosts where they are
      assert has_element?(view, ~s(#environment-#{production.id} input[name="domain"][value="staging.acme.test"]))

      submit_domain(view, production, "")
      assert Registry.get_environment(production.id).domain == nil
    end

    # The swap's broadcast can refresh the screen between the form's render
    # and its submission: what counts is the domain the form was rendered with
    test "a domain submitted from a form rendered before a live switch leaves the moved hosts alone", %{
      conn: conn,
      site: site,
      production: production,
      staging: staging
    } do
      {:ok, _production} = Registry.update_environment(production, %{domain: "www.acme.test"}, actor: :system)
      {:ok, view, _html} = live(conn, "/admin/config/environments")
      rendered_with = shown_domain(view, production)
      assert rendered_with == "www.acme.test"

      assert {:ok, %{live: true}} = Environments.set_live(Registry.get_environment(staging.id), creator: :system)
      send(view.pid, {:environments_updated, site.id})
      # The screen already shows the swapped hosts
      assert shown_domain(view, production) == "staging.acme.test"

      # Clearing the www.acme.test the form showed for production
      submit_domain(view, production, "", rendered_with)

      assert Registry.get_environment(production.id).domain == "staging.acme.test"
      assert Registry.get_environment(staging.id).domain == "www.acme.test"
    end

    test "a domain submitted without the one shown is refused", %{conn: conn, staging: staging} do
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      render_submit(view, "update_domain", %{"environment_id" => staging.id, "domain" => ""})

      assert Registry.get_environment(staging.id).domain == "staging.acme.test"
    end

    # The form is replaced when its environment's domain moves, so a
    # half-typed edit goes with the domain it was typed against
    test "the domain form is keyed on the domain it shows", %{conn: conn, production: production} do
      {:ok, view, _html} = live(conn, "/admin/config/environments")
      before = domain_form_id(view, production)

      render_click(view, "refresh", %{})
      assert domain_form_id(view, production) == before

      submit_domain(view, production, "www.acme.test")
      assert Registry.get_environment(production.id).domain == "www.acme.test"
      refute domain_form_id(view, production) == before
    end
  end

  describe "redirect hosts" do
    setup %{site: site} do
      {:ok, staging} =
        Environments.create_environment(site, %{name: "Staging", key: "staging", domain: "staging.acme.test"},
          creator: :system
        )

      %{staging: staging}
    end

    defp hosts_form(view, environment), do: element(view, "#environment-#{environment.id} form[phx-submit=update_domain]")

    defp typed(view, environment, params) do
      view
      |> hosts_form(environment)
      |> render_change(Map.merge(%{"environment_id" => environment.id, "shown_domain" => environment.domain}, params))
    end

    defp field_value(view, environment, selector) do
      view
      |> element(~s(#environment-#{environment.id} #{selector}))
      |> render()
      |> LazyHTML.from_fragment()
      |> then(&(LazyHTML.attribute(&1, "value") |> List.first() || LazyHTML.text(&1)))
      |> String.trim()
    end

    # LiveView keeps a focused field's value when it patches the field, and
    # morphdom moves a field into the replacement form when the ids match: a
    # focused field would keep showing the hosts the old form was typed against
    defp host_field_ids(view, environment) do
      html = view |> hosts_form(environment) |> render() |> LazyHTML.from_fragment()

      for selector <- [~s(input[name="domain"]), ~s(textarea[name="redirect_hosts"])] do
        [id] = html |> LazyHTML.query(selector) |> LazyHTML.attribute("id")
        assert html |> LazyHTML.query(~s(label[for="#{id}"])) |> Enum.count() == 1
        id
      end
    end

    defp host_control_ids(view, environment) do
      html = view |> hosts_form(environment) |> render() |> LazyHTML.from_fragment()

      for selector <- [~s(input[name="domain"]), ~s(textarea[name="redirect_hosts"]), ~s(button[type="submit"])] do
        [id] = html |> LazyHTML.query(selector) |> LazyHTML.attribute("id")
        id
      end
    end

    test "the host fields are keyed on the saved hosts, like their form", %{conn: conn, staging: staging} do
      {:ok, view, _html} = live(conn, "/admin/config/environments")
      before = host_field_ids(view, staging)

      typed(view, staging, %{"domain" => "typed.acme.test", "redirect_hosts" => "typed.acme.test"})
      assert host_field_ids(view, staging) == before

      superuser = Factory.insert(:random_user, role: :superuser)

      {:ok, _staging} =
        Registry.update_environment(staging, %{redirect_hosts: ["www.staging.acme.test"]}, actor: superuser)

      assert field_value(view, staging, "textarea") == "www.staging.acme.test"

      for {now, then} <- Enum.zip(host_field_ids(view, staging), before), do: refute(now == then)
    end

    # Four rows would otherwise give a screen reader four fields named "Domain"
    test "each host field is named by its label and its row", %{conn: conn, production: production, staging: staging} do
      {:ok, view, _html} = live(conn, "/admin/config/environments")
      doc = view |> render() |> LazyHTML.from_fragment()

      names =
        for environment <- [production, staging], id <- host_field_ids(view, environment) do
          [labelled_by] = doc |> LazyHTML.query("##{id}") |> LazyHTML.attribute("aria-labelledby")

          labelled_by
          |> String.split()
          |> Enum.map_join(" ", fn ref -> doc |> LazyHTML.query("##{ref}") |> LazyHTML.text() |> String.trim() end)
        end

      assert names == [
               "Domain Production",
               "Redirect hosts Production",
               "Domain Staging",
               "Redirect hosts Staging"
             ]
    end

    test "a superuser adds and removes them, one per line or comma-separated", %{conn: conn, staging: staging} do
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      view
      |> hosts_form(staging)
      |> render_submit(%{"domain" => "staging.acme.test", "redirect_hosts" => "www.staging.acme.test\nold.acme.test, "})

      assert Registry.get_environment(staging.id).redirect_hosts == ["www.staging.acme.test", "old.acme.test"]
      assert {_site, %{key: "staging"}} = Cache.get_redirect("old.acme.test")
      assert field_value(view, staging, "textarea") == "www.staging.acme.test\nold.acme.test"

      view
      |> hosts_form(staging)
      |> render_submit(%{"domain" => "staging.acme.test", "redirect_hosts" => "old.acme.test"})

      assert Registry.get_environment(staging.id).redirect_hosts == ["old.acme.test"]
      refute Cache.get_redirect("www.staging.acme.test")
    end

    test "what was typed in one field stays while the other is edited, and is what gets saved", %{
      conn: conn,
      staging: staging
    } do
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      typed(view, staging, %{"domain" => "staging.acme.test", "redirect_hosts" => "www.staging.acme.test"})
      typed(view, staging, %{"domain" => "new.acme.test", "redirect_hosts" => "www.staging.acme.test"})

      # Re-rendered by something else meanwhile
      render_click(view, "refresh", %{})

      assert field_value(view, staging, ~s(input[name="domain"])) == "new.acme.test"
      assert field_value(view, staging, "textarea") == "www.staging.acme.test"

      view
      |> hosts_form(staging)
      |> render_submit(%{"domain" => "new.acme.test", "redirect_hosts" => "www.staging.acme.test"})

      assert %{domain: "new.acme.test", redirect_hosts: ["www.staging.acme.test"]} = Registry.get_environment(staging.id)
    end

    test "a host another environment holds is refused, and nothing is saved", %{
      conn: conn,
      production: production,
      staging: staging
    } do
      {:ok, _production} =
        Registry.update_environment(production, %{domain: "acme.test", redirect_hosts: ["www.acme.test"]}, actor: :system)

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      view
      |> hosts_form(staging)
      |> render_submit(%{"domain" => "staging.acme.test", "redirect_hosts" => "www.acme.test"})

      assert Registry.get_environment(staging.id).redirect_hosts == []
    end

    test "a per-site admin sees them and cannot change them", %{site: site, staging: staging} do
      {:ok, staging} =
        Registry.update_environment(staging, %{redirect_hosts: ["www.staging.acme.test"]}, actor: :system)

      admin = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      {:ok, _assignment} = Access.grant(admin, site, :admin)
      {:ok, view, _html} = live(log_in_user(build_conn(), admin), "/admin/config/environments")

      assert has_element?(view, "#environment-#{staging.id} .environment-hosts", "www.staging.acme.test")
      refute has_element?(view, ~s(#environment-#{staging.id} textarea[name="redirect_hosts"]))

      Brando.endpoint().subscribe("user:#{admin.id}")

      # The form as shown, so the save reaches the Registry's check
      render_submit(view, "update_domain", %{
        "environment_id" => staging.id,
        "domain" => "staging.acme.test",
        "redirect_hosts" => "",
        "shown_domain" => "staging.acme.test",
        "shown_redirect_hosts" => "www.staging.acme.test"
      })

      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error} = toast}
      assert inspect(toast) =~ "Only a superuser can change the hosts that redirect to an environment."
      assert Registry.get_environment(staging.id).redirect_hosts == ["www.staging.acme.test"]
    end

    # A form with phx-change is recovered on rejoin, touched or not; a site
    # admin has no hosts form, so a draft event, recovered or forged, keeps nothing
    test "a draft from someone who may not edit the hosts is not kept", %{site: site, staging: staging} do
      {:ok, staging} =
        Registry.update_environment(staging, %{redirect_hosts: ["www.staging.acme.test"]}, actor: :system)

      admin = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      {:ok, _assignment} = Access.grant(admin, site, :admin)
      {:ok, view, _html} = live(log_in_user(build_conn(), admin), "/admin/config/environments")

      render_change(view, "draft_hosts", %{
        "environment_id" => staging.id,
        "shown_domain" => "staging.acme.test",
        "shown_redirect_hosts" => "www.staging.acme.test",
        "domain" => "forged.acme.test",
        "redirect_hosts" => "forged-redirect.acme.test"
      })

      assert :sys.get_state(view.pid).socket.assigns.host_drafts == %{}
      refute render(view) =~ "forged"
      assert has_element?(view, "#environment-#{staging.id} .environment-hosts dd", "staging.acme.test")
      assert has_element?(view, "#environment-#{staging.id} .environment-hosts", "www.staging.acme.test")
    end

    test "a change that carries one field keeps the other one's saved value", %{conn: conn, staging: staging} do
      {:ok, staging} =
        Registry.update_environment(staging, %{redirect_hosts: ["www.staging.acme.test"]}, actor: :system)

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      render_change(view, "draft_hosts", %{
        "environment_id" => staging.id,
        "shown_domain" => "staging.acme.test",
        "shown_redirect_hosts" => "www.staging.acme.test",
        "domain" => "new.acme.test"
      })

      assert field_value(view, staging, ~s(input[name="domain"])) == "new.acme.test"
      assert field_value(view, staging, "textarea") == "www.staging.acme.test"
    end

    test "a draft is dropped when the row's hosts change elsewhere, and the screen shows them", %{
      conn: conn,
      staging: staging
    } do
      {:ok, view, _html} = live(conn, "/admin/config/environments")
      typed(view, staging, %{"domain" => "staging.acme.test", "redirect_hosts" => "typed.acme.test"})
      assert field_value(view, staging, "textarea") == "typed.acme.test"

      superuser = Factory.insert(:random_user, role: :superuser)

      {:ok, _staging} =
        Registry.update_environment(staging, %{redirect_hosts: ["www.staging.acme.test"]}, actor: superuser)

      assert field_value(view, staging, "textarea") == "www.staging.acme.test"

      # A recovered form rendered before the change does not bring the old values back
      render_change(view, "draft_hosts", %{
        "environment_id" => staging.id,
        "shown_domain" => "staging.acme.test",
        "shown_redirect_hosts" => "",
        "domain" => "staging.acme.test",
        "redirect_hosts" => ""
      })

      assert field_value(view, staging, "textarea") == "www.staging.acme.test"
    end

    # The save gives the fields new ids, so the focused one is replaced; the
    # form says which of its controls had the focus
    test "after a save, the control saved from has the focus again", %{conn: conn, staging: staging} do
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      for {focused, {domain, hosts}, index} <- [
            {"domain", {"new.acme.test", ""}, 0},
            {"redirect_hosts", {"new.acme.test", "www.new.acme.test"}, 1},
            {"save", {"staging.acme.test", ""}, 2}
          ] do
        view
        |> hosts_form(staging)
        |> render_submit(%{"domain" => domain, "redirect_hosts" => hosts, "focused_field" => focused})

        saved = Registry.get_environment(staging.id)
        assert %{domain: ^domain} = saved
        id = view |> host_control_ids(staging) |> Enum.at(index)

        assert_push_event(view, "js-exec", %{to: to, attr: "data-focus"})
        assert to == "##{id}"
        assert has_element?(view, ~s(##{id}[data-focus]))
      end

      # None of the form's controls had the focus yet
      view
      |> hosts_form(staging)
      |> render_submit(%{"domain" => "other.acme.test", "redirect_hosts" => "", "focused_field" => ""})

      assert Registry.get_environment(staging.id).domain == "other.acme.test"
      refute_push_event(view, "js-exec", %{attr: "data-focus"})
    end

    test "a draft replaced by a save elsewhere is said to be lost, on its row only", %{
      conn: conn,
      production: production,
      staging: staging
    } do
      {:ok, view, _html} = live(conn, "/admin/config/environments")
      notice = ".environment-hosts-notice"
      superuser = Factory.insert(:random_user, role: :superuser)

      typed(view, staging, %{"domain" => "staging.acme.test", "redirect_hosts" => "typed.acme.test"})

      {:ok, staging} =
        Registry.update_environment(staging, %{redirect_hosts: ["www.staging.acme.test"]}, actor: superuser)

      assert has_element?(view, "#environment-#{staging.id} #{notice}", "what you typed here was not saved")
      refute has_element?(view, "#environment-#{production.id} #{notice}")

      # Typing again puts it away
      typed(view, staging, %{
        "domain" => "staging.acme.test",
        "shown_redirect_hosts" => "www.staging.acme.test",
        "redirect_hosts" => "www.staging.acme.test\nmore.acme.test"
      })

      refute has_element?(view, "#environment-#{staging.id} #{notice}")

      # Nothing typed, or only what was saved already (a form recovered on
      # rejoin sends its values unchanged): no notice
      render_change(view, "draft_hosts", %{
        "environment_id" => production.id,
        "shown_domain" => "",
        "shown_redirect_hosts" => "",
        "domain" => " ",
        "redirect_hosts" => ""
      })

      {:ok, _production} = Registry.update_environment(production, %{domain: "acme.test"}, actor: superuser)
      refute has_element?(view, "#environment-#{production.id} #{notice}")
    end

    test "a save from a form that showed other redirect hosts is refused", %{
      conn: conn,
      staging: staging,
      current_user: user
    } do
      Brando.endpoint().subscribe("user:#{user.id}")
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      # Another superuser adds a redirect host after this form was rendered
      Brando.Repo.update_all(
        from(e in Brando.Environments.Environment, where: e.id == ^staging.id),
        [set: [redirect_hosts: ["www.staging.acme.test"]]],
        prefix: "public"
      )

      render_submit(view, "update_domain", %{
        "environment_id" => staging.id,
        "shown_domain" => "staging.acme.test",
        "shown_redirect_hosts" => "",
        "domain" => "new.acme.test",
        "redirect_hosts" => ""
      })

      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error} = toast}
      assert inspect(toast) =~ "Reload the page and try again"

      assert %{domain: "staging.acme.test", redirect_hosts: ["www.staging.acme.test"]} =
               Registry.get_environment(staging.id)

      render_submit(view, "update_domain", %{
        "environment_id" => staging.id,
        "shown_domain" => "staging.acme.test",
        "domain" => "new.acme.test",
        "redirect_hosts" => ""
      })

      assert Registry.get_environment(staging.id).redirect_hosts == ["www.staging.acme.test"]
    end
  end

  # The hosts form's own, or for someone who reads the hosts as text, the
  # domain the text shows: the element holding only the host, without the
  # served-hosts state beside it
  defp shown_domain(view, environment) do
    domain = "#environment-#{environment.id} .environment-hosts > div:first-child dd"

    cond do
      has_element?(view, ~s(#environment-#{environment.id} input[name="shown_domain"])) ->
        view
        |> element(~s(#environment-#{environment.id} input[name="shown_domain"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("value")
        |> List.first()

      has_element?(view, "#{domain}.environment-hosts__none") ->
        ""

      true ->
        view
        |> element("#{domain} .environment-host-status__host, #{domain} .environment-host-name")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()
    end
  end

  defp domain_form_id(view, environment) do
    view
    |> element("#environment-#{environment.id} form[phx-submit=update_domain]")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("id")
    |> List.first()
  end

  test "copying into the live environment has to be ticked", %{conn: conn, site: site, production: production} do
    {:ok, preview} =
      Environments.create_environment(site, %{name: "Preview", key: "preview-copy-live", domain: "p.example.com"},
        creator: :system
      )

    {:ok, view, _html} = live(conn, "/admin/config/environments")

    copies = fn ->
      Brando.Repo.all(from(l in OperationLog, where: l.target_environment_id == ^production.id and l.operation == :copy),
        prefix: "public"
      )
    end

    view
    |> form("#copy-environment-form", operation: %{source_id: preview.id, target_id: production.id})
    |> render_submit()

    assert copies.() == []

    view
    |> form("#copy-environment-form", operation: %{source_id: preview.id, target_id: production.id, replace_live: "true"})
    |> render_submit()

    assert [%OperationLog{operation: :copy}] = copies.()
  end

  test "creates an environment and exposes a queued copy that can be cancelled", %{
    conn: conn,
    site: site,
    production: production
  } do
    {:ok, view, html} = live(conn, "/admin/config/environments")

    assert html =~ "Environments"
    assert has_element?(view, "#environment-#{production.id}", "Production")

    view
    |> form("#create-environment-form",
      environment: %{
        name: "Spring Redesign",
        key: "spring-redesign",
        domain: "spring.example.com"
      }
    )
    |> render_submit()

    preview = Registry.get_environment_by_key(site, "spring-redesign")

    assert preview
    assert has_element?(view, "#environment-#{preview.id}", "Spring Redesign")

    view
    |> form("#copy-environment-form",
      operation: %{
        source_id: production.id,
        target_id: preview.id,
        note: "Release rehearsal"
      }
    )
    |> render_submit()

    assert %OperationLog{note: "Release rehearsal"} =
             Brando.Repo.get_by(
               OperationLog,
               [site_id: site.id, operation: :copy],
               prefix: "public"
             )

    scheduled_at = DateTime.add(DateTime.utc_now(), 3_600, :second)

    job =
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, job} =
                 Environments.schedule_copy(production, preview, scheduled_at, note: "Release rehearsal")

        job
      end)

    view
    |> element("button", "Refresh")
    |> render_click()

    assert [listed_job] = Environments.list_scheduled_operations(site)
    assert listed_job.id == job.id
    assert has_element?(view, "#environment-job-#{job.id}", "Copy Production → Spring Redesign")
    assert has_element?(view, "#environment-job-#{job.id} .badge", "Scheduled")

    assert has_element?(
             view,
             ~s(#environment-job-#{job.id} button[phx-click="cancel_operation"][phx-value-id="#{job.id}"]) <>
               ~s([data-confirm="Cancel this pending environment operation?"][data-confirm-ok="Cancel operation"]) <>
               ~s([data-confirm-cancel="Keep operation"][data-confirm-destructive])
           )

    view
    |> element("#environment-job-#{job.id} button", "Cancel")
    |> render_click()

    # The test suite runs Oban's inline engine, whose cancel callback is a
    # deliberate no-op. Exercise the persistence side in manual mode, then
    # verify that the management screen removes the cancelled operation.
    assert :ok =
             Oban.Testing.with_testing_mode(:manual, fn ->
               Environments.cancel_scheduled_operation(site, job.id)
             end)

    view
    |> element("button", "Refresh")
    |> render_click()

    assert Environments.list_scheduled_operations(site) == []
    refute has_element?(view, "#environment-job-#{job.id}")
  end

  # Scheduled by someone who may no longer promote the site's environments:
  # the open screen's operation log shows it cancelled, and why
  test "shows a scheduled operation cancelled when it was due", %{conn: conn, site: site} do
    {:ok, preview} = Environments.create_environment(site, %{name: "Preview", key: "preview-cancelled"})
    scheduler = Brando.Factory.insert(:random_user, role: :user, name: "Sam Scheduler")

    {:ok, view, _html} = live(conn, "/admin/config/environments")

    job =
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, job} =
          %{site_id: site.id, environment_id: preview.id, creator_id: scheduler.id}
          |> Brando.Worker.EnvironmentSetLive.new()
          |> Oban.insert()

        assert %{cancelled: 1} = Oban.drain_queue(queue: :environment_operations)
        job
      end)

    refute has_element?(view, "#environment-job-#{job.id}")

    [log] =
      Brando.Repo.all(from(l in OperationLog, where: l.site_id == ^site.id and not is_nil(l.cancelled_reason)),
        prefix: "public"
      )

    row = "#environment-log-#{log.id}"
    assert has_element?(view, "#{row} .badge--error")
    assert has_element?(view, "#{row} .environment-log__reason", "Sam Scheduler")
    assert has_element?(view, "#{row} code", "preview-cancelled")
  end

  defmodule RaisingSchemaCloner do
    @behaviour Brando.Environments.SchemaCloner

    @impl true
    def clone_schema(_source_prefix, target_prefix) do
      :ok = Schema.create(target_prefix)
      raise "the clone broke halfway"
    end
  end

  @tag :capture_log
  test "a restore that fails says so, and leaves nothing behind", %{
    conn: conn,
    site: site,
    production: production,
    current_user: user
  } do
    {:ok, preview} = Environments.create_environment(site, %{name: "Preview", key: "preview-restore"})
    assert {:ok, _} = Environments.copy_environment(production, preview)
    put_test_env(:environment_schema_cloner, RaisingSchemaCloner)
    Brando.endpoint().subscribe("user:#{user.id}")

    {:ok, view, _html} = live(conn, "/admin/config/environments")

    view
    |> element("button[phx-click=rollback]:not([phx-value-schema])")
    |> render_click()

    # The restore runs in its own task, which reports back to the page
    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}, 5_000
    assert render(view)
    refute Enum.any?(Registry.list_environments(site), &String.starts_with?(&1.key, "rollback"))

    assert BrandoIntegration.Repo.query!(
             "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'tenant_acme-environment-live_rollback%'"
           ).rows ==
             [[0]]
  end

  # The log names each operation, not its atom (`set_live`, `copy`), and an
  # archive the operation it was saved before
  test "the operation log and the archives name their operations", %{conn: conn, site: site, production: production} do
    {:ok, preview} = Environments.create_environment(site, %{name: "Preview", key: "preview-log"})
    assert {:ok, _} = Environments.copy_environment(production, preview)

    {:ok, view, _html} = live(conn, "/admin/config/environments")

    assert has_element?(view, ".environment-log__operation", "Created")
    assert has_element?(view, ".environment-log__operation", "Copied")
    refute has_element?(view, ".environment-log__operation", ~r/^\s*(copy|create)\s*$/)
    assert has_element?(view, ".environment-archive__meta span", "Saved before a copy")
  end

  # Each one asks first, in the admin's dialog (assets/src/confirm.js); the
  # ones that delete are marked destructive and name what they do
  test "the lifecycle actions ask before acting", %{conn: conn, site: site, production: production} do
    {:ok, preview} = Environments.create_environment(site, %{name: "Preview", key: "preview-confirm"})
    assert {:ok, _} = Environments.copy_environment(production, preview)

    {:ok, view, _html} = live(conn, "/admin/config/environments")
    row = "#environment-#{preview.id}"

    assert has_element?(
             view,
             ~s(#{row} button[phx-click="queue_set_live"][phx-value-id="#{preview.id}"]) <>
               ~s([data-confirm="Archive the current live environment and promote Preview?"]) <>
               ~s|[data-confirm-ok="Set live"]:not([data-confirm-destructive])|
           )

    assert has_element?(
             view,
             ~s(#{row} button[phx-click="delete_environment"][phx-value-id="#{preview.id}"]) <>
               ~s([data-confirm-title="Delete Preview?"][data-confirm-ok="Delete environment"][data-confirm-destructive])
           )

    assert view |> element(~s(#{row} button[phx-click="delete_environment"])) |> render() =~
             "Its complete PostgreSQL schema, form submissions and drafts are deleted with it. This cannot be undone."

    assert has_element?(
             view,
             ~s|button[phx-click="rollback"]:not([phx-value-schema])| <>
               ~s([data-confirm="Restore the newest archive as a new non-live environment?"]) <>
               ~s|[data-confirm-ok="Restore newest"]:not([data-confirm-destructive])|
           )

    assert has_element?(
             view,
             ~s(button[phx-click="prune_archives"][phx-value-keep="3"]) <>
               ~s([data-confirm="Permanently drop all but the three newest archives?"]) <>
               ~s([data-confirm-ok="Prune to three"][data-confirm-destructive])
           )

    assert has_element?(
             view,
             ~s(.environment-archive__meta button[phx-click="rollback"][phx-value-schema]) <>
               ~s([data-confirm="It is restored as a new environment that is not live."]) <>
               ~s|[data-confirm-ok="Restore"]:not([data-confirm-destructive])|
           )
  end

  # The list is re-read when another admin copies or sets live, which adds an
  # archive and prunes. A row keyed by its schema keeps its element when it
  # moves, so a restore held by the confirm dialog restores the archive clicked.
  test "each archive row is keyed by its schema and names it in the dialog",
       %{conn: conn, site: site, production: production} do
    {:ok, preview} = Environments.create_environment(site, %{name: "Preview", key: "preview-archives"})
    assert {:ok, %{archive_schema: first}} = Environments.copy_environment(production, preview)

    {:ok, view, _html} = live(conn, "/admin/config/environments")

    row = "#environment-archive-#{first}"

    assert has_element?(
             view,
             ~s(#{row} button[phx-click="rollback"][phx-value-schema="#{first}"]) <>
               ~s([data-confirm-title="Restore #{first}?"]) <>
               ~s([data-confirm="It is restored as a new environment that is not live."]) <>
               ~s|[data-confirm-ok="Restore"]:not([data-confirm-destructive])|
           )

    assert {:ok, %{archive_schema: second}} = Environments.copy_environment(production, preview)
    refute second == first
    send(view.pid, {:environments_updated, site.id})

    assert has_element?(view, ~s(#{row} button[phx-value-schema="#{first}"]))
    assert has_element?(view, ~s(#environment-archive-#{second} button[phx-value-schema="#{second}"]))
  end

  test "editors cannot invoke environment lifecycle events", %{site: site} do
    editor =
      Brando.Factory.insert(:random_user,
        role: :editor,
        config: %Brando.Users.UserConfig{}
      )

    assert {:ok, _assignment} = Access.grant(editor, site, :editor)

    conn = log_in_user(Phoenix.ConnTest.build_conn(), editor)
    {:ok, view, _html} = live(conn, "/admin/config/environments")

    assert has_element?(view, "#create-environment-form button[disabled]")

    view
    |> form("#create-environment-form",
      environment: %{name: "Forbidden", key: "forbidden"}
    )
    |> render_submit()

    refute Registry.get_environment_by_key(site, "forbidden")
  end

  describe "changing the host an environment answers on takes a recent confirmation" do
    setup %{conn: conn} do
      token = get_session(conn, :user_token)
      at = NaiveDateTime.add(NaiveDateTime.utc_now(), -30 * 60, :second)
      Repo.update_all(from(t in Brando.Users.UserToken, where: t.token == ^token), set: [confirmed_at: at])
      :ok
    end

    for mode <- [:legacy, :groups] do
      test "assigning a domain waits for the password, #{mode} mode", %{conn: conn, site: site} do
        {:ok, staging} = Environments.create_environment(site, %{name: "Staging", key: "staging", live: false})
        groups_mode(unquote(mode))
        {:ok, view, _html} = live(conn, "/admin/config/environments")

        html =
          render_submit(view, "update_domain", %{
            "environment_id" => staging.id,
            "domain" => "moved.acme.test",
            "shown_domain" => ""
          })

        assert html =~ "reauth-modal"
        assert Registry.get_environment(staging.id).domain == staging.domain

        view |> form("#reauth-form", reauth: %{proof: "admin"}) |> render_submit()
        assert Registry.get_environment(staging.id).domain == "moved.acme.test"
      end

      test "creating an environment on a domain waits for the password, #{mode} mode", %{conn: conn, site: site} do
        groups_mode(unquote(mode))
        {:ok, view, _html} = live(conn, "/admin/config/environments")
        attrs = %{"name" => "Claimed", "key" => "claimed", "domain" => "claimed.acme.test"}

        html = render_submit(view, "create_environment", %{"environment" => attrs})
        assert html =~ "reauth-modal"
        refute Registry.get_environment_by_key(site, "claimed")
        refute Cache.get_env_by_domain("claimed.acme.test")

        view |> form("#reauth-form", reauth: %{proof: "admin"}) |> render_submit()
        assert %{domain: "claimed.acme.test"} = Registry.get_environment_by_key(site, "claimed")
      end
    end

    # Answering proves who you are: it takes no grant of its own, or a holder of
    # the create grant alone could never get past the prompt.
    test "the prompt can be answered with the create grant alone", %{
      site: site,
      production: production,
      current_user: owner
    } do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Migration.run()
      creator = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      owner_scope = Scope.site(owner, site, production)

      {:ok, group} =
        Groups.create(owner_scope, %{name: "Environment creators"}, [
          "brando.admin.access",
          "brando.environments.read",
          "brando.environments.create"
        ])

      {:ok, :ok} = Groups.add_member(owner_scope, group.id, creator.id)
      conn = log_in_user(build_conn(), creator)
      token = get_session(conn, :user_token)
      at = NaiveDateTime.add(NaiveDateTime.utc_now(), -30 * 60, :second)
      Repo.update_all(from(t in Brando.Users.UserToken, where: t.token == ^token), set: [confirmed_at: at])
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      html = render_submit(view, "create_environment", %{"environment" => %{"name" => "New", "key" => "new-one"}})
      assert html =~ "reauth-modal"

      view |> form("#reauth-form", reauth: %{proof: "admin"}) |> render_submit()
      assert Registry.get_environment_by_key(site, "new-one")
    end

    defp groups_mode(:legacy), do: :ok

    defp groups_mode(:groups) do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Migration.run()
    end
  end

  describe "served hosts" do
    @describetag :tmp_dir

    setup %{site: site, tmp_dir: tmp_dir} do
      on_exit(&Brando.ServedHostsTestResolver.reset/0)
      put_test_env(Brando.Tenant.ServedHosts, file: Path.join(tmp_dir, "served_hosts"), addresses: ["203.0.113.10"])
      # Before the creates: each starts lookups, and a later answer could miss them
      Brando.ServedHostsTestResolver.answer("www.acme.test", ["203.0.113.10"])
      Brando.ServedHostsTestResolver.answer("away.acme.test", ["198.51.100.7"])

      envs =
        for {key, host} <- [served: "www.acme.test", away: "away.acme.test", missing: "missing.acme.test"], into: %{} do
          {:ok, environment} =
            Environments.create_environment(site, %{name: to_string(key), key: to_string(key), domain: host},
              creator: :system
            )

          {key, environment}
        end

      Brando.Tenant.ServedHosts.check()
      envs
    end

    test "each bound host shows where it stands, and changes without a reload", %{
      conn: conn,
      served: served,
      away: away,
      missing: missing,
      production: production
    } do
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      assert view |> element("#environment-host-status-#{served.id}") |> render() =~ "Served"

      away_status = view |> element("#environment-host-status-#{away.id}") |> render()
      assert away_status =~ "Waiting for DNS"
      assert away_status =~ "198.51.100.7"
      assert away_status =~ "203.0.113.10"

      assert view |> element("#environment-host-status-#{missing.id}") |> render() =~ "Does not resolve"
      refute has_element?(view, "#environment-host-status-#{production.id}")

      Brando.ServedHostsTestResolver.answer("away.acme.test", ["203.0.113.10"])
      Brando.Tenant.ServedHosts.check()

      assert view |> element("#environment-host-status-#{away.id}") |> render() =~ "Served"
    end

    test "a host whose lookup could not read a family names the family and the reason, not that it does not resolve",
         %{conn: conn, site: site} do
      Brando.ServedHostsTestResolver.answer(
        "slow.acme.test",
        {:incomplete, ["203.0.113.10"], [:inet6], %{inet6: :server_failure}}
      )

      Brando.ServedHostsTestResolver.answer("dead.acme.test", {:error, :timeout})

      {:ok, slow} =
        Environments.create_environment(site, %{name: "slow", key: "slow", domain: "slow.acme.test"}, creator: :system)

      {:ok, dead} =
        Environments.create_environment(site, %{name: "dead", key: "dead", domain: "dead.acme.test"}, creator: :system)

      Brando.Tenant.ServedHosts.check()
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      status = view |> element("#environment-host-status-#{slow.id}") |> render()
      assert status =~ "Could not look it up"
      assert status =~ "The IPv6 lookup failed: the name server reported a failure. It will be tried again."
      refute status =~ "Does not resolve"

      assert view |> element("#environment-host-status-#{dead.id}") |> render() =~
               "The IPv4 and IPv6 lookups timed out. It will be tried again."
    end

    # A long domain is clipped in its one-line field: its state line shows it
    # whole. Several redirect hosts share one field, so each line names its own.
    test "the domain's state line names the domain only when its field clips it; a redirect host's always",
         %{conn: conn, served: served} do
      long = "autumn-campaign-landing-pages.acme.test"

      {:ok, served} =
        Registry.update_environment(served, %{redirect_hosts: ["old.acme.test"]}, actor: :system)

      {:ok, view, _html} = live(conn, "/admin/config/environments")
      domain_line = "#environment-#{served.id} form #environment-host-status-#{served.id}"
      redirect_line = "#environment-host-status-#{served.id}-#{Base.url_encode64("old.acme.test", padding: false)}"

      # The field shows the domain: the line under it is the state alone
      assert has_element?(view, domain_line, "Served")
      refute has_element?(view, "#{domain_line} .environment-host-status__host")

      assert has_element?(
               view,
               "#environment-#{served.id} form #{redirect_line} .environment-host-status__host",
               "old.acme.test"
             )

      # A typed domain not saved yet: the line describes the saved one, so names it
      typed(view, served, %{
        "shown_redirect_hosts" => "old.acme.test",
        "domain" => "new.acme.test",
        "redirect_hosts" => "old.acme.test"
      })

      assert field_value(view, served, ~s(input[name="domain"])) == "new.acme.test"
      assert has_element?(view, "#{domain_line} .environment-host-status__host", "www.acme.test")

      {:ok, _served} = Registry.update_environment(served, %{domain: long}, actor: :system)
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      assert has_element?(view, "#{domain_line} .environment-host-status__host", long)
    end

    test "a host stored with capitals or spaces shows its state", %{conn: conn, served: served} do
      Repo.update_all(from(e in Brando.Environments.Environment, where: e.id == ^served.id),
        set: [domain: " WWW.Acme.TEST "]
      )

      Cache.warm()
      Brando.Tenant.ServedHosts.check()

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      assert view |> element("#environment-host-status-#{served.id}") |> render() =~ "Served"
    end

    test "a domain the registry does not count as bound says so instead of checking for ever",
         %{conn: conn, served: served} do
      # Stored before the changeset dropped the trailing dot: no request matches it
      Repo.update_all(from(e in Brando.Environments.Environment, where: e.id == ^served.id),
        set: [domain: "www.acme.test."]
      )

      Cache.warm()
      Brando.Tenant.ServedHosts.check()

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      status = view |> element("#environment-host-status-#{served.id}") |> render()
      assert status =~ "Not served"
      refute status =~ "Checking"
    end

    test "a row reads the bound hosts taken with the status, not the cache when it renders",
         %{conn: conn, production: production, missing: missing} do
      file = Brando.Tenant.ServedHosts.status().file
      # Bound without a check: the status does not know the host yet
      put_test_env(Brando.Tenant.ServedHosts, [])

      Repo.update_all(from(e in Brando.Environments.Environment, where: e.id == ^production.id),
        set: [domain: "late.acme.test"]
      )

      Cache.warm()
      put_test_env(Brando.Tenant.ServedHosts, file: file, addresses: ["203.0.113.10"])

      {:ok, view, _html} = live(conn, "/admin/config/environments")
      assert view |> element("#environment-host-status-#{production.id}") |> render() =~ "Checking"

      # The cache changes with no status yet, and the rows render again
      Cache.clear()

      Repo.update_all(from(e in Brando.Environments.Environment, where: e.id == ^missing.id),
        set: [name: "renamed"]
      )

      render_click(view, "refresh")

      status = view |> element("#environment-host-status-#{production.id}") |> render()
      assert status =~ "Checking"
      refute status =~ "Not served"
    end

    test "a stored value that is no valid host name is not shown as served", %{conn: conn, served: served} do
      put_test_env(Brando.Tenant.ServedHosts,
        file: Brando.Tenant.ServedHosts.status().file,
        admit: :always
      )

      # Stored before the changeset checked it
      Repo.update_all(from(e in Brando.Environments.Environment, where: e.id == ^served.id),
        set: [domain: "www.acme.test:4000"]
      )

      Cache.warm()
      Brando.Tenant.ServedHosts.check()

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      status = view |> element("#environment-host-status-#{served.id}") |> render()
      assert status =~ "Not a full host name"
      refute status =~ "Served"
    end

    test "a single-label host or an address says Brando answers on it but the reverse proxy is not told",
         %{conn: conn, served: served, away: away} do
      {:ok, _} = Registry.update_environment(served, %{domain: "intranet"}, actor: :system)
      {:ok, _} = Registry.update_environment(away, %{domain: "203.0.113.20"}, actor: :system)
      Brando.Tenant.ServedHosts.check()

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      for environment <- [served, away] do
        status = view |> element("#environment-host-status-#{environment.id}") |> render()
        assert status =~ "Not a full host name"
        assert status =~ "Brando answers on it"
        assert status =~ "www.example.com"
        refute status =~ "corrected"
      end
    end

    defp redirect_host_status(view, environment, host) do
      view |> element("#environment-host-status-#{environment.id}-#{Base.url_encode64(host, padding: false)}")
    end

    test "each redirect host shows where it stands under the domain, and changes without a reload", %{
      conn: conn,
      served: served,
      away: away
    } do
      Brando.ServedHostsTestResolver.answer("www2.acme.test", ["203.0.113.10"])
      Brando.ServedHostsTestResolver.answer("old-acme.test", ["198.51.100.7"])
      {:ok, _} = Registry.update_environment(served, %{redirect_hosts: ~w(www2.acme.test old-acme.test)}, actor: :system)
      {:ok, _} = Registry.update_environment(away, %{redirect_hosts: ~w(gone-acme.test)}, actor: :system)
      Brando.Tenant.ServedHosts.check()

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      domain_status = view |> element("#environment-host-status-#{served.id}") |> render()
      assert domain_status =~ "Served"
      refute domain_status =~ "www2.acme.test"

      # Served: the name and the badge, nothing more
      served_line = view |> redirect_host_status(served, "www2.acme.test") |> render()
      assert served_line =~ "www2.acme.test"
      assert served_line =~ "Served"
      refute served_line =~ "environment-host-status__detail"

      waiting = view |> redirect_host_status(served, "old-acme.test") |> render()
      assert waiting =~ "old-acme.test"
      assert waiting =~ "Waiting for DNS"
      assert waiting =~ "Resolves to 198.51.100.7; this server is 203.0.113.10."

      unresolved = view |> redirect_host_status(away, "gone-acme.test") |> render()
      assert unresolved =~ "gone-acme.test"
      assert unresolved =~ "Does not resolve"
      assert unresolved =~ "Point it at 203.0.113.10."

      Brando.ServedHostsTestResolver.answer("old-acme.test", ["203.0.113.10"])
      Brando.Tenant.ServedHosts.check()

      now_served = view |> redirect_host_status(served, "old-acme.test") |> render()
      assert now_served =~ "Served"
      refute now_served =~ "Waiting for DNS"
    end

    test "a redirect host saved on the screen reads Checking at once, then where it stands", %{
      conn: conn,
      served: served
    } do
      Brando.ServedHostsTestResolver.hold("new-acme.test", self())
      {:ok, view, _html} = live(conn, "/admin/config/environments")

      view
      |> element("#environment-#{served.id} form[phx-submit=update_domain]")
      |> render_submit(%{"domain" => "www.acme.test", "redirect_hosts" => "new-acme.test"})

      assert_receive {:looking_up, "new-acme.test", lookup}
      assert view |> redirect_host_status(served, "new-acme.test") |> render() =~ "Checking"

      send(lookup, :answer)
      Brando.Tenant.ServedHosts.settled()

      assert view |> redirect_host_status(served, "new-acme.test") |> render() =~ "Does not resolve"
    end

    test "a redirect host that is no full host name, or the installation's own, says so", %{
      conn: conn,
      served: served
    } do
      {:ok, _} = Registry.update_environment(served, %{redirect_hosts: ~w(intranet)}, actor: :system)

      # Stored before the changeset refused it
      Repo.update_all(from(e in Brando.Environments.Environment, where: e.id == ^served.id),
        set: [redirect_hosts: ["intranet", "localhost"]]
      )

      Cache.warm()
      Brando.Tenant.ServedHosts.check()

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      invalid = view |> redirect_host_status(served, "intranet") |> render()
      assert invalid =~ "Not a full host name"
      assert invalid =~ "Brando answers on it"

      excluded = view |> redirect_host_status(served, "localhost") |> render()
      assert excluded =~ "Not served"
      refute excluded =~ "Checking"
    end

    test "a file that cannot be written is shown", %{conn: conn, tmp_dir: tmp_dir} do
      file = Path.join([tmp_dir, "missing", "served_hosts"])
      put_test_env(Brando.Tenant.ServedHosts, file: file, admit: :always)
      ExUnit.CaptureLog.capture_log(fn -> Brando.Tenant.ServedHosts.check() end)

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      assert view |> element(".environment-served-hosts-error") |> render() =~ file
    end

    test "only a superuser sees why the file could not be written", %{site: site, away: away, tmp_dir: tmp_dir} do
      file = Path.join([tmp_dir, "missing", "served_hosts"])
      put_test_env(Brando.Tenant.ServedHosts, file: file, addresses: ["203.0.113.10"])
      ExUnit.CaptureLog.capture_log(fn -> Brando.Tenant.ServedHosts.check() end)

      {:ok, view, _html} = live(site_admin_conn(site), "/admin/config/environments")

      error = view |> element(".environment-served-hosts-error") |> render()
      assert error =~ "The served hosts file could not be written."
      refute error =~ tmp_dir
      refute error =~ "no such file"

      away_status = view |> element("#environment-host-status-#{away.id}") |> render()
      assert away_status =~ "198.51.100.7"
      assert away_status =~ "203.0.113.10"
    end

    test "a superuser who stops being one while the screen is open no longer sees why the file failed", %{
      site: site,
      production: production,
      tmp_dir: tmp_dir,
      current_user: owner
    } do
      file = Path.join([tmp_dir, "missing", "served_hosts"])
      put_test_env(Brando.Tenant.ServedHosts, file: file, addresses: ["203.0.113.10"])
      ExUnit.CaptureLog.capture_log(fn -> Brando.Tenant.ServedHosts.check() end)
      put_test_env(:authorization_mode, :groups)
      superuser = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      {:ok, _} = Migration.run()

      # Keeps the screen after the Superuser group is gone
      owner_scope = Scope.site(owner, site, production)

      {:ok, group} =
        Groups.create(owner_scope, %{name: "Site readers"}, ["brando.admin.access", "brando.environments.read"])

      {:ok, :ok} = Groups.add_member(owner_scope, group.id, superuser.id)

      {:ok, view, _html} = live(log_in_user(build_conn(), superuser), "/admin/config/environments")
      assert view |> element(".environment-served-hosts-error") |> render() =~ file

      installation = Scope.installation(owner)
      {:ok, installation_groups} = Groups.list(installation)
      for %{id: id} <- installation_groups, id != group.id, do: Groups.remove_member(installation, id, superuser.id)
      send(view.pid, {:authorization_changed, :all})

      error = view |> element(".environment-served-hosts-error") |> render()
      assert error =~ "The served hosts file could not be written."
      refute error =~ tmp_dir
    end

    test "with the feature off, nothing is shown", %{conn: conn, served: served} do
      {:ok, _} = Registry.update_environment(served, %{redirect_hosts: ~w(www2.acme.test)}, actor: :system)
      put_test_env(Brando.Tenant.ServedHosts, [])

      {:ok, view, _html} = live(conn, "/admin/config/environments")

      refute has_element?(view, "#environment-host-status-#{served.id}")
      refute has_element?(view, ".environment-host-status")
      refute has_element?(view, ".environment-served-hosts-error")
    end
  end
end

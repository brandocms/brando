defmodule BrandoAdmin.Sites.DeliverySetupLiveTest do
  # Not async: it registers sites in the tenant cache and sets :media_path,
  # :sites_path and the deploy settings, which are the node's
  use Brando.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Brando.SSG.Builds
  alias Brando.SSG.DeployFiles
  alias Brando.SSG.SSH
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry

  @path "/admin/config/publishing/setup"
  @target "deploy@example.test:/srv/www"

  setup do
    root = Path.join(System.tmp_dir!(), "brando-delivery-setup-live-#{System.unique_integer([:positive])}")
    put_test_env(:tenancy_mode, :multi)

    put_test_env(Brando.Sites.DeployConfig,
      rsync_targets: [@target, "web@static.example.test:/srv/site"],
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
        deploy_config: %{strategy: :rsync, target: @target}
      })

    {:ok, environment} = Registry.create_environment(site, %{name: "Production", key: "production", live: true})

    %{site: Registry.get_site(site.id), environment: environment}
  end

  defp open_as(context, user), do: live(context.conn |> recycle() |> log_in_user(user), @path)

  defp step_state(view, step) do
    [state] = view |> render() |> Floki.parse_document!() |> Floki.attribute("#setup-step-#{step}", "data-state")
    state
  end

  # Among the toasts sent, which arrive in no set order
  defp assert_toast_said(text) do
    receive do
      %Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: message}} ->
        if message =~ text, do: :ok, else: assert_toast_said(text)
    after
      ExUnit.configuration()[:assert_receive_timeout] -> flunk("No toast said #{inspect(text)}")
    end
  end

  describe "who may open it" do
    test "a superuser may, a site's administrator and an editor are sent to Publishing", context do
      {:ok, _view, html} = live(context.conn, @path)
      assert html =~ "delivery-steps"

      for role <- [:admin, :editor] do
        user = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
        {:ok, _} = Brando.Tenant.Access.grant(user, context.site, role)
        assert {:error, {:redirect, %{to: "/admin/config/publishing"}}} = open_as(context, user)
      end
    end

    test "not for a site with dynamic delivery", context do
      {:ok, _site} = Registry.update_site(context.site, %{delivery_mode: :dynamic})
      assert {:error, {:redirect, %{to: "/admin"}}} = live(context.conn, @path)
    end

    # The setup left Publishing: its events are no longer there to run
    test "a site's administrator's setup events on Publishing change nothing", context do
      {:ok, public_key} = SSH.ensure_key(context.site, context.current_user)
      admin = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      {:ok, _} = Brando.Tenant.Access.grant(admin, context.site, :admin)
      {:ok, view, _html} = live(context.conn |> recycle() |> log_in_user(admin), "/admin/config/publishing")

      for {event, params} <- [
            {"save_deploy_config", %{"deploy" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}}},
            {"save_target", %{"target" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}}},
            {"make_deploy_key", %{}},
            {"rotate_deploy_key", %{}},
            {"test_connection", %{}},
            {"accept_host_keys", %{}},
            {"add_keep_path", %{"keep_path" => "x/"}},
            {"remove_keep_path", %{"path" => ".well-known/"}}
          ] do
        render_click(view, event, params)
      end

      assert Process.alive?(view.pid)
      site = Registry.get_site(context.site.id)
      assert %{strategy: :rsync, target: @target} = site.deploy_config
      assert site.deploy_config.keep_paths == [".well-known/", "cgi-bin/"]
      assert {:ok, ^public_key} = SSH.public_key(site)
    end

    # The lowered role ends the view's process (`BrandoAdmin.Authorization`)
    test "a superuser demoted while the screen is open saves nothing", context do
      user = Brando.Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      {:ok, view, _html} = open_as(context, user)
      Brando.Repo.update!(Ecto.Changeset.change(user, role: :admin))
      Process.flag(:trap_exit, true)

      try do
        render_submit(view, "save_target", %{
          "target" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}
        })
      catch
        :exit, _ended -> :ok
      end

      assert Registry.get_site(context.site.id).deploy_config.strategy == :rsync
    end
  end

  describe "with capabilities" do
    setup do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
      :ok
    end

    defp member(context, capabilities),
      do: Brando.SSGSSHFixtures.publishing_member(context.site, context.current_user, capabilities)

    test "someone who may configure opens it; someone who may build and deploy does not", context do
      {:ok, view, _html} = open_as(context, member(context, "brando.publishing.configure"))
      assert has_element?(view, "#delivery-target-form, #setup-step-target")

      publisher = member(context, ["brando.publishing.build", "brando.publishing.deploy"])
      assert {:error, {:redirect, %{to: "/admin/access-denied"}}} = open_as(context, publisher)
    end

    test "a configure grant removed while the screen is open refuses the next save", context do
      scope = Brando.Authorization.Scope.site(context.current_user, context.site)
      user = member(context, [])

      {:ok, group} =
        Brando.Authorization.Groups.create(scope, %{name: "Configure publishing"}, [
          "brando.admin.access",
          "brando.publishing.read",
          "brando.publishing.configure"
        ])

      {:ok, :ok} = Brando.Authorization.Groups.add_member(scope, group.id, user.id)
      {:ok, view, _html} = open_as(context, user)

      {:ok, _group} =
        Brando.Authorization.Groups.update(
          scope,
          group.id,
          %{},
          ["brando.admin.access", "brando.publishing.read"],
          group.lock_version
        )

      Process.flag(:trap_exit, true)

      try do
        render_submit(view, "save_target", %{
          "target" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}
        })
      catch
        :exit, _ended -> :ok
      end

      assert Registry.get_site(context.site.id).deploy_config.strategy == :rsync
    end

    # Deleting what a deploy found takes deploying too
    test "someone who may configure and not deploy cannot delete the rest", context do
      Brando.SSGSSHFixtures.trust_hosts(context.site, ["example.test"])
      Brando.SSGSSHFixtures.review_target(context.site, @target)
      user = member(context, "brando.publishing.configure")

      assert {:error, _refused} = Brando.SSG.TargetReview.delete_unknown(context.site, user, "d", [])
      {:ok, view, _html} = open_as(context, user)
      render_click(view, "delete_unknown_files", %{"digest" => "d"})
      assert Builds.list_builds(context.site) == []
    end
  end

  describe "the target" do
    test "several allowed targets are a choice, and the step folds once saved", context do
      {:ok, view, _html} = live(context.conn, @path)
      assert step_state(view, "target") == "done"
      refute has_element?(view, "#delivery-target-form")

      view |> element("#setup-step-target button[phx-click=open_step]") |> render_click()
      assert has_element?(view, ~s(select[name="target[target]"] option[value="#{@target}"][selected]))
      assert has_element?(view, ~s(select[name="target[target]"] option[value="web@static.example.test:/srv/site"]))

      view
      |> form("#delivery-target-form", target: %{target: "web@static.example.test:/srv/site", port: "2222"})
      |> render_submit()

      assert %{target: "web@static.example.test:/srv/site", port: 2222} = Registry.get_site(context.site.id).deploy_config
      refute has_element?(view, "#delivery-target-form")
    end

    test "one allowed target is filled in, when nothing is saved or it is the one saved", context do
      put_test_env(Brando.Sites.DeployConfig, rsync_targets: ["deploy@example.test:/srv/{site_key}"])
      own = "deploy@example.test:/srv/#{context.site.key}"
      {:ok, _site} = Registry.update_site(context.site, %{deploy_config: %{strategy: nil, target: nil}})

      {:ok, view, _html} = live(context.conn, @path)
      render_change(view, "change_target", %{"target" => %{"strategy" => "rsync"}})
      assert has_element?(view, ~s(input[name="target[target]"][readonly][value="#{own}"]))

      {:ok, _site} =
        Registry.update_site(Registry.get_site(context.site.id), %{deploy_config: %{strategy: :rsync, target: own}})

      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-target button[phx-click=open_step]") |> render_click()
      assert has_element?(view, ~s(input[name="target[target]"][readonly][value="#{own}"]))
    end

    test "a parent entry, or no list with one site, is free text", context do
      put_test_env(Brando.Sites.DeployConfig, rsync_targets: ["deploy@example.test:/srv/"])
      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-target button[phx-click=open_step]") |> render_click()
      assert has_element?(view, ~s|input[name="target[target]"]:not([readonly])|)
      assert has_element?(view, "#delivery-target-form small", "deploy@example.test:/srv/")

      put_test_env(:tenancy_mode, :single)
      put_test_env(Brando.Sites.DeployConfig, [])
      assert Brando.Sites.DeployConfig.target_choice(:rsync, context.site) == :any
    end

    test "a saved target no longer allowed stays, marked, among the allowed ones", context do
      put_test_env(Brando.Sites.DeployConfig, rsync_targets: ["web@static.example.test:/srv/site"])
      {:ok, view, _html} = live(context.conn, @path)

      assert step_state(view, "target") == "current"
      assert has_element?(view, ~s(select[name="target[target]"] option[value="#{@target}"][selected]))
      assert has_element?(view, ~s(select[name="target[target]"] option[value="web@static.example.test:/srv/site"]))

      # The options save, and never change it
      render_submit(view, "save_options", %{"options" => %{"retention_count" => "5"}})
      assert %{target: @target, retention_count: 5} = Registry.get_site(context.site.id).deploy_config

      # A save that names the target is checked, though it names the saved one
      assert {:error, %Ecto.Changeset{}} =
               Builds.update_deploy_config(
                 Registry.get_site(context.site.id),
                 %{strategy: :rsync, target: @target},
                 context.current_user
               )
    end

    test "a save keeps the options and the keep list, also from a tab opened before they changed", context do
      {:ok, view, _html} = live(context.conn, @path)

      {:ok, _site} =
        Registry.update_site(Registry.get_site(context.site.id), %{
          deploy_config: %{cdn_url: "https://www.acme.test", retention_count: 3, keep_paths: ["uploads/"]}
        })

      render_submit(view, "save_target", %{
        "target" => %{"strategy" => "rsync", "target" => "web@static.example.test:/srv/site", "port" => "2200"},
        "options" => %{"cdn_url" => ""}
      })

      config = Registry.get_site(context.site.id).deploy_config

      assert %{target: "web@static.example.test:/srv/site", port: 2200, cdn_url: "https://www.acme.test"} = config
      assert %{retention_count: 3, keep_paths: ["uploads/"]} = config
    end

    test "an rsync target must be a remote destination this site may use", context do
      {:ok, view, _html} = live(context.conn, @path)

      for target <- ["/tmp/local-dest", "--log-file=/tmp/marker.log", "u@-oProxyCommand=true:/srv/www", "x@y.test:/srv"] do
        render_submit(view, "save_target", %{"target" => %{"strategy" => "rsync", "target" => target}})
        assert Registry.get_site(context.site.id).deploy_config.target == @target
      end
    end

    test "serving the build from this installation needs no target", context do
      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-target button[phx-click=open_step]") |> render_click()

      render_change(view, "change_target", %{"target" => %{"strategy" => "local"}})
      refute has_element?(view, ~s(#delivery-target-form [name="target[target]"]))
      assert has_element?(view, "#delivery-target-form .delivery-notice--quiet")

      view |> form("#delivery-target-form", target: %{strategy: "local"}) |> render_submit()
      assert %{strategy: :local, target: nil} = Registry.get_site(context.site.id).deploy_config
      assert has_element?(view, "#delivery-target")
      refute has_element?(view, "#delivery-steps")
    end

    test "is not offered to serve from this installation when it turns that off", context do
      put_test_env(Brando.Sites.DeployConfig, local_delivery: false, rsync_targets: [@target])
      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-target button[phx-click=open_step]") |> render_click()
      refute has_element?(view, ~s(#delivery-target-form option[value="local"]))
    end

    test "a site's own allowed targets count, and a refused one says a superuser sets them under Sites", context do
      Brando.endpoint().subscribe("user:#{context.current_user.id}")
      put_test_env(Brando.Sites.DeployConfig, [])

      {:ok, _site} =
        Registry.update_site_deploy_targets(context.site, %{allowed_s3_targets: ["s3://acme-own"]}, :system)

      {:ok, view, _html} = live(context.conn, @path)

      render_submit(view, "save_target", %{"target" => %{"strategy" => "s3", "target" => "s3://other"}})
      assert_toast_said("A superuser sets the site's allowed deploy targets under Sites")
      assert Registry.get_site(context.site.id).deploy_config.strategy == :rsync

      render_submit(view, "save_target", %{
        "target" => %{"strategy" => "s3", "target" => "s3://acme-own", "allowed_s3_targets" => ["s3://x"]}
      })

      site = Registry.get_site(context.site.id)
      assert site.deploy_config.target == "s3://acme-own"
      assert site.allowed_s3_targets == ["s3://acme-own"]
    end

    test "a site switched to dynamic delivery meanwhile is refused", context do
      {:ok, view, _html} = live(context.conn, @path)
      {:ok, _site} = Registry.update_site(Registry.get_site(context.site.id), %{delivery_mode: :dynamic})

      render_submit(view, "save_target", %{"target" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}})

      assert Registry.get_site(context.site.id).deploy_config.strategy == :rsync
    end

    test "a saved Cloudflare Pages delivery stays when the target is saved as shown", context do
      {:ok, view, _html} = live(context.conn, @path)
      render_submit(view, "save_target", %{"target" => %{"strategy" => "cloudflare_pages"}})
      assert Registry.get_site(context.site.id).deploy_config.strategy == :rsync

      {:ok, _site} = Registry.update_site(context.site, %{deploy_config: %{strategy: :cloudflare_pages}})
      {:ok, view, _html} = live(context.conn, @path)
      view |> form("#delivery-target-form") |> render_submit()
      assert Registry.get_site(context.site.id).deploy_config.strategy == :cloudflare_pages
    end

    # A site set up before tests were kept has no record
    test "saving another target or port leaves a record that no test succeeded; the options do not", context do
      {:ok, _key} = SSH.ensure_key(context.site, context.current_user)
      File.rm!(DeployFiles.path(context.site, :connection))
      {:ok, view, _html} = live(context.conn, @path)

      render_submit(view, "save_options", %{"options" => %{"retention_count" => "5"}})
      assert SSH.connection(Registry.get_site(context.site.id)) == :none

      render_submit(view, "save_target", %{"target" => %{"strategy" => "rsync", "target" => @target, "port" => "2222"}})
      assert SSH.connection(Registry.get_site(context.site.id)) == :untested
    end

    # Its key step says why no key is kept there
    test "a target is saved where the site's deploy files may not be kept", context do
      put_test_env(:sites_path, Path.join(Application.fetch_env!(:brando, :media_path), "sites"))

      assert {:ok, %{deploy_config: %{port: 2200}}} =
               Builds.update_deploy_config(
                 Registry.get_site(context.site.id),
                 %{strategy: :rsync, target: @target, port: 2200},
                 context.current_user
               )
    end
  end

  describe "the rsync target's host is looked up on save, not while typing" do
    # Each test's resolver is its own: answers are kept per resolver and host
    defp put_resolver(answers, opts \\ []) do
      test = self()

      resolver = fn host, family ->
        send(test, {:looked_up, to_string(host), family})

        case Map.get(answers, {to_string(host), family}, {:error, :nxdomain}) do
          :block -> Process.sleep(:infinity)
          answer -> answer
        end
      end

      put_test_env(
        Brando.Sites.DeployConfig,
        [resolver: resolver, rsync_targets: [@target, "web@static.example.test:/srv/site"]] ++ opts
      )
    end

    defp save_target(view, target),
      do: render_submit(view, "save_target", %{"target" => %{"strategy" => "rsync", "target" => target}})

    setup context do
      Brando.endpoint().subscribe("user:#{context.current_user.id}")
      :ok
    end

    test "a change to the form never waits on DNS", context do
      put_resolver(%{{"static.example.test", :inet} => :block, {"static.example.test", :inet6} => :block})
      {:ok, view, _html} = live(context.conn, @path)

      {elapsed, _html} =
        :timer.tc(fn ->
          render_change(view, "change_target", %{
            "target" => %{"strategy" => "rsync", "target" => "web@static.example.test:/srv/site"}
          })
        end)

      assert elapsed < 1_000_000
      refute_received {:looked_up, _host, _family}
    end

    test "a target whose host is this server is refused", context do
      put_resolver(%{{"static.example.test", :inet} => {:ok, [{127, 0, 1, 1}]}})
      {:ok, view, _html} = live(context.conn, @path)

      save_target(view, "web@static.example.test:/srv/site")
      assert_toast_said("must be on another server")
      assert Registry.get_site(context.site.id).deploy_config.target == @target
    end

    test "a host that cannot be looked up is refused, also when it runs out of time", context do
      put_resolver(%{{"static.example.test", :inet} => {:error, :timeout}})
      {:ok, view, _html} = live(context.conn, @path)
      save_target(view, "web@static.example.test:/srv/site")
      assert_toast_said("could not be looked up")

      put_resolver(%{{"static.example.test", :inet6} => :block}, lookup_timeout: 50)
      save_target(view, "web@static.example.test:/srv/site")
      assert_toast_said("could not be looked up")
      assert Registry.get_site(context.site.id).deploy_config.target == @target
    end

    test "saving the options does not wait on the target's host", context do
      put_resolver(%{{"example.test", :inet} => :block, {"example.test", :inet6} => :block})
      {:ok, view, _html} = live(context.conn, @path)

      view |> form("#delivery-options-form", options: %{auto_deploy: "true"}) |> render_submit()
      assert Registry.get_site(context.site.id).deploy_config.auto_deploy
      refute_received {:looked_up, _host, _family}
    end
  end

  describe "the options" do
    test "are saved apart from the target, which they leave as stored", context do
      {:ok, view, _html} = live(context.conn, @path)
      # Another admin saves another target meanwhile
      {:ok, _site} =
        Registry.update_site(Registry.get_site(context.site.id), %{
          deploy_config: %{target: "web@static.example.test:/srv/site", port: 2200}
        })

      view
      |> form("#delivery-options-form",
        options: %{
          htaccess: "true",
          cdn_url: "https://www.acme.test",
          webhook_url: "https://hooks.example.com/published",
          retention_count: "20",
          auto_deploy: "true"
        }
      )
      |> render_submit(%{"options" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}})

      config = Registry.get_site(context.site.id).deploy_config
      assert %{strategy: :rsync, target: "web@static.example.test:/srv/site", port: 2200} = config
      assert %{htaccess: true, cdn_url: "https://www.acme.test", retention_count: 20, auto_deploy: true} = config
      assert config.webhook_url == "https://hooks.example.com/published"
    end

    test "the Apache option is rsync's, and automatic deployment needs a target", context do
      {:ok, view, _html} = live(context.conn, @path)
      assert has_element?(view, ~s(#delivery-options-form input[name="options[htaccess]"][type=checkbox]))
      assert has_element?(view, ~s(#delivery-options-form input[name="options[auto_deploy]"][type=checkbox]))

      {:ok, _site} = Registry.update_site(context.site, %{deploy_config: %{strategy: nil}})
      {:ok, view, _html} = live(context.conn, @path)
      refute has_element?(view, ~s(#delivery-options-form input[name="options[htaccess]"]))
      refute has_element?(view, ~s(#delivery-options-form input[name="options[auto_deploy]"]))
    end

    test "renders nested validation errors without crashing", context do
      {:ok, view, _html} = live(context.conn, @path)

      assert render_submit(view, "save_options", %{
               "options" => %{"webhook_url" => "javascript:alert(1)", "cdn_url" => "nope", "retention_count" => "10"}
             })

      assert Registry.get_site(context.site.id).deploy_config.webhook_url == nil
    end
  end

  describe "SSH access" do
    setup context do
      host_key = Brando.SSGSSHFixtures.host_key()
      test_pid = self()

      put_test_env(:ssg_deploy_runner, fn program, args, _opts ->
        send(test_pid, {:ran, program, args})

        case program do
          "ssh-keyscan" -> {"[example.test]:2222 ssh-ed25519 #{host_key}\n", 0}
          "rsync" -> {"", 0}
        end
      end)

      {:ok, site} = Registry.update_site(context.site, %{deploy_config: %{port: 2222}})
      %{site: site, known_hosts: DeployFiles.path(context.site, :known_hosts)}
    end

    test "make the key, copy it, scan, accept the host key and connect", context do
      {:ok, view, _html} = live(context.conn, @path)
      assert step_state(view, "key") == "current"
      refute has_element?(view, "#delivery-public-key")

      view |> element("#setup-step-key button[phx-click=make_deploy_key]") |> render_click()
      {:ok, public_key} = SSH.public_key(context.site)
      assert has_element?(view, ~s(#delivery-public-key[phx-hook="Brando.CopyText"] input[value="#{public_key}"]))
      refute inspect(:sys.get_state(view.pid).socket.assigns) =~ "PRIVATE KEY"
      assert step_state(view, "host_key") == "current"

      view |> element("#setup-step-host_key button[phx-click=test_connection]") |> render_click()
      render_async(view)
      assert_received {:ran, "ssh-keyscan", ["-T", "10", "-t", "rsa,ecdsa,ed25519", "-p", "2222", "--", "example.test"]}
      assert has_element?(view, "#setup-step-host_key .delivery-keys dd", "SHA256:")

      view |> element("#setup-step-host_key button[phx-click=accept_host_keys][data-confirm]") |> render_click()
      render_async(view)

      assert File.read!(context.known_hosts) =~ "[example.test]:2222 ssh-ed25519 "
      assert_received {:ran, "rsync", ["-e", "ssh -i " <> _, "-an" | _]}
      assert step_state(view, "host_key") == "done"
      assert step_state(view, "connection") == "done"
      assert has_element?(view, "#setup-step-connection [data-testid=dry-run-ok]")
    end

    test "rotating asks first, says the old key stays on the host, and opens the connection again", context do
      {:ok, _key} = SSH.ensure_key(context.site, context.current_user)
      {:ok, view, _html} = live(context.conn, @path)

      assert view
             |> element("#setup-step-key button[phx-click=rotate_deploy_key][data-confirm]")
             |> render() =~ "authorized_keys"
    end

    test "making a key keeps one made since the screen opened", context do
      {:ok, view, _html} = live(context.conn, @path)
      # Another admin makes the key, and installs it on the host
      {:ok, made} = SSH.ensure_key(context.site, context.current_user)

      view |> element("#setup-step-key button[phx-click=make_deploy_key]") |> render_click()
      assert {:ok, ^made} = SSH.public_key(context.site)
      assert has_element?(view, ~s(#delivery-public-key input[value="#{made}"]))
    end

    test "a key that cannot be written says so, on rotate and on save", context do
      Brando.endpoint().subscribe("user:#{context.current_user.id}")
      # No key to read, and nowhere to write one: the deploy directory is a link to nothing
      dir = DeployFiles.dir(context.site)
      File.mkdir_p!(Path.dirname(dir))
      File.ln_s!(Path.join(Path.dirname(dir), "missing/deploy"), dir)

      {:ok, view, _html} = live(context.conn, @path)
      render_submit(view, "save_target", %{"target" => %{"strategy" => "rsync", "target" => @target, "port" => "22"}})
      assert_toast_said("could not be written")

      # A key that cannot be read, and a rotation that cannot replace it
      File.rm!(dir)
      File.mkdir_p!(Path.join(DeployFiles.path(context.site, :key), "taken"))
      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-key button[phx-click=rotate_deploy_key]") |> render_click()
      assert_toast_said("could not be written")
    end

    test "an accept over keys accepted since the scan asks for a new test", context do
      Brando.endpoint().subscribe("user:#{context.current_user.id}")
      {:ok, _key} = SSH.ensure_key(context.site, context.current_user)
      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-host_key button[phx-click=test_connection]") |> render_click()
      render_async(view)

      # Another admin accepts other keys meanwhile
      File.write!(context.known_hosts, "[example.test]:2222 ssh-ed25519 #{Brando.SSGSSHFixtures.other_host_key()}\n")

      view |> element("#setup-step-host_key button[phx-click=accept_host_keys]") |> render_click()
      assert_toast_said("Test the connection again")
    end

    test "a scan with no answer and a key the host refuses each say what to do", context do
      {:ok, _key} = SSH.ensure_key(context.site, context.current_user)
      put_test_env(:ssg_deploy_runner, fn "ssh-keyscan", _args, _opts -> {"", 0} end)
      {:ok, view, _html} = live(context.conn, @path)

      view |> element("#setup-step-host_key button[phx-click=test_connection]") |> render_click()
      render_async(view)
      assert has_element?(view, "#setup-step-host_key [data-testid=connection-result]")
      assert step_state(view, "host_key") == "current"

      DeployFiles.write(
        context.site,
        :known_hosts,
        "[example.test]:2222 ssh-ed25519 #{Brando.SSGSSHFixtures.host_key()}\n"
      )

      put_test_env(:ssg_deploy_runner, fn
        "ssh-keyscan", _args, _opts -> {"[example.test]:2222 ssh-ed25519 #{Brando.SSGSSHFixtures.host_key()}\n", 0}
        "rsync", _args, _opts -> {"deploy@example.test: Permission denied (publickey,password).\r\n", 255}
      end)

      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-connection button[phx-click=test_connection]") |> render_click()
      render_async(view)

      assert step_state(view, "connection") == "current"
      assert view |> element("#setup-step-connection [data-testid=dry-run-failed]") |> render() =~ "authorized_keys"
    end

    # A scan without an answer leaves the stored success
    test "a test again that fails after a success shows its error beside the success", context do
      {:ok, _key} = SSH.ensure_key(context.site, context.current_user)

      DeployFiles.write(
        context.site,
        :known_hosts,
        "[example.test]:2222 ssh-ed25519 #{Brando.SSGSSHFixtures.host_key()}\n"
      )

      assert {:ok, %{dry_run: :ok}} = SSH.test_connection(context.site, context.current_user)
      put_test_env(:ssg_deploy_runner, fn "ssh-keyscan", _args, _opts -> {"", 0} end)

      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-connection button[phx-click=test_connection]") |> render_click()
      render_async(view)

      assert step_state(view, "connection") == "done"
      assert has_element?(view, "#setup-step-connection [data-testid=dry-run-ok]")
      assert has_element?(view, "#setup-step-connection [data-testid=dry-run-failed]")
    end

    test "a scan shown is dropped when a refresh finds another target", context do
      {:ok, _key} = SSH.ensure_key(context.site, context.current_user)
      {:ok, view, _html} = live(context.conn, @path)
      view |> element("#setup-step-host_key button[phx-click=test_connection]") |> render_click()
      render_async(view)
      assert has_element?(view, "#setup-step-host_key .delivery-keys dd", "SHA256:")

      # Another admin saves another host meanwhile
      {:ok, _site} =
        Registry.update_site(Registry.get_site(context.site.id), %{
          deploy_config: %{target: "web@static.example.test:/srv/site"}
        })

      render_submit(view, "save_options", %{"options" => %{"retention_count" => "5"}})
      refute has_element?(view, "#setup-step-host_key .delivery-keys dd")
    end
  end

  describe "files on the target" do
    setup context do
      {:ok, site} = Registry.update_site(context.site, %{deploy_config: %{port: 22}})
      {:ok, _public_key} = SSH.ensure_key(site, context.current_user)
      :ok = DeployFiles.write(site, :known_hosts, Brando.SSGSSHFixtures.keyscan_line("example.test") <> "\n")

      {:ok, listed} = Agent.start_link(fn -> [] end)
      {:ok, failing} = Agent.start_link(fn -> false end)
      test_pid = self()

      # The target holds what `listed` says: a listing names it on rsync's lines
      put_test_env(:ssg_deploy_runner, fn
        "ssh-keyscan", _args, _opts ->
          {Brando.SSGSSHFixtures.keyscan_line("example.test") <> "\n", 0}

        "rsync", args, _opts ->
          send(test_pid, {:rsync, args})

          case Enum.find(args, &String.starts_with?(&1, "--out-format=")) do
            nil ->
              {"", 0}

            "--out-format=" <> format ->
              if Agent.get(failing, & &1) do
                {"rsync: connection unexpectedly closed", 12}
              else
                nonce = format |> String.split(" ") |> hd()
                {Enum.map_join(Agent.get(listed, & &1), &"#{nonce} *deleting  |#{&1}\n"), 0}
              end
          end
      end)

      %{site: site, listed: listed, failing: failing}
    end

    defp ready_build(context) do
      {:ok, build} = Builds.request_build(Registry.get_site(context.site.id), context.environment, [])
      File.mkdir_p!(build.build_path)
      File.write!(Path.join(build.build_path, "index.html"), "built")
      {:ok, ready} = Builds.update(build, %{status: :ready, built_at: DateTime.utc_now()})
      ready
    end

    defp test_connection(view) do
      view |> element("#setup-step-connection button[phx-click=test_connection]") |> render_click()
      render_async(view)
    end

    defp tick(view, names), do: render_change(view, "tick_target_files", %{"keep" => names})

    defp state(context), do: context.site |> DeployFiles.read(:target_state) |> elem(1) |> :erlang.binary_to_term()

    test "review, confirm and deploy", context do
      Agent.update(context.listed, fn _ -> ["old.html", "mine/", "mine/notes.txt", ".well-known/", ".well-known/x"] end)
      {:ok, view, _html} = live(context.conn, @path)
      refute has_element?(view, "#target-files")

      test_connection(view)
      assert step_state(view, "connection") == "done"
      assert has_element?(view, "#target-files[data-kind=review]")
      assert has_element?(view, ~s(#target-files input[value=".well-known/"][checked][disabled]))
      assert has_element?(view, ~s{#target-files input[value="old.html"]:not([checked])})

      tick(view, ["mine/"])

      view
      |> element("#setup-step-review button[phx-click=confirm_target_review][data-confirm]")
      |> render_click()

      assert %{reviewed: true, confirmed: ["old.html"]} = state(context)
      assert "mine/" in Registry.get_site(context.site.id).deploy_config.keep_paths
      assert step_state(view, "review") == "done"
      refute has_element?(view, "#target-files")

      Agent.update(context.listed, fn _ -> [] end)
      build = ready_build(context)
      {:ok, view, _html} = live(context.conn, "/admin/config/publishing")
      view |> element("#ssg-build-#{build.id} button[phx-click=deploy]") |> render_click()

      assert Builds.get_build(build.id).status == :deployed
      assert %{uploaded: ["index.html"], confirmed: []} = state(context)
    end

    test "a review ticks the host's .htaccess to keep", context do
      Agent.update(context.listed, fn _ -> [".htaccess", "old.html"] end)
      {:ok, view, _html} = live(context.conn, @path)

      test_connection(view)
      assert has_element?(view, ~s{#target-files input[value=".htaccess"][checked]:not([disabled])})
      assert has_element?(view, ~s{#target-files input[value="old.html"]:not([checked])})

      view |> element("#setup-step-review button[phx-click=confirm_target_review]") |> render_click()

      assert %{reviewed: true, confirmed: ["old.html"]} = state(context)
      assert ".htaccess" in Registry.get_site(context.site.id).deploy_config.keep_paths
    end

    # The connection works; the listing does not, and is never an empty review
    test "a listing that fails after the connection worked can be run again", context do
      Agent.update(context.failing, fn _ -> true end)
      {:ok, view, _html} = live(context.conn, @path)

      test_connection(view)
      assert step_state(view, "connection") == "done"
      assert step_state(view, "review") == "current"
      assert has_element?(view, "#setup-step-review [data-testid=review-error]")
      refute has_element?(view, "#setup-step-review button[phx-click=confirm_target_review]")

      # Also after the screen is opened again
      {:ok, view, _html} = live(context.conn, @path)
      Agent.update(context.failing, fn _ -> false end)
      Agent.update(context.listed, fn _ -> ["old.html"] end)
      view |> element("#setup-step-review button[phx-click=list_target]") |> render_click()
      render_async(view)

      assert has_element?(view, "#target-files li", "old.html")
    end

    test "unknown files are kept, or deleted by a deploy of the build deployed when it runs", context do
      Brando.SSGSSHFixtures.review_target(context.site, @target)
      first = ready_build(context)
      Agent.update(context.listed, fn _ -> ["stray.html", "logs/", "logs/a.log"] end)
      {:ok, _deployed} = Brando.SSG.Deploy.deploy(first, creator: context.current_user)

      {:ok, view, _html} = live(context.conn, "#{@path}?step=review")
      assert has_element?(view, "#target-files[data-kind=unknown]")
      assert has_element?(view, "#target-files li", "stray.html")

      tick(view, ["logs/"])
      view |> element("#setup-step-review button[phx-click=keep_unknown_files]") |> render_click()
      assert "logs/" in Registry.get_site(context.site.id).deploy_config.keep_paths
      assert has_element?(view, ~s(#target-files input[value="logs/"][checked][disabled]))

      # The job runs inline here: it deploys the deployed build again, which deletes them
      Agent.update(context.listed, fn _ -> [] end)
      flush_rsync()

      view
      |> element("#setup-step-review button[phx-click=delete_unknown_files][data-confirm]")
      |> render_click()

      assert_received {:rsync, ["-e", _ssh, _timeout, "-az", "--delete", "--from0", "--filter=merge " <> _ | _]}
      assert Builds.get_build(first.id).status == :deployed
      assert %{confirmed: [], uploaded: ["index.html"]} = state(context)
      refute has_element?(view, "#target-files")
    end

    test "a Confirm for a listing that is no longer the stored one is refused, and the current one shown", context do
      Agent.update(context.listed, fn _ -> ["old.html"] end)
      {:ok, view, _html} = live(context.conn, @path)
      test_connection(view)
      assert has_element?(view, "#target-files li", "old.html")

      # Another admin's test finds more
      Agent.update(context.listed, fn _ -> ["old.html", "theirs.html"] end)
      {:ok, _found} = Brando.SSG.TargetReview.review(context.site, context.current_user)

      view |> element("#setup-step-review button[phx-click=confirm_target_review]") |> render_click()
      assert %{reviewed: false} = state(context)
      assert has_element?(view, "#target-files li", "theirs.html")
    end

    test "the keep list takes and loses a path", context do
      Brando.SSGSSHFixtures.review_target(context.site, @target)
      {:ok, view, _html} = live(context.conn, "#{@path}?step=review")

      view |> form("#add-keep-path", %{keep_path: "uploads/"}) |> render_submit()
      assert has_element?(view, "#delivery-keep li", "uploads/")

      view
      |> element(~s(#delivery-keep button[phx-click=remove_keep_path][phx-value-path="cgi-bin/"]))
      |> render_click()

      assert Registry.get_site(context.site.id).deploy_config.keep_paths == [".well-known/", "uploads/"]
    end

    defp flush_rsync do
      receive do
        {:rsync, _args} -> flush_rsync()
      after
        0 -> :ok
      end
    end
  end

  # The host may take its time: what changes meanwhile makes the answer old
  describe "a connection test's answer" do
    setup context do
      host_key = Brando.SSGSSHFixtures.host_key()
      test_pid = self()

      put_test_env(:ssg_deploy_runner, fn
        "ssh-keyscan", _args, _opts ->
          send(test_pid, {:scanning, self()})

          receive do
            :answer -> {"[example.test]:2222 ssh-ed25519 #{host_key}\n", 0}
          end

        "rsync", _args, _opts ->
          {"", 0}
      end)

      {:ok, site} = Registry.update_site(context.site, %{deploy_config: %{port: 2222}})
      {:ok, _key} = SSH.ensure_key(site, context.current_user)
      DeployFiles.write(site, :known_hosts, "[example.test]:2222 ssh-ed25519 #{host_key}\n")
      {:ok, view, _html} = live(context.conn, @path)
      %{view: view}
    end

    defp start_test(view) do
      view |> element("#setup-step-connection button[phx-click=test_connection]") |> render_click()
      assert_receive {:scanning, scanner}
      scanner
    end

    defp answer(view, scanner) do
      send(scanner, :answer)
      render_async(view)
    end

    test "is recorded when nothing changed", %{view: view} = context do
      answer(view, start_test(view))
      assert step_state(view, "connection") == "done"
      assert {:connected, _at} = SSH.connection(Registry.get_site(context.site.id))
    end

    test "is dropped after a save elsewhere, and says to test again", %{view: view} = context do
      scanner = start_test(view)
      {:ok, _site} = Registry.update_site(Registry.get_site(context.site.id), %{deploy_config: %{port: 22}})

      answer(view, scanner)
      refute match?({:connected, _at}, SSH.connection(Registry.get_site(context.site.id)))
      refute has_element?(view, "[data-testid=dry-run-ok]")
    end

    test "is dropped after a rotation", %{view: view} = context do
      scanner = start_test(view)
      {:ok, _key} = SSH.rotate_key(context.site, context.current_user)

      answer(view, scanner)
      assert SSH.connection(context.site) == :untested
      assert step_state(view, "connection") == "current"
      assert has_element?(view, "#setup-step-connection [data-testid=dry-run-failed]")
    end
  end

  describe "takes a recent confirmation" do
    setup %{conn: conn} = context do
      token = get_session(conn, :user_token)
      at = NaiveDateTime.add(NaiveDateTime.utc_now(), -30 * 60, :second)

      Brando.Repo.update_all(
        from(t in Brando.Users.UserToken, where: t.token == ^token),
        set: [confirmed_at: at]
      )

      SSH.ensure_key(context.site, context.current_user)
      :ok
    end

    test "to rotate the key", context do
      {:ok, before} = SSH.public_key(context.site)
      {:ok, view, _html} = live(context.conn, @path)

      assert render_click(view, "rotate_deploy_key", %{}) =~ "reauth-modal"
      assert {:ok, ^before} = SSH.public_key(context.site)

      view |> form("#reauth-form", reauth: %{proof: "admin"}) |> render_submit()
      refute SSH.public_key(context.site) == {:ok, before}
    end

    test "to save the target or the options, or accept a host key", context do
      {:ok, view, _html} = live(context.conn, @path)

      for {event, params} <- [
            {"save_target", %{"target" => %{"strategy" => "s3", "target" => "s3://publishing-site/releases"}}},
            {"save_options", %{"options" => %{"retention_count" => "3"}}},
            {"accept_host_keys", %{}}
          ] do
        assert render_click(view, event, params) =~ "reauth-modal"
        render_click(view, "brando:reauth:cancel", %{})
      end

      assert %{strategy: :rsync, retention_count: 10} = Registry.get_site(context.site.id).deploy_config
    end

    test "to confirm a review, delete unknown files or take a path off the keep list", context do
      {:ok, view, _html} = live(context.conn, @path)

      for {event, params} <- [
            {"confirm_target_review", %{"digest" => "d"}},
            {"delete_unknown_files", %{"digest" => "d"}},
            {"remove_keep_path", %{"path" => ".well-known/"}}
          ] do
        assert render_click(view, event, params) =~ "reauth-modal"
        render_click(view, "brando:reauth:cancel", %{})
      end

      assert Registry.get_site(context.site.id).deploy_config.keep_paths == [".well-known/", "cgi-bin/"]
    end
  end
end

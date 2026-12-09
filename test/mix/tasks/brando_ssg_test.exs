defmodule BrandoIntegrationWeb.SSG do
  import Brando.SSG

  urls :pages do
    ["/"]
  end
end

defmodule Mix.Tasks.Brando.SsgTest do
  # Not async: sets Mix.shell/1, the node's :endpoint_module, :otp_app, :media_path and
  # :sites_path, and Phoenix's :serve_endpoints
  use Brando.ConnCase

  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry
  alias Brando.Test.SSGEndpoint

  setup do
    put_test_env(:tenancy_mode, :none)
    Mix.Task.reenable("brando.ssg")
    Mix.Task.reenable("run")

    # The task writes these persistent, as Mix's configuration is
    restore_env_on_exit(:phoenix, :serve_endpoints)
    restore_env_on_exit(Brando.otp_app(), Brando.endpoint())

    root = Path.join(System.tmp_dir!(), "brando-ssg-task-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  test "retains a non-tenant, non-interactive dry-run workflow", %{root: root} do
    output = Path.join(root, "output")
    refute File.exists?(output)

    assert :ok =
             Mix.Tasks.Brando.Ssg.run([
               "--force",
               "--dry-run",
               "--output",
               output
             ])

    refute File.exists?(output)
  end

  test "builds from the endpoint's listener on the port it is configured with, without its watchers",
       %{root: root} do
    restore_env_on_exit(:brando, SSGEndpoint)

    receiver =
      SSGEndpoint.start(fn
        %{path: "/__brando_ssg__/not-found"} -> {404, "<main>not here</main>"}
        _request -> {200, "<main>home</main>"}
      end)

    refute receiver.port == 4000
    # The configuration the task starts the endpoint from, in a project
    config = Application.get_env(:brando, SSGEndpoint)
    Application.put_env(:brando, SSGEndpoint, Keyword.put(config, :watchers, vite: {Brando.Vite, :watch, [root]}))
    put_test_env(:endpoint_module, SSGEndpoint)
    put_test_env(:media_path, Path.join(root, "media"))
    output = Path.join(root, "output")

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    assert :ok = Mix.Tasks.Brando.Ssg.run(["--force", "--no-compile-assets", "--output", output])

    assert_received {:webhook_request, %{path: "/", headers: %{"host" => host}}}
    assert host == "localhost:#{receiver.port}"
    assert File.read!(Path.join(output, "index.html")) =~ "home"
    assert File.read!(Path.join(output, "404.html")) =~ "not here"
    assert File.exists?(Path.join(output, "robots.txt"))
    assert File.exists?(Path.join(output, "_redirects.json"))
    assert Application.get_env(:brando, SSGEndpoint)[:watchers] == []
    assert Application.get_env(:phoenix, :serve_endpoints)
  end

  test "keeps the watchers off when Mix loads the project's application after the task starts", %{root: root} do
    app = :"acme_ssg_#{System.unique_integer([:positive])}"
    endpoint = AcmeWeb.Endpoint
    watchers = [vite: {Brando.Vite, :watch, [root]}]

    # Mix's loadconfig stores config/config.exs before the project's application
    # is loaded, persistent so that loading it keeps the values
    Application.put_env(app, endpoint, [http: [port: 4000], watchers: watchers], persistent: true)

    on_exit(fn ->
      :application.unload(app)
      Application.delete_env(app, endpoint, persistent: true)
    end)

    put_test_env(:otp_app, app)
    put_test_env(:endpoint_module, endpoint)
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    assert :ok = Mix.Tasks.Brando.Ssg.run(["--force", "--dry-run", "--output", Path.join(root, "output")])

    # What compile.all does before the endpoint starts
    :ok =
      :application.load(
        {:application, app,
         [description: ~c"acme", vsn: ~c"0.1.0", modules: [], registered: [], applications: [:kernel, :stdlib]]}
      )

    assert Application.get_env(app, endpoint)[:watchers] == []
    assert Application.get_env(app, endpoint)[:http] == [port: 4000]
  end

  test "keeps the endpoint serving, without watchers, when the configuration step sets them", %{root: root} do
    app = :"acme_ssg_#{System.unique_integer([:positive])}"
    endpoint = AcmeWeb.Endpoint
    on_exit(fn -> Application.delete_env(app, endpoint, persistent: true) end)
    put_test_env(:otp_app, app)
    put_test_env(:endpoint_module, endpoint)

    # What config/runtime.exs may write while app.config runs
    run_task = fn "app.config" = task ->
      send(self(), {:ran, task})
      Application.put_env(:phoenix, :serve_endpoints, false, persistent: true)

      Application.put_env(app, endpoint, [http: [port: 4000], watchers: [vite: {Brando.Vite, :watch, [root]}]],
        persistent: true
      )
    end

    Mix.Tasks.Brando.Ssg.configure(run_task)

    assert_received {:ran, "app.config"}
    assert Application.get_env(:phoenix, :serve_endpoints) == true
    assert Application.get_env(app, endpoint)[:watchers] == []
    assert Application.get_env(app, endpoint)[:http] == [port: 4000]
  end

  test "says what is missing when the endpoint has no HTTP listener", %{root: root} do
    # The test application's endpoint runs with server: false
    put_test_env(:media_path, Path.join(root, "media"))
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    error =
      assert_raise Mix.Error, ~r/BrandoIntegrationWeb.Endpoint has no HTTP listener/, fn ->
        Mix.Tasks.Brando.Ssg.run(["--force", "--no-compile-assets", "--output", Path.join(root, "output")])
      end

    # The task has no flag for another origin
    refute error.message =~ "base_url"
    assert error.message =~ "server: false"
  end

  test "with several sites, writes under the site's own ssg directory by default", %{root: root} do
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:sites_path, Path.join(root, "sites"))
    put_test_env(:media_path, Path.join(root, "media"))
    Cache.clear()
    on_exit(&Cache.clear/0)

    {:ok, site} =
      Registry.create_site(%{
        name: "Acme",
        key: "acme-#{System.unique_integer([:positive])}",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :static
      })

    {:ok, _environment} =
      Registry.create_environment(site, %{name: "Production", key: "production", live: true}, actor: :system)

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    assert :ok = Mix.Tasks.Brando.Ssg.run(["--force", "--dry-run", "--site", site.key])

    expected = Path.join([root, "sites", site.key, "ssg", "manual"])
    assert_received {:mix_shell, :info, ["Output: " <> ^expected]}
  end

  # As it was, persistent: a value from the project's configuration is
  defp restore_env_on_exit(app, key) do
    previous = Application.fetch_env(app, key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value, persistent: true)
        :error -> Application.delete_env(app, key, persistent: true)
      end
    end)
  end
end

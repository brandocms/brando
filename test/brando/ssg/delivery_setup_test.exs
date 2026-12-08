defmodule Brando.SSG.DeliverySetupTest do
  # Not async: sets DeployConfig, :media_path, :sites_path for the node; writes the shared and tenant
  # caches
  use Brando.ConnCase

  import Brando.SSGSSHFixtures, only: [keyscan_line: 1, keyscan_line: 2, other_host_key: 0]

  alias Brando.Sites.DeployConfig
  alias Brando.SSG.Builds
  alias Brando.SSG.DeliverySetup
  alias Brando.SSG.DeployFiles
  alias Brando.SSG.SSH
  alias Brando.SSG.TargetReview
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry

  @target "deploy@example.test:/srv/www"

  setup do
    root = Path.join(System.tmp_dir!(), "brando-delivery-setup-#{System.unique_integer([:positive])}")
    put_test_env(:tenancy_mode, :multi)
    put_test_env(:authorization_mode, :legacy)
    put_test_env(DeployConfig, rsync_targets: [@target], s3_targets: ["s3://acme-www"])
    put_test_env(:sites_path, Path.join(root, "sites"))
    put_test_env(:media_path, Path.join(root, "media"))
    Cache.clear()

    on_exit(fn ->
      File.rm_rf(root)
      Cache.clear()
    end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Acme",
        key: "acme-#{System.unique_integer([:positive])}",
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :static,
        deploy_config: %{strategy: :rsync, target: @target, port: 2222}
      })

    %{site: Registry.get_site(site.id), superuser: Brando.Factory.insert(:random_user, role: :superuser)}
  end

  defp runner(scan, rsync \\ {"", 0}) do
    fn
      "ssh-keyscan", _args, _opts -> {scan, 0}
      "rsync", _args, _opts -> rsync
    end
  end

  defp states(site), do: site |> DeliverySetup.status() |> Map.fetch!(:steps)

  defp done(site), do: DeliverySetup.status(site).done

  defp reviewed(site) do
    keys = site |> SSH.accepted_keys(@target, 2222) |> Enum.map(&{&1.type, &1.data}) |> Enum.sort()
    state = %{target: @target, port: 2222, host_keys: keys, reviewed: true, uploaded: [], confirmed: [], found: nil}
    :ok = DeployFiles.write(site, :target_state, :erlang.term_to_binary(state))
  end

  test "each step is done in turn, and the first not done is the one to take", c do
    assert states(c.site) == [target: :done, key: :current, host_key: :waiting, connection: :waiting, review: :waiting]

    {:ok, _key} = SSH.ensure_key(c.site, c.superuser)
    assert %{next: :host_key, done: 2} = DeliverySetup.status(c.site)

    {:ok, test} = SSH.test_connection(c.site, c.superuser, runner: runner(keyscan_line("[example.test]:2222")))
    :ok = SSH.accept_host_keys(c.site, c.superuser, test)
    assert %{next: :connection, done: 3} = DeliverySetup.status(c.site)

    {:ok, %{dry_run: :ok}} =
      SSH.test_connection(c.site, c.superuser, runner: runner(keyscan_line("[example.test]:2222")))

    assert %{next: :review, done: 4} = DeliverySetup.status(c.site)

    reviewed(c.site)
    assert %{next: nil, done: 5} = status = DeliverySetup.status(c.site)
    assert DeliverySetup.set_up?(status)
  end

  test "a target the site may no longer use opens the first step again", c do
    put_test_env(DeployConfig, rsync_targets: ["deploy@example.test:/srv/other"])
    assert [{:target, :current} | _rest] = states(c.site)
  end

  describe "with every step done" do
    setup c do
      {:ok, _key} = SSH.ensure_key(c.site, c.superuser)
      {:ok, test} = SSH.test_connection(c.site, c.superuser, runner: runner(keyscan_line("[example.test]:2222")))
      :ok = SSH.accept_host_keys(c.site, c.superuser, test)

      {:ok, %{dry_run: :ok}} =
        SSH.test_connection(c.site, c.superuser, runner: runner(keyscan_line("[example.test]:2222")))

      reviewed(c.site)
      assert done(c.site) == 5
      :ok
    end

    # Steps are judged one by one
    test "a rotated key opens the connection while the review stays done", c do
      {:ok, _key} = SSH.rotate_key(c.site, c.superuser)

      assert states(c.site) == [
               target: :done,
               key: :done,
               host_key: :done,
               connection: :current,
               review: :done
             ]
    end

    test "another port opens the host key and everything after it", c do
      {:ok, site} = Registry.update_site(c.site, %{deploy_config: %{port: 22}})
      assert %{next: :host_key, done: 2} = DeliverySetup.status(site)
    end

    test "a failed test opens the connection", c do
      {:ok, _test} =
        SSH.test_connection(c.site, c.superuser,
          runner: runner(keyscan_line("[example.test]:2222"), {"Permission denied (publickey).", 255})
        )

      assert %{next: :connection} = DeliverySetup.status(c.site)
    end

    test "a test that finds other host keys opens the host key, on every screen until they are accepted", c do
      other = keyscan_line("[example.test]:2222", other_host_key())
      {:ok, %{host_key_state: :changed}} = SSH.test_connection(c.site, c.superuser, runner: runner(other))

      assert %{next: :host_key} = DeliverySetup.status(Registry.get_site(c.site.id))
    end
  end

  # Set up before tests were kept: no record, a reviewed target
  test "a reviewed target with no record of a test counts as connected, until the key changes", c do
    {:ok, _key} = SSH.ensure_key(c.site, c.superuser)
    :ok = DeployFiles.write(c.site, :known_hosts, keyscan_line("[example.test]:2222") <> "\n")
    reviewed(c.site)
    File.rm!(DeployFiles.path(c.site, :connection))

    assert %{next: nil, done: 5} = DeliverySetup.status(c.site)
    assert SSH.connection(c.site) == :none

    {:ok, _key} = SSH.rotate_key(c.site, c.superuser)
    assert %{next: :connection, done: 4} = DeliverySetup.status(c.site)
  end

  # Readers get the progress without the target: no host, path or name
  test "it names no target, host or path, and counts what a deploy found", c do
    {:ok, _key} = SSH.ensure_key(c.site, c.superuser)
    :ok = DeployFiles.write(c.site, :known_hosts, keyscan_line("[example.test]:2222") <> "\n")
    keys = c.site |> SSH.accepted_keys(@target, 2222) |> Enum.map(&{&1.type, &1.data})

    state = %{
      target: @target,
      port: 2222,
      host_keys: keys,
      reviewed: true,
      uploaded: ["index.html"],
      confirmed: [],
      found: %{paths: ["secret-file.html", "logs/", "logs/a.log", ".well-known/x"], digest: "d"}
    }

    :ok = DeployFiles.write(c.site, :target_state, :erlang.term_to_binary(state))
    status = DeliverySetup.status(c.site)

    # .well-known/ is on the keep list
    assert status.unknown == 2
    refute inspect(status) =~ "example.test"
    refute inspect(status) =~ "secret-file"
    assert TargetReview.summary(c.site) == %{reviewed: true, unknown: 2}
  end

  test "other strategies have no steps, and are set up with an allowed target", c do
    {:ok, s3} = Registry.update_site(c.site, %{deploy_config: %{strategy: :s3, target: "s3://acme-www"}})
    assert %{strategy: :s3, steps: [], next: nil} = DeliverySetup.status(s3)

    put_test_env(DeployConfig, s3_targets: [])
    assert %{next: :target} = DeliverySetup.status(s3)

    {:ok, none} = Registry.update_site(s3, %{deploy_config: %{strategy: nil}})
    assert %{next: :strategy} = DeliverySetup.status(none)

    put_test_env(DeployConfig, local_delivery: true)
    {:ok, local} = Registry.update_site(none, %{deploy_config: %{strategy: :local}})
    assert %{next: nil} = DeliverySetup.status(local)

    put_test_env(DeployConfig, local_delivery: false)
    assert %{next: :unavailable} = DeliverySetup.status(local)

    assert %{next: :unavailable} =
             DeliverySetup.status(%{local | deploy_config: %{local.deploy_config | strategy: :cloudflare_pages}})
  end

  describe "the public URL" do
    setup c do
      {:ok, _environment} =
        Registry.create_environment(c.site, %{name: "Production", key: "production", live: true, domain: "www.acme.test"},
          actor: :system
        )

      %{site: Registry.get_site(c.site.id), base: URI.parse("http://admin.example.test:4000")}
    end

    # The admin's scheme and port only for a site this installation serves
    test "is the one saved with the build, else the live environment's domain", c do
      build = %Brando.SSG.Build{deploy_config: %{"cdn_url" => "https://cdn.acme.test"}}
      assert Builds.public_url(build, c.site, c.base) == "https://cdn.acme.test"

      for config <- [%{"cdn_url" => nil, "strategy" => "rsync"}, %{"cdn_url" => "", "strategy" => "s3"}] do
        assert Builds.public_url(%Brando.SSG.Build{deploy_config: config}, c.site, c.base) == "https://www.acme.test/"
      end

      local = %Brando.SSG.Build{deploy_config: %{"strategy" => "local"}}
      assert Builds.public_url(local, c.site, c.base) == "http://www.acme.test:4000/"
    end

    test "is none without either", c do
      site = %{c.site | environments: Enum.map(c.site.environments, &%{&1 | domain: nil})}
      assert Builds.public_url(%Brando.SSG.Build{deploy_config: %{}}, site, c.base) == nil
    end
  end
end

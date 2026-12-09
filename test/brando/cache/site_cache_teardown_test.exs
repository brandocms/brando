defmodule Brando.Cache.SiteCacheTeardownTest do
  # What a test's end does to the node's copy of the site caches, and what a
  # process no test owns reads in a synchronous test.
  # Not async: puts sentinels in the node's copy of the site caches, and is
  # the fallback cache owner of every process (`Brando.ConnCase`)
  use ExUnit.Case, async: false

  import Brando.Test.Support, only: [preserve_cache: 1, put_test_env: 2]

  alias Brando.Cache
  alias Brando.Factory
  alias Brando.Test.ScopedEnv

  @sentinel %{"sentinel" => true}

  # The node's copy of `key` before the test, put back after it. Registered
  # before the sandbox, so its `on_exit` runs after the test's caches are
  # released and its sandbox rolled back: `expected` is what the node's
  # copy must hold then.
  defp node_copy(key, value) do
    {:ok, before} = Cachex.get(:cache, key)
    put_node_copy(key, value)

    on_exit(fn ->
      try do
        assert Cachex.get(:cache, key) == {:ok, value}
      after
        put_node_copy(key, before)
      end
    end)
  end

  defp put_node_copy(key, nil), do: Cachex.del(:cache, key)
  defp put_node_copy(key, value), do: Cachex.put(:cache, key, value)

  defp owned_keys(owner) do
    {:ok, keys} = Cachex.keys(:cache)
    for {ScopedEnv, ^owner, key} <- keys, do: key
  end

  describe "preserve_cache/1 at teardown" do
    # As an async test's: no process outside its `$callers` has its caches,
    # its `on_exit` callbacks included
    setup tags do
      node_copy(:globals, @sentinel)
      Brando.ConnCase.setup_sandbox(%{tags | async: true})
    end

    test "restores an empty copy of the test's own, and leaves the node's" do
      preserve_cache(:globals)
      Cache.put(:globals, %{"en" => %{}}, :infinite)
      assert Cache.get(:globals) == %{"en" => %{}}
    end

    test "restores a filled copy of the test's own, and leaves the node's" do
      Cache.Globals.set()
      refute Cache.get(:globals) == @sentinel
      preserve_cache(:globals)
      Cache.put(:globals, %{"en" => %{}}, :infinite)
    end
  end

  describe "a process no test owns, in a synchronous test" do
    setup tags do
      node_copy(:navigation, tags.node_copy)
      Brando.ConnCase.setup_sandbox(tags)
      %{user: Factory.insert(:random_user)}
    end

    defp unowned_read(path) do
      caller = self()
      spawn(fn -> send(caller, {:menu, Cache.Navigation.get(path)}) end)
      assert_receive {:menu, menu}
      menu
    end

    defp create_menu(user) do
      {:ok, _} =
        Brando.Navigation.create_menu(%{status: :published, title: "Menu", key: "mine", language: "en", items: []}, user)
    end

    @tag node_copy: %{"theirs" => %{"en" => %{key: "theirs"}}}
    test "reads the test's menu over a warm copy of the node's", %{user: user} do
      assert unowned_read("theirs.en") == nil
      create_menu(user)
      assert %{key: "mine"} = unowned_read("mine.en")
    end

    @tag node_copy: nil
    test "fills the test's copy, not the node's, from the test's rows", %{user: user} do
      create_menu(user)
      Cache.del(:navigation)
      assert %{key: "mine"} = unowned_read("mine.en")
    end
  end

  describe "the end of a test" do
    # The owners raise, as a failed test does
    @describetag :capture_log

    defp own_and_write(writes) do
      caller = self()

      spawn(fn ->
        :ok = ScopedEnv.own_cache()
        :ok = ScopedEnv.put(:tenancy_mode, :multi)
        writes.()
        ScopedEnv.delete(self(), :tenancy_mode)
        send(caller, {:written, self()})
        raise "the test failed"
      end)
    end

    test "removes the test's values, generations and freshness records under every prefix, and only those" do
      put_test_env(:tenancy_mode, :multi)
      node_keys = [:globals, {:tenant, "tenant_release-a_production", :globals}]
      for key <- node_keys, do: node_copy(key, @sentinel)

      write = fn ->
        for prefix <- [nil, "tenant_release-a_production", "tenant_release-b_production"] do
          Brando.Tenant.with_prefix(prefix, fn ->
            Cache.put(:globals, %{"en" => %{}}, :infinite)
            Cache.put({Cache, :generation, :globals}, 1, :infinite)
            Brando.Cache.Freshness.known({:site_cache, :globals}, "token")
          end)
        end
      end

      failed = own_and_write(write)
      other = own_and_write(write)
      assert_receive {:written, ^failed}
      assert_receive {:written, ^other}

      assert length(owned_keys(failed)) == 9
      :ok = ScopedEnv.release_cache(failed)

      assert owned_keys(failed) == []
      assert length(owned_keys(other)) == 9
      for key <- node_keys, do: assert(Cachex.get(:cache, key) == {:ok, @sentinel})

      :ok = ScopedEnv.release_cache(other)
      assert owned_keys(other) == []
    end
  end

  describe "the key a site cache is stored under, in a site's build" do
    test "is the site's key, with no call into Brando.Test" do
      # This build keys each test's copy apart; a site's has the switch off
      put_test_env(:scoped_test_env, false)
      put_test_env(:tenancy_mode, :multi)
      source = File.read!("lib/brando/cache/site_key.ex")
      source = String.replace(source, "defmodule Brando.Cache.SiteKey do", "defmodule Brando.Cache.SiteKeyOfASite do")
      [{module, beam}] = Code.compile_string(source)

      on_exit(fn ->
        :code.purge(module)
        :code.delete(module)
      end)

      assert module.of(:globals) == :globals

      assert Brando.Tenant.with_prefix("tenant_acme_production", fn -> module.of(:globals) end) ==
               {:tenant, "tenant_acme_production", :globals}

      {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])
      assert [] == for({called, _, _} <- imports, String.starts_with?(inspect(called), "Brando.Test"), do: called)
    end
  end
end

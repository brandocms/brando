defmodule Brando.TenantCacheKeyTest do
  # Not async: writes the shared cache
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Cache.Query
  alias Brando.Tenant
  alias Brando.Test.ScopedEnv

  @prefixes ~w(tenant_cache-a_production tenant_cache-a_preview tenant_cache-b_production)

  setup do
    previous_identity = Cachex.get(:cache, :identity)
    put_test_env(:tenancy_mode, :multi)
    cleanup_tenant_entries()

    on_exit(fn ->
      Tenant.put_prefix(nil)
      cleanup_tenant_entries()
      restore_cache_entry(:cache, :identity, previous_identity)
    end)

    :ok
  end

  test "application cache entries are isolated by the complete tenant prefix" do
    Tenant.put_prefix("tenant_cache-a_production")
    assert {:ok, true} = Brando.Cache.put(:navigation, %{site: "a"}, :infinite)

    Tenant.put_prefix("tenant_cache-b_production")
    assert Brando.Cache.get(:navigation) == nil
    assert {:ok, true} = Brando.Cache.put(:navigation, %{site: "b"}, :infinite)

    Tenant.put_prefix("tenant_cache-a_production")
    assert Brando.Cache.get(:navigation) == %{site: "a"}

    # The test's own copy (Brando.Test.ScopedEnv) of each site's
    assert {:ok, keys} = Cachex.keys(:cache)
    assert {ScopedEnv, self(), {:tenant, "tenant_cache-a_production", :navigation}} in keys
    assert {ScopedEnv, self(), {:tenant, "tenant_cache-b_production", :navigation}} in keys
  end

  test "query cache misses and hits independently for each environment" do
    query_key = {:list, "pages", %{status: :published}}

    Tenant.put_prefix("tenant_cache-a_production")
    assert {:miss, cache_key_a, _ttl} = Query.try_cache(query_key, true)
    assert {:ok, true} = Query.put(cache_key_a, [:site_a], :timer.minutes(1))
    assert {:hit, [:site_a]} = Query.try_cache(query_key, true)

    Tenant.put_prefix("tenant_cache-a_preview")
    assert {:miss, cache_key_preview, _ttl} = Query.try_cache(query_key, true)
    refute cache_key_a == cache_key_preview

    Tenant.put_prefix("tenant_cache-b_production")
    assert {:miss, cache_key_b, _ttl} = Query.try_cache(query_key, true)
    refute cache_key_a == cache_key_b
  end

  test "tenancy mode none preserves legacy cache keys" do
    put_test_env(:tenancy_mode, :none)
    Tenant.put_prefix(nil)

    assert {:ok, true} = Brando.Cache.put(:identity, %{name: "Legacy"}, :infinite)
    assert {:ok, %{name: "Legacy"}} = Cachex.get(:cache, {ScopedEnv, self(), :identity})
    assert {:list, "pages", _hash} = Query.hash_query({:list, "pages", %{}})
  end

  test "query keys hash as Erlang terms, tuples included" do
    put_test_env(:tenancy_mode, :none)
    Tenant.put_prefix(nil)

    key = {:list, "pages", %{order: [{:asc, :sequence}], cache: {:ttl, 60_000}, filter: %{status: :published}}}
    reordered = {:list, "pages", %{filter: %{status: :published}, cache: {:ttl, 60_000}, order: [{:asc, :sequence}]}}

    assert {:list, "pages", hash} = Query.hash_query(key)
    assert Query.hash_query(reordered) == {:list, "pages", hash}

    refute Query.hash_query({:list, "pages", %{order: [{:desc, :sequence}]}}) ==
             Query.hash_query({:list, "pages", %{order: [{:asc, :sequence}]}})

    refute Query.hash_query({:list, "pages", %{order: [[:asc, :sequence]]}}) ==
             Query.hash_query({:list, "pages", %{order: [{:asc, :sequence}]}})
  end

  defp cleanup_tenant_entries do
    Enum.each([:cache, :query], fn cache ->
      {:ok, keys} = Cachex.keys(cache)

      keys
      |> Enum.filter(&tenant_test_key?/1)
      |> Enum.each(&Cachex.del(cache, &1))
    end)
  end

  defp tenant_test_key?({:tenant, prefix, _key}), do: prefix in @prefixes
  defp tenant_test_key?(_key), do: false

  defp restore_cache_entry(cache, key, {:ok, nil}), do: Cachex.del(cache, key)
  defp restore_cache_entry(cache, key, {:ok, value}), do: Cachex.put(cache, key, value)
end

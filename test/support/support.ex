defmodule Brando.Test.Support do
  @moduledoc false
  import ExUnit.Assertions

  alias Brando.Cache

  def assert_attr(target, attr, value) do
    assert Floki.attribute(target, attr) == value
    target
  end

  @doc """
  A conn on the endpoint's host, where the admin and MCP answer with
  `tenancy_mode: :multi` (`BrandoAdmin.AdminHost`). `Phoenix.ConnTest.build_conn/0`
  is on `www.example.com`, which serves neither there.
  """
  def admin_conn, do: %{Phoenix.ConnTest.build_conn() | host: BrandoAdmin.AdminHost.endpoint_host()}

  @doc """
  Puts `user` in a new group in `scope` that grants `keys`, made and joined
  through `Brando.Authorization.Groups` as the admin does it. Returns the
  group.
  """
  def join_group!(scope, user, keys, name \\ "Group #{System.unique_integer([:positive])}") do
    {:ok, group} = Brando.Authorization.Groups.create(scope, %{name: name}, keys)
    {:ok, :ok} = Brando.Authorization.Groups.add_member(scope, group.id, user.id)
    group
  end

  @doc """
  Skips tenant migrations and uses `Brando.TenantCloners` to copy tables
  inside the sandbox. These settings are node-wide until the test exits,
  so the test must run synchronously.
  """
  def stub_tenant_migrations_and_cloning do
    put_test_env(:tenant_migrator, Brando.Test.NoTenantMigrations)
    put_test_env(:tenant_structure_cloner, Brando.TenantCloners)
    put_test_env(:environment_schema_cloner, Brando.TenantCloners)
  end

  @doc """
  A new environment of `site` keyed `key`, with its schema: every table of
  `public` that is not shared, copied with its rows
  (`Brando.TenantCloners.clone_schema/2`), or empty with `rows: false`. Other
  `attrs` go to `Brando.Tenant.Registry.create_environment/2` over its name,
  `key`, and `live` for "production". Rolled back with the test's
  transaction.
  """
  def tenant_environment!(site, key, attrs \\ []) do
    {rows?, attrs} = Keyword.pop(attrs, :rows, true)
    attrs = Map.merge(%{name: key, key: key, live: key == "production"}, Map.new(attrs))
    {:ok, environment} = Brando.Tenant.Registry.create_environment(site, attrs)
    prefix = Brando.Tenant.prefix(site, environment)

    if rows? do
      :ok = Brando.TenantCloners.clone_schema("public", prefix)
    else
      :ok = Brando.Environments.Schema.create(prefix)
      :ok = Brando.TenantCloners.clone_structure("public", prefix)
    end

    environment
  end

  @doc """
  Creates the schema `prefix` with an empty copy of every table of `public`
  that is not shared. Rolled back with the test's transaction.
  """
  def tenant_tables!(prefix) do
    :ok = Brando.Environments.Schema.create(prefix)
    :ok = Brando.TenantCloners.clone_structure("public", prefix)
  end

  @doc "Puts `user` in the installation's Superuser group, without its role. Returns `user`."
  def join_superusers(user) do
    import Ecto.Query, only: [from: 2]
    alias Brando.Authorization.{Group, Membership}

    group = Brando.Repo.repo().one!(from(g in Group, where: g.preset == :superuser and g.scope_kind == :installation))
    Brando.Repo.repo().insert_all(Membership, [%{user_id: user.id, group_id: group.id, inserted_at: DateTime.utc_now()}])
    user
  end

  @doc """
  A new user with the role `:user`, in a new group in `scope` that grants
  `keys` (`join_group!/4`). Returns `{user, group}`.
  """
  def group_member!(scope, keys) do
    user = Brando.Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    {user, join_group!(scope, user, keys)}
  end

  @doc """
  Sets `key` for one test and restores it properly afterwards.

  The keys in `Brando.Test.ScopedEnv.keys/0` are set for this test and the
  Tasks, LiveViews and channels it starts (`Brando.Test.ScopedEnv`), so a
  module that sets only those can be `async: true`. A GenServer it starts
  does not see them. Every other key goes into the application
  environment, `Application.put_env(:brando, key, value)`, which every test
  running at the time reads: a module that sets one stays synchronous.

  `nil` stands for an absent key only where the read has no default: a read
  with a default (`Brando.RuntimeConfig.get_or/2`) returns the test's `nil`,
  as `Application.get_env/3` returns a stored one.

  `global: true` sets one of them in the application environment as well,
  for a test of a GenServer or a process in the application's supervision
  tree (cluster cache sync, the assistant's runs), which does not carry the
  test in its `$callers`. Such a module stays synchronous too.

  "Properly" is the whole reason this exists. The obvious restore —

      original = Application.get_env(:brando, key)
      on_exit(fn -> Application.put_env(:brando, key, original) end)

  — stores `nil` when the key was absent, and `nil` is **not** absent:
  `Application.get_env(:brando, key, [])` returns the stored `nil` in preference
  to its own default, so the next caller does `Keyword.get(nil, …)` and gets a
  `FunctionClauseError` instead of the behaviour it configured for. It leaks
  across files, so it surfaces as one test breaking another — which is how it
  was found, at the cost of a cross-file flake.

  `fetch_env/2` distinguishes "absent" from "present and nil", and `delete_env/2`
  is what restores the former.

  `Brando.Sites.DeployConfig` and `Brando.Tenant.ServedHosts` keep the test
  resolver from config/test.exs unless `value` names its own: a host is then
  never looked up in the machine's DNS, which answers differently from one
  machine to the next (a development resolver that sends every `.test` name to 127.0.0.1 makes
  `example.test` this server).
  """
  def put_test_env(key, value, opts \\ [])

  def put_test_env(key, value, _opts)
      when key in [Brando.Sites.DeployConfig, Brando.Tenant.ServedHosts] and is_list(value) do
    case Application.get_env(:brando, key, [])[:resolver] do
      nil -> put_global_env(key, value)
      resolver -> put_global_env(key, Keyword.put_new(value, :resolver, resolver))
    end
  end

  def put_test_env(key, value, opts) do
    cond do
      key not in Brando.Test.ScopedEnv.keys() ->
        put_global_env(key, value)

      Keyword.get(opts, :global, false) ->
        put_scoped_env(key, value)
        put_global_env(key, value)

      true ->
        put_scoped_env(key, value)
    end
  end

  # Seen by this test and what it starts, not the tests beside it, which may
  # then run at the same time (`Brando.Test.ScopedEnv`)
  defp put_scoped_env(key, value) do
    owner = self()
    :ok = Brando.Test.ScopedEnv.put(key, value)
    ExUnit.Callbacks.on_exit(fn -> Brando.Test.ScopedEnv.delete(owner, key) end)
  end

  defp put_global_env(key, value) do
    original = Application.fetch_env(:brando, key)
    Application.put_env(:brando, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      case original do
        {:ok, previous} -> Application.put_env(:brando, key, previous)
        :error -> Application.delete_env(:brando, key)
      end
    end)
  end

  @doc """
  Puts the `Brando.Cache` entries under `keys` back as they were when the test
  exits, or removes them if they were empty.

  The cache outlives the test's database sandbox. Without this, a value a test
  writes (directly, or through a context function that refreshes the cache)
  is read by whichever test runs next. Call it in `setup`, before the test
  writes: `preserve_cache([:identity, :seo])`. The `TestCacheRestore` Credo
  check accepts it as the restore.

  A test with a sandbox has its own copy of the site caches (identity, SEO,
  globals, navigation, palettes; `Brando.Test.ScopedEnv.own_cache/0`), which
  goes when it ends: their keys are restored in that copy, never in the
  node's.
  """
  def preserve_cache(keys) do
    test = self()
    Enum.each(List.wrap(keys), &preserve_cache_key(test, &1))
  end

  defp preserve_cache_key(test, key) do
    cached = Cache.get(key)
    ExUnit.Callbacks.on_exit(fn -> as_caller_of(test, fn -> restore_cache(key, cached) end) end)
  end

  # `on_exit` runs outside the test's `$callers`. A test that owns a copy of
  # the site caches (`Brando.Test.ScopedEnv.own_cache/0`) restores that copy,
  # which goes when it ends, and never the node's from it.
  defp as_caller_of(test, fun) do
    callers = Process.get(:"$callers")
    Process.put(:"$callers", [test | callers || []])

    try do
      fun.()
    after
      if callers, do: Process.put(:"$callers", callers), else: Process.delete(:"$callers")
    end
  end

  defp restore_cache(key, nil), do: Cache.del(key)
  defp restore_cache(key, cached), do: Cache.put(key, cached, :infinite)

  @doc """
  Puts `value` in the test's own copy of the site cache `key` (`:identity`,
  `:seo`, `:globals`, `:navigation`, `:palettes` or `:palettes_css`), under
  the current tenant prefix, as a fixture a request or render reads instead
  of the database. The copy goes when the test ends
  (`Brando.Test.ScopedEnv.own_cache/0`); a test without one, or another
  key, which the node keeps, raises.
  """
  def put_site_cache(key, value) do
    if key not in ~w(identity seo globals navigation palettes palettes_css)a,
      do: raise(ArgumentError, "put_site_cache/2 takes a site cache's key, got: #{inspect(key)}")

    if Brando.Test.ScopedEnv.cache_owner() == nil,
      do: raise(ArgumentError, "put_site_cache/2 needs a test that owns its caches (Brando.ConnCase)")

    {:ok, true} = Cache.put(key, value, :infinite)
    :ok
  end

  @doc """
  Puts the query cache entries of `schemas` (lists and single entries, under
  every tenant prefix) back as they were when the test exits, with what was
  left of their TTL, and removes the ones the test added.

  The query cache is `preserve_cache/1`'s counterpart for `Brando.Query`
  results: a test that evicts a schema's entries, or caches rows that roll
  back, calls it in `setup` or before its first query:
  `preserve_query_cache(Brando.Content.Module)`. The `TestCacheRestore` Credo
  check accepts it as the restore.
  """
  def preserve_query_cache(schemas) do
    sources = schemas |> List.wrap() |> Enum.map(& &1.__schema__(:source))
    cached = query_entries(sources)

    ExUnit.Callbacks.on_exit(fn ->
      for entry <- query_entries(sources), do: Cachex.del(:query, elem(entry, 1))
      Cachex.import(:query, cached)
    end)

    :ok
  end

  @doc """
  Puts the query cache's tenant-prefixed entries back as they were when the
  test exits, and removes the ones the test added. `Brando.ConnCase` calls it
  for every synchronous test.

  An admin view on a multi-site install caches queries under its site's
  prefix, the chrome's users map among them, with no expiry. Left behind, a
  later test on the same site key reads rows its own sandbox never had, and
  the Cache screen lists them.
  """
  def preserve_tenant_query_cache do
    cached = tenant_query_entries()

    ExUnit.Callbacks.on_exit(fn ->
      for entry <- tenant_query_entries(), do: Cachex.del(:query, elem(entry, 1))
      Cachex.import(:query, cached)
    end)

    :ok
  end

  defp tenant_query_entries do
    {:ok, entries} = Cachex.export(:query)
    Enum.filter(entries, &match?({:tenant, _prefix, _key}, elem(&1, 1)))
  end

  defp query_entries(sources) do
    {:ok, entries} = Cachex.export(:query)
    Enum.filter(entries, &(query_source(elem(&1, 1)) in sources))
  end

  defp query_source({:tenant, _prefix, key}), do: query_source(key)
  defp query_source({type, source, _hash}) when type in [:list, :single], do: source
  defp query_source(_key), do: nil

  @doc """
  Recursively strips __spark_metadata__ from structs for comparison in tests.

  This is necessary because Spark DSL populates __spark_metadata__ with
  environment-specific file paths that would cause test failures in CI
  or on different developer machines.
  """
  def strip_spark_metadata(struct) when is_struct(struct) do
    struct
    |> Map.from_struct()
    |> Map.delete(:__spark_metadata__)
    |> Enum.map(fn {k, v} -> {k, strip_spark_metadata(v)} end)
    |> Map.new()
    |> then(&struct(struct.__struct__, &1))
  end

  def strip_spark_metadata(list) when is_list(list) do
    Enum.map(list, &strip_spark_metadata/1)
  end

  def strip_spark_metadata(map) when is_map(map) do
    map
    |> Map.delete(:__spark_metadata__)
    |> Enum.map(fn {k, v} -> {k, strip_spark_metadata(v)} end)
    |> Map.new()
  end

  def strip_spark_metadata(other), do: other
end

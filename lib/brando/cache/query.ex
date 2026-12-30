defmodule Brando.Cache.Query do
  @moduledoc """
  Interactions with query cache

  Lists and singles are stored under the exact key from `hash_query/1`.
  Fill a miss with `fill/3`. It stores a single with `put/4`, which keeps the
  result ID alongside the value so `evict_entry/2` can find every query that
  returned that entry. A single without this ID is a miss. Evictions and
  clears operate on this node's Cachex `:query` table, which a configured
  cache module must also use.

  ## Reads that overlap a write

  A read that began before a write has committed can end after the write's
  last eviction, and would put the old rows back for the whole TTL, or until
  the next write. `fill/3` leaves out what was read while the source's
  queries were evicted: the next read stores it. What is made from a cached
  list can be older than its own fill, and goes by when the list was read
  (`fetch_list/3`).

  ## Evict after commit

  `evict/1`, `evict_entry/2`, `evict_schema/1`, `evict_all/1` and `clear/0` (and so `Brando.Query`'s
  `insert/2`, `update/2` and `delete/1`) evict at once. Inside a transaction
  (with group authorization a generated context mutation always runs in one)
  that is before the commit, and a read by another process in between still
  sees the old row and caches it again, so they also evict once the
  transaction has committed: automatically, once per cache entry however
  many writes the transaction makes, under the tenant prefix of the write
  (`Brando.Repo.after_commit/2`). Only a transaction begun with
  `Brando.Repo.transaction/2` holds that back; inside one begun on the repo
  itself it runs at once. The `{:mutation, ...}` broadcast of a generated
  create, delete or changeset update also goes out after the commit (an
  update by id sends none).

  ## Other nodes

  Each node has its own query cache. Once the write has committed, the other
  nodes evict the written schema's lists and entries under its site
  (`Brando.CacheSync.broadcast_gathered/2`, which sends a node's evictions
  together, a tenth of a second at a time). They evict every cached entry of
  the schema rather than the written ones, so a message stays small however
  many rows a transaction writes. The render jobs queued after a write to a
  schema whose lists renders read (modules, containers, palettes,
  fragments), by its transaction or after it has committed, evict those
  lists first on a node that has not heard of it yet
  (`Brando.Cache.ensure_fresh/1`).
  """
  use Brando.Tracing.Decorator

  import Cachex.Spec, only: [cache: 1, entry: 1]

  alias Brando.Cache.Freshness
  alias Brando.CacheSync
  alias Brando.SSG.ContentChanges
  alias Brando.Tracing

  @type changeset :: Ecto.Changeset.t()
  @typedoc "The last evictions of a query's source when it was read"
  @type generation :: [term()]
  @cache_module Application.compile_env(:brando, :cache_module, Cachex)

  # The widest range :erlang.phash2/2 takes.
  @hash_range 4_294_967_296

  @doc """
  Hashes a query key into the canonical cache-key representation.

  The key is hashed as an Erlang term, so equal terms share an entry
  whatever their map order, and `:a` and `"a"`, or a tuple and a list, are
  different keys.
  """
  @spec hash_query({atom(), binary(), term()}) :: term()
  def hash_query({query_type, query_name, _} = query_key) do
    key = {query_type, query_name, Base.encode16(<<:erlang.phash2(scoped(query_key), @hash_range)::size(32)>>)}
    Brando.Tenant.cache_key(key)
  end

  # Brando's own tests hash each test's queries apart (`Brando.Test.ScopedEnv`,
  # in test/support), so async tests never read a list another one cached from
  # its sandbox. Keys keep their shape, which evictions match on. Nothing else
  # compiles this in.
  if Application.compile_env(:brando, :scoped_test_env, false) do
    defp scoped(query_key), do: {Brando.Test.ScopedEnv.cache_owner(), query_key}
  else
    defp scoped(query_key), do: query_key
  end

  @doc """
  Looks up a query cache entry and describes how a miss should be stored.
  """
  @spec try_cache(term(), false | nil | true | {:ttl, term()}) ::
          {:hit, term()} | {:miss, term(), term()} | :no_cache
  def try_cache(query_key, cache_opts) do
    with {cache_key, ttl} <- key_and_ttl(query_key, cache_opts) do
      case get(cache_key) do
        nil -> {:miss, cache_key, ttl}
        result -> {:hit, result}
      end
    end
  end

  defp key_and_ttl(_query_key, nil), do: :no_cache
  defp key_and_ttl(_query_key, false), do: :no_cache
  defp key_and_ttl(query_key, true), do: key_and_ttl(query_key, {:ttl, :timer.minutes(15)})
  defp key_and_ttl(query_key, {:ttl, ttl}), do: {hash_query(query_key), ttl}

  @spec get(any) :: any
  def get(key), do: with({val, _generation} <- cached(key), do: val)

  defp cached(key) do
    with false <- uncached?(),
         {:ok, val} when not is_nil(val) <- @cache_module.get(:query, key) do
      cached_value(key, val)
    else
      _ -> nil
    end
  end

  # With the generation it was read in, which `fill/3` keeps for a list
  defp cached_value({:tenant, _, key}, val), do: cached_value(key, val)
  defp cached_value({:single, _, _}, {:single, id, val}) when not is_nil(id), do: {val, nil}
  defp cached_value({:single, _, _}, _untracked), do: nil
  defp cached_value(_key, {__MODULE__, generation, val}), do: {val, generation}
  defp cached_value(_key, val), do: {val, nil}

  def put(key, val, ttl \\ :timer.minutes(15))
  def put(key, val, ttl), do: unless(uncached?(), do: @cache_module.put(:query, key, val, expire: ttl))

  def put({:single, _, _} = key, val, ttl, id), do: put(key, {:single, id, val}, ttl)
  def put({:tenant, _, {:single, _, _}} = key, val, ttl, id), do: put(key, {:single, id, val}, ttl)

  @doc """
  Runs `read` for a miss of `try_cache/2` and returns what it returns: the
  entries of a list query, or a single query's `{:ok, entry}` or error. It is
  cached under `key`, unless the queries of its source have been evicted since
  `read` began, on this node: then it may be from before the write that did.
  An entry selected without its ID is not cached, as no eviction finds it.
  """
  @spec fill(term(), term(), (-> result)) :: result when result: term()
  def fill(key, ttl, read), do: fill(key, ttl, read, evictions(key))

  @doc """
  As `fill/3`, for what `read` makes of a list cached itself, of the same source:
  `generation` is the list's (`fetch_list/3`). It is cached unless the source has
  been evicted since the list was read.
  """
  @spec fill(term(), term(), (-> result), generation() | nil) :: result when result: term()
  def fill(key, ttl, read, generation) do
    result = read.()

    if evictions(key) == generation do
      store(key, result, ttl, generation)
      if evictions(key) != generation, do: @cache_module.del(:query, key)
    end

    result
  end

  @doc """
  The entries of a list query, cached as `cache_opts` says (`try_cache/2`), with the
  generation they were read in: nil when that is not known, or nothing is cached.
  A list from before the last eviction, which has yet to delete it, is read again.
  """
  @spec fetch_list(term(), false | nil | true | {:ttl, term()}, (-> entries)) :: {entries, generation() | nil}
        when entries: [term()]
  def fetch_list(query_key, cache_opts, read) do
    case key_and_ttl(query_key, cache_opts) do
      {key, ttl} ->
        now = evictions(key)

        case cached(key) do
          {entries, generation} when not is_nil(entries) and generation in [nil, now] -> {entries, generation}
          _ -> {fill(key, ttl, read, now), now}
        end

      :no_cache ->
        {read.(), nil}
    end
  end

  defp store({:tenant, _, {:single, _, _}} = key, result, ttl, _), do: store_single(key, result, ttl)
  defp store({:single, _, _} = key, result, ttl, _), do: store_single(key, result, ttl)
  defp store(key, entries, ttl, generation), do: put(key, {__MODULE__, generation, entries}, ttl)

  defp store_single(key, {:ok, %{id: id} = entry}, ttl) when not is_nil(id), do: put(key, entry, ttl, id)
  defp store_single(_key, _result, _ttl), do: nil

  # The last eviction of the key's source, of its whole site and of every site.
  # An eviction is marked before it deletes, so a fill that stores after the
  # deletion sees the mark, and one that stored before it is deleted.
  defp evictions(key) do
    {prefix, _source} = source = source_of(key)
    Enum.map([:all, prefix, source], &@cache_module.get(:cache, {__MODULE__, :evicted, &1}))
  end

  defp mark_evicted(scope), do: @cache_module.put(:cache, {__MODULE__, :evicted, scope}, System.unique_integer())

  defp source_of({:tenant, prefix, {_type, source, _hash}}), do: {prefix, source}
  defp source_of({_type, source, _hash}), do: {nil, source}

  @doc """
  Caches no query result, and reads none from the cache, for the rest of the
  transaction around the caller (one begun with `Brando.Repo.transaction/2`):
  for one that will be rolled back, whose rows a cached result would keep
  after they are gone, and which a result cached before it would not show. Returns
  `:error` outside such a transaction.
  """
  @spec skip_in_transaction() :: :ok | :error
  def skip_in_transaction, do: Brando.Repo.put_transaction_value({__MODULE__, :skip}, true)

  defp uncached?, do: Brando.Repo.transaction_value({__MODULE__, :skip}) == true

  @spec evict({:ok, map()} | {:error, changeset}) :: {:ok, map()} | {:error, changeset}
  @decorate span("brando.cache.evict", entry_id: [:entry, :id])
  def evict({:ok, entry}) when is_map(entry) do
    source = entry.__struct__.__schema__(:source)

    evict_list(source)
    evict_single(source, entry.id)

    # TODO: a declarative way to specify any related entries to evict?
    # Evict parent page if applicable
    if parent_id = Map.get(entry, :parent_id) do
      evict_single(source, parent_id)
    end

    Tracing.set_attributes(%{"brando.source": source})
    {:ok, entry}
  end

  def evict({:error, changeset}), do: {:error, changeset}

  # from insert!, update!, etc.
  @decorate span("brando.cache.evict", entry_id: [:entry, :id])
  def evict(entry) when is_map(entry) do
    source = entry.__struct__.__schema__(:source)
    Tracing.set_attributes(%{"brando.source": source})
    evict_list(source)
    evict_single(source, entry.id)
    entry
  end

  def evict_schema(schema) do
    evict_list(schema.__schema__(:source))
    schema
  end

  @doc "Evicts every cached list and entry of `schema`."
  def evict_all(schema) do
    source = schema.__schema__(:source)
    evict_committed({:source, source}, fn -> evict_source(source) end)
    schema
  end

  def evict_entry(schema, id) do
    evict_single(schema.__schema__(:source), id)
    schema
  end

  # The lists renders read carry a token (`Brando.Cache.ensure_fresh/1`): in
  # the render jobs the transaction queues, and once it has committed in
  # every render job this node queues. This node knows it once it has
  # evicted them after the commit.
  defp evict_list(source) do
    evict = fn -> perform_eviction(:list, source) end

    case Freshness.input(:query_source, source) do
      nil ->
        evict_committed({:list, source}, evict)

      input ->
        token = Freshness.make(input)
        evict_committed({:list, source}, evict, fn -> Freshness.known(input, token) end)
    end
  end

  defp evict_single(source, id),
    do: evict_committed({:single, source, id}, fn -> perform_eviction(:single, source, {:single, id, :_}) end)

  # Inside a transaction, evicts now, so this process reads its own write,
  # and again once the transaction has committed: another process reading
  # in between still sees the old row and caches it again. The second runs
  # under the tenant prefix of the write, which may be gone by then, and
  # once per cache entry however many writes the transaction makes.
  # `evicted` runs after the last eviction. The write's environment is
  # marked as changed (`Brando.SSG.ContentChanges`) after the evictions.
  defp evict_committed(key, evict, evicted \\ fn -> :ok end) do
    evict.()
    prefix = Brando.Tenant.current_prefix()

    if Brando.Repo.repo().in_transaction?() do
      committed = fn ->
        evict.()
        evicted.()
      end

      Brando.Repo.after_commit({__MODULE__, prefix, key}, fn -> Brando.Tenant.with_prefix(prefix, committed) end)
    else
      evicted.()
    end

    ContentChanges.touch(elem(key, 1))
    CacheSync.broadcast_gathered(__MODULE__, {prefix, elem(key, 1)})
  end

  @doc """
  Evicts every cached list and entry under the caller's site (with no
  tenant prefix, the unprefixed ones), whatever its schema: for content
  written outside `Brando.Query`, which evicts nothing
  (`Brando.Cache.clear_content/1`). Returns how many this node held.

  It evicts at once, and again once the transaction around the caller has
  committed, as the other evictions do. The other nodes evict theirs once
  it has committed (`Brando.CacheSync`), and a render job this node queues
  after it evicts the lists renders read on a node that has not heard yet
  (`Brando.Cache.ensure_fresh/1`).
  """
  @spec clear() :: non_neg_integer()
  def clear do
    prefix = Brando.Tenant.current_prefix()
    tokens = Enum.map(Freshness.query_inputs(), &{&1, Freshness.make(&1)})
    known = fn -> Enum.each(tokens, fn {input, token} -> Freshness.known(input, token) end) end
    count = clear_scope(prefix)

    committed = fn ->
      clear_scope(prefix)
      known.()
    end

    if Brando.Repo.repo().in_transaction?(),
      do: Brando.Repo.after_commit({__MODULE__, prefix, :clear}, fn -> Brando.Tenant.with_prefix(prefix, committed) end),
      else: known.()

    CacheSync.broadcast(__MODULE__, {:clear, prefix})
    count
  end

  @doc """
  As `clear/0`, for every site: empties the whole query cache, on this
  node and on the others. Returns how many entries this node held.
  `Brando.Cache.clear_content/1` runs `clear/0` under each site first, for
  their render jobs' tokens, and this for the entries of sites no longer in
  the registry.
  """
  @spec clear_all() :: non_neg_integer()
  def clear_all do
    count = clear_scope(:all)
    if Brando.Repo.repo().in_transaction?(), do: Brando.Repo.after_commit({__MODULE__, :all, :clear}, &clear_all_now/0)
    CacheSync.broadcast(__MODULE__, {:clear, :all})
    count
  end

  defp clear_all_now do
    clear_scope(:all)
    :ok
  end

  # `:all`, a site's prefix, or nil for the unprefixed entries
  defp clear_scope(:all) do
    mark_evicted(:all)

    case Cachex.clear(:query) do
      {:ok, count} -> count
      _ -> 0
    end
  end

  defp clear_scope(prefix) do
    mark_evicted(prefix)
    {:ok, keys} = Cachex.keys(:query)
    keys = Enum.filter(keys, &(prefix_of(&1) == prefix))
    Enum.each(keys, &Cachex.del(:query, &1))
    length(keys)
  end

  defp prefix_of({:tenant, prefix, _key}), do: prefix
  defp prefix_of(_key), do: nil

  @doc """
  Evicts this node's lists and entries of the source another node wrote,
  under its tenant prefix, or all of a site's or of every site that another
  node cleared (`clear/0`, `clear_all/0`), for `Brando.CacheSync`.
  """
  @spec refresh_node_cache({String.t() | nil, String.t()} | {:clear, String.t() | nil | :all}) :: :ok
  def refresh_node_cache({:clear, :all}), do: clear_all_now()

  def refresh_node_cache({:clear, prefix}) do
    clear_scope(prefix)
    :ok
  end

  def refresh_node_cache({nil, source}), do: evict_source(source)
  def refresh_node_cache({prefix, source}), do: Brando.Tenant.with_prefix(prefix, fn -> evict_source(source) end)

  defp evict_source(source) do
    perform_eviction(:list, source)
    perform_eviction(:single, source)
  end

  # A query can return a different ID on its next fill. Match and delete
  # each record together, as Cachex does for expiry, so evicting the old ID
  # cannot delete a replacement between selecting the key and deleting it.
  @spec perform_eviction(:list | :single, binary(), term()) :: :ok
  defp perform_eviction(type, source, value_pattern \\ :_) do
    key_pattern = Brando.Tenant.cache_key({type, source, :_})
    key_pattern |> source_of() |> mark_evicted()
    pattern = entry(key: key_pattern, value: value_pattern, _: :_)

    # Respect Cachex key locks without enabling transactions on the default cache.
    Cachex.execute(:query, fn cache(name: table, transactions: locks?) = cache ->
      delete = fn -> :ets.select_delete(table, [{pattern, [], [true]}]) end
      if locks?, do: Cachex.transaction(cache, [], delete), else: delete.()
    end)

    :ok
  end
end

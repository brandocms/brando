defmodule Brando.Test.ScopedEnv do
  @moduledoc """
  Configuration one test sees, and other tests running at the same time do
  not: `Brando.Test.Support.put_test_env/2` puts the keys in `@keys` here
  rather than into the application environment.

  `Brando.RuntimeConfig.get/1` (`Brando.config/1`) looks a key up for the
  calling process, then for each process in its `$callers`, before the
  application environment. That reaches a Task the test starts, and a
  LiveView or channel it mounts (`Phoenix.LiveViewTest.live/2` puts the test
  in the view's `$callers`), and the Tasks those start. A GenServer, even a
  `start_supervised` child, does not carry `$callers`, nor does an `on_exit`
  callback: they read the application environment, as a process in the
  application's supervision tree does in a site.

  Only `Brando.RuntimeConfig.get_or/2` (behind `get/1`) reads this, and only
  when Brando is compiled with `config :brando, scoped_test_env: true`
  (config/test.exs): a site's build has no lookup at all.
  """

  @table __MODULE__

  # Keys whose every read goes through `Brando.RuntimeConfig` (`Brando.config/1`,
  # `get_or/2`). Another key set with `put_test_env/2` still changes the
  # application environment, for every test at once, so a module that sets one
  # stays synchronous. Some cannot join: `:languages` and `:admin_languages` are
  # compiled into Blueprints, `:default_language` is read by the migration
  # templates, and `Brando.EditSession` keeps its grace period in the state of a
  # server no test owns. The module names are atoms, not aliases: an alias here
  # would make this module depend on Brando.AI at compile time, and
  # Brando.RuntimeConfig on this one.
  @keys [:tenancy_mode, :authorization_mode, :"Elixir.Brando.AI", :"Elixir.Brando.AI.Agent"] ++
          [
            # Video providers, images and files
            :default_video_upload_strategy,
            :"Elixir.Brando.Videos",
            :"Elixir.Brando.Videos.Uploaders.Bunny",
            :"Elixir.Brando.Videos.Uploaders.Cloudflare",
            :"Elixir.Brando.Videos.Uploaders.Mux",
            :"Elixir.Brando.Videos.Uploaders.Vimeo",
            :"Elixir.Brando.OEmbed",
            :"Elixir.Brando.Images",
            :"Elixir.Brando.Files",
            :cdn_client
          ] ++
          [:"Elixir.Brando.Pages.Page", :"Elixir.Brando.Pages.Fragment"] ++
          [:"Elixir.Brando.Webhooks", :"Elixir.Brando.ContentEvents", :"Elixir.Brando.Notifications"] ++
          [:"Elixir.Brando.IndexNow", :"Elixir.Brando.Search"] ++
          [:"Elixir.Brando.MCP", :"Elixir.Brando.Figma", :"Elixir.Brando.Crypto"] ++
          [:collaborative_text, :form_load_gate, :translation_apply_gate, :ai_blocks_collect_ms] ++
          [:site_frontends, :default_site_frontend, :page_html_module, :media_url, :villain_query_cache] ++
          [:mailer, :"Elixir.Brando.Mailer", :"Elixir.Brando.Forms", :"Elixir.Brando.FrontendEdit"] ++
          [:store_entry_documents, :form_page_alone]

  @doc "The keys `put/2` takes."
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc """
  Creates the table. Call it once, before any test runs; the table belongs to
  the calling process.
  """
  @spec install() :: :ok
  def install do
    @table = :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    :ok
  end

  @doc """
  Sets `key` for the calling process and the processes that carry it in
  their `$callers`, until `delete/1`.
  """
  @spec put(atom(), term()) :: :ok
  def put(key, value) when key in @keys do
    true = :ets.insert(@table, {{self(), key}, value})
    :ok
  end

  @doc "Removes what `put/2` set for `key` in `owner`."
  @spec delete(pid(), atom()) :: :ok
  def delete(owner, key) do
    true = :ets.delete(@table, {owner, key})
    :ok
  end

  @doc """
  Makes the calling process own a namespace of the query cache
  (`Brando.Cache.Query`) and its own copy of the site caches
  (`Brando.Cache`: identity, SEO, globals, navigation, palettes), for itself
  and the processes that carry it in their `$callers`, until
  `release_cache/1`: an async test then never reads a list or a global set
  another test cached from its own sandbox. Every test with a sandbox calls
  it (`Brando.ConnCase.setup_sandbox/1`). Its first read of a site cache
  loads from its sandbox.
  """
  @spec own_cache() :: :ok
  def own_cache do
    true = :ets.insert(@table, {{self(), :cache_owner}, self()})
    :ok
  end

  @doc """
  Ends what `own_cache/0` began for `owner`: removes its copy of the site
  caches, their generations and freshness records included, under every
  tenant prefix. Its query cache entries expire with their TTL; no test
  reads them again, since `owner` is hashed into their keys.
  """
  @spec release_cache(pid()) :: :ok
  def release_cache(owner) do
    true = :ets.delete(@table, {owner, :cache_owner})
    {:ok, keys} = Cachex.keys(:cache)
    for {__MODULE__, ^owner, _key} = key <- keys, do: Cachex.del(:cache, key)
    :ok
  end

  @doc """
  The test that owns the calling process's caches (`own_cache/0`). A
  process outside every test's `$callers` (a GenServer, an `on_exit`
  callback) has the fallback owner, `:test_cache_owner` in the application
  environment, or none: a committed test owns the whole VM's repo, and a
  synchronous test shares its sandbox with every process, so both set
  themselves as the fallback (`Brando.Test.Committed`,
  `Brando.ConnCase.setup_sandbox/1`).
  """
  @spec cache_owner() :: pid() | nil
  def cache_owner do
    if :ets.whereis(@table) == :undefined do
      nil
    else
      case lookup([self() | Process.get(:"$callers", [])], :cache_owner) do
        {:ok, owner} -> owner
        :error -> Application.get_env(:brando, :test_cache_owner)
      end
    end
  end

  @doc """
  `key` as the calling process's cache owner keeps it (`cache_owner/0`), or
  as it is when no test owns the process: the node-wide copy. For
  `Brando.Cache.SiteKey`.
  """
  @spec owned_key(term()) :: term()
  def owned_key(key) do
    case cache_owner() do
      nil -> key
      owner -> {__MODULE__, owner, key}
    end
  end

  @doc """
  The value set for `key` by the calling process or the first of its
  `$callers` that set one, or `:error`. Also `:error` before `install/0`
  (Brando reads its configuration while the tests compile).
  """
  @spec fetch(term()) :: {:ok, term()} | :error
  def fetch(key) when key in @keys do
    if :ets.whereis(@table) == :undefined do
      :error
    else
      lookup([self() | Process.get(:"$callers", [])], key)
    end
  end

  def fetch(_key), do: :error

  defp lookup([], _key), do: :error

  defp lookup([pid | rest], key) do
    case :ets.lookup(@table, {pid, key}) do
      [{_, value}] -> {:ok, value}
      [] -> lookup(rest, key)
    end
  end
end

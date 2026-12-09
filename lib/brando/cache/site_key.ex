defmodule Brando.Cache.SiteKey do
  @moduledoc false
  # Where `Brando.Cache` keeps a site cache's values, their generations and
  # their freshness records (`Brando.Cache.Freshness`): under the caller's
  # site (`Brando.Tenant.cache_key/1`).
  #
  # Brando's own tests keep a copy per test (`Brando.Test.ScopedEnv`, in
  # test/support), so an async test never reads a global set or a menu
  # another one rebuilt from its sandbox, and a synchronous one leaves none
  # behind. Nothing else compiles this in.

  @doc "The key `key` is stored under."
  @spec of(term()) :: term()
  if Application.compile_env(:brando, :scoped_test_env, false) do
    def of(key), do: Brando.Test.ScopedEnv.owned_key(Brando.Tenant.cache_key(key))
  else
    def of(key), do: Brando.Tenant.cache_key(key)
  end
end

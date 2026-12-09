defmodule Brando.RuntimeConfigTest do
  use ExUnit.Case, async: true

  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.RuntimeConfig
  alias Brando.Test.ScopedEnv

  test "resolves web infrastructure modules without the Brando application facade" do
    web_module = RuntimeConfig.get(:web_module)

    assert RuntimeConfig.endpoint() == Module.concat(web_module, Endpoint)
    assert RuntimeConfig.router_helpers() == Module.concat(web_module, Router.Helpers)
    assert RuntimeConfig.gettext() == Module.concat(web_module, Gettext)
  end

  test "keeps the Brando application facade compatible" do
    assert RuntimeConfig.endpoint() == Brando.endpoint()
    assert RuntimeConfig.router_helpers() == Brando.helpers()
    assert RuntimeConfig.router_helpers() == Brando.routes()
    assert RuntimeConfig.gettext() == Brando.gettext()
  end

  test "reads Images configuration without depending on the Images context" do
    assert RuntimeConfig.images(:default_config) == Brando.config(Brando.Images, :default_config)
    assert RuntimeConfig.images(:cdn) == Brando.config(Brando.Images, :cdn)
  end

  describe "get_or/2" do
    # The value a process outside the test sees, one that does not carry the
    # test in its `$callers`
    defp outside(fun) do
      test = self()
      spawn(fn -> send(test, {:outside, fun.()}) end)
      assert_receive {:outside, value}
      value
    end

    test "is the default when the key is absent, for the test and outside it" do
      assert Application.fetch_env(:brando, :villain_query_cache) == :error
      assert RuntimeConfig.get_or(:villain_query_cache, :default) == :default
      assert outside(fn -> RuntimeConfig.get_or(:villain_query_cache, :default) end) == :default
    end

    test "returns a test's false or nil, not the default" do
      put_test_env(:villain_query_cache, false)
      assert RuntimeConfig.get_or(:villain_query_cache, true) == false

      put_test_env(:villain_query_cache, nil)
      assert RuntimeConfig.get_or(:villain_query_cache, true) == nil
    end

    test "a test's nil masks the node's value; removing it gives the node's value back" do
      assert Application.get_env(:brando, :media_url) == "/media"

      put_test_env(:media_url, nil)
      assert RuntimeConfig.get_or(:media_url, "/default") == nil
      assert RuntimeConfig.get(:media_url) == nil
      assert outside(fn -> RuntimeConfig.get_or(:media_url, "/default") end) == "/media"

      :ok = ScopedEnv.delete(self(), :media_url)
      assert RuntimeConfig.get_or(:media_url, "/default") == "/media"
    end
  end
end

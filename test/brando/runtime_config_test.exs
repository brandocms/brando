defmodule Brando.RuntimeConfigTest do
  use ExUnit.Case, async: true

  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.RuntimeConfig
  alias Brando.Test.ScopedEnv

  # The value a process outside the test reads: one that does not carry the
  # test in its `$callers`, as a GenServer or an `on_exit` callback
  defp outside(fun) do
    test = self()
    spawn(fn -> send(test, {:outside, fun.()}) end)
    assert_receive {:outside, value}
    value
  end

  # What a test that runs beside this one reads after setting its own value
  defp other_test(key, value, fun) do
    test = self()

    spawn(fn ->
      :ok = ScopedEnv.put(key, value)
      send(test, {:other_test, fun.()})
      ScopedEnv.delete(self(), key)
    end)

    assert_receive {:other_test, read}
    read
  end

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

  # Brando.Videos is not configured in config/test.exs
  describe "get_or/2" do
    test "returns the default for a key absent on the node" do
      assert Application.fetch_env(:brando, Brando.Videos) == :error
      assert RuntimeConfig.get_or(Brando.Videos, :default) == :default
      assert outside(fn -> RuntimeConfig.get_or(Brando.Videos, :default) end) == :default
    end

    test "returns a test's nil or false over the default, as Application.get_env/3 does" do
      put_test_env(Brando.Videos, nil)
      assert RuntimeConfig.get_or(Brando.Videos, :default) == nil

      put_test_env(Brando.Videos, false)
      assert RuntimeConfig.get_or(Brando.Videos, :default) == false
    end

    test "a test's nil masks the node's value" do
      assert Application.get_env(:brando, Brando.Images)
      put_test_env(Brando.Images, nil)

      assert RuntimeConfig.get_or(Brando.Images, []) == nil
      assert RuntimeConfig.get(Brando.Images) == nil
      assert outside(fn -> RuntimeConfig.get_or(Brando.Images, []) end) == Application.get_env(:brando, Brando.Images)
    end

    test "with the test's value removed, the node's value is read again" do
      node_value = Application.get_env(:brando, Brando.Images)
      :ok = ScopedEnv.put(Brando.Images, max_pixels: 1)
      assert RuntimeConfig.images(:max_pixels) == 1

      :ok = ScopedEnv.delete(self(), Brando.Images)
      assert RuntimeConfig.get_or(Brando.Images, []) == node_value
      assert RuntimeConfig.get_or(Brando.Videos, :default) == :default
    end
  end

  describe "video provider configuration" do
    test "each test reads its own, and a process outside every test the node's" do
      bunny = Brando.Videos.Uploaders.Bunny
      node_strategy = Brando.default_video_upload_strategy()
      put_test_env(bunny, cdn_hostname: "mine.b-cdn.net")
      put_test_env(:default_video_upload_strategy, :bunny)

      assert Brando.Videos.provider_config(bunny) == [cdn_hostname: "mine.b-cdn.net"]
      assert Brando.default_video_upload_strategy() == :bunny

      assert other_test(bunny, [cdn_hostname: "other.b-cdn.net"], fn -> Brando.Videos.provider_config(bunny) end) ==
               [cdn_hostname: "other.b-cdn.net"]

      assert other_test(:default_video_upload_strategy, :mux, &Brando.default_video_upload_strategy/0) == :mux
      assert outside(fn -> Brando.Videos.provider_config(bunny) end) == Application.get_env(:brando, bunny, [])
      assert outside(&Brando.default_video_upload_strategy/0) == node_strategy
    end
  end

  describe "image and file configuration" do
    test "each test reads its own, and a process outside every test the node's" do
      node_max_pixels = Brando.Images.PixelLimit.max_pixels()
      put_test_env(Brando.Images, Keyword.put(Brando.config(Brando.Images), :max_pixels, 10))
      put_test_env(Brando.Files, cdn: :mine)
      put_test_env(:cdn_client, :mine)

      assert Brando.Images.PixelLimit.max_pixels() == 10
      assert Brando.config(Brando.Files, :cdn) == :mine
      assert Brando.CDN.Client.impl() == :mine

      assert other_test(Brando.Images, [max_pixels: 20], &Brando.Images.PixelLimit.max_pixels/0) == 20
      assert other_test(Brando.Files, [cdn: :other], fn -> Brando.config(Brando.Files, :cdn) end) == :other
      assert other_test(:cdn_client, :other, &Brando.CDN.Client.impl/0) == :other

      assert outside(&Brando.Images.PixelLimit.max_pixels/0) == node_max_pixels
      assert outside(fn -> Brando.config(Brando.Files, :cdn) end) == Application.get_env(:brando, Brando.Files)[:cdn]
      assert outside(&Brando.CDN.Client.impl/0) == Application.get_env(:brando, :cdn_client)
    end
  end
end

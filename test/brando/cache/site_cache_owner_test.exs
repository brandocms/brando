defmodule Brando.Cache.SiteCacheOwnerTest do
  # Each "test" here is a process of its own, with its own sandbox and its
  # own copy of the site caches (`Brando.Test.ScopedEnv.own_cache/0`), as an
  # async test has: none of them reads or writes the node's copy
  use Brando.ConnCase, async: true

  alias Brando.Cache
  alias Brando.Cache.Freshness
  alias Brando.Factory
  alias Brando.Repo
  alias Brando.Test.ScopedEnv
  alias Ecto.Adapters.SQL.Sandbox

  # Runs `fun` as a test does: in a process outside the caller's `$callers`,
  # with a sandbox and caches of its own. It holds them until `end_test/1`,
  # which removes its caches from another process, as `on_exit` does; the
  # test's own exit ends it too, when an assertion failed before that.
  defp start_test do
    caller = self()

    test =
      spawn(fn ->
        sandbox = Sandbox.start_owner!(BrandoIntegration.Repo, shared: false)
        :ok = ScopedEnv.own_cache()
        loop(caller)
        Sandbox.stop_owner(sandbox)
      end)

    on_exit(fn -> end_test(test) end)
    test
  end

  defp loop(caller) do
    receive do
      {:run, fun} ->
        send(caller, {:ran, self(), fun.()})
        loop(caller)

      :stop ->
        :ok
    end
  end

  defp run(test, fun) do
    send(test, {:run, fun})
    assert_receive {:ran, ^test, result}, 5_000
    result
  end

  defp end_test(test) do
    ref = Process.monitor(test)
    send(test, :stop)
    assert_receive {:DOWN, ^ref, :process, ^test, _reason}
    :ok = ScopedEnv.release_cache(test)
  end

  defp global_set(key, user) do
    :global_set
    |> Factory.params_for(key: key, creator_id: user.id)
    |> Brando.Utils.map_from_struct()
  end

  defp menu(key), do: %{status: :published, title: "Menu", key: key, language: "en", items: []}

  defp palette(hex),
    do: %{
      name: "Brand",
      key: "brand",
      namespace: "site",
      status: :published,
      colors: [%{name: "Red", key: "red", hex_value: hex}]
    }

  defp write_global_set_and_menu(key) do
    user = Factory.insert(:random_user)
    {:ok, _} = Brando.Sites.create_global_set(global_set(key, user), user)
    {:ok, _} = Brando.Navigation.create_menu(menu(key), user)
    :ok
  end

  defp read_globals_and_menus do
    {Map.keys(Cache.Globals.get("en")), Map.keys(Cache.Navigation.get() || %{})}
  end

  test "two tests that write a global set and a menu at the same time each read their own" do
    one = start_test()
    two = start_test()

    # Both write before either reads: a node-wide cache would hold the rows
    # of the last rebuild only
    :ok = run(one, fn -> write_global_set_and_menu("one") end)
    :ok = run(two, fn -> write_global_set_and_menu("two") end)

    assert {globals, menus} = run(one, &read_globals_and_menus/0)
    assert "one" in globals and "one" in menus
    refute "two" in globals or "two" in menus

    assert {globals, menus} = run(two, &read_globals_and_menus/0)
    assert "two" in globals and "two" in menus
    refute "one" in globals or "one" in menus

    end_test(one)
    end_test(two)
  end

  test "a simulated test the test never ends is ended when the test exits" do
    # Registered before `start_test/0`, so it runs after the clean-up that registers
    {:ok, started} = Agent.start(fn -> nil end)

    on_exit(fn ->
      test = Agent.get(started, & &1)
      Agent.stop(started)
      refute Process.alive?(test)
      {:ok, keys} = Cachex.keys(:cache)
      refute Enum.any?(keys, &match?({ScopedEnv, ^test, _key}, &1))
    end)

    test = start_test()
    Agent.update(started, fn _ -> test end)
    :ok = run(test, fn -> write_global_set_and_menu("left") end)
    assert {["left"], ["left"]} = run(test, &read_globals_and_menus/0)
  end

  test "a test's global set is not read by a process of the next test" do
    first = start_test()
    :ok = run(first, fn -> write_global_set_and_menu("first") end)
    assert {globals, menus} = run(first, &read_globals_and_menus/0)
    assert "first" in globals and "first" in menus
    end_test(first)

    next = start_test()
    assert {globals, menus} = run(next, fn -> Task.await(Task.async(&read_globals_and_menus/0)) end)
    refute "first" in globals or "first" in menus
    end_test(next)
  end

  test "two tests' palettes, with different colours, under one site" do
    red = start_test()
    green = start_test()

    for {test, hex} <- [{red, "#ff0000"}, {green, "#00ff00"}] do
      :ok =
        run(test, fn ->
          user = Factory.insert(:random_user)
          {:ok, _} = Brando.Content.create_palette(palette(hex), user)
          :ok
        end)
    end

    for {test, hex} <- [{red, "#ff0000"}, {green, "#00ff00"}] do
      assert {[palette], css} = run(test, fn -> {Cache.Palettes.get(), Cache.Palettes.get_css()} end)
      assert [%{hex_value: ^hex}] = palette.colors
      assert Phoenix.HTML.safe_to_string(css) =~ "--red: #{hex};"
    end

    end_test(red)
    end_test(green)
  end

  # From the context: the compiler warns on a literal key it does not take
  @tag key: :palette_css
  test "put_site_cache/2 refuses a key no test has a copy of", %{key: key} do
    assert_raise ArgumentError, fn -> Brando.Test.Support.put_site_cache(key, "") end
  end

  describe "freshness tokens" do
    @prefix "tenant_freshness-owner_production"
    @input {:site_cache, :globals}

    # A test of a multi-site install: its prefix names its site
    defp under_prefix(fun) do
      fn ->
        :ok = ScopedEnv.put(:tenancy_mode, :multi)

        try do
          Brando.Tenant.with_prefix(@prefix, fun)
        after
          ScopedEnv.delete(self(), :tenancy_mode)
        end
      end
    end

    defp carried(args), do: get_in(args, ["site_caches", "globals"])

    test "a render job queued in the transaction carries its token, which the commit publishes" do
      test = start_test()

      {inside, token} =
        run(
          test,
          under_prefix(fn ->
            {:ok, result} =
              Repo.transaction(fn ->
                token = Freshness.make(@input)
                {carried(Freshness.attach(%{})), token}
              end)

            result
          end)
        )

      assert inside == token
      assert run(test, under_prefix(fn -> carried(Freshness.attach(%{})) end)) == token
      end_test(test)
    end

    test "a rolled back transaction's token is gone" do
      test = start_test()

      token =
        run(
          test,
          under_prefix(fn ->
            {:error, token} = Repo.transaction(fn -> Repo.rollback(Freshness.make(@input)) end)
            token
          end)
        )

      refute run(test, under_prefix(fn -> carried(Freshness.attach(%{})) end)) == token
      end_test(test)
    end

    test "another test at the same site does not know a test's token" do
      maker = start_test()
      other = start_test()

      args =
        run(
          maker,
          under_prefix(fn ->
            token = Freshness.make(@input)
            Freshness.known(@input, token)
            Freshness.attach(%{})
          end)
        )

      assert run(maker, under_prefix(fn -> Freshness.unknown(args) end)) == []
      assert [{@input, token}] = run(other, under_prefix(fn -> Freshness.unknown(args) end))
      assert token == carried(args)
      refute run(other, under_prefix(fn -> carried(Freshness.attach(%{})) end)) == token

      end_test(maker)
      end_test(other)
    end
  end
end

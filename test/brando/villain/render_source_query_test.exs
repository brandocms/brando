defmodule Brando.Villain.RenderSourceQueryTest do
  # Not async: writes the shared cache and changes the configured parser
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Cache.Query, as: QueryCache
  alias Brando.Content.Block
  alias Brando.Content.Container
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.Villain
  alias Brando.Villain.RenderScope
  alias Brando.Villain.RenderSourceQuery

  defmodule SiteParser do
    use Brando.Villain.Parser

    def module(block, opts), do: [Integer.to_string(length(opts.modules)), super(block, opts)]
  end

  defmodule RefParser do
    use Brando.Villain.Parser

    def text(_data, opts) do
      entry = Villain.raw_context(opts.context, "entry")
      [%{block: block}] = entry.entry_blocks
      block.module |> Ecto.Changeset.change(code: "updated") |> Repo.update!() |> QueryCache.evict()
      Villain.render_block(block, entry)
    end
  end

  describe "render_block/3 with the production query cache" do
    setup do
      put_test_env(:villain_query_cache, true)
      preserve_query_cache(Brando.Content.Module)
      module = Factory.insert(:module, code: "<p>{{ entry.title }}</p>")
      block = %Block{type: :module, module_id: module.id, uid: "leaf", vars: [], refs: [], children: []}
      %{module: module, block: block, entry: %Page{title: "Trees & Ferns", language: :en}}
    end

    test "a warm leaf renders without loading the library again", c do
      opts = [skip_children: true, annotate_blocks: true]
      expected = Villain.render_block(c.block, c.entry, [modules: [c.module]] ++ opts)
      assert expected =~ "Trees &amp; Ferns"
      assert expected =~ "[+:B<leaf>]"
      assert Villain.render_block(c.block, c.entry, opts) == expected

      # Drop just the list. Reading it on the next render would fill it again.
      query = %{cache: {:ttl, :infinite}, preload: Villain.module_preloads()}
      key = QueryCache.hash_query({:list, Brando.Content.Module.__schema__(:source), query})
      assert [_] = QueryCache.get(key)
      Cachex.del(:query, key)
      assert Villain.render_block(c.block, c.entry, opts) == expected
      assert QueryCache.get(key) == nil
    end

    test "explicit and process overrides still take precedence over a warm module", c do
      assert Villain.render_block(c.block, c.entry) =~ "Trees"

      Villain.with_modules([%{c.module | code: "draft"}], fn ->
        assert Villain.render_block(c.block, c.entry) == "draft"
        assert Villain.render_block(c.block, c.entry, modules: [%{c.module | code: "explicit"}]) == "explicit"
        assert Villain.render_block(c.block, c.entry, modules: []) =~ "Module not found"
      end)
    end

    test "a site's module callback receives all definitions, even when it delegates to super", c do
      Factory.insert(:module)
      put_test_env(Villain, parser: SiteParser)
      assert Villain.render_block(c.block, c.entry) == "2<p>Trees &amp; Ferns</p>"
    end

    test "a nested render from a ref keeps the outer snapshot across eviction", c do
      preserve_query_cache([Container, Brando.Content.Palette])
      put_test_env(Villain, parser: RefParser)
      owner = Factory.insert(:module, code: "{% ref refs.body %}")
      block = %{c.block | module_id: owner.id, uid: "owner", refs: [Factory.build(:ref, name: "body")]}
      entry = %{c.entry | entry_blocks: [%Page.Blocks{block: %{c.block | module: c.module}}]}

      query = %{cache: {:ttl, :infinite}, preload: Villain.module_preloads()}
      assert RenderSourceQuery.get_module(owner.id, query).id == owner.id
      assert Villain.render_block(block, entry) =~ "Trees &amp; Ferns"
      assert Villain.render_block(c.block, entry) == "updated"
    end

    test "a render shares one snapshot and the next render sees updates and deletions", c do
      assert Villain.render_block(c.block, c.entry) =~ "Trees"

      updated =
        RenderScope.run(fn ->
          assert Villain.render_block(c.block, c.entry) =~ "Trees"
          updated = c.module |> Ecto.Changeset.change(code: "updated") |> Repo.update!()
          QueryCache.evict(updated)
          assert Villain.parse([%{block: c.block}], c.entry) =~ "Trees"
          updated
        end)

      assert Villain.render_block(c.block, c.entry) == "updated"
      updated |> Ecto.Changeset.change(deleted_at: DateTime.truncate(DateTime.utc_now(), :second)) |> Repo.update!()
      QueryCache.evict_schema(Brando.Content.Module)
      assert Villain.render_block(c.block, c.entry) =~ "Module not found: #{c.module.id}"
    end

    test "a footnote renders its own module even when the preview skips children", c do
      owner = Factory.insert(:module, code: ~s(<sup data-footnote-uid="note">1</sup>))
      note = %Block{type: :slot, slot_kind: :footnote, uid: "note", children: [c.block]}
      block = %{c.block | module_id: owner.id, uid: "owner", children: [note]}
      assert Villain.render_block(block, c.entry, skip_children: true) =~ "Trees &amp; Ferns"
    end
  end

  test "cold module projections share the library query" do
    first = Factory.insert(:module)
    second = Factory.insert(:module)
    opts = %{cache: true}
    owner = self()
    handler = {__MODULE__, make_ref()}
    event = Brando.repo().config()[:telemetry_prefix] ++ [:query]
    preserve_query_cache(Brando.Content.Module)
    Brando.Cache.Query.evict_schema(Brando.Content.Module)

    :telemetry.attach(handler, event, fn _, _, _, _ -> send(owner, :query) end, nil)
    on_exit(fn -> :telemetry.detach(handler) end)

    assert RenderSourceQuery.get_module(first.id, opts).id == first.id
    assert_received :query
    refute_received :query
    assert RenderSourceQuery.get_module(second.id, opts).id == second.id
    refute_received :query
  end

  describe "a module is not cached from a list older than the last eviction" do
    setup do
      preserve_query_cache(Brando.Content.Module)
      QueryCache.evict_schema(Brando.Content.Module)
      %{module: Factory.insert(:module, code: "before"), opts: %{cache: {:ttl, :infinite}}}
    end

    defp update!(module), do: module |> Ecto.Changeset.change(code: "after") |> Repo.update!()

    # A clear marks what it clears, then lists the keys, then deletes them one by one
    test "when a clear has yet to delete the list", %{module: module, opts: opts} do
      assert {:ok, [%{code: "before"}]} = RenderSourceQuery.list_modules(opts)
      list = QueryCache.hash_query({:list, Brando.Content.Module.__schema__(:source), opts})
      {:ok, stored} = Cachex.get(:query, list)

      update!(module)
      QueryCache.clear()
      Cachex.put(:query, list, stored)
      assert RenderSourceQuery.get_module(module.id, opts).code == "after"
      Cachex.del(:query, list)
      assert RenderSourceQuery.get_module(module.id, opts).code == "after"
    end

    test "when a render has kept the list", %{module: module, opts: opts} do
      RenderScope.run(fn ->
        assert {:ok, [%{code: "before"}]} = RenderSourceQuery.list_modules(opts)
        module |> update!() |> QueryCache.evict()
        assert RenderSourceQuery.get_module(module.id, opts).code == "before"
      end)

      assert RenderSourceQuery.get_module(module.id, opts).code == "after"
    end
  end

  test "Brando.Villain.render_modules/1 caches its list when the test turns the query cache on" do
    preserve_query_cache(Brando.Content.Module)
    Brando.Cache.Query.evict_schema(Brando.Content.Module)
    first = Factory.insert(:module)
    assert ids(Brando.Villain.render_modules()) == [first.id]
    second = Factory.insert(:module)
    assert ids(Brando.Villain.render_modules()) == Enum.sort([first.id, second.id])

    put_test_env(:villain_query_cache, true)
    assert ids(Brando.Villain.render_modules()) == Enum.sort([first.id, second.id])
    Factory.insert(:module)
    assert ids(Brando.Villain.render_modules()) == Enum.sort([first.id, second.id])
  end

  test "a render batch reuses its source snapshot and the next render sees fresh data" do
    first = Factory.insert(:module)

    second =
      RenderScope.run(fn ->
        assert {:ok, modules} = RenderSourceQuery.list_modules()
        assert Enum.map(modules, & &1.id) == [first.id]
        second = Factory.insert(:module)
        assert RenderSourceQuery.list_modules() == {:ok, modules}
        second
      end)

    assert {:ok, modules} = RenderScope.run(fn -> RenderSourceQuery.list_modules() end)
    assert Enum.sort(Enum.map(modules, & &1.id)) == Enum.sort([first.id, second.id])
  end

  test "individual module cache follows both entry and schema eviction" do
    module = Factory.insert(:module, vars: [Factory.build(:var_text, sequence: 2), Factory.build(:var_text, sequence: 1)])
    opts = %{cache: {:ttl, :infinite}, preload: [vars: {Brando.Content.Var, [asc: :sequence]}]}
    preserve_query_cache(Brando.Content.Module)

    assert %{vars: [%{sequence: 1}, %{sequence: 2}]} = RenderSourceQuery.get_module(module.id, opts)
    updated = module |> Ecto.Changeset.change(code: "Updated") |> Repo.update!()
    assert RenderSourceQuery.get_module(module.id, opts).code == module.code
    Brando.Cache.Query.evict(updated)
    assert RenderSourceQuery.get_module(module.id, opts).code == "Updated"

    updated |> Ecto.Changeset.change(deleted_at: DateTime.truncate(DateTime.utc_now(), :second)) |> Repo.update!()
    Brando.Cache.Query.evict_schema(Brando.Content.Module)
    assert RenderSourceQuery.get_module(module.id, opts) == nil
    assert RenderSourceQuery.get_module(nil, opts) == nil
  end

  test "lists only non-deleted modules and applies rendering preloads" do
    module = Factory.insert(:module, vars: [Factory.build(:var_text)])
    _deleted = Factory.insert(:module, deleted_at: DateTime.utc_now())

    assert {:ok, modules} = RenderSourceQuery.list_modules(%{preload: [:vars]})
    assert Enum.map(modules, & &1.id) == [module.id]
    assert [%Brando.Content.Var{}] = hd(modules).vars
  end

  test "lists containers with their configured palettes" do
    palette = Factory.insert(:palette)

    container =
      %Container{
        type: :liquid,
        name: "container",
        namespace: "site",
        code: "{{ content }}",
        palette_id: palette.id
      }
      |> Repo.insert!()

    assert {:ok, containers} = RenderSourceQuery.list_containers(%{preload: [:palette]})
    assert Enum.map(containers, & &1.id) == [container.id]
    assert hd(containers).palette.id == palette.id
  end

  test "lists only non-deleted palettes" do
    palette = Factory.insert(:palette)
    _deleted = Factory.insert(:palette, key: "deleted", deleted_at: DateTime.utc_now())

    assert {:ok, palettes} = RenderSourceQuery.list_palettes()
    assert Enum.map(palettes, & &1.id) == [palette.id]
  end

  defp ids(modules), do: modules |> Enum.map(& &1.id) |> Enum.sort()
end

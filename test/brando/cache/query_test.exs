defmodule Brando.Cache.QueryTest do
  # Eviction acts on the node's query cache across test owners.
  use Brando.ConnCase, async: false

  alias Brando.Cache.Query
  alias Brando.Factory
  alias Brando.Pages
  alias Brando.Pages.{Fragment, Page}
  alias Brando.Tenant
  alias Brando.Test.QueryPause

  setup do
    preserve_query_cache([Page, Fragment])
  end

  test "a generated page lookup fills the exact query key and returns the same page on a hit" do
    page = Factory.insert(:page, status: :published, language: "en", uri: "cached-page")

    args = %{
      matches: %{uri: [page.uri], language: "en"},
      status: :published,
      preload: [:alternate_entries, :vars],
      cache: {:ttl, :infinite}
    }

    query = {:single, Page.__schema__(:source), args}
    key = Query.hash_query(query)
    assert {:miss, ^key, :infinite} = Query.try_cache(query, args.cache)
    assert {:ok, loaded} = Pages.get_page(args)
    assert loaded.id == page.id
    assert {:ok, true} = Cachex.exists?(:query, key)
    assert {:hit, ^loaded} = Query.try_cache(query, args.cache)

    {1, _} = Repo.update_all(from(p in Page, where: p.id == ^page.id), set: [title: "Changed"])
    assert {:ok, ^loaded} = Pages.get_page(args)
    assert {:ok, %{title: "Changed"}} = Pages.get_page(%{args | cache: false})
    assert :no_cache = Query.try_cache(query, false)
    assert :no_cache = Query.try_cache(query, nil)
  end

  test "an expired single is a miss even before the periodic purge" do
    query = {:single, "pages", %{matches: %{id: 1}}}
    key = Query.hash_query(query)
    # Already expired at insertion, without waiting for a timer.
    assert {:ok, true} = Query.put(key, :expired, -1, 1)
    assert {:miss, ^key, 500} = Query.try_cache(query, {:ttl, 500})
  end

  test "a single written without an eviction ID cannot supply a stale hit" do
    query = {:single, "pages", %{matches: %{id: 1}}}
    key = Query.hash_query(query)
    Query.put(key, :untracked, :infinite)

    Query.evict_entry(Page, 1)
    assert {:miss, ^key, :infinite} = Query.try_cache(query, {:ttl, :infinite})
  end

  test "projected singles are cached only when the result includes its ID" do
    fragment = Factory.insert(:fragment, title: "Before")
    args = %{matches: %{id: fragment.id}, cache: {:ttl, :infinite}}
    by_title = Map.put(args, :select, {:struct, [:title]})
    with_id = Map.put(args, :select, [:id, :title])
    query = fn opts -> {:single, Fragment.__schema__(:source), opts} end

    assert {:ok, %Fragment{id: nil, title: "Before"}} = Pages.get_fragment(by_title)
    assert {:miss, key, _} = Query.try_cache(query.(by_title), args.cache)
    assert {:ok, false} = Cachex.exists?(:query, key)
    assert {:ok, %{title: "Before"}} = Pages.get_fragment(%{by_title | select: [:title]})
    assert {:ok, selected} = Pages.get_fragment(with_id)
    assert {:hit, ^selected} = Query.try_cache(query.(with_id), args.cache)

    {1, _} = Repo.update_all(from(f in Fragment, where: f.id == ^fragment.id), set: [title: "After"])
    Query.evict_entry(Fragment, fragment.id)
    assert {:ok, %Fragment{title: "After"}} = Pages.get_fragment(by_title)
    assert {:ok, %{title: "After"}} = Pages.get_fragment(with_id)
  end

  test "replacing a result changes which entry evicts it" do
    key = Query.hash_query({:single, "pages", %{matches: %{uri: ["home"]}}})
    Query.put(key, :previous, :infinite, 1)
    Query.put(key, :current, :infinite, 2)
    assert Query.get(key) == :current

    Query.evict_entry(Page, 1)
    assert Query.get(key) == :current
    Query.evict_entry(Page, 2)
    assert Query.get(key) == nil
  end

  test "list values round-trip unchanged and list eviction leaves singles alone" do
    list = Query.hash_query({:list, "pages", %{}})
    single = Query.hash_query({:single, "pages", %{matches: %{id: 1}}})
    Query.put(list, {:single, 1, :tuple})
    Query.put(single, {:page, 1}, :infinite, 1)
    assert Query.get(list) == {:single, 1, :tuple}

    Query.evict_schema(Page)
    assert Query.get(list) == nil
    assert Query.get(single) == {:page, 1}
    Query.evict_all(Page)
    assert Query.get(single) == nil
  end

  test "entry eviction drops all its variants only in the caller's environment" do
    put_test_env(:tenancy_mode, :multi)
    here = "tenant_acme_production"
    others = ["tenant_acme_preview", "tenant_other_production", nil]
    by_id = {:single, "pages", %{matches: %{id: 1}}}
    by_uri = {:single, "pages", %{matches: %{uri: ["home"]}}}

    for prefix <- [here | others] do
      Tenant.with_prefix(prefix, fn ->
        for query <- [by_id, by_uri] do
          assert {:miss, key, ttl} = Query.try_cache(query, true)
          Query.put(key, {:page, prefix}, ttl, 1)
        end
      end)
    end

    Tenant.with_prefix(here, fn ->
      other = Query.hash_query({:single, "pages", %{matches: %{id: 2}}})
      list = Query.hash_query({:list, "pages", %{}})
      Query.put(other, :other, :infinite, 2)
      Query.put(list, [:page])

      Query.evict_entry(Page, 1)
      for query <- [by_id, by_uri], do: assert({:miss, _, _} = Query.try_cache(query, true))
      assert Query.get(other) == :other
      assert Query.get(list) == [:page]
    end)

    for prefix <- others, query <- [by_id, by_uri] do
      assert {:hit, {:page, ^prefix}} = Tenant.with_prefix(prefix, fn -> Query.try_cache(query, true) end)
    end
  end

  describe "a read that overlaps a write" do
    # Reads in a process of its own, stopped once its query has answered
    defp start_read(read) do
      id = "overlap-#{System.unique_integer([:positive])}"
      event = BrandoIntegration.Repo.config()[:telemetry_prefix] ++ [:query]
      QueryPause.attach(id, event, &if(&1.source == "pages", do: :read))
      on_exit(fn -> :telemetry.detach(id) end)
      test = self()

      reader =
        Task.async(fn ->
          Process.put(id, {test, :read})
          read.()
        end)

      assert_receive {:paused, :read, pid}, 5_000
      {reader, pid}
    end

    defp finish({reader, pid}) do
      send(pid, {:resume, :read})
      Task.await(reader)
    end

    defp cached?(key), do: Cachex.exists?(:query, key) == {:ok, true}

    test "does not keep a page as it was before the write" do
      page = Factory.insert(:page, status: :published, language: "en", uri: "overlap", title: "Original")
      args = %{matches: %{uri: [page.uri], language: "en"}, status: :published, cache: {:ttl, :infinite}}

      reader = start_read(fn -> Pages.get_page(args) end)
      assert {:ok, _} = Pages.update_page(page.id, %{title: "Changed"}, :system)
      assert {:ok, %{title: "Original"}} = finish(reader)

      assert {:ok, %{title: "Changed"}} = Pages.get_page(args)
      assert cached?(Query.hash_query({:single, "pages", args}))
    end

    test "does not keep a list as it was before the write" do
      page = Factory.insert(:page, language: "en", uri: "overlap", title: "Original")
      args = %{filter: %{uri: page.uri}, cache: {:ttl, :infinite}}
      titles = fn -> with {:ok, pages} <- Pages.list_pages(args), do: Enum.map(pages, & &1.title) end

      reader = start_read(titles)
      assert {:ok, _} = Pages.update_page(page.id, %{title: "Changed"}, :system)
      assert finish(reader) == ["Original"]
      assert titles.() == ["Changed"]
      assert cached?(Query.hash_query({:list, "pages", args}))
    end

    test "is left out when it began inside the write's transaction, before the commit" do
      key = Query.hash_query({:list, "pages", %{}})

      {:ok, reader} =
        Brando.Repo.transaction(fn ->
          Query.evict_schema(Page)
          test = self()

          read = fn ->
            send(test, :reading)
            assert_receive :committed, 5_000
            [:before]
          end

          reader = Task.async(fn -> Query.fill(key, :infinite, read) end)
          assert_receive :reading, 5_000
          reader
        end)

      send(reader.pid, :committed)
      assert Task.await(reader) == [:before]
      refute cached?(key)
    end

    test "is left out for every eviction that covers it, and kept through the others" do
      put_test_env(:tenancy_mode, :multi)
      here = "tenant_acme_production"
      other = "tenant_acme_preview"
      reads = [{{:list, "pages", %{}}, [:page]}, {{:single, "pages", %{matches: %{id: 1}}}, {:ok, %{id: 1}}}]

      covering = [
        fn -> Query.evict_schema(Page) end,
        fn -> Query.evict_entry(Page, 1) end,
        fn -> Query.evict_all(Page) end,
        fn -> Query.evict({:ok, %Page{id: 1}}) end,
        fn -> Query.clear() end,
        fn -> Query.clear_all() end,
        # What another node wrote or cleared
        fn -> Query.refresh_node_cache({here, "pages"}) end,
        fn -> Query.refresh_node_cache({:clear, here}) end,
        fn -> Query.refresh_node_cache({:clear, :all}) end
      ]

      others = [
        fn -> Query.evict_all(Fragment) end,
        fn -> Query.refresh_node_cache({other, "pages"}) end,
        fn -> Query.refresh_node_cache({:clear, other}) end,
        fn -> Tenant.with_prefix(nil, fn -> Query.refresh_node_cache({nil, "pages"}) end) end
      ]

      for {evictions, kept?} <- [{covering, false}, {others, true}], evict <- evictions, {query, result} <- reads do
        Tenant.with_prefix(here, fn ->
          Query.clear()
          {:miss, key, ttl} = Query.try_cache(query, true)

          read = fn ->
            evict.()
            result
          end

          assert Query.fill(key, ttl, read) == result
          assert cached?(key) == kept?
        end)
      end
    end
  end
end

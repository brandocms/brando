defmodule BrandoAdmin.SearchLiveTest do
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Catalog, Groups, Migration, Scope}
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Search
  alias Brando.SyncTest.Article

  setup do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
  end

  defp page(user, title, attrs \\ []) do
    page = Factory.insert(:page, Keyword.merge([title: title, creator: user, status: :published, language: :en], attrs))
    :ok = Search.index_entry(Page, page.id)
    page
  end

  defp article(user, title, subtitle) do
    article =
      Repo.insert!(%Article{
        title: title,
        slug: "article-#{System.unique_integer([:positive])}",
        subtitle: subtitle,
        language: :en,
        status: :published,
        creator_id: user.id
      })

    :ok = Search.index_entry(Article, article.id)
    article
  end

  test "searches titles and content, and marks what matched", %{conn: conn, current_user: user} do
    page = page(user, "Example Hotel", meta_description: "A hotel by the fjord in Oslo")
    page(user, "Villa Tide", meta_description: "Nothing to see")

    {:ok, view, _} = live(conn, "/admin/search?q=fjord")

    assert has_element?(view, "h1", "Search")
    assert has_element?(view, "#search-input[value=fjord]")
    assert has_element?(view, ".search-row a[href='/admin/pages/update/#{page.id}'] .search-title", "Example Hotel")
    assert has_element?(view, ".search-row .search-snippet mark", "fjord")
    assert has_element?(view, ".search-row .search-status[data-status=published]", "Published")
    refute has_element?(view, ".search-title", "Villa Tide")
    assert has_element?(view, "#search-results-count", "1 result")
  end

  test "a title or text that looks like markup is shown as text", %{conn: conn, current_user: user} do
    page(user, "<script>alert('x')</script> Example Hotel", meta_description: "<img src=x onerror=alert(1)> fjord")

    {:ok, view, html} = live(conn, "/admin/search?q=example+hotel")

    refute html =~ "<script>alert"
    refute render(view) =~ "<img src=x"
    assert has_element?(view, ".search-title", "<script>alert('x')</script> Example Hotel")

    {:ok, view, _} = live(conn, "/admin/search?q=fjord")
    refute render(view) =~ "<img src=x"
    assert has_element?(view, ".search-snippet mark", "fjord")
  end

  test "filters live in the URL, and only known values count", %{conn: conn, current_user: user} do
    page(user, "Example Hotel published")
    page(user, "Example Hotel draft", status: :draft)
    page(user, "Example Hotel norsk", language: :no)

    {:ok, view, _} = live(conn, "/admin/search?q=example+hotel")
    assert has_element?(view, "#search-results-count", "3 results")
    assert has_element?(view, "#search-type option[value='pages.page']", "(3)")

    view |> form("#search-form", %{q: "example hotel", status: "draft"}) |> render_change()
    assert_patch(view, "/admin/search?q=example+hotel&status=draft")
    assert has_element?(view, ".search-title", "Example Hotel draft")
    refute has_element?(view, ".search-title", "Example Hotel published")

    view |> form("#search-form", %{q: "example hotel", status: "", language: "no"}) |> render_change()
    assert_patch(view, "/admin/search?q=example+hotel&language=no")
    assert has_element?(view, ".search-title", "Example Hotel norsk")
    assert has_element?(view, "#search-results-count", "1 result")

    # Anything else is left out
    {:ok, view, _} = live(conn, "/admin/search?q=example+hotel&status=gone&language=xx&type=evil&sort=drop&page=-3")
    assert has_element?(view, "#search-results-count", "3 results")
    assert has_element?(view, "#search-sort option[value=relevance][selected]")
  end

  test "pages of twenty", %{conn: conn, current_user: user} do
    for n <- 1..23, do: page(user, "Example Hotel #{n}")

    {:ok, view, _} = live(conn, "/admin/search?q=example+hotel")
    assert view |> element("#search-list") |> render() |> String.split("search-row-body") |> length() == 21
    assert has_element?(view, ".search-pages a[aria-current=page]", "1")

    view |> element(".search-pages a[rel=next]") |> render_click()
    assert_patch(view, "/admin/search?q=example+hotel&page=2")
    assert view |> element("#search-list") |> render() |> String.split("search-row-body") |> length() == 4
  end

  test "before a search and when nothing matches", %{conn: conn, current_user: user} do
    page(user, "Example Hotel")

    {:ok, view, _} = live(conn, "/admin/search")
    assert has_element?(view, "#search-start")

    {:ok, view, _} = live(conn, "/admin/search?q=zzqx")
    assert has_element?(view, "#search-none", "zzqx")
    refute has_element?(view, "#search-empty-index")
  end

  # With a sort and a status: joining once turned them into atoms that were
  # not loaded yet on the first search after boot (63a324045)
  test "an empty index says so, and where to rebuild it", %{conn: conn} do
    {:ok, view, _} = live(conn, "/admin/search?q=example+hotel&sort=updated&status=draft")
    assert has_element?(view, "#search-sort option[value=updated][selected]")
    refute has_element?(view, "#search-none")
    assert has_element?(view, "#search-empty-index a[href='/admin/config/utils#utils-search-index']")
  end

  test "the title is set before the socket connects", %{conn: conn} do
    html = conn |> get("/admin/search", %{"q" => "fjord"}) |> html_response(200)
    assert html =~ ~r/<title[^>]*>\s*Search: fjord/
  end

  test "types with the same plural are told apart by their domain" do
    types = [
      %{key: "pages.page", schema: Page, label: "Categories", icon: "file"},
      %{key: "synctest.article", schema: Article, label: "Categories", icon: "file"},
      %{key: "other", schema: Page, label: "Articles", icon: "file"}
    ]

    assert Enum.map(BrandoAdmin.Search.disambiguate(types), & &1.label) == [
             "Categories · Pages",
             "Categories · SyncTest",
             "Articles"
           ]
  end

  test "the domain that tells types apart is translated as the sidebar translates it" do
    types = [
      %{key: "pages.page", schema: Page, label: "Kategorier", icon: "file"},
      %{key: "synctest.article", schema: Article, label: "Kategorier", icon: "file"}
    ]

    Gettext.put_locale("no")

    assert Enum.map(BrandoAdmin.Search.disambiguate(types), & &1.label) == [
             "Kategorier · Sider",
             "Kategorier · SyncTest"
           ]
  end

  describe "with groups" do
    setup %{current_user: owner} do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Migration.run()
      editor = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
      %{scope: Scope.standalone(owner), editor: editor}
    end

    defp grant(c, keys) do
      {:ok, group} = Groups.create(c.scope, %{name: "Search #{System.unique_integer([:positive])}"}, keys)
      {:ok, :ok} = Groups.add_member(c.scope, group.id, c.editor.id)
      group
    end

    test "a type the user may not read gives no results or counts, even when filtered for", c do
      page = page(c.current_user, "Lighthouse page")
      article(c.current_user, "Lighthouse article", "By the lighthouse")

      grant(c, [Catalog.get(:access, :backend).key, Catalog.get(:read, Page).key, Catalog.get(:update, Page).key])
      conn = log_in_user(build_conn(), c.editor)

      {:ok, view, _} = live(conn, "/admin/search?q=lighthouse")
      assert has_element?(view, "#search-results-count", "1 result")
      assert has_element?(view, ".search-row a[href='/admin/pages/update/#{page.id}']")
      refute has_element?(view, ".search-title", "Lighthouse article")
      refute has_element?(view, "#search-type option[value='synctest.article']")
      assert has_element?(view, "#search-type option", "(1)")

      {:ok, view, _} = live(conn, "/admin/search?q=lighthouse&type=synctest.article")
      refute has_element?(view, ".search-title", "Lighthouse article")
      assert has_element?(view, "#search-results-count", "1 result")

      # Text only in the article's content finds nothing either
      {:ok, view, _} = live(conn, "/admin/search?q=by+the+lighthouse")
      refute has_element?(view, ".search-title", "Lighthouse article")
    end

    test "an empty index sends someone without Utilities to an administrator", c do
      grant(c, [Catalog.get(:access, :backend).key, Catalog.get(:read, Page).key])

      {:ok, view, _} = live(log_in_user(build_conn(), c.editor), "/admin/search?q=lighthouse")
      assert has_element?(view, "#search-empty-index", "Ask an administrator")
      refute has_element?(view, "#search-empty-index a")
    end

    test "an entry the user may read but not edit is listed without a link", c do
      page(c.current_user, "Lighthouse page")
      grant(c, [Catalog.get(:access, :backend).key, Catalog.get(:read, Page).key])

      {:ok, view, _} = live(log_in_user(build_conn(), c.editor), "/admin/search?q=lighthouse")
      assert has_element?(view, ".search-row div.search-row-body .search-title", "Lighthouse page")
      refute has_element?(view, ".search-row a.search-row-body")
    end
  end

  describe "Utilities" do
    test "rebuilds the index and says how many entries it holds, and when", %{conn: conn, current_user: user} do
      Factory.insert(:page, title: "Never indexed", creator: user)
      {:ok, view, _} = live(conn, "/admin/config/utils")
      assert has_element?(view, "#utils-search-index-state", "0 entries in the index")
      assert has_element?(view, "#utils-search-index-rebuilt.utils-empty-status", "Never rebuilt")

      view |> element("#utils-search-index button", "Rebuild search index") |> render_click()
      assert has_element?(view, "#utils-search-index-state", "1 entry in the index")
      assert Repo.aggregate(from(d in Brando.Search.Document, where: d.title == "Never indexed"), :count) == 1

      Gettext.put_locale(Brando.Gettext, "en")
      rebuilt = "Last rebuilt: " <> BrandoAdmin.Dates.long(Search.rebuilt_at())
      assert has_element?(view, "#utils-search-index-rebuilt", rebuilt)
      refute has_element?(view, "#utils-search-index-rebuilt.utils-empty-status")
    end

    test "says when the index was last rebuilt", %{conn: conn} do
      :ok = Search.Indexer.mark_rebuilt(~U[2026-10-01 08:30:00Z])
      {:ok, view, _} = live(conn, "/admin/config/utils")

      Gettext.put_locale(Brando.Gettext, "en")
      expected = "Last rebuilt: " <> BrandoAdmin.Dates.long(~U[2026-10-01 08:30:00Z])
      assert has_element?(view, "#utils-search-index-rebuilt", expected)
      assert has_element?(view, "#utils-search-index-state", "0 entries in the index")
    end
  end
end

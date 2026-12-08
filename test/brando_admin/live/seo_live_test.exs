defmodule BrandoAdmin.Sites.SEOLiveTest do
  # Not async: it configures Brando.AI and analytics in the application
  # environment, and refreshes the SEO cache, which are the node's
  use Brando.LiveCase, async: false

  alias Brando.Sites.Redirects

  alias Brando.Factory
  alias Brando.Pages

  # Tests reload the SEO cache and audit structured data from their own rows,
  # which roll back.
  setup do
    preserve_cache([:seo, {:seo_structured_data, "en", Brando.SEO.StructuredData.schemas()}])
  end

  test "the settings tab renders the form and the content tab audits on demand", %{conn: conn} do
    user = Factory.insert(:random_user)

    {:ok, _} =
      Pages.create_page(
        %{title: "Audited page", uri: "audited", language: "en", template: "default.html", status: :published},
        user
      )

    {:ok, view, html} = live(conn, "/admin/config/seo")
    assert html =~ "seo_form"
    assert has_element?(view, "nav.seo-tabs button[aria-current=page]", "Settings")

    view |> element("nav.seo-tabs button", "Content SEO") |> render_click()
    assert_patch(view, "/admin/config/seo?tab=content")

    html = render_async(view, 5_000)
    assert html =~ "Audited page"
    assert has_element?(view, ".seo-audit-table")
    assert has_element?(view, ".seo-stats")

    view |> element("button.seo-row-toggle", "Details") |> render_click()
    assert has_element?(view, ".seo-audit-details .seo-check-table tr[data-status=fail]")
  end

  test "the content tab counts structured data issues site-wide and links to the inspector", %{conn: conn} do
    Brando.Test.Support.put_test_env(Brando.JSONLDTest,
      products: [%Brando.JSONLDTest.Product{id: 42, title: "Teapot", slug: "teapot", sku: "T-1"}]
    )

    {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
    render_async(view, 5_000)
    # Fresh, whatever an earlier test left in the cache.
    view |> element(".seo-audit button[phx-click=rerun_audit]") |> render_click()
    render_async(view, 5_000)

    assert has_element?(view, "#seo-structured-data [data-testid=structured-data-errors] dd", "1")
    assert has_element?(view, "#seo-structured-data tr.seo-structured-data-row", "Teapot")
    assert has_element?(view, "#seo-structured-data td.seo-structured-data-issue", "offers.price")

    # This blueprint has no admin form to open.
    refute has_element?(view, "#seo-structured-data tr.seo-structured-data-row a.seo-row-action")

    # What was checked, per type, and what was left out and why
    assert has_element?(view, "#seo-structured-data [data-testid=structured-data-types] li", ~r/Products\s+1/)
    assert has_element?(view, "#seo-structured-data [data-testid=structured-data-types] li", "Pages")
    assert has_element?(view, "#seo-structured-data [data-testid=structured-data-unchecked] li", "no page of its own")
    assert has_element?(view, "#seo-structured-data [data-testid=structured-data-unchecked] li", "list_posts/1")
  end

  test "a listing-only schema's entries are audited without a link to an editor", %{conn: conn} do
    alias Brando.ListingOnlyTest.Placement

    refute Brando.Blueprint.admin_editor?(Placement)

    shared = "A window seat, shared by both placements."

    Brando.Test.Support.put_test_env(Brando.ListingOnlyTest,
      placements: [
        %Placement{id: 1, title: "Window", slug: "window", meta_description: shared},
        %Placement{id: 2, title: "Aisle", slug: "aisle", meta_description: shared}
      ]
    )

    {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
    render_async(view, 5_000)
    # Fresh, whatever an earlier test left in the cache.
    view |> element(".seo-audit button[phx-click=rerun_audit]") |> render_click()
    render_async(view, 5_000)

    assert has_element?(view, ".seo-audit-table tr.seo-audit-row", "Window")
    assert has_element?(view, ".seo-duplicate li", "Aisle")
    refute has_element?(view, ".seo-duplicate li a")

    view |> element(~s(button.seo-row-toggle[phx-value-key="Brando-ListingOnlyTest-Placement-1"])) |> render_click()
    assert has_element?(view, ".seo-audit-details .seo-search-preview", "/placements/window")
    refute has_element?(view, ".seo-audit-details .seo-preview-actions a[href]")
  end

  test "a recorded 404 matching an entry's slug can become a redirect", %{conn: conn} do
    user = Factory.insert(:random_user)
    Brando.Cache.SEO.set()

    {:ok, page} =
      Pages.create_page(
        %{title: "Moved page", uri: "moved-page", language: "en", template: "default.html", status: :published},
        user
      )

    Brando.Sites.FourOhFour.add_404(%Plug.Conn{path_info: ["blog", "moved-page"]})

    {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
    html = render_async(view, 5_000)
    assert html =~ "/blog/moved-page"

    view |> element(~s(.seo-redirects button[phx-value-from="/blog/moved-page"])) |> render_click()

    redirects = Brando.Cache.SEO.get("en").redirects

    assert Enum.any?(
             redirects,
             &(&1.from == "/blog/moved\\-page$" and &1.to == Brando.Pages.Page.__absolute_url__(page) and &1.code == 301)
           )

    refute render(view) =~ ~s(phx-value-from="/blog/moved-page")
    refute Enum.any?(Brando.Sites.FourOhFour.list(), &(&1.url == "/blog/moved-page"))
  end

  # The URL is a visitor's: stored as a pattern, `/blog(/moved-page` failed
  # every later 404 in its language, and nested repeats made each one slow
  test "a visitor's 404 becomes a redirect for that exact path, never a pattern", %{conn: conn} do
    user = Factory.insert(:random_user)
    Brando.Cache.SEO.set()

    {:ok, page} =
      Pages.create_page(
        %{title: "Moved page", uri: "moved-page", language: "en", template: "default.html", status: :published},
        user
      )

    Brando.Sites.FourOhFour.add_404(%Plug.Conn{path_info: ["blog(", "moved-page"]})

    {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
    render_async(view, 5_000)
    view |> element(~s(.seo-redirects button[phx-value-from="/blog(/moved-page"])) |> render_click()

    assert Enum.any?(Brando.Cache.SEO.get("en").redirects, &(&1.from == "/blog\\(/moved\\-page$"))

    to = Brando.Pages.Page.__absolute_url__(page)
    assert Redirects.test_redirect(["blog(", "moved-page"], "en") == {:ok, {:redirect, {to, 301}}}
    assert Redirects.test_redirect(["nothing-here"], "en") == {:error, {:redirects, :no_match}}
    assert Redirects.test_redirect(["blog", "moved-page"], "en") == {:error, {:redirects, :no_match}}
  end

  test "a 404 can be added to the form's redirects, and bot probes are folded away", %{conn: conn} do
    Brando.Cache.SEO.set()
    Brando.Sites.FourOhFour.add_404(%Plug.Conn{path_info: ["projects", "old-case"]})
    Brando.Sites.FourOhFour.add_404(%Plug.Conn{path_info: ["wp-login.php"]})

    # A scanner names the URL it probes as the referrer; a real page's path
    for referrer <- ["http://example.com/team", "https://64.227.71.155/team/"] do
      %Plug.Conn{path_info: ["team"]}
      |> Plug.Conn.put_req_header("referer", referrer)
      |> Brando.Sites.FourOhFour.add_404()
    end

    {:ok, view, _html} = live(conn, "/admin/config/seo")
    render_async(view, 5_000)

    assert has_element?(view, ~s(.seo-not-found-probes td), "/wp-login.php")
    refute has_element?(view, ~s(button[phx-click="redirect_404"][phx-value-url="/wp-login.php"]))
    assert has_element?(view, ~s(.seo-not-found-probes td), "/team")
    refute has_element?(view, ".seo-not-found-referrer")

    view |> element(~s(button[phx-click="redirect_404"][phx-value-url="/projects/old-case"])) |> render_click()
    html = render(view)

    # A new, unsaved row in the form, not a write behind its back.
    # The exact path, escaped as a confirmed permalink's is
    assert html =~ ~r/name="[^"]*\[redirects\]\[\d+\]\[from\]"[^>]*value="\/projects\/old\\-case\$"/
    assert has_element?(view, ".seo-not-found-added")
    refute Enum.any?(Brando.Cache.SEO.get("en").redirects || [], &(&1.from == "/projects/old-case"))
  end

  test "the content types to check are a labelled checkbox group, every type until changed", %{conn: conn} do
    user = Factory.insert(:random_user)

    {:ok, _} =
      Pages.create_page(
        %{title: "Draft page", uri: "draft-audit", language: "en", template: "default.html", status: :draft},
        user
      )

    {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
    render_async(view, 5_000)

    assert has_element?(view, "#seo-audit-scope fieldset > legend", "Content types to check")
    assert has_element?(view, "#seo-audit-type-brando-pages-page[checked]")
    document = view |> render() |> Floki.parse_document!()
    offered = Floki.find(document, "#seo-audit-scope fieldset input[type=checkbox]")
    assert offered != []
    assert Floki.find(document, "#seo-audit-scope fieldset input[type=checkbox][checked]") == offered
    refute has_element?(view, "#seo-audit-include-drafts[checked]")
    refute render(view) =~ "Draft page"

    view
    |> form("#seo-audit-scope", %{"schemas" => ["", "Brando.Pages.Page"], "include_drafts" => "true"})
    |> render_change()

    assert render_async(view, 5_000) =~ "Draft page"
    assert has_element?(view, "#seo-audit-include-drafts[checked]")
    # The first problem by name, the rest counted in words
    assert has_element?(view, ".seo-audit-row td", ~r/ \+\d+ more/)

    view |> form("#seo-audit-scope", %{"schemas" => [""], "include_drafts" => "false"}) |> render_change()
    render_async(view, 5_000)
    refute has_element?(view, "#seo-audit-type-brando-pages-page[checked]")

    # Only the types the audit offers count
    render_hook(view, "audit_scope", %{"schemas" => ["Not.A.Schema"]})
    render_async(view, 5_000)
    refute has_element?(view, "#seo-audit-scope fieldset input[checked]")
  end

  test "opening the content tab directly runs the audit", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
    html = render_async(view, 5_000)
    assert html =~ "seo-audit"
    refute html =~ "seo_form"
  end

  # A change of permissions has the view's entry form draw its fields again
  # (`BrandoAdmin.Authorization`), which this tab does not mount
  test "a change of permissions leaves the content tab open", %{conn: conn} do
    Brando.Test.Support.put_test_env(:authorization_mode, :groups)
    Brando.Test.Support.put_test_env(:tenancy_mode, :none)
    keys = for action <- [:read, :create, :update], do: Brando.Authorization.Catalog.get(action, Brando.Sites.SEO).key
    {conn, _user} = Brando.Test.Users.log_in_as(conn, permissions: keys)
    {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
    render_async(view, 5_000)

    send(view.pid, {:authorization_changed, :all})

    assert render(view) =~ "seo-audit"
    assert Process.alive?(view.pid)
  end

  describe "traffic" do
    test "figures, sorting and a page's searches, when the sources are configured", %{conn: conn} do
      user = Factory.insert(:random_user)

      {:ok, busy} =
        Pages.create_page(
          %{title: "Busy page", uri: "busy-page", language: "en", template: "default.html", status: :published},
          user
        )

      {:ok, _quiet} =
        Pages.create_page(
          %{title: "Quiet page", uri: "quiet-page", language: "en", template: "default.html", status: :published},
          user
        )

      path = Brando.SEO.Analytics.path(Pages.Page.__absolute_url__(busy))
      Brando.Cache.del({:seo_analytics_queries, 28, "https://stub.test" <> path})

      Brando.AnalyticsStub.configure(
        pages: %{path => %{visitors: 1200, clicks: 2, impressions: 900, ctr: 0.0022, position: 5.0}},
        queries: [%{query: "busy things", clicks: 2, impressions: 700, ctr: 0.003, position: 4.2}]
      )

      {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
      render_async(view, 5_000)

      assert has_element?(view, ".seo-sources", "Plausible (stub.test)")
      assert has_element?(view, ".seo-sources", "Google Search Console (sc-domain:stub.test)")
      assert has_element?(view, ".seo-audit-table th", "Visitors")
      assert has_element?(view, ".seo-stats", "Low click-through")

      view |> element(".seo-sort button[phx-value-sort=visitors]") |> render_click()
      assert has_element?(view, ".seo-sort button[phx-value-sort=visitors][aria-pressed=true]")
      # Most visited first.
      assert view |> element(".seo-audit-table tbody tr.seo-audit-row:first-child") |> render() =~ "Busy page"

      view |> element(".seo-audit-table tbody tr.seo-audit-row:first-child button.seo-row-toggle") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, ".seo-traffic dd", "1200")
      assert has_element?(view, ".seo-queries td", "busy things")
      assert has_element?(view, ".seo-check-table tr[data-status=warn]", "Search click-through")
    end

    test "nothing about traffic shows when no source is configured", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
      render_async(view, 5_000)

      refute has_element?(view, ".seo-sources")
      refute has_element?(view, ".seo-audit-table th", "Visitors")
    end
  end

  describe "AI actions" do
    test "a site without an AI provider gets the audit and none of the actions", %{conn: conn} do
      user = Factory.insert(:random_user)

      {:ok, _} =
        Pages.create_page(
          %{title: "Unassisted", uri: "unassisted", language: "en", template: "default.html", status: :published},
          user
        )

      {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
      html = render_async(view, 5_000)

      assert html =~ "Unassisted"
      refute has_element?(view, ".seo-context-picker")

      view |> element("button.seo-row-toggle", "Details") |> render_click()
      refute has_element?(view, "button[phx-click=generate_description]")
      refute has_element?(view, "button[phx-click=critique]")
      refute has_element?(view, ".seo-batch")
    end

    test "a configured site can pick what the prompt reads, and store it", %{conn: conn} do
      configure_ai()
      user = Factory.insert(:random_user)

      {:ok, _} =
        Pages.create_page(
          %{title: "Assisted", uri: "assisted", language: "en", template: "default.html", status: :published},
          user
        )

      {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
      render_async(view, 5_000)

      assert has_element?(view, ".seo-context-picker")
      view |> element(".seo-context-summary") |> render_click()
      # What Brando.Pages.Page declares through `trait :meta, ai_prompts: [...]`.
      assert has_element?(view, ".seo-context-picker .seo-chip[aria-pressed=true]", "blocks")

      view
      |> element(".seo-context-picker .seo-chip[phx-value-field=blocks]")
      |> render_click()

      refute has_element?(view, ".seo-context-picker .seo-chip[aria-pressed=true]", "blocks")
      assert Brando.SEO.Generate.stored_context_fields(Brando.Pages.Page, "en") == [:title, :language]
      # Picking a field must not collapse the panel it was picked in.
      assert has_element?(view, ".seo-context-summary[aria-expanded=true]")

      view |> element("button.seo-row-toggle", "Details") |> render_click()
      assert has_element?(view, "button[phx-click=generate_description]", "Write description")
    end

    test "missing descriptions are written in bulk and saved only once accepted", %{conn: conn} do
      configure_ai()
      Brando.AIStub.reply(fn prompt -> if prompt =~ "Bulk first", do: "About the first", else: "About the second" end)
      user = Factory.insert(:random_user)

      pages =
        for {title, uri} <- [{"Bulk first", "bulk-first"}, {"Bulk second", "bulk-second"}] do
          {:ok, page} =
            Pages.create_page(
              %{title: title, uri: uri, language: "en", template: "default.html", status: :published},
              user
            )

          page
        end

      {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
      render_async(view, 5_000)

      assert has_element?(view, ".seo-batch")
      view |> element(".seo-batch button[phx-click=confirm_batch]") |> render_click()
      view |> element(".seo-batch button[phx-click=start_batch]") |> render_click()

      # Oban runs inline in tests, so the suggestions are written by now.
      render_async(view, 5_000)
      assert has_element?(view, ".ai-suggestion[data-status=pending]", "Bulk first")
      assert has_element?(view, ".ai-suggestion textarea", "About the second")
      # Nothing is waiting any more, so there is nothing left to offer.
      refute has_element?(view, ".seo-batch")

      # The batch reported as one piece of work, shown here rather than as a toast
      BrandoAdmin.Work.Registry.sync()

      assert has_element?(
               view,
               ~s(.work-status[data-work-id="seo-descriptions"][data-status="finished"]),
               "Descriptions are ready for review"
             )

      assert Enum.all?(pages, &(description(&1) == nil))

      [first, second] = Brando.SEO.Suggestions.list_open("en")

      view
      |> form("#suggestion-#{first.id} form", %{"text" => "Edited before saving"})
      |> render_submit()

      render_async(view, 5_000)
      assert description(Enum.find(pages, &(&1.id == first.entry_id))) == "Edited before saving"
      refute has_element?(view, "#suggestion-#{first.id}")

      view |> element(".ai-suggestions button[phx-click=accept_all_suggestions]") |> render_click()
      render_async(view, 5_000)

      assert description(Enum.find(pages, &(&1.id == second.entry_id))) == "About the second"
      refute has_element?(view, ".ai-suggestions")
    end

    test "an entry's meta can be reviewed by AI, advisory only", %{conn: conn} do
      configure_ai()
      Brando.AIStub.reply("- The description is generic.\n- It repeats the title.\n- Name the city.\n- A fourth point")
      user = Factory.insert(:random_user)

      {:ok, page} =
        Pages.create_page(
          %{
            title: "Reviewed",
            uri: "reviewed",
            language: "en",
            template: "default.html",
            status: :published,
            meta_description: "Reviewed page with a description"
          },
          user
        )

      {:ok, view, _html} = live(conn, "/admin/config/seo?tab=content")
      render_async(view, 5_000)

      view |> element("button.seo-row-toggle", "Details") |> render_click()
      view |> element("button[phx-click=critique]") |> render_click()
      render_async(view, 5_000)

      assert has_element?(view, ".seo-critique li", "The description is generic.")
      assert has_element?(view, ".seo-critique li", "Name the city.")
      refute has_element?(view, ".seo-critique li", "A fourth point")
      assert description(page) == "Reviewed page with a description"
    end
  end

  defp description(page) do
    {:ok, page} = Pages.get_page(%{matches: %{id: page.id}})
    page.meta_description
  end

  defp configure_ai, do: Brando.AIStub.configure()
end

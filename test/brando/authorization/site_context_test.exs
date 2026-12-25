defmodule Brando.Authorization.SiteContextTest do
  # Not async: writes the shared and tenant caches
  use Brando.ConnCase
  import Phoenix.LiveViewTest
  alias Brando.Authorization.{Boundary, Groups, Media, Migration, Scope}
  alias Brando.AuthorizationTestResources.Page, as: PolicyPage
  alias Brando.Content
  alias Brando.Content.Identifier
  alias Brando.Factory
  alias Brando.Pages
  alias Brando.Pages.Page
  alias Brando.Search.{Document, Indexer, Query}
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias BrandoAdmin.Components.Content.SelectIdentifier
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog

  setup do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :multi)
    Tenant.put_prefix(nil)
    Boundary.put_scope(nil)
    owner = Factory.insert(:random_user, role: :superuser)
    user = Factory.insert(:random_user, role: :editor)
    page = Factory.insert(:page, title: "Public original", status: :draft)
    alpha = site("Authorization Alpha", "authorization-alpha")
    beta = site("Authorization Beta", "authorization-beta")
    alpha_live = environment(alpha, "production")
    alpha_stage = environment(alpha, "staging")
    beta_live = environment(beta, "production")
    {:ok, _} = Migration.run()
    owner_scope = Scope.site(owner, alpha, alpha_live)

    {:ok, group} =
      Groups.create(owner_scope, %{name: "Alpha editors"}, [
        "brando.admin.access",
        "brando.pages.read",
        "brando.pages.update",
        "brando.files.read",
        "brando.files.create"
      ])

    {:ok, :ok} = Groups.add_member(owner_scope, group.id, user.id)

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Boundary.put_scope(nil)
      Tenant.Cache.clear()
    end)

    %{
      owner: owner,
      user: user,
      page: page,
      alpha: alpha,
      beta: beta,
      live: Scope.site(user, alpha, alpha_live),
      staging: Scope.site(user, alpha, alpha_stage),
      beta_scope: Scope.site(user, beta, beta_live),
      group: group
    }
  end

  test "identical record IDs are read from only the authorized environment", c do
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id), [set: [title: "Alpha production"]], prefix: c.live.prefix)
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id), [set: [title: "Alpha staging"]], prefix: c.staging.prefix)

    for {scope, title} <- [{c.live, "Alpha production"}, {c.staging, "Alpha staging"}] do
      Boundary.with_scope(scope, fn ->
        assert {:ok, page} = Pages.get_page(c.page.id)
        assert page.title == title
        assert page.__meta__.prefix == scope.prefix
      end)
    end

    # As an admin request in the other site sets both
    Tenant.with_prefix(c.beta_scope.prefix, fn ->
      Boundary.with_scope(c.beta_scope, fn ->
        assert {:ok, []} = Pages.list_pages(%{})
        assert {:error, {:page, :not_found}} = Pages.get_page(c.page.id)
      end)
    end)
  end

  describe "identifier reads" do
    setup c do
      id = Repo.insert!(%Identifier{schema: Page, entry_id: c.page.id, title: "Public"}).id

      for {scope, title} <- [{c.live, "Alpha live"}, {c.staging, "Alpha staging"}, {c.beta_scope, "Beta live"}] do
        Repo.insert!(%Identifier{id: id, schema: Page, entry_id: c.page.id, title: title}, prefix: scope.prefix)
      end

      %{identifier_id: id}
    end

    test "both pickers read the authorized environment with a matching, different or absent tenant", c do
      for {scope, title} <- [{c.live, "Alpha live"}, {c.staging, "Alpha staging"}],
          prefix <- [c.live.prefix, c.staging.prefix, c.beta_scope.prefix, nil] do
        with_context(scope, prefix, fn ->
          for schemas <- [Page, [Page]] do
            assert {:ok, [identifier]} = Content.list_identifiers(schemas, %{})
            assert identifier.id == c.identifier_id
            assert identifier.title == title
            assert identifier.__meta__.prefix == scope.prefix
          end

          assert Tenant.current_prefix() == prefix
        end)
      end
    end

    test "missing sources and denied sites stay hidden even when the ambient site has a readable page", c do
      Repo.delete!(c.page, prefix: c.staging.prefix)

      for scope <- [c.staging, c.beta_scope], prefix <- [scope.prefix, c.live.prefix, nil] do
        with_context(scope, prefix, fn ->
          assert {:ok, []} = Content.list_identifiers(Page, %{})
          assert {:ok, []} = Content.list_identifiers([Page], %{})
          assert {:error, {:identifier, :not_found}} = Content.get_identifier(c.identifier_id)
        end)
      end
    end

    test "the list and single lookups return the same scoped metadata", c do
      with_context(c.live, c.beta_scope.prefix, fn ->
        assert {:ok, [identifier]} = Content.list_identifiers()
        assert identifier.title == "Alpha live"
        assert identifier.__meta__.prefix == c.live.prefix
        assert {:ok, [^identifier]} = Content.list_identifiers(%{})
        assert {:ok, [^identifier]} = Content.list_identifiers([c.identifier_id])
        assert {:ok, ^identifier} = Content.get_identifier(c.identifier_id)
        assert Content.get_identifier!(c.identifier_id) == identifier
      end)
    end

    test "an invalid or missing environment yields nothing, even for a public source", c do
      user = Repo.insert!(%Identifier{schema: Brando.Users.User, entry_id: c.owner.id}, prefix: c.live.prefix)

      scopes = [
        Scope.installation(c.owner),
        Scope.site(c.owner, c.alpha),
        %{c.live | environment_id: c.staging.environment_id},
        %{c.live | prefix: "tenant_missing_production"}
      ]

      for scope <- scopes, prefix <- [c.live.prefix, nil] do
        with_context(scope, prefix, fn ->
          assert {:ok, []} = Content.list_identifiers()
          assert {:ok, []} = Content.list_identifiers([Page, Brando.Users.User], %{})
          assert is_nil(Content.get_identifier!(user.id))
        end)
      end
    end

    test "a custom sort cannot replace the scope or count hidden records before pagination", c do
      join_group!(Scope.site(c.owner, c.alpha), c.user, ~w(brando.admin.access authorization.policy_pages.read))

      Repo.update_all(from(p in Page, where: p.id == ^c.page.id), [set: [creator_id: c.user.id]],
        prefix: c.staging.prefix
      )

      for scope <- [c.live, c.staging] do
        Repo.insert!(%Identifier{schema: PolicyPage, entry_id: c.page.id, title: "A first"}, prefix: scope.prefix)
      end

      order = fn query ->
        from(i in Ecto.Query.exclude(query, :where), prefix: ^c.staging.prefix, order_by: i.title)
      end

      with_context(c.staging, c.staging.prefix, fn ->
        assert {:ok, [%{title: "A first"}]} = Content.list_identifiers(PolicyPage, %{})
      end)

      with_context(c.live, c.staging.prefix, fn ->
        opts = %{order: order, limit: 1}
        assert {:ok, []} = Content.list_identifiers(PolicyPage, opts)
        assert {:ok, [%{title: "Alpha live"}]} = Content.list_identifiers([PolicyPage, Page], opts)

        assert {:ok, %{entries: [%{title: "Alpha live"}], pagination_meta: %{total_entries: 1}}} =
                 Content.list_identifiers(Map.put(opts, :paginate, true))
      end)
    end

    test "ordering a distinct subquery keeps its identifiers in the authorized environment", c do
      order = fn query ->
        distinct = from(i in query, prefix: ^c.staging.prefix, distinct: i.entry_id)
        from(i in Ecto.Query.subquery(distinct), order_by: i.title)
      end

      with_context(c.live, c.staging.prefix, fn ->
        opts = %{order: order}
        assert {:ok, [%{title: "Alpha live"} = live]} = Content.list_identifiers(Page, opts)
        assert live.__meta__.prefix == c.live.prefix
        assert {:ok, [^live]} = Content.list_identifiers([Page], opts)
        assert {:ok, [^live]} = Content.list_identifiers(opts)
      end)
    end

    test "a CTE named after the identifier table reads the table in the authorized environment", c do
      import Ecto.Query, only: [from: 1, from: 2, with_cte: 3]

      for prefix <- [nil, c.live.prefix, c.staging.prefix] do
        order = fn query ->
          distinct = from(i in query, prefix: ^prefix, distinct: i.entry_id, select_merge: %{url: "/ranked"})
          ranked = from(i in {"content_identifiers", Identifier})

          from(i in {"ranked", Identifier}, order_by: i.title)
          |> with_cte("content_identifiers", as: ^distinct)
          |> with_cte("ranked", as: ^ranked)
        end

        with_context(c.live, c.staging.prefix, fn ->
          opts = %{order: order}
          assert {:ok, [%{title: "Alpha live", url: "/ranked"} = live]} = Content.list_identifiers(Page, opts)
          assert live.__meta__.prefix == c.live.prefix
          assert {:ok, [^live]} = Content.list_identifiers([Page], opts)
          assert {:ok, [^live]} = Content.list_identifiers(opts)
        end)
      end
    end

    test "direct and chained CTEs keep the identifier and its source policy in the authorized environment", c do
      import Ecto.Query, only: [from: 1, from: 2, with_cte: 3]

      join_group!(Scope.site(c.owner, c.alpha), c.user, ~w(brando.admin.access authorization.policy_pages.read))
      page = from(p in Page, where: p.id == ^c.page.id)
      identifier = from(i in Identifier, where: i.id == ^c.identifier_id)

      for {scope, creator} <- [{c.live, c.user}, {c.staging, c.owner}] do
        Repo.update_all(page, [set: [creator_id: creator.id]], prefix: scope.prefix)
        Repo.update_all(identifier, [set: [schema: PolicyPage]], prefix: scope.prefix)
      end

      direct = fn query ->
        distinct = from(i in query, prefix: ^c.staging.prefix, distinct: i.entry_id)
        from(i in {"ranked", Identifier}, order_by: i.title) |> with_cte("ranked", as: ^distinct)
      end

      chained = fn query ->
        distinct = from(i in query, prefix: ^c.staging.prefix, distinct: i.entry_id)
        ranked = from(i in {"base", Identifier})

        from(i in {"ranked", Identifier}, order_by: i.title)
        |> with_cte("base", as: ^distinct)
        |> with_cte("ranked", as: ^ranked)
      end

      assert_scoped_order(c, direct)
      assert_scoped_order(c, chained)
    end

    defp assert_scoped_order(c, order) do
      opts = %{order: order}

      with_context(c.live, c.staging.prefix, fn ->
        assert {:ok, [%{title: "Alpha live"} = live]} = Content.list_identifiers(PolicyPage, opts)
        assert live.__meta__.prefix == c.live.prefix
        assert {:ok, [^live]} = Content.list_identifiers([PolicyPage], opts)
        assert {:ok, [^live]} = Content.list_identifiers(opts)
      end)

      with_context(c.staging, c.live.prefix, fn ->
        assert {:ok, []} = Content.list_identifiers(PolicyPage, opts)
        assert {:ok, []} = Content.list_identifiers([PolicyPage], opts)
        assert {:ok, []} = Content.list_identifiers(opts)
      end)
    end

    test "a subquery follows enclosing identifier CTEs and leaves a joined CTE's prefix alone", c do
      import Ecto.Query, only: [from: 1, from: 2, subquery: 1, with_cte: 3]

      staged = from(i in Identifier, prefix: ^c.staging.prefix)
      ranked = from(i in "base", select: map(i, ^Identifier.__schema__(:fields)), order_by: i.title)
      sorted = from(i in {"ranked", Identifier}) |> with_cte("ranked", as: ^ranked)

      query =
        from(i in subquery(sorted),
          join: s in {"staged", Identifier},
          on: s.id == i.id,
          where: s.title == "Alpha staging"
        )
        |> with_cte("base", as: ^staged)
        |> with_cte("staged", as: ^staged)

      with_context(c.live, c.staging.prefix, fn ->
        assert [%{title: "Alpha live"}] = query |> Boundary.identifiers([Page]) |> Repo.all()
      end)
    end

    test "identifier presence and an empty search index require backend access to the selected site", c do
      with_context(c.live, c.beta_scope.prefix, fn ->
        assert Boundary.identifier_exists?(c.identifier_id)
        assert Boundary.search_index_empty?()
      end)

      with_context(c.beta_scope, c.live.prefix, fn ->
        refute Boundary.identifier_exists?(c.identifier_id)
        refute Boundary.search_index_empty?()
      end)
    end

    defp open_link(id) do
      {:ok, socket} = TipTapLinkDialog.mount(%Phoenix.LiveView.Socket{})
      open = %{event: :open, current_identifier_id: id, current_href: "/saved"}
      {:ok, socket} = TipTapLinkDialog.update(open, socket)
      socket.assigns
    end

    test "the link dialog keeps a hidden live destination only while its address is unchanged", c do
      id = c.identifier_id
      link = from(i in Identifier, where: i.id == ^id)
      Repo.update_all(link, [set: [schema: PolicyPage, url: "/secret"]], prefix: c.live.prefix)
      Repo.delete_all(link, prefix: c.staging.prefix)

      for prefix <- [nil, c.staging.prefix] do
        with_context(c.live, prefix, fn ->
          assigns = open_link(id)
          assert assigns.unavailable_destination
          refute assigns.selected_identifier
          assert {:ok, %{identifier_id: ^id, href: "/saved"}} = TipTapLinkDialog.build_link_data(assigns)
          edited = put_in(assigns.draft["url"], "/elsewhere")
          assert {:ok, %{identifier_id: nil}} = TipTapLinkDialog.build_link_data(edited)
        end)
      end
    end

    test "the link dialog drops a destination found only in the ambient environment", c do
      Repo.delete_all(from(i in Identifier, where: i.id == ^c.identifier_id), prefix: c.live.prefix)

      for scope <- [c.live, Scope.site(c.user, c.alpha)] do
        with_context(scope, c.staging.prefix, fn ->
          assert {:ok, %{identifier_id: nil}} = TipTapLinkDialog.build_link_data(open_link(c.identifier_id))
        end)
      end
    end

    test "selecting and syncing an identifier read the live page's creator and shared avatar", c do
      Repo.update_all(from(p in Page, where: p.id == ^c.page.id), [set: [creator_id: c.user.id]], prefix: c.live.prefix)
      props = %{id: "picker", layout: :workspace, wanted_schemas: [Page]}

      with_context(c.live, c.staging.prefix, fn ->
        {:ok, socket} = SelectIdentifier.update(props, %Phoenix.LiveView.Socket{})
        {:noreply, selected} = SelectIdentifier.handle_event("select_identifier", %{"id" => c.identifier_id}, socket)
        {:ok, synced} = SelectIdentifier.update(Map.put(props, :selected_identifier_id, c.identifier_id), socket)

        for picker <- [selected, synced] do
          creator = picker.assigns.selected_creator
          assert creator.id == c.user.id
          assert creator.__meta__.prefix == "public"
          assert creator.avatar.id == c.user.avatar.id
          assert creator.avatar.__meta__.prefix == "public"
        end
      end)
    end

    test "a tenant identifier for an explicitly public source still reads its shared creator", c do
      alias Brando.Sites.Preview

      # Preview has a creator and a public prefix. Give it a stored identifier.
      preview =
        Repo.insert!(%Preview{
          creator_id: c.owner.id,
          preview_key: Ecto.UUID.generate(),
          html: Brando.Utils.term_to_binary("<main>Preview</main>"),
          expires_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      link = from(i in Identifier, where: i.id == ^c.identifier_id)
      Repo.update_all(link, [set: [schema: Preview, entry_id: preview.id]], prefix: c.live.prefix)

      Tenant.with_prefix(c.live.prefix, fn ->
        props = %{id: "picker", wanted_schemas: [Preview], selected_identifier_id: c.identifier_id}
        {:ok, picker} = SelectIdentifier.update(props, %Phoenix.LiveView.Socket{})
        assert picker.assigns.selected_creator.id == c.owner.id
      end)
    end

    test "an empty search reports index state only for a resolved environment", c do
      alias BrandoAdmin.Search

      types = [%{key: "pages.page", schema: Page}]
      filters = Search.filters(%{"q" => "unmatched"}, types)
      search = fn -> Search.results(c.user, types, filters) end

      with_context(c.live, c.staging.prefix, fn ->
        assert %{rows: [], total: 0, facets: %{}, empty_index: true} = search.()
      end)

      Tenant.with_prefix(c.live.prefix, fn ->
        Indexer.write([%{schema: to_string(Page), entry_id: c.page.id, language: "en", config: "simple", title: "Live"}])
      end)

      with_context(c.live, c.staging.prefix, fn ->
        assert %{rows: [], total: 0, empty_index: false} = search.()
      end)

      for prefix <- [nil, c.staging.prefix, c.live.prefix] do
        with_context(Scope.site(c.user, c.alpha), prefix, fn ->
          assert %{rows: [], total: 0, facets: %{}, empty_index: false} = search.()
        end)
      end
    end

    test "unscoped and legacy reads still use the ambient tenant", c do
      Tenant.with_prefix(c.beta_scope.prefix, fn ->
        assert Boundary.identifier_exists?(c.identifier_id)
        assert Boundary.search_index_empty?()
        assert {:ok, [%{title: "Beta live"} = beta]} = Content.list_identifiers(Page, %{})
        assert beta.__meta__.prefix == c.beta_scope.prefix
        put_test_env(:authorization_mode, :legacy)

        Boundary.with_scope(c.live, fn ->
          assert Boundary.identifier_exists?(c.identifier_id)
          assert Boundary.search_index_empty?()
          assert {:ok, [^beta]} = Content.list_identifiers([Page], %{})
          assert {:ok, ^beta} = Content.get_identifier(c.identifier_id)
        end)
      end)
    end

    test "search loads the selected documents and snippets from the index it counted", c do
      documents = from(d in Document, where: d.schema == ^Page and d.entry_id == ^c.page.id)

      for {scope, title} <- [{c.live, "Alpha"}, {c.beta_scope, "Beta"}] do
        Tenant.with_prefix(scope.prefix, fn ->
          document = %{schema: to_string(Page), entry_id: c.page.id, language: "en", config: "simple", title: title}
          Indexer.write([Map.put(document, :body, "Matching #{title}")])
          Repo.update_all(documents, [set: [id: c.identifier_id]], prefix: scope.prefix)
        end)
      end

      base = Boundary.with_scope(c.live, fn -> Boundary.identifiers(documents) end)

      Tenant.with_prefix(c.beta_scope.prefix, fn ->
        assert %{total: 1, facets: %{Page => 1}, rows: [row]} = Query.run(base, "Matching")
        assert row.__meta__.prefix == c.live.prefix
        assert row.title == "Alpha"
        assert {:text, " Alpha"} in row.snippet
        assert %{total: 0, rows: []} = Query.run(base, "Beta")
      end)
    end

    test "the translation form names a rich-text link in the same environment that allowed it", c do
      alias Brando.SyncTest.Article
      alias Brando.Translations
      alias BrandoAdmin.Components.Form.Translation

      Tenant.with_prefix(c.beta_scope.prefix, fn ->
        attrs = %{title: "Kilde", slug: "kilde", language: "no", status: "published"}
        {:ok, source} = Brando.SyncTest.create_article(attrs, c.owner)
        {:ok, target} = Translations.create_target(Article, source.id, :en, c.owner)
        version = Translations.get_pending_version(Article, target.id)
        path = "title/identifier/#{c.identifier_id}"

        Repo.insert!(%Translations.WorkItem{kind: :awaiting_translation, path: path, pending_version_id: version.id},
          prefix: c.beta_scope.prefix
        )

        socket =
          Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, schema: Article, entry: target, current_user: c.user)

        hidden = "##{c.identifier_id}"

        for {scope, title} <- [{c.live, "Alpha live"}, {c.beta_scope, hidden}, {Scope.site(c.user, c.alpha), hidden}] do
          Boundary.with_scope(scope, fn ->
            items = Translation.assign_state(socket).assigns.translation.items
            assert Enum.find(items, &(&1.path == path)).linked == title
          end)
        end
      end)
    end
  end

  test "a scoped context update cannot change public content or another environment", c do
    assert {:ok, updated} = Pages.update_page(c.page.id, %{title: "Scoped update"}, c.live)
    assert updated.__meta__.prefix == c.live.prefix
    assert Repo.get!(Page, c.page.id, prefix: "public").title == "Public original"
    assert Repo.get!(Page, c.page.id, prefix: c.staging.prefix).title == "Public original"
    assert Repo.get!(Page, c.page.id, prefix: c.beta_scope.prefix).title == "Public original"
    assert {:error, :forbidden} = Pages.update_page(c.page.id, %{title: "Wrong site"}, c.beta_scope)
  end

  test "a forged changeset from another site's identically numbered record is rejected", c do
    foreign = Repo.get!(Page, c.page.id, prefix: c.beta_scope.prefix)
    assert {:error, :forbidden} = Pages.update_page(Ecto.Changeset.change(foreign, title: "Forged"), c.live)
    assert Repo.get!(Page, c.page.id, prefix: c.live.prefix).title == "Public original"
  end

  test "upload completion uses its captured environment even after process navigation", c do
    token = Tenant.with_prefix(c.live.prefix, fn -> Media.token(c.user) end)

    Tenant.with_prefix(c.staging.prefix, fn ->
      assert c.live.prefix == Media.with_intent(%{"scope_token" => token}, c.user, &Tenant.current_prefix/0)
      assert Tenant.current_prefix() == c.staging.prefix
    end)

    {:ok, _} = Registry.update_site(c.alpha, %{status: :suspended})
    assert {:error, _} = Media.with_intent(%{"scope_token" => token}, c.user, fn -> flunk("suspended upload") end)
  end

  test "a stale unrelated process prefix does not override a scoped read", c do
    Repo.update_all(from(p in Page, where: p.id == ^c.page.id), [set: [title: "Private beta"]],
      prefix: c.beta_scope.prefix
    )

    Tenant.with_prefix(c.beta_scope.prefix, fn ->
      Boundary.with_scope(c.live, fn ->
        assert {:ok, page} = Pages.get_page(c.page.id)
        assert page.title == "Public original"
        assert page.__meta__.prefix == c.live.prefix
      end)
    end)
  end

  test "collaboration topics differ across sites, environments and resource types", c do
    topics =
      Enum.map([c.live, c.staging, c.beta_scope], fn scope ->
        Tenant.with_prefix(scope.prefix, fn -> Tenant.Topic.entry("field_sync", Page, c.page.id) end)
      end)

    assert length(Enum.uniq(topics)) == 3

    for event <- ["field_sync", "dirty_fields", "active_field", "block_presence", "blocks:blocks"] do
      Tenant.with_prefix(c.live.prefix, fn ->
        refute Tenant.Topic.entry(event, Page, c.page.id) ==
                 Tenant.Topic.entry(event, Brando.Pages.Fragment, c.page.id)
      end)
    end
  end

  test "mutation notifications require record access in the receiving environment", c do
    alias Brando.Authorization.Realtime
    payload = %{authorization: %{prefix: c.live.prefix, schema: Page, entry_id: c.page.id}}
    assert Realtime.notification_allowed?(c.live, payload)
    refute Realtime.notification_allowed?(c.staging, payload)
    refute Realtime.notification_allowed?(c.beta_scope, payload)
    refute Realtime.notification_allowed?(c.live, %{payload: "Unscoped notification"})
    {:ok, :ok} = Groups.remove_member(Scope.site(c.owner, c.alpha), c.group.id, c.user.id)
    refute Realtime.notification_allowed?(c.live, payload)
  end

  test "the activity directory excludes other sites and refreshes membership removal", c do
    foreign = Factory.insert(:random_user, role: :user, avatar: nil)
    {:ok, beta_group} = Groups.create(Scope.site(c.owner, c.beta), %{name: "Beta only"}, ["brando.admin.access"])
    {:ok, :ok} = Groups.add_member(Scope.site(c.owner, c.beta), beta_group.id, foreign.id)
    token = Brando.Users.generate_user_session_token(c.owner)

    {:ok, view, _} =
      live_isolated(admin_conn(), BrandoAdmin.Chrome,
        session: %{
          "user_token" => token,
          "brando_site_key" => c.alpha.key,
          "brando_environment_key" => "production"
        }
      )

    assert has_element?(view, "[data-user-id='#{c.user.id}']")
    refute has_element?(view, "[data-user-id='#{foreign.id}']")
    {:ok, :ok} = Groups.remove_member(Scope.site(c.owner, c.alpha), c.group.id, c.user.id)
    refute has_element?(view, "[data-user-id='#{c.user.id}']")
  end

  test "live preview recovery cannot cross sites or environments and suspension revokes the cache", c do
    alias Brando.Authorization.Preview
    key = "SITE-PREVIEW-#{Ecto.UUID.generate()}"
    page = Repo.get!(Page, c.page.id, prefix: c.live.prefix)
    changeset = Ecto.Changeset.change(page)
    assert :ok = Boundary.with_scope(c.live, fn -> Preview.register(key, changeset) end)
    on_exit(fn -> Preview.cleanup(key) end)
    assert :ok = Preview.authorize(key, c.user.id)

    for scope <- [c.staging, c.beta_scope] do
      other = Repo.get!(Page, c.page.id, prefix: scope.prefix)

      assert {:error, :forbidden} =
               Boundary.with_scope(scope, fn ->
                 Preview.authorize_write(key, Ecto.Changeset.change(other))
               end)
    end

    {:ok, _} = Registry.update_site(c.alpha, %{status: :suspended})
    assert {:error, :forbidden} = Preview.authorize(key, c.user.id)
  end

  test "presence metadata is isolated across environments even for the same account", c do
    alias Brando.Authorization.Realtime
    assert Realtime.visible_meta?(c.live, %{scope: c.live})
    refute Realtime.visible_meta?(c.live, %{scope: c.staging})
    refute Realtime.visible_meta?(c.live, %{scope: c.beta_scope})
    refute Realtime.visible_meta?(c.live, %{url: "/admin/pages"})
  end

  defp with_context(scope, prefix, fun) do
    Tenant.with_prefix(prefix, fn -> Boundary.with_scope(scope, fun) end)
  end

  defp site(name, key) do
    {:ok, site} =
      Registry.create_site(%{
        name: name,
        key: key,
        languages: ["en"],
        default_language: "en",
        status: :active,
        delivery_mode: :dynamic
      })

    site
  end

  defp environment(site, key), do: tenant_environment!(site, key)
end

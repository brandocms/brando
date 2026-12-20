defmodule Brando.Impact.DynamicTest do
  # Not async: warms the shared navigation and globals caches.
  use Brando.LiveCase, async: false

  alias Brando.Authorization.{Boundary, Catalog, Scope}
  alias Brando.FrontendEditFixtures, as: Fixtures
  alias Brando.Impact.{Dependencies, Dynamic, Overrides, Resources}
  alias Brando.Navigation.Menu
  alias Brando.Pages.{Fragment, Page}
  alias BrandoAdmin.Components.EntryReview

  defp stored_menu(user) do
    menu = Brando.Repo.insert!(%Menu{title: "Stored menu", key: "main", language: :en, creator_id: user.id})
    Brando.Cache.Navigation.set()
    {:ok, menu} = Dynamic.load(Menu, menu.id, user)
    menu
  end

  defp page_with_nested_fragment(user, inner) do
    outer = Factory.insert(:fragment, creator: user, key: "outer")
    Fixtures.attach(Fragment.Blocks, outer, [Fixtures.fragment_block(inner, user, Fragment.Blocks)])
    {:ok, outer} = Brando.Content.Blocks.render_entry(Fragment, outer.id)
    %{page: page} = Fixtures.page_with_blocks(user, extra_roots: [Fixtures.fragment_block(outer, user, Page.Blocks)])
    {:ok, _} = Brando.Content.create_identifier(Page, page)
    page
  end

  test "a private render compares a real nested fragment without touching stored HTML", %{current_user: user} do
    module = Fixtures.text_module(user)
    %{fragment: inner} = Fixtures.fragment_with_block(user, module)
    page = page_with_nested_fragment(user, inner)
    {:ok, saved} = Dynamic.load(Fragment, inner.id, user)
    # Use the unsaved block tree of another fragment as a replacement.
    %{fragment: replacement} = Fixtures.fragment_with_block(user, module, "Changed footer text")
    {:ok, replacement} = Dynamic.load(Fragment, replacement.id, user)
    proposed = %{saved | entry_blocks: replacement.entry_blocks}
    key = {Page, page.id}
    assert [%{key: ^key}] = Dependencies.list(saved)
    pair = %{before: saved, proposed: proposed}
    result = Dependencies.compare(pair, key, user, nil, :blocks)
    assert result.before.html =~ "Shared footer text"
    assert result.proposed.html =~ "Changed footer text"
    refute result.proposed.html =~ "Shared footer text"
    assert Brando.Repo.get!(Page, page.id).rendered_blocks == page.rendered_blocks
    assert Overrides.fragment(inner) == inner
  end

  test "a layout can declare a fragment dependency without embedding a block", %{current_user: user} do
    page = Factory.insert(:page, creator: user, uri: "review-footer")
    {:ok, _} = Brando.Content.create_identifier(Page, page)
    module = Fixtures.text_module(user)
    %{fragment: footer} = Fixtures.fragment_with_block(user, module)
    Repo.update!(Ecto.Changeset.change(footer, key: "footer"))
    {:ok, saved} = Dynamic.load(Fragment, footer.id, user)
    [join] = saved.entry_blocks
    [ref] = join.block.refs
    changed = put_in(join.block.refs, [put_in(ref.data.data.text, "Proposed footer")])
    pair = %{before: saved, proposed: %{saved | entry_blocks: [changed]}}
    key = {Page, page.id}
    assert [%{key: ^key, target: :blocks}] = Dependencies.list(saved)
    result = Dependencies.compare(pair, key, user, nil, :blocks)
    assert result.before.html =~ "Shared footer text"
    assert result.proposed.html =~ "Proposed footer"

    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    reader = Factory.insert(:random_user, role: :user)
    join_group!(Scope.standalone(user), reader, [Catalog.get(:access, :backend).key, Catalog.get(:read, Fragment).key])

    Boundary.with_scope(Scope.standalone(reader), fn ->
      assert Dependencies.list(saved) == []
      refute Dependencies.compare(pair, key, reader, nil, :blocks)
    end)
  end

  test "a declared layout renders a nested fragment through its footer", %{current_user: user} do
    page = Factory.insert(:page, creator: user, uri: "review-footer")
    {:ok, _} = Brando.Content.create_identifier(Page, page)
    %{fragment: inner} = Fixtures.fragment_with_block(user, Fixtures.text_module(user))
    footer = Factory.insert(:fragment, creator: user, key: "footer")
    Fixtures.attach(Fragment.Blocks, footer, [Fixtures.fragment_block(inner, user, Fragment.Blocks)])
    {:ok, footer} = Brando.Content.Blocks.render_entry(Fragment, footer.id)
    sidebar = Factory.insert(:fragment, creator: user, key: "sidebar")
    Fixtures.attach(Fragment.Blocks, sidebar, [Fixtures.fragment_block(inner, user, Fragment.Blocks)])
    {:ok, sidebar} = Brando.Content.Blocks.render_entry(Fragment, sidebar.id)
    {:ok, saved} = Dynamic.load(Fragment, inner.id, user)
    [join] = saved.entry_blocks
    [ref] = join.block.refs
    changed = put_in(join.block.refs, [put_in(ref.data.data.text, "Proposed footer")])
    pair = %{before: saved, proposed: %{saved | entry_blocks: [changed]}}
    key = {Page, page.id}
    assert [%{key: ^key, target: :blocks}] = Dependencies.list(saved)
    result = Dependencies.compare(pair, key, user, nil, :blocks)
    assert result.before.html =~ "Shared footer text"
    assert result.proposed.html =~ "Proposed footer"
    refute result.proposed.html =~ "Shared footer text"
    assert Repo.reload!(footer).rendered_blocks == footer.rendered_blocks

    # Both fragments use the edit, but this page only renders the footer.
    Repo.update!(Ecto.Changeset.change(sidebar, title: "Changed sidebar"))
    assert Dependencies.compare(pair, key, user, nil, :blocks).fingerprint == result.fingerprint
    Repo.update!(Ecto.Changeset.change(footer, title: "Changed footer"))
    refute Dependencies.compare(pair, key, user, nil, :blocks).fingerprint == result.fingerprint

    Repo.update!(Ecto.Changeset.change(footer, status: :draft))
    result = Dependencies.compare(pair, key, user, nil, :blocks)
    refute result.before.html =~ "Shared footer text"
    refute result.proposed.html =~ "Proposed footer"
  end

  test "globals and menus reach the page through nested fragments", %{current_user: user} do
    preserve_cache([:navigation, :globals])
    var = Factory.build(:var_text, key: "text", value: "Stored global", creator: user)
    set = Factory.insert(:global_set, creator: user, vars: [var])

    menu = stored_menu(user)
    Brando.Cache.Globals.set()
    code = "<footer>{{ globals.system.text }} {{ navigation.main.en.title }}</footer>"
    module = Brando.ProposalFixtures.module!(user, "Footer", code, [])
    %{fragment: inner} = Fixtures.fragment_with_block(user, module)
    page = page_with_nested_fragment(user, inner)
    key = {Page, page.id}

    [var] = set.vars
    pair = %{before: set, proposed: %{set | vars: [%{var | value: "Proposed global"}]}}
    result = Dependencies.compare(pair, key, user, nil, :blocks)
    assert result.before.html =~ "Stored global Stored menu"
    assert result.proposed.html =~ "Proposed global Stored menu"

    pair = %{before: menu, proposed: %{menu | title: "Proposed menu"}}
    result = Dependencies.compare(pair, key, user, nil, :blocks)
    assert result.before.html =~ "Stored global Stored menu"
    assert result.proposed.html =~ "Stored global Proposed menu"
    assert Brando.Repo.get!(Fragment, inner.id).rendered_blocks == inner.rendered_blocks
    assert Brando.Cache.Globals.get("en")["system"]["text"].value == "Stored global"
    assert Brando.Cache.Navigation.get("main", "en").title == "Stored menu"

    # Readers without access to the fragments see their stored public HTML.
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    reader = Factory.insert(:random_user, role: :user)

    join_group!(Scope.standalone(user), reader, [
      Catalog.get(:access, :backend).key,
      Catalog.get(:read, Page).key,
      Catalog.get(:read, Menu).key
    ])

    result = Dependencies.compare(pair, key, reader, nil, :blocks)
    assert result.proposed.html =~ "Stored global Stored menu"
    refute result.proposed.html =~ "Proposed menu"
  end

  test "a listing renders the source page's unsaved blocks", %{current_user: user} do
    page = Factory.insert(:page, uri: "impact-listing", creator: user)
    {:ok, _} = Brando.Content.create_identifier(Page, page)
    source = Factory.insert(:page, uri: "impact-source", creator: user)
    block = Fixtures.text_block(Fixtures.text_module(user), user, Page.Blocks, "Stored body")
    Fixtures.attach(Page.Blocks, source, [block])
    {:ok, _} = Brando.Content.Blocks.render_entry(Page, source.id)
    {:ok, _} = Brando.Content.create_identifier(Page, source)
    {:ok, source} = Dynamic.load(Page, source.id, user)
    [join] = source.entry_blocks
    [ref] = join.block.refs
    changed = put_in(join.block.refs, [put_in(ref.data.data.text, "Proposed body")])
    pair = %{before: source, proposed: %{source | entry_blocks: [changed]}}
    result = Dependencies.compare(pair, {Page, page.id}, user, nil, :listing)
    assert result.before.html =~ "Stored body"
    assert result.proposed.html =~ "Proposed body"
    refute result.proposed.html =~ "Stored body"
    assert Brando.Repo.get!(Page, source.id).rendered_blocks == source.rendered_blocks
  end

  test "a menu and a declared listing can change the same page without affecting other reads", %{current_user: user} do
    preserve_cache([:navigation, :globals])

    menu = stored_menu(user)
    page = Factory.insert(:page, uri: "impact-listing", creator: user)
    {:ok, _} = Brando.Content.create_identifier(Page, page)
    source = Factory.insert(:page, uri: "impact-source", title: "Stored title", creator: user)
    {:ok, identifier} = Brando.Content.create_identifier(Page, source)
    {:ok, source} = Dynamic.load(Page, source.id, user)
    key = {Page, page.id}

    assert [%{key: ^key, target: :listing}] = Dependencies.list(source)
    assert Enum.any?(Dependencies.list(menu), &(&1.key == key))
    changed = %{source | title: "Proposed title"}
    pair = %{before: source, proposed: changed}
    result = Dependencies.compare(pair, key, user, nil, :listing)
    assert result.before.html =~ "Stored title"
    assert result.proposed.html =~ "Proposed title"
    refute result.proposed.html =~ "Stored title"

    pair = %{before: menu, proposed: %{menu | title: "Proposed menu"}}
    result = Dependencies.compare(pair, key, user, nil, :listing)
    assert result.before.html =~ "Stored menu"
    assert result.proposed.html =~ "Proposed menu"
    assert Brando.Cache.Navigation.get("main", "en").title == "Stored menu"

    query = %{matches: %{id: source.id}, cache: true}

    Overrides.run(%{entry: changed, identifier: %{identifier | title: changed.title}}, fn ->
      assert {:ok, %{title: "Proposed title"}} = Brando.Pages.get_page(query)
      assert {:ok, []} = Brando.Pages.list_pages(%{filter: %{title: "Proposed title"}})
      assert Overrides.project(%{page | parent: source}).parent.title == "Proposed title"
      assert Overrides.project(identifier).title == "Proposed title"
    end)

    assert {:ok, %{title: "Stored title"}} = Brando.Pages.get_page(query)
  end

  test "an override ends even if a template fails" do
    assert_raise RuntimeError, fn ->
      Overrides.run(%{{:fragment, 1} => :changed}, fn ->
        assert Overrides.fragment(%{id: 1}) == :changed
        raise "failed"
      end)
    end

    assert Overrides.fragment(%{id: 1}) == %{id: 1}
  end

  test "a nested render keeps its own fragment reads and restores the outer ones" do
    overrides = %{{:fragment, 1} => :footer, {:fragment, 2} => :sidebar}

    assert {:footer, [1]} =
             Overrides.with_fragment_reads(overrides, fn ->
               footer = Overrides.fragment(%{id: 1})
               assert {:sidebar, [2]} = Overrides.with_fragment_reads(overrides, fn -> Overrides.fragment(%{id: 2}) end)
               assert Overrides.fragment(%{id: 3}) == %{id: 3}
               footer
             end)

    assert Overrides.fragment(%{id: 1}) == %{id: 1}
  end

  test "both changed form values and a concurrent write invalidate a reviewed save", %{current_user: user} do
    page = Factory.insert(:page, creator: user)
    {:ok, saved} = Dynamic.load(Page, page.id, user)
    changeset = Page.changeset(saved, %{title: "Proposed"}, user)
    request = %{scope: Resources.scope(), entry: Dynamic.working(changeset, %{}), blueprint: Page.__form__(:default)}
    baseline = {Dynamic.fingerprint(saved), %{references: nil, consumer: nil}}
    changed = Page.changeset(saved, %{title: "Another edit"}, user)
    refute EntryReview.guard(changed, request, baseline, user, :save).valid?
    guarded = EntryReview.guard(changeset, request, baseline, user, :save)
    assert guarded.valid?
    Brando.Repo.update!(Ecto.Changeset.change(page, title: "Concurrent edit"))
    assert {:error, refused} = Brando.Repo.update(guarded)
    assert refused.errors[:base]
    assert Brando.Repo.get!(Page, page.id).title == "Concurrent edit"
  end
end

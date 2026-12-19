defmodule Brando.Pages.BreadcrumbsTest do
  # Grouped: groups authorization takes the authorization lock
  # (Brando.Authorization.Groups.lock!/0) until the test ends
  use Brando.ConnCase, async: true, group: :shared_locks

  alias Brando.Authorization.Boundary
  alias Brando.Factory
  alias Brando.Pages
  alias Brando.Pages.Page

  defp page!(user, attrs) do
    params = Map.merge(%{language: "en", template: "default.html", status: :published}, attrs)
    {:ok, page} = Pages.create_page(params, user)
    page
  end

  def send_query(_event, _measurements, metadata, test_pid) do
    if self() == test_pid, do: send(test_pid, {:query, metadata.query, metadata.params})
  end

  defp trail(page), do: Enum.map(Repo.get!(Page, page.id).breadcrumbs, & &1["title"])

  defp measured_update(page) do
    handler = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.send_query/4, self())

    try do
      assert {:ok, updated} = Pages.update_breadcrumbs(page)
      {updated, query_counts(0, 0)}
    after
      :telemetry.detach(handler)
    end
  end

  defp query_counts(reads, writes) do
    receive do
      {:query, "SELECT " <> _, _} -> query_counts(reads + 1, writes)
      {:query, "WITH RECURSIVE " <> _, _} -> query_counts(reads + 1, writes)
      {:query, "UPDATE " <> _, _} -> query_counts(reads, writes + 1)
    after
      0 -> {reads, writes}
    end
  end

  defp crumb(page), do: %{"title" => page.title, "uri" => "/" <> page.uri}

  test "a subtree reads all descendants together and only writes trails that need repair" do
    put_test_env(:tenancy_mode, :none)
    user = Factory.insert(:random_user)
    root = Factory.insert(:page, creator: user, title: "Store", updated_at: ~N[2000-01-01 00:00:00])
    root_trail = [%{"title" => Brando.config(:app_name), "uri" => "/"}, crumb(root)]

    sections =
      for i <- 1..4 do
        section = Factory.insert(:page, creator: user, title: "Section #{i}", parent_id: root.id)
        {section.id, root_trail ++ [crumb(section)]}
      end

    leaves =
      for {id, path} <- sections, j <- 1..4 do
        leaf = Factory.insert(:page, creator: user, title: "Item #{j}", parent_id: id)
        {leaf.id, path ++ [crumb(leaf)]}
      end

    expected = Map.new([{root.id, root_trail} | sections ++ leaves])
    ids = Map.keys(expected)
    stored = fn -> Map.new(Repo.all(from p in Page, where: p.id in ^ids, select: {p.id, p.breadcrumbs})) end

    # One read for the descendants and one for their persisted root.
    {updated, {2, writes}} = measured_update(root)
    updated_at = Repo.get!(Page, root.id).updated_at
    assert updated == %{root | breadcrumbs: root_trail, parent: nil, updated_at: updated_at}
    assert stored.() == expected
    assert writes == map_size(expected)

    assert {^updated, {2, 0}} = measured_update(updated)

    {leaf_id, _} = hd(leaves)
    Repo.update_all(from(p in Page, where: p.id == ^leaf_id), set: [breadcrumbs: []])
    {other_id, _} = List.last(leaves)
    other = Repo.get!(Page, other_id)
    assert {_, {3, 0}} = measured_update(other)
    assert Repo.get!(Page, leaf_id).breadcrumbs == []

    assert {^updated, {2, 1}} = measured_update(updated)
    assert stored.() == expected
  end

  test "descendants use the persisted parent even when the saved struct has stale fields" do
    put_test_env(:tenancy_mode, :none)
    user = Factory.insert(:random_user)
    above = Factory.insert(:page, creator: user, title: "Above")
    root = Factory.insert(:page, creator: user, title: "Old", parent_id: above.id)
    leaf = Factory.insert(:page, creator: user, title: "Leaf", parent_id: root.id)
    Repo.update_all(from(p in Page, where: p.id == ^root.id), set: [title: "Current"])

    assert {:ok, updated} = Pages.update_breadcrumbs(%{root | parent: nil})
    assert updated.parent == Repo.get!(Page, above.id)
    assert trail(leaf) == [Brando.config(:app_name), "Above", "Current", "Leaf"]
  end

  describe "a save after the walk reads the section" do
    setup do
      put_test_env(:tenancy_mode, :none)
      user = Factory.insert(:random_user)
      root = Factory.insert(:page, creator: user, title: "Store")
      section = Factory.insert(:page, creator: user, title: "Section", parent_id: root.id)
      leaf = Factory.insert(:page, creator: user, title: "Leaf", parent_id: section.id)
      {:ok, root} = Pages.update_breadcrumbs(root)
      %{root: root, section: section, leaf: leaf, app: Brando.config(:app_name)}
    end

    test "an unchanged root leaves the section's new title in child trails", c do
      update_while_renaming(c.root, c.section)
      assert trail(c.leaf) == [c.app, "Store", "New", "Leaf"]
    end

    test "a root rename does not overwrite a newer leaf trail", c do
      root = c.root |> Ecto.Changeset.change(title: "Shop") |> Repo.update!()
      update_while_renaming(root, c.leaf)
      assert trail(c.leaf) == [c.app, "Shop", "Section", "New"]
    end
  end

  defp update_while_renaming(root, page) do
    handler = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.rename_page/4, {self(), handler, page})

    try do
      assert {:ok, _} = Pages.update_breadcrumbs(root)
      assert_received :renamed
    after
      :telemetry.detach(handler)
    end
  end

  def rename_page(_event, _measurements, %{query: "WITH RECURSIVE " <> _}, {owner, handler, page}) when owner == self() do
    :telemetry.detach(handler)
    updated = page |> Ecto.Changeset.change(title: "New") |> Repo.update!()
    {:ok, _} = Pages.update_breadcrumbs(updated)
    send(owner, :renamed)
  end

  def rename_page(_, _, _, _), do: :ok

  defp trash_and_restore(user) do
    about_uri = "about-#{System.unique_integer([:positive])}"
    about = page!(user, %{title: "About", uri: about_uri})
    team = page!(user, %{title: "Team", uri: "#{about_uri}/team", parent_id: about.id})
    people = page!(user, %{title: "People", uri: "#{about_uri}/team/people", parent_id: team.id})
    app_name = Brando.config(:app_name)

    assert trail(people) == [app_name, "About", "Team", "People"]

    # A cached query of the child is evicted with the recompute
    {:ok, cached} = Pages.get_page(%{matches: %{id: team.id}, cache: {:ttl, :timer.minutes(5)}})
    assert Enum.map(cached.breadcrumbs, & &1["title"]) == [app_name, "About", "Team"]

    {:ok, _} = Pages.delete_page(about.id, user)
    assert trail(team) == [app_name, "Team"]
    assert trail(people) == [app_name, "Team", "People"]

    {:ok, cached} = Pages.get_page(%{matches: %{id: team.id}, cache: {:ttl, :timer.minutes(5)}})
    assert Enum.map(cached.breadcrumbs, & &1["title"]) == [app_name, "Team"]

    {:ok, _} = Boundary.restore(user, Repo.get!(Page, about.id))
    assert trail(about) == [app_name, "About"]
    assert trail(team) == [app_name, "About", "Team"]
    assert trail(people) == [app_name, "About", "Team", "People"]
  end

  test "trashing and restoring a page recompute its descendants' trails" do
    put_test_env(:tenancy_mode, :none)
    trash_and_restore(Factory.insert(:random_user, role: :superuser))
  end

  describe "a live page under a trashed page" do
    setup do
      put_test_env(:tenancy_mode, :none)
      user = Factory.insert(:random_user, role: :superuser)
      a = page!(user, %{title: "A", uri: "a"})
      b = page!(user, %{title: "B", uri: "a/b", parent_id: a.id})
      c = page!(user, %{title: "C", uri: "a/b/c", parent_id: b.id})
      %{user: user, a: a, b: b, c: c, app_name: Brando.config(:app_name)}
    end

    test "loses a page trashed above the trashed one", %{user: user, a: a, b: b, c: c, app_name: app_name} do
      {:ok, _} = Pages.delete_page(b.id, user)
      assert trail(c) == [app_name, "A", "C"]

      {:ok, _} = Pages.delete_page(a.id, user)
      assert trail(c) == [app_name, "C"]
    end

    test "takes back a page restored above the trashed one", %{user: user, a: a, b: b, c: c, app_name: app_name} do
      {:ok, _} = Pages.delete_page(a.id, user)
      {:ok, _} = Pages.delete_page(b.id, user)
      assert trail(c) == [app_name, "C"]

      {:ok, _} = Boundary.restore(user, Repo.get!(Page, a.id))
      assert trail(c) == [app_name, "A", "C"]
    end

    test "updates through a deleted child without changing its own trail", %{
      user: user,
      a: a,
      b: b,
      c: c,
      app_name: app_name
    } do
      {:ok, _} = Pages.delete_page(b.id, user)
      stored = Repo.get!(Page, b.id).breadcrumbs

      assert {:ok, _} = Pages.update_page(a.id, %{title: "Changed"}, user)
      assert Repo.get!(Page, b.id).breadcrumbs == stored
      assert trail(c) == [app_name, "Changed", "C"]
    end
  end

  test "restoring a revision of a page does not bring back its old trail" do
    put_test_env(:tenancy_mode, :none)
    user = Factory.insert(:random_user, role: :superuser)
    about_uri = "about-#{System.unique_integer([:positive])}"
    about = page!(user, %{title: "About", uri: about_uri})
    team = page!(user, %{title: "Team", uri: "#{about_uri}/team", parent_id: about.id})
    {:ok, revision} = Brando.Revisions.create_revision(Repo.get!(Page, team.id), user)

    {:ok, _} = Pages.update_page(about.id, %{title: "About us"}, user)
    assert trail(team) == [Brando.config(:app_name), "About us", "Team"]

    {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, team.id, revision.revision, user)
    assert trail(team) == [Brando.config(:app_name), "About us", "Team"]
  end

  describe "a parent cycle" do
    setup do
      put_test_env(:tenancy_mode, :none)
      user = Factory.insert(:random_user, role: :superuser)
      a = page!(user, %{title: "A", uri: "a"})
      b = page!(user, %{title: "B", uri: "a/b", parent_id: a.id})
      %{user: user, a: a, b: b}
    end

    test "is refused as a page's parent: the page itself or a page under it", %{user: user, a: a, b: b} do
      assert {:error, %Ecto.Changeset{errors: [parent_id: _]}} = Pages.update_page(a.id, %{parent_id: a.id}, user)
      assert {:error, %Ecto.Changeset{errors: [parent_id: _]}} = Pages.update_page(a.id, %{parent_id: b.id}, user)
      assert %{parent_id: nil} = Repo.get!(Page, a.id)
    end

    @tag :capture_log
    test "closed by a changeset built before another save is refused when it is saved", %{user: user, b: b} do
      c = page!(user, %{title: "C", uri: "c"})
      to_c = Page.changeset(Repo.get!(Page, b.id), %{parent_id: c.id}, user)
      to_b = Page.changeset(Repo.get!(Page, c.id), %{parent_id: b.id}, user)
      assert to_c.valid? and to_b.valid?

      assert {:ok, _} = Pages.update_page(to_c, user)

      assert {:error, %Ecto.Changeset{errors: [parent_id: {_, _}]}} = Pages.update_page(to_b, user)
      assert %{parent_id: nil} = Repo.get!(Page, c.id)
    end

    test "is looked for under the page tree's lock only in a save that changes the parent", %{user: user, b: b} do
      handler = "page-tree-lock-#{System.unique_integer([:positive])}"
      event = Brando.Repo.repo().config()[:telemetry_prefix] ++ [:query]
      :ok = :telemetry.attach(handler, event, &__MODULE__.send_query/4, self())

      try do
        changeset = Page.changeset(Repo.get!(Page, b.id), %{title: "Bee"}, user)
        assert {:ok, _} = Pages.update_page(changeset, user)
        refute_received {:query, "SELECT pg_advisory_xact_lock" <> _, ["brando-page-tree:" <> _]}

        changeset = Page.changeset(Repo.get!(Page, b.id), %{parent_id: nil}, user)
        assert {:ok, _} = Pages.update_page(changeset, user)
        refute_received {:query, "SELECT pg_advisory_xact_lock" <> _, ["brando-page-tree:" <> _]}

        c = page!(user, %{title: "C", uri: "c"})
        changeset = Page.changeset(Repo.get!(Page, b.id), %{parent_id: c.id}, user)
        assert {:ok, _} = Pages.update_page(changeset, user)
        assert_received {:query, "SELECT pg_advisory_xact_lock" <> _, ["brando-page-tree:" <> _]}
      after
        :telemetry.detach(handler)
      end
    end

    @tag timeout: 15_000
    test "a revision restore that would close one is refused", %{user: user, a: a, b: b} do
      {:ok, revision} = Brando.Revisions.create_revision(Repo.get!(Page, b.id), user)
      {:ok, _} = Pages.update_page(b.id, %{parent_id: nil}, user)
      {:ok, _} = Pages.update_page(a.id, %{parent_id: b.id}, user)

      assert {:error, %Ecto.Changeset{errors: [parent_id: _]}} =
               Brando.Revisions.set_entry_to_revision(Page, b.id, revision.revision, user)

      assert %{parent_id: nil} = Repo.get!(Page, b.id)
    end

    @tag timeout: 15_000
    test "already stored ends the trail and the descendants' walk", %{a: a, b: b} do
      Repo.update_all(from(p in Page, where: p.id == ^a.id), set: [parent_id: b.id])

      assert {:ok, _} = Pages.update_breadcrumbs(Repo.get!(Page, a.id))
      assert trail(a) == [Brando.config(:app_name), "B", "A"]
      assert trail(b) == [Brando.config(:app_name), "A", "B"]
    end

    test "coming back to the saved page repairs its stale stored trail", %{a: a, b: b} do
      Repo.update_all(from(p in Page, where: p.id == ^a.id), set: [parent_id: b.id])
      {:ok, saved} = Pages.update_breadcrumbs(Repo.get!(Page, a.id))
      Repo.update_all(from(p in Page, where: p.id == ^a.id), set: [breadcrumbs: []])

      assert {:ok, _} = Pages.update_breadcrumbs(saved)
      assert trail(a) == [Brando.config(:app_name), "B", "A"]
    end
  end

  test "with groups authorization, in the trash's and the restore's transaction" do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    user = Factory.insert(:random_user, role: :superuser)
    {:ok, _} = Brando.Authorization.Migration.run()

    trash_and_restore(user)
  end
end

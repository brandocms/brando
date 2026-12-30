defmodule Brando.Authorization.PolicyTest do
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.ConnCase, async: true, group: :shared_locks
  alias Brando.Authorization.{Boundary, Engine, Migration, Scope}
  alias Brando.AuthorizationTestResources.{Page, UnscopedPage}
  alias Brando.Content
  alias Brando.Factory

  setup do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    owner = Factory.insert(:random_user, role: :superuser)
    other = Factory.insert(:random_user)
    {:ok, _} = Migration.run()
    foreign = Factory.insert(:page, creator: other)
    own = Factory.insert(:page, title: "Exportable", creator: owner)
    hidden_export = Factory.insert(:page, title: "Internal", creator: owner)
    %{scope: Scope.standalone(owner), own: own, foreign: foreign, hidden_export: hidden_export}
  end

  test "ownership is applied before pagination and cannot be overridden by Superuser", c do
    query = from(p in Engine.scope(c.scope, :read, Page), order_by: p.id, limit: 1)
    assert [%{id: id}] = Repo.all(query)
    assert id == c.own.id
    refute Engine.can?(c.scope, :update, Repo.get!(Page, c.foreign.id))
  end

  # A row of a table without an id is `{schema, nil}` (`Brando.Content.Usage`), and
  # asked about by its schema. The policy can refuse any one of them.
  test "a row that can't be told from others is forbidden when its schema has a record policy", c do
    assert Engine.can?(c.scope, :update, Page)
    asked = [Page, Repo.get!(Page, c.own.id), Brando.Pages.Page]
    assert Boundary.forbidden_entries(asked, c.scope, :update) == [Page]
  end

  # Its creator is the first save's to set
  test "a record policy says nothing about an entry that has no id yet", c do
    assert Boundary.may_edit?(c.scope, %Page{})
    refute Boundary.may_edit?(c.scope, Repo.get!(Page, c.foreign.id))
  end

  test "identifier pickers apply only the requested policies before and after a custom sort", c do
    for page <- [c.foreign, c.own, c.hidden_export] do
      Repo.insert!(%Content.Identifier{schema: Page, entry_id: page.id, title: page.title})
    end

    # The same foreign page is readable through the ordinary Page schema.
    {:ok, _} = Content.create_identifier(Brando.Pages.Page, c.foreign)

    order = fn query ->
      {sql, _} = Repo.to_sql(:all, query)
      assert sql =~ "creator_id"
      refute sql =~ "authorization_test_snippets"

      # A sort can replace the query's predicates. The final check still has
      # to exclude the foreign page and the unrelated schema before the limit.
      from(i in Ecto.Query.exclude(query, :where), order_by: i.entry_id)
    end

    Boundary.with_scope(c.scope, fn ->
      for schemas <- [Page, [inspect(Page)], [to_string(Page)]] do
        opts = %{order: order, limit: 1, select: [:title]}
        assert Content.list_identifiers(schemas, opts) == {:ok, [%{title: c.own.title}]}
      end
    end)
  end

  test "both original and proposed ownership must satisfy policy", c do
    own = Repo.get!(Page, c.own.id)
    foreign = Repo.get!(Page, c.foreign.id)
    assert :ok = Engine.authorize_change(c.scope, :update, Ecto.Changeset.change(own, title: "Allowed"))

    assert {:error, :forbidden} =
             Engine.authorize_change(c.scope, :update, Ecto.Changeset.change(own, creator_id: foreign.creator_id))

    assert {:error, :forbidden} =
             Engine.authorize_change(c.scope, :update, Ecto.Changeset.change(foreign, creator_id: own.creator_id))
  end

  test "export uses its own query policy and restores normal reads afterwards", c do
    Boundary.with_scope(c.scope, fn ->
      exported = Boundary.with_query_action(:export, Page, fn -> Repo.all(Boundary.query(Page, Page)) end)
      assert Enum.map(exported, & &1.id) == [c.own.id]
      assert length(Repo.all(Boundary.query(Page, Page))) == 2
    end)
  end

  # Audit F32: a heavy entry's form loads in a start_async task wrapped by
  # capture_context, which ran the read with no scope and so no policy.
  test "work captured for another process keeps the caller's scope and query action", c do
    read = fn -> Repo.all(Boundary.query(Page, Page)) end
    in_task = fn fun -> fun |> Brando.Tenant.capture_context() |> Task.async() |> Task.await() end

    Boundary.with_scope(c.scope, fn ->
      ids = read |> in_task.() |> Enum.map(& &1.id) |> Enum.sort()
      assert ids == Enum.sort([c.own.id, c.hidden_export.id])

      assert [%{id: id}] = Boundary.with_query_action(:export, Page, fn -> in_task.(read) end)
      assert id == c.own.id

      get = Brando.Tenant.capture_context(fn page_id -> Repo.get(Boundary.query(Page, Page), page_id) end)
      assert nil == Task.async(fn -> get.(c.foreign.id) end) |> Task.await()
    end)
  end

  test "live previews recheck record policies after ownership changes", c do
    alias Brando.Authorization.Preview
    key = "POLICY-PREVIEW-#{Ecto.UUID.generate()}"
    own = Repo.get!(Page, c.own.id)
    assert :ok = Boundary.with_scope(c.scope, fn -> Preview.register(key, Ecto.Changeset.change(own)) end)
    on_exit(fn -> Preview.cleanup(key) end)
    assert :ok = Preview.authorize(key, c.scope.user_id)
    Repo.update_all(from(p in Page, where: p.id == ^own.id), set: [creator_id: c.foreign.creator_id])
    assert {:error, :forbidden} = Preview.authorize(key, c.scope.user_id)
  end

  test "a policy without a query implementation fails closed", c do
    assert [] == Repo.all(Engine.scope(c.scope, :read, UnscopedPage))
  end

  test "mutation notifications respect record read policies", c do
    alias Brando.Authorization.Realtime
    payload = %{authorization: %{prefix: c.scope.prefix, schema: Page, entry_id: c.own.id}}
    assert Realtime.notification_allowed?(c.scope, payload)
    refute Realtime.notification_allowed?(c.scope, put_in(payload, [:authorization, :entry_id], c.foreign.id))
  end
end

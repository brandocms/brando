defmodule Brando.Drafts.StoreEnvironmentTest do
  # A write of unsaved edits against an environment's copy and its deletion,
  # each on a connection of its own, with real schemas.
  # Not async: sets :repo_module, :tenancy_mode and :environment_schema_cloner for the node
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Brando.Test.Contention
  import Brando.Test.RecoveryDrafts
  import Brando.Test.Support
  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Environments
  alias Brando.Pages.Page
  alias Brando.Tenant
  alias Brando.Tenant.Registry
  alias Brando.Tenant.Setup
  alias Brando.Test.Committed
  alias Brando.Test.Committed.Repo
  alias Brando.Users.User

  # An environment with the one table these drafts are on
  defmodule Cloner do
    @behaviour Brando.Environments.SchemaCloner

    @impl true
    def clone_schema(source, target) do
      :ok = Brando.Environments.Schema.create(target)
      Repo.query!(~s|CREATE TABLE "#{target}".pages (LIKE "#{source}".pages INCLUDING ALL)|)
      Repo.query!(~s|INSERT INTO "#{target}".pages SELECT * FROM "#{source}".pages|)
      :ok
    end
  end

  defmodule FailingCloner do
    @behaviour Brando.Environments.SchemaCloner

    @impl true
    def clone_schema(source, target) do
      if String.ends_with?(source, "_production"), do: {:error, :disk_full}, else: Cloner.clone_schema(source, target)
    end
  end

  setup_all do
    Committed.template()
  end

  setup %{template: template} do
    :ok = Committed.start(template)

    owner =
      Repo.insert!(%User{name: "A", email: "a@example.com", password: "x", role: :superuser, language: :en})

    page = Repo.insert!(%Page{title: "Page", uri: "page", language: :en, template: "default.html", status: :draft})

    put_test_env(:environment_schema_cloner, Cloner)
    put_test_env(:tenancy_mode, :multi, global: true)
    on_exit(fn -> Tenant.put_prefix(nil) end)

    {:ok, site} =
      Registry.create_site(%{
        name: "Recovery",
        key: "recovery",
        languages: ["en"],
        default_language: "en",
        status: :active
      })

    [production, staging] =
      for key <- ["production", "staging"] do
        {:ok, environment} = Registry.create_environment(site, %{name: key, key: key, live: key == "production"})
        :ok = Cloner.clone_schema("public", Tenant.prefix(site, environment))
        environment
      end

    prefix = Tenant.prefix(site, staging)
    Tenant.put_prefix(prefix)
    {:ok, content_id} = Registry.content_id(prefix)

    # The same ID, in both environments
    {:ok,
     owner: owner,
     page: page,
     site: site,
     production: production,
     staging: staging,
     prefix: prefix,
     draft: draft(page, owner, content_id: content_id),
     copy: fn -> Environments.copy_environment(production, staging, creator: owner) end}
  end

  test "written before a copy, it is offered for review only", c do
    write = hold(fn -> store(c.draft, [edit("title", "Old content", 1)]) end)
    copy = waiter(c.copy)
    assert {:ok, :open} = commit(write)
    assert {:ok, _} = Task.await(copy, 60_000)

    assert [%{review_only: true} = offer] = Drafts.Store.offers(identity(c.draft))
    assert {:error, :content_replaced} = Drafts.take(offer, Ecto.UUID.generate())
    assert {:error, :content_replaced} = store(c.draft, [edit("title", "Late", 2)])
    assert values(c.draft) == %{"title" => "Old content"}

    # Its ID is a page of the new content too
    {:ok, content_id} = Registry.content_id(c.prefix)
    new = draft(c.page, c.owner, content_id: content_id)
    assert {:ok, :open} = store(new, [edit("title", "New content", 1)])
    assert [%{review_only: false}, %{review_only: true}] = Drafts.Store.offers(identity(c.draft))
    assert :ok = Drafts.discard(offer)
  end

  test "sent while the copy runs or after it, it is refused", c do
    # Its content has its new name, and the old tables are dropped but not committed
    copy = hold(c.copy)
    write = waiter(fn -> store(c.draft, [edit("title", "Late", 1)]) end)
    assert {:ok, _} = commit(copy)

    # It waited for a table that is gone, and is sent again
    assert Task.await(write) in [{:error, :failed}, {:error, :content_replaced}]
    assert {:error, :content_replaced} = store(c.draft, [edit("title", "Late", 1)])
    assert Repo.aggregate(RecoveryDraft, :count) == 0
  end

  test "that holds its entry when the copy names the new content, it is refused before the old is dropped", c do
    write = pause(fn -> store(c.draft, [edit("title", "Old content", 1)]) end, "FOR KEY SHARE")
    # Waits to drop the table the write has read
    copy = waiter(c.copy)
    assert {:error, :content_replaced} = resume(write)
    assert {:ok, _} = Task.await(copy, 60_000)
    assert Repo.aggregate(RecoveryDraft, :count) == 0
  end

  test "after a copy that failed and was undone, it is the same content", c do
    store(c.draft, [edit("title", "A", 1)])
    put_test_env(:environment_schema_cloner, FailingCloner)
    assert {:error, {:copy_failed, :disk_full, :ok}} = c.copy.()

    assert {:ok, :open} = store(c.draft, [edit("title", "B", 2)])
    assert [%{review_only: false}] = Drafts.Store.offers(identity(c.draft))
  end

  test "one ID in two environments is two entries", c do
    production = Tenant.prefix(c.site, c.production)
    {:ok, content_id} = Registry.content_id(production)
    live = Tenant.with_prefix(production, fn -> draft(c.page, c.owner, content_id: content_id) end)
    assert {:ok, :open} = store(c.draft, [edit("title", "Staging", 1)])
    assert {:ok, :open} = store(live, [edit("title", "Production", 1)])
    assert [%{edits: [%{value: %{"title" => "Staging"}}]}] = Drafts.Store.offers(identity(c.draft))

    assert {:ok, _} = Brando.Query.delete(Brando.Repo.get!(Page, c.page.id))
    assert header(c.draft) == nil
    assert header(live)
  end

  describe "a save from a page opened" do
    setup c do
      page = Brando.Repo.get!(Page, c.page.id)
      change = &Ecto.Changeset.change/2

      # The sequence of the page table's IDs stays in `public`: with an ID, a first save has a receipt
      new = %Page{language: :en, template: "default.html", status: :draft}
      creation = draft(Page, c.owner, content_id: c.draft.content_id)

      {:ok,
       save: fn ->
         page
         |> change.(title: "Old content")
         |> Drafts.collect([flush(c.draft, [settled("title", 1)])])
         |> Brando.Repo.update()
       end,
       first_save: fn ->
         new
         |> change.(id: 9001, title: "New page", uri: "new")
         |> Drafts.first_save(flush(creation, [settled("title", 1)]))
         |> Brando.Repo.insert()
       end}
    end

    defp titles, do: Brando.Repo.all(from(p in Page, order_by: p.id, select: p.title))

    test "before a copy is refused, and leaves the new content as it is", c do
      assert {:ok, _} = c.copy.()

      for save <- [c.save, c.first_save] do
        assert {:error, refused} = save.()
        assert Drafts.content_replaced?(refused)
        assert Drafts.saved_entry(refused) == nil
      end

      assert titles() == ["Page"]
      assert Repo.aggregate(RecoveryDraft, :count) == 0
    end

    test "before a copy that has named the new content is refused", c do
      save = pause(c.save, "FOR UPDATE")
      copy = waiter(c.copy)
      assert {:error, refused} = resume(save)
      assert Drafts.content_replaced?(refused)
      assert {:ok, _} = Task.await(copy, 60_000)
      assert titles() == ["Page"]
    end

    test "on the present content is saved before the copy replaces it", c do
      for save <- [c.save, c.first_save] do
        saved = hold(save)
        copy = waiter(fn -> Registry.put_content_id(c.prefix, c.draft.content_id) end)
        assert {:ok, _} = commit(saved)
        assert :ok = Task.await(copy)
      end

      assert titles() == ["Old content", "New page"]
    end

    # Nothing says what content it is, so nothing tells whether it has been replaced
    test "in a schema that no environment has saves a working copy once", c do
      Repo.delete!(c.staging)
      copy = %{c.draft | content_id: nil, copy_id: Ecto.UUID.generate()}

      save = fn title ->
        Page
        |> Brando.Repo.get!(c.page.id)
        |> Ecto.Changeset.change(title: title)
        |> Drafts.collect([], copy)
        |> Brando.Repo.update()
      end

      assert {:ok, _} = save.("Saved")
      assert {:error, refused} = save.("Again")
      assert Drafts.copy_over?(refused)
      assert titles() == ["Saved"]
    end

    # The site's deletion takes the tables before the content
    test "in a site being deleted does not lock it up", c do
      {:ok, archived} = Setup.archive_site(c.site, actor: :system)
      save = pause(c.first_save, ~s("content_id"))
      delete = waiter(fn -> Setup.delete_site(archived, force: true, actor: :system) end)
      assert {:ok, _} = resume(save)
      assert {:ok, _} = Task.await(delete, 60_000)
      assert Repo.aggregate(from(d in RecoveryDraft, where: d.scope == ^c.prefix), :count) == 0
    end
  end

  describe "a recovery copy of a new entry" do
    setup c do
      identity = Drafts.identity(Page, nil, c.owner.id)
      opened_in = Drafts.environment(identity)
      payload = %{"main" => %{"title" => "Typed"}}
      write = fn -> Drafts.write(identity, Ecto.UUID.generate(), 1, payload, "base", 0, environment: opened_in) end
      delete = fn -> Environments.delete_environment(c.staging, actor: :system) end
      {:ok, identity: identity, write: write, delete: delete}
    end

    test "goes with the environment whose deletion waited for it", c do
      write = hold(c.write)
      delete = waiter(c.delete)
      assert {:ok, _} = commit(write)
      assert {:ok, _} = Task.await(delete, 60_000)
      assert Repo.aggregate(Drafts.EntryDraft, :count) == 0
    end

    test "that arrives while the environment is deleted, or later, finds it gone", c do
      delete = hold(c.delete)
      write = waiter(c.write)
      assert {:ok, _} = commit(delete)
      assert {:error, :environment_deleted} = Task.await(write)
      assert {:error, :environment_deleted} = c.write.()

      # The same keys, and so the same scope, but not where it was typed
      {:ok, again} = Registry.create_environment(c.site, %{name: "staging", key: "staging", live: false})
      assert Tenant.prefix(c.site, again) == c.prefix
      assert {:error, :environment_deleted} = c.write.()
      assert Drafts.list(c.identity) == []
    end
  end

  describe "the purge" do
    setup c do
      production = Tenant.prefix(c.site, c.production)
      {:ok, content_id} = Registry.content_id(production)
      live = Tenant.with_prefix(production, fn -> draft(c.page, c.owner, content_id: content_id) end)
      for draft <- [c.draft, live], do: assert({:ok, :open} = store(draft, [edit("title", "A", 1)]))

      {:ok, copy} =
        Drafts.write(Drafts.identity(Page, c.page.id, c.owner.id), Ecto.UUID.generate(), 1, %{"main" => %{}}, "base", 0)

      left = fn -> {header(c.draft) != nil, Repo.get(Drafts.EntryDraft, copy.id) != nil} end
      {:ok, live: live, copy: copy, left: left}
    end

    test "looks for an entry in the environment its work is from", c do
      Repo.query!(~s|DELETE FROM "#{c.prefix}".pages|)
      assert {2, _} = Drafts.purge()
      assert c.left.() == {false, false}
      assert header(c.live)
    end

    test "keeps the work when the environment cannot be read, or is not whole", c do
      # A copy that fails halfway: every table is there first, then the rows, then the keys
      Repo.query!(~s|ALTER TABLE "#{c.prefix}".pages DROP CONSTRAINT pages_pkey|)
      Repo.query!(~s|DELETE FROM "#{c.prefix}".pages|)
      assert {0, _} = Drafts.purge()
      Repo.query!(~s|DROP TABLE "#{c.prefix}".pages|)
      assert {0, _} = Drafts.purge()
      assert c.left.() == {true, true}
    end

    test "keeps work from before the content was moved to a site", c do
      Repo.update_all(RecoveryDraft, set: [scope: "public"])
      Repo.update_all(Drafts.EntryDraft, set: [scope: "public"])
      Repo.query!("DELETE FROM public.pages")
      assert {0, _} = Drafts.purge()
      assert c.left.() == {true, true}
    end
  end

  describe "the purge, of what it can only judge by the content it finds," do
    test "keeps the work in public on a node that has not turned tenancy on after a move", c do
      public = draft(c.page, c.owner, scope: "public", content_id: nil)
      assert {:ok, :open} = store(public, [edit("title", "A", 1)])
      Repo.query!("DELETE FROM public.pages")
      put_test_env(:tenancy_mode, :none, global: true)
      assert {0, _} = Drafts.purge()
      assert header(public)
    end

    test "keeps work on content a copy replaced for thirty days", c do
      assert {:ok, :open} = store(c.draft, [edit("title", "A", 1)])
      :ok = Registry.put_content_id(c.prefix, Ecto.UUID.generate())
      Repo.query!(~s|DELETE FROM "#{c.prefix}".pages|)
      assert {0, _} = Drafts.purge()
      assert header(c.draft)

      Repo.update_all(Drafts.RecoveryEdit, set: [updated_at: DateTime.add(DateTime.utc_now(), -31, :day)])
      assert {1, _} = Drafts.purge()
      assert header(c.draft) == nil
    end
  end

  # An account's own record is in every environment, so dropping the schema
  # does not keep a write of its form waiting: the lock on its content does
  test "a write the environment's deletion waited for goes with it", c do
    account = draft(c.owner, c.owner, content_id: c.draft.content_id)
    delete = fn -> Environments.delete_environment(c.staging, actor: :system) end

    # Its first write: the deletion cannot see the draft before it commits
    write = hold(fn -> store(account, [edit("name", "A", 1)]) end)
    deleted = waiter(delete)
    assert {:ok, :open} = commit(write)
    assert {:ok, _} = Task.await(deleted, 60_000)
    assert header(account) == nil
    assert {:error, :content_replaced} = store(account, [edit("name", "B", 2)])
  end

  test "a write that waited for the environment's deletion finds it gone", c do
    account = draft(c.owner, c.owner, content_id: c.draft.content_id)
    store(account, [edit("name", "A", 1)])
    delete = hold(fn -> Environments.delete_environment(c.staging, actor: :system) end)
    write = waiter(fn -> store(account, [edit("name", "B", 2)]) end)
    assert {:ok, _} = commit(delete)
    assert {:error, :content_replaced} = Task.await(write)
    assert Repo.aggregate(from(d in RecoveryDraft, where: d.scope == ^c.prefix), :count) == 0
  end
end

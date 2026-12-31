defmodule Brando.Drafts.StoreConcurrencyTest do
  # A write of unsaved edits against everything that settles, takes, discards
  # or deletes them, each on a connection of its own, in both commit orders.
  # Not async: commits outside the sandbox
  use ExUnit.Case, async: false

  # Two first writes of one draft meet on its key, which is logged
  @moduletag :capture_log

  import Brando.Test.CommittedRows, only: [delete_since!: 1, last_ids: 0]
  import Brando.Test.Contention
  import Brando.Test.RecoveryDrafts
  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Pages.Page
  alias Brando.SoftDelete.Query
  alias Brando.SyncTest.Article
  alias Brando.Users.User
  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    before = last_ids()

    on_exit(fn ->
      # The drafts go with their owners, whose rows are then deleted without
      # their foreign keys
      Sandbox.unboxed_run(Repo, fn ->
        for source <- [RecoveryDraft, Drafts.EntryDraft],
            do: Repo.delete_all(from(d in source, where: d.owner_id > ^before["users"]))
      end)

      delete_since!(before)
    end)

    :ok = Sandbox.checkout(Repo, sandbox: false)
    unique = System.unique_integer([:positive])
    [owner, other] = for n <- 1..2, do: account("author#{n}-#{unique}")

    page =
      Repo.insert!(%Page{title: "Page", uri: "page-#{unique}", language: :en, template: "default.html", status: :draft})

    {:ok, owner: owner, other: other, page: page, draft: draft(page, owner), unique: unique}
  end

  defp account(name),
    do: Repo.insert!(%User{name: name, email: "#{name}@example.com", password: "x", role: :superuser, language: :en})

  defp drafts_of(owner), do: Repo.all(from(d in RecoveryDraft, where: d.owner_id == ^owner.id))

  describe "a write and the save that settled it" do
    for stored? <- [true, false] do
      test "the write first (#{if stored?, do: "of a stored draft", else: "the draft's first"})", c do
        if unquote(stored?), do: store(c.draft, [edit("subtitle", "Other", 1)])
        write = hold(fn -> store(c.draft, [edit("title", "Saved", 2)]) end)
        settle = waiter(fn -> Drafts.settle(c.draft, [settled("title", 2)]) end)

        assert {:ok, :open} = commit(write)

        # Two first writes of one draft meet on its key, and the session sends the second again
        case Task.await(settle) do
          {:ok, status} -> assert status == if(unquote(stored?), do: :open, else: :settled)
          {:error, :failed} -> assert {:ok, :settled} = Drafts.settle(c.draft, [settled("title", 2)])
        end

        assert values(c.draft)["title"] == nil
      end

      test "the save first (#{if stored?, do: "of a stored draft", else: "nothing stored"})", c do
        if unquote(stored?), do: store(c.draft, [edit("title", "Older", 1)])
        settle = hold(fn -> Drafts.settle(c.draft, [settled("title", 2)]) end)
        write = waiter(fn -> store(c.draft, [edit("title", "Saved", 2)]) end)

        assert {:ok, :settled} = commit(settle)
        assert {:error, reason} = Task.await(write)
        assert reason in [:closed, :failed]
        assert {:error, :closed} = store(c.draft, [edit("title", "Saved", 2)])
        assert values(c.draft) == %{"title" => nil}
      end
    end
  end

  test "of two writes at once the later edit stays, whichever commits first", c do
    store(c.draft, [edit("title", "First", 1)])

    for {first, second, latest} <- [{2, 3, "Edit 3"}, {5, 4, "Edit 5"}] do
      one = hold(fn -> store(c.draft, [edit("title", "Edit #{first}", first)]) end)
      two = waiter(fn -> store(c.draft, [edit("title", "Edit #{second}", second)]) end)
      assert {:ok, :open} = commit(one)
      assert {:ok, :open} = Task.await(two)
      assert values(c.draft) == %{"title" => latest}
    end
  end

  describe "a write and a discard" do
    setup c do
      store(c.draft, [edit("title", "Shown", 1)])
      [offer] = Drafts.Store.offers(identity(c.draft))
      {:ok, offer: offer}
    end

    test "the write first: what was not shown is kept", c do
      write = hold(fn -> store(c.draft, [edit("title", "Not shown", 2)]) end)
      discard = waiter(fn -> Drafts.discard(c.offer) end)
      assert {:ok, :open} = commit(write)
      assert {:error, :changed} = Task.await(discard)
      assert values(c.draft) == %{"title" => "Not shown"}
    end

    test "the discard first: the write does not bring it back", c do
      discard = hold(fn -> Drafts.discard(c.offer) end)
      write = waiter(fn -> store(c.draft, [edit("title", "Late", 2)]) end)
      assert :ok = commit(discard)
      assert {:error, :closed} = Task.await(write)
      assert header(c.draft).status == :discarded
      assert values(c.draft) == %{"title" => nil}
    end

    test "restoring first: the write is refused, and the restored draft whole", c do
      take = hold(fn -> Drafts.take(c.offer, Ecto.UUID.generate()) end)
      write = waiter(fn -> store(c.draft, [edit("title", "Late", 2)]) end)
      assert {:ok, %{edits: [%{value: %{"title" => "Shown"}}]}} = commit(take)
      assert {:error, :taken} = Task.await(write)
      assert values(c.draft) == %{"title" => "Shown"}
    end

    test "the write first: restoring takes what it wrote", c do
      write = hold(fn -> store(c.draft, [edit("title", "Last", 2)]) end)
      take = waiter(fn -> Drafts.take(c.offer, Ecto.UUID.generate()) end)
      assert {:ok, :open} = commit(write)
      assert {:ok, %{edits: [%{value: %{"title" => "Last"}}]}} = Task.await(take)
    end

    test "of restoring and discarding, or restoring twice, the first wins", c do
      restore = fn -> Drafts.take(c.offer, Ecto.UUID.generate()) end

      for {second, refused} <- [{restore, :taken}, {fn -> Drafts.discard(c.offer) end, :taken}] do
        give_back(c.draft)
        first = hold(restore)
        loser = waiter(second)
        assert {:ok, _} = commit(first)
        assert {:error, ^refused} = Task.await(loser)
        assert values(c.draft) == %{"title" => "Shown"}
      end

      give_back(c.draft)
      first = hold(fn -> Drafts.discard(c.offer) end)
      loser = waiter(restore)
      assert :ok = commit(first)
      assert {:error, :closed} = Task.await(loser)
    end

    defp give_back(draft),
      do: Repo.update_all(from(d in RecoveryDraft, where: d.id == ^draft.id), set: [writer: draft.writer])

    test "a restored edit that moves, and a second restore", c do
      mine = draft(c.page, c.owner)
      {:ok, taken} = Drafts.take(c.offer, mine.writer)
      move = fn -> store(mine, [edit("title", "Shown", 9)], moved: %{c.draft.id => [["title"]]}) end

      moved = hold(move)
      second = waiter(fn -> Drafts.take(taken, Ecto.UUID.generate()) end)
      assert {:ok, :open} = commit(moved)
      assert {:error, :closed} = Task.await(second)
      assert header(c.draft).status == :moved
      assert values(mine) == %{"title" => "Shown"}
    end
  end

  describe "a write and a permanent deletion" do
    setup c do
      page = c.page |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      store(c.draft, [edit("title", "Stored", 1)])
      {:ok, purge: fn -> Query.purge_entry(Page, page.id, page.deleted_at, :system) end}
    end

    test "the write first: it goes with the entry", c do
      write = hold(fn -> store(c.draft, [edit("title", "Last", 2)]) end)
      purge = waiter(c.purge)
      assert {:ok, :open} = commit(write)
      assert :ok = Task.await(purge)
      refute Repo.get(Page, c.page.id)
      assert header(c.draft) == nil
    end

    test "the deletion first: a stored draft and a new one find the entry gone", c do
      purge = hold(c.purge)
      late = waiter(fn -> store(c.draft, [edit("title", "Late", 2)]) end)
      new = waiter(fn -> store(draft(c.page, c.other), [edit("title", "Late", 2)]) end)
      copy = waiter(fn -> Drafts.write(identity(c.draft), Ecto.UUID.generate(), 1, %{"main" => %{}}, "base", 0) end)
      assert :ok = commit(purge)
      assert for(task <- [late, new, copy], do: Task.await(task)) == List.duplicate({:error, :entry_deleted}, 3)
      assert drafts_of(c.owner) ++ drafts_of(c.other) == []
      assert Repo.all(from(d in Drafts.EntryDraft, where: d.owner_id == ^c.owner.id)) == []
    end

    test "a deletion that rolls back keeps the draft, and lets the write in", c do
      purge = hold(c.purge)
      write = waiter(fn -> store(c.draft, [edit("title", "Last", 2)]) end)
      roll_back(purge)
      assert {:ok, :open} = Task.await(write)
      assert values(c.draft) == %{"title" => "Last"}
    end

    test "an entry without a trash", c do
      article =
        Repo.insert!(%Article{title: "A", slug: "a-#{c.unique}", language: :en, status: :draft, creator_id: c.owner.id})

      draft = draft(article, c.owner)
      store(draft, [edit("title", "A", 1)])

      write = hold(fn -> store(draft, [edit("title", "B", 2)]) end)
      delete = waiter(fn -> Brando.SyncTest.delete_article(article.id) end)
      assert {:ok, :open} = commit(write)
      assert {:ok, _} = Task.await(delete)
      assert header(draft) == nil
      assert {:error, :entry_deleted} = store(draft, [edit("title", "C", 3)])
    end

    test "purging the account", c do
      author = c.other |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      purge = fn -> Query.purge_entry(User, author.id, author.deleted_at, :system) end
      draft = draft(c.page, author)

      # Held by neither: an earlier draft it is restoring from, and a new one
      store(draft, [edit("title", "A", 1)])
      mine = draft(c.page, author, writer: draft.writer)
      purged = hold(purge)
      write = waiter(fn -> store(mine, [edit("title", "A", 2)], moved: %{draft.id => [["title"]]}) end)
      assert :ok = commit(purged)
      assert {:error, :owner_deleted} = Task.await(write)
      assert [header(draft), header(mine)] == [nil, nil]
      assert header(c.draft)
    end
  end

  describe "a write and a save" do
    # The save takes the entry before the draft, as the write does: with the
    # draft first, each would wait for what the other holds
    test "the save waits for a write that has the entry and not yet the draft", c do
      store(c.draft, [edit("title", "First", 1)])
      write = pause(fn -> store(c.draft, [edit("title", "Second", 2)]) end, "FOR KEY SHARE")

      save =
        waiter(fn ->
          c.page
          |> Ecto.Changeset.change(uri: "moved-#{c.unique}")
          |> Drafts.collect([flush(c.draft, [settled("title", 1)])])
          |> Repo.update()
        end)

      assert {:ok, :open} = resume(write)
      assert {:ok, _} = Task.await(save)
      assert %{operation: 2, collected: nil} = row(c.draft, "title")
    end

    for way <- [:saved, :activated] do
      test "of two that end a working copy the second waits and is refused, when it is #{way}", c do
        copy = %{c.draft | copy_id: Ecto.UUID.generate()}
        first = hold(fn -> update(c, [flush(copy, [])], copy) end)

        second =
          waiter(fn ->
            if unquote(way) == :saved,
              do: update(c, [flush(copy, [])], copy),
              else:
                Repo.transaction(fn ->
                  Drafts.Store.hold_entry(Page, c.page.id, :update, copy.scope) && Drafts.end_copy(copy)
                end)
          end)

        assert {:ok, _} = commit(first)

        case Task.await(second) do
          {:error, refused} -> assert Drafts.copy_over?(refused)
          {:ok, ended} -> assert ended == {:error, :copy_over}
        end
      end
    end

    test "the save waits for the write before it marks what it collected", c do
      store(c.draft, [edit("title", "First", 1)])
      write = hold(fn -> store(c.draft, [edit("title", "Collected", 2)]) end)

      # A changed URI needs the lock a deletion takes
      save =
        waiter(fn ->
          c.page
          |> Ecto.Changeset.change(title: "Collected", uri: "moved-#{c.unique}")
          |> Drafts.collect([flush(c.draft, [settled("title", 2)])])
          |> Repo.update()
        end)

      assert {:ok, :open} = commit(write)
      assert {:ok, _} = Task.await(save)
      assert row(c.draft, "title").collected == 2
    end

    # What was stored when the save took the operations: an earlier edit of the
    # address, another address, or nothing
    for {stored, title} <- [
          {"an earlier edit", ["title"]},
          {"another edit", ["subtitle"]},
          {"nothing", []}
        ] do
      test "the write waits for the save, and keeps what the save collected (#{stored} stored)", c do
        for name <- unquote(title), do: store(c.draft, [edit(name, "First", 1)])
        save = hold(fn -> update(c, [flush(c.draft, [settled("title", 2)])]) end)
        write = waiter(fn -> store(c.draft, [edit("title", "Collected", 2), edit("uri", "Typed since", 3)]) end)
        assert {:ok, _} = commit(save)
        assert {:ok, :open} = Task.await(write)

        # The session is gone before it could verify the save
        assert possibly_saved(c.draft) == Map.new(unquote(title) ++ ["uri"], &{&1, false}) |> Map.put("title", true)

        # Edited again: that was not in the save
        store(c.draft, [edit("title", "Typed since", 4)])
        assert possibly_saved(c.draft)["title"] == false
      end
    end

    test "the earlier edit is possibly saved when the write of the later is lost", c do
      store(c.draft, [edit("title", "First", 1)])
      assert {:ok, _} = update(c, [flush(c.draft, [settled("title", 2)])])
      assert possibly_saved(c.draft) == %{"title" => true}
    end

    test "a second save is kept through the settling of the first", c do
      store(c.draft, [edit("title", "First", 1)])
      assert {:ok, _} = update(c, [flush(c.draft, [settled("title", 2)])])

      # Sent before the second edit. It leaves nothing unsaved, so the session
      # goes on in a draft of its own.
      assert {:ok, :settled} = Drafts.settle(c.draft, [settled("title", 1)])
      next = %{c.draft | id: Ecto.UUID.generate()}
      assert {:ok, :open} = store(next, [edit("title", "Second", 2)], continues: c.draft.id)
      assert possibly_saved(next) == %{"title" => true}
    end

    test "a second save is kept when the first settled just before it", c do
      store(c.draft, [edit("title", "First", 1)])
      assert {:ok, :settled} = Drafts.settle(c.draft, [settled("title", 1)])

      # The session has not heard yet, and names the draft it knows
      assert {:ok, _} = update(c, [flush(c.draft, [settled("title", 2)])])
      next = %{c.draft | id: Ecto.UUID.generate()}
      assert {:ok, :open} = store(next, [edit("title", "Second", 2)], continues: c.draft.id)
      assert possibly_saved(next) == %{"title" => true}
    end

    # The save of an account holds that account's row, and can hold edits of
    # another one whose own save holds edits of this one
    test "a save does not wait for the account of another whose edits it took", c do
      locked = hold(fn -> Repo.one(from(u in User, where: u.id == ^c.other.id, select: u.id, lock: "FOR UPDATE")) end)
      theirs = draft(c.page, c.other)
      save = Task.async(fn -> update(c, [flush(theirs, [settled("title", 1)])]) end)
      assert {:ok, {:ok, %{title: "Collected"}}} = Task.yield(save, 5_000) || Task.shutdown(save)
      assert commit(locked) == c.other.id
    end

    test "what a save took of an account that is purged does not stop it", c do
      gone = draft(c.page, %{id: 0})
      assert {:ok, _} = update(c, [flush(gone, [settled("uri", 1)]), flush(c.draft, [settled("title", 1)])])
      store(c.draft, [edit("title", "Collected", 1)])
      assert possibly_saved(c.draft) == %{"title" => true}
    end

    defp update(c, flushes, copy \\ nil) do
      # A changed URI needs the lock a deletion takes
      c.page
      |> Ecto.Changeset.change(title: "Collected", uri: "moved-#{c.unique}")
      |> Drafts.collect(flushes, copy)
      |> Repo.update()
    end

    defp possibly_saved(draft) do
      [offer] = Drafts.Store.offers(identity(draft))
      Map.new(offer.edits, fn %{address: [name], possibly_saved: saved?} -> {name, saved?} end)
    end
  end

  describe "two first saves at once" do
    setup c do
      new = draft(Article, c.owner)

      save = fn slug ->
        %Article{}
        |> Article.changeset(%{title: "New", slug: "#{slug}-#{c.unique}", language: "en", status: "draft"}, c.owner)
        |> Drafts.first_save(flush(new, [settled("title", 1)]))
        |> Repo.insert()
      end

      {:ok, new: new, save: save}
    end

    for stored? <- [true, false] do
      test "create one entry (#{if stored?, do: "with", else: "before"} a stored draft)", c do
        if unquote(stored?), do: store(c.new, [edit("title", "New", 1)])
        first = hold(fn -> c.save.("one") end)
        second = waiter(fn -> c.save.("two") end)

        assert {:ok, article} = commit(first)
        assert {:error, refused} = Task.await(second)
        assert Drafts.saved_entry(refused) == article.id
        assert [_] = articles(c.owner)
      end
    end

    defp articles(owner), do: Repo.all(from(a in Article, where: a.creator_id == ^owner.id))

    test "the second creates it when the first fails", c do
      first = hold(fn -> c.save.("one") end)
      second = waiter(fn -> c.save.("two") end)
      roll_back(first)
      assert {:ok, %{id: id}} = Task.await(second)
      assert [%{id: ^id}] = articles(c.owner)
    end

    test "a write sent before the save is stored for the entry", c do
      save = hold(fn -> c.save.("one") end)
      write = waiter(fn -> store(c.new, [edit("title", "New", 1), edit("subtitle", "More", 2)]) end)
      assert {:ok, article} = commit(save)
      assert {:ok, :open} = Task.await(write)
      assert header(c.new).entry_id == article.id
      assert possibly_saved(%{c.new | entry_id: article.id}) == %{"title" => true, "subtitle" => false}
    end

    test "restoring the new entry in another tab waits for the save, and finds the draft with the entry", c do
      store(c.new, [edit("title", "New", 1)])
      [offer] = Drafts.Store.offers(identity(c.new))
      save = hold(fn -> c.save.("one") end)
      restore = waiter(fn -> Drafts.take(offer, Ecto.UUID.generate()) end)
      assert {:ok, _} = commit(save)
      assert {:error, :taken} = Task.await(restore)
    end

    test "a write sent before the save finds the entry it created deleted", c do
      assert {:ok, article} = c.save.("one")
      delete = hold(fn -> Brando.SyncTest.delete_article(article.id) end)
      write = waiter(fn -> store(c.new, [edit("title", "New", 1)]) end)
      assert {:ok, _} = commit(delete)
      assert {:error, :entry_deleted} = Task.await(write)
      assert [%{status: :discarded}] = drafts_of(c.owner)
    end

    test "a write that is storing the draft gets the receipt", c do
      write = hold(fn -> store(c.new, [edit("title", "New", 1)]) end)
      save = waiter(fn -> c.save.("one") end)
      assert {:ok, :open} = commit(write)
      assert {:ok, article} = Task.await(save)
      assert %{entry_id: id, creation_id: creation_id} = header(c.new)
      assert {id, creation_id} == {article.id, c.new.creation_id}
      assert row(c.new, "title").collected == 1
    end
  end
end

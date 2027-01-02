defmodule Brando.Drafts.StoreTest do
  # The group setup takes the authorization lock
  use Brando.ConnCase, async: true, group: :shared_locks

  import Brando.Test.RecoveryDrafts
  import ExUnit.CaptureLog

  alias Brando.Drafts
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.SyncTest.Article

  setup do
    [owner, other] = for _ <- 1..2, do: Factory.insert(:random_user)
    page = Factory.insert(:page)
    {:ok, owner: owner, other: other, page: page, draft: draft(page, owner)}
  end

  describe "store" do
    test "keeps the latest value of each address, with what it was made over", %{draft: draft} do
      assert {:ok, :open} =
               store(draft, [
                 edit("title", "First", 1, base: "abc", label: "Intro"),
                 edit("subtitle", "Sub", 2)
               ])

      assert {:ok, :open} = store(draft, [edit("title", "Second", 3, base: "abc", label: "Intro")])

      assert values(draft) == %{"title" => "Second", "subtitle" => "Sub"}
      assert %{base: "abc", label: "Intro", operation: 3, streams: %{"page" => 3}} = row(draft, "title")
      assert %{status: :open, entry_id: id, payload: %{}, closed_at: nil} = header(draft)
      assert id == draft.entry_id
    end

    test "an address keeps the path's strings and numbers apart", %{draft: draft} do
      edits = for path <- [["title", "en"], ["rows", 1], ["rows", "1"]], do: edit("x", 1, 1, address: path)
      assert {:ok, :open} = store(draft, edits)
      [offer] = Drafts.Store.offers(identity(draft))
      assert Enum.sort(Enum.map(offer.edits, & &1.address)) == Enum.sort([["title", "en"], ["rows", 1], ["rows", "1"]])
    end

    test "changes the payload only when one is given", %{draft: draft} do
      assert {:ok, :open} = store(%{draft | payload: %{"modules" => [1]}}, [edit("title", "A", 1)])
      assert {:ok, :open} = store(draft, [edit("title", "B", 2)])
      assert header(draft).payload == %{"modules" => [1]}
      assert {:ok, :open} = store(%{draft | payload: %{"modules" => [2]}, payload_operation: 2}, [])
      assert header(draft).payload == %{"modules" => [2]}
    end

    test "a payload is as late as the edits it came with, and does not replace a later one", %{draft: draft} do
      with_payload = fn payload, attrs -> struct!(draft, [payload: %{"modules" => [payload]}] ++ attrs) end
      assert {:ok, :open} = store(with_payload.("late", []), [edit("title", "New", 5), edit("subtitle", "B", 3)])

      assert {:ok, :open} = store(with_payload.("early", []), [edit("title", "Old", 4)])
      assert {:ok, :open} = store(with_payload.("early", payload_operation: 4), [])
      assert {:ok, :open} = Drafts.settle(with_payload.("early", []), [settled("subtitle", 3)])
      assert header(draft).payload == %{"modules" => ["late"]}
      assert values(draft) == %{"title" => "New", "subtitle" => nil}

      # The same write again, and a later one of the payload alone
      assert {:ok, :open} = store(with_payload.("again", []), [edit("title", "New", 5)])
      assert header(draft).payload == %{"modules" => ["again"]}
      assert {:ok, :open} = store(with_payload.("later", payload_operation: 6), [edit("title", "New", 5)])
      assert header(draft).payload == %{"modules" => ["later"]}
    end

    test "refuses an operation older than the one it holds, and merges the pages' input numbers", %{draft: draft} do
      store(draft, [edit("title", "New", 5, streams: %{"a" => 4, "b" => 1})])
      assert {:ok, :open} = store(draft, [edit("title", "Old", 4, streams: %{"a" => 3})])
      assert values(draft) == %{"title" => "New"}

      # From a page that never saw the other's input
      assert {:ok, :open} = store(draft, [edit("title", "Newer", 6, streams: %{"a" => 2, "c" => 1})])
      assert row(draft, "title").streams == %{"a" => 4, "b" => 1, "c" => 1}
    end

    test "settles the operation a save was verified to hold, and what came before it", %{draft: draft} do
      store(draft, [edit("title", "Saved", 3), edit("subtitle", "Typed since", 5), edit("year", 1, 4)])

      # `year` was edited again and saved before that edit was stored
      assert {:ok, :open} = store(draft, [settled("title", 3), settled("subtitle", 2), settled("year", 7)])
      assert values(draft) == %{"title" => nil, "subtitle" => "Typed since", "year" => nil}

      for late <- [edit("title", "Saved", 3), edit("year", 2, 7), edit("year", 1, 4)] do
        assert {:ok, :open} = store(draft, [late])
        assert row(draft, hd(late.address)).value == nil
      end

      assert {:ok, :open} = store(draft, [edit("title", "Again", 8)])
      assert values(draft) == %{"title" => "Again", "subtitle" => "Typed since", "year" => nil}
    end

    test "a draft with nothing unsaved closes, keeps no value, and never opens again", %{draft: draft} do
      store(%{draft | payload: %{"modules" => ["html"]}}, [edit("title", "Saved", 3, base: "b", label: "l")])

      assert {:ok, :settled} = Drafts.settle(draft, [edit("title", "Saved", 3)])

      assert %{status: :settled, payload: payload, closed_at: %DateTime{}} = header(draft)
      assert payload == %{}
      assert %{value: nil, base: nil, label: nil, operation: 3, streams: %{"page" => 3}} = row(draft, "title")

      assert {:error, :closed} = store(draft, [edit("title", "Late", 9)])
      assert values(draft) == %{"title" => nil}
      assert Drafts.Store.offers(identity(draft)) == []
    end

    test "an edit saved before it was stored is refused when its write arrives", %{draft: draft} do
      assert {:ok, :settled} = Drafts.settle(draft, [settled("title", 1)])
      assert {:error, :closed} = store(draft, [edit("title", "Late", 1)])
      assert values(draft) == %{"title" => nil}
    end

    test "the next draft of the same work is named by the one it goes on from", %{draft: draft} do
      store(draft, [edit("title", "A", 1), settled("title", 1)])
      next = %{draft | id: Ecto.UUID.generate()}
      assert {:ok, :open} = store(next, [edit("title", "B", 2)], continues: draft.id)
      assert header(draft).next_id == next.id
      assert header(draft).status == :settled
    end

    test "nothing to store leaves nothing", %{draft: draft} do
      assert {:ok, :settled} = store(draft, [])
      assert header(draft) == nil
    end

    test "only the session with the draft's token writes to it, for the account it belongs to", c do
      store(c.draft, [edit("title", "Mine", 1)])

      for changed <- [%{writer: Ecto.UUID.generate()}, %{owner_id: c.other.id}, %{form_name: "other"}] do
        assert {:error, :taken} = store(Map.merge(c.draft, changed), [edit("title", "Theirs", 2)])
      end

      assert values(c.draft) == %{"title" => "Mine"}
    end

    test "an account whose write fails leaves the others stored, and its text out of the log", c do
      mine = draft(c.page, c.owner)
      theirs = draft(c.page, c.other)
      gone = draft(c.page, %{id: 0})
      # jsonb refuses the null character, and quotes what it was given
      refused = edit("title", "secret words\0", 1)
      fine = edit("uri", "fine", 2)

      log =
        capture_log(fn ->
          assert %{
                   mine.id => {:error, {:unstorable, [["title"]]}},
                   gone.id => {:error, :owner_deleted},
                   theirs.id => {:ok, :open}
                 } ==
                   Drafts.store([
                     flush(mine, [refused, fine]),
                     flush(gone, [edit("title", "secret words", 1)]),
                     flush(theirs, [edit("title", "Stored", 1)])
                   ])
        end)

      assert log =~ "Storing recovery edits failed: untranslatable_character"
      refute log =~ "secret"
      assert values(theirs) == %{"title" => "Stored"}
      assert header(mine) == nil

      # The rest can be stored without it, and it when it is corrected
      assert {:ok, :open} = store(mine, [fine])
      assert {:ok, :open} = store(mine, [edit("title", "Corrected", 3)])
      assert values(mine) == %{"title" => "Corrected", "uri" => "fine"}
    end

    test "a value that is not JSON fails without being named", %{draft: draft} do
      log =
        capture_log(fn -> assert {:error, {:unstorable, [["title"]]}} = store(draft, [edit("title", {"secret"}, 1)]) end)

      assert log =~ "Protocol.UndefinedError"
      refute log =~ "secret"
    end

    test "no stored value is inspected", %{draft: draft} do
      store(%{draft | payload: %{"x" => "secret"}}, [edit("title", "secret", 1, label: "secret")])
      [offer] = Drafts.Store.offers(identity(draft))
      refute inspect(offer) =~ "secret"
      assert hd(offer.edits).value == %{"title" => "secret"}
    end
  end

  describe "restoring" do
    test "an edit that came from the draft it is stored in stays there", %{draft: draft} do
      store(draft, [edit("title", "Kept", 1)])
      flush = Map.put(flush(draft, [edit("uri", "new", 2)]), :moved, %{draft.id => [["title"], ["uri"]]})
      assert %{draft.id => {:ok, :open}} == Drafts.store([flush])
      assert values(draft) == %{"title" => "Kept", "uri" => "new"}
      assert header(draft).next_id == nil
    end

    test "offers an account its own open drafts of this form and entry, newest first", c do
      older = c.draft
      newer = draft(c.page, c.owner)
      held = draft(c.page, c.owner)
      store(older, [edit("title", "Older", 1)])
      store(newer, [edit("title", "Newer", 1)])
      store(held, [edit("title", "Held", 1)])
      store(draft(c.page, c.other), [edit("title", "Theirs", 1)])
      store(draft(c.page, c.owner, form_name: "other"), [edit("title", "Another form", 1)])
      store(draft(Factory.insert(:page), c.owner), [edit("title", "Another page", 1)])
      store(draft(Page, c.owner), [edit("title", "New page", 1)])

      offers = Drafts.Store.offers(identity(older), held: held.id)
      assert Enum.map(offers, & &1.id) == [newer.id, older.id]
      assert length(Drafts.Store.offers(identity(older))) == 3
      assert [%{edits: [%{value: %{"title" => "New page"}}]}] = Drafts.Store.offers(%{identity(older) | entry_id: nil})
    end

    test "marks what was saved since, and what a save took without being verified", %{draft: draft} do
      store(draft, [
        edit("title", "A", 1, base: "then", collected: 1),
        edit("subtitle", "B", 3, base: "same", collected: 2),
        edit("year", 1, 4)
      ])

      stored = %{["title"] => "now", ["subtitle"] => "same"}
      [offer] = Drafts.Store.offers(identity(draft), stored: &stored[&1])

      assert [
               %{address: ["title"], saved_since: true, possibly_saved: true},
               %{address: ["subtitle"], saved_since: false, possibly_saved: false},
               %{address: ["year"], saved_since: false, possibly_saved: false}
             ] = offer.edits
    end

    test "taking a draft shuts out the session that wrote it and everyone else who was offered it", c do
      store(%{c.draft | payload: %{"modules" => []}}, [edit("title", "A", 1)])
      [offer] = Drafts.Store.offers(identity(c.draft))
      writer = Ecto.UUID.generate()

      assert {:ok, %{writer: ^writer, payload: %{"modules" => []}, edits: [%{value: %{"title" => "A"}}]}} =
               Drafts.take(offer, writer)

      assert {:error, :taken} = store(c.draft, [edit("title", "Late", 2)])
      assert {:error, :taken} = Drafts.take(offer, Ecto.UUID.generate())
      assert {:error, :taken} = Drafts.discard(offer)
      assert {:error, :taken} = Drafts.dismiss(offer)
      assert values(c.draft) == %{"title" => "A"}
    end

    test "restored edits move to the session's draft as it stores them; the rest stays on offer", c do
      store(c.draft, [edit("title", "A", 1), edit("subtitle", "B", 2)])
      mine = draft(c.page, c.owner)
      [offer] = Drafts.Store.offers(identity(c.draft))
      {:ok, _} = Drafts.take(offer, mine.writer)

      assert {:ok, :open} = store(mine, [edit("title", "A", 10)], moved: %{c.draft.id => [["title"]]})
      assert values(c.draft) == %{"title" => nil, "subtitle" => "B"}
      assert %{status: :open, next_id: next} = header(c.draft)
      assert next == mine.id

      # Refused by the form, say. The session has its token now, and it stays on offer.
      assert [%{id: id, edits: [%{address: ["subtitle"]}]}] = Drafts.Store.offers(identity(c.draft), held: mine.id)
      assert id == c.draft.id

      last = flush(mine, [edit("subtitle", "B", 11)], moved: %{c.draft.id => [["subtitle"]]})
      assert %{mine.id => {:ok, :open}} == Drafts.store([last])
      assert %{status: :moved, closed_at: %DateTime{}} = header(c.draft)

      # Its reply was lost, and the session sends it again
      assert %{mine.id => {:ok, :open}} == Drafts.store([last])
      assert values(mine) == %{"title" => "A", "subtitle" => "B"}
    end

    test "of an edit that was restored in part the rest stays on offer", c do
      store(c.draft, [edit("title", "A", 1), edit("subtitle", "B", 2)])
      mine = draft(c.page, c.owner)
      [offer] = Drafts.Store.offers(identity(c.draft))
      {:ok, _} = Drafts.take(offer, mine.writer)

      some = flush(mine, [edit("title", "A", 10)], moved: %{c.draft.id => [{["title"], %{"title" => "rest"}}]})
      # Sent again too, when its reply was lost
      for _ <- 1..2, do: assert(%{mine.id => {:ok, :open}} == Drafts.store([some]))
      assert values(c.draft) == %{"title" => "rest", "subtitle" => "B"}
      assert values(mine) == %{"title" => "A"}

      # Restored too, it is gone for good
      rest = [{["title"], %{"title" => "rest"}}, ["title"]]
      assert {:ok, :open} = store(mine, [edit("title", "AB", 11)], moved: %{c.draft.id => rest})
      assert {:ok, :open} = store(mine, [], moved: %{c.draft.id => [hd(rest)]})
      assert values(c.draft) == %{"title" => nil, "subtitle" => "B"}
    end

    test "edits restored from a draft someone else has taken since are not stored twice", c do
      store(c.draft, [edit("title", "A", 1)])
      mine = draft(c.page, c.owner)
      store(mine, [edit("subtitle", "Mine", 9)])
      [offer] = Drafts.Store.offers(identity(c.draft), held: mine.id)
      {:ok, taken} = Drafts.take(offer, mine.writer)
      {:ok, theirs} = Drafts.take(taken, Ecto.UUID.generate())
      source = c.draft.id

      own = edit("subtitle", "Mine too", 11)
      moved = %{source => [["title"]]}

      # The session keeps its own draft, and learns which one it no longer has
      assert {:error, {:not_moved, ^source, :taken}} = store(mine, [edit("title", "A", 10), own], moved: moved)
      assert values(mine) == %{"subtitle" => "Mine"}
      assert values(c.draft) == %{"title" => "A"}

      assert :ok = Drafts.discard(theirs)
      assert {:error, {:not_moved, ^source, :closed}} = store(mine, [edit("title", "A", 10), own], moved: moved)

      assert {:ok, :open} = store(mine, [own])
      assert values(mine) == %{"subtitle" => "Mine too"}

      # A draft of its own that is closed is said as before
      {:ok, :settled} = Drafts.settle(mine, [settled("subtitle", 11)])
      assert {:error, :closed} = store(mine, [edit("title", "A", 12)], moved: moved)
    end

    test "a draft is let go by the session that has taken it, and by no other", c do
      store(c.draft, [edit("title", "A", 1)])
      [offer] = Drafts.Store.offers(identity(c.draft))
      [mine, theirs] = for _ <- 1..2, do: Ecto.UUID.generate()
      {:ok, taken} = Drafts.take(offer, mine)
      {:ok, _} = Drafts.take(taken, theirs)

      :ok = Drafts.let_go([offer.id], mine)
      assert header(c.draft).writer == theirs
      :ok = Drafts.let_go([offer.id], theirs)
      refute header(c.draft).writer == theirs
      assert values(c.draft) == %{"title" => "A"}
    end

    test "discarding is for good, and only of what was shown", c do
      store(c.draft, [edit("title", "A", 1)])
      [offer] = Drafts.Store.offers(identity(c.draft))
      # The last write of the session that is gone
      store(c.draft, [edit("title", "Never shown", 2)])

      assert {:error, :changed} = Drafts.discard(offer)
      assert values(c.draft) == %{"title" => "Never shown"}

      [offer] = Drafts.Store.offers(identity(c.draft))
      assert :ok = Drafts.discard(offer)
      assert %{status: :discarded, payload: payload} = header(c.draft)
      assert payload == %{}
      assert values(c.draft) == %{"title" => nil}
      assert Drafts.Store.offers(identity(c.draft)) == []
      assert {:error, :closed} = store(c.draft, [edit("title", "Late", 3)])
      assert {:error, :closed} = Drafts.discard(offer)
      assert {:error, :closed} = Drafts.take(offer, Ecto.UUID.generate())
    end

    test "discarding one of two equal new entries leaves the other", c do
      [one, two] = for _ <- 1..2, do: draft(Page, c.owner)
      for new <- [one, two], do: store(new, [edit("title", "Same", 1)])

      offers = Drafts.Store.offers(identity(one))
      assert length(offers) == 2
      assert :ok = Drafts.discard(Enum.find(offers, &(&1.id == one.id)))
      assert [%{id: id}] = Drafts.Store.offers(identity(one))
      assert id == two.id
    end

    test "a dismissed draft that is written on is asked about again, one that is saved is not", %{draft: draft} do
      store(draft, [edit("title", "A", 1), edit("subtitle", "B", 2)])
      [offer] = Drafts.Store.offers(identity(draft))
      :ok = Drafts.dismiss(offer)
      assert {:ok, :open} = store(draft, [settled("subtitle", 2)])
      assert [%{dismissed_at: %DateTime{}}] = Drafts.Store.offers(identity(draft))
      assert {:ok, :open} = store(draft, [edit("title", "AB", 3)])
      assert [%{dismissed_at: nil}] = Drafts.Store.offers(identity(draft))
    end

    test "a dismissed draft stays on offer", %{draft: draft} do
      store(draft, [edit("title", "A", 1)])
      [offer] = Drafts.Store.offers(identity(draft))
      assert :ok = Drafts.dismiss(offer)
      assert [%{dismissed_at: %DateTime{}}] = Drafts.Store.offers(identity(draft))
    end

    test "with group authorization, only the account itself, while it may edit the entry", c do
      store(c.draft, [edit("title", "A", 1)])
      [offer] = Drafts.Store.offers(identity(c.draft))
      put_test_env(:authorization_mode, :groups)

      # A process without the account's scope, as a job is
      assert Drafts.Store.offers(identity(c.draft)) == []

      for change <- [&Drafts.take(&1, Ecto.UUID.generate()), &Drafts.discard/1, &Drafts.dismiss/1],
          do: assert({:error, :forbidden} = change.(offer))

      assert header(c.draft).status == :open
    end
  end

  describe "a save" do
    test "marks the operations it collected, with the write", c do
      other = draft(c.page, c.other)
      store(c.draft, [edit("title", "A", 1), edit("subtitle", "Typed since", 3)])
      store(other, [edit("uri", "b", 2)])
      taken = %{c.draft | writer: Ecto.UUID.generate()}

      {:ok, _} =
        c.page
        |> Ecto.Changeset.change(title: "A")
        |> Drafts.collect([
          flush(c.draft, [settled("title", 1), settled("subtitle", 2), settled("missing", 1)]),
          flush(other, [settled("uri", 2)]),
          flush(taken, [settled("subtitle", 3)])
        ])
        |> Repo.update()

      assert row(c.draft, "title").collected == 1
      assert row(c.draft, "subtitle").collected == nil
      assert row(other, "uri").collected == 2
      assert header(c.draft).status == :open

      # Edited again before the save was verified: this edit was not in it
      store(c.draft, [edit("title", "A2", 4)])
      [offer] = Drafts.Store.offers(identity(c.draft))
      refute Enum.any?(offer.edits, & &1.possibly_saved)
    end

    test "that is refused, or changes nothing, marks nothing", c do
      store(c.draft, [edit("title", "A", 1)])
      collected = [flush(c.draft, [settled("title", 1)])]

      assert {:ok, _} = c.page |> Ecto.Changeset.change() |> Drafts.collect(collected) |> Repo.update()
      assert row(c.draft, "title").collected == nil

      assert {:error, _} =
               c.page
               |> Ecto.Changeset.change(title: "A")
               |> Drafts.collect(collected)
               |> Ecto.Changeset.prepare_changes(&Ecto.Changeset.add_error(&1, :title, "no"))
               |> Repo.update()

      assert row(c.draft, "title").collected == nil
    end
  end

  describe "a working copy" do
    setup c do
      copy = %{c.draft | copy_id: Ecto.UUID.generate()}
      {:ok, copy: copy, elsewhere: %{draft(c.page, c.owner) | copy_id: copy.copy_id}}
    end

    defp save(c, copy, edits, changes \\ [title: "A"]),
      do: c.page |> Ecto.Changeset.change(changes) |> Drafts.collect([flush(copy, edits)], copy) |> Repo.update()

    defp activate(copy), do: Repo.transaction(fn -> Drafts.end_copy(copy) end) |> elem(1)

    test "is saved once, and what the save didn't take is the entry's", c do
      theirs = %{draft(c.page, c.other) | copy_id: c.copy.copy_id}
      store(c.copy, [edit("title", "A", 1), edit("subtitle", "Not in the save", 2)])
      for draft <- [c.elsewhere, theirs], do: store(draft, [edit("title", "B", 1)])

      assert {:ok, _} = save(c, c.copy, [settled("title", 1)])
      assert {:error, refused} = save(c, %{c.elsewhere | writer: c.copy.writer}, [settled("title", 1)], title: "B")
      assert Drafts.copy_over?(refused)
      assert Repo.reload!(c.page).title == "A"

      for draft <- [c.copy, c.elsewhere], do: assert(%{status: :open, copy_id: nil} = header(draft))
      assert row(c.copy, "title").collected == 1
      # Whoever else has the link has a copy of their own
      assert header(theirs).copy_id == c.copy.copy_id
      assert {:ok, _} = save(c, theirs, [], title: "B")

      # Its session writes on, also what it had not stored yet
      assert {:ok, :open} = store(c.copy, [edit("subtitle", "More", 3)])
      late = %{c.copy | id: Ecto.UUID.generate()}
      assert {:ok, :open} = store(late, [edit("uri", "typed-since", 4)])
      assert header(late).copy_id == nil
    end

    test "is over for good when it is activated, with what was in it", c do
      store(c.copy, [edit("title", "A", 1)])
      store(c.elsewhere, [edit("title", "B", 1)])
      assert :ok = activate(c.copy)
      for draft <- [c.copy, c.elsewhere], do: assert(header(draft).status == :discarded)
      assert Drafts.Store.offers(identity(c.copy)) == []

      # What was typed just before is no work on the entry
      for draft <- [c.copy, %{c.copy | id: Ecto.UUID.generate()}],
          do: assert({:error, :copy_over} = store(draft, [edit("title", "Late", 2)]))

      assert {:error, refused} = save(c, c.copy, [])
      assert Drafts.copy_over?(refused)
      assert activate(c.copy) == {:error, :copy_over}
    end

    test "is over with a save that changes nothing, and before anything is stored", c do
      assert {:ok, _} = save(c, c.copy, [], [])
      assert {:error, refused} = save(c, c.copy, [])
      assert Drafts.copy_over?(refused)
    end

    test "is open when its save fails, and when all that was typed in it is taken back", c do
      store(c.copy, [edit("title", "A", 1)])
      store(c.copy, [settled("title", 1)])
      assert %{status: :settled, copy_id: nil} = header(c.copy)

      refuse = &Ecto.Changeset.prepare_changes(&1, fn changeset -> Ecto.Changeset.add_error(changeset, :title, "no") end)
      failed = c.page |> Ecto.Changeset.change(title: "A") |> refuse.() |> Drafts.collect([flush(c.copy, [])], c.copy)
      assert {:error, refused} = Repo.update(failed)
      refute Drafts.copy_over?(refused)
      assert {:ok, _} = save(c, c.copy, [])
    end

    # Its session was gone, or too busy to answer
    test "is saved once, also when nothing says what the save collected", c do
      save = fn title -> c.page |> Ecto.Changeset.change(title: title) |> Drafts.collect([], c.copy) |> Repo.update() end
      assert {:ok, _} = save.("A")
      assert {:error, refused} = save.("B")
      assert Drafts.copy_over?(refused)
    end

    test "is neither saved nor activated in place of another entry, or of content that has replaced its own", c do
      page = Factory.insert(:page)
      store(c.copy, [edit("title", "A", 1)])

      # What a session of that name holds is of the other entry
      mixed = page |> Ecto.Changeset.change(title: "A") |> Drafts.collect([flush(c.copy, [settled("title", 1)])], c.copy)
      assert {:error, refused} = Repo.update(mixed)
      refute Drafts.copy_over?(refused)
      own = %{c.copy | entry_id: page.id}
      mixed = page |> Ecto.Changeset.change(title: "A") |> Drafts.collect([flush(c.copy, [settled("title", 1)])], own)
      assert {:error, _refused} = Repo.update(mixed)

      replaced = %{c.copy | content_id: Ecto.UUID.generate()}
      assert activate(replaced) == {:error, :content_replaced}
      assert {:error, refused} = save(c, replaced, [])
      assert Drafts.content_replaced?(refused)

      assert %{status: :open, copy_id: id} = header(c.copy)
      assert id == c.copy.copy_id
      assert {:ok, _} = save(c, c.copy, [settled("title", 1)])
    end

    test "isn't over by the same name in another entry", c do
      assert {:ok, _} = save(c, c.copy, [])
      page = Factory.insert(:page)
      assert {:ok, _} = save(%{c | page: page}, %{draft(page, c.owner) | copy_id: c.copy.copy_id}, [])
    end
  end

  defp new_article(owner) do
    params = %{title: "New", slug: "new-#{System.unique_integer([:positive])}", language: "en", status: "draft"}
    Article.changeset(%Article{}, params, owner)
  end

  describe "a first save" do
    setup c do
      {:ok, new: draft(Article, c.owner), changeset: new_article(c.owner)}
    end

    test "leaves the entry's ID on the draft, where a repeated one finds it", c do
      store(c.new, [edit("title", "New", 1), edit("subtitle", "Not in the save", 2)])
      first = flush(c.new, [settled("title", 1)])

      assert {:ok, article} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      assert %{entry_id: id, creation_id: creation, status: :open} = header(c.new)
      assert {id, creation} == {article.id, c.new.creation_id}
      assert row(c.new, "title").collected == 1

      # The callback after the commit failed, and the form sends it again
      assert {:error, refused} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      assert Drafts.saved_entry(refused) == article.id
      assert Repo.aggregate(Article, :count) == 1

      # The draft goes on with the entry, also for a write sent before the save
      assert {:ok, :open} = store(c.new, [edit("title", "New", 1), edit("subtitle", "More", 3)])
      assert {:ok, :open} = store(%{c.new | entry_id: article.id}, [settled("title", 1)])
      assert values(c.new) == %{"title" => nil, "subtitle" => "More"}
      assert [%{edits: [_]}] = Drafts.Store.offers(%{identity(c.new) | entry_id: article.id})
      assert Drafts.Store.offers(identity(c.new)) == []
    end

    test "before anything was stored leaves a receipt, and the late draft finds the entry", c do
      assert {:ok, article} = c.changeset |> Drafts.first_save(flush(c.new, [settled("title", 1)])) |> Repo.insert()
      assert header(c.new) == nil

      assert {:ok, :open} = store(c.new, [edit("title", "New", 1)])
      assert %{entry_id: id, creation_id: nil} = header(c.new)
      assert id == article.id

      assert {:error, refused} = c.changeset |> Drafts.first_save(flush(c.new, [])) |> Repo.insert()
      assert Drafts.saved_entry(refused) == article.id
    end

    for stored? <- [true, false] do
      test "takes every open draft of the new entry with it (its own #{if stored?, do: "stored", else: "not stored"})",
           c do
        theirs = %{draft(Article, c.other) | creation_id: c.new.creation_id}
        elsewhere = draft(Article, c.other)
        if unquote(stored?), do: store(c.new, [edit("title", "New", 1)])
        for draft <- [theirs, elsewhere], do: store(draft, [edit("title", "Theirs", 1)])

        assert {:ok, article} = c.changeset |> Drafts.first_save(flush(c.new, [])) |> Repo.insert()

        assert %{entry_id: id, creation_id: nil, status: :open} = header(theirs)
        assert id == article.id
        assert [%{edits: [_]}] = Drafts.Store.offers(%{identity(theirs) | entry_id: article.id})
        assert [%{id: id}] = Drafts.Store.offers(identity(theirs))
        assert id == elsewhere.id

        # Its session goes on with it, and it is deleted with the entry
        assert {:ok, :open} = store(theirs, [edit("title", "Theirs too", 2)])
        assert values(theirs) == %{"title" => "Theirs too"}
        assert {:ok, _} = Brando.SyncTest.delete_article(article.id)
        assert header(theirs) == nil
      end
    end

    test "takes the draft from another tab's offer of a new entry", c do
      store(c.new, [edit("title", "New", 1)])
      [offer] = Drafts.Store.offers(identity(c.new))
      assert {:ok, article} = c.changeset |> Drafts.first_save(flush(c.new, [])) |> Repo.insert()

      for change <- [&Drafts.take(&1, Ecto.UUID.generate()), &Drafts.discard/1, &Drafts.dismiss/1],
          do: assert({:error, :taken} = change.(offer))

      assert %{status: :open, writer: writer, dismissed_at: nil} = header(c.new)
      assert writer == c.new.writer

      # It is offered with the entry now
      assert [offer] = Drafts.Store.offers(%{identity(c.new) | entry_id: article.id})
      assert {:ok, _} = Drafts.take(offer, Ecto.UUID.generate())
    end

    test "that is refused takes no ID, and can be sent again", c do
      store(c.new, [edit("title", "New", 1)])
      refuse = &Ecto.Changeset.prepare_changes(&1, fn changeset -> Ecto.Changeset.add_error(changeset, :title, "no") end)

      assert {:error, refused} = c.changeset |> Drafts.first_save(flush(c.new, [])) |> refuse.() |> Repo.insert()
      assert is_integer(Ecto.Changeset.get_field(refused, :id))
      assert Ecto.Changeset.get_field(Drafts.clear_reserved_id(refused), :id) == nil
      assert Drafts.saved_entry(refused) == nil
      assert header(c.new).entry_id == nil

      assert {:ok, article} = c.changeset |> Drafts.first_save(flush(c.new, [])) |> Repo.insert()
      assert header(c.new).entry_id == article.id
    end

    test "does not count once its entry is gone", c do
      first = flush(c.new, [])
      {:ok, article} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      store(c.new, [edit("title", "New", 1)])
      # Without its drafts, as a path of the site's own could
      Repo.delete!(article)
      assert {:error, :entry_deleted} = store(%{c.new | entry_id: article.id}, [edit("title", "New", 1)])

      assert {:ok, again} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      assert again.id != article.id
      assert {:error, refused} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      assert Drafts.saved_entry(refused) == again.id
    end

    test "does not count once its entry is gone, also on a draft that has closed since", c do
      store(c.new, [edit("title", "New", 1)])
      first = flush(c.new, [])
      {:ok, article} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      {:ok, :settled} = Drafts.settle(c.new, [settled("title", 1)])
      Repo.delete!(article)

      assert {:ok, again} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      assert {:error, refused} = c.changeset |> Drafts.first_save(first) |> Repo.insert()
      assert Drafts.saved_entry(refused) == again.id
    end

    test "through the context, in both authorization modes", c do
      {:ok, _} = Brando.Authorization.Migration.run()

      for mode <- [:legacy, :groups] do
        put_test_env(:authorization_mode, mode)
        first = c.owner |> new_article() |> Drafts.first_save(flush(draft(Article, c.owner), []))

        assert {:ok, article} = Brando.SyncTest.create_article(first, c.owner)
        assert {:error, refused} = Brando.SyncTest.create_article(first, c.owner)
        assert Drafts.saved_entry(refused) == article.id
      end
    end
  end

  describe "deletion" do
    setup c do
      identity = Drafts.identity(Page, c.page.id, c.owner.id)
      {:ok, copy} = Drafts.write(identity, Ecto.UUID.generate(), 1, %{"main" => %{}}, "base", 0)
      store(c.draft, [edit("title", "A", 1)])
      store(draft(c.page, c.other), [edit("title", "B", 1)])
      kept = draft(Factory.insert(:page), c.owner)
      store(kept, [edit("title", "Kept", 1)])
      {:ok, copy: copy, kept: kept}
    end

    defp left(page) do
      drafts = Repo.all(from(d in RecoveryDraft, where: d.entry_id == ^page.id))
      copies = Repo.all(from(d in Drafts.EntryDraft, where: d.entry_id == ^page.id))
      length(drafts) + length(copies)
    end

    defp trash(page, days \\ 0) do
      at = DateTime.utc_now(:second) |> DateTime.add(-days, :day)
      page |> Ecto.Changeset.change(deleted_at: at) |> Repo.update!()
    end

    test "the trash keeps an entry's drafts; deleting it permanently removes every account's", c do
      page = trash(c.page)
      assert left(page) == 3

      assert :ok = Brando.SoftDelete.Query.purge_entry(Page, page.id, page.deleted_at, :system)
      assert left(page) == 0
      assert header(c.kept)

      # Writes sent before the deletion
      assert {:error, :entry_deleted} = store(c.draft, [edit("title", "Late", 2)])
      assert {:error, :entry_deleted} = store(draft(page, c.owner), [edit("title", "Late", 2)])
      identity = Drafts.identity(Page, page.id, c.owner.id)
      assert {:error, :entry_deleted} = Drafts.write(identity, c.copy.id, 2, %{"main" => %{}}, "base", 0)
      assert left(page) == 0
    end

    test "the scheduled purge removes them", c do
      page = trash(c.page, 31)
      Brando.SoftDelete.Query.clean_up_soft_deletions()
      refute Repo.get(Page, page.id)
      assert left(page) == 0
      assert header(c.kept)
    end

    test "an entry without a trash loses them with its row", c do
      article = Repo.insert!(%Article{title: "A", slug: "a", language: :en, status: :draft, creator_id: c.owner.id})
      draft = draft(article, c.owner)
      store(draft, [edit("title", "A", 1)])

      assert {:ok, _} = Brando.SyncTest.delete_article(article.id)
      assert header(draft) == nil
    end

    for stored? <- [true, false] do
      test "a write from before the first save does not bring a deleted entry back (#{if stored?, do: "stored", else: "nothing stored"})",
           c do
        new = draft(Article, c.owner)
        payload = %{"modules" => ["html"]}
        if unquote(stored?), do: store(%{new | payload: payload}, [edit("title", "Secret", 1, label: "Secret")])

        assert {:ok, article} =
                 c.owner |> new_article() |> Drafts.first_save(flush(new, [settled("title", 1)])) |> Repo.insert()

        assert {:ok, _} = Brando.SyncTest.delete_article(article.id)

        # Collected before the save, when the entry had no ID
        assert {:error, :entry_deleted} = store(%{new | payload: payload}, [edit("title", "Secret", 2)])
        assert Drafts.Store.offers(identity(new)) == []

        # What refuses it holds nothing, and goes as other closed drafts do
        assert [marker] = Repo.all(from(d in RecoveryDraft, where: d.entry_type == ^to_string(Article)))
        assert %{status: :discarded, entry_id: id, payload: payload, closed_at: %DateTime{}} = marker
        assert {id, payload} == {article.id, %{}}
        assert Repo.all(from(e in Drafts.RecoveryEdit, where: e.draft_id == ^marker.id)) == []

        Drafts.purge()
        assert header(marker)
        marker |> Ecto.Changeset.change(closed_at: DateTime.add(DateTime.utc_now(), -91, :day)) |> Repo.update!()
        Drafts.purge()
        assert header(marker) == nil
      end
    end

    test "a video loses them, deleted here or at its provider first", c do
      put_test_env(Brando.Videos.Uploaders.Mux,
        access_token_id: "id",
        access_token_secret: "secret",
        delete_remote_on: :on_purge,
        req_options: [plug: {Req.Test, Brando.Videos.Uploaders.Mux}, retry: false]
      )

      Req.Test.stub(Brando.Videos.Uploaders.Mux, &Plug.Conn.send_resp(&1, 204, ""))
      expired = DateTime.utc_now(:second) |> DateTime.add(-31, :day)

      drafts =
        for attrs <- [[type: :upload], [type: :mux, remote_id: "asset", meta: %{"asset_id" => "asset"}]] do
          video = Repo.insert!(struct!(%Brando.Videos.Video{title: "V", deleted_at: expired}, attrs))
          draft = draft(video, c.owner)
          store(draft, [edit("title", "A", 1)])
          draft
        end

      Brando.SoftDelete.Query.clean_up_soft_deletions()
      assert Repo.aggregate(Brando.Videos.Video, :count) == 0
      assert Enum.map(drafts, &header/1) == [nil, nil]
    end

    test "a refused deletion keeps them", c do
      # A page something still refers to
      user = Factory.insert(:random_user)
      page = Factory.insert(:page, creator: user)
      draft = draft(user, c.owner)
      store(draft, [edit("name", "A", 1)])
      user = user |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

      assert {:error, {:referenced, _}} =
               Brando.SoftDelete.Query.purge_entry(Brando.Users.User, user.id, user.deleted_at, :system)

      assert Repo.get(Page, page.id)
      assert values(draft) == %{"name" => "A"}
    end

    test "an account in the trash keeps its drafts, and takes them when it is purged", c do
      user = Factory.insert(:random_user, avatar: nil)
      draft = draft(c.page, user)
      store(draft, [edit("title", "A", 1)])
      user = user |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
      assert header(draft)

      assert :ok = Brando.SoftDelete.Query.purge_entry(Brando.Users.User, user.id, user.deleted_at, :system)
      assert header(draft) == nil
      assert {:error, :owner_deleted} = store(draft, [edit("title", "Late", 2)])
    end
  end

  describe "retention" do
    # A page can have been asleep for longer
    test "the receipt of a working copy stays for as long as its entry", c do
      copy = %{c.draft | copy_id: Ecto.UUID.generate()}
      end_copy = fn -> Repo.transaction(fn -> Drafts.end_copy(copy) end) |> elem(1) end
      assert :ok = end_copy.()
      Repo.update_all(RecoveryDraft, set: [closed_at: DateTime.add(DateTime.utc_now(), -400, :day)])
      Drafts.purge()
      assert {:error, :copy_over} = end_copy.()

      Repo.delete!(c.page)
      Drafts.purge()
      assert Repo.all(RecoveryDraft) == []
    end

    test "unsaved drafts stay however old they are; closed ones go after 90 days", c do
      long_ago = DateTime.add(DateTime.utc_now(), -91, :day)
      [settled, recent] = for _ <- 1..2, do: draft(c.page, c.owner)
      store(c.draft, [edit("title", "A", 1)])
      for draft <- [settled, recent], do: Drafts.settle(draft, [settled("title", 1)])

      Repo.update_all(Drafts.RecoveryEdit, set: [updated_at: long_ago])
      Repo.update_all(from(d in RecoveryDraft, where: d.id in ^[c.draft.id, settled.id]), set: [dismissed_at: long_ago])
      Repo.update_all(from(d in RecoveryDraft, where: d.id == ^settled.id), set: [closed_at: long_ago])

      assert :ok = Brando.Worker.DraftPurger.perform(%Oban.Job{})
      assert header(settled) == nil
      assert header(recent)
      assert [%{id: id}] = Drafts.Store.offers(identity(c.draft))
      assert id == c.draft.id
    end

    test "what is left of an entry that is gone goes, however unsaved", c do
      new = Page |> draft(c.owner) |> tap(&store(&1, [edit("title", "New", 1)]))
      trashed = Factory.insert(:page, deleted_at: DateTime.utc_now(:second))
      gone = Factory.insert(:page)

      write = fn entry_id, title ->
        payload = %{"main" => %{"title" => title}}
        Drafts.write(Drafts.identity(Page, entry_id, c.owner.id), Ecto.UUID.generate(), 1, payload, "base", 0)
      end

      kept =
        for page <- [c.page, trashed] do
          {:ok, copy} = write.(page.id, nil)
          {page |> draft(c.owner) |> tap(&store(&1, [edit("title", "A", 1)])), copy}
        end

      {:ok, new_copy} = write.(nil, nil)
      {:ok, unsaved} = write.(gone.id, "Unsaved")
      {:ok, saved} = write.(gone.id, "Saved")
      {:ok, _} = Drafts.resolve_equivalent(Drafts.identity(Page, gone.id, c.owner.id), saved)
      left = gone |> draft(c.owner) |> tap(&store(&1, [edit("title", "A", 1)]))

      # Of a Blueprint the application no longer has: nobody can say
      unknown = unsaved |> Map.merge(%{id: Ecto.UUID.generate(), entry_type: "Elixir.MyApp.Removed"}) |> Repo.insert!()

      # As a release before the drafts went with their entry did it
      Repo.delete!(gone)
      assert {2, _} = Drafts.purge()

      assert header(left) == nil
      assert Repo.get(Drafts.EntryDraft, unsaved.id) == nil
      for {draft, copy} <- [{new, new_copy} | kept], do: assert(header(draft) && Repo.get(Drafts.EntryDraft, copy.id))
      # Closed, it refuses a late write until its week is over
      for copy <- [saved, unknown], do: assert(Repo.get(Drafts.EntryDraft, copy.id))
      assert {0, _} = Drafts.purge()
    end
  end
end

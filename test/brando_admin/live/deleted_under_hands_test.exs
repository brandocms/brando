defmodule BrandoAdmin.DeletedUnderHandsTest do
  # A colleague deletes the block that an editor writes in. They are told who did it, where
  # they are, and can put it back as they had it.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.EditSessionRejoin, only: [await_joined: 2, hold: 1, kill_session: 1, release: 1]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1, flush_all: 0]
  import Brando.TwoArticleEditors

  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.SyncTest.Article

  import Ecto.Query, only: [from: 2]

  @notice "[data-testid=taken-out]"
  @before "[data-testid=draft-notice]"
  @panel "[data-testid=draft-panel]"

  setup :two_editors

  setup c do
    # Bob came last, and has Ann's face, and so her name
    await(fn -> has_element?(c.b, ".page-presences [data-follow-user]") end)
    :ok
  end

  defp there?(view, uid), do: has_element?(view, "#entry_block_form-#{uid}")

  test "its editor is told who did it, and puts it back with what they had written", c do
    type(c.b, "one", "<p>Bob writes</p>")
    await(fn -> shown_text(c.a, "one") == "<p>Bob writes</p>" end)
    blocks(c.a, event: "delete_block", uid: "one")

    await(fn -> has_element?(c.b, @notice, "#{c.ann.name} deleted the block you were writing in") end)
    assert has_element?(c.b, @notice, "Your text is kept.")
    refute there?(c.b, "one")

    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    for view <- [c.b, c.a], do: await(fn -> there?(view, "one") and shown_text(view, "one") == "<p>Bob writes</p>" end)
    await(fn -> not has_element?(c.b, @notice) end)
    save(c.b)
    assert List.keyfind(stored(c.article), "one", 0) == {"one", nil, "<p>Bob writes</p>"}
  end

  test "one who was only in it is told without a word of a text", c do
    render_hook(c.b, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
    settle(c.b)
    blocks(c.a, event: "delete_block", uid: "two")

    await(fn -> has_element?(c.b, @notice, "#{c.ann.name} deleted the block you were writing in") end)
    refute has_element?(c.b, @notice, "Your text is kept.")
    # Nobody is in it any more, also once it is back
    assert is_nil(:sys.get_state(c.b.pid).socket.assigns.current_focused_block_uid)
  end

  test "nobody is in a block they have deleted themselves", c do
    render_hook(c.a, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
    settle(c.a)
    blocks(c.a, event: "delete_block", uid: "two")
    await(fn -> is_nil(:sys.get_state(c.a.pid).socket.assigns.current_focused_block_uid) end)
    refute has_element?(c.a, @notice)
  end

  test "it is no news once the colleague has taken it back, nor to somebody who wasn't there", c do
    type(c.b, "one", "<p>Bob writes</p>")
    await(fn -> shown_text(c.a, "one") == "<p>Bob writes</p>" end)
    blocks(c.a, event: "delete_block", uid: "two")
    await(fn -> not there?(c.b, "two") end)
    refute has_element?(c.b, @notice)

    blocks(c.a, event: "delete_block", uid: "one")
    await(fn -> has_element?(c.b, @notice) end)
    c.a |> with_target(cid_of(c.a, "#block-field-blocks")) |> render_hook("restore_block", %{})
    await(fn -> there?(c.b, "one") end)
    refute has_element?(c.b, @notice)
    assert shown_text(c.b, "one") == "<p>Bob writes</p>"
  end

  test "its editor puts it back also once its deletion is saved", c do
    both_see(c, "one")
    saved_away(c, "one")
    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    await(fn -> length(state(c.article).order) == 3 end)
    assert [uid, "two", "three"] = state(c.article).order
    for view <- [c.b, c.a], do: await(fn -> shown_text(view, uid) == "<p>Bob in one</p>" end)
    settle(c.b)
    refute has_element?(c.b, @notice)
    save(c.b)
    assert [{^uid, nil, "<p>Bob in one</p>"}, _two, _three] = stored(c.article)
    assert drafts(c.bob) == []
  end

  # What is discarded is no news when the deletion is saved, nor the next time
  test "its editor discards it, and is asked no more", c do
    both_see(c, "one")
    blocks(c.a, event: "delete_block", uid: "one")
    await(fn -> has_element?(c.b, @notice) end)
    # There is nothing of it to see before it is saved away
    refute has_element?(c.b, "#{@notice} button", "Have a look")
    discard(c.b)
    refute has_element?(c.b, @notice)
    refute there?(c.b, "one")

    save(c.a)
    flush_all()
    settle(c.b)
    refute has_element?(c.b, @notice)
    assert [%{dismissed_at: %DateTime{}}] = drafts(c.bob)

    for view <- [c.b, c.a], do: kill_live(view)
    await(fn -> is_nil(EditSession.whereis(EditSession.ref_for(c.article))) end)
    b = open(c.bob_conn, c.article)
    settle(b)
    refute has_element?(b, "#{@notice}, [data-testid=draft-notice]")
  end

  test "what they had begun on before is still on offer when they have discarded it", c do
    type(c.b, "three", "<p>Begun by Bob</p>")
    flush_all()
    for view <- [c.b, c.a], do: kill_live(view)
    await(fn -> is_nil(EditSession.whereis(EditSession.ref_for(c.article))) end)
    c = %{c | a: open(c.conn, c.article), b: open(c.bob_conn, c.article)}
    before = "Pick up where you left off"
    await(fn -> has_element?(c.b, "[data-testid=draft-notice]", before) end)

    for saved? <- [false, true] do
      uid = if saved?, do: "two", else: "one"
      both_see(c, uid)
      blocks(c.a, event: "delete_block", uid: uid)
      await(fn -> has_element?(c.b, @notice) end)
      # It stays where it is meanwhile, and nothing moves
      assert has_element?(c.b, "[data-testid=draft-notice]", before)

      if saved? do
        save(c.a)
        flush_all()
        settle(c.b)
      end

      discard(c.b)
      refute has_element?(c.b, @notice)
      assert has_element?(c.b, "[data-testid=draft-notice]", before)
    end

    # Each notice answers for its own, also the other way round
    both_see(c, "three")
    blocks(c.a, event: "delete_block", uid: "three")
    await(fn -> has_element?(c.b, @notice) end)
    save(c.a)
    settle(c.b)
    c.b |> element("[data-testid=draft-notice] button", "Continue without it") |> render_click()
    refute has_element?(c.b, "[data-testid=draft-notice]")
    assert has_element?(c.b, "#{@notice} button", "Put it back")
  end

  test "several are told of one by one, and all can come back", c do
    for uid <- ~w(one two), do: both_see(c, uid)
    for uid <- ~w(one two), do: blocks(c.a, event: "delete_block", uid: uid)
    await(fn -> not there?(c.b, "one") and not there?(c.b, "two") end)

    for uid <- ~w(two one) do
      c.b |> element("#{@notice} button", "Put it back") |> render_click()
      for view <- [c.b, c.a], do: await(fn -> there?(view, uid) end)
    end

    refute has_element?(c.b, @notice)
    for uid <- ~w(one two), do: assert(shown_text(c.b, uid) == "<p>Bob in #{uid}</p>")
    assert state(c.article).order == ~w(one two three)
  end

  # The block was saved before, and its deletion is too. A page that is loaded since has
  # nothing to put the text in
  test "what was written in a block that is gone is there to copy, and stays until its editor lets go", c do
    both_see(c, "one")
    saved_away(c, "one")
    c = loaded_again(c)
    await(fn -> has_element?(c.b, "#{@notice} button", "Have a look") end)
    c.b |> element("#{@notice} button", "Have a look") |> render_click()
    panel = "[data-testid=draft-panel]"
    assert_push_event(c.b, "b:scroll_to", %{selector: "#article_form-draft-recovery .draft-recovery-panel"})
    assert has_element?(c.b, "#{panel} [data-testid=draft-stays]", "It can’t go back by itself. Copy what you need.")
    refute has_element?(c.b, "#{panel} button[phx-click=draft_restore]")
    # By no number or ID, and without a word of what can't be done
    panel = c.b |> element(panel) |> render() |> Floki.parse_fragment!()
    assert panel |> Floki.find("ins.text-diff-text") |> Enum.map(&Floki.text/1) == ["Bob in one"]
    refute Floki.text(panel) =~ "bring them back"
    refute Floki.text(panel) =~ "if this fails"
  end

  test "what has a place goes back, and the rest stays on offer", c do
    type(c.b, "one", "<p>Bob in one</p>")
    type(c.b, "two", "<p>Bob in two</p>")
    flush_all()
    for view <- [c.b, c.a], do: kill_live(view)
    await(fn -> is_nil(EditSession.whereis(EditSession.ref_for(c.article))) end)
    a = open(c.conn, c.article)
    blocks(a, event: "delete_block", uid: "one")
    save(a)

    b = open(c.bob_conn, c.article)
    b |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
    assert has_element?(b, "[data-testid=draft-stays]", "What some of this was in is gone")
    b |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> shown_text(b, "two") == "<p>Bob in two</p>" end)
    flush_all()
    settle(b)

    await(fn -> has_element?(b, "#{@notice} button, [data-testid=draft-notice] button", "Have a look") end)
    b |> element("#{@notice} button, [data-testid=draft-notice] button", "Have a look") |> render_click()
    panel = b |> element("[data-testid=draft-panel]") |> render()
    assert panel =~ "Bob in one"
    refute panel =~ "Bob in two"
    assert panel =~ "What this was in is gone"
  end

  # The letters that were on their way as it went are beside their draft
  defp last_letters(view, page, uid) do
    path = ~w(entry_block block refs 0 data data text)
    hand_typing(view, "article_form", [typed_in_block(page, uid, "blocks", path, "<p>Last letters in #{uid}</p>")])
    settle(view)
  end

  defp look(view) do
    await(fn -> has_element?(view, "#{@notice} button", "Have a look") end)
    view |> element("#{@notice} button", "Have a look") |> render_click()
    view |> element(@panel) |> render()
  end

  describe "what its editor was typing as it went" do
    # They were in it, and their page had sent nothing of it yet
    setup c do
      render_hook(c.b, "block_focused", %{"uid" => "one", "field" => "f", "label" => "L"})
      {:ok, page: settle(c.b)}
    end

    defp deleted(c) do
      blocks(c.a, event: "delete_block", uid: "one")
      await(fn -> has_element?(c.b, "#{@notice} button", "Put it back") end)
    end

    defp comes_late(c) do
      last_letters(c.b, c.page, "one")
      await(fn -> has_element?(c.b, @notice, "Your text is kept.") end)
      flush_all()
      settle(c.b)
      refute has_element?(c.b, @before)
    end

    defp there_with_it(c, uid \\ "one") do
      for view <- [c.a, c.b], do: await(fn -> shown_text(view, uid) == "<p>Last letters in one</p>" end)
      flush_all()
      settle(c.b)
      refute has_element?(c.b, "#{@notice}, #{@before}")
      assert [["blocks", "blocks", ^uid]] = c.bob |> drafts() |> hd() |> edits() |> Map.keys()
      save(c.b)
      assert {^uid, _, "<p>Last letters in one</p>"} = List.keyfind(stored(c.article), uid, 0)
      assert drafts(c.bob) == []
    end

    test "is on the same notice, and comes back with the block", c do
      deleted(c)
      refute has_element?(c.b, @notice, "Your text is kept.")
      comes_late(c)
      c.b |> element("#{@notice} button", "Put it back") |> render_click()
      there_with_it(c)
    end

    test "comes back with the block once that is saved away, over what they had written before", c do
      both_see(c, "one")
      deleted(c)
      comes_late(c)
      save(c.a)
      settle(c.b)
      c.b |> element("#{@notice} button", "Put it back") |> render_click()
      await(fn -> length(state(c.article).order) == 3 end)
      [uid] = state(c.article).order -- ~w(two three)
      there_with_it(c, uid)
    end

    test "goes in the block by itself when who deleted it takes that back", c do
      both_see(c, "one")
      deleted(c)
      comes_late(c)
      c.a |> with_target(cid_of(c.a, "#block-field-blocks")) |> render_hook("restore_block", %{})
      there_with_it(c)
    end

    # What they had written before isn't in it then, and neither goes in unasked
    test "is asked about when the stored block is linked again", c do
      both_see(c, "one")
      deleted(c)
      comes_late(c)
      save(c.a)
      %{id: block} = Repo.get_by!(Block, uid: "one")
      Repo.insert!(%Article.Blocks{entry_id: c.article.id, block_id: block, sequence: 0})
      EditSession.sync_saved(c.article)
      for view <- [c.a, c.b], do: await(fn -> there?(view, "one") end)
      settle(c.b)
      refute shown_text(c.b, "one") =~ "Last letters"
      c.b |> element("#{@notice} button", "Put it back") |> render_click()
      there_with_it(c)
    end

    test "is theirs to copy when they load the page again", c do
      deleted(c)
      comes_late(c)
      save(c.a)
      assert look(loaded_again(c).b) =~ "Last letters in one"
    end
  end

  test "of two blocks that are gone, all that is discarded is shown", c do
    for uid <- ~w(one two), do: both_see(c, uid)
    page = settle(c.b)
    for uid <- ~w(one two), do: blocks(c.a, event: "delete_block", uid: uid)
    save(c.a)
    c = loaded_again(c)
    await(fn -> has_element?(c.b, "#{@notice} button", "Have a look") end)
    last_letters(c.b, page, "one")

    shown = look(c.b)
    for text <- ["Last letters in one", "Bob in two"], do: assert(shown =~ text)
    c.b |> element("#{@panel} button[phx-click=draft_discard]") |> render_click()
    for notice <- [@notice, @before], do: refute(has_element?(c.b, notice))
  end

  test "letters that come after the answer are asked about", c do
    both_see(c, "one")
    page = settle(c.b)
    blocks(c.a, event: "delete_block", uid: "one")
    await(fn -> has_element?(c.b, @notice) end)
    discard(c.b)
    save(c.a)
    settle(c.b)
    for notice <- [@notice, @before], do: refute(has_element?(c.b, notice))

    last_letters(c.b, page, "one")
    assert look(c.b) =~ "Last letters in one"
    c.b |> element("#{@panel} button[phx-click=draft_dismiss]") |> render_click()
    for notice <- [@notice, @before], do: refute(has_element?(c.b, notice))
  end

  # By the block alone it was taken for what they typed now, and put away with it
  test "an older copy of what was in the block stays on offer by itself", c do
    both_see(c, "one")
    page = settle(c.b)
    blocks(c.a, event: "delete_block", uid: "one")
    await(fn -> has_element?(c.b, @notice) end)
    last_letters(c.b, page, "one")
    for view <- [c.b, c.a], do: kill_live(view)
    await(fn -> is_nil(EditSession.whereis(EditSession.ref_for(c.article))) end)

    # Nobody saved that, so the block is there
    c = %{c | a: open(c.conn, c.article), b: open(c.bob_conn, c.article)}
    type(c.b, "one", "<p>Written today</p>")
    await(fn -> shown_text(c.a, "one") == "<p>Written today</p>" end)
    saved_away(c, "one")
    discard(c.b)
    refute has_element?(c.b, @notice)
    c.b |> element("#{@before} button", "Have a look") |> render_click()
    assert has_element?(c.b, @panel, "Last letters in one")
    refute has_element?(c.b, @panel, "Written today")
  end

  test "one that is put away in the panel is asked about no more", c do
    both_see(c, "one")
    saved_away(c, "one")
    c = loaded_again(c)
    look(c.b)
    c.b |> element("[data-testid=draft-panel] button[phx-click=draft_dismiss]") |> render_click()
    refute has_element?(c.b, @notice)
  end

  test "one that is put back leaves what was saved away before it to be answered", c do
    both_see(c, "one")
    saved_away(c, "one")
    render_hook(c.b, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
    settle(c.b)
    blocks(c.a, event: "delete_block", uid: "two")
    await(fn -> not there?(c.b, "two") end)
    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    await(fn -> there?(c.b, "two") end)
    assert has_element?(c.b, "#{@notice}", "Your text is kept.")
    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    await(fn -> length(state(c.article).order) == 3 end)
    settle(c.b)
    refute has_element?(c.b, @notice)
  end

  test "a block whose container is gone too says why it can't come back, and waits for it", c do
    c = two_rows(c)
    type_item(c.b, "x", "<p>Bob in x</p>")
    await(fn -> {"x", "<p>Bob in x</p>"} in shown_row(c.a, "left") end)
    blocks(c.a, event: "delete_block", uid: "x")
    await(fn -> has_element?(c.b, @notice) end)
    blocks(c.a, event: "delete_block", uid: "left")
    await(fn -> not there?(c.b, "left") end)

    Brando.endpoint().subscribe("user:#{c.bob.id}")
    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    settle(c.b)
    refute there?(c.b, "left")
    assert has_element?(c.b, "#{@notice} button", "Put it back")

    c.a |> with_target(cid_of(c.a, "#block-field-blocks")) |> render_hook("restore_block", %{})
    await(fn -> there?(c.b, "left") end)
    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    await(fn -> {"x", "<p>Bob in x</p>"} in shown_row(c.a, "left") end)
    await(fn -> not has_element?(c.b, @notice) end)
  end

  test "to have moved it is not to have written in it", c do
    blocks(c.b, event: "move_block", uid: "one", by: 1)
    await(fn -> state(c.article).order == ~w(two one three) end)
    settle(c.a)
    blocks(c.a, event: "delete_block", uid: "one")
    await(fn -> not there?(c.b, "one") end)
    refute has_element?(c.b, @notice)
  end

  # The session gets both before either page has heard of the other
  test "it is there, and nobody is told otherwise, when two put it back at once", c do
    both_see(c, "one")
    blocks(c.a, event: "delete_block", uid: "one")
    await(fn -> has_element?(c.b, @notice) end)
    Brando.endpoint().subscribe("user:#{c.bob.id}")

    session = EditSession.whereis(EditSession.ref_for(c.article))
    :sys.suspend(session)
    c.a |> with_target(cid_of(c.a, "#block-field-blocks")) |> render_hook("restore_block", %{})
    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    :sys.resume(session)

    for view <- [c.a, c.b] do
      settle(view)
      await(fn -> there?(view, "one") and shown_text(view, "one") == "<p>Bob in one</p>" end)
      refute has_element?(view, "#{@notice}, [data-testid=block-bin]")
    end

    refute_received %Phoenix.Socket.Broadcast{event: "toast"}
    assert state(c.article).order == ~w(one two three)
  end

  describe "a block that the entry is written without" do
    # As a proposal, an import or the site's own code writes it: nobody here did
    defp written_without(c, uid) do
      link = unlink(c, uid)
      for view <- [c.a, c.b], do: await(fn -> not there?(view, uid) end)
      link
    end

    defp unlink(c, uid) do
      link = Repo.one!(from j in Article.Blocks, join: b in assoc(j, :block), where: b.uid == ^uid)
      Repo.delete_all(from j in Article.Blocks, where: j.id == ^link.id)
      EditSession.sync_saved(c.article)
      link
    end

    # As when the proposal is undone
    defp linked_again(c, uid, %{id: id, block_id: block, sequence: n}) do
      Repo.insert!(struct!(Article.Blocks, id: id, entry_id: c.article.id, block_id: block, sequence: n))
      EditSession.sync_saved(c.article)
      for view <- [c.a, c.b], do: await(fn -> there?(view, uid) end)
      for view <- [c.a, c.b], do: settle(view)
    end

    defp put_it_back(view), do: view |> element("#{@notice} button", "Put it back") |> render_click()

    # The one block there is beside the others, by the name it has now
    defp back(c, others \\ ~w(one three)) do
      await(fn -> length(state(c.article).order) == length(others) + 1 end)
      [uid] = state(c.article).order -- others
      for view <- [c.a, c.b], do: await(fn -> there?(view, uid) end)
      for view <- [c.a, c.b], do: settle(view)
      uid
    end

    # One that was written past the changeset has no sync uid
    test "is known when it is put back, also without a sync uid", c do
      Repo.update_all(Block, set: [sync_uid: nil])
      EditSession.sync_saved(c.article)
      both_see(c, "two")
      written_without(c, "two")
      put_it_back(c.b)
      uid = back(c)
      refute has_element?(c.b, "#{@notice}, #{@before}")
      assert [["blocks", "blocks", ^uid]] = c.bob |> drafts() |> hd() |> edits() |> Map.keys()
      settle(c.b)
      refute has_element?(c.b, "#{@notice}, #{@before}")
      save(c.b)
      assert %{sync_uid: "two"} = Repo.get_by!(Block, uid: uid)
      assert drafts(c.bob) == []
    end

    test "is gone for everybody, and who wrote in it puts it back where it was, with their text", c do
      both_see(c, "two")
      flush_all()
      written_without(c, "two")
      for view <- [c.a, c.b], do: settle(view)
      assert state(c.article).order == ~w(one three)
      refute has_element?(c.a, @notice)
      assert has_element?(c.b, @notice, "The block you were writing in was deleted")
      assert has_element?(c.b, @notice, "Your text is kept.")

      put_it_back(c.b)
      uid = back(c)
      assert state(c.article).order == ["one", uid, "three"]
      for view <- [c.a, c.b], do: await(fn -> shown_text(view, uid) == "<p>Bob in two</p>" end)
      refute has_element?(c.b, @notice)
      assert unsaved(c.article, uid) == [c.bob.id]

      # Its old row is there still, for a revision to link again
      save(c.b)
      assert [{"one", _, _}, {^uid, nil, "<p>Bob in two</p>"}, {"three", _, _}] = stored(c.article)
      assert %{sync_uid: "two"} = Repo.get_by!(Block, uid: uid)
      assert Repo.get_by(Block, uid: "two")
      assert drafts(c.bob) == []
    end

    test "is there again as it was stored, and what they had written goes in it when they ask for it", c do
      both_see(c, "two")
      flush_all()
      link = written_without(c, "two")
      await(fn -> has_element?(c.b, @notice) end)
      linked_again(c, "two", link)
      refute shown_text(c.b, "two") == "<p>Bob in two</p>"
      assert has_element?(c.b, "#{@notice} button", "Put it back")
      flush_all()
      assert [["blocks", "blocks", "two"]] = c.bob |> drafts() |> hd() |> edits() |> Map.keys()

      # What a colleague has done in it since stays
      describe(c.a, "two", "Ann's")
      await(fn -> description(c.b, "two") == "Ann's" end)
      put_it_back(c.b)
      for view <- [c.a, c.b], do: await(fn -> of_both?(view, "two") end)
      for view <- [c.a, c.b], do: settle(view)
      assert state(c.article).order == ~w(one two three)
      refute has_element?(c.b, "#{@notice}, #{@before}")
      save(c.b)
      assert {"two", "Ann's", "<p>Bob in two</p>"} = List.keyfind(stored(c.article), "two", 0)
      assert drafts(c.bob) == []
    end

    test "is asked about no more when its editor writes the same again in it, and is when they write beside it", c do
      both_see(c, "two")
      link = written_without(c, "two")
      await(fn -> has_element?(c.b, @notice) end)
      linked_again(c, "two", link)
      describe(c.b, "two", "Bob's")
      await(fn -> description(c.a, "two") == "Bob's" end)
      settle(c.b)
      assert has_element?(c.b, "#{@notice} button", "Put it back")
      type(c.b, "two", "<p>Bob anew</p>")
      await(fn -> shown_text(c.a, "two") == "<p>Bob anew</p>" end)
      settle(c.b)
      refute has_element?(c.b, "#{@notice}, #{@before}")
      save(c.b)
      assert {"two", "Bob's", "<p>Bob anew</p>"} = List.keyfind(stored(c.article), "two", 0)
      assert drafts(c.bob) == []
      refute has_element?(c.b, "#{@notice}, #{@before}")
    end

    # Nothing in the one that is stored says where what they typed in the other would go
    test "is there to copy when it had been put back, and the stored one takes its place", c do
      number = revision!(c.article, c.user)
      both_see(c, "two")
      written_without(c, "two")
      put_it_back(c.b)
      first = back(c)
      save(c.b)
      type(c.b, first, "<p>Bob in the second</p>")
      await(fn -> shown_text(c.a, first) == "<p>Bob in the second</p>" end)
      # Other work of his doesn't hide it
      describe(c.b, "one", "Bob's")
      drawer(c.a, "activate_revision", %{"value" => number})
      await(fn -> has_element?(c.b, @notice, "#{c.ann.name} deleted the block you were writing in") end)
      assert there?(c.b, "two")
      refute has_element?(c.b, "#{@notice} button", "Put it back")
      flush_all()
      shown = look(c.b)
      assert shown =~ "Bob in the second"
      refute shown =~ "Bob's"
    end

    # Her page has what he had written when it lost its session
    test "comes back with what a page that was away had of it, and the rest of it stays on offer", c do
      both_see(c, "two")
      describe(c.a, "two", "Ann's")
      await(fn -> description(c.b, "two") == "Ann's" end)
      hold(c.a)
      kill_session(c.article)
      await_joined(c.b, c.article)
      type(c.b, "two", "<p>Bob went on</p>")
      unlink(c, "two")
      await(fn -> has_element?(c.b, @notice) end)
      release(c.a)
      await(fn -> has_element?(c.a, @notice) end)
      put_it_back(c.a)
      uid = back(c)
      for view <- [c.a, c.b], do: await(fn -> of_both?(view, uid) end)
      flush_all()
      settle(c.b)
      refute has_element?(c.b, "#{@notice} button", "Put it back")
      shown = look(c.b)
      assert shown =~ "Bob went on"
      refute shown =~ "Bob in two"
      save(c.a)
      flush_all()
      assert look(loaded_again(c).b) =~ "Bob went on"
    end

    test "is told of by who did it, where a colleague activates a revision without it", c do
      number = revision_without(c, "two")
      both_see(c, "two")
      drawer(c.a, "activate_revision", %{"value" => number})
      await(fn -> has_element?(c.b, @notice, "#{c.ann.name} deleted the block you were writing in") end)
      put_it_back(c.b)
      uid = back(c)
      await(fn -> shown_text(c.a, uid) == "<p>Bob in two</p>" end)
    end

    test "is told of to who did it too, when what they had unsaved was in it", c do
      number = revision_without(c, "two")
      type(c.a, "two", "<p>Ann in two</p>")
      drawer(c.a, "activate_revision", %{"value" => number})
      await(fn -> has_element?(c.a, @notice, "The block you were writing in was deleted") end)
      refute has_element?(c.b, @notice)
      put_it_back(c.a)
      uid = back(c)
      await(fn -> shown_text(c.b, uid) == "<p>Ann in two</p>" end)
      refute has_element?(c.a, @notice)
    end

    test "holds what somebody who has left wrote, which is theirs alone", c do
      both_see(c, "two")
      kill_live(c.b)
      Repo.delete_all(from j in Article.Blocks, join: b in assoc(j, :block), where: b.uid == "two")
      EditSession.sync_saved(c.article)
      await(fn -> not there?(c.a, "two") end)
      settle(c.a)
      refute has_element?(c.a, "#{@notice}, #{@before}")
      assert [%{payload: %{"gone" => [["blocks", "two"]]}}] = drafts(c.bob)
      assert drafts(c.ann) == []

      # It is on offer when they are back, for them to copy
      b = open(c.bob_conn, c.article)
      assert look(b) =~ "Bob in two"
      assert has_element?(b, "[data-testid=draft-stays]", "What this was in is gone")
    end

    # Each has something of their own in it
    defp both_in_it(c, uid) do
      both_see(c, uid)
      describe(c.a, uid, "Ann's")
      await(fn -> description(c.b, uid) == "Ann's" end)
      flush_all()
      written_without(c, uid)
      for view <- [c.a, c.b], do: await(fn -> has_element?(view, @notice) end)
    end

    defp of_both?(view, uid), do: {description(view, uid), shown_text(view, uid)} == {"Ann's", "<p>Bob in two</p>"}

    test "is put back once, with the work of both, when one of two in it does", c do
      both_in_it(c, "two")
      assert Enum.map([c.ann, c.bob], &map_size(edits(hd(drafts(&1))))) == [1, 1]
      put_it_back(c.a)
      uid = back(c)
      for view <- [c.a, c.b], do: await(fn -> of_both?(view, uid) end)
      for view <- [c.a, c.b], do: refute(has_element?(view, "#{@notice}, #{@before}"))

      # It is still each one's own, and nothing is left of the one that is gone
      assert unsaved(c.article, uid) == Enum.sort([c.ann.id, c.bob.id])
      for who <- [c.ann, c.bob], do: assert([["blocks", "blocks", ^uid]] = Map.keys(edits(hd(drafts(who)))))
      for view <- [c.a, c.b], do: settle(view)
      for view <- [c.a, c.b], do: refute(has_element?(view, "#{@notice}, #{@before}"))
      save(c.b)
      assert List.keyfind(stored(c.article), uid, 0) == {uid, "Ann's", "<p>Bob in two</p>"}
    end

    # The session gets both before either page has heard of the other
    test "is there once when two put it back at once", c do
      both_in_it(c, "two")
      for who <- [c.ann, c.bob], do: Brando.endpoint().subscribe("user:#{who.id}")
      session = EditSession.whereis(EditSession.ref_for(c.article))
      :sys.suspend(session)
      for view <- [c.a, c.b], do: put_it_back(view)
      :sys.resume(session)

      uid = back(c)
      for view <- [c.a, c.b], do: await(fn -> of_both?(view, uid) end)
      for view <- [c.a, c.b], do: refute(has_element?(view, @notice))
      refute_received %Phoenix.Socket.Broadcast{event: "toast"}
      assert state(c.article).order == ["one", uid, "three"]
    end

    # Each gives it a name of its own
    test "is there once when two who heard of it apart put it back at once", c do
      both_see(c, "two")
      describe(c.a, "two", "Ann's")
      await(fn -> description(c.b, "two") == "Ann's" end)
      hold(c.a)
      kill_session(c.article)
      await_joined(c.b, c.article)
      unlink(c, "two")
      await(fn -> has_element?(c.b, @notice) end)
      type(c.b, "one", "<p>Bob in one</p>")
      settle(c.b)
      release(c.a)
      await(fn -> has_element?(c.a, @notice) end)
      for who <- [c.ann, c.bob], do: Brando.endpoint().subscribe("user:#{who.id}")
      session = EditSession.whereis(EditSession.ref_for(c.article))
      :sys.suspend(session)
      for view <- [c.a, c.b], do: put_it_back(view)
      :sys.resume(session)

      uid = back(c)
      for view <- [c.a, c.b], do: await(fn -> of_both?(view, uid) end)
      assert state(c.article).order == ["one", uid, "three"]
      flush_all()
      for view <- [c.a, c.b], do: settle(view)
      for view <- [c.a, c.b], do: refute(has_element?(view, "#{@notice}, #{@before}"))
      refute_received %Phoenix.Socket.Broadcast{event: "toast"}
    end

    test "is theirs who put it back when nobody had written in it", c do
      render_hook(c.b, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
      settle(c.b)
      written_without(c, "two")
      await(fn -> has_element?(c.b, @notice) end)
      put_it_back(c.b)
      uid = back(c)
      refute has_element?(c.b, @notice)
      assert unsaved(c.article, uid) == [c.bob.id]
      flush_all()
      assert [["blocks", "blocks", ^uid]] = c.bob |> drafts() |> hd() |> edits() |> Map.keys()
    end

    # Her page had not heard of it
    test "leaves what came late for it on offer, when somebody else puts it back", c do
      both_see(c, "two")
      page = settle(c.b)
      describe(c.a, "two", "Ann's")
      settle(c.a)
      written_without(c, "two")
      last_letters(c.b, page, "two")
      await(fn -> has_element?(c.a, @notice) end)
      put_it_back(c.a)
      uid = back(c)
      flush_all()
      settle(c.b)
      refute has_element?(c.b, "#{@notice} button", "Put it back")
      refute has_element?(c.b, @before)
      assert look(c.b) =~ "Last letters in two"
      await(fn -> shown_text(c.b, uid) == "<p>Bob in two</p>" end)
    end

    # The stored one, and the first that was put back, are both there then
    test "goes again after it is linked again, and has another name", c do
      number = revision!(c.article, c.user)
      both_see(c, "two")
      written_without(c, "two")
      put_it_back(c.b)
      first = back(c)
      save(c.b)
      drawer(c.a, "activate_revision", %{"value" => number})
      for view <- [c.a, c.b], do: await(fn -> there?(view, "two") end)
      type(c.b, "two", "<p>Bob again</p>")
      await(fn -> shown_text(c.a, "two") == "<p>Bob again</p>" end)
      written_without(c, "two")
      put_it_back(c.b)
      second = back(c)
      assert second != first
      await(fn -> shown_text(c.b, second) == "<p>Bob again</p>" end)
      save(c.b)
      assert [{"one", _, _}, {^second, _, "<p>Bob again</p>"}, {"three", _, _}] = stored(c.article)
      assert drafts(c.bob) == []
    end

    test "comes back with all in it when it was a row of blocks, also one that wasn't saved", c do
      c = two_rows(c)
      type_item(c.a, "x", "<p>Ann in x</p>")
      type_item(c.b, "y", "<p>Bob in y</p>")
      await(fn -> [{"x", "<p>Ann in x</p>"}, {"y", "<p>Bob in y</p>"}] == shown_row(c.a, "left") end)
      await(fn -> [{"x", "<p>Ann in x</p>"}, {"y", "<p>Bob in y</p>"}] == shown_row(c.b, "left") end)
      blocks(c.b, event: "insert_block", parent_uid: "left", sequence: 2, module_id: c.item.id, type: :module_entry)
      await(fn -> length(state(c.article).child_order["left"]) == 3 end)
      [new] = state(c.article).child_order["left"] -- ~w(x y)
      for view <- [c.a, c.b], do: await(fn -> List.keymember?(shown_row(view, "left"), new, 0) end)
      type_item(c.b, new, "<p>Bob's own</p>")
      await(fn -> {new, "<p>Bob's own</p>"} in shown_row(c.a, "left") end)
      flush_all()

      written_without(c, "left")
      # Once each, for the row
      for view <- [c.a, c.b], do: await(fn -> has_element?(view, @notice) end)
      put_it_back(c.a)
      row = back(c, ~w(one two three right))

      for view <- [c.a, c.b] do
        await(fn ->
          Enum.map(shown_row(view, row), &elem(&1, 1)) == ["<p>Ann in x</p>", "<p>Bob in y</p>", "<p>Bob's own</p>"]
        end)

        refute has_element?(view, "#{@notice}, #{@before}")
      end

      save(c.a)

      assert {^row, [{_, "<p>Ann in x</p>"}, {_, "<p>Bob in y</p>"}, {^new, "<p>Bob's own</p>"}]} =
               List.keyfind(stored_rows(c.article), row, 0)

      for who <- [c.ann, c.bob], do: assert(drafts(who) == [])
    end

    test "comes back in the row it was in when that is still there", c do
      c = two_rows(c)
      type_item(c.b, "x", "<p>Bob in x</p>")
      await(fn -> {"x", "<p>Bob in x</p>"} in shown_row(c.a, "left") end)
      Repo.delete_all(from b in Block, where: b.uid == "x")
      EditSession.sync_saved(c.article)
      await(fn -> has_element?(c.b, @notice) end)
      assert [{"y", _}] = shown_row(c.a, "left")
      put_it_back(c.b)
      await(fn -> match?([{_, "<p>Bob in x</p>"}, {"y", _}], shown_row(c.a, "left")) end)
      save(c.b)
      assert {"left", [{_, "<p>Bob in x</p>"}, {"y", _}]} = List.keyfind(stored_rows(c.article), "left", 0)
    end

    test "is there to copy when what it was in is saved away too", c do
      c = two_rows(c)
      type_item(c.b, "x", "<p>Bob in x</p>")
      await(fn -> {"x", "<p>Bob in x</p>"} in shown_row(c.a, "left") end)
      for uid <- ~w(x left), do: blocks(c.a, event: "delete_block", uid: uid)
      await(fn -> not there?(c.b, "left") end)
      save(c.a)
      flush_all()
      settle(c.b)
      put_it_back(c.b)
      settle(c.b)
      refute has_element?(c.b, "#{@notice} button", "Put it back")
      assert look(c.b) =~ "Bob in x"
    end

    # Their session is gone, and the block with it before the next one has begun
    test "is told of in a page that was away, which can put it back", c do
      both_see(c, "two")
      kill_live(c.a)
      :sys.suspend(c.b.pid)
      ref = EditSession.ref_for(c.article)
      Process.exit(EditSession.whereis(ref), :kill)
      await(fn -> EditSession.whereis(ref) == nil end)
      Repo.delete_all(from j in Article.Blocks, join: b in assoc(j, :block), where: b.uid == "two")
      c = %{c | a: open(c.conn, c.article)}
      :sys.resume(c.b.pid)

      await(fn -> has_element?(c.b, @notice, "The block you were writing in was deleted") end)
      refute has_element?(c.a, @notice)
      assert [%{edits: [%{address: ["blocks", "blocks", "two"]}]} = draft] = drafts(c.bob)
      assert draft.payload["gone"] == [["blocks", "two"]]
      put_it_back(c.b)
      uid = back(c)
      for view <- [c.a, c.b], do: await(fn -> shown_text(view, uid) == "<p>Bob in two</p>" end)
      flush_all()
      settle(c.b)
      refute has_element?(c.b, "#{@notice}, #{@before}")
      save(c.b)
      assert drafts(c.bob) == []
    end

    # It is stored after they are told of it
    test "stays with its editor when the session ends before it has stored it", c do
      both_see(c, "two")
      written_without(c, "two")
      await(fn -> has_element?(c.b, @notice) end)
      for view <- [c.a, c.b], do: hold(view)
      kill_session(c.article)
      Repo.delete_all(Brando.Drafts.RecoveryDraft)
      for view <- [c.a, c.b], do: release(view)
      for view <- [c.a, c.b], do: await_joined(view, c.article)
      settle(c.b)
      flush_all()
      assert [%{payload: %{"gone" => [["blocks", "two"]]}} = draft] = drafts(c.bob)
      assert [["blocks", "blocks", "two"]] = draft |> edits() |> Map.keys()
      assert has_element?(c.b, "#{@notice} button", "Put it back")
      put_it_back(c.b)
      uid = back(c)
      for view <- [c.a, c.b], do: await(fn -> shown_text(view, uid) == "<p>Bob in two</p>" end)
    end

    # What it hears of with its own save
    for deleted? <- [true, false] do
      test "is told of when that is while their own save finishes, deleted in the editor: #{deleted?}", c do
        both_see(c, "two")
        render_hook(c.b, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
        settle(c.b)

        after_save(c.b, fn _entry, _user ->
          if unquote(deleted?), do: blocks(c.a, event: "delete_block", uid: "two"), else: unlink(c, "two")
          await(fn -> not there?(c.a, "two") end)
        end)

        save(c.b)
        refute there?(c.b, "two")
        assert has_element?(c.b, "#{@notice} button", "Put it back")
        assert has_element?(c.b, @notice, "#{c.ann.name} deleted the block") == unquote(deleted?)
      end
    end

    test "stays what it was while another block goes, and its deletion isn't saved", c do
      both_see(c, "one")
      blocks(c.a, event: "delete_block", uid: "one")
      await(fn -> has_element?(c.b, @notice) end)
      written_without(c, "three")
      flush_all()
      assert [["blocks", "blocks", "one"]] = c.bob |> drafts() |> hd() |> edits() |> Map.keys()
      put_it_back(c.b)
      for view <- [c.a, c.b], do: await(fn -> shown_text(view, "one") == "<p>Bob in one</p>" end)
      settle(c.b)
      refute has_element?(c.b, @notice)
    end

    # The site's own context leaves it out, as it is saved
    test "is kept for who wrote in it, and is no news to who saved it", c do
      both_see(c, "two")
      describe(c.a, "two", "Ann's")
      await(fn -> description(c.b, "two") == "Ann's" end)
      two? = &(Ecto.Changeset.get_field(&1, :block).uid == "two")
      in_context(c.a, fn rows -> Enum.map(rows, &if(two?.(&1), do: %{&1 | action: :delete}, else: &1)) end)
      save(c.a)
      await(fn -> has_element?(c.b, @notice, "#{c.ann.name} deleted the block you were writing in") end)
      refute has_element?(c.a, "#{@notice}, #{@before}")
      assert drafts(c.ann) == []
      assert [%{payload: %{"gone" => [["blocks", "two"]]}}] = drafts(c.bob)
      assert look(loaded_again(c).b) =~ "Bob in two"
    end

    # What she had seen of his goes with what she saves over it
    test "is told of to who had it unsaved, when a working copy is saved without it", c do
      number = revision!(c.article, c.user)
      blocks(c.b, event: "insert_block", sequence: 1, module_id: c.text_module.id)
      await(fn -> length(state(c.article).order) == 4 end)
      [new] = state(c.article).order -- ~w(one two three)
      for view <- [c.a, c.b], do: await(fn -> there?(view, new) end)
      type(c.b, new, "<p>Bob's own</p>")
      await(fn -> shown_text(c.a, new) == "<p>Bob's own</p>" end)
      flush_all()
      c = %{c | a: open_revision(c.a, number)}
      save(c.a)
      await(fn -> has_element?(c.b, @notice, "The block you were writing in was deleted") end)
      assert [%{payload: %{"gone" => [["blocks", ^new]]}}] = drafts(c.bob)
      put_it_back(c.b)
      for view <- [c.a, c.b], do: await(fn -> shown_text(view, new) == "<p>Bob's own</p>" end)
      settle(c.b)
      refute has_element?(c.b, "#{@notice}, #{@before}")
      save(c.b)
      assert List.keyfind(stored(c.article), new, 0) == {new, nil, "<p>Bob's own</p>"}
    end

    # A revision of the article as it was before it had the block
    defp revision_without(c, uid) do
      link = unlink(c, uid)
      number = revision!(c.article, c.user)
      linked_again(c, uid, link)
      number
    end
  end

  # Ann deletes it and saves, and Bob can put it back still
  defp saved_away(c, uid) do
    blocks(c.a, event: "delete_block", uid: uid)
    await(fn -> has_element?(c.b, @notice) end)
    save(c.a)
    flush_all()
    settle(c.b)
    assert has_element?(c.b, "#{@notice} button", "Put it back")
  end

  # Bob loads the page again, which has nothing to put it back from
  defp loaded_again(c) do
    kill_live(c.b)
    %{c | b: open(c.bob_conn, c.article)}
  end

  defp both_see(c, uid) do
    type(c.b, uid, "<p>Bob in #{uid}</p>")
    await(fn -> shown_text(c.a, uid) == "<p>Bob in #{uid}</p>" end)
  end

  defp discard(view), do: view |> element("#{@notice} button", "Discard") |> render_click()
end

defmodule BrandoAdmin.DeletedUnderHandsTest do
  # A colleague deletes the block that an editor writes in. They are told who did it, where
  # they are, and can put it back as they had it.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0]
  import Brando.TwoArticleEditors

  alias Brando.EditSession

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
        await(fn -> has_element?(c.b, "#{@notice} button", "Have a look") end)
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
    await(fn -> has_element?(c.b, "#{@notice} button", "Have a look") end)
    c.b |> element("[data-testid=draft-notice] button", "Continue without it") |> render_click()
    refute has_element?(c.b, "[data-testid=draft-notice]")
    c.b |> element("#{@notice} button", "Have a look") |> render_click()
    assert c.b |> element("[data-testid=draft-panel]") |> render() =~ "Bob in three"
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

  # The block was saved before, and its deletion is too: nothing is left to put the text in
  test "what was written in a block that is gone is there to copy, and stays until its editor lets go", c do
    both_see(c, "one")
    type(c.b, "two", "<p>Bob in two</p>")
    saved_away(c, "one")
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

  test "of two blocks that are gone, all that is discarded is shown", c do
    for uid <- ~w(one two), do: both_see(c, uid)
    page = settle(c.b)
    for uid <- ~w(one two), do: blocks(c.a, event: "delete_block", uid: uid)
    save(c.a)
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
    c.b |> element("#{@notice} button", "Have a look") |> render_click()
    c.b |> element("[data-testid=draft-panel] button[phx-click=draft_dismiss]") |> render_click()
    refute has_element?(c.b, @notice)
  end

  test "one that is put back leaves what was saved away before it to be answered", c do
    both_see(c, "one")
    saved_away(c, "one")
    render_hook(c.b, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
    settle(c.b)
    blocks(c.a, event: "delete_block", uid: "two")
    await(fn -> has_element?(c.b, "#{@notice} button", "Put it back") end)
    c.b |> element("#{@notice} button", "Put it back") |> render_click()
    await(fn -> there?(c.b, "two") end)
    await(fn -> has_element?(c.b, "#{@notice} button", "Have a look") end)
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

  # Ann deletes it and saves, and it is on offer to Bob
  defp saved_away(c, uid) do
    blocks(c.a, event: "delete_block", uid: uid)
    await(fn -> has_element?(c.b, @notice) end)
    save(c.a)
    await(fn -> has_element?(c.b, "#{@notice} button", "Have a look") end)
  end

  defp both_see(c, uid) do
    type(c.b, uid, "<p>Bob in #{uid}</p>")
    await(fn -> shown_text(c.a, uid) == "<p>Bob in #{uid}</p>" end)
  end

  defp discard(view), do: view |> element("#{@notice} button", "Discard") |> render_click()
end

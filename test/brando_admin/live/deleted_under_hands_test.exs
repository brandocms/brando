defmodule BrandoAdmin.DeletedUnderHandsTest do
  # A colleague deletes the block that an editor writes in. They are told who did it, where
  # they are, and can put it back as they had it.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.TwoArticleEditors

  @notice "[data-testid=draft-notice][data-deleted]"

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
    await(fn -> not has_element?(c.b, "[data-testid=draft-notice]") end)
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

  test "its editor discards it", c do
    type(c.b, "one", "<p>Bob writes</p>")
    await(fn -> shown_text(c.a, "one") == "<p>Bob writes</p>" end)
    blocks(c.a, event: "delete_block", uid: "one")
    await(fn -> has_element?(c.b, @notice) end)
    c.b |> element("#{@notice} button", "Discard") |> render_click()
    refute has_element?(c.b, "[data-testid=draft-notice]")
    refute there?(c.b, "one")
  end
end

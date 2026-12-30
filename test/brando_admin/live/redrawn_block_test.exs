defmodule BrandoAdmin.RedrawnBlockTest do
  # A keystroke waits in the page's process behind what draws its block again. It
  # reaches the block field first, and the new form gets to the block after it: the
  # field has the text, and the block would show what was there before.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, text_path: 0]
  import Brando.TwoArticleEditors
  import Phoenix.LiveViewTest, only: [render: 1]

  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.BlockField

  setup :two_editors

  @item_text ["child_block", "refs", "0", "data", "data", "text"]

  # The text typed in the form, and then ⌘Z
  defp typed_before_undo(view, form, text) do
    value = typed(view, form, @item_text, text)
    [cid, field] = for selector <- [form, "#block-field-blocks"], do: cid_of(view, selector)

    queue_events(view, fn push ->
      push.(cid, "form", "validate_block", value)
      push.(field, "click", "undo_structure", %{})
    end)
  end

  defp typed(view, form, path, text) do
    view |> render() |> form_params(form) |> put_in(path, text) |> Map.put("_target", path) |> Plug.Conn.Query.encode()
  end

  test "typing right before a move of entries is undone stays on the screen", c do
    c = two_rows(c)
    drag(c.a, "x", {"left", 0}, {"left", 1})
    await(fn -> for({uid, _} <- shown_row(c.b, "left"), do: uid) == ["y", "x"] end)

    typed_before_undo(c.a, "#child_block_form-y", "<p>Typed</p>")
    for view <- [c.b, c.a], do: await(fn -> shown_row(view, "left") == [{"x", "<p>x</p>"}, {"y", "<p>Typed</p>"}] end)
  end

  test "typing right before an entry's deletion is undone stays on the screen", c do
    c = two_rows(c)
    blocks(c.a, event: "delete_block", uid: "x")
    await(fn -> for({uid, _} <- shown_row(c.b, "left"), do: uid) == ["y"] end)

    typed_before_undo(c.a, "#child_block_form-y", "<p>Typed</p>")
    for view <- [c.b, c.a], do: await(fn -> shown_row(view, "left") == [{"x", "<p>x</p>"}, {"y", "<p>Typed</p>"}] end)
  end

  # After an activated revision the form has no block fields for a moment. On a slow
  # line the page has yet to say that they are gone when they are drawn again.
  test "typing that crosses the start of a new block field stays on the screen", c do
    [value, cid] =
      for f <- [&typed(&1, &2, text_path(), "<p>Typed</p>"), &cid_of/2], do: f.(c.a, "#entry_block_form-two")

    keystroke = %Phoenix.Socket.Message{
      topic: "lv:" <> c.a.id,
      event: "event",
      payload: %{"type" => "form", "event" => "validate_block", "value" => value, "cid" => cid}
    }

    when_starting_over(c.a, fn ->
      update_form(c.a, event: "set_block_map")
      send(self(), keystroke)
    end)

    test = self()
    in_form(c.a, &tap(&1, fn %{entry: entry} -> send(test, {:entry, entry}) end))
    assert_receive {:entry, entry}
    update_form(c.a, action: :update_entry, updated_entry: entry)
    for view <- [c.b, c.a], do: await(fn -> shown_text(view, "two") == "<p>Typed</p>" end)
  end

  defp update_form(view, message), do: Phoenix.LiveView.send_update(view.pid, Form, [{:id, "article_form"} | message])

  # In the page's process, once its block field has let go of its session
  defp when_starting_over(%{pid: pid}, fun) do
    handler = {__MODULE__, pid}

    :telemetry.attach(
      handler,
      [:phoenix, :live_component, :update, :stop],
      fn _event, _took, %{component: component, assigns_sockets: updated}, _config ->
        if self() == pid and component == BlockField and match?([{%{event: "remount"}, _socket}], updated) do
          :telemetry.detach(handler)
          fun.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end
end

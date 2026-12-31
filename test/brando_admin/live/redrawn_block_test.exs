defmodule BrandoAdmin.RedrawnBlockTest do
  # A keystroke waits in the page's process behind what draws its block again. It
  # reaches the block field first, and the new form gets to the block after it: the
  # field has the text, and the block would show what was there before.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, text_path: 0, type: 3]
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
  # line the page has yet to say that they are gone when they are drawn again, and what
  # its editor types can come before that or after it.
  for order <- [:drawn_first, :typed_first] do
    test "typing that crosses the start of a new block field stays on the screen, #{order}", c do
      keystroke = keystroke(c.a)

      when_starting_over(c.a, fn ->
        if unquote(order) == :typed_first, do: send(self(), keystroke)
        update_form(c.a, event: "set_block_map")
        if unquote(order) == :drawn_first, do: send(self(), keystroke)
      end)

      update_form(c.a, action: :update_entry, updated_entry: entry(c.a))
      for view <- [c.b, c.a], do: await(fn -> shown_text(view, "two") == "<p>Typed</p>" end)
    end
  end

  # The rows are other ones after it. With no `order` the page has heard that the blocks
  # are gone before they are drawn again.
  for order <- [nil, :drawn_first, :typed_first] do
    test "typing that crosses an activation from the entry stays on the screen, #{inspect(order)}", c do
      number = revision!(c.article, c.ann)
      for uid <- ~w(one two), do: type(c.b, uid, "<p>Since</p>")
      type_title(c.b, "Since")
      save(c.b)
      await(fn -> shown_text(c.a, "two") == "<p>Since</p>" end)
      keystrokes = [keystroke(c.a), keystroke(c.a, "#article_form_form", "validate", ~w(article title), "Typed")]

      when_starting_over(c.a, fn ->
        if unquote(order) == :drawn_first, do: update_form(c.a, event: "set_block_map")
        Enum.each(keystrokes, &send(self(), &1))
        if unquote(order) == :typed_first, do: update_form(c.a, event: "set_block_map")
      end)

      drawer(c.a, "activate_revision", %{"value" => number})
      shown = &{title(&1), shown_text(&1, "one"), shown_text(&1, "two")}
      for view <- [c.b, c.a], do: await(fn -> shown.(view) == {"Typed", "<p>one</p>", "<p>Typed</p>"} end)

      # It goes on from there
      type(c.a, "one", "<p>And on</p>")
      for view <- [c.b, c.a], do: await(fn -> shown_text(view, "one") == "<p>And on</p>" end)
    end
  end

  # The block that took the keystroke is gone when it reaches the field
  test "what a block had sent to the field before it is drawn again is on the screen", c do
    number = revision!(c.article, c.ann)

    when_starting_over(c.a, fn ->
      at_update(c.a, &match?([%{entry_blocks: _}], &1), fn ->
        blocks(c.a, event: "block_op", op: {:set_field, "two", ["block", "description"], "Typed", nil})
      end)
    end)

    drawer(c.a, "activate_revision", %{"value" => number})
    for view <- [c.b, c.a], do: await(fn -> description(view, "two") == "Typed" end)
  end

  defp keystroke(view), do: keystroke(view, "#entry_block_form-two", "validate_block", text_path(), "<p>Typed</p>")

  defp keystroke(view, form, event, path, text) do
    payload = %{"type" => "form", "event" => event, "value" => typed(view, form, path, text), "cid" => cid_of(view, form)}
    %Phoenix.Socket.Message{topic: "lv:" <> view.id, event: "event", payload: payload}
  end

  defp entry(view) do
    test = self()
    in_form(view, &tap(&1, fn %{entry: entry} -> send(test, {:entry, entry}) end))
    assert_receive {:entry, entry}
    entry
  end

  defp update_form(view, message), do: Phoenix.LiveView.send_update(view.pid, Form, [{:id, "article_form"} | message])

  # In the page's process, once its block field is to start over
  defp when_starting_over(view, fun), do: at_update(view, &match?([%{event: "remount"}], &1), fun)

  defp at_update(%{pid: pid}, update?, fun) do
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:phoenix, :live_component, :update, :stop],
      fn _event, _took, %{component: component, assigns_sockets: updated}, _config ->
        if self() == pid and component == BlockField and update?.(Enum.map(updated, &elem(&1, 0))) do
          :telemetry.detach(handler)
          fun.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end
end

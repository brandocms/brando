defmodule BrandoAdmin.RedrawnBlockTest do
  # A keystroke waits in the page's process behind what draws its block again. It
  # reaches the block field first, and the new form gets to the block after it: the
  # field has the text, and the block would show what was there before.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, count_drawn: 1, shown_text: 2, text_path: 0, type: 3]
  import Brando.TwoArticleEditors
  import Phoenix.LiveViewTest, only: [has_element?: 2, render: 1, render_hook: 3, with_target: 2]

  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.BlockField

  @updated [:phoenix, :live_component, :update, :stop]

  setup :two_editors

  setup do
    on_exit(fn -> for %{id: {__MODULE__, _} = id} <- :telemetry.list_handlers(@updated), do: :telemetry.detach(id) end)
  end

  @item_text ["child_block", "refs", "0", "data", "data", "text"]

  # The text typed in the form, and then ⌘Z
  defp typed_before_undo(view, form, text), do: typed_before(view, form, @item_text, text, "undo_structure", %{})

  defp typed_before(view, form, path, text, event, params) do
    value = typed(view, form, path, text)
    [cid, field] = for selector <- [form, "#block-field-blocks"], do: cid_of(view, selector)

    queue_events(view, fn push ->
      push.(cid, "form", "validate_block", value)
      push.(field, "hook", event, params)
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

  @to_right %{"from" => %{"parentUid" => "left"}, "to" => %{"parentUid" => "right"}, "old" => 0, "new" => 0}

  for {what, path} <- [text: @item_text, description: ~w(child_block description)] do
    test "the #{what} typed right before its block is moved in the Outline stays on the screen", c do
      c = two_rows(c)
      form = "#child_block_form-x"
      typed_before(c.a, form, unquote(path), "<p>Typed</p>", "outline_reposition", Map.put(@to_right, "uid", "x"))

      for view <- [c.b, c.a] do
        await(fn -> match?([{"x", _}, {"z", _}], shown_row(view, "right")) end)
        await(fn -> view |> render() |> form_params(form) |> get_in(unquote(path)) == "<p>Typed</p>" end)
      end
    end
  end

  # A colleague has worked in it before, so it has been given a form since it opened. What is
  # typed in the one it has now is not from before that.
  describe "the first keystroke doesn't draw the block again" do
    test "when it is back after its deletion", c do
      type(c.b, "one", "<p>Bob</p>")
      await(fn -> shown_text(c.a, "one") == "<p>Bob</p>" end)
      blocks(c.a, event: "delete_block", uid: "one")
      await(fn -> not has_element?(c.a, "#entry_block_form-one") end)
      c.a |> with_target(cid_of(c.a, "#block-field-blocks")) |> render_hook("restore_block", %{})
      await(fn -> shown_text(c.a, "one") == "<p>Bob</p>" end)

      assert drawn_by(c.a, fn -> type(c.a, "one", "<p>Ann</p>") end) == %{}
      for view <- [c.b, c.a], do: await(fn -> shown_text(view, "one") == "<p>Ann</p>" end)
    end

    test "when its editor has moved it to another row", c do
      c = two_rows(c)
      type_item(c.b, "x", "<p>Bob</p>")
      await(fn -> {"x", "<p>Bob</p>"} in shown_row(c.a, "left") end)
      drag(c.a, "x", {"left", 0}, {"right", 0})
      await(fn -> {"x", "<p>Bob</p>"} in shown_row(c.a, "right") end)

      assert drawn_by(c.a, fn -> type_item(c.a, "x", "<p>Ann</p>") end) == %{}
      for view <- [c.b, c.a], do: await(fn -> {"x", "<p>Ann</p>"} in shown_row(view, "right") end)
    end
  end

  # The blocks that are given their form again for what `fun` does
  defp drawn_by(view, fun) do
    settle(view)
    drawn = count_drawn(view)
    fun.()
    blocks(view, event: "flush_remote_refresh")
    settle(view)
    drawn.()
  end

  # Each row takes its form in an update of its own. Drawn in both, the block is left as an
  # empty box, and LiveViewTest raises.
  for {from, old, to} <- [{"left", 0, "right"}, {"right", 0, "left"}] do
    test "a block goes back to the row that an activated revision has it in, from #{to} to #{from}", c do
      c = two_rows(c)
      number = revision!(c.article, c.ann)
      [{uid, text} | _] = shown_row(c.a, unquote(from))
      drag(c.b, uid, {unquote(from), unquote(old)}, {unquote(to), 0})
      save(c.b)
      for view <- [c.a, c.b], do: await(fn -> {uid, text} in shown_row(view, unquote(to)) end)

      drawer(c.a, "activate_revision", %{"value" => number})
      for view <- [c.a, c.b], do: await(fn -> {uid, text} in shown_row(view, unquote(from)) end)
      for view <- [c.a, c.b], do: refute(List.keymember?(shown_row(view, unquote(to)), uid, 0))
      blocks(c.a, event: "delete_block", uid: uid)
      for view <- [c.a, c.b], do: await(fn -> not List.keymember?(shown_row(view, unquote(from)), uid, 0) end)
    end
  end

  test "a row that an activated revision brings back has the block that another row had meanwhile", c do
    c = two_rows(c)
    number = revision!(c.article, c.ann)
    drag(c.b, "x", {"left", 0}, {"right", 0})
    blocks(c.b, event: "delete_block", uid: "left")
    await(fn -> not has_element?(c.b, "#entry_block_form-left") end)
    save(c.b)
    for view <- [c.a, c.b], do: await(fn -> shown_row(view, "right") == [{"x", "<p>x</p>"}, {"z", "<p>z</p>"}] end)

    drawer(c.a, "activate_revision", %{"value" => number})
    rows = {[{"x", "<p>x</p>"}, {"y", "<p>y</p>"}], [{"z", "<p>z</p>"}]}
    for view <- [c.a, c.b], do: await(fn -> {shown_row(view, "left"), shown_row(view, "right")} == rows end)
  end

  # A revision that is activated, or the site's own code, gives the form the entry again,
  # and its block fields start over on other rows. What its editor types comes before that
  # or after it.
  for given <- [:activated, :updated], comes <- [:before, :after] do
    test "typing that crosses the start of a block field on other rows stays on the screen, #{given}, #{comes}", c do
      number = revision!(c.article, c.ann)
      for uid <- ~w(one two), do: type(c.b, uid, "<p>Since</p>")
      # The keystroke posts it too, as the page has it
      describe(c.b, "two", "Since")
      type_title(c.b, "Since")
      save(c.b)
      await(fn -> shown_text(c.a, "two") == "<p>Since</p>" end)
      settle(c.a)
      keystrokes = [keystroke(c.a), keystroke(c.a, "#article_form_form", "validate", ~w(article title), "Typed")]

      {component, event} =
        if unquote(comes) == :after,
          do: {BlockField, :start_over},
          else: {Form, if(unquote(given) == :activated, do: :update_entry_hard_reset, else: :update_entry)}

      at_update(c.a, component, event, fn -> Enum.each(keystrokes, &send(self(), &1)) end)

      if unquote(given) == :activated,
        do: drawer(c.a, "activate_revision", %{"value" => number}),
        else: update_form(c.a, action: :update_entry, updated_entry: entry(c.a))

      {one, about} = if unquote(given) == :activated, do: {"<p>one</p>", ""}, else: {"<p>Since</p>", "Since"}
      shown = &{title(&1), shown_text(&1, "one"), shown_text(&1, "two"), description(&1, "two") || ""}
      for view <- [c.b, c.a], do: await(fn -> shown.(view) == {"Typed", one, "<p>Typed</p>", about} end)

      # It goes on from there
      type(c.a, "one", "<p>And on</p>")
      for view <- [c.b, c.a], do: await(fn -> shown_text(view, "one") == "<p>And on</p>" end)
    end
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

  # In the page's process, once `component` has taken `event`. What it sent itself then
  # comes before what `fun` sends.
  defp at_update(%{pid: pid}, component, event, fun) do
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      @updated,
      fn _event, _took, %{component: updated, assigns_sockets: [{message, _socket} | _]}, _config ->
        if self() == pid and updated == component and to_string(event) == to_string(message[:event] || message[:action]) do
          :telemetry.detach(handler)
          fun.()
        end
      end,
      nil
    )
  end
end

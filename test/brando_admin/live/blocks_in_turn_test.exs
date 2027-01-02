defmodule BrandoAdmin.BlocksInTurnTest do
  # A long entry opens with its first blocks, and the page asks for the next ones each time
  # it has painted those it got (`BlockField`, "Drawn in turn"). Each has its place from the
  # start.
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every open form.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, count_drawn: 1]

  alias Brando.BlockFixtures
  alias Brando.EditSession
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.BlockField
  alias Phoenix.LiveView

  @name ~w(vars 0 value)
  @field "page_form-blocks-blocks"

  setup %{current_user: user} do
    options = for value <- ~w(one two), do: %{label: value, value: value}
    size = %{type: "select", key: "size", label: "Size", value: "one", options: options}
    name = %{type: "string", key: "name", label: "Name", value: ""}
    named = Fixtures.module!(user, "Named", "{{ name }}{{ size }}", vars: [name, size])
    page = Factory.insert(:page, creator: user, title: "Long", uri: "long-#{System.unique_integer([:positive])}")
    {:ok, page: page, named: named}
  end

  test "the first twelve are there, and then six at a time, those in blocks counted", c do
    roots!(c, [container(c, "box", 101..105)] ++ named(c, 1..14) ++ [container(c, "last", 31..40)])
    view = open(c)
    assert drawn(view) == ["box" | names(1..6)]
    assert waiting(view) == names(7..14) ++ ["last"]
    assert more(view) == 3
    assert drawn(view) == ["box" | names(1..12)]
    assert more(view) == 0
    assert drawn(view) == ["box" | names(1..14)] ++ ["last"]
    assert waiting(view) == []
  end

  # One with the script from before an upgrade, which an editor still has when they go to the
  # entry from a page they had open. A test has no script at all.
  test "a page that doesn't say that it asks for blocks gets them all", c do
    roots!(c, named(c, 1..14))
    {:ok, view, _html} = live(c.conn, "/admin/pages/update/#{c.page.id}")
    assert drawn(view) == names(1..14)
  end

  describe "one that waits" do
    setup do
      put_test_env(:blocks_in_turn, {6, 2})
    end

    test "comes with those before it when the page goes to it", c do
      roots!(c, named(c, 1..8) ++ [container(c, "box", 41..42)] ++ named(c, 9..12))
      view = open(c)
      assert more(view, "b42") == 4
      assert drawn(view) == names(1..8) ++ ["box"]
    end

    test "comes as it is by then, and where it is by then", c do
      roots!(c, [container(c, "top", 101..102)] ++ named(c, 1..12) ++ [container(c, "box", 41..42)])
      {view, colleague} = {open(c), c |> colleague() |> open()}
      more(colleague, "box")

      type(colleague, "b10", "Changed")
      drag(colleague, "b10", 10, 1)
      click(colleague, "b7", "delete_block")
      click(colleague, "b8", "duplicate_block")
      drag(colleague, "b2", 3, 13)
      move(colleague, "b101", {"top", 0}, {"box", 1})
      await(fn -> order(view) == order(colleague) end)
      assert ["top", "b10", "b1", "b3"] = order(view) |> Enum.take(4)
      assert "b10" in waiting(view)
      assert "b2" in drawn(view)

      # This editor's own, in one that is drawn
      type(view, "b3", "Mine")
      assert more(view, "box") == 0
      assert waiting(view) == []
      await(fn -> all_typed(view) == all_typed(colleague) end)
      assert %{"b10" => "Changed", "b3" => "Mine", "b101" => "101"} = typed = all_typed(view)
      assert map_size(typed) == 18
      assert {in_block(view, "top"), in_block(view, "box")} == {["b102"], ~w(b41 b101 b42)}
    end

    test "has what a colleague has done and not saved, as the first ones have", c do
      roots!(c, named(c, 1..12))
      colleague = c |> colleague() |> open()
      more(colleague, "b12")
      type(colleague, "b2", "Early")
      type(colleague, "b10", "Late")
      drag(colleague, "b12", 11, 0)

      view = open(c)
      assert drawn(view) == ["b12" | names(1..5)]
      assert typed(view, "b2") == "Early"
      assert more(view, "b11") == 0
      assert typed(view, "b10") == "Late"
    end

    test "has what was typed in the entry's title since", c do
      titled = Fixtures.module!(c.current_user, "Titled", "<h1>{{ entry.title }}</h1>", [])
      roots!(c, named(c, 1..6) ++ [%{"uid" => "titled", "module_id" => titled.id}])
      view = open(c)
      params = view |> render() |> form_params("#page_form_form") |> put_in(~w(page title), "Another")
      view |> element("#page_form_form") |> render_change(Map.put(params, "_target", ~w(page title)))
      assert more(view) == 0
      assert view |> element("#block-titled") |> render() =~ "Another"
    end

    test "is moved and put back in the outline, and new ones go after it", c do
      roots!(c, named(c, 1..12))
      view = open(c)
      view |> to_field() |> render_hook("outline_root_reposition", %{"uid" => "b10", "old" => 9, "new" => 0})
      settle(view)
      assert {hd(order(view)), "b10" in waiting(view)} == {"b10", true}
      view |> to_field() |> render_hook("undo_structure", %{})
      settle(view)
      assert order(view) == names(1..12)

      new = Brando.Test.add_block(view, Brando.Pages.Page, c.named)
      assert order(view) == names(1..12) ++ [new]
      assert waiting(view) == names(7..12)
      assert [more(view), more(view), more(view)] == [4, 2, 0]
      assert drawn(view) == names(1..12) ++ [new]
      click(view, "b11", "delete_block")
      view |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      settle(view)
      assert drawn(view) == names(1..12) ++ [new]
    end

    test "is collapsed with the others", c do
      roots!(c, named(c, 1..8))
      view = open(c)
      view |> to_field() |> render_hook("collapse_root_blocks", %{})
      settle(view)
      assert more(view) == 0
      assert length(attributes(view, ".base-block.collapsed", "data-block-uid")) == 8
    end

    test "is in the save, and when that refuses it, is drawn and says why", c do
      roots!(c, named(c, 1..12))
      {view, colleague} = {open(c), c |> colleague() |> open()}
      more(colleague, "b12")
      type(view, "b1", "Mine")
      type(colleague, "b11", "Theirs")
      set(colleague, "b10", ~w(vars 1 value), "gone")
      await(fn -> length(diffs(c)) == 3 end)

      submit(view)
      assert_push_event(view, "b:scroll_to_first_error", %{}, 5_000)
      settle(view)
      assert waiting(view) == []
      assert has_element?(view, "#block-b10 .field-error")

      set(colleague, "b10", ~w(vars 1 value), "two")
      await(fn -> not has_element?(view, "#block-b10 .field-error") end)
      submit(view)
      assert_redirect(view)
      saved = Map.new(Brando.EditSessionEditors.rows(c.page), &{&1.block.uid, hd(&1.block.vars).value})
      assert %{"b1" => "Mine", "b7" => "7", "b10" => "10", "b11" => "Theirs"} = saved
      assert map_size(saved) == 12
    end

    test "is drawn with a block in it that still shows where a colleague took it from", c do
      put_test_env(:remote_refresh_ms, 60_000)
      roots!(c, [container(c, "top", 101..102)] ++ named(c, 1..6) ++ [container(c, "box", 41..42)])
      {view, colleague} = {open(c), c |> colleague() |> open()}
      more(colleague, "box")
      move(colleague, "b101", {"top", 0}, {"box", 1})
      await(fn -> field(view).block_ops.parents["b101"] == "box" end)
      assert in_block(view, "top") == ~w(b101 b102)

      assert more(view, "box") == 0
      assert {in_block(view, "top"), in_block(view, "box")} == {["b102"], ~w(b41 b101 b42)}
      refresh(view)
      assert {in_block(view, "top"), in_block(view, "box")} == {["b102"], ~w(b41 b101 b42)}
    end

    test "has the first thing that is typed in it taken as it is, also where a colleague has typed", c do
      put_test_env(:remote_refresh_ms, 60_000)
      roots!(c, named(c, 1..12))
      {view, colleague} = {open(c), c |> colleague() |> open()}
      more(colleague, "b10")
      type(colleague, "b10", "Theirs")
      await(fn -> is_map_key(field(view).block_ops.diffs, "b10") end)
      refresh(view)

      more(view, "b10")
      assert typed(view, "b10") == "Theirs"

      sent =
        forms_sent(view, fn ->
          type(view, "b10", "Mine")
          refresh(view)
        end)

      assert {sent, typed(view, "b10")} == {[], "Mine"}
    end

    test "has the first thing typed in a block that a colleague typed in and moved into it taken as it is", c do
      put_test_env(:remote_refresh_ms, 60_000)
      roots!(c, [container(c, "top", 101..102)] ++ named(c, 1..6) ++ [container(c, "box", 41..42)])
      {view, colleague} = {open(c), c |> colleague() |> open()}
      type(colleague, "b101", "Theirs")
      await(fn -> is_map_key(field(view).block_ops.diffs, "b101") end)
      refresh(view)
      more(colleague, "box")
      move(colleague, "b101", {"top", 0}, {"box", 1})
      await(fn -> field(view).block_ops.parents["b101"] == "box" end)
      refresh(view)

      more(view, "box")
      assert {waiting(view), typed(view, "b101")} == {[], "Theirs"}

      sent =
        forms_sent(view, fn ->
          type(view, "b101", "Mine")
          refresh(view)
        end)

      assert {sent, typed(view, "b101")} == {[], "Mine"}
    end

    test "goes on waiting after a save that stays, which sends nothing for it", c do
      put_test_env(:remote_refresh_ms, 60_000)
      roots!(c, [container(c, "top", 101..102)] ++ named(c, 1..6) ++ [container(c, "box", 41..42)])
      {view, colleague} = {open(c), c |> colleague() |> open()}
      more(colleague, "box")
      type(view, "b2", "Changed")
      # Not shown yet when the save is through
      move(colleague, "b101", {"top", 0}, {"box", 1})
      await(fn -> field(view).block_ops.parents["b101"] == "box" end)

      sent = forms_sent(view, fn -> save_and_stay(view) end)
      # Those in a block get theirs from it
      assert Enum.sort(sent) == ~w(b102 b2 top)
      assert waiting(view) == ~w(b4 b5 b6 box)
      assert [more(view), more(view)] == [2, 0]
      assert {in_block(view, "top"), in_block(view, "box")} == {["b102"], ~w(b41 b101 b42)}
      assert %{"b2" => "Changed", "b6" => "6", "b41" => "41"} = all_typed(view)
    end

    test "goes on waiting when the field starts over", c do
      roots!(c, named(c, 1..12))
      view = open(c)
      rows = Brando.EditSessionEditors.rows(c.page)

      sent =
        forms_sent(view, fn ->
          LiveView.send_update(view.pid, BlockField, id: @field, event: "start_over", entry_blocks: rows)
          settle(view)
        end)

      assert Enum.sort(sent) == names(1..6)
      assert waiting(view) == names(7..12)
      assert more(view, "b12") == 0
      assert typed(view, "b12") == "12"
    end

    test "is sent once: a save that stays sends the forms of what was changed again, and no others", c do
      roots!(c, named(c, 1..12))
      view = open(c)
      more(view, "b12")
      for uid <- ~w(b2 b10), do: type(view, uid, "Changed")

      sent = forms_sent(view, fn -> save_and_stay(view) end)
      assert Enum.sort(sent) == ~w(b10 b2)
      assert %{"b2" => "Changed", "b10" => "Changed", "b11" => "11"} = all_typed(view)
    end

    test "comes in a tab that doesn't edit, too", c do
      roots!(c, named(c, 1..12))
      open(c)
      second = open(c)
      assert has_element?(second, "[data-testid=tab-notice]")
      assert length(drawn(second)) == 6
      assert more(second, "b12") == 0
      assert typed(second, "b12") == "12"
    end
  end

  # A place is a number in the saved row, which no block shows from its form
  test "a save sends no form of a block for its place, here or on a colleague's page, and neither does the next", c do
    roots!(c, named(c, 1..3))
    views = [view, colleague] = [open(c), c |> colleague() |> open()]
    click(view, "b3", "duplicate_block")
    [new] = order(view) -- names(1..3)
    drag(view, new, 3, 0)
    await(fn -> order(colleague) == [new | names(1..3)] end)
    assert sent_by_save(view, views) == [[new], [new]]

    type(view, "b2", "Changed")
    await(fn -> typed(colleague, "b2") == "Changed" end)
    assert sent_by_save(view, views) == [["b2"], ["b2"]]

    drag(view, "b3", 3, 0)
    await(fn -> order(colleague) == ["b3", new, "b1", "b2"] end)
    assert sent_by_save(view, views) == [[], []]

    type(colleague, "b1", "Theirs")
    await(fn -> typed(view, "b1") == "Theirs" end)
    # A page's own save sends what it has had from others since it was opened, too
    assert [["b1"], own] = sent_by_save(colleague, views)
    assert Enum.sort(own) == Enum.sort([new, "b1", "b2"])

    rows = Brando.EditSessionEditors.rows(c.page)

    assert for(%{block: block} = row <- rows, do: {row.sequence, block.sequence, block.uid, hd(block.vars).value}) ==
             [{0, 0, "b3", "3"}, {1, 1, new, "3"}, {2, 2, "b1", "Theirs"}, {3, 3, "b2", "Changed"}]

    for page <- views do
      assert order(page) == ["b3", new, "b1", "b2"]
      assert all_typed(page) == %{"b3" => "3", new => "3", "b1" => "Theirs", "b2" => "Changed"}
    end
  end

  ## The page

  # It says that it asks for blocks, as the script does
  defp open(c) do
    conn = put_connect_params(c.conn, %{"brando_asks_for_blocks" => true})
    {:ok, view, _html} = live(conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "#block-field-blocks")
    view
  end

  defp colleague(c) do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    %{c | conn: log_in_user(Phoenix.ConnTest.build_conn(), user)}
  end

  defp to_field(view), do: with_target(view, cid_of(view, "#block-field-blocks"))

  # As the page asks. Returns how many are left.
  defp more(view, to \\ nil) do
    view |> to_field() |> render_hook("more_blocks", %{"to" => to})
    assert_reply(view, %{left: left})
    settle(view)
    left
  end

  # What others have done is shown now
  defp refresh(view) do
    LiveView.send_update(view.pid, BlockField, id: @field, event: "flush_remote_refresh")
    settle(view)
  end

  defp field(view) do
    {components, _, _} = :sys.get_state(view.pid).components
    Enum.find_value(components, fn {_cid, {module, _id, assigns, _, _}} -> module == BlockField && assigns end)
  end

  defp in_block(view, uid), do: attributes(view, "#block-#{uid}-children > div", "data-uid")
  defp order(view), do: attributes(view, "#block-field-blocks > .entry-block", "data-uid")
  defp drawn(view), do: order(view) -- waiting(view)

  defp waiting(view) do
    roots = view |> render() |> Floki.parse_document!() |> Floki.find("#block-field-blocks > .entry-block")
    for root <- roots, Floki.find(root, "[data-block-waits]") != [], uid <- Floki.attribute(root, "data-uid"), do: uid
  end

  defp attributes(view, selector, name),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(selector, name)

  defp at(view, uid),
    do: if(has_element?(view, "#entry_block_form-#{uid}"), do: ~w(entry_block block), else: ["child_block"])

  defp typed(view, uid), do: view |> render() |> typed_in(at(view, uid), uid)
  defp typed_in(html, [form | _] = at, uid), do: html |> form_params("##{form}_form-#{uid}") |> get_in(at ++ @name)

  defp all_typed(view) do
    html = render(view)
    forms = Floki.attribute(Floki.parse_document!(html), "form", "id")

    for id <- forms, [form, uid] <- [String.split(id, "_form-")], form in ~w(entry_block child_block), into: %{} do
      at = if form == "entry_block", do: ~w(entry_block block), else: [form]
      {uid, html |> form_params("##{id}") |> get_in(at ++ @name)}
    end
  end

  defp type(view, uid, value), do: set(view, uid, @name, value)

  defp set(view, uid, path, value) do
    [form | _] = at = at(view, uid)
    selector = "##{form}_form-#{uid}"
    params = view |> render() |> form_params(selector) |> put_in(at ++ path, value) |> Map.put("_target", at ++ path)
    view |> element(selector) |> render_change(params)
    settle(view)
  end

  defp click(view, uid, event) do
    view |> element("#block-#{uid}-dropdown button[phx-click=#{event}]") |> render_click()
    settle(view)
  end

  defp drag(view, uid, old, new) do
    view |> to_field() |> render_hook("reposition", %{"uid" => uid, "old" => old, "new" => new})
    settle(view)
  end

  defp move(view, uid, {from, old}, {to, new}) do
    parents = %{"from" => %{"parentUid" => from}, "to" => %{"parentUid" => to}}

    view
    |> to_field()
    |> render_hook("outline_reposition", Map.merge(parents, %{"uid" => uid, "old" => old, "new" => new}))

    settle(view)
  end

  defp submit(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
  end

  defp save_and_stay(view) do
    push_save(view, "page_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token})
    settle(view)
  end

  # The blocks that are given their form again while `fun` runs
  defp forms_sent(view, fun) do
    drawn = count_drawn(view)
    fun.()
    for {uid, times} <- drawn.(), _time <- 1..times, do: uid
  end

  # The blocks whose form each of `views` is sent when one of them saves and stays
  defp sent_by_save(saves, views) do
    drawn = Enum.map(views, &count_drawn/1)
    save_and_stay(saves)
    for view <- views, do: refresh(view)
    for count <- drawn, do: Map.keys(count.())
  end

  defp diffs(c) do
    session = c.page |> EditSession.ref_for() |> EditSession.whereis()
    {:ok, %{state: state}} = EditSession.fetch(session, :blocks)
    Map.keys(state.diffs)
  end

  ## Rows

  defp roots!(c, roots) do
    for {params, n} <- Enum.with_index(roots), do: BlockFixtures.insert_root!(c.current_user, c.page, n, params)
  end

  defp names(range), do: for(n <- range, do: "b#{n}")
  defp container(c, uid, range), do: %{"uid" => uid, "type" => "container", "children" => named(c, range)}

  defp named(c, range) do
    options = for value <- ~w(one two), do: %{"label" => value, "value" => value}

    size = %{
      "type" => "select",
      "key" => "size",
      "label" => "Size",
      "value" => "one",
      "options" => options,
      "sequence" => 1
    }

    for n <- range do
      name = %{"type" => "string", "key" => "name", "label" => "Name", "value" => "#{n}", "sequence" => 0}
      %{"uid" => "b#{n}", "module_id" => c.named.id, "vars" => [name, size]}
    end
  end
end

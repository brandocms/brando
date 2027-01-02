defmodule BrandoAdmin.ShownFromStoreTest do
  # A block is drawn from what the block field holds as it is now: one that the editor on
  # the website goes back to, one that was moved since it was saved, and one that a save
  # refuses, which then says why, whoever changed it.
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every open form.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, count_drawn: 1]
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView, only: [send_update: 3]

  alias Brando.BlockFixtures
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.Refused

  @text ~w(child_block refs 0 data data text)
  @root_text ~w(entry_block block refs 0 data data text)
  @size ~w(child_block vars 0 value)
  @root_size ~w(entry_block block vars 0 value)

  setup %{current_user: user} do
    text =
      Fixtures.module!(user, "Text", "{% ref refs.body %}",
        refs: [
          Fixtures.ref("body", %{type: "text", data: %{text: "Default", footnotes: true, footnote_module_set: "all"}})
        ]
      )

    options = [%{label: "Half", value: "half"}, %{label: "Full", value: "full"}]
    size = %{type: "select", key: "size", label: "Size", value: "half", options: options}
    note = %{type: "string", key: "note", label: "Note", value: ""}
    sized = Fixtures.module!(user, "Sized", "{{ size }} {{ note }}", vars: [size, note])
    price = %{text: "<b>{{ price }}</b>", params: [%{key: "price", label: "Price", type: "number"}], values: %{}}

    html =
      Fixtures.module!(user, "HTML", "{% ref refs.html %}", refs: [Fixtures.ref("html", %{type: "html", data: price})])

    team = Fixtures.module!(user, "Team", "<section>{{ content }}</section>", multi: true)
    page = Factory.insert(:page, creator: user, title: "Blocks", uri: "blocks-#{System.unique_integer([:positive])}")
    {:ok, page: page, text: text, sized: sized, html: html, team: team}
  end

  describe "a block gone back to in the editor on the website" do
    setup do
      put_test_env(Brando.FrontendEdit, enabled: true)
    end

    test "is as it was left, and so is one in the container it is seen with", c do
      roots!(c, [
        text(c, "first", "First"),
        container("box", [text(c, "one", "One"), text(c, "two", "Two"), container("in", [text(c, "deep", "Deep")])])
      ])

      view = focused(c, "first")
      set(view, "first", @root_text, "<p>Mine</p>")
      select(view, "one")
      set(view, "one", @text, "<p>Mine too</p>")
      select(view, "deep")
      set(view, "deep", @text, "<p>Mine as well</p>")

      select(view, "one")
      assert shown(view, "one", @text) == "<p>Mine too</p>"
      select(view, "first")
      assert shown(view, "first", @root_text) == "<p>Mine</p>"
      select(view, "deep")
      assert shown(view, "deep", @text) == "<p>Mine as well</p>"

      select(view, "box")
      assert drawn(view) == ~w(box one two in deep)
      assert shown(view, "one", @text) == "<p>Mine too</p>"
      assert shown(view, "deep", @text) == "<p>Mine as well</p>"

      # From the container to one in it, and back
      set(view, "one", @text, "<p>Mine again</p>")
      select(view, "two")
      select(view, "box")
      assert shown(view, "one", @text) == "<p>Mine again</p>"
    end

    test "has what a colleague changed in it meanwhile, and the blocks they put in", c do
      roots!(c, [container("box", [text(c, "one", "One"), text(c, "two", "Two")])])
      view = focused(c, "one")
      select(view, "two")

      colleague = c |> colleague() |> open()
      set(colleague, "one", @text, "<p>Theirs</p>")
      click(colleague, "one", "duplicate_block")
      assert ["box", "one", copy, "two"] = drawn(colleague)

      select(view, "one")
      await(fn -> shown(view, "one", @text) == "<p>Theirs</p>" end)
      select(view, "box")
      assert drawn(view) == ["box", "one", copy, "two"]
      assert shown(view, copy, @text) == "<p>Theirs</p>"
    end

    test "has the first thing typed in it taken as it is, also where a colleague has typed", c do
      put_test_env(:remote_refresh_ms, 60_000)
      roots!(c, [container("box", [text(c, "one", "One"), text(c, "two", "Two")])])
      view = focused(c, "one")
      colleague = c |> colleague() |> open()
      set(colleague, "two", @text, "<p>Theirs</p>")
      await(fn -> is_map_key(blocks(view).diffs, "two") end)
      refresh(view)

      select(view, "two")
      assert shown(view, "two", @text) == "<p>Theirs</p>"
      drawn_again = count_drawn(view)
      set(view, "two", @text, "<p>Mine</p>")
      refresh(view)
      assert {drawn_again.(), shown(view, "two", @text)} == {%{}, "<p>Mine</p>"}
    end

    test "is as it was left when a colleague took it out and put it back", c do
      roots!(c, [text(c, "one", "One"), text(c, "two", "Two")])
      view = focused(c, "one")
      set(view, "one", @root_text, "<p>Mine</p>")

      colleague = c |> colleague() |> open()
      click(colleague, "one", "delete_block")
      await(fn -> drawn(view) == [] end)
      colleague |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      await(fn -> drawn(view) == ["one"] end)
      assert shown(view, "one", @root_text) == "<p>Mine</p>"
    end

    test "has the blocks of its notes as they were left, and those added there", c do
      owner = c |> text("owner", ~s(<p>Body<sup data-footnote-uid="note">•</sup></p>)) |> Map.put("children", [note(c)])
      roots!(c, [container("box", [owner, text(c, "other", "Other")])])

      view = focused(c, "owner")
      set(view, "inner", @size, "full")
      click(view, "inner", "duplicate_block")
      assert ["inner", copy] = notes = in_note(view)

      select(view, "other")
      select(view, "owner")
      assert in_note(view) == notes
      assert shown(view, "inner", @size) == "full"
      assert shown(view, copy, @size) == "full"
    end
  end

  # The reply of "Translate with AI" (`TranslationFill`)
  test "a text is filled in a block that has another parent than when it was saved", c do
    team = &%{"uid" => &1, "module_id" => c.team.id, "multi" => true, "children" => &2}
    roots!(c, [container("box", [team.("from", [text(c, "moved", "Saved")]), team.("to", [text(c, "one", "One")])])])
    view = open(c)

    to = %{"from" => %{"parentUid" => "from"}, "to" => %{"parentUid" => "to"}, "uid" => "moved", "old" => 0, "new" => 1}
    view |> with_target(cid_of(view, "#block-field-blocks")) |> render_hook("outline_reposition", to)
    settle(view)

    path = ["refs", "body", "text"]
    tell = &send_update(view.pid, BlockField, [id: "page_form-blocks-blocks", run: 1] ++ &1)
    tell.(event: "translation_fill_start", field: :blocks, targets: [{"text", "moved", path}])
    tell.(event: "translation_fill", generation: 0, texts: [{"text", "moved", path, "<p>Filled</p>"}])
    settle(view)
    assert shown(view, "moved", @text) == "<p>Filled</p>"
  end

  describe "a refused save" do
    test "says why in each block it refused, whoever changed it", c do
      roots!(c, [
        sized(c, "root"),
        container("box", [sized(c, "one"), sized(c, "two")]),
        container("other", [container("in", [sized(c, "deep")])])
      ])

      view = open(c)
      colleague = c |> colleague() |> open()

      # This editor is in the block next to it.
      focus(view, "one")
      set(colleague, "two", @size, "gone")
      set(colleague, "deep", @size, "gone")
      await(fn -> shown(view, "deep", @size) == "gone" end)
      assert errors(view) == []
      refuse_save(view)
      assert errors(view) == ~w(two deep)
      assert shown(view, "two", @size) == "gone"

      # The container is shown from the store once more when they leave it.
      focus(view, "root")
      settle(view)
      assert errors(view) == ~w(two deep)

      set(colleague, "two", @size, "full")
      set(colleague, "deep", @size, "full")
      set(colleague, "root", @root_size, "gone")
      await(fn -> shown(view, "root", @root_size) == "gone" end)
      assert errors(view) == []
      refuse_save(view)
      assert errors(view) == ["root"]

      set(colleague, "root", @root_size, "full")
      await(fn -> shown(view, "root", @root_size) == "full" end)
      assert errors(view) == []

      save(view)

      sizes =
        from(v in Brando.Content.Var, join: b in assoc(v, :block), where: v.key == "size", select: {b.uid, v.value})

      assert sizes |> Repo.all() |> Enum.sort() == [{"deep", "full"}, {"one", "half"}, {"root", "full"}, {"two", "full"}]
    end

    test "goes on saying why while the blocks around it are changed", c do
      roots!(c, [container("box", [sized(c, "one"), sized(c, "two"), sized(c, "three")])])
      view = open(c)
      colleague = c |> colleague() |> open()
      set(colleague, "two", @size, "gone")
      await(fn -> shown(view, "two", @size) == "gone" end)
      refuse_save(view)
      assert errors(view) == ["two"]

      # Added and moved by a colleague, and put back by this editor
      click(colleague, "one", "duplicate_block")
      await(fn -> match?(["box", "one", _copy, "two", "three"], drawn(view)) end)
      assert errors(view) == ["two"]
      click(colleague, "three", "move_block", "[phx-value-by='-1']")
      await(fn -> match?(["box", "one", _copy, "three", "two"], drawn(view)) end)
      assert errors(view) == ["two"]
      click(view, "three", "delete_block")
      view |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      settle(view)
      assert "three" in drawn(view)
      assert errors(view) == ["two"]

      # This editor mends it
      set(view, "two", @size, "full")
      assert errors(view) == []
      save(view)
    end
  end

  describe "the alert of a refused save" do
    # Who came last has the other's name
    setup c do
      roots!(c, [sized(c, "root"), container("box", [html(c, "one"), sized(c, "two")])])
      c = colleague(c)
      colleague = open(c)
      view = open(%{c | conn: c.own_conn})
      await(fn -> render(view) =~ "data-follow-user" end)
      {:ok, view: view, colleague: colleague, name: c.name}
    end

    test "says what is wrong, in which block, and whose doing it is", %{view: view, colleague: colleague} = c do
      set(colleague, "two", @size, "gone")
      set(view, "one", ~w(child_block refs 0 data data values price), "abc")
      set(view, "root", @root_size, "gone")
      await(fn -> shown(view, "two", @size) == "gone" end)

      assert refused(view) ==
               {[
                  "Size in “Sized” (block 1): is not a valid value",
                  "Price in “HTML” (block 2): Enter a number",
                  "Size in “Sized” (block 2): is not a valid value (last changed by #{c.name})"
                ], ["base-block-two"]}

      set(colleague, "two", @size, "full")
      await(fn -> shown(view, "two", @size) == "full" end)
      assert {[_, _], []} = refused(view)
    end

    test "says who emptied a field, until one has written in it oneself", %{view: view} = c do
      title(c.colleague, "")
      await(fn -> render(view) |> form_params("#page_form_form") |> get_in(~w(page title)) == "" end)
      assert refused(view) == {["Title is empty: #{c.name} emptied it."], ["page_title-field-wrapper"]}

      title(view, "Mine")
      title(view, "")
      assert refused(view) == {["Title is empty."], []}
    end

    test "says nothing of who has left, for whom the field is not locked", %{view: view} = c do
      title(c.colleague, "")
      await(fn -> render(view) |> form_params("#page_form_form") |> get_in(~w(page title)) == "" end)
      kill_live(c.colleague)
      await(fn -> refused(view) == {["Title is empty."], []} end)
    end

    test "says nothing of who has saved it", %{view: view} = c do
      title(c.colleague, "Theirs")
      await(fn -> render(view) |> form_params("#page_form_form") |> get_in(~w(page title)) == "Theirs" end)
      {[pending], here} = taken(view)
      assert pending =~ "(last changed by #{c.name})"

      submit(c.colleague)
      assert_redirect(c.colleague)
      settle(view)
      assert {["<b>Title</b>: taken"], _} = taken(view, here)
    end

    test "names what is wrong with the parameters of an HTML block", %{view: view} do
      set(view, "one", ~w(child_block refs 0 data data params 0 key), "9")
      assert {["Price in “HTML” (block 2): must start with" <> _], []} = refused(view)
    end
  end

  defp title(view, title) do
    params = %{"page" => %{"title" => title}, "_target" => ~w(page title)}
    view |> element("#page_form_form") |> render_change(params)
  end

  # What is said of a title that is taken, with `here` in the entry, and who is
  defp taken(view, here \\ nil) do
    test = self()

    ask = fn assigns ->
      socket = %{assigns: %{assigns | presences: here || assigns.presences}}
      changeset = assigns.entry |> Ecto.Changeset.change() |> Ecto.Changeset.add_error(:title, "taken")
      send(test, {:said, Refused.items(socket, changeset, assigns.form_blueprint, [:title]), assigns.presences})
      assigns
    end

    Brando.TwoArticleEditors.in_form(view, ask, "page_form")
    assert_received {:said, items, presences}
    {Enum.map(items, & &1.html), presences}
  end

  # What the alert says, and where the cursor stays out
  defp refused(view) do
    submit(view)
    assert_push_event(view, "b:alert", %{title: "It isn’t saved yet", html: html}, 5_000)
    assert_push_event(view, "b:scroll_to_first_error", %{theirs: theirs}, 5_000)
    {for(item <- html |> Floki.parse_fragment!() |> Floki.find("li"), do: Floki.text(item)), theirs}
  end

  # What a save refused is refused until it is mended, wherever the block goes.
  describe "a block that a save refused" do
    test "says why when it is drawn again", c do
      put_test_env(Brando.FrontendEdit, enabled: true)
      roots!(c, [container("box", [sized(c, "one"), sized(c, "two")])])
      view = focused(c, "one")
      set(view, "one", @size, "gone")
      select(view, "two")
      refuse_save(view)
      select(view, "one")
      assert errors(view) == ["one"]
    end

    test "says why when it is put back with its container, and when it is moved to another", c do
      roots!(c, [container("box", [sized(c, "one")]), container("other", [sized(c, "two")])])
      view = open(c)
      colleague = c |> colleague() |> open()
      set(colleague, "one", @size, "gone")
      await(fn -> shown(view, "one", @size) == "gone" end)
      refuse_save(view)
      click(view, "box", "delete_block")
      assert errors(view) == []
      view |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
      settle(view)
      assert errors(view) == ["one"]

      to = %{"from" => %{"parentUid" => "box"}, "to" => %{"parentUid" => "other"}, "uid" => "one", "old" => 0, "new" => 1}
      view |> with_target(cid_of(view, "#block-field-blocks")) |> render_hook("outline_reposition", to)
      settle(view)
      assert drawn(view) |> Enum.sort() == ~w(box one other two)
      assert errors(view) == ["one"]
    end

    test "goes on saying why when its editor types in something else in it", c do
      roots!(c, [sized(c, "root"), container("box", [sized(c, "one")])])
      view = open(c)

      for {uid, [form | rest] = size} <- [{"one", @size}, {"root", @root_size}] do
        note = [form | List.replace_at(rest, -2, "1")]
        set(view, uid, size, "gone")
        assert errors(view) == [uid]
        set(view, uid, note, "A")
        assert errors(view) == [uid]
        refuse_save(view)
        set(view, uid, note, "AB")
        assert errors(view) == [uid]
        set(view, uid, size, "full")
        assert errors(view) == []
      end

      save(view)
    end

    # The page says of an input nobody has been in that it is unused, in a name beside it
    test "says why of a value in its HTML to who types it, after another change in the block", c do
      roots!(c, [html(c, "root")])
      view = open(c)
      values = ~w(entry_block block refs 0 data data values)
      set(view, "root", values, %{"price" => "1", "_unused_price" => ""})
      assert shown(view, "root", values) == %{"price" => "1"}
      set(view, "root", values ++ ["price"], "abc")
      assert errors(view) == ["root"]
    end

    # An earlier Brando stored that as a value
    test "says why of a value in its HTML that was stored with the page's mark, which goes with the next save", c do
      roots!(c, [html(c, "root")])
      mark = ~s|jsonb_set(data, '{data,values}', '{"price": "1", "_unused_price": ""}')|
      Repo.query!("UPDATE content_refs SET data = #{mark} WHERE uid = 'ref-root'")

      view = open(c)
      price = ~w(entry_block block refs 0 data data values price)
      set(view, "root", price, "abc")
      assert errors(view) == ["root"]
      refuse_save(view)
      assert errors(view) == ["root"]
      set(view, "root", price, "2")
      save(view)

      assert %{data: %{data: %{values: %{"price" => "2"} = values}}} =
               Repo.get_by!(Brando.Content.Ref, name: "html", uid: "ref-root")

      assert map_size(values) == 1
    end

    test "says why of a value in its HTML", c do
      roots!(c, [container("box", [html(c, "one")]), html(c, "root")])
      view = open(c)
      colleague = c |> colleague() |> open()
      set(colleague, "one", ~w(child_block refs 0 data data values price), "abc")
      set(colleague, "root", ~w(entry_block block refs 0 data data values price), "abc")
      await(fn -> shown(view, "root", ~w(entry_block block refs 0 data data values price)) == "abc" end)
      assert errors(view) == []
      refuse_save(view)
      assert errors(view) == ~w(one root)
      assert shown(view, "one", ~w(child_block refs 0 data data values price)) == "abc"
    end
  end

  ## The page

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "#block-field-blocks")
    view
  end

  defp colleague(c) do
    user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})

    c
    |> Map.put(:name, user.name)
    |> Map.merge(%{own_conn: c.conn, conn: log_in_user(Phoenix.ConnTest.build_conn(), user)})
  end

  defp blocks(view) do
    {components, _, _} = :sys.get_state(view.pid).components
    Enum.find_value(components, fn {_cid, {module, _id, assigns, _, _}} -> module == BlockField && assigns.block_ops end)
  end

  defp refresh(view) do
    send_update(view.pid, BlockField, id: "page_form-blocks-blocks", event: "flush_remote_refresh")
    settle(view)
  end

  # The editor on the website, at a block
  defp focused(c, uid) do
    {view, _html} = live_form(c.conn, "/admin/frontend-edit?uid=#{uid}")
    await_selector(view, ".focus-target[data-block-uid='#{uid}']")
    view
  end

  defp select(view, uid) do
    view |> element("#frontend-editor") |> render_hook("select", %{"uid" => uid})
    await_selector(view, ".focus-target[data-block-uid='#{uid}']")
    settle(view)
  end

  defp focus(view, uid), do: render_hook(view, "block_focused", %{"uid" => uid, "field" => "f", "label" => "L"})

  defp drawn(view), do: attributes(view, ~s|[phx-hook="Brando.Block"]:not(.ref_block)|, "data-block-uid")
  defp in_note(view), do: attributes(view, "#block-slot-drawer-note [data-parent_uid]", "data-uid")

  defp attributes(view, selector, name),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(selector, name)

  defp shown(view, uid, [form | _] = path), do: view |> render() |> form_params("##{form}_form-#{uid}") |> get_in(path)

  defp set(view, uid, [form | _] = path, value) do
    selector = "##{form}_form-#{uid}"
    params = view |> render() |> form_params(selector) |> put_in(path, value) |> Map.put("_target", path)
    view |> element(selector) |> render_change(params)
    settle(view)
  end

  defp click(view, uid, event, which \\ "") do
    view |> element("#block-#{uid}-dropdown button[phx-click=#{event}]#{which}") |> render_click()
    settle(view)
  end

  defp save(view) do
    submit(view)
    assert_redirect(view)
  end

  defp refuse_save(view) do
    submit(view)
    assert_push_event(view, "b:scroll_to_first_error", %{}, 5_000)
    settle(view)
  end

  defp submit(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
  end

  # The blocks that show an error
  defp errors(view) do
    page = view |> render() |> Floki.parse_document!()
    for uid <- drawn(view), Floki.find(page, "form[id$='_form-#{uid}'] .field-error") != [], do: uid
  end

  ## Rows

  defp roots!(c, roots) do
    for {params, n} <- Enum.with_index(roots), do: BlockFixtures.insert_root!(c.current_user, c.page, n, params)
  end

  defp container(uid, children), do: %{"uid" => uid, "type" => "container", "children" => children}

  defp text(c, uid, text) do
    text = if String.starts_with?(text, "<"), do: text, else: "<p>#{text}</p>"
    data = %{"text" => text, "footnotes" => true, "footnote_module_set" => "all"}
    ref = %{"uid" => "ref-#{uid}", "name" => "body", "data" => %{"type" => "text", "data" => data}}
    %{"uid" => uid, "module_id" => c.text.id, "refs" => [ref]}
  end

  defp sized(c, uid) do
    options = [%{"label" => "Half", "value" => "half"}, %{"label" => "Full", "value" => "full"}]
    size = %{"type" => "select", "key" => "size", "label" => "Size", "value" => "half", "options" => options}
    note = %{"type" => "string", "key" => "note", "label" => "Note", "value" => "", "sequence" => 1}
    %{"uid" => uid, "module_id" => c.sized.id, "vars" => [Map.put(size, "sequence", 0), note]}
  end

  defp html(c, uid) do
    params = [%{"key" => "price", "label" => "Price", "type" => "number"}]
    data = %{"text" => "<b>{{ price }}</b>", "params" => params, "values" => %{"price" => "1"}}
    ref = %{"uid" => "ref-#{uid}", "name" => "html", "data" => %{"type" => "html", "data" => data}}
    %{"uid" => uid, "module_id" => c.html.id, "refs" => [ref]}
  end

  defp note(c) do
    slot = %{"uid" => "note", "type" => "slot", "slot_kind" => "footnote", "slot_name" => "body"}
    Map.merge(slot, %{"slot_module_set" => "all", "children" => [sized(c, "inner")]})
  end
end

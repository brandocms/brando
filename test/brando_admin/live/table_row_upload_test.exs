defmodule BrandoAdmin.TableRowUploadTest do
  # An upload into a variable of a block's table row names the row by its key
  # (#3899): it goes to no row when its row was removed while it uploaded, and
  # to its row when a save gave the new row an id meanwhile. These were
  # browser tests in e2e/playwright/tests/projects/row-upload-reorder.spec.js,
  # which keeps the key the browser takes when the file is picked, by
  # reordering the rows during an upload. Subform rows: subform_relation_test.exs.
  #
  # The row is the same one to every editor from the moment it is added
  # (#4381), so a colleague works in it as in a saved one.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1, rows: 1, set: 4, set: 5]
  import Brando.Test.Combinations
  import Brando.Test.EditSessionFlushes, only: [flush_all: 0]
  import Brando.EditSessionRejoin, only: [await_joined: 2, hold: 1, hold_session: 1, kill_session: 1, release: 1]

  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.Pages.Page
  alias BrandoAdmin.Components.Form.BlockField.Ops

  setup %{current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Portraits", uri: "portraits")

    template =
      Repo.insert!(%Brando.Content.TableTemplate{
        uid: Brando.Utils.generate_uid(),
        name: "Portraits",
        vars: [
          %Brando.Content.Var{type: :string, key: "name", label: "Name", sequence: 0},
          %Brando.Content.Var{type: :image, key: "portrait", label: "Portrait", sequence: 1}
        ]
      })

    module = Brando.ProposalFixtures.module!(user, "Portraits", "<table></table>", table_template_id: template.id)

    table_rows =
      for {name, sequence} <- Enum.with_index(["Alice", "Bob"]) do
        %{
          "sequence" => sequence,
          "vars" => [
            %{"key" => "name", "type" => "string", "label" => "Name", "value" => name, "sequence" => 0},
            %{"key" => "portrait", "type" => "image", "label" => "Portrait", "sequence" => 1}
          ]
        }
      end

    block =
      %Block{}
      |> Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "creator_id" => user.id,
          "source" => to_string(Page.Blocks),
          "table_rows" => table_rows
        },
        user
      )
      |> Repo.insert!()

    Repo.insert!(struct(Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))
    %{page: page, uid: block.uid, image: Factory.insert(:image, creator: user, status: :processed)}
  end

  defp open(%{conn: conn, page: page}) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp block_form(c), do: "#entry_block_form-#{c.uid}"

  defp row_keys(view),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute("[data-table-row-key]", "data-table-row-key")

  # The rows' names and portraits as the form posts them: a row's variables
  # in the template's order, name and portrait
  defp shown_rows(view, c) do
    for %{"vars" => %{"0" => %{"value" => name}, "1" => %{"image_id" => image_id}}} <- posted_rows(view, c),
        do: {name, image_id}
  end

  defp posted_rows(view, c) do
    block = view |> render() |> form_params(block_form(c)) |> get_in(["entry_block", "block"])
    for index <- block["sort_table_row_ids"] || [], do: block["table_rows"][index]
  end

  defp two_editors(c, yjs? \\ false) do
    Brando.Test.Support.put_test_env(:collaborative_text, yjs?)
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {open(c), open(%{c | conn: log_in_user(Phoenix.ConnTest.build_conn(), other)})}
  end

  defp add_row(view, c, index, name) do
    view |> element("#{block_form(c)} [data-testid=add-table-row]") |> render_click()
    set(view, c.uid, name_path(index), name)
  end

  defp name_path(index), do: ~w(entry_block block table_rows #{index} vars 0 value)

  # The rows in the order of `indexes`, as a drag posts them
  defp move_rows(view, c, indexes), do: set(view, c.uid, ~w(entry_block block sort_table_row_ids), indexes)

  # The row's remove button
  defp remove_row(view, c, index), do: set(view, c.uid, ~w(entry_block block drop_table_row_ids), ["#{index}"])

  # The form as the browser shows it now, to be sent once it has changed.
  # `render_change/2` would add the fields it has by then.
  defp posted(view, c, path, value),
    do: view |> render() |> form_params(block_form(c)) |> put_in(path, value) |> Map.put("_target", path)

  defp send_posted(view, c, params) do
    cid = cid_of(view, block_form(c))
    queue_events(view, & &1.(cid, "form", "validate_block", Plug.Conn.Query.encode(params)))
  end

  defp shows(view, c, names), do: await(fn -> Enum.map(shown_rows(view, c), &elem(&1, 0)) == names end)

  # The portrait field of a row
  defp portrait(view, index), do: cid_of(view, ".table-row:nth-of-type(#{index + 1}) .media-field--line")

  defp pick(view, c, media),
    do: view |> with_target(media) |> render_click("select_image", %{"id" => to_string(c.image.id)})

  # What the upload manager sends once the file picked in a row is stored
  defp deliver(view, c, row_key) do
    target = %{
      "kind" => "entry_var",
      "component_id" => "block-#{c.uid}",
      "var_key" => "portrait",
      "path" => [],
      "asset_type" => "image",
      "row_key" => row_key
    }

    send(view.pid, {:asset_ready, target, c.image})
    settle(view)
  end

  # The row's variable sets its input in the browser (`b:validate`), which
  # sends the block's form
  defp play_validate(view, c) do
    assert_push_event(view, "b:validate", %{target: target, value: value})
    path = String.split(target, ["[", "]"], trim: true)
    params = view |> render() |> form_params(block_form(c)) |> put_in(path, to_string(value)) |> Map.put("_target", path)
    view |> element(block_form(c)) |> render_change(params)
  end

  # "Save and continue editing": two submits, the first collects the blocks
  defp save_and_stay(view) do
    view |> with_target(cid_of(view, "#page_form-el")) |> render_hook("save_redirect_target", %{})
    view |> form("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> form("#page_form_form") |> render_submit()
    # The block takes the saved rows
    settle(view)
  end

  defp saved_portraits(c) do
    [%{block: block}] = rows(c.page)
    portraits(block)
  end

  defp portraits(block) do
    for row <- Enum.sort_by(block.table_rows, & &1.sequence) do
      vars = Map.new(row.vars, &{&1.key, &1})
      {vars["name"].value, vars["portrait"].image_id}
    end
  end

  test "review immediately after choosing a portrait includes it in the right row", c do
    view = open(c)
    media = portrait(view, 0)
    form = cid_of(view, "#page_form-el")

    queue_events(view, fn push ->
      push.(media, "click", "select_image", %{"id" => to_string(c.image.id)})
      push.(form, "hook", "review_entry", %{})
    end)

    await_selector(view, "#page_form-impact")
    review = Brando.TransformerForms.form_assigns(view, "page_form").impact_review
    [%{block: block}] = review.entry.entry_blocks
    assert portraits(block) == [{"Alice", c.image.id}, {"Bob", nil}]
  end

  test "a reorder carrying stale portraits keeps the choice and the moved input can still clear it", c do
    view = open(c)
    media = portrait(view, 0)
    sort = ~w(entry_block block sort_table_row_ids)
    params = view |> render() |> form_params(block_form(c)) |> put_in(sort, ["1", "0"]) |> Map.put("_target", sort)

    view |> with_target(media) |> render_click("select_image", %{"id" => to_string(c.image.id)})
    settle(view)
    assert shown_rows(view, c) == [{"Alice", to_string(c.image.id)}, {"Bob", ""}]
    view |> element(block_form(c)) |> render_change(params)
    assert shown_rows(view, c) == [{"Bob", ""}, {"Alice", to_string(c.image.id)}]

    Brando.EditSessionEditors.set(view, c.uid, ~w(entry_block block table_rows 1 vars 1 image_id), "")
    save_and_stay(view)
    assert saved_portraits(c) == [{"Bob", nil}, {"Alice", nil}]
  end

  defp shared_editors(c) do
    {a, b} = two_editors(c, true)
    {a, b, share_name(b, c, 0)}
  end

  # Binds the name in a row as shared text; returns what types in front of it, as a page
  # does that hasn't drawn anything since
  defp share_name(b, c, index, answer \\ %{ok: true}) do
    target = with_target(b, cid_of(b, block_form(c)))
    path = name_path(index)
    row = b |> posted_rows(c) |> Enum.at(index)
    rows = for item <- [row, row["vars"]["0"]], do: Map.take(item, ~w(id uid key sync_uid))
    render_hook(target, "shared_text", %{path: path, rows: rows, bind: true})
    assert_reply(b, %{name: name, snapshot: snapshot})
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))

    fn prefix ->
      Yex.Text.insert(Yex.Doc.get_text(doc, name), 0, prefix)
      update = Base.encode64(Yex.encode_state_as_update!(doc))
      render_hook(target, "shared_text", %{path: path, rows: rows, name: name, update: update})
      assert_reply(b, ^answer)
    end
  end

  for {name, change, left} <- [
        {"is dragged", :move, [{"Late Bob", ""}, {"Alice", ""}]},
        {"has one less before it", {:take_out, 0}, [{"Late Bob", ""}]}
      ] do
    test "what is typed in a shared cell is in it when its row #{name} before the page hears", c do
      {a, b} = two_editors(c, true)
      edit = share_name(b, c, 1)
      change(a, c, unquote(change))
      shows(b, c, for({name, _} <- unquote(left), do: String.replace(name, "Late ", "")))
      edit.("Late ")
      for view <- [a, b], do: await(fn -> shown_rows(view, c) == unquote(left) end)
      save_and_stay(b)
      assert saved_portraits(c) == for({name, _} <- unquote(left), do: {name, nil})
    end
  end

  test "what is typed in a shared cell whose row is taken out is in no other", c do
    {a, b} = two_editors(c, true)
    edit = share_name(b, c, 0, %{error: true})
    change(a, c, {:take_out, 0})
    shows(b, c, ["Bob"])
    edit.("Late ")
    save_and_stay(b)
    assert saved_portraits(c) == [{"Bob", nil}]
  end

  defp change(view, c, :move), do: move_rows(view, c, ["1", "0"])
  defp change(view, c, {:take_out, index}), do: remove_row(view, c, index)

  test "removing another editor's just-picked portrait saves the removal", c do
    {a, b, _edit} = shared_editors(c)
    a |> with_target(portrait(a, 0)) |> render_click("select_image", %{"id" => to_string(c.image.id)})
    Brando.EditSessionEditors.await(fn -> shown_rows(b, c) == [{"Alice", to_string(c.image.id)}, {"Bob", ""}] end)

    b |> with_target(portrait(b, 0)) |> render_click("reset_image", %{})
    save_and_stay(b)
    assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}]
  end

  test "a reorder collected before a shared edit saves the newer text on the moved row", c do
    {a, b, edit} = shared_editors(c)
    edit.("First ")
    Brando.EditSessionEditors.await(fn -> shown_rows(a, c) == [{"First Alice", ""}, {"Bob", ""}] end)

    # Build the op from A's rendered values, then delay only its submission.
    [entry] = rows(c.page)
    params = form_params(render(a), block_form(c))["entry_block"]
    before = Page.Blocks.changeset(entry, params, c.current_user.id)
    moved = Page.Blocks.changeset(entry, put_in(params, ~w(block sort_table_row_ids), ["1", "0"]), c.current_user.id)
    {:ok, op} = Ops.field_op(before, moved, c.uid)
    edit.("Late ")
    pid = EditSession.whereis(EditSession.ref_for(c.page))

    :sys.replace_state(a.pid, fn state ->
      EditSession.submit(pid, :blocks, Ops.validation(op), 1)
      state
    end)

    Brando.EditSessionEditors.await(fn -> match?([{"Bob", ""}, _], shown_rows(b, c)) end)
    save_and_stay(b)
    assert saved_portraits(c) == [{"Bob", nil}, {"Late First Alice", nil}]
  end

  test "the first reorder after adding a row preserves a later edit in a persisted cell", c do
    {a, b, edit} = shared_editors(c)
    a |> element("#{block_form(c)} [data-testid=add-table-row]") |> render_click()
    {components, _, _} = :sys.get_state(a.pid).components
    {_, _, assigns, _, _} = Map.fetch!(components, cid_of(a, block_form(c)))
    before = assigns.form.source

    params = form_params(render(a), block_form(c))["entry_block"]

    moved =
      params
      |> put_in(~w(block sort_table_row_ids), ["1", "2", "0"])
      |> put_in(~w(block table_rows 2 vars 0 value), "Carol")

    changeset = Page.Blocks.changeset(before.data, moved, c.current_user.id)
    {:ok, op} = Ops.field_op(before, changeset, c.uid, nil, ~w(entry_block block sort_table_row_ids))
    assert {:set_fields, _, changes, :validate} = Ops.validation(op)
    assert {_, {:list, _, _}} = List.keyfind(changes, ~w(block table_rows), 0)
    edit.("Late ")
    pid = EditSession.whereis(EditSession.ref_for(c.page))

    :sys.replace_state(a.pid, fn state ->
      EditSession.submit(pid, :blocks, Ops.validation(op), 2)
      state
    end)

    Brando.EditSessionEditors.await(fn -> match?([{"Bob", ""}, {"Carol", ""}, _], shown_rows(b, c)) end)
    save_and_stay(b)
    assert saved_portraits(c) == [{"Bob", nil}, {"Carol", nil}, {"Late Alice", nil}]
    assert shown_rows(b, c) == [{"Bob", ""}, {"Carol", ""}, {"Late Alice", ""}]
  end

  for {[yjs?, editor], more?} <- combinations([[false, true], [:own, :peer]]) do
    @tag every_combination: more?
    test "a portrait in an unsaved row is reviewed at once and saved with it (shared text #{yjs?}, #{editor})", c do
      {a, b} = two_editors(c, unquote(yjs?))
      # two rows holding the same values
      add_row(a, c, 2, "Carol")
      add_row(a, c, 3, "Carol")
      shows(b, c, ~w(Alice Bob Carol Carol))
      keys = row_keys(a)
      assert row_keys(b) == keys

      {view, other} = if unquote(editor) == :own, do: {a, b}, else: {b, a}
      media = portrait(view, 3)
      form = cid_of(view, "#page_form-el")
      expected = [{"Alice", nil}, {"Bob", nil}, {"Carol", nil}, {"Carol", c.image.id}]

      queue_events(view, fn push ->
        push.(media, "click", "select_image", %{"id" => to_string(c.image.id)})
        push.(form, "hook", "review_entry", %{})
      end)

      await_selector(view, "#page_form-impact")
      review = Brando.TransformerForms.form_assigns(view, "page_form").impact_review
      [%{block: block}] = review.entry.entry_blocks
      assert portraits(block) == expected

      save_and_stay(view)
      assert saved_portraits(c) == expected

      image_id = to_string(c.image.id)
      shown = [{"Alice", ""}, {"Bob", ""}, {"Carol", ""}, {"Carol", image_id}]

      for view <- [view, other, open(c)] do
        await(fn -> shown_rows(view, c) == shown end)
        assert row_keys(view) == keys
      end

      # and removed by the other one
      other |> with_target(portrait(other, 3)) |> render_click("reset_image", %{})
      save_and_stay(other)
      assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}, {"Carol", nil}, {"Carol", nil}]
    end
  end

  test "text shared in a colleague's unsaved row stays the row's through its first save", c do
    {a, b} = two_editors(c, true)
    add_row(a, c, 2, "Carol")
    shows(b, c, ~w(Alice Bob Carol))
    type = share_name(b, c, 2)
    type.("First ")
    shows(a, c, ["Alice", "Bob", "First Carol"])

    save_and_stay(a)
    await(fn -> match?([_, _, %{"id" => id}] when id != "", posted_rows(b, c)) end)
    type.("Late ")
    shows(a, c, ["Alice", "Bob", "Late First Carol"])
    save_and_stay(b)
    assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}, {"Late First Carol", nil}]
  end

  test "an upload into a colleague's unsaved row finds it after a move and the first save", c do
    {a, b} = two_editors(c)
    add_row(a, c, 2, "Carol")
    shows(b, c, ~w(Alice Bob Carol))
    [_, _, carol] = row_keys(b)

    move_rows(a, c, ~w(2 0 1))
    save_and_stay(a)
    await(fn -> match?([%{"id" => id} | _] when id != "", posted_rows(b, c)) end)
    assert hd(row_keys(b)) == carol

    deliver(b, c, carol)
    play_validate(b, c)
    assert shown_rows(b, c) == [{"Carol", to_string(c.image.id)}, {"Alice", ""}, {"Bob", ""}]
    save_and_stay(b)
    assert saved_portraits(c) == [{"Carol", c.image.id}, {"Alice", nil}, {"Bob", nil}]
  end

  test "a picker opened in a colleague's unsaved row finds it after a move and the first save", c do
    {a, b} = two_editors(c)
    add_row(a, c, 2, "Carol")
    shows(b, c, ~w(Alice Bob Carol))
    # the picker sends its choice to the field it was opened for
    opened = portrait(b, 2)

    move_rows(a, c, ~w(2 0 1))
    save_and_stay(a)
    await(fn -> match?([%{"id" => id} | _] when id != "", posted_rows(b, c)) end)

    pick(b, c, opened)
    save_and_stay(b)
    assert saved_portraits(c) == [{"Carol", c.image.id}, {"Alice", nil}, {"Bob", nil}]
  end

  test "an upload and a pick for an unsaved row a colleague removed go to no row", c do
    {a, b} = two_editors(c)
    add_row(a, c, 2, "Carol")
    add_row(a, c, 3, "Carol")
    shows(b, c, ~w(Alice Bob Carol Carol))
    [_, _, carol, _] = row_keys(b)
    opened = portrait(b, 2)

    remove_row(a, c, 2)
    shows(b, c, ~w(Alice Bob Carol))
    deliver(b, c, carol)
    assert_push_event(b, "b:toast", %{level: :error})
    queue_events(b, & &1.(opened, "click", "select_image", %{"id" => to_string(c.image.id)}))
    refute_push_event(b, "b:validate", %{})

    save_and_stay(b)
    assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}, {"Carol", nil}]
  end

  for yjs? <- [false, true] do
    test "typing in a row that crosses its removal does not bring it back (shared text #{yjs?})", c do
      {a, b} = two_editors(c, unquote(yjs?))
      add_row(a, c, 2, "Carol")
      shows(b, c, ~w(Alice Bob Carol))

      typed = posted(b, c, name_path(2), "Carla")
      remove_row(a, c, 2)
      shows(b, c, ~w(Alice Bob))
      send_posted(b, c, typed)
      shows(b, c, ~w(Alice Bob))

      # the same for a saved row, whose removal is saved meanwhile
      typed = posted(b, c, name_path(1), "Bobby")
      remove_row(a, c, 1)
      save_and_stay(a)
      shows(b, c, ~w(Alice))
      send_posted(b, c, typed)
      shows(b, c, ~w(Alice))

      save_and_stay(b)
      assert saved_portraits(c) == [{"Alice", nil}]
    end
  end

  test "a change on its way when its editor removes a row does not bring the row back", c do
    view = open(c)
    add_row(view, c, 2, "Carol")
    typed = posted(view, c, name_path(0), "Alicia")
    remove_row(view, c, 2)
    send_posted(view, c, typed)
    shows(view, c, ~w(Alicia Bob))
    save_and_stay(view)
    assert saved_portraits(c) == [{"Alicia", nil}, {"Bob", nil}]
  end

  test "typing in a row that crosses a colleague adding one keeps the new row", c do
    {a, b} = two_editors(c)
    typed = posted(b, c, name_path(0), "Alicia")
    add_row(a, c, 2, "Carol")
    shows(b, c, ~w(Alice Bob Carol))

    send_posted(b, c, typed)
    for view <- [a, b], do: shows(view, c, ~w(Alicia Bob Carol))
    save_and_stay(b)
    assert saved_portraits(c) == [{"Alicia", nil}, {"Bob", nil}, {"Carol", nil}]
  end

  test "an unsaved row is the same one after the session is replaced", c do
    {a, b} = two_editors(c)
    add_row(a, c, 2, "Carol")
    shows(b, c, ~w(Alice Bob Carol))
    keys = row_keys(a)

    kill_session(c.page)
    for view <- [a, b], do: await_joined(view, c.page)
    pick(b, c, portrait(b, 2))
    await(fn -> List.last(shown_rows(a, c)) == {"Carol", to_string(c.image.id)} end)
    for view <- [a, b], do: assert(row_keys(view) == keys)

    save_and_stay(a)
    assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}, {"Carol", c.image.id}]
  end

  # Whoever is back last has not seen what the other did
  for {first, left} <- [remover: ~w(Alice Bob), typist: ~w(Alice Bob Carla)] do
    test "a row removed and typed in as the session died is as the #{first}, who comes back first, has it", c do
      {a, b} = two_editors(c)
      add_row(a, c, 2, "Carol")
      shows(b, c, ~w(Alice Bob Carol))

      hold_session(c.page)
      remove_row(a, c, 2)
      set(b, c.uid, name_path(2), "Carla")
      {first, second} = if unquote(first) == :remover, do: {a, b}, else: {b, a}
      hold(second)
      kill_session(c.page)
      await_joined(first, c.page)
      release(second)
      await_joined(second, c.page)

      for view <- [a, b], do: shows(view, c, unquote(left))
      if unquote(first) == :remover, do: await(fn -> has_element?(b, "[data-testid=typed-over]") end)
      save_and_stay(b)
      assert saved_portraits(c) == for(name <- unquote(left), do: {name, nil})
    end
  end

  for yjs? <- [false, true] do
    test "typing in a row that crosses a colleague moving it keeps the new order (shared text #{yjs?})", c do
      {a, b} = two_editors(c, unquote(yjs?))
      typed = posted(b, c, name_path(0), "Alicia")
      move_rows(a, c, ~w(1 0))
      shows(b, c, ~w(Bob Alice))

      send_posted(b, c, typed)
      for view <- [a, b], do: shows(view, c, ~w(Bob Alicia))
      save_and_stay(b)
      assert saved_portraits(c) == [{"Bob", nil}, {"Alicia", nil}]
    end
  end

  test "clearing a cell in a row that crosses a colleague moving it clears that row's", c do
    {a, b} = two_editors(c)
    pick(a, c, portrait(a, 0))
    await(fn -> shown_rows(b, c) == [{"Alice", to_string(c.image.id)}, {"Bob", ""}] end)

    cleared = posted(b, c, ~w(entry_block block table_rows 0 vars 1 image_id), "")
    move_rows(a, c, ~w(1 0))
    shows(b, c, ~w(Bob Alice))
    send_posted(b, c, cleared)
    for view <- [a, b], do: await(fn -> shown_rows(view, c) == [{"Bob", ""}, {"Alice", ""}] end)
  end

  # LiveView sends a reconnected form as the browser still has it, to a form
  # that shows what the entry's session has, or the saved entry when that is gone
  describe "a page that is back" do
    # The page as it was when its connection was lost, its work stored
    defp leave(view) do
      html = render(view)
      flush_all()
      kill_live(view)
      html
    end

    defp come_back(c, html, typed \\ []) do
      view = open(c)
      page_returns(view, html, "page_form", typed)
      view
    end

    # With no editor left the session may have stopped by itself
    defp restart(c, views) do
      Enum.each(views, &kill_live/1)

      if pid = EditSession.whereis(EditSession.ref_for(c.page)) do
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}
      end
    end

    test "after a restart keeps a removal and a move that were not saved", c do
      view = open(c)
      add_row(view, c, 2, "Carol")
      save_and_stay(view)
      remove_row(view, c, 0)
      move_rows(view, c, ~w(1 0))
      shows(view, c, ~w(Carol Bob))

      html = leave(view)
      restart(c, [])
      view = come_back(c, html)
      shows(view, c, ~w(Carol Bob))
      save_and_stay(view)
      assert saved_portraits(c) == [{"Carol", nil}, {"Bob", nil}]
    end

    for restart? <- [false, true] do
      test "takes out and moves the rows its editor did while offline (restart #{restart?})", c do
        {a, b} = two_editors(c)
        add_row(a, c, 2, "Carol")
        add_row(a, c, 3, "Dan")
        shows(b, c, ~w(Alice Bob Carol Dan))
        html = leave(a)
        drawn = html |> Floki.parse_document!() |> Floki.attribute("[data-table-row-key]", "data-table-row-key")

        list = fn change, positions ->
          name = "entry_block[block][#{change}_table_row_ids][]"
          typed_input(name, positions, in: {c.uid, "blocks"}, list: {"table_rows", %{drawn: drawn}})
        end

        # what the page did, one after the other
        typed = [list.("drop", ["1"]), list.("sort", ~w(3 0 1 2)), list.("drop", ["2"])]
        set(b, c.uid, name_path(0), "Alicia")
        add_row(b, c, 4, "Eve")
        if unquote(restart?), do: restart(c, [b])

        # Eve stays after Dan, where she was put
        left = if unquote(restart?), do: ~w(Dan Alice), else: ~w(Dan Eve Alicia)
        a = come_back(c, html, typed)
        shows(a, c, left)
        # and once more, when the page did not hear that it was taken
        hand_typing(a, "page_form", typed)
        settle(a)
        save_and_stay(a)
        assert Enum.map(saved_portraits(c), &elem(&1, 0)) == left
      end
    end

    test "keeps a row that a colleague has typed in since, until its editor has seen that", c do
      {a, b} = two_editors(c)
      add_row(a, c, 2, "Carol")
      shows(b, c, ~w(Alice Bob Carol))
      html = leave(a)
      drawn = html |> Floki.parse_document!() |> Floki.attribute("[data-table-row-key]", "data-table-row-key")

      typed =
        for {index, name} <- [{"0", "Alice"}, {"1", "Bob"}] do
          held = typed_in_block(html, c.uid, "blocks", name_path(index), name, was: name)

          "entry_block[block][drop_table_row_ids][]"
          |> typed_input([index], in: {c.uid, "blocks"}, list: {"table_rows", %{drawn: drawn}})
          |> Map.put("holds", [Map.take(held, ~w(name rows was))])
        end

      set(b, c.uid, name_path(1), "Bobby")
      a = come_back(c, html, typed)
      for view <- [a, b], do: shows(view, c, ~w(Bobby Carol))
      await(fn -> has_element?(a, "[data-testid=typed-over] h2", "while you were away") end)
      a |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
      for view <- [a, b], do: shows(view, c, ~w(Carol))
    end

    test "takes out a row whose last typing the page never heard of, once a colleague has saved it", c do
      {a, b} = two_editors(c)
      shows(b, c, ~w(Alice Bob))
      page = Ecto.UUID.generate()
      set(a, c.uid, name_path(1), "Bobby", page <> ":1")
      shows(b, c, ~w(Alice Bobby))
      html = leave(a)
      drawn = html |> Floki.parse_document!() |> Floki.attribute("[data-table-row-key]", "data-table-row-key")
      sent = [{page <> ":1", "Bobby"}]
      held = typed_in_block(html, c.uid, "blocks", name_path(1), "Bobby", was: "Bob", pushed: sent)

      out =
        "entry_block[block][drop_table_row_ids][]"
        |> typed_input(["1"], in: {c.uid, "blocks"}, list: {"table_rows", %{drawn: drawn}})
        |> Map.put("holds", [Map.take(held, ~w(name rows was pushed))])

      save_and_stay(b)
      a = come_back(c, html, [out])
      for view <- [a, b], do: shows(view, c, ~w(Alice))
      refute has_element?(a, "[data-testid=typed-over]")
    end

    test "takes out a row that a colleague has saved and moved since, as nobody has typed in it", c do
      {a, b} = two_editors(c)
      add_row(a, c, 2, "Carol")
      shows(b, c, ~w(Alice Bob Carol))
      html = leave(a)
      drawn = html |> Floki.parse_document!() |> Floki.attribute("[data-table-row-key]", "data-table-row-key")

      # Its hidden inputs too: the save gives it an ID
      holds =
        for {name, was} <- [{["id"], ""}, {["sequence"], "2"}, {["vars", "0", "value"], "Carol"}] do
          path = ~w(entry_block block table_rows 2) ++ name
          html |> typed_in_block(c.uid, "blocks", path, was, was: was) |> Map.take(~w(name rows was))
        end

      out =
        "entry_block[block][drop_table_row_ids][]"
        |> typed_input(["2"], in: {c.uid, "blocks"}, list: {"table_rows", %{drawn: drawn}})
        |> Map.put("holds", holds)

      move_rows(b, c, ~w(2 0 1))
      save_and_stay(b)
      a = come_back(c, html, [out])
      for view <- [a, b], do: shows(view, c, ~w(Alice Bob))
      refute has_element?(a, "[data-testid=typed-over]")
    end

    test "after a restart keeps what a colleague saved meanwhile", c do
      {a, b} = two_editors(c)
      set(a, c.uid, name_path(0), "Alicia")
      shows(b, c, ~w(Alicia Bob))
      html = leave(a)

      add_row(b, c, 2, "Carol")
      move_rows(b, c, ~w(1 0 2))
      save_and_stay(b)
      restart(c, [b])

      a = come_back(c, html)
      shows(a, c, ~w(Bob Alicia Carol))
      save_and_stay(a)
      assert saved_portraits(c) == [{"Bob", nil}, {"Alicia", nil}, {"Carol", nil}]
    end

    for restart? <- [false, true] do
      test "with its table emptied keeps the row a colleague saved meanwhile (restart #{restart?})", c do
        {a, b} = two_editors(c)
        remove_row(a, c, 1)
        remove_row(a, c, 0)
        shows(b, c, [])
        html = leave(a)

        add_row(b, c, 0, "Carol")
        save_and_stay(b)

        if unquote(restart?), do: restart(c, [b])

        a = come_back(c, html)
        shows(a, c, ~w(Carol))
        save_and_stay(a)
        assert saved_portraits(c) == [{"Carol", nil}]
      end

      test "with a row a colleague deleted and saved leaves it out (restart #{restart?})", c do
        {a, b} = two_editors(c)
        html = leave(a)
        typed = [typed_in_block(html, c.uid, "blocks", name_path(0), "Alicia")]
        remove_row(b, c, 1)
        remove_row(b, c, 0)
        save_and_stay(b)
        assert saved_portraits(c) == []

        if unquote(restart?), do: restart(c, [b])

        a = come_back(c, html, typed)
        shows(a, c, [])
        save_and_stay(a)
        assert saved_portraits(c) == []
      end
    end

    # Its form still has the row, which only it had unsaved
    test "after a restart leaves out its new row that a colleague saved and then deleted", c do
      {a, b} = two_editors(c)
      add_row(a, c, 2, "Carol")
      shows(b, c, ~w(Alice Bob Carol))
      html = leave(a)
      typed = [typed_in_block(html, c.uid, "blocks", name_path(2), "Caroline")]

      save_and_stay(b)
      remove_row(b, c, 2)
      save_and_stay(b)
      assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}]
      restart(c, [b])

      a = come_back(c, html, typed)
      shows(a, c, ~w(Alice Bob))
      save_and_stay(a)
      assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}]
    end

    test "leaves a row a colleague brought back where it is", c do
      {a, b} = two_editors(c)
      {:ok, _} = Brando.Revisions.create_revision(entry(c), c.current_user)
      remove_row(a, c, 1)
      shows(b, c, ~w(Alice))
      html = leave(a)

      save_and_stay(b)
      {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, c.page.id, 0, c.current_user)
      shows(b, c, ~w(Alice Bob))

      a = come_back(c, html)
      for view <- [a, b], do: shows(view, c, ~w(Alice Bob))
      save_and_stay(a)
      assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}]
    end
  end

  defp entry(c), do: Page |> Repo.get!(c.page.id) |> Repo.preload(Brando.Blueprint.preloads_for(Page))

  test "a deleted row comes back with the revision that has it, and can be edited", c do
    {:ok, _} = Brando.Revisions.create_revision(entry(c), c.current_user)
    view = open(c)
    remove_row(view, c, 1)
    save_and_stay(view)
    assert saved_portraits(c) == [{"Alice", nil}]

    view = open_revision(view, 0)
    shows(view, c, ~w(Alice Bob))
    set(view, c.uid, name_path(1), "Bobby")
    shows(view, c, ~w(Alice Bobby))
    save_and_stay(view)
    assert saved_portraits(c) == [{"Alice", nil}, {"Bobby", nil}]
  end

  # Bob comes back as a new database row with the name the removed one had
  test "a row a revision brought back survives the next change to the rows", c do
    {a, b} = two_editors(c)
    {:ok, _} = Brando.Revisions.create_revision(entry(c), c.current_user)
    remove_row(a, c, 1)
    save_and_stay(a)
    shows(b, c, ~w(Alice))
    set(b, c.uid, name_path(0), "Alicia")
    shows(a, c, ~w(Alicia))

    {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, c.page.id, 0, c.current_user)
    for view <- [a, b], do: shows(view, c, ~w(Alicia Bob))
    add_row(a, c, 2, "Carol")
    for view <- [a, b], do: shows(view, c, ~w(Alicia Bob Carol))
    save_and_stay(b)
    assert saved_portraits(c) == [{"Alicia", nil}, {"Bob", nil}, {"Carol", nil}]
  end

  test "typing in a row that crosses a revision bringing it back leaves the row whole", c do
    {a, b} = two_editors(c)
    {:ok, _} = Brando.Revisions.create_revision(entry(c), c.current_user)
    typed = posted(b, c, name_path(1), "Bobby")
    remove_row(a, c, 1)
    save_and_stay(a)
    {:ok, _} = Brando.Revisions.set_entry_to_revision(Page, c.page.id, 0, c.current_user)
    for view <- [a, b], do: shows(view, c, ~w(Alice Bob))

    send_posted(b, c, typed)
    for view <- [a, b], do: shows(view, c, ~w(Alice Bob))
    save_and_stay(b)
    assert saved_portraits(c) == [{"Alice", nil}, {"Bob", nil}]
  end

  for {[first, row], more?} <- combinations([[:typist, :picker], [:new, :saved]]) do
    @tag every_combination: more?
    test "a name, a move and a portrait set as the session died are all kept (#{row} row, #{first} back first)", c do
      {a, b} = two_editors(c)
      {index, others} = if unquote(row) == :new, do: {2, ~w(0 1)}, else: {0, ~w(1)}

      if unquote(row) == :new do
        add_row(a, c, 2, "Carol")
        shows(b, c, ~w(Alice Bob Carol))
      end

      hold_session(c.page)
      set(a, c.uid, name_path(index), "Renamed")
      move_rows(a, c, if(index == 0, do: others ++ ["0"], else: ["2" | others]))
      pick(b, c, portrait(b, index))
      {first, second} = if unquote(first) == :typist, do: {a, b}, else: {b, a}
      hold(second)
      kill_session(c.page)
      await_joined(first, c.page)
      release(second)
      await_joined(second, c.page)

      renamed = {"Renamed", c.image.id}
      expected = if index == 0, do: [{"Bob", nil}, renamed], else: [renamed, {"Alice", nil}, {"Bob", nil}]
      shown = for {name, id} <- expected, do: {name, to_string(id)}
      for view <- [a, b], do: await(fn -> shown_rows(view, c) == shown end)
      save_and_stay(b)
      assert saved_portraits(c) == expected
    end
  end

  for {[row, since], more?} <- combinations([[:new, :saved], [:unsaved, :saved]]) do
    @tag every_combination: more?
    test "a name changed since the session died stays as it is when the other editor is late (#{row} row, #{since})", c do
      {a, b} = two_editors(c)
      add_row(a, c, 2, "Carol")
      if unquote(row) == :saved, do: save_and_stay(a)
      shows(b, c, ~w(Alice Bob Carol))
      set(a, c.uid, name_path(2), "Caroline")
      set(b, c.uid, name_path(0), "Alicia")
      pick(b, c, portrait(b, 2))
      for view <- [a, b], do: shows(view, c, ~w(Alicia Bob Caroline))

      hold(b)
      kill_session(c.page)
      await_joined(a, c.page)
      set(a, c.uid, name_path(2), "Carolina")
      if unquote(since) == :saved, do: save_and_stay(a)
      release(b)
      await_joined(b, c.page)

      for view <- [a, b], do: shows(view, c, ~w(Alicia Bob Carolina))
      save_and_stay(b)
      assert saved_portraits(c) == [{"Alicia", nil}, {"Bob", nil}, {"Carolina", c.image.id}]
    end
  end

  # B comes back with the rows from before a save it never heard of. What was
  # typed is handled before the rows it reads again are in its form.
  test "typing that crosses the return to a new session keeps a row saved meanwhile", c do
    {a, b} = two_editors(c)
    typed = b |> posted(c, name_path(0), "Alicia") |> Plug.Conn.Query.encode()
    form = cid_of(b, block_form(c))
    hold(b)
    kill_session(c.page)
    await_joined(a, c.page)
    add_row(a, c, 2, "Carol")
    save_and_stay(a)
    settle(a)
    kill_session(c.page)
    await_joined(a, c.page)

    # lets B go on, with this last in what it was sent
    queue_events(b, & &1.(form, "form", "validate_block", typed))
    for view <- [a, b], do: shows(view, c, ~w(Alicia Bob Carol))
    save_and_stay(b)
    assert saved_portraits(c) == [{"Alicia", nil}, {"Bob", nil}, {"Carol", nil}]
  end

  test "a row stored without a sync uid has one of its id, also once it is saved", c do
    Repo.update_all(Brando.Content.TableRow, set: [sync_uid: nil])
    view = open(c)
    assert [alice = "row-r" <> _, "row-r" <> _] = keys = row_keys(view)

    set(view, c.uid, name_path(0), "Alicia")
    set(view, c.uid, name_path(1), "Bobby")
    save_and_stay(view)
    assert row_keys(view) == keys
    deliver(view, c, alice)
    play_validate(view, c)
    save_and_stay(view)
    assert saved_portraits(c) == [{"Alicia", c.image.id}, {"Bobby", nil}]
  end

  test "an upload whose row was removed goes to no row, and the editor is told", c do
    view = open(c)
    [alice, _bob] = row_keys(view)
    remove_row(view, c, 0)
    assert shown_rows(view, c) == [{"Bob", ""}]
    assert has_element?(view, ".subform-table-count", "1 row")

    deliver(view, c, alice)
    assert_push_event(view, "b:toast", %{level: :error})
    refute_push_event(view, "b:validate", %{})
    assert shown_rows(view, c) == [{"Bob", ""}]
  end

  test "an upload into a new row goes to that row after a save", c do
    view = open(c)
    view |> element("#{block_form(c)} [data-testid=add-table-row]") |> render_click()
    [_alice, _bob, new_row] = keys = row_keys(view)

    save_and_stay(view)
    assert row_keys(view) == keys

    deliver(view, c, new_row)
    image_id = to_string(c.image.id)
    assert [{"Alice", ""}, {"Bob", ""}, {_, ^image_id}] = shown_rows(view, c)
    play_validate(view, c)

    save_and_stay(view)
    assert [{"Alice", nil}, {"Bob", nil}, {_, id}] = saved_portraits(c)
    assert id == c.image.id
  end
end

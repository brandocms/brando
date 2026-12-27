defmodule BrandoAdmin.TableRowUploadTest do
  # An upload into a variable of a block's table row names the row by its key
  # (#3899): it goes to no row when its row was removed while it uploaded, and
  # to its row when a save gave the new row an id meanwhile. These were
  # browser tests in e2e/playwright/tests/projects/row-upload-reorder.spec.js,
  # which keeps the key the browser takes when the file is picked, by
  # reordering the rows during an upload. Subform rows: subform_relation_test.exs.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [rows: 1]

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
    block = view |> render() |> form_params(block_form(c)) |> get_in(["entry_block", "block"])

    for index <- block["sort_table_row_ids"] || [] do
      %{"0" => %{"value" => name}, "1" => %{"image_id" => image_id}} = block["table_rows"][index]["vars"]
      {name, image_id}
    end
  end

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
    render(view)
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
    media = cid_of(view, ~s(.media-field--line[id*="table_rows_0_vars_1"]))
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
    media = cid_of(view, ~s(.media-field--line[id*="table_rows_0_vars_1"]))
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
    Brando.Test.Support.put_test_env(:collaborative_text, true)
    a = open(c)
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    b = open(%{c | conn: log_in_user(Phoenix.ConnTest.build_conn(), other)})
    target = with_target(b, cid_of(b, block_form(c)))
    path = ~w(entry_block block table_rows 0 vars 0 value)
    render_hook(target, "shared_text", %{path: path, bind: true})
    assert_reply(b, %{name: name, snapshot: snapshot})
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))

    edit = fn prefix ->
      Yex.Text.insert(Yex.Doc.get_text(doc, name), 0, prefix)
      update = Base.encode64(Yex.encode_state_as_update!(doc))
      render_hook(target, "shared_text", %{path: path, name: name, update: update})
      assert_reply(b, %{ok: true})
    end

    {a, b, edit}
  end

  test "removing another editor's just-picked portrait saves the removal", c do
    {a, b, _edit} = shared_editors(c)
    cell = ~s(.media-field--line[id*="table_rows_0_vars_1"])
    a |> with_target(cid_of(a, cell)) |> render_click("select_image", %{"id" => to_string(c.image.id)})
    Brando.EditSessionEditors.await(fn -> shown_rows(b, c) == [{"Alice", to_string(c.image.id)}, {"Bob", ""}] end)

    b |> with_target(cid_of(b, cell)) |> render_click("reset_image", %{})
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
    [_, _, "new-" <> _ = key] = row_keys(a)
    {components, _, _} = :sys.get_state(a.pid).components
    {_, _, assigns, _, _} = Map.fetch!(components, cid_of(a, block_form(c)))
    before = assigns.form.source
    row = before |> Ecto.Changeset.get_assoc(:block) |> Ecto.Changeset.get_assoc(:table_rows) |> List.last()
    assert row.params["_key"] == key
    assert is_nil(Ecto.Changeset.apply_changes(row).sync_uid)

    params = form_params(render(a), block_form(c))["entry_block"]

    moved =
      params
      |> put_in(~w(block sort_table_row_ids), ["1", "2", "0"])
      |> put_in(~w(block table_rows 2 vars 0 value), "Carol")

    changeset = Page.Blocks.changeset(before.data, moved, c.current_user.id)
    {:ok, op} = Ops.field_op(before, changeset, c.uid, nil, ~w(entry_block block sort_table_row_ids))
    assert {:set_fields, _, changes, :validate} = Ops.validation(op)
    assert {_, list} = List.keyfind(changes, ~w(block table_rows), 0)
    assert is_list(list)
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

  test "an upload whose row was removed goes to no row, and the editor is told", c do
    view = open(c)
    [alice, _bob] = row_keys(view)

    # The row's remove button
    params =
      view
      |> render()
      |> form_params(block_form(c))
      |> put_in(["entry_block", "block", "drop_table_row_ids"], ["0"])
      |> Map.put("_target", ["entry_block", "block", "drop_table_row_ids"])

    view |> element(block_form(c)) |> render_change(params)
    assert shown_rows(view, c) == [{"Bob", ""}]

    deliver(view, c, alice)
    assert_push_event(view, "b:toast", %{level: :error})
    refute_push_event(view, "b:validate", %{})
    assert shown_rows(view, c) == [{"Bob", ""}]
  end

  test "an upload into a new row goes to that row after a save", c do
    view = open(c)
    view |> element("#{block_form(c)} [data-testid=add-table-row]") |> render_click()
    [_alice, _bob, "new-" <> _ = new_row] = row_keys(view)

    save_and_stay(view)
    assert [_, _, "id-" <> _] = row_keys(view)

    deliver(view, c, new_row)
    image_id = to_string(c.image.id)
    assert [{"Alice", ""}, {"Bob", ""}, {_, ^image_id}] = shown_rows(view, c)
    play_validate(view, c)

    save_and_stay(view)
    assert [{"Alice", nil}, {"Bob", nil}, {_, id}] = saved_portraits(c)
    assert id == c.image.id
  end
end

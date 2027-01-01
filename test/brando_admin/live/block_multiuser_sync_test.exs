defmodule BrandoAdmin.BlockMultiuserSyncTest do
  # Two editors in one entry: what one does in the blocks reaches the other,
  # and the other's save keeps it. Presence, field locks and TipTap, which
  # renders a rich text from its input, are the browser's
  # (block-multiuser-sync.spec.js).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors

  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures

  defmodule Datasources do
    use Brando.Blueprint,
      application: "BrandoIntegration",
      domain: "Tests",
      schema: "MultiuserDatasource",
      singular: "multiuser_datasource",
      plural: "multiuser_datasources",
      gettext_module: Brando.Gettext

    datasources do
      datasource :pages do
        type :selection
        meta :note, :text, label: "Note"
        list fn _, language, _ -> Brando.Content.list_identifiers([Brando.Pages.Page], %{language: language}) end
        get fn identifiers -> {:ok, Enum.map(identifiers, &Brando.Repo.get!(Brando.Pages.Page, &1.entry_id))} end
      end
    end
  end

  setup %{current_user: user} do
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    {:ok, other_conn: log_in_user(Phoenix.ConnTest.build_conn(), other), user: user}
  end

  # The create form becomes the entry's form by a patch, not a reload: the
  # edit session has to start there
  test "an entry saved and kept open from its create form shares its blocks", c do
    header = header(c.user)
    a = create(c.conn)
    first = insert(a, header)
    type(a, first, "Alpha")
    second = insert(a, header)
    type(a, second, "Beta")

    token = collect(a)
    type(a, second, "Beta edited during the first save")
    page = finish_create(a, token)
    assert Enum.map(rows(page), &hd(&1.block.refs).data.data.text) == ["Alpha", "Beta"]

    b = open(c.other_conn, page)
    assert shown_text(b, first) == "Alpha"
    assert shown_text(b, second) == "Beta edited during the first save"

    type(a, first, "Alpha edited by A")
    await(fn -> shown_text(b, first) == "Alpha edited by A" end)

    # B saves without having touched anything
    save(b)

    assert Enum.map(rows(page), &hd(&1.block.refs).data.data.text) == [
             "Alpha edited by A",
             "Beta edited during the first save"
           ]
  end

  test "undoing a deletion during the first save keeps edits to the restored rows", c do
    header = header(c.user)
    a = create(c.conn)

    # Undo places the block by its key among its neighbours. The keys the
    # create form gave them differ from the ones a fresh load assigns.
    order = for _ <- 1..3, do: insert(a, header)
    [_, uid, _] = order
    type(a, uid, "Beta")

    token = collect(a)
    delete_block(a, uid)
    a |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
    await_selector(a, "#entry_block_form-#{uid}")
    type(a, uid, "Beta edited during the first save")
    assert shown_text(a, uid) == "Beta edited during the first save"
    added = insert(a, header)

    page = finish_create(a, token)
    assert [_, original, _] = rows(page)
    assert original.block.uid == uid
    assert [ref] = original.block.refs
    assert ref.data.data.text == "Beta"

    session = EditSession.whereis(EditSession.ref_for(page))
    assert {:ok, %{state: state}} = EditSession.fetch(session, :blocks)
    assert state.statuses[uid] == :persisted
    assert state.db_ids[uid] == {original.id, original.block.id}
    assert state.statuses[added] == :inserted

    b = open(c.other_conn, page)
    assert root_uids(b) == order ++ [added]
    assert shown_text(b, uid) == "Beta edited during the first save"
    save(b)

    persisted = rows(page)
    assert Enum.map(persisted, & &1.block.uid) == order ++ [added]
    [_, saved, _, _] = persisted
    assert {saved.id, saved.block.id} == {original.id, original.block.id}
    assert [saved_ref] = saved.block.refs
    assert {saved_ref.id, saved_ref.uid} == {ref.id, ref.uid}
    assert saved_ref.data.data.text == "Beta edited during the first save"
  end

  test "undo during the first save keeps the new table row's identity across a peer's save", c do
    a = create(c.conn)
    uid = insert(a, table(c.user))
    add_row(a, uid)
    set(a, uid, name_path(0), "Alba")

    token = collect(a)
    delete_block(a, uid)
    a |> element("[data-testid=block-bin] .block-bin-undo") |> render_click()
    await_selector(a, "#entry_block_form-#{uid}")
    page = finish_create(a, token)
    assert [%{block: %{table_rows: [original]}}] = rows(page)
    assert original.sync_uid
    assert [%{value: "Alba"}] = original.vars

    b = open(c.other_conn, page)
    save(b)

    assert [%{block: %{table_rows: [saved]}}] = rows(page)
    assert {saved.id, saved.sync_uid} == {original.id, original.sync_uid}
    assert [%{value: "Alba"}] = saved.vars
    assert hd(saved.vars).id == hd(original.vars).id
  end

  test "a new table row edited and moved during the first save is the one that save wrote", c do
    a = create(c.conn)
    uid = insert(a, table(c.user))

    # the rows hold the same value until the save has read them
    for n <- 0..1 do
      add_row(a, uid)
      set(a, uid, name_path(n), "Alba")
    end

    keys = row_keys(a, uid)
    token = collect(a)
    set(a, uid, name_path(1), "Beta")
    set(a, uid, ~w(entry_block block sort_table_row_ids), ["1", "0"])
    page = finish_create(a, token)
    assert [alba, beta] = saved_rows(page)
    assert [{"Alba", _}, {"Alba", _}] = [names(alba), names(beta)]

    b = open(c.other_conn, page)
    assert row_keys(b, uid) == Enum.reverse(keys)
    save(b)

    assert [saved_beta, saved_alba] = saved_rows(page)
    assert names(saved_beta) == {"Beta", elem(names(beta), 1)}
    assert names(saved_alba) == names(alba)
    assert {saved_beta.id, saved_beta.sync_uid} == {beta.id, beta.sync_uid}
    assert {saved_alba.id, saved_alba.sync_uid} == {alba.id, alba.sync_uid}
  end

  # The browser sent the typing before it heard that the entry was saved: the
  # form has the saved rows by then, and the inputs still name them as new
  test "typing sent while the first save writes is saved in the rows it wrote", c do
    a = create(c.conn)
    text = insert(a, header(c.user))
    type(a, text, "Alpha")
    uid = insert(a, table(c.user))

    for {name, n} <- Enum.with_index(~w(Alba Beta)) do
      add_row(a, uid)
      set(a, uid, name_path(n), name)
    end

    token = collect(a)
    html = render(a)
    save = html |> form_params("#page_form_form") |> put_in(["page", "status"], "draft") |> Plug.Conn.Query.encode()

    typed =
      for {uid, path, value} <- [{uid, name_path(0), "Albany"}, {text, text_path(), "Alphabet"}] do
        params = html |> form_params("#entry_block_form-#{uid}") |> put_in(path, value) |> Map.put("_target", path)
        {cid_of(a, "#entry_block_form-#{uid}"), Plug.Conn.Query.encode(params)}
      end

    form = cid_of(a, "#page_form-el")

    queue_events(a, fn push ->
      push.(form, "hook", "save_form", %{"token" => token, "form" => save})
      for {cid, params} <- typed, do: push.(cid, "form", "validate_block", params)
    end)

    "/admin/pages/update/" <> id = assert_patch(a)
    page = Repo.get!(Brando.Pages.Page, id)

    written = fn ->
      for %{block: block} <- rows(page), do: {Enum.map(block.table_rows, &{&1.id, names(&1)}), block.refs}
    end

    assert [{[], [ref]}, {[{alba, {"Alba", alba_cell}}, beta], []}] = written.()

    save(a)
    assert [{[], [saved_ref]}, {[{^alba, {"Albany", ^alba_cell}}, ^beta], []}] = written.()
    assert {saved_ref.id, saved_ref.data.data.text} == {ref.id, "Alphabet"}
  end

  test "new table rows keep their identity through a refused first save and the retry", c do
    a = create(c.conn)
    uid = insert(a, table(c.user))

    for n <- 0..1 do
      add_row(a, uid)
      set(a, uid, name_path(n), "Alba")
    end

    keys = row_keys(a, uid)
    # the page's title is required
    a |> form("#page_form_form", %{"page" => %{"title" => ""}}) |> render_change()
    token = collect(a)
    push_save(a, "page_form", %{"token" => token}, &put_in(&1, ["page", "status"], "draft"))
    assert Repo.all(Brando.Pages.Page) == []
    set(a, uid, name_path(1), "Beta")
    assert row_keys(a, uid) == keys

    a |> form("#page_form_form", %{"page" => %{"title" => "Names"}}) |> render_change()
    page = finish_create(a, collect(a))
    assert Enum.map(saved_rows(page), &{"row-#{&1.sync_uid}", hd(&1.vars).value}) == Enum.zip(keys, ~w(Alba Beta))
  end

  # With the navigation and the other views of the admin beside the form, as editors have it
  @tag admin_views: true
  test "a colleague types in a new table row of a child block, which is saved once", c do
    section = Fixtures.module!(c.user, "Team Section", "<section>{{ content }}</section>", multi: true)
    page = Factory.insert(:page, creator: c.user, title: "Multiuser Child Table")
    row = insert_row!(c, page, section, nil)
    child = insert_row!(c, page, table(c.user, parent_id: section.id), row)
    a = open(c.conn, page)
    b = open(c.other_conn, page)

    add_row(a, child.uid)
    await(fn -> length(row_keys(b, child.uid)) == 1 end)
    set_child(b, child.uid, ~w(child_block table_rows 0 vars 0 value), "Alba")
    await(fn -> child_names(a, child.uid) == ["Alba"] end)
    set_child(a, child.uid, ~w(child_block table_rows 0 vars 0 value), "Beta")
    await(fn -> child_names(b, child.uid) == ["Beta"] end)
    [key] = row_keys(a, child.uid)
    assert row_keys(b, child.uid) == [key]

    save(b)
    assert [%{block: %{children: [%{table_rows: [saved]}]}}] = rows(page)
    assert {"row-#{saved.sync_uid}", hd(saved.vars).value} == {key, "Beta"}
  end

  test "a child block of a page that comes back after a restart keeps its removed and moved rows", c do
    section = Fixtures.module!(c.user, "Team Section", "<section>{{ content }}</section>", multi: true)
    page = Factory.insert(:page, creator: c.user, title: "Multiuser Child Restart")
    row = insert_row!(c, page, section, nil)
    child = insert_row!(c, page, table(c.user, parent_id: section.id), row)
    a = open(c.conn, page)

    for {name, n} <- Enum.with_index(~w(Alba Beta Cora)) do
      add_row(a, child.uid)
      set_child(a, child.uid, ~w(child_block table_rows #{n} vars 0 value), name)
    end

    a |> with_target(cid_of(a, "#page_form-el")) |> render_hook("save_redirect_target", %{})
    a |> form("#page_form_form") |> render_submit()
    assert_push_event(a, "b:submit", %{}, 5_000)
    a |> form("#page_form_form") |> render_submit()

    set_child(a, child.uid, ~w(child_block drop_table_row_ids), ["0"])
    set_child(a, child.uid, ~w(child_block sort_table_row_ids), ["1", "0"])
    set_child(a, child.uid, ~w(child_block table_rows 1 vars 0 value), "Bella")
    html = render(a)

    kill_live(a)
    a = open(c.conn, page)
    assert child_names(a, child.uid) == ~w(Alba Beta Cora)
    page_returns(a, html, "page_form")
    await(fn -> child_names(a, child.uid) == ~w(Cora Bella) end)

    save(a)
    assert [%{block: %{children: [%{table_rows: saved}]}}] = rows(page)
    assert saved |> Enum.sort_by(& &1.sequence) |> Enum.map(&hd(&1.vars).value) == ~w(Cora Bella)
  end

  test "the first row a colleague puts in a table is in the preview when the other types in it", c do
    page = Factory.insert(:page, creator: c.user, title: "Multiuser Preview Table")
    %{uid: uid} = insert_row!(c, page, table(c.user), nil)
    a = open(c.conn, page)
    b = open(c.other_conn, page)
    open_preview(b)

    add_row(a, uid)
    await(fn -> length(row_keys(b, uid)) == 1 end)
    set(b, uid, name_path(0), "Alba")
    await(fn -> preview_shows?(uid, "Alba") end)
  end

  # Among the updates the preview was sent: the block alone, or the whole page, which a
  # new row has rendered and what is typed meanwhile is in
  defp preview_shows?(uid, text) do
    receive do
      %Phoenix.Socket.Broadcast{event: "update_block", payload: %{uid: ^uid, rendered_html: html}} ->
        html =~ text or preview_shows?(uid, text)

      %Phoenix.Socket.Broadcast{event: "update", payload: %{html: html}} ->
        html =~ text or preview_shows?(uid, text)
    after
      0 -> false
    end
  end

  test "a child moved during the first save stays in its new row when the old one is deleted", c do
    {section, member} = team(c.user)
    a = create(c.conn)
    from = insert(a, section)
    a |> element("#block-#{from} .block-plus") |> render_click()
    pick(a, member)

    ["child_block_form-" <> uid] =
      a |> render() |> Floki.parse_document!() |> Floki.attribute("form[id^=child_block_form-]", "id")

    to = insert(a, section)

    token = collect(a)
    drop_on_canvas(a, uid, from, to)
    delete_block(a, from)
    assert root_uids(a) == [to]
    assert has_element?(a, "#block-#{to} #child-#{uid}")

    page = finish_create(a, token)
    assert [source, target] = rows(page)
    assert %{uid: ^from, children: [%{uid: ^uid}]} = source.block
    assert %{uid: ^to, children: []} = target.block

    b = open(c.other_conn, page)
    assert root_uids(b) == [to]
    assert has_element?(b, "#block-#{to} #child-#{uid}")
    save(b)

    assert [saved] = rows(page)
    assert {saved.id, saved.block.id} == {target.id, target.block.id}
    assert %{uid: ^to, children: [%{uid: ^uid, vars: [%{value: "Member"}]}]} = saved.block
  end

  test "what two editors pick at once is all there, and once, and goes when either takes it out", c do
    page = Factory.insert(:page, creator: c.user, title: "Multiuser Selection", uri: "multiuser-selection")
    [one, two, three, four] = for n <- 1..4, do: identifier!(c.user, "Entry #{n}")

    module =
      Fixtures.module!(c.user, "Entries", "{% for e in entries %}{{ e.title }}{% endfor %}",
        datasource: true,
        datasource_module: inspect(Datasources),
        datasource_type: :selection,
        datasource_query: "pages"
      )

    %{uid: uid} = insert_row!(c, page, module, nil)
    [a, b] = views = for conn <- [c.conn, c.other_conn], do: open(conn, page)
    pick(a, uid, one)
    await(fn -> picked(b, uid) == [one.id] end)

    session = EditSession.whereis(EditSession.ref_for(page))
    :sys.suspend(session)
    for {view, entry} <- [{a, two}, {b, two}, {a, three}, {b, four}], do: pick(view, uid, entry)
    :sys.resume(session)
    all = Enum.map([one, two, three, four], & &1.id)
    for view <- views, do: await(fn -> Enum.sort(picked(view, uid)) == all end)

    save(a)
    assert Enum.sort(saved_picks(page)) == all
    # Which the other page picked, and has as saved by now
    await(fn -> shows_saved?(b, uid) end)
    for entry <- [two, three, four], do: pick(b, uid, entry)
    await(fn -> picked(b, uid) == [one.id] end)
    save(b)
    assert saved_picks(page) == [one.id]
  end

  # Its page has the entries and their notes as they were
  test "who drags an entry of a selection, or takes one out, leaves what a colleague did to the others", c do
    page = Factory.insert(:page, creator: c.user, title: "Multiuser Drag", uri: "multiuser-drag")
    [one, two, three, four, five] = for n <- 1..5, do: identifier!(c.user, "Entry #{n}")

    module =
      Fixtures.module!(c.user, "Entries", "{% for e in entries %}{{ e.title }}{% endfor %}",
        datasource: true,
        datasource_module: inspect(Datasources),
        datasource_type: :selection,
        datasource_query: "pages"
      )

    %{uid: uid} = insert_row!(c, page, module, nil)
    [a, b] = views = for conn <- [c.conn, c.other_conn], do: open(conn, page)
    # With the picker open, which has the entries
    for view <- views,
        do:
          view
          |> with_target(cid_of(view, "#entry_block_form-#{uid}"))
          |> render_click("assign_available_identifiers", %{})

    for entry <- [one, two, three, four], do: pick(a, uid, entry)
    shows = fn entries -> for view <- views, do: await(fn -> picked(view, uid) == Enum.map(entries, & &1.id) end) end
    shows.([one, two, three, four])

    html = render(b)
    drop_entry(a, uid, 1)
    pick(a, uid, five)
    set(a, uid, note(five), "Of five")
    shows.([one, three, four, five])
    # four before all that the page has
    post(b, html, uid, ~w(entry_block block sort_block_identifier_ids), ~w(3 0 1 2))
    shows.([four, five, one, three])

    html = render(b)
    a |> element("#entry_block_form-#{uid}") |> render_change(dragged(a, uid, ~w(3 2 1 0)))
    shows.([three, one, five, four])
    post(b, html, uid, ~w(entry_block block drop_block_identifier_ids), ["", "2"])
    shows.([three, five, four])

    html = render(b)
    drop_entry(a, uid, 2)
    shows.([three, five])
    post(b, html, uid, note(three), "Of three")
    shows.([three, five])

    # What is typed for an entry that is gone, as far as its form knows or not before the
    # session has it, is theirs to look at and nowhere else: the entry comes back without it
    drop = fn -> drop_entry(a, uid, 1) end
    late = fn html, way -> post(b, html, uid, note(five), "Of five by #{way}") end

    for way <- [:form, :page] do
      html = render(b)
      if way == :page, do: drop.(), else: in_order(page, [drop, fn -> late.(html, way) end])
      shows.([three])
      if way == :page, do: late.(html, way)
      settle(b)
      b |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      assert b |> element("[data-testid=draft-panel]") |> render() =~ "Of five by #{way}"
      b |> element("[data-testid=draft-panel] button[phx-click=draft_discard]") |> render_click()
      pick(a, uid, five)
      shows.([three, five])
    end

    # And what it did without a connection
    html = render(b)
    kill_live(b)
    pick(a, uid, one)

    offline = fn change, positions ->
      in_page = [in: {uid, "blocks"}, list: {"block_identifiers", %{drawn: ["#{three.id}", "#{five.id}"]}}]
      typed_input("entry_block[block][#{change}_block_identifier_ids][]", positions, in_page)
    end

    b = open(c.other_conn, page)
    page_returns(b, html, "page_form", [offline.("sort", ~w(1 0))])
    # one was put after five
    for view <- [a, b], do: await(fn -> picked(view, uid) == [five.id, one.id, three.id] end)
    html = render(b)
    kill_live(b)
    b = open(c.other_conn, page)
    page_returns(b, html, "page_form", [offline.("drop", ["0"])])
    for view <- [a, b], do: await(fn -> picked(view, uid) == [five.id, one.id] end)
    # One that is picked again starts without its note
    pick(b, uid, three)
    set(b, uid, note(one), "Of one")

    save(b)
    assert saved_picks(page) == [five.id, one.id, three.id]
    [%{block: %{identifier_metas: metas}}] = rows(page)
    notes = for entry <- [one, two, three, five], do: get_in(metas, [List.last(Enum.drop(note(entry), -1)), "note"])
    assert notes == ["Of one", nil, nil, nil]

    # Nobody has touched the selection since
    set(a, uid, note(three), "Of three, again")
    settle(a)
    refute has_element?(a, "[data-testid=draft-notice]")
  end

  defp note(entry), do: ["entry_block", "block", "identifier_metas", "#{inspect(Page)}_#{entry.entry_id}", "note"]
  defp dragged(view, uid, order), do: posted(render(view), uid, ~w(entry_block block sort_block_identifier_ids), order)

  defp drop_entry(view, uid, index),
    do: post(view, render(view), uid, ~w(entry_block block drop_block_identifier_ids), ["", "#{index}"])

  defp post(view, html, uid, path, value),
    do: view |> element("#entry_block_form-#{uid}") |> render_change(posted(html, uid, path, value))

  defp posted(html, uid, path, value),
    do: html |> form_params("#entry_block_form-#{uid}") |> put_in(path, value) |> Map.put("_target", path)

  defp identifier!(user, title) do
    uri = "entry-#{System.unique_integer([:positive])}"

    {:ok, identifier} =
      Brando.Content.create_identifier(Page, Factory.insert(:page, creator: user, title: title, uri: uri))

    identifier
  end

  defp pick(view, uid, %{id: id}) do
    view
    |> with_target(cid_of(view, "#entry_block_form-#{uid}"))
    |> render_click("select_identifier", %{"id" => to_string(id)})
  end

  defp picked(view, uid) do
    rows = view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(~w(entry_block block block_identifiers))

    for {_index, row} <- Enum.sort_by(rows || %{}, &String.to_integer(elem(&1, 0))),
        do: String.to_integer(row["identifier_id"])
  end

  defp saved_picks(page) do
    [%{block: block}] = rows(page)

    block
    |> Repo.preload(:block_identifiers, force: true)
    |> Map.fetch!(:block_identifiers)
    |> Enum.map(& &1.identifier_id)
  end

  test "a child deleted by one editor leaves the other's at once", c do
    {section, member} = team(c.user)
    page = Factory.insert(:page, creator: c.user, title: "Multiuser Child Delete")
    row = insert_row!(c, page, section, nil)
    child = insert_row!(c, page, member, row)
    a = open(c.conn, page)
    b = open(c.other_conn, page)
    assert has_element?(b, "#child-#{child.uid}")

    a |> element("#block-#{child.uid}-dropdown button[phx-click=delete_block]") |> render_click()
    await(fn -> not has_element?(b, "#child-#{child.uid}") end)
  end

  defp header(user) do
    Fixtures.module!(user, "Styled Header", "{% ref refs.h1 %}",
      refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header Text", level: 1}})]
    )
  end

  defp table(user, opts \\ []) do
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: Brando.Utils.generate_uid(), name: "Names"})

    Repo.insert!(%Brando.Content.Var{
      type: :string,
      key: "name",
      label: %{"en" => "Name"},
      table_template_id: template.id,
      sequence: 0
    })

    Fixtures.module!(
      user,
      "Names",
      "{% for row in block.table_rows %}{{ row.name }}{% endfor %}",
      [table_template_id: template.id] ++ opts
    )
  end

  defp add_row(view, uid) do
    view |> element("[data-block-uid='#{uid}'] [data-testid=add-table-row]") |> render_click()
    settle(view)
  end

  defp name_path(row), do: ~w(entry_block block table_rows #{row} vars 0 value)

  defp row_keys(view, uid) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("#block-#{uid}-table-frame [data-table-row-key]", "data-table-row-key")
  end

  defp saved_rows(page) do
    [%{block: %{table_rows: table_rows}}] = rows(page)
    Enum.sort_by(table_rows, & &1.sequence)
  end

  # A row's name and the id of the cell that holds it
  defp names(%{vars: [cell]}), do: {cell.value, cell.id}

  defp child_params(view, uid), do: view |> render() |> form_params("#child_block_form-#{uid}")

  defp set_child(view, uid, path, value) do
    params = view |> child_params(uid) |> put_in(path, value) |> Map.put("_target", path)
    view |> element("#child_block_form-#{uid}") |> render_change(params)
  end

  defp child_names(view, uid) do
    rows = view |> child_params(uid) |> get_in(~w(child_block table_rows))
    for {_index, row} <- Enum.sort(rows || %{}), do: get_in(row, ~w(vars 0 value))
  end

  defp team(user) do
    section = Fixtures.module!(user, "Team Section", "<section>{{ content }}</section>", multi: true)

    member =
      Fixtures.module!(user, "Team Member", "<div>{{ name }}</div>",
        parent_id: section.id,
        vars: [%{type: "string", key: "name", label: "Name", value: "Member"}]
      )

    {section, member}
  end

  defp create(conn) do
    {view, _html} = live_form(conn, "/admin/pages/create")
    uri = "multiuser-fresh-test-#{System.unique_integer([:positive])}"

    view
    |> form("#page_form_form", %{"page" => %{"title" => "Multiuser Fresh Test", "uri" => uri}})
    |> render_change()

    view
  end

  defp collect(view) do
    push_save(view, "page_form", %{"stay" => true}, &put_in(&1, ["page", "status"], "draft"))
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    token
  end

  defp finish_create(view, token) do
    push_save(view, "page_form", %{"token" => token}, &put_in(&1, ["page", "status"], "draft"))
    "/admin/pages/update/" <> id = assert_patch(view)
    Repo.get!(Brando.Pages.Page, id)
  end

  defp drop_on_canvas(view, uid, from, to) do
    view
    |> with_target(cid_of(view, ~s(.block-children[data-parent-uid="#{from}"])))
    |> render_hook("reposition", %{
      "uid" => uid,
      "parent_uid" => from,
      "old" => 0,
      "new" => 0,
      "from" => %{"parentUid" => from},
      "to" => %{"parentUid" => to}
    })

    await_selector(view, "#block-#{to} #child-#{uid}")
  end

  defp delete_block(view, uid) do
    view |> element("#block-#{uid}-dropdown button[phx-click=delete_block]") |> render_click()
    await_selector(view, "[data-testid=block-bin] .block-bin-undo")
  end

  defp insert(view, module) do
    before = root_uids(view)
    button = if before == [], do: "[data-testid=all-modules]", else: ".blocks-content > .block-plus-wrapper .block-plus"
    view |> element(button) |> render_click()
    pick(view, module)
    [uid] = root_uids(view) -- before
    uid
  end

  defp pick(view, module) do
    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    settle(view)
  end

  defp root_uids(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  defp insert_row!(c, page, module, parent) do
    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => if(parent, do: "module_entry", else: "module"),
          "module_id" => module.id,
          "multi" => module.multi || false,
          "parent_id" => parent && parent.id,
          "creator_id" => c.user.id,
          "source" => to_string(Brando.Pages.Page.Blocks)
        },
        c.user
      )
      |> Repo.insert!()

    unless parent, do: Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    block
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end
end

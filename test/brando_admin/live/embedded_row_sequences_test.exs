defmodule BrandoAdmin.EmbeddedRowSequencesTest do
  # What several editors do to the rows of one entry's embedded lists, and
  # what each of them, an editor who opens the entry afterwards and the
  # stored entry have in the end. Every change travels through the entry's
  # edit session, with and without shared typing, in both authorization
  # modes. Events are sent as a browser sends them, also from a page that is
  # behind the form.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1, in_order: 2]
  import Brando.EditSessionRejoin, only: [hold: 1, release: 1]
  import Brando.Test.Combinations
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0]
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [where: 2]

  alias Brando.EditSession
  alias Brando.RowsTest
  alias Brando.RowsTest.Brochure
  alias Brando.Test.FormRows
  alias Brando.Test.Users
  alias Yex.Text

  @form "#brochure_form_form"

  setup c do
    put_test_env(:collaborative_text, Map.get(c, :shared, false))

    users =
      if c[:mode] == :groups do
        put_test_env(:authorization_mode, :groups)
        rights = ~w(brando.admin.access brando.rows_test.brochure.read brando.rows_test.brochure.update)
        for _ <- 1..3, do: Users.insert_user(permissions: rights)
      else
        for _ <- 1..3, do: Users.insert_user(role: :superuser)
      end

    sections = Map.get(c, :sections, [%{heading: "One"}, %{heading: "Two"}, %{heading: "Three"}])
    feature = if c[:feature], do: struct!(RowsTest.Feature, c.feature)
    chapters = for chapter <- c[:chapters] || [], do: section(chapter, RowsTest.Chapter)
    lists = %{sections: Enum.map(sections, &section/1), chapters: chapters, feature: feature}
    entry = Repo.insert!(struct!(%Brochure{title: "Brochure"}, lists))
    [a, b, third] = Enum.map(users, &log_in_user(Phoenix.ConnTest.build_conn(), &1))
    %{entry: entry, conns: %{a: a, b: b, third: third}, users: users}
  end

  defp section(attrs, schema \\ RowsTest.Section) do
    links = for link <- attrs[:links] || [], do: struct!(RowsTest.Link, link)
    colors = for color <- attrs[:colors] || [], do: struct!(RowsTest.Color, color)
    struct!(schema, Map.merge(attrs, %{links: links, colors: colors}))
  end

  defp open(conn, entry, form \\ nil) do
    path = Enum.join(["/admin/brochures/update/#{entry.id}" | List.wrap(form)], "/")
    {view, _} = live_form(conn, path, "brochure_form")
    view
  end

  defp editors(c, form \\ nil), do: {open(c.conns.a, c.entry, form), open(c.conns.b, c.entry, form)}

  ## The browser

  defp target(view), do: with_target(view, cid_of(view, "#brochure_form-el"))
  defp params(html) when is_binary(html), do: form_params(html, @form)
  defp params(view), do: view |> render() |> params()

  # The rows as the page shows them. Every path names a row by its place there.
  defp posted(view, field \\ "sections"), do: FormRows.rows(params(view)["brochure"], field)

  defp headings(view), do: Enum.map(posted(view), & &1["heading"])

  defp send_event(view, event), do: view |> target() |> render_hook("validate", with_operation(event, view))

  # A change to one input, sent as `html` has the form
  defp change(view, path, value, html \\ nil),
    do: send_event(view, FormRows.change(params(html || render(view)), ["brochure" | path], value))

  defp heading(index), do: ["sections", to_string(index), "heading"]

  # Typing in a text input: shared, or with the form
  defp type(view, path, value) do
    if Brando.config(:collaborative_text) do
      path = FormRows.input_path(params(view), ["brochure" | path])
      %{name: name, snapshot: snapshot} = shared(view, path, %{bind: true})
      doc = Yex.Doc.new()
      :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
      vector = Yex.encode_state_vector!(doc)
      text = Yex.Doc.get_text(doc, name)
      Text.delete(text, 0, Text.length(text))
      Text.insert(text, 0, value)
      update = Base.encode64(Yex.encode_state_as_update!(doc, vector))
      assert %{ok: true} = shared(view, path, %{name: name, update: update})
    else
      change(view, path, value)
    end

    await(fn -> shown(view, path) == value end)
  end

  defp shown(view, path), do: view |> params() |> FormRows.value(["brochure" | path])

  defp shared(view, path, payload) do
    view |> target() |> render_hook("shared_text", Map.put(payload, :path, path))
    assert_reply(view, reply)
    reply
  end

  defp add(view), do: view |> element("#brochure_sections-table .add-entry-button") |> render_click()
  defp insert(view, index), do: view |> element(row(view, index) <> " .subform-insert") |> render_click()

  # The rows' element ids don't follow their places
  defp row(view, index), do: ~s([data-row-key="#{key(Enum.at(posted(view), index))}"])
  defp key(%{"id" => id}) when id != "", do: "id-" <> id
  defp key(%{"_key" => key}), do: key

  defp remove(view, index, html \\ nil),
    do: send_event(view, FormRows.remove(params(html || render(view)), ["brochure", "sections"], index))

  defp move(view, order, html \\ nil),
    do: send_event(view, FormRows.reorder(params(html || render(view)), ["brochure", "sections"], order))

  defp save(view, html \\ nil) do
    view |> target() |> render_hook("save_redirect_target", %{})
    view |> element(@form) |> render_submit((html || render(view)) |> params() |> with_operation(view))
    render(view)
  end

  # A component of the site's own hands the form a changeset
  defp hand_back(view, changeset) do
    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form,
      id: "brochure_form",
      action: :update_changeset,
      changeset: changeset
    )
  end

  # Something outside the admin writes the row, and no form hears of it
  defp write_outside(entry, fields), do: Repo.update_all(where(Brochure, id: ^entry.id), set: fields)

  defp upload(view, index) do
    %{
      "kind" => "entry_field",
      "singular" => "brochure",
      "field" => "cover",
      "path" => ["sections", index],
      "row_key" => view |> posted() |> Enum.at(index) |> key(),
      "expected_asset_id" => "none"
    }
  end

  # The page that had `html` is back, with what it did to its rows that the server
  # had not stored: `{index, column, value}` of the sections, `{:sort, positions}`,
  # the first of which was dragged there, or `{:drop, position}`
  defp returns(view, html, typed \\ []) do
    keys = for row <- FormRows.rows(params(html)["brochure"], "sections"), do: key(row)

    inputs =
      for input <- typed do
        case input do
          {index, column, value} ->
            typed_input("brochure[sections][#{index}][#{column}]", value, rows: [Enum.at(keys, index)])

          {index, column, value, was} ->
            typed_input("brochure[sections][#{index}][#{column}]", value, rows: [Enum.at(keys, index)], was: was)

          {:sort, [first | _] = positions} ->
            change = %{order: Enum.map(positions, &Enum.at(keys, &1)), moved: [Enum.at(keys, first)]}
            typed_input("brochure[sort_sections_ids][]", Enum.map(positions, &to_string/1), list: {"sections", change})

          {:drop, position} ->
            change = %{taken: Enum.at(keys, position)}
            # As the page was drawn, its row had its heading
            heading = get_in(params(html), ["brochure", "sections", to_string(position), "heading"])

            held = %{
              "name" => "brochure[sections][#{position}][heading]",
              "rows" => [Enum.at(keys, position)],
              "was" => heading
            }

            "brochure[drop_sections_ids][]"
            |> typed_input([to_string(position)], list: {"sections", change})
            |> Map.put("holds", [held])
        end
      end

    page_returns(view, html, "brochure_form", inputs)
  end

  # Nobody is in the entry, its session is gone, and what it held is stored
  defp close(views, entry) do
    flush_all()
    for view <- views, do: kill_live(view)
    if pid = session(entry), do: Process.exit(pid, :kill)
  end

  ## What there is in the end

  defp stored(entry), do: Repo.reload!(entry).sections
  defp stored_headings(entry), do: Enum.map(stored(entry), & &1.heading)

  # Both editors, one who opens the entry now, the stored entry once it is
  # saved, and again once another editor has saved something else, and one who
  # opens it after that
  defp ends_with(c, views, headings, saver \\ nil) do
    third = open(c.conns.third, c.entry)
    for view <- [third | views], do: await(fn -> headings(view) == headings end)
    saver = saver || hd(views)
    save(saver)
    assert stored_headings(c.entry) == headings
    rows = stored(c.entry)
    assert ids_differ?(rows)
    for view <- [third | views], do: await(fn -> headings(view) == headings end)
    other = Enum.find(views ++ [third], &(&1 != saver))
    change(other, ["title"], "Saved after")
    save(other)
    assert %{title: "Saved after", sections: ^rows} = Repo.reload!(c.entry)
    assert headings(open(c.conns.third, c.entry)) == headings
  end

  defp form_source(view) do
    {components, _, _} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn
      {_cid, {BrandoAdmin.Components.Form, _id, assigns, _private, _prints}} -> assigns.form.source
      _ -> nil
    end)
  end

  defp ids_differ?(rows), do: rows |> Enum.map(& &1.id) |> then(&(Enum.uniq(&1) == &1 and nil not in &1))

  defp session(entry), do: EditSession.whereis(EditSession.ref_for(entry))

  # Those with rights in groups are no superusers: shared typing asks for each field
  for {[shared, mode], more?} <- combinations([[true, false], [:groups, :legacy]]) do
    describe "shared typing #{shared}, #{mode}:" do
      @describetag shared: shared, mode: mode, every_combination: more?

      for order <- [[:a, :b], [:b, :a]] do
        @tag order: order
        test "two inserts at one place are two rows, #{inspect(order)} first", c do
          {a, b} = editors(c)
          views = %{a: a, b: b}
          in_order(c.entry, for(name <- c.order, do: fn -> insert(views[name], 1) end))
          for view <- [a, b], do: await(fn -> length(posted(view)) == 5 end)
          assert Enum.map(posted(a), & &1["_key"]) == Enum.map(posted(b), & &1["_key"])

          type(a, heading(1), "First inserted")
          type(b, heading(2), "Second inserted")
          ends_with(c, [a, b], ["One", "First inserted", "Second inserted", "Two", "Three"])
        end
      end

      for change <- [:add, :insert, :remove, :move] do
        @tag change: change
        test "typing from a page that is behind goes into its own row, after #{change}", c do
          {a, b} = editors(c)
          type(b, heading(1), "Two by B")
          drawn = render(b)

          expected =
            case c.change do
              :add -> add(a) && ["One", "Two by B, on", "Three", ""]
              :insert -> insert(a, 0) && ["", "One", "Two by B, on", "Three"]
              :remove -> remove(a, 0) && ["Two by B, on", "Three"]
              :move -> move(a, [2, 0, 1]) && ["Three", "One", "Two by B, on"]
            end

          await(fn -> length(posted(b)) == length(expected) end)
          change(b, ["sections", "1", "pages"], "12", drawn)
          row = Enum.find_index(expected, &(&1 == "Two by B, on"))
          type(b, heading(row), "Two by B, on")
          empty = Enum.find_index(expected, &(&1 == ""))
          if empty, do: type(a, heading(empty), "New")
          ends_with(c, [a, b], Enum.map(expected, &if(&1 == "", do: "New", else: &1)))

          assert Enum.map(stored(c.entry), &{&1.heading, &1.pages}) |> Enum.reject(&is_nil(elem(&1, 1))) == [
                   {"Two by B, on", 12}
                 ]
        end
      end

      test "a row goes though the other editor typed in it, and its text is theirs to review", c do
        {a, b} = editors(c)
        type(b, heading(1), "Two by B")
        await(fn -> headings(a) == ["One", "Two by B", "Three"] end)
        remove(a, 1)
        await(fn -> has_element?(b, "[data-testid=loose-rows]", "Two by B") end)
        refute has_element?(a, "[data-testid=loose-rows]")
        ends_with(c, [a, b], ["One", "Three"], b)
        assert has_element?(b, "[data-testid=loose-rows]", "Two by B")
      end

      test "an add, a move and typing in different rows all stay", c do
        {a, b} = editors(c)
        drawn = render(b)
        add(a)
        type(a, heading(3), "Four")
        move(b, [2, 0, 1], drawn)
        await(fn -> headings(a) == ["Three", "Four", "One", "Two"] or headings(a) == ["Three", "One", "Two", "Four"] end)
        type(b, heading(0), "Three by B")
        await(fn -> hd(headings(a)) == "Three by B" end)
        ends_with(c, [a, b], headings(a), b)
      end
    end
  end

  describe "one of two rows that hold the same" do
    @describetag sections: [%{heading: "Same"}, %{heading: "Same"}, %{heading: "Other"}]

    test "is the one that is edited, moved and removed", c do
      {a, b} = editors(c)
      [first, second, _] = stored(c.entry)
      change(b, heading(1), "Second")
      await(fn -> headings(a) == ["Same", "Second", "Other"] end)
      move(a, [2, 1, 0])
      await(fn -> headings(b) == ["Other", "Second", "Same"] end)
      change(b, heading(1), "Same")
      await(fn -> headings(a) == ["Other", "Same", "Same"] end)
      remove(b, 1)
      for view <- [a, b], do: await(fn -> length(posted(view)) == 2 end)
      save(a)
      assert Enum.map(stored(c.entry), & &1.id) |> List.last() == first.id
      refute second.id in Enum.map(stored(c.entry), & &1.id)
    end
  end

  # An input's binding, and so the caret in it, goes by the name (`textSession.js`)
  # With the navigation and the other views of the admin beside the form, as editors have it
  @tag admin_views: true
  test "a new row keeps its name and its element in every page when it is saved", c do
    {a, b} = editors(c)
    insert(a, 0)
    change(a, heading(0), "Zero")
    await(fn -> hd(headings(b)) == "Zero" end)

    row = fn view ->
      [row | _] =
        view |> render() |> Floki.parse_document!() |> Floki.find("#brochure_sections-sortable > .subform-entry")

      for name <- ["id", "data-row-name", "data-row-key"], do: hd(Floki.attribute(row, name))
    end

    before = Enum.map([a, b], row)
    assert [[id, name, name], [_, name, name]] = before
    save(a)
    key = "id-#{hd(stored(c.entry)).id}"
    for view <- [a, b], do: await(fn -> row.(view) == [id, name, key] end)
    # So it does through the next save
    change(b, heading(2), "Two by B")
    save(b)
    for view <- [a, b], do: await(fn -> Enum.at(headings(view), 2) == "Two by B" and row.(view) == [id, name, key] end)
  end

  test "a drag that moves several rows moves them all", c do
    {a, b} = editors(c)
    move(a, [2, 1, 0])
    ends_with(c, [a, b], ["Three", "Two", "One"])
  end

  describe "shared typing in a row" do
    @describetag shared: true

    for form <- ["title_only", "locked_heading"] do
      @tag form: form
      test "doesn't reach the browser of an editor whose form is #{form}", c do
        a = open(c.conns.a, c.entry)
        without = open(c.conns.b, c.entry, c.form)
        with_it = open(c.conns.third, c.entry)
        type(a, heading(0), "One by A")
        await(fn -> hd(headings(with_it)) == "One by A" end)
        assert_push_event(with_it, "b:text", %{update: _})
        settle(without)
        refute_push_event(without, "b:text", %{}, 0)
      end
    end
  end

  # Its inputs are named by a number the row keeps, and `index` is still what a
  # component of the site's own knows it as
  test "a site's own input in a row has the row's place in both browsers", c do
    {a, b} = editors(c, "placed")

    places = fn view ->
      view |> render() |> Floki.parse_document!() |> Floki.find("[data-testid=place]") |> Enum.map(&Floki.text/1)
    end

    shown = fn headings ->
      for view <- [a, b] do
        await(fn -> headings(view) == headings end)
        assert places.(view) == for(place <- 1..length(headings), do: "Section #{place}")
      end
    end

    shown.(["One", "Two", "Three"])
    insert(a, 1)
    shown.(["One", nil, "Two", "Three"] |> Enum.map(&(&1 || "")))
    move(b, [3, 0, 1, 2])
    shown.(["Three", "One", "", "Two"])
    remove(a, 1)
    shown.(["Three", "", "Two"])
  end

  # The page draws the rows an edit changed, and then the list's revision
  # (`Form.Rows.Page`). It can be read between the two.
  describe "a save by a page that has drawn a colleague's change, and not its revision," do
    for {change, [first, then]} <- [
          typing: [["One", "Two by B", "Three"], ["One", "Two by B, on", "Three"]],
          new_row: [["One", "Two", "Three", "Four"], ["One", "Two", "Three", "Four, on"]],
          move: [["Three", "One", "Two"], ["Two", "Three", "One"]]
        ] do
      @tag change: change, first: first, then: then
      test "leaves what the colleague does next: #{change}", c do
        {a, b} = editors(c)
        drawn = params(a)["_rows_rev"]
        if c.change == :new_row, do: add(b)
        next(b, c.change, c.first)
        await(fn -> headings(a) == c.first end)
        between = Map.put(params(a), "_rows_rev", drawn)

        next(b, c.change, c.then)
        await(fn -> headings(a) == c.then end)
        a |> target() |> render_hook("save_redirect_target", %{})
        a |> element(@form) |> render_submit(with_operation(between, a))
        render(a)
        assert stored_headings(c.entry) == c.then
        for view <- [a, b], do: await(fn -> headings(view) == c.then end)
      end
    end

    defp next(view, :typing, [_, text, _]), do: change(view, heading(1), text)
    defp next(view, :new_row, [_, _, _, text]), do: change(view, heading(3), text)
    defp next(view, :move, _), do: move(view, [2, 0, 1])
  end

  # The name a row has until it is stored is known only while somebody has it open
  test "a note on a field in a new row goes by the stored row once either editor saves", c do
    {a, b} = editors(c)
    insert(a, 0)
    change(a, heading(0), "Zero")
    await(fn -> headings(b) == ["Zero", "One", "Two", "Three"] end)
    key = a |> posted() |> hd() |> key()
    assert key == b |> posted() |> hd() |> key()

    [on_row, by_place] =
      for path <- ["sections.#{key}.heading", "sections.0.heading"] do
        {:ok, note, _} =
          Brando.Notes.create_thread(Brochure, c.entry.id, hd(c.users), %{body: "Shorter?", field_path: path})

        note
      end

    save(b)
    assert [%{id: id, heading: "Zero"} | _] = stored(c.entry)
    assert Repo.reload!(on_row).field_path == "sections.id-#{id}.heading"
    assert Repo.reload!(by_place).field_path == "sections.0.heading"
  end

  # The composer keeps the name the row had when it opened
  for saver <- [:a, :b] do
    @tag saver: saver
    test "a note begun on a new row that #{saver} has saved since goes by the stored row", c do
      {a, b} = editors(c)
      insert(a, 0)
      change(a, heading(0), "Zero")
      await(fn -> headings(b) == ["Zero", "One", "Two", "Three"] end)
      drawer = with_target(b, cid_of(b, "#brochure_form-notes"))
      path = "sections.#{b |> posted() |> hd() |> key()}.heading"
      render_hook(drawer, "compose", %{"field_path" => path})

      save(%{a: a, b: b}[c.saver])
      assert [%{id: id, heading: "Zero"} | _] = stored(c.entry)
      render_hook(drawer, "create", %{"note" => %{"body" => "Shorter?"}})
      path = "sections.id-#{id}.heading"
      await(fn -> Enum.map(Brando.Notes.list_threads(Brochure, c.entry.id), & &1.field_path) == [path] end)
      assert_push_event(b, "b:notes", %{fields: %{^path => %{count: 1}}})
    end
  end

  # A save reserves the row's id before it writes, and can then be refused
  test "a note begun on a new row whose save was refused goes by the row's name until it is stored", c do
    {a, b} = editors(c)
    insert(a, 0)
    change(a, heading(0), "Zero")
    await(fn -> headings(b) == ["Zero", "One", "Two", "Three"] end)
    held = fn -> EditSession.text(session(c.entry), :operations)[{:member, [:sections], hd(posted(a))["_key"], nil}] end

    :sys.replace_state(a.pid, fn state ->
      Process.put({:rows_test, :prepare_update}, &Ecto.Changeset.add_error(&1, :title, "refused at the write"))
      state
    end)

    save(a)
    assert %{row_id: id} = held.()
    assert is_binary(id)

    drawer = with_target(b, cid_of(b, "#brochure_form-notes"))
    path = "sections.#{b |> posted() |> hd() |> key()}.heading"
    render_hook(drawer, "compose", %{"field_path" => path})
    render_hook(drawer, "create", %{"note" => %{"body" => "Shorter?"}})
    settle(b)
    paths = fn -> Enum.map(Brando.Notes.list_threads(Brochure, c.entry.id), & &1.field_path) end
    assert paths.() == [path]

    save(b)
    assert [%{id: ^id, heading: "Zero"} | _] = stored(c.entry)
    assert paths.() == ["sections.id-#{id}.heading"]
  end

  describe "an image for a row" do
    setup c do
      image = Factory.insert(:image, creator_id: hd(c.users).id, status: :processed, path: "images/ferry.jpg")
      %{image: image}
    end

    defp covers(entry), do: Enum.map(stored(entry), &{&1.heading, &1.cover_id})

    test "arrives in its row after the row moved", c do
      {a, b} = editors(c)
      upload = upload(b, 1)
      move(a, [2, 0, 1])
      await(fn -> headings(b) == ["Three", "One", "Two"] end)
      send(b.pid, {:asset_ready, upload, c.image})
      for view <- [a, b], do: await(fn -> Enum.at(posted(view), 2)["cover_id"] == to_string(c.image.id) end)
      save(a)
      assert covers(c.entry) == [{"Three", nil}, {"One", nil}, {"Two", c.image.id}]
    end

    test "arrives in a new row the other editor has saved since", c do
      {a, b} = editors(c)
      add(b)
      change(b, heading(3), "Four")
      upload = upload(b, 3)
      assert "new-" <> _ = upload["row_key"]
      await(fn -> "Four" in headings(a) end)
      save(a)
      await(fn -> Enum.at(posted(b), 3)["id"] not in [nil, ""] end)
      send(b.pid, {:asset_ready, upload, c.image})
      await(fn -> Enum.at(posted(a), 3)["cover_id"] == to_string(c.image.id) end)
      save(b)
      assert List.last(covers(c.entry)) == {"Four", c.image.id}
    end

    test "arrives after the form has been opened again", c do
      {a, b} = editors(c)
      add(b)
      change(b, heading(3), "Four")
      upload = upload(b, 3)
      await(fn -> "Four" in headings(a) end)
      save(a)
      kill_live(b)
      b = open(c.conns.b, c.entry)
      move(a, [3, 0, 1, 2])
      await(fn -> hd(headings(b)) == "Four" end)
      send(b.pid, {:asset_ready, upload, c.image})
      await(fn -> hd(posted(a))["cover_id"] == to_string(c.image.id) end)
      save(b)
      assert hd(covers(c.entry)) == {"Four", c.image.id}
    end

    @tag sections: []
    test "arrives in its own new row after the site's code has sorted them", c do
      {a, _} = editors(c)
      add(a)
      add(a)
      change(a, heading(0), "Zebra")
      change(a, heading(1), "Apple")
      upload = upload(a, 0)

      prepare(a, fn changeset ->
        update_in(changeset.changes.sections, &Enum.sort_by(&1, fn row -> Ecto.Changeset.get_field(row, :heading) end))
      end)

      save(a)
      assert stored_headings(c.entry) == ["Apple", "Zebra"]
      send(a.pid, {:asset_ready, upload, c.image})
      await(fn -> Enum.any?(posted(a), &(&1["cover_id"] == to_string(c.image.id))) end)
      save(a)
      assert covers(c.entry) == [{"Apple", nil}, {"Zebra", c.image.id}]
    end

    # The upload trigger of the feature's cover, as its open drawer has it
    defp feature_upload(view) do
      view |> with_target(cid_of(view, ~s([name="brochure[feature][cover_id]"]))) |> render_click("open_image", %{})
      trigger = settle(view) |> Floki.parse_document!() |> Floki.find(~s([data-kind=entry_field][data-field=cover]))
      [key] = Floki.attribute(trigger, "data-row-key")
      Map.merge(upload(view, 0), %{"path" => ["feature"], "row_key" => key})
    end

    defp cover(entry), do: Repo.reload!(entry).feature.cover_id
    defp clear_feature(view), do: hand_back(view, Ecto.Changeset.put_embed(form_source(view), :feature, nil))

    # A component of the site's own draws the inputs of a cleared feature itself
    defp start_feature(view, title) do
      event = view |> params() |> put_in(["brochure", "feature"], %{"title" => title})
      event = event |> Map.put("_target", ["brochure", "feature", "title"]) |> with_operation(view)
      view |> target() |> render_hook("validate", event)
    end

    defp shows_feature(view, title), do: await(fn -> params(view)["brochure"]["feature"]["title"] in List.wrap(title) end)

    for feature <- [%{title: "Feature"}, nil] do
      @tag feature: feature
      test "goes nowhere when the feature it was for is another by then, #{if feature, do: "stored", else: "unsaved"}",
           c do
        {a, b} = editors(c)
        upload = feature_upload(b)
        # Started only now, and cleared again
        unless c.feature, do: change(a, ["feature", "title"], "Feature")
        shows_feature(b, "Feature")
        clear_feature(a)
        for view <- [a, b], do: shows_feature(view, [nil, ""])
        start_feature(a, "Another")
        for view <- [a, b], do: shows_feature(view, "Another")
        send(b.pid, {:asset_ready, upload, c.image})
        settle(b)
        save(a)
        assert %{title: "Another", cover_id: nil} = Repo.reload!(c.entry).feature
      end
    end

    test "arrives in the feature a colleague has started since", c do
      {a, b} = editors(c)
      upload = feature_upload(b)
      change(a, ["feature", "title"], "Feature")
      save(a)
      shows_feature(b, "Feature")
      send(b.pid, {:asset_ready, upload, c.image})
      await(fn -> params(a)["brochure"]["feature"]["cover_id"] == to_string(c.image.id) end)
      save(a)
      assert cover(c.entry) == c.image.id
    end

    test "picked in the drawer of a feature that is another by then goes nowhere", c do
      {a, b} = editors(c)
      change(a, ["feature", "title"], "Feature")
      shows_feature(b, "Feature")
      feature_upload(b)
      clear_feature(a)
      for view <- [a, b], do: shows_feature(view, [nil, ""])
      start_feature(a, "Another")
      for view <- [a, b], do: shows_feature(view, "Another")

      Phoenix.LiveView.send_update(b.pid, BrandoAdmin.Components.Form,
        id: "brochure_form",
        action: :update_edit_image,
        image: c.image
      )

      settle(b)
      save(a)
      assert %{title: "Another", cover_id: nil} = Repo.reload!(c.entry).feature
    end

    test "goes nowhere when the row is gone", c do
      {a, b} = editors(c)
      upload = upload(b, 1)
      remove(a, 1)
      await(fn -> headings(b) == ["One", "Three"] end)
      send(b.pid, {:asset_ready, upload, c.image})
      settle(b)
      save(b)
      assert covers(c.entry) == [{"One", nil}, {"Three", nil}]
    end

    # The drawer is opened on a row by its place, which changes under it
    test "picked in a drawer opened before the rows moved goes into the drawer's row", c do
      {a, b} = editors(c)
      b |> with_target(cid_of(b, ~s([name="brochure[sections][1][cover_id]"]))) |> render_click("open_image", %{})
      insert(a, 0)
      await(fn -> length(posted(b)) == 4 end)
      # As the picker sends the choice
      Phoenix.LiveView.send_update(b.pid, BrandoAdmin.Components.Form,
        id: "brochure_form",
        action: :update_edit_image,
        image: c.image
      )

      await(fn -> Enum.at(posted(a), 2)["cover_id"] == to_string(c.image.id) end)
      change(a, heading(0), "Zero")
      save(a)
      assert covers(c.entry) == [{"Zero", nil}, {"One", nil}, {"Two", c.image.id}, {"Three", nil}]
    end
  end

  describe "saving" do
    test "a refused first save is saved once on the next try, with what a colleague typed in the row", c do
      {a, b} = editors(c)
      add(a)
      await(fn -> length(posted(b)) == 4 end)
      save(a)
      assert length(stored(c.entry)) == 3
      assert length(posted(a)) == 4
      change(b, heading(3), "Four by B")
      await(fn -> List.last(headings(a)) == "Four by B" end)
      ends_with(c, [a, b], ["One", "Two", "Three", "Four by B"])
    end

    # Holds a view's next save inside the context, before it writes, or with
    # `:before_save` when it has collected what it will write
    defp pause_write(view, at \\ :prepare_update) do
      test = self()

      :sys.replace_state(view.pid, fn state ->
        Process.put({:rows_test, at}, fn changeset ->
          send(test, {:writing, view.pid})

          receive do
            :write -> changeset
          after
            5_000 -> flunk("the write never went on")
          end
        end)

        state
      end)
    end

    for order <- [[:a, :b], [:b, :a]] do
      @tag order: order
      test "two saves at once write every row once, #{inspect(order)} first", c do
        {a, b} = editors(c)
        [first, second] = Enum.map(c.order, &%{a: a, b: b}[&1])
        add(first)
        change(first, heading(3), "Four")
        await(fn -> "Four" in headings(second) end)

        # The second writer adds a row the first one's save has not collected
        pause_write(first)
        saving = Task.async(fn -> save(first) end)
        pid = first.pid
        assert_receive {:writing, ^pid}, 5_000
        add(second)
        change(second, heading(4), "Five")
        next = Task.async(fn -> save(second) end)
        send(first.pid, :write)
        Task.await_many([saving, next], 15_000)

        ends_with(c, [a, b], ["One", "Two", "Three", "Four", "Five"])
      end
    end

    test "two saves at once of the one row two editors started are one row", c do
      {a, b} = editors(c)
      change(a, ["feature", "title"], "By A")
      await(fn -> params(b)["brochure"]["feature"]["title"] == "By A" end)
      pause_write(a)
      saving = Task.async(fn -> save(a) end)
      pid = a.pid
      assert_receive {:writing, ^pid}, 5_000
      change(b, ["feature", "title"], "By B")
      next = Task.async(fn -> save(b) end)
      send(a.pid, :write)
      Task.await_many([saving, next], 15_000)
      assert %{id: id, title: "By B"} = Repo.reload!(c.entry).feature
      change(a, ["feature", "title"], "By A, again")
      save(a)
      assert %{id: ^id, title: "By A, again"} = Repo.reload!(c.entry).feature
    end

    # `next` has stored its rows, or waits for the save before it
    defp stored_or_waiting(next, entry),
      do: await(fn -> not Process.alive?(next.pid) or :sys.get_state(session(entry)).turns != [] end)

    # A's save is on its way when B adds the row, and collects it
    test "a save that learns of a colleague's row as it collects holds back the next one", c do
      {a, b} = editors(c)
      a |> target() |> render_hook("save_redirect_target", %{})
      cid = cid_of(a, "#brochure_form-el")
      page = a |> params() |> put_in(["brochure", "title"], "Title by A") |> with_operation(a)
      pause_write(a)
      pid = a.pid
      :sys.suspend(pid)

      send(pid, %Phoenix.Socket.Message{
        topic: "lv:" <> a.id,
        event: "event",
        ref: nil,
        payload: %{"type" => "form", "event" => "save", "value" => Plug.Conn.Query.encode(page), "cid" => cid}
      })

      add(b)
      change(b, heading(3), "Four")
      :sys.resume(pid)
      assert_receive {:writing, ^pid}, 5_000

      add(b)
      change(b, heading(4), "Five")
      next = Task.async(fn -> save(b) end)
      stored_or_waiting(next, c.entry)
      send(pid, :write)
      Task.await(next, 15_000)
      settle(a)
      assert Repo.reload!(c.entry).title == "Title by A"
      ends_with(c, [a, b], ["One", "Two", "Three", "Four", "Five"])
    end

    # The title hides an input of the form as it is saved, so the save
    # collects again without that input
    test "a save that collects twice holds back the next one all the same", c do
      a = open(c.conns.a, c.entry, "conditional")
      b = open(c.conns.b, c.entry)
      change(a, heading(0), "One by A")
      await(fn -> hd(headings(b)) == "One by A" end)
      drawn = render(a)
      assert Map.has_key?(params(drawn)["brochure"], "subtitle")
      pause_write(a)
      a |> target() |> render_hook("save_redirect_target", %{})
      page = drawn |> params() |> put_in(["brochure", "title"], "Plain") |> with_operation(a)
      saving = Task.async(fn -> a |> element(@form) |> render_submit(page) end)
      pid = a.pid
      assert_receive {:writing, ^pid}, 5_000

      add(b)
      change(b, heading(3), "Four")
      next = Task.async(fn -> save(b) end)
      stored_or_waiting(next, c.entry)
      send(pid, :write)
      Task.await_many([saving, next], 15_000)
      assert Repo.reload!(c.entry).title == "Plain"
      ends_with(c, [a, b], ["One by A", "Two", "Three", "Four"])
    end

    test "a row and a text saved before stay as something else has written them since", c do
      {a, b} = editors(c)
      add(a)
      change(a, heading(3), "Four")
      change(a, heading(0), "One by A")
      save(a)
      [one, two, three, _] = stored(c.entry)
      write_outside(c.entry, sections: [%{one | heading: "One from elsewhere"}, two, three])
      change(a, heading(1), "Two by A")
      save(a)
      assert stored_headings(c.entry) == ["One from elsewhere", "Two by A", "Three"]
      for view <- [a, b], do: await(fn -> headings(view) == ["One from elsewhere", "Two by A", "Three"] end)
      save(b)
      assert stored_headings(c.entry) == ["One from elsewhere", "Two by A", "Three"]
    end

    test "a save that can't get its turn stores nothing, and keeps what was typed", c do
      {a, _} = editors(c)
      change(a, heading(0), "One by A")
      ref = EditSession.ref_for(c.entry)
      put_test_env(EditSession, turn_timeout: 50)
      assert :ok = EditSession.take_turn(ref, 1_000)
      save(a)
      assert stored_headings(c.entry) == ["One", "Two", "Three"]
      assert headings(a) == ["One by A", "Two", "Three"]
      EditSession.release_turn(ref)
      save(a)
      assert stored_headings(c.entry) == ["One by A", "Two", "Three"]
    end

    # The turn goes with the session. The colleague gets one from the next.
    test "a save whose session died before it wrote stores nothing over a colleague's rows", c do
      {a, b} = editors(c)
      change(a, heading(0), "One by A")
      await(fn -> hd(headings(b)) == "One by A" end)
      pause_write(a, :before_save)
      saving = Task.async(fn -> save(a) end)
      pid = a.pid
      assert_receive {:writing, ^pid}, 5_000

      kill_session(c.entry)
      await(fn -> session(c.entry) != nil end)
      add(b)
      change(b, heading(3), "Four")
      save(b)
      assert stored_headings(c.entry) == ["One by A", "Two", "Three", "Four"]
      send(pid, :write)
      Task.await(saving, 15_000)
      assert stored_headings(c.entry) == ["One by A", "Two", "Three", "Four"]

      await(fn -> length(posted(a)) == 4 end)
      change(a, heading(1), "Two by A")
      ends_with(c, [a, b], ["One by A", "Two by A", "Three", "Four"])
    end

    defp prepare(view, fun) do
      :sys.replace_state(view.pid, fn state ->
        Process.put({:rows_test, :prepare_update}, fun)
        state
      end)
    end

    test "a value the site's code drops stays unsaved, and in every form", c do
      {a, b} = editors(c)
      change(a, heading(0), "One by A")
      change(a, heading(1), "Two by A")

      prepare(a, fn changeset ->
        update_in(changeset.changes.sections, fn [one | rest] -> [Ecto.Changeset.delete_change(one, :heading) | rest] end)
      end)

      save(a)
      assert stored_headings(c.entry) == ["One", "Two by A", "Three"]
      for view <- [a, b], do: await(fn -> headings(view) == ["One by A", "Two by A", "Three"] end)
      save(b)
      assert stored_headings(c.entry) == ["One by A", "Two by A", "Three"]
    end

    test "rows the site's code sorts keep its order, and an unsaved one its neighbour", c do
      {a, b} = editors(c)
      change(a, heading(0), "Zebra")

      sort = fn changeset ->
        update_in(changeset.changes.sections, &Enum.sort_by(&1, fn row -> Ecto.Changeset.get_field(row, :heading) end))
      end

      prepare(a, fn changeset ->
        # Added while the save runs
        insert(b, 2)
        sort.(changeset)
      end)

      save(a)
      assert stored_headings(c.entry) == ["Three", "Two", "Zebra"]
      for view <- [a, b], do: await(fn -> headings(view) == ["Three", "Two", "", "Zebra"] end)
    end

    test "a row the site's code replaces is another row", c do
      {a, b} = editors(c)
      change(a, heading(1), "Two by A")

      prepare(a, fn changeset ->
        rows = [%RowsTest.Section{heading: "Replaced"} | tl(changeset.changes.sections)]
        Ecto.Changeset.put_embed(changeset, :sections, rows)
      end)

      save(a)
      assert stored_headings(c.entry) == ["Replaced", "Two by A", "Three"]
      for view <- [a, b], do: await(fn -> headings(view) == ["Replaced", "Two by A", "Three"] end)
    end
  end

  # It has the form as it was when it was last drawn, or when something it
  # waited for began
  describe "a component's copy of the rows from before a colleague's change" do
    test "removes nothing it didn't have, and changes what it changed", c do
      {a, b} = editors(c)
      held = form_source(a)
      add(b)
      change(b, heading(3), "Four by B")
      await(fn -> length(posted(a)) == 4 end)
      # A's browser has drawn the row, and says so
      change(a, ["title"], "Title by A")

      [one | rest] = Ecto.Changeset.get_embed(held, :sections)
      hand_back(a, Ecto.Changeset.put_embed(held, :sections, [Ecto.Changeset.change(one, heading: "One by A") | rest]))
      await(fn -> hd(headings(a)) == "One by A" end)
      ends_with(c, [a, b], ["One by A", "Two", "Three", "Four by B"])
    end

    test "takes out the row it leaves out, and no other", c do
      {a, b} = editors(c)
      held = form_source(a)
      add(b)
      change(b, heading(3), "Four by B")
      await(fn -> length(posted(a)) == 4 end)
      [one, _two, three] = Ecto.Changeset.get_embed(held, :sections)
      hand_back(a, Ecto.Changeset.put_embed(held, :sections, [one, three]))
      ends_with(c, [a, b], ["One", "Three", "Four by B"])
    end

    test "changes the row it replaces in what it changed alone", c do
      {a, b} = editors(c)
      held = form_source(a)
      [one | _] = Ecto.Changeset.get_embed(held, :sections)
      change(b, heading(0), "One by B")
      await(fn -> hd(headings(a)) == "One by B" end)
      change(a, ["title"], "Title by A")

      a.pid
      |> Phoenix.LiveView.send_update(BrandoAdmin.Components.Form,
        id: "brochure_form",
        action: :update_entries,
        field: :sections,
        op: {:replace, "id-#{hd(stored(c.entry)).id}", Ecto.Changeset.change(one, pages: 7)},
        base: BrandoAdmin.Components.Form.Rows.base(held)
      )

      for view <- [a, b], do: await(fn -> hd(posted(view))["pages"] == "7" end)
      ends_with(c, [a, b], ["One by B", "Two", "Three"])
      assert hd(stored(c.entry)).pages == 7
    end

    # Such a changeset says nothing of what the form showed
    test "built on its own entry leaves the lists it doesn't change alone", c do
      {a, b} = editors(c)
      remove(b, 1)
      add(b)
      change(b, heading(2), "Four by B")
      change(b, heading(0), "One by B")
      move(b, [2, 0, 1])
      await(fn -> headings(a) == ["Four by B", "One by B", "Three"] end)
      hand_back(a, Ecto.Changeset.change(c.entry, title: "Title by A"))
      for view <- [a, b], do: await(fn -> params(view)["brochure"]["title"] == "Title by A" end)
      ends_with(c, [a, b], ["Four by B", "One by B", "Three"])
    end

    test "built on its own entry adds rows and changes values, and removes and moves nothing", c do
      {a, b} = editors(c)
      add(b)
      change(b, heading(3), "Four by B")
      change(b, heading(1), "Two by B")
      remove(b, 2)
      save(b)
      await(fn -> headings(a) == ["One", "Two by B", "Four by B"] end)

      # Three is gone by now, Four is not in it, and One and Two have changed places
      [one, two, three] = c.entry.sections
      one = Ecto.Changeset.change(one, heading: "One by A")
      rows = [two, one, three, %RowsTest.Section{heading: "New by A"}]
      hand_back(a, c.entry |> Ecto.Changeset.change() |> Ecto.Changeset.put_embed(:sections, rows))
      await(fn -> hd(headings(a)) == "One by A" end)
      assert Enum.sort(headings(a)) == ["Four by B", "New by A", "One by A", "Two by B"]
      assert Enum.filter(headings(a), &(&1 != "New by A")) == ["One by A", "Two by B", "Four by B"]
      ends_with(c, [a, b], headings(a))
      assert unsaved(c.entry) == []
    end

    @tag feature: %{title: "Feature"}
    test "built on its own entry changes a one-to-one row, and never replaces or clears it", c do
      {a, b} = editors(c)
      own = &(c.entry |> Ecto.Changeset.change(title: &1) |> Ecto.Changeset.put_embed(:feature, &2))
      hand_back(a, own.("One", nil))
      hand_back(a, own.("Two", %{title: "Feature by A"}))
      feature = fn view -> params(view)["brochure"]["feature"]["title"] end
      for view <- [a, b], do: await(fn -> feature.(view) == "Feature by A" end)
      save(b)
      assert %{id: id, title: "Feature by A"} = Repo.reload!(c.entry).feature
      assert id == c.entry.feature.id
      assert unsaved(c.entry) == []
    end

    test "built on its own entry leaves a one-to-one row it has another for", c do
      terms = Ecto.UUID.generate()
      write_outside(c.entry, terms: %RowsTest.Terms{id: terms, signed_by: "Signed before"})
      {a, b} = editors(c, "terms")
      own = c.entry |> Ecto.Changeset.change(title: "Title by A")
      hand_back(a, Ecto.Changeset.put_embed(own, :terms, %RowsTest.Terms{signed_by: "Signed by A"}))
      await(fn -> params(b)["brochure"]["title"] == "Title by A" end)
      for view <- [a, b], do: assert(params(view)["brochure"]["terms"]["signed_by"] == "Signed before")
      change(b, ["terms", "accepted"], "true")
      save(b)
      assert %{title: "Title by A", terms: %{id: ^terms, signed_by: "Signed before"}} = Repo.reload!(c.entry)
      assert unsaved(c.entry) == []
    end
  end

  describe "after the session has died" do
    defp kill_session(entry) do
      pid = session(entry)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    end

    for first <- [:a, :b] do
      @tag first: first
      test "a row's old and new name are one row, whoever returns first (#{first})", c do
        {a, b} = editors(c)
        add(a)
        change(a, heading(3), "Four")
        await(fn -> "Four" in headings(b) end)
        drawn = render(b)
        # B hears nothing of the save: it knows the row by its first name
        hold(b)
        save(a)
        [_, _, _, %{id: id}] = stored(c.entry)
        if c.first == :b, do: hold(a)
        kill_session(c.entry)
        if c.first == :b, do: release(b)
        view = %{a: a, b: b}[c.first]
        await(fn -> session(c.entry) != nil and headings(view) == ["One", "Two", "Three", "Four"] end)
        release(if c.first == :b, do: a, else: b)
        change(b, ["sections", "3", "pages"], "7", drawn)
        for view <- [a, b], do: await(fn -> Enum.at(posted(view), 3)["pages"] == "7" end)
        ends_with(c, [a, b], ["One", "Two", "Three", "Four"], b)
        assert [_, _, _, %{id: ^id, pages: 7}] = stored(c.entry)
      end
    end

    # A knows the row by its id alone until B says that it is one it had
    test "a page drawn before a row got its other name keeps the row", c do
      b = open(c.conns.b, c.entry)
      add(b)
      change(b, heading(3), "Four")
      hold(b)
      kill_session(c.entry)
      [one, two, three] = c.entry.sections
      release(b)
      await(fn -> session(c.entry) != nil end)
      save(b)
      assert [_, _, _, %{id: id}] = stored(c.entry)
      hold(b)
      kill_session(c.entry)
      a = open(c.conns.a, c.entry)
      assert key(Enum.at(posted(a), 3)) == "id-#{id}"
      drawn = render(a)
      held = form_source(a)
      release(b)
      change(b, heading(3), "Four by B")
      await(fn -> List.last(headings(a)) == "Four by B" end)
      assert [one.id, two.id, three.id, id] == Enum.map(stored(c.entry), & &1.id)
      # A save names no input: it is compared with what the page had
      save(a, drawn)
      ends_with(c, [a, b], ["One", "Two", "Three", "Four by B"])
      hand_back(a, Ecto.Changeset.put_change(held, :title, "Title by A"))
      await(fn -> params(b)["brochure"]["title"] == "Title by A" end)
      ends_with(c, [a, b], ["One", "Two", "Three", "Four by B"])
    end

    # B's work was in A's row too, which went with A's page
    test "a returning page gives back its editor's own work alone", c do
      {a, b} = editors(c)
      add(a)
      change(a, heading(3), "Four by A")
      change(a, heading(0), "One by A")
      await(fn -> headings(b) == ["One by A", "Two", "Three", "Four by A"] end)
      change(b, ["sections", "3", "pages"], "44")
      change(b, heading(1), "Two by B")
      insert(b, 2)
      change(b, heading(2), "Between by B")
      page = render(b)
      close([a, b], c.entry)

      b = open(c.conns.b, c.entry)
      assert headings(b) == ["One", "Two", "Three"]
      returns(b, page)
      assert headings(b) == ["One", "Two by B", "Between by B", "Three"]
      notice = b |> element("[data-testid=loose-rows]") |> render()
      assert notice =~ "44"
      refute notice =~ "Four by A"
      save(b)
      assert stored_headings(c.entry) == ["One", "Two by B", "Between by B", "Three"]
    end
  end

  # A component of the site's own names an unsaved row with LiveView's number
  # alone. The session has the row by its key, and the page nothing to tell it by.
  test "a page of the site's own rows gets an unsaved one back, and is offered what it typed offline", c do
    b = open(c.conns.b, c.entry, "custom")
    row = BrandoAdmin.Components.Form.Input.SubformHelpers.new_row(%RowsTest.Section{heading: "New"})
    [one | rest] = Ecto.Changeset.get_embed(form_source(b), :sections)
    hand_back(b, Ecto.Changeset.put_embed(form_source(b), :sections, [one, row | rest]))
    await(fn -> headings(b) == ["One", "New", "Two", "Three"] end)
    change(b, heading(1), "New by B")
    page = render(b)
    refute Map.has_key?(Enum.at(posted(b), 1), "_key")
    close([b], c.entry)

    b = open(c.conns.b, c.entry, "custom")
    page_returns(b, page, "brochure_form", [typed_in_form(page, "brochure[sections][1][heading]", "New by B, offline")])
    assert headings(b) == ["One", "New by B", "Two", "Three"]
    b |> element("[data-testid=draft-notice] button", "Have a look") |> render_click()
    assert b |> element("[data-testid=draft-panel]") |> render() =~ "New by B, offline"
    save(b)
    assert stored_headings(c.entry) == ["One", "New by B", "Two", "Three"]
  end

  # The page of a form that an earlier release drew names no draft, and sends
  # its form
  test "what a page from before the upgrade has of its rows is kept as a copy, to restore", c do
    c.entry |> Ecto.Changeset.change(feature: %RowsTest.Feature{title: "Feature"}) |> Repo.update!()
    a = open(c.conns.a, c.entry)
    change(a, heading(0), "One by A")
    add(a)
    change(a, heading(3), "Four by A")
    move(a, [3, 0, 1, 2])
    change(a, ["feature", "title"], "Feature by A")
    page = a |> params() |> Map.drop(["_rows_rev", "__entry_draft"])
    close([a], c.entry)
    Repo.delete_all(Brando.Drafts.RecoveryDraft)

    a = open(c.conns.a, c.entry)
    # LiveView sends the form as the page had it, and then puts in it what is saved
    a |> target() |> render_hook("recover_form", Map.put(page, "_target", ["image_editor_upload"]))
    assert headings(a) == ["One", "Two", "Three"]
    main = a |> params() |> Plug.Conn.Query.encode()
    a |> target() |> render_hook("draft_capture", %{"main" => main, "generation" => 1, "request_id" => 1})
    assert_push_event(a, "b:draft-saved", %{request_id: 1})
    a |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    a |> element("button[phx-click=draft_restore]") |> render_click()
    settle(a)
    assert headings(a) == ["Four by A", "One by A", "Two", "Three"]
    save(a)
    assert %{sections: sections, feature: %{title: "Feature by A"}} = Repo.reload!(c.entry)
    assert Enum.map(sections, & &1.heading) == ["Four by A", "One by A", "Two", "Three"]
  end

  # B wrote in two rows and left, and A has taken one of them out since and saved
  test "what was written in a row that is gone is there to copy, and the rest goes back", c do
    {a, b} = editors(c)
    change(b, heading(0), "One by B")
    change(b, heading(1), "Two by B")
    await(fn -> hd(headings(a)) == "One by B" end)
    close([a, b], c.entry)
    a = open(c.conns.a, c.entry)
    remove(a, 0)
    save(a)

    b = open(c.conns.b, c.entry)
    look = fn -> b |> element("button", "Have a look") |> render_click() end
    look.()
    assert has_element?(b, "[data-testid=draft-stays]", "What some of this was in is gone")
    b |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    await(fn -> headings(b) == ["Two by B", "Three"] end)
    Brando.Test.EditSessionFlushes.flush_all()
    settle(b)

    # It is on the screen until its editor lets go of it
    assert has_element?(b, "[data-testid=loose-rows]", "One by B")
  end

  describe "typing offline" do
    test "in a row that has moved since goes into that row", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      move(a, [2, 0, 1])
      insert(a, 0)
      change(a, heading(0), "Zero")
      b = open(c.conns.b, c.entry)
      returns(b, page, [{1, "heading", "Two offline"}])
      ends_with(c, [a, b], ["Zero", "Three", "One", "Two offline"], b)
    end

    test "over what a colleague has typed there since is offered, and in a row they haven't goes in", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      move(a, [2, 0, 1])
      change(a, heading(2), "Two by A")
      b = open(c.conns.b, c.entry)
      returns(b, page, [{1, "heading", "Two offline", "Two"}, {0, "heading", "One offline", "One"}])
      for view <- [a, b], do: await(fn -> headings(view) == ["Three", "One offline", "Two by A"] end)
      # Not by the text a colleague has typed there
      assert b |> element("[data-testid=typed-over] a") |> render() =~ ">Sections, row 3 › Heading<"
      b |> element("[data-testid=typed-over] button[data-action=compare]") |> render_click()
      panel = b |> element("[data-testid=draft-panel]") |> render()
      for text <- ["Two offline", "Two by A"], do: assert(panel =~ text)

      b |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      ends_with(c, [a, b], ["Three", "One offline", "Two offline"], b)
    end

    test "back to what is saved, over what a colleague has typed there since, is offered", c do
      {a, b} = editors(c)
      change(a, heading(1), "Two by A")
      await(fn -> headings(b) == ["One", "Two by A", "Three"] end)
      page = render(b)
      kill_live(b)
      change(a, heading(1), "Two by A, again")
      b = open(c.conns.b, c.entry)
      returns(b, page, [{1, "heading", "Two", "Two by A"}])
      await(fn -> has_element?(b, "[data-testid=typed-over]") end)
      b |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
      ends_with(c, [a, b], ["One", "Two", "Three"], b)
    end

    test "is compared with the rows as they are there now, with what a colleague has in others", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      change(a, heading(1), "Two by A")
      change(a, heading(2), "Three by A")
      b = open(c.conns.b, c.entry)
      returns(b, page, [{1, "heading", "Two offline", "Two"}])
      await(fn -> has_element?(b, "[data-testid=typed-over]") end)
      b |> element("[data-testid=typed-over] button[data-action=compare]") |> render_click()
      panel = b |> element("[data-testid=draft-panel]") |> render() |> Floki.parse_fragment!()
      lines = Floki.find(panel, "del, ins")
      assert for(line <- lines, do: line |> Floki.text() |> String.trim()) == ["Two by A", "Two offline"]
    end

    test "in an input of a new row that nobody has been in asks nothing", c do
      {a, b} = editors(c)
      add(b)
      for view <- [a, b], do: await(fn -> length(headings(view)) == 4 end)
      page = render(b)
      kill_live(b)
      b = open(c.conns.b, c.entry)
      returns(b, page, [{3, "heading", "Four offline", ""}])
      refute has_element?(b, "[data-testid=typed-over]")
      for view <- [a, b], do: await(fn -> List.last(headings(view)) == "Four offline" end)
    end

    test "a row taken out offline goes, wherever it is by now", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      move(a, [2, 0, 1])
      b = open(c.conns.b, c.entry)
      returns(b, page, drop: 1)
      ends_with(c, [a, b], ["Three", "One"], b)
    end

    test "a row taken out offline stays when a colleague has typed in it since, until its editor has seen that", c do
      {a, b} = editors(c)
      change(a, heading(2), "Three by A")
      await(fn -> headings(b) == ["One", "Two", "Three by A"] end)
      page = render(b)
      kill_live(b)
      change(a, heading(1), "Two by A")
      b = open(c.conns.b, c.entry)
      returns(b, page, drop: 1, drop: 2)
      for view <- [a, b], do: await(fn -> headings(view) == ["One", "Two by A"] end)

      notice = b |> element("[data-testid=typed-over] h2") |> render() |> Floki.parse_fragment!() |> Floki.text()
      assert notice =~ ~r/changed Sections, row 2.* while you were away/
      b |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
      ends_with(c, [a, b], ["One"], b)
    end

    @tag sections: [%{heading: "One"}, %{heading: "Two", links: [%{label: "2a"}]}, %{heading: "Three"}]
    test "a row is taken out in the place of all there was in it when that was asked for", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      change(a, heading(1), "Two by A")
      b = open(c.conns.b, c.entry)
      returns(b, page, drop: 1)
      await(fn -> has_element?(b, "[data-testid=typed-over]") end)

      use = fn -> b |> element("[data-testid=typed-over] button[data-action=use]") |> render_click() end
      # In a row of its own that nobody had been in, before the page has heard of it
      [_, %{links: [link]} = two, _] = c.entry.sections
      [%{id: user_id} | _] = c.users
      {:ok, session, _, _} = EditSession.join_text(EditSession.ref_for(c.entry), user_id: user_id, form: :brochure_form)
      key = {:leaf, [:sections, "id-#{two.id}", :links], "id-#{link.id}", :label}
      edit = %{key: key, value: "2a by A", initial: "2a", source: :input, identity: nil}
      typed = {:"$gen_call", {self(), make_ref()}, {:text, self(), {:fields, [edit]}}}
      in_order(c.entry, [fn -> send(session, typed) end, use])
      for view <- [a, b], do: await(fn -> headings(view) == ["One", "Two by A", "Three"] end)
      await(fn -> has_element?(b, "[data-testid=typed-over]") end)
      use.()
      ends_with(c, [a, b], ["One", "Three"], b)
    end

    # A component has written what another form has the input for, which stays in this one
    test "a row goes though this form alone holds something in it", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      change(a, heading(1), "Two by A")
      b = open(c.conns.b, c.entry)
      returns(b, page, drop: 1)
      await(fn -> has_element?(b, "[data-testid=typed-over]") end)
      [one, two, three] = BrandoAdmin.Components.Form.Input.SubformHelpers.current_entries(form_source(b), :sections)
      sections = [one, Ecto.Changeset.change(two, color: "#123456"), three]
      hand_back(b, Ecto.Changeset.put_embed(form_source(b), :sections, sections))
      settle(b)
      assert b |> form_source() |> Ecto.Changeset.get_field(:sections) |> Enum.at(1) |> Map.fetch!(:color) == "#123456"
      refute inspect(EditSession.text(session(c.entry), :operations)) =~ "#123456"

      b |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
      ends_with(c, [a, b], ["One", "Three"], b)
    end

    test "a row taken out offline stays when a colleague has saved another text in it", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      change(a, heading(1), "Two by A")
      save(a)
      b = open(c.conns.b, c.entry)
      returns(b, page, drop: 1)
      assert headings(b) == ["One", "Two by A", "Three"]
      assert has_element?(b, "[data-testid=typed-over]")
    end

    test "what was done in the rows offline is shown to copy when nothing of it can be stored", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      for {index, heading} <- [{0, "One by A"}, {1, "Two by A"}], do: change(a, heading(index), heading)
      b = storing_nothing(fn -> open(c.conns.b, c.entry) end)
      returns(b, page, [{0, "heading", "One offline", "One"}, drop: 1])
      assert headings(b) == ["One by A", "Two by A", "Three"]

      notice = b |> element("[data-testid=late-text]") |> render()
      titles = for title <- notice |> Floki.parse_fragment!() |> Floki.find("h3"), do: Floki.text(title)
      assert titles == ["Sections, row 1 › Heading", "Sections, row 2"]
      assert notice =~ "One offline"
    end

    test "a drag made offline leaves a colleague's in the same list as it is", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      move(a, [1, 2, 0])
      b = open(c.conns.b, c.entry)
      returns(b, page, sort: [2, 0, 1])
      ends_with(c, [a, b], ["Three", "Two", "One"], b)
    end

    @tag sections: for(heading <- ~w(A B C D), do: %{heading: heading})
    test "a drag made offline in a list its editor had dragged in moves that row alone", c do
      {a, b} = editors(c)
      move(b, [3, 0, 1, 2])
      for view <- [a, b], do: await(fn -> headings(view) == ~w(D A B C) end)
      page = render(b)
      kill_live(b)
      move(a, [3, 0, 1, 2])
      b = open(c.conns.b, c.entry)
      assert headings(b) == ~w(C D A B)
      returns(b, page, sort: [2, 0, 1, 3])
      for view <- [a, b], do: await(fn -> headings(view) == ~w(B C D A) end)
    end

    @tag sections: for(heading <- ~w(A B C D), do: %{heading: heading})
    test "in rows of a list that was dragged in too is in each row, among those a colleague moved meanwhile", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      # The one that is dragged offline as well, and one that is typed in
      move(a, [3, 0, 1, 2])
      move(a, [1, 0, 3, 2])
      await(fn -> headings(a) == ~w(A D C B) end)
      b = open(c.conns.b, c.entry)

      returns(b, page, [
        {0, "heading", "A offline"},
        {:sort, [2, 0, 1, 3]},
        {3, "heading", "D offline"},
        {2, "heading", "C offline"}
      ])

      ends_with(c, [a, b], ["C offline", "A offline", "D offline", "B"], b)
    end

    test "a drag made offline moves the row among those there are now", c do
      {a, b} = editors(c)
      page = render(b)
      kill_live(b)
      add(a)
      change(a, heading(3), "Four")
      b = open(c.conns.b, c.entry)
      returns(b, page, sort: [2, 0, 1])
      for view <- [a, b], do: await(fn -> hd(headings(view)) == "Three" and "Four" in headings(view) end)
      save(b)
      assert Enum.sort(stored_headings(c.entry)) == ["Four", "One", "Three", "Two"]
      assert hd(stored_headings(c.entry)) == "Three"
    end

    @tag sections: for(n <- 1..20, do: %{heading: "Section #{n}"})
    test "in many rows comes back in one go: the form is cast no more often than for one", c do
      view = open(c.conns.a, c.entry)
      page = render(view)
      kill_live(view)

      [one, many] =
        for rows <- [1, 20] do
          view = open(c.conns.a, c.entry)
          :erlang.trace_pattern({Brochure, :changeset, 3}, true, [:local])
          1 = :erlang.trace(view.pid, true, [:call])
          returns(view, page, for(n <- 0..(rows - 1), do: {n, "heading", "Offline #{n}"}))
          assert Enum.take(headings(view), rows) == for(n <- 0..(rows - 1), do: "Offline #{n}")
          pid = view.pid
          delivered = :erlang.trace_delivered(pid)
          assert_receive {:trace_delivered, ^pid, ^delivered}
          kill_live(view)
          casts(pid)
        end

      assert one > 0
      assert many == one
    end
  end

  # How often a traced form has been cast
  defp casts(pid) do
    receive do
      {:trace, ^pid, :call, {Brochure, :changeset, _args}} -> 1 + casts(pid)
    after
      0 -> 0
    end
  end

  # One tab per user edits. What the other one had typed and not heard is
  # stored goes to the tab that takes over, and what it typed offline to a draft
  describe "another tab of the editor's" do
    defp tab(c, name) do
      params = %{"brando_tab" => name, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
      c.conns.a |> put_connect_params(params) |> open(c.entry)
    end

    defp mode(view), do: :sys.get_state(view.pid).socket.assigns.tab_access.mode

    test "takes over the text that had not left the first one", c do
      first = tab(c, "first")
      colleague = open(c.conns.b, c.entry)
      change(first, heading(0), "One by A")
      second = tab(c, "second")
      move(colleague, [2, 0, 1])
      await(fn -> headings(first) == ["Three", "One by A", "Two"] end)

      typed =
        typed_input("brochure[sections][2][heading]", "Two, not sent", rows: [first |> posted() |> Enum.at(2) |> key()])

      second |> element(~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])) |> render_click()
      assert_push_event(first, "b:recovery", %{release: true}, 5_000)
      hand_typing(first, "brochure_form", [typed])
      await(fn -> mode(second) == :editing end)
      for view <- [second, colleague], do: await(fn -> headings(view) == ["Three", "One by A", "Two, not sent"] end)
      save(second)
      assert stored_headings(c.entry) == ["Three", "One by A", "Two, not sent"]
    end

    test "is offered what the first one typed offline in a row, to put in that row", c do
      first = tab(c, "first")
      page = render(first)
      kill_live(first)
      second = tab(c, "second")
      await(fn -> mode(second) == :editing end)
      move(second, [2, 0, 1])
      # The first comes back, and edits no more
      first = tab(c, "first")
      await(fn -> mode(first) != :editing end)
      returns(first, page, [{1, "heading", "Two offline"}])
      draft = Enum.find(drafts(hd(c.users)), &(inspect(for edit <- &1.edits, do: edit.value) =~ "Two offline"))
      settle(second)
      assert headings(second) == ["Three", "One", "Two"]
      assert stored_headings(c.entry) == ["One", "Two", "Three"]

      second |> target() |> render_click("draft_restore", %{"id" => draft.id})
      await(fn -> headings(second) == ["Three", "One", "Two offline"] end)
    end
  end

  describe "a form that has less" do
    test "without the list leaves what others have pending in it, and what is stored", c do
      a = open(c.conns.a, c.entry)
      b = open(c.conns.b, c.entry, "title_only")
      change(a, heading(0), "One by A")
      add(a)
      change(b, ["title"], "Title by B")
      save(b)
      assert %{title: "Title by B"} = Repo.reload!(c.entry)
      assert stored_headings(c.entry) == ["One", "Two", "Three"]
      await(fn -> params(a)["brochure"]["title"] == "Title by B" end)
      assert headings(a) == ["One by A", "Two", "Three", ""]
      change(a, heading(3), "Four")
      ends_with(c, [a], ["One by A", "Two", "Three", "Four"])
    end

    test "with an input locked saves the others, and leaves a new row whole until someone may write it", c do
      a = open(c.conns.a, c.entry)
      b = open(c.conns.b, c.entry, "locked_pages")
      change(a, ["sections", "0", "pages"], "10")
      change(a, heading(1), "Two by A")
      add(a)
      change(a, heading(3), "Four")
      change(a, ["sections", "3", "pages"], "40")
      await(fn -> headings(b) == ["One", "Two by A", "Three", "Four"] end)
      # The value of a locked input is not B's to see before it is stored
      assert Enum.at(posted(b), 0)["pages"] in [nil, ""]
      save(b)
      assert Enum.map(stored(c.entry), &{&1.heading, &1.pages}) == [{"One", nil}, {"Two by A", nil}, {"Three", nil}]
      assert headings(a) == ["One", "Two by A", "Three", "Four"]
      save(a)

      assert Enum.map(stored(c.entry), &{&1.heading, &1.pages}) == [
               {"One", 10},
               {"Two by A", nil},
               {"Three", nil},
               {"Four", 40}
             ]
    end

    @tag mode: :groups
    test "an editor who may no longer change the entry keeps their rows to themselves", c do
      reader = Users.insert_user(permissions: ~w(brando.admin.access brando.rows_test.brochure.read))
      group = Users.grant_permissions(reader, ["brando.rows_test.brochure.update"])
      a = open(c.conns.a, c.entry)
      b = Phoenix.ConnTest.build_conn() |> log_in_user(reader) |> open(c.entry)
      change(b, heading(0), "One by B")
      await(fn -> hd(headings(a)) == "One by B" end)

      # B's form closes with the first message it gets from then on
      path = ["brochure" | heading(1)]
      typed = b |> params() |> put_in(path, "Two by B") |> Map.put("_target", path) |> with_operation(b)
      form = cid_of(b, "#brochure_form-el")
      ignore_authority_news(b)

      queue_last_events(b, fn push ->
        Repo.delete!(Repo.get_by!(Brando.Authorization.Membership, group_id: group.id, user_id: reader.id))
        push.(form, "hook", "validate", typed)
      end)

      send(b.pid, :a_message)
      assert closed_page(b) =~ "closed-notice"
      settle(a)
      assert headings(a) == ["One by B", "Two", "Three"]
    end
  end

  describe "an input that isn't stored" do
    defp terms(view), do: params(view)["brochure"]["terms"]

    test "keeps its value, validates the row, and is asked for again after the save", c do
      a = open(c.conns.a, c.entry, "terms")
      b = open(c.conns.b, c.entry, "terms")
      change(a, ["terms", "signed_by"], "Signed by A")
      save(a)
      assert Repo.reload!(c.entry).terms == nil
      change(a, ["terms", "accepted"], "true")
      for view <- [a, b], do: await(fn -> terms(view)["accepted"] == "true" end)
      save(a)
      assert %{signed_by: "Signed by A"} = Repo.reload!(c.entry).terms
      for view <- [a, b], do: await(fn -> terms(view)["accepted"] in ["false", nil] end)
      assert unsaved(c.entry) == []
    end
  end

  # The page shows it there at once, or when its editor leaves (`Presence/theirs.js`)
  test "a colleague's change is drawn in the input one is in, wherever its row is by then", c do
    {a, b} = editors(c)

    [root | path] = FormRows.input_path(params(a), ["brochure" | heading(1)])
    name = root <> Enum.map_join(path, &"[#{&1}]")
    drawn = fn -> a |> render() |> Floki.parse_document!() |> Floki.attribute("[name='#{name}']", "value") end

    a |> target() |> render_hook("focus", %{"field" => name})
    change(b, heading(1), "Two by B")
    await(fn -> drawn.() == ["Two by B"] end)
    remove(b, 0)
    await(fn -> headings(a) == ["Two by B", "Three"] end)
    change(b, heading(0), "Two, on")
    await(fn -> drawn.() == ["Two, on"] end)
  end

  # The rows of a list that an app draws go by their places, and so do the names of their inputs
  test "the lock of the input one is in follows its row", c do
    {a, b} = editors(c, "custom")
    a |> target() |> render_hook("focus", %{"field" => "brochure[sections][1][heading]"})
    assert_push_event(b, "b:set_active_field", %{field: "brochure[sections][1][heading]"})
    move(b, [1, 0, 2])
    assert_push_event(b, "b:set_active_field", %{field: "brochure[sections][0][heading]"})
  end

  test "a row that is marked as deleted goes, wherever the mark comes from", c do
    {a, b} = editors(c, "custom")
    marked = &put_in(&1, ["brochure", "sections", "1", "marked_as_deleted"], "true")
    path = ["brochure", "sections", "1", "marked_as_deleted"]
    a |> target() |> render_hook("validate", a |> params() |> marked.() |> Map.put("_target", path) |> with_operation(a))
    for view <- [a, b], do: await(fn -> headings(view) == ["One", "Three"] end)
    [one, three] = BrandoAdmin.Components.Form.Input.SubformHelpers.current_entries(form_source(b), :sections)
    three = Ecto.Changeset.put_change(three, :marked_as_deleted, true)
    hand_back(b, Ecto.Changeset.put_embed(form_source(b), :sections, [one, three]))
    for view <- [a, b], do: await(fn -> headings(view) == ["One"] end)
    save(a)
    assert stored_headings(c.entry) == ["One"]
  end

  # The register keys of what the session holds and nobody has stored
  defp unsaved(entry) do
    operations = EditSession.text(session(entry), :operations)
    for {key, %{pending?: true}} <- operations, do: key
  end

  test "a value nobody else may read isn't shown again when its row has gone", c do
    a = open(c.conns.a, c.entry, "terms")
    b = open(c.conns.b, c.entry, "terms")
    change(a, ["terms", "signed_by"], "Signed by A")
    change(a, ["terms", "code"], "a-secret-code")
    change(a, ["terms", "accepted"], "true")
    await(fn -> terms(b)["signed_by"] == "Signed by A" end)
    hand_back(b, Ecto.Changeset.put_embed(form_source(b), :terms, nil))
    await(fn -> has_element?(a, "[data-testid=loose-rows]", "Signed by A") end)
    refute has_element?(a, "[data-testid=loose-rows]", "a-secret-code")
  end

  test "two editors write two languages of one input", c do
    {a, b} = editors(c)
    [language, other | _] = posted(a) |> hd() |> Map.fetch!("note") |> Map.keys()
    drawn = render(b)
    change(a, ["sections", "0", "note", language], "By A")
    change(b, ["sections", "0", "note", other], "By B", drawn)
    for view <- [a, b], do: await(fn -> hd(posted(view))["note"] == %{language => "By A", other => "By B"} end)
    save(a)
    assert hd(stored(c.entry)).note == %{language => "By A", other => "By B"}
  end

  # The browser writes it into its own input, and sends it with the heading
  describe "a slug that follows the heading of its row" do
    @describetag sections: [%{heading: "One"}, %{heading: "Two", slug: "two"}]

    defp slugs(view), do: Enum.map(posted(view), & &1["slug"])

    defp type_heading(view, index, heading, slug) do
      row = ["brochure", "sections", to_string(index)]
      event = view |> params() |> put_in(row ++ ["heading"], heading) |> put_in(row ++ ["slug"], slug)
      view |> target() |> render_hook("validate", event |> Map.put("_target", row ++ ["heading"]) |> with_operation(view))
    end

    test "is saved with it, and follows until someone writes one", c do
      {a, b} = editors(c, "slugs")
      type_heading(a, 0, "One by", "one-by")
      for view <- [a, b], do: await(fn -> slugs(view) == ["one-by", "two"] end)
      type_heading(a, 0, "One by A", "one-by-a")
      for view <- [a, b], do: await(fn -> slugs(view) == ["one-by-a", "two"] end)

      change(b, ["sections", "0", "slug"], "by-hand")
      type_heading(a, 0, "One by A again", "one-by-a-again")
      for view <- [a, b], do: await(fn -> headings(view) == ["One by A again", "Two"] end)
      for view <- [a, b], do: await(fn -> slugs(view) == ["by-hand", "two"] end)
      save(a)
      assert [%{heading: "One by A again", slug: "by-hand"}, %{slug: "two"}] = stored(c.entry)
      assert unsaved(c.entry) == []
    end

    test "leaves one that was stored, and starts with a new row", c do
      {a, b} = editors(c, "slugs")
      type_heading(a, 1, "Two by A", "two-by-a")
      add(b)
      type_heading(b, 2, "Three by B", "three-by-b")
      for view <- [a, b], do: await(fn -> headings(view) == ["One", "Two by A", "Three by B"] end)
      for view <- [a, b], do: await(fn -> slugs(view) == ["", "two", "three-by-b"] end)
      save(a)
      assert [%{slug: nil}, %{slug: "two"}, %{slug: "three-by-b"}] = stored(c.entry)
    end

    test "follows what its editor typed offline too", c do
      {a, b} = editors(c, "slugs")
      type_heading(a, 0, "One by", "one-by")
      await(fn -> slugs(b) == ["one-by", "two"] end)
      page = render(a)
      key = a |> posted() |> hd() |> key()
      kill_live(a)
      a = open(c.conns.a, c.entry, "slugs")
      slug = %{"brochure[sections][0][slug]" => "one-by-a"}
      typed = typed_input("brochure[sections][0][heading]", "One by A", rows: [key], follows: slug)
      page_returns(a, page, "brochure_form", [typed])
      for view <- [a, b], do: await(fn -> slugs(view) == ["one-by-a", "two"] end)
      save(a)
      assert [%{heading: "One by A", slug: "one-by-a"}, _] = stored(c.entry)
    end
  end

  describe "a colour with a default" do
    @describetag sections: [%{heading: "One"}, %{heading: "Two", color: "#112233"}]

    defp colors(view), do: Enum.map(posted(view), & &1["color"])

    test "has it in a new row, until someone picks or clears it", c do
      {a, b} = editors(c, "colors")
      for _ <- 1..2, do: add(a)
      for view <- [a, b], do: await(fn -> colors(view) == ["", "#112233", "#00ff00", "#00ff00"] end)
      change(b, ["sections", "1", "color"], "")
      change(b, ["sections", "3", "color"], "")
      for view <- [a, b], do: await(fn -> colors(view) == ["", "", "#00ff00", ""] end)
      for {name, index} <- Enum.with_index(~w(One Two Three Four)), do: change(b, heading(index), "#{name} by B")
      for view <- [a, b], do: await(fn -> List.last(headings(view)) == "Four by B" end)
      for view <- [a, b], do: assert(colors(view) == ["", "", "#00ff00", ""])
      save(a)
      assert Enum.map(stored(c.entry), & &1.color) == [nil, nil, "#00ff00", nil]

      # Opened anew, and saved again
      third = open(c.conns.third, c.entry, "colors")
      assert colors(third) == ["", "", "#00ff00", ""]
      save(third)
      assert Enum.map(stored(c.entry), & &1.color) == [nil, nil, "#00ff00", nil]
    end
  end

  # Nothing in a row without an id says whether it is stored
  describe "a colour with a default, in a row without an id" do
    @describetag chapters: [%{heading: "One"}, %{heading: "Two", color: "#112233"}]

    defp chapter_colors(view), do: Enum.map(posted(view, "chapters"), & &1["color"])
    defp add_chapter(view), do: view |> element("#brochure_chapters-table .add-entry-button") |> render_click()

    test "has it in a new row, until someone clears it, and a stored one is as it is", c do
      {a, b} = editors(c, "chapters")
      shown = fn colors -> for view <- [a, b], do: await(fn -> chapter_colors(view) == colors end) end
      shown.(["", "#112233"])
      add_chapter(a)
      shown.(["", "#112233", "#00ff00"])
      change(b, ["chapters", "2", "heading"], "Three")
      change(b, ["chapters", "1", "color"], "")
      shown.(["", "", "#00ff00"])
      add_chapter(b)
      shown.(["", "", "#00ff00", "#00ff00"])
      change(a, ["chapters", "3", "color"], "")
      change(a, ["chapters", "3", "heading"], "Four")
      shown.(["", "", "#00ff00", ""])
      save(b)

      stored = fn -> Enum.map(Repo.reload!(c.entry).chapters, & &1.color) end
      assert stored.() == [nil, nil, "#00ff00", nil]
      shown.(["", "", "#00ff00", ""])
      third = open(c.conns.third, c.entry, "chapters")
      assert chapter_colors(third) == ["", "", "#00ff00", ""]
      save(third)
      assert stored.() == [nil, nil, "#00ff00", nil]
    end

    test "has it in the row a new entry starts with, and in the first one added", c do
      {view, _} = live_form(c.conns.a, "/admin/brochures/create/chapters", "brochure_form")
      assert chapter_colors(view) == ["#00ff00"]
      add_chapter(view)
      assert chapter_colors(view) == ["#00ff00", "#00ff00"]
      change(view, ["chapters", "1", "color"], "")
      assert chapter_colors(view) == ["#00ff00", ""]
      change(view, ["title"], "Coloured")
      assert chapter_colors(view) == ["#00ff00", ""]
      view |> element(@form) |> render_submit(params(view))
      assert %{chapters: [%{color: "#00ff00"}, %{color: nil}]} = Repo.get_by!(Brochure, title: "Coloured")
    end
  end

  # As in the entry's own inputs: what the form doesn't show isn't saved
  test "what was typed in an input the row then hides waits until it is shown again", c do
    {a, b} = editors(c)
    change(a, ["sections", "0", "kind"], "link")
    await(fn -> Map.has_key?(hd(posted(b)), "target") end)
    change(b, ["sections", "0", "target"], "https://example.com")
    change(a, ["sections", "0", "kind"], "page")
    for view <- [a, b], do: await(fn -> not Map.has_key?(hd(posted(view)), "target") end)
    save(a)
    assert %{kind: "page", target: nil} = hd(stored(c.entry))
    change(a, ["sections", "0", "kind"], "link")
    for view <- [a, b], do: await(fn -> hd(posted(view))["target"] == "https://example.com" end)
    save(b)
    assert %{kind: "link", target: "https://example.com"} = hd(stored(c.entry))
  end

  # The section every new brochure starts with, and what a section starts with
  test "nobody is shown what they didn't type when a row is removed", c do
    params = %{"brando_tab" => "one", "brando_tab_seq" => 1}
    conn = put_connect_params(c.conns.a, params)
    {view, _} = live_form(conn, "/admin/brochures/create/starting", "brochure_form")
    assert headings(view) == ["Contents"]
    remove(view, 0)
    refute has_element?(view, "[data-testid=loose-rows]")

    {a, b} = editors(c)

    row =
      %RowsTest.Section{}
      |> Ecto.Changeset.change(heading: "Starting text")
      |> BrandoAdmin.Components.Form.Input.SubformHelpers.new_row()

    Phoenix.LiveView.send_update(a.pid, BrandoAdmin.Components.Form,
      id: "brochure_form",
      action: :update_changeset,
      changeset: Ecto.Changeset.put_embed(form_source(a), :sections, c.entry.sections ++ [row])
    )

    for view <- [a, b], do: await(fn -> List.last(headings(view)) == "Starting text" end)
    remove(b, 3)
    await(fn -> length(posted(a)) == 3 end)
    refute has_element?(a, "[data-testid=loose-rows]")
  end

  test "an invalid value keeps its error through a move, a colleague's change and a new session", c do
    {a, b} = editors(c)
    invalid? = fn view, index -> has_element?(view, row(view, index) <> " .field-error") end
    change(a, ["sections", "1", "pages"], "abc")
    await(fn -> Enum.at(posted(b), 1)["pages"] == "abc" end)
    assert invalid?.(a, 1)
    move(b, [1, 0, 2])
    await(fn -> headings(a) == ["Two", "One", "Three"] end)
    change(b, heading(0), "Two by B")
    kill_session(c.entry)
    await(fn -> session(c.entry) != nil and hd(headings(a)) == "Two by B" end)
    assert hd(posted(a))["pages"] == "abc"
    assert invalid?.(a, 0)
    save(a)
    assert stored_headings(c.entry) == ["One", "Two", "Three"]
    change(a, ["sections", "0", "pages"], "5")
    save(a)
    assert %{heading: "Two by B", pages: 5} = hd(stored(c.entry))
  end

  test "a revision opened while a colleague edits takes the rows it had, and the colleague keeps theirs", c do
    {a, b} = editors(c)
    change(b, heading(0), "One by B")
    await(fn -> hd(headings(a)) == "One by B" end)
    [one, two, _] = c.entry.sections
    a = open_revision(a, %{c.entry | sections: [%{two | heading: "Two then"}, one]})
    assert headings(a) == ["Two then", "One"]
    change(b, heading(2), "Three by B")
    settle(a)
    assert headings(a) == ["Two then", "One"]
    assert headings(b) == ["One by B", "Two", "Three by B"]
    change(a, heading(1), "One now")
    save(a)
    assert stored_headings(c.entry) == ["Two then", "One now"]
  end

  describe "an author's draft" do
    test "holds their rows and text, and nothing of a colleague's", c do
      {a, b} = editors(c)
      change(b, heading(0), "One by B")
      add(b)
      change(b, heading(3), "Four by B")
      await(fn -> length(posted(a)) == 4 end)
      change(a, heading(1), "Two by A")
      change(a, ["sections", "3", "pages"], "44")
      insert(a, 2)
      change(a, heading(2), "Between by A")
      assert [draft] = drafts(hd(c.users))
      refute inspect(for edit <- draft.edits, do: {edit.address, edit.value, edit.label}) =~ "by B"

      close([a, b], c.entry)
      a = open(c.conns.a, c.entry)
      a |> target() |> render_click("draft_open", %{})
      panel = a |> element("[data-testid=draft-panel]") |> render()
      assert panel =~ "Between by A"
      assert panel =~ "44"
      refute panel =~ "by B"
      a |> target() |> render_click("draft_restore", %{"id" => draft.id})
      await(fn -> headings(a) == ["One", "Two by A", "Between by A", "Three"] end)
      assert a |> element("[data-testid=loose-rows]") |> render() =~ "44"
      save(a)
      assert stored_headings(c.entry) == ["One", "Two by A", "Between by A", "Three"]
    end

    # What a colleague has done to the same rows since stays
    test "is restored onto the rows there are now", c do
      {a, b} = editors(c)
      change(a, heading(2), "Three by A")
      move(a, [2, 0, 1])
      assert [draft] = drafts(hd(c.users))
      close([a, b], c.entry)

      {a, b} = editors(c)
      change(b, heading(0), "One by B")
      insert(b, 1)
      change(b, heading(1), "New by B")
      await(fn -> headings(a) == ["One by B", "New by B", "Two", "Three"] end)
      a |> target() |> render_click("draft_restore", %{"id" => draft.id})
      await(fn -> headings(a) == ["Three by A", "One by B", "New by B", "Two"] end)
      ends_with(c, [a, b], ["Three by A", "One by B", "New by B", "Two"])
    end
  end

  # A component of the site's own draws the rows and the links in them, with
  # Ecto's sort and drop params alone
  describe "a list in a row" do
    @describetag sections: [
                   %{heading: "One", links: [%{label: "1a"}, %{label: "1b"}]},
                   %{heading: "Two", links: [%{label: "2a"}, %{label: "2b"}]}
                 ]

    defp labels(view) do
      for row <- posted(view) do
        case row["links"] do
          %{} = links -> links |> Enum.sort_by(&String.to_integer(elem(&1, 0))) |> Enum.map(&elem(&1, 1)["label"])
          _ -> []
        end
      end
    end

    defp stored_labels(entry), do: Enum.map(stored(entry), fn row -> Enum.map(row.links, & &1.label) end)

    test "keeps its links through changes to it and to the row around it", c do
      {a, b} = editors(c, "custom")
      drawn = render(b)
      move(a, [1, 0])
      await(fn -> headings(b) == ["Two", "One"] end)
      # B's page is from before the move: link 2b, in what was the second row
      change(b, ["sections", "1", "links", "1", "label"], "2b by B", drawn)
      for view <- [a, b], do: await(fn -> labels(view) == [["2a", "2b by B"], ["1a", "1b"]] end)

      path = ["sections", "0", "sort_links_ids"]
      change(a, path, ["1", "0"])
      for view <- [a, b], do: await(fn -> labels(view) == [["2b by B", "2a"], ["1a", "1b"]] end)
      change(b, ["sections", "1", "drop_links_ids"], ["0"])
      for view <- [a, b], do: await(fn -> labels(view) == [["2b by B", "2a"], ["1b"]] end)
      save(a)
      assert stored_labels(c.entry) == [["2b by B", "2a"], ["1b"]]
      assert stored_headings(c.entry) == ["Two", "One"]
    end

    # Revision 1 is from before links had a label, and its second section from
    # before sections had links. It has neither the last link nor the last section.
    @tag sections: [
           %{heading: "One", links: [%{label: "1a"}, %{label: "1b"}]},
           %{heading: "Two", links: [%{label: "2a"}, %{label: "2b"}]},
           %{heading: "Three", links: [%{label: "3a"}]}
         ]
    test "leaves a colleague's unsaved work in what the rows of a revision lack", c do
      {a, b} = editors(c, "custom")
      label = fn row, link -> ["sections", "#{row}", "links", "#{link}", "label"] end
      for {row, link} <- [{0, 0}, {0, 1}, {1, 0}, {2, 0}], do: change(b, label.(row, link), "By B")
      change(b, heading(0), "One by B")
      change(b, ["sections", "1", "drop_links_ids"], ["1"])
      await(fn -> labels(a) == [["By B", "By B"], ["By B"], ["By B"]] end)

      [one, two, _] = c.entry.sections
      revision = %{c.entry | sections: [%{one | links: [Map.delete(hd(one.links), :label)]}, Map.delete(two, :links)]}
      Brando.StoredVersions.revision!(c.entry, 1, fn _entry -> revision end)
      a = open_revision(a, 1)
      assert labels(a) == [["1a"], ["2a", "2b"]]
      change(a, heading(1), "Two in the copy")
      save(a)

      assert stored_labels(c.entry) == [["1a"], ["2a", "2b"]]
      assert stored_headings(c.entry) == ["One", "Two in the copy"]
      for view <- [a, b], do: await(fn -> labels(view) == [["By B"], ["By B"]] end)
      for view <- [a, b], do: assert(headings(view) == ["One", "Two in the copy"])
      save(b)
      assert stored_labels(c.entry) == [["By B"], ["By B"]]
    end

    # As a browser sends a row the component's own script has added
    defp add_in_page(view, path, index, params) do
      rows = get_in(params(view), ["brochure" | path]) || %{}
      rows = Enum.sort_by(rows, &String.to_integer(elem(&1, 0)))
      rows = rows |> Enum.map(&elem(&1, 1)) |> List.insert_at(index, params) |> Enum.with_index()
      rows = Map.new(rows, fn {row, index} -> {to_string(index), row} end)
      [name] = Map.keys(params)
      target = ["brochure" | path] ++ [to_string(index), name]
      event = view |> params() |> put_in(["brochure" | path], rows) |> Map.put("_target", target)
      view |> target() |> render_hook("validate", with_operation(event, view))
    end

    test "has a new link in a stored row once, however often it is saved", c do
      {a, b} = editors(c, "custom")
      add_in_page(a, ["sections", "0", "links"], 2, %{"label" => "1c"})
      for view <- [a, b], do: await(fn -> hd(labels(view)) == ["1a", "1b", "1c"] end)
      save(a)
      assert stored_labels(c.entry) == [["1a", "1b", "1c"], ["2a", "2b"]]
      for view <- [a, b], do: await(fn -> hd(labels(view)) == ["1a", "1b", "1c"] end)
      ids = hd(stored(c.entry)).links |> Enum.map(& &1.id)
      change(b, heading(1), "Two by B")
      save(b)
      assert stored_labels(c.entry) == [["1a", "1b", "1c"], ["2a", "2b"]]
      assert hd(stored(c.entry)).links |> Enum.map(& &1.id) == ids
    end

    test "gets a row its component adds between two others, which stay as they were", c do
      {a, b} = editors(c, "custom")
      add_in_page(a, ["sections"], 1, %{"heading" => "Between"})
      for view <- [a, b], do: await(fn -> headings(view) == ["One", "Between", "Two"] end)
      add_in_page(b, ["sections", "0", "links"], 1, %{"label" => "1ab"})
      for view <- [a, b], do: await(fn -> hd(labels(view)) == ["1a", "1ab", "1b"] end)
      save(a)
      assert stored_headings(c.entry) == ["One", "Between", "Two"]
      assert stored_labels(c.entry) == [["1a", "1ab", "1b"], [], ["2a", "2b"]]
    end

    test "comes back with its row in a draft, on what there is of them now", c do
      a = open(c.conns.a, c.entry, "custom")
      change(a, ["sections", "0", "links", "0", "label"], "1a by A")
      change(a, ["sections", "1", "links", "0", "label"], "2a by A")
      add_in_page(a, ["sections", "0", "links"], 2, %{"label" => "1c by A"})
      await(fn -> hd(labels(a)) == ["1a by A", "1b", "1c by A"] end)
      page = render(a)
      close([a], c.entry)
      # A colleague has taken out the second link and the second section
      [%{links: [link, _]} = one, _] = c.entry.sections
      by_b = %RowsTest.Link{id: Ecto.UUID.generate(), label: "By B"}
      write_outside(c.entry, sections: [%{one | links: [by_b, link]}])

      a = open(c.conns.a, c.entry, "custom")
      page_returns(a, page, "brochure_form")
      assert labels(a) == [["By B", "1a by A", "1c by A"]]
      # Its row is gone, and the text for its author to put elsewhere
      assert a |> element("[data-testid=loose-rows]") |> render() =~ "2a by A"
    end

    # Inputs a component writes by hand can name no row at all
    test "takes a change from inputs that say no more of a row than its place", c do
      {a, b} = editors(c, "custom")
      drawn = params(b)
      change(a, ["drop_sections_ids"], ["0"])
      for view <- [a, b], do: await(fn -> headings(view) == ["Two"] end)
      rows = drawn["brochure"]["sections"]

      rows =
        Map.new(rows, fn {index, row} -> {index, Map.take(row, ["heading"])} end) |> put_in(["1", "heading"], "Two by B")

      event = drawn |> put_in(["brochure", "sections"], rows) |> Map.put("_target", ["brochure" | heading(1)])
      b |> target() |> render_hook("validate", with_operation(event, b))
      for view <- [a, b], do: await(fn -> headings(view) == ["Two by B"] end)
    end

    test "goes with its row, and the text typed in it is shown to its author", c do
      {a, b} = editors(c, "custom")
      change(b, ["sections", "0", "links", "0", "label"], "1a by B")
      await(fn -> hd(hd(labels(a))) == "1a by B" end)
      change(a, ["drop_sections_ids"], ["0"])
      await(fn -> headings(b) == ["Two"] end)
      assert b |> element("[data-testid=loose-rows]") |> render() =~ "1a by B"
      save(b)
      assert stored_labels(c.entry) == [["2a", "2b"]]
    end

    # The form this editor has draws no links at all
    test "is left as it is by a form that doesn't draw it", c do
      a = open(c.conns.a, c.entry)
      b = open(c.conns.b, c.entry, "custom")
      change(b, ["sections", "0", "links", "1", "label"], "1b by B")
      change(a, heading(0), "One by A")
      await(fn -> hd(headings(b)) == "One by A" end)
      save(a)
      assert stored_headings(c.entry) == ["One by A", "Two"]
      assert stored_labels(c.entry) == [["1a", "1b"], ["2a", "2b"]]
      save(b)
      assert stored_labels(c.entry) == [["1a", "1b by B"], ["2a", "2b"]]
    end
  end

  # Nothing but its place, and what a save called it, tells one from another
  describe "a list without row ids in a row" do
    @describetag sections: [%{heading: "One", links: [%{label: "1a"}], colors: [%{name: "Ink"}, %{name: "Paper"}]}]
    @describetag chapters: [%{heading: "First", links: [%{label: "a"}, %{label: "b"}], colors: [%{name: "Sand"}]}]

    defp colors(view, field, name \\ "colors") do
      case hd(posted(view, field))[name] do
        %{} = rows -> rows |> Enum.sort_by(&String.to_integer(elem(&1, 0))) |> Enum.map(&elem(&1, 1)["name"])
        _ -> []
      end
    end

    defp stored_colors(entry, field), do: Enum.map(hd(Map.get(Repo.reload!(entry), field)).colors, & &1.name)

    for {field, names} <- [{"sections", ["Ink", "Paper"]}, {"chapters", ["Sand"]}] do
      @tag field: field, names: names
      test "has a new row once, however often it is saved, in #{field}", c do
        {a, b} = editors(c, "nested")
        names = c.names ++ ["Sea"]
        add_in_page(a, [c.field, "0", "colors"], length(c.names), %{"name" => "Sea"})
        for view <- [a, b], do: await(fn -> colors(view, c.field) == names end)
        save(a)
        assert stored_colors(c.entry, String.to_atom(c.field)) == names
        assert unsaved(c.entry) == []
        for view <- [a, b], do: await(fn -> colors(view, c.field) == names end)

        change(b, [c.field, "0", "heading"], "By B")
        change(b, [c.field, "0", "colors", "#{length(c.names)}", "name"], "Sea by B")
        names = c.names ++ ["Sea by B"]
        save(b)
        assert stored_colors(c.entry, String.to_atom(c.field)) == names
        assert unsaved(c.entry) == []
        for view <- [a, b, open(c.conns.third, c.entry, "nested")], do: await(fn -> colors(view, c.field) == names end)
      end

      @tag field: field, names: names
      test "is saved when a row is replaced by one with the same text, in #{field}", c do
        a = open(c.conns.a, c.entry, "nested")
        last = length(c.names) - 1
        change(a, [c.field, "0", "drop_colors_ids"], [to_string(last), ""])
        await(fn -> colors(a, c.field) == List.delete_at(c.names, last) end)
        add_in_page(a, [c.field, "0", "colors"], last, %{"name" => List.last(c.names)})
        await(fn -> colors(a, c.field) == c.names end)
        save(a)
        assert stored_colors(c.entry, String.to_atom(c.field)) == c.names
        assert unsaved(c.entry) == []
      end
    end

    test "is saved once with a row that is new too", c do
      {a, b} = editors(c, "nested")
      add_in_page(a, ["sections"], 0, %{"heading" => "New"})
      await(fn -> headings(a) == ["New", "One"] end)
      add_in_page(a, ["sections", "0", "colors"], 0, %{"name" => "Sea"})
      for view <- [a, b], do: await(fn -> colors(view, "sections") == ["Sea"] end)
      save(b)
      assert unsaved(c.entry) == []
      change(a, ["title"], "Title by A")
      save(a)
      assert %{title: "Title by A", sections: [%{heading: "New", colors: [%{name: "Sea"}]}, _]} = Repo.reload!(c.entry)
    end

    test "holds one row in a one-to-one field once, cleared and started again too", c do
      {a, b} = editors(c, "nested")
      frame = fn view -> hd(posted(view))["frame"]["name"] end
      path = ["sections", "0", "frame", "name"]

      for name <- ["Oak", "Ash"] do
        change(a, path, name)
        for view <- [a, b], do: await(fn -> frame.(view) == name end)
        save(b)
        assert %{sections: [%{frame: %{name: ^name}}]} = Repo.reload!(c.entry)
        assert unsaved(c.entry) == []
        source = form_source(a)
        section = source |> Ecto.Changeset.get_embed(:sections) |> hd() |> Ecto.Changeset.put_embed(:frame, nil)
        hand_back(a, Ecto.Changeset.put_embed(source, :sections, [section]))
        for view <- [a, b], do: await(fn -> frame.(view) in [nil, ""] end)
      end

      save(a)
      assert %{sections: [%{frame: nil}]} = Repo.reload!(c.entry)
      assert unsaved(c.entry) == []
    end

    @tag feature: %{title: "Feature", colors: [%RowsTest.Color{name: "Sky"}]}
    test "leaves the rows around it as they are when something else is saved", c do
      a = open(c.conns.a, c.entry, "nested")
      change(a, ["feature", "colors", "0", "name"], "Sky by A")
      change(a, ["chapters", "0", "colors", "0", "name"], "Sand by A")
      change(a, ["chapters", "0", "links", "0", "label"], "a by A")
      save(a)
      assert %{chapters: [chapter], feature: %{title: "Feature", colors: [%{name: "Sky by A"}]}} = Repo.reload!(c.entry)
      assert %{links: [%{label: "a by A"}, _], colors: [%{name: "Sand by A"}]} = chapter
      assert unsaved(c.entry) == []
      # The links are the ones there were
      assert Enum.map(chapter.links, & &1.id) == Enum.map(hd(c.entry.chapters).links, & &1.id)

      # Another save of the rows holds the next one back, and not one of the title
      put_test_env(EditSession, turn_timeout: 50)
      assert :ok = EditSession.take_turn(EditSession.ref_for(c.entry), 1_000)
      change(a, ["title"], "Title by A")
      save(a)
      assert %{title: "Title by A"} = Repo.reload!(c.entry)
    end
  end

  describe "the one row of a one-to-one field" do
    @describetag feature: %{title: "Feature"}

    defp feature(view), do: params(view)["brochure"]["feature"]["title"]

    test "stays cleared when a colleague saves something else, and starts again as another row", c do
      {a, b} = editors(c)
      %{feature: %{id: old}} = c.entry
      source = form_source(a)

      # A component of the site's own clears it
      Phoenix.LiveView.send_update(a.pid, BrandoAdmin.Components.Form,
        id: "brochure_form",
        action: :update_changeset,
        changeset: Ecto.Changeset.put_embed(source, :feature, nil)
      )

      for view <- [a, b], do: await(fn -> feature(view) in [nil, ""] end)
      change(b, ["title"], "Title by B")
      save(b)
      assert %{title: "Title by B", feature: nil} = Repo.reload!(c.entry)
      assert feature(a) in [nil, ""]
      change(a, ["feature", "title"], "Again")
      await(fn -> feature(b) == "Again" end)
      save(b)
      assert %{id: id, title: "Again"} = Repo.reload!(c.entry).feature
      refute id == old
    end

    test "starts over when it is cleared and started again before a save", c do
      image = Factory.insert(:image, creator_id: hd(c.users).id, status: :processed, path: "images/ferry.jpg")
      write_outside(c.entry, feature: %RowsTest.Feature{id: Ecto.UUID.generate(), title: "Feature", cover_id: image.id})
      old = Repo.reload!(c.entry).feature.id
      {a, b} = editors(c)
      clear_feature(a)
      for view <- [a, b], do: shows_feature(view, [nil, ""])
      start_feature(b, "Again")
      for view <- [a, b], do: shows_feature(view, "Again")
      assert params(a)["brochure"]["feature"]["cover_id"] in [nil, ""]
      # More typing goes in the same new row
      change(a, ["feature", "title"], "Again, by A")
      await(fn -> feature(b) == "Again, by A" end)
      save(a)
      assert %{id: id, title: "Again, by A", cover_id: nil} = Repo.reload!(c.entry).feature
      refute id == old
      assert unsaved(c.entry) == []
      change(b, ["feature", "title"], "Again, by B")
      save(b)
      assert %{id: ^id, title: "Again, by B"} = Repo.reload!(c.entry).feature
    end

    test "takes both editors' inputs, and an outside replacement", c do
      {a, b} = editors(c)
      change(a, ["feature", "title"], "Feature by A")
      await(fn -> feature(b) == "Feature by A" end)
      image = Factory.insert(:image, creator_id: hd(c.users).id, status: :processed, path: "images/ferry.jpg")
      upload = Map.merge(upload(b, 0), %{"path" => ["feature"], "row_key" => nil})
      send(b.pid, {:asset_ready, upload, image})
      await(fn -> params(a)["brochure"]["feature"]["cover_id"] == to_string(image.id) end)
      save(a)
      assert %{title: "Feature by A", cover_id: cover_id} = Repo.reload!(c.entry).feature
      assert cover_id == image.id

      change(b, ["feature", "title"], "Feature by B")
      await(fn -> feature(a) == "Feature by B" end)
      # Another row, not a change to this one
      other = %RowsTest.Feature{id: Ecto.UUID.generate(), title: "From elsewhere"}
      Repo.update_all(where(Brochure, id: ^c.entry.id), set: [feature: other])
      c.entry |> Repo.reload!() |> EditSession.sync_saved()
      for view <- [a, b], do: await(fn -> feature(view) == "From elsewhere" end)
      assert has_element?(b, "[data-testid=loose-rows]", "Feature by B")
    end
  end

  test "both editors' previews show the rows as they have them", c do
    image = Factory.insert(:image, creator_id: hd(c.users).id, status: :processed, path: "images/ferry.jpg")
    {a, b} = editors(c)

    keys =
      for view <- [a, b] do
        view |> target() |> render_hook("open_live_preview", %{})
        assert_push_event(view, "b:live_preview", %{cache_key: key})
        on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)
        key
      end

    previewed = fn key ->
      {:ok, html} = Brando.LivePreview.get_cache(key)
      html |> Floki.parse_document!() |> Floki.find("h2, h3") |> Enum.map(&(&1 |> Floki.text() |> String.trim()))
    end

    move(a, [2, 0, 1])
    change(b, heading(1), "One by B")
    insert(b, 0)
    change(b, heading(0), "First by B")
    await(fn -> hd(headings(a)) == "First by B" end)
    send(a.pid, {:asset_ready, upload(a, 2), image})
    change(a, ["feature", "title"], "Featured")
    expected = ["First by B", "Three", "One by B images/ferry.jpg", "Two", "Featured"]
    for key <- keys, do: await(fn -> previewed.(key) == expected end)
    remove(b, 1)
    for key <- keys, do: await(fn -> previewed.(key) == List.delete(expected, "Three") end)
  end

  test "a new entry's rows are stored once", c do
    {view, _} = live_form(c.conns.a, "/admin/brochures/create", "brochure_form")
    change(view, ["title"], "New brochure")
    add(view)
    add(view)
    change(view, heading(0), "First")
    change(view, heading(1), "Second")
    move(view, [1, 0])
    change(view, ["feature", "title"], "Featured")
    view |> element(@form) |> render_submit(params(view))
    assert %{sections: sections, feature: %{title: "Featured"}} = Repo.get_by!(Brochure, title: "New brochure")
    assert Enum.map(sections, & &1.heading) == ["Second", "First"]
    assert ids_differ?(sections)
  end

  test "a new entry's rows come back when its session is gone, the ones it starts with too", c do
    open_new = fn ->
      {view, _} = live_form(c.conns.a, "/admin/brochures/create/starting", "brochure_form")
      view
    end

    view = open_new.()
    assert headings(view) == ["Contents"]
    change(view, ["title"], "Lost and found")
    add(view)
    add(view)
    change(view, heading(1), "First")
    change(view, heading(2), "Second")
    move(view, [2, 0, 1])
    change(view, ["sections", "1", "pages"], "3")
    page = close_new(view)
    view = open_new.()
    page_returns(view, page, "brochure_form")
    assert headings(view) == ["Second", "Contents", "First"]
    remove(view, 2)
    view |> element(@form) |> render_submit(params(view))
    assert %{sections: sections} = Repo.get_by!(Brochure, title: "Lost and found")
    assert Enum.map(sections, &{&1.heading, &1.pages}) == [{"Second", nil}, {"Contents", 3}]
  end

  # The section a new brochure starts with, and what its editor did to it
  describe "a new entry's page gives back" do
    defp come_back(c, act) do
      open_new = fn -> c.conns.a |> live_form("/admin/brochures/create/starting", "brochure_form") |> elem(0) end
      view = open_new.()
      act.(view)
      page = close_new(view)
      view = open_new.()
      page_returns(view, page, "brochure_form")
      view
    end

    test "what was typed over the text of a row it starts with", c do
      type = &change(&1, heading(0), "Contents by A")
      assert headings(come_back(c, type)) == ["Contents by A"]
    end

    test "the removal of a row it starts with, and none of its text as the editor's", c do
      view = come_back(c, &remove(&1, 0))
      assert headings(view) == []
      view = come_back(c, &change(&1, ["sections", "0", "pages"], "3"))
      remove(view, 0)
      refute has_element?(view, "[data-testid=loose-rows]", "Contents")
    end
  end

  # The page of a new entry whose session is gone
  defp close_new(view) do
    page = render(view)
    pid = creation_session(view)
    flush_all()
    kill_live(view)
    if pid && Process.alive?(pid), do: Process.exit(pid, :kill)
    page
  end

  defp creation_session(view), do: Process.info(view.pid, :dictionary) |> elem(1) |> Enum.find_value(&session_pid/1)
  defp session_pid({{BrandoAdmin.Components.Form.SharedText, _}, %{pid: pid}}), do: pid
  defp session_pid(_), do: nil
end

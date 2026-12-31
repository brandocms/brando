defmodule BrandoAdmin.AssociationRowSequencesTest do
  # What several editors do to the rows of one entry's associations, and what
  # each of them, an editor who opens the entry afterwards and the stored
  # entry have in the end: a sequenced has_many, a has_one, picks over a join
  # at the top and in a row, related entries and a many_to_many. What rows
  # have in common with embedded ones is in EmbeddedRowSequencesTest.
  use Brando.LiveCase, async: true

  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0]
  import Brando.EditSessionEditors, only: [await: 1, in_order: 2]
  import Brando.Test.Combinations
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2, where: 2]

  alias Brando.EditSession
  alias Brando.RowsTest.Tour
  alias Brando.RowsTest.TourGuide
  alias Brando.RowsTest.TourModule
  alias Brando.RowsTest.TourStop
  alias Brando.RowsTest.TourStopModule
  alias Brando.Test.FormRows
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form
  alias Yex.Text

  @form "#tour_form_form"

  setup c do
    put_test_env(:collaborative_text, Map.get(c, :shared, false))

    users =
      if c[:mode] == :groups do
        put_test_env(:authorization_mode, :groups)
        module = Brando.Authorization.Catalog.get(:read, Brando.Content.Module).key
        rights = [module | ~w(brando.admin.access brando.rows_test.tour.read brando.rows_test.tour.update)]
        for _ <- 1..3, do: Users.insert_user(permissions: rights)
      else
        for _ <- 1..3, do: Users.insert_user(role: :superuser)
      end

    modules = for name <- ~w(Walk Swim Row), do: Factory.insert(:module, name: name, namespace: "tour")
    stops = for {label, n} <- Enum.with_index(c[:stops] || ~w(One Two Three)), do: %TourStop{label: label, sequence: n}
    guide = if c[:guide], do: struct!(TourGuide, c.guide)

    picks =
      for {n, at} <- Enum.with_index(c[:picks] || []), do: %TourModule{module_id: Enum.at(modules, n).id, sequence: at}

    entry = Repo.insert!(%Tour{title: "Tour", stops: stops, guide: guide, tour_modules: picks})
    [a, b, third] = Enum.map(users, &log_in_user(Phoenix.ConnTest.build_conn(), &1))
    %{entry: entry, conns: %{a: a, b: b, third: third}, users: users, modules: modules}
  end

  defp open(conn, entry, form \\ nil) do
    path = Enum.join(["/admin/tours/update/#{entry.id}" | List.wrap(form)], "/")
    {view, _} = live_form(conn, path, "tour_form")
    view
  end

  defp editors(c, form \\ nil), do: {open(c.conns.a, c.entry, form), open(c.conns.b, c.entry, form)}

  ## The browser

  defp target(view), do: with_target(view, cid_of(view, "#tour_form-el"))
  defp params(html) when is_binary(html), do: form_params(html, @form)
  defp params(view), do: view |> render() |> params()

  # The rows as the page shows them. Every path names a row by its place there.
  defp rows(view, field \\ ["stops"]) do
    params = params(view)
    {owner, [field]} = params |> FormRows.input_path(["tour" | field]) |> Enum.split(-1)
    FormRows.rows(get_in(params, owner), field)
  end

  defp labels(view), do: Enum.map(rows(view), & &1["label"])
  defp guide(view), do: params(view)["tour"]["guide"]
  defp picked(view, field \\ ["tour_modules"]), do: Enum.map(rows(view, field), &String.to_integer(&1["module_id"]))

  defp send_event(view, event), do: view |> target() |> render_hook("validate", with_operation(event, view))

  # A change to one input, sent as `html` has the form
  defp change(view, path, value, html \\ nil),
    do: send_event(view, FormRows.change(params(html || render(view)), ["tour" | path], value))

  defp label(index), do: ["stops", to_string(index), "label"]

  # Typing in a text input: shared, or with the form
  defp type(view, path, value) do
    if Brando.config(:collaborative_text) do
      path = FormRows.input_path(params(view), ["tour" | path])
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

  defp shown(view, path), do: view |> params() |> FormRows.value(["tour" | path])

  defp shared(view, path, payload) do
    view |> target() |> render_hook("shared_text", Map.put(payload, :path, path))
    assert_reply(view, reply)
    reply
  end

  defp add(view), do: view |> element("#tour_stops-table .add-entry-button") |> render_click()
  defp insert(view, index), do: view |> element(row(view, index) <> " .subform-insert") |> render_click()
  defp row(view, index), do: ~s([data-row-key="#{key(Enum.at(rows(view), index))}"])
  defp key(%{"id" => id}) when id != "", do: "id-" <> id
  defp key(%{"_key" => key}), do: key

  defp remove(view, index, html \\ nil),
    do: send_event(view, FormRows.remove(params(html || render(view)), ["tour", "stops"], index))

  defp move(view, order, html \\ nil),
    do: send_event(view, FormRows.reorder(params(html || render(view)), ["tour", "stops"], order))

  # Opens a multi-select's options, clicks some, and closes them
  defp pick(view, field, modules, form \\ "tour_") do
    toggle = "##{form}#{field}-field-base button.button-edit"
    view |> element(toggle) |> render_click()

    for module <- List.wrap(modules),
        do: view |> element("##{form}#{field}-options button.multiselect-option[value='#{module.id}']") |> render_click()

    view |> element(toggle) |> render_click()
  end

  # The push of the button `selector`, for a queue (`queue_events/2`)
  defp push_click(view, selector) do
    html = view |> element(selector) |> render() |> Floki.parse_fragment!()
    [click] = Floki.attribute(html, "phx-click")
    push = click |> Jason.decode!() |> Enum.find_value(&(hd(&1) == "push" && List.last(&1)))
    [{_, attributes, _}] = html
    named = for {"phx-value-" <> name, value} <- attributes, into: %{}, do: {name, value}
    value = named |> Map.put("value", html |> Floki.attribute("value") |> List.first()) |> Map.merge(push["value"] || %{})
    & &1.(push["target"], "click", push["event"], value)
  end

  defp save(view, html \\ nil) do
    view |> target() |> render_hook("save_redirect_target", %{})
    view |> element(@form) |> render_submit((html || render(view)) |> params() |> with_operation(view))
    settle(view)
  end

  defp upload(view, index) do
    %{
      "kind" => "entry_field",
      "singular" => "tour",
      "field" => "cover",
      "path" => ["stops", index],
      "row_key" => view |> rows() |> Enum.at(index) |> key(),
      "expected_asset_id" => "none"
    }
  end

  ## What there is in the end

  defp stored(entry),
    do:
      Tour
      |> Repo.get!(entry.id)
      |> Repo.preload([:guide, :palettes, :tour_modules, :related_entries, stops: :stop_modules])

  defp stored_labels(entry), do: Enum.map(stored(entry).stops, & &1.label)

  # Both editors, one who opens the entry now, the stored entry once it is
  # saved, and once another editor has saved after that, and one who opens it then
  defp ends_with(c, views, labels, saver \\ nil) do
    third = open(c.conns.third, c.entry)
    for view <- [third | views], do: await(fn -> labels(view) == labels end)
    saver = saver || hd(views)
    save(saver)
    assert %{stops: stops} = stored(c.entry)
    assert Enum.map(stops, & &1.label) == labels
    assert Enum.map(stops, & &1.sequence) == Enum.to_list(0..(length(labels) - 1)//1)
    for view <- [third | views], do: await(fn -> labels(view) == labels end)
    other = Enum.find(views ++ [third], &(&1 != saver))
    change(other, ["title"], "Saved after")
    save(other)
    assert %{title: "Saved after", stops: again} = stored(c.entry)
    assert Enum.map(again, &{&1.id, &1.label, &1.sequence}) == Enum.map(stops, &{&1.id, &1.label, &1.sequence})
    assert labels(open(c.conns.third, c.entry)) == labels
  end

  defp source(view) do
    {components, _, _} = :sys.get_state(view.pid).components
    Enum.find_value(components, fn {_cid, {module, _, assigns, _, _}} -> module == Form && assigns.form.source end)
  end

  defp session(entry), do: EditSession.whereis(EditSession.ref_for(entry))

  defp stop_session(entry) do
    if pid = session(entry) do
      ref = Process.monitor(pid)
      # It can be ending by itself: its last editor has left
      DynamicSupervisor.terminate_child(EditSession.Supervisor, pid)
      assert_receive {:DOWN, ^ref, _, _, _}
    end
  end

  describe "with and without shared typing," do
    for {[shared, order], more?} <- combinations([[true, false], [[:a, :b], [:b, :a]]]) do
      @tag shared: shared, order: order, every_combination: more?
      test "two inserts at one place are two rows, #{inspect(order)} first (shared: #{shared})", c do
        {a, b} = editors(c)
        views = %{a: a, b: b}
        in_order(c.entry, for(name <- c.order, do: fn -> insert(views[name], 1) end))
        for view <- [a, b], do: await(fn -> length(rows(view)) == 5 end)
        assert Enum.map(rows(a), & &1["_key"]) == Enum.map(rows(b), & &1["_key"])

        type(a, label(1), "First inserted")
        type(b, label(2), "Second inserted")
        ends_with(c, [a, b], ["One", "First inserted", "Second inserted", "Two", "Three"])
      end
    end

    for {[shared, change], more?} <- combinations([[true, false], [:add, :insert, :remove, :move]]) do
      @tag shared: shared, change: change, every_combination: more?
      test "typing from a page that is behind goes into its own row, after #{change} (shared: #{shared})", c do
        {a, b} = editors(c)
        type(b, label(1), "Two by B")
        drawn = render(b)

        expected =
          case c.change do
            :add -> add(a) && ["One", "Two by B", "Three", ""]
            :insert -> insert(a, 0) && ["", "One", "Two by B", "Three"]
            :remove -> remove(a, 0) && ["Two by B", "Three"]
            :move -> move(a, [2, 0, 1]) && ["Three", "One", "Two by B"]
          end

        await(fn -> labels(b) == expected end)
        change(b, ["stops", "1", "minutes"], "12", drawn)
        for {"", at} <- Enum.with_index(expected), do: type(a, label(at), "New")
        ends_with(c, [a, b], Enum.map(expected, &if(&1 == "", do: "New", else: &1)))

        assert for(%{minutes: minutes} = stop when minutes != nil <- stored(c.entry).stops, do: stop.label) == [
                 "Two by B"
               ]
      end
    end

    for shared <- [true, false] do
      @tag shared: shared
      test "a row goes though the other editor typed in it, and its text is theirs to review (shared: #{shared})", c do
        {a, b} = editors(c)
        type(b, label(1), "Two by B")
        await(fn -> labels(a) == ["One", "Two by B", "Three"] end)
        remove(a, 1)
        await(fn -> has_element?(b, "[data-testid=loose-rows]", "Two by B") end)
        refute has_element?(a, "[data-testid=loose-rows]")
        ends_with(c, [a, b], ["One", "Three"], b)
      end
    end

    # An editor's rights in groups are told list by list
    for {[shared, mode], more?} <- combinations([[true, false], [:groups, :legacy]]) do
      @tag shared: shared, mode: mode, every_combination: more?
      test "picks in a list and in a row, and a new guide, reach the other editor and are stored once, #{mode} (shared: #{shared})",
           c do
        {a, b} = editors(c)
        [walk, swim, row] = c.modules
        pick(a, "tour_modules", walk)
        pick(b, "tour_modules", [swim])
        pick(a, "stops_1_stop_modules", row)
        change(b, ["guide", "name"], "Kari")

        for view <- [a, b] do
          await(fn -> picked(view) == [walk.id, swim.id] end)
          await(fn -> picked(view, ["stops", "1", "stop_modules"]) == [row.id] end)
          await(fn -> guide(view)["name"] == "Kari" end)
        end

        save(a)
        save(b)
        assert %{guide: %{name: "Kari"}, tour_modules: picks, stops: [_, second, _]} = stored(c.entry)
        assert Enum.map(picks, &{&1.module_id, &1.sequence}) == [{walk.id, 0}, {swim.id, 1}]
        assert Enum.map(second.stop_modules, & &1.module_id) == [row.id]
        assert Repo.aggregate(where(TourModule, tour_id: ^c.entry.id), :count) == 2
      end
    end
  end

  describe "the keys of new rows" do
    # Every editor knows the row by its id before anyone can read it
    test "are reserved before the write, and a refused save keeps them for the next", c do
      {a, b} = editors(c)
      add(a)
      change(a, label(3), "Four")
      [_, _, _, %{"_key" => "new-" <> _ = key}] = rows(a)
      held = fn -> EditSession.text(session(c.entry), :operations)[{:member, [:stops], key, nil}] end

      :sys.replace_state(a.pid, fn state ->
        Process.put({:rows_test, :prepare_update}, &Ecto.Changeset.add_error(&1, :title, "refused at the write"))
        state
      end)

      save(a)
      assert stored_labels(c.entry) == ~w(One Two Three)
      assert %{row_id: id, pending?: true} = held.()
      assert is_integer(id)
      assert %{"_key" => ^key, "label" => "Four"} = List.last(rows(a))

      await(fn -> List.last(labels(b)) == "Four" end)
      save(b)
      assert %{id: ^id, label: "Four"} = List.last(stored(c.entry).stops)
      for view <- [a, b], do: await(fn -> List.last(rows(view))["id"] == to_string(id) end)
      save(a)
      assert stored_labels(c.entry) == ~w(One Two Three Four)
    end

    for order <- [[:a, :b], [:b, :a]] do
      @tag order: order
      test "are one a row when two editors save at once, #{inspect(order)} first", c do
        {a, b} = editors(c)
        views = %{a: a, b: b}
        add(a)
        change(a, label(3), "Four")
        pick(b, "stops_0_stop_modules", hd(c.modules))

        for view <- [a, b],
            do: await(fn -> List.last(labels(view)) == "Four" and picked(view, ~w(stops 0 stop_modules)) != [] end)

        c.order |> Enum.map(&Task.async(fn -> save(views[&1]) end)) |> Task.await_many()
        assert stored_labels(c.entry) == ~w(One Two Three Four)
        assert [%{stop_modules: [_]} | _] = stored(c.entry).stops
        for view <- [a, b], do: await(fn -> Enum.all?(rows(view), &(&1["id"] not in [nil, ""])) end)
      end
    end
  end

  describe "picks" do
    defp open_options(view, field), do: view |> element("#tour_#{field}-field-base button.button-edit") |> render_click()
    defp option(field, module), do: "#tour_#{field}-options button.multiselect-option[value='#{module.id}']"

    # Every saved module is told to each page that has them to pick from
    test "are read again once for each list when a module is saved, however many rows have one", c do
      a = open(c.conns.a, c.entry)
      settle(a)
      topic = Brando.Tenant.Topic.scoped("brando:mutations:Brando.Content.Module")
      assert Enum.count(Registry.keys(Brando.pubsub(), a.pid), &(&1 == topic)) == 1

      fields = ["tour_modules", "stops_0_stop_modules", "stops_2_stop_modules"]
      for field <- fields, do: open_options(a, field)
      fly = Factory.insert(:module, name: "Fly", namespace: "tour")
      send(a.pid, {:mutation, Brando.Content.Module, fly, :create})
      for field <- fields, do: await(fn -> has_element?(a, option(field, fly)) end)
    end

    for field <- ["tour_modules", "stops_0_stop_modules"] do
      @tag field: field
      test "of the same module by two editors at once are one row, in #{field}", c do
        {a, b} = editors(c)
        [walk | _] = c.modules
        for view <- [a, b], do: open_options(view, c.field)
        click = push_click(b, option(c.field, walk))

        queue_events(b, fn push ->
          click.(push)
          a |> element(option(c.field, walk)) |> render_click()
        end)

        path = if c.field == "tour_modules", do: ["tour_modules"], else: ["stops", "0", "stop_modules"]
        for view <- [a, b], do: await(fn -> picked(view, path) == [walk.id] end)
        save(b)
        save(a)
        schema = if c.field == "tour_modules", do: TourModule, else: TourStopModule
        assert [%{module_id: id}] = Repo.all(schema)
        assert id == walk.id
      end
    end

    # The click was made on what the browser showed. By the time it arrives the
    # other editor's choice is in the form.
    for field <- ["tour_modules", "stops_0_stop_modules"] do
      @tag field: field
      test "made or taken back by one editor just before the other does the same, in #{field}", c do
        {a, b} = editors(c)
        [walk, swim, _] = c.modules
        path = if c.field == "tour_modules", do: ["tour_modules"], else: ["stops", "0", "stop_modules"]
        for view <- [a, b], do: open_options(view, c.field)

        click = push_click(b, option(c.field, walk))
        a |> element(option(c.field, walk)) |> render_click()
        await(fn -> picked(b, path) == [walk.id] end)
        queue_events(b, fn push -> click.(push) end)
        for view <- [a, b], do: assert(picked(view, path) == [walk.id])

        # Both ways of taking one back: the option, and the list of those chosen
        b |> element(option(c.field, swim)) |> render_click()
        await(fn -> picked(a, path) == [walk.id, swim.id] end)
        clicks = [push_click(b, option(c.field, walk)), push_click(b, chosen(c.field, swim))]
        for module <- [walk, swim], do: a |> element(option(c.field, module)) |> render_click()
        await(fn -> picked(b, path) == [] end)
        queue_events(b, fn push -> for click <- clicks, do: click.(push) end)
        for view <- [a, b], do: assert(picked(view, path) == [])

        save(b)
        assert Repo.all(if(c.field == "tour_modules", do: TourModule, else: TourStopModule)) == []
      end
    end

    defp chosen(field, module), do: "#tour_#{field}-picker .multiselect-chosen-row button[value='#{module.id}']"

    # Two clicks on an option, the second before the form has drawn the first:
    # the browser shows the choice at once
    test "taken back before the form has drawn them are not made", c do
      {a, b} = editors(c)
      [walk, _, _] = c.modules
      open_options(a, "tour_modules")
      twice(a, option("tour_modules", walk))
      for view <- [a, b], do: assert(picked(view) == [])
    end

    # The browser shows the choice at once, so the second click takes it back
    defp twice(view, selector) do
      click = push_click(view, selector)

      queue_events(view, fn push ->
        click.(push)
        click.(&push.(&1, &2, &3, Map.put(&4, "pick", false)))
      end)
    end

    @tag picks: [0, 1]
    test "of a stored one that was taken out, made and taken back at once, leave it out", c do
      {a, b} = editors(c)
      [walk, swim, _] = c.modules
      open_options(a, "tour_modules")
      a |> element(option("tour_modules", walk)) |> render_click()
      twice(a, option("tour_modules", walk))
      for view <- [a, b], do: await(fn -> picked(view) == [swim.id] end)
      save(a)
      assert Enum.map(stored(c.entry).tour_modules, & &1.module_id) == [swim.id]
    end

    for field <- ["tour_modules", "stops_0_stop_modules"] do
      @tag field: field
      test "taken out by one editor go from every form, and from the entry with a save, in #{field}", c do
        [walk, swim, row] = c.modules
        [first | _] = c.entry.stops

        for module <- [walk, swim, row] do
          Repo.insert!(%TourModule{tour_id: c.entry.id, module_id: module.id, sequence: 0})
          Repo.insert!(%TourStopModule{stop_id: first.id, module_id: module.id, sequence: 0})
        end

        path = if c.field == "tour_modules", do: ["tour_modules"], else: ["stops", "0", "stop_modules"]
        {a, b} = editors(c)
        pick(a, c.field, swim)
        for view <- [a, b], do: await(fn -> picked(view, path) == [walk.id, row.id] end)
        pick(b, c.field, walk)
        for view <- [a, b], do: await(fn -> picked(view, path) == [row.id] end)
        # An input of the row the browser drew at its index
        change(b, label(0), "One by B")
        save(b)

        entry = stored(c.entry)
        kept = if c.field == "tour_modules", do: entry.tour_modules, else: hd(entry.stops).stop_modules
        assert Enum.map(kept, & &1.module_id) == [row.id]
        assert hd(entry.stops).label == "One by B"
        for view <- [a, b], do: await(fn -> picked(view, path) == [row.id] end)
      end
    end

    @tag picks: [0, 1]
    test "taken back by one editor, and made again by the other, keep their row", c do
      {a, b} = editors(c)
      [walk, swim, _] = c.modules
      before = stored(c.entry).tour_modules
      pick(a, "tour_modules", walk)
      await(fn -> picked(b) == [swim.id] end)
      pick(b, "tour_modules", walk)
      for view <- [a, b], do: await(fn -> Enum.sort(picked(view)) == [walk.id, swim.id] end)
      save(a)
      assert Enum.map(stored(c.entry).tour_modules, & &1.id) == Enum.map(before, & &1.id)
    end

    # A colleague's preview shows what the pick points to, which no query has
    # read for its form
    test "carry the record they point to in both forms", c do
      {a, b} = editors(c)
      [walk | _] = c.modules
      pick(a, "tour_modules", walk)
      await(fn -> picked(b) == [walk.id] end)

      for view <- [a, b] do
        assert [%{module: %{name: %{"en" => "Walk"}}}] = Ecto.Changeset.apply_changes(source(view)).tour_modules
      end
    end

    test "reset by one editor leave out nobody's later pick", c do
      {a, b} = editors(c)
      [walk, swim, _] = c.modules
      pick(a, "tour_modules", walk)
      await(fn -> picked(b) == [walk.id] end)
      open_options(b, "tour_modules")
      reset = push_click(b, ~s(#tour_tour_modules-field-base button[phx-click*='"reset"']))

      queue_events(b, fn push ->
        reset.(push)
        pick(a, "tour_modules", swim)
      end)

      for view <- [a, b], do: await(fn -> picked(view) == [swim.id] end)
      save(b)
      assert Enum.map(stored(c.entry).tour_modules, & &1.module_id) == [swim.id]
    end
  end

  describe "related entries" do
    setup c do
      identifiers =
        for title <- ["Pier", "Harbour"] do
          page = Factory.insert(:page, creator: hd(c.users), title: title, uri: String.downcase(title))
          attrs = %{schema: Brando.Pages.Page, entry_id: page.id, title: title, language: :en}
          Repo.insert!(struct!(Brando.Content.Identifier, attrs))
        end

      %{identifiers: identifiers}
    end

    defp related(view), do: Enum.map(rows(view, ["related_entries"]), &String.to_integer(&1["identifier_id"]))

    defp relate(view, identifier) do
      view |> element("#tour_related_entries-field-wrapper button", "Select entries") |> render_click()
      view |> element("#tour_related_entries-entries-options [data-id='#{identifier.id}']") |> render_click()
    end

    test "picked by two editors are all there, each once", c do
      {a, b} = editors(c)
      [pier, harbour] = c.identifiers
      relate(a, pier)
      await(fn -> related(b) == [pier.id] end)
      relate(b, harbour)
      for view <- [a, b], do: await(fn -> related(view) == [pier.id, harbour.id] end)
      assert b |> element("#tour_related_entries-field-wrapper .selected-entries") |> render() =~ "Pier"
      save(a)
      save(b)
      assert Enum.map(stored(c.entry).related_entries, & &1.identifier_id) == [pier.id, harbour.id]
    end

    test "picked or taken out by one editor just before the other does the same", c do
      {a, b} = editors(c)
      [pier, _] = c.identifiers
      option = "#tour_related_entries-entries-options [data-id='#{pier.id}']"
      open = &(&1 |> element("#tour_related_entries-field-wrapper button", "Select entries") |> render_click())
      for view <- [a, b], do: open.(view)

      for expected <- [[pier.id], []] do
        click = push_click(b, option)
        a |> element(option) |> render_click()
        await(fn -> related(b) == expected end)
        queue_events(b, fn push -> click.(push) end)
        for view <- [a, b], do: assert(related(view) == expected)
      end

      save(b)
      assert stored(c.entry).related_entries == []
    end

    test "stored, taken out, and then picked and taken back at once stay out", c do
      [pier, _] = c.identifiers
      %{related: join} = Tour.__schema__(:association, :related_entries)
      Repo.insert!(struct!(join, parent_id: c.entry.id, identifier_id: pier.id, sequence: 0))
      {a, b} = editors(c)
      a |> element("#tour_related_entries-field-wrapper button", "Select entries") |> render_click()
      option = "#tour_related_entries-entries-options [data-id='#{pier.id}']"
      a |> element(option) |> render_click()
      await(fn -> related(b) == [] end)
      twice(a, option)
      for view <- [a, b], do: assert(related(view) == [])
      save(a)
      assert stored(c.entry).related_entries == []
    end
  end

  describe "links to other records" do
    setup c do
      %{
        palettes: for(name <- ~w(Sea Sand Sun), do: Factory.insert(:palette, creator: hd(c.users), name: name, key: name))
      }
    end

    defp linked(view), do: for(id <- params(view)["tour"]["palettes"], id != "", do: String.to_integer(id))

    defp link(view, palettes, html \\ nil),
      do: change(view, ["palettes"], ["" | Enum.map(palettes, &to_string(&1.id))], html)

    test "are added and taken out one by one, also from a page that is behind", c do
      [sea, sand, sun] = c.palettes
      {a, b} = editors(c)
      drawn = render(b)
      link(a, [sea, sand])
      await(fn -> linked(b) == [sea.id, sand.id] end)
      link(b, [sun], drawn)
      for view <- [a, b], do: await(fn -> linked(view) == [sea.id, sand.id, sun.id] end)
      link(a, [sea, sun])
      for view <- [a, b], do: await(fn -> linked(view) == [sea.id, sun.id] end)
      save(b)
      assert stored(c.entry).palettes |> Enum.map(& &1.id) |> Enum.sort() == [sea.id, sun.id]
      save(a)
      assert linked(open(c.conns.third, c.entry)) == [sea.id, sun.id]
    end
  end

  describe "the one row of a one-to-one field" do
    test "started by two editors at once is one row with what both typed", c do
      {a, b} = editors(c)
      drawn = render(b)
      change(a, ["guide", "name"], "Kari")
      change(b, ["guide", "phone"], "555", drawn)
      for view <- [a, b], do: await(fn -> match?(%{"name" => "Kari", "phone" => "555"}, guide(view)) end)
      save(a)
      save(b)
      assert [%{name: "Kari", phone: "555"}] = Repo.all(where(TourGuide, tour_id: ^c.entry.id))
    end

    # Another writer has stored one by the time the first save runs
    test "started here and stored elsewhere is the stored one", c do
      {a, b} = editors(c)
      change(a, ["guide", "name"], "Kari")
      await(fn -> guide(b)["name"] == "Kari" end)
      save(b)
      [%{id: id}] = Repo.all(where(TourGuide, tour_id: ^c.entry.id))
      change(a, ["guide", "phone"], "555")
      save(a)
      assert [%{id: ^id, name: "Kari", phone: "555"}] = Repo.all(where(TourGuide, tour_id: ^c.entry.id))
    end
  end

  describe "an image for a row" do
    test "arrives in its row after the row moved, and is stored there", c do
      image = Factory.insert(:image, creator_id: hd(c.users).id, status: :processed, path: "images/ferry.jpg")
      {a, b} = editors(c)
      target = upload(b, 0)
      move(a, [2, 1, 0])
      await(fn -> labels(b) == ~w(Three Two One) end)
      send(b.pid, {:asset_ready, target, image})
      for view <- [a, b], do: await(fn -> List.last(rows(view))["cover_id"] == to_string(image.id) end)
      assert a |> element(row(a, 2)) |> render() =~ "ferry.jpg"
      save(a)

      assert Enum.map(stored(c.entry).stops, &{&1.label, &1.cover_id}) == [
               {"Three", nil},
               {"Two", nil},
               {"One", image.id}
             ]
    end
  end

  # The job that processes it has the path its input had, with the row's number
  for {row, place} <- [stored: 1, new: 3] do
    test "an image shows as it was processed in a #{row} row, wherever that is by then", c do
      target = "image:Elixir.Brando.RowsTest.TourStop:cover"

      raw =
        Factory.insert(:image, creator_id: hd(c.users).id, status: :unprocessed, path: "raw.jpg", config_target: target)

      {_, view} = editors(c)
      if unquote(row) == :new, do: add(view)
      change(view, label(unquote(place)), "Ferry")
      ["tour", "stops", number, _] = FormRows.input_path(params(view), ["tour" | label(unquote(place))])
      upload = view |> upload(unquote(place)) |> Map.put("path", ["stops", String.to_integer(number)])
      move(view, [unquote(place) | List.delete(Enum.to_list(0..(length(labels(view)) - 1)), unquote(place))])
      await(fn -> hd(labels(view)) == "Ferry" end)
      send(view.pid, {:asset_ready, upload, raw})
      await(fn -> covers_shown(view) == [{"Ferry", "raw.jpg"}] end)
      assert_push_event(view, "b:validate", %{})

      processed = raw |> Ecto.Changeset.change(status: :processed, path: "processed.jpg") |> Repo.update!()
      report = {processed, [:image, :updated], [:stops, String.to_integer(number), :cover]}
      Phoenix.PubSub.broadcast(Brando.pubsub(), Brando.Images.image_topic(raw.id), report)
      assert_push_event(view, "b:validate", %{})
      send_event(view, Map.put(params(view), "_target", ["tour", "__force_change"]))
      assert covers_shown(view) == [{"Ferry", "processed.jpg"}]
    end
  end

  # What a preview and the rows' summaries have
  defp covers_shown(view) do
    for %{label: label, cover: %{path: path}} <- Brando.Utils.apply_changes_recursively(source(view)).stops,
        do: {label, path}
  end

  describe "a gallery in a row" do
    # What happens to its pictures is in BrandoAdmin.GalleryPlacementsTest
    test "reaches the other editor with its pictures, and is stored in its row", c do
      [first, second] = for _ <- 1..2, do: Factory.insert(:image, creator_id: hd(c.users).id, status: :processed)
      {a, b} = editors(c)
      pick_pictures(a, 1, [first, second])
      photos = fn view -> get_in(params(view), ~w(tour stops 1 photos gallery_objects)) |> List.wrap() end

      for view <- [a, b],
          do: await(fn -> view |> photos.() |> Enum.flat_map(&Map.values/1) |> length() == 2 end)

      # The preview reads the pictures, not their ids
      for view <- [a, b] do
        assert [_, %{photos: %{gallery_objects: objects}}, _] = Brando.Utils.apply_changes_recursively(source(view)).stops
        assert Enum.map(objects, & &1.image.id) == [first.id, second.id]
      end

      move(b, [1, 0, 2])
      await(fn -> hd(labels(a)) == "Two" end)
      save(b)
      save(a)
      stops = Repo.preload(stored(c.entry), stops: [photos: :gallery_objects]).stops
      assert [%{label: "Two", photos: %{gallery_objects: objects}}, %{photos: nil}, %{photos: nil}] = stops
      assert Enum.map(objects, & &1.image_id) == [first.id, second.id]
      assert Repo.aggregate(Brando.Galleries.Gallery, :count) == 1
    end

    # What the gallery input sends for pictures picked in the asset browser
    defp pick_pictures(view, index, images) do
      %{"id" => id} = Enum.at(rows(view), index)
      picture = &Ecto.Changeset.change(%Brando.Galleries.GalleryObject{image_id: &1.id})
      ops = for image <- images, do: {:click, picture.(image), %{}}
      update = [id: "tour_form", action: :edit_rows, field: {[:stops], "id-#{id}", :photos}, ops: ops]
      Phoenix.LiveView.send_update(view.pid, Form, update)
      settle(view)
    end
  end

  describe "a form that has less" do
    test "without the lists leaves what others have pending in them, and what is stored", c do
      a = open(c.conns.a, c.entry)
      b = open(c.conns.b, c.entry, "title_only")
      change(a, label(0), "One by A")
      pick(a, "tour_modules", hd(c.modules))
      change(b, ["title"], "Tour by B")
      save(b)
      assert %{title: "Tour by B", tour_modules: []} = stored(c.entry)
      assert stored_labels(c.entry) == ~w(One Two Three)
      assert hd(labels(a)) == "One by A"
      save(a)
      assert stored_labels(c.entry) == ["One by A", "Two", "Three"]
      assert [_] = stored(c.entry).tour_modules
    end
  end

  test "both editors' previews have the rows as they have them", c do
    {a, b} = editors(c)
    change(a, label(0), "One by A")
    change(b, label(1), "Two by B")
    move(a, [2, 0, 1])

    for view <- [a, b] do
      await(fn -> labels(view) == ["Three", "One by A", "Two by B"] end)
      assert Enum.map(Ecto.Changeset.apply_changes(source(view)).stops, & &1.label) == ["Three", "One by A", "Two by B"]
    end
  end

  test "a list drawn as cards and one drawn as a table are the same list", c do
    a = open(c.conns.a, c.entry)
    b = open(c.conns.b, c.entry, "cards")

    cards = fn ->
      b |> render() |> Floki.parse_document!() |> Floki.find("[data-row-key]") |> Floki.attribute("data-row-key")
    end

    insert(a, 1)
    change(a, label(1), "Between")
    await(fn -> cards.() == Enum.map(rows(a), &key/1) end)
    move(a, [3, 1, 0, 2])
    await(fn -> cards.() == Enum.map(rows(a), &key/1) end)
    save(a)
    assert stored_labels(c.entry) == ["Three", "Between", "One", "Two"]
  end

  # The form isn't posted a card's inputs. What is picked on one goes by its key.
  test "picks on a card are made, moved and taken back for both editors", c do
    [walk, swim, row] = c.modules
    [stop | _] = stored(c.entry).stops
    a = open(c.conns.a, c.entry, "grid_cards")
    b = open(c.conns.b, c.entry)
    a |> element("#transformer-item-#{stop.id} button[phx-click*=toggle_entry]") |> render_click()
    field = "transformer-item-#{stop.id}_stop_modules"
    label = "##{field}-selected-options .selected-label"
    keys = fn -> a |> render() |> Floki.parse_document!() |> Floki.find(label) |> Floki.attribute("data-key") end
    theirs = fn -> picked(b, ~w(stops 0 stop_modules)) end

    pick(a, field, [walk, swim, row], "")
    await(fn -> theirs.() == [walk.id, swim.id, row.id] end)
    [first, second, third] = keys.()
    order = %{"order" => [third, first, second]}
    a |> with_target(cid_of(a, "##{field}-selected-options")) |> render_hook("reposition", order)
    await(fn -> theirs.() == [row.id, walk.id, swim.id] and keys.() == [third, first, second] end)
    pick(a, field, walk, "")
    await(fn -> theirs.() == [row.id, swim.id] and keys.() == [third, second] end)

    save(b)
    assert Enum.map(hd(stored(c.entry).stops).stop_modules, & &1.module_id) == [row.id, swim.id]
  end

  # A card sends a text with all its languages, as its browser shows them
  test "a text's languages on a card are each their own editor's", c do
    [a, b] = for conn <- [c.conns.a, c.conns.b], do: open(conn, c.entry, "cards")
    note = fn view -> for %{"en" => en, "no" => no} <- notes(view), do: {en, no} end
    type_note(a, 0, %{"en" => "", "no" => ""}, %{"en" => "By A"})
    type_note(b, 0, %{"en" => "", "no" => ""}, %{"no" => "Av B"})
    for view <- [a, b], do: await(fn -> hd(note.(view)) == {"By A", "Av B"} end)

    # Typed in two languages before the first was sent, and one of them cleared
    type_note(b, 1, %{"en" => "", "no" => ""}, %{"en" => "Both", "no" => "Begge"})
    type_note(a, 0, %{"en" => "By A", "no" => ""}, %{"en" => ""})
    for view <- [a, b], do: await(fn -> note.(view) == [{"", "Av B"}, {"Both", "Begge"}, {"", ""}] end)

    save(open(c.conns.third, c.entry))
    assert [%{"no" => "Av B"}, %{"en" => "Both", "no" => "Begge"}, nil] = Enum.map(stored(c.entry).stops, & &1.note)
    assert note.(open(c.conns.third, c.entry, "cards")) == [{"", "Av B"}, {"Both", "Begge"}, {"", ""}]
  end

  # `shown` is what the card showed when `typed` was typed in it
  defp type_note(view, index, shown, typed) do
    fields = view |> render() |> Floki.parse_document!() |> Floki.find("[phx-hook='Brando.TransformerFields']")
    [dom_id] = fields |> Enum.at(index) |> Floki.attribute("data-dom-id")

    event = %{
      "dom_id" => dom_id,
      "field" => "note",
      "params" => Plug.Conn.Query.encode(%{"transformer_item" => %{"note" => Map.merge(shown, typed)}}),
      "edited" => for({language, _} <- typed, do: "transformer_item[note][#{language}]")
    }

    view |> with_target(cid_of(view, "##{dom_id}-fields")) |> render_hook("update_field", event)
  end

  defp notes(view) do
    for card <- view |> render() |> Floki.parse_document!() |> Floki.find("[phx-hook='Brando.TransformerFields']") do
      for language <- ~w(en no), into: %{} do
        value = card |> Floki.find("input[name='transformer_item[note][#{language}]']") |> Floki.attribute("value")
        {language, List.first(value) || ""}
      end
    end
  end

  describe "a page that comes back when the session is gone" do
    defp reconnect(view, c, captured, form \\ nil) do
      flush_all()
      kill_live(view)
      stop_session(c.entry)
      view = open(c.conns.a, c.entry, form)
      view |> target() |> render_hook("recover_form", captured)
      view
    end

    test "gives back its editor's own rows, picks and text alone", c do
      {a, b} = editors(c)
      [walk, swim, _] = c.modules
      insert(a, 1)
      change(a, label(1), "Between, by A")
      pick(a, "tour_modules", walk)
      change(a, ["guide", "name"], "Kari")
      add(b)
      change(b, label(4), "By B")
      pick(b, "tour_modules", swim)
      await(fn -> picked(a) == [walk.id, swim.id] and List.last(labels(a)) == "By B" end)

      captured = a |> render() |> recovery_params(@form)
      kill_live(b)
      a = reconnect(a, c, captured)
      assert labels(a) == ["One", "Between, by A", "Two", "Three"]
      assert picked(a) == [walk.id]
      assert guide(a)["name"] == "Kari"
      save(a)
      assert stored_labels(c.entry) == ["One", "Between, by A", "Two", "Three"]
      assert [%{module_id: id}] = stored(c.entry).tour_modules
      assert id == walk.id
    end

    test "gives back what was typed on a card, where the card is stored", c do
      a = open(c.conns.a, c.entry, "cards")
      type_note(a, 1, %{"en" => "", "no" => ""}, %{"en" => "On the second card"})
      b = open(c.conns.b, c.entry)
      move(b, [2, 0, 1])
      await(fn -> Enum.map(notes(a), & &1["en"]) == ["", "", "On the second card"] end)
      kill_live(b)

      a = reconnect(a, c, a |> render() |> recovery_params(@form), "cards")
      assert Enum.map(notes(a), & &1["en"]) == ["", "On the second card", ""]
      save(open(c.conns.third, c.entry))
      assert Enum.map(stored(c.entry).stops, & &1.note["en"]) == [nil, "On the second card", nil]
    end

    test "gives back its new rows, and takes back nothing saved since", c do
      a = open(c.conns.a, c.entry)
      [walk, swim, _] = c.modules
      add(a)
      change(a, label(3), "Four by A")
      pick(a, "tour_modules", walk)
      captured = a |> render() |> recovery_params(@form)

      [one, two, _three] = stored(c.entry).stops
      Repo.delete!(two)
      Repo.insert!(%TourStop{tour_id: c.entry.id, label: "Saved since", sequence: 3})
      Repo.insert!(%TourModule{tour_id: c.entry.id, module_id: swim.id, sequence: 0})

      a = reconnect(a, c, captured)
      assert Enum.sort(labels(a)) == ["Four by A", "One", "Saved since", "Three"]
      assert Enum.sort(picked(a)) == [walk.id, swim.id]
      save(a)
      assert Enum.sort(stored_labels(c.entry)) == ["Four by A", "One", "Saved since", "Three"]
      assert Enum.any?(stored(c.entry).stops, &(&1.id == one.id))
      assert stored(c.entry).tour_modules |> Enum.map(& &1.module_id) |> Enum.sort() == [walk.id, swim.id]
    end
  end

  test "an author's draft holds their rows and picks, and nothing of a colleague's", c do
    {a, b} = editors(c)
    [walk, swim, _] = c.modules
    add(a)
    change(a, label(3), "Four by A")
    pick(a, "stops_0_stop_modules", walk)
    add(b)
    change(b, label(4), "Five by B")
    pick(b, "stops_0_stop_modules", swim)
    await(fn -> labels(a) == ["One", "Two", "Three", "Four by A", "Five by B"] end)
    await(fn -> picked(a, ~w(stops 0 stop_modules)) == [walk.id, swim.id] end)

    assert [draft] = drafts(hd(c.users))
    refute inspect(for edit <- draft.edits, do: {edit.value, edit.label}) =~ "Five by B"

    kill_live(a)
    save(b)
    kill_live(b)
    stop_session(c.entry)
    a = open(c.conns.a, c.entry)
    panel = a |> target() |> render_hook("draft_open", %{})
    assert panel =~ "Four by A"
    a |> target() |> render_hook("draft_restore", %{"id" => draft.id})
    settle(a)
    save(a)
    assert Enum.sort(stored_labels(c.entry)) == ["Five by B", "Four by A", "One", "Three", "Two"]
    first = Repo.one!(from s in TourStop, where: s.tour_id == ^c.entry.id and s.label == "One", preload: :stop_modules)
    assert first.stop_modules |> Enum.map(& &1.module_id) |> Enum.sort() == [walk.id, swim.id]
  end

  test "a new entry's rows and picks are stored once, and saved again", c do
    {view, _} = live_form(c.conns.a, "/admin/tours/create", "tour_form")
    change(view, ["title"], "New tour")
    add(view)
    change(view, label(0), "First")
    pick(view, "stops_0_stop_modules", hd(c.modules))
    change(view, ["guide", "name"], "Kari")
    view |> element(@form) |> render_submit(params(view))
    [entry] = Repo.all(where(Tour, title: "New tour"))
    assert %{guide: %{name: "Kari"}, stops: [%{label: "First", stop_modules: [_]}]} = stored(entry)
    view = open(c.conns.a, entry)
    change(view, label(0), "First, again")
    save(view)
    assert %{guide: %{name: "Kari"}, stops: [%{label: "First, again", stop_modules: [_]}]} = stored(entry)
  end
end

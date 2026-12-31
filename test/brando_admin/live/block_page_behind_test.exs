defmodule BrandoAdmin.BlockPageBehindTest do
  # The form of a block posts all of its inputs, and the page can have what some of them
  # showed before: it hasn't drawn a change yet (`BlockField.Behind`). Here for each thing
  # that changes a block, in one with a text, a toggle and a select. What two editors do in
  # each list of an entry is in entry_places_test.exs.
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, except: [set: 4]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0]
  import Phoenix.LiveView, only: [send_update: 3]

  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.Block, as: BlockComponent
  alias BrandoAdmin.Components.Form.BlockField

  @block ["entry_block", "block"]
  @inputs %{
    text: @block ++ ~w(refs 0 data data text),
    note: @block ++ ~w(description),
    name: @block ++ ~w(vars 0 value),
    wide: @block ++ ~w(vars 1 value_boolean),
    size: @block ++ ~w(vars 2 value)
  }
  @vars [
    %{"type" => "string", "key" => "name", "label" => "Name", "value" => "Card"},
    %{"type" => "boolean", "key" => "wide", "label" => "Wide", "value_boolean" => false},
    %{
      "type" => "select",
      "key" => "size",
      "label" => "Size",
      "value" => "50",
      "options" => [%{"label" => "Half", "value" => "50"}, %{"label" => "Full", "value" => "100"}]
    }
  ]

  setup %{current_user: ann} = c do
    put_test_env(:collaborative_text, c[:shared] || false)
    bob = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    var = &Map.new(&1, fn {key, value} -> {String.to_existing_atom(key), value} end)
    vars = for v <- @vars, do: v |> var.() |> Map.replace_lazy(:options, fn options -> Enum.map(options, var) end)
    refs = [Fixtures.ref("body", %{type: "text", data: %{text: "<p>Text</p>"}})]
    card = Fixtures.module!(ann, "Card", "{% ref refs.body %}{{ name }}", refs: refs, vars: vars)
    page = Factory.insert(:page, creator: ann, title: "Cards", uri: "cards-#{System.unique_integer([:positive])}")

    params = %{
      "uid" => "card",
      "type" => "module",
      "module_id" => card.id,
      "source" => to_string(Page.Blocks),
      "refs" => [
        %{"uid" => "body", "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => "<p>Text</p>"}}}
      ],
      "vars" => Enum.with_index(@vars, &Map.put(&1, "sequence", &2))
    }

    block = %Block{} |> Block.recursive_block_changeset(params, ann) |> Repo.insert!()
    Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    {:ok, ann: ann, bob: bob, page: page, bob_conn: log_in_user(Phoenix.ConnTest.build_conn(), bob)}
  end

  defp container(name, user) do
    code = "<div>{{ content }}</div>"
    params = %{name: name, namespace: "all", code: code, allow_custom_palette: true}
    {:ok, container} = Brando.Content.create_container(params, user)
    container
  end

  defp editors(c), do: {edit(c.conn, c), edit(c.bob_conn, c)}

  defp edit(conn, c) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "#entry_block_form-card")
    view
  end

  defp set(view, input, value) do
    params = view |> render() |> form_params("#entry_block_form-card") |> put_in(@inputs[input], value)
    view |> element("#entry_block_form-card") |> render_change(Map.put(params, "_target", @inputs[input]))
    settle(view)
  end

  # What is changed in `html`, the page as it was then, with all else that it had. Twice,
  # as a second key can be pressed before anything of the first is drawn.
  defp set(view, input, value, html), do: post(view, html, %{input => value}, input)

  defp post(view, html, values, named) do
    also = for {input, value} <- values, input != named, do: {:also, @inputs[input], value}
    event = {@inputs[named], values[named]}
    at_once(view, html, "card", also ++ [event, event])
  end

  defp save(view) do
    push_save(view, "page_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token})
    settle(view)
  end

  defp shown(view, inputs) do
    params = view |> render() |> form_params("#entry_block_form-card")
    Map.new(inputs, &{&1, get_in(params, @inputs[&1])})
  end

  # Sets inputs of the block `uid` one after the other, and does what is among them. The
  # page has nothing back until the last. One that is `:also` set is named by no event yet.
  defp at_once(view, html, uid, steps) do
    form = "#entry_block_form-#{uid}"
    cid = cid_of(view, form)

    queue_events(view, fn push ->
      Enum.reduce(steps, form_params(html, form), fn
        {:also, path, value}, params ->
          put_in(params, path, value)

        {path, value}, params ->
          params = put_in(params, path, value)
          push.(cid, "form", "validate_block", Plug.Conn.Query.encode(Map.put(params, "_target", path)))
          params

        step, params ->
          step.()
          params
      end)
    end)
  end

  # All of the forms come to show it, and it is what a save stores
  defp agree(views, expected, c) do
    for view <- views, do: await(fn -> shown(view, Map.keys(expected)) == expected end)
    save(hd(views))
    [%{block: %{vars: [name, wide, size]} = block}] = rows(c.page)

    stored = %{
      text: hd(block.refs).data.data.text,
      note: block.description,
      name: name.value,
      wide: to_string(wide.value_boolean),
      size: size.value
    }

    assert Map.take(stored, Map.keys(expected)) == expected
  end

  describe "a page that has yet to draw" do
    for shared? <- [false, true] do
      @tag shared: shared?
      test "what a colleague has set over and over leaves it (collaborative text: #{shared?})", c do
        {a, b} = editors(c)
        html = render(a)
        for time <- ~w(once twice thrice), do: set(b, :name, "#{time} by Bob")
        for on? <- ~w(true false true), do: set(b, :wide, on?)
        for size <- ~w(100 50 100), do: set(b, :size, size)
        there = %{name: "thrice by Bob", wide: "true", size: "100"}
        await(fn -> shown(a, Map.keys(there)) == there end)
        set(a, :text, "<p>Ann</p>", html)
        agree([a, b], Map.put(there, :text, "<p>Ann</p>"), c)
      end
    end

    test "what a colleague has set, in the input its editor sets, has theirs", c do
      {a, b} = editors(c)
      html = render(a)
      for time <- ~w(once twice), do: set(b, :name, "#{time} by Bob")
      for {input, value} <- [wide: "true", size: "100", note: "by Bob"], do: set(b, input, value)
      await(fn -> shown(a, [:note]) == %{note: "by Bob"} end)

      # The toggle and the select are set back to what the page had
      for {input, value} <- [name: "Ann", wide: "false", size: "50"], do: set(a, input, value, html)
      agree([a, b], %{name: "Ann", wide: "false", size: "50", note: "by Bob"}, c)
    end

    for shared? <- [false, true] do
      @tag shared: shared?
      test "what its editor sets back to that right after is theirs (collaborative text: #{shared?})", c do
        {a, b} = editors(c)
        html = render(a)
        for {input, value} <- [name: "Bob", wide: "true", size: "100"], do: set(b, input, value)
        await(fn -> shown(a, [:size]) == %{size: "100"} end)

        ref = [id: "block-card", event: "update_ref_data", ref_name: "body", ref_data: %{text: "<p>Picked</p>"}]
        picked = fn -> send_update(a.pid, BlockComponent, ref) end

        at_once(a, html, "card", [
          {@inputs.note, "Ann"},
          {@inputs.size, "50"},
          picked,
          {@inputs.wide, "false"}
        ])

        agree([a, b], %{name: "Bob", note: "Ann", size: "50", wide: "false", text: "<p>Picked</p>"}, c)
      end
    end

    @tag shared: true
    test "what two write together leaves it, and is left", c do
      {a, b} = editors(c)
      html = render(a)
      type_shared(b, "#entry_block_form-card", @inputs.name, "Bob's ")
      set(b, :size, "100")
      type_shared(b, "#entry_block_form-card", @inputs.name, "Poor ")
      await(fn -> shown(a, [:name]) == %{name: "Poor Bob's Card"} end)
      set(a, :wide, "true", html)
      type_shared(a, "#entry_block_form-card", @inputs.name, "O ")
      set(b, :note, "Bob")
      agree([a, b], %{name: "O Poor Bob's Card", wide: "true", size: "100", note: "Bob"}, c)
    end

    test "what its editor has done with a button leaves it", c do
      {a, b} = editors(c)
      for {input, value} <- [name: "Ann", wide: "true", size: "100"], do: set(a, input, value)
      html = render(a)
      a |> with_target(cid_of(a, "#entry_block_form-card")) |> render_hook("reset_vars", %{})
      settle(a)
      set(a, :text, "<p>Ann</p>", html)
      agree([a, b], %{name: "Card", wide: "false", size: "50", text: "<p>Ann</p>"}, c)
    end

    test "what was written from outside leaves it", c do
      {a, b} = editors(c)
      html = render(a)

      for name <- ["Once", "Twice"] do
        [%{block: %{vars: [var, wide, _size]}}] = rows(c.page)
        var |> Ecto.Changeset.change(value: name) |> Repo.update!()
        wide |> Ecto.Changeset.change(value_boolean: not wide.value_boolean) |> Repo.update!()
        EditSession.sync_saved(c.page)
        await(fn -> shown(a, [:name]) == %{name: name} end)
      end

      set(a, :text, "<p>Ann</p>", html)
      agree([a, b], %{name: "Twice", wide: "false", text: "<p>Ann</p>"}, c)
    end

    test "what a save has stored, or put back, leaves it", c do
      {a, b} = editors(c)
      set(a, :name, "Ann")
      html = render(a)
      save(a)
      set(a, :text, "<p>Once</p>", html)
      agree([a, b], %{name: "Ann", text: "<p>Once</p>"}, c)

      # Bob has it from a draft
      for {input, value} <- [name: "Bob", size: "100"], do: set(b, input, value)
      flush_all()
      for view <- [a, b], do: kill_live(view)
      session = fn -> c.page |> EditSession.ref_for() |> EditSession.whereis() end
      if pid = session.(), do: Process.exit(pid, :kill)
      await(fn -> session.() == nil end)
      {a, b} = editors(c)
      html = %{a => render(a), b => render(b)}
      b |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      b |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
      await(fn -> shown(a, [:name]) == %{name: "Bob"} end)
      set(a, :text, "<p>Ann</p>", html[a])
      set(b, :note, "Bob", html[b])
      agree([a, b], %{name: "Bob", size: "100", text: "<p>Ann</p>", note: "Bob"}, c)
    end

    # A script of the site's own sets an input and says nothing of it. What it sets is an
    # edit, but where the input has shown that before it was changed: of a toggle, both.
    test "what a script sets has what is new, and what it says the event is about", c do
      {a, b} = editors(c)
      html = render(a)
      set(b, :wide, "true")
      await(fn -> shown(a, [:wide]) == %{wide: "true"} end)
      post(a, html, %{name: "Ann", size: "100"}, :name)
      agree([a, b], %{wide: "true", size: "100", name: "Ann"}, c)
      set(a, :wide, "false")
      agree([a, b], %{wide: "false", size: "100", name: "Ann"}, c)
    end
  end

  # The hidden input of a select tells its form of a choice (`Brando.PublishInput`). When a
  # colleague made it the form has it already, and they can have chosen again since.
  test "a choice that the page tells of by itself is nobody's, and one that was made in it is its editor's", c do
    {a, b} = editors(c)
    set(b, :size, "100")
    await(fn -> shown(a, [:size]) == %{size: "100"} end)
    html = render(a)
    set(b, :size, "50")
    await(fn -> shown(a, [:size]) == %{size: "50"} end)
    tells = &at_once(a, html, "card", [{:also, ["_publish_input"], &1}, {@inputs.size, "100"}])

    tells.("nobody")
    set(b, :note, "Bob")
    agree([a, b], %{size: "50", note: "Bob"}, c)
    # As a page from before there was a word for the other says it too
    tells.("true")
    agree([a, b], %{size: "100", note: "Bob"}, c)
  end

  # The select of a template or a palette sets where it is from too, and tells of that first
  test "a palette, or a template, that is picked again after a colleague's is taken", c do
    [light, dark] = for key <- ~w(light dark), do: Factory.insert(:palette, key: key, name: key, creator_id: c.ann.id)
    [tall, wide] = for name <- ~w(Tall Wide), do: container(name, c.ann)
    block = %{"uid" => "wrap", "type" => "container", "source" => to_string(Page.Blocks)}
    block = Map.merge(block, %{"palette_id" => light.id, "container_id" => tall.id})
    block = %Block{} |> Block.recursive_block_changeset(block, c.ann) |> Repo.insert!()
    Repo.insert!(%Page.Blocks{entry_id: c.page.id, block_id: block.id, sequence: 1})
    {a, b} = editors(c)
    has = fn view -> view |> render() |> form_params("#entry_block_form-wrap") |> get_in(@block) end

    pick = fn view, field, id ->
      [origin, input] = for name <- ["origin", "id"], do: @block ++ ["#{field}_#{name}"]
      at_once(view, render(view), "wrap", [{:also, input, id}, {origin, "local"}, {input, id}])
    end

    for {field, was, other} <- [{"palette", light, dark}, {"container", tall, wide}] do
      for {view, picked} <- [{b, "#{other.id}"}, {a, "#{was.id}"}] do
        pick.(view, field, picked)
        for page <- [a, b], do: await(fn -> has.(page)["#{field}_id"] == picked end)
      end
    end

    save(a)
    assert %{palette_id: palette, container_id: template} = Repo.get!(Block, block.id)
    assert {palette, template} == {light.id, tall.id}
  end

  test "an editor's draft has what they typed, and nothing the page still had of a colleague's", c do
    {a, b} = editors(c)
    html = render(a)
    for {input, value} <- [name: "once", name: "Bob", wide: "true", size: "100"], do: set(b, input, value)
    await(fn -> shown(a, [:size]) == %{size: "100"} end)
    set(a, :note, "Ann", html)
    flush_all()

    values = fn user ->
      for draft <- drafts(user), edit <- draft.edits, field <- edit.value["fields"], do: field["value"]
    end

    assert values.(c.ann) == ["Ann"]
    assert Enum.sort_by(values.(c.bob), &inspect/1) == ["100", "Bob", true]
  end

  # A block is shown once more when its editor leaves a field that a colleague has changed.
  # The form is made of what the block field has, and an edit is on its way to it, here as
  # what comes back from a dialog.
  test "an edit that crosses the form a block gets is shown all the same", c do
    {a, b} = editors(c)
    focus = &send_update(a.pid, BlockField, [{:id, "page_form-blocks-blocks"}, {:event, "local_focus"} | &1])
    focus.(uid: "card", field: "note")
    set(b, :size, "100")
    await(fn -> shown(a, [:size]) == %{size: "100"} end)

    :sys.suspend(a.pid)
    focus.(uid: nil, field: nil)

    send_update(a.pid, BlockComponent,
      id: "block-card",
      event: "update_ref_data",
      ref_name: "body",
      ref_data: %{text: "Ann"}
    )

    :sys.resume(a.pid)
    settle(a)

    agree([a, b], %{size: "100", text: "Ann"}, c)
  end
end

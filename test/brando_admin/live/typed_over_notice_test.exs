defmodule BrandoAdmin.TypedOverNoticeTest do
  # What an editor typed offline where a colleague's change stays: the notice above
  # the form, through real LiveViews. What stays where, and why, is in
  # `BrandoAdmin.EntryFieldSyncTest`, `BrandoAdmin.LateRejoinTest` and
  # `BrandoAdmin.EmbeddedRowSequencesTest`.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.EditSessionRejoin
  import Brando.TwoArticleEditors
  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts.RecoveryEdit
  alias Brando.EditSession

  setup c do
    if c[:shared], do: put_test_env(:collaborative_text, true)
    two_editors(c)
  end

  @block ["entry_block", "block"]
  @text Brando.EditSessionEditors.text_path()
  @in_block ~w(refs 0 data data text)

  # Ann types `typed` offline, while Bob does `fun`
  defp offline(c, typed, fun) do
    html = render(c.a)
    kill_live(c.a)
    fun.()
    settle(c.b)
    a = open(c.conn, c.article)

    page_returns(a, html, "article_form", for({name, value, was} <- typed, do: input(html, name, value, was)))
    settle(a)
    a
  end

  defp input(html, {uid, name}, value, was),
    do: typed_in_block(html, uid, "blocks", @block ++ List.wrap(name), value, was: was)

  defp input(_html, name, value, was), do: typed_input("article[#{name}]", value, was: was)

  # With Bob's name as he has it here
  defp notice(c, view) do
    settle(view)

    for text <-
          view
          |> render()
          |> Floki.parse_document!()
          |> Floki.find("[data-testid=typed-over] h2, [data-testid=typed-over] p"),
        do: text |> Floki.text() |> String.split() |> Enum.join(" ") |> String.replace(c.bob.name, "Bob")
  end

  defp click(view, action),
    do: view |> element("[data-testid=typed-over] button[data-action=#{action}]") |> render_click()

  test "names the field and whose version is there, and puts the editor's in with one click", c do
    a = offline(c, [{"title", "Ann's", "Blocks"}], fn -> type_title(c.b, "Bob's") end)

    assert notice(c, a) == [
             "Bob changed Title while you were away",
             "Their version is in the entry now, and yours is kept."
           ]

    refute has_element?(a, "[data-testid=draft-notice]")
    assert notice(c, c.b) == []

    click(a, "use")
    for view <- [a, c.b], do: await(fn -> title(view) == "Ann's" end)
    assert notice(c, a) == []
  end

  test "keeps the colleague's with one click, and the editor's among the recovery copies", c do
    a = offline(c, [{"title", "Ann's", "Blocks"}], fn -> type_title(c.b, "Bob's") end)
    click(a, "keep")
    assert notice(c, a) == []
    for view <- [a, c.b], do: assert(title(view) == "Bob's")

    a |> element("#article_form-save-state-component button[phx-click=draft_open], .draft-save-history") |> render_click()
    assert a |> element("[data-testid=draft-panel]") |> render() =~ "Ann&#39;s"
  end

  test "goes on naming what is there, and goes away once both have come to the same", c do
    a = offline(c, [{"title", "Ann's", "Blocks"}], fn -> type_title(c.b, "Bob's") end)
    save(c.b)
    type_title(c.b, "Bob's, again")
    await(fn -> title(a) == "Bob's, again" end)
    assert ["Bob changed Title while you were away" | _] = notice(c, a)

    type_title(c.b, "Ann's")
    await(fn -> notice(c, a) == [] end)
    type_title(c.b, "Bob's, last")
    await(fn -> notice(c, a) != [] end)

    # What she types there herself is over it
    type_title(a, "Ann's, now")
    await(fn -> notice(c, a) == [] end)
  end

  test "stays when a block is deleted under the editor's hands too, and they discard that", c do
    a = offline(c, [{"title", "Ann's", "Blocks"}], fn -> type_title(c.b, "Bob's") end)
    type(a, "one", "<p>Ann's one</p>")
    await(fn -> shown_text(c.b, "one") == "<p>Ann's one</p>" end)
    blocks(c.b, event: "delete_block", uid: "one")
    await(fn -> has_element?(a, "[data-testid=taken-out]") end)
    assert [_, _] = notice(c, a)
    a |> element("[data-testid=taken-out] button", "Discard") |> render_click()
    refute has_element?(a, "[data-testid=taken-out]")
    assert ["Bob changed Title while you were away", _] = notice(c, a)
  end

  # Bob's was in both when she left, and he changes it once more
  test "asks about what the editor has set back to what is saved too", c do
    type_title(c.b, "Bob's")
    describe(c.b, "one", "Bob's one")
    await(fn -> {title(c.a), description(c.a, "one")} == {"Bob's", "Bob's one"} end)

    a =
      offline(c, [{"title", "Blocks", "Bob's"}, {{"one", "description"}, "", "Bob's one"}], fn ->
        type_title(c.b, "Bob's, again")
        describe(c.b, "one", "Bob's one, again")
      end)

    await(fn -> match?(["Bob changed Title and " <> _ | _], notice(c, a)) end)
    assert in_drafts(c.ann) == [["blocks", "blocks", "one"], ["title"]]
    click(a, "use")

    for view <- [a, c.b],
        do: await(fn -> {title(view), description(view, "one") || ""} == {"Blocks", ""} end)

    assert notice(c, a) == []
  end

  # What was kept apart from the entry is with its editor until they or a save are done with
  # it. The entry can have the same in the database, with a colleague's unsaved over it.
  describe "what the editor set back to what is saved" do
    # The one of Ann's tabs that edits offers what the other one had
    defp tab(c, name) do
      params = %{"brando_tab" => name, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
      c.conn |> Phoenix.LiveViewTest.put_connect_params(params) |> open(c.article)
    end

    defp offered?(view), do: has_element?(view, "[data-testid=draft-notice]")

    defp review(view) do
      view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
      panel(view)
    end

    test "in a tab that edits no more is offered in the other one, also once a colleague has saved", c do
      type_title(c.b, "Bob's")
      await(fn -> title(c.a) == "Bob's" end)
      html = render(c.a)
      kill_live(c.a)
      other = tab(c, "other")
      a = tab(c, "first")

      page_returns(a, html, "article_form", [typed_input("article[title]", "Blocks", was: "Bob's")])
      await(fn -> offered?(other) end)
      assert title(other) == "Bob's"
      review = review(other)
      for text <- ["Bob&#39;s", "Blocks"], do: assert(review =~ text)
      press(other, "draft_dismiss")

      save(c.b)
      settle(other)
      assert in_drafts(c.ann) == [["title"]]
      other |> element(".draft-save-history") |> render_click()
      press(other, "draft_restore")
      for view <- [other, c.b], do: await(fn -> title(view) == "Blocks" end)
      save(other)
      assert Repo.reload!(c.article).title == "Blocks"
    end

    test "in a tab that edits no more is done with once the editor has saved the same in the other one", c do
      type_title(c.b, "Bob's")
      await(fn -> title(c.a) == "Bob's" end)
      html = render(c.a)
      kill_live(c.a)
      other = tab(c, "other")
      a = tab(c, "first")
      page_returns(a, html, "article_form", [typed_input("article[title]", "Blocks", was: "Bob's")])
      await(fn -> offered?(other) end)

      # Typed there anew. What she had is there then, and may be another's to change yet
      type_title(other, "Blocks")
      assert ["title"] in in_drafts(c.ann)
      save(other, false)
      assert_redirect(other)
      Brando.Test.EditSessionFlushes.flush_all()
      await(fn -> in_drafts(c.ann) == [] end)
    end

    # Ann's title in another tab is what the entry has, and her description isn't
    defp half_there(c) do
      type_title(c.b, "Bob's")
      await(fn -> title(c.a) == "Bob's" end)
      html = render(c.a)
      kill_live(c.a)
      other = tab(c, "other")
      typed = [{"title", "Blocks", "Bob's"}, {{"one", "description"}, "Ann's one", ""}]
      inputs = for {name, value, was} <- typed, do: input(html, name, value, was)
      c |> tab("first") |> page_returns(html, "article_form", inputs)
      await(fn -> offered?(other) end)
      type_title(c.b, "Blocks")
      await(fn -> title(other) == "Blocks" end)
      kill_live(other)
      a = tab(c, "other")
      await(fn -> offered?(a) end)
      assert in_drafts(c.ann) == [["blocks", "blocks", "one"], ["title"]]
      a
    end

    test "is left where it is by a restore that didn't show it, whatever a colleague does meanwhile", c do
      a = half_there(c)
      assert added(review(a)) == ["Description", "Ann's one"]

      type_title(c.b, "New")
      await(fn -> title(a) == "New" end)
      press(a, "draft_restore")
      for view <- [a, c.b], do: await(fn -> description(view, "one") == "Ann's one" end)
      Brando.Test.EditSessionFlushes.flush_all()
      for view <- [a, c.b], do: assert(title(view) == "New")
      await(fn -> {["title"], "Blocks"} in kept(c.ann) end)

      a |> element(".draft-save-history") |> render_click()
      assert added(panel(a)) == ["Blocks"]
      press(a, "draft_restore")
      for view <- [a, c.b], do: await(fn -> title(view) == "Blocks" end)
    end

    test "is in the review when a colleague has put theirs in its place since the entry was opened", c do
      a = half_there(c)
      type_title(c.b, "New")
      await(fn -> title(a) == "New" end)
      assert added(review(a)) == ["Description", "Ann's one", "Blocks"]
      press(a, "draft_restore")
      for view <- [a, c.b], do: await(fn -> {title(view), description(view, "one")} == {"Blocks", "Ann's one"} end)
    end

    # The lines the review has that the entry doesn't
    defp added(review) do
      text = review |> Floki.parse_document!() |> Floki.text(sep: "\n")
      for [_, line] <- Regex.scan(~r/Added:\s+(.+)/, text), do: String.trim(line)
    end

    defp kept(owner) do
      from(e in RecoveryEdit,
        join: d in assoc(e, :draft),
        where: d.owner_id == ^owner.id and not is_nil(e.value),
        select: {e.address, e.value}
      )
      |> Repo.all()
      |> Enum.map(fn {address, value} -> {address, value["title"]} end)
    end

    @tag shared: true
    test "in a text that is typed together, which a colleague had typed in before, is offered", c do
      type_bound(c.b, "#entry_block_form-one", @text, "Bob's ")
      shown = &Brando.EditSessionEditors.shown_text(&1, "one")
      await(fn -> shown.(c.a) == "<p>Bob's one</p>" end)
      a = offline(c, [{{"one", @in_block}, "<p>one</p>", "<p>Bob's one</p>"}], fn -> :ok end)
      await(fn -> offered?(a) end)
      assert {shown.(a), in_drafts(c.ann)} == {"<p>Bob's one</p>", [["blocks", "blocks", "one"]]}

      save(c.b)
      settle(a)
      review(a)
      press(a, "draft_restore")
      for view <- [a, c.b], do: await(fn -> shown.(view) == "<p>one</p>" end)
    end

    test "is asked about again when a colleague's comes back to a session that began without them", c do
      type_title(c.b, "Bob's")
      describe(c.b, "one", "Bob's one")
      await(fn -> {title(c.a), description(c.a, "one")} == {"Bob's", "Bob's one"} end)

      a =
        offline(c, [{"title", "Blocks", "Bob's"}, {{"one", "description"}, "", "Bob's one"}], fn ->
          type_title(c.b, "Bob's, again")
          describe(c.b, "one", "Bob's one, again")
        end)

      await(fn -> notice(c, a) != [] end)
      hold(c.b)
      kill_live(a)
      kill_session(c.article)
      a = open(c.conn, c.article)
      assert {title(a), notice(c, a)} == {"Blocks", []}
      await(fn -> not has_element?(a, ".draft-save-history") end)
      release(c.b)
      await_joined(c.b, c.article)
      await(fn -> title(a) == "Bob's, again" end)
      await(fn -> match?(["Bob changed Title and " <> _ | _], notice(c, a)) end)
      assert in_drafts(c.ann) == [["blocks", "blocks", "one"], ["title"]]
    end

    test "is done with once a save has stored the same", c do
      type_title(c.b, "Bob's")
      await(fn -> title(c.a) == "Bob's" end)
      a = offline(c, [{"title", "Blocks", "Bob's"}], fn -> type_title(c.b, "Bob's, again") end)
      type_title(c.b, "Blocks")
      await(fn -> notice(c, a) == [] end)
      kill_live(a)
      a = open(c.conn, c.article)
      assert notice(c, a) == []
      await(fn -> not has_element?(a, ".draft-save-history") end)
      assert in_drafts(c.ann) == [["title"]]

      save(c.b)
      settle(a)
      await(fn -> in_drafts(c.ann) == [] end)
    end

    test "is done with once a save has stored the same while she was away", c do
      type_title(c.b, "Bob's")
      await(fn -> title(c.a) == "Bob's" end)
      a = offline(c, [{"title", "Blocks", "Bob's"}], fn -> type_title(c.b, "Bob's, again") end)
      await(fn -> notice(c, a) != [] end)
      kill_live(a)
      # An entry tells the second it was saved in
      Repo.update_all(RecoveryEdit, set: [updated_at: DateTime.add(DateTime.utc_now(), -1, :hour)])
      type_title(c.b, "Blocks")
      save(c.b)
      assert in_drafts(c.ann) == [["title"]]

      a = open(c.conn, c.article)
      await(fn -> in_drafts(c.ann) == [] end)
      assert notice(c, a) == []
    end
  end

  test "names three of several, a block by its module, and is where the editor picks", c do
    typed = [
      {"title", "Ann's", "Blocks"},
      {"year", "1999", ""},
      {{"one", "description"}, "Ann's one", ""},
      {{"two", "description"}, "Ann's two", ""}
    ]

    a =
      offline(c, typed, fn ->
        type_title(c.b, "Bob's")
        type_year(c.b, "2001")
        for uid <- ~w(one two), do: describe(c.b, uid, "Bob's #{uid}")
      end)

    await(fn -> match?(["Bob changed Title, Year, " <> _ | _], notice(c, a)) end)
    [heading | _] = notice(c, a)
    assert heading =~ ~r/^Bob changed Title, Year, .+ and 1 more while you were away$/
    assert has_element?(a, "[data-testid=typed-over] a", "Title")

    # With what the colleague has there, which isn't saved
    click(a, "compare")
    panel = a |> element("[data-testid=draft-panel]") |> render()
    for text <- ["Bob&#39;s", "Ann&#39;s", "Bob&#39;s one", "Ann&#39;s two", "2001", "1999"], do: assert(panel =~ text)
    refute panel =~ ">Blocks<"

    picks = "[data-testid=draft-panel] [data-testid=typed-over-picks]"
    a |> element("#{picks} label", "Year") |> render_click()
    a |> element("#{picks} label:last-child") |> render_click()
    a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()

    for view <- [a, c.b] do
      await(fn -> title(view) == "Ann's" end)
      await(fn -> description(view, "one") == "Ann's one" end)
      assert {year(view), description(view, "two")} == {"2001", "Bob's two"}
    end

    assert notice(c, a) == []
  end

  defp press(view, event), do: view |> element("[data-testid=draft-panel] button[phx-click=#{event}]") |> render_click()
  defp panel(view), do: view |> element("[data-testid=draft-panel]") |> render()
  defp in_drafts(user), do: user |> Brando.Test.EditSessionFlushes.stored_edits() |> Map.keys() |> Enum.sort()

  test "is about what it names, and not what the editor has typed there again", c do
    typed = [{"title", "Ann's", "Blocks"}, {"year", "1999", ""}, {{"one", "description"}, "Ann's one", ""}]

    a =
      offline(c, typed, fn ->
        type_title(c.b, "Bob's")
        type_year(c.b, "2001")
        describe(c.b, "one", "Bob's one")
      end)

    await(fn -> match?(["Bob changed Title, Year and Text" <> _ | _], notice(c, a)) end)
    assert in_drafts(c.ann) == [["blocks", "blocks", "one"], ["title"], ["year"]]

    type_title(a, "Ann's, again")
    describe(a, "one", "Ann's one, again")
    await(fn -> match?(["Bob changed Year while" <> _ | _], notice(c, a)) end)
    # Nor does the next visit tell of them, when they are saved by then
    Brando.Test.EditSessionFlushes.flush_all()
    save(a)
    assert in_drafts(c.ann) == [["year"]]

    click(a, "use")
    for view <- [a, c.b], do: await(fn -> year(view) == "1999" end)
    assert {title(a), description(a, "one")} == {"Ann's, again", "Ann's one, again"}
  end

  describe "with text that is typed together" do
    @describetag shared: true

    # Types `text` at the start of an input that has the focus, as its page does
    defp type_bound(view, form, path, text) do
      target = with_target(view, cid_of(view, form))
      send_text = fn payload -> render_hook(target, "shared_text", Map.put(payload, :path, path)) end
      send_text.(%{bind: true})
      assert_reply(view, %{name: name, snapshot: snapshot, kind: kind})
      doc = Yex.Doc.new()
      :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
      insert(kind, doc, name, text)
      send_text.(%{name: name, update: Base.encode64(Yex.encode_state_as_update!(doc))})
      assert_reply(view, %{ok: true})
      settle(view)
    end

    defp insert(:plain, doc, name, text), do: doc |> Yex.Doc.get_text(name) |> Yex.Text.insert(0, text)

    defp insert(:rich, doc, name, text) do
      paragraph = doc |> Yex.Doc.get_xml_fragment(name) |> Yex.XmlFragment.get(0)
      paragraph |> Yex.XmlElement.get(0) |> Yex.XmlText.insert(0, text)
    end

    test "goes away for good when the editor types in the text again", c do
      a =
        offline(c, [{{"one", @in_block}, "<p>Ann's</p>", "<p>one</p>"}], fn ->
          type_bound(c.b, "#entry_block_form-one", @text, "Bob's ")
        end)

      await(fn -> match?(["Bob changed" <> _ | _], notice(c, a)) end)
      type_bound(a, "#entry_block_form-one", @text, "Ann's and ")
      assert notice(c, a) == []
      save(a)
      Brando.Test.EditSessionFlushes.flush_all()
      assert notice(c, a) == []
      assert in_drafts(c.ann) == []
      assert Brando.EditSessionEditors.shown_text(a, "one") == "<p>Ann's and Bob's one</p>"
    end

    test "is about a colleague's last word in a text that the editor had typed in too", c do
      type_bound(c.a, "#article_form-el", ~w(article title), "Ann's ")
      type_bound(c.a, "#entry_block_form-one", @text, "Ann's ")
      await(fn -> Brando.EditSessionEditors.shown_text(c.b, "one") == "<p>Ann's one</p>" end)

      typed = [
        {"title", "Ann's, offline", "Ann's Blocks"},
        {{"one", @in_block}, "<p>Ann's, offline</p>", "<p>Ann's one</p>"}
      ]

      a =
        offline(c, typed, fn ->
          type_bound(c.b, "#article_form-el", ~w(article title), "Bob's and ")
          type_bound(c.b, "#entry_block_form-one", @text, "Bob's and ")
        end)

      assert {title(a), Brando.EditSessionEditors.shown_text(a, "one")} ==
               {"Bob's and Ann's Blocks", "<p>Bob's and Ann's one</p>"}

      assert ["Bob changed Title and " <> _ | _] = notice(c, a)

      click(a, "use")

      for view <- [a, c.b] do
        await(fn -> title(view) == "Ann's, offline" end)
        await(fn -> Brando.EditSessionEditors.shown_text(view, "one") == "<p>Ann's, offline</p>" end)
      end

      assert notice(c, a) == []
    end
  end

  test "is about the last the editor typed of two pages", c do
    a = offline(c, [{"title", "Ann's first", "Blocks"}], fn -> type_title(c.b, "Bob's") end)
    a = offline(%{c | a: a}, [{"title", "Ann's second", "Blocks"}], fn -> type_title(c.b, "Bob's, again") end)
    await(fn -> match?(["Bob changed Title while" <> _ | _], notice(c, a)) end)
    click(a, "use")
    for view <- [a, c.b], do: await(fn -> title(view) == "Ann's second" end)
    await(fn -> notice(c, a) == [] end)
    refute has_element?(a, "[data-testid=draft-notice]")
  end

  test "shows what is there now in the review, and takes nothing over what it didn't show", c do
    a = offline(c, [{"title", "Ann's", "Blocks"}], fn -> type_title(c.b, "Bob's") end)
    click(a, "compare")
    old = a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render() |> shown()
    type_title(c.b, "Bob's, again")
    await(fn -> panel(a) =~ "Bob&#39;s, again" end)

    # A click that was on its way
    offer =
      a
      |> render()
      |> Floki.parse_document!()
      |> Floki.attribute("[data-testid=draft-panel] button[phx-click=draft_restore]", "phx-value-id")

    a |> with_target(cid_of(a, "#article_form-el")) |> render_hook("draft_restore", %{"id" => hd(offer), "shown" => old})
    assert title(a) == "Bob's, again"

    press(a, "draft_restore")
    for view <- [a, c.b], do: await(fn -> title(view) == "Ann's" end)
  end

  defp shown(button), do: button |> Floki.parse_fragment!() |> Floki.attribute("phx-value-shown") |> hd()

  test "is told from another by each of what it names, however many" do
    items = for n <- 1..60, do: %{offer: "an offer", address: ["blocks", "blocks", "block-#{n}"], there: "what is there"}
    another = List.update_at(items, -1, &%{&1 | there: "something else"})
    assert BrandoAdmin.Components.Form.TypedOver.print(items) != BrandoAdmin.Components.Form.TypedOver.print(another)
  end

  test "goes on when the review is closed, and what was picked in one says nothing of another", c do
    typed = [{"title", "Ann's", "Blocks"}, {"year", "1999", ""}]

    a =
      offline(c, typed, fn ->
        type_title(c.b, "Bob's")
        type_year(c.b, "2001")
      end)

    click(a, "compare")
    a |> element("[data-testid=typed-over-picks] label", "Year") |> render_click()
    press(a, "draft_dismiss")
    assert ["Bob changed Title and Year while" <> _ | _] = notice(c, a)

    click(a, "compare")
    a |> element("[data-testid=typed-over-picks] label", "Year") |> render_click()
    press(a, "draft_restore")
    for view <- [a, c.b], do: await(fn -> title(view) == "Ann's" end)
    assert {year(a), notice(c, a)} == {"2001", []}

    # What wasn't picked is among the copies, and can be taken from there
    Brando.Test.EditSessionFlushes.flush_all()
    a |> element(".draft-save-history") |> render_click()
    assert panel(a) =~ "1999"
    press(a, "draft_restore")
    for view <- [a, c.b], do: await(fn -> year(view) == "1999" end)
  end

  test "lets what the editor has typed again go once, also when that can't be written", c do
    typed = [{"title", "Ann's", "Blocks"}, {{"one", "description"}, "Ann's one", ""}]

    a =
      offline(c, typed, fn ->
        type_title(c.b, "Bob's")
        describe(c.b, "one", "Bob's one")
      end)

    await(fn -> match?(["Bob changed Title and" <> _ | _], notice(c, a)) end)
    [offer] = Repo.all(from d in Brando.Drafts.RecoveryDraft, where: fragment("(?->>'over')::boolean", d.payload))
    Repo.update_all(Brando.Drafts.RecoveryDraft, set: [writer: Ecto.UUID.generate()])

    type_title(a, "Ann's, again")
    describe(a, "one", "Ann's one, again")
    settle(a)
    assert notice(c, a) == []
    type_title(a, "Ann's, last")
    settle(a)
    assert {title(a), description(a, "one")} == {"Ann's, last", "Ann's one, again"}
    # The offer is as it was
    title = Repo.get_by!(RecoveryEdit, draft_id: offer.id, address: ["title"])
    assert title.value == %{"title" => "Ann's"}
  end

  test "is over for content that has been replaced since, whatever is typed", c do
    a = offline(c, [{"title", "Ann's", "Blocks"}], fn -> type_title(c.b, "Bob's") end)
    Brando.Test.EditSessionFlushes.flush_all()
    kill_live(a)
    Repo.update_all(Brando.Drafts.RecoveryDraft, set: [content_id: Ecto.UUID.generate()])

    a = open(c.conn, c.article)
    type_title(a, "Ann's, again")
    assert {title(a), notice(c, a)} == {"Ann's, again", []}
    # It is there to be looked at
    a |> element(".draft-save-history") |> render_click()
    assert panel(a) =~ "Ann&#39;s"
  end

  test "stays away when it is put away, whatever the editor types in its block later", c do
    text = ~w(refs 0 data data text)
    html = render(c.a)
    kill_live(c.a)
    describe(c.b, "one", "Bob's one")
    type(c.b, "one", "<p>Bob's</p>")
    settle(c.b)
    a = open(c.conn, c.article)
    in_text = typed_in_block(html, "one", "blocks", @block ++ text, "<p>Ann's</p>", was: "<p>Saved</p>")
    page_returns(a, html, "article_form", [input(html, {"one", "description"}, "Ann's one", ""), in_text])

    await(fn -> notice(c, a) != [] end)
    click(a, "keep")
    assert notice(c, a) == []
    describe(a, "one", "Ann's one, again")
    settle(a)
    assert notice(c, a) == []
    Brando.Test.EditSessionFlushes.flush_all()
    assert notice(c, open(c.conn, c.article)) == []
  end

  test "doesn't name a colleague who has left, or one of two", c do
    a = offline(c, [{"title", "Ann's", "Blocks"}], fn -> type_title(c.b, "Bob's") end)
    await(fn -> match?(["Bob changed Title" <> _ | _], notice(c, a)) end)
    kill_live(c.b)
    type_year(a, "1999")
    await(fn -> match?(["Somebody else changed Title while you were away" | _], notice(c, a)) end)
  end

  defp year(view), do: view |> render() |> form_params("#article_form_form") |> get_in(~w(article year))

  defp type_year(view, year) do
    params = view |> render() |> form_params("#article_form_form") |> put_in(~w(article year), year)
    view |> element("#article_form_form") |> render_change(Map.put(params, "_target", ~w(article year)))
  end

  # Bob's change is in the session, and hasn't come to Ann's page
  test "tells of what a colleague changed while the page was compared", c do
    html = render(c.a)
    kill_live(c.a)
    a = open(c.conn, c.article)
    typed = [input(html, {"one", "description"}, "Ann's", "")]

    before_it_writes(a, c.article, fn -> describe(c.b, "one", "Bob's") end, fn ->
      hand_typing(a, "article_form", typed)
    end)

    await(fn -> notice(c, a) != [] end)
    for view <- [a, c.b], do: await(fn -> description(view, "one") == "Bob's" end)
    click(a, "use")
    for view <- [a, c.b], do: await(fn -> description(view, "one") == "Ann's" end)
  end

  test "asks nothing of a block nobody has touched, however much a colleague types elsewhere", c do
    html = render(c.a)
    kill_live(c.a)
    a = open(c.conn, c.article)
    session = EditSession.whereis(EditSession.ref_for(c.article))
    base = base(session)
    {:ok, _} = EditSession.join(EditSession.ref_for(c.article), :blocks, {base, base}, user_id: c.bob.id)
    # A key for each time that hers is compared
    key = &{:op, :blocks, {:set_field, "two", ["block", "description"], "Bob's #{&1}", nil}}
    every_time(session, &match?({:late, pid, _, _, _, _} when pid == a.pid, &1), key)

    before_it_writes(a, c.article, fn -> describe(c.b, "two", "Bob's") end, fn ->
      hand_typing(a, "article_form", [input(html, {"one", "description"}, "Ann's", "")])
    end)

    for view <- [a, c.b], do: await(fn -> description(view, "one") == "Ann's" end)
    assert notice(c, a) == []
    assert description(a, "two") =~ "Bob's"
  end

  test "tells of what a colleague changed in a field while the page was compared", c do
    kill_live(c.a)
    a = open(c.conn, c.article)
    {:ok, session, _, _} = EditSession.join_text(EditSession.ref_for(c.article), user_id: c.bob.id, form: :article_form)
    bobs = %{key: :title, value: "Bob's", initial: "Blocks", source: :input, identity: nil}
    after_answer(session, &match?({:text, pid, {:validate, _, _}} when pid == a.pid, &1), {:text, {:fields, [bobs]}})
    hand_typing(a, "article_form", [typed_input("article[title]", "Ann's", was: "Blocks")])

    await(fn -> notice(c, a) != [] end)
    for view <- [a, c.b], do: await(fn -> title(view) == "Bob's" end)
    click(a, "use")
    for view <- [a, c.b], do: await(fn -> title(view) == "Ann's" end)
  end

  test "tells of what a colleague changed while the work of a late page was compared", c do
    # The session goes before it has heard of hers
    hold_session(c.article)
    describe(c.a, "one", "Ann's")
    hold(c.a)
    kill_session(c.article)
    session = await_joined(c.b, c.article)
    # What is done there first makes hers late. The form joins before its block field.
    await(fn -> base(session) != nil end)
    describe(c.b, "two", "Bob's")
    await(fn -> match?(%{"two" => _}, state(c.article).diffs) end)

    {:ok, info} =
      EditSession.join(EditSession.ref_for(c.article), :blocks, {base(session), base(session)}, user_id: c.bob.id)

    late? = &match?({:join, pid, :blocks, _, _, _} when pid == c.a.pid, &1)
    after_answer(info.session, late?, {:op, :blocks, {:set_field, "one", ["block", "description"], "Bob's", nil}})
    release(c.a)
    await_joined(c.a, c.article)

    await(fn -> notice(c, c.a) != [] end)
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "Bob's" end)
  end

  # What the page says a click is about, as it was drawn then
  defp asked(view, button \\ "[data-testid=typed-over] button[data-action=use]"),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(button, "phx-value-shown") |> hd()

  defp send_event(view, event, params),
    do: view |> with_target(cid_of(view, "#article_form-el")) |> render_hook(event, params)

  test "puts a block's in the place of what was there when it was asked for, and of nothing else", c do
    a = offline(c, [{{"one", "description"}, "Ann's", ""}], fn -> describe(c.b, "one", "Bob's") end)
    await(fn -> notice(c, a) != [] end)

    before_it_writes(a, c.article, fn -> describe(c.b, "one", "Bob's, again") end, fn -> click(a, "use") end)
    for view <- [a, c.b], do: await(fn -> description(view, "one") == "Bob's, again" end)
    settle(a)
    # It is still on offer
    await(fn -> match?(["Bob changed" <> _ | _], notice(c, a)) end)
    click(a, "use")
    for view <- [a, c.b], do: await(fn -> description(view, "one") == "Ann's" end)
    await(fn -> notice(c, a) == [] end)
  end

  test "takes a block out in the place of all there was in it when it was asked for", c do
    hold_session(c.article)
    blocks(c.a, event: "delete_block", uid: "one")
    settle(c.a)
    hold(c.a)
    kill_session(c.article)
    session = await_joined(c.b, c.article)
    await(fn -> base(session) != nil end)
    describe(c.b, "one", "Bob's")
    await(fn -> match?(%{"one" => _}, state(c.article).diffs) end)
    release(c.a)
    await_joined(c.a, c.article)
    await(fn -> notice(c, c.a) != [] end)

    shown = asked(c.a)
    describe(c.b, "one", "Bob's, again")
    await(fn -> description(c.a, "one") == "Bob's, again" end)
    settle(c.a)
    send_event(c.a, "typed_over_use", %{"shown" => shown})
    settle(c.a)
    assert "one" in state(c.article).order
    click(c.a, "use")
    await(fn -> "one" not in state(c.article).order end)
  end

  test "restores nothing for a click of a review that is closed, or shows something else", c do
    typed = [{"title", "Ann's", "Blocks"}, {"year", "1999", ""}]

    a =
      offline(c, typed, fn ->
        type_title(c.b, "Bob's")
        type_year(c.b, "2001")
      end)

    click(a, "compare")
    restore = "[data-testid=draft-panel] button[phx-click=draft_restore]"
    [id] = a |> render() |> Floki.parse_document!() |> Floki.attribute(restore, "phx-value-id")
    params = %{"id" => id, "shown" => asked(a, restore)}
    press(a, "draft_dismiss")
    send_event(a, "draft_restore", params)
    send_event(a, "draft_restore", %{"id" => id})
    settle(a)
    assert {title(a), year(a)} == {"Bob's", "2001"}
    assert ["Bob changed Title and Year while" <> _ | _] = notice(c, a)
  end

  test "goes on showing what was picked when there is one left to ask about", c do
    typed = [{"title", "Ann's", "Blocks"}, {"year", "1999", ""}]

    a =
      offline(c, typed, fn ->
        type_title(c.b, "Bob's")
        type_year(c.b, "2001")
      end)

    click(a, "compare")
    a |> element("[data-testid=typed-over-picks] label", "Year") |> render_click()
    type_title(c.b, "Ann's")
    await(fn -> not (a |> element("[data-testid=typed-over-picks]") |> render() =~ "Title") end)
    refute has_element?(a, "[data-testid=typed-over-picks] input[checked]")
    # Nothing is picked, so there is nothing to put in, and it is still asked about
    restore = "[data-testid=draft-panel] button[phx-click=draft_restore]"
    assert has_element?(a, restore <> "[disabled]")
    [id] = a |> render() |> Floki.parse_document!() |> Floki.attribute(restore, "phx-value-id")
    send_event(a, "draft_restore", %{"id" => id, "shown" => asked(a, restore)})
    settle(a)
    assert year(a) == "2001"
    press(a, "draft_dismiss")
    assert ["Bob changed Year while" <> _ | _] = notice(c, a)
  end

  test "asks no more about what wasn't picked, whatever else there is in the draft", c do
    typed = [{"title", "Ann's", "Blocks"}, {"year", "1999", ""}, {{"one", "description"}, "The same", ""}]

    a =
      offline(c, typed, fn ->
        type_title(c.b, "Bob's")
        type_year(c.b, "2001")
        describe(c.b, "one", "Bob's one")
      end)

    describe(c.b, "one", "The same")
    await(fn -> match?(["Bob changed Title and Year while" <> _ | _], notice(c, a)) end)
    click(a, "compare")
    a |> element("[data-testid=typed-over-picks] label", "Year") |> render_click()
    a |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    for view <- [a, c.b], do: await(fn -> title(view) == "Ann's" end)
    Brando.Test.EditSessionFlushes.flush_all()
    assert {year(a), notice(c, a)} == {"2001", []}
    assert ["blocks", "blocks", "one"] in in_drafts(c.ann)
  end

  defp late_text(view) do
    for item <- view |> render() |> Floki.parse_document!() |> Floki.find("[data-testid=late-text] li"),
        do: for(part <- ["h3", "p"], do: item |> Floki.find(part) |> Floki.text() |> String.trim())
  end

  test "shows what was typed offline to copy when nothing of it can be stored", c do
    html = render(c.a)
    kill_live(c.a)
    type_title(c.b, "Bob's")
    for uid <- ~w(one two), do: describe(c.b, uid, "Bob's #{uid}")
    settle(c.b)

    a = storing_nothing(fn -> open(c.conn, c.article) end)
    title = input(html, "title", "Ann's", "Blocks")
    block = input(html, {"two", "description"}, "Ann's two", "")
    page_returns(a, html, "article_form", [title, input(html, "year", "1999", ""), block])

    assert [["Title", "Ann's"], [in_block, "Ann's two"]] = late_text(a)
    assert in_block =~ ~r/^Block 2 › .+ › Description$/
    assert {title(a), year(a), description(a, "two")} == {"Bob's", "1999", "Bob's two"}
    # The page lets go of them
    keys = Enum.sort([title["key"], block["key"]])
    assert_push_event(a, "b:recovery", %{forget: [_ | _] = forget, hold: []})
    assert Enum.sort(forget) == keys
    refute_push_event(a, "b:alert", %{id: "unstored"}, 0)

    a |> element("[data-testid=late-text] button") |> render_click()
    assert late_text(a) == []
  end

  test "shows the text of a late page to copy when nothing of it can be stored", c do
    kill_live(c.a)
    c = %{c | a: storing_nothing(fn -> open(c.conn, c.article) end)}
    describe(c.a, "one", "Ann's")
    await(fn -> description(c.b, "one") == "Ann's" end)
    hold(c.a)
    kill_session(c.article)
    await_joined(c.b, c.article)
    describe(c.b, "one", "Bob's")
    release(c.a)
    await(fn -> has_element?(c.a, "[data-testid=late-text] p", "Ann's") end)
    # The block is shown anew after the notice
    await(fn -> description(c.a, "one") == "Bob's" end)
    assert notice(c, c.a) == []
    assert c.a |> element("[data-testid=late-text] h3") |> render() =~ ~r/Block 1 › .+ › Description</
    c.a |> element("[data-testid=late-text] button") |> render_click()
    refute has_element?(c.a, "[data-testid=late-text]")
  end

  test "shows the text in a block that the entry is written without when nothing of it can be stored", c do
    kill_live(c.a)
    c = %{c | a: storing_nothing(fn -> open(c.conn, c.article) end)}
    describe(c.a, "one", "Ann's")
    await(fn -> description(c.b, "one") == "Ann's" end)
    Brando.Repo.delete_all(Brando.SyncTest.Article.Blocks)
    EditSession.sync_saved(c.article)
    await(fn -> match?([[_block, "Ann's"]], late_text(c.a)) end)
    assert late_text(c.b) == []
  end

  defp base(session), do: Brando.EditSession.Data.base(:sys.get_state(session).data, :blocks)

  # The session ended without Ann's page, and Bob went on
  test "tells of what a page that was only late has too", c do
    describe(c.a, "one", "Ann's")
    await(fn -> description(c.b, "one") == "Ann's" end)
    hold(c.a)
    kill_session(c.article)
    await_joined(c.b, c.article)
    describe(c.b, "one", "Bob's")
    release(c.a)
    await_joined(c.a, c.article)

    # A page hears of who comes and goes from another process, which has no part in the test
    await(fn -> notice(c, c.a) != [] end)
    assert hd(notice(c, c.a)) =~ " changed Text › Description while you were away"
    click(c.a, "use")
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "Ann's" end)
  end
end

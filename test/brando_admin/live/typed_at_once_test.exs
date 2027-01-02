defmodule BrandoAdmin.TypedAtOnceTest do
  # Ann and Bob, both online, type in the same text before either has been drawn with
  # the other's: in an entry's field, in its rows, in its blocks and in the cards of a
  # transformer. Who comes second has not seen what they would replace, so it stays, and
  # theirs is on offer to them. The pages run their own script (`Brando.Test.EditorTab`).
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every open form.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.EntryPlaces, only: [article_with_places: 1, input: 3, shown: 2, stored: 1]
  import Brando.Test.EditSessionFlushes, only: [edits: 1, flush_all: 0, stored_drafts: 1]
  import Brando.TwoArticleEditors, only: [save: 1, save: 3]

  alias Brando.EditSession
  alias Brando.Test.EditorTab

  setup :article_with_places

  @moduletag card: true

  @places ~w(field item quote cell block_picture picked block card_text name)a

  defp editors(c), do: {open(c, :ann), open(c, :bob)}

  defp open(c, who) do
    path = "/admin/articles/update/#{c.article.id}/places"
    tab = EditorTab.open(c.conns[who], who, "article_form", path)
    Brando.Test.await_selector(tab.view, "[data-block-uid]")
    if c[:place] == :block, do: EditorTab.push(tab, "open_block_config", %{"uid" => "one"}, "#block-one")
    heard(tab)
  end

  # Until nobody has more to say
  defp heard(tab) do
    flush_all()
    {more?, tab} = EditorTab.hear(tab)
    EditorTab.settle(tab)
    if more?, do: heard(tab), else: tab
  end

  defp type(tab, place, text, opts \\ []) do
    {form, path} = input(tab.html, place, 0)
    EditorTab.type(tab, form, path, in_place(place, text), opts)
  end

  defp in_place(:card_text, text), do: "<p>#{text}</p>"
  defp in_place(_place, text), do: text

  # Both are in it, and who is `first` comes to the session first
  defp at_once({a, b}, place, {first, second}) do
    EditorTab.late(b, fn ->
      a = type(a, place, first)
      EditorTab.settle(a)
      b = type(b, place, second, behind: true)
      {a, b}
    end)
    |> then(fn {a, b} -> {heard(a), heard(b)} end)
  end

  defp shows?(views, place, text) do
    text = in_place(place, text)
    for %{view: view} <- List.wrap(views), do: await(fn -> hd(shown(view, [place])[place]) == text end)
  end

  # Another input in the same form
  defp beside(tab, place) do
    case input(tab.html, place, 0) do
      {"article_form_form" = form, _path} -> {form, ~w(article slug)}
      {form, _path} when place == :block -> {form, ~w(entry_block block refs 0 data data text)}
      {form, _path} -> {form, ~w(entry_block block description)}
    end
  end

  defp script_shows(tab, place) do
    {form, path} = input(tab.html, place, 0)
    EditorTab.value(tab, form, path)
  end

  # His own text is in the input he is in, and in what his page sends with a save
  defp save_as_shown(tab, place) do
    {form, path} = input(tab.html, place, 0)
    text = script_shows(tab, place)
    save(tab.view, true, if(form == "article_form_form", do: &put_in(&1, path, text), else: & &1))
  end

  defp kept(c, who), do: for(draft <- stored_drafts(c[who]), into: [], do: inspect(edits(draft), limit: :infinity))
  defp asked?(%{view: view}), do: has_element?(view, "[data-testid=typed-over]")

  # His event waits in his page when hers reaches the session, which has told him by then
  defp on_its_way({a, b}, place, {first, second}) do
    EditorTab.late(b, fn ->
      b = type(b, place, second, behind: true)
      a = type(a, place, first)
      EditorTab.settle(a)
      flush_all()
      {a, b}
    end)
    |> then(fn {a, b} -> {heard(a), heard(b)} end)
  end

  # The session has the last of `fun` and says nothing until then
  defp answered_at_once(c, %{view: view}, fun) do
    session = c.article |> EditSession.ref_for() |> EditSession.whereis()
    :sys.suspend(session)
    result = fun.()
    :sys.suspend(view.pid)
    :sys.resume(session)
    flush_all()
    :sys.resume(view.pid)
    result
  end

  for place <- @places do
    @tag place: place
    test "what was on its way in a #{place} when a colleague's came is no later than that", %{place: place} = c do
      {a, b} = on_its_way(editors(c), place, {"Ann 1", "Bob 1"})
      shows?([a, b], place, "Ann 1")
      await(fn -> asked?(b) end)
      refute asked?(a)
      assert [_kept] = kept(c, :bob) |> Enum.filter(&(&1 =~ "Bob 1"))
      assert script_shows(b, place) == in_place(place, "Bob 1")
      assert b |> EditorTab.blur() |> script_shows(place) == in_place(place, "Ann 1")
    end
  end

  # LiveView can send his text once more as he leaves it
  for place <- @places do
    # He has seen what is there, and the session has made nothing of his all the same: it was
    # changed twice since his page was compared with it
    @tag place: place
    test "what was on its way in a #{place} when a colleague's came and went goes in", %{place: place} = c do
      {a, b} = editors(c)
      {form, path} = input(a.html, place, 0)
      was = script_shows(a, place)

      {a, b} =
        EditorTab.late(b, fn ->
          b = type(b, place, "Bob 1", behind: true)
          a = a |> type(place, "Ann 1") |> heard() |> EditorTab.type(form, path, was) |> heard()
          {a, b}
        end)

      {a, b} = {heard(a), heard(b)}
      shows?([a, b], place, "Bob 1")
      refute asked?(b)
    end

    @tag place: place
    test "what was refused in a #{place} stays out when something beside it changes, and he leaves it",
         %{place: place} = c do
      {a, b} = on_its_way(editors(c), place, {"Ann 1", "Bob 1"})
      await(fn -> asked?(b) end)
      {form, path} = beside(a, place)
      a = a |> EditorTab.type(form, path, "beside") |> heard()
      b = heard(b)
      assert EditorTab.value(b, form, path) == "beside"
      assert script_shows(b, place) == in_place(place, "Bob 1")
      b = b |> EditorTab.blur() |> heard()
      assert script_shows(b, place) == in_place(place, "Ann 1")
      shows?([a, b], place, "Ann 1")
    end
  end

  # Opens the popover of the first picture's text. Returns what its script does with one that
  # is typed there (`hooks/GalleryTextEditor`).
  defp popover(%{view: view}, place) do
    {within, kind} =
      if place == :picture, do: {"#article_photos-gallery-upload-trigger", "alt"}, else: {"#block-album", "caption"}

    view |> element("#{within} .gallery-object:nth-of-type(1) .gallery-tile-icon[phx-click*=#{kind}]") |> render_click()
    [editor] = view |> render() |> Floki.parse_document!() |> Floki.find("#{within} .gallery-text-editor")
    [save, params] = for name <- ~w(save-event params), do: editor |> Floki.attribute("data-#{name}") |> hd()
    was = Floki.text(Floki.find(editor, "textarea")) <> Enum.join(Floki.attribute(editor, ".tiptap-text", "value"))

    fn text ->
      said = %{"value" => text, "was" => was, "stamp" => "#{Ecto.UUID.generate()}:1"}

      view
      |> with_target(cid_of(view, "#{within} .gallery-text-editor"))
      |> render_hook(save, Map.merge(Jason.decode!(params), said))
    end
  end

  for place <- [:picture, :block_picture] do
    @tag place: place
    test "a #{place}'s text that is written in its popover isn't put over one that came meanwhile", %{place: place} = c do
      {a, b} = editors(c)
      said = &if(place == :picture, do: &1, else: "<p>#{&1}</p>")
      [anns, bobs] = for tab <- [a, b], do: popover(tab, place)
      anns.(said.("Ann 1"))
      a = heard(a)
      b = heard(b)
      bobs.(said.("Bob 1"))
      {a, b} = {heard(a), heard(b)}
      shows?([a, b], place, said.("Ann 1"))
      assert asked?(b)
      refute asked?(a)
      assert [_kept] = kept(c, :bob) |> Enum.filter(&(&1 =~ "Bob 1"))

      # What he has seen he can write over
      popover(b, place).(said.("Bob 2"))
      shows?([heard(a), heard(b)], place, said.("Bob 2"))
    end
  end

  # The session has refused his, and stored all it has of his, before his form hears of either
  for place <- @places do
    @tag place: place
    test "what was refused in a #{place} is nothing his page takes for stored", %{place: place} = c do
      {a, b} = editors(c)
      {form, path} = input(a.html, place, 0)
      was = EditorTab.value(a, form, path)
      a = a |> type(place, "Ann 1") |> heard()

      b =
        answered_at_once(c, b, fn ->
          b = type(b, place, "Bob 1", behind: true)
          for _hop <- 1..2, do: EditorTab.settle(b)
          b
        end)

      b = heard(b)
      assert [_kept] = kept(c, :bob) |> Enum.filter(&(&1 =~ "Bob 1"))
      a = a |> EditorTab.type(form, path, was) |> heard()
      b = b |> heard() |> type(place, "Bob 12") |> heard()
      shows?([a, b], place, "Bob 12")
    end
  end

  for place <- @places do
    @tag place: place
    test "what was saved in a #{place} counts as well", %{place: place} = c do
      {a, b} = editors(c)
      b = b |> type(place, "Bob 1") |> heard()
      a = a |> type(place, "Ann 1") |> heard()
      save(a.view)
      b = heard(b)
      {a, b} = {heard(a), b |> type(place, "Bob 12") |> heard()}
      shows?([a, b], place, "Ann 1")
      await(fn -> asked?(b) end)
      refute asked?(a)
      save_as_shown(b, place)
      b = heard(b)
      assert hd(stored(c)[place]) == in_place(place, "Ann 1")
      assert [_kept] = kept(c, :bob) |> Enum.filter(&(&1 =~ "Bob 12"))
      assert b |> EditorTab.blur() |> script_shows(place) == in_place(place, "Ann 1")
    end

    # One who has seen it types on in it, and saves before their page has heard that it came
    @tag place: place
    test "what is typed on in a #{place} that a colleague has saved is in a save that comes at once",
         %{place: place} = c do
      {a, b} = editors(c)
      b = b |> type(place, "Bob 1") |> heard()
      save(b.view)
      a = heard(a)
      # Both are there before her form has done anything with the first
      form = cid_of(a.view, "#article_form-el")

      queue_events(a.view, fn push ->
        type(a, place, "Bob 1, Ann", behind: true)
        push.(form, "hook", "save_form", %{"stay" => true, "form" => ""})
      end)

      assert_push_event(a.view, "b:submit", %{token: token}, 5_000)
      push_save(a.view, "article_form", %{"token" => token})
      {a, b} = {heard(a), heard(b)}
      assert hd(stored(c)[place]) == in_place(place, "Bob 1, Ann")
      shows?([a, b], place, "Bob 1, Ann")
      for tab <- [a, b], do: refute(asked?(tab))
    end

    # Nothing of Bob's is in his input that the server hasn't: he sees hers there, and types on
    # in that. A block's settings are closed when he is back.
    if place != :block do
      @tag place: place
      test "what was saved in a #{place} is shown to one who is back in it", %{place: place} = c do
        {a, b} = editors(c)
        b = b |> type(place, "Bob 1") |> heard() |> EditorTab.lose(:noticed)
        a = a |> type(place, "Ann 1") |> heard()
        save(a.view)
        b = b |> EditorTab.return(%{}) |> heard()
        assert script_shows(b, place) == in_place(place, "Ann 1")
        {a, b} = {heard(a), b |> type(place, "Ann 1, Bob 2") |> heard()}
        shows?([a, b], place, "Ann 1, Bob 2")
        for tab <- [a, b], do: refute(asked?(tab))
      end
    end
  end

  defp notice(c, %{view: view}) do
    texts =
      view |> render() |> Floki.parse_document!() |> Floki.find("[data-testid=typed-over] h2, [data-testid=typed-over] p")

    for text <- texts, do: text |> Floki.text() |> String.replace([c.ann.name, c.bob.name], "Ann")
  end

  test "the notice says who has changed the text, and how many it is about", c do
    {a, b} = at_once(editors(c), :name, {"Ann 1", "Bob 1"})

    assert notice(c, b) == [
             "Ann changed this text while you were writing in it",
             "Ann’s version is there now, and yours is kept."
           ]

    {_a, b} = at_once({a, b}, :field, {"Ann 1", "Bob 1"})
    assert [several, _kept] = notice(c, b)
    assert several =~ ~r/^Ann changed Title and .+ while you were writing in them$/

    # She has left
    EditorTab.close(a)
    await(fn -> match?(["Somebody changed " <> _, "That version is there now, and yours is kept."], notice(c, b)) end)
  end

  for place <- @places do
    @tag place: place
    test "what the first has typed in a #{place} stays, and the second is offered theirs", %{place: place} = c do
      {a, b} = at_once(editors(c), place, {"Ann 1", "Bob 1"})
      shows?([a, b], place, "Ann 1")
      await(fn -> asked?(b) end)
      refute asked?(a)

      # Each goes on, and has seen no more than before
      a = a |> type(place, "Ann 12") |> heard()
      b = b |> type(place, "Bob 12") |> heard()
      b = b |> type(place, "Bob 123") |> heard()
      shows?([a, b], place, "Ann 12")
      refute asked?(a)
      assert asked?(b)
      assert [kept] = kept(c, :bob) |> Enum.filter(&(&1 =~ "Bob"))
      assert kept =~ "Bob 123"

      # What he types in stays as he has it, until he leaves it
      assert script_shows(b, place) == in_place(place, "Bob 123")
      save_as_shown(b, place)
      b = heard(b)
      assert hd(stored(c)[place]) == in_place(place, "Ann 12")
      assert asked?(b)
      assert has_element?(b.view, "[data-testid=draft-status]", "What you typed isn’t saved in the entry")
      assert has_element?(a.view, "[data-testid=draft-status]", "No unsaved changes")
      assert [_kept] = kept(c, :bob) |> Enum.filter(&(&1 =~ "Bob 123"))
      b = EditorTab.blur(b)
      assert script_shows(b, place) == in_place(place, "Ann 12")

      # He has seen it now
      b = b |> type(place, "Ann 12, Bob") |> heard()
      shows?([a, b], place, "Ann 12, Bob")
      await(fn -> not asked?(heard(b)) end)
    end
  end

  # Nothing that is refused could be kept there
  for place <- @places do
    @tag place: place
    test "where no draft can be stored, the last in a #{place} stays", %{place: place} = c do
      {a, b} = at_once(storing_nothing(fn -> editors(c) end), place, {"Ann 1", "Bob 1"})
      shows?([a, b], place, "Bob 1")
      b = b |> type(place, "Bob 12") |> heard()
      save_as_shown(b, place)
      assert hd(stored(c)[place]) == in_place(place, "Bob 12")

      for %{view: view} = tab <- [heard(a), heard(b)],
          do: refute(asked?(tab) or has_element?(view, "[data-testid=late-text]"))
    end
  end

  # It sets a flag beside it, or makes the caption it is in, which both of them make
  for {titles, picture} <- [true: "with a title", false: "without a caption"] do
    @tag titles: titles
    test "the first alt text that two write for a picture #{picture} is the first one's", c do
      {a, b} = editors(c)
      alts = a.html |> Floki.parse_document!() |> Floki.attribute("#block-album [name$='[alt]']", "name")
      [one, two | _] = for name <- alts, do: String.split(name, ["[", "]"], trim: true)
      type = &EditorTab.type(&1, "entry_block_form-album", &2, &3, &4)

      {a, b} =
        EditorTab.late(b, fn ->
          a = type.(a, one, "Ann 1", [])
          EditorTab.settle(a)
          {a, type.(b, one, "Bob 1", behind: true)}
        end)

      {a, b} = {heard(a), heard(b)}
      await(fn -> asked?(b) end)
      refute asked?(a)
      assert [_kept] = kept(c, :bob) |> Enum.filter(&(&1 =~ "Bob 1"))

      # One that she has written nothing for is his
      {a, b} = {heard(a), EditorTab.late(b, fn -> type.(b, two, "Bob 2", behind: true) end) |> heard()}

      for %{view: view} <- [heard(a), b],
          text <- ["Ann 1", "Bob 2"],
          do: await(fn -> has_element?(view, "[name$='[alt]'][value='#{text}']") end)
    end
  end

  defp use_mine(%{view: view} = tab) do
    view |> element("[data-testid=typed-over] button[data-action=use]") |> render_click()
    heard(tab)
  end

  defp named(%{view: view}) do
    names = view |> render() |> Floki.parse_document!() |> Floki.find("[data-testid=typed-over] h2 a")
    names |> Enum.map(&Floki.text/1) |> Enum.sort()
  end

  test "two texts of one block are both asked about, and both put in their places", c do
    both = [:name, :card_text]
    {a, b} = Enum.reduce(both, editors(c), &at_once(&2, &1, {"Ann 1", "Bob 1"}))
    for place <- both, do: shows?([a, b], place, "Ann 1")
    await(fn -> named(b) == ["Card › Body", "Card › Name"] end)
    b = use_mine(b)
    for place <- both, do: shows?([a, b], place, "Bob 1")
    refute asked?(b)
  end

  for place <- @places do
    @tag place: place
    test "a text in a #{place} that its editor puts in the place of a colleague's is theirs from then on",
         %{place: place} = c do
      {a, b} = at_once(editors(c), place, {"Ann 1", "Bob 1"})
      b = use_mine(b)
      shows?([a, b], place, "Bob 1")
      b = b |> type(place, "Bob 12") |> heard()
      shows?([a, b], place, "Bob 12")
      refute asked?(b)

      # Hers is still in the input she is in
      a = a |> heard() |> type(place, "Ann 12") |> heard()
      shows?([a, b], place, "Bob 12")
      await(fn -> asked?(a) end)
      refute asked?(b)
    end

    @tag place: place
    test "a text in a #{place} that a colleague puts back as it was is no one's", %{place: place} = c do
      {a, b} = editors(c)
      was = script_shows(a, place)
      {a, b} = at_once({a, b}, place, {"Ann 1", "Bob 1"})
      {form, path} = input(a.html, place, 0)
      a = a |> EditorTab.type(form, path, was) |> heard()
      b = b |> heard() |> type(place, "Bob 12") |> heard()
      shows?([a, b], place, "Bob 12")
      await(fn -> not asked?(heard(b)) end)
    end

    @tag place: place
    test "three in one #{place}: who comes first stays, and the others have theirs", %{place: place} = c do
      cid = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      c = Map.merge(c, %{cid: cid, conns: Map.put(c.conns, :cid, log_in_user(admin_conn(), cid))})
      {a, b} = editors(c)
      d = open(c, :cid)

      {{a, b}, d} =
        EditorTab.late(d, fn ->
          tabs = at_once({a, b}, place, {"Ann 1", "Bob 1"})
          {tabs, type(d, place, "Cid 1", behind: true)}
        end)

      [a, b, d] = for tab <- [a, b, d], do: heard(tab)
      shows?([a, b, d], place, "Ann 1")
      for tab <- [b, d], do: await(fn -> asked?(tab) end)
      refute asked?(a)

      # What one of them puts there the other hasn't seen
      b = use_mine(b)
      d = d |> heard() |> type(place, "Cid 12") |> heard()
      shows?([a, b, d], place, "Bob 1")
      assert asked?(d)
      assert [_kept] = kept(c, :cid) |> Enum.filter(&(&1 =~ "Cid 12"))
    end
  end
end

defmodule BrandoAdmin.EntryPlacesSweepTest do
  # Two editors, Ann and Bob, in one entry, in any order: they type, add, take out and
  # drag things in its title, its rows, its pictures and its blocks, and in the rows, the
  # pictures, the texts and the variables in its blocks (`Brando.Test.EntryPlaces`). One of
  # them does so on a page that hasn't drawn what the other has just done, loses the
  # connection and types on, loads the page again, or saves, and their session dies. One
  # activates the revision of the entry as it was at first, and a proposal takes a block out
  # and is undone. Who is asked about a block that is gone puts it back. After each step:
  #
  #   * both pages show the same, and that is what the steps make of it;
  #   * what was typed offline where a colleague has typed meanwhile, or in a thing they
  #     took out, is in a draft of whoever typed it;
  #   * a save has stored what the page showed.
  #
  # When both have left, whoever typed what isn't saved is offered it in words.
  #
  # Every other sequence is played with one block drawn at first (`BlockField`, "Drawn in
  # turn"): the others come when an editor goes to one, or now and then, and are as they
  # should be by then. And two of four with shared typing, where what is typed in a table is
  # a change of a text they have together.
  #
  # The pages run their own script (`Brando.Test.EditorTab`). What every step makes of the
  # entry is known here apart from the code: a list of things for each place, each with
  # its text.
  #
  # The steps are drawn by a fixed seed. `SWEEP=1..50 mix test --include every_combination`
  # with this file draws more sequences, and `SWEEP=17..17` one of them; once a week others
  # are drawn (`.github/workflows/every-combination.yml`). `SHRINK=1` leaves out steps as
  # long as it fails. A failure prints its steps, which `SEQUENCE='[{:ann, :save}, …]'` plays,
  # and with `IN_TURN=1` as an even run has them, with `SHARED=1` with shared typing.
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every open form.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.Test.EntryPlaces, only: [article_with_places: 1, card: 0, lists: 0]
  import Brando.TwoArticleEditors, only: [revision!: 2, save: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.EditSession
  alias Brando.SyncTest.Article
  alias Brando.Test.EditorSequences, as: Sequences
  alias Brando.Test.EditorTab
  alias Brando.Test.EditSessionFlushes
  alias Brando.Test.EntryPlaces

  @played 2
  @steps 25
  @runs Sequences.runs(1..@played)

  # What is typed on a page that is offline its script holds. A picture's text is sent
  # by a script of its own, and a toggle or a select isn't typed in.
  @typed [:field, :card_text, :name | lists() -- [:picture]]
  @picked %{wide: ~w(true false), size: ~w(100 50)}

  @typed_over "[data-testid=typed-over]"
  @put_back "[data-testid=taken-out] button[phx-click=put_back]"
  @panel "[data-testid=draft-panel]"

  # The page's own script runs in it (`EditorTab`)
  if !System.find_executable("node") and System.get_env("CI") == nil do
    IO.puts(:stderr, "Skipping #{inspect(__MODULE__)}: it needs Node, which isn't on the path")
    @moduletag skip: "needs Node on the path"
  end

  @moduletag card: true, timeout: 200_000

  setup do
    # A page's process that ends takes the client it has in this test with it
    Process.flag(:trap_exit, true)
    :ok
  end

  for run <- @runs do
    @tag every_combination: run > @played
    test "#{run}: both pages show what was done, and nothing typed is lost", context do
      :rand.seed(:exsss, {unquote(run), 2, 4})
      modes = %{in_turn?: unquote(rem(run, 2) == 0), shared?: unquote(rem(div(run, 2), 2) == 1)}
      context |> Map.merge(modes) |> sound(@steps)
    end
  end

  # Sequences that were drawn once and failed
  @found [
    {"rows that are typed in offline are told from each other",
     [
       {:bob, :offline, :noticed},
       {:bob, :type, :quote, 1, :heard},
       {:bob, :type, :item, 2, :heard},
       {:ann, :take_out, :quote, 0},
       {:ann, :move, :item, 2, 0},
       {:bob, :online},
       {:bob, :save}
     ]},
    {"what both typed meanwhile is kept apart, and one takes their own back",
     [
       {:ann, :offline, :unnoticed},
       {:ann, :type, :name, 0, :heard},
       {:ann, :type, :cell, 1, :heard},
       {:bob, :type, :name, 0, :heard},
       {:bob, :type, :cell, 1, :heard},
       {:ann, :online},
       {:ann, :use},
       {:ann, :save}
     ]},
    {"a text is kept beside the draft that a session has left when it died",
     [
       {:ann, :type, :card_text, 0, :heard},
       {:ann, :pick, :wide},
       :crash,
       {:ann, :offline, :noticed},
       {:ann, :type, :name, 0, :heard},
       {:bob, :type, :name, 0, :heard},
       {:ann, :online}
     ]},
    {"what is typed in a thing that a colleague has just taken out is kept",
     [
       {:bob, :late, {:ann, :take_out, :item, 0}, {:type, :item, 0}},
       {:bob, :late, {:ann, :take_out, :quote, 2}, {:type, :quote, 2}},
       {:bob, :late, {:ann, :take_out, :block_picture, 1}, {:type, :block_picture, 1}},
       {:bob, :late, {:ann, :take_out, :picked, 1}, {:type, :picked, 1}}
     ]},
    {"what is typed in a table's row that a colleague has just taken out is kept",
     [{:bob, :late, {:ann, :take_out, :cell, 2}, {:type, :cell, 2}}]},
    {"what is typed in a table's row that a colleague had just added and has taken out is kept",
     [{:ann, :add, :cell}, {:bob, :late, {:ann, :take_out, :cell, 3}, {:type, :cell, 3}}]},
    {"a picture that a colleague has just taken out of a block stays out when another goes",
     [{:ann, :late, {:bob, :take_out, :block_picture, 2}, {:take_out, :block_picture, 0}}]},
    {"one is offered the note they wrote last in an entry that was taken out and that they picked again",
     [{:bob, :type, :picked, 0, :heard}, {:ann, :take_out, :picked, 0}, {:bob, :add, :picked}]},
    {"a note to an entry that was taken out and picked again is on offer",
     [{:bob, :take_out, :picked, 0}, {:bob, :add, :picked}]},
    {"what is typed on in a thing goes on in it when a colleague drags another past it",
     for place <- ~w(item quote cell block_picture picked block)a,
         step <- [
           {:ann, :type, place, 1, :heard},
           {:bob, :move, place, 2, 0},
           {:ann, :type_on},
           {:bob, :take_out, place, 0},
           {:ann, :type_on}
         ] do
       step
     end},
    {"what is typed in a block that a colleague has just taken out is kept",
     [{:bob, :late, {:ann, :take_out, :block, 0}, {:type, :block, 0}}]},
    {"one is asked about a text of a colleague's that came while the cursor was in it",
     [
       {:ann, :type, :card_text, 1, :heard},
       {:bob, :type, :card_text, 1, :heard},
       {:ann, :offline, :unnoticed},
       {:ann, :type, :card_text, 1, :heard},
       {:ann, :online},
       {:ann, :use}
     ]},
    {"and not when it had left it",
     [
       {:ann, :type, :card_text, 1, :heard},
       {:bob, :type, :card_text, 1, :heard},
       {:ann, :type, :name, 0, :heard},
       {:ann, :offline, :unnoticed},
       {:ann, :type, :card_text, 1, :heard},
       {:ann, :online}
     ]}
  ]

  for {name, steps} <- @found,
      do: test(name, context, do: sound(context, unquote(Macro.escape(steps))))

  for {name, steps} <- @found, inspect(steps, limit: :infinity) =~ ":cell" do
    test("#{name}, with shared typing", context,
      do: context |> Map.put(:shared?, true) |> sound(unquote(Macro.escape(steps)))
    )
  end

  if sequence = System.get_env("SEQUENCE") do
    @tag sequence: sequence
    test "the sequence that is asked for", context do
      {steps, _} = Code.eval_string(context.sequence)
      modes = %{in_turn?: System.get_env("IN_TURN") == "1", shared?: System.get_env("SHARED") == "1"}
      context |> Map.merge(modes) |> sound(steps)
    end
  end

  defp sound(context, steps),
    do: Sequences.sound(steps, &play(context, &1), ~w(crashed saved sees nowhere offer))

  # Plays the steps, or so many that are drawn, and gives the first problem
  defp play(context, steps) do
    Process.put(:steps, [])
    if context[:in_turn?], do: put_test_env(:blocks_in_turn, {1, 1})
    if context[:shared?], do: put_test_env(:collaborative_text, true)
    # Those of the article that was played in before have the same uids
    Repo.delete_all(Brando.Content.Block)
    modes = %{in_turn?: context[:in_turn?], shared?: context[:shared?]}
    w = context |> article_with_places() |> Map.merge(modes) |> world()
    w = if is_list(steps), do: Enum.reduce(steps, w, &(take(&2, &1) || &2)), else: draw(w, steps)
    w |> all_drawn() |> offered()
    nil
  catch
    {:problem, problem} ->
      problem

    :exit, reason ->
      "a page crashed: " <> String.slice(Exception.format_exit(reason), 0, 1500)
  after
    for %{view: view} <- Process.get(:tabs, []), Process.alive?(view.pid), do: kill_live(view)
    EditSessionFlushes.stop(self())
    Sequences.drop_messages()
  end

  defp draw(w, 0), do: w

  defp draw(w, left) do
    step = next(w)

    case if(near?(w, step) or :rand.uniform(4) == 1, do: take(w, step)) do
      nil -> draw(w, left)
      w -> draw(w, left - 1)
    end
  end

  # Editors begin with what they see: most of what they do is in blocks that are drawn
  defp near?(_w, step) when elem(step, 0) == :site, do: true
  defp near?(w, {who, _, _, _, _} = step), do: near?(w, who, step)
  defp near?(w, {who, _, _, _} = step), do: near?(w, who, step)
  defp near?(w, {who, _, _} = step), do: near?(w, who, step)
  defp near?(_w, _step), do: true

  defp near?(w, who, step) do
    shown = EntryPlaces.shown(w.tabs[who].html, EntryPlaces.places() ++ card())
    Enum.all?(places_of(w, who, step), fn {_who, place, n} -> shown_at(shown[place], n) != :waits end)
  end

  defp shown_at(:waits, _n), do: :waits
  defp shown_at([], _n), do: nil
  defp shown_at(things, n), do: Enum.at(things, rem(n, length(things)))

  # Where somebody does something in a step: `{who, place, n}`
  defp places_of(w, who, {who, :late, change, own}) do
    places_of(w, elem(change, 0), change) ++ places_of(w, who, Tuple.insert_at(own, 0, who))
  end

  defp places_of(_w, who, step) when elem(step, 1) in [:type, :take_out, :move], do: [{who, elem(step, 2), elem(step, 3)}]
  defp places_of(_w, who, {who, event, place}) when event in [:pick, :add] and place != :block, do: [{who, place, 0}]
  defp places_of(_w, _who, _step), do: []

  # They go to the block that it is in
  defp there(w, step) do
    for {who, place, n} <- places_of(w, elem(step, 0), step), reduce: w do
      w -> if thing = thing(w.doc, place, n), do: reach(w, who, place, index(w.doc, place, elem(thing, 0))), else: w
    end
  end

  defp reach(w, who, place, index) do
    tab = w.tabs[who]
    uid = if tab.online?, do: EntryPlaces.block_of(tab.html, place, index)
    if uid, do: put_tab(w, who, EditorTab.reach(tab, uid)), else: w
  end

  # Whether a page that is offline has it
  defp has?(tab, place, index), do: tab.html |> EntryPlaces.shown([place]) |> Map.get(place) |> shown_at(index) != :waits

  defp all_drawn(w) do
    for {_who, %{online?: true} = tab} <- w.tabs, do: EditorTab.document(tab)
    looked_at(w)
  end

  ## What somebody does next

  defp next(w) do
    who = Enum.random([:ann, :bob])
    Sequences.pick(next(w, who, w.tabs[who]))
  end

  defp next(_w, who, %{online?: false}),
    do: [{6, {who, :online}}, {5, {who, :type, Enum.random(@typed), place(), :heard}}]

  defp next(_w, who, _tab) do
    list = Enum.random(lists())
    other = colleague(who)

    [
      {7, {who, :type, Enum.random([:picture | @typed]), place(), Enum.random([:heard, :heard, :unheard])}},
      {2, {who, :pick, Enum.random(Map.keys(@picked))}},
      {2, {who, :add, list}},
      {2, {who, :take_out, list, place()}},
      {2, {who, :move, list, place(), place()}},
      {4, {who, :type_on}},
      {4, {who, :late, change(other), {:type, Enum.random(@typed), place()}}},
      {1, {who, :late, change(other), {:take_out, list, place()}}},
      {1, {who, :late, {other, :type, Enum.random(@typed), place(), :heard}, {:move, list, place(), place()}}},
      {3, {who, :offline, Enum.random([:noticed, :unnoticed])}},
      {1, {who, :reload}},
      {2, {who, :more}},
      {2, {who, :save}},
      {2, {who, :use}},
      {1, {who, :keep}},
      {3, {who, :put_back}},
      {1, {who, :activate}},
      {1, {:site, :without, place()}},
      {1, {:site, :undoes}},
      {1, :crash}
    ]
  end

  defp change(who) do
    Enum.random([
      {who, :type, Enum.random(@typed), place(), :heard},
      {who, :pick, Enum.random(Map.keys(@picked))},
      {who, :add, Enum.random(lists())},
      {who, :take_out, Enum.random(lists()), place()},
      {who, :move, Enum.random(lists()), place(), place()}
    ])
  end

  defp place, do: :rand.uniform(4) - 1
  defp colleague(:ann), do: :bob
  defp colleague(:bob), do: :ann

  ## The entry, and what was typed in it

  # `doc` has the things in each place, as `{number, text, image}`. `kept` has what was
  # typed and isn't shown, with whose it is, where that was and whether it is asked about.
  # `typed` has who typed each text, and `focus` where each of them is typing, with what
  # their page shows there: a colleague's text is drawn in an input when they leave it.
  # `first` is the entry as the `revision` has it, `link` what a proposal took out of it last,
  # and `away` what each can be asked about: a block that is gone, and what was in it.
  defp world(c) do
    w = %{c: c, n: 0, tabs: %{}, offline: %{}, doc: nil, saved: nil, kept: %{}, typed: %{}, focus: %{}}
    w = Map.merge(w, %{first: nil, revision: revision!(c.article, c.ann), link: nil, away: %{}})
    w = Enum.reduce([:ann, :bob], w, &open(&2, &1))

    doc =
      for {place, texts} <- EntryPlaces.stored(c), into: %{} do
        {place,
         for({text, n} <- Enum.with_index(texts), do: {n, text, if(place in [:picture, :block_picture, :picked], do: n)})}
      end

    %{w | doc: doc, first: doc, saved: texts(doc)}
  end

  defp places, do: EntryPlaces.places() ++ card()

  defp texts(doc), do: Map.new(doc, fn {place, things} -> {place, for({_, text, _} <- things, do: text)} end)

  # The thing that is the `n`th in a place, counted around
  defp thing(doc, place, n) do
    things = doc[place]
    if things not in [nil, []], do: Enum.at(things, rem(n, length(things)))
  end

  defp ids(doc, place), do: Enum.map(doc[place], &elem(&1, 0))
  defp index(doc, place, id), do: Enum.find_index(doc[place], &(elem(&1, 0) == id))
  defp there?(doc, {place, id}), do: index(doc, place, id) != nil

  defp put_text(w, {place, id}, text),
    do: update_in(w.doc[place], &Enum.map(&1, fn {n, was, image} -> {n, if(n == id, do: text, else: was), image} end))

  defp text(doc, {place, id}), do: doc[place] |> Enum.at(index(doc, place, id)) |> elem(1)

  defp typed(w, who, at, text), do: %{put_text(w, at, text) | typed: Map.put(w.typed, text, who)}

  # The entry as their page shows it
  defp shown_to(w, who) do
    case w.focus[who] do
      {at, text} -> if there?(w.doc, at), do: put_text(w, at, text).doc, else: w.doc
      nil -> w.doc
    end
  end

  # Typing in a place lets go of what one had typed there before
  defp let_go(w, who, at), do: %{w | kept: Map.reject(w.kept, fn {_text, kept} -> kept.by == who and kept.at == at end)}

  ## The steps

  # Plays one step, or gives nil when it can't be done now
  defp take(w, step) do
    before = Process.get(:steps)
    Process.put(:steps, before ++ [step])

    case step(%{w | n: w.n + 1}, step) do
      nil ->
        Process.put(:steps, before)
        nil

      w ->
        w |> quiet(not match?({_, :type, _, _, :unheard}, step)) |> looked_at() |> tap(&accounted/1)
    end
  end

  # A session ends as in a crash, with everybody there who has unsaved work in it
  defp step(w, :crash) do
    if Enum.all?(w.tabs, fn {_who, tab} -> tab.online? end) do
      session = EntryPlaces.session(w.c)
      ref = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      w
    end
  end

  # The site's own code, or a proposal, writes the entry without a block
  defp step(w, {:site, :without, n}) do
    known = Map.new(uids(w), fn {id, uid} -> {uid, id} end)

    case for(link <- links(w), is_map_key(known, link.block.uid), do: link) do
      [] ->
        nil

      links ->
        %{block: %{uid: uid, description: text}} = link = Enum.at(links, rem(n, length(links)))
        Repo.delete_all(from(j in Article.Blocks, where: j.id == ^link.id))
        written_outside(%{goes(w, nil, known[uid], uid) | link: {link, known[uid], text}})
    end
  end

  # It is there again as it was stored, unless somebody has put theirs back. Where among the
  # others, which can have been moved, is the page's to say.
  defp step(%{link: {%{block: %{uid: uid}} = link, id, text}} = w, {:site, :undoes}) do
    if not there?(w.doc, {:block, id}) and uid not in Enum.map(links(w), & &1.block.uid) do
      Repo.insert!(struct!(Article.Blocks, Map.take(link, [:id, :entry_id, :block_id, :sequence])))
      w = comes(%{w | link: nil}, &written_outside/1, id)
      # What came too late for one that went goes in by itself when that is as it was
      shows_one_of(w, id, [text | for({late, %{at: {:block, ^id}}} <- w.kept, do: late)])
    end
  end

  defp step(_w, {:site, :undoes}), do: nil

  defp step(w, step) do
    w |> there(step) |> acts(elem(step, 0), Tuple.delete_at(step, 0))
  end

  defp acts(w, who, action) do
    w = act(w, who, w.tabs[who], action)
    if w && not stays?(action), do: leaves_input(w, who), else: w
  end

  # Whether they are in the input they type in after it. A picture's text has one of its own.
  defp stays?({:type, place, _, _}), do: place != :picture
  defp stays?({:late, _, {:type, place, _}}), do: place != :picture
  defp stays?({action}), do: action in [:type_on, :more]
  defp stays?(_action), do: false

  defp leaves_input(w, who),
    do: %{put_tab(w, who, EditorTab.blur(w.tabs[who])) | focus: Map.delete(w.focus, who)}

  defp act(w, who, %{online?: false} = tab, {:type, place, n, _heard}) do
    %{doc: doc, typed: typed} = w.offline[who]

    with {id, _, _} <- thing(doc, place, n), true <- has?(tab, place, index(doc, place, id)) do
      text = a_text(w, who, place)
      {form, path} = EntryPlaces.input(tab.html, place, index(doc, place, id))
      w = put_in(w.offline[who].typed, Map.put(typed, {place, id}, {text, path, form}))
      w |> let_go(who, {place, id}) |> put_tab(who, EditorTab.type(tab, form, path, text))
    else
      _ -> nil
    end
  end

  defp act(w, who, %{online?: false, view: %{pid: pid}} = tab, {:online}) do
    %{doc: was, typed: typed, server: server} = w.offline[who]
    fields = for {_, {text, path, "article_form_form"}} <- typed, into: %{}, do: {path, text}
    w = put_tab(w, who, EditorTab.return(tab, fields))
    # LiveView lets go of the process that the page had before
    if server == :unnoticed and Process.alive?(pid), do: kill_live(tab.view)
    w = %{w | offline: Map.delete(w.offline, who)}

    for {at, {text, _, _}} <- typed, reduce: w, do: (w -> brought(w, who, at, text, was))
  end

  defp act(_w, _who, %{online?: false}, _action), do: nil
  defp act(_w, _who, _tab, {:online}), do: nil

  # The page has painted what it got
  defp act(w, who, tab, {:more}) do
    roots = tab.html |> Floki.parse_document!() |> Floki.find(".entry-block")
    waiting = Enum.find(roots, &(Floki.find(&1, "[data-block-waits]") != []))
    if waiting, do: put_tab(w, who, EditorTab.reach(tab, waiting |> Floki.attribute("data-uid") |> hd()))
  end

  # The input keeps the focus and its text while the page is drawn around it. It is in the
  # same thing, wherever that is by now.
  defp act(w, who, tab, {:type_on}) do
    with %{^who => {at, _text}} <- w.focus,
         true <- there?(w.doc, at),
         {text, tab} <- EditorTab.type_on(tab, " on") do
      put_in(w.focus[who], {at, text}) |> put_tab(who, tab) |> let_go(who, at) |> typed(who, at, text)
    else
      _ -> nil
    end
  end

  defp act(w, who, tab, {:type, place, n, heard}) do
    with {_, _, _} <- thing(w.doc, place, n) do
      if heard == :unheard, do: write_later(w)
      type(w, who, tab, w.doc, place, n)
    end
  end

  defp act(w, _who, tab, {:pick, place}) do
    [{id, now, _}] = w.doc[place]
    [value] = @picked[place] -- [now]
    EntryPlaces.type(tab.view, place, 0, value)
    put_text(w, {place, id}, value)
  end

  # Others can be after it, which the article had between its blocks
  defp act(w, who, tab, {:add, :block}) do
    id = "new #{w.n}"
    w = comes(w, fn w -> tap(w, fn _w -> EntryPlaces.add_only(w.c, tab.view, :block, nil) end) end, id)
    count = length(w.doc[:block])
    wait(fn -> length(EntryPlaces.shown(tab.view, [:block]).block) == count end, "no block was added")
    type(w, who, draw(tab), w.doc, :block, index(w.doc, :block, id))
  end

  defp act(w, who, tab, {:add, place}) do
    with {:ok, image} <- image(w, place) do
      EntryPlaces.add_only(w.c, tab.view, place, image)
      w = update_in(w.doc[place], &(&1 ++ [{"new #{w.n}", "", image}]))
      last = length(w.doc[place]) - 1
      wait(fn -> length(EntryPlaces.shown(tab.view, [place])[place]) == last + 1 end, "nothing was added in #{place}")
      type(w, who, draw(tab), w.doc, place, last)
    end
  end

  defp act(w, who, tab, {:take_out, place, n}) do
    with {id, _, _} <- thing(w.doc, place, n) do
      uid = uid(render(tab.view), place, index(w.doc, place, id))
      EntryPlaces.take_out(tab.view, place, index(w.doc, place, id))
      if uid, do: goes(w, who, id, uid), else: gone(w, place, id)
    end
  end

  defp act(w, _who, tab, {:move, place, from, to}) do
    with {id, _, _} = thing when is_tuple(thing) <- thing(w.doc, place, from) do
      {from, to} = {index(w.doc, place, id), rem(to, length(w.doc[place]))}

      if from != to do
        EntryPlaces.move(tab.view, place, from, to)
        moved(w, place, from, to)
      end
    end
  end

  # On a page that hasn't drawn what the colleague did
  defp act(w, who, tab, {:late, {colleague, _, _, _, _} = change, own}), do: late(w, who, tab, {colleague, change}, own)
  defp act(w, who, tab, {:late, {colleague, _, _, _} = change, own}), do: late(w, who, tab, {colleague, change}, own)
  defp act(w, who, tab, {:late, {colleague, _, _} = change, own}), do: late(w, who, tab, {colleague, change}, own)

  defp act(w, who, tab, {:offline, server}) do
    if w.tabs[colleague(who)].online? do
      tab = EditorTab.lose(tab, server)
      w = nothing_asked(w, who)
      w = put_in(w.offline[who], %{doc: shown_to(w, who), typed: %{}, server: server})
      put_tab(w, who, tab)
    end
  end

  # The page asks before it lets go of what isn't stored
  defp act(w, who, tab, {:reload}) do
    if not tab.waiting? and w.tabs[colleague(who)].online? do
      EditorTab.close(tab)
      w |> nothing_asked(who) |> open(who)
    end
  end

  defp act(w, _who, tab, {:save}) do
    settle(tab.view)
    save(tab.view)
    stored = EntryPlaces.stored(w.c)
    if stored != texts(w.doc), do: problem("saved #{inspect(differences(texts(w.doc), stored))}, as shown and as stored")
    %{w | saved: stored}
  end

  # The notice names what a colleague has in the place of what was typed offline
  defp act(w, who, %{view: view}, {:use}) do
    asked = asked(w, who)

    if asked != [] and has_element?(view, @typed_over) do
      view |> element("#{@typed_over} button[data-action=use]") |> render_click()
      w = Enum.reduce(asked, w, fn {text, %{at: at}}, w -> put_text(w, at, text) end)
      %{w | kept: Map.drop(w.kept, Enum.map(asked, &elem(&1, 0)))}
    end
  end

  defp act(w, who, %{view: view}, {:keep}) do
    asked = asked(w, who)

    if asked != [] and has_element?(view, @typed_over) do
      view |> element("#{@typed_over} button[data-action=keep]") |> render_click()
      Enum.reduce(asked, w, fn {text, _}, w -> put_in(w.kept[text].asked?, false) end)
    end
  end

  # A block is there again as it was for them when it went. One that came back without what they
  # had typed in it gets that.
  defp act(w, who, %{view: view}, {:put_back}) do
    if has_element?(view, @put_back) do
      [uid] = view |> render() |> Floki.parse_document!() |> Floki.attribute(@put_back, "phx-value-uid")
      {id, text} = w.away[{who, uid}]
      at = {:block, id}
      click = &click(&1, view, @put_back)
      w = if there?(w.doc, at), do: click.(w), else: comes(w, click, id)
      # Or what came after it had gone
      shows_one_of(w, id, [text | for({late, %{by: ^who, at: ^at}} <- w.kept, do: late)])
    end
  end

  # It replaces the entry. What is unsaved in its blocks stays there, or is kept where the
  # revision hasn't the block, or another of its name. In what becomes of the rest there are
  # places and orders that aren't known here.
  defp act(w, _who, tab, {:activate}) do
    uids = Map.new(uids(w))
    %{block: saved} = w.saved
    things = w.doc[:block]
    theirs? = fn {{_id, text, _}, was} -> text == was or (text not in saved and is_map_key(w.typed, text)) end

    if Map.delete(texts(w.doc), :block) == Map.delete(w.saved, :block) and length(things) == length(saved) and
         things |> Enum.zip(saved) |> Enum.all?(theirs?) do
      first = Map.new(w.first[:block], fn {id, _, _} -> {id, ~w(one two three) |> Enum.at(id)} end)
      {stay, go} = Enum.split_with(things, fn {id, _, _} -> first[id] != nil and uids[id] == first[id] end)
      drawer = "#article_form-revisions-drawer-tab-activity"
      EditorTab.push(tab, "activate_revision", %{"value" => w.revision}, drawer)
      w = Enum.reduce(go, w, fn {id, _, _}, w -> goes(w, nil, id, uids[id]) end)
      w = %{w | doc: w.first, saved: texts(w.first)}
      for {id, text, _} <- stay, text not in saved, reduce: w, do: (w -> put_text(w, {:block, id}, text))
    end
  end

  defp brought(w, who, {place, _id} = at, text, was) do
    cond do
      not there?(w.doc, at) -> keep(w, who, at, text, false)
      text(w.doc, at) != text(was, at) -> keep(w, who, at, text, true)
      # Somebody can be in a text that is shared, which this is no change of
      shared?(w, place) and not shows?(w, at, text) -> keep(w, who, at, text, false)
      true -> typed(w, who, at, text)
    end
  end

  defp asked(w, who), do: for({_, %{by: ^who, asked?: true, at: at}} = kept <- w.kept, there?(w.doc, at), do: kept)

  # What is typed is sent while what the colleague did is on its way to the page. A
  # picture's text has a script of its own, and goes as the rest does.
  defp late(w, who, tab, {colleague, change}, {:type, place, n}) when place != :picture do
    if w.tabs[colleague].online? and thing(w.doc, place, n) != nil and not together?(w, change, place, n) and
         can?(w, change) do
      tab = come_to(w, tab, w.doc, place, n)
      EditorTab.late(tab, fn -> type_late(w, who, tab, {colleague, change}, {place, n}) end)
    end
  end

  defp late(w, who, tab, {colleague, change}, own) do
    was = w.doc
    html = tab.html

    with true <- w.tabs[colleague].online?,
         %{} = w <- acts(w, colleague, Tuple.delete_at(change, 0)) do
      wait(fn -> EntryPlaces.same?(EntryPlaces.shown(tab.view, places()), texts(w.doc)) end, fn -> seen(w, who) end)
      %{w | n: w.n + 100} |> behind(who, tab, html, was, own) |> then(&(&1 && %{&1 | n: w.n}))
    else
      _ -> nil
    end
  end

  defp type_late(%{doc: was} = w, who, tab, {colleague, change}, {place, n}) do
    with %{} = w <- acts(w, colleague, Tuple.delete_at(change, 0)) do
      EditorTab.settle(w.tabs[colleague])
      :sys.get_state(EntryPlaces.session(w.c))
      %{type(%{w | n: w.n + 100}, who, tab, was, place, n, behind: true) | n: w.n}
    end
  end

  # Nobody comes to a text for a change that isn't made
  defp can?(w, {_who, :move, place, from, to}) do
    with {id, _, _} <- thing(w.doc, place, from), do: index(w.doc, place, id) != rem(to, length(w.doc[place]))
  end

  defp can?(w, {_who, :add, place}), do: match?({:ok, _image}, image(w, place))
  defp can?(w, {_who, :take_out, place, n}), do: thing(w.doc, place, n) != nil
  defp can?(w, {_who, :type, place, n, _heard}), do: thing(w.doc, place, n) != nil
  defp can?(_w, _change), do: true

  # What each has typed in a text they share is in it then, in an order that isn't known here
  defp together?(w, {_who, :type, place, m, _heard}, place, n), do: shared?(w, place) and same?(w, place, m, n)
  defp together?(_w, _change, _place, _n), do: false
  defp same?(w, place, m, n), do: thing(w.doc, place, m) == thing(w.doc, place, n)
  defp shared?(w, place), do: place == :cell and w.c[:shared?] == true

  defp come_to(w, tab, doc, place, n) do
    if shared?(w, place) do
      {id, _, _} = thing(doc, place, n)
      tab = draw(tab)
      {form, path} = EntryPlaces.input(tab.html, place, index(doc, place, id))
      EditorTab.come_to(tab, form, path)
    else
      tab
    end
  end

  defp behind(w, who, tab, _html, was, {:type, :picture, n}) do
    with {_, _, _} <- thing(was, :picture, n), do: type(w, who, tab, was, :picture, n)
  end

  defp behind(w, who, tab, html, was, {:take_out, place, n}) do
    with {id, _, _} <- thing(was, place, n), true <- there?(w.doc, {place, id}) do
      uid = uid(html, place, index(was, place, id))
      EntryPlaces.take_out(tab.view, place, index(was, place, id), html)
      if uid, do: goes(w, who, id, uid), else: gone(w, place, id)
    else
      _ -> w
    end
  end

  # Drawn only with typing: where the order goes when a colleague has changed that too
  # isn't known here
  defp behind(w, _who, tab, html, was, {:move, place, from, to}) do
    with {id, _, _} <- thing(was, place, from), true <- ids(was, place) == ids(w.doc, place) do
      {from, to} = {index(was, place, id), rem(to, length(was[place]))}
      if from != to, do: EntryPlaces.move(tab.view, place, from, to, html)
      if from != to, do: moved(w, place, from, to), else: w
    else
      _ -> w
    end
  end

  # Types in the thing that is the `n`th of `doc`, which the page shows
  defp type(w, who, tab, doc, place, n, opts \\ []) do
    {id, _, _} = thing(doc, place, n)
    text = a_text(w, who, place)
    index = index(doc, place, id)

    tab =
      if place == :picture do
        EntryPlaces.type(tab.view, place, index, text)
        tab
      else
        tab = if opts[:behind], do: tab, else: come_to(w, tab, doc, place, n)
        {form, path} = EntryPlaces.input(tab.html, place, index)
        EditorTab.type(tab, form, path, text, [shared: shared?(w, place)] ++ opts)
      end

    w = w |> put_tab(who, tab) |> let_go(who, {place, id})
    w = put_in(w.focus[who], {{place, id}, text})
    if there?(w.doc, {place, id}), do: typed(w, who, {place, id}, text), else: keep(w, who, {place, id}, text, false)
  end

  defp a_text(w, who, place) do
    text = "#{who} #{String.pad_leading("#{w.n}", 3, "0")}"
    if place == :card_text, do: "<p>#{text}</p>", else: text
  end

  defp keep(w, who, at, text, asked?), do: put_in(w.kept[text], %{by: who, at: at, asked?: asked?})

  defp gone(w, place, id), do: update_in(w.doc[place], &List.keydelete(&1, id, 0))

  # `by` somebody, or nobody here. What another has typed in the block, and isn't saved, is
  # kept. They are asked about it, and so is who was only in it.
  defp goes(w, by, id, uid) do
    at = {:block, id}
    text = text(w.doc, at)
    whose = if text not in w.saved[:block], do: w.typed[text]

    away =
      for who <- [:ann, :bob], who != by, into: w.away do
        # Or about what they had in it when it went before
        {_id, had} = w.away[{who, uid}] || {id, nil}
        {{who, uid}, {id, if(is_map_key(w.kept, had) and whose != who, do: had, else: text)}}
      end

    w = %{w | away: away}
    w = if whose in [nil, by], do: w, else: keep(w, whose, at, text, false)
    gone(w, :block, id)
  end

  # The page that comes back has nothing to put a block back from
  defp nothing_asked(w, who), do: %{w | away: Map.reject(w.away, &match?({{^who, _uid}, _}, &1))}

  # The block `id` comes with `fun`, where the page shows it
  defp comes(w, fun, id) do
    before = Enum.map(uids(w), &elem(&1, 1))
    w = fun.(w)
    wait(fn -> length(now(w)) > length(before) end, "no block came")
    at = Enum.find_index(now(w), &(&1 not in before))
    update_in(w.doc[:block], &List.insert_at(&1, at, {id, "", nil}))
  end

  # The block has one of `texts` then, the first when it isn't drawn
  defp shows_one_of(w, id, [text | _] = texts) do
    w = quiet(w, true)
    text = Enum.find(texts, text, &shows?(w, {:block, id}, &1))
    w = put_text(w, {:block, id}, text)
    %{w | kept: Map.delete(w.kept, text)}
  end

  defp shows?(w, {place, id}, text) do
    {_who, %{view: view}} = w |> quiet(true) |> Map.fetch!(:tabs) |> Enum.find(fn {_who, tab} -> tab.online? end)
    things = EntryPlaces.shown(view, [place])[place]
    things != :waits and Enum.at(things, index(w.doc, place, id)) == text
  end

  defp uid(html, :block, index), do: EntryPlaces.block_of(html, :block, index)
  defp uid(_html, _place, _index), do: nil

  # What the blocks in the entry are called that are nothing but a block
  defp uids(w), do: Enum.zip(ids(w.doc, :block), now(w))

  defp now(w) do
    {_who, %{view: view}} = Enum.find(w.tabs, fn {_who, tab} -> tab.online? end)
    html = render(view)
    0 |> Stream.iterate(&(&1 + 1)) |> Stream.map(&uid(html, :block, &1)) |> Enum.take_while(& &1)
  end

  defp links(w), do: EditSession.saved_rows(Article, w.c.article.id).blocks

  defp written_outside(w) do
    EditSession.sync_saved(w.c.article)
    %{w | saved: EntryPlaces.stored(w.c)}
  end

  defp moved(w, place, from, to) do
    update_in(w.doc[place], fn things ->
      {thing, rest} = List.pop_at(things, from)
      List.insert_at(rest, to, thing)
    end)
  end

  # One that isn't there: a text goes by its picture, and a note by its entry
  defp image(w, place) when place in [:picture, :block_picture, :picked] do
    with n when n != nil <- Enum.find(0..5, &(&1 not in for({_, _, image} <- w.doc[place], do: image))), do: {:ok, n}
  end

  defp image(_w, _place), do: {:ok, nil}

  ## What there is to see

  defp looked_at(w) do
    for {who, %{online?: true} = tab} <- w.tabs,
        do: wait(fn -> EntryPlaces.same?(EntryPlaces.shown(tab.view, places()), texts(w.doc)) end, fn -> seen(w, who) end)

    w
  end

  defp seen(w, who) do
    shown = EntryPlaces.shown(w.tabs[who].view, places())
    "#{who} sees #{inspect(differences(shown, texts(w.doc)))}, as shown and as done. Kept: #{inspect(w.kept)}"
  end

  defp differences(one, other),
    do: for({place, things} <- one, other[place] != things, into: %{}, do: {place, {things, other[place]}})

  # What was typed and isn't shown
  defp accounted(w) do
    for {text, %{by: who} = kept} <- w.kept,
        do: wait(fn -> drafts(w, who) =~ text end, "#{text} is nowhere: #{inspect(kept)}")
  end

  # Each of theirs: a session that died has left one, and both can have the same place
  defp drafts(w, who) do
    edits = for draft <- EditSessionFlushes.stored_drafts(w.c[who]), do: EditSessionFlushes.edits(draft)
    inspect(edits, limit: :infinity, printable_limit: :infinity)
  end

  # Both leave, and open the entry another day
  defp offered(w) do
    w = Enum.reduce([:ann, :bob], w, fn who, w -> take(w, {who, :online}) || w end)
    for {_who, tab} <- w.tabs, do: EditorTab.close(tab)
    session = EntryPlaces.session(w.c)
    EditSessionFlushes.flush_all()
    if session, do: wait(fn -> not Process.alive?(session) end, "the session goes on")

    for who <- [:ann, :bob], left = left(w, who), left != [] do
      w = open(%{w | tabs: %{}}, who)
      offer = offer(w.tabs[who])
      for text <- left, not (offer =~ words(text)), do: problem("#{text} is not on offer to #{who}")
      EditorTab.close(w.tabs[who])
      EditSessionFlushes.stop(self())
    end
  end

  # What they typed that isn't saved: it is shown, or was kept apart from that
  defp left(w, who) do
    shown =
      for {place, things} <- texts(w.doc), text <- things, text not in w.saved[place], w.typed[text] == who, do: text

    shown ++ for {text, %{by: ^who}} <- w.kept, do: text
  end

  defp offer(%{view: view} = tab) do
    loose =
      for part <- ~w(loose-rows late-text),
          has_element?(view, "[data-testid=#{part}]"),
          into: "",
          do: view |> element("[data-testid=#{part}]") |> render()

    if has_element?(view, "button[phx-click=draft_open]") do
      EditorTab.push(tab, "draft_open", %{})
      copies = "#{@panel} button[phx-click=draft_review]"

      for id <- view |> render() |> Floki.parse_document!() |> Floki.find(copies) |> Floki.attribute("phx-value-id"),
          into: loose do
        view |> element("#{copies}[phx-value-id='#{id}']") |> render_click()
        view |> element(@panel) |> render()
      end
    else
      loose
    end
  end

  defp words(text), do: String.replace(text, ~r/<[^>]+>/, "")
  defp problem(text), do: throw({:problem, text})

  # What others have done takes a moment to reach a page
  defp wait(fun, problem, until \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > until -> problem(if is_function(problem), do: problem.(), else: problem)
      true -> Process.sleep(20) && wait(fun, problem, until)
    end
  end

  ## Pages

  defp click(w, view, button), do: tap(w, fn _w -> view |> element(button) |> render_click() end)
  defp put_tab(w, who, tab), do: put_in(w.tabs[who], tab)

  defp open(w, who) do
    path = "/admin/articles/update/#{w.c.article.id}/places"
    tab = EditorTab.open(w.c.conns[who], who, "article_form", path, in_turn: w.c[:in_turn?])
    Process.put(:tabs, [tab | Process.get(:tabs, [])])
    Brando.Test.await_selector(tab.view, "[data-block-uid]")
    w |> put_tab(who, tab) |> quiet(true)
  end

  defp draw(tab), do: tab |> EditorTab.hear() |> elem(1)

  # Until nobody has more to say. What the session has is stored by then, unless it is to
  # be slow about it.
  defp quiet(w, stored?) do
    if stored?, do: EditSessionFlushes.flush_all()

    {said?, w} =
      for {who, %{online?: true} = tab} <- w.tabs, reduce: {false, w} do
        {said?, w} ->
          {more?, tab} = EditorTab.hear(tab)
          {said? or more?, put_tab(w, who, tab)}
      end

    for {_, %{online?: true} = tab} <- w.tabs, do: EditorTab.settle(tab)
    if said?, do: quiet(w, stored?), else: w
  end

  # It writes once a second, and has just written
  defp write_later(w) do
    :sys.replace_state(
      EntryPlaces.session(w.c),
      &put_in(&1.recovery.started_at, System.monotonic_time(:millisecond) + 60_000)
    )
  end
end

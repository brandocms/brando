defmodule BrandoAdmin.UnheardTypingTest do
  # An editor's page sends what they type and goes on. When its connection goes before
  # it hears of that, it can't tell what of it the server took, and it has nothing but its
  # own there to show. What it sent is no colleague's change, wherever it was typed, and
  # a colleague's after it is. The page's side is in `test/javascript/unstored.test.mjs`,
  # and the same in a form builder's options and a day's hours in
  # `BrandoAdmin.Forms.FormFormLiveTest` and `BrandoAdmin.SettingsSessionTest`.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.EditSessionRejoin, only: [hold: 1, release: 1]
  import Brando.TwoArticleEditors

  alias Brando.EditSession
  alias Brando.ProposalFixtures
  alias Brando.Repo
  alias Brando.Test.FormRows

  @main "#article_form_form"
  # The form an input is in, and its path there
  @places [
    field: {@main, ~w(article title)},
    row: {@main, ~w(article quotes 0 text)},
    block: {"#entry_block_form-one", ~w(entry_block block description)},
    var: {"#entry_block_form-told", ~w(entry_block block vars 0 value)}
  ]

  setup tags do
    c = two_editors(tags)
    article = c.article |> Ecto.Changeset.change(quotes: [%{text: "Before"}]) |> Repo.update!()
    vars = [%{"type" => "string", "key" => "by", "label" => "By", "value" => "Before"}]
    module = ProposalFixtures.module!(c.user, "Told", "{{ by }}", vars: vars)
    vars = for var <- vars, do: Map.put(var, "sequence", 0)

    c = %{c | article: article}
    add_root!(c, %{"uid" => "told", "type" => "module", "module_id" => module.id, "vars" => vars})
    place = @places[tags.at]
    await(fn -> shown(c.a, place) != nil and shown(c.b, place) != nil end)
    Map.merge(c, %{place: place, was: shown(c.a, place), page: Ecto.UUID.generate()})
  end

  defp shown(view, {form, path}), do: view |> render() |> form_params(form) |> get_in(path)

  # Every input of a page has its number
  defp stamp(c, number), do: "#{c.page}:#{number}"

  defp type(view, {form, path}, value, stamp \\ nil) do
    params = view |> render() |> form_params(form) |> put_in(path, value) |> Map.put("_target", path)
    params = if stamp, do: Map.put(params, "__entry_operation", stamp), else: params
    view |> element(form) |> render_change(params)
    await(fn -> shown(view, {form, path}) == value end)
  end

  # Bob saves it, and is back in the entry when nobody has been there: its session, which
  # knew whose change it was, is over
  defp saved(c) do
    save(c.b)
    kill_live(c.b)
    await(fn -> session(c.article) == nil end)
    %{c | b: open(c.bob_conn, c.article)}
  end

  defp ended(c) do
    for view <- [c.a, c.b], do: kill_live(view)
    await(fn -> session(c.article) == nil end)
  end

  defp session(article), do: article |> EditSession.ref_for() |> EditSession.whereis()

  defp gone(view) do
    html = render(view)
    kill_live(view)
    html
  end

  # The page that had `html` is back, with `value` typed in it as its input `number`,
  # and what it had `sent` from there before
  defp back(c, html, typed, sent), do: c.conn |> open(c.article) |> brings(c, html, typed, sent)

  defp brings(a, c, html, {number, value}, sent) do
    opts = [was: c.was, stamp: stamp(c, number), pushed: for({number, value} <- sent, do: {stamp(c, number), value})]
    page_returns(a, html, "article_form", [typed(html, c.place, value, opts)])
    settle(a)
    a
  end

  defp typed(html, {@main, [root | path]}, value, opts),
    do: typed_in_form(html, root <> Enum.map_join(path, &"[#{&1}]"), value, opts)

  defp typed(html, {"#entry_block_form-" <> uid, path}, value, opts),
    do: typed_in_block(html, uid, "blocks", path, value, opts)

  defp told?(view), do: has_element?(view, "[data-testid=typed-over]")
  defp both_show(c, a, value), do: for(view <- [a, c.b], do: await(fn -> shown(view, c.place) == value end))

  @tag at: :row
  test "a row that is taken out goes with what the editor had sent from it, once a colleague has saved that", c do
    type(c.a, c.place, "Ann", stamp(c, 1))
    await(fn -> shown(c.b, c.place) == "Ann" end)
    html = gone(c.a)
    c = saved(c)

    held = typed_in_form(html, "article[quotes][0][text]", "Ann", was: c.was, pushed: [{stamp(c, 1), "Ann"}])

    out =
      typed_input("article[drop_quotes_ids][]", ["0"], list: {"quotes", %{taken: hd(held["rows"])}}, stamp: stamp(c, 2))

    a = open(c.conn, c.article)
    page_returns(a, html, "article_form", [Map.put(out, "holds", [Map.take(held, ~w(name rows was pushed))])])
    settle(a)
    for view <- [a, c.b], do: await(fn -> not has_element?(view, ~s([name="article[quotes][0][text]"])) end)
    refute told?(a)
  end

  # Ann's page is busy for as long as it takes, and hears of it all at once
  @tag at: :row
  test "a new row that a colleague has saved and taken out again is gone from its editor's page too", c do
    params = fn view -> view |> render() |> form_params(@main) end
    change = fn view, params -> view |> element(@main) |> render_change(params) end
    texts = fn view -> for row <- FormRows.rows(params.(view)["article"], "quotes"), do: row["text"] end

    c.a |> element("#article_quotes-table .add-entry-button") |> render_click()
    change.(c.a, FormRows.change(params.(c.a), ~w(article quotes 1 text), "Ann's"))
    await(fn -> texts.(c.b) == ["Before", "Ann's"] end)

    hold(c.a)
    save(c.b)
    change.(c.b, FormRows.remove(params.(c.b), ~w(article quotes), 1))
    save(c.b)
    release(c.a)
    for view <- [c.a, c.b], do: await(fn -> texts.(view) == ["Before"] end)
  end

  # The form has it as another value than the page
  @tag at: :field
  test "a number that has gone in is told of as that, and one that a colleague has changed is not", c do
    c = %{c | place: {@main, ~w(article year)}, was: ""}
    type(c.a, c.place, "2001", stamp(c, 1))
    await(fn -> shown(c.b, c.place) == "2001" end)
    html = gone(c.a)
    stamp = stamp(c, 1)

    a = back(c, html, {1, "2001"}, [{1, "2001"}])
    assert_push_event(a, "b:recovery", %{answers: [[_key, ^stamp, true]]})
    html = gone(a)

    type(c.b, c.place, "2015")
    a = back(c, html, {1, "2001"}, [{1, "2001"}])
    assert_push_event(a, "b:recovery", %{answers: [[_key, ^stamp, false]]})
    both_show(c, a, "2015")
    refute told?(a)
  end

  for {at, _place} <- @places do
    describe "in a #{at}" do
      @describetag at: at

      test "a page that is back is told that what it had sent is not there any more", c do
        type(c.a, c.place, "Ann", stamp(c, 1))
        await(fn -> shown(c.b, c.place) == "Ann" end)
        html = gone(c.a)
        type(c.b, c.place, "Bob's")

        a = back(c, html, {1, "Ann"}, [{1, "Ann"}])
        stamp = stamp(c, 1)
        assert_push_event(a, "b:recovery", %{answers: [[_key, ^stamp, false]]})
        both_show(c, a, "Bob's")
        refute told?(a)
      end

      test "and that what it sends has gone in", c do
        type(c.a, c.place, "Ann", stamp(c, 1))
        await(fn -> shown(c.b, c.place) == "Ann" end)

        a = back(c, gone(c.a), {2, "Ann's text"}, [{1, "Ann"}])
        stamp = stamp(c, 2)
        assert_push_event(a, "b:recovery", %{answers: [[_key, ^stamp, true]]})
      end

      test "and nothing of what is kept apart, where something else stays, until that is there", c do
        type(c.b, c.place, "Bob's")
        await(fn -> shown(c.a, c.place) == "Bob's" end)

        a = back(c, gone(c.a), {1, "Ann"}, [])
        stamp = stamp(c, 1)
        assert_push_event(a, "b:recovery", %{forget: [_key], stamps: [^stamp]})
        both_show(c, a, "Bob's")
        await(fn -> told?(a) end)
      end

      # As when it reaches a server that is stopping, which ends before it has stored anything
      test "a page that is back twice at once has what it had stored before", c do
        type(c.a, c.place, "Ann", stamp(c, 1))
        kill_live(c.b)
        await(fn -> has_element?(c.a, "[data-testid=draft-status]", "Recovery copy saved at") end)
        html = gone(c.a)
        await(fn -> session(c.article) == nil end)

        a = open(c.conn, c.article)
        page_returns(a, html, "article_form")
        await(fn -> shown(a, c.place) == "Ann" end)
        html = render(a)
        Process.exit(session(c.article), :kill)
        kill_live(a)
        await(fn -> session(c.article) == nil end)

        a = open(c.conn, c.article)
        value = "Ann\'s text"
        page_returns(a, html, "article_form", [typed(html, c.place, value, was: "Ann", stamp: stamp(c, 2))])
        await(fn -> shown(a, c.place) == value end)
        refute told?(a)
      end

      for over? <- [false, true] do
        test "what the editor typed on goes over what they had sent and a colleague saved, session over #{over?}", c do
          type(c.a, c.place, "Ann", stamp(c, 1))
          type(c.a, c.place, "Ann's", stamp(c, 2))
          await(fn -> shown(c.b, c.place) == "Ann's" end)
          html = gone(c.a)
          c = if unquote(over?), do: saved(c), else: tap(c, &save(&1.b))

          a = back(c, html, {3, "Ann's text"}, [{1, "Ann"}, {2, "Ann's"}])
          both_show(c, a, "Ann's text")
          refute told?(a)
        end
      end

      test "the same when only the first of what they had sent arrived", c do
        type(c.a, c.place, "Ann", stamp(c, 1))
        await(fn -> shown(c.b, c.place) == "Ann" end)
        html = gone(c.a)
        c = saved(c)

        a = back(c, html, {3, "Ann's text"}, [{1, "Ann"}, {2, "Ann's"}])
        both_show(c, a, "Ann's text")
        refute told?(a)
      end

      test "the same when the page was back in between, and heard nothing then either", c do
        type(c.a, c.place, "Ann", stamp(c, 1))
        html = gone(c.a)
        a = back(c, html, {2, "Ann's"}, [{1, "Ann"}])
        both_show(c, a, "Ann's")
        kill_live(a)
        c = saved(c)

        a = back(c, html, {3, "Ann's text"}, [{1, "Ann"}, {2, "Ann's"}])
        both_show(c, a, "Ann's text")
        refute told?(a)
      end

      test "the same when a colleague has saved the entry without it", c do
        ended(c)
        a = open(c.conn, c.article)
        type(a, c.place, "Ann", stamp(c, 1))
        html = gone(a)
        await(fn -> session(c.article) == nil end)
        b = open(c.bob_conn, c.article)
        type(b, {@main, ~w(article year)}, "2001")
        c = saved(%{c | b: b})

        a = back(c, html, {2, "Ann's text"}, [{1, "Ann"}])
        both_show(c, a, "Ann's text")
        refute told?(a)
      end

      # Also what the editor had sent before that, or had begun with
      for theirs <- ["Bob's", "Ann", :was] do
        test "#{theirs}, which a colleague typed over it, stays", c do
          theirs = if unquote(theirs) == :was, do: c.was, else: unquote(theirs)
          type(c.a, c.place, "Ann", stamp(c, 1))
          type(c.a, c.place, "Ann's", stamp(c, 2))
          await(fn -> shown(c.b, c.place) == "Ann's" end)
          html = gone(c.a)
          type(c.b, c.place, theirs)
          c = saved(c)

          a = back(c, html, {3, "Ann's text"}, [{1, "Ann"}, {2, "Ann's"}])
          both_show(c, a, theirs)
          await(fn -> told?(a) end)
        end
      end

      # Nothing says which of it arrived. A colleague can have gone back to the first.
      for {theirs, now} <- [{nil, "Ann's text"}, {"Bob's", "Bob's"}, {"Ann", "Ann"}] do
        test "#{now} is there where nothing is stored of what is typed, and a colleague typed #{inspect(theirs)}", c do
          kill_live(c.a)
          opened = fn c -> storing_nothing(fn -> open(c.conn, c.article) end) end
          a = opened.(c)
          type(a, c.place, "Ann", stamp(c, 1))
          type(a, c.place, "Ann's", stamp(c, 2))
          await(fn -> shown(c.b, c.place) == "Ann's" end)
          html = gone(a)
          if unquote(theirs), do: type(c.b, c.place, unquote(theirs))
          c = saved(c)

          a = brings(opened.(c), c, html, {3, "Ann's text"}, [{1, "Ann"}, {2, "Ann's"}])
          both_show(c, a, unquote(now))
          assert has_element?(a, "[data-testid=late-text]") == unquote(theirs != nil)
        end
      end
    end
  end
end

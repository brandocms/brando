defmodule BrandoAdmin.RowEditCostTest do
  # An edit in a list sends the row it is about, to its editor and to a
  # colleague, however long the list is. In an entry with a gallery, picks and
  # localized text in each row (Brando.RowsTest.Tour).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2]

  alias Brando.RowsTest.Tour
  alias Brando.RowsTest.TourStop
  alias Brando.Test.FormRows
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form.DraftRecoveryComponent
  alias BrandoAdmin.Components.Form.Subform
  alias Phoenix.Socket.Message
  alias Phoenix.Socket.Reply

  # What every open page is told, in the tests beside this one too: who comes and
  # goes, whose rights change, and what is saved that a row can pick. It reads
  # for each, and can send something.
  @news ["presence", "brando:authorization", "brando:mutations:Brando.Content.Module"]

  @form "#tour_form_form"
  @stops ["tour", "stops"]

  setup do
    put_test_env(:collaborative_text, false)
    :ok
  end

  defp editors(rows) do
    stops = for n <- 1..rows, do: %TourStop{label: "Stop #{n}", sequence: n}
    entry = Repo.insert!(%Tour{title: "Tour", stops: stops})

    for _ <- 1..2 do
      conn = log_in_user(Phoenix.ConnTest.build_conn(), Users.insert_user(role: :superuser))
      {view, _} = live_form(conn, "/admin/tours/update/#{entry.id}", "tour_form")
      :sys.replace_state(view.pid, &leave_news/1)
      view
    end
  end

  defp leave_news(state) do
    for topic <- @news, do: :ok = Phoenix.PubSub.unsubscribe(Brando.pubsub(), topic)
    state
  end

  defp params(view), do: view |> render() |> form_params(@form)

  defp labels(view), do: for(row <- FormRows.rows(params(view)["tour"], "stops"), do: row["label"])

  defp send_event(view, event),
    do: view |> with_target(cid_of(view, "#tour_form-el")) |> render_hook("validate", with_operation(event, view))

  defp change(view, place, label),
    do: send_event(view, FormRows.change(params(view), @stops ++ [to_string(place), "label"], label))

  defp edit(:type, view), do: change(view, 1, Enum.at(labels(view), 1) <> "!")
  defp edit(:remove, view), do: send_event(view, FormRows.remove(params(view), @stops, 0))

  defp edit(:move, view) do
    last = length(labels(view)) - 1
    send_event(view, FormRows.reorder(params(view), @stops, [last | Enum.to_list(0..(last - 1))]))
  end

  defp edit(:insert, view) do
    stored = Enum.find(FormRows.rows(params(view)["tour"], "stops"), &(&1["id"] not in [nil, ""]))
    view |> element(~s([data-row-key="id-#{stored["id"]}"] .subform-insert)) |> render_click()
  end

  # Two editors in a list of `rows`, each with an earlier edit
  defp edited(rows) do
    [a, b] = views = editors(rows)
    edit(:type, a)
    await(fn -> labels(b) == labels(a) end)
    views
  end

  # The patches both browsers are sent for `edit`
  defp patches(edit, [a, b] = views) do
    for view <- views, do: settle(view)
    before = labels(a)
    for view <- views, do: :erlang.trace(browser(view), true, [:receive])
    edit(edit, a)
    await(fn -> labels(a) != before and labels(b) == labels(a) end)
    for view <- views, do: settle(view)
    for view <- views, do: :erlang.trace(browser(view), false, [:receive])
    for view <- views, do: received(view)
  end

  # The process that is a view's browser here
  defp browser(%{proxy: {_, _, pid}}), do: pid

  # Its browser gets the patches of the views around it too
  defp received(%{proxy: {_, topic, pid}} = view) do
    receive do
      {:trace, ^pid, :receive, %Message{topic: ^topic, event: "diff", payload: diff}} -> [diff | received(view)]
      {:trace, ^pid, :receive, %Reply{topic: ^topic, payload: %{diff: diff}}} -> [diff | received(view)]
      {:trace, ^pid, :receive, _} -> received(view)
    after
      0 -> []
    end
  end

  defp cids(diff), do: diff |> Map.get(:c, %{}) |> Map.keys()

  # A browser can save, or be saved from, between two patches. The revision
  # says that it has the rows as they were then: what it posts that is
  # another's is no edit of its own. With an older one it is the same text again.
  test "the page has a row as it is now before the revision that says so" do
    views = edited(3)

    drawn =
      for view <- views,
          do: [
            cid_of(view, ~s(input[value="#{Enum.at(labels(view), 1)}"])),
            cid_of(view, ~s(input[name="_rows_rev"]))
          ]

    for {patches, drawn} <- Enum.zip(patches(:type, views), drawn) do
      assert patches |> Enum.flat_map(&cids/1) |> Enum.filter(&(&1 in drawn)) == drawn
    end
  end

  # The place each other row has now takes some 20 bytes, and a row takes
  # thousands. An input's name has its row's number: those here have one digit.
  test "an edit costs the same in a long list" do
    [short, long] = lists = for rows <- [2, 7], do: edited(rows)

    for {edit, a_place} <- [type: 0, move: 20, remove: 20, insert: 20] do
      [few, many] = for [view, _] <- lists, do: length(labels(view))

      for {in_short, in_long} <- Enum.zip(cost(edit, short), cost(edit, long)) do
        assert bytes(in_short) > 0

        assert bytes(in_long) <= bytes(in_short) + (many - few) * a_place + 20,
               "#{edit}: #{bytes(in_short)} bytes in a short list, and in a long one #{bytes(in_long)}: #{Jason.encode!(in_long)}"
      end
    end
  end

  # The browser has the templates of a row from the rows before it. LiveView sends
  # those of a loop with each component that has one.
  test "a row that comes has no templates with it" do
    [a, b] = views = edited(3)
    there = for view <- views, do: view |> rows() |> Map.keys()

    for {view, there, patches} <- Enum.zip([[a, b], there, patches(:insert, views)]) do
      assert [cid] = Map.keys(rows(view)) -- there
      assert [row] = for(%{c: %{^cid => row}} <- patches, do: row)
      # That of the input for each language, in a loop of its own
      assert bytes(templates(row)) < 200
    end
  end

  # Each row after it has another place, and an input that reads all of its row
  test "a save after a row is taken out draws none of the others" do
    [view, _] = editors(4)
    edit(:remove, view)
    settle(view)
    :erlang.trace(browser(view), true, [:receive])
    push_save(view, "tour_form", %{"stay" => true})
    settle(view)
    :erlang.trace(browser(view), false, [:receive])

    assert [%{sequence: 0}, %{sequence: 1}, %{sequence: 2}] = Repo.all(from s in TourStop, order_by: s.sequence)

    there = rows(view)
    assert map_size(there) == 3
    assert for(patch <- received(view), cid <- cids(patch), is_map_key(there, cid), do: cid) == []
  end

  test "a letter in a row asks once what its editor may do, and the next one asks again" do
    [a, b] = editors(2)
    assert roles_read(a, fn -> change(a, 1, "One") end) == 1
    assert roles_read(a, fn -> change(a, 1, "Two") end) == 1
    await(fn -> Enum.at(labels(b), 1) == "Two" end)

    [_, a_id | _] = Repo.all(from(u in Brando.Users.User, order_by: [desc: u.id], select: u.id))
    Repo.update_all(from(u in Brando.Users.User, where: u.id == ^a_id), set: [role: :user])
    change(a, 1, "Three")
    settle(a)
    assert Enum.at(labels(b), 1) == "Two"
  end

  # How often the process of `view` reads the role of an account while `fun` runs
  defp roles_read(view, fun) do
    {id, test, pid} = {make_ref(), self(), view.pid}
    event = [:brando_integration, :repo, :query]
    read = fn _, _, %{query: query}, _ -> if self() == pid and query =~ ~s(SELECT u0."role"), do: send(test, id) end
    settle(view)
    :telemetry.attach(id, event, read, nil)
    fun.()
    settle(view)
    :telemetry.detach(id)
    received_times(id)
  end

  defp received_times(id) do
    receive do
      ^id -> 1 + received_times(id)
    after
      0 -> 0
    end
  end

  defp rows(view) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    for %{module: Subform.Row, cid: cid} = row <- components, into: %{}, do: {cid, row}
  end

  defp templates(%{} = diff) do
    Enum.flat_map(diff, fn
      {:p, templates} -> Map.values(templates)
      {:s, [_ | _] = template} -> [template]
      {_, part} -> templates(part)
    end)
  end

  defp templates(_), do: []

  # Without what says that an edit is being stored, and has been. It is the same
  # for any list, and comes when it does, one edit's in the next one's time too.
  defp cost(edit, views) do
    for {view, patches} <- Enum.zip(views, patches(edit, views)) do
      {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
      stored = for %{module: DraftRecoveryComponent, cid: cid} <- components, do: cid

      for diff <- patches,
          drawn = Map.drop(Map.get(diff, :c, %{}), stored),
          diff = Map.put(diff, :c, drawn),
          diff != %{c: %{}},
          do: diff
    end
  end

  defp bytes(patches), do: patches |> Enum.map(&byte_size(Jason.encode!(&1))) |> Enum.sum()
end

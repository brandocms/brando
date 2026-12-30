defmodule BrandoAdmin.RowEditCostTest do
  # An edit in a list sends the row it is about, to its editor and to a
  # colleague, however long the list is. In an entry with a gallery, picks and
  # localized text in each row (Brando.RowsTest.Tour).
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.RowsTest.Tour
  alias Brando.RowsTest.TourStop
  alias Brando.Test.FormRows
  alias Brando.Test.Users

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
      view
    end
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

  # The bytes of the page both browsers are sent for `edit`, after an earlier
  # one. Something else can come meanwhile, such as who is in the entry, so
  # this is the least of three.
  defp cost(edit, rows) do
    [a, b] = views = editors(rows)
    edit(:type, a)
    await(fn -> labels(b) == labels(a) end)
    costs = for _ <- 1..3, do: cost_of_one(edit, views)
    Enum.zip_with(costs, &Enum.min/1)
  end

  defp cost_of_one(edit, [a, b] = views) do
    for view <- views, do: settle(view)
    before = labels(a)
    for view <- views, do: :erlang.trace(browser(view), true, [:receive])
    edit(edit, a)
    await(fn -> labels(a) != before and labels(b) == labels(a) end)
    for view <- views, do: settle(view)
    for view <- views, do: :erlang.trace(browser(view), false, [:receive])
    for view <- views, do: view |> browser() |> received(0)
  end

  # The process that is a view's browser here
  defp browser(%{proxy: {_, _, pid}}), do: pid

  defp received(pid, bytes) do
    receive do
      {:trace, ^pid, :receive, message} -> received(pid, bytes + size(message))
    after
      0 -> bytes
    end
  end

  defp size(%Phoenix.Socket.Message{event: "diff", payload: diff}), do: diff |> Jason.encode!() |> byte_size()
  defp size(%Phoenix.Socket.Reply{payload: %{diff: diff}}), do: diff |> Jason.encode!() |> byte_size()
  defp size(_), do: 0

  for {edit, a_row} <- [type: 0, insert: 30, move: 30, remove: 30] do
    test "an edit costs the same in a long list: #{edit}" do
      [short, long] = for rows <- [4, 13], do: cost(unquote(edit), rows)

      for {short, long} <- Enum.zip(short, long) do
        assert short > 0
        # Where each of the 9 other rows is now takes a few bytes. The row
        # itself takes thousands.
        assert long <= short + 9 * unquote(a_row) + 20
      end
    end
  end
end

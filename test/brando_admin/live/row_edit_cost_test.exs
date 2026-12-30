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

  defp edit(:type, view, _), do: change(view, 1, "Typed")
  defp edit(:remove, view, _), do: send_event(view, FormRows.remove(params(view), @stops, 0))

  defp edit(:move, view, rows),
    do: send_event(view, FormRows.reorder(params(view), @stops, [rows - 1 | Enum.to_list(0..(rows - 2))]))

  defp edit(:insert, view, _) do
    [first | _] = FormRows.rows(params(view)["tour"], "stops")
    view |> element(~s([data-row-key="id-#{first["id"]}"] .subform-insert)) |> render_click()
  end

  # The bytes both browsers are sent for `edit`, after an earlier one
  defp cost(edit, rows) do
    [a, b] = editors(rows)
    change(a, 1, "Before")
    await(fn -> Enum.at(labels(b), 1) == "Before" end)
    settle(a)
    before = labels(a)
    for view <- [a, b], do: :erlang.trace(view.pid, true, [:send])
    edit(edit, a, rows)
    await(fn -> labels(a) != before and labels(b) == labels(a) end)
    for view <- [a, b], do: settle(view)
    for view <- [a, b], do: :erlang.trace(view.pid, false, [:send])
    for view <- [a, b], do: sent(view.pid, 0)
  end

  defp sent(pid, bytes) do
    receive do
      {:trace, ^pid, :send, message, _} -> sent(pid, bytes + size(message))
    after
      0 -> bytes
    end
  end

  defp size(%Phoenix.Socket.Message{event: "diff", payload: diff}), do: diff |> Jason.encode!() |> byte_size()
  defp size(%Phoenix.Socket.Reply{payload: %{diff: diff}}), do: diff |> Jason.encode!() |> byte_size()
  defp size(_), do: 0

  for {edit, a_row} <- [type: 0, insert: 30, move: 30, remove: 30] do
    test "to #{edit} costs the same in a long list", _ do
      [short, long] = for rows <- [4, 24], do: cost(unquote(edit), rows)

      for {short, long} <- Enum.zip(short, long) do
        assert short > 0
        # Where each of the 20 other rows is now takes a few bytes. The row
        # itself takes thousands.
        assert long <= short + 20 * unquote(a_row) + 20
      end
    end
  end
end

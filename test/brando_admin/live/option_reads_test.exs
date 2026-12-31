defmodule BrandoAdmin.OptionReadsLiveTest do
  # Not async: a module saved by another test has every page that picks from
  # them read its options, and this counts the reads.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1]

  alias Brando.RowsTest.Tour
  alias Brando.RowsTest.TourModule
  alias Brando.RowsTest.TourStop
  alias Brando.RowsTest.TourStopModule
  alias Brando.Test.Users

  setup do
    [walk | _] = modules = for name <- ~w(Walk Swim Row), do: Factory.insert(:module, name: name, namespace: "tour")

    stops =
      for {module, n} <- Enum.with_index(modules),
          do: %TourStop{
            label: "Stop #{n}",
            sequence: n,
            stop_modules: [%TourStopModule{module_id: module.id, sequence: 0}]
          }

    entry = Repo.insert!(%Tour{title: "Tour", stops: stops, tour_modules: [%TourModule{module_id: walk.id, sequence: 0}]})
    conn = log_in_user(Phoenix.ConnTest.build_conn(), Users.insert_user(role: :superuser))

    reads = :ets.new(:reads, [:public, :bag])
    event = BrandoIntegration.Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(__MODULE__, event, &__MODULE__.count/4, reads)
    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    {view, _} = live_form(conn, "/admin/tours/update/#{entry.id}", "tour_form")
    settle(view)
    %{view: view, walk: walk, reads: fn -> length(:ets.take(reads, view.pid)) end}
  end

  def count(_event, _measurements, %{source: "content_modules", query: query}, reads),
    do: if(query =~ "ORDER BY", do: :ets.insert(reads, {self(), make_ref()}))

  def count(_event, _measurements, _meta, _reads), do: :ok

  defp toggle(view, field), do: view |> element("#tour_#{field}-field-base button.button-edit") |> render_click()
  defp option(field, module), do: "#tour_#{field}-options button.multiselect-option[value='#{module.id}']"

  # The tour's own picker has other options than its stops', so there are two lists
  test "options are read once for the rows that share them, as a page opens and when one is saved", c do
    assert c.reads.() == 2
    send(c.view.pid, {:mutation, Brando.Content.Module, c.walk, :update})
    settle(c.view)
    assert c.reads.() == 2
  end

  test "a new row, which has nothing selected to name, reads none", c do
    c.reads.()
    c.view |> element("#tour_stops-table .add-entry-button") |> render_click()
    await(fn -> has_element?(c.view, "#tour_stops_3_stop_modules-field-base") end)
    settle(c.view)
    assert c.reads.() == 0
  end

  test "an open picker has what is there now, also what no message tells of", c do
    field = "stops_1_stop_modules"
    toggle(c.view, field)
    await(fn -> has_element?(c.view, option(field, c.walk)) end)
    fly = Factory.insert(:module, name: "Fly", namespace: "tour")
    refute has_element?(c.view, option(field, fly))
    c.reads.()
    for _ <- 1..2, do: toggle(c.view, field)
    await(fn -> has_element?(c.view, option(field, fly)) end)
    assert c.reads.() == 1
  end
end

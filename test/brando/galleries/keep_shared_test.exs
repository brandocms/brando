defmodule Brando.Galleries.KeepSharedTest do
  # Not async: commits outside the sandbox
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Module
  alias Brando.Content.Ref
  alias Brando.Content.TableTemplate
  alias Brando.Content.Var
  alias Brando.Galleries
  alias Brando.Galleries.Gallery
  alias Brando.RowsTest.Tour
  alias Brando.RowsTest.TourStop
  alias Brando.Test.CommittedRows
  alias Brando.Utils
  alias BrandoIntegration.Repo
  alias Ecto.Changeset
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    before = CommittedRows.last_ids()
    on_exit(fn -> CommittedRows.delete_since!(before) end)

    committed(fn ->
      gallery = Repo.insert!(%Gallery{config_target: "default"})
      tour = Repo.insert!(%Tour{title: "Tour"})

      [one, two] =
        for id <- [gallery.id, nil], do: Repo.insert!(%TourStop{label: "Stop", tour_id: tour.id, photos_id: id})

      %{gallery: gallery, one: Repo.preload(one, :photos), two: two}
    end)
  end

  test "a gallery stays when a write that isn't committed yet begins to show it", c do
    test = self()

    showing =
      Task.async(fn ->
        committed(fn ->
          Repo.transaction(fn ->
            Repo.update!(Changeset.change(c.two, photos_id: c.gallery.id))
            send(test, :written)
            assert_receive :commit, 30_000
          end)
        end)
      end)

    assert_receive :written, 30_000

    clearing = Task.async(fn -> clear_photos(c.one) end)
    await_waiter()
    send(showing.pid, :commit)
    Task.await_many([showing, clearing], 30_000)

    committed(fn ->
      assert Repo.get(Gallery, c.gallery.id)
      shown = from(s in TourStop, where: s.tour_id == ^c.one.tour_id, order_by: s.id, select: s.photos_id)
      assert Repo.all(shown) == [nil, c.gallery.id]
    end)
  end

  # A new block copies them
  test "a gallery stays when a module's or a table template's default shows it, and goes with the last field", c do
    defaults = [
      fn id -> %Ref{uid: Utils.generate_uid(), name: "album", module_id: module().id, gallery_id: id} end,
      fn id -> %Var{type: :gallery, key: "album", module_id: module().id, gallery_id: id} end,
      fn id -> %Var{type: :gallery, key: "album", table_template_id: template().id, gallery_id: id} end
    ]

    for default <- defaults do
      default = committed(fn -> Repo.insert!(default.(c.gallery.id)) end)
      clear_photos(c.one)

      committed(fn ->
        assert Repo.reload!(c.one).photos_id == nil
        assert Repo.get(Gallery, c.gallery.id)
        Repo.update!(Changeset.change(Repo.reload!(c.one), photos_id: c.gallery.id))
        Repo.delete!(default)
      end)
    end

    clear_photos(c.one)
    committed(fn -> refute Repo.get(Gallery, c.gallery.id) end)
  end

  defp module, do: Repo.insert!(%Module{uid: Utils.generate_uid(), name: %{"en" => "Album"}, code: ""})
  defp template, do: Repo.insert!(%TableTemplate{uid: Utils.generate_uid(), name: "Albums"})

  defp clear_photos(stop) do
    committed(fn ->
      stop
      |> Changeset.change()
      |> Changeset.put_assoc(:photos, nil)
      |> Galleries.keep_shared(:photos)
      |> Repo.update!()
    end)
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)

  # Until the clearing write waits for the one that holds the gallery
  defp await_waiter(tries \\ 1_500)
  defp await_waiter(0), do: flunk("the write never waited for the gallery")

  defp await_waiter(tries) do
    waiting = "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"

    if committed(fn -> Repo.query!(waiting).rows end) == [[0]] do
      Process.sleep(20)
      await_waiter(tries - 1)
    end
  end
end

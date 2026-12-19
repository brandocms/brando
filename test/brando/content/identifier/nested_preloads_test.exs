defmodule Brando.Content.Identifier.NestedPreloadsTest do
  # Identifiers that read associations more than one level down
  # (`__identifier_preloads__/0` gives the nested preloads), and the callers
  # that load an entry with `Brando.Blueprint.preloads_for/1` before they
  # render its identifier
  use ExUnit.Case, async: true
  use Brando.ConnCase
  use BrandoIntegration.TestCase

  import ExUnit.CaptureIO
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Identifier.Queries
  alias Brando.NestedIdentifierTest, as: Music
  alias Brando.NestedIdentifierTest.Album
  alias Brando.NestedIdentifierTest.Artist
  alias Brando.NestedIdentifierTest.Bootleg
  alias Brando.NestedIdentifierTest.Liner
  alias Brando.NestedIdentifierTest.Single
  alias Brando.NestedIdentifierTest.Track

  setup do
    user = Brando.Test.Users.insert_user(%{name: "Producer"})
    artist = Brando.Repo.insert!(%Artist{name: "The Band"})
    other_artist = Brando.Repo.insert!(%Artist{name: "The Other Band"})

    album =
      Brando.Repo.insert!(%Album{
        title: "First Album",
        artist_id: artist.id,
        creator_id: user.id,
        liner: %Liner{label: "Sleeve"}
      })

    other_album = Brando.Repo.insert!(%Album{title: "Second Album", artist_id: other_artist.id, creator_id: user.id})
    %{user: user, album: album, other_album: other_album}
  end

  defp identifier_title(schema, entry) do
    {:ok, identifier} = Brando.Content.get_identifier(schema, entry)
    identifier.title
  end

  defp identifier_url(schema, entry) do
    {:ok, identifier} = Brando.Content.get_identifier(schema, entry)
    identifier.url
  end

  # The queries `fun` sends from this process: all of them, or those that
  # read from the table `source`
  defp count_queries(fun, source \\ nil) do
    test = self()
    counter = :counters.new(1, [])
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:brando_integration, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and source in [nil, meta[:source]], do: :counters.add(counter, 1, 1)
      end,
      nil
    )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(id)
    end
  end

  describe "__identifier_preloads__/0" do
    test "follows a path through the associations it reads" do
      assert Track.__identifier_preloads__() == [album: [:artist]]
    end

    test "ends a path at a field that is not an association" do
      # `liner` is an embed on the album
      assert Single.__identifier_preloads__() == [:album]
    end

    test "is the first level for an identifier that reads one" do
      assert Album.__identifier_preloads__() == [:creator]
    end
  end

  test "creating through the context renders the album's artist into the identifier", %{user: user, album: album} do
    assert {:ok, track} = Music.create_track(%{title: "Intro", status: :published, album_id: album.id}, user)

    assert identifier_title(Track, track) == "Intro (The Band)"
    # The entry comes back as inserted
    assert %Ecto.Association.NotLoaded{} = track.album
  end

  test "updating through the context renders the new album's artist", %{
    user: user,
    album: album,
    other_album: other_album
  } do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, album_id: album.id}, user)

    assert {:ok, track} = Music.update_track(track.id, %{album_id: other_album.id}, user)

    assert identifier_title(Track, track) == "Intro (The Other Band)"
  end

  test "scheduling a track's publishing names it with its album's artist", %{user: user, album: album} do
    publish_at = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    assert {:ok, track} =
             Oban.Testing.with_testing_mode(:manual, fn ->
               Music.create_track(%{title: "Intro", status: :pending, publish_at: publish_at, album_id: album.id}, user)
             end)

    titles =
      Brando.Repo.all(
        from j in Oban.Job,
          where: j.worker == "Brando.Worker.EntryPublisher" and fragment("(?->>'id')::int", j.args) == ^track.id,
          select: j.meta["identifier"]["title"]
      )

    assert titles == ["Intro (The Band)"]
  end

  test "an identifier whose path ends in an embed renders through the context", %{user: user, album: album} do
    assert {:ok, single} = Music.create_single(%{title: "B-side", status: :published, album_id: album.id}, user)

    assert identifier_title(Single, single) == "B-side (Sleeve)"
  end

  test "select options load what their identifiers read, nested too", %{user: user, album: album} do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, album_id: album.id}, user)

    [option] = BrandoAdmin.Components.Form.Input.Options.preload_identifiers([Brando.Repo.get!(Track, track.id)])

    assert Track.__identifier__(option, skip_cover: true).title == "Intro (The Band)"
  end

  describe "callers that load with preloads_for/1" do
    test "the search index names an album with its creator", %{album: album} do
      assert :ok = Brando.Search.Indexer.index(Album, album.id)

      assert Brando.Repo.one!(
               from d in Brando.Search.Document,
                 where: d.schema == ^to_string(Album) and d.entry_id == ^album.id,
                 select: d.title
             ) == "First Album (Producer)"
    end

    test "resave names an album with its creator" do
      output = capture_io(fn -> Brando.Content.Resave.run(blueprint: Album, reload_caches: false) end)

      assert output =~ "First Album (Producer)"
    end

    test "the JSON-LD preloads hold what the identifier reads", %{album: album} do
      album = Brando.Repo.preload(Brando.Repo.get!(Album, album.id), Brando.JSONLD.Inspector.preloads(Album))

      assert Album.__identifier__(album, skip_cover: true).title == "First Album (Producer)"
    end
  end

  # The bootleg's identifier reads no association; its URL reads the album's
  # artist
  describe "an absolute URL that reads what the identifier does not" do
    test "its preloads are the URL's own" do
      assert Bootleg.__identifier_preloads__() == []
      assert Bootleg.__absolute_url_preloads__() == [album: [:artist]]
    end

    test "creating through the context stores the URL", %{user: user, album: album} do
      assert {:ok, bootleg} = Music.create_bootleg(%{title: "Live", status: :published, album_id: album.id}, user)

      assert identifier_url(Bootleg, bootleg) == "/bootlegs/The Band/Live"
    end

    test "updating through the context stores the new album's URL", %{
      user: user,
      album: album,
      other_album: other_album
    } do
      {:ok, bootleg} = Music.create_bootleg(%{title: "Live", status: :published, album_id: album.id}, user)

      assert {:ok, bootleg} = Music.update_bootleg(bootleg.id, %{album_id: other_album.id}, user)

      assert identifier_url(Bootleg, bootleg) == "/bootlegs/The Other Band/Live"
    end

    test "an album without an artist gives no URL, and the bootleg is saved", %{user: user} do
      album = Brando.Repo.insert!(%Album{title: "Demos", creator_id: user.id})

      assert {:ok, bootleg} = Music.create_bootleg(%{title: "Live", status: :published, album_id: album.id}, user)

      assert identifier_url(Bootleg, bootleg) == nil
    end

    test "identifier lists batch the URL's associations and finish a partially loaded album separately", %{
      album: album,
      other_album: other_album
    } do
      live = %Bootleg{title: "Live", album_id: album.id}
      encore = %Bootleg{title: "Encore", album_id: other_album.id}
      edited = %{live | album: %{album | artist_id: other_album.artist_id}}
      entries = [live, edited, encore]
      expected = Enum.map(entries, &Queries.identifier_for/1)

      # Two queries for the unloaded entries, one for the edited album's artist.
      assert {^expected, 3} = count_queries(fn -> Queries.identifiers_for!(entries) end)

      assert Enum.map(expected, & &1.url) == [
               "/bootlegs/The Band/Live",
               "/bootlegs/The Other Band/Live",
               "/bootlegs/The Other Band/Encore"
             ]
    end

    test "a list is loaded with one query per association", %{album: album, other_album: other_album} do
      bootlegs =
        for {title, album} <- [{"Live", album}, {"Encore", other_album}, {"Soundcheck", album}],
            do: Brando.Repo.insert!(%Bootleg{title: title, status: :published, album_id: album.id})

      {loaded, queries} = count_queries(fn -> Brando.Content.preload_identifier(Bootleg, bootlegs) end)

      assert queries == 2

      assert Enum.map(loaded, &Bootleg.__identifier__(&1, skip_cover: true).url) == [
               "/bootlegs/The Band/Live",
               "/bootlegs/The Other Band/Encore",
               "/bootlegs/The Band/Soundcheck"
             ]
    end

    test "syncing identifiers creates and updates them with the URL", %{album: album, other_album: other_album} do
      missing = Brando.Repo.insert!(%Bootleg{title: "Live", status: :published, album_id: album.id})
      stale = Brando.Repo.insert!(%Bootleg{title: "Encore", status: :published, album_id: other_album.id})

      Brando.Repo.insert!(%Brando.Content.Identifier{
        entry_id: stale.id,
        schema: Bootleg,
        title: "Encore",
        status: :published,
        url: "/bootlegs/old/Encore"
      })

      capture_io(fn -> assert :ok = Brando.Content.Identifier.Sync.sync(modules: [Bootleg]) end)

      assert identifier_url(Bootleg, missing) == "/bootlegs/The Band/Live"
      assert identifier_url(Bootleg, stale) == "/bootlegs/The Other Band/Encore"
    end

    test "syncing reads what the missing identifiers' URLs need once for the list", %{
      album: album,
      other_album: other_album
    } do
      for {title, album} <- [{"Live", album}, {"Encore", other_album}, {"Soundcheck", album}],
          do: Brando.Repo.insert!(%Bootleg{title: title, status: :published, album_id: album.id})

      missing = fn -> capture_io(fn -> assert :ok = Brando.Content.Identifier.Sync.sync(modules: [Bootleg]) end) end
      {_output, artist_reads} = count_queries(missing, "nested_identifier_artists")

      assert artist_reads == 1
    end
  end
end

defmodule Brando.Content.Identifier.PreloadsTest do
  # The identifier of an entry whose identifier reads an association
  # (`__identifier_preloads__/0`), rendered on create and update
  use ExUnit.Case, async: true
  use Brando.ConnCase
  use BrandoIntegration.TestCase

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Identifier.Queries
  alias Brando.DependentIdentifiersTest.Note
  alias Brando.IdentifierPreloadsTest, as: Music
  alias Brando.IdentifierPreloadsTest.Track
  alias Brando.SyncCategoryTest.Category

  setup do
    user = Brando.Test.Users.insert_user()
    album = Brando.Repo.insert!(%Category{title: "First Album", language: :en})
    other_album = Brando.Repo.insert!(%Category{title: "Second Album", language: :en})
    %{user: user, album: album, other_album: other_album}
  end

  defp identifier_title(track) do
    {:ok, identifier} = Brando.Content.get_identifier(Track, track)
    identifier.title
  end

  test "creating through the context renders the album into the identifier", %{user: user, album: album} do
    assert {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)

    assert identifier_title(track) == "Intro (First Album)"
    # The entry comes back as inserted
    assert %Ecto.Association.NotLoaded{} = track.category
  end

  test "Brando.Test.insert_entry/2 renders the album into the identifier", %{album: album} do
    track = Brando.Test.insert_entry(Track, %{title: "Intro", status: :published, category_id: album.id})

    assert identifier_title(track) == "Intro (First Album)"
  end

  test "updating through the context renders the album into the identifier", %{user: user, album: album} do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)

    assert {:ok, track} = Music.update_track(track.id, %{title: "Outro"}, user)

    assert identifier_title(track) == "Outro (First Album)"
    assert %Ecto.Association.NotLoaded{} = track.category
  end

  test "moving a track with its album loaded renders the new album", %{
    user: user,
    album: album,
    other_album: other_album
  } do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)
    track = Brando.Repo.preload(track, :category)

    changeset = Track.changeset(track, %{category_id: other_album.id}, user)
    assert {:ok, track} = Music.update_track(changeset, user)

    assert identifier_title(track) == "Intro (Second Album)"
  end

  # As a revision restore does: the entry is saved with its album loaded.
  # Ecto unloads the album the update moved off, so the identifier reads
  # the new one without a forced preload.
  test "update_identifier/2 reads the new album of an entry saved with its album loaded", %{
    user: user,
    album: album,
    other_album: other_album
  } do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)

    track =
      track
      |> Brando.Repo.preload(:category)
      |> Ecto.Changeset.change(category_id: other_album.id)
      |> Brando.Repo.update!()

    assert %Ecto.Association.NotLoaded{} = track.category
    assert {:ok, _} = Brando.Content.update_identifier(Track, track)

    assert identifier_title(track) == "Intro (Second Album)"
  end

  test "update_identifier/2 keeps an album the entry has loaded", %{user: user, album: album} do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)
    track = Brando.Repo.preload(track, :category)

    assert {:ok, _} = Brando.Content.update_identifier(Track, %{track | title: "Outro"})

    assert identifier_title(track) == "Outro (First Album)"
  end

  test "deleting through the context does not raise", %{user: user, album: album} do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)

    assert {:ok, _} = Music.delete_track(track.id, user)
  end

  describe "render_identifier/2" do
    test "reads nothing for an identifier that reads no association" do
      page = %Brando.Pages.Page{id: 1, status: :draft, language: "en", uri: "about-us", title: "About Us"}
      warm_site_caches()

      assert {%{title: "About Us"}, 0} =
               counting_queries(fn -> Brando.Content.render_identifier(Brando.Pages.Page, page) end)
    end

    test "reads nothing for an album the entry has loaded", %{user: user, album: album} do
      {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)
      track = Brando.Repo.preload(track, :category)

      assert {%{title: "Intro (First Album)"}, 0} =
               counting_queries(fn -> Brando.Content.render_identifier(Track, track) end)
    end
  end

  describe "Brando.Content.Identifier.Queries.identifier_for/1" do
    test "loads the album of a track as saved", %{user: user, album: album} do
      {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)

      assert %{title: "Intro (First Album)"} = Brando.Content.Identifier.Queries.identifier_for(track)
    end

    test "reads nothing for an identifier that reads no association" do
      page = %Brando.Pages.Page{id: 1, status: :draft, language: "en", uri: "about-us", title: "About Us"}
      warm_site_caches()

      assert {%{title: "About Us"}, 0} =
               counting_queries(fn -> Brando.Content.Identifier.Queries.identifier_for(page) end)
    end
  end

  describe "identifiers_for/1 and identifiers_for!/1" do
    test "read the albums for 100 tracks in one query", %{album: album, other_album: other_album} do
      tracks =
        for i <- 1..50, category <- [album, other_album] do
          %Track{title: "Track #{i}", category_id: category.id}
        end

      assert {identifiers, 1} = counting_queries(fn -> Queries.identifiers_for!(tracks) end)

      assert Enum.map(identifiers, & &1.title) ==
               for(i <- 1..50, category <- [album, other_album], do: "Track #{i} (#{category.title})")
    end

    test "batch each schema across intervening entries, keeping duplicates and nil results", %{
      album: album,
      other_album: other_album
    } do
      intro = %Track{title: "Intro", category_id: album.id}
      outro = %Track{title: "Outro", category_id: other_album.id}
      parent = Brando.Repo.insert!(%Note{title: "Parent"})
      note = %Note{title: "Note", parent_id: parent.id}
      unsupported = %{__struct__: Brando.Content.Block, id: 1}
      entries = [intro, note, unsupported, outro, note, intro]
      expected = Enum.map(entries, &Queries.identifier_for/1)

      assert {{:ok, ^expected}, 2} = counting_queries(fn -> Queries.identifiers_for(entries) end)
      assert {^expected, 2} = counting_queries(fn -> Queries.identifiers_for!(entries) end)
    end

    test "entries sharing a foreign key keep their own loaded values, including nil" do
      parent = Brando.Repo.insert!(%Note{title: "Saved"})
      note = %Note{title: "Note", parent_id: parent.id}
      edited = %{note | parent: %{parent | title: "Edited"}}
      cleared = %{note | parent: nil}

      assert {[%{title: "Note (Edited)"}, %{title: "Note ()"}], 0} =
               counting_queries(fn -> Queries.identifiers_for!([edited, cleared]) end)

      entries = [note, edited, cleared, %Note{title: "Root"}, note]
      expected = Enum.map(entries, &Queries.identifier_for/1)
      assert {^expected, 1} = counting_queries(fn -> Queries.identifiers_for!(entries) end)
    end

    test "no queries for an empty list or entries whose identifiers need no associations", %{album: album} do
      warm_site_caches()
      assert {{:ok, []}, 0} = counting_queries(fn -> Queries.identifiers_for([]) end)

      assert {[%{title: "First Album"}, %{title: "First Album"}], 0} =
               counting_queries(fn -> Queries.identifiers_for!([album, album]) end)
    end
  end

  # The test table has no `publish_at` column, so the entry is given one:
  # `Brando.Publisher` reads the date from the entry and the change from the
  # changeset, as a save hands them over.
  test "scheduling a track's publishing names it with its album", %{user: user, album: album} do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)
    publish_at = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)
    changeset = %Ecto.Changeset{changes: %{publish_at: publish_at, unpublish_at: publish_at}}
    entry = Map.merge(track, %{publish_at: publish_at, unpublish_at: publish_at})

    assert {:ok, _} =
             Oban.Testing.with_testing_mode(:manual, fn ->
               Brando.Publisher.schedule_publishing(entry, changeset, user)
             end)

    titles =
      Brando.Repo.all(
        from j in Oban.Job,
          where: j.worker == "Brando.Worker.EntryPublisher" and fragment("(?->>'id')::int", j.args) == ^track.id,
          select: j.meta["identifier"]["title"]
      )

    assert titles == ["Intro (First Album)", "Intro (First Album)"]
  end

  test "scheduling a revision stored without its album names it with the revision's album", %{
    user: user,
    album: album,
    other_album: other_album
  } do
    {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)
    {:ok, revision} = Brando.Revisions.create_revision(track, user, false)
    # A snapshot stores the album loaded; one stored without it must still be
    # named with the album its foreign key points at, not the entry's current one
    Brando.Repo.update_all(
      from(r in Brando.Revisions.Revision,
        where: r.entry_type == ^revision.entry_type and r.entry_id == ^track.id and r.revision == ^revision.revision
      ),
      set: [encoded_entry: Brando.Utils.term_to_binary(track)]
    )

    {:ok, _} = Music.update_track(track.id, %{category_id: other_album.id}, user)
    publish_at = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    assert {:ok, job} =
             Oban.Testing.with_testing_mode(:manual, fn ->
               Brando.Publisher.schedule_revision(Track, track.id, revision.revision, publish_at, user)
             end)

    assert job.meta.identifier.title == "Intro (First Album)"
  end

  describe "titles named by the identifier" do
    setup %{user: user, album: album} do
      {:ok, track} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)
      %{track: track}
    end

    test "a note's entry title", %{track: track} do
      assert Brando.Notes.entry_title(Track, track) == "Intro (First Album)"
    end

    test "the delete dialog's entry name", %{track: track} do
      assert BrandoAdmin.LiveView.Listing.DeleteDescription.entry_name(Track, track) == "Intro (First Album)"
    end

    test "the frontend editor's entry title", %{track: track} do
      assert Brando.FrontendEdit.Manifest.title(Track, track) == "Intro (First Album)"
    end

    test "select options load the albums of the list in one query", %{user: user, track: track, other_album: other_album} do
      {:ok, outro} = Music.create_track(%{title: "Outro", status: :published, category_id: other_album.id}, user)

      assert {tracks, 1} =
               counting_queries(fn -> BrandoAdmin.Components.Form.Input.Options.preload_identifiers([track, outro]) end)

      assert Enum.map(tracks, & &1.category.title) == ["First Album", "Second Album"]
    end
  end

  describe "preload_identifier/2" do
    test "loads the albums of a list of tracks in one query", %{user: user, album: album, other_album: other_album} do
      {:ok, intro} = Music.create_track(%{title: "Intro", status: :published, category_id: album.id}, user)
      {:ok, outro} = Music.create_track(%{title: "Outro", status: :published, category_id: other_album.id}, user)

      assert {tracks, 1} = counting_queries(fn -> Brando.Content.preload_identifier(Track, [intro, outro]) end)

      assert Enum.map(tracks, &Track.__identifier__(&1).title) == ["Intro (First Album)", "Outro (Second Album)"]
    end

    test "reads nothing for an empty list" do
      assert {[], 0} = counting_queries(fn -> Brando.Content.preload_identifier(Track, []) end)
    end
  end

  # The identifier renders with the site's identity, globals and menus: the
  # test's own copies (Brando.Test.ScopedEnv), which its first read loads
  defp warm_site_caches do
    Brando.Cache.Identity.get("en")
    Brando.Cache.Globals.get("en")
    Brando.Cache.Navigation.get()
  end

  defp counting_queries(fun) do
    test = self()
    handler = "identifier-preloads-#{System.unique_integer([:positive])}"
    event = Brando.Repo.repo().config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, fn _, _, _, _ -> if self() == test, do: send(test, :query) end, nil)

    try do
      {fun.(), flush_queries()}
    after
      :telemetry.detach(handler)
    end
  end

  defp flush_queries(count \\ 0) do
    receive do
      :query -> flush_queries(count + 1)
    after
      0 -> count
    end
  end
end

defmodule Brando.Content.Identifier.PreloadsTest do
  # The identifier of an entry whose identifier reads an association
  # (`__identifier_preloads__/0`), rendered on create and update
  use ExUnit.Case, async: true
  use Brando.ConnCase
  use BrandoIntegration.TestCase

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

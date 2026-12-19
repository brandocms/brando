defmodule BrandoAdmin.Components.Form.Input.MultiSelectNestedIdentifierTest do
  # A has_many multi-select whose options' identifier reads an association of
  # an association (a track named with its album's artist). The form loads
  # each selected join's track, not the track's album.
  use ExUnit.Case, async: true
  use Brando.ConnCase
  import Phoenix.LiveViewTest

  alias Brando.NestedIdentifierTest.Album
  alias Brando.NestedIdentifierTest.Artist
  alias Brando.NestedIdentifierTest.Track
  alias BrandoAdmin.Components.Form.Input.MultiSelect

  defmodule Host do
    use Phoenix.LiveView, layout: false

    import Ecto.Query, only: [from: 2]

    alias Brando.NestedIdentifierTest.Playlist
    alias Brando.NestedIdentifierTest.PlaylistTrack
    alias Brando.NestedIdentifierTest.Track
    alias Ecto.Changeset
    alias Phoenix.Component

    def mount(_, %{"offered" => offered_id, "gone" => gone_id}, socket) do
      playlist =
        loaded(%Playlist{
          id: 1,
          title: "Mix",
          playlist_tracks: [
            loaded(%PlaylistTrack{
              id: 7,
              playlist_id: 1,
              track_id: offered_id,
              track: Brando.Repo.get!(Track, offered_id)
            }),
            loaded(%PlaylistTrack{id: 9, playlist_id: 1, track_id: gone_id, track: Brando.Repo.get!(Track, gone_id)})
          ]
        })

      {:ok,
       socket
       |> Component.assign(:on_change, &send(self(), {:on_change, &1}))
       |> Component.assign(:form, Component.to_form(Changeset.change(playlist), as: "playlist"))}
    end

    def handle_info(_message, socket), do: {:noreply, socket}

    def render(assigns) do
      ~H"""
      <.live_component
        module={MultiSelect}
        id="tracks"
        field={@form[:playlist_tracks]}
        label="Tracks"
        on_change={@on_change}
        opts={[relation_key: :track_id, relation: :track, options: &__MODULE__.offered/2]}
      />
      """
    end

    def offered(_form, _opts), do: Brando.Repo.all(from t in Track, where: t.title == "Offered")

    defp loaded(struct), do: Ecto.put_meta(struct, state: :loaded)
  end

  @chosen "#playlist_playlist_tracks-chosen"

  setup %{conn: conn} do
    artist = Brando.Repo.insert!(%Artist{name: "The Band"})
    album = Brando.Repo.insert!(%Album{title: "First Album", artist_id: artist.id})
    offered = Brando.Repo.insert!(%Track{title: "Offered", status: :published, album_id: album.id})
    gone = Brando.Repo.insert!(%Track{title: "Gone", status: :published, album_id: album.id})

    {:ok, view, html} =
      live_isolated(conn, Host, session: %{"offered" => offered.id, "gone" => gone.id})

    view |> element(".multiselect > .button-edit") |> render_click()
    %{view: view, offered: offered, gone: gone, closed: html}
  end

  test "a selected track is named with its album's artist", %{view: view, offered: offered, closed: closed} do
    assert closed =~ "Offered (The Band)"
    assert has_element?(view, "#{@chosen}-#{offered.id}-label", "Offered (The Band)")
  end

  test "a selected track no longer offered still has its row", %{view: view, gone: gone} do
    assert has_element?(view, "#{@chosen}-#{gone.id}-label")
  end
end

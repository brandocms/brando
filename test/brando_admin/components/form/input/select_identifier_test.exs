defmodule BrandoAdmin.Components.Form.Input.SelectIdentifierTest do
  use Brando.ConnCase, async: true

  import Phoenix.Component, only: [to_form: 2]

  alias Brando.Content.Module, as: ContentModule
  alias Brando.NestedIdentifierTest.{Album, Artist, Track}
  alias BrandoAdmin.Components.Form.Input.Select
  alias Ecto.Changeset

  defmodule Choice do
    defstruct [:id, :title, :library_origin, status: :published]

    def __identifier__(choice, skip_cover: true) do
      send(self(), {:identifier, choice.title})
      %{title: choice.title, status: choice.status}
    end
  end

  setup do
    {:ok, socket} =
      Select.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: %Phoenix.LiveComponent.CID{cid: 1}}})

    %{socket: socket}
  end

  defp update(socket, options, id, origin \\ nil) do
    form = to_form(Changeset.change(%ContentModule{parent_id: id, library_origin: origin}), as: "module")

    props = %{
      id: "parent",
      field: form[:parent_id],
      origin_field: origin && form[:library_origin],
      opts: [options: options, allow_custom: true]
    }

    {:ok, socket} = Select.update(props, socket)
    socket
  end

  test "a closed select resolves each selection only when needed, including a change of origin", %{socket: socket} do
    options = [
      %Choice{id: 1, title: "Local"},
      %Choice{id: 1, title: "Shared", library_origin: :shared},
      %Choice{id: 2, title: "Other"}
    ]

    socket = update(socket, options, 1, :shared)
    assert socket.assigns.select_label == "Shared"
    assert socket.assigns.custom_input_value == ""
    assert_received {:identifier, "Shared"}
    refute_received {:identifier, _}

    socket = update(socket, options, 1, :local)
    assert socket.assigns.select_label == "Local"
    assert_received {:identifier, "Local"}
    refute_received {:identifier, _}

    socket = update(socket, options, 2, :local)
    assert socket.assigns.select_label == "Other"
    assert_received {:identifier, "Other"}
    update(socket, options, 2, :local)
    refute_received {:identifier, _}
  end

  test "opening inline from the parent fills the cached list once", %{socket: socket} do
    choices = [%Choice{id: 1, title: "First"}, %Choice{id: 2, title: "Second"}]
    socket = update(socket, choices, nil)
    refute_received {:identifier, _}

    props = %{id: "parent", field: socket.assigns.field, opts: socket.assigns.opts, open: true, inline: true}
    {:ok, socket} = Select.update(props, socket)
    assert_received {:identifier, "First"}
    assert_received {:identifier, "Second"}
    {:ok, _socket} = Select.update(props, socket)
    refute_received {:identifier, _}
  end

  test "empty and custom values need no identifiers until the picker opens", %{socket: socket} do
    choices = [%Choice{id: 1, title: "First"}, %Choice{id: 2, title: "Second", status: :draft}]
    socket = update(socket, choices, nil)
    socket = update(socket, choices, "custom")
    assert socket.assigns.select_label == "custom"
    assert socket.assigns.custom_input_value == "custom"
    refute_received {:identifier, _}

    {:noreply, socket} = Select.handle_event("toggle_modal", %{}, socket)
    html = socket.assigns |> Map.put(:__changed__, nil) |> Select.render() |> Phoenix.LiveViewTest.rendered_to_string()
    doc = LazyHTML.from_fragment(html)
    assert LazyHTML.attribute(LazyHTML.query(doc, ".options-option"), "data-label") == ["First", "Second"]
    assert LazyHTML.attribute(LazyHTML.query(doc, ".status-dot"), "data-testid") == ["status-published", "status-draft"]
    assert_received {:identifier, "First"}
    assert_received {:identifier, "Second"}
    refute_received {:identifier, _}
  end

  test "closing a picker before its provider runs cancels the opening", %{socket: socket} do
    provider = fn _, _ ->
      send(self(), :loaded)
      []
    end

    # Nothing is selected, so there is nothing to name
    socket = update(socket, provider, nil)
    refute_received :loaded

    for {open, close} <- [{"toggle_modal", "close_modal"}, {"toggle_inline_options", "toggle_inline_options"}] do
      {:noreply, opening} = Select.handle_event(open, %{}, socket)
      assert_received {:phoenix, :send_update, {_, %{action: :open_options} = update}}
      {:noreply, closed} = Select.handle_event(close, %{}, opening)
      {:ok, current} = Select.update(update, closed)
      refute current.assigns.open
      refute_received :loaded
    end
  end

  test "a closed provider refresh updates the label without rendering unrelated choices", %{socket: socket} do
    provider = fn _, _ ->
      [%Choice{id: 1, title: Process.get(:title)}, %Choice{id: 2, title: "Other"}]
    end

    Process.put(:title, "Old")
    socket = update(socket, provider, 1)
    assert socket.assigns.select_label == "Old"
    assert %{input_options: nil, shown_options: shown} = socket.assigns
    assert [%{value: "1", entry: nil}] = Map.values(shown)
    Process.put(:title, "New")
    {:ok, socket} = Select.update(%{action: :force_refresh_options}, socket)
    assert socket.assigns.select_label == "New"
    refute_received {:identifier, "Other"}
  end

  test "a later parent selection uses preloaded associations and ignores replaced changesets", %{socket: socket} do
    artist = Brando.Repo.insert!(%Artist{name: "A & B"})
    album = Brando.Repo.insert!(%Album{title: "Album", artist_id: artist.id})
    track = %Track{id: 1, title: "Intro", album_id: album.id}
    removed = %{Changeset.change(track) | action: :replace}
    options = [removed, Changeset.change(track, title: "Encore")]
    socket = update(socket, options, nil)
    socket = update(socket, options, 1)
    assert socket.assigns.select_label == "Encore (A & B)"
  end
end

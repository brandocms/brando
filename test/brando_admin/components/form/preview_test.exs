defmodule BrandoAdmin.Components.Form.PreviewTest do
  use ExUnit.Case, async: true

  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.Preview
  alias Phoenix.Component

  defp socket(fields \\ [:blocks, :sidebar]) do
    Component.assign(%Phoenix.LiveView.Socket{}, %{
      id: "preview-test",
      live_preview_active?: true,
      block_map: Enum.map(fields, &{&1, nil, nil, nil}),
      block_changesets: %{save: :untouched},
      preview_collections: %{},
      preview_update: nil
    })
  end

  defp rendered(socket, mode, parts) do
    send(self(), {:rendered, mode, parts})
    socket
  end

  defp flush(socket) do
    token = socket.assigns.preview_update.token
    assert_receive {:phoenix, :send_update, {{Form, "preview-test"}, %{event: "flush_live_preview", token: ^token}}}
    {Preview.flush(socket, token, &rendered/3), token}
  end

  test "a repeated share collects immediately and ignores earlier replies without touching a save" do
    {:noreply, socket} = Form.handle_event("share_link", %{}, socket())
    assert_received {:phoenix, :send_update, {{BlockField, "preview-test-blocks-blocks"}, %{tag: first}}}
    assert_received {:phoenix, :send_update, {{BlockField, "preview-test-blocks-sidebar"}, %{tag: ^first}}}

    {:noreply, socket} = Form.handle_event("share_link", %{}, socket)
    assert_received {:phoenix, :send_update, {{BlockField, "preview-test-blocks-blocks"}, %{tag: second}}}
    assert second != first

    reply = %{event: "provide_root_blocks", block_field: :blocks, root_changesets: [], tag: second}
    {:ok, collecting} = Form.update(reply, socket)
    assert collecting.assigns.preview_collections != socket.assigns.preview_collections
    assert {:ok, ^collecting} = Form.update(%{reply | block_field: :sidebar, tag: first}, collecting)
    assert collecting.assigns.block_changesets == %{save: :untouched}
  end

  test "a burst collects each field once and renders once without touching save state" do
    socket = Enum.reduce(1..12, socket(), fn _, s -> Preview.queue(s, :live_preview_update, 0) end)
    {socket, token} = flush(socket)

    for field <- [:blocks, :sidebar] do
      id = "preview-test-blocks-#{field}"
      assert_receive {:phoenix, :send_update, {{BlockField, ^id}, %{tag: {:preview_update, ^token}}}}
    end

    socket = Preview.receive_blocks(socket, token, :blocks, [], &rendered/3)
    refute_received {:rendered, _, _}
    socket = Preview.receive_blocks(socket, token, :sidebar, [], &rendered/3)
    assert_received {:rendered, :live_preview_update, %{blocks: [], sidebar: []}}
    assert socket.assigns.block_changesets == %{save: :untouched}
    assert socket.assigns.preview_update == nil
    assert Preview.receive_blocks(socket, token, :sidebar, [], &rendered/3) == socket
    refute_receive {:rendered, _, _}, 35
    refute_received {:phoenix, :send_update, {{Form, _}, %{event: "flush_live_preview"}}}
  end

  test "reload dominates rerender and update, and an immediate request advances a delayed one" do
    # Far enough out that a stalled runner can't reach it before the next call;
    # at 1200 a 1.2 s pause made the delayed request due first, so it was kept.
    socket = Preview.queue(socket([]), :live_preview_full_rerender, 60_000)
    previous = socket.assigns.preview_update

    socket =
      socket
      |> Preview.queue(:live_preview_reload, 0)
      |> Preview.queue(:live_preview_update, 0)
      |> Preview.queue(:live_preview_full_rerender, 1200)

    assert socket.assigns.preview_update.token != previous.token
    assert Process.read_timer(previous.timer) == false
    assert Preview.flush(socket, previous.token, &rendered/3) == socket
    {socket, _token} = flush(socket)
    assert_received {:rendered, :live_preview_reload, %{}}
    assert socket.assigns.preview_update == nil
  end

  test "an edit during collection invalidates old replies and uses only the latest generation" do
    {socket, old_token} = socket() |> Preview.queue(:live_preview_update, 0) |> flush()
    socket = Preview.receive_blocks(socket, old_token, :blocks, [], &rendered/3)
    socket = Preview.queue(socket, :live_preview_full_rerender, 0)
    assert Preview.receive_blocks(socket, old_token, :sidebar, [], &rendered/3) == socket
    refute_received {:rendered, _, _}

    {socket, token} = flush(socket)
    cs = Ecto.Changeset.change(%Brando.Pages.Page.Blocks{sequence: 7})
    socket = Preview.receive_blocks(socket, token, :blocks, [{"latest", cs}], &rendered/3)
    Preview.receive_blocks(socket, token, :sidebar, [], &rendered/3)

    assert_received {:rendered, :live_preview_full_rerender, %{blocks: [latest]}}
    assert latest.data.sequence == 7
    refute_received {:rendered, _, _}
  end

  test "after a render the next one waits out the interval, then renders the latest state once" do
    first = Preview.queue(socket([]), :live_preview_update, 0)
    assert Process.read_timer(first.assigns.preview_update.timer) <= 25
    {socket, _token} = flush(first)
    assert_received {:rendered, :live_preview_update, %{}}

    socket = Enum.reduce(1..5, socket, fn _, s -> Preview.queue(s, :live_preview_update, 0) end)
    %{timer: timer, token: token} = socket.assigns.preview_update
    assert Process.read_timer(timer) > 900
    socket = Preview.flush(socket, token, &rendered/3)
    assert_received {:rendered, :live_preview_update, %{}}
    refute_received {:rendered, _, _}
    assert socket.assigns.preview_update == nil
  end

  test "cancelled timers and collected replies cannot revive a closed preview" do
    {socket, token} = socket() |> Preview.queue(:live_preview_update, 0) |> flush()
    socket = socket |> Preview.cancel() |> Component.assign(:live_preview_active?, false)
    assert Preview.flush(socket, token, &rendered/3) == socket
    assert Preview.receive_blocks(socket, token, :blocks, [], &rendered/3) == socket
    assert Preview.queue(socket, :live_preview_reload, 0) == socket
    refute_received {:rendered, _, _}
  end
end

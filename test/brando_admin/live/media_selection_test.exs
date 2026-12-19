defmodule BrandoAdmin.MediaSelectionTest do
  # The libraries create the same upload folders, unique by path.
  use Brando.LiveCase,
    async: true,
    group: :shared_locks,
    parameterize: [
      %{library: "images", norwegian: "bilder", root: "images"},
      %{library: "videos", norwegian: "videoer", root: "videos/default"},
      %{library: "files", norwegian: "filer", root: "files/default"}
    ]

  alias Brando.Test.Users
  alias BrandoAdmin.Images.FolderBrowser
  alias Phoenix.Socket.Broadcast

  setup %{library: library, root: root} do
    source = FolderBrowser.folder_id_for("inbox", root)
    asset = insert_asset(library, source)
    %{asset: asset, url: "/admin/assets/#{library}?filter:folder_id=#{source}"}
  end

  defp insert_asset("images", folder), do: Factory.insert(:image, status: :processed, folder_id: folder)
  defp insert_asset("videos", folder), do: Factory.insert(:video, folder_id: folder)

  defp insert_asset("files", folder) do
    Repo.insert!(%Brando.Files.File{filename: "terms.pdf", filesize: 1, config_target: "default", folder_id: folder})
  end

  defp select(view, asset) do
    view |> with_target(".content-list-wrapper") |> render_click("select_row", %{id: to_string(asset.id), shiftKey: true})
    assert has_element?(view, ".selected-rows:not(.hidden)")
  end

  defp assert_toast(message), do: assert_receive(%Broadcast{event: "toast", payload: %{payload: ^message}})

  defp assert_moved_to(c, folder) do
    destination = FolderBrowser.find_folder_id(folder, c.root)
    assert is_integer(destination)
    assert Repo.reload!(c.asset).folder_id == destination
  end

  test "a move clears selection and refreshes the folder only for valid ids", c do
    Brando.endpoint().subscribe("user:#{c.current_user.id}")
    {:ok, view, _} = live(c.conn, c.url)
    select(view, c.asset)

    render_click(view, "assets_move_selected_to_folder", %{folder: "archive", ids: ["invalid"]})
    assert has_element?(view, ".selected-rows:not(.hidden)")
    assert Repo.reload!(c.asset).folder_id == c.asset.folder_id

    render_click(view, "assets_move_selected_to_folder", %{folder: "archive", ids: [c.asset.id, c.asset.id]})
    assert_toast("Moved 1 #{c.library}")
    assert has_element?(view, ".selected-rows.hidden")
    assert has_element?(view, ".image-picker-main-actions span", "0 #{c.library}")
    refute has_element?(view, "#list-row-#{c.asset.id}")
    assert_moved_to(c, "archive")
  end

  test "cut clears selection, keeps the queue across folders and pastes once", c do
    Brando.endpoint().subscribe("user:#{c.current_user.id}")
    {:ok, view, _} = live(c.conn, c.url)
    select(view, c.asset)
    view |> element("button[phx-click=assets_cut_selected]") |> render_click()
    assert_toast("Cut 1 #{c.library}")
    assert has_element?(view, ".selected-rows.hidden")
    assert Repo.reload!(c.asset).folder_id == c.asset.folder_id

    render_click(view, "assets_cut_selected", %{ids: "invalid"})
    render_click(view, "assets_go_folder", %{folder: "archive/old"})
    view |> element("button[phx-click=assets_paste_selected]") |> render_click()
    assert_toast("Moved 1 #{c.library} to archive/old")
    refute has_element?(view, ".clipboard-status")
    assert has_element?(view, "#list-row-#{c.asset.id}")
    assert_moved_to(c, "archive/old")

    render_click(view, "assets_go_root", %{})
    render_click(view, "assets_paste_selected", %{})
    refute has_element?(view, "#list-row-#{c.asset.id}")
  end

  test "pasting at the root keeps the Root label in the translated message", c do
    {conn, user} = Users.log_in_as(c.conn, language: :no)
    Brando.endpoint().subscribe("user:#{user.id}")
    {:ok, view, _} = live(conn, c.url)

    render_click(view, "assets_cut_selected", %{ids: [c.asset.id]})
    assert_toast("Klipp ut 1 #{c.norwegian}")
    render_click(view, "assets_go_root", %{})
    view |> element("button[phx-click=assets_paste_selected]") |> render_click()
    assert_toast("Flyttet 1 #{c.norwegian} til Root")
    refute has_element?(view, ".clipboard-status")
  end

  test "a reader can clear the queue but cannot move or paste", c do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    {conn, _} = Users.log_in_as(c.conn, permissions: ["brando.#{c.library}.read"])
    {:ok, view, _} = live(conn, c.url)

    select(view, c.asset)
    refute has_element?(view, "button[phx-click=assets_cut_selected]")
    refute has_element?(view, "button[phx-click=fetch_selected_metadata]")
    refute has_element?(view, ".new-folder-trigger")
    refute has_element?(view, "button[phx-click=sweep_open]")

    render_click(view, "assets_move_selected_to_folder", %{folder: "archive", ids: [c.asset.id]})
    refute FolderBrowser.find_folder_id("archive", c.root)
    render_click(view, "assets_cut_selected", %{ids: [c.asset.id]})
    render_click(view, "assets_go_root", %{})
    refute has_element?(view, "button[phx-click=assets_paste_selected]")
    refute has_element?(view, ~s(.folder-row[phx-hook="Brando.AssetFolderDrop"]))
    render_click(view, "assets_paste_selected", %{})
    assert Repo.reload!(c.asset).folder_id == c.asset.folder_id
    assert has_element?(view, ".clipboard-status")
    view |> element("button[phx-click=assets_clear_clipboard]") |> render_click()
    refute has_element?(view, ".clipboard-status")
  end
end

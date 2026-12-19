defmodule BrandoAdmin.Images.FolderBrowserTest do
  # Grouped, one at a time: a media list or picker inserts the folders of
  # the upload paths (BrandoAdmin.Images.FolderBrowser), unique by path, which
  # concurrent transactions would wait on
  use ExUnit.Case, async: true, group: :shared_locks
  use Brando.ConnCase

  alias Brando.Factory
  alias Brando.Media.Folder
  alias BrandoAdmin.Images.FolderBrowser
  alias BrandoAdmin.LiveView.AssetListHelpers

  test "repeated folder IDs and legacy paths list each folder and shared parent once" do
    launch = Brando.Repo.insert!(%Folder{scope: "images", name: "launch", path: "site/press/events/launch"})
    Brando.Repo.insert!(%Folder{scope: "images", name: "empty", path: "site/empty"})

    entries = [
      %{folder_id: launch.id, path: "images/site/old/a.jpg"},
      %{folder_id: launch.id, path: "images/site/old/b.jpg"},
      %{path: "images/site/press/archive/a.jpg"},
      %{path: "press/archive/b.jpg"},
      %{folder_id: nil, path: "images/site/press/logos/c.jpg"}
    ]

    assert FolderBrowser.folders_from_entries(entries, "images/site") ==
             ["", "empty", "press", "press/archive", "press/events", "press/events/launch", "press/logos"]
  end

  test "a blank root leaves paths absolute and only pathless entries at the root" do
    loose = %{path: "alone.jpg"}
    missing = %{folder_id: -1, path: "press/archive/a.jpg"}
    upload = %{type: :upload, remote_id: "other/id", path: "press/archive/b.jpg"}
    entries = [loose, missing, upload]

    for root <- [nil, "", " / "] do
      assert FolderBrowser.folders_from_entries(entries, root) == ["", "press", "press/archive"]
      assert FolderBrowser.entries_in_folder(entries, nil, root) == [loose]
      assert FolderBrowser.entries_in_folder(entries, "press/archive", root) == [missing, upload]
      assert FolderBrowser.entries_outside_root(entries, root) == [loose]
    end
  end

  test "same-named folders keep their parents, including legacy scopes and custom folders" do
    current = FolderBrowser.folder_id_for("images/site/current/press")
    old = Brando.Repo.insert!(%Folder{scope: "images/site", name: "press", path: "old/press"})
    filed = %{folder_id: current, path: "old/press/stale.jpg"}
    legacy = %{folder_id: old.id}
    missing = %{folder_id: -1, path: "old/press/legacy.jpg"}
    custom = ["new/press/", "new//press", "old/press"]

    assert {folders, "old/press", visible} =
             FolderBrowser.browse([filed, legacy, missing], "images/site", "old/press", custom, :image)

    assert folders == ["", "current", "current/press", "new/press", "old", "old/press"]
    assert visible == [legacy, missing]
  end

  test "a folder that is the upload root itself lists its videos at the root" do
    root = Brando.Repo.insert!(%Folder{scope: "videos", name: "default", path: "default"})
    below = Brando.Repo.insert!(%Folder{scope: "videos", name: "cases", path: "default/cases"})

    in_root_folder = Factory.insert(:video, folder_id: root.id)
    without_folder = Factory.insert(:video)
    Factory.insert(:video, folder_id: below.id)

    root_ids = FolderBrowser.root_folder_ids("videos/default")
    assert root_ids == [root.id]

    %{"filter:folder_id" => filter} = AssetListHelpers.list_params(%{}, root_ids)
    {:ok, videos} = Brando.Videos.list_videos(%{filter: %{folder_id: filter}})

    assert videos |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([in_root_folder.id, without_folder.id])
  end

  test "all folders lists every library folder and the root, never a hidden folder" do
    site = Brando.Repo.insert!(%Folder{scope: "images", name: "site", path: "site"})
    nested = Brando.Repo.insert!(%Folder{scope: "images", name: "press", path: "site/press", parent_id: site.id})
    hidden_id = Brando.Media.Folders.hidden_folder_id("visitor-uploads")

    in_nested = Factory.insert(:image, path: "images/site/press/launch-1.jpg", folder_id: nested.id)
    without_folder = Factory.insert(:image, path: "images/launch-2.jpg")
    Factory.insert(:image, path: "images/hidden/launch-3.jpg", folder_id: hidden_id)

    params = AssetListHelpers.list_params(%{"filter:folder_id" => "all", "filter:path" => "launch"}, [])
    assert %{"filter:folder_id" => {:library, [^hidden_id]}, "filter:path" => "launch"} = params
    assert AssetListHelpers.resolve_current_folder("all", "images") == ""

    {:ok, images} = Brando.Images.list_images(%{filter: %{folder_id: params["filter:folder_id"], path: "launch"}})
    assert images |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([in_nested.id, without_folder.id])
  end

  describe "where folders are stored" do
    test "a folder made in a picker lands in the library's tree" do
      site = Brando.Repo.insert!(%Folder{scope: "images", name: "site", path: "site"})
      default = Brando.Repo.insert!(%Folder{scope: "images", name: "default", path: "site/default", parent_id: site.id})

      {:ok, "images/site/default/press"} = FolderBrowser.create_folder("press", "images/site/default")

      press = Brando.Repo.get_by!(Folder, path: "site/default/press")
      assert press.scope == "images"
      assert press.parent_id == default.id

      # The library, rooted at "images", resolves it too, and to the same row.
      assert FolderBrowser.folder_id_for("site/default/press", "images") == press.id
      assert FolderBrowser.folder_id_for("press", "images/site/default") == press.id
      assert FolderBrowser.folder_path_for_id(press.id, "images") == "site/default/press"
      assert FolderBrowser.folder_path_for_id(press.id, "images/site/default") == "press"
    end

    test "the picker's root is the library folder of the same path" do
      site = Brando.Repo.insert!(%Folder{scope: "images", name: "site", path: "site"})
      default = Brando.Repo.insert!(%Folder{scope: "images", name: "default", path: "site/default", parent_id: site.id})

      assert FolderBrowser.folder_id_for("", "images/site/default") == default.id
    end

    test "a folder stored the older way, under a picker's root, still resolves" do
      legacy = Brando.Repo.insert!(%Folder{scope: "images/site/default", name: "old", path: "old"})

      assert FolderBrowser.folder_path_for_id(legacy.id, "images") == "site/default/old"
      assert FolderBrowser.folder_path_for_id(legacy.id, "images/site/default") == "old"
    end
  end
end

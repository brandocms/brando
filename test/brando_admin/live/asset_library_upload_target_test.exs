defmodule BrandoAdmin.AssetLibraryUploadTargetTest do
  # The libraries create the same upload folders on mount.
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.Assets.ConfigTarget
  alias Brando.BlueprintTest.Project
  alias Brando.Files.File, as: MediaFile
  alias BrandoAdmin.Images.FolderBrowser

  test "at the image root the most common visible target supplies the upload folder", %{conn: conn} do
    avatar = ConfigTarget.serialize({:image, Brando.Users.User, :avatar})
    avatars = FolderBrowser.folder_id_for("images/avatars")

    for {name, target} <- [{"a", avatar}, {"b", avatar}, {"c", "default"}] do
      Factory.insert(:image, status: :processed, path: "images/#{name}.jpg", config_target: target)
    end

    # The default target is more common across the library.
    for name <- ~w(d e f) do
      Factory.insert(:image, status: :processed, path: "images/avatars/#{name}.jpg", folder_id: avatars)
    end

    {:ok, view, _html} = live(conn, "/admin/assets/images?filter:folder_id=root")

    assert has_element?(
             view,
             "#library-image-upload[data-config-target='#{avatar}'][data-folder='images/avatars'][data-folder-id='#{avatars}']"
           )
  end

  test "empty image folders match whole path segments and break ties in listing order", %{conn: conn} do
    cover = ConfigTarget.serialize({:image, Project, :cover})
    cdn = ConfigTarget.serialize({:image, Project, :cover_cdn})

    # Both fields upload to images/avatars. The library lists newest first.
    Factory.insert(:image, status: :processed, path: "images/avatars/a.jpg", config_target: cover)
    Factory.insert(:image, status: :processed, path: "images/avatars/b.jpg", config_target: cdn)
    guests = FolderBrowser.folder_id_for("images/avatars/guests")
    archive = FolderBrowser.folder_id_for("images/avatars-archive")

    {:ok, view, _html} = live(conn, "/admin/assets/images?filter:folder_id=#{guests}")
    assert has_element?(view, "#library-image-upload[data-config-target='#{cdn}'][data-folder='images/avatars/guests']")

    render_patch(view, "/admin/assets/images?filter:folder_id=#{archive}")
    assert has_element?(view, "#library-image-upload[data-config-target='default'][data-folder='images/avatars-archive']")
  end

  test "an empty file folder inherits the deepest matching upload path", %{conn: conn} do
    put_test_env(Brando.Files, default_config: %{upload_path: "files"})
    pdf = ConfigTarget.serialize({:file, Project, :pdf})
    folder = FolderBrowser.folder_id_for("files/projects/reports")

    # The default path also matches and its file comes first in the listing.
    Repo.insert!(%MediaFile{filename: "project.pdf", config_target: pdf, filesize: 100, mime_type: "application/pdf"})
    Repo.insert!(%MediaFile{filename: "other.pdf", config_target: "default", filesize: 100, mime_type: "application/pdf"})

    {:ok, view, _html} = live(conn, "/admin/assets/files?filter:folder_id=#{folder}")
    assert has_element?(view, "#library-file-upload[data-config-target='#{pdf}'][data-folder-id='#{folder}']")
  end
end

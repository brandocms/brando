defmodule BrandoAdmin.GalleryFormLiveTest do
  # Grouped, one at a time: a media list or picker inserts the folders of
  # the upload paths (BrandoAdmin.Images.FolderBrowser), unique by path, which
  # concurrent transactions would wait on
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.Content.Block
  alias Brando.Factory
  alias Brando.Galleries.Gallery
  alias Brando.Pages.Page

  test "the listing links each gallery, and the form saves a new configuration target", %{conn: conn} do
    galleries = for _ <- 1..2, do: Factory.insert(:gallery, config_target: "ref:gallery")

    {:ok, view, _html} = live(conn, "/admin/assets/galleries")

    for gallery <- galleries do
      assert has_element?(view, ~s(a[href="/admin/assets/galleries/update/#{gallery.id}"]), "Gallery ##{gallery.id}")
    end

    gallery = hd(galleries)
    tab = %{"brando_tab" => "gallery", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}

    {view, _html} =
      conn |> put_connect_params(tab) |> live_form("/admin/assets/galleries/update/#{gallery.id}", "gallery_form")

    # The tab may edit once the save button is enabled
    html = await_selector(view, ".form-tool-save-button:not([disabled])")

    params = put_in(form_params(html, "#gallery_form_form"), ["gallery", "config_target"], "updated_target")
    view |> element("#gallery_form_form") |> render_submit(params)

    assert Brando.Repo.get!(Gallery, gallery.id).config_target == "updated_target"
  end

  test "a gallery in use opens, listing the entries that use it", %{conn: conn} do
    page = Factory.insert(:page, title: "Om oss")
    Brando.Content.create_identifier(Page, page)
    gallery = Factory.insert(:gallery)

    source = "Elixir.Brando.Pages.Page.Blocks"
    block = Brando.Repo.insert!(%Block{type: :module, source: source, uid: "galleryblock00000000001"})
    Brando.Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    Factory.insert(:ref, block_id: block.id, gallery_id: gallery.id)

    {:ok, _view, html} = live(conn, "/admin/assets/galleries/update/#{gallery.id}")
    assert html =~ "Om oss"
  end

  test "the technical settings are shown to superusers only", %{conn: conn} do
    gallery = Factory.insert(:gallery)
    config_target = "input[name='gallery[config_target]']"

    {:ok, view, _html} = live(conn, "/admin/assets/galleries/update/#{gallery.id}")
    assert has_element?(view, config_target)

    editor = Factory.insert(:random_user, role: :admin, config: %Brando.Users.UserConfig{})
    conn = log_in_user(Phoenix.ConnTest.build_conn(), editor)
    {:ok, view, _html} = live(conn, "/admin/assets/galleries/update/#{gallery.id}")
    refute has_element?(view, config_target)
    assert render(view) =~ "Images and videos"
  end
end

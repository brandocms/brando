defmodule BrandoAdmin.MetaImagePickTest do
  # An image field outside a block takes a pick from the library: `select_image`
  # read an `on_change` callback only a block's image field hands down, so the
  # meta drawer's image field, and an entry's own, took the LiveView down with
  # a KeyError on picking (5028ea539). This was part of a browser test in
  # e2e/playwright/tests/pages/pages.spec.js.
  use Brando.LiveCase, async: true

  test "a pick from the library goes into the meta image field", %{conn: conn, current_user: user} do
    page = Factory.insert(:page, creator: user)
    image = Factory.insert(:image, creator: user, status: :processed)
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")

    # What the image picker sends the field that opened it
    view |> with_target(cid_of(view, "#page_meta_image-media")) |> render_hook("select_image", %{"id" => image.id})

    assert Process.alive?(view.pid)
    assert has_element?(view, ~s(#page_meta_image-media[data-asset-id="#{image.id}"]))
  end
end

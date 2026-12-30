defmodule BrandoAdmin.Components.Form.Input.GalleryTest do
  # What the gallery input tells the entry's form of an edit, and where that
  # is. A gallery in a row names the row, and the form by the `form_id` it is
  # given: an id made from the changeset it holds, which can be a row's, would
  # name a component that isn't mounted, and the edit would go nowhere. What the
  # form does with it is in BrandoAdmin.GalleryPlacementsTest.
  use Brando.ConnCase, async: true

  import Phoenix.Component, only: [to_form: 1, to_form: 2]

  alias Brando.Factory
  alias Brando.Galleries.GalleryObject
  alias Brando.MigrationTest.ProjectUpdate1
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Input.Gallery
  alias BrandoAdmin.Components.Form.Input.Gallery.Media
  alias Ecto.Changeset
  alias Phoenix.Component

  setup do
    user = Factory.insert(:random_user)
    {:ok, user: user, image: Factory.insert(:image, creator: user)}
  end

  defp entry(objects),
    do: %ProjectUpdate1{photos: %Brando.Galleries.Gallery{id: 1, config_target: "default", gallery_objects: objects}}

  defp gallery_socket(form, user, assigns \\ %{}) do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: %Phoenix.LiveComponent.CID{cid: 1}}}

    {:ok, socket} =
      Gallery.update(Map.merge(%{id: "gallery", field: form[:photos], opts: [], current_user: user}, assigns), socket)

    socket
  end

  # Where the form is told that the edit belongs
  defp pick(socket, image, form_id) do
    assert {:noreply, _} = Gallery.handle_event("select_image", %{"id" => to_string(image.id)}, socket)

    assert_receive {:phoenix, :send_update,
                    {{Form, ^form_id}, %{action: :edit_rows, field: field, ops: [{:click, row, _}]}}}

    assert Changeset.get_field(row, :image_id) == image.id
    field
  end

  describe "an edit goes to the entry's form" do
    test "for the entry's own gallery", ctx do
      form = to_form(Changeset.change(%ProjectUpdate1{}))
      assert form |> gallery_socket(ctx.user, %{form_id: "project_form"}) |> pick(ctx.image, "project_form") == :photos
    end

    test "naming the row that a gallery is in", ctx do
      row = to_form(Changeset.change(%ProjectUpdate1{id: 3}), as: "page[projects][0]")
      socket = gallery_socket(row, ctx.user, %{form_id: "page_form"})
      assert pick(socket, ctx.image, "page_form") == {[:projects], "id-3", :photos}
    end

    # Drawn by a component of the site's own: the root of the row's name is the entry's
    test "found by the form's name when nothing says which", ctx do
      row = to_form(Changeset.change(%ProjectUpdate1{id: 3}), as: "page[projects][0]")
      assert row |> gallery_socket(ctx.user) |> pick(ctx.image, "page_form") == {[:projects], "id-3", :photos}
    end

    test "naming a transformer's card, which has a form of its own", ctx do
      card = to_form(Changeset.change(%ProjectUpdate1{id: 3}), as: "transformer_item")
      socket = gallery_socket(card, ctx.user, %{form_id: "page_form", row: {[:projects], "new-a"}})
      assert pick(socket, ctx.image, "page_form") == {[:projects], "new-a", :photos}
    end
  end

  describe "the pictures it draws" do
    test "are the form's, with their images and videos", ctx do
      video = Factory.insert(:video)
      objects = [%GalleryObject{id: 1, image_id: ctx.image.id}, %GalleryObject{id: 2, video_id: video.id}]
      socket = gallery_socket(to_form(Changeset.change(entry(objects))), ctx.user)
      assert [%{key: "id-1", object: first}, %{key: "id-2", object: second}] = socket.assigns.placements
      assert {first.image.id, second.video.id} == {ctx.image.id, video.id}

      # Something else changed the gallery
      form = to_form(Changeset.change(entry([hd(objects)])))
      {:ok, socket} = Gallery.update(%{field: form[:photos], opts: [], current_user: ctx.user}, socket)
      assert [%{key: "id-1"}] = socket.assigns.placements
    end

    test "are none where a site's own query left them out", ctx do
      gallery = Ecto.put_meta(%Brando.Galleries.Gallery{id: 1}, state: :loaded)
      form = to_form(Changeset.change(%ProjectUpdate1{photos: gallery}))
      assert gallery_socket(form, ctx.user).assigns.placements == []
    end

    test "count an image once for the picker, however often it is used", ctx do
      objects = for id <- 1..2, do: %{key: "id-#{id}", object: %GalleryObject{id: id, image_id: ctx.image.id}}
      assert Media.selected_ids(objects, :image_id) == [ctx.image.id]
      assert Media.selected_ids(objects, :video_id) == []
    end
  end

  # The field opens the image editor itself; no image drawer is open. Its
  # copy came back through the drawer's file input, which isn't there, so
  # "Save as new copy" made nothing.
  describe "save as new copy" do
    # An image picked from the library keeps the target it was uploaded for,
    # here another field's. Its copy is made for the gallery, so it takes the
    # gallery's sizes, and its processing doesn't reach the other field.
    test "the editor's copy goes through the form's editor upload, for the gallery", ctx do
      gallery_target = "gallery:Brando.MigrationTest.ProjectUpdate1:photos"
      picked = Factory.insert(:image, creator: ctx.user, config_target: "image:Brando.MigrationTest.ProjectUpdate1:cover")
      form = to_form(Changeset.change(entry([%GalleryObject{id: 5, image_id: picked.id, image: picked}])))
      socket = gallery_socket(form, ctx.user, %{form_id: "project_form"})

      assert {:noreply, socket} = Gallery.handle_event("open_image_editor", %{"key" => "id-5"}, socket)

      assert_receive {:phoenix, :send_update, {{Form, "project_form"}, assigns}}
      assert assigns.action == :set_edit_image_from_block
      assert assigns.block_target == {Gallery, "gallery"}
      assert {assigns.old_image_id, assigns.gallery_object} == {picked.id, "id-5"}

      assert [payload] =
               for(["b:image_editor:init", payload] <- Phoenix.LiveView.Utils.get_push_events(socket), do: payload)

      assert payload.config_target == gallery_target
    end

    test "the copy takes the edited picture's place, and that alone", ctx do
      copy = Factory.insert(:image, creator: ctx.user)
      objects = for id <- 1..2, do: %GalleryObject{id: id, image_id: ctx.image.id, image: ctx.image}
      socket = gallery_socket(to_form(Changeset.change(entry(objects))), ctx.user, %{form_id: "project_form"})
      reply = %{event: "image_editor_new_copy", new_image: copy, old_image_id: ctx.image.id}
      assert {:ok, socket} = Gallery.update(Map.put(reply, :gallery_object, "id-2"), socket)
      assert_receive {:phoenix, :send_update, {{Form, "project_form"}, %{action: :edit_rows, field: :photos, ops: ops}}}
      assert ops == [{:put, "id-2", %{image_id: copy.id}}]

      # The picture is gone, or shows another image by now
      assert {:ok, socket} = Gallery.update(Map.put(reply, :gallery_object, "id-9"), socket)
      assert {:ok, _} = Gallery.update(%{reply | old_image_id: copy.id} |> Map.put(:gallery_object, "id-2"), socket)
      refute_receive {:phoenix, :send_update, _}
    end

    # The editor closes as the copy starts uploading. Another gallery's or
    # block's editor opened before it finishes sets the form's `edit_image`.
    test "the copy goes back to where it was made, though another editor opened since", ctx do
      copy = Factory.insert(:image, creator: ctx.user)
      made_in = %{path: [], field: nil, image: ctx.image, block_target: {Gallery, "first"}, old_image_id: ctx.image.id}
      opened_since = %{made_in | block_target: {Gallery, "second"}}

      socket =
        %Phoenix.LiveView.Socket{}
        |> Component.assign(:current_user, ctx.user)
        |> Component.assign(:edit_image, made_in)

      assert {:noreply, socket} =
               Form.handle_event("image_editor_save", %{"mode" => "new_copy", "focal_x" => 40, "focal_y" => 60}, socket)

      socket = Component.assign(socket, :edit_image, opened_since)

      # The upload has finished and made the copy. Its processing is queued,
      # not run: the factory image has no file.
      assert {:noreply, _socket} =
               Oban.Testing.with_testing_mode(:manual, fn -> Form.refocus_image_editor_copy(socket, copy) end)

      assert_receive {:phoenix, :send_update, {{Gallery, "first"}, %{event: "image_editor_new_copy"} = assigns}}
      assert assigns.new_image.id == copy.id
      assert assigns.new_image.focal.x == 40
      assert assigns.old_image_id == ctx.image.id
      refute_received {:phoenix, :send_update, {{Gallery, "second"}, _}}
    end

    # A copy of an untouched image placed in position mode is cut as the
    # editor showed it: with the point's mode, not the default.
    test "the copy keeps the mode of the point the editor saved", ctx do
      copy = Factory.insert(:image, creator: ctx.user)
      made_in = %{path: [], field: nil, image: ctx.image, block_target: {Gallery, "first"}, old_image_id: ctx.image.id}

      socket =
        %Phoenix.LiveView.Socket{}
        |> Component.assign(:current_user, ctx.user)
        |> Component.assign(:edit_image, made_in)

      params = %{"mode" => "new_copy", "focal_x" => 75, "focal_y" => 0, "focal_mode" => "position"}
      assert {:noreply, socket} = Form.handle_event("image_editor_save", params, socket)

      assert {:noreply, _socket} =
               Oban.Testing.with_testing_mode(:manual, fn -> Form.refocus_image_editor_copy(socket, copy) end)

      assert_receive {:phoenix, :send_update, {{Gallery, "first"}, %{event: "image_editor_new_copy"} = assigns}}
      assert assigns.new_image.focal == %Brando.Images.Focal{x: 75, y: 0, mode: :position}
    end
  end
end

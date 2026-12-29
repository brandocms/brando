defmodule BrandoAdmin.StaleValidateAssetRaceTest do
  @moduledoc """
  An asset delivered by the UploadManager lives only in the form's changeset
  `changes` until the browser has applied the delivery render. A `validate` or
  `save` the browser serialized before that render (a debounced textarea, a
  rich-text commit) still carries the pre-delivery value for the asset, and
  casting those params onto `socket.assigns.entry` — which never receives the
  unsaved asset — would drop it silently.

  Asset ids and galleries the form process has written are therefore owned by
  the server: params never supply them again until the form is rebuilt from a
  stored entry.
  """
  use Brando.LiveCase, async: true

  import Phoenix.Component, only: [to_form: 1]

  alias Brando.MigrationTest.ProjectUpdate1
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Input.Gallery
  alias Ecto.Changeset
  alias Phoenix.Component

  @form "#page_form_form"
  @media "#page_meta_image-media"

  describe "single-asset entry field" do
    setup %{current_user: user} do
      {:ok, page: Factory.insert(:page, creator: user), image: processed_image(user)}
    end

    test "a validate serialized before delivery keeps the delivered image", %{
      conn: conn,
      page: page,
      image: image
    } do
      {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
      html = type(view, "title", "Edited")

      # What the browser serializes while the upload is in flight.
      stale = form_params(html, @form)
      assert stale["page"]["meta_image_id"] == ""

      deliver(view, "meta_image", image)
      delivered = await_selector(view, "#{@media} img")
      assert hidden_meta_image_id(delivered) == to_string(image.id)

      # The debounced meta description fires with the params it read before the
      # delivery render reached the DOM.
      after_validate = stale_change(view, stale, "meta_description", "Typed before the upload finished")

      assert hidden_meta_image_id(after_validate) == to_string(image.id)
      assert has_element?(view, "#{@media} img")
    end

    test "delivery re-renders the field on a form that was never validated", %{
      conn: conn,
      page: page,
      image: image
    } do
      {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")

      deliver(view, "meta_image", image)

      delivered = await_selector(view, "#{@media} img")
      assert hidden_meta_image_id(delivered) == to_string(image.id)
    end

    test "a validate serialized before a removal does not bring the image back", %{
      conn: conn,
      current_user: user,
      image: image
    } do
      page = Factory.insert(:page, creator: user, meta_image_id: image.id)
      {view, html} = live_form(conn, "/admin/pages/update/#{page.id}")

      stale = form_params(html, @form)
      assert stale["page"]["meta_image_id"] == to_string(image.id)

      # What the field's remove button sends (`Input.Image` "remove_image").
      Phoenix.LiveView.send_update(view.pid, Form,
        id: "page_form",
        event: "clear_entry_field_asset",
        field: :meta_image,
        path: []
      )

      removed = render(view)
      assert hidden_meta_image_id(removed) == ""

      after_validate = stale_change(view, stale, "meta_description", "Typed before the removal landed")

      assert hidden_meta_image_id(after_validate) == ""
      refute has_element?(view, "#{@media} img")
    end
  end

  describe "saving" do
    setup %{current_user: user} do
      {:ok, image: processed_image(user)}
    end

    test "a save serialized before delivery still stores the delivered image", %{conn: conn, image: image} do
      user = Factory.insert(:random_user, avatar: nil)
      form = "#user_form_form"
      {view, html} = live_form(conn, "/admin/users/update/#{user.id}", "user_form")

      stale = form_params(html, form)
      assert stale["user"]["avatar_id"] == ""

      deliver(view, "avatar", image)
      await_selector(view, ~s(#{form} input[name="user[avatar_id]"][value="#{image.id}"]))

      view |> element(form) |> render_submit(stale)

      assert Brando.Repo.get!(Brando.Users.User, user.id).avatar_id == image.id
    end
  end

  describe "gallery entry field" do
    setup %{current_user: user} do
      {:ok, user: user, first: processed_image(user), second: processed_image(user)}
    end

    test "a validate serialized between two deliveries keeps both objects", ctx do
      socket = gallery_form_socket(ctx.user)

      {:ok, socket} = Form.update(gallery_delivery(ctx.first), socket)
      assert gallery_image_ids(socket) == ids([ctx.first])

      # The browser rendered the first object's hidden inputs and serialized
      # the form before the second delivery's render arrived.
      stale = gallery_params(ctx.first, "Typed before the second upload finished")

      {:ok, socket} = Form.update(gallery_delivery(ctx.second), socket)
      assert gallery_image_ids(socket) == ids([ctx.first, ctx.second])

      {:noreply, socket} = Form.handle_event("validate", stale, socket)

      assert gallery_image_ids(socket) == ids([ctx.first, ctx.second])
    end

    test "a validate serialized before the first delivery keeps the gallery", ctx do
      socket = gallery_form_socket(ctx.user)

      # Empty gallery: its inputs are not rendered, so the form carries no key.
      stale = %{"project" => %{"title" => "Typed before the upload finished"}, "_target" => ["project", "title"]}

      {:ok, socket} = Form.update(gallery_delivery(ctx.first), socket)
      assert gallery_image_ids(socket) == ids([ctx.first])

      {:noreply, socket} = Form.handle_event("validate", stale, socket)

      assert gallery_image_ids(socket) == ids([ctx.first])
    end

    test "a reordered gallery keeps its order through a stale validate", ctx do
      {:ok, socket} = Form.update(gallery_delivery(ctx.first), gallery_form_socket(ctx.user))
      {:ok, socket} = Form.update(gallery_delivery(ctx.second), socket)

      stale = gallery_params([ctx.first, ctx.second], "Typed before the reorder landed")
      [first, second] = gallery_keys(socket)

      socket = gallery_event(socket, "reposition", %{"order" => [second, first]})
      assert gallery_image_ids(socket) == ids([ctx.second, ctx.first])

      {:noreply, socket} = Form.handle_event("validate", stale, socket)

      assert gallery_image_ids(socket) == ids([ctx.second, ctx.first])
    end

    test "removing an object from an uploaded gallery removes it, through a stale validate too", ctx do
      {:ok, socket} = Form.update(gallery_delivery(ctx.first), gallery_form_socket(ctx.user))
      {:ok, socket} = Form.update(gallery_delivery(ctx.second), socket)

      # Serialized while both objects were still rendered.
      stale = gallery_params([ctx.first, ctx.second], "Typed before the removal landed")

      socket = gallery_event(socket, "remove_object", %{"key" => hd(gallery_keys(socket))})
      assert gallery_image_ids(socket) == ids([ctx.second])

      {:noreply, socket} = Form.handle_event("validate", stale, socket)

      assert gallery_image_ids(socket) == ids([ctx.second])
    end

    test "the gallery input ignores removal of a picture it does not hold", ctx do
      {:ok, socket} = Form.update(gallery_delivery(ctx.first), gallery_form_socket(ctx.user))
      gallery_socket = gallery_input_socket(socket)

      for params <- [%{"key" => "new-gone"}, %{"index" => 1}, %{"key" => ""}, %{}] do
        assert {:noreply, ^gallery_socket} = Gallery.handle_event("remove_object", params, gallery_socket)
      end

      refute_receive {:phoenix, :send_update, {{Form, _}, _}}
    end

    # A page drawn before a picture was added or removed sends an order that
    # lacks it, or still has it.
    test "an order that is not one of the pictures it holds takes none out and adds none", ctx do
      {:ok, socket} = Form.update(gallery_delivery(ctx.first), gallery_form_socket(ctx.user))
      {:ok, socket} = Form.update(gallery_delivery(ctx.second), socket)
      [first, second] = gallery_keys(socket)

      for {order, expected} <- [
            {[second], [first, second]},
            {[second, second, first], [second, first]},
            {["new-gone", second, first], [second, first]},
            {[], [first, second]}
          ] do
        assert {order, socket |> gallery_event("reposition", %{"order" => order}) |> gallery_keys()} == {order, expected}
      end
    end
  end

  defp processed_image(user),
    do: Factory.insert(:image, creator: user, focal: %Brando.Images.Focal{x: 50, y: 50}, status: :processed)

  defp deliver(view, field, asset),
    do: send(view.pid, {:asset_ready, %{"kind" => "entry_field", "field" => field}, asset})

  defp type(view, field, value) do
    view |> element(@form) |> render_change(%{"_target" => ["page", field], "page" => %{field => value}})
  end

  defp stale_change(view, stale, field, value) do
    params =
      stale
      |> put_in(["page", field], value)
      |> Map.put("_target", ["page", field])

    view |> element(@form) |> render_change(params)
  end

  defp hidden_meta_image_id(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find(~s(#{@form} input[name="page[meta_image_id]"]))
    |> Floki.attribute("value")
    |> List.first()
  end

  defp gallery_delivery(image) do
    %{event: "entry_field_upload_complete", asset_type: :gallery, field: :photos, path: [], asset: image}
  end

  # The params the gallery input renders for objects already in the DOM.
  defp gallery_params(images, title) do
    objects =
      images
      |> List.wrap()
      |> Enum.with_index()
      |> Map.new(fn {image, index} ->
        {to_string(index), %{"image_id" => to_string(image.id), "video_id" => "", "gallery_id" => ""}}
      end)

    %{
      "project" => %{
        "title" => title,
        "photos" => %{
          "config_target" => "gallery:Brando.MigrationTest.ProjectUpdate1:photos",
          "gallery_objects" => objects,
          "sort_gallery_object_ids" => objects |> Map.keys() |> Enum.sort()
        }
      },
      "_target" => ["project", "title"]
    }
  end

  # The gallery input as the form draws it
  defp gallery_input_socket(form_socket) do
    assigns = %{
      id: "project_photos",
      field: form_socket.assigns.form[:photos],
      form_id: "project_form",
      opts: [],
      current_user: form_socket.assigns.current_user
    }

    {:ok, socket} = Gallery.update(assigns, %Phoenix.LiveView.Socket{})
    socket
  end

  defp gallery_keys(form_socket), do: Enum.map(gallery_input_socket(form_socket).assigns.placements, & &1.key)

  # What the editor does in the gallery input, taken by the form it tells
  defp gallery_event(form_socket, event, params) do
    assert {:noreply, _} = Gallery.handle_event(event, params, gallery_input_socket(form_socket))
    assert_receive {:phoenix, :send_update, {{Form, "project_form"}, %{action: :edit_rows} = edit}}
    {:ok, form_socket} = Form.update(edit, form_socket)
    form_socket
  end

  # Strings, so a failure prints ids rather than charlists.
  defp ids(images), do: Enum.map(images, &to_string(&1.id))

  defp gallery_image_ids(socket) do
    case Changeset.get_field(socket.assigns.form.source, :photos) do
      nil -> []
      gallery -> Enum.map(gallery.gallery_objects, &to_string(&1.image_id))
    end
  end

  defp gallery_form_socket(user) do
    entry = %ProjectUpdate1{photos: nil}

    %Phoenix.LiveView.Socket{}
    |> Component.assign(:form, to_form(Changeset.change(entry)))
    |> Component.assign(:entry, entry)
    |> Component.assign(:schema, ProjectUpdate1)
    |> Component.assign(:singular, "project")
    |> Component.assign(:current_user, user)
    |> Component.assign(:processing_images, [])
    |> Component.assign(:dirty_fields, [])
    |> Component.assign(:has_blocks?, false)
    |> Component.assign(:blocks_wanting_entry, %{})
    |> Component.assign(:live_preview_active?, false)
  end
end

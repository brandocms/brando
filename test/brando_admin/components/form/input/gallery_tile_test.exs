defmodule BrandoAdmin.Components.Form.Input.GalleryTileTest do
  # The gallery grid (contact sheet) shared by the gallery field and the gallery
  # block: tile states, the caption/alt popover, and where its edits are stored.
  use Brando.LiveCase, async: true

  import Phoenix.Component, only: [to_form: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Brando.Galleries.Gallery, as: GallerySchema
  alias Brando.Galleries.GalleryObject
  alias Brando.MigrationTest.ProjectUpdate1
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Input.Blocks.TipTapLinkDialog
  alias BrandoAdmin.Components.Form.Input.Gallery
  alias BrandoAdmin.Components.Form.Input.Gallery.ObjectConfig
  alias BrandoAdmin.Components.Form.Input.Gallery.Thumb
  alias BrandoAdmin.Components.Form.Input.Gallery.Tile
  alias Ecto.Changeset
  alias Phoenix.Component
  alias Phoenix.LiveView.Diff

  @myself %Phoenix.LiveComponent.CID{cid: 1}

  setup %{current_user: user} do
    image =
      Factory.insert(:image,
        creator: user,
        status: :processed,
        title: "Library <title> & co",
        alt: nil
      )

    video = Factory.insert(:upload_video, creator: user, title: "Film & co")

    {:ok, user: user, image: image, video: video}
  end

  describe "Tile" do
    test "renders the position, the icon states and the peeks" do
      html =
        render_component(&Tile.tile/1, %{
          id: "tile-0",
          number: 3,
          media_type: :image,
          thumb_url: "/thumb.jpg",
          caption: Tile.caption_state("<p><strong>Rich</strong><script>x</script></p>", "Library"),
          alt: Tile.alt_state(nil, nil),
          open_caption: nil,
          open_alt: nil
        })

      doc = Floki.parse_fragment!(html)

      assert doc |> Floki.find(".gallery-tile-number") |> Floki.text() == "3"
      assert [_] = Floki.find(doc, ".gallery-tile-icon.is-set[aria-label=Caption]")
      assert [_] = Floki.find(doc, ".gallery-tile-icon.is-missing")
      assert html =~ "<strong>Rich</strong>"
      refute html =~ "<script"
      refute html =~ "No caption"
      refute html =~ "media-type-badge"
    end

    test "an empty caption is faded and a video has no alt icon" do
      html =
        render_component(&Tile.tile/1, %{
          id: "tile-1",
          number: 1,
          media_type: :video,
          caption: Tile.caption_state(nil, nil),
          open_caption: nil
        })

      doc = Floki.parse_fragment!(html)
      assert [_] = Floki.find(doc, ".gallery-tile-icon.is-empty")
      assert length(Floki.find(doc, ".gallery-tile-icon")) == 1
      assert html =~ "gallery-tile-video"
    end

    test "the library title in a peek is escaped" do
      assert Tile.caption_state(nil, "A <x> & c") == %{set?: true, html: {:safe, "A &lt;x&gt; &amp; c"}}
    end

    test "the legend counts images without alt text" do
      html = render_component(&Tile.legend/1, %{images: 4, missing_alt: 3})
      assert html =~ "No alt text — 3 of 4 images"

      html = render_component(&Tile.legend/1, %{images: 2, missing_alt: 0})
      refute html =~ "No alt text"
    end

    test "the popover's inputs are not part of the form around it" do
      html =
        render_component(&Tile.text_editor/1, %{
          id: "ed",
          kind: :alt,
          filename: "a.jpg",
          value: "Old",
          placeholder: "Library alt",
          target: @myself,
          save_event: "save_object_text",
          close_event: "close_text_editor",
          params: %{index: 0, kind: :alt}
        })

      doc = Floki.parse_fragment!(html)
      [textarea] = Floki.find(doc, "textarea")
      assert Floki.attribute(textarea, "form") == ["ed-detached"]
      assert Floki.attribute(textarea, "name") == []
      assert html =~ "Alt text"
      assert html =~ "· a.jpg"
      assert html =~ "Saved for this gallery only. Empty uses the image library&#39;s text."

      html =
        render_component(&Tile.text_editor/1, %{
          id: "ed",
          kind: :caption,
          value: "<p>A</p>",
          target: @myself,
          save_event: "s",
          close_event: "c"
        })

      [hidden] = html |> Floki.parse_fragment!() |> Floki.find("input.tiptap-text")
      assert Floki.attribute(hidden, "form") == ["ed-detached"]
      assert html =~ ~s(data-tiptap-extensions="p|bold|italic|link")
    end
  end

  describe "gallery field" do
    test "opening a caption patches only its own tile and skips the other row's inputs", ctx do
      field = gallery_socket(ctx).assigns.field
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: @myself}}
      {:ok, socket} = Gallery.update(%{id: "photos", field: field, opts: []}, socket)

      {full, prints, components} =
        Diff.render(socket, Gallery.render(socket.assigns), Diff.new_fingerprints(), Diff.new_components())

      socket = %{socket | assigns: %{socket.assigns | __changed__: %{}}}
      {:noreply, socket} = Gallery.handle_event("open_text_editor", %{"index" => 0, "kind" => "caption"}, socket)
      {patch, _, _} = Diff.render(socket, Gallery.render(socket.assigns), prints, components)
      full = Jason.encode!(full)
      patch = Jason.encode!(patch)

      assert patch =~ "photos-tile-0-caption-editor"

      for marker <- ["photos-tile-1", "[gallery_objects][1][video_id]"] do
        assert full =~ marker
        refute patch =~ marker
      end
    end

    test "media lookup matches the first object by kind and id, ignoring blanks", ctx do
      image = %GalleryObject{image_id: ctx.image.id, image: ctx.image}
      video = %GalleryObject{video_id: ctx.image.id}
      copy = %{image | config: %{"alt" => "Another placement"}}
      index = Thumb.index([video, image, copy])
      id = to_string(ctx.image.id)
      row = fn image, video -> to_form(%{"image_id" => image, "video_id" => video}, as: "row") end

      assert Thumb.find(index, row.(id, "")) == image
      assert Thumb.find(index, row.("", id)) == video
      assert Thumb.find(index, row.(id, id)) == video
      assert Thumb.find(index, row.("", nil)) == nil
      assert Thumb.find(index, row.("pending", "")) == nil
    end

    test "nested rows keep their form positions and persistent ids while media arrives out of order", ctx do
      [image, video] = gallery_socket(ctx).assigns.gallery_objects

      rows = [
        Changeset.cast(%{video | id: 42}, %{"_persistent_id" => "7"}, []),
        Changeset.change(%GalleryObject{}),
        Changeset.cast(image, %{"_persistent_id" => "3"}, [])
      ]

      gallery = Changeset.put_assoc(Changeset.change(%GallerySchema{}), :gallery_objects, rows)

      form =
        %ProjectUpdate1{}
        |> Changeset.change()
        |> Changeset.put_assoc(:photos, gallery)
        |> to_form(as: "page[items][2]", id: "page_items_8")

      {:ok, socket} =
        Gallery.update(%{id: "photos", field: form[:photos], opts: [layout: :list]}, %Phoenix.LiveView.Socket{})

      assigns = Map.merge(socket.assigns, %{myself: @myself, gallery_objects: [image, video]})
      doc = render_component(&Gallery.render/1, assigns) |> Floki.parse_fragment!()

      [first, pending, last] = Floki.find(doc, "figure.gallery-object")
      assert Floki.attribute(first, "data-id") == [to_string(ctx.video.id)]
      assert Floki.text(first) =~ ctx.video.title
      assert Floki.find(pending, ".gallery-object-list-row") == []
      assert Floki.attribute(last, "data-index") == ["2"]
      assert Floki.attribute(last, "ul", "id") == ["page_items_8_photos_0_gallery_objects_3-menu"]

      prefix = "page[items][2][photos]"
      assert Floki.attribute(doc, "figure input[name='#{prefix}[sort_gallery_object_ids][]']", "value") == ~w(0 1 2)
      assert Floki.attribute(doc, "input[name='#{prefix}[gallery_objects][0][_persistent_id]']", "value") == ["7"]
      assert Floki.attribute(doc, "input[name='#{prefix}[gallery_objects][0][id]']", "value") == ["42"]
      assert Floki.attribute(doc, "input[name='#{prefix}[gallery_objects][0][config][autoplay]']", "value") == ["true"]

      assert Floki.attribute(doc, "#page_items_8_photos_0_gallery_objects_3_image_id", "name") ==
               ["#{prefix}[gallery_objects][2][image_id]"]
    end

    test "the grid renders the tile and the open popover for its object", ctx do
      object = %GalleryObject{image_id: ctx.image.id, image: ctx.image, config: %{"title" => "<p>Placed</p>"}}

      html =
        render_component(&Gallery.gallery_object/1, %{
          id: "project_photos",
          gallery_object: object,
          index: 0,
          preview_layout: :grid,
          editing: :caption,
          myself: @myself
        })

      doc = Floki.parse_fragment!(html)
      assert doc |> Floki.find(".gallery-tile-number") |> Floki.text() == "1"
      assert [_] = Floki.find(doc, ".gallery-text-editor--caption")
      assert [_] = Floki.find(doc, ".gallery-tile-icon.is-active")
      assert [_] = Floki.find(doc, "button.delete-object")
      assert [_] = Floki.find(doc, "button.edit-image-btn")
    end

    test "the list shows the placement caption as plain text and its alt text", ctx do
      object = %GalleryObject{
        image_id: ctx.image.id,
        image: ctx.image,
        config: %{"title" => "<p><strong>Placed</strong> caption</p>", "alt" => "Placed alt"}
      }

      html =
        render_component(&Gallery.gallery_object/1, %{
          id: "project_photos",
          gallery_object: object,
          index: 0,
          preview_layout: :list,
          row_id: "project_photos_0_gallery_objects_0",
          myself: @myself
        })

      assert html =~ ~s(class="gallery-object-list-title">Placed caption<)
      assert html =~ "Placed alt"
    end

    test "saving a caption writes rich text to the image's config title", ctx do
      socket = gallery_socket(ctx)

      {:noreply, socket} =
        Gallery.handle_event(
          "save_object_text",
          %{"index" => 0, "kind" => "caption", "value" => "<p><em>New</em> caption</p>"},
          socket
        )

      assert socket.assigns.text_editor == nil
      assert put_config(0) == %{"title" => "<p><em>New</em> caption</p>", "credits" => "Kept"}
    end

    test "saving alt text stores it plain; empty removes the override", ctx do
      socket = gallery_socket(ctx)

      {:noreply, socket} =
        Gallery.handle_event("save_object_text", %{"index" => 0, "kind" => "alt", "value" => "  A <b>  "}, socket)

      assert put_config(0) == %{"alt" => "A <b>", "credits" => "Kept"}

      {:noreply, _socket} =
        Gallery.handle_event("save_object_text", %{"index" => 0, "kind" => "caption", "value" => "<p></p>"}, socket)

      assert put_config(0) == %{"alt" => "A <b>", "credits" => "Kept"}
    end

    test "a video's caption is its config caption; it has no alt text", ctx do
      socket = gallery_socket(ctx)

      {:noreply, socket} =
        Gallery.handle_event("save_object_text", %{"index" => 1, "kind" => "caption", "value" => "<p>Tour</p>"}, socket)

      assert put_config(1) == %{"caption" => "<p>Tour</p>", "autoplay" => true}

      assert {:noreply, ^socket} = Gallery.handle_event("open_text_editor", %{"index" => 1, "kind" => "alt"}, socket)
    end

    test "the view switch is the admin's choice and does not touch the gallery", ctx do
      socket = Component.assign(gallery_socket(ctx), preview_layout: :list, text_editor: %{index: 0, kind: :alt})

      {:noreply, socket} = Gallery.handle_event("set_gallery_view", %{"view" => "grid"}, socket)
      assert socket.assigns.preview_layout == :grid
      assert socket.assigns.text_editor == nil

      {:noreply, ^socket} = Gallery.handle_event("set_gallery_view", %{"view" => "tiles"}, socket)
      refute_receive {:phoenix, :send_update, _}
    end
  end

  describe "gallery object configuration" do
    test "the video caption hint inherits the caption and leaves the title to the title field", ctx do
      for caption <- [nil, "A & B"] do
        ctx = %{ctx | video: %{ctx.video | caption: caption}}
        doc = render_component(ObjectConfig, config_assigns(ctx, 1)) |> Floki.parse_fragment!()

        assert Floki.attribute(doc, "input[name='config[title]']", "placeholder") == [ctx.video.title]

        assert doc |> Floki.find(".tiptap-inherited-value") |> Enum.map(&(&1 |> Floki.text() |> String.trim())) ==
                 List.wrap(caption)
      end
    end

    test "only video sends changes to the detached form's component", ctx do
      [image, video] =
        for index <- [0, 1] do
          doc = render_component(ObjectConfig, config_assigns(ctx, index)) |> Floki.parse_fragment!()
          [form] = Floki.find(doc, ~s|form[phx-hook="Brando.DetachedForm"][data-submit-event="save_config"]|)
          form
        end

      assert Floki.attribute(image, "phx-change") == []
      assert Floki.attribute(image, "phx-target") == []
      assert Floki.attribute(video, "phx-change") == ["change_config"]
      assert [target] = Floki.attribute(video, "phx-target")
      assert [^target] = Floki.attribute(video, ~s|[phx-hook="Brando.TipTap"]|, "phx-target")
    end

    test "the caption's link dialog uses the editor's content language", ctx do
      assigns = %{config_assigns(ctx, 1) | current_user: %{config: %{content_language: "no"}}}
      {:ok, socket} = ObjectConfig.update(assigns, %Phoenix.LiveView.Socket{})
      ObjectConfig.handle_event("tiptap_link_dialog", %{"request_id" => "link"}, socket)

      assert_receive {:phoenix, :send_update,
                      {{TipTapLinkDialog, "tiptap-link-dialog"}, %{language: "no", request_id: "link"}}}

      ObjectConfig.handle_event("tiptap_link_result", %{"request_id" => "link", "applied" => true}, socket)

      assert_receive {:phoenix, :send_update,
                      {{TipTapLinkDialog, "tiptap-link-dialog"}, %{event: :applied, applied: true}}}
    end

    test "an image ignores video events and stores its caption as rich text in title", ctx do
      {:ok, socket} = ObjectConfig.update(config_assigns(ctx, 0), %Phoenix.LiveView.Socket{})

      for {event, params} <- [
            {"change_config", %{"config" => %{"title" => "Other"}}},
            {"toggle_override", %{"field" => "loop", "default" => "false"}},
            {"reset_override_group", %{"fields" => "credits"}}
          ] do
        assert {:noreply, ^socket} = ObjectConfig.handle_event(event, params, socket)
      end

      params = %{"title" => ~s|<p onclick="x()"><em>A</em></p>|, "alt" => "Alt", "credits" => "", "loop" => "true"}
      assert save_config(socket, 0, params) == %{"title" => "<p><em>A</em></p>", "alt" => "Alt"}
      assert save_config(socket, 0, %{"title" => "<p></p>"}) == %{}
    end

    test "video toggles keep edits, distinguish false from inherited and reset individually", ctx do
      {:ok, socket} = ObjectConfig.update(config_assigns(ctx, 1), %Phoenix.LiveView.Socket{})
      edits = %{"title" => "<Title>", "caption" => ~s|<p onclick="x()">Film</p>|, "quality" => "mp4_720"}
      params = Map.put(edits, "autoplay", "true")
      {:noreply, socket} = ObjectConfig.handle_event("change_config", %{"config" => params}, socket)
      assert socket.assigns.form[:autoplay].value == true

      {:noreply, socket} =
        ObjectConfig.handle_event("toggle_override", %{"field" => "autoplay", "default" => "true"}, socket)

      assert socket.assigns.form[:autoplay].value == false
      assert Map.take(socket.assigns.form.source, Map.keys(edits)) == edits

      assert save_config(socket, 1, Map.merge(edits, %{"autoplay" => "false", "loop" => "true", "alt" => "Alt"})) ==
               %{
                 "title" => "<Title>",
                 "caption" => "<p>Film</p>",
                 "quality" => "mp4_720",
                 "autoplay" => false,
                 "loop" => true
               }

      {:noreply, socket} = ObjectConfig.handle_event("reset_override", %{"field" => "autoplay"}, socket)
      assert socket.assigns.form[:autoplay].value == nil
      assert save_config(socket, 1, %{"quality" => "", "caption" => "<p></p>"}) == %{}
    end
  end

  defp config_assigns(ctx, index) do
    {:noreply, socket} = Gallery.handle_event("open_config_modal", %{"index" => index}, gallery_socket(ctx))
    object = socket.assigns.config_modal

    %{
      id: "project_photos-#{object.type}-config-#{index}",
      object: object,
      gallery_id: "project_photos",
      current_user: ctx.user
    }
  end

  defp save_config(socket, index, params) do
    ObjectConfig.handle_event("save_config", %{"config" => params}, socket)

    assert_receive {:phoenix, :send_update,
                    {{Gallery, "project_photos"},
                     %{event: "update_object_config", gallery_object_index: ^index, config: config}}}

    config
  end

  defp gallery_socket(ctx) do
    gallery = %GallerySchema{
      config_target: "gallery:Brando.MigrationTest.ProjectUpdate1:photos",
      gallery_objects: [
        %GalleryObject{image_id: ctx.image.id, image: ctx.image, sequence: 0, config: %{"credits" => "Kept"}},
        %GalleryObject{video_id: ctx.video.id, video: ctx.video, sequence: 1, config: %{"autoplay" => true}}
      ]
    }

    form = to_form(Changeset.change(%ProjectUpdate1{photos: gallery}), as: "project")

    %Phoenix.LiveView.Socket{}
    |> Component.assign(:field, form[:photos])
    |> Component.assign(:path, [])
    |> Component.assign(:form_id, "project_form")
    |> Component.assign(:gallery_objects, gallery.gallery_objects)
    |> Component.assign(:text_editor, %{index: 0, kind: :caption})
  end

  defp put_config(index) do
    assert_receive {:phoenix, :send_update, {{Form, "project_form"}, %{action: :put_gallery, gallery: gallery}}}
    gallery.gallery_objects |> Enum.at(index) |> Map.get(:config)
  end
end

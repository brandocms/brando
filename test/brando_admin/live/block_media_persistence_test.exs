defmodule BrandoAdmin.BlockMediaPersistenceTest do
  # Media set in a new block, by an upload, a picker or a pasted map, must
  # reach the database: it used to show in the editor and be gone after the
  # save when another block was inserted or deleted, when another field of
  # the block changed, or it clobbered an unsaved edit in another block.
  # Each upload is delivered as the upload manager delivers it, to the target
  # the page's upload field names; the file chooser and the transport are the
  # browser's (block-media-fields.spec.js, block-image-editor.spec.js).
  use Brando.LiveCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.BlockMedia
  alias Brando.Content.Var
  alias Brando.EditSessionEditors
  alias Brando.ProposalFixtures, as: Fixtures

  setup %{current_user: user} do
    header =
      Fixtures.module!(user, "Styled Header", "{% ref refs.h1 %}",
        refs: [Fixtures.ref("h1", %{type: "header", data: %{text: "Header Text", level: 1}})]
      )

    picture =
      Fixtures.module!(user, "Single Image with Caption", "{% ref refs.image %}<figcaption>{{ caption }}</figcaption>",
        refs: [Fixtures.ref("image", %{type: "picture", data: %{}})],
        vars: [%{type: "string", key: "caption", label: "Caption", value: "Default caption"}]
      )

    page = Factory.insert(:page, creator: user, title: "Media page")
    {:ok, header: header, picture: picture, page: page}
  end

  describe "an uploaded picture" do
    test "in a new page survives an insert and a save, then an edit and a save", c do
      {view, uri} = open_create(c)
      picture = insert(view, c.picture)
      image = image!(c)
      BlockMedia.deliver(view, picture, "block_ref_picture", image)
      header = insert(view, c.header)

      save(view)
      page = Repo.get_by!(Brando.Pages.Page, uri: uri)
      assert ref_media(page, picture, :image_id) == image.id

      view = open(%{c | page: page})
      EditSessionEditors.type(view, header, "Edited after reload")
      save(view)

      assert ref_media(page, picture, :image_id) == image.id
      assert ref_media(page, header, :data).data.text == "Edited after reload"
    end

    test "survives deleting another block, and a save", c do
      view = open_empty(c)
      header = insert(view, c.header)
      EditSessionEditors.type(view, header, "Doomed header")
      picture = insert(view, c.picture)
      image = image!(c)
      BlockMedia.deliver(view, picture, "block_ref_picture", image)

      view |> element("#block-#{header}-dropdown button[phx-click=delete_block]") |> render_click()
      assert ref_field(view, picture, "image_id") == to_string(image.id)

      save(view)
      assert [%{block: %{uid: ^picture}}] = EditSessionEditors.rows(c.page)
      assert ref_media(c.page, picture, :image_id) == image.id
    end

    test "and a var edited in its block before and after both stay", c do
      view = open_empty(c)
      picture = insert(view, c.picture)
      EditSessionEditors.set(view, picture, var_path(0), "Pre-upload caption")
      image = image!(c)
      BlockMedia.deliver(view, picture, "block_ref_picture", image)
      assert var_value(view, picture, 0) == "Pre-upload caption"

      EditSessionEditors.set(view, picture, var_path(0), "Post-upload caption")
      assert ref_field(view, picture, "image_id") == to_string(image.id)

      save(view)
      assert ref_media(c.page, picture, :image_id) == image.id
      assert [%{value: "Post-upload caption"}] = saved_block(c.page, picture).vars
    end

    test "keeps unsaved text in another block", c do
      view = open_empty(c)
      header = insert(view, c.header)
      EditSessionEditors.type(view, header, "Unsaved sibling text")
      picture = insert(view, c.picture)
      image = image!(c)
      BlockMedia.deliver(view, picture, "block_ref_picture", image)
      assert EditSessionEditors.shown_text(view, header) == "Unsaved sibling text"

      save(view)
      assert ref_media(c.page, header, :data).data.text == "Unsaved sibling text"
      assert ref_media(c.page, picture, :image_id) == image.id
    end
  end

  describe "removing a picture just before collecting the page" do
    setup c do
      view = open_empty(c)
      uid = insert(view, c.picture)
      image = image!(c)
      BlockMedia.deliver(view, uid, "block_ref_picture", image)
      assert ref_field(view, uid, "image_id") == to_string(image.id)
      %{view: view, uid: uid}
    end

    test "save and close writes the removal", c do
      collected = reset_then_save(c.view, ".picture-block")
      assert [%{image_id: nil}] = collected.refs
      assert is_nil(ref_media(c.page, c.uid, :image_id))
    end

    test "the first preview omits the picture", c do
      reset_then(c.view, ".picture-block", "select_preview_target", %{"name" => "blocks"})
      assert_push_event(c.view, "b:live_preview", %{cache_key: key})
      on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)
      assert {:ok, html} = Brando.LivePreview.get_cache(key)
      assert html =~ "Default caption"
      refute html =~ "<img"
    end

    test "the shared snapshot omits the picture", c do
      key = open_preview(c.view)
      assert {:ok, original} = Brando.LivePreview.get_cache(key)
      assert original =~ "<img"
      reset_then(c.view, ".picture-block", "share_link")
      assert_push_event(c.view, "b:alert", %{type: "info"})
      html = Brando.Utils.binary_to_term(Repo.one!(Brando.Sites.Preview).html)
      assert html =~ "Default caption"
      refute html =~ "<img"
    end

    test "the stored revision omits the picture", c do
      Brando.endpoint().subscribe("user:#{c.current_user.id}")
      reset_then(c.view, ".picture-block", "store_revision")
      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: "Revision saved"}}
      assert {:ok, {_, {_, snapshot}}} = Brando.Revisions.get_last_revision(Brando.Pages.Page, c.page.id)
      assert [%{block: %{refs: [%{image_id: nil}]}}] = snapshot.entry_blocks
    end

    test "the review omits the picture", c do
      reset_then(c.view, ".picture-block", "review_entry")
      await_selector(c.view, "#page_form-impact")
      review = Brando.TransformerForms.form_assigns(c.view, "page_form").impact_review
      assert [%{block: %{refs: [%{image_id: nil}]}}] = review.entry.entry_blocks
    end
  end

  describe "media vars" do
    setup %{current_user: user} do
      module =
        Fixtures.module!(user, "Image and File Vars", "{{ notes }}",
          vars: [
            %{type: "image", key: "image", label: "Image"},
            %{type: "file", key: "file", label: "File"},
            %{type: "string", key: "notes", label: "Notes", value: ""}
          ]
        )

      {:ok, vars_module: module}
    end

    for kind <- ["image", "file"] do
      test "a picked #{kind} stays visible before the browser publishes the hidden input", c do
        view = open_empty(c)
        uid = insert(view, c.vars_module)
        kind = unquote(kind)
        asset = if kind == "image", do: image!(c), else: file!(c)
        field = var_field(kind)

        view |> with_target(cid_of(view, field)) |> render_click("select_#{kind}", %{"id" => to_string(asset.id)})
        settle(view)
        assert asset_id(view, uid, field) == to_string(asset.id)
      end
    end

    test "an image picked just before the first save is collected and written", c do
      {view, uri} = open_create(c)
      uid = insert(view, c.vars_module)
      image = image!(c)
      media = cid_of(view, var_field("image"))
      form = cid_of(view, "#page_form-el")
      status = &put_in(&1, ["page", "status"], "draft")
      params = view |> render() |> form_params("#page_form_form") |> status.() |> Plug.Conn.Query.encode()

      queue_events(view, fn push ->
        push.(media, "click", "select_image", %{"id" => to_string(image.id)})
        push.(form, "hook", "save_form", %{"form" => params})
      end)

      assert_push_event(view, "b:submit", %{token: token})
      [row] = Brando.TransformerForms.form_assigns(view, "page_form").block_changesets.blocks
      push_save(view, "page_form", %{"token" => token}, status)
      assert_redirect(view)
      page = Repo.get_by!(Brando.Pages.Page, uri: uri)
      assert Enum.find(saved_block(page, uid).vars, &(&1.key == "image")).image_id == image.id
      collected = Ecto.Changeset.apply_changes(row).block
      assert Enum.find(collected.vars, &(&1.key == "image")).image_id == image.id
    end

    test "variables that share a key in their module keep their own picks through a stale sibling edit", c do
      {view, uri} = open_create(c)

      module =
        Fixtures.module!(c.current_user, "Repeated key", "{{ notes }}",
          vars: [
            %{type: "image", key: "first", label: "First"},
            %{type: "image", key: "second", label: "Second"},
            %{type: "file", key: "document", label: "Download"},
            %{type: "string", key: "notes", label: "Notes", value: ""}
          ]
        )

      # No save stores a module with two of one key now
      Repo.update_all(from(v in Var, where: v.module_id == ^module.id and v.key != "notes"), set: [key: "photo"])
      uid = insert(view, module)
      before = form_params(render(view), "#entry_block_form-#{uid}")
      [first, second] = for _ <- 1..2, do: image!(c)
      file = file!(c)
      page = view |> render() |> Floki.parse_document!()
      [a, b, download] = Enum.flat_map(~w(photo__3 photo__2 photo), &Floki.attribute(page, var_field(&1), "id"))

      for {id, event, asset} <- [{a, "select_image", first}, {b, "select_image", second}, {download, "select_file", file}] do
        view |> with_target(cid_of(view, "#" <> id)) |> render_click(event, %{"id" => to_string(asset.id)})
        settle(view)
      end

      assert asset_id(view, uid, "#" <> a) == to_string(first.id)
      assert asset_id(view, uid, "#" <> b) == to_string(second.id)
      assert asset_id(view, uid, "#" <> download) == to_string(file.id)
      edit_notes(view, uid, before, 3)
      save(view)

      page = Repo.get_by!(Brando.Pages.Page, uri: uri)
      [left, right, document, notes] = saved_block(page, uid).vars
      assert {left.image_id, right.image_id, document.file_id, notes.value} == {first.id, second.id, file.id, "Edited"}
    end

    test "a sibling edit sent before the picks reach a new block's hidden inputs keeps each asset", c do
      {view, uri} = open_create(c)

      module =
        Fixtures.module!(c.current_user, "Media choices", "{{ notes }}",
          vars: [
            %{type: "image", key: "first", label: "First"},
            %{type: "image", key: "second", label: "Second"},
            %{type: "file", key: "document", label: "Document"},
            %{type: "video", key: "clip", label: "Clip"},
            %{type: "gallery", key: "album", label: "Album"},
            %{type: "string", key: "notes", label: "Notes", value: ""}
          ]
        )

      uid = insert(view, module)
      before = form_params(render(view), "#entry_block_form-#{uid}")
      [first, second] = for _ <- 1..2, do: image!(c)
      file = file!(c)
      video = Factory.insert(:video, title: "Test Video", config_target: "default")

      for {key, asset} <- [{"first", first}, {"second", second}, {"document", file}, {"clip", video}] do
        BlockMedia.deliver(view, uid, var_field(key), asset)
        assert asset_id(view, uid, var_field(key)) == to_string(asset.id)
      end

      BlockMedia.deliver(view, uid, ~s([data-kind="block_var_gallery"]), first)
      # Galleries go through a delivery queue. Post the original, stale form
      # only once the gallery choice has actually reached the variable.
      await_selector(view, ~s|[data-kind="block_var_gallery"] input[name$="[gallery_id]"]:not([value=""])|)
      edit_notes(view, uid, before, 5)
      save(view)

      page = Repo.get_by!(Brando.Pages.Page, uri: uri)
      vars = Map.new(saved_block(page, uid).vars, &{&1.key, &1})
      assert vars["notes"].value == "Edited"
      assert vars["first"].image_id == first.id
      assert vars["second"].image_id == second.id
      assert vars["document"].file_id == file.id
      assert vars["clip"].video_id == video.id
      assert saved_gallery(vars["album"].gallery_id) == [first.id]
    end

    test "a saved block keeps a replacement and a removal across a stale sibling validation", c do
      view = open_empty(c)
      uid = insert(view, c.vars_module)
      BlockMedia.deliver(view, uid, var_field("image"), image!(c))
      BlockMedia.deliver(view, uid, var_field("file"), file!(c))
      save(view)

      view = open(c)
      before = form_params(render(view), "#entry_block_form-#{uid}")
      replacement = image!(c)
      BlockMedia.deliver(view, uid, var_field("image"), replacement)
      view |> with_target(cid_of(view, var_field("file"))) |> render_click("reset_file", %{})
      settle(view)
      edit_notes(view, uid, before, 2)
      save(view)
      vars = Map.new(saved_block(c.page, uid).vars, &{&1.key, &1})
      assert vars["notes"].value == "Edited"
      assert vars["image"].image_id == replacement.id
      assert is_nil(vars["file"].file_id)
    end

    test "a replacement automatically published after removal stays removed", c do
      view = open_empty(c)
      uid = insert(view, c.vars_module)
      BlockMedia.deliver(view, uid, var_field("image"), image!(c))
      save(view)

      view = open(c)
      replacement = image!(c)
      BlockMedia.deliver(view, uid, var_field("image"), replacement)
      selector = "#entry_block_form-#{uid}"
      target = ~w(entry_block block vars 0 image_id)
      before = form_params(render(view), selector)
      assert get_in(before, target) == to_string(replacement.id)
      view |> with_target(cid_of(view, var_field("image"))) |> render_click("reset_image", %{})
      settle(view)

      params = Map.merge(before, %{"_target" => target, "_publish_input" => "true"})
      view |> element(selector) |> render_change(params)
      save(view)
      assert is_nil(Enum.find(saved_block(c.page, uid).vars, &(&1.key == "image")).image_id)
    end

    test "a media input can restore its earlier value without changing a sibling block", c do
      view = open_empty(c)
      first = insert(view, c.vars_module)
      second = insert(view, c.vars_module)
      original = image!(c)
      replacement = image!(c)
      BlockMedia.deliver(view, first, var_field("image"), original)
      BlockMedia.deliver(view, first, var_field("image"), replacement)
      BlockMedia.deliver(view, second, var_field("image"), replacement)
      assert asset_id(view, first, var_field("image")) == to_string(replacement.id)

      EditSessionEditors.set(view, first, ["entry_block", "block", "vars", "0", "image_id"], to_string(original.id))
      save(view)
      image_id = fn uid -> Enum.find(saved_block(c.page, uid).vars, &(&1.key == "image")).image_id end
      assert image_id.(first) == original.id
      assert image_id.(second) == replacement.id
    end

    test "removing another editor's new image from an unsaved block saves the removal", c do
      a = open_empty(c)
      uid = insert(a, c.vars_module)
      other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      b = open(%{c | conn: log_in_user(Phoenix.ConnTest.build_conn(), other)})
      image = image!(c)
      field = var_field("image")
      a |> with_target(cid_of(a, field)) |> render_click("select_image", %{"id" => to_string(image.id)})
      EditSessionEditors.await(fn -> asset_id(b, uid, field) == to_string(image.id) end)

      collected = reset_then_save(b, field)
      assert is_nil(Enum.find(collected.vars, &(&1.key == "image")).image_id)
      assert is_nil(Enum.find(saved_block(c.page, uid).vars, &(&1.key == "image")).image_id)
    end

    test "a save queued with a reset collects the cleared image var", c do
      view = open_empty(c)
      uid = insert(view, c.vars_module)
      image = image!(c)
      BlockMedia.deliver(view, uid, var_field("image"), image)
      assert asset_id(view, uid, var_field("image")) == to_string(image.id)
      EditSessionEditors.set(view, uid, var_path(2), "Saved")
      save(view)
      assert Enum.find(saved_block(c.page, uid).vars, &(&1.key == "image")).image_id == image.id

      collected = reset_then_save(open(c), var_field("image"))
      assert is_nil(Enum.find(collected.vars, &(&1.key == "image")).image_id)
      assert is_nil(Enum.find(saved_block(c.page, uid).vars, &(&1.key == "image")).image_id)
    end

    test "an image and a file, uploaded in a new page, survive an edit of another var and a save", c do
      {view, uri} = open_create(c)
      uid = insert(view, c.vars_module)
      image = image!(c)
      file = file!(c)

      BlockMedia.deliver(view, uid, var_field("image"), image)
      BlockMedia.deliver(view, uid, var_field("file"), file)
      assert asset_id(view, uid, var_field("image")) == to_string(image.id)
      assert asset_id(view, uid, var_field("file")) == to_string(file.id)

      EditSessionEditors.set(view, uid, var_path(2), "Intra-block var edit")
      assert asset_id(view, uid, var_field("image")) == to_string(image.id)
      assert asset_id(view, uid, var_field("file")) == to_string(file.id)

      # Each var's settings carry the uploaded asset
      assert asset_id(view, uid, ~s([id$="-image-config"] .media-field)) == to_string(image.id)
      assert asset_id(view, uid, ~s([id$="-file-config"] .media-field)) == to_string(file.id)

      save(view)
      page = Repo.get_by!(Brando.Pages.Page, uri: uri)

      assert %{"image" => {image_id, nil}, "file" => {nil, file_id}, "notes" => {nil, nil}} =
               Map.new(saved_block(page, uid).vars, &{&1.key, {&1.image_id, &1.file_id}})

      assert {image_id, file_id} == {image.id, file.id}
      assert Enum.find(saved_block(page, uid).vars, &(&1.key == "notes")).value == "Intra-block var edit"
    end

    for {type, browse} <- [{"image", "set_target"}, {"file", "set_file_target"}] do
      test "a removed #{type} leaves a field to upload or select another", c do
        view = open_empty(c)
        uid = insert(view, c.vars_module)
        asset = if unquote(type) == "image", do: image!(c), else: file!(c)
        field = var_field(unquote(type))

        BlockMedia.deliver(view, uid, field, asset)
        assert asset_id(view, uid, field) == to_string(asset.id)

        view
        |> element(~s(#block-#{uid} [id$="-#{unquote(type)}-config"] [phx-click*="reset_#{unquote(type)}"]))
        |> render_click()

        assert asset_id(view, uid, field) == nil
        menu = "#block-#{uid} #{field} .media-field-menu"
        assert has_element?(view, "#{menu} .upload-trigger")

        assert has_element?(view, ~s(#{menu} [phx-click*="#{unquote(browse)}"]))

        refute has_element?(view, "#{menu} .menu-item--danger")

        save(view)
        assert %{image_id: nil, file_id: nil} = Enum.find(saved_block(c.page, uid).vars, &(&1.key == unquote(type)))
      end
    end
  end

  test "a video picked from the picker survives an insert and a save", c do
    module =
      Fixtures.module!(c.current_user, "Video Player", "{% ref refs.video %}",
        refs: [Fixtures.ref("video", %{type: "video", data: %{}})]
      )

    video = Factory.insert(:video, title: "Test Video", config_target: "default")
    view = open_empty(c)
    uid = insert(view, module)

    view |> element(~s(#block-#{uid} [phx-click*="open_video_picker"])) |> render_click()
    view |> element(~s(#video-picker .video-picker__video[data-id="#{video.id}"])) |> render_click()
    assert asset_id(view, uid, ".video-block .media-field--block") == to_string(video.id)

    insert(view, c.header)
    save(view)
    assert ref_media(c.page, uid, :video_id) == video.id
  end

  # The address the MapURLParser hook parses from pasted embed code
  test "a map's embed address survives an insert and a save", c do
    module =
      Fixtures.module!(c.current_user, "Map Embed", "{% ref refs.map %}",
        refs: [Fixtures.ref("map", %{type: "map", data: %{}})]
      )

    url = "https://www.google.com/maps/embed?pb=!1m18!1m12!1m3!1d2000"
    view = open_empty(c)
    uid = insert(view, module)

    view |> element(~s(#block-#{uid} .map-block [phx-click="open_block_config"])) |> render_click()

    [cid] =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.attribute(~s(#block-#{uid} [phx-hook="Brando.MapURLParser"]), "data-target")

    view |> with_target(String.to_integer(cid)) |> render_hook("url", %{"source" => "gmaps", "embedUrl" => url})
    assert has_element?(view, ~s(#block-#{uid} .map-block iframe[src="#{url}"]))

    insert(view, c.header)
    save(view)
    assert ref_media(c.page, uid, :data).data.embed_url == url
  end

  describe "a gallery" do
    setup %{current_user: user} do
      {:ok,
       gallery_module:
         Fixtures.module!(user, "Gallery with Controls", "{% ref refs.gallery %}",
           refs: [Fixtures.ref("gallery", %{type: "gallery", data: %{}})]
         )}
    end

    test "with an image removed and another uploaded saves both", c do
      view = open_empty(c)
      uid = insert(view, c.gallery_module)
      [first, second, third] = for _ <- 1..3, do: image!(c)

      BlockMedia.deliver(view, uid, "block_ref_gallery", first)
      BlockMedia.deliver(view, uid, "block_ref_gallery", second)
      await(fn -> gallery_images(view, uid) == [first.id, second.id] end)

      BlockMedia.click_drop(view, uid, "#block-#{uid} .gallery-object:first-of-type .delete-x")
      assert gallery_images(view, uid) == [second.id]

      BlockMedia.deliver(view, uid, "block_ref_gallery", third)
      await(fn -> gallery_images(view, uid) == [second.id, third.id] end)

      save(view)
      %{gallery_id: gallery_id} = saved_block(c.page, uid).refs |> hd()
      assert saved_gallery(gallery_id) == [second.id, third.id]
    end

    test "loses an image deselected in the picker", c do
      view = open_empty(c)
      uid = insert(view, c.gallery_module)
      image = image!(c)
      BlockMedia.deliver(view, uid, "block_ref_gallery", image)
      await(fn -> gallery_images(view, uid) == [image.id] end)

      view |> element(~s(#block-#{uid} button[phx-click*="set_target"])) |> render_click()
      view |> element(~s(#image-picker .folder-row[data-drop-folder])) |> render_click()
      view |> element(~s(#image-picker .image-picker__image.selected[data-id="#{image.id}"])) |> render_click()

      # The selection the picker marks its images by; the mark going in the open
      # picker is block-image-editor.spec.js's
      assert_push_event(view, "image_picker_selection_changed", %{selected_ids: []})
      assert gallery_images(view, uid) == []
    end
  end

  # A module can offer a type and say nothing of how it starts out
  describe "a slot for media whose module has no template for the type picked:" do
    for type <- ~w(picture video gallery svg file) do
      @tag type: type
      test type, %{current_user: user, type: type} = c do
        slot = Fixtures.ref("slot", %{type: "media", data: %{available_blocks: [type]}})
        module = Fixtures.module!(user, "Slot", "{% ref refs.slot %}", refs: [slot])
        view = open_empty(c)
        uid = insert(view, module)
        view |> element("#block-#{uid} [phx-click*='select_block']") |> render_click()
        settle(view)
        refute has_element?(view, "#block-#{uid} .media-block")
        assert %{data: %{type: ^type}} = save_slot(view, c, uid)
        assert open(c) |> has_element?("#block-#{uid}")
      end
    end

    test "a gallery takes an image", %{current_user: user} = c do
      slot = Fixtures.ref("slot", %{type: "media", data: %{available_blocks: ["gallery"]}})
      view = open_empty(c)
      uid = insert(view, Fixtures.module!(user, "Slot", "{% ref refs.slot %}", refs: [slot]))
      view |> element("#block-#{uid} [phx-click*='select_block']") |> render_click()
      image = image!(c)
      BlockMedia.deliver(view, uid, "block_ref_gallery", image)
      await(fn -> gallery_images(view, uid) == [image.id] end)
      assert %{gallery_id: gallery_id} = save_slot(view, c, uid)
      assert saved_gallery(gallery_id) == [image.id]
    end

    defp save_slot(view, c, uid) do
      save(view)
      hd(saved_block(c.page, uid).refs)
    end
  end

  defp reset_then(view, field, action, params \\ %{}) do
    media = cid_of(view, field)
    form = cid_of(view, "#page_form-el")

    queue_events(view, fn push ->
      push.(media, "click", "reset_image", %{})
      push.(form, "hook", action, params)
    end)
  end

  defp reset_then_save(view, field) do
    params = view |> render() |> form_params("#page_form_form") |> Plug.Conn.Query.encode()
    reset_then(view, field, "save_form", %{"form" => params})
    assert_push_event(view, "b:submit", %{token: token})
    [row] = Brando.TransformerForms.form_assigns(view, "page_form").block_changesets.blocks
    push_save(view, "page_form", %{"token" => token})
    assert_redirect(view)
    Ecto.Changeset.apply_changes(row).block
  end

  defp image!(c), do: Factory.insert(:image, creator_id: c.current_user.id, status: :processed)

  defp file!(c),
    do:
      Repo.insert!(%Brando.Files.File{
        filename: "test.pdf",
        filesize: 1,
        config_target: "default",
        creator_id: c.current_user.id
      })

  defp open(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # The create form with the title and URI typed: the page and its block rows
  # are written by the first save
  defp open_create(c) do
    uri = "media-#{System.unique_integer([:positive])}"
    {view, _html} = live_form(c.conn, "/admin/pages/create")
    view |> form("#page_form_form", %{"page" => %{"title" => "New media page", "uri" => uri}}) |> render_change()
    await_selector(view, "[data-testid=all-modules]")
    {view, uri}
  end

  defp open_empty(c) do
    {view, _html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    await_selector(view, "[data-testid=all-modules]")
    view
  end

  # From "All modules" on the empty page, or the "+" under the last block;
  # returns the new block's uid
  defp insert(view, module) do
    before = roots(view)

    if before == [],
      do: view |> element("[data-testid=all-modules]") |> render_click(),
      else: view |> element(".blocks-content > .block-plus-wrapper .block-plus") |> render_click()

    view |> element(~s(button[phx-click*="insert_module"][phx-value-module-id$="#{module.id}"])) |> render_click()
    settle(view)
    [uid] = roots(view) -- before
    uid
  end

  defp roots(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.attribute("form[id^=entry_block_form-]", "id")
    |> Enum.map(&String.replace_prefix(&1, "entry_block_form-", ""))
  end

  defp var_field(key), do: ~s(.media-field--line[data-kind="block_var"][data-var-key="#{key}"])

  defp asset_id(view, uid, field) do
    case view |> render() |> Floki.parse_document!() |> Floki.attribute("#block-#{uid} #{field}", "data-asset-id") do
      [id | _] -> id
      [] -> nil
    end
  end

  defp gallery_images(view, uid) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#block-#{uid} .gallery-object")
    |> Enum.flat_map(&Floki.attribute(&1, "input[name$='[image_id]']", "value"))
    |> Enum.map(&String.to_integer/1)
  end

  defp saved_gallery(gallery_id) do
    import Ecto.Query, only: [from: 2]

    Repo.all(
      from(o in Brando.Galleries.GalleryObject,
        where: o.gallery_id == ^gallery_id,
        order_by: [asc: o.sequence, asc: o.id],
        select: o.image_id
      )
    )
  end

  defp var_path(n), do: ["entry_block", "block", "vars", "#{n}", "value"]

  defp edit_notes(view, uid, before, n) do
    path = var_path(n)
    params = before |> put_in(path, "Edited") |> Map.put("_target", path)
    view |> element("#entry_block_form-#{uid}") |> render_change(params)
  end

  defp var_value(view, uid, n), do: view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(var_path(n))

  defp ref_field(view, uid, field),
    do:
      view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(["entry_block", "block", "refs", "0", field])

  defp saved_block(page, uid) do
    page |> EditSessionEditors.rows() |> Enum.find_value(&(&1.block.uid == uid && &1.block))
  end

  defp ref_media(page, uid, key), do: page |> saved_block(uid) |> Map.fetch!(:refs) |> hd() |> Map.fetch!(key)

  defp await(fun, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 20)) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
    assert_redirect(view)
  end
end

defmodule BrandoAdmin.BlockMediaPersistenceTest do
  # Media set in a new block, by an upload, a picker or a pasted map, must
  # reach the database: it used to show in the editor and be gone after the
  # save when another block was inserted or deleted, when another field of
  # the block changed, or it clobbered an unsaved edit in another block.
  # Each upload is delivered as the upload manager delivers it, to the target
  # the page's upload field names; the file chooser and the transport are the
  # browser's (block-media-fields.spec.js, block-image-editor.spec.js).
  use Brando.LiveCase, async: true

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
    test "survives an insert and a save, then an edit and a save", c do
      view = open_empty(c)
      picture = insert(view, c.picture)
      image = image!(c)
      deliver(view, picture, "block_ref_picture", image)
      header = insert(view, c.header)

      save(view)
      assert ref_media(c.page, picture, :image_id) == image.id

      view = open(c)
      EditSessionEditors.type(view, header, "Edited after reload")
      save(view)

      assert ref_media(c.page, picture, :image_id) == image.id
      assert ref_media(c.page, header, :data).data.text == "Edited after reload"
    end

    test "survives deleting another block, and a save", c do
      view = open_empty(c)
      header = insert(view, c.header)
      EditSessionEditors.type(view, header, "Doomed header")
      picture = insert(view, c.picture)
      image = image!(c)
      deliver(view, picture, "block_ref_picture", image)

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
      deliver(view, picture, "block_ref_picture", image)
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
      deliver(view, picture, "block_ref_picture", image)
      assert EditSessionEditors.shown_text(view, header) == "Unsaved sibling text"

      save(view)
      assert ref_media(c.page, header, :data).data.text == "Unsaved sibling text"
      assert ref_media(c.page, picture, :image_id) == image.id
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

    test "an image and a file, uploaded, survive an edit of another var and a save", c do
      view = open_empty(c)
      uid = insert(view, c.vars_module)
      image = image!(c)
      file = file!(c)

      deliver(view, uid, var_field("image"), image)
      deliver(view, uid, var_field("file"), file)
      assert asset_id(view, uid, var_field("image")) == to_string(image.id)
      assert asset_id(view, uid, var_field("file")) == to_string(file.id)

      EditSessionEditors.set(view, uid, var_path(2), "Intra-block var edit")
      assert asset_id(view, uid, var_field("image")) == to_string(image.id)
      assert asset_id(view, uid, var_field("file")) == to_string(file.id)

      # Each var's settings carry the uploaded asset
      assert asset_id(view, uid, ~s([id$="-image-config"] .media-field)) == to_string(image.id)
      assert asset_id(view, uid, ~s([id$="-file-config"] .media-field)) == to_string(file.id)

      save(view)

      assert %{"image" => {image_id, nil}, "file" => {nil, file_id}, "notes" => {nil, nil}} =
               Map.new(saved_block(c.page, uid).vars, &{&1.key, {&1.image_id, &1.file_id}})

      assert {image_id, file_id} == {image.id, file.id}
      assert Enum.find(saved_block(c.page, uid).vars, &(&1.key == "notes")).value == "Intra-block var edit"
    end

    for {type, browse} <- [{"image", "set_target"}, {"file", "set_file_target"}] do
      test "a removed #{type} leaves a field to upload or select another", c do
        view = open_empty(c)
        uid = insert(view, c.vars_module)
        asset = if unquote(type) == "image", do: image!(c), else: file!(c)
        field = var_field(unquote(type))

        deliver(view, uid, field, asset)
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

      deliver(view, uid, "block_ref_gallery", first)
      deliver(view, uid, "block_ref_gallery", second)
      await(fn -> gallery_images(view, uid) == [first.id, second.id] end)

      click_drop(view, uid, "#block-#{uid} .gallery-object:first-of-type .delete-x")
      assert gallery_images(view, uid) == [second.id]

      deliver(view, uid, "block_ref_gallery", third)
      await(fn -> gallery_images(view, uid) == [second.id, third.id] end)

      save(view)
      %{gallery_id: gallery_id} = saved_block(c.page, uid).refs |> hd()
      assert saved_gallery(gallery_id) == [second.id, third.id]
    end

    test "loses an image deselected in the picker", c do
      view = open_empty(c)
      uid = insert(view, c.gallery_module)
      image = image!(c)
      deliver(view, uid, "block_ref_gallery", image)
      await(fn -> gallery_images(view, uid) == [image.id] end)

      view |> element(~s(#block-#{uid} button[phx-click*="set_target"])) |> render_click()
      view |> element(~s(#image-picker .folder-row[data-drop-folder])) |> render_click()
      view |> element(~s(#image-picker .image-picker__image.selected[data-id="#{image.id}"])) |> render_click()

      # The selection the picker marks its images by
      assert_push_event(view, "image_picker_selection_changed", %{selected_ids: []})
      assert gallery_images(view, uid) == []
    end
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

  # An upload delivered to the target the block's upload field names: a ref
  # kind, or a var's field
  defp deliver(view, uid, "block_" <> _ = kind, asset), do: deliver(view, uid, ~s([data-kind="#{kind}"]), asset)

  defp deliver(view, uid, field, asset) do
    [{_, attrs, _} | _] = view |> render() |> Floki.parse_document!() |> Floki.find("#block-#{uid} #{field}")
    attrs = Map.new(attrs)

    target = %{
      "kind" => attrs["data-kind"],
      "component_id" => attrs["data-component-id"],
      "var_key" => attrs["data-var-key"],
      "asset_type" => attrs["data-asset-type"],
      "path" => Jason.decode!(attrs["data-path"] || "[]"),
      "row_key" => nil
    }

    send(view.pid, {:asset_ready, target, asset})
    settle(view)
  end

  # A button whose `JS.dispatch("change")` posts its block's form with its
  # own name and value added
  defp click_drop(view, uid, button) do
    selector = "#entry_block_form-#{uid}"
    html = render(view)
    [{_, attrs, _}] = html |> Floki.parse_document!() |> Floki.find(button)
    attrs = Map.new(attrs)
    name = String.trim_trailing(attrs["name"], "[]")
    path = name |> Plug.Conn.Query.decode() |> key_path()

    params =
      html
      |> form_params(selector)
      |> update_in(path, &(List.wrap(&1) ++ [attrs["value"]]))
      |> Map.put("_target", path)

    view |> element(selector) |> render_change(params)
    settle(view)
  end

  defp key_path(map) when is_map(map) and map_size(map) == 1,
    do: map |> Enum.at(0) |> then(fn {k, v} -> [k | key_path(v)] end)

  defp key_path(_), do: []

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

  defp var_value(view, uid, n), do: view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(var_path(n))

  defp ref_field(view, uid, field),
    do:
      view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(["entry_block", "block", "refs", "0", field])

  defp saved_block(page, uid) do
    page |> EditSessionEditors.rows() |> Enum.find_value(&(&1.block.uid == uid && &1.block))
  end

  defp ref_media(page, uid, key), do: page |> saved_block(uid) |> Map.fetch!(:refs) |> hd() |> Map.fetch!(key)

  defp await(fun, tries \\ 50) do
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
    assert_redirect(view, 3_000)
  end
end

defmodule BrandoAdmin.GalleryPlacementsTest do
  # What several editors do to the pictures of one gallery, and what each of
  # them, an editor who opens the entry afterwards, the preview and the stored
  # entry have in the end: a gallery field on an entry, in a row and on a
  # transformer's card, and the gallery's own form. A picture goes by its own
  # key, so the same image can be in a gallery twice.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1, in_order: 2]
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2]

  alias Brando.EditSession
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Images.Image
  alias Brando.RowsTest.Tour
  alias Brando.RowsTest.TourStop
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias BrandoAdmin.Components.ImagePicker

  @form "#article_form_form"
  @photos "#article_photos-gallery-upload-trigger"
  @variants for shared <- [true, false], mode <- [:legacy, :groups], do: [shared: shared, mode: mode]
  @rights [
    {:publish, Article},
    {:read, Image} | for(schema <- [Article, Tour], action <- [:read, :update], do: {action, schema})
  ]

  setup c do
    put_test_env(:collaborative_text, Map.get(c, :shared, false))

    users =
      if c[:mode] == :groups do
        put_test_env(:authorization_mode, :groups)
        rights = for {action, schema} <- @rights, do: Brando.Authorization.Catalog.get(action, schema).key
        for _ <- 1..3, do: Users.insert_user(permissions: ["brando.admin.access" | rights])
      else
        for _ <- 1..3, do: Users.insert_user(role: :superuser)
      end

    images = for name <- ~w(quay ferry reef), do: image(hd(users), "images/#{name}.jpg")
    [quay, ferry, _] = images
    [a, b, third] = Enum.map(users, &log_in_user(Phoenix.ConnTest.build_conn(), &1))

    # Quay twice, ferry between
    pictures = if c[:empty], do: nil, else: [{quay, "First"}, {ferry, "Second"}, {quay, "Last"}]
    article = article(hd(users), pictures && gallery(hd(users), pictures))
    %{entry: article, images: images, conns: %{a: a, b: b, third: third}, users: users}
  end

  defp image(user, path, attrs \\ []),
    do: Factory.insert(:image, [creator: user, status: :processed, path: path] ++ attrs)

  defp gallery(user, pictures) do
    objects =
      for {{image, alt}, n} <- Enum.with_index(pictures),
          do: %GalleryObject{image_id: image.id, creator_id: user.id, sequence: n, config: %{"alt" => alt}}

    Repo.insert!(%Gallery{config_target: "gallery:Brando.SyncTest.Article:photos", gallery_objects: objects})
  end

  defp article(user, gallery) do
    number = System.unique_integer([:positive])
    params = %{title: "Harbour", slug: "harbour-#{number}", language: "en", status: "published"}
    {:ok, article} = Brando.SyncTest.create_article(params, :system, creator: user)
    Repo.update!(Ecto.Changeset.change(article, photos_id: gallery && gallery.id))
  end

  ## The browser

  defp open(conn, entry, form \\ "media") do
    {view, _} = live_form(conn, "/admin/articles/update/#{entry.id}/#{form}", "article_form")
    view
  end

  defp editors(c), do: {open(c.conns.a, c.entry), open(c.conns.b, c.entry)}

  # Each picture by its image's id and the alt text it has here
  defp pictures(view, path \\ ~w(article photos), form \\ @form) do
    for picture <- posted(view, path, form),
        do: {String.to_integer(picture["image_id"]), get_in(picture, ~w(config alt))}
  end

  defp posted(view, path \\ ~w(article photos), form \\ @form) do
    case view |> render() |> form_params(form) |> get_in(path ++ ["gallery_objects"]) do
      %{} = rows -> rows |> Enum.sort_by(&String.to_integer(elem(&1, 0))) |> Enum.map(&elem(&1, 1))
      _ -> []
    end
  end

  defp keys(view, trigger \\ @photos),
    do: view |> render() |> Floki.parse_document!() |> Floki.find("#{trigger} figure") |> Floki.attribute("data-key")

  defp hook(view, event, params, trigger \\ @photos) do
    view |> with_target(cid_of(view, trigger)) |> render_hook(event, params)
    settle(view)
  end

  defp alt(view, key, text, trigger \\ @photos),
    do: hook(view, "save_object_text", %{"key" => key, "kind" => "alt", "value" => text}, trigger)

  defp caption(view, key, text),
    do: hook(view, "save_object_text", %{"key" => key, "kind" => "caption", "value" => text})

  defp move(view, keys, trigger \\ @photos), do: hook(view, "reposition", %{"order" => keys}, trigger)
  defp pick(view, image, trigger \\ @photos), do: hook(view, "select_image", %{"id" => image.id}, trigger)

  defp remove(view, key, trigger \\ @photos) do
    view |> element(~s(#{trigger} figure[data-key="#{key}"] .delete-object)) |> render_click()
    settle(view)
  end

  # What the upload manager sends when a file is stored
  defp deliver(view, ref, image, target \\ %{}) do
    target = Map.merge(%{"kind" => "entry_field_gallery", "field" => "photos", "path" => [], "upload_ref" => ref}, target)
    send(view.pid, {:asset_ready, target, image})
  end

  defp form(view), do: with_target(view, cid_of(view, "#article_form-el"))

  defp save(view) do
    view |> form() |> render_hook("save_redirect_target", %{})
    view |> element(@form) |> render_submit()
    # The blocks are collected first
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element(@form) |> render_submit()
    settle(view)
  end

  ## What there is in the end

  defp stored(%schema{id: id}), do: schema |> Repo.get!(id) |> Map.fetch!(:photos_id) |> objects()

  defp objects(nil), do: []
  defp objects(id), do: Repo.all(from(o in GalleryObject, where: o.gallery_id == ^id, order_by: [o.sequence, o.id]))

  defp stored_pictures(entry), do: Enum.map(stored(entry), &{&1.image_id, &1.config["alt"]})

  # Both editors, one who opens the entry now, the stored entry once it is
  # saved, and one who opens it after that
  defp ends_with(c, views, expected, saver \\ nil) do
    third = open(c.conns.third, c.entry)
    for view <- [third | views], do: await(fn -> pictures(view) == expected end)
    save(saver || hd(views))
    assert stored_pictures(c.entry) == expected
    assert Enum.map(stored(c.entry), & &1.sequence) == Enum.to_list(0..(length(expected) - 1)//1)
    for view <- [third | views], do: await(fn -> pictures(view) == expected end)
    assert pictures(open(c.conns.third, c.entry)) == expected
  end

  defp session(entry), do: EditSession.whereis(EditSession.ref_for(entry))

  defp stop_session(entry) do
    if pid = session(entry) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
    end
  end

  for variant <- @variants do
    describe "shared typing #{variant[:shared]}, #{variant[:mode]}:" do
      @describetag variant

      test "each use of an image is changed, moved and removed by itself", c do
        [quay, ferry, _] = c.images
        {a, b} = editors(c)
        [first, second, last] = keys(a)
        assert keys(b) == [first, second, last]

        alt(a, last, "Last by A")
        await(fn -> List.last(pictures(b)) == {quay.id, "Last by A"} end)
        move(b, [last, first, second])
        alt(a, first, "First by A")
        for view <- [a, b], do: await(fn -> keys(view) == [last, first, second] end)
        remove(b, last)
        for view <- [a, b], do: await(fn -> keys(view) == [first, second] end)
        # It is gone for the one who hasn't heard of it too
        alt(a, last, "Too late")
        ends_with(c, [a, b], [{quay.id, "First by A"}, {ferry.id, "Second"}])
      end

      @tag :empty
      test "two first images at once are one gallery", c do
        [quay, ferry, _] = c.images
        {a, b} = editors(c)
        in_order(c.entry, [fn -> pick(a, quay) end, fn -> pick(b, ferry) end])
        for view <- [a, b], do: await(fn -> length(keys(view)) == 2 end)
        expected = pictures(a)
        assert Enum.sort(expected) == [{quay.id, nil}, {ferry.id, nil}]
        ends_with(c, [a, b], expected)

        assert [%Gallery{config_target: "gallery:Brando.SyncTest.Article:photos"}] = Repo.all(Gallery)
        # Each is the picture of whoever put it in
        creators = Map.new(stored(c.entry), &{&1.image_id, &1.creator_id})
        assert creators == %{quay.id => hd(c.users).id, ferry.id => Enum.at(c.users, 1).id}
      end
    end
  end

  for order <- [[0, 1], [1, 0]] do
    @tag order: order
    test "uploads that finish after a move, a removal and a first save go in last, #{inspect(order)}", c do
      [quay, ferry, reef] = c.images
      sail = image(hd(c.users), "images/sail.jpg")
      uploads = Enum.map(c.order, &Enum.at([{"u1", reef}, {"u2", sail}], &1))
      {a, b} = editors(c)
      [first, second, last] = keys(a)
      move(b, [second, last, first])
      await(fn -> keys(a) == [second, last, first] end)
      remove(b, last)

      for {ref, image} <- uploads do
        deliver(a, ref, image)
        await(fn -> List.last(pictures(b)) == {image.id, nil} end)
        save(b)
      end

      expected = [{ferry.id, "Second"}, {quay.id, "First"} | Enum.map(uploads, fn {_, image} -> {image.id, nil} end)]
      ends_with(c, [a, b], expected)
    end
  end

  test "an upload lands once, and stays out when its picture was taken out", c do
    [_, _, reef] = c.images
    {a, b} = editors(c)
    deliver(a, "u1", reef)
    await(fn -> length(keys(b)) == 4 end)
    deliver(a, "u1", reef)
    # The same file in another upload is another picture
    deliver(a, "u2", reef)
    await(fn -> length(keys(b)) == 5 end)
    remove(b, List.last(keys(b)))
    await(fn -> length(keys(a)) == 4 end)
    deliver(a, "u2", reef)
    deliver(a, "u3", reef)
    await(fn -> length(keys(a)) == 5 end)
    assert Enum.count(pictures(b), &(&1 == {reef.id, nil})) == 2
  end

  test "two editors' settings of one picture are both kept", c do
    [quay, ferry, _] = c.images
    {a, b} = editors(c)
    [_, second, _] = keys(a)

    # A opened the settings before B changed the caption
    hook(a, "open_config_modal", %{"key" => second})
    caption(b, second, "<p>By B</p>")
    await(fn -> get_in(posted(a), [Access.at(1), "config", "title"]) == "<p>By B</p>" end)

    a
    |> with_target(cid_of(a, ".gallery-object-config-fields"))
    |> render_hook("save_config", %{"config" => %{"title" => "", "alt" => "By A", "credits" => "A"}})

    settle(a)
    config = %{"title" => "<p>By B</p>", "alt" => "By A", "credits" => "A"}
    for view <- [a, b], do: await(fn -> Enum.at(posted(view), 1)["config"] == config end)

    # Empty text goes back to the library's
    alt(b, second, " ")
    await(fn -> Enum.at(posted(a), 1)["config"] == Map.delete(config, "alt") end)
    ends_with(c, [a, b], [{quay.id, "First"}, {ferry.id, nil}, {quay.id, "Last"}])
    assert Enum.at(stored(c.entry), 1).config == Map.delete(config, "alt")
  end

  describe "a picker" do
    test "takes every use of an image out, and shows what a colleague changed", c do
      [quay, ferry, reef] = c.images
      {a, b} = editors(c)
      hook(a, "set_target", %{})
      picker = fn -> component(a, ImagePicker).selected_images end
      assert Enum.sort(picker.()) == Enum.sort([quay.id, ferry.id])

      pick(b, reef)
      await(fn -> reef.id in picker.() end)
      pick(a, quay)
      for view <- [a, b], do: await(fn -> pictures(view) == [{ferry.id, "Second"}, {reef.id, nil}] end)
      assert Enum.sort(picker.()) == Enum.sort([ferry.id, reef.id])

      # Two clicks before the page has answered the first
      cid = cid_of(a, @photos)
      queue_events(a, fn push -> for _ <- 1..2, do: push.(cid, "click", "select_image", %{"id" => quay.id}) end)
      assert pictures(a) == [{ferry.id, "Second"}, {reef.id, nil}]
    end

    test "opened from elsewhere keeps what that shows", c do
      [quay, ferry, _] = c.images
      a = open(c.conns.a, c.entry)
      hook(a, "set_target", %{})

      Phoenix.LiveView.send_update(a.pid, ImagePicker,
        id: "image-picker",
        config_target: "default",
        event_target: "#other",
        multi: true,
        selected_images: [ferry.id]
      )

      settle(a)
      pick(a, quay)
      assert component(a, ImagePicker).selected_images == [ferry.id]
    end
  end

  describe "a copy from the image editor" do
    setup c do
      copy = image(hd(c.users), "images/copy.jpg")
      {a, b} = editors(c)
      [_, _, last] = keys(a)
      hook(a, "open_image_editor", %{"key" => last})

      # The form hands the copy back where the editor was opened (`Form.image_editor_copy_created/2`)
      %{edit_image: %{block_target: {module, id}} = edit} = component(a, BrandoAdmin.Components.Form)

      reply =
        [id: id, event: "image_editor_new_copy", new_image: copy] ++
          Map.to_list(Map.take(edit, [:old_image_id, :gallery_object]))

      %{a: a, b: b, copy: copy, last: last, reply: fn -> Phoenix.LiveView.send_update(a.pid, module, reply) end}
    end

    test "takes the place of the picture it was made from, wherever that is by then", c do
      [quay, ferry, _] = c.images
      move(c.b, [c.last | List.delete(keys(c.b), c.last)])
      await(fn -> hd(keys(c.a)) == c.last end)
      c.reply.()
      ends_with(c, [c.a, c.b], [{c.copy.id, "Last"}, {quay.id, "First"}, {ferry.id, "Second"}])
    end

    test "leaves the gallery alone when that picture is gone", c do
      [quay, ferry, _] = c.images
      remove(c.b, c.last)
      await(fn -> length(keys(c.a)) == 2 end)
      c.reply.()
      ends_with(c, [c.a, c.b], [{quay.id, "First"}, {ferry.id, "Second"}])
    end
  end

  test "an open popover stays with its picture when a colleague's changes arrive", c do
    [_, _, reef] = c.images
    {a, b} = editors(c)
    [first, second, last] = keys(a)
    hook(a, "open_text_editor", %{"key" => last, "kind" => "alt"})
    editor = "#article_photos-tile-#{last}-alt-editor"
    assert has_element?(a, ~s(figure[data-key="#{last}"] #{editor}))

    pick(b, reef)
    move(b, [last, first, second])
    await(fn -> hd(keys(a)) == last end)
    assert has_element?(a, ~s(figure[data-key="#{last}"] #{editor}))
    remove(b, last)
    await(fn -> not has_element?(a, editor) end)
  end

  test "an image that is processed late shows in every gallery that has it", c do
    raw = image(hd(c.users), "images/raw.jpg", status: :unprocessed, sizes: %{})
    {a, b} = editors(c)
    deliver(a, "u1", raw)
    await(fn -> List.last(pictures(b)) == {raw.id, nil} end)
    sizes = %{"thumb" => "images/thumb/raw.jpg"}
    processed = raw |> Ecto.Changeset.change(status: :processed, sizes: sizes) |> Repo.update!()
    Brando.Assets.ProcessingStatus.broadcast(:image, processed, :done)
    for view <- [a, b], do: await(fn -> has_element?(view, ~s(#{@photos} img[src*="thumb/raw.jpg"])) end)
  end

  test "both editors' previews show the pictures as they have them", c do
    [quay, ferry, reef] = c.images
    {a, b} = editors(c)
    [first, second, last] = keys(a)

    previews =
      for view <- [a, b] do
        view |> form() |> render_hook("open_live_preview", %{})
        assert_push_event(view, "b:live_preview", %{cache_key: key})
        on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)
        key
      end

    previewed = fn key ->
      {:ok, html} = Brando.LivePreview.get_cache(key)

      html
      |> Floki.parse_document!()
      |> Floki.attribute("[data-image-id]", "data-image-id")
      |> Enum.map(&String.to_integer/1)
    end

    move(a, [last, first, second])
    pick(b, reef)
    for key <- previews, do: await(fn -> previewed.(key) == [quay.id, quay.id, ferry.id, reef.id] end)
    remove(b, first)
    for key <- previews, do: await(fn -> previewed.(key) == [quay.id, ferry.id, reef.id] end)
  end

  defp component(view, module) do
    {components, _, _} = :sys.get_state(view.pid).components
    Enum.find_value(components, fn {_cid, {held, _, assigns, _, _}} -> held == module && assigns end)
  end

  ## After the session has died

  describe "a page that is the only copy" do
    test "gives back this editor's pictures, an image twice, their places and what was set and unset", c do
      [quay, ferry, reef] = c.images
      a = open(c.conns.a, c.entry)
      [first, second, last] = keys(a)
      deliver(a, "u1", reef)
      deliver(a, "u2", reef)
      await(fn -> length(keys(a)) == 5 end)
      [_, _, _, new, _] = keys(a)
      move(a, [new, last, second])
      alt(a, new, "New")
      alt(a, second, "")
      remove(a, first)
      expected = pictures(a)
      assert Enum.sort(expected) == Enum.sort([{reef.id, "New"}, {reef.id, nil}, {quay.id, "Last"}, {ferry.id, nil}])

      page = a |> render() |> recovery_params(@form)
      kill_live(a)
      stop_session(c.entry)
      b = open(c.conns.b, c.entry)
      assert length(keys(b)) == 3
      a = open(c.conns.a, c.entry)
      a |> form() |> render_hook("recover_form", page)
      ends_with(c, [a, b], expected)
    end

    @tag :empty
    test "gives back the gallery it started", c do
      [quay, _, _] = c.images
      a = open(c.conns.a, c.entry)
      pick(a, quay)
      alt(a, hd(keys(a)), "New")
      page = a |> render() |> recovery_params(@form)
      kill_live(a)
      stop_session(c.entry)
      a = open(c.conns.a, c.entry)
      a |> form() |> render_hook("recover_form", page)
      ends_with(c, [a], [{quay.id, "New"}])
      assert Repo.aggregate(Gallery, :count) == 1
    end

    # A version before 0.55 drew no marker, and no keys for pictures that aren't stored
    test "from before the upgrade adds its new pictures once and removes nothing", c do
      [quay, ferry, reef] = c.images
      {a, b} = editors(c)
      deliver(a, "u1", reef)
      await(fn -> length(keys(b)) == 4 end)

      page = a |> render() |> recovery_params(@form) |> Map.drop(["_rows_own", "_rows_rev"])

      page =
        update_in(page, ~w(article photos gallery_objects), &Map.new(&1, fn {n, row} -> {n, Map.delete(row, "_key")} end))

      # The one that page never heard of
      page = update_in(page, ~w(article photos gallery_objects), &Map.delete(&1, "1"))
      for view <- [a, b], do: kill_live(view)
      stop_session(c.entry)

      {a, b} = editors(c)
      for view <- [a, b], do: view |> form() |> render_hook("recover_form", page)
      expected = [{quay.id, "First"}, {ferry.id, "Second"}, {quay.id, "Last"}, {reef.id, nil}]
      for view <- [a, b], do: await(fn -> pictures(view) == expected end)

      # Another use of the image by now: nothing tells which one the page has
      pick(b, reef)
      deliver(b, "u9", reef)
      await(fn -> length(keys(a)) == 4 and List.last(keys(a)) == "new-upload-u9" end)
      a |> form() |> render_hook("recover_form", page)
      settle(a)
      ends_with(c, [a, b], expected)
    end
  end
end

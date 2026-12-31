defmodule BrandoAdmin.GalleryPlacementsTest do
  # What several editors do to the pictures of one gallery, and what each of
  # them, an editor who opens the entry afterwards, the preview and the stored
  # entry have in the end: a gallery field on an entry, in a row and on a
  # transformer's card, and the gallery's own form. A picture goes by its own
  # key, so the same image can be in a gallery twice.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors, only: [await: 1, in_order: 2]
  import Brando.Test.Combinations
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, flush_all: 0, stored_edits: 1]
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2]

  alias Brando.EditSession
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Images.Image
  alias Brando.RowsTest.Tour
  alias Brando.RowsTest.TourStop
  alias Brando.SyncTest.Article
  alias Brando.Test.FormRows
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.ImagePicker

  @form "#article_form_form"
  @photos "#article_photos-gallery-upload-trigger"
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
    submit(view)
    settle(view)
  end

  # The blocks are collected first
  defp submit(view) do
    view |> element(@form) |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element(@form) |> render_submit()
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

  for {[shared, mode], more?} <- combinations([[true, false], [:groups, :legacy]]) do
    describe "shared typing #{shared}, #{mode}:" do
      @describetag shared: shared, mode: mode, every_combination: more?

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

  # The row of any one-to-one field is "new-only" until it is stored, and a
  # gallery is one too
  @tag :empty
  test "an upload into a one-to-one row lands after a save that began a gallery", c do
    [quay, ferry, _] = c.images
    a = open(c.conns.a, c.entry)
    a |> with_target(cid_of(a, ~s([name="article[author][portrait_id]"]))) |> render_click("open_image", %{})
    drawer = a |> render() |> Floki.parse_document!() |> Floki.find("[data-kind=entry_field][data-field=portrait]")
    assert ["new-only"] = Floki.attribute(drawer, "data-row-key")
    a |> form() |> render_hook("save_image", %{})
    pick(a, quay)
    save(a)

    target = %{"kind" => "entry_field", "field" => "portrait", "path" => ["author"], "row_key" => "new-only"}
    send(a.pid, {:asset_ready, Map.put(target, "expected_asset_id", "none"), ferry})
    portrait = fn view -> view |> render() |> form_params(@form) |> get_in(~w(article author portrait_id)) end
    await(fn -> portrait.(a) == to_string(ferry.id) end)
    save(a)
    assert %{portrait_id: id} = Repo.get_by!(Brando.SyncTest.ArticleAuthor, article_id: c.entry.id)
    assert id == ferry.id
    assert stored_pictures(c.entry) == [{quay.id, nil}]
  end

  test "an upload into a one-to-one row that a working copy started lands after the copy's save", c do
    [quay, _, _] = c.images
    {a, b} = editors(c)
    author_name(b, "Replaced by the copy")
    await(fn -> author_input(a, "name") == "Replaced by the copy" end)
    working_copy(a, shown_gallery(c.entry))
    author_name(a, "Ann")
    save(a)
    assert %{name: "Ann", portrait_id: nil} = author(c.entry)
    for view <- [a, b], do: await(fn -> author_input(view, "name") == "Ann" end)

    target = %{"kind" => "entry_field", "field" => "portrait", "path" => ["author"], "row_key" => "new-only"}
    send(a.pid, {:asset_ready, Map.put(target, "expected_asset_id", "none"), quay})
    for view <- [a, b], do: await(fn -> author_input(view, "portrait_id") == to_string(quay.id) end)
    save(b)
    assert %{name: "Ann", portrait_id: id} = author(c.entry)
    assert id == quay.id
  end

  defp author_name(view, name) do
    path = ~w(article author name)
    params = view |> render() |> form_params(@form) |> put_in(path, name) |> Map.put("_target", path)
    view |> form() |> render_hook("validate", with_operation(params, view))
    settle(view)
  end

  defp author_input(view, name), do: view |> render() |> form_params(@form) |> get_in(["article", "author", name])

  # Both are "new-only". What the copy replaced stays gone.
  @tag :empty
  test "a gallery that a working copy started is the one a colleague has started", c do
    [quay, ferry, reef] = c.images
    {a, b} = editors(c)
    pick(b, reef)
    await(fn -> pictures(a) == [{reef.id, nil}] end)
    working_copy(a, nil)
    assert pictures(a) == []
    pick(a, quay)
    pick(b, ferry)
    save(a)
    for view <- [a, b], do: await(fn -> pictures(view) == [{quay.id, nil}, {ferry.id, nil}] end)
    ends_with(c, [b, a], [{quay.id, nil}, {ferry.id, nil}])
    assert [%Gallery{}] = Repo.all(Gallery)
  end

  defp author(entry), do: Repo.get_by!(Brando.SyncTest.ArticleAuthor, article_id: entry.id)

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

  test "who put a picture in isn't the browser's to say", c do
    [creator, _, other] = c.users
    a = open(c.conns.a, c.entry)
    deliver(a, "u1", hd(c.images))
    await(fn -> length(keys(a)) == 4 end)

    for index <- ["0", "3"] do
      path = ~w(article photos gallery_objects) ++ [index, "creator_id"]
      params = a |> render() |> form_params(@form) |> put_in(path, to_string(other.id)) |> Map.put("_target", path)
      a |> form() |> render_hook("validate", with_operation(params, a))
    end

    save(a)
    assert Enum.map(stored(c.entry), & &1.creator_id) == List.duplicate(creator.id, 4)
  end

  # With the navigation and the other views of the admin beside the form, as editors have it
  @tag admin_views: true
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

  test "settings whose picture a colleague took out are refused, and say so", c do
    [quay, ferry, _] = c.images
    {a, b} = editors(c)
    last = List.last(keys(a))
    hook(a, "open_config_modal", %{"key" => last})
    remove(b, last)
    await(fn -> last not in keys(a) end)
    hook(a, "save_config", %{"config" => %{"alt" => "Too late"}}, ".gallery-object-config-fields")
    assert_push_event(a, "b:toast", %{message: "The text was not saved." <> _})
    ends_with(c, [a, b], [{quay.id, "First"}, {ferry.id, "Second"}])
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

    # The page says what it showed at the click (`b:media-picker:click`)
    test "changes nothing when a colleague has made the same choice since", c do
      [quay, ferry, reef] = c.images
      {a, b} = editors(c)
      click = fn view, image, pick -> hook(view, "select_image", %{"id" => image.id, "pick" => pick}) end

      pick(b, reef)
      await(fn -> length(keys(a)) == 4 end)
      click.(a, reef, "true")
      expected = [{quay.id, "First"}, {ferry.id, "Second"}, {quay.id, "Last"}, {reef.id, nil}]
      assert pictures(a) == expected

      click.(b, quay, "false")
      await(fn -> length(keys(a)) == 2 end)
      click.(a, quay, "false")
      ends_with(c, [a, b], [{ferry.id, "Second"}, {reef.id, nil}])
    end

    test "used by two editors at once adds a picture for each", c do
      [_, _, reef] = c.images
      {a, b} = editors(c)
      in_order(c.entry, for(view <- [a, b], do: fn -> pick(view, reef) end))
      for view <- [a, b], do: await(fn -> Enum.count(pictures(view), &(&1 == {reef.id, nil})) == 2 end)
    end

    test "that lets go of an image starts no gallery", c do
      entry = article(hd(c.users), nil)
      a = open(c.conns.a, entry)
      hook(a, "select_image", %{"id" => hd(c.images).id, "pick" => "false"})
      save(a)
      assert Repo.reload!(entry).photos_id == nil
    end

    # A browser that got no answer says again that the upload is done
    test "adds a video uploaded in it once, and leaves it out once it is taken out", c do
      a = open(c.conns.a, c.entry)
      video = Factory.insert(:video, remote_id: "harbour")
      gallery = %Phoenix.LiveComponent.CID{cid: cid_of(a, @photos)}

      handed = fn event ->
        Phoenix.LiveView.send_update(a.pid, gallery, event)
        settle(a)
      end

      uploaded = %{event: "select_video", id: video.id}
      for _ <- 1..2, do: handed.(uploaded)
      assert [_, _, _, new] = keys(a)
      remove(a, new)
      handed.(uploaded)
      assert length(keys(a)) == 3

      for _ <- 1..2, do: handed.(%{event: "video_created_from_url", video_data: %{id: video.id}})
      assert length(keys(a)) == 4
      save(a)
      assert List.last(stored(c.entry)).video_id == video.id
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

      %{a: a, b: b, copy: copy, last: last, reply: copy_reply(a, copy)}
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

  # Its first save gives a new picture another key. A revision's working copy
  # is saved from a session of its own.
  for saver <- [:own, :colleague, :working_copy] do
    @tag saver: saver
    test "what is open on new pictures stays with them through their first save (#{saver})", c do
      [quay, ferry, reef] = c.images
      copy = image(hd(c.users), "images/copy.jpg")
      {a, b} = editors(c)
      if c.saver == :working_copy, do: working_copy(a, shown_gallery(c.entry))
      for ref <- ~w(u1 u2 u3), do: deliver(a, ref, reef)
      await(fn -> length(keys(if c.saver == :working_copy, do: a, else: b)) == 6 end)
      new = [captioned, configured, copied] = a |> keys() |> Enum.drop(3)
      hook(a, "open_text_editor", %{"key" => captioned, "kind" => "caption"})
      hook(a, "open_config_modal", %{"key" => configured})
      hook(a, "open_image_editor", %{"key" => copied})
      copied = copy_reply(a, copy)
      elements = fn -> a |> render() |> Floki.parse_document!() |> Floki.attribute("#{@photos} figure", "id") end
      drawn = elements.()

      save(if c.saver == :colleague, do: b, else: a)
      await(fn -> Enum.all?(new, &(&1 not in keys(a))) end)
      assert elements.() == drawn
      popover = a |> render() |> Floki.parse_document!() |> Floki.find("#{@photos} .gallery-text-editor")
      assert [params] = Floki.attribute(popover, "data-params")

      copied.()
      hook(a, "save_object_text", params |> Jason.decode!() |> Map.put("value", "<p>Typed</p>"))
      hook(a, "save_config", %{"config" => %{"alt" => "Set"}}, ".gallery-object-config-fields")

      before = [{quay.id, "First"}, {ferry.id, "Second"}, {quay.id, "Last"}]
      ends_with(c, [a, b], before ++ [{reef.id, nil}, {reef.id, "Set"}, {copy.id, nil}])
      assert Enum.at(stored(c.entry), 3).config == %{"title" => "<p>Typed</p>"}
    end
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

  # The form hands the copy back where the editor was opened (`Form.image_editor_copy_created/2`)
  defp copy_reply(view, copy) do
    %{edit_image: %{block_target: {module, id}} = edit} = component(view, Form)

    reply =
      [id: id, event: "image_editor_new_copy", new_image: copy] ++
        Map.to_list(Map.take(edit, [:old_image_id, :gallery_object]))

    fn ->
      Phoenix.LiveView.send_update(view.pid, module, reply)
      settle(view)
    end
  end

  defp component(view, module) do
    {components, _, _} = :sys.get_state(view.pid).components
    Enum.find_value(components, fn {_cid, {held, _, assigns, _, _}} -> held == module && assigns end)
  end

  ## Pictures nobody saved

  # A new draft of the same, and a picked image that is gone by then
  test "a draft gives back an image twice, and says which image is gone", c do
    [quay, _ferry, reef] = c.images
    a = open(c.conns.a, c.entry)
    [first, second, last] = keys(a)
    deliver(a, "u1", reef)
    deliver(a, "u2", quay)
    await(fn -> length(keys(a)) == 5 end)
    alt(a, last, "Again")
    remove(a, second)
    move(a, [last, first])
    kept = [{quay.id, "Again"}, {quay.id, "First"}, {quay.id, nil}]
    assert List.keydelete(pictures(a), reef.id, 0) == kept
    kill_live(a)
    assert [draft] = drafts(hd(c.users))
    reef |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

    a = open(c.conns.a, c.entry)
    a |> form() |> render_hook("draft_restore", %{"id" => draft.id})
    settle(a)
    assert has_element?(a, "[data-testid=draft-unavailable-assets] li", "Photos")
    await(fn -> pictures(a) == kept end)
    save(a)
    assert stored_pictures(c.entry) == kept
  end

  # The whole form, as a page from before the upgrade sends it
  test "an earlier release's copy gives back an image twice, and says which image is gone", c do
    [quay, ferry, reef] = c.images
    a = open(c.conns.a, c.entry)
    [first, second, last] = keys(a)
    deliver(a, "u1", reef)
    deliver(a, "u2", quay)
    await(fn -> length(keys(a)) == 5 end)
    alt(a, last, "Again")
    remove(a, second)
    move(a, [last, first])
    expected = [{quay.id, "Again"}, {quay.id, "First"}, {reef.id, nil}, {quay.id, nil}]
    assert pictures(a) == expected

    # It had no keys for pictures that aren't stored
    nameless = &Map.new(&1, fn {n, row} -> {n, Map.delete(row, "_key")} end)
    main = a |> render() |> recovery_params(@form) |> Map.drop(["_rows_own", "_rows_rev"])
    main = main |> update_in(~w(article photos gallery_objects), nameless) |> Plug.Conn.Query.encode()
    a |> form() |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => 1, "request_id" => 1})
    assert_push_event(a, "b:draft-saved", %{generation: 1}, 10_000)
    kill_live(a)
    stop_session(c.entry)
    reef |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

    a = open(c.conns.a, c.entry)
    [%{id: id}] = Repo.all(Brando.Drafts.EntryDraft)
    a |> form() |> render_hook("draft_restore", %{"id" => id})
    settle(a)

    if has_element?(a, "button[phx-click=draft_restore_compatible]"),
      do: a |> form() |> render_hook("draft_restore_compatible", %{"id" => id})

    without_reef = List.keydelete(expected, reef.id, 0)
    assert has_element?(a, "[data-testid=draft-unavailable-assets] li", "Photos › Item 3")
    await(fn -> pictures(a) == without_reef end)
    save(a)
    assert stored_pictures(c.entry) == without_reef
    refute ferry.id in Enum.map(stored(c.entry), & &1.image_id)
  end

  # Where a gallery is: how it is opened, found, shown and saved there
  defp place(c, :entry) do
    %{
      id: "article_form",
      record: c.entry,
      holder: c.entry,
      open: &open(&1, c.entry),
      watch: &open(&1, c.entry),
      trigger: fn _view -> @photos end,
      shown: &pictures/1,
      save: &save/1
    }
  end

  defp place(c, in_row) do
    [quay, ferry, _] = c.images
    photos = gallery(hd(c.users), [{quay, "First"}, {ferry, "Second"}, {quay, "Last"}])
    stops = [%TourStop{label: "One", sequence: 0, photos_id: photos.id}, %TourStop{label: "Two", sequence: 1}]
    %{stops: [stop, _]} = tour = Repo.insert!(%Tour{title: "Tour", stops: stops})
    card? = in_row == :card

    %{
      id: "tour_form",
      record: tour,
      holder: stop,
      open: &open_tour(&1, tour, if(card?, do: "cards")),
      watch: &open_tour(&1, tour),
      trigger: &trigger(&1, stop),
      shown: &at(&1, 0),
      save: if(card?, do: &save_cards/1, else: &save_tour/1)
    }
  end

  for place <- [:entry, :row, :card], back <- [:reconnect, :restart, :visit] do
    @tag place: place, back: back
    # A gallery in a row or on a card has its place told by the draft once the session is gone
    @tag every_combination: place != :entry and {place, back} not in [row: :restart, card: :visit]
    test "on #{place}, an editor's pictures, captions and order are back after a #{back}", c do
      [quay, ferry, reef] = c.images
      at = place(c, c.place)
      a = at.open.(c.conns.a)
      trigger = at.trigger.(a)
      [first, second, last] = keys(a, trigger)

      # Two uses of one new picture, one of a stored one out, a text cleared
      target = if c.place == :entry, do: %{}, else: upload_target(a, trigger)
      for ref <- ~w(u1 u2), do: deliver(a, ref, reef, target)
      await(fn -> length(keys(a, trigger)) == 5 end)
      [_, _, _, new, other] = keys(a, trigger)
      move(a, [new, last, second, other, first], trigger)
      alt(a, new, "New", trigger)
      alt(a, second, "", trigger)
      remove(a, first, trigger)
      expected = [{reef.id, "New"}, {quay.id, "Last"}, {ferry.id, nil}, {reef.id, nil}]
      b = at.watch.(c.conns.b)
      await(fn -> at.shown.(b) == expected end)
      kill_live(b)

      html = render(a)
      flush_all()
      ref = EditSession.ref_for(at.record)
      if c.back == :reconnect, do: {:ok, _, _, _} = EditSession.join_text(ref, read_only: true)
      kill_live(a)
      if c.back != :reconnect, do: stop_session(at.record)

      a = at.open.(c.conns.a)

      if c.back == :visit do
        assert [draft] = drafts(hd(c.users))
        a |> with_target(cid_of(a, "##{at.id}-el")) |> render_hook("draft_restore", %{"id" => draft.id})
        settle(a)
      else
        page_returns(a, html, at.id)
        refute has_element?(a, "[data-testid=draft-notice]")
      end

      b = at.watch.(c.conns.b)
      await(fn -> at.shown.(b) == expected end)
      at.save.(a)
      assert stored_pictures(Repo.reload!(at.holder)) == expected
      assert at.shown.(at.watch.(c.conns.third)) == expected
      flush_all()
      assert stored_edits(hd(c.users)) == %{}
    end
  end

  @tag :empty
  test "a gallery that was started is back after a restart, as one gallery", c do
    [quay, _, _] = c.images
    a = open(c.conns.a, c.entry)
    pick(a, quay)
    alt(a, hd(keys(a)), "New")
    html = render(a)
    flush_all()
    kill_live(a)
    stop_session(c.entry)
    a = open(c.conns.a, c.entry)
    page_returns(a, html, "article_form")
    ends_with(c, [a], [{quay.id, "New"}])
    assert Repo.aggregate(Gallery, :count) == 1
  end

  ## Where a gallery can be

  describe "a new entry's gallery" do
    test "is stored with it, and a refused save keeps its pictures", c do
      [quay, ferry, _] = c.images
      {view, _} = live_form(c.conns.a, "/admin/articles/create/media", "article_form")
      pick(view, quay)
      deliver(view, "u1", quay)
      await(fn -> length(keys(view)) == 2 end)
      pick(view, ferry)
      [_, twice, _] = keys(view)
      alt(view, twice, "Again")
      expected = [{quay.id, nil}, {ferry.id, nil}, {quay.id, "Again"}]
      move(view, [Enum.at(keys(view), 0), Enum.at(keys(view), 2), twice])

      # Without a title
      submit(view)
      settle(view)
      assert pictures(view) == expected

      fill = %{"_target" => ["article", "title"], "article" => %{"title" => "New", "slug" => "new"}}
      view |> element(@form) |> render_change(fill)
      submit(view)
      assert_redirect(view)
      article = Repo.get_by!(Article, title: "New")
      assert stored_pictures(article) == expected
      assert pictures(open(c.conns.third, article)) == expected
    end
  end

  test "a gallery on a settings screen is ordered in the session too", c do
    [quay, ferry, reef] = c.images
    a = open(c.conns.a, c.entry, "settings")
    b = open(c.conns.b, c.entry, "settings")
    [first, second, last] = keys(a)
    in_order(c.entry, [fn -> pick(a, reef) end, fn -> move(b, [last, first, second]) end])
    alt(a, first, "By A")
    expected = [{quay.id, "Last"}, {quay.id, "By A"}, {ferry.id, "Second"}, {reef.id, nil}]
    for view <- [a, b], do: await(fn -> pictures(view) == expected end)
    save(b)
    assert stored_pictures(c.entry) == expected
  end

  describe "a gallery something else shows too" do
    setup c do
      other = article(hd(c.users), Repo.get!(Gallery, c.entry.photos_id))
      %{other: other}
    end

    test "keeps the pictures that both entries' editors put in", c do
      [quay, ferry, reef] = c.images
      a = open(c.conns.a, c.entry)
      b = open(c.conns.b, c.other)
      pick(a, reef)
      save(a)
      [_, second, _] = keys(b)
      remove(b, second)
      save(b)
      expected = [{quay.id, "First"}, {quay.id, "Last"}, {reef.id, nil}]
      assert stored_pictures(c.entry) == expected
      assert stored_pictures(c.other) == expected
      assert pictures(b) == expected
      refute ferry.id in Enum.map(expected, &elem(&1, 0))
    end

    # As a revision from before the entry had a gallery
    test "stays with it when this entry has none any more, and starts anew here", c do
      [quay, ferry, reef] = c.images
      a = open(c.conns.a, c.entry)
      working_copy(a, nil)
      assert pictures(a) == []
      save(a)
      assert Repo.reload!(c.entry).photos_id == nil
      assert stored_pictures(c.other) == [{quay.id, "First"}, {ferry.id, "Second"}, {quay.id, "Last"}]

      pick(a, reef)
      save(a)
      assert stored_pictures(c.entry) == [{reef.id, nil}]
      assert length(stored(c.other)) == 3
    end
  end

  test "a gallery nothing else shows goes with its field, and a revision's pictures go in the one there is", c do
    [_, _, reef] = c.images
    a = open(c.conns.a, c.entry)
    [%{id: kept} = first | _] = stored(c.entry)

    working_copy(a, %Gallery{id: 0, config_target: "default", gallery_objects: [first, %GalleryObject{image_id: reef.id}]})

    expected = [{first.image_id, "First"}, {reef.id, nil}]
    assert pictures(a) == expected
    save(a)
    assert stored_pictures(c.entry) == expected
    assert Repo.reload!(c.entry).photos_id == c.entry.photos_id
    assert [%{id: ^kept}, _] = stored(c.entry)

    working_copy(a, nil)
    save(a)
    assert Repo.reload!(c.entry).photos_id == nil
    assert Repo.aggregate(Gallery, :count) == 0
  end

  defp shown_gallery(entry), do: Gallery |> Repo.get!(entry.photos_id) |> Repo.preload(gallery_objects: :image)

  defp working_copy(view, gallery) do
    entry = Repo.preload(component(view, Form).entry, photos: [gallery_objects: :image])
    revision = %{entry | photos: gallery, photos_id: gallery && gallery.id}

    Phoenix.LiveView.send_update(view.pid, Form,
      id: "article_form",
      action: :load_working_copy,
      revision: 1,
      revision_entry: revision
    )

    settle(view)
  end

  describe "a locked gallery" do
    test "takes nothing here, and leaves a colleague's pictures to them", c do
      [quay, _, reef] = c.images
      a = open(c.conns.a, c.entry)
      b = open(c.conns.b, c.entry, "locked_media")
      before = pictures(b)
      pick(b, reef)
      deliver(b, "u1", reef)
      remove(b, hd(keys(b)))
      settle(b)
      assert pictures(b) == before

      pick(a, reef)

      form(b)
      |> render_hook(
        "validate",
        with_operation(%{"_target" => ["article", "title"], "article" => %{"title" => "By B"}}, b)
      )

      assert pictures(b) == before
      save(b)
      assert stored_pictures(c.entry) == before
      save(a)
      assert stored_pictures(c.entry) == before ++ [{reef.id, nil}]
      assert {quay.id, "First"} == hd(before)
    end
  end

  describe "a gallery in a row" do
    @tour "#tour_form_form"
    @stops ~w(tour stops)

    setup do
      stops = for {label, n} <- Enum.with_index(~w(One Two)), do: %TourStop{label: label, sequence: n}
      %{tour: Repo.insert!(%Tour{title: "Tour", stops: stops})}
    end

    defp open_tour(conn, tour, form \\ nil) do
      path = Enum.join(["/admin/tours/update/#{tour.id}" | List.wrap(form)], "/")
      {view, _} = live_form(conn, path, "tour_form")
      view
    end

    defp labels(view) do
      %{"tour" => tour} = view |> render() |> form_params(@tour)
      for stop <- FormRows.rows(tour, "stops"), do: stop["label"]
    end

    defp stop(tour, n), do: tour |> stops() |> Enum.at(n)
    defp stops(tour), do: Repo.all(from(s in TourStop, where: s.tour_id == ^tour.id, order_by: s.sequence))

    # A row's element ids don't follow its place
    defp trigger(view, %{id: id}), do: trigger(view, "id-#{id}")

    defp trigger(view, key) do
      inside = ~s([data-row-key="#{key}"] [data-kind="entry_field_gallery"])
      [id] = view |> render() |> Floki.parse_document!() |> Floki.find(inside) |> Floki.attribute("id")
      "##{id}"
    end

    defp at(view, n) do
      params = view |> render() |> form_params(@tour)
      pictures(view, FormRows.input_path(params, @stops ++ [to_string(n), "photos"]), @tour)
    end

    defp move_stops(view, order) do
      event = view |> render() |> form_params(@tour) |> FormRows.reorder(@stops, order)
      view |> with_target(cid_of(view, "#tour_form-el")) |> render_hook("validate", with_operation(event, view))
    end

    defp save_tour(view) do
      view |> with_target(cid_of(view, "#tour_form-el")) |> render_hook("save_redirect_target", %{})
      view |> element(@tour) |> render_submit()
      settle(view)
    end

    # The cards' edits are collected first
    defp save_cards(view) do
      save_tour(view)
      assert_push_event(view, "b:submit", %{}, 5_000)
      save_tour(view)
    end

    test "goes with its row, and an upload finds it there", c do
      [quay, ferry, reef] = c.images
      a = open_tour(c.conns.a, c.tour)
      b = open_tour(c.conns.b, c.tour)
      [one, two] = stops(c.tour)
      in_order(c.tour, [fn -> pick(a, quay, trigger(a, one)) end, fn -> pick(b, ferry, trigger(b, one)) end])
      for view <- [a, b], do: await(fn -> length(at(view, 0)) == 2 end)
      upload = %{"path" => ["stops"], "row_key" => "id-#{one.id}"}

      move_stops(b, [1, 0])
      await(fn -> labels(a) == ~w(Two One) end)
      deliver(a, "u1", reef, upload)
      key = a |> keys(trigger(a, one)) |> hd()
      alt(b, key, "Here", trigger(b, one))

      for view <- [a, b],
          do: await(fn -> length(at(view, 1)) == 3 and Enum.any?(at(view, 1), &(elem(&1, 1) == "Here")) end)

      expected = at(a, 1)
      assert at(b, 1) == expected
      assert Enum.sort(Enum.map(expected, &elem(&1, 0))) == [quay.id, ferry.id, reef.id]
      save_tour(b)
      save_tour(a)
      assert stored_pictures(Repo.reload!(one)) == expected
      assert Repo.reload!(two).photos_id == nil
      assert at(open_tour(c.conns.third, c.tour), 1) == expected
    end

    test "is a row's of its own when the row isn't stored, and keeps its reserved ids through a refused save", c do
      [quay, _, _] = c.images
      a = open_tour(c.conns.a, c.tour)
      b = open_tour(c.conns.b, c.tour)
      a |> element("#tour_stops-table .add-entry-button") |> render_click()
      new = fn view -> view |> render() |> form_params(@tour) |> get_in(@stops ++ ["2", "_key"]) end
      "new-" <> _ = key = new.(a)
      for _ <- 1..2, do: deliver(a, Ecto.UUID.generate(), quay, %{"path" => ["stops"], "row_key" => key})
      await(fn -> length(at(b, 2)) == 2 end)
      alt(b, List.last(keys(b, trigger(b, key))), "Second use", trigger(b, key))
      await(fn -> at(a, 2) == [{quay.id, nil}, {quay.id, "Second use"}] end)

      # The label is required
      save_tour(a)
      assert length(stops(c.tour)) == 2
      path = @stops ++ ["2", "label"]
      params = a |> render() |> form_params(@tour) |> put_in(path, "Three") |> Map.put("_target", path)
      a |> with_target(cid_of(a, "#tour_form-el")) |> render_hook("validate", with_operation(params, a))
      await(fn -> List.last(labels(b)) == "Three" end)

      :sys.replace_state(b.pid, fn state ->
        Process.put({:rows_test, :prepare_update}, &Ecto.Changeset.add_error(&1, :title, "refused at the write"))
        state
      end)

      held = fn ->
        for {{:member, _, _, _}, %{row_id: id}} <- EditSession.text(session(c.tour), :operations), id, do: id
      end

      save_tour(b)
      reserved = held.()
      # The stop, its gallery and the two pictures
      assert length(reserved) == 4
      save_tour(a)
      stop = stop(c.tour, 2)
      assert stored_pictures(stop) == [{quay.id, nil}, {quay.id, "Second use"}]
      assert Enum.sort([stop.id, stop.photos_id | Enum.map(stored(stop), & &1.id)]) == Enum.sort(reserved)
      assert Enum.sort(held.()) == Enum.sort(reserved)
      save_tour(b)
      assert length(stored(stop(c.tour, 2))) == 2
    end

    test "an upload for a row that is gone stays in the library", c do
      a = open_tour(c.conns.a, c.tour)
      b = open_tour(c.conns.b, c.tour)
      path = ["tour", "drop_stop_ids"]
      params = b |> render() |> form_params(@tour) |> put_in(path, ["0", ""]) |> Map.put("_target", path)
      b |> with_target(cid_of(b, "#tour_form-el")) |> render_hook("validate", with_operation(params, b))
      await(fn -> labels(a) == ["Two"] end)
      deliver(a, "u1", hd(c.images), %{"path" => ["stops"], "row_key" => "id-#{hd(stops(c.tour)).id}"})
      settle(a)
      assert at(a, 0) == []
      save_tour(a)
      assert Enum.map(stops(c.tour), &{&1.label, &1.photos_id}) == [{"Two", nil}]
    end

    # As a revision from before the stop had photos
    test "leaves its pictures in another field that shows them", c do
      [quay, ferry, _] = c.images
      %{id: id} = gallery(hd(c.users), [{quay, "First"}, {ferry, "Second"}])
      [one | _] = stops(c.tour)
      Repo.update!(Ecto.Changeset.change(one, photos_id: id, plans_id: id))
      a = open_tour(c.conns.a, c.tour)
      clear_photos(a)
      save_tour(a)
      assert %{photos_id: nil, plans_id: ^id} = Repo.reload!(one)
      assert length(objects(id)) == 2
    end

    test "leaves its pictures with an entry that began to show them while it was saved", c do
      [quay, _, _] = c.images
      %{id: id} = gallery(hd(c.users), [{quay, "First"}])
      [one | _] = stops(c.tour)
      Repo.update!(Ecto.Changeset.change(one, photos_id: id))
      a = open_tour(c.conns.a, c.tour)
      clear_photos(a)

      begin = fn changeset ->
        Repo.update!(Ecto.Changeset.change(c.entry, photos_id: id))
        changeset
      end

      :sys.replace_state(a.pid, fn state ->
        Process.put({:rows_test, :prepare_update}, begin)
        state
      end)

      save_tour(a)
      assert Repo.reload!(one).photos_id == nil
      assert stored_pictures(c.entry) == [{quay.id, "First"}]
    end

    defp clear_photos(view) do
      entry = component(view, Form).entry
      revision = %{entry | stops: Enum.map(entry.stops, &%{&1 | photos: nil, photos_id: nil})}
      load = [id: "tour_form", action: :load_working_copy, revision: 1, revision_entry: revision]
      Phoenix.LiveView.send_update(view.pid, Form, load)
      settle(view)
      assert at(view, 0) == []
    end

    test "locked, takes nothing and is saved as it was", c do
      [quay, _, reef] = c.images
      [one | _] = stops(c.tour)
      Repo.update!(Ecto.Changeset.change(one, photos_id: gallery(hd(c.users), [{quay, "First"}]).id))
      a = open_tour(c.conns.a, c.tour)
      b = open_tour(c.conns.b, c.tour, "locked_photos")
      pick(b, reef, trigger(b, one))
      assert at(b, 0) == [{quay.id, "First"}]
      pick(a, reef, trigger(a, one))
      path = @stops ++ ["0", "label"]
      params = b |> render() |> form_params(@tour) |> put_in(path, "Uno") |> Map.put("_target", path)
      b |> with_target(cid_of(b, "#tour_form-el")) |> render_hook("validate", with_operation(params, b))
      assert at(b, 0) == [{quay.id, "First"}]
      save_tour(b)
      one = Repo.reload!(one)
      assert {one.label, stored_pictures(one)} == {"Uno", [{quay.id, "First"}]}
      save_tour(a)
      assert stored_pictures(one) == [{quay.id, "First"}, {reef.id, nil}]
    end

    for form <- ["cards", "grid_cards"] do
      @tag form: form
      test "on a transformer's card is the same gallery (#{form})", c do
        [quay, ferry, _] = c.images
        a = open_tour(c.conns.a, c.tour, c.form)
        b = open_tour(c.conns.b, c.tour)
        [one | _] = stops(c.tour)
        if c.form == "grid_cards", do: open_card(a, one)
        pick(a, quay, trigger(a, one))
        await(fn -> at(b, 0) == [{quay.id, nil}] end)
        deliver(a, "u1", ferry, upload_target(a, trigger(a, one)))
        await(fn -> at(b, 0) == [{quay.id, nil}, {ferry.id, nil}] end)
        [first, _] = keys(b, trigger(b, one))
        alt(a, first, "On the card", trigger(a, one))
        await(fn -> hd(at(b, 0)) == {quay.id, "On the card"} end)
        move(b, Enum.reverse(keys(b, trigger(b, one))), trigger(b, one))
        await(fn -> keys(a, trigger(a, one)) == keys(b, trigger(b, one)) end)
        save_cards(a)
        assert stored_pictures(Repo.reload!(one)) == [{ferry.id, nil}, {quay.id, "On the card"}]
      end
    end

    defp open_card(view, %{id: id}) do
      view |> element("#transformer-item-#{id} button[phx-click*=toggle_entry]") |> render_click()
      settle(view)
    end

    # Where the browser says an upload goes (`UploadTrigger.uploadTarget`)
    defp upload_target(view, trigger) do
      page = view |> render() |> Floki.parse_document!()
      hook = Floki.find(page, trigger)
      around = for row <- Floki.find(page, "[data-row-key]"), Floki.find(row, trigger) != [], do: row
      [path] = Floki.attribute(hook, "data-path")

      key =
        Enum.concat(Floki.attribute(hook, "data-row-key"), around |> Enum.reverse() |> Floki.attribute("data-row-key"))

      %{"path" => Jason.decode!(path), "row_key" => List.first(key)}
    end
  end

  describe "the gallery's own form" do
    @objects "figure.gallery-object"

    test "orders its pictures for both editors", c do
      [quay, ferry, reef] = c.images
      gallery = Repo.get!(Gallery, c.entry.photos_id)

      [a, b] =
        for conn <- [c.conns.a, c.conns.b] do
          {view, _} = live_form(conn, "/admin/assets/galleries/update/#{gallery.id}", "gallery_form")
          view
        end

      own_keys = fn view ->
        view |> render() |> Floki.parse_document!() |> Floki.find(@objects) |> Floki.attribute("data-key")
      end

      [first, second, last] = own_keys.(a)
      send(a.pid, {:asset_ready, %{"kind" => "resource_gallery", "component_id" => "x"}, reef})
      hook(b, "reposition", %{"order" => [last, first, second]}, @objects)
      hook(a, "select_image", %{"id" => reef.id}, @objects)
      hook(a, "remove_object", %{"key" => first}, @objects)
      for view <- [a, b], do: await(fn -> match?([^last, ^second, _], own_keys.(view)) end)
      a |> with_target(cid_of(a, "#gallery_form-el")) |> render_hook("save_redirect_target", %{})
      a |> element("#gallery_form_form") |> render_submit()
      settle(a)

      assert Enum.map(objects(gallery.id), &{&1.image_id, &1.config["alt"]}) == [
               {quay.id, "Last"},
               {ferry.id, "Second"},
               {reef.id, nil}
             ]

      assert Enum.map(objects(gallery.id), & &1.sequence) == [0, 1, 2]
    end
  end
end

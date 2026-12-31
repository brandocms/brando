defmodule BrandoAdmin.TransformerUploadStatesTest do
  # What becomes of a file on its way to a transformer's card: to a new card,
  # or to replace what a card has. Its row is saved, by its editor or another,
  # while the file travels; it arrives, is refused, or comes back to a form
  # that has mounted again. Videos go to a provider, here Bunny, whose upload
  # URL is made before the file is sent.
  use Brando.LiveCase, async: true

  @moduletag :capture_log

  import Brando.Test.Combinations

  import Brando.TransformerForms,
    only: [add_row: 2, await: 1, open_tab: 4, save: 1, save: 2, transformer: 1, transformer_target: 1]

  alias Brando.SyncTest
  alias Brando.SyncTest.ArticleItem
  alias Brando.Videos.Uploaders.Bunny
  alias Brando.Videos.Video
  alias BrandoAdmin.Components.Form.Transformer

  @form {"/admin/articles/update/:id/mixed_items", "article_form", "article"}

  setup %{conn: conn, current_user: me} do
    put_test_env(:default_video_upload_strategy, :bunny)
    put_test_env(Bunny, api_key: "key", library_id: "77", req_options: [plug: {Req.Test, Bunny}])

    Req.Test.stub(Bunny, fn conn -> Req.Test.json(conn, %{"guid" => Ecto.UUID.generate(), "videoLibraryId" => 77}) end)

    old = Factory.insert(:video, title: "Old")
    items = [%{label: "A", sequence: 0, clip_id: old.id}, %{label: "B", sequence: 1}]
    attrs = %{title: "Rows", slug: "rows", language: "en", status: "published", items: items}
    {:ok, article} = SyncTest.create_article(attrs, me)

    [b, third] =
      for _ <- 1..2 do
        other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
        log_in_user(Phoenix.ConnTest.build_conn(), other)
      end

    %{article: article, a_conn: conn, b_conn: b, third_conn: third, old: old}
  end

  defp open(conn, article, tab), do: open_tab(conn, article, @form, tab)

  defp hook(form, event, params), do: form |> transformer_target() |> render_hook(event, params)

  defp card(form, label), do: Enum.find(transformer(form).items, &(&1.entry.label == label))
  defp file(ref, kind), do: %{"ref" => ref, "filename" => "#{ref}.#{kind}", "size" => 10, "kind" => kind}

  defp replace(form, label, ref, kind) do
    %{dom_id: dom_id, key: key} = card(form, label)
    hook(form, "register_replacement", %{"dom_id" => dom_id, "file" => file(ref, kind)})
    key
  end

  # The browser asks for the provider's URL when the file's turn comes, and
  # says when the file is there (`:done`), and which row it was for
  defp request_url(form, ref, row_key \\ nil) do
    request = %{"request_ref" => ref, "filename" => "#{ref}.mp4", "size" => 10, "mime_type" => "video/mp4"}
    hook(form, "get_video_upload_url", request)
    assert_push_event(form.view, "video_upload_url_ready", %{request_ref: ^ref, video_id: id, upload_token: token}, 5_000)
    done = %{"request_ref" => ref, "upload_token" => token}
    %{id: id, done: if(row_key, do: Map.put(done, "row_key", row_key), else: done)}
  end

  # The sticky UploadManager hands a finished upload to the transformer
  defp deliver(form, ref, asset, row_key) do
    send_delivery(form.view.pid, transformer(form).id, ref, asset, row_key)
    settle(form.view)
  end

  defp send_delivery(pid, id, ref, asset, row_key \\ nil) do
    params = [id: id, event: "upload_complete", ref: ref, row_key: row_key, asset: asset]
    Phoenix.LiveView.send_update(pid, Transformer, params)
  end

  # Another video from the picker for a card, or none (nil)
  defp choose(form, label, video) do
    card = %{"dom_id" => card(form, label).dom_id, "kind" => "video"}
    if video, do: hook(form, "pick_asset", card), else: hook(form, "clear_asset", card)
    if video, do: hook(form, "select_video", %{"id" => video.id})
  end

  # Each card's label and what it shows, and each stored row's
  defp shown(form), do: Enum.map(transformer(form).items, &media(&1.entry))
  defp media(row), do: {row.label, row.cover_id, row.clip_id}

  defp stored(article) do
    import Ecto.Query, only: [from: 2]

    from(i in ArticleItem, where: i.article_id == ^article.id, order_by: [i.sequence, i.id])
    |> Repo.all()
    |> Enum.map(&media/1)
  end

  # Both forms, the entry once saved, and a form opened after that
  defp ends_with(c, forms, rows) do
    for form <- forms, do: await(fn -> shown(form) == rows end)
    save(hd(forms))
    assert stored(c.article) == rows
    for form <- forms, do: await(fn -> shown(form) == rows end)
    assert shown(open(c.third_conn, c.article, "third")) == rows
  end

  describe "a card saved for the first time while a file replaces its asset" do
    for {[saver, kind, again?], more?} <- combinations([[:a, :b], [:image, :video], [false, true]]) do
      @tag saver: saver, kind: kind, again?: again?, every_combination: more?
      test "gets the #{kind} when it lands, saved by #{saver}#{if again?, do: ", in a form mounted again"}", c do
        [a, b] = [open(c.a_conn, c.article, "a"), open(c.b_conn, c.article, "b")]
        add_row(a, "New")
        await(fn -> card(b, "New") != nil end)
        key = replace(a, "New", "tf-new", to_string(c.kind))
        video = if c.kind == :video, do: request_url(a, "tf-new", key)

        save(if c.saver == :a, do: a, else: b)
        await(fn -> card(a, "New").entry.id != nil end)
        refute_push_event(a.view, "transformer:abort_upload", %{}, 50)
        assert %{ref: "tf-new"} = card(a, "New").replacing
        if c.again?, do: kill_live(a.view)
        a = if c.again?, do: open(c.a_conn, c.article, "a"), else: a

        row =
          if c.kind == :image do
            image = Factory.insert(:image)
            deliver(a, "tf-new", image, key)
            {"New", image.id, nil}
          else
            hook(a, "video_upload_complete", video.done)
            {"New", nil, video.id}
          end

        ends_with(c, [a, b], [{"A", nil, c.old.id}, {"B", nil, nil}, row])
        assert card(a, "New").replacing == nil
      end
    end
  end

  describe "a provider's video dropped on a card" do
    setup c do
      [a, b] = [open(c.a_conn, c.article, "a"), open(c.b_conn, c.article, "b")]
      key = replace(a, "A", "tf-a", "video")
      %{a: a, b: b, key: key, before: [{"A", nil, c.old.id}, {"B", nil, nil}]}
    end

    test "is the row's once it has arrived, and not before", c do
      video = request_url(c.a, "tf-a", c.key)
      hook(c.a, "video_upload_progress", %{"request_ref" => "tf-a", "percentage" => 40})
      assert %{progress: 40} = card(c.a, "A").replacing
      assert shown(c.a) == c.before

      # A colleague saves the entry meanwhile
      save(c.b)
      assert stored(c.article) == c.before
      assert shown(c.b) == c.before

      hook(c.a, "video_upload_complete", video.done)
      ends_with(c, [c.a, c.b], [{"A", nil, video.id}, {"B", nil, nil}])
    end

    for {name, event, params, said} <- [
          {"that fails", "upload_error", %{"error" => "Connection lost"}, "Connection lost"},
          {"that is cancelled", "cancel_replacement", %{}, nil},
          {"that the server can't complete", "video_upload_complete", %{"upload_token" => "forged"},
           "The video was uploaded, but could not be added here."}
        ] do
      @tag event: event, params: params, said: said
      test "#{name} leaves the video there was", c do
        request_url(c.a, "tf-a", c.key)
        hook(c.a, c.event, Map.merge(c.params, %{"request_ref" => "tf-a", "dom_id" => card(c.a, "A").dom_id}))
        assert card(c.a, "A").replacing == nil
        said = c.said
        if said, do: assert_push_event(c.a.view, "b:alert", %{type: "error", message: ^said})
        ends_with(c, [c.a, c.b], c.before)
      end
    end

    # LiveView's connection drops while the browser goes on sending the file
    for {name, asked} <- [{"after its URL was made", :before}, {"before its URL was made", :after}] do
      @tag asked: asked
      test "reaches its row in a form that has mounted again #{name}", c do
        video = if c.asked == :before, do: request_url(c.a, "tf-a", c.key)
        kill_live(c.a.view)
        a = open(c.a_conn, c.article, "a")
        video = video || request_url(a, "tf-a", c.key)
        assert shown(a) == c.before
        hook(a, "video_upload_progress", %{"request_ref" => "tf-a", "percentage" => 90})
        hook(a, "video_upload_complete", video.done)
        ends_with(c, [a, c.b], [{"A", nil, video.id}, {"B", nil, nil}])
      end
    end

    # Removed by a colleague, or saved and the session that knew both its
    # names gone
    for {name, gone} <- [{"its row is gone", :removed}, {"nobody knows its row by that name", :renamed}] do
      @tag gone: gone
      test "adds no row in a form that has mounted again, when #{name}, and says so", c do
        video = request_url(c.a, "tf-a", c.key)
        kill_live(c.a.view)
        if c.gone == :removed, do: hook(c.b, "remove_entry", %{"dom_id" => card(c.b, "A").dom_id})
        done = if c.gone == :renamed, do: %{video.done | "row_key" => "new-a"}, else: video.done
        a = open(c.a_conn, c.article, "a")
        hook(a, "video_upload_complete", done)
        gone = "The upload is in the library. Its row was removed while it uploaded, so it was not added to the form."
        assert_reply(a.view, %{error: ^gone})
        assert_push_event(a.view, "b:toast", %{message: ^gone})
        assert Repo.get!(Video, video.id)
        ends_with(c, [a, c.b], if(c.gone == :removed, do: [{"B", nil, nil}], else: c.before))
      end
    end

    # A page from before this version doesn't say which row, which had the
    # video from the start
    test "adds no row beside one that holds it", c do
      video = request_url(c.a, "tf-a")
      Repo.get_by!(ArticleItem, label: "A") |> Ecto.Changeset.change(clip_id: video.id) |> Repo.update!()
      kill_live(c.a.view)
      a = open(c.a_conn, c.article, "a")
      hook(a, "video_upload_complete", video.done)
      assert shown(a) == [{"A", nil, video.id}, {"B", nil, nil}]
    end
  end

  # Large files take minutes, and the card can be given something else by then
  describe "a file for a card that has been changed" do
    @changed "The upload is in the library. Its card was changed while it uploaded, so it was not added to the form."

    for {[kind, chosen], more?} <- combinations([[:image, :video], [:another, :nothing]]) do
      @tag kind: kind, chosen: chosen, every_combination: more?
      test "to #{chosen}, by a colleague, stays in the library as the #{kind} it is, and says so", c do
        [a, b] = [open(c.a_conn, c.article, "a"), open(c.b_conn, c.article, "b")]
        key = replace(a, "A", "tf-a", to_string(c.kind))
        video = if c.kind == :video, do: request_url(a, "tf-a", key)
        chosen = if c.chosen == :another, do: Factory.insert(:video)
        choose(b, "A", chosen)
        rows = [{"A", nil, chosen && chosen.id}, {"B", nil, nil}]
        await(fn -> shown(a) == rows end)
        assert %{ref: "tf-a"} = card(a, "A").replacing
        image = Factory.insert(:image)
        land = &if(video, do: hook(&1, "video_upload_complete", video.done), else: deliver(&1, "tf-a", image, key))

        land.(a)
        ends_with(c, [a, b], rows)
        assert card(a, "A").replacing == nil
        assert_push_event(a.view, "b:toast", %{message: @changed})
        if video, do: assert_reply(a.view, %{error: @changed})
        if video, do: assert(Repo.get!(Video, video.id))

        # The browser got no answer, and says it again to a form that has
        # mounted since
        kill_live(a.view)
        a = open(c.a_conn, c.article, "a")
        land.(a)
        ends_with(c, [a, b], rows)
      end

      @tag kind: kind, chosen: chosen, every_combination: more?
      test "to #{chosen}, by its own editor, was given up then: the #{kind} changes nothing", c do
        a = open(c.a_conn, c.article, "a")
        key = replace(a, "A", "tf-a", to_string(c.kind))
        video = if c.kind == :video, do: request_url(a, "tf-a", key)
        chosen = if c.chosen == :another, do: Factory.insert(:video)
        choose(a, "A", chosen)
        replacing = card(a, "A").replacing

        # It was on its way already
        if video,
          do: hook(a, "video_upload_complete", video.done),
          else: deliver(a, "tf-a", Factory.insert(:image), key)

        ends_with(c, [a], [{"A", nil, chosen && chosen.id}, {"B", nil, nil}])
        assert replacing == nil
        assert_push_event(a.view, "transformer:abort_upload", %{ref: "tf-a"})
      end
    end
  end

  describe "a provider's video dropped beside the cards" do
    setup c do
      [a, b] = [open(c.a_conn, c.article, "a"), open(c.b_conn, c.article, "b")]
      hook(a, "register_batch", %{"files" => [file("tf-new", "video")]})
      %{a: a, b: b, before: [{"A", nil, c.old.id}, {"B", nil, nil}]}
    end

    test "is a row once it has arrived, and not before", c do
      video = request_url(c.a, "tf-new")
      assert shown(c.b) == c.before
      hook(c.a, "video_upload_complete", video.done)
      ends_with(c, [c.a, c.b], c.before ++ [{nil, nil, video.id}])
    end

    test "that the server can't complete is no row, and its card says so", c do
      request_url(c.a, "tf-new")
      hook(c.a, "video_upload_complete", %{"request_ref" => "tf-new", "upload_token" => "forged"})
      assert_reply(c.a.view, %{error: "The video was uploaded, but could not be added here."})
      assert %{pending: %{status: :error}} = List.last(transformer(c.a).items)
      assert render(c.a.view) =~ "The video was uploaded, but could not be added here."
      save(c.a)
      assert stored(c.article) == c.before
      assert shown(c.b) == c.before
    end

    test "is one row in a form that has mounted again, once it has arrived", c do
      kill_live(c.a.view)
      a = open(c.a_conn, c.article, "a")
      video = request_url(a, "tf-new")
      assert shown(a) == c.before
      hook(a, "video_upload_complete", video.done)
      ends_with(c, [a, c.b], c.before ++ [{nil, nil, video.id}])
    end
  end

  # The upload manager asks once the file has landed, and delivers the image the
  # library had where the upload went ("Use existing")
  describe "an image the library has already, dropped" do
    setup c do
      [upload, existing, other] = for _ <- 1..3, do: Factory.insert(:image, status: :processed)
      %{a: open(c.a_conn, c.article, "a"), upload: upload, existing: existing, other: other}
    end

    defp asset_ready(form, ref, image, target) do
      target = Map.merge(%{"kind" => "transformer_image", "component_id" => transformer(form).id, "ref" => ref}, target)
      send(form.view.pid, {:asset_ready, target, image})
      settle(form.view)
    end

    defp use_existing(c, ref, target \\ %{}),
      do: asset_ready(c.a, ref, c.existing, Map.put(target, "expected_asset_id", to_string(c.upload.id)))

    for saved? <- [false, true] do
      @tag saved?: saved?
      test "beside the cards, is the new card's#{if saved?, do: ", saved meanwhile"}", c do
        hook(c.a, "register_batch", %{"files" => [file("tf-new", "image")]})
        asset_ready(c.a, "tf-new", c.upload, %{})
        assert List.last(shown(c.a)) == {nil, c.upload.id, nil}
        if c.saved?, do: save(c.a)
        use_existing(c, "tf-new")
        ends_with(c, [c.a], [{"A", nil, c.old.id}, {"B", nil, nil}, {nil, c.existing.id, nil}])
      end
    end

    test "on a card, is that card's", c do
      key = replace(c.a, "B", "tf-b", "image")
      asset_ready(c.a, "tf-b", c.upload, %{"row_key" => key})
      use_existing(c, "tf-b", %{"row_key" => key})
      ends_with(c, [c.a], [{"A", nil, c.old.id}, {"B", c.existing.id, nil}])
    end

    test "leaves a card that shows another image by then", c do
      key = replace(c.a, "B", "tf-b", "image")
      asset_ready(c.a, "tf-b", c.upload, %{"row_key" => key})
      hook(c.a, "pick_asset", %{"dom_id" => card(c.a, "B").dom_id, "kind" => "image"})
      hook(c.a, "select_image", %{"id" => c.other.id})
      await(fn -> List.last(shown(c.a)) == {"B", c.other.id, nil} end)
      use_existing(c, "tf-b", %{"row_key" => key})
      ends_with(c, [c.a], [{"A", nil, c.old.id}, {"B", c.other.id, nil}])
    end

    test "adds no card for one that is removed by then", c do
      hook(c.a, "register_batch", %{"files" => [file("tf-new", "image")]})
      asset_ready(c.a, "tf-new", c.upload, %{})
      hook(c.a, "remove_entry", %{"dom_id" => List.last(transformer(c.a).items).dom_id})
      use_existing(c, "tf-new")
      ends_with(c, [c.a], [{"A", nil, c.old.id}, {"B", nil, nil}])
    end
  end

  # The create stays on the form, which then shows the stored entry
  test "a file on its way to a new entry's card is the card's after the first save", c do
    tab = %{"brando_tab" => "reel", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    {view, _} = c.a_conn |> put_connect_params(tab) |> live_form("/admin/reels/create", "reel_form")
    form = %{view: view, id: "reel_form", singular: "reel"}
    await(fn -> Brando.TransformerForms.form_assigns(view, "reel_form").tab_editing? end)
    add_row(form, "New")
    key = replace(form, "New", "tf-new", "image")
    save(form, [{["reel", "title"], "Reel"}])
    assert %{replacing: %{ref: "tf-new"}, entry: %{id: id}} = card(form, "New")
    assert is_integer(id)
    image = Factory.insert(:image)
    deliver(form, "tf-new", image, key)
    save(form)
    assert %{label: "New", cover_id: cover_id} = Repo.get!(ArticleItem, id)
    assert cover_id == image.id
  end

  describe "files dropped together" do
    for order <- [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]], together? <- [true, false] do
      @tag order: order, together?: together?, every_combination: order != [1, 2, 0]
      test "are rows in the order they were dropped, landing #{inspect(order)}#{if together?, do: " at once"}", c do
        a = open(c.a_conn, c.article, "a")
        refs = for name <- ~w(a b c), do: "tf-#{name}"
        images = for _ <- refs, do: Factory.insert(:image)
        hook(a, "register_batch", %{"files" => Enum.map(refs, &file(&1, "image"))})
        id = transformer(a).id

        # At once: the form has drawn none of them before the last has landed
        if c.together?, do: :sys.suspend(a.view.pid)

        for at <- c.order do
          send_delivery(a.view.pid, id, Enum.at(refs, at), Enum.at(images, at))
          if not c.together?, do: settle(a.view)
        end

        if c.together?, do: :sys.resume(a.view.pid)
        settle(a.view)
        ends_with(c, [a], [{"A", nil, c.old.id}, {"B", nil, nil} | Enum.map(images, &{nil, &1.id, nil})])
      end
    end
  end

  test "the video of a failed upload is a library video, in no row", c do
    a = open(c.a_conn, c.article, "a")
    hook(a, "register_batch", %{"files" => [file("tf-new", "video")]})
    video = request_url(a, "tf-new")
    hook(a, "upload_error", %{"request_ref" => "tf-new", "error" => "Connection lost"})
    assert %{pending: %{status: :error, error: "Connection lost"}} = List.last(transformer(a).items)
    assert Repo.get!(Video, video.id)
    save(a)
    assert stored(c.article) == [{"A", nil, c.old.id}, {"B", nil, nil}]
  end
end

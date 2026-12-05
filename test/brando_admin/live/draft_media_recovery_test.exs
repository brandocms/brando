defmodule BrandoAdmin.DraftMediaRecoveryTest do
  # An entry's own media fields in its recovery copies: image, file and video
  # fields and a mixed gallery are captured as the browser serializes the
  # form, restored after a reopen and saved, without a new asset. These were
  # browser tests in e2e/playwright/tests/pages/draft-media.spec.js, which
  # keeps the browser's capture of a field after an upload. The server rules
  # for block media are in test/brando/drafts/media_test.exs.
  use Brando.LiveCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form

  @form "#article_form_form"

  setup %{current_user: user} do
    {:ok, article} =
      SyncTest.create_article(%{title: "Media", slug: "media", language: "en", status: "published"}, user)

    %{article: article, path: "/admin/articles/update/#{article.id}/media"}
  end

  defp open(%{conn: conn, path: path}) do
    {view, _html} = live_form(conn, path, "article_form")
    view
  end

  # What the upload manager, or a field's remove button, sends the form
  defp send_form(view, message) do
    Phoenix.LiveView.send_update(view.pid, Form, [id: "article_form"] ++ message)
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp deliver(view, type, field, asset),
    do: send_form(view, event: "entry_field_upload_complete", asset_type: type, field: field, path: [], asset: asset)

  defp params(view), do: view |> render() |> form_params(@form) |> Map.fetch!("article")

  # The form's hook capturing the form as the browser serializes it
  defp capture(view, main \\ nil) do
    main = Plug.Conn.Query.encode(%{"article" => main || params(view)})
    generation = System.unique_integer([:positive])

    view
    |> with_target(cid_of(view, "#article_form-el"))
    |> render_hook("draft_capture", %{"main" => main, "blocks" => %{}, "generation" => generation, "request_id" => 1})

    assert_push_event(view, "b:draft-saved", %{generation: ^generation}, 10_000)
  end

  # Reloads the entry and restores the copy its notice offers
  defp restore(c, view) do
    kill_live(view)
    view = open(c)
    view |> element("[data-testid=draft-notice] button[phx-click=draft_open]") |> render_click()
    view |> element("[data-testid=draft-panel] button[phx-click=draft_restore]") |> render_click()
    refute has_element?(view, "[data-testid=draft-panel]")
    view
  end

  # The first submit asks the browser for the form (`b:submit`), the second saves
  defp save(view) do
    view |> form(@form) |> render_submit(%{})
    assert_push_event(view, "b:submit", %{}, 2_000)
    view |> form(@form) |> render_submit(%{})
    assert_redirect(view, 3_000)
  end

  defp unsettled_copies(article),
    do: Repo.all(from d in Brando.Drafts.EntryDraft, where: d.entry_id == ^article.id and is_nil(d.resolved_at))

  defp asset_counts,
    do:
      Map.new(
        [
          images: Brando.Images.Image,
          files: Brando.Files.File,
          videos: Brando.Videos.Video,
          galleries: Brando.Galleries.Gallery
        ],
        fn {key, schema} -> {key, Repo.aggregate(schema, :count)} end
      )

  defp field_ids(view) do
    params = params(view)
    for field <- ~w(cover_id pdf_id clip_id), do: params[field] |> to_id()
  end

  defp saved_ids(article) do
    article = Repo.get!(Article, article.id)
    [article.cover_id, article.pdf_id, article.clip_id]
  end

  defp to_id(""), do: nil
  defp to_id(id), do: String.to_integer(id)

  # The gallery's objects as `{image_id, video_id}`, in the order shown
  defp gallery(view) do
    objects = get_in(params(view), ["photos", "gallery_objects"]) || %{}
    order = get_in(params(view), ["photos", "sort_gallery_object_ids"]) || Map.keys(objects)
    for index <- order, object = objects[index], do: {to_id(object["image_id"]), to_id(object["video_id"])}
  end

  defp saved_gallery(article) do
    Repo.all(
      from o in Brando.Galleries.GalleryObject,
        join: a in Article,
        on: a.photos_id == o.gallery_id,
        where: a.id == ^article.id,
        order_by: [o.sequence, o.id],
        select: {o.image_id, o.video_id}
    )
  end

  defp media(user) do
    [
      Factory.insert(:image, creator: user, status: :processed),
      Repo.insert!(%Brando.Files.File{filename: "guide.pdf", filesize: 1, config_target: "default"}),
      Factory.insert(:video, remote_id: "clip-#{System.unique_integer([:positive])}")
    ]
  end

  test "image, file and video fields recover a selection, a replacement and a removal, adding no asset", c do
    view = open(c)
    selected = [cover, pdf, clip] = media(c.current_user)
    deliver(view, :image, :cover, cover)
    deliver(view, :file, :pdf, pdf)
    deliver(view, :video, :clip, clip)
    capture(view)
    counts = asset_counts()

    view = restore(c, view)
    assert field_ids(view) == Enum.map(selected, & &1.id)
    save(view)
    assert saved_ids(c.article) == Enum.map(selected, & &1.id)
    assert asset_counts() == counts

    view = open(c)
    replacement = [cover, pdf, clip] = media(c.current_user)
    deliver(view, :image, :cover, cover)
    deliver(view, :file, :pdf, pdf)
    deliver(view, :video, :clip, clip)
    capture(view)
    counts = asset_counts()

    view = restore(c, view)
    assert field_ids(view) == Enum.map(replacement, & &1.id)
    save(view)
    assert saved_ids(c.article) == Enum.map(replacement, & &1.id)
    assert asset_counts() == counts

    view = open(c)
    for field <- [:cover, :pdf, :clip], do: send_form(view, event: "clear_entry_field_asset", field: field, path: [])
    capture(view)

    view = restore(c, view)
    assert field_ids(view) == [nil, nil, nil]
    save(view)
    assert saved_ids(c.article) == [nil, nil, nil]
    assert asset_counts() == counts
    assert unsettled_copies(c.article) == []
  end

  test "a mixed gallery recovers its order and a later deletion", c do
    view = open(c)
    first = Factory.insert(:image, creator: c.current_user, status: :processed)
    second = Factory.insert(:image, creator: c.current_user, status: :processed)
    video = Factory.insert(:video, remote_id: "gallery")
    deliver(view, :gallery, :photos, first)
    deliver(view, :gallery, :photos, second)
    deliver(view, :gallery_video, :photos, video)

    # The drag: the video first
    view
    |> with_target(cid_of(view, "[id$=-sortable-gallery-objects]"))
    |> render_hook("reposition", %{"order" => ["2", "0", "1"]})

    order = [{nil, video.id}, {first.id, nil}, {second.id, nil}]
    assert gallery(view) == order
    capture(view)
    counts = asset_counts()

    view = restore(c, view)
    assert gallery(view) == order
    save(view)
    assert saved_gallery(c.article) == order
    # The first save makes the gallery
    assert Map.take(asset_counts(), [:images, :videos]) == Map.take(counts, [:images, :videos])
    counts = asset_counts()

    view = open(c)
    view |> element(~s([id$=-sortable-gallery-objects] .gallery-object[data-index="0"] .delete-object)) |> render_click()
    assert gallery(view) == tl(order)
    capture(view)

    view = restore(c, view)
    assert gallery(view) == tl(order)
    save(view)
    assert saved_gallery(c.article) == tl(order)
    assert asset_counts() == counts
  end
end

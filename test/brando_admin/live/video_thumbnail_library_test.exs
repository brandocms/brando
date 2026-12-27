defmodule BrandoAdmin.VideoThumbnailLibraryTest do
  # The video drawer's "Select from library" sets the image picker up for the
  # video's thumbnail. Opened as another field had left it, a pick replaced
  # that field's image instead. This was a browser test in
  # e2e/playwright/tests/projects/video-thumbnail.spec.js; a copy ready after
  # the drawer moved on is in video_thumbnail_pick_test.exs.
  # Grouped, one at a time: the picker inserts the folders of the upload
  # paths (BrandoAdmin.Images.FolderBrowser), unique by path.
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.SyncTest.Article

  defp open_clip(ctx, attrs) do
    clip =
      Factory.insert(
        :video,
        Keyword.merge(
          [type: :mux, status: :ready, creator_id: ctx.current_user.id, meta: %{"mux" => %{"playback_id" => "film"}}],
          attrs
        )
      )

    {:ok, article} =
      Brando.SyncTest.create_article(
        %{title: "Clip", slug: "clip", language: "en", status: "published", clip_id: clip.id},
        ctx.current_user
      )

    {view, _html} = live_form(ctx.conn, "/admin/articles/update/#{article.id}/media", "article_form")
    view |> element("#article_clip-media button[phx-click*=open_video]") |> render_click()
    {view, clip}
  end

  test "a ready provider video without a shared cover previews its public frame", ctx do
    {view, _} = open_clip(ctx, [])
    assert has_element?(view, ~s(#video-drawer-preview img[src="https://image.mux.com/film/thumbnail.jpg"]))
  end

  for {label, attrs} <- [
        {"signed Mux", [meta: %{"mux" => %{"playback_policy" => "signed", "playback_id" => "film"}}]},
        {"processing Mux", [status: :processing]},
        {"unconfigured Bunny", [type: :bunny, meta: %{"bunny" => %{"video_guid" => "film"}}]}
      ] do
    test "the drawer keeps the placeholder for a #{label} video", ctx do
      put_test_env(Brando.Videos.Uploaders.Bunny, [])
      {view, _} = open_clip(ctx, unquote(Macro.escape(attrs)))
      assert has_element?(view, "#video-drawer-preview .video-drawer-placeholder")
      refute has_element?(view, "#video-drawer-preview img")
    end
  end

  test "a thumbnail-only save refreshes the ready video field and reopened drawer", ctx do
    before = Factory.insert(:image, status: :processed)

    thumbnail =
      Factory.insert(:image,
        creator: ctx.current_user,
        status: :processed,
        config_target: Brando.Assets.ConfigTarget.serialize({"image", Brando.Videos.Video, :thumbnail}),
        path: "images/videos/thumbnails/still.jpg",
        sizes: %{
          "small" => "images/small/still.jpg",
          "thumb" => "images/thumb/still.jpg",
          "medium" => "images/medium/still.jpg"
        }
      )

    {view, clip} = open_clip(ctx, thumbnail_id: before.id, title: "Film", caption: "Caption")
    view |> element("#video-drawer button[phx-click*=browse_video_thumbnail]") |> render_click()
    view |> element(~s(#image-picker .image-picker__image[data-id="#{thumbnail.id}"])) |> render_click()
    assert Repo.reload!(clip).thumbnail_id == thumbnail.id
    assert has_element?(view, ~s(#video-drawer-preview img[src*="still.jpg"]))
    view |> form("#video-drawer-form") |> render_submit()
    assert has_element?(view, ~s(#article_clip-media .media-field-preview img[src*="still.jpg"]))
    view |> element("#article_clip-media button[phx-click*=open_video]") |> render_click()
    assert has_element?(view, ~s(#video-drawer-preview img[src*="still.jpg"]))
  end

  test "a thumbnail picked from the library goes to the video, not the field the picker last served",
       %{conn: conn, current_user: user} do
    cover = Factory.insert(:image, creator: user, status: :processed)
    clip = Factory.insert(:video, creator_id: user.id)

    thumbnail =
      Factory.insert(:image,
        creator: user,
        status: :processed,
        config_target: Brando.Assets.ConfigTarget.serialize({"image", Brando.Videos.Video, :thumbnail}),
        path: "images/videos/thumbnails/still.jpg"
      )

    {:ok, article} =
      Brando.SyncTest.create_article(%{title: "Clip", slug: "clip", language: "en", status: "published"}, user)

    article = article |> Ecto.Changeset.change(cover_id: cover.id, clip_id: clip.id) |> Repo.update!()
    {view, _html} = live_form(conn, "/admin/articles/update/#{article.id}/media", "article_form")

    # The picker, opened for the cover and left
    view |> element("#article_cover-media button[phx-click*=browse_image]") |> render_click()

    view |> element("#article_clip-media button[phx-click*=open_video]") |> render_click()
    view |> element("#video-drawer button[phx-click*=browse_video_thumbnail]") |> render_click()
    view |> element(~s(#image-picker .image-picker__image[data-id="#{thumbnail.id}"])) |> render_click()

    assert Repo.get!(Brando.Videos.Video, clip.id).thumbnail_id == thumbnail.id
    assert has_element?(view, "#video-drawer .video-detail-thumbnail img")
    assert has_element?(view, ~s(#article_cover-media[data-asset-id="#{cover.id}"]))
    assert Repo.get!(Article, article.id).cover_id == cover.id

    # Opened again, the picker marks the thumbnail
    view |> element("#video-drawer button[phx-click*=browse_video_thumbnail]") |> render_click()
    assert has_element?(view, ~s(#image-picker .image-picker__image.selected[data-id="#{thumbnail.id}"]))
  end
end

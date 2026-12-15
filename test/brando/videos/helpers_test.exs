defmodule Brando.Videos.HelpersTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Brando.Videos.Helpers
  alias Brando.Videos.Video

  defp video(attrs), do: struct!(Video, attrs)

  test "get_playback_url for :external_file with source_url" do
    assert {:ok, "https://example.com/video.mp4"} =
             Helpers.get_playback_url(video(type: :external_file, source_url: "https://example.com/video.mp4"))
  end

  test "get_playback_url for :external_file without source_url" do
    assert {:error, :missing_source_url} =
             Helpers.get_playback_url(video(type: :external_file, source_url: nil))
  end

  test "get_playback_url for :upload without file falls back to remote_id" do
    assert {:ok, url} =
             Helpers.get_playback_url(video(type: :upload, remote_id: "videos/default/test.mp4"))

    assert url =~ "videos/default/test.mp4"
  end

  test "get_playback_url for :upload without file or remote_id" do
    assert {:error, :file_not_loaded} =
             Helpers.get_playback_url(video(type: :upload, file: nil, remote_id: nil))
  end

  test "get_playback_url for unsupported type" do
    assert {:error, :unsupported_type} =
             Helpers.get_playback_url(video(type: :unknown))
  end

  test "get_playback_url dispatches Bunny records to the Bunny provider" do
    bunny_video =
      video(
        type: :bunny,
        status: :ready,
        meta: %{"bunny" => %{"video_guid" => "video-guid"}}
      )

    assert {:error, :cdn_hostname_not_configured} = Helpers.get_playback_url(bunny_video)
  end

  test "get_playback_url dispatches ready Cloudflare records" do
    url = "https://customer.example.com/video-id/manifest/video.m3u8"

    cloudflare_video =
      video(
        type: :cloudflare,
        status: :ready,
        meta: %{"cloudflare" => %{"uid" => "video-id", "playback_hls" => url}}
      )

    assert {:ok, ^url} = Helpers.get_playback_url(cloudflare_video)
  end

  test "formats provider durations consistently" do
    assert Helpers.format_duration(0) == "00:00:00"
    assert Helpers.format_duration(3723.4) == "01:02:03"
  end

  describe "provider_thumbnail_url/1" do
    test "returns the provider's thumbnail, not the video's own image" do
      video =
        video(
          type: :mux,
          meta: %{"mux" => %{"playback_id" => "abc123"}},
          thumbnail: %Brando.Images.Image{path: "images/videos/thumbnails/thumb.jpg"}
        )

      assert Helpers.provider_thumbnail_url(video) == "https://image.mux.com/abc123/thumbnail.jpg"
    end

    test "derives one from an external file's Bunny stream URL" do
      video = video(type: :external_file, source_url: "https://vz-abc.b-cdn.net/0f1e2d3c/playlist.m3u8")
      assert Helpers.provider_thumbnail_url(video) == "https://vz-abc.b-cdn.net/0f1e2d3c/thumbnail.jpg"
    end

    test "returns nil while the provider is still encoding, and for a video it has no frame for" do
      assert Helpers.provider_thumbnail_url(
               video(type: :mux, status: :processing, meta: %{"mux" => %{"playback_id" => "x"}})
             ) ==
               nil

      assert Helpers.provider_thumbnail_url(video(type: :upload)) == nil
      assert Helpers.provider_thumbnail_url(nil) == nil
    end
  end

  describe "thumbnail_url/1" do
    test "the thumbnail and video poster use the public size of a private original" do
      image = %Brando.Images.Image{
        path: "brando-private/default/source/poster.jpg",
        sizes: %{"xlarge" => "brando-images/default/generation/xlarge/poster.jpg"}
      }

      video = video(type: :upload, remote_id: "videos/clip.mp4", thumbnail: image)
      src = "/media/brando-images/default/generation/xlarge/poster.jpg"
      html = render_component(&Brando.HTML.Video.video/1, %{video: video, opts: []})
      assert html =~ ~s(poster="#{src}")
      assert Helpers.thumbnail_url(video) == src
      assert Helpers.thumbnail_url(%{video | thumbnail: %{image | sizes: %{}}}) == nil
    end

    test "returns media URL for video with Image thumbnail" do
      result =
        Helpers.thumbnail_url(
          video(
            type: :upload,
            thumbnail: %Brando.Images.Image{path: "images/videos/thumbnails/thumb.jpg"}
          )
        )

      assert result =~ "images/videos/thumbnails/thumb.jpg"
    end

    test "returns Mux thumbnail URL for Mux video with playback_id" do
      result =
        Helpers.thumbnail_url(video(type: :mux, meta: %{"mux" => %{"playback_id" => "abc123"}}))

      assert result == "https://image.mux.com/abc123/thumbnail.jpg"
    end

    # The provider has no thumbnail yet: its URL would be a broken image
    test "returns nil for a provider video that is not ready" do
      for status <- [:uploading, :processing, :errored] do
        mux = video(type: :mux, status: status, meta: %{"mux" => %{"playback_id" => "abc123"}})
        assert Helpers.thumbnail_url(mux) == nil
      end
    end

    test "returns a thumbnail image set on the video before it is ready" do
      thumbnail = %Brando.Images.Image{path: "images/videos/thumbnails/thumb.jpg"}
      assert Helpers.thumbnail_url(video(type: :bunny, status: :processing, thumbnail: thumbnail)) =~ "thumb.jpg"
    end

    test "returns nil for Mux video without playback_id" do
      assert Helpers.thumbnail_url(video(type: :mux, meta: %{"mux" => %{}})) == nil
    end

    test "returns Cloudflare's webhook thumbnail URL" do
      url = "https://customer.example.com/video-id/thumbnails/thumbnail.jpg"

      assert Helpers.thumbnail_url(video(type: :cloudflare, meta: %{"cloudflare" => %{"thumbnail_url" => url}})) == url
    end

    test "returns nil for YouTube video" do
      assert Helpers.thumbnail_url(video(type: :youtube)) == nil
    end

    test "returns nil for Vimeo video" do
      assert Helpers.thumbnail_url(video(type: :vimeo)) == nil
    end

    test "returns nil for upload video without thumbnail" do
      assert Helpers.thumbnail_url(video(type: :upload, thumbnail: nil)) == nil
    end
  end

  describe "ratio_label/2" do
    test "reduces exact ratios, approximates near-common ones, else uses a decimal" do
      assert Helpers.ratio_label(1920, 1080) == "16:9"
      assert Helpers.ratio_label(720, 900) == "4:5"
      assert Helpers.ratio_label(1080, 1920) == "9:16"
      assert Helpers.ratio_label(1920, 1088) == "≈ 16:9"
      assert Helpers.ratio_label(1280, 536) == "2.39:1"
      assert Helpers.ratio_label(1.91, 1.0) == "1.91:1"
    end
  end

  describe "aspect_ratio_label/1" do
    test "prefers the set ratio, then the video's own size" do
      assert Helpers.aspect_ratio_label(%Video{aspect_ratio: "4/5", width: 1920, height: 1080}) == "4:5"
      assert Helpers.aspect_ratio_label(%Video{aspect_ratio: "720:900"}) == "4:5"
      assert Helpers.aspect_ratio_label(%Video{aspect_ratio: "wide", width: 1920, height: 1080}) == "16:9"
      assert Helpers.aspect_ratio_label(%Video{}) == nil
    end
  end
end

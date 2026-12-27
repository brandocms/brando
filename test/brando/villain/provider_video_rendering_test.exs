defmodule Brando.Villain.ProviderVideoRenderingTest do
  # A video block or ref holding a provider's video (Bunny, Mux, Cloudflare, a
  # Vimeo account) renders as `Brando.HTML.video/1` renders the record, with the
  # block's settings. The parser had clauses for YouTube, Vimeo, external files
  # and uploads only, and rendered every provider video as "".
  use ExUnit.Case, async: true
  use Brando.ConnCase

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Brando.Content
  alias Brando.Factory
  alias Brando.Utils
  alias Brando.Videos.Video
  alias Brando.Villain.Parser

  @guid "6f2c1a3e-1111-2222-3333-444455556666"

  # A site's parser that overrides `video_file_options/1`
  defmodule SiteParser do
    @moduledoc false
    use Brando.Villain.Parser

    def video_file_options(data), do: Keyword.put(super(data), :progress, true)
  end

  setup do
    put_test_env(Brando.Videos.Uploaders.Bunny, cdn_hostname: "vz-1.b-cdn.net")
    :ok
  end

  defp bunny(attrs \\ %{}) do
    struct(
      %Video{
        type: :bunny,
        status: :ready,
        width: 1080,
        height: 1350,
        meta: %{"bunny" => %{"video_guid" => @guid}}
      },
      attrs
    )
  end

  defp mux(attrs \\ %{}) do
    struct(
      %Video{
        type: :mux,
        status: :ready,
        width: 1920,
        height: 1080,
        meta: %{"mux" => %{"playback_id" => "abc123", "aspect_ratio" => "16:9"}}
      },
      attrs
    )
  end

  test "a ready Bunny video renders its stream, with Bunny's thumbnail as poster" do
    html = Parser.video(bunny(), [])

    assert html =~ "<video"
    assert html =~ ~s(https://vz-1.b-cdn.net/#{@guid}/playlist.m3u8)
    assert html =~ ~s(poster="https://vz-1.b-cdn.net/#{@guid}/thumbnail.jpg")
  end

  test "a ready Mux video renders its stream, with Mux's thumbnail as poster" do
    html = Parser.video(mux(), [])

    assert html =~ "<video"
    assert html =~ "https://stream.mux.com/abc123.m3u8"
    assert html =~ ~s(poster="https://image.mux.com/abc123/thumbnail.jpg")
  end

  test "the block's autoplay, loop and muted apply" do
    html = Parser.video(bunny(%{autoplay: true, loop: false, muted: true}), [])
    assert html =~ " autoplay"
    assert html =~ " muted"
    refute html =~ " loop"

    html = Parser.video(mux(%{autoplay: false, loop: true, controls: true}), [])
    refute html =~ " autoplay"
    assert html =~ " loop"
    assert html =~ " controls"
  end

  test "the block's poster wins over the provider's thumbnail" do
    html = Parser.video(bunny(%{poster: "https://example.com/poster.jpg"}), [])
    assert html =~ ~s(poster="https://example.com/poster.jpg")
  end

  test "Bunny and Mux show the video's Brando cover even when the query only preloaded the video" do
    cover = Factory.insert(:image, path: "images/interview.jpg")

    for video <- [bunny(), mux()], thumbnail <- [cover, video.thumbnail] do
      video = %{
        video
        | thumbnail: thumbnail,
          thumbnail_id: cover.id,
          title: "Interview",
          id: 7,
          inserted_at: ~N[2026-01-01 12:00:00]
      }

      html = Parser.video(video, [])

      assert Floki.attribute(Floki.parse_fragment!(html), "video[data-video]", "poster") == [
               "/media/images/interview.jpg"
             ]

      refute html =~ "thumbnail.jpg"
      assert Brando.JSONLD.Schema.VideoObject.build(video).thumbnailUrl =~ cover.sizes["xlarge"]
      assert Parser.video(%{video | poster: "/block.jpg"}, []) =~ ~s( poster="/block.jpg")
    end
  end

  test "a local image cannot make signed Mux playback public" do
    video =
      mux(%{
        thumbnail: Factory.insert(:image),
        meta: %{"mux" => %{"playback_policy" => "signed", "playback_id" => "private"}}
      })

    refute Parser.video(video, []) =~ "<video"
  end

  test "a video still at the provider renders the empty comment" do
    assert Parser.video(bunny(%{status: :uploading}), []) =~ "<!-- empty video component -->"
    assert Parser.video(mux(%{status: :processing}), []) =~ "<!-- empty video component -->"
  end

  test "a 4:5 Bunny video keeps its own shape, unless the block sets one" do
    assert Parser.video(bunny(), []) =~ "--aspect-ratio-division: 1080/1350;"
    assert Parser.video(bunny(%{aspect_ratio: "16/9"}), []) =~ "--aspect-ratio-division: 16/9;"
  end

  # Bunny's 16/9 is only a guess for a video of unknown size; it beat the
  # record's own width and height. A caller's ratio still wins.
  test "Brando.HTML.video gives a Bunny video its own shape, or the caller's" do
    render = fn video, opts ->
      render_component(&Brando.HTML.Video.video/1, video: video, opts: opts)
    end

    assert render.(bunny(), []) =~ "--aspect-ratio-division: 1080/1350;"
    assert render.(bunny(), aspect_ratio: "1/1") =~ "--aspect-ratio-division: 1/1;"
    assert render.(bunny(%{width: nil, height: nil}), []) =~ "--aspect-ratio-division: 16/9;"
  end

  test "a site's own video_file_options applies" do
    refute Parser.video(bunny(), []) =~ ~s(data-progress)
    assert Parser.video(bunny(), %{parser_module: SiteParser}) =~ ~s(data-progress)
  end

  defp render_video_ref(video, block_data) do
    user = Factory.insert(:random_user)

    {:ok, module} =
      Content.create_module(
        Factory.params_for(:module, %{
          code: "Video: {% ref refs.media %}",
          refs: [%{name: "media", uid: Utils.generate_uid(), data: %{type: "video", data: %{}}}]
        }),
        user
      )

    block = %{
      block: %{
        type: :module,
        module_id: module.id,
        uid: Utils.generate_uid(),
        vars: [],
        refs: [
          %{
            name: "media",
            description: nil,
            video_id: video.id,
            video: video,
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.VideoBlock{
              type: "video",
              data: struct(Brando.Villain.Blocks.VideoBlock.Data, block_data)
            }
          }
        ]
      }
    }

    Brando.Villain.parse([block], %Brando.Pages.Page{})
  end

  defp insert_bunny(attrs \\ []) do
    Factory.insert(
      :video,
      Keyword.merge(
        [
          creator: Factory.insert(:random_user),
          type: :bunny,
          status: :ready,
          remote_id: nil,
          source_url: nil,
          width: 1080,
          height: 1350,
          meta: %{"bunny" => %{"video_guid" => @guid}}
        ],
        attrs
      )
    )
  end

  test "a video ref with a ready Bunny video renders it, with the ref's settings" do
    parsed = render_video_ref(insert_bunny(), %{autoplay: true, loop: false})

    assert parsed =~ ~s(https://vz-1.b-cdn.net/#{@guid}/playlist.m3u8)
    assert parsed =~ " autoplay"
    refute parsed =~ " loop"
    assert parsed =~ "--aspect-ratio-division: 1080/1350;"
  end

  test "a video ref escapes the record's plain caption and keeps the ref's own markup" do
    parsed = render_video_ref(insert_bunny(caption: "<img src=x onerror=alert(1)>"), %{})
    refute parsed =~ "<img src=x"
    assert parsed =~ "<figcaption>&lt;img src=x onerror=alert(1)&gt;</figcaption>"

    video = insert_bunny(title: "pierre-case-2", caption: "Q&A <live>")
    parsed = render_video_ref(video, %{})
    assert parsed =~ "<figcaption>Q&amp;A &lt;live&gt;</figcaption>"

    upload = Factory.insert(:upload_video, creator: Factory.insert(:random_user), title: "Film & co")
    refute render_video_ref(upload, %{}) =~ "figcaption"

    parsed = render_video_ref(video, %{title: "<p><strong>Tour</strong> film</p>"})
    assert parsed =~ "<figcaption><p><strong>Tour</strong> film</p></figcaption>"
  end

  # The cover is stored as the image's id. It was a `PictureBlock.Data`
  # embed, which has held no path or sizes since refs moved to their own
  # table: a chosen cover was saved without its image and never rendered.
  test "a video ref's chosen cover renders over the video, from the image record" do
    image = Factory.insert(:image, width: 1600, height: 900)
    thumbnail = Factory.insert(:image, path: "images/shared.jpg")
    parsed = render_video_ref(insert_bunny(thumbnail: thumbnail), %{cover_image_id: image.id})

    [cover] = parsed |> Floki.parse_fragment!() |> Floki.find("[data-smart-video] [data-cover]")
    assert Floki.raw_html(cover) =~ image.sizes["small"]
    assert parsed =~ ~s( poster="/media/#{image.path}")
    refute parsed =~ thumbnail.path
  end

  test "a video ref whose cover image is gone renders without a cover" do
    image = Factory.insert(:image, path: "images/site/cover.jpg", deleted_at: DateTime.utc_now(:second))
    parsed = render_video_ref(insert_bunny(), %{cover_image_id: image.id})

    assert parsed =~ "playlist.m3u8"
    refute parsed =~ "data-cover"
  end

  test "a play button shows when autoplay is left unset" do
    assert Parser.video(bunny(%{play_button: true}), []) =~ "video-play-button"
    refute Parser.video(bunny(%{play_button: true, autoplay: true}), []) =~ "video-play-button"
  end

  test "a Vimeo account video without a file link gets the block's playback settings and size" do
    video = %Video{
      type: :vimeo_account,
      status: :ready,
      width: 1920,
      height: 1080,
      meta: %{"vimeo" => %{"video_id" => "123", "hash" => "abc"}}
    }

    html = Parser.video(%{video | autoplay: true, loop: false, aspect_ratio: "1/1"}, [])
    assert html =~ ~s(src="https://player.vimeo.com/video/123?h=abc&amp;dnt=1&amp;autoplay=1&amp;muted=1&amp;loop=0")
    assert html =~ ~s(width="1920")
    assert html =~ ~s(height="1920")

    # Vimeo's controls=0 hides its play button too: controls stay Vimeo's
    html = Parser.video(%{video | controls: false}, [])
    assert html =~ ~s(src="https://player.vimeo.com/video/123?h=abc&amp;dnt=1&amp;autoplay=0")
    refute html =~ "controls="

    # One dimension passed takes the other from the video's ratio
    html = render_component(&Brando.HTML.Video.video/1, video: video, opts: [width: 400])
    assert html =~ ~s(width="400")
    assert html =~ ~s(height="225")
  end

  # Markdown escapes the title itself; the figcaption's escaping stays out of it
  test "a video ref's title reaches the Markdown output escaped once" do
    user = Factory.insert(:random_user)
    upload = Factory.insert(:upload_video, creator: user, title: "Tom's film & co")

    {:ok, module} =
      Content.create_module(
        Factory.params_for(:module, %{
          code: "{% ref refs.media %}",
          refs: [%{name: "media", uid: Utils.generate_uid(), data: %{type: "video", data: %{}}}]
        }),
        user
      )

    block = %{
      type: :module,
      module_id: module.id,
      uid: Utils.generate_uid(),
      active: true,
      multi: false,
      children: [],
      vars: [],
      refs: [
        %{
          name: "media",
          description: nil,
          uid: Utils.generate_uid(),
          video_id: upload.id,
          video: upload,
          data: %Brando.Villain.Blocks.VideoBlock{type: "video", data: %Brando.Villain.Blocks.VideoBlock.Data{}}
        }
      ]
    }

    markdown = Brando.Villain.Markdown.render([%{block: block}], %Brando.Pages.Page{language: "en"})
    assert markdown =~ "Tom's film & co"
    refute markdown =~ "&amp;"
    refute markdown =~ "&#39;"

    # A caption cleared in the editor leaves `<p></p>`: the library title stands
    [ref] = block.refs
    cleared = %{ref | data: %{ref.data | data: %{ref.data.data | title: "<p></p>"}}}
    markdown = Brando.Villain.Markdown.render([%{block: %{block | refs: [cleared]}}], %Brando.Pages.Page{language: "en"})
    assert markdown =~ "Tom's film & co"
    refute markdown =~ "&lt;p&gt;"
  end

  # A caller's single dimension doesn't reshape the record
  test "Brando.HTML.video keeps a Bunny video's own ratio when one dimension is overridden" do
    render = fn video, opts ->
      render_component(&Brando.HTML.Video.video/1, video: video, opts: opts)
    end

    landscape = bunny(%{width: 1920, height: 1080})
    assert render.(landscape, width: 400) =~ "--aspect-ratio-division: 1920/1080;"
    assert render.(landscape, width: 400) =~ ~s(data-orientation="landscape")
    assert render.(landscape, width: 400) =~ ~s(width="400" height="225")
    assert render.(landscape, width: 400, height: 400) =~ "--aspect-ratio-division: 400/400;"
  end

  describe "quality" do
    @mp4s %{"has_mp4_fallback" => true, "available_resolutions" => "360p,480p,720p"}

    defp with_mp4s(video), do: %{video | meta: %{"bunny" => Map.put(@mp4s, "video_guid", @guid)}}

    defp html_video(video, opts), do: render_component(&Brando.HTML.Video.video/1, video: video, opts: opts)

    test "a fixed MP4 renders that file, from a template and from a block" do
      video = with_mp4s(bunny(%{quality: :mp4_720}))

      assert html_video(video, []) =~ ~s(data-src="https://vz-1.b-cdn.net/#{@guid}/play_720p.mp4")
      assert Parser.video(video, []) =~ ~s(data-src="https://vz-1.b-cdn.net/#{@guid}/play_720p.mp4")
    end

    test "automatic renders an autoplaying loop as the default MP4, and a video with controls as the stream" do
      loop = with_mp4s(bunny(%{autoplay: true}))
      assert Parser.video(loop, []) =~ "/play_720p.mp4"
      assert html_video(loop, []) =~ "/play_720p.mp4"

      watched = with_mp4s(bunny(%{autoplay: true, controls: true}))
      assert Parser.video(watched, []) =~ "/playlist.m3u8"
      assert html_video(watched, []) =~ "/playlist.m3u8"

      # A block's play button needs autoplay off to show
      assert Parser.video(with_mp4s(bunny(%{play_button: true})), []) =~ "/playlist.m3u8"
    end

    test "Brando.HTML.video and the parser render the same source for the same inputs" do
      for quality <- [nil | Brando.Videos.Playback.qualities()],
          {autoplay, controls} <- [{true, false}, {true, true}, {false, false}] do
        video = with_mp4s(bunny(%{quality: quality, autoplay: autoplay, controls: controls}))
        src = ~r/data-src="([^"]+)"/

        assert Regex.run(src, Parser.video(video, [])) ==
                 Regex.run(src, html_video(video, Parser.video_file_options(video))),
               "#{inspect(quality)}, autoplay #{autoplay}, controls #{controls}"
      end
    end

    test "an editor's quality on the record beats the template's, which applies where it is empty" do
      assert html_video(with_mp4s(bunny(%{quality: :hls})), quality: :mp4_360) =~ "/playlist.m3u8"
      assert html_video(with_mp4s(bunny()), quality: :mp4_360) =~ "/play_360p.mp4"
    end

    test "a missing resolution falls back to the next one down; no MP4 Fallback renders the stream" do
      assert html_video(with_mp4s(bunny(%{quality: :mp4_1080})), []) =~ "/play_720p.mp4"

      no_mp4s = bunny(%{quality: :mp4_720, meta: %{"bunny" => %{"video_guid" => @guid, "has_mp4_fallback" => false}}})
      assert html_video(no_mp4s, []) =~ "/playlist.m3u8"
    end

    test "a block's quality overrides the video's, and nil inherits it" do
      video = insert_bunny(quality: :mp4_480, meta: %{"bunny" => Map.put(@mp4s, "video_guid", @guid)})

      assert render_video_ref(video, %{}) =~ "/play_480p.mp4"
      assert render_video_ref(video, %{quality: :hls}) =~ "/playlist.m3u8"
      assert render_video_ref(video, %{quality: :mp4_360}) =~ "/play_360p.mp4"
    end

    test "a gallery object's quality overrides the video's, and nil inherits it" do
      video = with_mp4s(bunny(%{quality: :mp4_480}))

      [{:video, inherited}] = Parser.gallery_media(%{gallery_objects: [%{video: video, config: %{}}]})
      assert inherited.quality == :mp4_480

      [{:video, overridden}] = Parser.gallery_media(%{gallery_objects: [%{video: video, config: %{"quality" => "hls"}}]})
      assert html_video(overridden, []) =~ "/playlist.m3u8"
    end

    test "a Mux video plays its ready static rendition as an MP4, from a template and from a block" do
      renditions = [%{"id" => "r-1", "resolution" => "720p", "status" => "ready", "name" => "720p.mp4"}]
      video = mux(%{autoplay: true, meta: %{"mux" => %{"playback_id" => "abc123", "static_renditions" => renditions}}})

      assert html_video(video, []) =~ ~s(data-src="https://stream.mux.com/abc123/720p.mp4")
      assert Parser.video(video, []) =~ ~s(data-src="https://stream.mux.com/abc123/720p.mp4")
      assert html_video(%{video | controls: true}, []) =~ "https://stream.mux.com/abc123.m3u8"
      assert html_video(mux(%{autoplay: true}), []) =~ "https://stream.mux.com/abc123.m3u8"
    end

    test "the Liquid tag takes the template's quality" do
      context = Liquex.Context.new(%{"video" => with_mp4s(bunny())})
      html = Brando.Villain.parse_and_render(~s({% video video { quality: "mp4_360" } %}), context)

      assert html =~ "/play_360p.mp4"
    end
  end

  describe "the wrapper's quality and MP4 attributes" do
    @mp4s %{"has_mp4_fallback" => true, "available_resolutions" => "360p,480p,720p"}

    defp attribute(html, name) do
      {:ok, document} = Floki.parse_fragment(html)
      document |> Floki.attribute("[data-smart-video]", name) |> List.first()
    end

    defp playback_attributes(html),
      do: Map.new(~w(data-quality data-mp4-resolutions data-mp4-src-template), &{&1, attribute(html, &1)})

    defp bunny_with_mp4s(attrs \\ %{}),
      do: bunny(Map.put(attrs, :meta, %{"bunny" => Map.put(@mp4s, "video_guid", @guid)}))

    test "a Bunny video with MP4s carries the resolved quality, its resolutions and their URL" do
      assert playback_attributes(html_video(bunny_with_mp4s(%{autoplay: true}), [])) == %{
               "data-quality" => "auto",
               "data-mp4-resolutions" => "360,480,720",
               "data-mp4-src-template" => "https://vz-1.b-cdn.net/#{@guid}/play_{resolution}p.mp4"
             }
    end

    test "a Bunny video without MP4 Fallback carries the quality only" do
      video = bunny(%{meta: %{"bunny" => %{"video_guid" => @guid, "has_mp4_fallback" => false}}})

      assert playback_attributes(html_video(video, quality: :hls)) == %{
               "data-quality" => "hls",
               "data-mp4-resolutions" => nil,
               "data-mp4-src-template" => nil
             }
    end

    test "a Mux video carries its ready static renditions, or the quality only without them" do
      renditions = [
        %{"id" => "r-1", "resolution" => "720p", "status" => "ready", "name" => "720p.mp4"},
        %{"id" => "r-2", "resolution" => "1080p", "status" => "ready", "name" => "1080p.mp4"},
        %{"id" => "r-3", "resolution" => "highest", "status" => "ready", "name" => "highest.mp4"}
      ]

      video = mux(%{meta: %{"mux" => %{"playback_id" => "abc123", "static_renditions" => renditions}}})

      assert playback_attributes(html_video(video, [])) == %{
               "data-quality" => "auto",
               "data-mp4-resolutions" => "720,1080",
               "data-mp4-src-template" => "https://stream.mux.com/abc123/{resolution}p.mp4"
             }

      assert playback_attributes(html_video(mux(%{quality: :mp4_1080}), [])) == %{
               "data-quality" => "mp4_1080",
               "data-mp4-resolutions" => nil,
               "data-mp4-src-template" => nil
             }
    end

    test "an upload and a string source carry none of them" do
      upload = %Video{type: :upload, remote_id: "videos/clip.mp4", width: 640, height: 360}
      none = %{"data-quality" => nil, "data-mp4-resolutions" => nil, "data-mp4-src-template" => nil}

      assert playback_attributes(html_video(upload, [])) == none
      assert playback_attributes(html_video("https://example.com/clip.mp4", quality: :mp4_720)) == none
    end

    test "an editor's MP4 720 and automatic render the same video but for data-quality" do
      explicit = html_video(bunny_with_mp4s(%{autoplay: true, quality: :mp4_720}), [])
      auto = html_video(bunny_with_mp4s(%{autoplay: true}), [])

      assert attribute(explicit, "data-quality") == "mp4_720"
      assert attribute(auto, "data-quality") == "auto"
      assert attribute(explicit, "data-src") == "https://vz-1.b-cdn.net/#{@guid}/play_720p.mp4"
      assert String.replace(explicit, ~s(data-quality="mp4_720"), ~s(data-quality="auto")) == auto
    end

    test "the template's quality shows where the editor left it empty" do
      assert attribute(html_video(bunny_with_mp4s(), quality: :mp4_360), "data-quality") == "mp4_360"
      assert attribute(html_video(bunny_with_mp4s(%{quality: :hls}), quality: :mp4_360), "data-quality") == "hls"
    end

    test "a video block renders them, with the block's quality" do
      video = insert_bunny(quality: :mp4_480, meta: %{"bunny" => Map.put(@mp4s, "video_guid", @guid)})

      assert playback_attributes(render_video_ref(video, %{quality: :hls})) == %{
               "data-quality" => "hls",
               "data-mp4-resolutions" => "360,480,720",
               "data-mp4-src-template" => "https://vz-1.b-cdn.net/#{@guid}/play_{resolution}p.mp4"
             }

      assert attribute(Parser.video(bunny_with_mp4s(), []), "data-quality") == "auto"
    end
  end

  # Revision snapshots from before the field existed
  test "an old video struct without cover_image renders" do
    old = Map.delete(bunny(), :cover_image)
    assert Parser.video(old, []) =~ ~s(https://vz-1.b-cdn.net/#{@guid}/playlist.m3u8)

    # nor quality
    old = Map.delete(bunny(), :quality)
    assert Parser.video(old, []) =~ ~s(https://vz-1.b-cdn.net/#{@guid}/playlist.m3u8)
  end
end

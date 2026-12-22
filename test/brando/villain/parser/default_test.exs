defmodule Brando.Villain.ParserTest do
  use ExUnit.Case, async: true
  use BrandoIntegration.TestCase
  use Brando.ConnCase

  import __MODULE__.Parser

  test "header/2" do
    assert IO.iodata_to_binary(header(%{text: "Header"}, [])) == ~s(<h1>Header</h1>)
    assert IO.iodata_to_binary(header(%{text: "Header", level: "5"}, [])) == ~s(<h5>Header</h5>)

    assert header(%{text: "Header", level: "5", anchor: "test"}, []) ==
             ~s(<a name="test"></a><h5>Header</h5>)
  end

  test "text/2" do
    assert text(%{text: "**Some** text here.", type: "paragraph"}, []) ==
             ~s(**Some** text here.)

    assert text(%{text: "**Some** text here.", type: "lead"}, []) ==
             ~s(<div class=\"lead\">**Some** text here.</div>)

    assert text(%{text: "<h3>A header here</h3><p>Followed by some text</p>"}, []) ==
             "<h3>A header here</h3><p>Followed by some text</p>"

    assert text(%{text: ~s(<p class="lede">A styled paragraph</p>), type: "paragraph"}, []) ==
             ~s(<p class="lede">A styled paragraph</p>)
  end

  test "map/2" do
    assert map(%{embed_url: "https://nrk.no", source: :gmaps}, []) ==
             "<div class=\"map-wrapper\">\n         <iframe width=\"420\"\n                 height=\"315\"\n                 src=\"https://nrk.no\"\n                 frameborder=\"0\"\n                 allowfullscreen>\n         </iframe>\n       </div>"
  end

  test "html/2" do
    assert html(%{text: "<h1>test</h1>"}, []) == "<h1>test</h1>"
  end

  test "markdown/2" do
    assert markdown(%{text: "**Some** text\non two lines"}, []) ==
             "<p><strong>Some</strong> text<br />\non two lines</p>"
  end

  test "video/2 youtube" do
    assert video(%{remote_id: "asdf1234", type: :youtube, autoplay: false}, []) ==
             "<div class=\"video-wrapper video-embed\" data-orientation=\"landscape\" style=\"--aspect-ratio: 0.75\">\n         <iframe width=\"420\"\n                 height=\"315\"\n                 src=\"//www.youtube.com/embed/asdf1234?autoplay=0&controls=0&showinfo=0&rel=0\"\n                 frameborder=\"0\"\n                 allowfullscreen>\n         </iframe>\n       </div>"
  end

  test "video/2 vimeo" do
    assert video(%{remote_id: "asdf1234", type: :vimeo}, []) ==
             "<div class=\"video-wrapper video-embed\" data-orientation=\"landscape\" style=\"--aspect-ratio: 0.562\">\n         <iframe src=\"https://player.vimeo.com/video/asdf1234?dnt=1\"\n                 width=\"500\"\n                 height=\"281\"\n                 frameborder=\"0\"\n                 webkitallowfullscreen\n                 mozallowfullscreen\n                 allowfullscreen>\n         </iframe>\n       </div>"
  end

  test "video/2 youtube keeps start time from url" do
    html =
      video(
        %{
          remote_id: "asdf1234",
          type: :youtube,
          autoplay: false,
          url: "https://www.youtube.com/watch?v=asdf1234&t=2m45s"
        },
        []
      )

    assert html =~ "&start=165"
  end

  test "video/2 youtube omits start when url has no t param" do
    html =
      video(
        %{remote_id: "asdf1234", type: :youtube, autoplay: false, url: "https://youtu.be/asdf1234"},
        []
      )

    refute html =~ "&start="
  end

  test "video/2 vimeo falls back on nil dimensions without crashing" do
    html = video(%{remote_id: "asdf1234", type: :vimeo, width: nil, height: nil}, [])

    assert html =~ ~s(width="500")
    assert html =~ ~s(height="281")
  end

  test "video/2 vimeo parses string dimensions to integers" do
    html = video(%{remote_id: "asdf1234", type: :vimeo, width: "640", height: "360"}, [])

    assert html =~ ~s(width="640")
    assert html =~ ~s(height="360")
  end

  test "video/2 embeds take the shape of an aspect ratio override" do
    # A block's own aspect ratio wins over the shared video record's size, as
    # it does for file videos
    youtube =
      video(%{remote_id: "asdf1234", type: :youtube, autoplay: false, width: 640, height: 360, aspect_ratio: "4:3"}, [])

    assert youtube =~ "--aspect-ratio: 0.75\""

    vimeo = video(%{remote_id: "asdf1234", type: :vimeo, width: 640, height: 360, aspect_ratio: "9/16"}, [])
    assert vimeo =~ "--aspect-ratio: 1.7777777777777777\""
    assert vimeo =~ ~s(data-orientation="portrait")

    # Not a ratio: the record's size decides
    assert video(%{remote_id: "asdf1234", type: :vimeo, width: 640, height: 360, aspect_ratio: "wide"}, []) =~
             "--aspect-ratio: 0.5625\""
  end

  test "picture/2 without alt text is described by its caption's text" do
    picture = fn attrs -> :image |> Brando.Factory.build(Map.merge(%{alt: nil, credits: nil}, attrs)) |> picture([]) end

    html = picture.(%{title: "<h3>Burrata og ovnsbakt squash</h3>", credits: "Foto: Lett &amp; co"})
    assert html =~ ~s(alt="Burrata og ovnsbakt squash — Foto: Lett &amp; co")

    assert picture.(%{title: "Caption", alt: ""}) =~ ~s(alt="Caption")
    assert picture.(%{title: "Caption", alt: "Own alt"}) =~ ~s(alt="Own alt")
    assert picture.(%{title: nil}) =~ ~s(alt="")
  end

  test "video/2 file takes the shape of an aspect ratio override" do
    # The record is sized by the first block that used the file; a block of
    # another shape keeps the record's width and its own height, so the
    # attributes, orientation and placeholder agree with its style
    html =
      video(
        %{source_url: "my_video.mp4", type: :external_file, width: 1920, height: 1080, aspect_ratio: "1:1", cover: "svg"},
        []
      )

    assert html =~ ~s(width="1920" height="1920")
    assert html =~ ~s(data-orientation="portrait")
    assert html =~ "--aspect-ratio-division: 1/1"
    assert html =~ "height%3D%271920%27"

    # Not a ratio: the record's size decides
    assert video(%{source_url: "my_video.mp4", type: :external_file, width: 1920, height: 1080, aspect_ratio: "wide"}, []) =~
             ~s(width="1920" height="1080")
  end

  test "video/2 file" do
    assert video(
             %{
               play_button: false,
               source_url: "my_video.mp4",
               type: :external_file,
               width: 300,
               height: 300,
               autoplay: true,
               poster: false,
               preload: nil,
               opacity: 0,
               cover: "svg"
             },
             []
           ) ==
             "<div class=\"video-wrapper video-file\" data-smart-video data-orientation=\"portrait\" data-preload=\"my_video.mp4\" data-src=\"my_video.mp4\" data-autoplay data-loop data-muted style=\"--aspect-ratio: 1.0; --aspect-ratio-division: 300/300;\">\n  <video width=\"300\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"auto\" autoplay muted loop playsinline data-video style=\"--aspect-ratio: 1.0; --aspect-ratio-division: 300/300;\" data-src=\"my_video.mp4\">\n  </video>\n\n  <noscript>\n    <video width=\"300\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"metadata\" autoplay muted loop playsinline src=\"my_video.mp4\">\n    </video>\n  </noscript>\n\n  \n\n  \n    \n      \n         <div data-cover aria-hidden=\"true\">\n           <img\n             width=\"300\"\n             height=\"300\"\n             alt=\"\"\n             src=\"data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%27300%27%20height%3D%27300%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0%29%27%2F%3E\" />\n         </div>\n       \n    \n  \n  \n</div>"
  end

  test "video/2 file with caption" do
    assert video(
             %{
               play_button: false,
               source_url: "my_video.mp4",
               type: :external_file,
               width: 300,
               height: 300,
               autoplay: true,
               poster: false,
               preload: nil,
               opacity: 0,
               cover: "svg",
               title: "<p>This is a caption</p>"
             },
             []
           ) ==
             "<div class=\"video-wrapper video-file\" data-smart-video data-orientation=\"portrait\" data-preload=\"my_video.mp4\" data-src=\"my_video.mp4\" data-autoplay data-loop data-muted style=\"--aspect-ratio: 1.0; --aspect-ratio-division: 300/300;\">\n  <video width=\"300\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"auto\" autoplay muted loop playsinline data-video style=\"--aspect-ratio: 1.0; --aspect-ratio-division: 300/300;\" data-src=\"my_video.mp4\">\n  </video>\n\n  <noscript>\n    <video width=\"300\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"metadata\" autoplay muted loop playsinline src=\"my_video.mp4\">\n    </video>\n  </noscript>\n\n  \n\n  \n    \n      \n         <div data-cover aria-hidden=\"true\">\n           <img\n             width=\"300\"\n             height=\"300\"\n             alt=\"\"\n             src=\"data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%27300%27%20height%3D%27300%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0%29%27%2F%3E\" />\n         </div>\n       \n    \n  \n  <figcaption><p>This is a caption</p></figcaption>\n</div>"
  end

  # The parser reads the block's own `cover` attribute (default "false");
  # hardcoding `cover: :svg` would give every video block a cover it never
  # asked for.
  test "video/2 file honours the block's cover setting" do
    base = %{
      source_url: "my_video.mp4",
      type: :external_file,
      width: 300,
      height: 300,
      play_button: false,
      opacity: 0
    }

    refute video(base, []) =~ "data-cover"
    refute video(Map.put(base, :cover, "false"), []) =~ "data-cover"
    assert video(Map.put(base, :cover, "svg"), []) =~ "data-cover"
  end

  test "video/2 file passes the block's progress setting through to data-progress" do
    base = %{
      source_url: "my_video.mp4",
      type: :external_file,
      width: 300,
      height: 300,
      play_button: false
    }

    refute video(base, []) =~ "data-progress"
    assert video(Map.put(base, :progress, true), []) =~ "data-progress"
  end

  test "video/2 file renders a play button when autoplay is off" do
    base = %{
      source_url: "my_video.mp4",
      type: :external_file,
      width: 300,
      height: 300,
      autoplay: false
    }

    refute video(base, []) =~ "video-play-button"
    assert video(Map.put(base, :play_button, true), []) =~ "video-play-button"
  end

  # `loop` has no "unset" representation in the options list — a nil there reads
  # as an explicit value and would beat `Brando.HTML.Video`'s default of `true`.
  test "video/2 file honours loop and muted, defaulting to loop when unset" do
    base = %{
      source_url: "my_video.mp4",
      type: :external_file,
      width: 300,
      height: 300,
      play_button: false
    }

    assert video(base, []) =~ " loop"
    assert video(Map.put(base, :loop, true), []) =~ " loop"
    refute video(Map.put(base, :loop, false), []) =~ " loop"

    refute video(base, []) =~ " muted"
    assert video(Map.put(base, :muted, true), []) =~ " muted"
  end

  test "video/2 upload" do
    result =
      video(
        %{
          play_button: false,
          remote_id: "videos/default/my_video.mp4",
          type: :upload,
          width: 300,
          height: 300,
          autoplay: true,
          poster: false,
          preload: nil,
          opacity: 0
        },
        []
      )

    assert result =~ "video-wrapper"
    assert result =~ "videos/default/my_video.mp4"
    refute result =~ "TODO"
  end

  test "divider/2" do
    assert divider("whatever", []) == ~s(<hr>)
  end

  test "list/2" do
    assert list(
             %{
               id: "ul_id",
               class: "ul_class",
               rows: [
                 %{class: "test", value: "val here!"},
                 %{value: "val 2 here!"}
               ]
             },
             []
           ) ==
             "<ul id=\"ul_id\" class=\"ul_class\">\n  <li class=\"test\">\n  val here!\n</li>\n\n<li>\n  val 2 here!\n</li>\n\n</ul>\n"
  end

  describe "gallery/2 per-placement overrides" do
    # The admin writes title/alt/credits per gallery object, because the same
    # image can appear twice in one gallery with a different caption each time.
    # Those values were persisted but never reached the rendered markup.
    defp gallery_with(config) do
      image =
        Brando.Factory.build(:image,
          title: "Image title",
          alt: "Image alt",
          credits: "Image credits"
        )

      %Brando.Galleries.Gallery{
        gallery_objects: [
          %Brando.Galleries.GalleryObject{sequence: 0, image: image, config: config}
        ]
      }
    end

    test "an override replaces the image's own metadata" do
      html = gallery(%{type: :slideshow, gallery: gallery_with(%{"alt" => "Placement alt"})}, [])

      assert html =~ ~s(alt="Placement alt")
      refute html =~ ~s(alt="Image alt")
    end

    test "keys the placement does not override fall through to the image" do
      html = gallery(%{type: :slideshow, gallery: gallery_with(%{"alt" => "Placement alt"})}, [])

      assert html =~ "Image title"
      assert html =~ "Image credits"
    end

    test "an empty config leaves the image untouched" do
      html = gallery(%{type: :slideshow, gallery: gallery_with(%{})}, [])

      assert html =~ ~s(alt="Image alt")
      assert html =~ "Image title"
    end

    test "an empty string is not an override" do
      html = gallery(%{type: :slideshow, gallery: gallery_with(%{"alt" => ""})}, [])

      assert html =~ ~s(alt="Image alt")
    end

    # A parser that overrides gallery/2 — the normal way to change a project's
    # gallery markup — must be able to reach the same resolved media, or its
    # markup silently loses every override.
    test "gallery_media/1 hands a custom parser the overridden records" do
      gallery = gallery_with(%{"alt" => "Placement alt"})

      assert [{:image, image}] = Brando.Villain.Parser.gallery_media(gallery)
      assert image.alt == "Placement alt"
      assert image.title == "Image title"
    end

    test "gallery_media/1 tolerates a gallery with nothing loaded" do
      assert Brando.Villain.Parser.gallery_media(%{}) == []
    end

    # A placement caption is rich text and renders as markup; the image's own
    # title is plain text and is escaped.
    test "a placement caption renders as markup, the library title escaped" do
      html =
        gallery(%{type: :slideshow, gallery: gallery_with(%{"title" => "<p><strong>Placement</strong> caption</p>"})}, [])

      assert html =~ "<figcaption><p><strong>Placement</strong> caption</p>"

      image = Brando.Factory.build(:image, title: "Fish & chips <script>x</script>", alt: "a", credits: nil)
      plain = %Brando.Galleries.Gallery{gallery_objects: [%Brando.Galleries.GalleryObject{sequence: 0, image: image}]}
      html = gallery(%{type: :slideshow, gallery: plain}, [])

      assert html =~ "Fish &amp; chips &lt;script&gt;x&lt;/script&gt;"
      refute html =~ "<script>x</script>"
    end

    test "a library title that already holds markup is sanitized, not escaped" do
      image = Brando.Factory.build(:image, title: "<p>Legacy <em>rich</em></p><script>x</script>", alt: "a", credits: nil)
      gallery = %Brando.Galleries.Gallery{gallery_objects: [%Brando.Galleries.GalleryObject{sequence: 0, image: image}]}
      html = gallery(%{type: :slideshow, gallery: gallery}, [])

      assert html =~ "<p>Legacy <em>rich</em></p>"
      refute html =~ "<script>"
    end

    test "a gallery field uses a video's caption wherever the placement caption is empty" do
      video = Brando.Factory.build(:upload_video, title: "pierre-case-2", caption: "A & B")

      objects =
        for caption <- [nil, "<p>Here</p>", "<p></p>"] do
          %Brando.Galleries.GalleryObject{video: video, config: %{"title" => "Player title", "caption" => caption}}
        end

      html = gallery(%{type: :gallery, gallery: %Brando.Galleries.Gallery{gallery_objects: objects}}, [])
      captions = html |> Floki.parse_fragment!() |> Floki.find("figcaption")
      assert Enum.map(captions, &Floki.text/1) == ["A & B", "Here", "A & B"]
    end

    test "the same image can carry different metadata in two placements" do
      image = Brando.Factory.build(:image, title: nil, alt: "shared", credits: nil)

      gallery = %Brando.Galleries.Gallery{
        gallery_objects: [
          %Brando.Galleries.GalleryObject{sequence: 0, image: image, config: %{"alt" => "first"}},
          %Brando.Galleries.GalleryObject{sequence: 1, image: image, config: %{"alt" => "second"}}
        ]
      }

      html = gallery(%{type: :slideshow, gallery: gallery}, [])

      assert html =~ ~s(alt="first")
      assert html =~ ~s(alt="second")
      refute html =~ ~s(alt="shared")
    end
  end

  test "blockquote/2" do
    assert blockquote(%{text: "Some text", cite: "J. Williamson"}, []) ==
             "<blockquote>\n  <p>Some text</p>\n  <p class=\"cite\">\n    — <cite>J. Williamson</cite>\n  </p>\n</blockquote>\n"

    assert blockquote(%{text: "Some text", cite: ""}, []) ==
             "<blockquote>\n  <p>Some text</p>\n</blockquote>\n"
  end
end

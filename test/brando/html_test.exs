defmodule Brando.HTMLTest do
  use ExUnit.Case, async: true
  use Brando.ConnCase
  use RouterHelper
  import Brando.HTML
  import Brando.Utils, only: [media_url: 0]
  import Phoenix.LiveViewTest
  import Phoenix.Component
  alias Brando.Factory

  doctest Brando.HTML

  test "first_name/1" do
    assert first_name("John Josephs") == "John"
    assert first_name("John-Christian Josephs") == "John-Christian"
  end

  test "zero_pad/1" do
    assert zero_pad(1) == "001"
    assert zero_pad(10) == "010"
    assert zero_pad(100) == "100"
    assert zero_pad(1000) == "1000"
    assert zero_pad("1") == "001"
    assert zero_pad("1", 10) == "0000000001"
    assert zero_pad(1, 64) == String.pad_leading("1", 64, "0")
  end

  test "zero_pad/2 leaves the value unpadded for a count it would not allocate" do
    assert zero_pad(1, 65) == "1"
    assert zero_pad("1", 1_000_000_000) == "1"
    assert zero_pad(1, -1) == "1"
    assert zero_pad(1, "1000000") == "1"
    assert zero_pad(1, 1.5) == "1"
  end

  test "body_tag" do
    assigns = %{}

    comp = ~H"""
    <.body_tag conn={%{private: %{brando_css_classes: "one two three"}}} id="top">
      hello!
    </.body_tag>
    """

    assert rendered_to_string(comp) =~
             ~s(<body id="top" class="one two three unloaded" data-vsn=\"#{Brando.version()}\">)

    comp = ~H"""
    <.body_tag conn={%{private: %{brando_css_classes: "one two three", brando_section_name: "some-section"}}} id="top">
      hello!
    </.body_tag>
    """

    assert rendered_to_string(comp) =~
             "<body id=\"top\" class=\"one two three unloaded\" data-script=\"some-section\" data-vsn=\"#{Brando.version()}\">"
  end

  test "cookie_law" do
    assigns = %{}

    comp = ~H"""
    <.cookie_law>
      Inside text
    </.cookie_law>
    """

    assert rendered_to_string(comp) ==
             "<div class=\"container cookie-container\">\n  <div class=\"cookie-container-inner\">\n    <div class=\"cookie-law\">\n      <div class=\"cookie-law-text\">\n        <p>\n  Inside text\n</p>\n      </div>\n      <div class=\"cookie-law-buttons\">\n        <button class=\"dismiss-cookielaw\">\n          OK\n        </button>\n        \n          <a href=\"/cookies\" class=\"info-cookielaw\">\n            More info\n          </a>\n        \n      </div>\n    </div>\n  </div>\n</div>"
  end

  test "google_analytics" do
    assigns = %{}

    comp = ~H"""
    <.google_analytics code="asdf123" />
    """

    assert rendered_to_string(comp) =~ "ga('create','asdf123','auto')"
  end

  test "truncate" do
    assert truncate("hello", 7) == "hello"
    assert truncate("hello", 2) == "hel..."
    assert truncate(5, 5) == 5
  end

  test "render_meta" do
    mock_conn = %Plug.Conn{assigns: %{language: "en"}, private: %{plug_session: %{}}}

    assigns = %{mock_conn: mock_conn}

    comp = ~H"""
    <.render_meta conn={@mock_conn} />
    """

    html = rendered_to_string(comp)

    assert html =~ ~s(<meta property="og:site_name" content="MyApp">)
    assert html =~ ~s(<meta property="og:title" content="Fallback meta title">)
    assert html =~ ~s(<meta property="og:url" content="http://localhost">)
    assert html =~ ~s(<meta name="title" content="Fallback meta title">)
  end

  describe "menu item text" do
    # A HEEx identifier (`identifier ~H"{@entry.title}"`) stores the entry's
    # title escaped; the menu components escape it again when they print it
    defp stored_title(title), do: title |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

    defp title_item(title, link_text \\ nil, schema \\ Brando.Blueprint.Identifier.HEExTest.HEExIdentifierSchema),
      do: %{
        key: "rock",
        link: %{
          link_type: :identifier,
          link_text: link_text,
          link_target_blank: false,
          identifier: %Brando.Content.Identifier{schema: schema, url: "/rock", title: title}
        }
      }

    defp render_menu(item) do
      assigns = %{conn: build_conn(:get, "/"), item: item}

      ~H"""
      <.menu_item :let={text} conn={@conn} item={@item}>{text}</.menu_item>
      <.menu_button :let={text} item={@item}>{text}</.menu_button>
      <span><.menu_item_text item={@item} /></span>
      <i>{get_menu_item_text(@item)}</i>
      """
      |> rendered_to_string()
      |> String.replace(~r/\s*\n\s*/, "")
    end

    test "prints a title stored escaped once escaped" do
      html = "Rock & Roll's" |> stored_title() |> title_item() |> render_menu()

      assert html =~ ~s(href="/rock">Rock &amp; Roll&#39;s</a>)
      assert html =~ ~s(>Rock &amp; Roll&#39;s</button>)
      assert html =~ "<span>Rock &amp; Roll&#39;s</span>"
      assert html =~ "<i>Rock &amp; Roll&#39;s</i>"
      refute html =~ "&amp;amp;"
      refute html =~ "&amp;#39;"
    end

    test "prints markup in a title or label as text" do
      html = "Rooms <b>& suites</b>" |> title_item() |> render_menu()
      refute html =~ "<b>"
      assert html =~ ~s(href="/rock">Rooms &lt;b&gt;&amp; suites&lt;/b&gt;</a>)

      label = ~s(<img src=x onerror="document.title='MARKER'"> & more)
      html = "Rock" |> title_item(label) |> render_menu()
      refute html =~ "<img"
      assert html =~ "&lt;img src=x onerror=&quot;document.title=&#39;MARKER&#39;&quot;&gt; &amp; more</a>"

      url_item = %{key: "more", link: %{link_type: :url, value: "/more", link_text: label, link_target_blank: false}}
      html = render_menu(url_item)
      refute html =~ "<img"
      refute html =~ "&amp;lt;"
    end

    # Only the title is stored escaped; an editor's label is shown as written
    test "prints an editor's label as written" do
      html = "Rock" |> title_item("Write &lt;br&gt; & more") |> render_menu()
      assert html =~ ~s(href="/rock">Write &amp;lt;br&amp;gt; &amp; more</a>)
    end

    # A Liquid identifier stores the title as written
    test "prints a Liquid identifier's title as written" do
      html = "Using &lt;br&gt;" |> title_item(nil, Brando.Pages.Page) |> render_menu()
      assert html =~ ~s(href="/rock">Using &amp;lt;br&amp;gt;</a>)
      assert html =~ "<i>Using &amp;lt;br&amp;gt;</i>"
    end

    test "an item without text has none" do
      assert get_menu_item_text(%{link: nil}) == nil
      assert get_menu_item_text(%{link: %{link_type: :url, value: "/", link_text: nil}}) == nil
    end
  end

  describe "menu_item/1 data-link-active" do
    # `locale` runs the conn through the site's locale plug with those options
    defp menu_conn(request_path, locale \\ nil) do
      conn = build_conn(:get, request_path)

      if locale do
        conn
        |> Plug.Test.init_test_session(%{})
        |> Brando.Plug.I18n.put_locale(locale)
      else
        conn
      end
    end

    defp url_item(url),
      do: %{key: "item", link: %{link_type: :url, value: url, link_text: "Item", link_target_blank: false}}

    defp render_menu_item(conn, item, splat) do
      assigns = %{conn: conn, item: item, splat: splat}

      ~H"""
      <.menu_item :let={text} conn={@conn} item={@item} splat={@splat}>{text}</.menu_item>
      """
      |> rendered_to_string()
      |> Floki.parse_fragment!()
    end

    defp menu_item_active?(conn_or_path, url_or_item, splat \\ true)

    defp menu_item_active?(request_path, url_or_item, splat) when is_binary(request_path),
      do: menu_item_active?(menu_conn(request_path), url_or_item, splat)

    defp menu_item_active?(conn, url, splat) when is_binary(url), do: menu_item_active?(conn, url_item(url), splat)

    defp menu_item_active?(conn, item, splat) do
      conn
      |> render_menu_item(item, splat)
      |> Floki.attribute("a", "data-link-active")
      |> Kernel.!=([])
    end

    defp index_page_item(language) do
      page = %Brando.Pages.Page{uri: "index", language: language, has_url: true, title: "Home"}
      url = Brando.Pages.Page.__absolute_url__(page)

      %{
        key: "home",
        link: %{link_type: :identifier, link_text: nil, link_target_blank: false, identifier: %{url: url, title: "Home"}}
      }
    end

    test "a root URL is active only on the root page" do
      assert menu_item_active?("/", "/")
      refute menu_item_active?("/projects", "/")
      refute menu_item_active?("/projects/foo", "/")
    end

    test "other URLs are active on their own page and subpages" do
      assert menu_item_active?("/projects", "/projects")
      assert menu_item_active?("/projects/foo", "/projects")
      refute menu_item_active?("/", "/projects")
      refute menu_item_active?("/about", "/projects")
    end

    test "a URL with a trailing slash is active on its own page and subpages" do
      assert menu_item_active?("/projects", "/projects/")
      assert menu_item_active?("/projects/", "/projects/")
      assert menu_item_active?("/projects/foo", "/projects/")
      refute menu_item_active?("/", "/projects/")
      refute menu_item_active?("/projectsfoo", "/projects/")
    end

    test "splat false matches the URL only" do
      assert menu_item_active?("/projects", "/projects", false)
      refute menu_item_active?("/projects/foo", "/projects", false)
    end

    test "a link to a language's front page is active only on that front page" do
      for url <- ["/no", "/no/"] do
        assert menu_item_active?("/no", url)
        assert menu_item_active?("/no/", url)
        refute menu_item_active?("/no/prosjekter", url)
        refute menu_item_active?("/no/prosjekter/foo", url)
        refute menu_item_active?("/en", url)
        refute menu_item_active?("/", url)
      end

      assert menu_item_active?("/en", "/en/", false)
      refute menu_item_active?("/en/projects", "/en/", false)
    end

    test "a path that only starts like a language is not a front page" do
      assert menu_item_active?("/news/foo", "/news")
      assert menu_item_active?("/no-access/foo", "/no-access")
    end

    test "an identifier link to the index page is active only on its front page" do
      en = index_page_item(:en)
      no = index_page_item(:no)

      assert menu_item_active?("/en", en)
      assert menu_item_active?("/en/", en)
      refute menu_item_active?("/en/projects", en)
      refute menu_item_active?("/no", en)

      assert menu_item_active?("/no/", no)
      refute menu_item_active?("/no/prosjekter", no)
      refute menu_item_active?("/en", no)
    end

    test "a root anchor link on the front page drops its slash and is not active" do
      html = render_menu_item(menu_conn("/"), url_item("/#about"), true)
      assert Floki.attribute(html, "a", "href") == ["#about"]
      assert Floki.attribute(html, "a", "data-link-active") == []

      html = render_menu_item(menu_conn("/projects"), url_item("/#about"), true)
      assert Floki.attribute(html, "a", "href") == ["/#about"]
      assert Floki.attribute(html, "a", "data-link-active") == []
    end

    test "through the locale plug's forced path, the front page is still the front page" do
      # GET / keeps its request path but gets the default language put in front
      # of path_info
      conn = menu_conn("/", force_path: true)
      assert conn.path_info == ["en"]

      assert menu_item_active?(conn, "/")
      assert menu_item_active?(conn, "/", false)
      assert menu_item_active?(conn, "/en")
      assert menu_item_active?(conn, index_page_item(:en))
      refute menu_item_active?(conn, "/no")
      refute menu_item_active?(conn, "/projects")

      projects = menu_conn("/projects", force_path: true)
      refute menu_item_active?(projects, "/")
      refute menu_item_active?(projects, index_page_item(:en))
      assert menu_item_active?(projects, "/en/projects")
    end

    test "through the locale plug, a language's front page link does not splat" do
      for path <- ["/no", "/no/prosjekter", "/no/prosjekter/foo"] do
        conn = menu_conn(path, [])
        assert conn.assigns.language == "no"
        assert menu_item_active?(conn, index_page_item(:no)) == (path == "/no")
        assert menu_item_active?(conn, "/no") == (path == "/no")
        refute menu_item_active?(conn, "/")
      end

      assert menu_item_active?(menu_conn("/en/projects/foo", []), "/en/projects")
      refute menu_item_active?(menu_conn("/en/projects/foo", []), index_page_item(:en))
    end
  end

  test "active/2" do
    conn = build_conn(:get, "/some/link")
    assert active(conn, "/some/link") == "active"
    assert active(conn, "/some/other/link") == ""
  end

  describe "picture/1 with an image's translated texts" do
    setup do
      image = %Brando.Images.Image{
        path: "images/i18n/ferry.jpg",
        sizes: %{"small" => "images/i18n/small/ferry.jpg", "thumb" => "images/i18n/thumb/ferry.jpg"},
        width: 300,
        height: 200,
        alt: %{"en" => "A ferry", "no" => "En ferje"},
        title: %{"en" => "Harbour", "no" => "Havna"},
        config_target: "default"
      }

      {:ok, image: image}
    end

    defp render_picture(image, opts) do
      assigns = %{image: image, opts: opts}

      Phoenix.LiveViewTest.rendered_to_string(~H"""
      <Brando.HTML.Images.picture src={@image} opts={@opts} />
      """)
    end

    test "renders the language it is given", %{image: image} do
      html = render_picture(image, key: :small, language: "no", caption: true)
      assert html =~ ~s(alt="En ferje")
      assert html =~ "Havna"
    end

    test "renders a gallery object's image", %{image: image} do
      gallery_object = %Brando.Galleries.GalleryObject{image: image}
      assert render_picture(gallery_object, key: :small, language: "no") =~ ~s(alt="En ferje")
    end

    test "renders nothing for a gallery object without an image" do
      assert render_picture(%Brando.Galleries.GalleryObject{image: nil}, key: :small) == ""
    end

    test "falls back to the request's locale, then the default language", %{image: image} do
      Gettext.with_locale(Brando.Gettext, "no", fn ->
        assert render_picture(image, key: :small) =~ ~s(alt="En ferje")
      end)

      Gettext.with_locale(Brando.Gettext, "de", fn ->
        assert render_picture(image, key: :small) =~ ~s(alt="A ferry")
      end)
    end
  end

  test "video_tag with invalid poster" do
    opts = [
      width: 400,
      height: 300,
      opacity: 0.5,
      preload: true,
      cover: :svg,
      poster: "my_poster.jpg",
      autoplay: true
    ]

    assigns = %{opts: opts}

    comp = ~H"""
    <.video video="https://src.vid" opts={@opts} />
    """

    assert rendered_to_string(comp) ==
             "<div class=\"video-wrapper video-file\" data-smart-video data-orientation=\"landscape\" data-preload=\"https://src.vid\" data-src=\"https://src.vid\" data-autoplay data-loop data-muted style=\"--aspect-ratio: 0.75; --aspect-ratio-division: 400/300;\">\n  <video width=\"400\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"auto\" autoplay muted loop playsinline data-video style=\"--aspect-ratio: 0.75; --aspect-ratio-division: 400/300;\" data-src=\"https://src.vid\">\n  </video>\n\n  <noscript>\n    <video width=\"400\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"metadata\" autoplay muted loop playsinline src=\"https://src.vid\">\n    </video>\n  </noscript>\n\n  \n\n  \n    \n      \n         <div data-cover aria-hidden=\"true\">\n           <img\n             width=\"400\"\n             height=\"300\"\n             alt=\"\"\n             src=\"data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%27400%27%20height%3D%27300%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.5%29%27%2F%3E\" />\n         </div>\n       \n    \n  \n  \n</div>"
  end

  test "video_tag with valid poster" do
    opts = [
      width: 400,
      height: 300,
      opacity: 0.5,
      preload: true,
      cover: :svg,
      poster: "/images/my_poster.jpg",
      autoplay: true
    ]

    assigns = %{opts: opts}

    comp = ~H"""
    <.video video="https://src.vid" opts={@opts} />
    """

    assert rendered_to_string(comp) ==
             "<div class=\"video-wrapper video-file\" data-smart-video data-orientation=\"landscape\" data-preload=\"https://src.vid\" data-src=\"https://src.vid\" data-autoplay data-loop data-muted style=\"--aspect-ratio: 0.75; --aspect-ratio-division: 400/300;\">\n  <video width=\"400\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"auto\" autoplay muted loop playsinline data-video poster=\"/images/my_poster.jpg\" style=\"--aspect-ratio: 0.75; --aspect-ratio-division: 400/300;\" data-src=\"https://src.vid\">\n  </video>\n\n  <noscript>\n    <video width=\"400\" height=\"300\" alt=\"\" tabindex=\"0\" preload=\"metadata\" autoplay muted loop playsinline src=\"https://src.vid\">\n    </video>\n  </noscript>\n\n  \n\n  \n    \n      \n         <div data-cover aria-hidden=\"true\">\n           <img\n             width=\"400\"\n             height=\"300\"\n             alt=\"\"\n             src=\"data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%27400%27%20height%3D%27300%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.5%29%27%2F%3E\" />\n         </div>\n       \n    \n  \n  \n</div>"
  end

  test "video_tag draws the svg placeholder for a cover string it does not know" do
    # A Villain-era block could hold a thumbnail URL in `cover`; Brando before
    # 0.54 ignored it and drew the placeholder.
    assigns = %{opts: [width: 400, height: 300, cover: "https://i.vimeocdn.com/video/898839635_1290.jpg"]}

    html =
      rendered_to_string(~H"""
      <.video video="https://src.vid" opts={@opts} />
      """)

    refute html =~ "vimeocdn"
    assert html =~ ~s(<div data-cover aria-hidden="true">)
  end

  test "video_tag renders safe markup passed as the cover" do
    assigns = %{opts: [width: 400, height: 300, cover: Phoenix.HTML.raw(~s(<img class="poster">))]}

    html =
      rendered_to_string(~H"""
      <.video video="https://src.vid" opts={@opts} />
      """)

    assert html =~ ~s(<img class="poster">)
  end

  test "video_tag with a set aspect ratio" do
    for ratio <- ["16/9", "16:9", " 16 / 9 "] do
      assigns = %{opts: [aspect_ratio: ratio]}

      html =
        rendered_to_string(~H"""
        <.video video="https://src.vid" opts={@opts} />
        """)

      assert html =~ "--aspect-ratio: 0.5625; --aspect-ratio-division: 16/9;"
      assert html =~ ~s(width="16" height="9")
    end
  end

  test "video_tag ignores an aspect ratio it can't read" do
    assigns = %{opts: [aspect_ratio: "wide", width: 400, height: 300]}

    html =
      rendered_to_string(~H"""
      <.video video="https://src.vid" opts={@opts} />
      """)

    assert html =~ "--aspect-ratio: 0.75; --aspect-ratio-division: 400/300;"
  end

  test "video component with %Video{type: :upload}" do
    video_struct = %Brando.Videos.Video{
      type: :upload,
      remote_id: "videos/default/test.mp4",
      width: 1920,
      height: 1080,
      aspect_ratio: "1920/1080",
      autoplay: false,
      controls: true,
      loop: false,
      status: :ready
    }

    assigns = %{video_struct: video_struct, opts: []}

    comp = ~H"""
    <.video video={@video_struct} opts={@opts} />
    """

    result = rendered_to_string(comp)
    assert result =~ "video-wrapper video-file"
    assert result =~ "videos/default/test.mp4"
    assert result =~ "controls"
  end

  test "video component with %Video{type: :external_file}" do
    video_struct = %Brando.Videos.Video{
      type: :external_file,
      source_url: "https://example.com/video.mp4",
      width: 1280,
      height: 720,
      aspect_ratio: "1280/720",
      autoplay: true,
      controls: false,
      status: :ready
    }

    assigns = %{video_struct: video_struct, opts: []}

    comp = ~H"""
    <.video video={@video_struct} opts={@opts} />
    """

    result = rendered_to_string(comp)
    assert result =~ "video-wrapper video-file"
    assert result =~ "https://example.com/video.mp4"
    assert result =~ "data-autoplay"
  end

  test "video component with %Video{type: :external_file} and nil source_url" do
    video_struct = %Brando.Videos.Video{
      type: :external_file,
      source_url: nil,
      status: :ready
    }

    assigns = %{video_struct: video_struct, opts: []}

    comp = ~H"""
    <.video video={@video_struct} opts={@opts} />
    """

    result = rendered_to_string(comp)
    assert result =~ "video-wrapper"
  end

  test "video component with a ready Cloudflare Stream video" do
    hls_url = "https://customer.example.com/video-id/manifest/video.m3u8"
    thumbnail_url = "https://customer.example.com/video-id/thumbnails/thumbnail.jpg"

    video_struct = %Brando.Videos.Video{
      type: :cloudflare,
      status: :ready,
      width: 1920,
      height: 1080,
      aspect_ratio: "1920/1080",
      controls: true,
      meta: %{
        "cloudflare" => %{
          "uid" => "video-id",
          "playback_hls" => hls_url,
          "thumbnail_url" => thumbnail_url
        }
      }
    }

    assigns = %{video_struct: video_struct, opts: []}

    result =
      rendered_to_string(~H"""
      <.video video={@video_struct} opts={@opts} />
      """)

    assert result =~ hls_url
    assert result =~ thumbnail_url
    assert result =~ "video-wrapper video-cloudflare"
    assert result =~ ~s(controls)
  end

  describe "video playback settings" do
    defp mux_video(fields) do
      struct!(
        %Brando.Videos.Video{
          type: :mux,
          status: :ready,
          width: 1920,
          height: 1080,
          aspect_ratio: "1920/1080",
          meta: %{"mux" => %{"playback_id" => "pb123"}}
        },
        fields
      )
    end

    defp render_video(video, opts) do
      assigns = %{video_struct: video, opts: opts}

      rendered_to_string(~H"""
      <.video video={@video_struct} opts={@opts} />
      """)
    end

    # The `:vimeo` and `:youtube` clauses destructured `%{assigns: %{video: …}}`
    # while every other clause takes the assigns directly. A function component
    # is never handed a wrapper, so neither could match and both raised
    # FunctionClauseError — reachable from `{% video entry.video %}` and from a
    # gallery holding an embed.
    test "an embed record renders through the component instead of raising" do
      youtube = %Brando.Videos.Video{
        type: :youtube,
        remote_id: "abc123",
        width: 1920,
        height: 1080
      }

      vimeo = %Brando.Videos.Video{type: :vimeo, remote_id: "987654", width: 640, height: 360}

      youtube_html = render_video(youtube, [])
      assert youtube_html =~ "youtube.com/embed/abc123"
      assert youtube_html =~ ~s(width="1920")

      vimeo_html = render_video(vimeo, [])
      assert vimeo_html =~ "player.vimeo.com/video/987654"
      assert vimeo_html =~ ~s(width="640")
    end

    test "an unlisted vimeo embed carries its hash" do
      video = %Brando.Videos.Video{
        type: :vimeo,
        remote_id: "987654",
        source_url: "https://vimeo.com/987654/abcdef1234"
      }

      assert render_video(video, []) =~ "player.vimeo.com/video/987654?h=abcdef1234&amp;dnt=1"
    end

    test "a youtube embed reads autoplay and controls from opts" do
      video = %Brando.Videos.Video{type: :youtube, remote_id: "abc123", width: 100, height: 100}

      # `&` is escaped in the attribute
      assert render_video(video, autoplay: true, controls: true) =~ "autoplay=1&amp;controls=1"
      assert render_video(video, []) =~ "autoplay=0&amp;controls=0"
    end

    test "a provider video with no opts uses the record's settings" do
      result = render_video(mux_video(autoplay: true, controls: true), [])

      assert result =~ "video-wrapper video-mux"
      assert result =~ "https://stream.mux.com/pb123.m3u8"
      assert result =~ "data-autoplay"
      assert result =~ "controls"
    end

    test "an opt overrides the record, including when the opt is false" do
      video = mux_video(autoplay: true, controls: true)

      refute render_video(video, autoplay: false) =~ "data-autoplay"
      refute render_video(video, controls: false) =~ "controls"
    end

    test "the wrapper says how the video plays, as the <video> does" do
      # The live preview reads these to see a changed setting after the site's
      # player has replaced the `<video>`
      wrapper = fn html -> html |> String.split("<video", parts: 2) |> hd() end

      on = render_video(mux_video(autoplay: false, controls: true, loop: true, muted: true), [])
      assert wrapper.(on) =~ "data-controls"
      assert wrapper.(on) =~ "data-loop"
      assert wrapper.(on) =~ "data-muted"
      refute wrapper.(on) =~ "data-autoplay"

      off = render_video(mux_video(autoplay: false, controls: false, loop: false, muted: false), [])
      refute wrapper.(off) =~ ~r/data-(autoplay|controls|loop|muted)/

      # Autoplay is muted whatever the setting says, on the wrapper too
      assert render_video(mux_video(autoplay: true, muted: false), []) |> wrapper.() =~ "data-muted"
    end

    test "a record that turns a setting off beats the built-in default" do
      # `loop` defaults to true, so an `||` chain could never see an editor's
      # "off".
      refute render_video(mux_video(loop: false), []) =~ "loop"
      assert render_video(mux_video(loop: nil), []) =~ "loop"
    end

    test "muted is honoured on its own, not only as a side effect of autoplay" do
      assert render_video(mux_video(muted: true), []) =~ "muted"
      assert render_video(mux_video(muted: nil), muted: true) =~ "muted"
      refute render_video(mux_video(muted: nil), []) =~ "muted"
    end

    test "the record's dimensions win over the ones implied by the aspect ratio" do
      result = render_video(mux_video(width: 1920, height: 1080), [])

      assert result =~ ~s(width="1920")
      assert result =~ ~s(height="1080")
      assert result =~ "landscape"
    end

    test "an unparseable aspect ratio does not raise" do
      result = render_video(mux_video(width: nil, height: nil, aspect_ratio: "1.77:1"), [])

      assert result =~ "video-wrapper video-mux"
      refute result =~ ~s(width=")
    end

    test "a Bunny video is record-aware too" do
      video = %Brando.Videos.Video{
        type: :bunny,
        status: :ready,
        width: 1280,
        height: 720,
        aspect_ratio: "1280/720",
        controls: true,
        meta: %{"bunny" => %{"video_guid" => "guid-1", "library_id" => 42}}
      }

      result = render_video(video, [])

      assert result =~ "video-wrapper video-bunny"
      assert result =~ "guid-1/playlist.m3u8"
      assert result =~ "controls"
    end

    test "captions stay opt-in but can now resolve to the record" do
      video = mux_video(caption: "From the editor", title: "The title")

      refute render_video(video, []) =~ "figcaption"
      assert render_video(video, caption: true) =~ "<figcaption>From the editor</figcaption>"
      assert render_video(video, caption: true, title: "From the tag") =~ "From the tag"
      assert render_video(mux_video(caption: nil, title: "The title"), caption: true) =~ "The title"
    end
  end

  test "picture_tag" do
    # An original larger than every size, so the srcset is as declared.
    user = Factory.build(:user)
    user = %{user | avatar: %{user.avatar | width: 3000, height: 2000}}
    srcset = {Brando.Users.User, :avatar}

    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("figure")
           |> assert_attr("data-orientation", ["landscape"])

    assert doc
           |> Floki.find("picture")
           |> assert_attr("data-orientation", ["landscape"])
           |> assert_attr("class", ["avatar"])

    assert doc
           |> Floki.find("source")
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.jpeg 300w, /media/images/avatars/medium/27i97a.jpeg 500w, /media/images/avatars/large/27i97a.jpeg 700w"
           ])
           |> assert_attr("type", ["image/jpeg"])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("class", ["img-fluid"])
           |> assert_attr("src", ["/media/images/avatars/small/27i97a.jpeg"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.jpeg 300w, /media/images/avatars/medium/27i97a.jpeg 500w, /media/images/avatars/large/27i97a.jpeg 700w"
           ])
           |> assert_attr("alt", [""])

    assert doc
           |> Floki.find("noscript > img")
           |> assert_attr("src", ["/media/images/avatars/small/27i97a.jpeg"])

    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{avatar: Map.put(user.avatar, :formats, [:jpg, :webp]), opts: opts}

    comp = ~H"""
    <.picture src={@avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    [source_webp, source_jpeg] = Floki.find(doc, "source")

    assert source_webp
           |> assert_attr("type", ["image/webp"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.webp 300w, /media/images/avatars/medium/27i97a.webp 500w, /media/images/avatars/large/27i97a.webp 700w"
           ])

    assert source_jpeg
           |> assert_attr("type", ["image/jpeg"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.jpeg 300w, /media/images/avatars/medium/27i97a.jpeg 500w, /media/images/avatars/large/27i97a.jpeg 700w"
           ])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("src", ["/media/images/avatars/small/27i97a.jpeg"])

    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{avatar: Map.put(user.avatar, :formats, [:jpg, :webp, :avif]), opts: opts}

    comp = ~H"""
    <.picture src={@avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    [source_avif, source_webp, source_jpeg] = Floki.find(doc, "source")

    assert source_avif
           |> assert_attr("type", ["image/avif"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.avif 300w, /media/images/avatars/medium/27i97a.avif 500w, /media/images/avatars/large/27i97a.avif 700w"
           ])

    assert source_webp
           |> assert_attr("type", ["image/webp"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.webp 300w, /media/images/avatars/medium/27i97a.webp 500w, /media/images/avatars/large/27i97a.webp 700w"
           ])

    assert source_jpeg
           |> assert_attr("type", ["image/jpeg"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.jpeg 300w, /media/images/avatars/medium/27i97a.jpeg 500w, /media/images/avatars/large/27i97a.jpeg 700w"
           ])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("src", ["/media/images/avatars/small/27i97a.jpeg"])

    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      caption: true,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert Floki.find(doc, "figcaption") == [{"figcaption", [], ["Title!"]}]
    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      caption: "A custom caption",
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert Floki.find(doc, "figcaption") == [{"figcaption", [], ["A custom caption"]}]

    # An empty caption, as a picture block with no title or credits passes, is no caption.
    assigns = %{user: user, opts: Keyword.put(opts, :caption, "")}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    refute rendered_to_string(comp) =~ "figcaption"

    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      height: true,
      width: true,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("height", ["2000"])
           |> assert_attr("width", ["3000"])
           |> assert_attr("alt", [""])

    assert doc
           |> Floki.find("figure")
           |> assert_attr("data-orientation", ["landscape"])

    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      height: 200,
      width: 200,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("height", ["200"])
           |> assert_attr("width", ["200"])
           |> assert_attr("alt", [""])

    assert doc
           |> Floki.find("figure")
           |> assert_attr("data-orientation", ["landscape"])

    # ---
    opts = [
      lightbox: true,
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      height: 200,
      width: 200,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("a")
           |> assert_attr("href", ["/media/images/avatars/small/27i97a.jpeg"])
           |> assert_attr("data-lightbox", ["/media/images/avatars/small/27i97a.jpeg"])

    # ---
    opts = [
      lightbox: true,
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      placeholder: :svg,
      lazyload: true,
      height: 200,
      width: 200,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("a")
           |> assert_attr("href", ["/media/images/avatars/small/27i97a.jpeg"])
           |> assert_attr("data-lightbox", ["/media/images/avatars/small/27i97a.jpeg"])

    assert doc
           |> Floki.find("picture")
           |> assert_attr("data-ll-srcset", ["data-ll-srcset"])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("data-ll-placeholder", ["data-ll-placeholder"])
           |> assert_attr("data-ll-srcset-image", ["data-ll-srcset-image"])
           |> assert_attr("data-src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%273000%27%20height%3D%272000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.05%29%27%2F%3E"
           ])
           |> assert_attr("src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%273000%27%20height%3D%272000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.05%29%27%2F%3E"
           ])

    # ---
    opts = [
      lightbox: true,
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      placeholder: :svg,
      lazyload: true,
      height: 200,
      width: 200,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{avatar: Map.put(user.avatar, :formats, [:jpg, :webp]), opts: opts}

    comp = ~H"""
    <.picture src={@avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("a")
           |> assert_attr("href", ["/media/images/avatars/small/27i97a.jpeg"])
           |> assert_attr("data-lightbox", ["/media/images/avatars/small/27i97a.jpeg"])

    assert doc
           |> Floki.find("picture")
           |> assert_attr("data-ll-srcset", ["data-ll-srcset"])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("data-ll-placeholder", ["data-ll-placeholder"])
           |> assert_attr("data-ll-srcset-image", ["data-ll-srcset-image"])
           |> assert_attr("data-src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%273000%27%20height%3D%272000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.05%29%27%2F%3E"
           ])
           |> assert_attr("src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%273000%27%20height%3D%272000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.05%29%27%2F%3E"
           ])

    [source_webp, source_jpeg] = Floki.find(doc, "source")

    assert source_webp
           |> assert_attr("type", ["image/webp"])
           |> assert_attr("data-srcset", [
             "/media/images/avatars/small/27i97a.webp 300w, /media/images/avatars/medium/27i97a.webp 500w, /media/images/avatars/large/27i97a.webp 700w"
           ])

    assert source_jpeg
           |> assert_attr("type", ["image/jpeg"])
           |> assert_attr("data-srcset", [
             "/media/images/avatars/small/27i97a.jpeg 300w, /media/images/avatars/medium/27i97a.jpeg 500w, /media/images/avatars/large/27i97a.jpeg 700w"
           ])

    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid",
      lazyload: true,
      placeholder: :micro
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("picture")
           |> assert_attr("data-ll-srcset", ["data-ll-srcset"])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("data-ll-placeholder", ["data-ll-placeholder"])
           |> assert_attr("data-ll-srcset-image", ["data-ll-srcset-image"])
           |> assert_attr("data-src", ["/media/images/avatars/small/27i97a.jpeg"])
           |> assert_attr("src", ["/media/images/avatars/micro/27i97a.jpeg"])

    # ---
    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid",
      placeholder: :svg,
      lazyload: true
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("picture")
           |> assert_attr("data-ll-srcset", ["data-ll-srcset"])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("data-ll-placeholder", ["data-ll-placeholder"])
           |> assert_attr("data-ll-srcset-image", ["data-ll-srcset-image"])
           |> assert_attr("data-src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%273000%27%20height%3D%272000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.05%29%27%2F%3E"
           ])
           |> assert_attr("src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%273000%27%20height%3D%272000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0.05%29%27%2F%3E"
           ])

    # ---

    project_cover = %Brando.Images.Image{
      alt: nil,
      cdn: false,
      config_target: "image:Brando.BlueprintTest.Project:cover",
      credits: nil,
      deleted_at: nil,
      dominant_color: "#080808",
      focal: %Brando.Images.Focal{x: 50, y: 50},
      formats: [:jpg],
      height: 2000,
      id: 30,
      inserted_at: ~N[2022-02-28 16:41:22],
      path: "projects/covers/1qn45539cgnh.png",
      sizes: %{
        "large" => "projects/covers/large/1qn45539cgnh.jpg",
        "medium" => "projects/covers/medium/1qn45539cgnh.jpg",
        "micro" => "projects/covers/micro/1qn45539cgnh.jpg",
        "small" => "projects/covers/small/1qn45539cgnh.jpg",
        "thumb" => "projects/covers/thumb/1qn45539cgnh.jpg",
        "xlarge" => "projects/covers/xlarge/1qn45539cgnh.jpg",
        "crop_small" => "projects/covers/crop_small/1qn45539cgnh.jpg",
        "crop_medium" => "projects/covers/crop_medium/1qn45539cgnh.jpg"
      },
      status: :processed,
      title: nil,
      updated_at: ~N[2022-02-28 16:41:24],
      width: 1000
    }

    opts = [
      srcset: {Brando.BlueprintTest.Project, :cover, :cropped},
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid",
      placeholder: :dominant_color,
      lazyload: true
    ]

    assigns = %{project_cover: project_cover, opts: opts}

    comp = ~H"""
    <.picture src={@project_cover} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("figure")
           |> assert_attr("data-placeholder", ["dominant_color"])

    assert doc
           |> Floki.find("picture")
           |> assert_attr("class", ["avatar"])
           |> assert_attr("style", ["background-color: #080808"])
           |> assert_attr("data-ll-srcset", ["data-ll-srcset"])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("data-ll-placeholder", ["data-ll-placeholder"])
           |> assert_attr("data-ll-srcset-image", ["data-ll-srcset-image"])
           |> assert_attr("width", ["1000"])
           |> assert_attr("height", ["1000"])
           |> assert_attr("data-src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%271000%27%20height%3D%271000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0%29%27%2F%3E"
           ])
           |> assert_attr("src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%271000%27%20height%3D%271000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0%29%27%2F%3E"
           ])

    # default cropped srcset
    opts = [
      srcset: {Brando.BlueprintTest.Project, :cover, :default},
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid",
      placeholder: :dominant_color,
      lazyload: true
    ]

    assigns = %{project_cover: project_cover, opts: opts}

    comp = ~H"""
    <.picture src={@project_cover} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("width", ["1000"])
           |> assert_attr("height", ["1000"])
           |> assert_attr("data-src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%271000%27%20height%3D%271000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0%29%27%2F%3E"
           ])
           |> assert_attr("src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%271000%27%20height%3D%271000%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0%29%27%2F%3E"
           ])

    # ---
    media_queries = [
      {"(min-width: 0px) and (max-width: 760px)", [{"mobile", "700w"}]}
    ]

    opts = [
      srcset: srcset,
      media_queries: media_queries,
      prefix: media_url(),
      key: :small,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    [source_mq, source_jpeg] = Floki.find(doc, "source")

    assert source_mq
           |> assert_attr("media", ["(min-width: 0px) and (max-width: 760px)"])
           |> assert_attr("srcset", ["/media/images/avatars/mobile/27i97a.jpeg 700w"])

    assert source_jpeg
           |> assert_attr("type", ["image/jpeg"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.jpeg 300w, /media/images/avatars/medium/27i97a.jpeg 500w, /media/images/avatars/large/27i97a.jpeg 700w"
           ])

    # ---
    opts = [
      alt: "hepp!",
      srcset: srcset,
      media_queries: media_queries,
      prefix: media_url(),
      key: :small,
      picture_attrs: [data_test: true, data_test_params: "hepp"],
      img_attrs: [data_test2: true, data_test2_params: "hepp"],
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{user: user, opts: opts}

    comp = ~H"""
    <.picture src={@user.avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    [source_mq, source_jpeg] = Floki.find(doc, "source")

    assert source_mq
           |> assert_attr("media", ["(min-width: 0px) and (max-width: 760px)"])
           |> assert_attr("srcset", ["/media/images/avatars/mobile/27i97a.jpeg 700w"])

    assert source_jpeg
           |> assert_attr("type", ["image/jpeg"])
           |> assert_attr("srcset", [
             "/media/images/avatars/small/27i97a.jpeg 300w, /media/images/avatars/medium/27i97a.jpeg 500w, /media/images/avatars/large/27i97a.jpeg 700w"
           ])

    assert doc
           |> Floki.find("picture")
           |> assert_attr("data-test-params", ["hepp"])
           |> assert_attr("data-test", ["data-test"])
           |> assert_attr("data-orientation", ["landscape"])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("data-test2-params", ["hepp"])
           |> assert_attr("data-test2", ["data-test2"])
           |> assert_attr("alt", ["hepp!"])

    assert doc
           |> Floki.find("noscript > img")
           |> assert_attr("alt", ["hepp!"])

    # width height srcsets

    srcset = {Brando.BlueprintTest.Project, :cover_cdn}

    project_cover_cdn = %Brando.Images.Image{
      alt: nil,
      cdn: false,
      config_target: "image:Brando.BlueprintTest.Project:cover_cdn",
      credits: nil,
      deleted_at: nil,
      dominant_color: "#080808",
      focal: %Brando.Images.Focal{x: 50, y: 50},
      formats: [:jpg],
      height: 2000,
      id: 30,
      inserted_at: ~N[2022-02-28 16:41:22],
      path: "projects/covers/1qn45539cgnh.png",
      sizes: %{
        "xlarge" => "projects/covers/xlarge/1qn45539cgnh.jpg",
        "crop_xlarge" => "projects/covers/crop_xlarge/1qn45539cgnh.jpg"
      },
      status: :processed,
      title: nil,
      updated_at: ~N[2022-02-28 16:41:24],
      width: 1000
    }

    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :xlarge,
      lazyload: true,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{project_cover_cdn: project_cover_cdn, opts: opts}

    comp = ~H"""
    <.picture src={@project_cover_cdn} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("img")
           |> assert_attr("width", ["1000"])
           |> assert_attr("height", ["2000"])

    # with cropped srcset
    srcset = {Brando.BlueprintTest.Project, :cover_cdn, :cropped}

    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :xlarge,
      lazyload: true,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{project_cover_cdn: project_cover_cdn, opts: opts}

    comp = ~H"""
    <.picture src={@project_cover_cdn} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("img")
           |> assert_attr("width", ["1000"])
           |> assert_attr("height", ["500"])

    srcset = "Brando.BlueprintTest.Project:cover_cdn.cropped"

    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :xlarge,
      lazyload: true,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{project_cover_cdn: project_cover_cdn, opts: opts}

    comp = ~H"""
    <.picture src={@project_cover_cdn} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("img")
           |> assert_attr("width", ["1000"])
           |> assert_attr("height", ["500"])

    # with default cropped srcset!
    srcset = {Brando.BlueprintTest.Project, :cover}

    opts = [
      srcset: srcset,
      prefix: media_url(),
      key: :xlarge,
      lazyload: true,
      picture_class: "avatar",
      img_class: "img-fluid"
    ]

    assigns = %{project_cover: project_cover, opts: opts}

    comp = ~H"""
    <.picture src={@project_cover} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("img")
           |> assert_attr("width", ["1000"])
           |> assert_attr("height", ["1000"])
  end

  test "picture_tag falls back to original while image is unprocessed" do
    user = Factory.build(:user)
    avatar = %{user.avatar | sizes: %{}, status: :unprocessed}

    opts = [
      prefix: media_url(),
      key: :small,
      placeholder: :dominant_color_faded,
      lazyload: true
    ]

    assigns = %{avatar: avatar, opts: opts}

    comp = ~H"""
    <.picture src={@avatar} opts={@opts} />
    """

    doc =
      comp
      |> rendered_to_string()
      |> Floki.parse_document!()

    assert doc
           |> Floki.find("picture")
           |> assert_attr("data-ll-srcset", [])

    assert doc
           |> Floki.find("picture > img")
           |> assert_attr("data-ll-image", ["data-ll-image"])
           |> assert_attr("data-ll-srcset-image", [])
           |> assert_attr("data-src", ["/media/images/avatars/27i97a.jpeg"])
           |> assert_attr("src", [
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%27300%27%20height%3D%27200%27%20style%3D%27background%3Argba%280%2C0%2C0%2C0%29%27%2F%3E"
           ])

    assert doc
           |> Floki.find("noscript > img")
           |> assert_attr("src", ["/media/images/avatars/27i97a.jpeg"])
  end

  describe "the dominant_color_faded placeholder's strength" do
    # Tests that set the site's `faded_placeholder_opacity` are in
    # Brando.Villain.RefRenderingTest, which does not run async.
    defp faded_image do
      %Brando.Images.Image{
        path: "images/ferry.jpg",
        sizes: %{"xlarge" => "images/xlarge/ferry.jpg"},
        width: 300,
        height: 200,
        dominant_color: "#3E3121",
        config_target: "default"
      }
    end

    defp placeholder_style(opts) do
      assigns = %{image: faded_image(), opts: opts}

      ~H"""
      <.picture src={@image} opts={@opts} />
      """
      |> rendered_to_string()
      |> Floki.parse_fragment!()
      |> Floki.attribute("picture", "style")
    end

    test "is 0x11 when neither the call nor the site sets one" do
      assert placeholder_style(placeholder: :dominant_color_faded) == ["background-color: #3E312111"]
      assert placeholder_style(placeholder: "dominant_color_faded") == ["background-color: #3E312111"]
    end

    test "placeholder_opacity sets it for the call" do
      assert placeholder_style(placeholder: :dominant_color_faded, placeholder_opacity: 0.25) ==
               ["background-color: #3E312140"]

      assert placeholder_style(placeholder: :dominant_color_faded, placeholder_opacity: 0) ==
               ["background-color: #3E312100"]
    end

    test "placeholder_opacity outside 0 to 1 is clamped" do
      assert placeholder_style(placeholder: :dominant_color_faded, placeholder_opacity: 1.5) ==
               ["background-color: #3E3121FF"]

      assert placeholder_style(placeholder: :dominant_color_faded, placeholder_opacity: -0.5) ==
               ["background-color: #3E312100"]
    end

    test "a placeholder_opacity that is not a number falls back to the default" do
      assert placeholder_style(placeholder: :dominant_color_faded, placeholder_opacity: "0.25") ==
               ["background-color: #3E312111"]

      assert placeholder_style(placeholder: :dominant_color_faded, placeholder_opacity: nil) ==
               ["background-color: #3E312111"]
    end

    test "placeholder_opacity does nothing with another placeholder" do
      assert placeholder_style(placeholder: :dominant_color, placeholder_opacity: 0.25) ==
               ["background-color: #3E3121"]

      assert placeholder_style(placeholder: :svg, placeholder_opacity: 0.25) == []
    end

    test "{% picture %} takes placeholder_opacity as a float" do
      html =
        Brando.Villain.parse_and_render(
          "{% picture image { placeholder: 'dominant_color_faded', placeholder_opacity: 0.5 } %}",
          Liquex.Context.new(%{"image" => faded_image()})
        )

      assert html |> Floki.parse_fragment!() |> Floki.attribute("picture", "style") ==
               ["background-color: #3E312180"]
    end
  end

  test "svg_fallback" do
    assert Brando.HTML.Images.svg_fallback(%{}, nil, width: 200, height: 200) ==
             "data:image/svg+xml;charset=utf-8,%3Csvg%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20width%3D%27200%27%20height%3D%27200%27%20style%3D%27background%3Argba%280%2C0%2C0%2C%29%27%2F%3E"
  end

  test "get_sizes" do
    assert Brando.HTML.Images.get_sizes(["(min-width: 36em) 33.3vw", "100vw"]) ==
             "(min-width: 36em) 33.3vw, 100vw"

    assert_raise ArgumentError, fn ->
      Brando.HTML.Images.get_sizes("(min-width: 36em) 33.3vw")
    end
  end

  test "get_srcset" do
    img_field = large_image()
    img_cfg = Factory.build(:image_cfg)

    assert_raise ArgumentError, fn ->
      assert Brando.HTML.Images.get_srcset(img_field, img_cfg, [], :svg) == ""
    end

    srcset = [
      {"small", "300w"},
      {"medium", "500w"},
      {"large", "700w"}
    ]

    img_cfg = Factory.build(:image_cfg, srcset: srcset)

    # "medium" is 250 wide for a landscape, whatever the srcset says.
    assert Brando.HTML.Images.get_srcset(img_field, img_cfg, [], :svg) ==
             {false, "image/small/1.jpg 300w, image/medium/1.jpg 250w, image/large/1.jpg 700w"}

    assert Brando.HTML.Images.get_srcset(img_field, srcset, [], :svg) ==
             {false, "image/small/1.jpg 300w, image/medium/1.jpg 500w, image/large/1.jpg 700w"}
  end

  # The struct clause handed a keyed srcset straight to `sort_srcset/1`, so
  # `:default` was taken for a size name (one key) or the sort tried to
  # `String.replace/3` a list (two keys).
  describe "get_srcset with a keyed image config struct" do
    test "uses the `:default` key" do
      img_field = large_image()
      img_cfg = Factory.build(:image_cfg, srcset: %{default: [{"small", "300w"}, {"large", "700w"}]})

      assert Brando.HTML.Images.get_srcset(img_field, img_cfg, [], :svg) ==
               {false, "image/small/1.jpg 300w, image/large/1.jpg 700w"}
    end

    test "uses the `:default` key alongside other keys and reports its crop ratio" do
      img_field = Factory.build(:image)

      img_cfg =
        Factory.build(:image_cfg,
          srcset: %{
            default: [{"thumb", "150w"}],
            regular: [{"small", "300w"}, {"large", "700w"}]
          }
        )

      assert Brando.HTML.Images.get_srcset(img_field, img_cfg, [], :svg) ==
               {1.0, "image/thumb/1.jpg 150w"}
    end

    test "raises without a `:default` key" do
      img_field = Factory.build(:image)
      img_cfg = Factory.build(:image_cfg, srcset: %{regular: [{"small", "300w"}]})

      assert_raise RuntimeError, ~r/no `default` key in srcset/, fn ->
        Brando.HTML.Images.get_srcset(img_field, img_cfg, [], :svg)
      end
    end
  end

  test "get_srcset escapes whitespace and commas in filenames" do
    srcset = [{"small", "300w"}, {"large", "700w"}]

    img_field =
      large_image(
        path: "image/NTECH 12, Keynote.jpg",
        sizes: %{
          "small" => "image/small/NTECH 12, Keynote.jpg",
          "large" => "image/large/NTECH 12, Keynote.jpg"
        }
      )

    {false, rendered} = Brando.HTML.Images.get_srcset(img_field, srcset, [], :svg)

    assert rendered ==
             "image/small/NTECH%2012%2C%20Keynote.jpg 300w, image/large/NTECH%2012%2C%20Keynote.jpg 700w"

    # every candidate is still `url descriptor`, so the list stays parseable
    assert rendered
           |> String.split(", ")
           |> Enum.all?(&match?([_url, _descriptor], String.split(&1, " ")))
  end

  describe "object-position" do
    defp picture_html(focal) do
      assigns = %{img: Brando.Factory.build(:image, focal: focal)}

      rendered_to_string(~H"""
      <Brando.HTML.picture src={@img} opts={[lazyload: true, prefix: media_url()]} />
      """)
    end

    # 50/50 is CSS's own initial value, so the declaration said nothing — and an
    # inline style outranks a stylesheet, so it overrode any rule that positioned
    # the image somewhere other than centre.
    test "is left out for a centred focal point" do
      refute picture_html(%Brando.Images.Focal{x: 50, y: 50}) =~ "object-position"
    end

    test "is left out when the image has no focal point" do
      refute picture_html(nil) =~ "object-position"
    end

    test "is written for a real focal point" do
      assert picture_html(%Brando.Images.Focal{x: 60, y: 74}) =~ "object-position: 60% 74%;"
    end

    test "an off-centre value on one axis still counts" do
      assert picture_html(%Brando.Images.Focal{x: 50, y: 74}) =~ "object-position: 50% 74%;"
      assert picture_html(%Brando.Images.Focal{x: 60, y: 50}) =~ "object-position: 60% 50%;"
    end
  end

  # `alt=""` marks an image decorative; no alt attribute at all makes a screen
  # reader fall back to announcing the filename.
  test "the noscript fallback always carries an alt attribute" do
    assigns = %{img: Factory.build(:image, alt: nil)}

    rendered =
      rendered_to_string(~H"""
      <Brando.HTML.picture src={@img} opts={[lazyload: true, alt: nil, prefix: media_url()]} />
      """)

    assert [_, noscript] = Regex.run(~r|<noscript>(.*?)</noscript>|s, rendered)
    assert noscript =~ ~s(alt="")
  end

  defmodule SrcsetAssets do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "HTMLTest",
      schema: "SrcsetAssets",
      singular: "srcset_asset",
      plural: "srcset_assets",
      gettext_module: Brando.Gettext

    @sizes %{
      "small" => %{"size" => "300", "quality" => 65},
      "medium" => %{"size" => "500", "quality" => 65},
      "large" => %{"size" => "700", "quality" => 65}
    }

    @flat_srcset [{"small", "300w"}, {"medium", "500w"}, {"large", "700w"}]
    @keyed_srcset %{default: [{"small", "300w"}, {"large", "700w"}]}

    assets do
      asset :cover, :image, cfg: [sizes: @sizes, srcset: @flat_srcset]
      asset :photos, :gallery, cfg: [sizes: @sizes, srcset: @flat_srcset]
      asset :keyed_cover, :image, cfg: [sizes: @sizes, srcset: @keyed_srcset]
      asset :keyed_photos, :gallery, cfg: [sizes: @sizes, srcset: @keyed_srcset]
    end
  end

  # A `:gallery` asset's config is `%{image: ImageConfig, video: VideoConfig}`
  # rather than an image config, so reading `:srcset` straight off it raised.
  test "get_srcset reads a gallery asset's image config" do
    img_field = large_image()
    expected = "image/small/1.jpg 300w, image/medium/1.jpg 500w, image/large/1.jpg 700w"

    assert Brando.HTML.Images.get_srcset(img_field, {SrcsetAssets, :cover}, [], :svg) ==
             {false, expected}

    assert Brando.HTML.Images.get_srcset(img_field, {SrcsetAssets, :photos}, [], :svg) ==
             {false, expected}
  end

  test "get_srcset reads a keyed srcset from a gallery asset's image config" do
    img_field = large_image()
    expected = "image/small/1.jpg 300w, image/large/1.jpg 700w"

    assert Brando.HTML.Images.get_srcset(img_field, {SrcsetAssets, :keyed_cover, :default}, [], :svg) ==
             {false, expected}

    assert Brando.HTML.Images.get_srcset(img_field, {SrcsetAssets, :keyed_photos, :default}, [], :svg) ==
             {false, expected}
  end

  test "get_srcset accepts a gallery asset through the string form" do
    img_field = large_image()

    assert Brando.HTML.Images.get_srcset(
             img_field,
             "#{inspect(SrcsetAssets)}:keyed_photos.default",
             [],
             :svg
           ) == {false, "image/small/1.jpg 300w, image/large/1.jpg 700w"}
  end

  test "init_js" do
    assigns = %{}

    comp = ~H"""
    <.init_js />
    """

    assert rendered_to_string(comp) ==
             "<script>(function(C){C.remove('no-js');C.add('js');C.add('moonwalk')})(document.documentElement.classList)</script>"
  end

  test "render_data" do
    # Was a bare `put_env` with no restore at all, which is worse than the
    # `put_env(key, nil)` shape elsewhere: `config/test.exs:48-49` configures
    # `Brando.Villain` with both `extra_blocks` and `parser`, and a whole-key
    # overwrite drops `extra_blocks` for every test that runs after this one.
    put_test_env(Brando.Villain, parser: Brando.Villain.ParserTest.Parser)
    conn = %{request_path: "/projects/all", path_params: %{"category_slug" => "all"}}

    module_params =
      Factory.params_for(:module, %{vars: [], refs: [], code: "{% ref refs.text %}"})

    module = Factory.insert(:module, module_params)

    entry = %{
      entry_blocks: [
        %{
          block: %{
            uid: "1asdf2asdf",
            module_id: module.id,
            type: :module,
            vars: [],
            refs: [
              %{
                name: "text",
                description: "text",
                uid: "asdfasdf",
                data: %Brando.Villain.Blocks.TextBlock{
                  data: %Brando.Villain.Blocks.TextBlock.Data{
                    type: "text",
                    text: "SOMETHING -> $__CONTENT__ <- ANYTHING"
                  }
                }
              }
            ]
          }
        }
      ]
    }

    assigns = %{conn: conn, entry: entry}

    comp = ~H"""
    <.render_data conn={@conn} entry={@entry}>
      HELLO WORLD
    </.render_data>
    """

    assert rendered_to_string(comp) ==
             "\n  <div class=\"text\">SOMETHING -> \n  \n  HELLO WORLD\n\n   <- ANYTHING</div>\n"

    entry2 = %{
      entry_blocks: [
        %{
          block: %{
            uid: "1asdf2asdf",
            module_id: module.id,
            type: :module,
            vars: [],
            refs: [
              %{
                name: "text",
                description: "text",
                uid: "asdfasdf",
                data: %Brando.Villain.Blocks.TextBlock{
                  data: %Brando.Villain.Blocks.TextBlock.Data{
                    type: "text",
                    text: "SOMETHING -><- ANYTHING"
                  }
                }
              }
            ]
          }
        }
      ]
    }

    assigns = %{conn: conn, entry: entry2}

    comp = ~H"""
    <.render_data conn={@conn} entry={@entry} />
    """

    assert rendered_to_string(comp) == "\n  <div class=\"text\">SOMETHING -><- ANYTHING</div>\n"

    entry3 =
      put_in(
        entry,
        [:entry_blocks, Access.at(0), :block, :refs, Access.at(0), :data, Access.key(:data), Access.key(:text)],
        "ONE $__CONTENT__ TWO $__CONTENT__ THREE"
      )

    assigns = %{conn: conn, entry: entry3}

    comp = ~H"""
    <.render_data conn={@conn} entry={@entry}>HOLE</.render_data>
    """

    # A second hole, from synced or pasted content, stays as text
    assert rendered_to_string(comp) =~ ~r/ONE\s+HOLE\s+TWO \$__CONTENT__ THREE/
  end

  test "breakpoint_debug_tag" do
    assert render_component(&breakpoint_debug_tag/1, %{}) ==
             "<i class=\"dbg-breakpoints\">\n  \n  <div class=\"breakpoint\"></div>\n  <div class=\"user-agent\"></div>\n</i>"
  end

  test "grid_debug_tag" do
    assert render_component(&grid_debug_tag/1, %{})

    "<div class=\"dbg-grid\"><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b><b></b></div>"
  end

  test "a cropped srcset ending in a flagged size reports its ratio" do
    user = Factory.build(:user)

    cfg = %Brando.Type.ImageConfig{
      sizes: %{
        "small" => %{"size" => "300x200", "crop" => true},
        "thumb" => %{"size" => "400x400>", "crop" => true}
      },
      srcset: %{default: [{"small", "300w"}, {"thumb", "400w"}]}
    }

    avatar = %{user.avatar | width: 3000, height: 2000}
    assert {1.0, srcset} = Brando.HTML.Images.get_srcset(avatar, cfg, prefix: media_url())
    assert srcset =~ "/thumb/27i97a.jpeg 400w"
  end

  test "a cropped size with a single dimension has no ratio" do
    user = Factory.build(:user)

    cfg = %Brando.Type.ImageConfig{
      sizes: %{"thumb" => %{"size" => "x400", "crop" => true}},
      srcset: %{default: [{"thumb", "400w"}]}
    }

    assert {false, _srcset} = Brando.HTML.Images.get_srcset(user.avatar, cfg, prefix: media_url())
  end

  describe "srcset widths" do
    @widths_cfg %Brando.Type.ImageConfig{
      sizes: %{
        "s400" => %{"size" => "400"},
        "s700" => %{"size" => "700"},
        "s1100" => %{"size" => "1100"},
        "s1400" => %{"size" => "1400"},
        "crop" => %{"size" => "800", "crop" => true, "ratio" => "3/2"},
        "oriented" => %{"portrait" => %{"size" => "x700"}, "landscape" => %{"size" => "1100"}}
      },
      srcset: [{"s400", "400w"}, {"s700", "700w"}, {"s1100", "1100w"}, {"s1400", "1400w"}]
    }

    defp sized_image(width, height) do
      keys = ~w(s400 s700 s1100 s1400 crop oriented)
      Factory.build(:image, width: width, height: height, sizes: Map.new(keys, &{&1, "image/#{&1}/1.jpg"}))
    end

    defp srcset(image, srcset \\ nil) do
      cfg = if srcset, do: %{@widths_cfg | srcset: srcset}, else: @widths_cfg
      {_ratio, rendered} = Brando.HTML.Images.get_srcset(image, cfg, [])
      rendered
    end

    test "a size wider than the original is declared as wide as it, once" do
      assert srcset(sized_image(600, 400)) == "image/s400/1.jpg 400w, image/s700/1.jpg 600w"
    end

    test "the one kept is the one declared smallest, whatever the order" do
      reversed = [{"s1400", "1400w"}, {"s1100", "1100w"}, {"s700", "700w"}, {"s400", "400w"}]
      assert srcset(sized_image(600, 400), reversed) == "image/s700/1.jpg 600w, image/s400/1.jpg 400w"
    end

    test "a larger original is as declared" do
      assert srcset(sized_image(3000, 2000)) ==
               "image/s400/1.jpg 400w, image/s700/1.jpg 700w, image/s1100/1.jpg 1100w, image/s1400/1.jpg 1400w"
    end

    test "without the original's dimensions, as declared" do
      expected = "image/s400/1.jpg 400w, image/s700/1.jpg 700w, image/s1100/1.jpg 1100w, image/s1400/1.jpg 1400w"
      assert srcset(sized_image(nil, nil)) == expected
      assert srcset(%{sized_image(600, 400) | height: nil}) == expected
    end

    test "a cropped size is as wide as its crop of the original" do
      # 800×533 from a large original; the largest 3:2 crop of a 600×400 one.
      assert srcset(sized_image(3000, 2000), [{"crop", "800w"}]) == "image/crop/1.jpg 800w"
      assert srcset(sized_image(600, 400), [{"crop", "800w"}]) == "image/crop/1.jpg 600w"
      assert srcset(sized_image(300, 600), [{"crop", "800w"}]) == "image/crop/1.jpg 300w"
    end

    test "a size by orientation is as wide as the original's orientation makes it" do
      # A portrait 1200×1800 is 700 tall, so 467 wide; a landscape is 1100 wide.
      assert srcset(sized_image(1200, 1800), [{"oriented", "1100w"}]) == "image/oriented/1.jpg 467w"
      assert srcset(sized_image(1800, 1200), [{"oriented", "1100w"}]) == "image/oriented/1.jpg 1100w"
    end

    test "descriptors other than a width, and an author's narrower width, are kept" do
      assert srcset(sized_image(600, 400), [{"s400", "1x"}, {"s1400", "2x"}]) ==
               "image/s400/1.jpg 1x, image/s1400/1.jpg 2x"

      assert srcset(sized_image(3000, 2000), [{"s1400", "900w"}]) == "image/s1400/1.jpg 900w"
    end

    test "media query sources are fitted by the image's own config" do
      # No config target: the default sizes, where "small" is 700 and "large" 1700.
      image =
        Factory.build(:image,
          width: 600,
          height: 400,
          config_target: nil,
          sizes: %{"small" => "image/small/1.jpg", "large" => "image/large/1.jpg"}
        )

      assert Brando.HTML.Images.get_mq(image, [{"(max-width: 760px)", [{"small", "700w"}, {"large", "1700w"}]}], []) ==
               [{"(max-width: 760px)", "image/small/1.jpg 600w"}]
    end
  end

  # The factory image is 300 wide; larger than every size, a srcset is as
  # declared.
  defp large_image(attrs \\ []), do: Factory.build(:image, Keyword.merge([width: 3000, height: 2000], attrs))
end

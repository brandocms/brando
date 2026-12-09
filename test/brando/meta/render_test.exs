defmodule Brando.MetaRenderTest do
  # Not async: it updates the seeded identity or SEO rows, which every test's
  # sandbox shares: two tests that update one at once wait on its lock, or deadlock
  use ExUnit.Case, async: false
  use Brando.ConnCase
  import Phoenix.Component
  import Phoenix.LiveViewTest
  import Brando.HTML
  alias Brando.Factory

  @mock_data %{
    title: "Our title",
    description: "Our description"
  }

  @img %{
    alt: nil,
    credits: nil,
    focal: %{"x" => 50, "y" => 50},
    height: 933,
    path: "images/sites/identity/image/20ri181teifg.jpg",
    sizes: %{
      "micro" => "images/sites/identity/image/micro/20ri181teifg.jpg",
      "thumb" => "images/sites/identity/image/thumb/20ri181teifg.jpg",
      "xlarge" => "images/sites/identity/image/xlarge/20ri181teifg.jpg"
    },
    title: nil,
    width: 1900
  }

  @links [
    %{
      name: "Instagram",
      url: "https://instagram.com/test"
    },
    %{
      name: "Facebook",
      url: "https://facebook.com/test"
    }
  ]

  @metas [
    %{
      key: "key1",
      value: "value1"
    },
    %{
      key: "key2",
      value: "value2"
    }
  ]

  defmodule Page do
    use Brando.Blueprint,
      application: "Brando",
      domain: "Pages",
      schema: "Page",
      singular: "page",
      plural: "pages",
      gettext_module: Brando.Gettext

    meta_schema do
      field "title", & &1.title
      field "mutated_title", &mutator_function(&1.title)
      field "generated_title", &generator_function/1
      field ["description", "og:description"], &mutator_function(&1.description)
      field "og:url", & &1.__meta__.current_url
    end

    def mutator_function(data), do: "@ #{data}"
    def generator_function(_), do: "Generated."
  end

  # The identity and SEO caches outlive each test's sandboxed changes; reload
  # them from the database so a test that changes them cannot leak into others.
  setup do
    Brando.Cache.Identity.set()
    Brando.Cache.SEO.set()
    :ok
  end

  test "rendered meta" do
    mock_conn =
      Brando.Plug.HTML.put_meta(
        %Plug.Conn{assigns: %{language: "en"}},
        Brando.MetaRenderTest.Page,
        @mock_data
      )

    assigns = %{mock_conn: mock_conn}

    comp = ~H"""
    <.render_meta conn={@mock_conn} />
    """

    assert rendered_to_string(comp) ==
             "<meta name=\"title\" content=\"Our title\"><meta name=\"mutated_title\" content=\"@ Our title\"><meta name=\"generated_title\" content=\"Generated.\"><meta name=\"description\" content=\"@ Our description\"><meta property=\"og:description\" content=\"@ Our description\"><meta property=\"og:url\" content=\"http://localhost\"><meta name=\"key1\" content=\"value1\"><meta name=\"key2\" content=\"value2\"><meta property=\"og:title\" content=\"Fallback meta title\"><meta property=\"og:site_name\" content=\"MyApp\"><meta property=\"og:type\" content=\"website\"><meta property=\"og:locale\" content=\"en_US\"><meta property=\"og:see_also\" content=\"https://instagram.com/test\"><meta property=\"og:see_also\" content=\"https://facebook.com/test\"><meta name=\"twitter:card\" content=\"summary\"><meta name=\"twitter:title\" content=\"Fallback meta title\"><meta name=\"twitter:description\" content=\"@ Our description\">"

    mock_conn_with_image =
      Brando.Plug.HTML.put_meta(mock_conn, "og:image", "https://test.com/my_image.jpg")

    assigns = %{mock_conn_with_image: mock_conn_with_image}

    comp = ~H"""
    <.render_meta conn={@mock_conn_with_image} />
    """

    assert rendered_to_string(comp) ==
             "<meta name=\"title\" content=\"Our title\"><meta name=\"mutated_title\" content=\"@ Our title\"><meta name=\"generated_title\" content=\"Generated.\"><meta name=\"description\" content=\"@ Our description\"><meta property=\"og:description\" content=\"@ Our description\"><meta property=\"og:url\" content=\"http://localhost\"><meta name=\"key1\" content=\"value1\"><meta name=\"key2\" content=\"value2\"><meta property=\"og:title\" content=\"Fallback meta title\"><meta property=\"og:site_name\" content=\"MyApp\"><meta property=\"og:type\" content=\"website\"><meta property=\"og:locale\" content=\"en_US\"><meta name=\"image\" content=\"https://test.com/my_image.jpg\"><meta property=\"og:image\" content=\"https://test.com/my_image.jpg\"><meta property=\"og:image:type\" content=\"image/jpeg\"><meta property=\"og:see_also\" content=\"https://instagram.com/test\"><meta property=\"og:see_also\" content=\"https://facebook.com/test\"><meta name=\"twitter:card\" content=\"summary_large_image\"><meta name=\"twitter:title\" content=\"Fallback meta title\"><meta name=\"twitter:description\" content=\"@ Our description\"><meta name=\"twitter:image\" content=\"https://test.com/my_image.jpg\">"

    # change identity values
    u0 = Factory.insert(:random_user)
    {:ok, meta_img} = Brando.Images.create_image(@img, u0)
    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    Brando.Sites.update_identity(identity, %{links: [], metas: []}, :system)

    {:ok, seo} = Brando.Sites.get_seo(%{matches: %{language: "en"}})
    Brando.Sites.update_seo(seo, %{fallback_meta_image_id: meta_img.id}, :system)

    assigns = %{mock_conn: mock_conn}

    comp = ~H"""
    <.render_meta conn={@mock_conn} />
    """

    assert rendered_to_string(comp) ==
             "<meta name=\"title\" content=\"Our title\"><meta name=\"mutated_title\" content=\"@ Our title\"><meta name=\"generated_title\" content=\"Generated.\"><meta name=\"description\" content=\"@ Our description\"><meta property=\"og:description\" content=\"@ Our description\"><meta property=\"og:url\" content=\"http://localhost\"><meta property=\"og:title\" content=\"Fallback meta title\"><meta property=\"og:site_name\" content=\"MyApp\"><meta property=\"og:type\" content=\"website\"><meta property=\"og:locale\" content=\"en_US\"><meta name=\"image\" content=\"http://localhost/media/images/sites/identity/image/xlarge/20ri181teifg.jpg\"><meta property=\"og:image\" content=\"http://localhost/media/images/sites/identity/image/xlarge/20ri181teifg.jpg\"><meta property=\"og:image:type\" content=\"image/jpeg\"><meta property=\"og:image:width\" content=\"1900\"><meta property=\"og:image:height\" content=\"933\"><meta name=\"twitter:card\" content=\"summary_large_image\"><meta name=\"twitter:title\" content=\"Fallback meta title\"><meta name=\"twitter:description\" content=\"@ Our description\"><meta name=\"twitter:image\" content=\"http://localhost/media/images/sites/identity/image/xlarge/20ri181teifg.jpg\">"

    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    Brando.Sites.update_identity(identity, %{links: @links, metas: @metas}, :system)

    {:ok, seo} = Brando.Sites.get_seo(%{matches: %{language: "en"}})
    Brando.Sites.update_seo(seo, %{fallback_meta_image_id: nil}, :system)
  end

  test "put_record_meta" do
    conn = Brando.Plug.HTML.put_meta(%Plug.Conn{}, Brando.MetaRenderTest.Page, @mock_data)

    opts = [
      img_field: :cover,
      img_field_size: "xlarge",
      title_field: :title,
      description_field: :meta_description
    ]

    record = %{
      cover: @img,
      title: "My title",
      meta_description: "My description"
    }

    assert Brando.Meta.HTML.put_record_meta(conn, record, opts) == %Plug.Conn{
             assigns: %{page_title: "My title"},
             private: %{
               brando_skip_title_prefix: false,
               brando_skip_title_postfix: false,
               brando_meta_urls: ["http://localhost"],
               brando_meta: [
                 {"title", "Our title"},
                 {"mutated_title", "@ Our title"},
                 {"generated_title", "Generated."},
                 {"description", "@ Our description"},
                 {"og:description", "@ Our description"},
                 {"og:url", "http://localhost"},
                 {"description", "My description"},
                 {"og:description", "My description"},
                 {"og:image", "http://localhost/media/images/sites/identity/image/xlarge/20ri181teifg.jpg"},
                 {"title", "My title"}
               ]
             }
           }
  end

  describe "X cards" do
    setup do
      {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})

      # `update_identity/3` also refreshes the identity cache, which outlives
      # the test's database sandbox. Put the seeded identity back, so later
      # tests (the JSON-LD organisation's `sameAs`) don't read these links.
      cached = Brando.Cache.get(:identity)
      on_exit(fn -> Brando.Cache.put(:identity, cached, :infinite) end)

      %{identity: identity}
    end

    test "copy the Open Graph values, with the site's handle from an X profile link", %{identity: identity} do
      links = [%{name: "X", url: "https://x.com/brandocms"} | @links]
      Brando.Sites.update_identity(identity, %{links: links, metas: []}, :system)

      conn =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Moved", meta_description: "Where it went"})
        |> Brando.Plug.HTML.put_meta("og:image", "https://test.com/share.jpg")

      metas = metas(conn)

      assert metas["twitter:card"] == "summary_large_image"
      assert metas["twitter:title"] == "Moved"
      assert metas["twitter:description"] == "Where it went"
      assert metas["twitter:image"] == "https://test.com/share.jpg"
      assert metas["twitter:site"] == "@brandocms"
    end

    test "fall back to a summary card without an image, and keep tags the page set", %{identity: identity} do
      Brando.Sites.update_identity(identity, %{links: [], metas: []}, :system)

      conn =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Plain", meta_description: nil})
        |> Brando.Plug.HTML.put_meta("twitter:title", "Our own X title")

      metas = metas(conn)

      assert metas["twitter:card"] == "summary"
      assert metas["twitter:title"] == "Our own X title"
      refute Map.has_key?(metas, "twitter:image")
      refute Map.has_key?(metas, "twitter:site")
    end
  end

  describe "canonical override" do
    test "an entry's meta_canonical_url replaces its canonical link and og:url" do
      entry = %{title: "Syndicated", meta_description: nil, meta_canonical_url: "https://example.com/original"}

      conn =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, entry)
        |> Plug.Conn.put_private(:brando_hreflangs, [{"en", "http://localhost/en/syndicated"}])

      assert metas(conn)["og:url"] == "https://example.com/original"

      assigns = %{conn: conn}
      html = rendered_to_string(~H"<Brando.HTML.render_hreflangs conn={@conn} />")

      assert html =~ ~s(<link rel="canonical" href="https://example.com/original">)
    end

    test "an empty override keeps the entry's own URL" do
      page = %Brando.Pages.Page{
        title: "Own",
        uri: "own",
        language: :en,
        has_url: true,
        meta_canonical_url: nil,
        meta_image: nil,
        alternate_entries: []
      }

      conn =
        %Plug.Conn{assigns: %{language: "en"}, request_path: "/own/"}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, page)
        |> Brando.Plug.HTML.put_hreflang(page)

      assigns = %{conn: conn}
      html = rendered_to_string(~H"<Brando.HTML.render_hreflangs conn={@conn} />")

      assert html =~ ~s(<link rel="canonical" href="http://localhost/en/own">)
      assert metas(conn)["og:url"] == "http://localhost/en/own"
    end

    test "an og:url a blueprint takes from the current URL follows a URL set after put_meta/3" do
      conn =
        %Plug.Conn{assigns: %{language: "en"}, request_path: "/about/"}
        |> Brando.Plug.HTML.put_meta(Page, %{title: "Our title", description: "Our description"})
        |> Brando.Plug.HTML.put_page_url("/en/about")

      assert metas(conn)["og:url"] == "http://localhost/en/about"
    end

    test "an og:url a blueprint sets to something else is left alone" do
      conn =
        %Plug.Conn{assigns: %{language: "en"}, request_path: "/about/"}
        |> Brando.Plug.HTML.put_meta(Page, %{title: "Our title", description: "Our description"})
        |> Brando.Plug.HTML.put_meta("og:url", "https://example.com/elsewhere", replace: true)
        |> Brando.Plug.HTML.put_page_url("/en/about")

      assert metas(conn)["og:url"] == "https://example.com/elsewhere"
    end

    test "must be an absolute http(s) URL" do
      user = Factory.insert(:random_user)
      page = %Brando.Pages.Page{id: 1, creator_id: user.id}

      for url <- ["/relative", "example.com/page", "ftp://example.com/x", "https://"] do
        changeset = Brando.Pages.Page.changeset(page, %{meta_canonical_url: url}, user)
        assert {_, _} = changeset.errors[:meta_canonical_url], "expected #{url} to be refused"
      end

      changeset = Brando.Pages.Page.changeset(page, %{meta_canonical_url: " https://example.com/a "}, user)
      refute changeset.errors[:meta_canonical_url]
      assert Ecto.Changeset.get_change(changeset, :meta_canonical_url) == "https://example.com/a"
    end
  end

  describe "snippet limits" do
    test "nosnippet is written as the robots meta tag" do
      conn =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Quiet", meta_nosnippet: true, meta_max_snippet: 40})

      assert metas(conn)["robots"] == "nosnippet"
    end

    test "max-snippet is written when there is no nosnippet, 0 included" do
      for {max, expected} <- [{120, "max-snippet:120"}, {0, "max-snippet:0"}] do
        conn =
          %Plug.Conn{assigns: %{language: "en"}}
          |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Short", meta_nosnippet: false, meta_max_snippet: max})

        assert metas(conn)["robots"] == expected
      end
    end

    test "no limits writes no robots tag" do
      conn =
        Brando.Plug.HTML.put_meta(%Plug.Conn{assigns: %{language: "en"}}, Brando.Pages.Page, %{
          title: "Open",
          meta_nosnippet: false,
          meta_max_snippet: nil
        })

      refute Map.has_key?(metas(conn), "robots")
    end

    test "joins robots directives the page set itself, from put_hreflang too" do
      entry = %Brando.Pages.Page{
        id: 1,
        uri: "quiet",
        language: :en,
        status: :published,
        has_url: true,
        meta_nosnippet: true,
        alternate_entries: []
      }

      conn =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("robots", "noarchive")
        |> Brando.Plug.HTML.put_hreflang(entry)

      assert metas(conn)["robots"] == "noarchive, nosnippet"
    end

    test "max-snippet must not be negative" do
      user = Factory.insert(:random_user)
      page = %Brando.Pages.Page{id: 1, creator_id: user.id}

      changeset = Brando.Pages.Page.changeset(page, %{meta_max_snippet: -1}, user)
      assert {_, _} = changeset.errors[:meta_max_snippet]
    end
  end

  defp metas(conn) do
    assigns = %{conn: conn}

    ~r/<meta (?:name|property)="([^"]+)" content="([^"]*)"/
    |> Regex.scan(rendered_to_string(~H"<Brando.HTML.render_meta conn={@conn} />"))
    |> Map.new(fn [_, key, value] -> {key, value} end)
  end

  test "ensure we strip out all nil values" do
    mock_conn =
      Brando.Plug.HTML.put_meta(
        %Plug.Conn{assigns: %{language: "en"}},
        Brando.Pages.Page,
        %{title: "My own title", meta_description: nil}
      )

    assigns = %{mock_conn: mock_conn}

    comp = ~H"""
    <.render_meta conn={@mock_conn} />
    """

    assert rendered_to_string(comp) ==
             "<meta name=\"title\" content=\"My own title\"><meta property=\"og:title\" content=\"My own title\"><meta name=\"key1\" content=\"value1\"><meta name=\"key2\" content=\"value2\"><meta property=\"og:site_name\" content=\"MyApp\"><meta property=\"og:type\" content=\"website\"><meta property=\"og:locale\" content=\"en_US\"><meta property=\"og:url\" content=\"http://localhost\"><meta name=\"description\" content=\"Fallback meta description\"><meta property=\"og:description\" content=\"Fallback meta description\"><meta property=\"og:see_also\" content=\"https://instagram.com/test\"><meta property=\"og:see_also\" content=\"https://facebook.com/test\"><meta name=\"twitter:card\" content=\"summary\"><meta name=\"twitter:title\" content=\"My own title\"><meta name=\"twitter:description\" content=\"Fallback meta description\">"
  end

  describe "values that are missing" do
    setup do
      cached = Brando.Cache.get(:seo)
      on_exit(fn -> Brando.Cache.put(:seo, cached, :infinite) end)

      {:ok, seo} = Brando.Sites.get_seo(%{matches: %{language: "en"}})
      %{seo: seo}
    end

    test "no description tags without a description or a fallback", %{seo: seo} do
      Brando.Sites.update_seo(seo, %{fallback_meta_description: nil, fallback_meta_title: nil}, :system)

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: nil, meta_description: "  "})
        |> render_head()

      refute html =~ ~s(name="description")
      refute html =~ ~s(property="og:description")
      refute html =~ ~s(name="twitter:description")
      refute html =~ ~s(name="title")
      refute html =~ ~s(property="og:title")
      refute html =~ ~s(name="twitter:title")
      refute html =~ ~r/<meta (?![^>]*content=)[^>]*>/
    end

    test "a blank description of the page's own takes the fallback" do
      metas =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Plain", meta_description: " "})
        |> metas()

      assert metas["description"] == "Fallback meta description"
      assert metas["og:description"] == "Fallback meta description"
    end

    test "a blank og:description takes the page's description" do
      metas =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("description", "Page summary")
        |> Brando.Plug.HTML.put_meta("og:description", " ")
        |> metas()

      assert metas["description"] == "Page summary"
      assert metas["og:description"] == "Page summary"
    end

    test "a description the identity's custom metas set gets no fallback beside it" do
      cached = Brando.Cache.get(:identity)
      on_exit(fn -> Brando.Cache.put(:identity, cached, :infinite) end)

      {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
      Brando.Sites.update_identity(identity, %{metas: [%{key: "og:description", value: "Brand blurb"}]}, :system)

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("description", "Page summary")
        |> render_head()

      assert tags(html, "description") == ["Page summary"]
      assert tags(html, "og:description") == ["Brand blurb"]
    end

    test "a blank description takes the fallback and leaves the page's og:description alone" do
      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("description", "")
        |> Brando.Plug.HTML.put_meta("og:description", "Summary")
        |> render_head()

      assert tags(html, "description") == ["Fallback meta description"]
      assert tags(html, "og:description") == ["Summary"]
    end

    test "a missing description takes the fallback and leaves the page's og:description alone" do
      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:description", "Summary")
        |> render_head()

      assert tags(html, "description") == ["Fallback meta description"]
      assert tags(html, "og:description") == ["Summary"]
    end

    test "an image without dimensions has no dimension tags" do
      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:image", %{@img | width: nil, height: nil})
        |> render_head()

      assert html =~ ~s(property="og:image" content=)
      refute html =~ "og:image:width"
      refute html =~ "og:image:height"
    end
  end

  describe "og:locale" do
    test "a Blueprint without a language gets the request's" do
      metas =
        %Plug.Conn{assigns: %{language: "no"}}
        |> Brando.Plug.HTML.put_meta(Brando.MetaRenderTest.Page, @mock_data)
        |> metas()

      assert metas["og:locale"] == "nb_NO"
    end

    test "a value the entry or the controller set wins" do
      page_metas =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Om oss", language: "no"})
        |> metas()

      assert page_metas["og:locale"] == "nb_NO"

      controller_metas =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:locale", "en_GB")
        |> metas()

      assert controller_metas["og:locale"] == "en_GB"
    end

    test "a value the identity's custom metas set wins, in one tag" do
      cached = Brando.Cache.get(:identity)
      on_exit(fn -> Brando.Cache.put(:identity, cached, :infinite) end)

      {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
      Brando.Sites.update_identity(identity, %{metas: [%{key: "og:locale", value: "en_GB"}]}, :system)

      html = render_head(%Plug.Conn{assigns: %{language: "en"}})

      assert tags(html, "og:locale") == ["en_GB"]
    end

    test "a German Brando.Pages.Page and a German Blueprint page give the same locale" do
      page_html =
        %Plug.Conn{assigns: %{language: "de"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Über uns", language: :de})
        |> render_head()

      blueprint_html =
        %Plug.Conn{assigns: %{language: "de"}}
        |> Brando.Plug.HTML.put_meta(Brando.MetaRenderTest.Page, @mock_data)
        |> render_head()

      assert tags(page_html, "og:locale") == ["de_DE"]
      assert tags(blueprint_html, "og:locale") == ["de_DE"]
    end

    test "no tag for a language outside the table" do
      html =
        %Plug.Conn{assigns: %{language: "xx"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Page", language: "xx"})
        |> render_head()

      refute html =~ "og:locale"
    end

    test "no tag when the language is unknown" do
      refute %Plug.Conn{assigns: %{language: nil}} |> render_head() =~ "og:locale"
    end
  end

  describe "one tag per key" do
    setup do
      preserve_cache([:identity])
      {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
      %{identity: identity}
    end

    test "a key the page set keeps the page's value", %{identity: identity} do
      put_custom_metas(identity, [
        %{key: "og:type", value: "profile"},
        %{key: "title", value: "Brand title"},
        %{key: "og:title", value: "Brand OG title"}
      ])

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:type", "article")
        |> Brando.Plug.HTML.put_meta("title", "Page title")
        |> Brando.Plug.HTML.put_meta("og:title", "Page OG title")
        |> render_head()

      assert tags(html, "og:type") == ["article"]
      assert tags(html, "title") == ["Page title"]
      assert tags(html, "og:title") == ["Page OG title"]
    end

    test "a value a Blueprint's meta schema set keeps it", %{identity: identity} do
      put_custom_metas(identity, [%{key: "title", value: "Brand title"}])

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.MetaRenderTest.Page, @mock_data)
        |> render_head()

      assert tags(html, "title") == ["Our title"]
    end

    test "a key the page lacks takes the custom meta, without the fallback beside it", %{identity: identity} do
      custom = [
        {"title", "Brand title"},
        {"og:title", "Brand OG title"},
        {"og:site_name", "Brand"},
        {"og:type", "profile"},
        {"og:url", "https://example.com/home"},
        {"og:locale", "en_GB"},
        {"description", "Brand description"},
        {"og:description", "Brand OG description"},
        {"twitter:card", "summary"},
        {"twitter:title", "Brand X title"},
        {"twitter:site", "@brand"}
      ]

      links = [%{name: "X", url: "https://x.com/brandocms"}]
      put_custom_metas(identity, Enum.map(custom, fn {key, value} -> %{key: key, value: value} end), links)

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:image", "https://test.com/share.jpg")
        |> render_head()

      for {key, value} <- custom do
        assert tags(html, key) == [value], "expected one #{key} tag, the custom one"
      end

      assert tags(html, "twitter:description") == ["Brand OG description"]
    end

    test "a custom og:image takes the place of the fallback image, with its own type", %{identity: identity} do
      preserve_cache([:seo])
      u0 = Factory.insert(:random_user)
      {:ok, meta_img} = Brando.Images.create_image(@img, u0)
      {:ok, seo} = Brando.Sites.get_seo(%{matches: %{language: "en"}})
      Brando.Sites.update_seo(seo, %{fallback_meta_image_id: meta_img.id}, :system)

      put_custom_metas(identity, [%{key: "og:image", value: "https://example.com/brand.png"}])

      html = render_head(%Plug.Conn{assigns: %{language: "en"}})

      assert tags(html, "og:image") == ["https://example.com/brand.png"]
      assert tags(html, "image") == ["https://example.com/brand.png"]
      assert tags(html, "og:image:type") == ["image/png"]
      assert tags(html, "twitter:image") == ["https://example.com/brand.png"]
      refute html =~ "og:image:width"
      refute html =~ "og:image:height"
    end

    test "a page image keeps its own details over the identity's custom image metas", %{identity: identity} do
      put_custom_metas(identity, [
        %{key: "og:image", value: "https://example.com/share.jpg"},
        %{key: "og:image:width", value: "1200"},
        %{key: "og:image:height", value: "630"},
        %{key: "og:image:type", value: "image/png"},
        %{key: "image", value: "https://example.com/share.jpg"},
        %{key: "twitter:image", value: "https://example.com/share.jpg"}
      ])

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:image", @img)
        |> render_head()

      [page_image] = tags(html, "og:image")
      assert page_image =~ "20ri181teifg.jpg"
      assert tags(html, "image") == [page_image]
      assert tags(html, "twitter:image") == [page_image]
      assert tags(html, "og:image:width") == ["1900"]
      assert tags(html, "og:image:height") == ["933"]
      assert tags(html, "og:image:type") == ["image/jpeg"]
    end

    test "a page image takes none of the identity's custom image details", %{identity: identity} do
      put_custom_metas(identity, [
        %{key: "og:image:width", value: "1200"},
        %{key: "og:image:height", value: "630"}
      ])

      record_html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:image", @img)
        |> render_head()

      assert tags(record_html, "og:image:width") == ["1900"]
      assert tags(record_html, "og:image:height") == ["933"]

      url_html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:image", "https://test.com/entry.jpg")
        |> render_head()

      assert tags(url_html, "og:image") == ["https://test.com/entry.jpg"]
      refute url_html =~ "og:image:width"
      refute url_html =~ "og:image:height"
    end

    test "without a custom og:image, custom image details stand back for the fallback image's", %{
      identity: identity
    } do
      preserve_cache([:seo])
      u0 = Factory.insert(:random_user)
      {:ok, meta_img} = Brando.Images.create_image(@img, u0)
      {:ok, seo} = Brando.Sites.get_seo(%{matches: %{language: "en"}})
      Brando.Sites.update_seo(seo, %{fallback_meta_image_id: meta_img.id}, :system)

      put_custom_metas(identity, [
        %{key: "image", value: "https://example.com/share.jpg"},
        %{key: "og:image:width", value: "1200"}
      ])

      html = render_head(%Plug.Conn{assigns: %{language: "en"}})

      [fallback_image] = tags(html, "og:image")
      assert tags(html, "image") == [fallback_image]
      assert tags(html, "og:image:width") == ["1900"]
    end

    test "without a page image, a custom og:image keeps its own details, not the fallback image's", %{
      identity: identity
    } do
      preserve_cache([:seo])
      u0 = Factory.insert(:random_user)
      {:ok, meta_img} = Brando.Images.create_image(@img, u0)
      {:ok, seo} = Brando.Sites.get_seo(%{matches: %{language: "en"}})
      Brando.Sites.update_seo(seo, %{fallback_meta_image_id: meta_img.id}, :system)

      put_custom_metas(identity, [
        %{key: "og:image", value: "https://example.com/share.jpg"},
        %{key: "og:image:width", value: "1200"},
        %{key: "og:image:height", value: "630"}
      ])

      html = render_head(%Plug.Conn{assigns: %{language: "en"}})

      assert tags(html, "og:image") == ["https://example.com/share.jpg"]
      assert tags(html, "image") == ["https://example.com/share.jpg"]
      assert tags(html, "og:image:type") == ["image/jpeg"]
      assert tags(html, "og:image:width") == ["1200"]
      assert tags(html, "og:image:height") == ["630"]
    end

    test "an image URL's type comes from its path, and an unknown extension gives no type", %{identity: identity} do
      put_custom_metas(identity, [%{key: "og:image", value: "https://cdn.example/share.jpg?v=2"}])

      assert tags(render_head(%Plug.Conn{assigns: %{language: "en"}}), "og:image:type") == ["image/jpeg"]

      unknown_html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:image", "https://cdn.example/share")
        |> render_head()

      assert tags(unknown_html, "og:image") == ["https://cdn.example/share"]
      refute unknown_html =~ "og:image:type"
    end

    test "og:see_also keeps every value: the page's, the identity's links and a custom meta", %{identity: identity} do
      put_custom_metas(identity, [%{key: "og:see_also", value: "https://example.com/press"}], @links)

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:see_also", "https://example.com/related")
        |> render_head()

      assert Enum.sort(tags(html, "og:see_also")) ==
               Enum.sort([
                 "https://example.com/related",
                 "https://instagram.com/test",
                 "https://facebook.com/test",
                 "https://example.com/press"
               ])
    end

    test "two custom metas with one key both stay", %{identity: identity} do
      put_custom_metas(identity, [%{key: "fb:admins", value: "1"}, %{key: "fb:admins", value: "2"}])

      assert tags(render_head(%Plug.Conn{assigns: %{language: "en"}}), "fb:admins") == ["1", "2"]
    end

    test "a custom robots meta stands back for the page's, and joins the entry's snippet limits", %{
      identity: identity
    } do
      put_custom_metas(identity, [%{key: "robots", value: "noindex"}])

      page_html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("robots", "noarchive")
        |> render_head()

      assert tags(page_html, "robots") == ["noarchive"]

      entry_html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta(Brando.Pages.Page, %{title: "Quiet", meta_nosnippet: true})
        |> render_head()

      assert tags(entry_html, "robots") == ["noindex, nosnippet"]
    end

    test "a blank custom meta neither adds a tag nor blocks the page's value or the fallback" do
      # The identity form refuses a blank value; an import writing the table
      # directly does not.
      identities = Brando.Cache.get(:identity)
      blank = [%{key: "og:type", value: "  "}, %{key: "title", value: ""}]
      Brando.Cache.put(:identity, Map.update!(identities, "en", &%{&1 | metas: blank}), :infinite)

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("title", "Page title")
        |> render_head()

      assert tags(html, "og:type") == ["website"]
      assert tags(html, "title") == ["Page title"]
    end

    test "a blank value the page set takes the custom meta", %{identity: identity} do
      put_custom_metas(identity, [%{key: "og:type", value: "profile"}])

      html =
        %Plug.Conn{assigns: %{language: "en"}}
        |> Brando.Plug.HTML.put_meta("og:type", " ")
        |> render_head()

      assert tags(html, "og:type") == ["profile"]
    end

    test "a custom meta on one language's identity does nothing on another language's page", %{
      identity: identity
    } do
      put_custom_metas(identity, [%{key: "og:type", value: "profile"}, %{key: "fb:admins", value: "1"}])

      html = render_head(%Plug.Conn{assigns: %{language: "no"}})

      assert tags(html, "og:type") == ["website"]
      refute html =~ "fb:admins"
    end
  end

  defp put_custom_metas(identity, metas, links \\ []) do
    {:ok, _} = Brando.Sites.update_identity(identity, %{metas: metas, links: links}, :system)
  end

  defp tags(html, key) do
    ~r/<meta (?:name|property)="([^"]+)" content="([^"]*)"/
    |> Regex.scan(html)
    |> Enum.filter(fn [_, k, _] -> k == key end)
    |> Enum.map(fn [_, _, value] -> value end)
  end

  defp render_head(conn) do
    assigns = %{conn: conn}
    rendered_to_string(~H"<Brando.HTML.render_meta conn={@conn} />")
  end
end

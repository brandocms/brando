defmodule Brando.SEO.SharePreviewTest do
  # Not async: it updates the seeded identity or SEO rows, which every test's
  # sandbox shares: two tests that update one at once wait on its lock, or deadlock
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.SEO.SharePreview

  doctest Brando.SEO.SharePreview

  # `trait :meta`'s meta image size: cropped around the focal point.
  @meta_size %{"size" => "2400x1260", "quality" => 75, "crop" => true}

  defp image(focal),
    do: %Brando.Images.Image{width: 4000, height: 3000, focal: %Brando.Images.Focal{x: elem(focal, 0), y: elem(focal, 1)}}

  describe "crop math" do
    test "a cropping size keeps the band around the focal point, as Sizing cuts it" do
      # Resized to 2400×1800, then 1260 rows around the focal point's 900.
      assert SharePreview.shared_region(image({50, 50}), @meta_size) == {{0.0, 450.0, 4000.0, 2100.0}, true}

      # Near the top, the band stops at the edge rather than running off it.
      assert SharePreview.shared_region(image({50, 10}), @meta_size) == {{0.0, 0.0, 4000.0, 2100.0}, true}
    end

    test "a focal point in :position mode cuts the band object-position shows" do
      # Resized to 2400×1800, the crop keeps 1260 rows and leaves 540 out:
      # y 10 puts 54 of them above it, 90 rows of the 4000×3000 original.
      image = %Brando.Images.Image{width: 4000, height: 3000, focal: %Brando.Images.Focal{x: 50, y: 10, mode: :position}}
      assert SharePreview.shared_region(image, @meta_size) == {{0.0, 90.0, 4000.0, 2100.0}, true}

      # Read as the centre, the same point runs off the top
      assert SharePreview.shared_region(image({50, 10}), @meta_size) == {{0.0, 0.0, 4000.0, 2100.0}, true}

      # A plain map, as JSON stores it
      plain = %{width: 4000, height: 3000, focal: %{"x" => 50, "y" => 10, "mode" => "position"}}
      assert SharePreview.shared_region(plain, @meta_size) == {{0.0, 90.0, 4000.0, 2100.0}, true}
    end

    test "a size without crop keeps the whole image" do
      assert SharePreview.shared_region(image({50, 10}), %{"size" => "2100", "quality" => 65}) ==
               {{0, 0, 4000, 3000}, false}
    end

    test "the focal point's place in a card that centres and cuts the shared image" do
      {region, true} = SharePreview.shared_region(image({50, 10}), @meta_size)

      # Open Graph's 1.91 is a hair wider than the crop's 1.905, so a few rows
      # go top and bottom.
      assert SharePreview.focal_in_card(image({50, 10}), region, SharePreview.ratio(:open_graph)) == {50.0, 14.2}

      # Uncropped, X's 2:1 card cuts the top 500 rows away, focal point and all.
      assert SharePreview.focal_in_card(image({50, 10}), {0, 0, 4000, 3000}, SharePreview.ratio(:x)) == nil
      assert SharePreview.focal_in_card(image({30, 50}), {0, 0, 4000, 3000}, SharePreview.ratio(:x)) == {30.0, 50.0}
    end

    test "a shared URL is shown as it is" do
      assert %{src: "https://cdn.example.com/a.jpg", focal: nil, cropped?: false} =
               SharePreview.frame("https://cdn.example.com/a.jpg", :open_graph)

      assert SharePreview.frame(nil, :x) == nil
    end
  end

  describe "values" do
    setup do
      preserve_cache(:seo)
      Brando.Cache.SEO.set()
      :ok
    end

    test "follow the meta schema, then the SEO settings' fallbacks" do
      page = %Brando.Pages.Page{
        title: "Example Hotel",
        meta_title: nil,
        meta_description: "A hotel in the old bathhouse.",
        language: :en
      }

      assert %{title: "Example Hotel", search_title: "Example Hotel", description: "A hotel in the old bathhouse."} =
               SharePreview.values(Brando.Pages.Page, page, "en")

      # Without a meta schema the share title is the site's fallback, while
      # the search result shows the entry's own title.
      assert %{title: fallback_title, search_title: "Example Hotel"} =
               SharePreview.values(Brando.Sites.SEO, %{title: "Example Hotel"}, "en")

      assert fallback_title == Brando.Cache.SEO.get("en").fallback_meta_title

      seo = Brando.Cache.SEO.get("en")
      fallback = SharePreview.values(Brando.Pages.Page, %{page | meta_description: nil}, "en")
      assert fallback.description == seo.fallback_meta_description
    end
  end

  describe "values with the identity's custom metas" do
    setup do
      preserve_cache([:seo, :identity])
      Brando.Cache.SEO.set()
      {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})

      {:ok, _} =
        Brando.Sites.update_identity(
          identity,
          %{
            metas: [
              %{key: "og:title", value: "Brand title"},
              %{key: "description", value: "Brand description"},
              %{key: "og:image", value: "https://cdn.example.com/share.jpg"}
            ]
          },
          :system
        )

      :ok
    end

    @bare %Brando.Pages.Page{title: nil, meta_title: nil, meta_description: nil, meta_image: nil, language: :en}

    test "an entry without its own title, description or image shows the custom ones, as the head does" do
      assert %{title: "Brand title", description: "Brand description", image: "https://cdn.example.com/share.jpg"} =
               SharePreview.values(Brando.Pages.Page, @bare, "en")
    end

    test "an entry's own title, description and image win over the custom ones" do
      image = %Brando.Images.Image{path: "images/pages/own.jpg", width: 1200, height: 630}
      page = %{@bare | meta_title: "Own title", meta_description: "Own description", meta_image: image}

      assert %{title: "Own title", description: "Own description", image: ^image} =
               SharePreview.values(Brando.Pages.Page, page, "en")
    end

    test "the X card shows the custom twitter:* metas the head gives X, the Open Graph card its og:* ones" do
      custom_metas!([
        %{key: "og:title", value: "Brand title"},
        %{key: "og:image", value: "https://cdn.example.com/og.jpg"},
        %{key: "twitter:title", value: "X title"},
        %{key: "twitter:image", value: "https://cdn.example.com/x.jpg"}
      ])

      assert %{
               title: "Brand title",
               image: "https://cdn.example.com/og.jpg",
               x_title: "X title",
               x_image: "https://cdn.example.com/x.jpg"
             } = SharePreview.values(Brando.Pages.Page, @bare, "en")
    end

    test "without custom twitter:* metas the X card shows the Open Graph title and image" do
      image = %Brando.Images.Image{path: "images/pages/own.jpg", width: 1200, height: 630}
      page = %{@bare | meta_title: "Own title", meta_image: image}

      assert %{title: "Own title", image: ^image, x_title: "Own title", x_image: ^image} =
               SharePreview.values(Brando.Pages.Page, page, "en")
    end

    test "an entry's own image wins over a custom twitter:image, as in the head" do
      custom_metas!([%{key: "twitter:image", value: "https://cdn.example.com/x.jpg"}])
      image = %Brando.Images.Image{path: "images/pages/own.jpg", width: 1200, height: 630}

      assert %{image: ^image, x_image: ^image} =
               SharePreview.values(Brando.Pages.Page, %{@bare | meta_image: image}, "en")
    end

    test "a custom og:image without a scheme is shown from the site's host, as the head writes it" do
      for path <- ["images/share.jpg", "/images/share.jpg"] do
        custom_metas!([%{key: "og:image", value: path}])

        assert %{image: url, x_image: url} = SharePreview.values(Brando.Pages.Page, @bare, "en")
        assert url == Brando.Utils.hostname(path)
        assert String.starts_with?(url, Brando.Utils.hostname())
      end
    end

    test "the search result shows the head's description, not the custom og:description" do
      custom_metas!([%{key: "og:description", value: "Visit this weekend"}])
      fallback = Brando.Cache.SEO.get("en").fallback_meta_description
      assert is_binary(fallback)

      assert %{description: ^fallback} = SharePreview.values(Brando.Pages.Page, @bare, "en")
    end
  end

  defp custom_metas!(metas) do
    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    {:ok, _} = Brando.Sites.update_identity(identity, %{metas: metas}, :system)
  end
end

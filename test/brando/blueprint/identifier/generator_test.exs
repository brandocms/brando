defmodule Brando.Blueprint.Identifier.GeneratorTest do
  # A sandbox of its own: `generate/4` renders with the site's identity, which
  # is read from the database when another test has left the cache empty
  use Brando.ConnCase, async: true

  alias Brando.Blueprint.Identifier.Generator
  alias Brando.Blueprint.TemplateParser
  alias Brando.Cache
  alias Brando.Content.Palette
  alias Brando.MigrationTest.ProjectUpdate1
  alias Brando.Pages.Page

  defmodule LocalizedEntry do
    use Liquex.Drop

    defstruct [:id, :language]

    defliquid(title(_entry, context), do: context["language"])
  end

  describe "Liquid identifier context" do
    test "entry fields and literal text leave the site's caches cold" do
      entry = %Page{
        id: 1,
        title: "  R&D <b>{{ example }}</b>\n",
        language: :en,
        uri: "research",
        meta_image: %Brando.Images.Image{path: "/cover.jpg", sizes: %{"thumb" => "/thumb/cover.jpg"}}
      }

      identifier = Page.__identifier__(entry)
      assert identifier.title == "R&D <b>{{ example }}</b>"
      assert identifier.url == "/en/research"
      assert identifier.cover == "/media/thumb/cover.jpg"
      assert Page.__identifier__(entry, skip_cover: true).cover == nil

      palette = %Palette{id: 2, namespace: "site", name: "Light & dark"}
      assert Palette.__identifier__(palette).title == "[site] Light & dark"

      refute Cache.get(:identity)
      refute Cache.get(:globals)
      refute Cache.get(:navigation)
    end

    test "site data, filters, dynamic keys and tags still see the entry's language" do
      put_site_cache(:globals, %{"no" => %{"footer" => %{"label" => %{value: "Kontakt"}}}})
      entry = %Page{id: 1, language: :no, title: "Om", uri: "om", meta_image: nil}
      entry = Map.put(entry, :labels, %{"no" => "Norsk", "en" => "English"})

      for {template, expected} <- [
            {"{{ entry.title }} / {{ globals.footer.label }}", "Om / Kontakt"},
            {"{{ entry.labels | i18n }}", "Norsk"},
            {"{{ entry.labels[language] }}", "Norsk"},
            {"{% t no 'Norsk' %}", "Norsk"}
          ] do
        assert Generator.generate(Page, entry, TemplateParser.parse!(template)).title == expected
      end
    end

    test "a Drop can read the site context at the root or along a nested path" do
      drop = %LocalizedEntry{id: 1, language: :no}
      page = %Page{id: 2, parent: drop, language: :en, uri: "nested", meta_image: nil}

      assert Generator.generate(Page, drop, TemplateParser.parse!("{{ entry.title }}"), skip_cover: true).title == "no"
      assert Generator.generate(Page, page, TemplateParser.parse!("{{ entry.parent.title }}")).title == "en"
    end
  end

  describe "extract_cover/2" do
    test "returns nil when field is nil" do
      assert Generator.extract_cover(nil, %{}) == nil
    end

    test "returns nil when entry is nil" do
      assert Generator.extract_cover(%{name: :cover}, nil) == nil
    end

    test "returns nil when cover field is nil" do
      entry = %{cover: nil}
      assert Generator.extract_cover(%{name: :cover}, entry) == nil
    end

    test "extracts cover URL from image field" do
      entry = %{
        cover: %Brando.Images.Image{
          path: "/dummy/image.jpg",
          sizes: %{
            "thumb" => "/dummy/thumb/image.jpg",
            "medium" => "/dummy/medium/image.jpg"
          }
        }
      }

      result = Generator.extract_cover(%{name: :cover}, entry)
      assert result =~ "/thumb/"
    end
  end

  describe "generate/4" do
    test "generates identifier from page entry" do
      {:ok, parsed} = Liquex.parse("{{ entry.title }}", Brando.Villain.LiquexParser)

      entry = %Page{
        id: 1,
        title: "Test Page",
        status: :published,
        language: :en,
        uri: "test-page"
      }

      result = Generator.generate(Page, entry, parsed, [])

      assert result.entry_id == 1
      assert result.title == "Test Page"
      assert result.status == :published
      assert result.language == :en
      assert result.schema == Page
    end

    test "handles skip_cover option" do
      {:ok, parsed} = Liquex.parse("{{ entry.title }}", Brando.Villain.LiquexParser)

      entry = %Page{
        id: 1,
        title: "Test Page",
        status: :published,
        language: :en,
        uri: "test-page"
      }

      result = Generator.generate(Page, entry, parsed, skip_cover: true)
      assert result.cover == nil
    end

    test "handles string language" do
      {:ok, parsed} = Liquex.parse("{{ entry.title }}", Brando.Villain.LiquexParser)

      entry = %Page{
        id: 1,
        title: "Test Page",
        status: :published,
        language: "en",
        uri: "test-page"
      }

      result = Generator.generate(Page, entry, parsed, [])
      assert result.language == :en
    end

    test "trims outer whitespace from rendered Liquid titles" do
      {:ok, parsed} = Liquex.parse("  {{ entry.title }}\n", Liquex.Parser.Base)

      entry = %Page{
        id: 1,
        title: "Test Page",
        status: :published,
        language: :en,
        uri: "test-page"
      }

      result = Generator.generate(Page, entry, parsed, [])

      assert result.title == "Test Page"
    end

    test "rejects languages outside the schema's Ecto.Enum values" do
      entry = %Page{
        id: 1,
        title: "Test Page",
        status: :published,
        language: "unknown",
        uri: "test-page"
      }

      error =
        assert_raise ArgumentError, fn ->
          Generator.generate(Page, entry, "Test Page", [])
        end

      expected_languages = Ecto.Enum.values(Page, :language)

      assert Exception.message(error) ==
               "cannot generate identifier for Brando.Pages.Page with language \"unknown\"; " <>
                 "expected one of #{inspect(expected_languages)}"
    end

    test "prefers content images over the meta image fallback regardless of declaration order" do
      cover = %Brando.Images.Image{
        path: "/dummy/cover.jpg",
        sizes: %{"thumb" => "/dummy/thumb/cover.jpg"}
      }

      meta_image = %Brando.Images.Image{
        path: "/dummy/meta.jpg",
        sizes: %{"thumb" => "/dummy/thumb/meta.jpg"}
      }

      entry =
        struct(ProjectUpdate1,
          id: 1,
          title: "Test Project",
          status: :published,
          language: :en,
          cover: cover,
          meta_image: meta_image
        )

      result = Generator.generate(ProjectUpdate1, entry, "Test Project", [])

      assert result.cover == "/media/dummy/thumb/cover.jpg"
    end

    test "handles nil language" do
      {:ok, parsed} = Liquex.parse("{{ entry.title }}", Brando.Villain.LiquexParser)

      entry = %{
        __struct__: Page,
        id: 1,
        title: "Test Page",
        status: :published,
        language: nil,
        uri: "test-page"
      }

      result = Generator.generate(Page, entry, parsed, [])
      assert result.language == nil
    end
  end
end

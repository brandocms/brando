defmodule Brando.Blueprint.ValueTest do
  use ExUnit.Case, async: true

  alias Brando.Blueprint.Value

  doctest Value

  test "fallback can strip and truncate values resolved by path" do
    long_html = "<p>#{String.duplicate("a", 200)}</p>"

    assert Value.fallback(%{description: long_html}, [{:strip_tags_and_truncate, :description}]) ==
             String.duplicate("a", 157) <> "..."
  end

  test "the compatibility facade retains value helper behavior" do
    data = %{title: "<strong>Title</strong>"}

    assert Brando.Blueprint.Utils.fallback(data, [{:strip_tags, :title}]) == "Title"
    assert Brando.Blueprint.Utils.try_path(data, [:title]) == "<strong>Title</strong>"
  end

  test "try_path traverses mixed maps, keyword lists, and indexed lists" do
    data = %{
      settings: [
        seo: %{
          images: [
            %{"url" => "/images/cover.jpg"}
          ]
        }
      ]
    }

    assert Value.try_path(data, [:settings, :seo, :images, 0, "url"]) ==
             "/images/cover.jpg"

    assert Value.try_path([%{name: "First"}], [0, :name]) == "First"
  end

  test "try_path returns nil instead of raising on incompatible path steps" do
    assert Value.try_path(%{title: "Text"}, [:title, :missing]) == nil
    assert Value.try_path(%{items: []}, [:items, 4, :title]) == nil
    assert Value.try_path([%{title: "Text"}], [:title]) == nil
    assert Value.try_path([title: "Text"], [0]) == nil
    assert Value.try_path(%{items: [%{title: "Text"}]}, [:items, :title]) == nil
  end

  test "fallback preserves false, zero, and empty values" do
    data = %{enabled: false, count: 0, title: ""}

    assert Value.fallback(data, [:enabled, :count]) == false
    assert Value.fallback(data, [:missing, :count]) == 0
    assert Value.fallback(data, [:missing, :title]) == ""
  end

  test "locale encoding gives a language its main country's locale" do
    assert Value.encode_locale("en") == "en_US"
    assert Value.encode_locale("no") == "nb_NO"
    assert Value.encode_locale("nb") == "nb_NO"
    assert Value.encode_locale("nn") == "nn_NO"
    assert Value.encode_locale("de") == "de_DE"
    assert Value.encode_locale("sv") == "sv_SE"
    assert Value.encode_locale("da") == "da_DK"
    assert Value.encode_locale("pt") == "pt_PT"
    assert Value.encode_locale("ar") == "ar_AR"
  end

  test "locale encoding keeps a territory the code already has" do
    assert Value.encode_locale("de_AT") == "de_AT"
    assert Value.encode_locale("pt_BR") == "pt_BR"
    assert Value.encode_locale("pt-BR") == "pt_BR"
    assert Value.encode_locale("pt-br") == "pt_BR"
  end

  test "locale encoding ignores the case of the language" do
    assert Value.encode_locale("DE") == "de_DE"
    assert Value.encode_locale("Nb") == "nb_NO"
    assert Value.encode_locale("DE-at") == "de_AT"
  end

  test "locale encoding writes Norwegian with a territory as Bokmål" do
    assert Value.encode_locale("no_NO") == "nb_NO"
    assert Value.encode_locale("no-NO") == "nb_NO"
    assert Value.encode_locale("NO-se") == "nb_SE"
  end

  test "locale encoding knows Northern Sami" do
    assert Value.encode_locale("se") == "se_NO"
  end

  test "locale encoding keeps an unknown language that carries a territory" do
    assert Value.encode_locale("xx-US") == "xx_US"
  end

  test "locale encoding gives no locale for a language outside the table" do
    assert Value.encode_locale("xx") == nil
    assert Value.encode_locale("") == nil
    assert Value.encode_locale("deu") == nil
  end

  test "locale encoding takes a language as an Ecto.Enum loads it" do
    assert Value.encode_locale(:no) == "nb_NO"
    assert Value.encode_locale(:en) == "en_US"
    assert Value.encode_locale(:sv) == "sv_SE"
    assert Value.encode_locale(:xx) == nil
    assert Value.encode_locale(nil) == nil
  end

  describe "rendered_text/2" do
    test "separates adjacent block elements instead of running them together" do
      entry = %{rendered_blocks: "<h2>Tittel</h2><p>Brødtekst</p>"}
      assert Value.rendered_text(entry) == "Tittel Brødtekst"
    end

    test "decodes entities and squeezes whitespace" do
      entry = %{rendered_blocks: "<p>Design   &amp;\n   strategi &lt;3</p>"}
      assert Value.rendered_text(entry) == "Design & strategi <3"
    end

    test "drops comments whole, even ones holding angle brackets" do
      entry = %{
        rendered_blocks:
          "<!-- [+:C<23r4Ns9WUlz7Z8SpDsn3Jr>] --><h2>Identitet</h2><!-- !a[h2] -->" <>
            "<p>Strategi <!-- a\n multi-line <b>comment</b> --> og UX</p>"
      }

      assert Value.rendered_text(entry) == "Identitet Strategi og UX"
    end

    test "drops script and style contents" do
      entry = %{
        rendered_blocks:
          ~s|<style>.a > .b { color: red }</style><p>Tekst</p><script type="module">if (a < b) go()</script>|
      }

      assert Value.rendered_text(entry) == "Tekst"
    end

    test "a comment marker inside a script, or a script inside a comment, hides nothing else" do
      entry = %{
        rendered_blocks:
          ~s|<script>const marker = "<!--";</script><p>Tjenester</p><!-- [+:C<a>] -->| <>
            ~s|<!-- <script> --><p>og mer</p><script>go()</script>|
      }

      assert Value.rendered_text(entry) == "Tjenester og mer"
    end

    test "keeps the text of custom elements whose names start like script or style" do
      entry = %{rendered_blocks: "<style-guide><p>Farger</p></style-guide><style>p {}</style><script-x>Tekst</script-x>"}
      assert Value.rendered_text(entry) == "Farger Tekst"
    end

    test "truncates to the requested length" do
      entry = %{rendered_blocks: "<p>#{String.duplicate("a", 200)}</p>"}

      assert Value.rendered_text(entry) == String.duplicate("a", 157) <> "..."
      assert Value.rendered_text(entry, length: 20) == String.duplicate("a", 17) <> "..."
    end

    test "reads an alternate block field" do
      entry = %{rendered_body: "<p>Fra body</p>", rendered_blocks: "<p>Fra blocks</p>"}
      assert Value.rendered_text(entry, field: :body) == "Fra body"
    end

    test "returns nil for empty, missing or markup-only content" do
      assert Value.rendered_text(%{rendered_blocks: nil}) == nil
      assert Value.rendered_text(%{rendered_blocks: ""}) == nil
      assert Value.rendered_text(%{rendered_blocks: "<div><br></div>"}) == nil
      assert Value.rendered_text(%{}) == nil
    end

    test "composes with fallback/1 so a filled meta_description still wins" do
      entry = %{meta_description: "Manuell beskrivelse", rendered_blocks: "<p>Fra blokker</p>"}

      assert Value.fallback([entry.meta_description, Value.rendered_text(entry)]) ==
               "Manuell beskrivelse"

      blank = %{meta_description: nil, rendered_blocks: "<p>Fra blokker</p>"}
      assert Value.fallback([blank.meta_description, Value.rendered_text(blank)]) == "Fra blokker"
    end
  end
end

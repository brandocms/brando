defmodule Brando.Villain.TranslationTest do
  # Not async: the identity used for interpolation is in the site cache.
  use Brando.ConnCase, async: false

  import Brando.Test.Support, only: [preserve_cache: 1, put_site_cache: 2]

  alias Brando.Content.{Block, Module, Var}
  alias Brando.Pages.Page
  alias Brando.Villain

  @greeting %{
    "en" => ~S(Welcome to "%{company}", %{name} & %{name}! {{ entry.title }}),
    "no" => ~S(Hei, %{name}! Velkommen til "%{company}".)
  }
  @email %{"en" => ~S(Your "email" & <more>), "no" => "Din e-post"}
  @interpolate "{{ t.greeting | interpolate: name: entry.title, company: company }}"

  defp block(id), do: %Block{type: :module, module_id: id, uid: "block-#{id}", children: [], vars: [], refs: []}

  test "preview and published rendering follow the entry language and escape text and attributes once" do
    code = """
    <input placeholder="{{ t.email }}" aria-label="{{ t.email }}">
    <p title="#{@interpolate}">#{@interpolate}</p>{% t no 'Norsk' %}
    """

    module = %Module{id: 1, code: code, translations: %{"greeting" => @greeting, "email" => @email}}
    company = %Var{key: "company", type: :string, value: ~S(A & B's "Studio")}
    block = %{block(1) | vars: [company]}
    title = ~S(Ada "%{company}" <&> {% t en 'oops' %})

    for {language, email, greeting} <- [
          {:en, @email["en"], ~s(Welcome to "#{company.value}", #{title} & #{title}! {{ entry.title }})},
          {:no, @email["no"], ~s(Hei, #{title}! Velkommen til "#{company.value}".)},
          {:sv, @email["en"], ~s(Welcome to "#{company.value}", #{title} & #{title}! {{ entry.title }})}
        ] do
      page = %Page{title: title, language: language}
      assert {:ok, html} = Villain.parse_checked([%{block: block}], page, modules: [module])
      assert Villain.render_block(block, page, modules: [module]) == html
      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.attribute(LazyHTML.query(doc, "input"), "placeholder") == [email]
      assert LazyHTML.attribute(LazyHTML.query(doc, "input"), "aria-label") == [email]
      assert LazyHTML.attribute(LazyHTML.query(doc, "p"), "title") == [greeting]
      assert doc |> LazyHTML.query("p") |> LazyHTML.text() == greeting
      assert html =~ "Norsk" == (language == :no)
    end
  end

  test "only an unchecked editor render omits an incomplete interpolation" do
    module = %Module{id: 1, code: "<p>#{@interpolate}</p>", translations: %{"greeting" => @greeting}}
    page = %Page{language: :en, title: "Ada"}
    opts = [modules: [module], annotate_blocks: true]

    assert_raise Liquex.Error, ~r/Missing interpolation argument company/, fn ->
      Villain.render_block(block(1), page, modules: [module])
    end

    assert {:error, [%{message: message}]} = Villain.parse_checked([%{block: block(1)}], page, opts)
    assert message =~ "Missing interpolation argument company for t.greeting [en]"
    assert Villain.parse([%{block: block(1)}], page, opts) =~ "<p></p>"
  end

  test "missing and non-text interpolation inputs fail the checked render" do
    for input <- ["t.greetng", "4"] do
      code = "{{ #{input} | interpolate: name: entry.title }}"
      module = %Module{id: 1, code: code, translations: %{"greeting" => @greeting}}

      assert {:error, [%{kind: :render, message: message}]} =
               Villain.parse_checked([%{block: block(1)}], %Page{language: :en, title: "Ada"}, modules: [module])

      assert message =~ "interpolate expects a translation string"
    end
  end

  test "a nonprintable value inside a list or a map diagnoses the interpolation argument" do
    code = "{{ t.label | interpolate: text: entry.item }}"
    module = %Module{id: 1, code: code, translations: %{"label" => %{"en" => "[%{text}]"}}}
    data = %Brando.Villain.Blocks.HeaderBlock.Data{}

    for value <- [%{"item" => [data]}, ["Title", data]] do
      page = Map.put(%Page{language: :en}, :item, value)

      assert {:error, [%{kind: :render, message: message}]} =
               Villain.parse_checked([%{block: block(1)}], page, modules: [module])

      assert message =~ "Invalid interpolation argument text for t.label [en]"
    end
  end

  defp assert_interpolation(argument, expected, block, children \\ []) do
    output = "{{ t.label | interpolate: text: #{argument} }}"
    code = ~s(<p title="#{output}">#{output}</p>)
    code = if children == [], do: code, else: "{% for child in entries %}#{code}{% endfor %}"
    module = %Module{id: 1, code: code, translations: %{"label" => %{"en" => "[%{text}]"}}}
    page = %Page{language: :en}
    assert {:ok, html} = Villain.parse_checked([%{block: block}], page, modules: [module | children])
    paragraph = html |> LazyHTML.from_fragment() |> LazyHTML.query("p")
    assert LazyHTML.attribute(paragraph, "title") == ["[#{expected}]"]
    assert LazyHTML.text(paragraph) == "[#{expected}]"
  end

  for {argument, field} <- [{"cta.link_text", :link_text}, {"cta", :value}] do
    test "interpolates #{argument} once in text and attributes" do
      link = %Var{
        key: "cta",
        type: :link,
        link_type: :url,
        value: "/terms?a=1&b=2",
        link_text: ~S(Terms & "conditions" {{ entry.title }} %{text} &amp;)
      }

      assert_interpolation(unquote(argument), Map.fetch!(link, unquote(field)), %{block(1) | vars: [link]})
    end
  end

  for argument <- ["child.vars.title", "entries[0].vars.title"] do
    test "interpolates #{argument} once in text and attributes" do
      title = %Var{key: "title", type: :string, value: ~S(A & "B" {{ entry.title }} %{text} &amp;)}
      child = %{block(2) | vars: [title], type: :module_entry}
      parent = %{block(1) | multi: true, children: [child]}
      assert_interpolation(unquote(argument), title.value, parent, [%Module{id: 2, code: "Child"}])
    end
  end

  test "a record field keeps its printed characters, literal arguments and dictionary text stay literal" do
    page = %Page{language: :en, title: "Kunnskaps&shy;banken &amp; &lt;more&gt;"}
    code = "<i>{{ entry.title }}</i><p>{{ t.heading | interpolate: title: entry.title, label: '&shy;' }}</p>"
    module = %Module{id: 1, code: code, translations: %{"heading" => %{"en" => "%{title} %{label} &amp;"}}}
    assert {:ok, html} = Villain.parse_checked([%{block: block(1)}], page, modules: [module])
    doc = LazyHTML.from_fragment(html)
    direct = doc |> LazyHTML.query("i") |> LazyHTML.text()
    assert direct == "Kunnskaps\u00ADbanken & <more>"
    assert doc |> LazyHTML.query("p") |> LazyHTML.text() == direct <> " &shy; &amp;"
  end

  test "picture reads a translation as typed and prints it once" do
    image = Brando.Factory.insert(:image, creator: Brando.Factory.insert(:random_user))
    page = Map.put(%Page{language: :en}, :cover, image)
    alt = ~S(Cats & dogs "quoted" &amp; {{ entry.title }})
    translations = %{"alt" => %{"en" => alt}, "caption" => %{"en" => "Photo: %{name}"}}

    for {prefix, argument, expected} <- [
          {"", "t.alt", alt},
          {"{% assign label = t.caption | interpolate: name: t.alt %}", "label", "Photo: " <> alt}
        ] do
      code = prefix <> "{% picture entry.cover { lazyload: false, alt: #{argument} } %}"
      module = %Module{id: 1, code: code, translations: translations}
      assert {:ok, html} = Villain.parse_checked([%{block: block(1)}], page, modules: [module])

      assert html |> LazyHTML.from_fragment() |> LazyHTML.query("img") |> LazyHTML.attribute("alt") |> Enum.uniq() == [
               expected
             ]
    end
  end

  test "route reads a fixed translation as typed" do
    page = %Page{language: :en, title: "Cats & dogs"}
    module = %Module{id: 1, code: "{% route page_path show { t.alt } %}", translations: %{"alt" => %{"en" => page.title}}}
    reference = %{module | code: "{% route page_path show { entry.title } %}"}
    assert {:ok, expected} = Villain.parse_checked([%{block: block(1)}], page, modules: [reference])
    assert {:ok, ^expected} = Villain.parse_checked([%{block: block(1)}], page, modules: [module])
  end

  test "Markdown keeps fixed translations and interpolated text as typed" do
    code = "{{ t.alt }} {{ t.caption | interpolate: name: entry.title }}"
    translations = %{"alt" => %{"en" => "Cats & dogs"}, "caption" => %{"en" => "Photo: %{name}"}}

    module =
      Brando.Factory.insert(:module, code: code, markdown_code: code, translations: translations, vars: [], refs: [])

    page = %Page{language: :en, title: "A &amp; B"}
    assert Villain.Markdown.render([%{block: block(module.id)}], page) == "Cats & dogs Photo: A &amp; B"
  end

  test "interpolates the identity, literal values and numbers as text" do
    preserve_cache(:identity)
    company = ~S(Books &amp; "Paper")
    put_site_cache(:identity, %{"en" => %{name: company}})

    code = ~S(<p>{{ t.info | interpolate: company: identity.name, label: 'A &amp; B', count: 3 }}</p>)
    translations = %{"info" => %{"en" => "%{company} < %{label} > %{count}"}}
    module = %Module{id: 1, code: code, translations: translations}
    assert {:ok, html} = Villain.parse_checked([%{block: block(1)}], %Page{language: :en}, modules: [module])
    assert html |> LazyHTML.from_fragment() |> LazyHTML.text() == "Books & \"Paper\" < A &amp; B > 3"
  end

  test "each multi module and child has its own scope, including an empty dictionary and a legacy t var" do
    modules = [
      %Module{id: 1, code: "{{ t.label }}[{{ content }}]", translations: %{"label" => %{"en" => "parent"}}},
      %Module{id: 2, code: "{{ t.label }}", translations: %{"label" => %{"en" => "child"}}},
      %Module{id: 3, code: "no:{{ t.label }}!"},
      %Module{id: 4, code: "{{ t }}"}
    ]

    legacy = %{block(4) | vars: [%Var{key: "t", type: :string, value: "legacy & safe"}]}
    parent = %{block(1) | multi: true, children: [block(2), block(3), legacy]}
    page = %Page{language: :en}
    assert Villain.parse([%{block: parent}], page, modules: modules) == "parent[child\nno:!\nlegacy &amp; safe]"
  end

  test "the template still works when a translation edit removes the last placeholder" do
    module = %Module{id: 1, code: @interpolate, translations: %{"greeting" => %{"en" => "Welcome & hello"}}}
    page = %Page{language: :en}
    assert {:ok, "Welcome &amp; hello"} = Villain.parse_checked([%{block: block(1)}], page, modules: [module])
  end

  test "missing values and printing a parameterized string directly fail the checked render" do
    for code <- ["{{ t.greeting }}", @interpolate, "{{ t.greeting | interpolate: name: 'Ada' }}"] do
      module = %Module{id: 1, code: code, translations: %{"greeting" => @greeting}}
      page = %Page{language: :en, title: "Ada"}

      assert {:error, [%{kind: :render, message: message}]} =
               Villain.parse_checked([%{block: block(1)}], page, modules: [module])

      assert message =~ "company"
      assert message =~ "t.greeting [en]"
    end
  end
end

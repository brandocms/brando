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

  test "interpolates the identity, literal values and numbers as text" do
    preserve_cache(:identity)
    company = ~S(Books &amp; "Paper")
    put_site_cache(:identity, %{"en" => %{name: company}})

    code = ~S(<p>{{ t.info | interpolate: company: identity.name, label: 'A &amp; B', count: 3 }}</p>)
    translations = %{"info" => %{"en" => "%{company} < %{label} > %{count}"}}
    module = %Module{id: 1, code: code, translations: translations}
    assert {:ok, html} = Villain.parse_checked([%{block: block(1)}], %Page{language: :en}, modules: [module])
    assert html |> LazyHTML.from_fragment() |> LazyHTML.text() == "#{company} < A &amp; B > 3"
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

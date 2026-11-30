defmodule Brando.RichText.IdentifierLinksTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Identifier
  alias Brando.RichText.IdentifierLinks

  @targets %{34 => {56, "/en/about"}}

  describe "repoint/2" do
    test "changes the id and href of a double-quoted anchor and nothing else" do
      html = ~s(<p>Read <a href="/no/om" data-identifier-id="34" class="x">more</a> here.</p>)

      assert IdentifierLinks.repoint(html, @targets) ==
               ~s(<p>Read <a href="/en/about" data-identifier-id="56" class="x">more</a> here.</p>)
    end

    test "keeps single quotes, unquoted ids and entities around the anchor" do
      html = ~s(<p>R&amp;D &mdash; <a data-identifier-id=34 href='/no/om' target='_blank'>om&nbsp;oss</a></p>)

      assert IdentifierLinks.repoint(html, @targets) ==
               ~s(<p>R&amp;D &mdash; <a data-identifier-id=56 href='/en/about' target='_blank'>om&nbsp;oss</a></p>)
    end

    test "leaves anchor-shaped text in comments, attribute values and raw text alone" do
      html =
        ~s(<!-- <a href="/no/om" data-identifier-id="34"> --><span title='<a data-identifier-id="34">'>x</span>) <>
          ~s(<textarea><a data-identifier-id="34" href="/no/om"></textarea>) <>
          ~s(<a href="/no/om" data-identifier-id="34">om</a>)

      assert IdentifierLinks.repoint(html, @targets) ==
               ~s(<!-- <a href="/no/om" data-identifier-id="34"> --><span title='<a data-identifier-id="34">'>x</span>) <>
                 ~s(<textarea><a data-identifier-id="34" href="/no/om"></textarea>) <>
                 ~s(<a href="/en/about" data-identifier-id="56">om</a>)

      assert IdentifierLinks.ids(html) == [34]
    end

    test "repoints every anchor to the identifier and leaves typed URLs and other ids" do
      html =
        ~s(<a href="/no/om" data-identifier-id="34">a</a> <a href="/no/om">typed</a> ) <>
          ~s(<a data-identifier-id="34" href="/no/om-oss">b</a> <a href="/no/annet" data-identifier-id="7">c</a>)

      assert IdentifierLinks.repoint(html, @targets) ==
               ~s(<a href="/en/about" data-identifier-id="56">a</a> <a href="/no/om">typed</a> ) <>
                 ~s(<a data-identifier-id="56" href="/en/about">b</a> <a href="/no/annet" data-identifier-id="7">c</a>)
    end

    test "escapes the href as an attribute value in the anchor's quotes" do
      targets = %{34 => {56, ~s(/en/a?x=1&y="2"&z='3')}}

      assert IdentifierLinks.repoint(~s(<a href="/no" data-identifier-id="34">a</a>), targets) ==
               ~s(<a href="/en/a?x=1&amp;y=&quot;2&quot;&amp;z=&#39;3&#39;" data-identifier-id="56">a</a>)

      assert IdentifierLinks.repoint(~s(<a href='/no' data-identifier-id='34'>a</a>), targets) ==
               ~s(<a href='/en/a?x=1&amp;y=&quot;2&quot;&amp;z=&#39;3&#39;' data-identifier-id='56'>a</a>)

      assert IdentifierLinks.repoint(~s(<a href=/no data-identifier-id=34>a</a>), targets) ==
               ~s(<a href="/en/a?x=1&amp;y=&quot;2&quot;&amp;z=&#39;3&#39;" data-identifier-id=56>a</a>)
    end

    test "gives an anchor without an href one, and an empty href its value" do
      assert IdentifierLinks.repoint(~s(<a data-identifier-id="34" class="x">a</a>), @targets) ==
               ~s(<a data-identifier-id="56" href="/en/about" class="x">a</a>)

      assert IdentifierLinks.repoint(~s(<a href data-identifier-id="34">a</a>), @targets) ==
               ~s(<a href="/en/about" data-identifier-id="56">a</a>)
    end

    test "uses the first of a repeated attribute, as browsers do" do
      html = ~s(<a href="/no" data-identifier-id="34" data-identifier-id="9" href="/x">a</a>)

      assert IdentifierLinks.repoint(html, @targets) ==
               ~s(<a href="/en/about" data-identifier-id="56" data-identifier-id="9" href="/x">a</a>)
    end

    test "leaves ids that are not digits, unclosed tags and unmapped ids" do
      for html <- [
            ~s(<a href="/no" data-identifier-id=" 34">a</a>),
            ~s(<a href="/no" data-identifier-id="34x">a</a>),
            ~s(<a href="/no" data-identifier-id="34\n">a</a>),
            ~s(<p>x</p><a href="/no" data-identifier-id="34"),
            ~s(<a href="/no" data-identifier-id="35">a</a>),
            ~s(<abbr data-identifier-id="34">a</abbr>)
          ] do
        assert IdentifierLinks.repoint(html, @targets) == html
      end
    end

    test "reads multi-byte text around the anchors" do
      html = ~s(<p>Ærlig talt — <a href="/no/om" data-identifier-id="34">øl</a> 🍺</p>)

      assert IdentifierLinks.repoint(html, @targets) ==
               ~s(<p>Ærlig talt — <a href="/en/about" data-identifier-id="56">øl</a> 🍺</p>)
    end
  end

  test "ids/1 lists each identifier once, in order" do
    html = ~s(<a data-identifier-id="7">a</a><A HREF="/x" Data-Identifier-Id='34'>b</A><a data-identifier-id=7>c</a>)
    assert IdentifierLinks.ids(html) == [7, 34]
    assert IdentifierLinks.ids(nil) == []
  end

  test "ids/1 leaves out a value that is not a whole number an id can be" do
    for value <- ["34\n", "99999999999999999999"] do
      assert IdentifierLinks.ids(~s(<a href="/no" data-identifier-id="#{value}">a</a>)) == []
    end
  end

  describe "target/1" do
    test "is the identifier's address as the link picker writes it" do
      assert IdentifierLinks.target(%Identifier{id: 5, url: "/en/about"}) == {5, "/en/about"}

      assert IdentifierLinks.target(%Identifier{id: 5, url: nil, external_url: "example.com/a"}) ==
               {5, "https://example.com/a"}
    end

    test "is nil for an identifier without an address or with one the picker refuses" do
      assert IdentifierLinks.target(%Identifier{id: 5, url: nil}) == nil
      assert IdentifierLinks.target(%Identifier{id: 5, url: "javascript:alert(1)"}) == nil
      assert IdentifierLinks.target(nil) == nil
    end
  end
end

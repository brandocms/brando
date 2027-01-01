defmodule Brando.EditSessionRichTextTest do
  use ExUnit.Case, async: true

  alias Brando.EditSession.RichText
  alias Brando.EditSession.Text
  alias Yex.Doc

  @key {:entry, :introduction}

  test "a seed keeps the original HTML and projects structured nodes, links and marks" do
    for html <- [
          "<p>Hello <strong>friends</strong>!</p>",
          ~s(<h2 class="lead">A &amp; B</h2><ul><li><p>Text</p></li></ul>),
          ~s(<p><a href="/rooms">Rooms</a><br>and <em>gardens</em></p>),
          ~s(<p>Read<sup data-footnote-uid="ref">•</sup></p>)
        ] do
      assert {:ok, field, text} = Text.bind(Text.new(), @key, :rich, html)
      assert field.value == html
      assert Text.values(text) == %{}
      assert {:ok, ^html} = RichText.read(Doc.get_xml_fragment(text.doc, field.name))
    end
  end

  test "unsupported content and unsafe links never become shared edits" do
    for html <- [
          "<p><custom>unknown</custom></p>",
          ~s(<p data-version="legacy">a</p>),
          ~s(<p><a href="javascript:bad">a</a></p>)
        ] do
      assert :error = Text.bind(Text.new(), @key, :rich, html)
    end

    {:ok, field, text} = Text.bind(Text.new(), @key, :rich, "<p>Hello</p>")
    client = Doc.new()
    :ok = Yex.apply_update(client, field.snapshot)
    para = client |> Doc.get_xml_fragment(field.name) |> Yex.XmlFragment.get(0)
    Yex.XmlText.format(Yex.XmlElement.get(para, 0), 0, 5, %{"link" => %{"href" => "javascript:bad"}})
    assert :error = Text.update(text, @key, field.name, Base.encode64(Yex.encode_state_as_update!(client)))
    assert {:ok, "<p>Hello</p>"} = RichText.read(Doc.get_xml_fragment(text.doc, field.name))
  end

  # Pasted from a PDF. Neither a draft nor an entry can hold it
  test "a null character is no part of the text, nor does it hide what a link goes to" do
    {:ok, field, text} = Text.bind(Text.new(), @key, :rich, "<p>Hello</p>")

    edit = fn action ->
      client = Doc.new()
      :ok = Yex.apply_update(client, field.snapshot)
      action.(client |> Doc.get_xml_fragment(field.name) |> Yex.XmlFragment.get(0) |> Yex.XmlElement.get(0))
      Text.update(text, @key, field.name, Base.encode64(Yex.encode_state_as_update!(client)))
    end

    assert {:ok, %{value: "<p>Hello, world</p>"}, _} = edit.(&Yex.XmlText.insert(&1, 5, ", wo\0rld\0"))
    assert :error = edit.(&Yex.XmlText.format(&1, 0, 5, %{"link" => %{"href" => "java\0script:bad"}}))
  end

  test "resetting a sibling keeps unsupported saved HTML without recreating its document" do
    html = ~s(<p data-version="legacy">Outside</p>)
    {:ok, rich, text} = Text.bind(Text.new(), @key, :rich, "<p>Old</p>")
    {:ok, title, text} = Text.bind(text, {:entry, :title}, :plain, "Title")
    {[_], saved, []} = Text.saved(text, %{title: title.value, introduction: html}, {:outside, []})
    {[_], reset} = Text.replace(saved, %{{:entry, :title} => "Changed"})
    assert Text.values(reset) == %{introduction: html, title: "Changed"}
    assert Text.dirty(reset) == %{title: "Changed"}
    assert :error = Text.bind(reset, @key, :rich, rich.value)
    assert [{_, _}] = Doc.root_refs(reset.doc)
  end

  test "formatting and an insertion from different clients merge in either order" do
    {:ok, field, _} = Text.bind(Text.new(), @key, :rich, "<p>Walk here</p>")

    edit = fn action ->
      doc = Doc.new()
      :ok = Yex.apply_update(doc, field.snapshot)
      vector = Yex.encode_state_vector!(doc)
      paragraph = doc |> Doc.get_xml_fragment(field.name) |> Yex.XmlFragment.get(0)
      action.(Yex.XmlElement.get(paragraph, 0))
      Base.encode64(Yex.encode_state_as_update!(doc, vector))
    end

    bold = edit.(&Yex.XmlText.format(&1, 0, 4, %{"bold" => %{}}))
    append = edit.(&Yex.XmlText.insert(&1, 9, " 🌱"))

    for updates <- [[bold, append], [append, bold, append]] do
      start = %{Text.new() | fields: %{@key => field}}
      :ok = Yex.apply_update(start.doc, field.snapshot)

      result =
        Enum.reduce(updates, start, fn update, text ->
          {:ok, _, next} = Text.update(text, @key, field.name, update)
          next
        end)

      assert Text.values(result) == %{introduction: "<p><strong>Walk</strong> here 🌱</p>"}
    end
  end

  test "a continuous button, link or anchor encloses all runs when another paragraph changes" do
    for {open, close} <- [
          {~s(<a class="action-button" href="/x">), "</a>"},
          {~s(<a href="/x">), "</a>"},
          {~s(<span data-type="jump-anchor" id="there">), "</span>"}
        ] do
      first = "<p>#{open}Read <strong>this</strong> now#{close}</p>"
      {:ok, field, text} = Text.bind(Text.new(), @key, :rich, first <> "<p>Hello</p>")
      client = Doc.new()
      :ok = Yex.apply_update(client, field.snapshot)
      para = client |> Doc.get_xml_fragment(field.name) |> Yex.XmlFragment.get(1)
      Yex.XmlText.insert(Yex.XmlElement.get(para, 0), 5, "!")
      assert {:ok, _, next} = Text.update(text, @key, field.name, Base.encode64(Yex.encode_state_as_update!(client)))
      assert Text.values(next).introduction == first <> "<p>Hello!</p>"
    end
  end

  test "a longer crossing note splits at the edge of a button or jump anchor" do
    for {open, close} <- [
          {~s(<a class="action-button" href="/x">), "</a>"},
          {~s(<span data-type="jump-anchor" id="there">), "</span>"}
        ] do
      note = ~s(<span data-brando-note="42">)
      first = "<p>#{open}Read #{note}this</span>#{close}#{note} and <strong>that</strong></span></p>"
      {:ok, field, text} = Text.bind(Text.new(), @key, :rich, first <> "<p>Hello</p>")
      client = Doc.new()
      :ok = Yex.apply_update(client, field.snapshot)
      para = client |> Doc.get_xml_fragment(field.name) |> Yex.XmlFragment.get(1)
      Yex.XmlText.insert(Yex.XmlElement.get(para, 0), 5, "!")
      {:ok, _, next} = Text.update(text, @key, field.name, Base.encode64(Yex.encode_state_as_update!(client)))
      html = Text.values(next).introduction
      assert Brando.Notes.strip_marks(html) == "<p>#{open}Read this#{close} and <strong>that</strong></p><p>Hello!</p>"
      assert html == first <> "<p>Hello!</p>"
    end
  end

  test "only whitespace between block elements can be ignored" do
    html = "<p>A <em>B</em> C</p>\n  <blockquote>\n<p> D </p>\n</blockquote>"
    assert {:ok, field, text} = Text.bind(Text.new(), @key, :rich, html)
    assert field.value == html

    assert {:ok, "<p>A <em>B</em> C</p><blockquote><p> D </p></blockquote>"} =
             RichText.read(Doc.get_xml_fragment(text.doc, field.name))

    assert :error = Text.bind(Text.new(), @key, :rich, "<p>A</p>orphan<p>B</p>")
    assert :error = Text.bind(Text.new(), @key, :rich, "<p>A</p>&nbsp;<p>B</p>")
  end
end

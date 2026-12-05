defmodule Brando.Villain.EscapedEditorTextTest do
  # What an editor types as text prints as text: a string var and a heading
  # show markup typed into them as written, in an attribute too, while a
  # rich-text var renders its formatting.
  use ExUnit.Case, async: true
  use Brando.ConnCase

  alias Brando.Factory

  @typed ~s(<em>Tom</em> & "Jerry")

  setup do
    user = Factory.insert(:random_user)

    {:ok, module} =
      Brando.Content.create_module(
        Factory.params_for(:module,
          code:
            ~s(<section><p class="headline" title="{{ headline }}">{{ headline }}</p>) <>
              ~s({% ref refs.heading %}<div class="body">{{ body }}</div></section>),
          refs: [
            %{
              name: "heading",
              uid: Brando.Utils.generate_uid(),
              data: %{type: "header", data: %{text: "Heading", level: 2}}
            }
          ],
          vars: [
            %{type: "string", key: "headline", label: "Headline", value: "Headline"},
            %{type: "rich_text", key: "body", label: "Body", value: "<p>Body</p>"}
          ]
        ),
        user
      )

    {:ok, module: module}
  end

  test "markup typed into a string var or a heading prints as text, rich text as formatting", %{module: module} do
    html =
      Brando.Test.Blocks.render_block(module,
        vars: %{"headline" => @typed, "body" => "<p>Formatted <strong>body</strong></p>"},
        refs: %{"heading" => %{text: "First <b>line</b>\nSecond line"}}
      )

    doc = LazyHTML.from_fragment(html)
    [headline] = doc |> LazyHTML.query(".headline") |> Enum.to_list()
    assert LazyHTML.text(headline) == @typed
    assert LazyHTML.attribute(headline, "title") == [@typed]
    assert headline |> LazyHTML.query("em") |> Enum.empty?()

    [heading] = doc |> LazyHTML.query("h2") |> Enum.to_list()
    assert LazyHTML.text(heading) =~ "First <b>line</b>"
    assert heading |> LazyHTML.query("b") |> Enum.empty?()
    assert heading |> LazyHTML.query("br") |> Enum.count() == 1

    assert doc |> LazyHTML.query(".body strong") |> LazyHTML.text() == "body"
  end
end

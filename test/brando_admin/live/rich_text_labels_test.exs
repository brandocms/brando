defmodule BrandoAdmin.RichTextLabelsTest do
  # The page has the text of the rich text editors once. What is on an editor
  # goes along with every letter somebody writes in it.
  use Brando.LiveCase, async: true

  alias Brando.BlockFixtures
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.Input.RichTextLabels

  setup c do
    Gettext.put_locale(Brando.Gettext, to_string(c.current_user.language))
    {:ok, labels: RichTextLabels.labels(), footnotes: RichTextLabels.footnotes()}
  end

  defp uid, do: Brando.Utils.generate_uid()

  defp decoded(html, attribute), do: html |> LazyHTML.attribute(attribute) |> Enum.map(&Jason.decode!(&1, keys: :atoms))

  test "the page has them on its body", c do
    page = Factory.insert(:page, creator: c.current_user)

    html =
      c.conn
      |> get("/admin/pages/update/#{page.id}")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("body")

    assert decoded(html, "data-tiptap-labels") == [c.labels]
    assert decoded(html, "data-footnote-labels") == [c.footnotes]
  end

  test "an editor has none, but for what its module says while it is empty", c do
    page = Factory.insert(:page, creator: c.current_user, title: "Labels", uri: "labels")

    for {placeholder, n} <- Enum.with_index([nil, "Say where it is"]) do
      text = %{"type" => "text", "data" => %{"text" => "<p>Text</p>", "placeholder" => placeholder}}

      module =
        Fixtures.module!(c.current_user, "Text #{n}", "{% ref refs.text %}",
          refs: [%{name: "text", uid: uid(), data: text}]
        )

      refs = [%{"name" => "text", "uid" => uid(), "data" => text}]
      BlockFixtures.insert_root!(c.current_user, page, n, %{"uid" => uid(), "module_id" => module.id, "refs" => refs})
    end

    {view, _} = live_form(c.conn, "/admin/pages/update/#{page.id}")
    editors = view |> settle() |> LazyHTML.from_fragment() |> LazyHTML.query("[phx-hook='Brando.TipTap']")
    assert LazyHTML.attribute(editors, "data-tiptap-placeholder") == ["Say where it is"]
    refute LazyHTML.to_html(editors) =~ c.labels.resetStyle
    refute LazyHTML.to_html(editors) =~ c.footnotes.add
  end
end

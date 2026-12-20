defmodule BrandoAdmin.Components.Form.DraftPreviewTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.TextDiff

  test "a change from an integer to a float keeps both representations" do
    saved = %{"main" => %{"amount" => 1}}
    recovered = %{"main" => %{"amount" => 1.0}}

    assert [%{before: [_, %{text: "1"}], after: [_, %{text: "1.0"}]}] =
             DraftPreview.comparisons(saved, recovered)
  end

  test "only Review includes unchanged block visibility and page hierarchy" do
    block = %{"type" => "module", "refs" => [], "active" => false}
    saved = %{"main" => %{"uri" => "story", "parent_id" => 17}, "blocks" => %{"blocks" => [block]}}
    opts = [schema: Brando.Pages.Page, references: %{}]

    assert [%{before: visibility, after: visibility}, %{before: page, after: page}] =
             DraftPreview.comparisons(saved, saved, [review: true] ++ opts)

    assert Enum.map(visibility, & &1.text) == ["Active", "No"]
    assert Enum.map(page, & &1.text) == ["Parent ID", "17", "Uri", "story"]
    assert [%{before: [%{text: "Uri"}, %{text: "story"}]}] = DraftPreview.comparisons(saved, saved, opts)
  end

  test "compares multiline content against saved values without ref editor configuration" do
    ref = %{
      "name" => "text",
      "data" => %{
        "type" => "text",
        "data" => %{
          "text" => "<p>Introduction</p><p>Saved paragraph</p>",
          "extensions" => ["h2", "bold"],
          "footnote_module_set" => "Footnotes"
        }
      }
    }

    saved = %{"blocks" => %{"blocks" => [%{"block" => %{"refs" => [ref]}}]}}

    recovered =
      put_in(
        saved,
        ["blocks", "blocks", Access.at(0), "block", "refs", Access.at(0), "data", "data", "text"],
        "<p>Introduction</p><p>Recovered paragraph</p>"
      )

    assert [%{title: "Block 1", before: before, after: after_lines}] = DraftPreview.comparisons(saved, recovered)
    diff = TextDiff.compare(before, after_lines)
    assert diff.added == 1
    assert diff.removed == 1
    assert Enum.any?(diff.rows, &(&1.kind == :eq && &1.text == "Introduction"))
    assert Enum.any?(diff.rows, &(&1.kind == :del && &1.text == "Saved paragraph"))
    assert Enum.any?(diff.rows, &(&1.kind == :ins && &1.text == "Recovered paragraph"))
    refute Enum.any?(after_lines, &(&1.text in ["h2", "bold", "Footnotes"]))

    assert get_in(recovered, [
             "blocks",
             "blocks",
             Access.at(0),
             "block",
             "refs",
             Access.at(0),
             "data",
             "data",
             "extensions"
           ]) == ["h2", "bold"]
  end

  test "keeps removed sections, false values and equal text in different fields distinct" do
    saved = %{
      "main" => %{"title" => "Same text", "active" => false},
      "blocks" => %{"blocks" => [%{"description" => "Removed block"}]}
    }

    recovered = %{"main" => %{"subtitle" => "Same text", "active" => false}}
    sections = DraftPreview.comparisons(saved, recovered)
    entry = Enum.find(sections, &(&1.title == "Entry fields"))
    diff = TextDiff.compare(entry.before, entry.after)
    assert Enum.any?(diff.rows, &(&1.kind == :eq && &1.text == "false"))
    assert Enum.any?(diff.rows, &(&1.kind == :del && &1.text == "Same text"))
    assert Enum.any?(diff.rows, &(&1.kind == :ins && &1.text == "Same text"))
    assert %{after: [], before: [_ | _]} = Enum.find(sections, &(&1.title == "Block 1"))
    assert DraftPreview.comparisons(%{}, %{}) == []
  end

  test "shows nested recovery text, false values and media references without serialization metadata" do
    payload = %{
      "main" => %{"title" => "Campaign", "active" => false, "meta_image_id" => 42},
      "blocks" => %{
        "blocks" => [
          %{
            "id" => 10,
            "block" => %{
              "uid" => "private-block-identity",
              "module_id" => 20,
              "refs" => [%{"name" => "heading", "data" => %{"text" => "<p>Hello <strong>world</strong></p>"}}],
              "children" => [%{"vars" => [%{"key" => "name", "type" => "string", "value" => "Alex"}]}]
            }
          }
        ]
      },
      "transformers" => %{"items" => [%{"title" => "Related item"}]},
      "modules" => %{"20" => %{"code" => "Internal module template"}}
    }

    sections = DraftPreview.sections(payload)
    rows = Enum.flat_map(sections, & &1.rows)
    assert %{field: "Active", value: false} in rows
    assert %{field: "Meta image ID", value: 42} in rows
    assert %{field: "Heading › Text", value: "Hello world"} in rows
    assert %{field: "Children › 1 › Name", value: "Alex"} in rows
    assert %{field: "1 › Title", value: "Related item"} in rows
    refute Enum.any?(rows, &(&1.value in [10, 20, "private-block-identity", "Internal module template"]))
    assert get_in(payload, ["blocks", "blocks", Access.at(0), "block", "uid"]) == "private-block-identity"
  end

  test "media and related entries retain identity, names and previews across replacements and removals" do
    alias DraftPreview.References

    reference = fn kind, id, name ->
      %References{kind: kind, id: id, title: name, detail: "Preview details", thumbnail: "/media/preview.jpg"}
    end

    references = %{
      {:image, 1} => reference.(:image, 1, "cover.jpg"),
      {:image, 2} => reference.(:image, 2, "cover.jpg"),
      {:file, 3} => reference.(:file, 3, "guide.pdf"),
      {:video, 4} => reference.(:video, 4, "Launch film"),
      {:entry, 5} => reference.(:entry, 5, "Related story")
    }

    saved = %{
      "main" => %{"image_id" => 1, "file_id" => 3},
      "blocks" => %{"blocks" => [%{"refs" => [%{"name" => "hero", "image_id" => 1, "data" => %{}}]}]}
    }

    recovered = %{
      "main" => %{"image_id" => "2", "image" => nil, "video_id" => 4, "related" => [%{"identifier_id" => 5}]},
      "blocks" => %{
        "blocks" => [
          %{
            "type" => "module",
            "refs" => [%{"name" => "hero", "image_id" => 2, "data" => %{}}],
            "block_identifiers" => [%{"identifier_id" => 5}]
          }
        ]
      }
    }

    comparisons = DraftPreview.comparisons(saved, recovered, references: references)
    rows = Enum.flat_map(comparisons, &TextDiff.compare(&1.before, &1.after).rows)
    assert Enum.count(rows, &(&1.kind == :del && &1.text == "cover.jpg")) == 2
    assert Enum.count(rows, &(&1.kind == :ins && &1.text == "cover.jpg")) == 2
    assert Enum.any?(rows, &(&1.kind == :del && &1.text == "guide.pdf"))
    assert Enum.any?(rows, &(&1.kind == :ins && &1.text == "Launch film"))
    assert Enum.count(rows, &(&1.kind == :ins && &1.text == "Related story")) == 2
    assert Enum.any?(rows, &(&1[:preview] && &1.preview.thumbnail == "/media/preview.jpg"))
    assert recovered["main"]["image_id"] == "2"

    assert DraftPreview.comparisons(saved, saved, references: references)
           |> Enum.all?(&(&1.before == &1.after))
  end

  test "unavailable references remain explicit rather than disappearing from the diff" do
    [section] = DraftPreview.comparisons(%{}, %{"main" => %{"image_id" => 999}}, references: %{})
    assert Enum.any?(section.after, &(&1.text == "Unavailable Image"))
    assert Enum.any?(section.after, &(&1[:preview] && &1.preview.detail == "Reference #999"))
  end

  test "handles empty content and preserves text that is not HTML" do
    assert DraftPreview.sections(%{}) == []
    assert DraftPreview.sections(%{"blocks" => nil, "transformers" => []}) == []
    assert [%{rows: [%{value: "a < b & c > d"}]}] = DraftPreview.sections(%{"main" => %{"title" => "a < b & c > d"}})
  end

  test "previews variable values without listing their editor configuration" do
    payload = %{
      "main" => %{
        "vars" => [
          %{"key" => "show", "type" => "boolean", "value_boolean" => false},
          %{"key" => "photo", "type" => "image", "image_id" => 42},
          %{
            "key" => "align",
            "label" => "Alignment",
            "type" => "select",
            "value" => "left",
            "options" => [%{"label" => "Right", "value" => "right"}],
            "width" => "half",
            "value_boolean" => false
          }
        ]
      }
    }

    assert [%{rows: rows}] = DraftPreview.sections(payload)

    assert rows == [
             %{field: "Show", value: false},
             %{field: "Photo › Image ID", value: 42},
             %{field: "Alignment", value: "left"}
           ]
  end

  # What the recovery panel draws for each section. Without "Show unchanged
  # content" the panel's CSS hides unchanged lines and unchanged sections
  # (`data-changed="false"`), so these attributes are what an editor sees.
  describe "the recovery panel's diff of a block" do
    setup do
      block = fn text ->
        %{
          "block" => %{
            "refs" => [
              %{
                "name" => "header",
                "data" => %{"type" => "header", "data" => %{"text" => text, "extensions" => ["bold"]}}
              }
            ],
            "vars" => [%{"key" => "alignment", "label" => "Alignment", "type" => "select", "value" => "left"}]
          }
        }
      end

      saved = %{"main" => %{"title" => "Autumn campaign"}, "blocks" => %{"blocks" => [block.("A new season of ideas")]}}
      %{saved: saved, block: block}
    end

    defp render_sections(saved, recovered) do
      for {section, index} <- Enum.with_index(DraftPreview.comparisons(saved, recovered)), into: %{} do
        html =
          render_component(&TextDiff.diff/1,
            id: "preview-section-#{index}",
            label: section.title,
            before: section.before,
            after: section.after
          )

        {section.title, Floki.parse_fragment!(html)}
      end
    end

    test "marks the changed lines and the heading above them, and leaves out the editor configuration",
         %{saved: saved, block: block} do
      recovered =
        saved
        |> put_in(["main", "title"], "Autumn campaign revised")
        |> put_in(["blocks", "blocks"], [block.("An updated season of ideas")])

      diff = render_sections(saved, recovered)["Block 1"]

      assert Floki.attribute(diff, "section", "data-changed") == ["true"]
      assert diff |> Floki.find("del") |> Floki.text() =~ "A new season of ideas"
      assert diff |> Floki.find("ins") |> Floki.text() =~ "An updated season of ideas"
      assert [_ | _] = Floki.find(diff, ".text-diff-line.is-change-heading")
      assert diff |> Floki.find(".text-diff-line.is-eq:not(.is-change-heading)") |> Floki.text() =~ "left"
      refute Floki.text(diff) =~ "Extensions"
    end

    test "is unchanged after an edit of the title alone", %{saved: saved} do
      sections = render_sections(saved, put_in(saved, ["main", "title"], "Only the title changed"))

      assert Floki.attribute(sections["Entry fields"], "section", "data-changed") == ["true"]
      assert Floki.attribute(sections["Block 1"], "section", "data-changed") == ["false"]
      assert [_] = Floki.find(sections["Block 1"], ".text-diff-counts .is-unchanged")
    end
  end
end

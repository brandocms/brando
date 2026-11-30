defmodule Brando.Translations.LabelsTest do
  use ExUnit.Case, async: true

  alias Brando.Blueprint.Forms.{Input, Subform}
  alias Brando.Translations.Labels

  defmodule Article do
    def __naming__, do: %{domain: "Test", schema: "Article"}
    def __modules__, do: %{gettext: Brando.Gettext}

    def __form__ do
      fields = [
        %Input{name: :title, opts: [label: "Article title"]},
        %Subform{name: :items, sub_fields: [%Input{name: :title, opts: [label: "Item title"]}]},
        %Subform{name: :notes, sub_fields: [%Input{name: :title, opts: [label: "Note title"]}]}
      ]

      %{tabs: [%{fields: [%{fields: fields}]}]}
    end
  end

  test "entry and subform inputs with the same name keep their own labels" do
    labels = Labels.field_labels(Article)
    label = fn path -> path |> Labels.target(%{}) |> Labels.label(labels) end

    assert label.("title") == "Article title"
    assert label.("items/one/title") == "Items › Item title"
    assert label.("notes/two/title") == "Notes › Note title"
    assert label.("extras/three/title") == "Extras › Title"
  end

  test "a rich-text link's item is named by its text" do
    labels = Labels.field_labels(Article)
    blocks = %{"b1" => %{uid: "u1", module_name: "Text"}}
    label = fn path -> path |> Labels.target(blocks) |> Labels.label(labels) end

    assert label.("title/identifiers/12") == "Article title"
    assert label.("title/identifier/12") == "Article title"
    assert label.("items/one/title/identifier/12") == "Items › Item title"
    assert label.("entry_blocks/b1/refs/body/text/identifiers/12") == "Text › Body"

    assert Labels.target("entry_blocks/b1/refs/body/text/identifier/12", blocks) ==
             {:block, "u1", "Text", ["refs", "body", "text"]}

    # A block's own links and a tree relation keep their names
    assert label.("entry_blocks/b1/identifiers/12") == "Text › Related entries"
    assert label.("parent/12") == "Parent"
  end

  test "text_link?/2 tells a rich-text link's item from the other links' items" do
    blocks = %{"b1" => %{uid: "u1", module_name: "Text"}}

    for path <- ~w(title/identifier/12 items/one/title/identifiers/12 entry_blocks/b1/refs/body/text/identifier/12
                   entry_blocks/b1/vars/intro/value/identifiers/12) do
      assert Labels.text_link?(path, blocks), path
    end

    for path <- ~w(entry_blocks/b1/identifiers/12 entry_blocks/b1/identifiers entry_blocks/b1/vars/link/identifier/12
                   entry_blocks/b1/rows/r1/vars/link/identifier/12 vars/link/identifier/12 parent/12 title) do
      refute Labels.text_link?(path, blocks), path
    end
  end
end

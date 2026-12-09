defmodule Mix.Tasks.Brando.Check.ImageTextsTest do
  use Brando.ConnCase, async: true

  alias Brando.Factory
  alias Mix.Tasks.Brando.Check.ImageTexts

  test "lists module templates that print an image's texts without a language" do
    # Inserted, not created through the context: a create tells every open
    # block form on the node, in other tests too
    Factory.insert(:module,
      name: %{"en" => "Cover caption"},
      code: "<figure>{% picture entry.cover %}\n<figcaption>{{ entry.cover.title }}</figcaption></figure>"
    )

    Factory.insert(:module, name: %{"en" => "Already fine"}, code: "{{ entry.cover.alt | i18n }}")

    findings = ImageTexts.scan([])

    assert [%{kind: "Module", name: "Cover caption", line: 2, text: "{{ entry.cover.title }}"}] =
             Enum.filter(findings, &(&1.name in ["Cover caption", "Already fine"]))
  end
end

defmodule BrandoAdmin.Components.Form.Input.EntryPickerTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.Identifier
  alias BrandoAdmin.Components.Form.Input.Entries
  alias Ecto.Changeset

  defp option(field) do
    identifier = %Identifier{id: 7, title: "Page", schema: Brando.Pages.Page}

    (&Entries.entry_picker/1)
    |> render_component(id: "picker", field: field, identifiers: [identifier], target: "#block")
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("button.identifier")
    |> LazyHTML.attribute("aria-pressed")
  end

  defp field(changeset), do: Phoenix.Component.to_form(changeset, as: :block)[:block_identifiers]

  test "no selection in a missing or empty field" do
    assert option(nil) == ["false"]
    assert option([]) == ["false"]
    assert option(field(Changeset.change(%Block{block_identifiers: nil}))) == ["false"]
    assert option(field(Changeset.change(%Block{block_identifiers: []}))) == ["false"]
  end

  test "the first matching row counts even when it is being replaced" do
    saved = %BlockIdentifier{id: 3, identifier_id: 7} |> Ecto.put_meta(state: :loaded)
    original = Changeset.change(%Block{block_identifiers: [saved]})
    assert option(field(original)) == ["true"]

    replaced = Changeset.put_assoc(original, :block_identifiers, [%{identifier_id: 7}])
    assert [%{action: :replace}, %{action: :insert}] = Changeset.get_assoc(replaced, :block_identifiers)
    assert option(field(replaced)) == ["false"]
  end
end

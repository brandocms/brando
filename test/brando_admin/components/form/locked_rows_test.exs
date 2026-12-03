defmodule BrandoAdmin.Components.Form.LockedRowsTest do
  # `LockedFields.lock_rows/4` on the changeset a save writes, for the
  # relations a live form in BrandoAdmin.LockedRowsTest does not draw: an
  # `embeds_one` row, and an `embeds_many` whose rows have no id.
  use ExUnit.Case, async: true

  alias Brando.Blueprint.Forms.{Fieldset, Form, Input, Subform, Tab}
  alias Brando.Content.Palette
  alias Brando.Content.Palette.Color
  alias Brando.RichTextRows.Entry
  alias Brando.RichTextRows.Feature
  alias BrandoAdmin.Components.Form.LockedFields
  alias Ecto.Changeset

  defp form(subform), do: %Form{tabs: [%Tab{fields: [%Fieldset{fields: [subform]}]}]}

  defp feature_form(lock) do
    form(%Subform{
      name: :feature,
      cardinality: :one,
      sub_fields: [%Input{name: :text, type: :text, opts: [{:readonly, lock}, default: "<p>Default</p>"]}]
    })
  end

  defp feature(entry, params, form, superuser? \\ false) do
    entry
    |> Entry.changeset(%{"title" => "Entry", "feature" => params}, nil)
    |> LockedFields.lock_rows(Entry, form, superuser?)
    |> Changeset.apply_changes()
    |> Map.get(:feature)
  end

  describe "a locked input in an embeds_one" do
    setup do
      %{entry: %Entry{title: "Entry", feature: %Feature{id: "f1", text: "<p>Stored</p>"}}}
    end

    test "keeps its stored value", %{entry: entry} do
      assert %Feature{id: "f1", text: "<p>Stored</p>"} =
               feature(entry, %{"id" => "f1", "text" => "<p>Crafted</p>"}, feature_form(true))
    end

    test "keeps its stored value when the row is sent as a new one", %{entry: entry} do
      assert %Feature{text: "<p>Stored</p>"} = feature(entry, %{"text" => "<p>Crafted</p>"}, feature_form(true))
    end

    test "takes its default in a new row" do
      assert %Feature{text: "<p>Default</p>"} =
               feature(%Entry{title: "Entry"}, %{"text" => "<p>Crafted</p>"}, feature_form(true))
    end

    test "locked for anyone but a superuser, is written for a superuser", %{entry: entry} do
      params = %{"id" => "f1", "text" => "<p>Crafted</p>"}

      assert %Feature{text: "<p>Stored</p>"} = feature(entry, params, feature_form(:unless_superuser))
      assert %Feature{text: "<p>Crafted</p>"} = feature(entry, params, feature_form(:unless_superuser), true)
    end
  end

  test "an embeds_many whose rows have no id saves as without the lock" do
    palette = %Palette{name: "Palette", colors: [%Color{name: "Red", key: "red", hex_value: "#ff0000"}]}

    form =
      form(%Subform{
        name: :colors,
        cardinality: :many,
        sub_fields: [%Input{name: :name, type: :text, opts: [readonly: true]}]
      })

    changeset =
      palette
      |> Changeset.cast(%{"colors" => [%{"name" => "Crafted", "key" => "red", "hex_value" => "#ff0000"}]}, [])
      |> Changeset.cast_embed(:colors, with: &Changeset.cast(&1, &2, [:name, :key, :hex_value]))

    assert LockedFields.lock_rows(changeset, Palette, form, false) == changeset
    assert [%Color{name: "Crafted"}] = Changeset.apply_changes(changeset).colors
  end
end

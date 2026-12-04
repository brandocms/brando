defmodule BrandoAdmin.Components.Form.LockedRowsTest do
  # `LockedFields.lock_rows/4` on the changeset a save writes, for the
  # relations a live form in BrandoAdmin.LockedRowsTest does not draw: an
  # `embeds_one` row, and an `embeds_many` whose rows have no id.
  use ExUnit.Case, async: true

  defmodule Inner do
    @moduledoc false
    use Ecto.Schema

    embedded_schema do
      field :note, :string
    end

    def changeset(inner, params), do: Ecto.Changeset.cast(inner, params, [:note])
  end

  # A row whose own changeset requires its `code` and its `slug`
  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    import Ecto.Changeset

    embedded_schema do
      field :label, :string
      field :code, :string
      field :slug, :string
      embeds_one :inner, Inner, on_replace: :update
    end

    def changeset(row, params) do
      row
      |> cast(params, [:label, :code, :slug])
      |> cast_embed(:inner)
      |> validate_required([:code, :slug])
    end
  end

  defmodule Holder do
    @moduledoc false
    use Ecto.Schema

    embedded_schema do
      field :title, :string
      embeds_many :rows, Row, on_replace: :delete
      embeds_one :lead, Row, on_replace: :delete
    end

    def changeset(holder, params) do
      holder
      |> Ecto.Changeset.cast(params, [:title])
      |> Ecto.Changeset.cast_embed(:rows)
      |> Ecto.Changeset.cast_embed(:lead)
    end
  end

  # A row of a table: its id is an integer, and a string in the params
  defmodule Card do
    @moduledoc false
    use Ecto.Schema

    schema "cards" do
      field :credit, :string
      field :owner_id, :integer
    end
  end

  defmodule Owner do
    @moduledoc false
    use Ecto.Schema

    schema "owners" do
      has_one :card, Card, foreign_key: :owner_id, on_replace: :delete
    end
  end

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

    # `on_replace: :update`: the row sent is the stored one, with or without its id
    test "keeps its stored value when the row is sent as a new one", %{entry: entry} do
      assert %Feature{text: "<p>Stored</p>"} = feature(entry, %{"text" => "<p>Crafted</p>"}, feature_form(true))

      assert %Feature{text: "<p>Stored</p>"} =
               feature(entry, %{"id" => "f2", "text" => "<p>Crafted</p>"}, feature_form(true))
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

  describe "an embeds_one that replaces its row" do
    defp lead(params) do
      entry = %Holder{title: "Holder", lead: %Row{id: "r1", label: "Stored", code: "stored", slug: "stored"}}

      form =
        form(%Subform{
          name: :lead,
          cardinality: :one,
          sub_fields: [%Input{name: :code, type: :text, opts: [readonly: true, default: "default"]}]
        })

      params = LockedFields.lock_row_params(%{"title" => "Holder", "lead" => params}, Holder, form, false, entry)
      entry |> Holder.changeset(params) |> LockedFields.lock_rows(Holder, form, false) |> Changeset.apply_changes()
    end

    test "keeps the stored value in the row with its id" do
      assert %Row{id: "r1", label: "Edited", code: "stored"} =
               lead(%{"id" => "r1", "label" => "Edited", "code" => "crafted", "slug" => "stored"}).lead
    end

    test "gives a row with another id or none the new row's value" do
      for id <- [%{}, %{"id" => "r2"}] do
        assert %Row{label: "New", code: "default"} =
                 lead(Map.merge(id, %{"label" => "New", "code" => "crafted", "slug" => "new"})).lead
      end
    end
  end

  test "a saved has_one row sent with its id is the stored row in the params the cast gets" do
    entry = %Owner{id: 1, card: %Card{id: 5, credit: "Alice"}}

    form =
      form(%Subform{
        name: :card,
        cardinality: :one,
        sub_fields: [%Input{name: :credit, type: :text, opts: [readonly: true, default: "n/a"]}]
      })

    params = %{"card" => %{"id" => "5", "credit" => "crafted"}}
    card = LockedFields.lock_row_params(params, Owner, form, false, entry)["card"]

    # Neither the posted value nor a new row's default
    assert card["id"] == "5"
    refute card["credit"] in ["crafted", "n/a"]
  end

  describe "a new row's own changeset" do
    defp rows_form(inputs, default \\ %{}),
      do: form(%Subform{name: :rows, cardinality: :many, default: default, sub_fields: inputs})

    # As the form's save casts and locks: the rows' params first, then the
    # changeset it writes
    defp save_rows(rows, form) do
      entry = %Holder{title: "Holder", rows: []}

      params =
        LockedFields.lock_row_params(%{"title" => "Holder", "rows" => %{"0" => rows}}, Holder, form, false, entry)

      entry |> Holder.changeset(params) |> LockedFields.lock_rows(Holder, form, false)
    end

    defp row_errors(%Changeset{changes: %{rows: [row]}}), do: Keyword.keys(row.errors)

    test "fails on a required locked input the browser sends empty, or a crafted request fills in" do
      form = rows_form([%Input{name: :code, type: :text, opts: [readonly: true]}])

      for code <- ["", "crafted"] do
        changeset = save_rows(%{"label" => "Row", "code" => code, "slug" => "row"}, form)
        refute changeset.valid?
        assert row_errors(changeset) == [:code]
      end
    end

    test "is valid with a required locked slug it derives" do
      form = rows_form([%Input{name: :slug, type: :slug, opts: [source: :label, disabled: true]}])
      changeset = save_rows(%{"label" => "New row", "code" => "c1"}, form)

      assert changeset.valid?
      assert [%Row{slug: "new-row"}] = Changeset.apply_changes(changeset).rows
    end

    test "is valid with a required locked input its subform's default row gives" do
      form = rows_form([%Input{name: :code, type: :text, opts: [readonly: true]}], %{code: "desk"})
      changeset = save_rows(%{"label" => "Row", "code" => "crafted", "slug" => "row"}, form)

      assert changeset.valid?
      assert [%Row{code: "desk"}] = Changeset.apply_changes(changeset).rows
    end

    test "does not take an embed of the row from its subform's default row" do
      form =
        rows_form([%Input{name: :inner, type: :text, opts: [readonly: true]}], %{inner: %Inner{note: "Default"}})

      changeset = save_rows(%{"label" => "Row", "code" => "c1", "slug" => "row", "inner" => %{"note" => "Sent"}}, form)
      assert %Changeset{changes: %{rows: [row]}} = changeset
      refute is_struct(row.changes[:inner], Inner)
    end
  end
end

defmodule BrandoAdmin.Components.Form.TransformerNewEntryTest do
  use ExUnit.Case, async: true
  alias Brando.Blueprint.Forms.Input
  alias Brando.Blueprint.Forms.Subform
  alias BrandoAdmin.Components.Form.Transformer

  defmodule Item do
    use Brando.Blueprint,
      application: "Brando",
      domain: "TransformerNewEntryTest",
      schema: "Item",
      singular: "item",
      plural: "items",
      gettext_module: Brando.Gettext

    attributes do
      attribute :title, :string, default: "Schema default"
      attribute :sequence, :integer
    end

    assets do
      asset :cover, :image, cfg: :default
    end
  end

  defmodule Collection do
    use Brando.Blueprint,
      application: "Brando",
      domain: "TransformerNewEntryTest",
      schema: "Collection",
      singular: "collection",
      plural: "collections",
      gettext_module: Brando.Gettext

    relations do
      relation :items, :has_many, module: Item
    end
  end

  # A Blueprint `default` may be written with string keys, as params are; the
  # new entry shows the values it saves
  for {kind, default} <- [atom: %{title: "From the default"}, string: %{"title" => "From the default"}] do
    test "a new entry from a default written with #{kind} keys has the default's values" do
      subform = %Subform{
        name: :items,
        cardinality: :many,
        style: {:transformer, :cover},
        default: unquote(Macro.escape(default)),
        sub_fields: [%Input{name: :title, type: :text, opts: [label: "Title"]}]
      }

      field = %Collection{items: []} |> Ecto.Changeset.change() |> Phoenix.Component.to_form() |> Access.get(:items)
      socket = %Phoenix.LiveView.Socket{private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}}
      {:ok, socket} = Transformer.mount(socket)

      {:ok, socket} =
        Transformer.update(%{id: "collection-items", field: field, subform: subform, form_id: "collection_form"}, socket)

      Transformer.handle_event("add_entry", %{}, socket)

      assert_receive {:phoenix, :send_update,
                      {{BrandoAdmin.Components.Form, "collection_form"}, %{field: :items, ops: [{:insert, row, nil}]}}}

      assert %Item{title: "From the default"} = Ecto.Changeset.apply_changes(row)
    end
  end
end

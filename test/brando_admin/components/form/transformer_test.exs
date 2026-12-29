defmodule BrandoAdmin.Components.Form.TransformerTest do
  use ExUnit.Case, async: true
  require Phoenix.LiveViewTest

  alias Brando.Blueprint.Forms.Subform
  alias BrandoAdmin.Components.Form.Transformer
  alias Phoenix.Component

  defmodule Item do
    use Ecto.Schema

    embedded_schema do
      field :title, :string
    end
  end

  defmodule MediaItem do
    use Brando.Blueprint,
      application: "Brando",
      domain: "TransformerTest",
      schema: "MediaItem",
      singular: "media_item",
      plural: "media_items",
      gettext_module: Brando.Gettext

    attributes do
      attribute :title, :string
      attribute :size, :enum, values: [:small, :large]
      attribute :label, Brando.Type.I18nString
      attribute :description, Brando.Type.I18nString
      attribute :aliases, Brando.Type.StringList
      attribute :tags, {:array, :string}
      attribute :featured, :boolean
      # The save path orders entries by sequence.
      attribute :sequence, :integer
    end

    assets do
      asset :cover, :image, cfg: :default
    end
  end

  defmodule Collection do
    use Brando.Blueprint,
      application: "Brando",
      domain: "TransformerTest",
      schema: "Collection",
      singular: "collection",
      plural: "collections",
      gettext_module: Brando.Gettext

    relations do
      relation :items, :has_many, module: MediaItem
    end
  end

  # A listing that shows what it was given, so the tests can read it back.
  defmodule Listing do
    use Phoenix.Component

    def card(assigns) do
      assigns = assign_new(assigns, :index, fn -> nil end) |> assign_new(:entries, fn -> nil end)

      ~H"""
      <div
        class="test-card"
        data-dom-id={@dom_id}
        data-index={@index}
        data-count={@entries && length(@entries)}
        data-titles={@entries && Enum.map_join(@entries, ",", & &1.title)}
      >
        {@entry.title}
      </div>
      """
    end
  end

  @subform %Subform{
    name: :items,
    cardinality: :many,
    style: {:transformer, :cover},
    sub_fields: [
      %Brando.Blueprint.Forms.Input{name: :cover, type: :image},
      %Brando.Blueprint.Forms.Input{name: :title, type: :text},
      %Brando.Blueprint.Forms.Input{name: :size, type: :radios},
      %Brando.Blueprint.Forms.Input{name: :label, type: :i18n_text},
      %Brando.Blueprint.Forms.Input{name: :tags, type: :multi_select}
    ]
  }

  # The component as the form draws it with `rows`
  defp draw(socket \\ nil, rows, assigns \\ []) do
    socket =
      socket ||
        elem(
          Transformer.mount(%Phoenix.LiveView.Socket{
            private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
          }),
          1
        )

    # Streams are drawn once per render
    socket = %{socket | private: Map.put(socket.private, :live_temp, %{})}

    assigns =
      Map.merge(
        %{id: "collection-items", field: field(rows), subform: @subform, form_id: "collection_form"},
        Map.new(assigns)
      )

    {:ok, socket} = Transformer.update(assigns, prune(socket))
    socket
  end

  defp prune(%{assigns: %{streams: %{transformer_items: stream} = streams}} = socket) do
    pruned = %{streams | transformer_items: Phoenix.LiveView.LiveStream.prune(stream)}
    %{socket | assigns: %{socket.assigns | streams: pruned}}
  end

  defp prune(socket), do: socket

  defp field(rows), do: %Collection{items: rows} |> Ecto.Changeset.change() |> Component.to_form() |> Access.get(:items)

  # A row the form has and no save has stored
  defp added(key, values) do
    changeset = %MediaItem{} |> Ecto.Changeset.change(values) |> Map.merge(%{action: :insert, params: %{"_key" => key}})
    changeset
  end

  defp with_added(stored, rows) do
    collection = %Collection{items: stored} |> Ecto.Changeset.change()

    %{collection | changes: %{items: Enum.map(stored, &Ecto.Changeset.change/1) ++ rows}}
    |> Component.to_form()
    |> Access.get(:items)
  end

  defp event(socket, name, params), do: name |> Transformer.handle_event(params, socket) |> elem(1)

  defp sent do
    assert_receive {:phoenix, :send_update,
                    {{BrandoAdmin.Components.Form, "collection_form"}, %{action: :edit_rows, field: :items, ops: ops}}}

    ops
  end

  defp titles(socket), do: Enum.map(socket.assigns.items, & &1.entry.title)
  defp dom_ids(socket), do: Enum.map(socket.assigns.items, & &1.dom_id)

  # What the last render put in the stream
  defp streamed(%{assigns: %{streams: %{transformer_items: stream}}}),
    do: {Enum.map(stream.inserts, &elem(&1, 0)) |> Enum.reverse(), Enum.reverse(stream.deletes), stream.reset?}

  defp one, do: %MediaItem{id: 1, title: "One", cover: nil}
  defp two, do: %MediaItem{id: 2, title: "Two", cover: nil}
  defp three, do: %MediaItem{id: 3, title: "Three", cover: nil}

  describe "the cards" do
    test "are the form's rows, in its order" do
      socket = draw([two(), one()])
      assert titles(socket) == ["Two", "One"]
      assert dom_ids(socket) == ["transformer-item-2", "transformer-item-1"]
      assert titles(draw(socket, [one(), three()])) == ["One", "Three"]
    end

    test "are drawn again only where the form has something else" do
      socket = draw([one(), two()])
      assert {[], [], _} = socket |> draw([one(), two()]) |> streamed()
      assert {["transformer-item-2"], [], _} = socket |> draw([one(), %{two() | title: "Second"}]) |> streamed()
      assert {["transformer-item-3"], [], _} = socket |> draw([one(), three(), two()]) |> streamed()
      assert {[], ["transformer-item-1"], _} = socket |> draw([two()]) |> streamed()

      # The one that moved is taken out and put in again. The other stays.
      assert {["transformer-item-1"], ["transformer-item-1"], _} = socket |> draw([two(), one()]) |> streamed()
    end

    # A field open in a card, and the focus in it, are the browser's
    test "stay open when another row comes, and close with their own" do
      socket = [one(), two()] |> draw() |> event("toggle_entry", %{"dom_id" => "transformer-item-2"})
      socket = draw(socket, [three(), one(), two()])
      assert MapSet.to_list(socket.assigns.open_entries) == ["transformer-item-2"]
      assert MapSet.size(draw(socket, [one()]).assigns.open_entries) == 0
    end

    test "keep their DOM id through a row's first save" do
      socket = draw([one()])
      new = draw(socket, [], field: with_added([one()], [added("new-a", %{title: "New"})]))
      assert dom_ids(new) == ["transformer-item-1", "transformer-item-new-a"]

      saved = %{
        Ecto.Changeset.change(%{two() | title: "New"})
        | params: %{"id" => "2", "_row_name" => "new-a"},
          action: :update
      }

      assert new |> draw([], field: with_added([one()], [saved])) |> dom_ids() == dom_ids(new)
    end
  end

  describe "ordering" do
    test "sends the rows in their new order" do
      socket =
        event(draw([one(), two(), three()]), "sequenced_subform", %{
          "ids" => ["transformer-item-3", "gone", "transformer-item-1"]
        })

      assert sent() == [{:reorder, ["id-3", "id-1"]}]
      # The form decides, and draws them
      assert titles(socket) == ["One", "Two", "Three"]
    end

    test "keeps the card of a running upload where it is put" do
      socket = event(draw([one(), two()]), "register_batch", %{"files" => [file("tf-a")]})
      upload = "transformer-item-new-upload-tf-a"
      assert dom_ids(socket) == ["transformer-item-1", "transformer-item-2", upload]

      ids = ["transformer-item-1", upload, "transformer-item-2"]
      socket = event(socket, "sequenced_subform", %{"ids" => ids})
      assert dom_ids(socket) == ids
      assert sent() == [{:reorder, ["id-1", "id-2"]}]
    end
  end

  describe "editing an entry's fields" do
    defp decoded(field, value), do: Plug.Conn.Query.encode(%{"transformer_item" => %{field => value}})

    test "sends the raw value of one field of one row, for the form to cast" do
      socket = draw([one(), two()])

      for {field, value} <- [
            {"title", "Unsaved caption"},
            {"label", %{"en" => "Edited & escaped", "no" => "", "de" => "Deutsch"}},
            {"tags", ["a", "b"]},
            {"tags", [""]}
          ] do
        event(socket, "update_field", %{
          "dom_id" => "transformer-item-2",
          "field" => field,
          "params" => decoded(field, value)
        })

        assert sent() == [{:put, "id-2", %{String.to_existing_atom(field) => value}}]
      end

      event(socket, "update_field", %{"dom_id" => "transformer-item-1", "field" => "size", "value" => "large"})
      assert sent() == [{:put, "id-1", %{size: "large"}}]
    end

    test "sends nothing for another field, an asset or an unknown row" do
      socket = draw([one()])

      for {dom_id, field, values} <- [
            {"transformer-item-1", "title", %{"size" => "large"}},
            {"transformer-item-1", "cover_id", %{"cover_id" => "42"}},
            {"transformer-item-1", "cover", %{"cover" => "42"}},
            {"missing", "title", %{"title" => "Changed"}}
          ] do
        params = Plug.Conn.Query.encode(%{"transformer_item" => values})
        event(socket, "update_field", %{"dom_id" => dom_id, "field" => field, "params" => params})
      end

      for field <- ["cover", "cover_id", "id", "no_such_field"],
          do: event(socket, "update_field", %{"dom_id" => "transformer-item-1", "field" => field, "value" => "1"})

      refute_receive {:phoenix, :send_update, _}
    end

    test "removes a row by its key, and adds one last" do
      socket = draw([one(), two()])
      event(socket, "remove_entry", %{"dom_id" => "transformer-item-1"})
      assert sent() == [{:remove, "id-1"}]

      event(socket, "add_entry", %{})
      assert [{:insert, %Ecto.Changeset{data: %MediaItem{}, params: %{"_key" => "new-" <> _}}, "id-2"}] = sent()
    end

    test "clears a row's asset" do
      event(draw([%{one() | cover_id: 7, cover: %Brando.Images.Image{id: 7}}]), "clear_asset", %{
        "dom_id" => "transformer-item-1",
        "kind" => "image"
      })

      assert sent() == [{:put, "id-1", %{"cover_id" => nil}}]
    end
  end

  describe "a listing with listing_context" do
    defp render_listing(listing_context) do
      field =
        %Collection{
          items: [
            %MediaItem{id: 1, title: "The Reins", size: :small, cover: nil},
            %MediaItem{id: 2, title: "Horsemen", size: :large, cover: nil}
          ]
        }
        |> Ecto.Changeset.change()
        |> Component.to_form()
        |> Access.get(:items)

      subform = %Subform{
        name: :items,
        cardinality: :many,
        style: {:transformer, :cover},
        layout: :grid,
        listing: &Listing.card/1,
        listing_context: listing_context,
        sub_fields: Enum.filter(@subform.sub_fields, &(&1.name in [:title, :size]))
      }

      Transformer
      |> Phoenix.LiveViewTest.render_component(
        id: "collection-items",
        field: field,
        subform: subform,
        form_id: "collection_form",
        current_user: %Brando.Users.User{language: "en"},
        label: "Items",
        instructions: nil
      )
      |> Floki.parse_fragment!()
      |> Floki.find(".test-card")
    end

    test "gets its position and every entry in order" do
      assert [first, second] = render_listing(true)

      assert Floki.attribute(first, "data-index") == ["0"]
      assert Floki.attribute(second, "data-index") == ["1"]
      assert Floki.attribute(second, "data-count") == ["2"]
      assert Floki.attribute(second, "data-titles") == ["The Reins,Horsemen"]
      assert Floki.attribute(second, "data-dom-id") == ["transformer-item-2"]
    end

    test "without it, gets its entry and DOM id but no neighbours" do
      assert [first, _second] = render_listing(false)

      assert Floki.attribute(first, "data-dom-id") == ["transformer-item-1"]
      assert Floki.attribute(first, "data-index") == []
      assert Floki.attribute(first, "data-count") == []
    end

    test "re-renders every entry when one changes, since its neighbours read it" do
      subform = %{@subform | listing: &Listing.card/1, listing_context: true}
      socket = draw(nil, [one(), two()], subform: subform)

      assert {["transformer-item-1", "transformer-item-2"], [], true} =
               socket |> draw([%{one() | size: :large}, two()], subform: subform) |> streamed()
    end
  end

  test "set_field/4 pushes the entry's field change to the transformer" do
    %Phoenix.LiveView.JS{ops: [["push", push]]} = Transformer.set_field("target", "item-1", :size, :large)

    assert push.event == "update_field"
    assert push.target == "target"
    assert push.value == %{dom_id: "item-1", field: "size", value: "large"}
  end

  defp file(ref, kind \\ "image"), do: %{"ref" => ref, "filename" => "#{ref}.jpg", "size" => 100, "kind" => kind}

  describe "an upload" do
    test "has a card of its own until its row comes" do
      socket = event(draw([one()]), "register_batch", %{"files" => [file("tf-a"), file("tf-b")]})
      cards = ["transformer-item-1", "transformer-item-new-upload-tf-a", "transformer-item-new-upload-tf-b"]
      assert dom_ids(socket) == cards

      socket = event(socket, "video_upload_progress", %{"request_ref" => "tf-a", "percentage" => 50})
      assert Enum.at(socket.assigns.items, 1).pending.progress == 50
      # Nothing of it is in the entry's document
      refute_receive {:phoenix, :send_update, _}

      # The second one lands first
      image = %Brando.Images.Image{id: 42}
      {:ok, socket} = Transformer.update(%{event: "upload_complete", ref: "tf-b", asset: image}, socket)
      assert [{:insert, row, "id-1"}] = sent()
      assert %{params: %{"_key" => "new-upload-tf-b"}, changes: %{cover_id: 42}} = row
      assert dom_ids(socket) == cards

      socket = draw(socket, [], field: with_added([one()], [%{row | changes: Map.put(row.changes, :title, "B")}]))
      assert dom_ids(socket) == cards

      assert [%{pending: nil}, %{pending: %{ref: "tf-a"}}, %{pending: nil, assets: %{cover: ^image}}] =
               socket.assigns.items
    end

    # LiveView remounts the form while the file travels: its card is gone, and
    # the row is still the one the upload names
    test "that lands in a form without its card adds the row it names" do
      {:ok, _} =
        Transformer.update(%{event: "upload_complete", ref: "tf-a", asset: %Brando.Images.Image{id: 42}}, draw([one()]))

      assert [{:insert, %{params: %{"_key" => "new-upload-tf-a"}}, "id-1"}] = sent()

      {:ok, _} =
        Transformer.update(
          %{event: "upload_complete", ref: "tf-b", row_key: "id-1", asset: %Brando.Images.Image{id: 42}},
          draw([one()])
        )

      assert sent() == [{:deliver, "id-1", "tf-b", %{"cover_id" => 42}}]
    end

    test "whose card is removed says so in the document" do
      socket = event(draw([one()]), "register_batch", %{"files" => [file("tf-a")]})
      socket = event(socket, "remove_entry", %{"dom_id" => "transformer-item-new-upload-tf-a"})
      assert dom_ids(socket) == ["transformer-item-1"]
      assert sent() == [{:drop_upload, "tf-a"}]
    end
  end

  test "a transformer without a summary renders its fields directly, including a requested grid" do
    field =
      %Collection{
        items: [%MediaItem{id: 1, title: "Editable caption", cover: nil}, %MediaItem{id: 2, title: "Another", cover: nil}]
      }
      |> Ecto.Changeset.change()
      |> Component.to_form()
      |> Access.get(:items)

    subform = %Subform{
      name: :items,
      cardinality: :many,
      style: {:transformer, :cover},
      layout: :grid,
      sub_fields: [%Brando.Blueprint.Forms.Input{name: :title, type: :text, opts: [label: "Title"]}]
    }

    html =
      Phoenix.LiveViewTest.render_component(Transformer,
        id: "collection-items",
        field: field,
        subform: subform,
        form_id: "collection_form",
        current_user: %Brando.Users.User{language: "en"},
        label: "Items",
        instructions: nil
      )

    document = Floki.parse_fragment!(html)
    assert [_] = Floki.find(document, ".layout-list .subform-fields input[value='Editable caption']")
    assert [] = Floki.find(document, ".subform-edit")
    assert [] = Floki.find(document, ".modal")
    ids = document |> Floki.find("[id]") |> Floki.attribute("id")
    assert length(ids) == length(Enum.uniq(ids))

    # "Upload" sits inside the uploader hook, which opens the file dialog and
    # registers the file as a replacement for this entry.
    assert [upload] =
             Floki.find(document, "[phx-hook='Brando.TransformerUploader'] [data-pick-replace='transformer-item-1']")

    assert Floki.attribute(upload, "data-pick-kind") == ["images"]
    assert Floki.text(upload) =~ "Upload"
  end

  # A row's field is named by its label, as any form's is: a text input by its
  # `<label for>`, each language of a translated field by the field's label
  # and the language, whether the Blueprint gives a label or not.
  test "names each field of an entry by its label" do
    field =
      %Collection{items: [%MediaItem{id: 1, title: "Caption", cover: nil}]}
      |> Ecto.Changeset.change()
      |> Component.to_form()
      |> Access.get(:items)

    subform = %Subform{
      name: :items,
      cardinality: :many,
      style: {:transformer, :cover},
      sub_fields: [
        %Brando.Blueprint.Forms.Input{name: :title, type: :text, opts: [label: "Caption"]},
        %Brando.Blueprint.Forms.Input{name: :label, type: :i18n_text, opts: [label: "Credit"]},
        %Brando.Blueprint.Forms.Input{name: :description, type: :i18n_textarea, opts: []}
      ]
    }

    document =
      Transformer
      |> Phoenix.LiveViewTest.render_component(
        id: "collection-items",
        field: field,
        subform: subform,
        form_id: "collection_form",
        current_user: %Brando.Users.User{language: "en"},
        label: "Items",
        instructions: nil
      )
      |> Floki.parse_fragment!()

    row = Floki.find(document, "#transformer-item-1-fields")
    assert [input_id] = row |> Floki.find("input[name='transformer_item[title]']") |> Floki.attribute("id")
    assert row |> Floki.find("label[for='#{input_id}']") |> Floki.text() |> String.trim() == "Caption"

    assert row |> Floki.find("input[name='transformer_item[label][en]']") |> Floki.attribute("aria-label") == [
             "Credit (English)"
           ]

    assert row |> Floki.find("textarea[name='transformer_item[description][en]']") |> Floki.attribute("aria-label") ==
             ["Description (English)"]
  end

  test "builds a clean related record when no default is configured" do
    assert Transformer.build_default(%Subform{}, Item, %{title: "Parent"}, nil) == %{title: nil}
  end

  test "passes the parent and asset to an arity-2 default callback" do
    parent = %{title: "Parent"}
    asset = %{id: 42}

    subform = %Subform{
      default: fn received_parent, received_asset ->
        assert received_parent == parent
        assert received_asset == asset
        %Item{title: "Generated"}
      end
    }

    assert Transformer.build_default(subform, Item, parent, asset) == %{title: "Generated"}
  end

  test "retains explicit map defaults" do
    assert Transformer.build_default(%Subform{default: %{title: "Draft"}}, Item, %{}, nil) == %{
             title: "Draft"
           }
  end

  test "reports invalid callback return values" do
    subform = %Subform{default: fn _parent, _asset -> nil end}

    assert_raise ArgumentError, ~r/must return a map or struct, got: nil/, fn ->
      Transformer.build_default(subform, Item, %{}, nil)
    end
  end

  # Every item goes through the same render, so a constructor that omits a key
  # does not fail where it is written — it fails later, inside render, as a
  # KeyError with no obvious link to the upload that produced it.
  describe "item shape" do
    @item_keys [:after, :assets, :dom_id, :entry, :key, :pending, :replacing, :row]

    test "a new item carries every key" do
      item = Transformer.new_item("transformer-item-new-1", %Item{})
      assert item |> Map.keys() |> Enum.sort() == @item_keys
      assert item.assets == %{}
      refute item.pending
    end

    test "an upload placeholder carries every key" do
      item = Transformer.build_placeholder(file("tf-abc123"), Ecto.Changeset.change(%Item{}))
      assert item |> Map.keys() |> Enum.sort() == @item_keys
      assert %{ref: "tf-abc123", kind: :image, status: :waiting, size: 100} = item.pending
      assert Transformer.build_placeholder(file("tf-b", "video"), Ecto.Changeset.change(%Item{})).pending.kind == :video
    end
  end

  describe "dropping a file on an entry" do
    @image %Brando.Images.Image{id: 7}

    defp register(socket \\ draw([%{one() | cover_id: 7, cover: @image}]), ref \\ "tf-new") do
      event(socket, "register_replacement", %{"dom_id" => "transformer-item-1", "file" => file(ref)})
    end

    test "keeps the entry, and its current asset, while the file uploads" do
      assert [%{replacing: %{ref: "tf-new", filename: "tf-new.jpg"}, assets: %{cover: @image}}] = register().assigns.items
      refute_receive {:phoenix, :send_update, _}
    end

    test "puts the delivered asset on the row" do
      {:ok, socket} =
        Transformer.update(%{event: "upload_complete", ref: "tf-new", asset: %Brando.Images.Image{id: 42}}, register())

      assert sent() == [{:deliver, "id-1", "tf-new", %{"cover_id" => 42}}]
      assert socket |> draw([%{one() | cover_id: 42}]) |> Map.get(:assigns) |> Map.get(:replacing) == %{}
    end

    test "can be cancelled or fail, leaving the entry as it was" do
      for {name, params} <- [
            {"cancel_replacement", %{"dom_id" => "transformer-item-1"}},
            {"upload_error", %{"error" => "Too large", "request_ref" => "tf-new"}}
          ] do
        assert [%{replacing: nil, assets: %{cover: @image}}] = event(register(), name, params).assigns.items
      end

      refute_receive {:phoenix, :send_update, _}
    end

    test "gives the first file up for a second one" do
      assert [%{replacing: %{ref: "tf-second"}}] = register(register(), "tf-second").assigns.items
      assert sent() == [{:drop_upload, "tf-new"}]
    end

    test "is given up when the row goes" do
      socket = draw(register(), [two()])
      assert socket.assigns.replacing == %{}
      assert sent() == [{:drop_upload, "tf-new"}]
    end

    test "ignores an unsafe ref and a placeholder target" do
      assert hd(register(draw([one()]), "<script>").assigns.items).replacing == nil

      socket = event(draw([]), "register_batch", %{"files" => [file("tf-waiting")]})
      [%{dom_id: dom_id}] = socket.assigns.items
      socket = event(socket, "register_replacement", %{"dom_id" => dom_id, "file" => file("tf-other")})
      assert hd(socket.assigns.items).replacing == nil
    end
  end

  describe "placeholder rejection" do
    test "refuses a ref that could not safely become a DOM id" do
      row = Ecto.Changeset.change(%Item{})

      refute Transformer.build_placeholder(
               %{"ref" => "../../etc", "filename" => "x.jpg", "size" => 1, "kind" => "image"},
               row
             )
    end

    test "refuses malformed entries rather than raising" do
      row = Ecto.Changeset.change(%Item{})
      refute Transformer.build_placeholder(%{}, row)
      refute Transformer.build_placeholder(%{"ref" => 1}, row)
    end
  end
end
